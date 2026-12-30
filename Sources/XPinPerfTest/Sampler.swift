import Foundation
import XPinCore

struct Reading: Codable, Sendable {
    var value: Double?
    var detail: String
    var layer: String? = nil
    var batteryFlowWatts: Double? = nil
    var currentScale: BatteryUnits.Scale? = nil

    var temperatureC: Double?
    var rawPower: BatteryUnits.Raw?
    // Exact capture times are optional for legacy records and older devices.
    var batteryPolls: [BatteryPoll]?
    var appleBattery: AppleBattery?
    // Optional for archives written before duplicate and invalid battery
    // observations were distinguished explicitly.
    var unchangedDischarge: Bool?

    func scaledPower(dualCell: Bool) -> Reading {
        var result = self
        let multiplier = dualCell ? 2.0 : 1.0
        result.value = value.map { $0 * multiplier }
        if let flow = batteryFlowWatts {
            let watts = abs(flow) * multiplier
            result.batteryFlowWatts = flow * multiplier
            result.detail += " · \(watts.formatted(.number.precision(.fractionLength(2)))) W"
        }
        return result
    }
}

struct Sample: Identifiable, Codable, Sendable {
    var id: Int
    var seconds: Double
    var fps: Reading
    var fpsRevision: Int
    let cpu: Reading
    var lowFPS = Reading(detail: "等待应用呈现帧")
    var power = Reading(detail: "等待读取电池数据")
    // A batch contains only the real intervals that ended in this sample.
    // Keep the capture clock independent from the editable display timeline.
    var frameIntervalsNS: [Int64]? = nil
    var continuousAndroidIntervals: Bool? = nil
    var continuousIOSIntervals: Bool? = nil

    func acceptsInterval(_ ns: Int64) -> Bool {
        ns > 0 && (ns <= 3_000_000_000 || continuousAndroidIntervals == true || continuousIOSIntervals == true)
    }
    var frameSegment = 0
    var capturedAt: Date? = nil
    var followsCut = false
    var extraValues: [String: Double]?
    subscript(metric: OptionalMetric) -> Reading {
        let value = extraValues?[metric.rawValue]
        return Reading(value: value, detail: metric == .lowTail
            ? (value == nil ? "等待 1,000 个有效帧间隔" : "全程累计 · 最慢 0.1% 帧间隔")
            : "当前采样周期 · 应用呈现帧")
    }
    var peakMS: Double?
    var jankCount: Int?
    var frameTime: Reading { Reading(value: peakMS, detail: "各采样点最大帧间隔 · 红线标记卡顿") }
    var temperature: Reading { Reading(value: batteryCelsius, detail: batteryCelsius == nil ? "当前设备未提供已验证温度" : "电池温度") }
    var batchInfo: FrameBatchInfo?
    // nil identifies older recordings that predate per-metric choices.
    var cpuRequested: Bool?
    var temperatureRequested: Bool?
    var profile: String?
    var receivedAt: Date?
    var powerSequence: UInt64?
    var powerUpdatedAt: UInt64?
    var applicationPID: Int?
    var applicationExecutable: String?
    var gameOutput: GameResolution.Pixels?
    var gameDisplay: GameResolution.Pixels?
    var batteryCelsius: Double?
    var hardware: AndroidHardware?
    // One value per bound region, in the order captured by RecordingMetadata.
    var thermalPeaks: [Double]?
    var delivery: DeliveryInfo?
    var wirelessGap: Bool? = nil
    // Rebuilt for the visible timeline only. Raw recordings leave these nil.
    var originalSeconds: Double?
    var pendingLowIntervals: Int?
    var pendingTailIntervals: Int?
    var lowPreview: Double?
    var tailPreview: Double?

    func sameFrameSegment(as previous: Sample) -> Bool {
        fpsRevision == previous.fpsRevision && frameSegment == previous.frameSegment
    }
}

enum OptionalMetric: String, CaseIterable, Sendable {
    case cpu = "整机 CPU", temperature = "电池温度"
    case hardware = "硬件明细（分核、GPU、应用 CPU 与内存）"
    case frameTime = "帧时间峰值", lowTail = "0.1% Low"
    case jank = "Jank", bigJank = "BigJank", stutter = "卡顿率"
    case p95 = "P95 帧时间", p99 = "P99 帧时间", p999 = "P99.9 帧时间"

    static let frameMetrics = allCases.filter { ![.cpu, .temperature, .hardware].contains($0) }
}

extension Reading {
    static let disabled = Reading(detail: "未开启采集")
}

protocol PollingSampler: Actor {
    func resetSamplingState()
    func readings(layer: String?, revision: Int, metrics: Set<OptionalMetric>) async -> (frames: FrameReadings, cpu: Reading, power: Reading)
}

actor Sampler: PollingSampler {
    private let adb: ADB
    private let device: String
    private let package: String
    private var counters = AndroidCounters()
    private var batch = AndroidFrameBatch()
    private var manualLayer: String?
    private var generation = 0
    private var nextLayerSearch = 0.0
    private var frameRevision: Int?
    private var batteryUnits = BatteryUnits()
    private var identityFailure: ADBIdentityError?

    init(adb: ADB, device: String, package: String) {
        self.adb = adb
        self.device = device
        self.package = package
    }

    func readings(layer: String?, revision: Int, metrics: Set<OptionalMetric>) async -> (frames: FrameReadings, cpu: Reading, power: Reading) {
        if frameRevision != revision || manualLayer != layer {
            frameRevision = revision
            manualLayer = layer
            resetFrames()
        }
        var frames = batch.take()
        async let cpu = self.processor(metrics)
        async let power = self.power(temperature: metrics.contains(.temperature))
        let (snapshot, battery) = await (cpu, power)
        // Frame polling runs independently. A mismatched read invalidates
        // this tick, including frames collected before the other reads returned.
        if let error = identityFailure {
            identityFailure = nil
            resetSamplingState()
            batteryUnits = BatteryUnits()
            let missing = Reading(detail: error.localizedDescription)
            batch.unavailable(missing.detail, layer: layer)
            return (batch.take(), metrics.isDisjoint(with: [.cpu, .hardware]) ? .disabled : missing, missing)
        }
        frames.hardware = snapshot.hardware
        return (frames, snapshot.cpu, battery)
    }

    private func resetFrames() {
        generation += 1
        batch.reset()
        nextLayerSearch = 0
    }

    func resetSamplingState() {
        counters = AndroidCounters()
        resetFrames()
    }

    // A 62-frame history lasts only about 0.51 s at 120 Hz. Read it independently
    // of battery/CPU polling. Never queue concurrent polls on a slow transport.
    func pollFrames() async {
        while !Task.isCancelled {
            let start = ContinuousClock.now
            if frameRevision != nil {
                let token = generation
                do {
                    let result = try await readWindow()
                    guard !Task.isCancelled else { return }
                    if token == generation {
                        if let result, !result.times.isEmpty {
                            batch.add(result.times, layer: result.layer)
                        } else {
                            batch.unavailable(manualLayer == nil ? "没有可读的画面帧 · 请将应用切到前台" :
                                "所选图层没有可读帧 · 可切回自动或换层", layer: manualLayer)
                        }
                    }
                } catch {
                    if token == generation {
                        if let failure = error as? ADBIdentityError { identityFailure = failure }
                        batch.unavailable(error.localizedDescription, layer: manualLayer)
                        nextLayerSearch = 0
                    }
                }
            }
            try? await Task.sleep(until: start + .milliseconds(200), clock: .continuous)
        }
    }

    private func readWindow() async throws -> (layer: String, times: [Int64])? {
        if let manualLayer { return (manualLayer, try await frameTimes(manualLayer)) }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextLayerSearch {
            nextLayerSearch = now + 4
            let layers = try await Self.layers(adb: adb, device: device, package: package)
            let candidates = try await findFrameCandidates(in: layers)
            guard let freshest = candidates.map(\.latest).max(),
                  let active = candidates.first(where: { freshest - $0.latest <= 250_000_000 }) else { return nil }
            return (active.layer, active.times)
        }
        guard let layer = batch.layer else { return nil }
        let times = try await frameTimes(layer)
        if times.isEmpty { nextLayerSearch = 0 }
        return (layer, times)
    }

    static func ownsLayer(_ name: String, package: String) -> Bool {
        guard !package.isEmpty, let match = name.range(of: package) else { return false }
        let before = match.lowerBound == name.startIndex ? nil : name[name.index(before: match.lowerBound)]
        let after = match.upperBound == name.endIndex ? nil : name[match.upperBound]
        let isPackageCharacter: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
        return (before.map { !isPackageCharacter($0) } ?? true)
            && (after.map { !isPackageCharacter($0) } ?? true)
    }

    static func layers(adb: ADB, device: String, package: String) async throws -> [String] {
        let output = try await adb.samplingShell(device, "dumpsys SurfaceFlinger --list", timeout: 8)
        let names = output.split(separator: "\n").map(Self.layerName).filter {
            ownsLayer($0, package: package)
        }
        var seen: Set<String> = []
        return names.reversed().filter { seen.insert($0).inserted }.sorted {
            layerPriority($0, package: package) > layerPriority($1, package: package)
        }
    }

    private static func layerName(_ line: Substring) -> String {
        let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "RequestedLayerState{"
        // Newer SurfaceFlinger builds wrap names and append layer metadata in --list.
        guard name.hasPrefix(prefix),
              let id = name.range(of: #"#[0-9]+(?=\s|\})"#, options: .regularExpression) else {
            return name
        }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        return String(name[start..<id.upperBound])
    }

    private static func layerPriority(_ layer: String, package: String) -> Int {
        if layer.localizedCaseInsensitiveContains("SurfaceView") { return 2 }
        if layer.contains("\(package)/") { return 1 }
        return 0
    }

    private func findFrameCandidates(in layers: [String]) async throws -> [FrameCandidate] {
        let candidates = try await withThrowingTaskGroup(of: FrameCandidate?.self) { group in
            for (rank, layer) in layers.prefix(6).enumerated() {
                group.addTask {
                    do {
                        let times = try await self.frameTimes(layer)
                        guard let latest = times.last else { return nil }
                        return FrameCandidate(rank: rank, layer: layer, times: times, latest: latest)
                    } catch let failure as ADBIdentityError { throw failure }
                    catch { return nil }
                }
            }
            var results: [FrameCandidate] = []
            for try await result in group {
                if let result { results.append(result) }
            }
            return results.sorted { $0.rank < $1.rank }
        }
        try Task.checkCancellation()
        return candidates
    }

    private func frameTimes(_ layer: String) async throws -> [Int64] {
        let output = try await adb.samplingShell(device, "dumpsys SurfaceFlinger --latency \(ADB.quote(layer))", timeout: 6)
        return Self.presentationTimes(output)
    }

    static func presentationTimes(_ output: String) -> [Int64] {
        let timestamps = output.split(separator: "\n").dropFirst().compactMap { line -> Int64? in
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 3, let time = Int64(fields[1]), time > 0, time < Int64.max else { return nil }
            return time
        }
        return Set(timestamps).sorted()
    }

    private func processor(_ metrics: Set<OptionalMetric>) async -> (cpu: Reading, hardware: AndroidHardware?) {
        guard !metrics.isDisjoint(with: [.cpu, .hardware]) else {
            counters = AndroidCounters()
            return (.disabled, nil)
        }
        let details = metrics.contains(.hardware)
        let command = details ? AndroidHardware.command(package: package) : nil
        do {
            let output = try await adb.samplingShell(device, command ?? "head -n 1 /proc/stat 2>/dev/null", timeout: 6)
            return counters.read(output, details: details, time: ProcessInfo.processInfo.systemUptime)
        } catch {
            if let failure = error as? ADBIdentityError { identityFailure = failure }
            counters = AndroidCounters()
            return (Reading(detail: error.localizedDescription), details ? AndroidHardware() : nil)
        }
    }

    func power(temperature: Bool) async -> Reading {
        do {
            let output = try await adb.samplingShell(device, """
                read -r uptime rest < /proc/uptime 2>/dev/null && echo "XPIN_BOOT=$uptime"
                dumpsys battery 2>/dev/null
                cur=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
                echo "XPIN_CURRENT=$cur"
                [ -n "$cur" ] || echo "XPIN_CURRENT_NOW=$(dumpsys battery get current_now 2>/dev/null)"
                echo "XPIN_VOLTAGE=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)"
                echo "XPIN_CURRENT_AVG=$(dumpsys battery get current_average 2>/dev/null)"
                """, timeout: 8)
            var value = Self.parsePower(output, temperature: temperature, units: &batteryUnits)
            if let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("XPIN_BOOT=") }),
               let t = Double(line.dropFirst("XPIN_BOOT=".count)) {
                value.tagAndroidPower(at: t)
            }
            return value
        } catch {
            if let failure = error as? ADBIdentityError { identityFailure = failure }
            return Reading(detail: error.localizedDescription)
        }
    }

    static func parsePower(_ output: String, temperature: Bool, units: inout BatteryUnits,
                           timestamp: Double = ProcessInfo.processInfo.systemUptime) -> Reading {
        var result = Self.batteryReading(output, units: &units, timestamp: timestamp)
        guard temperature else { return result }
        for line in output.components(separatedBy: .newlines) {
            let fields = line.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count == 2, fields[0] == "temperature", let raw = Double(fields[1]), (-400...1000).contains(raw) {
                result.temperatureC = raw / 10
            }
        }
        return result
    }

    static func batteryReading(_ output: String, units: inout BatteryUnits,
                               timestamp: Double = ProcessInfo.processInfo.systemUptime) -> Reading {
        if output.contains("XPIN_BATTERY_ERROR=") {
            return Reading(detail: output.contains("XPIN_BATTERY_ERROR=timeout")
                ? "电池读取超时" : "电池读取失败")
        }
        if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Reading(detail: "设备未返回电池数据")
        }
        var fields: [String: String] = [:]
        var sysCurrent: Double?
        var sysVoltage: Double?
        var batteryCurrent: Double?
        var batteryAverage: Double?

        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("XPIN_CURRENT=") {
                sysCurrent = Double(line.dropFirst("XPIN_CURRENT=".count))
            } else if line.hasPrefix("XPIN_VOLTAGE=") {
                sysVoltage = Double(line.dropFirst("XPIN_VOLTAGE=".count))
            } else if line.hasPrefix("XPIN_CURRENT_NOW=") {
                batteryCurrent = Double(line.dropFirst("XPIN_CURRENT_NOW=".count))
            } else if line.hasPrefix("XPIN_CURRENT_AVG=") {
                batteryAverage = Double(line.dropFirst("XPIN_CURRENT_AVG=".count))
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                fields[key] = value
            }
        }

        func number(_ key: String) -> Double? {
            fields[key].flatMap { Double($0) }
        }
        func flag(_ key: String) -> Bool {
            fields[key]?.lowercased() == "true"
        }

        let reported = number("voltage")
        // Whole volts in dumpsys can be a truncated mV value. Prefer
        // the precise hardware node and ignore out-of-range sentinels.
        let volts = BatteryUnits.volts(sysVoltage) ?? BatteryUnits.volts(reported)
        let status = fields["status"].flatMap(Int.init)
        let external = flag("ac powered") || flag("usb powered") || flag("wireless powered")
            || status == 4 || status == 5
        let sources: [(BatteryUnits.Source, Double?)] = [
            (.sysfs, sysCurrent), (.vendor, number("battery current")),
            (.service, batteryCurrent), (.average, batteryAverage),
            (.dump, number("current now") ?? number("current_now")),
        ]
        guard let volts else { return Reading(detail: "设备未返回有效电压") }
        var pending: BatteryUnits.Raw?
        for (source, value) in sources {
            guard let raw = value, raw.isFinite, raw != 0, abs(raw) <= 50_000_000 else { continue }
            let reading = BatteryUnits.Raw(source: source, current: raw, volts: volts, external: external,
                                           charging: status == 2, inferredStatus: status == nil || status == 1)
            let microamps: Bool?
            if source == .sysfs {
                microamps = units.sysfsScale(raw, voltage: sysVoltage, reported: reported,
                    reference: number("battery current") ?? batteryCurrent ?? number("current now"),
                    counter: status == 3 && !external ? number("charge counter") : nil, time: timestamp)
            } else {
                _ = units.convert(raw, from: source)
                microamps = units.scale(for: source)?.microamps
            }
            guard let microamps else {
                if pending == nil { pending = reading }
                continue
            }
            let result = reading.resolved(microamps: microamps)
            if result.value != nil || result.batteryFlowWatts != nil { return result }
            // Keep the original reading if the provisional scale exceeded the power limit.
            if pending == nil { pending = reading }
        }
        if let pending { return Reading(detail: "等待确认电流单位", rawPower: pending) }
        return Reading(detail: external ? "外接供电" : "设备未返回有效电流")
    }

}

private struct FrameCandidate: Sendable {
    let rank: Int
    let layer: String
    let times: [Int64]
    let latest: Int64
}

/// Aggregate adjacent presentation timestamps, never averages of per-poll FPS.
struct AndroidFrameBatch {
    private(set) var layer: String?
    private var last: Int64?
    private var intervals: [Int64] = []
    private var segment = 0
    private var gap = false
    private var info = FrameBatchInfo(source: "SurfaceFlinger")
    private var status = Reading(detail: "正在建立采样基线")

    mutating func reset() {
        self = AndroidFrameBatch(segment: segment + 1)
    }

    mutating func unavailable(_ detail: String, layer: String?) {
        status = Reading(detail: detail, layer: layer)
    }

    // Input is sorted and unique. A timestamp older than the previous endpoint
    // is not proof of overlap: some devices return stale entries in the ring.
    mutating func add(_ times: [Int64], layer source: String) {
        guard let latest = times.last else { return }
        defer { last = latest }
        guard layer == source, let previous = last, latest >= previous else {
            reset()
            layer = source
            status = Reading(detail: "已找到画面图层 · 正在建立基线", layer: source)
            return
        }
        status = Reading(value: 0, detail: "SurfaceFlinger · 无新画面帧", layer: source)
        info.repeated += times.prefix(while: { $0 <= previous }).count
        guard latest > previous else { return }
        let fresh = times.drop(while: { $0 < previous })
        if fresh.first != previous {
            gap = true
            info.breakAt(intervals.count)
            status = Reading(detail: "SurfaceFlinger · 帧窗口不连续", layer: source)
        }
        // Even a very long interval is real evidence when both endpoints
        // are adjacent in this window. Never trim by duration or target FPS.
        for (a, b) in zip(fresh, fresh.dropFirst()) {
            intervals.append(b - a)
            info.ends.append(b)
        }
    }

    mutating func take() -> FrameReadings {
        defer {
            intervals = []
            gap = false
            info = FrameBatchInfo(source: "SurfaceFlinger")
            status = Reading(detail: "等待新的 SurfaceFlinger 数据", layer: layer)
        }
        guard !intervals.isEmpty else {
            return FrameReadings(fps: status, intervals: [], segment: segment, info: info)
        }
        let span = intervals.reduce(0.0) { $0 + Double($1) }
        let fps = Reading(value: Double(intervals.count) * 1e9 / span,
                          detail: gap ? "SurfaceFlinger · 帧窗口不连续，仅统计可用帧" : "SurfaceFlinger · 画面呈现速率",
                          layer: layer)
        return FrameReadings(fps: fps, intervals: intervals, segment: segment, info: info)
    }
}

struct FrameReadings: Sendable {
    var fps: Reading
    let intervals: [Int64]
    let segment: Int
    var info: FrameBatchInfo?
    var geometry: HarmonySampler.Geometry?
    var hardware: AndroidHardware?
}

/// Keep a separate scale per source for the lifetime of one sampler.
/// Linux power_supply exports µA. Some vendor BatteryService fields use mA.
struct BatteryUnits {
    static func volts(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        switch raw {
        case 2_500_000...12_000_000: return raw / 1_000_000
        case 2_500...12_000: return raw / 1_000
        case 2.5...12 where raw != raw.rounded(): return raw
        default: return nil
        }
    }

    private var sysfsMicroamps: Bool?
    private var baseline: (time: Double, charge: Double, sum: Double, count: Int)?
    // Units are per recording and per source. A small reading alone can
    // be either mA or a genuine idle current in µA.
    mutating func sysfsScale(_ raw: Double, voltage: Double?, reported: Double?,
                             reference: Double?, counter: Double?, time: Double) -> Bool? {
        let current = abs(raw)
        if current >= 100_000 { sysfsMicroamps = true }
        if let sysfsMicroamps { return sysfsMicroamps }
        let millivolts = voltage.map { (2500...12000).contains($0) } ?? false
        let truncated = reported.map { $0 == floor((voltage ?? 0) / 1000) } ?? false
        if let reference, reference.isFinite, current <= 20_000 {
            let ratio = abs(reference) / current
            // A second source in µA, or a vendor mA field paired with
            // a whole-volt service reading and an mV hardware node.
            if (250...4000).contains(ratio) && abs(reference) >= 100_000 ||
                (millivolts && truncated && (20...20_000).contains(abs(reference)) &&
                 (0.125...8).contains(ratio)) {
                sysfsMicroamps = false
                return false
            }
        }
        // A discharging charge counter is in µAh. Use it solely to
        // choose a divisor, never as a substitute for instantaneous current.
        guard let counter, counter.isFinite, counter > 0, time.isFinite else {
            baseline = nil
            return true
        }
        if var window = baseline, time > window.time, time - window.time <= 60, counter <= window.charge {
            window.sum += current
            window.count += 1
            baseline = window
            let elapsed = time - window.time
            let drop = window.charge - counter
            if elapsed >= 15, drop >= 1000, Double(window.count) >= elapsed * 0.7 {
                let meanMA = drop * 3.6 / elapsed
                let ratio = meanMA / (window.sum / Double(window.count))
                if (0.2...5).contains(ratio), current <= 20_000 { sysfsMicroamps = false }
                if (0.0002...0.005).contains(ratio) { sysfsMicroamps = true }
                baseline = nil
            }
        } else {
            baseline = (time, counter, current, 1)
        }
        // Ambiguous mV nodes with a live counter can be resolved later.
        if let sysfsMicroamps { return sysfsMicroamps }
        if millivolts && (20...20_000).contains(current) { return nil }
        return true
    }

    enum Source: String, Codable, Sendable { case sysfs, vendor, service, average, dump }
    struct Scale: Codable, Sendable {
        let source: Source
        let microamps: Bool
    }

    struct Raw: Codable, Sendable {
        let source: Source
        let current: Double
        let volts: Double
        let external: Bool
        let charging: Bool
        let inferredStatus: Bool
        // Explicitly labelled samples keep their own units across timeline
        // revisions. Older recordings omit this optional field.
        var declaredMicroamps: Bool? = nil

        func resolved(microamps: Bool) -> Reading {
            let microamps = declaredMicroamps ?? microamps
            let flow = current * volts / (microamps ? 1_000_000 : 1_000)
            let charge = charging || (inferredStatus && flow > 0)
            let value = abs(flow)
            let watts = value.isFinite && value <= (external || charge ? 150 : 40) ? value : nil
            let scale = Scale(source: source, microamps: microamps)
            if external || charge {
                let label = charge ? "充电中" : "外接供电"
                return Reading(detail: watts == nil ? label : label + " · 电池净功率",
                               batteryFlowWatts: watts, currentScale: scale, rawPower: self)
            }
            return Reading(value: watts, detail: watts == nil ? "无法确定有效电池电流或单位" : "电池放电 · 整机估算",
                           currentScale: scale, rawPower: self)
        }
    }

    func scale(for source: Source) -> Scale? {
        guard source != .sysfs, let divisor = divisors[source] else { return nil }
        return Scale(source: source, microamps: divisor == 1_000_000)
    }
    private var divisors: [Source: Double] = [:]

    /// BatteryService.nowCurrent is specified in mA. Some older dumps expose
    /// raw µA. Scope this evidence to this sampler, never to Android or a model.
    mutating func harmonyPower(_ raw: Raw, standardService: Bool, average: Double?) -> Reading {
        let magnitude = abs(raw.current)
        let reference = abs(average ?? 0)
        let microamps: Bool
        if let declared = raw.declaredMicroamps {
            microamps = declared
        } else if magnitude >= 100_000 || (100_000...50_000_000).contains(reference) {
            microamps = true
        } else if let known = scale(for: .service) {
            microamps = known.microamps
        } else if (20...6_000).contains(magnitude) {
            microamps = false
        } else if magnitude <= 30_000 && (standardService ||
            (raw.charging && (20...6_000).contains(reference) && (0.2...5).contains(magnitude / reference))) {
            // A fast charge can exceed 6 A. The average can corroborate the
            // unit of an older dump, but must never replace the live current.
            microamps = false
        } else {
            return Reading(detail: "等待确认电流单位", rawPower: raw)
        }
        let result = raw.resolved(microamps: microamps)
        guard result.value != nil || result.batteryFlowWatts != nil else {
            // Keep the measured current for a later scale correction. It is
            // not a wattage sample until a supported conversion succeeds.
            return Reading(detail: "设备电池功率超出有效范围", rawPower: raw)
        }
        divisors[.service] = microamps ? 1_000_000 : 1_000
        return result
    }

    mutating func convert(_ raw: Double, from source: Source) -> Double? {
        guard raw.isFinite, abs(raw) <= 50_000_000 else { return nil }
        let divisor: Double
        if source == .sysfs || abs(raw) >= 100_000 {
            // A high reading rules out mA, even if a near-zero start made
            // an earlier value look like a small vendor mA measurement.
            divisor = 1_000_000
        } else if let known = divisors[source] {
            return raw / known
        } else if (20...6_000).contains(abs(raw)) {
            divisor = 1_000
        } else {
            // Ambiguous first reading. Wait for evidence instead of changing
            // the unit every time the estimated watts cross a threshold.
            return nil
        }
        divisors[source] = divisor
        return raw / divisor
    }
}

/// Exact slowest ceil(n / 100) frame intervals. Keeping both partitions lets
/// the slow partition grow without sorting the full recording on every tick.
struct SlowFrames: Sendable {
    private struct MinHeap: Sendable {
        private var values: [Int64] = []
        var count: Int { values.count }
        var first: Int64? { values.first }

        mutating func insert(_ value: Int64) {
            var i = values.count
            values.append(value)
            while i > 0 {
                let parent = (i - 1) / 2
                guard values[parent] > value else { break }
                values[i] = values[parent]
                i = parent
            }
            values[i] = value
        }

        mutating func removeFirst() -> Int64 {
            let result = values[0]
            let last = values.removeLast()
            if values.isEmpty { return result }
            var i = 0
            while i * 2 + 1 < values.count {
                var child = i * 2 + 1
                if child + 1 < values.count, values[child + 1] < values[child] { child += 1 }
                guard values[child] < last else { break }
                values[i] = values[child]
                i = child
            }
            values[i] = last
            return result
        }
    }

    static let onePercent = 100
    static let oneTenthPercent = 1_000
    private let divisor: Int
    init(tail: Int = SlowFrames.onePercent) { divisor = tail }
    var intervalCount: Int { slow.count + other.count }
    private var slow = MinHeap()
    private var other = MinHeap() // Negative durations put the longest at the root.
    private var sum: Int64 = 0

    mutating func add(_ nanoseconds: Int64) {
        let target = intervalCount / divisor + 1
        if let cutoff = slow.first, nanoseconds > cutoff {
            let displaced = slow.removeFirst()
            sum += nanoseconds - displaced
            slow.insert(nanoseconds)
            other.insert(-displaced)
        } else {
            other.insert(-nanoseconds)
        }
        if slow.count < target {
            let promoted = -other.removeFirst()
            slow.insert(promoted)
            sum += promoted
        }
    }

    // Before the first full percentile, ceil(N / divisor) is one frame.
    var previewFPS: Double? {
        guard intervalCount < divisor, sum > 0 else { return nil }
        return 1_000_000_000 / Double(sum)
    }

    var lowFPS: Double? {
        guard intervalCount >= divisor, sum > 0 else { return nil }
        return Double(slow.count) * 1_000_000_000 / Double(sum)
    }
}

struct FrameWindow {
    private var lastTime: Int64?
    private var layer: String?
    private(set) var segment = 0
    private(set) var info = FrameBatchInfo(source: "RenderService")
    private(set) var lostOverlap = false

    // After reopening a Harmony shell, only an exact shared presentation on
    // the same node proves the OS window still reaches our last measurement.
    func overlaps(_ times: [Int64], layer: String) -> Bool {
        self.layer == layer && lastTime.map(times.contains) == true
    }

    // A busy game can overwrite the beginning of a gap. The remaining
    // suffix belongs to this session only if the presentation clock advanced
    // with our recording clock on the exact same node.
    func retainsSuffix(_ times: [Int64], layer: String, elapsed: Double) -> Bool {
        guard self.layer == layer, let previous = lastTime, let first = times.first,
              let latest = times.last, first > previous, first < latest,
              elapsed > 1.5, elapsed <= 120 else { return false }
        return abs(Double(latest - previous) / 1e9 - elapsed) <= 0.35
    }

    mutating func reset() {
        lostOverlap = false
        lastTime = nil
        layer = nil
        segment += 1
    }

    mutating func add(_ times: [Int64], layer newLayer: String) -> [Int64] {
        lostOverlap = false
        info = FrameBatchInfo(source: "RenderService")
        guard let latest = times.last, let earliest = times.first else { return [] }
        defer { lastTime = latest }
        guard layer == newLayer, let previous = lastTime, latest >= previous else {
            // Only the last presentation before the session is a baseline.
            segment += 1
            layer = newLayer
            return []
        }
        // Never invent an interval across a rolled-over buffer.
        lostOverlap = previous < earliest
        info.repeated = times.prefix(while: { $0 <= previous }).count
        if lostOverlap { info.breakAt(0) }
        var prior: Int64? = lostOverlap ? nil : previous
        var durations: [Int64] = []
        durations.reserveCapacity(times.count)
        for time in times where time > previous {
            if let prior, time > prior, time - prior <= 3_000_000_000 {
                durations.append(time - prior)
                info.ends.append(time)
            } else if prior != nil {
                info.breakAt(durations.count)
            }
            prior = time
        }
        return durations
    }
}

struct CPUCounters: Sendable {
    let total: UInt64
    let idle: UInt64

    static func reading(_ output: String, baseline: inout CPUCounters?) -> Reading {
        let current = CPUCounters(output)
        defer { baseline = current }
        guard let current else { return Reading(detail: "设备未提供 CPU 计数") }
        guard let value = current.usage(since: baseline) else {
            return Reading(detail: "正在建立 CPU 基线")
        }
        return Reading(value: value, detail: "整机 CPU · 所有核心平均")
    }

    func usage(since previous: CPUCounters?) -> Double? {
        guard let previous, total > previous.total, idle >= previous.idle else { return nil }
        let elapsed = total - previous.total, waiting = idle - previous.idle
        guard waiting <= elapsed else { return nil }
        return 100 * (1 - Double(waiting) / Double(elapsed))
    }

    init?(_ output: String) {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: {
            $0.hasPrefix("cpu ") || $0.hasPrefix("cpu\t")
        }) else { return nil }
        self.init(ticks: line.split(whereSeparator: \.isWhitespace).dropFirst())
    }

    init?(ticks: ArraySlice<Substring>) {
        let fields = ticks.prefix(8).compactMap { UInt64($0) }
        guard fields.count == min(ticks.count, 8), fields.count >= 5,
              fields.allSatisfy({ $0 <= UInt64.max / 8 }) else { return nil }
        // Guest time is already included in the user and nice fields.
        total = fields.reduce(0, +)
        idle = fields[3] + fields[4]
    }
}
