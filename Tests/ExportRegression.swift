import Foundation
import XPinCore

extension Regression {
    struct Workbook {
        var cells = [String: String]()
        var styles = [String: String]()
        var sheets: [String] = []
        var filter: String?, freeze: String?
        var groupedColumns = 0

        init(_ path: URL, sheet: Int = 1) async throws {
            let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
            _ = try await Subprocess.run(unzip, ["-tqq", path.path], timeout: 5)
            let entries = try await Subprocess.run(unzip, ["-Z1", path.path], timeout: 5)
            for part in entries.split(separator: "\n").map(String.init) where !part.hasSuffix("/") {
                // Excel packages include a literal [Content_Types].xml.
                let file = part.replacingOccurrences(of: "[", with: "\\[")
                let text = try await Subprocess.run(unzip, ["-p", path.path, file], timeout: 5)
                let xml = try XMLDocument(xmlString: text, options: .nodeLoadExternalEntitiesNever)
                if part == "xl/workbook.xml" {
                    for case let sheet as XMLElement in try xml.nodes(forXPath: "//*[local-name()='sheet']") {
                        if let name = sheet.attribute(forName: "name")?.stringValue { sheets.append(name) }
                    }
                }
                if part != "xl/worksheets/sheet\(sheet).xml" { continue }
                freeze = try xml.nodes(forXPath: "//*[local-name()='pane']/@topLeftCell").first?.stringValue
                filter = try xml.nodes(forXPath: "//*[local-name()='autoFilter']/@ref").first?.stringValue
                groupedColumns = try xml.nodes(forXPath: "//*[local-name()='col'][@hidden='1' and @outlineLevel='1']").count
                for case let cell as XMLElement in try xml.nodes(forXPath: "//*[local-name()='c']") {
                    if let key = cell.attribute(forName: "r")?.stringValue {
                        cells[key] = cell.stringValue
                        styles[key] = cell.attribute(forName: "s")?.stringValue
                    }
                }
            }
        }

        func number(_ ref: String) -> Double? { cells[ref].flatMap(Double.init) }
        func value(_ label: String, row: Int) -> String? {
            guard let header = cells.first(where: { $0.value == label && $0.key.hasSuffix("5") })?.key else { return nil }
            return cells[String(header.prefix(while: \.isLetter)) + String(row)]
        }
        func metric(_ label: String, row: Int) -> Double? { value(label, row: row).flatMap(Double.init) }
    }

    static func exportFilenames() throws {
        let start = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 12, day: 30, hour: 13, minute: 48, second: 15))!
        func name(_ platform: String, _ device: String, _ code: String, _ system: String,
                  app: String = "王者荣耀", format: FrameExport = .full) -> String {
            let recording = SampleRecording(platform: platform, device: device, deviceModel: code, osVersion: system,
                                            application: app, appVersion: "", bundleID: "com.example.game",
                                            startedAt: start, samples: [])
            return SampleExcelExporter.suggestedFilename(for: recording, format: format)
        }

        for format in [FrameExport.report, .full, .legacy] {
            let file = name("Android", " 一加 15 ", "PLK110", "Android 16 (A/B)", format: format)
            try require(file == "XPinPerfTest-Android-一加 15-Android 16 (A-B)-王者荣耀-20261230-134815.xlsx",
                        "Excel filename must include the marketing name and safe OS build: \(file)")
        }
        let apple = name("iPhone", "个人手机", "iPhone99,1", "iOS 27.3")
        try require(apple == "XPinPerfTest-iPhone-iPhone99,1-iOS 27.3-王者荣耀-20261230-134815.xlsx",
                    "unknown Apple model must fall back to its code, not the owner's name")
        let phone = TestDevice(id: "usb", state: "device", model: "iPhone16,1", platform: .iPhone)
        let known = name("iPhone", "个人手机", "iPhone16,1", "iOS 18.5")
        try require(known.contains("-\(phone.modelName)-iOS 18.5-"), "use the local Apple model catalog")
        let fallback = name("Harmony", "Harmony", "DEV:01", "", app: "  ")
        try require(fallback == "XPinPerfTest-Harmony-DEV-01-com.example.game-20261230-134815.xlsx",
                    "missing device name, OS and app must use safe fallbacks")
        let harmony = name("Harmony", "华为 测试机", "DEV-01", "HarmonyOS 7.0.0")
        try require(harmony.contains("-Harmony-华为 测试机-HarmonyOS 7.0.0-"), "preserve the HarmonyOS version")
        let partial = name("Android", "unknown", "Android", "Android 16")
        try require(partial.contains("-Android-Android 16-王者荣耀-"), "skip placeholder device names and codes")
        let older = name("Android", "", "", "", app: "应用\n测试")
        try require(older == "XPinPerfTest-Android-应用-测试-20261230-134815.xlsx", "legacy recording filename")
        let csv = name("Android", "一加 15", "PLK110", "Android 16", format: .csv)
        try require(csv == "XPinPerfTest-Android-王者荣耀-20261230-134815.csv", "keep the frame CSV naming scheme")
        let long = name("Android", "一加 15", "PLK110", "Android 16 " + String(repeating: "固件", count: 100))
        try require(long.utf8.count <= 255 && long.hasPrefix("XPinPerfTest-Android-一加 15-Android 16 ") &&
                    long.hasSuffix("-王者荣耀-20261230-134815.xlsx"), "long firmware build truncated the app or timestamp")
        print("PASS: Excel filenames with model, OS, timestamp and CSV compatibility")
    }

    static func workbooks(_ work: URL) async throws {
        try exportFilenames()
        try await nativeWorkbooks(work)
        try await thermalWorkbooks(work)
        let read = try AnalysisImport.read(work.appendingPathComponent("edited.xlsx"), kind: .performance)
        try require(read.traces[.power]?.first?.value == 2.468 && read.traces[.power]?[2].link == .gap,
                    "analysis must not rescale dual-cell readings or bridge a cut")
        let legacy = try AnalysisImport.read(work.appendingPathComponent("report.xlsx"), kind: .performance)
        try require(AnalysisSummary(legacy).low == 48 && AnalysisSummary(legacy, range: 0...0.5).low == nil,
                    "legacy cumulative Low is only valid for the complete report")
        let hp = try AnalysisImport.read(work.appendingPathComponent("harmony.xlsx"), kind: .performance)
        try require(hp.title == "华为 测试机" && hp.traces[.fps]?.first?.value == 120, "Harmony import")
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

    static func nativeWorkbooks(_ work: URL) async throws {
        var timeline = RecordingTimeline(dualCell: true)
        var units = BatteryUnits()
        let power = Sampler.parsePower("status: 3\nvoltage: 4000\nXPIN_CURRENT=-1250000", temperature: false, units: &units)
        let hw = AndroidHardware(coreUsage: [0: 0, 5: 75], coreMHz: [0: 1000, 5: 2000],
                                 appCPU: 25, rssMiB: 671, gpuUsage: 56, gpuMHz: 812, gpuCelsius: 39)
        for i in 0...7 {
            let p = i == 2 ? Reading(detail: "充电中", batteryFlowWatts: 2) : power
            let row = Sample(id: i, seconds: Double(i) * 1.2, fps: Reading(value: i == 6 ? 0 : 50, detail: ""),
                             fpsRevision: 0, cpu: .disabled, power: p, frameIntervalsNS: Array(repeating: 20_000_000, count: 50),
                             cpuRequested: false, temperatureRequested: false,
                             gameOutput: i == 0 ? nil : GameResolution.Pixels(width: 1920, height: 1080),
                             gameDisplay: GameResolution.Pixels(width: 2560, height: 1440), hardware: i == 0 ? nil : hw)
            timeline.append(row)
        }
        timeline.apply(.delete(4.7...4.9))
        let rec = SampleRecording(platform: "Android", device: "A&B", deviceModel: "Demo", osVersion: "Android 16",
                                  application: "游戏<测试>", appVersion: "1.1", bundleID: "org.app", startedAt: Date(),
                                  samples: timeline.visible, dualCell: true, removedCount: timeline.removedCount,
                                  originals: timeline.originals)
        let path = work.appendingPathComponent("native.xlsx")
        try FrameExport.report.write(rec, to: path)
        let overview = try await Workbook(path)
        let data = try await Workbook(path, sheet: 2)
        try require(overview.sheets == ["概览", "采样明细"] && overview.number("D6") == 50 && overview.number("F6") == 10 &&
                    data.freeze == "C6" && data.filter?.hasPrefix("B5:") == true && data.groupedColumns == 4 &&
                    !data.cells.values.contains("整机 CPU [%]") && !data.cells.values.contains("电池温度 [℃]") &&
                    !data.cells.values.contains("CPU 1 频率 [MHz]"), "compact report, Low, sparse columns, filters and groups")
        try require(data.value("图层输出尺寸 [px]", row: 6) == nil && data.value("图层输出尺寸 [px]", row: 7) == "1920 × 1080" &&
                    data.value("显示尺寸 [px]", row: 6) == "2560 × 1440", "measured output and display sizes, no backfill")
        try require(data.metric("主进程 CPU [%]", row: 6) == nil && data.metric("主进程 CPU [%]", row: 7) == 25 &&
                    data.metric("CPU 0 占用 [%]", row: 7) == 0 && data.metric("CPU 5 频率 [MHz]", row: 7) == 2000 &&
                    data.metric("放电电流 [mA]", row: 7) == 1250 && data.metric("电池电压 [V]", row: 7) == 4 &&
                    data.metric("整机功耗 [W]", row: 7) == 10 && data.metric("每帧能耗 [mJ/帧]", row: 7) == 200 &&
                    data.value("整机功耗 [W]", row: 8) == nil && data.value("放电电流 [mA]", row: 8) == nil &&
                    data.metric("帧率 [FPS]", row: 11) == 0 && data.value("每帧能耗 [mJ/帧]", row: 11) == nil,
                    "zero vs missing, charge, unmodified current, voltage and corrected energy")
        // 0–1, 5–6 and 6–7 are the only continuous pairs. Never integrate across a cut or external power.
        let cumulative = data.metric("累计耗电 [mWh]", row: 12) ?? -1
        try require(abs(cumulative - 10) < 1e-9 && data.value("累计耗电 [mWh]", row: 8) == nil &&
                    data.value("累计耗电 [mWh]", row: 10) == nil, "trapezoidal integration crossed a gap")
        let original = try await rec.analysisRun(displayName: "A&B")
        let compact = try AnalysisImport.read(path, kind: .performance)
        let summary = AnalysisSummary(compact)
        try require(compact.title == "A&B" && compact.detail.contains("游戏<测试>") &&
                    compact.notes.contains("已剪辑") && compact.notes.contains("文件已按双电芯修正") &&
                    compact.frames.isEmpty && summary.low == 50 && AnalysisSummary(compact, range: 0...1.2).low == nil &&
                    abs((summary.stats[.power]?.wattHours ?? -1) - 0.01) < 1e-9 &&
                    summary.efficiency?.millijoulesPerFrame == 240 && overview.number("H6") == 240 &&
                    compact.traces[.gpuLoad]?.first?.value == 56 && compact.traces[.appRSS]?.count == 6,
                    "native report import, editing, coverage and complete-record-only Low")
        try require(original.traces.keys == compact.traces.keys, "native export dropped analysis metrics")
        for (key, trace) in original.traces {
            let copy = compact.traces[key] ?? []
            try require(copy.count == trace.count && zip(trace, copy).allSatisfy {
                $0.time == $1.time && $0.value == $1.value && $0.link == $1.link
            }, "native import differs from live trace \(key)")
        }
        let powerOnly = SampleRecording(platform: "iPhone", device: "Phone", deviceModel: "", osVersion: "",
                                        application: "Game", appVersion: "", bundleID: "", startedAt: Date(),
                                        samples: [Sample(id: 0, seconds: 0, fps: .disabled, fpsRevision: 0, cpu: .disabled,
                                                         power: Reading(value: 3.2, detail: "", appleBattery:
                                                            AppleBattery(currentMA: -800, voltageMV: 4000, capacityMAH: nil)))])
        try FrameExport.full.write(powerOnly, to: path)
        let isolated = try await Workbook(path, sheet: 2)
        let imported = try AnalysisImport.read(path, kind: .performance)
        try require(isolated.sheets == ["概览","采样明细","采集诊断"] && imported.traces[.batteryVoltage]?.first?.value == 4 &&
                    imported.traces[.batteryCurrent]?.first?.value == 800 && imported.traces[.fps] == nil &&
                    !isolated.cells.values.contains("累计耗电 [mWh]") && !isolated.cells.values.contains("每帧能耗 [mJ/帧]"),
                    "no empty frame sheet, energy or synthetic FPS for single reading")
        print("PASS two-sheet report, optional columns, discharging and energy, coverage, exact sample reimport")
    }

    static func thermalWorkbooks(_ work: URL) async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let store = try RecordingStore(directory: work.appendingPathComponent("thermal-history"))
        let regions = ["主板 & 镜头", "背面<右>"]
        let peaks: [[Double]?] = [[33.15, 40.5], [89.95, 72.15], nil, [-5.25, 42.35], [32.5, 41.25]]
        var timeline = RecordingTimeline(dualCell: true)
        for (i, values) in peaks.enumerated() {
            let row = Sample(id: i, seconds: Double(i), fps: Reading(value: 60, detail: ""), fpsRevision: 0,
                             cpu: .disabled, power: Reading(value: 1.25, detail: ""),
                             capturedAt: start.addingTimeInterval(Double(i)), batteryCelsius: 28,
                             thermalPeaks: values)
            timeline.append(row)
        }
        timeline.apply(.delete(1...1))
        let metadata = RecordingMetadata(platform: "Android", device: "测试机", application: "测试应用",
                                         startedAt: start, thermalRegionNames: regions, thermalDeviceName: "测试机 #2")
        let header = RecordingHeader(id: UUID(), metadata: metadata, platform: .android, transport: "Wi-Fi",
                                     date: start, duration: 3, state: timeline.exportState,
                                     edits: timeline.edits, exported: nil)
        store.save(header, samples: timeline.originals) { _ in }
        store.flush()
        guard let saved = try store.headers().first else { throw Failed("temperature checkpoint missing") }
        let record = Monitor.restored(saved)
        record.store = store
        try require(record.recordedThermalDeviceName == "测试机 #2", "thermal replay lost the original phone label")
        for format in [FrameExport.report, .full, .legacy] {
            let path = work.appendingPathComponent("temperature-\(format).xlsx")
            await record.export(format: format) { _ in path }
            let book = try await Workbook(path)
            if format != .legacy {
                let samples = try await Workbook(path, sheet: 2)
                let first = "温枪 · 主板 & 镜头 最高温[℃]", second = "温枪 · 背面<右> 最高温[℃]"
                try require(samples.metric(first, row: 6) == 33.15 && samples.metric(second, row: 6) == 40.5 &&
                            samples.value(first, row: 7) == nil && samples.value(second, row: 7) == nil &&
                            samples.metric(first, row: 8) == -5.25 && samples.metric(second, row: 8) == 42.35 &&
                            samples.metric(first, row: 9) == 32.5 && samples.metric(second, row: 9) == 41.25 &&
                            samples.metric("电池温度 [℃]", row: 7) == 28 && samples.metric("整机功耗 [W]", row: 7) == 2.5 &&
                            samples.metric("测试用时 [s]", row: 7) == 1 && samples.metric("帧率 [FPS]", row: 7) == 60 &&
                            samples.value("采样标记", row: 7)?.contains("剪辑接点") == true, "native temperature, cut and multiplier")
                for (label, maximum) in [(first, 33.15), (second, 42.35)] {
                    let row = book.cells.first { $0.value == label }?.key.dropFirst() ?? ""
                    try require(book.number("F" + row) == maximum, "temperature maximum includes deleted sample")
                }
                continue
            }
            try require(book.cells["BD12"] == "Voltage1[mV]" && book.cells["BE12"] == "温枪 · 主板 & 镜头 最高温[℃]" &&
                        book.cells["BF12"] == "温枪 · 背面<右> 最高温[℃]" && book.cells["BG12"] == nil &&
                        book.cells["BE18"] == book.cells["BE12"] && book.cells["BF18"] == book.cells["BF12"],
                        "temperature columns must be the final pair in both Excel headers")
            try require(book.number("B14") == 1000 && book.number("C14") == 1_700_000_002_000 &&
                        book.number("G14") == 60 && book.number("AX14") == 2500 &&
                        book.number("AU14") == nil,
                        "thermal export changed FPS, battery temperature, correction or original clocks")
            try require(book.number("BE13") == 33.15 && book.number("BF13") == 40.5 &&
                        book.cells["BE14"] == nil && book.cells["BF14"] == nil &&
                        book.number("BE15") == -5.25 && book.number("BF15") == 42.35 &&
                        book.number("BE16") == 32.5 && book.number("BF16") == 41.25 &&
                        book.number("BE20") == 33.15 && book.number("BF20") == 42.35,
                        "thermal peaks moved across a cut, filled a gap or included a deleted maximum")
        }
        await record.undoDeletion()
        record.dualCell = false
        let restored = record.exportRecording
        try require(restored.samples.map(\.thermalPeaks) == peaks && restored.thermalRegionNames == regions &&
                    SampleExcelExporter.columnWidths(for: restored).count == 58,
                    "undo or changing power lost the original temperature columns")
        let plain = SampleRecording(platform: "Android", device: "测试机", deviceModel: "", osVersion: "",
                                    application: "测试应用", appVersion: "", bundleID: "", startedAt: start, samples: [])
        try require(try SampleExcelExporter.sheetRows(for: plain)[11].count == 56 &&
                    SampleExcelExporter.columnWidths(for: plain).count == 56, "unbound recording inherited temperature fields")
        print("PASS: region peaks across all Excel formats, gaps, cuts, undo and saved history")
    }
}

extension Regression {
    static func frameAnalytics(_ work: URL) async throws {
        func sample(_ i: Int, _ ms: [Int64]) -> Sample {
            Sample(id: i, seconds: Double(i), fps: Reading(value: 60, detail: ""), fpsRevision: 0,
                   cpu: Reading(value: Double(20 + i), detail: ""), frameIntervalsNS: ms.map { $0 * 1_000_000 })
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
        let roundtrip = try AnalysisImport.read(path, kind: .performance)
        try require(roundtrip.frames.count == 9 && roundtrip.frames.last?.milliseconds == 125 &&
                    roundtrip.frames.last?.time == 2 && AnalysisSummary(roundtrip).low == nil, "read all frame pages")
        let workbook = try await Workbook(path, sheet: 2)
        try require(workbook.sheets == ["概览","采样明细","采集诊断","逐帧","逐帧_2","逐帧_3"] &&
                    workbook.metric("Jank [次]", row: 8) == 2 && workbook.metric("BigJank [次]", row: 8) == 1 &&
                    workbook.value("Jank [次]", row: 6) == nil && workbook.metric("Jank [次]", row: 7) == 0,
                    "Excel event counts, unjudged warmup and page names")
        let page = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-p",path.path,"xl/worksheets/sheet6.xml"], timeout: 5)
        try require(page.contains("B3") && page.contains(">125.0<"), "frame worksheet pagination")
        let csv = work.appendingPathComponent("frames.csv")
        try FrameExport.csv.write(record(t), to: csv)
        let frameOnly = try AnalysisImport.read(csv, kind: .performance)
        try require(frameOnly.frames.count == 9 && frameOnly.traces.isEmpty, "frame CSV without synthetic FPS")
        for platform in ["Android", "iPhone", "Harmony"] {
            var native = RecordingTimeline(dualCell: true)
            for n in 0..<5 {
                var s = sample(n, Array(repeating: n < 2 ? 10 : 20, count: 100))
                s.power = Reading(value: 1.25, detail: "")
                if n == 2 { s.wirelessGap = true }
                native.append(s)
            }
            var r = record(native)
            r = SampleRecording(platform: platform, device: r.device, deviceModel: "", osVersion: "", application: r.application,
                                appVersion: "", bundleID: "", startedAt: r.startedAt, samples: r.samples,
                                dualCell: true, originals: r.originals)
            let run = try await r.analysisRun(displayName: platform)
            let left = AnalysisSummary(run, range: 0...1), right = AnalysisSummary(run, range: 3...4)
            try require(left.low == 100 && right.low == 50 && AnalysisSummary(run).frameCount == 400, "interval Low \(platform)")
            try require(AnalysisSummary(run).stats[.power]?.average == 2.5 && run.traces[.fps]?[2].link == .gap,
                        "native double cell and wireless gap \(platform)")
        }
        var phone = RecordingTimeline()
        for i in 0...6 {
            var s = sample(i, [16])
            s.powerUpdatedAt = UInt64(100 + (i / 3) * 3)
            s.power = i % 3 == 0 ? Reading(value: 1 + Double(i), detail: "电池放电") :
                Reading(value: i == 5 ? 4 : nil, detail: i == 4 ? "连接中断" : "电池未刷新")
            phone.append(s)
        }
        let snapshot = record(phone)
        let original = try await snapshot.analysisRun(displayName: "iPhone")
        let phoneFile = work.appendingPathComponent("power-clock.xlsx")
        try FrameExport.full.write(snapshot, to: phoneFile)
        let imported = try AnalysisImport.read(phoneFile, kind: .performance)
        let compact = work.appendingPathComponent("power-clock-report.xlsx")
        try FrameExport.report.write(snapshot, to: compact)
        let reduced = try AnalysisImport.read(compact, kind: .performance)
        for run in [original, imported, reduced] {
            try require(AnalysisMetric.cpu.rawValue == "整机 CPU" && run.traces[.appCPU] == nil &&
                        run.traces[.cpu]?.map(\.value) == [20,21,22,23,24,25,26],
                        "native and complete Excel analysis must preserve total CPU without inferring app CPU")
            try require(run.traces[.power]?.map(\.value) == [1,4,7] &&
                        run.traces[.power]?.map(\.link) == [.gap,.refresh,.gap] &&
                        AnalysisSummary(run).stats[.power]?.wattHours == nil,
                        "battery refresh clock, stale snapshots and real gap in analysis")
        }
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
