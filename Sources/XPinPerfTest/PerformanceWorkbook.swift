import Foundation
import XPinCore

/// Compact and detailed Excel share exactly the same visible measurements.
struct PerformanceWorkbook {
    typealias Cell = ReportSheet.Cell
    typealias Style = ReportSheet.Style
    typealias R = PerformanceReport

    struct Series {
        let title: String
        let style: Style
        var values: [Double?] = []
        var stats = MetricSummary()
        var first: Double?, last: Double?

        init(_ title: String, _ style: Style = .decimal) {
            self.title = title
            self.style = style
        }

        mutating func append(_ raw: Double?) {
            let value = raw.flatMap { $0.isFinite ? $0 : nil }
            values.append(value)
            stats.append(value)
            if let value {
                if first == nil { first = value }
                last = value
            }
        }
    }

    let rec: SampleRecording
    let frames: FrameStatistics
    let target: Double
    private var measured = R.metrics.map { Series(R.header($0), $0 == .power || $0 == .batteryVoltage ? .precise : .decimal) }
    private var thermals: [Series] = []
    private var energy = Series("累计耗电 [mWh]", .precise)
    private var notes: [String] = []
    private var loadIDs = Set<Int>(), clockIDs = Set<Int>()
    private var joules = 0.0, covered = 0.0
    private var efficiency = FrameEfficiency()
    private var hardwareRequested = 0
    private var hasTime = false, hasOutput = false, hasDisplay = false

    init(_ recording: SampleRecording, target: Double) throws {
        self.rec = recording
        self.target = target
        frames = FrameStatistics(recording, target: target)
        try Task.checkCancellation()
        let restored = try recording.legacyPeaks()
        thermals = recording.temperatureColumns.map { Series($0) }
        var power = AnalysisTrace(.power)
        try recording.forEachPoint { point in
            let sample = point.sample
            for i in R.metrics.indices { measured[i].append(point[R.metrics[i]]) }
            if let hw = point.hardware {
                hardwareRequested += 1
                loadIDs.formUnion(hw.coreUsage.keys)
                clockIDs.formUnion(hw.coreMHz.keys)
            }
            efficiency.add(fps: point[.fps], power: point.watts)
            let prior = power.points.last
            R.append(point.watts, to: &power, at: sample.seconds, marks: point.marks)
            if let prior, let end = power.points.last, end.time > prior.time, end.link == .continuous {
                let dt = end.time - prior.time
                joules += dt * (end.value + prior.value) / 2
                covered += dt
                energy.append(joules / 3.6)
            } else {
                energy.append(nil)
            }
            let peaks = sample.thermalPeaks ?? restored[sample.id]
            for index in thermals.indices {
                thermals[index].append(peaks?.count == thermals.count ? peaks?[index] : nil)
            }
            notes.append(point.annotation)
            if sample.capturedAt != nil && sample.delivery?.frameOnly != true { hasTime = true }
            if sample.wirelessGap != true {
                if sample.gameOutput != nil { hasOutput = true }
                if sample.gameDisplay != nil { hasDisplay = true }
            }
        }
    }

    private func series(_ metric: AnalysisMetric) -> Series {
        guard let i = R.metrics.firstIndex(of: metric) else { return Series(R.header(metric)) }
        return measured[i]
    }

    func writeSamples(to url: URL, detailed: Bool) throws {
        var columns: [Series] = []
        func add(_ column: Series) {
            if column.stats.count > 0 { columns.append(column) }
        }
        func frame(_ label: String, _ style: Style = .decimal, value: (FrameStatistics.Batch) -> Double?) {
            var column = Series(label, style)
            for s in rec.samples { column.append(frames.batches[s.id].flatMap(value)) }
            add(column)
        }
        for metric in [AnalysisMetric.fps, .low, .power, .frameEnergy, .temperature] { add(series(metric)) }
        frame("帧时间峰值 [ms]") { $0.peak }
        frame("Jank [次]", .integer) { $0.judged ? Double($0.jank) : nil }
        frame("BigJank [次]", .integer) { $0.judged ? Double($0.big) : nil }
        frame("卡顿占比 [%]") { $0.judged && $0.duration > 0 ? $0.stalled / $0.duration * 100 : nil }
        for metric in [AnalysisMetric.cpu, .appCPU, .gpuLoad, .gpuClock, .gpuTemperature, .appRSS,
                       .batteryCurrent, .batteryVoltage] { add(series(metric)) }
        add(energy)
        for thermal in thermals { add(thermal) }
        if detailed {
            frame("平均帧时间 [ms]") { $0.duration / Double($0.count) }
            frame("有效间隔 [个]", .integer) { Double($0.count) }
        }
        let showNotes = notes.contains { !$0.isEmpty }
        var headers = [R.elapsed] + columns.map(\.title)
        if hasOutput { headers.append("图层输出尺寸 [px]") }
        if hasDisplay { headers.append("显示尺寸 [px]") }
        if showNotes { headers.append(R.notes) }
        if hasTime { headers.append("采样时间") }
        if detailed { headers.append("原始采样 ID") }
        let visible = headers.count
        let loads = loadIDs.sorted(), clocks = clockIDs.sorted()
        headers += loads.map { "CPU \($0) 占用 [%]" } + clocks.map { "CPU \($0) 频率 [MHz]" }
        let grouped = visible < headers.count
        var widths: [Double] = headers.map { title in
            if title == R.notes { return 38 }
            let n = title.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
            return min(60, max(16, Double(n + 5)))
        }
        if visible < 6 {
            for i in 0..<visible { widths[i] = max(widths[i], 90 / Double(visible)) }
        }
        var sheet = try ReportSheet(url: url, widths: widths, freeze: 5, groupFrom: grouped ? visible : nil)
        let span = min(visible, 8)
        try sheet.row([.text("XPinPerfTest · 采样明细", .title).span(span)], height: 28)
        var caption = "\(rec.samples.count) 个采样点  ·  用时按保留时间线计算，空白表示缺测或条件不足。"
        if grouped { caption += "  展开右侧列分组可查看分核数据。" }
        try sheet.row([.text(caption, .note).span(span)], height: span < 6 ? 38 : 22)
        try sheet.row(height: 6)
        try sheet.row(headers.map { .text($0, .header) }, height: 32)
        let zone = TimeZone.current
        for (i,s) in rec.samples.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            var cells = [Cell.number(s.seconds, .precise)]
            for column in columns { cells.append(.number(column.values[i], column.style)) }
            if hasOutput { cells.append(.text(s.wirelessGap == true ? "" : s.gameOutput?.label ?? "")) }
            if hasDisplay { cells.append(.text(s.wirelessGap == true ? "" : s.gameDisplay?.label ?? "")) }
            if showNotes { cells.append(.text(notes[i], .note)) }
            if hasTime {
                let serial = s.capturedAt.map { date in
                    (date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400 + 25569
                }
                cells.append(.number(s.delivery?.frameOnly == true ? nil : serial, .timestamp))
            }
            if detailed { cells.append(.integer(s.id)) }
            let hw = s.wirelessGap == true || s.delivery?.frameOnly == true ? nil : s.hardware
            for id in loads { cells.append(.number(hw?.coreUsage[id])) }
            for id in clocks { cells.append(.number(hw?.coreMHz[id], .precise)) }
            try sheet.row(cells, height: notes[i].count > 18 ? 32 : 18)
        }
        try sheet.finish(filter: 5)
    }

    func writeOverview(to url: URL, detailed: Bool) throws {
        var sheet = try ReportSheet(url: url, widths: [23, 13, 22, 13, 22, 13, 22, 13])
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let start = date.string(from: rec.startedAt)
        let app = rec.application.isEmpty ? rec.bundleID : rec.application
        let device = rec.device.isEmpty ? rec.deviceModel : rec.device
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let subtitle = [device, app, start, detailed ? "详细版" : "精简版", version].filter { !$0.isEmpty }.joined(separator: "   /   ")
        try sheet.row([.text(R.title, .title).span(8)], height: 28)
        try sheet.row([.text(subtitle, .subtitle).span(8)], height: subtitle.count > 72 ? 38 : 22)
        try sheet.row(height: 6)
        let fps = series(.fps), power = series(.power)
        let reportedLow = frames.onePercentLow ?? (frames.intervals.isEmpty && rec.removedCount == 0 ? rec.samples.cumulativeLow?.value : nil)
        let labels = ["平均帧率 [FPS]", R.low, "平均功耗 [W]", "每帧能耗 [mJ/帧]"]
        try sheet.row(labels.map { .text($0, .kpiLabel).span(2) }, height: 24)
        let kpis = [fps.stats.average, reportedLow, power.stats.average, efficiency.millijoulesPerFrame]
        try sheet.row(kpis.enumerated().map { i, value in
            (value == nil ? Cell.text("—", .kpi) : Cell.number(value, i == 2 ? .kpiPower : .kpi)).span(2)
        }, height: 34)

        func band(_ name: String) throws {
            try sheet.row(height: 8)
            try sheet.row([.text(name, .section).span(8)], height: 21)
        }
        func pairs(_ values: [(String, Double?, Style)]) throws {
            let valid = values.filter { $0.1?.isFinite == true }
            for i in stride(from: 0, to: valid.count, by: 4) {
                let row = valid[i..<min(i+4,valid.count)].flatMap { label, value, style in
                    [Cell.text(label, .label), .number(value, style.summary)]
                }
                try sheet.row(row, height: 21)
            }
        }
        if fps.stats.count > 0 || !frames.intervals.isEmpty {
            try band("流畅度")
            let values = fps.values.compactMap { $0 }
            let deviation = fps.stats.average.map { mean in
                (values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
            }
            let judged = frames.judged > 0
            let n = Double(frames.intervals.count)
            try pairs([
                ("最低帧率 [FPS]", fps.stats.minimum, .decimal), ("帧率标准差 [FPS]", deviation, .decimal),
                ("稳帧率 [%]", frames.stable, .decimal), ("达标线 [FPS]", fps.stats.count > 0 ? target : nil, .decimal),
                ("平均帧时间 [ms]", n > 0 ? frames.duration * 1000 / n : nil, .decimal),
                ("P95 帧时间 [ms]", frames.percentile(0.95), .decimal),
                ("P99 帧时间 [ms]", frames.percentile(0.99), .decimal),
                ("最慢帧 [ms]", frames.percentile(1), .decimal),
                ("Jank [次]", judged ? Double(frames.jank) : nil, .integer),
                ("BigJank [次]", judged ? Double(frames.big) : nil, .integer),
                ("卡顿占比 [%]", judged ? 100 * frames.stalled / frames.duration : nil, .decimal),
                ("0.1% Low [FPS]", frames.low, .decimal),
                ("有效帧间隔 [个]", n > 0 ? n : nil, .integer),
                ("≥50 ms [次]", n > 0 ? Double(frames.long50) : nil, .integer),
                ("≥100 ms [次]", n > 0 ? Double(frames.long100) : nil, .integer),
                ("≥200 ms [次]", n > 0 ? Double(frames.long200) : nil, .integer)
            ])
        }
        try band("功耗与采样覆盖")
        try pairs([
            ("峰值功耗 [W]", power.stats.maximum, .precise),
            ("每瓦帧率 [FPS/W]", efficiency.framesPerWatt, .decimal),
            ("累计耗电 [mWh]", covered > 0 ? joules / 3.6 : nil, .precise),
            ("有效功耗时长 [s]", power.stats.count > 0 ? covered : nil, .decimal),
            ("测试用时 [s]", rec.samples.recordingDuration, .decimal),
            ("采样点 [个]", Double(rec.samples.count), .integer),
            ("有效功耗点 [个]", Double(power.stats.count), .integer),
            ("功耗有效率 [%]", frames.powerCadence.validPercent, .decimal),
            ("有效帧率点 [个]", Double(fps.stats.count), .integer),
            ("帧率覆盖率 [%]", frames.quality[.fps]?.percent, .decimal),
            ("补录样本 [个]", Double(frames.transport.recovered), .integer),
            ("缺失时长 [s]", Double(frames.transport.missing), .integer)
        ])
        let hardware = ([AnalysisMetric.cpu, .appCPU, .gpuLoad, .gpuClock, .gpuTemperature, .appRSS, .temperature,
                         .batteryCurrent, .batteryVoltage].map(series) + thermals).filter { $0.stats.count > 0 }
        if !hardware.isEmpty {
            try band("硬件读数")
            let titles = ["平均", "最低", "最高", "首个有效值", "末个有效值", "有效点"]
            try sheet.row([Cell.text("指标", .header).span(2)] + titles.map { .text($0, .header) }, height: 21)
            for s in hardware {
                let stats = s.stats
                try sheet.row([.text(s.title, .label).span(2), .number(stats.average, s.style),
                               .number(stats.minimum, s.style), .number(stats.maximum, s.style),
                               .number(s.first, s.style), .number(s.last, s.style), .integer(stats.count)],
                              height: s.title.count > 17 ? 35 : 20)
            }
        }
        try band("测试信息")
        func info(_ key: String, _ value: String, _ second: String, _ other: String) throws {
            guard !value.isEmpty || !other.isEmpty else { return }
            let length = max(value.count, other.count)
            try sheet.row([.text(key, .label), .text(value, .metadata).span(3),
                           .text(second, .label), .text(other, .metadata).span(3)], height: min(400, max(21, ((length + 23) / 24) * 18)))
        }
        try info("设备", device, "开始时间", start)
        try info("系统", rec.osVersion.isEmpty ? rec.platform : rec.osVersion, "机型代码", rec.deviceModel)
        try info("应用", app, "应用版本", rec.appVersion)
        try info("应用标识", rec.bundleID, "平台", rec.platform)
        try info("功耗倍率", rec.dualCell ? "×2" : "×1", "已删除采样", String(rec.removedCount))
        try sheet.row(height: 8)
        func note(_ text: String) throws {
            try sheet.row([.text(text, .note).span(8)], height: text.count > 65 ? 36 : 20)
        }
        if fps.stats.count > 0 {
            try note("稳帧率按有效帧率覆盖时长计算。1% Low 和 0.1% Low 分别需要至少 100 和 1,000 个有效帧间隔。")
        }
        if power.stats.count > 0 {
            try note("累计耗电仅对连续放电读数积分。每帧能耗和每瓦帧率采用同一批同时测得帧率与功耗的样本。")
            if rec.dualCell { try note("双电芯修正仅作用于功耗和相关计算值，电流、电压保持原始倍率。") }
        } else { try note("本次没有有效放电功耗，外接供电和缺测样本不计入能耗。") }
        if hardwareRequested > 0 {
            var missing = [AnalysisMetric.appCPU, .appRSS, .gpuLoad, .gpuClock, .gpuTemperature]
                .filter { series($0).stats.count == 0 }.map(\.rawValue)
            if loadIDs.isEmpty { missing.append("分核占用") }
            if clockIDs.isEmpty { missing.append("分核频率") }
            if !loadIDs.isEmpty || !clockIDs.isEmpty || series(.appCPU).stats.count > 0 || series(.gpuTemperature).stats.count > 0 {
                try note("主进程 CPU 以整机为 100%，GPU 最高温取已识别的 GPU 温区最高读数。分核频率为系统上报值。")
            }
            if !missing.isEmpty {
                try note("硬件明细采样 \(hardwareRequested) 次，未获得" + missing.joined(separator: "、") + "的有效读数。")
            }
        }
        try sheet.finish()
    }
}
