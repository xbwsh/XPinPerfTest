import Foundation

extension Regression {
    struct Workbook {
        var cells = [String: String]()
        var styles = [String: String]()

        init(_ path: URL) async throws {
            let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
            _ = try await Subprocess.run(unzip, ["-tqq", path.path], timeout: 5)
            let entries = try await Subprocess.run(unzip, ["-Z1", path.path], timeout: 5)
            for part in entries.split(separator: "\n").map(String.init) where !part.hasSuffix("/") {
                // Excel packages include a literal [Content_Types].xml.
                let file = part.replacingOccurrences(of: "[", with: "\\[")
                let text = try await Subprocess.run(unzip, ["-p", path.path, file], timeout: 5)
                let xml = try XMLDocument(xmlString: text, options: .nodeLoadExternalEntitiesNever)
                if part != "xl/worksheets/sheet1.xml" { continue }
                for case let cell as XMLElement in try xml.nodes(forXPath: "//*[local-name()='c']") {
                    if let key = cell.attribute(forName: "r")?.stringValue {
                        cells[key] = cell.stringValue
                        styles[key] = cell.attribute(forName: "s")?.stringValue
                    }
                }
            }
        }

        func number(_ ref: String) -> Double? { cells[ref].flatMap(Double.init) }
    }

    static func workbooks(_ work: URL) async throws {
        let raw = try await Workbook(work.appendingPathComponent("report.xlsx"))
        try require(
            raw.cells["B1"] == "A&B 游戏" && raw.cells["G1"]?.hasPrefix("XPinPerfTest") == true
                && raw.cells["D1"] == "com.example.my-game", "Excel metadata and escaping")
        try require(raw.number("C13") == 1_700_000_000_000 && raw.number("B14") == 1000, "Excel clocks")
        try require(raw.number("AX13") == 2300 && raw.cells["AX14"] == nil, "Excel power units and gaps")
        try require(
            ["J9", "I13", "I14"].allSatisfy { raw.number($0) == 48 } && raw.cells["G14"] == nil
                && raw.number("Q14") == 16, "Excel missing FPS and cumulative Low")
        try require(raw.number("A9") == 60 && raw.number("G13") == 60 && raw.cells["A16"] == "Summary", "Excel summary")
        let edited = try await Workbook(work.appendingPathComponent("edited.xlsx"))
        try require(
            edited.cells["F13"] == "双电芯 ×2 · 已删除 2 条采样" && edited.cells["F15"] == "剪辑接点"
                && edited.cells["AX13"] == "2468.00", "Excel edited annotations")
        try require(["AX13", "AG9", "AX19", "AX20"].allSatisfy { edited.styles[$0] == "2" }, "Excel power precision")
        try require(
            edited.number("A15") == 3 && edited.number("B15") == 2000 && edited.number("C15") == 1_700_000_004_000,
            "Excel splice times")
        try require(
            ["A9", "J9", "I15"].allSatisfy { edited.number($0) == 60 } && edited.cells["I14"] == nil, "Excel edited FPS"
        )
        try require(
            ["AG9", "AX13", "AX20"].allSatisfy { edited.number($0) == 2468 } && edited.cells["AX16"] == nil
                && edited.cells["A18"] == "Summary" && edited.number("Q19") == 24, "Excel edited power")
        let harmony = try await Workbook(work.appendingPathComponent("harmony.xlsx"))
        try require(
            harmony.cells["B1"] == "示例游戏" && harmony.cells["C1"] == "1.2.3"
                && harmony.cells["D1"] == "com.example.game.hw", "Harmony Excel app")
        try require(
            harmony.cells["A5"] == "华为 测试机" && harmony.cells["B5"] == "DEV-01"
                && harmony.cells["C5"]?.contains("HarmonyOS 7.0.0") == true, "Harmony Excel device")
        try require(
            harmony.cells["G13"] == nil && harmony.cells["Q13"] == nil
                && ["G14", "A9", "J9"].allSatisfy { harmony.number($0) == 120 }, "Harmony Excel FPS")
        try require(
            harmony.number("Q14") == 40 && harmony.number("AX13") == 4400 && harmony.number("AG9") == 4400,
            "Harmony Excel power")
        print("PASS: Excel app metadata, clocks, actual frames, 1% Low, CPU, discharge, edit and precision")
    }
}

extension Regression {
    static func frameAnalytics(_ work: URL) async throws {
        func sample(_ i: Int, _ ms: [Int64]) -> Sample {
            Sample(id: i, seconds: Double(i), fps: Reading(value: 60, detail: ""), fpsRevision: 0,
                   cpu: Reading(value: 0, detail: ""), frameIntervalsNS: ms.map { $0 * 1_000_000 })
        }
        func record(_ t: RecordingTimeline) -> SampleRecording {
            SampleRecording(platform: "Android", device: "Test", deviceModel: "", osVersion: "", application: "Test",
                            appVersion: "", bundleID: "", startedAt: Date(), samples: t.visible, originals: t.originals)
        }
        var t = RecordingTimeline()
        t.append(sample(0, [16,16,16]))
        t.append(sample(1, [16]))
        t.append(sample(2, [130,16,16,16,125]))
        let full = FrameStatistics(record(t))
        try require(full.quality[.frames]?.valid == 3 && full.quality[.frames]?.percent == 100, "coverage uses originals")
        try require(full.jank == 2 && full.big == 1 && full.stable == 100 && full.low == nil, "strict thresholds")
        try require(FrameStatistics(record(t), range: 2...2).big == 1, "selection keeps previous baseline")
        t.apply(.delete(1...1))
        try require(FrameStatistics(record(t)).big == 0 && t.visible.last?.jankCount == 1, "cut resets baseline")
        t.apply(.undo)
        try require(FrameStatistics(record(t)).big == 1, "undo restores continuity")
        let path = work.appendingPathComponent("frames.xlsx")
        try FrameExport.full.write(record(t), to: path, pageSize: 4)
        let workbook = try await Workbook(path)
        try require(workbook.number("L15") == 2 && workbook.number("M15") == 1, "Excel events")
        let page = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-p",path.path,"xl/worksheets/sheet6.xml"], timeout: 5)
        try require(page.contains("B3") && page.contains(">125.0<"), "frame worksheet pagination")
        let csv = work.appendingPathComponent("frames.csv")
        try FrameExport.csv.write(record(t), to: csv)
        let lines = try String(contentsOf: csv, encoding: .utf8).split(whereSeparator: \.isNewline)
        try require(lines.count == 10 && lines[1].hasPrefix(",16.0"), "legacy timing left blank")
        var a = AndroidFrameBatch()
        a.add([1],layer: "app")
        a.add([1,17,33,49],layer: "app")
        a.add([200,330],layer: "app")
        let read = a.take()
        try require(read.info?.breaks == [3] && read.info?.ends == [17,33,49,330], "Android gap offset")
        var w = FrameWindow()
        _ = w.add([1],layer: "app")
        _ = w.add([1,2,4_000_000_000,4_100_000_000],layer: "app")
        try require(w.info.breaks == [1], "Harmony filtered stall must break")
        var gap = sample(0,[16,16,16,130])
        gap.batchInfo = FrameBatchInfo(source: "CoreProfile", ends: [16000000,32000000,48000000,300000000], breaks: [3], lost: 1)
        t.clear()
        t.append(gap)
        try require(FrameStatistics(record(t)).jank == 0, "intra-batch baseline reset")
        var q = MetricCoverage()
        var cached = sample(0,[])
        cached.power = Reading(value: 0, detail: "")
        cached.powerSequence = 3
        q.add(cached, previous: nil, metric: .power, target: 60)
        var second = cached
        second.seconds = 1
        q.add(second, previous: cached, metric: .power, target: 60)
        try require(q.valid == 2 && q.updates == 1 && q.percent == 100, "zero power and cached measurement")
        var disconnected = second
        disconnected.seconds = 5
        disconnected.wirelessGap = true
        q.add(disconnected, previous: second, metric: .power, target: 60)
        try require(!q.eligible && q.maxGap == 4 && q.percent == 20, "quality gap distinct from zero")
        let bridge = try JSONDecoder().decode(IOSBridge.Event.self, from: Data(#"{"batchVersion":2,"gameIntervalsNS":[123],"frameEndsNS":[456],"frameCuts":[]}"#.utf8))
        try require(FrameBatchInfo.ios(bridge) == nil && bridge.gameIntervalsNS == [123], "future metadata fallback")
        let encoded = try JSONEncoder().encode(gap)
        let decoded = try JSONDecoder().decode(Sample.self, from: encoded)
        try require(decoded.batchInfo?.breaks == [3], "metadata roundtrip")
        for n in [999,1000,1001] {
            t.clear()
            t.append(sample(0,Array(repeating: 10,count: n-1) + [30]))
            let stats = FrameStatistics(record(t))
            try require(n == 999 ? stats.low == nil : stats.low == (n == 1000 ? 1000.0/30 : 50), "tail rounding")
        }
        if let fixture = ProcessInfo.processInfo.environment["XPIN_FRAME_FIXTURE"] {
            let values = try String(contentsOfFile: fixture, encoding: .utf8).split(whereSeparator: \.isNewline).compactMap { Int64($0) }
            t.clear()
            for i in stride(from: 0, to: values.count, by: 60) {
                var row = sample(i/60,[])
                row.frameIntervalsNS = Array(values[i..<min(i+60,values.count)])
                t.append(row)
            }
            let stats = FrameStatistics(record(t))
            try require(stats.intervals.count == 132463 && stats.jank == 5 && stats.big == 1 &&
                        stats.percentile(0.99) == 33.32 && abs((stats.low ?? 0)-23.76) < 0.005 &&
                        abs((t.visible.cumulativeLow?.value ?? 0)-29.23) < 0.005, "reference replay")
            try FrameExport.full.write(record(t), to: URL(fileURLWithPath: fixture + ".xlsx"))
            print("PASS 132463 frame replay + full workbook")
        }
        print("PASS frame analytics, segment gaps, quality, selection, edit, CSV, split workbook")
    }
}
