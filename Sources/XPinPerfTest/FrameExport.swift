import Foundation
import XPinCore

enum FrameExport: String, CaseIterable, Sendable {
    case report = "精简 Excel（概览与采样明细）"
    case full = "详细 Excel（含逐帧与诊断）"
    case legacy = "兼容 Excel（Data_v4 单表）"
    case csv = "逐帧 CSV"

    var fileExtension: String { self == .csv ? "csv" : "xlsx" }

    static var threshold: Double {
        let fps = UserDefaults.standard.integer(forKey: "frameTarget")
        return Double(fps > 0 ? fps : 60) * (UserDefaults.standard.bool(forKey: "frameStrict") ? 1 : 0.95)
    }

    func write(_ rec: SampleRecording, to url: URL, pageSize: Int = 1_048_574) throws {
        if self == .legacy {
            try SampleExcelExporter.workbookData(for: rec).write(to: url, options: .atomic)
            return
        }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent().appendingPathComponent(".xpin-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let output = dir.appendingPathComponent("output.zip")
        var pages = 0, count = 0
        var handle: FileHandle?
        var chunk = ""
        let header = ["segmentTime[ms]", "FTime[ms]", "segment", "sampleID", "status", "Jank", "BigJank",
                      "exact", "sampleTime[ms]", "index", "source"]
        typealias X = SampleExcelExporter
        func flush() throws {
            try handle?.write(contentsOf: Data(chunk.utf8))
            chunk.removeAll(keepingCapacity: true)
        }
        func finish() throws {
            if self == .full { chunk += "</sheetData></worksheet>" }
            try flush()
            try handle?.close()
        }
        func begin() throws {
            pages += 1
            count = 0
            let path = self == .csv ? output : dir.appendingPathComponent("xl/worksheets/sheet\(pages + 3).xml")
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: path)
            handle = try FileHandle(forWritingTo: path)
            if self == .csv { chunk = header.joined(separator: ",") + "\r\n" }
            else {
                let skeleton = X.worksheet([[.text("FrameInfo v1")], header.map { .text($0) }],
                                            widths: Array(repeating: 18, count: header.count), boldRows: [2])
                chunk = String(skeleton.dropLast("</sheetData>\n</worksheet>".count))
            }
        }
        if self == .csv { try begin() }
        // The common two-sheet report never materializes per-frame XML.
        if self != .report {
            try rec.walk { e in
                if pages == 0 { try begin() }
                if self == .full && count >= min(1_048_574, max(1, pageSize)) { try finish(); try begin() }
                count += 1
                let s = rec.originals.indices.contains(e.sample) ? rec.originals[e.sample] : nil
                let origin = s?.batchInfo?.source ?? "unknown"
                let source = ["SurfaceFlinger", "CoreProfile", "RenderService"].contains(origin) ? origin : "unknown"
                let fields: [String] = [e.time.map { String($0 * 1000) } ?? "", String(e.ms), String(e.segment), String(e.sample),
                              e.jank == nil ? "warmup" : "valid", e.jank.map { $0 ? "1" : "0" } ?? "",
                              e.jank == nil ? "" : (e.big ? "1" : "0"), e.time == nil ? "0" : "1",
                              String(e.sampleTime * 1000), String(e.index), source]
                if self == .csv {
                    chunk += fields.joined(separator: ",") + "\r\n"
                } else {
                    let r = count + 2
                    chunk += "<row r=\"\(r)\">"
                    for (i,v) in fields.enumerated() where !v.isEmpty {
                        let ref = X.columnName(i) + String(r)
                        chunk += i == 4 || i == 10
                            ? "<c r=\"\(ref)\" t=\"inlineStr\"><is><t>\(X.xmlEscape(v))</t></is></c>"
                            : "<c r=\"\(ref)\"><v>\(v)</v></c>"
                    }
                    chunk += "</row>"
                }
                if chunk.utf8.count > 262144 { try flush() }
            }
            if pages > 0 { try finish() }
        }
        try Task.checkCancellation()
        if self != .csv {
            try Self.package(rec, detailed: self == .full, pages: pages, dir: dir)
        }
        try Task.checkCancellation()
        guard rename(output.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private static func package(_ rec: SampleRecording, detailed: Bool, pages: Int, dir: URL) throws {
        typealias X = SampleExcelExporter
        let report = try PerformanceWorkbook(rec, target: threshold)
        var names = [PerformanceReport.samples]
        if detailed { names.append("采集诊断") }
        for i in 0..<pages {
            names.append(PerformanceReport.frames + (i == 0 ? "" : "_\(i+1)"))
        }
        var types = X.contentTypes, rels = X.workbookRelationships
        var book = X.workbook.replacingOccurrences(of: "name=\"all\"", with: "name=\"\(PerformanceReport.overview)\"")
        for (offset, name) in names.enumerated() {
            let id = offset + 2
            let sheet = "worksheets/sheet\(id).xml"
            types = types.replacingOccurrences(of: "</Types>", with: "<Override PartName=\"/xl/\(sheet)\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/></Types>")
            book = book.replacingOccurrences(of: "</sheets>", with: "<sheet name=\"\(name)\" sheetId=\"\(id)\" r:id=\"rId\(id+1)\"/></sheets>")
            rels = rels.replacingOccurrences(of: "</Relationships>", with: "<Relationship Id=\"rId\(id+1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"\(sheet)\"/></Relationships>")
        }
        func put(_ path: String, _ text: String) throws {
            try text.write(to: dir.appendingPathComponent(path), atomically: false, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("xl/_rels"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("_rels"), withIntermediateDirectories: true)
        try put("[Content_Types].xml", types)
        try put("_rels/.rels", X.rootRelationships)
        try put("xl/workbook.xml", book)
        try put("xl/_rels/workbook.xml.rels", rels)
        try put("xl/styles.xml", ReportSheet.styles)
        let folder = dir.appendingPathComponent("xl/worksheets")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try report.writeOverview(to: folder.appendingPathComponent("sheet1.xml"), detailed: detailed)
        try report.writeSamples(to: folder.appendingPathComponent("sheet2.xml"), detailed: detailed)
        if detailed { try put("xl/worksheets/sheet3.xml", try diagnostics(rec, stats: report.frames)) }
        try Task.checkCancellation()
        let zip = Process()
        zip.currentDirectoryURL = dir
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q","-X","-r","output.zip","[Content_Types].xml","_rels","xl"]
        zip.environment = ["PATH": "/usr/bin:/bin"]
        try zip.run()
        zip.waitUntilExit()
        if zip.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
    }

    private static func diagnostics(_ rec: SampleRecording, stats: FrameStatistics) throws -> String {
        typealias X = SampleExcelExporter
        typealias Cell = X.Cell
        func num(_ value: Double?) -> Cell? { X.numeric(value, digits: 6) }
        var quality: [[Cell?]] = [["采集指标","有效点","请求数","更新次数","覆盖时长 [s]","覆盖率 [%]","最长缺口 [s]","状态统计"].map { .text($0) }]
        for key in CaptureMetric.allCases {
            guard let q = stats.quality[key] else { continue }
            quality.append([.text(key.rawValue),.number(String(q.valid)),.number(String(q.total)),
                            q.unknown ? nil : .number(String(q.updates)),num(q.covered),num(q.percent),num(q.maxGap),
                            .text(q.reasons.keys.sorted().map { "\($0) \(q.reasons[$0] ?? 0)" }.joined(separator: " · "))])
        }
        quality.append([])
        let metricHeader = quality.count + 1
        quality.append([.text("统计项"), .text("值")])
        for (key, value) in stats.summary + stats.transport.metrics where value != nil {
            quality.append([.text(key), num(value)])
        }
        quality.append([])
        let sampleHeader = quality.count + 1
        quality.append(["原始采样 ID","帧来源","帧分段","断点位置","丢失窗口","重叠帧","接收时刻 [Unix s]","功耗序号","首帧结束 [ns]","末帧结束 [ns]","帧版本","时钟","设备配置","通道","设备序号","请求耗时 [ms]","缓存跨度 [s]","补录","仅逐帧","丢包数","电池 UpdateTime","功耗状态"].map { .text($0) })
        for s in rec.samples {
            try Task.checkCancellation()
            let b = s.batchInfo
            var row: [Cell?] = [.number(String(s.id)), .text(b?.source ?? "unknown"), .number(String(s.frameSegment)),
                            .text(b?.breaks.map(String.init).joined(separator: ",") ?? ""), b.map { .number(String($0.lost)) },
                            b.map { .number(String($0.repeated)) }, num(s.receivedAt?.timeIntervalSince1970),
                            s.powerSequence.map { .number(String($0)) }, b?.ends.first.map { .text(String($0)) },
                            b?.ends.last.map { .text(String($0)) }, .number(String(s.fpsRevision)),
                            .text(b?.ends.first == nil ? "arrivalOnly" : "device"), .text(s.profile ?? "unknown")]
            if let d = s.delivery {
                row += [.text(d.source), d.sequence.map { .number(String($0)) }, num(d.latency.map { 1000 * $0 }),
                        num(d.buffered), .number(d.recovered ? "1" : "0"), .number(d.frameOnly ? "1" : "0"), .number(String(d.missing))]
            }
            while row.count < 20 { row.append(nil) }
            row.append(s.powerUpdatedAt.map { .text(String($0)) })
            row.append(.text(s.power.detail))
            quality.append(row)
        }
        return X.worksheet(quality, widths: [30,20,14,18,16,18,22,48,24,24,16,18,48,24,14,16,16,12,12,12,22,48],
                           boldRows: [1, metricHeader, sampleHeader])
    }
}
