import Foundation
import CryptoKit
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Read-only comparison with user-selected Instruments recordings. A device
/// may grant exclusive access to its trace facility. These runs must never
/// be represented as synchronized observations of the same intervals.
enum AppleReference {
    enum Kind: String, Codable, Sendable {
        case game = "displayed-surfaces-interval"
        case power = "SystemPowerUsageLevel"
    }
    struct Output: Codable, Sendable {
        let size: GameResolution.Pixels
        let frames: Int
    }
    struct Report: Codable, Sendable {
        let kind: Kind
        let started: String
        let pid: Int
        let count: Int
        var lowFPS: Double?
        var intervalsNS: [Int64]?
        var percentPerHour: Double?
        var coveredSeconds: Double?
        var excluded: Int = 0
        var recordingLowFPS: Double?
        var recordingWatts: Double?
        var recordingCount: Int?
        var outputs: [Output]?
    }
    struct Target: Sendable {
        let fingerprint: String
        let pid: Int
        let executable: String

        init(fingerprint: String?, samples: [Sample]) throws {
            let pids = Set(samples.compactMap(\.applicationPID))
            let names = Set(samples.compactMap(\.applicationExecutable))
            guard let fingerprint, !fingerprint.isEmpty, pids.count == 1, let pid = pids.first, pid > 0,
                  names.count == 1, let name = names.first, !name.isEmpty, !name.contains("/") else {
                throw CommandError.failed("缺少唯一的设备和应用进程标识，请使用新版采集同一游戏进程。")
            }
            self.fingerprint = fingerprint
            self.pid = pid
            self.executable = name
        }
    }
    struct Table: Sendable {
        let kind: Kind
        let index: Int
        let started: String
        var metalIndex: Int?
    }
    private static let metalSchema = "metal-io-surface-access"

    static func fingerprint(_ id: String) -> String? {
        let udid = id.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard !udid.isEmpty else { return nil }
        return Data(SHA256.hash(data: Data(udid.uppercased().utf8))).base64EncodedString()
    }

    private static let sizeLimit = 32 * 1024 * 1024
    static func compare(_ url: URL, fingerprint: String?, recording: SampleRecording) async throws -> Report {
        let target = try Target(fingerprint: fingerprint, samples: recording.samples)
        var report = try await load(url, target: target)
        switch report.kind {
        case .game:
            var low = SlowFrames(), count = 0
            recording.walk { frame in
                low.add(frame.ns)
                count += 1
            }
            report.recordingLowFPS = low.lowFPS
            report.recordingCount = count
        case .power:
            var cadence = PowerCadence()
            for s in recording.samples { cadence.add(s) }
            report.recordingWatts = cadence.average
            report.recordingCount = cadence.valid
        }
        try Task.checkCancellation()
        return report
    }

    static func load(_ url: URL, target: Target) async throws -> Report {
        guard url.isFileURL, url.pathExtension.lowercased() == "trace" else {
            throw CommandError.failed("请选择本机 Instruments 的 .trace 文件。")
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        func export(_ name: String, _ options: [String]) async throws -> Data {
            let result = folder.appendingPathComponent(name)
            do {
                _ = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
                    ["xctrace", "export", "--input", url.path] + options + ["--output", result.path], timeout: 90)
            } catch {
                try Task.checkCancellation()
                throw CommandError.failed("xctrace 导出失败，请确认已启用完整 Xcode，且 Instruments 能打开此轨迹。")
            }
            try Task.checkCancellation()
            guard let size = try result.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= sizeLimit else {
                throw CommandError.failed("导出的表超过 32 MB，请选择较短的单次轨迹。")
            }
            return try Data(contentsOf: result)
        }
        let toc = try await export("toc.xml", ["--toc"])
        let table = try inspect(toc, target: target)
        let path = "/trace-toc/run[@number=\"1\"]/data/table[@schema=\"\(table.kind.rawValue)\"]"
        let values = try await export("values.xml", ["--xpath", path])
        var metal: Data?
        if let index = table.metalIndex {
            // This table is optional. Older traces remain useful for 1% Low.
            let query = "/trace-toc/run[@number=\"1\"]/data/table[\(index)]"
            metal = try? await export("metal.xml", ["--xpath", query])
            try Task.checkCancellation()
        }
        return try parse(values, table: table, target: target, metal: metal)
    }

    private static var incompatible: CommandError {
        .failed("Instruments 表结构不兼容或有效数据不足，未生成参照值。")
    }
    private static func xml(_ data: Data) throws -> XMLElement {
        guard data.count <= sizeLimit, let text = String(data: data, encoding: .utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              let root = try XMLDocument(xmlString: text, options: [.nodeLoadExternalEntitiesNever]).rootElement()
        else { throw incompatible }
        return root
    }

    static func inspect(_ toc: Data, target: Target) throws -> Table {
        let runs = try xml(toc).elements(forName: "run")
        guard runs.count == 1, let run = runs.first, run.attr("number") == "1",
              let info = run.elements(forName: "info").first,
              let source = info.elements(forName: "target").first,
              let device = source.elements(forName: "device").first,
              let uid = device.attr("uuid"), device.attr("platform") == "iOS",
              fingerprint(uid) == target.fingerprint else {
            throw CommandError.failed("请选择同一台 iPhone 的单次 Instruments 录制。")
        }
        let processes = run.elements(forName: "processes").flatMap { $0.elements(forName: "process") }
            .filter { $0.attr("pid") == String(target.pid) }
        guard processes.count == 1, let path = processes.first?.attr("path"),
              path.hasSuffix(".app/" + target.executable) else {
            throw CommandError.failed("轨迹中的应用进程与本次记录不匹配。")
        }
        let started = info.elements(forName: "summary").first?.elements(forName: "start-date").first?.stringValue ?? ""
        let tables = run.elements(forName: "data").flatMap { $0.elements(forName: "table") }
        let choices = tables.enumerated().compactMap { index, t -> Table? in
            guard let key = t.attr("schema"), let kind = Kind(rawValue: key) else { return nil }
            return Table(kind: kind, index: index + 1, started: started)
        }
        guard choices.count == 1, var table = choices.first else {
            throw CommandError.failed("请选择包含单一显示帧或整机耗电表的 Game Performance 或 Power Profiler 轨迹。")
        }
        if table.kind == .power {
            let attached = source.elements(forName: "process")
            guard attached.count == 1, attached.first?.attr("pid") == String(target.pid) else {
                throw CommandError.failed("Power Profiler 必须附加到同一游戏进程。")
            }
        } else {
            let metal = tables.indices.filter { tables[$0].attr("schema") == metalSchema }
            if metal.count == 1 { table.metalIndex = metal[0] + 1 }
        }
        return table
    }

    private struct Rows {
        let rows: [XMLElement]
        let ids: [String: XMLElement]
        let schema: XMLElement?

        func index(_ key: String) -> Int? {
            let columns = schema?.elements(forName: "col") ?? []
            let matches = columns.indices.filter {
                columns[$0].elements(forName: "mnemonic").first?.stringValue == key
            }
            return matches.count == 1 ? matches[0] : nil
        }

        func fields(_ row: XMLElement) throws -> [XMLElement] {
            try (row.children ?? []).compactMap { value -> XMLElement? in
                guard let e = value as? XMLElement else { return nil }
                guard let ref = e.attr("ref") else { return e }
                guard let other = ids[ref], other.name == e.name else { throw incompatible }
                return other
            }
        }
    }

    private static func rows(_ xmlData: Data, index: Int) throws -> Rows {
        let root = try xml(xmlData)
        let selected = root.elements(forName: "node").filter {
            $0.attr("xpath")?.hasSuffix("/run[1]/data[1]/table[\(index)]") == true
        }
        guard selected.count == 1, let node = selected.first else { throw incompatible }
        var ids: [String: XMLElement] = [:]
        // xctrace interns values across all returned tables.
        for element in try root.nodes(forXPath: ".//*[@id]") {
            if let e = element as? XMLElement, let key = e.attr("id") {
                guard ids.updateValue(e, forKey: key) == nil else { throw incompatible }
            }
        }
        let rows = node.elements(forName: "row")
        guard !rows.isEmpty, rows.count <= 200_000 else { throw incompatible }
        return Rows(rows: rows, ids: ids, schema: node.elements(forName: "schema").first)
    }

    private struct Access {
        let time: Int64
        let size: GameResolution.Pixels
    }

    private static func accesses(_ xml: Data, index: Int, target: Target) throws -> [UInt64: [Access]] {
        let data = try rows(xml, index: index)
        guard data.schema?.attr("name") == metalSchema,
              let time = data.index("timestamp"), let pid = data.index("pid"), let process = data.index("process"),
              let surface = data.index("surface-id"), let type = data.index("access-type"),
              let width = data.index("width"), let height = data.index("height") else { throw incompatible }
        let last = max(time, pid, process, surface, type, width, height)
        let processName = "\(target.executable) (\(target.pid))"
        var matching = [UInt64: [Access]]()
        for (i, row) in data.rows.enumerated() {
            if i % 512 == 0 { try Task.checkCancellation() }
            let fields = try data.fields(row)
            guard fields.count > last, fields[pid].stringValue == String(target.pid),
                  fields[process].attr("fmt") == processName, fields[type].stringValue == "1",
                  let stamp = fields[time].stringValue.flatMap(Int64.init), stamp >= 0,
                  let id = fields[surface].stringValue.flatMap(UInt64.init), id > 0,
                  let w = fields[width].stringValue.flatMap(Int.init), let h = fields[height].stringValue.flatMap(Int.init),
                  let size = GameResolution.Pixels(width: w, height: h) else { continue }
            matching[id, default: []].append(Access(time: stamp, size: size))
        }
        return matching.mapValues { $0.sorted { $0.time < $1.time } }
    }

    // A direct-display narrative names both the display surface and the
    // app's IOSurface. Only the latter can identify the submitted Metal image.
    private static func output(_ text: String, marker: String, start: Int64, latency: Int64,
                               accesses: [UInt64: [Access]]) -> GameResolution.Pixels? {
        guard latency > 0, latency <= start, text.hasSuffix(")"),
              let frame = text.range(of: marker + "Frame "),
              let token = text.range(of: ":Surface ", range: frame.upperBound..<text.endIndex),
              Int(text[frame.upperBound..<token.lowerBound]) != nil,
              let surface = UInt64(text[token.upperBound...].dropLast()),
              let candidates = accesses[surface] else { return nil }
        let earliest = start - latency
        var low = 0, high = candidates.count
        while low < high {
            let mid = (low + high) / 2
            if candidates[mid].time < earliest { low = mid + 1 } else { high = mid }
        }
        guard low < candidates.count, candidates[low].time <= start,
              low + 1 == candidates.count || candidates[low + 1].time > start else { return nil }
        return candidates[low].size
    }

    static func parse(_ xmlData: Data, table: Table, target: Target, metal: Data? = nil) throws -> Report {
        let data = try rows(xmlData, index: table.index)
        var accesses = [UInt64: [Access]]()
        if let metal, let index = table.metalIndex {
            accesses = (try? self.accesses(metal, index: index, target: target)) ?? [:]
        }
        let direct = data.index("direct-to-display"), latency = data.index("cpu-to-display-latency")
        var sizes = [GameResolution.Pixels: Int]()
        var times: [Int64] = [], previous: (start: Int64, end: Int64)?
        var duration = 0.0, weighted = 0.0, count = 0, excluded = 0
        let marker = ", \(target.executable) (\(target.pid)):"
        for (i, row) in data.rows.enumerated() {
            if i % 512 == 0 { try Task.checkCancellation() }
            let fields = try data.fields(row)
            guard fields.count >= 3, fields[0].name == "start-time", fields[1].name == "duration",
                  let t = fields[0].stringValue.flatMap(Int64.init), t >= 0,
                  let span = fields[1].stringValue.flatMap(Int64.init), span >= 0, span <= Int64.max - t else {
                throw incompatible
            }
            switch table.kind {
            case .game:
                guard let event = fields.first(where: { $0.name == "display-event-name" }),
                      event.stringValue == "Display" else { continue }
                guard let text = fields.first(where: { $0.name == "narrative" })?.attr("fmt"),
                      text.contains(marker), span > 0 else { previous = nil; continue }
                if !accesses.isEmpty, let direct, let latency, fields.count > max(direct, latency),
                   fields[direct].stringValue == "1", let delay = fields[latency].stringValue.flatMap(Int64.init),
                   let size = output(text, marker: marker, start: t, latency: delay, accesses: accesses) {
                    sizes[size, default: 0] += 1
                }
                if let p = previous {
                    if t > p.start && t == p.end { times.append(t - p.start) }
                    else { excluded += 1 }
                }
                previous = (t, t + span)
            case .power:
                guard fields[2].name == "percent-per-hour", let v = fields[2].stringValue.flatMap(Double.init),
                      v.isFinite, v > 0, span > 0 else { excluded += 1; continue }
                guard previous.map({ t >= $0.end }) ?? true else { throw incompatible }
                previous = (t, t + span)
                duration += Double(span) / 1e9
                weighted += v * Double(span) / 1e9
                count += 1
            }
        }
        switch table.kind {
        case .game:
            guard let low = LowVerification.sortedLow(times) else {
                throw CommandError.failed("游戏进程的连续显示间隔不足 100 个，未计算 1% Low。")
            }
            var outputs: [Output] = []
            for (size, count) in sizes where count >= 3 {
                outputs.append(Output(size: size, frames: count))
            }
            outputs.sort { a, b in
                if a.frames != b.frames { return a.frames > b.frames }
                return a.size.label < b.size.label
            }
            return Report(kind: .game, started: table.started, pid: target.pid, count: times.count,
                          lowFPS: low, intervalsNS: times, excluded: excluded, outputs: outputs.isEmpty ? nil : outputs)
        case .power:
            guard duration > 0, weighted.isFinite else { throw incompatible }
            return Report(kind: .power, started: table.started, pid: target.pid, count: count,
                          percentPerHour: weighted / duration, coveredSeconds: duration, excluded: excluded)
        }
    }
}

private extension XMLElement {
    func attr(_ name: String) -> String? { attribute(forName: name)?.stringValue }
}
