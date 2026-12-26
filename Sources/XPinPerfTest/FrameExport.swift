import Foundation

enum FrameExport: String, CaseIterable, Sendable {
    case full = "完整 Excel（含逐帧）", legacy = "兼容 Excel（单表）", csv = "逐帧 CSV"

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
        try begin()
        try rec.walk { e in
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
        try Task.checkCancellation()
        try finish()
        if self == .full {
            try Self.package(rec, pages: pages, dir: dir)
        }
        try Task.checkCancellation()
        guard rename(output.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private static func package(_ rec: SampleRecording, pages: Int, dir: URL) throws {
        typealias X = SampleExcelExporter
        typealias Cell = X.Cell
        let target = threshold
        let stats = FrameStatistics(rec, target: target)
        try Task.checkCancellation()
        var names = ["Metrics", "Quality"]
        for page in 1...pages { names.append(page == 1 ? "@FrameInfo" : "@FrameInfo_\(page)") }
        var types = X.contentTypes, book = X.workbook, rels = X.workbookRelationships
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
        try put("xl/styles.xml", X.styles)
        func num(_ value: Double?) -> Cell? { X.numeric(value, digits: 6) }
        var all = X.sheetRows(for: rec)
        if stats.judged > 0 {
            all[8][12] = num(Double(stats.jank) * 600 / stats.duration)
            all[8][13] = num(Double(stats.big) * 600 / stats.duration)
            all[8][14] = num(stats.stalled * 100 / stats.duration)
        }
        let events = Dictionary(grouping: stats.events, by: \.sample)
        for (i,s) in rec.samples.enumerated() {
            if let d = s.delivery {
                var flags = [String]()
                if case let .text(existing)? = all[i+12][5] { flags.append(existing) }
                if d.recovered { flags.append(d.frameOnly ? "仅逐帧补录" : "设备数据补录") }
                if d.disconnected || s.wirelessGap == true { flags.append("连接中断") }
                if d.missing > 0 { flags.append("缓存缺包 ×\(d.missing)") }
                if !flags.isEmpty { all[i+12][5] = .text(flags.joined(separator: " · ")) }
            }
            if stats.judgedSamples.contains(s.id) {
                let group = events[s.id] ?? []
                all[i+12][11] = .number(String(group.count))
                all[i+12][12] = .number(String(group.filter(\.big).count))
                if let ms = stats.batchDuration[s.id], ms > 0 {
                    all[i+12][13] = num(group.reduce(0.0) { $0 + $1.ms } * 100 / ms)
                }
            }
            all[i+12][46] = num(s.batteryCelsius)
        }
        try put("xl/worksheets/sheet1.xml", X.worksheet(all, widths: X.columnWidths, boldRows: [4,7,8,11,12,14+rec.samples.count]))
        var metrics: [[Cell?]] = [[.text("XPin v1"), .text("Value")], [.text("达标阈值 FPS"), num(target)]]
        for (name,value) in stats.summary + stats.transport.metrics { metrics.append([.text(name),num(value)]) }
        try put("xl/worksheets/sheet2.xml", X.worksheet(metrics, widths: [30,22], boldRows: [1]))
        var quality: [[Cell?]] = [["Metric","Valid","Total","Updates","Covered s","Coverage %","Max gap s","Status"].map { .text($0) }]
        for key in CaptureMetric.allCases {
            guard let q = stats.quality[key] else { continue }
            quality.append([.text(key.rawValue),.number(String(q.valid)),.number(String(q.total)),
                            q.unknown ? nil : .number(String(q.updates)),num(q.covered),num(q.percent),num(q.maxGap),
                            .text(q.reasons.keys.sorted().map { "\($0) \(q.reasons[$0] ?? 0)" }.joined(separator: " · "))])
        }
        let sampleHeader = quality.count + 1
        quality.append(["sampleID","source","segment","breaks","lost","overlap","received epoch","power sequence","first end ns","last end ns","fpsRevision","clock","profile","通道","设备序号","请求耗时 ms","缓存跨度 s","补录","仅逐帧","丢包数","电池 UpdateTime","功耗状态"].map { .text($0) })
        for s in rec.samples {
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
        try put("xl/worksheets/sheet3.xml", X.worksheet(quality, widths: [18,20,14,18,16,18,22,48,24,24,16,18,48,24,14,16,16,12,12,12,22,48], boldRows: [1,sampleHeader]))
        let zip = Process()
        zip.currentDirectoryURL = dir
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q","-X","-r","output.zip","[Content_Types].xml","_rels","xl"]
        zip.environment = ["PATH": "/usr/bin:/bin"]
        try zip.run()
        zip.waitUntilExit()
        if zip.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
    }
}
