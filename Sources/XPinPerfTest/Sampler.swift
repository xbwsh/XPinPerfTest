import Foundation

struct Reading: Codable, Sendable {
    var value: Double?
    var detail: String
    var layer: String? = nil
    var batteryFlowWatts: Double? = nil
    var currentScale: BatteryUnits.Scale? = nil

    var rawPower: BatteryUnits.Raw?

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
    let fps: Reading
    let fpsRevision: Int
    let cpu: Reading
    var lowFPS = Reading(detail: "等待应用呈现帧")
    var power = Reading(detail: "等待读取电池数据")
    // A batch contains only the real intervals that ended in this sample.
    // Keep the capture clock independent from the editable display timeline.
    var frameIntervalsNS: [Int64]? = nil
    var continuousAndroidIntervals: Bool? = nil
    var frameSegment = 0
    var capturedAt: Date? = nil
    var followsCut = false
    var wirelessGap: Bool? = nil

    func sameFrameSegment(as previous: Sample) -> Bool {
        fpsRevision == previous.fpsRevision && frameSegment == previous.frameSegment
    }
}

protocol PollingSampler: Actor {
    func resetSamplingState()
    func readings(layer: String?, revision: Int) async -> (frames: FrameReadings, cpu: Reading, power: Reading)
}

actor Sampler: PollingSampler {
    private let adb: ADB
    private let device: String
    private let package: String
    private var cpuBaseline: CPUCounters?
    private var batch = AndroidFrameBatch()
    private var manualLayer: String?
    private var generation = 0
    private var nextLayerSearch = 0.0
    private var frameRevision: Int?
    private var batteryUnits = BatteryUnits()

    init(adb: ADB, device: String, package: String) {
        self.adb = adb
        self.device = device
        self.package = package
    }

    func readings(layer: String?, revision: Int) async -> (frames: FrameReadings, cpu: Reading, power: Reading) {
        if frameRevision != revision || manualLayer != layer {
            frameRevision = revision
            manualLayer = layer
            resetFrames()
        }
        let frames = batch.take()
        async let cpu = self.cpu()
        async let power = self.power()
        return await (frames, cpu, power)
    }

    private func resetFrames() {
        generation += 1
        batch.reset()
        nextLayerSearch = 0
    }

    func resetSamplingState() {
        cpuBaseline = nil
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

    static func layers(adb: ADB, device: String, package: String) async throws -> [String] {
        let output = try await adb.shell(device, "dumpsys SurfaceFlinger --list", timeout: 8)
        let names = output.split(separator: "\n").map(Self.layerName).filter { name in
            guard let match = name.range(of: package) else { return false }
            let before = match.lowerBound == name.startIndex ? nil : name[name.index(before: match.lowerBound)]
            let after = match.upperBound == name.endIndex ? nil : name[match.upperBound]
            let isPackageCharacter: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }
            return (before.map { !isPackageCharacter($0) } ?? true)
                && (after.map { !isPackageCharacter($0) } ?? true)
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
        let candidates = await withTaskGroup(of: FrameCandidate?.self) { group in
            for (rank, layer) in layers.prefix(6).enumerated() {
                group.addTask {
                    guard let times = try? await self.frameTimes(layer), let latest = times.last else { return nil }
                    return FrameCandidate(rank: rank, layer: layer, times: times, latest: latest)
                }
            }
            var results: [FrameCandidate] = []
            for await result in group {
                if let result { results.append(result) }
            }
            return results.sorted { $0.rank < $1.rank }
        }
        try Task.checkCancellation()
        return candidates
    }

    private func frameTimes(_ layer: String) async throws -> [Int64] {
        let output = try await adb.shell(device, "dumpsys SurfaceFlinger --latency \(ADB.quote(layer))", timeout: 6)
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

    func cpu() async -> Reading {
        do {
            let output = try await adb.shell(device, "head -n 1 /proc/stat 2>/dev/null", timeout: 6)
            return CPUCounters.reading(output, baseline: &cpuBaseline)
        } catch {
            cpuBaseline = nil
            return Reading(detail: error.localizedDescription)
        }
    }

    func power() async -> Reading {
        do {
            let output = try await adb.shell(device, """
                dumpsys battery 2>/dev/null
                cur=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
                echo "XPIN_CURRENT=$cur"
                [ -n "$cur" ] || echo "XPIN_CURRENT_NOW=$(dumpsys battery get -f current_now 2>/dev/null)"
                echo "XPIN_VOLTAGE=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)"
                echo "XPIN_CURRENT_AVG=$(dumpsys battery get current_average 2>/dev/null)"
                """, timeout: 8)
            return Self.batteryReading(output, units: &batteryUnits)
        } catch {
            return Reading(detail: error.localizedDescription)
        }
    }

    static func batteryReading(_ output: String, units: inout BatteryUnits) -> Reading {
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

        var volts: Double?
        if let voltage = number("voltage"), (2_500...12_000).contains(voltage) {
            volts = voltage / 1_000
        } else if let raw = sysVoltage {
            // Some vendors put a meaningless placeholder (e.g. 4) in dumpsys voltage.
            let converted = raw > 100_000 ? raw / 1_000_000 : raw / 1_000
            if (2.5...12.0).contains(converted) { volts = converted }
        }

        let status = fields["status"].flatMap(Int.init)
        let external = flag("ac powered") || flag("usb powered") || flag("wireless powered")
            || status == 4 || status == 5
        let sources: [(BatteryUnits.Source, Double?)] = [
            (.sysfs, sysCurrent), (.vendor, number("battery current")),
            (.service, batteryCurrent), (.average, batteryAverage),
            (.dump, number("current now") ?? number("current_now")),
        ]
        var pending: BatteryUnits.Raw?
        var amperes: Double?
        var scale: BatteryUnits.Scale?
        for (source, value) in sources {
            guard let raw = value, raw.isFinite, raw != 0 else { continue }
            if let volts, source != .sysfs, abs(raw) <= 50_000_000 {
                let reading = BatteryUnits.Raw(source: source, current: raw, volts: volts, external: external,
                                               charging: status == 2, inferredStatus: status == nil || status == 1)
                if units.convert(raw, from: source) != nil, let scale = units.scale(for: source) {
                    return reading.resolved(microamps: scale.microamps)
                }
                if pending == nil { pending = reading }
                continue
            }
            amperes = units.convert(raw, from: source)
            if amperes != nil { scale = units.scale(for: source); break }
        }

        let flow = volts.flatMap { voltage in amperes.map { voltage * $0 } }
        let undeterminedStatus = status == nil || status == 1
        let charging = status == 2 || (undeterminedStatus && (flow ?? 0) > 0)
        let watts = flow.map { abs($0) }.flatMap { $0.isFinite && $0 <= (external || charging ? 150 : 40) ? $0 : nil }

        if let pending, amperes == nil {
            return Reading(detail: "等待确认电流单位", rawPower: pending)
        }
        return powerReading(charging: charging, external: external, watts: watts,
                            missing: volts == nil && amperes == nil, scale: scale)
    }

    private static func powerReading(charging: Bool, external: Bool, watts: Double?,
                                     missing: Bool, scale: BatteryUnits.Scale?) -> Reading {
        if charging {
            if let watts {
                return Reading(detail: "充电中 · 电池净功率", batteryFlowWatts: watts, currentScale: scale)
            }
            return Reading(detail: "充电中", currentScale: scale)
        }
        if external {
            if let watts {
                return Reading(detail: "外接供电 · 电池净功率", batteryFlowWatts: watts, currentScale: scale)
            }
            return Reading(detail: "外接供电", currentScale: scale)
        }
        if let watts {
            return Reading(value: watts, detail: "电池放电 · 整机估算", currentScale: scale)
        }
        if missing {
            return Reading(detail: "设备未返回电池数据")
        }
        return Reading(detail: "无法确定有效电池电流或单位", currentScale: scale)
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
        guard latest > previous else { return }
        let fresh = times.drop(while: { $0 < previous })
        if fresh.first != previous {
            gap = true
            status = Reading(detail: "SurfaceFlinger · 帧窗口不连续", layer: source)
        }
        // Even a very long interval is real evidence when both endpoints
        // are adjacent in this window. Never trim by duration or target FPS.
        for (a, b) in zip(fresh, fresh.dropFirst()) { intervals.append(b - a) }
    }

    mutating func take() -> FrameReadings {
        defer {
            intervals = []
            gap = false
            status = Reading(detail: "等待新的 SurfaceFlinger 数据", layer: layer)
        }
        guard !intervals.isEmpty else {
            return FrameReadings(fps: status, intervals: [], segment: segment)
        }
        let span = intervals.reduce(0.0) { $0 + Double($1) }
        let fps = Reading(value: Double(intervals.count) * 1e9 / span,
                          detail: gap ? "SurfaceFlinger · 帧窗口不连续，仅统计可用帧" : "SurfaceFlinger · 画面呈现速率",
                          layer: layer)
        return FrameReadings(fps: fps, intervals: intervals, segment: segment)
    }
}

struct FrameReadings: Sendable {
    let fps: Reading
    let intervals: [Int64]
    let segment: Int
}

/// Keep a separate scale per source for the lifetime of one sampler.
/// Linux power_supply exports µA. Some vendor BatteryService fields use mA.
struct BatteryUnits {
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

        func resolved(microamps: Bool) -> Reading {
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

    private var slow = MinHeap()
    private var other = MinHeap() // Negative durations put the longest at the root.
    private var sum: Int64 = 0

    mutating func add(_ nanoseconds: Int64) {
        let target = (slow.count + other.count) / 100 + 1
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

    var lowFPS: Double? {
        guard slow.count + other.count >= 100, sum > 0 else { return nil }
        return Double(slow.count) * 1_000_000_000 / Double(sum)
    }
}

struct FrameWindow {
    private var lastTime: Int64?
    private var layer: String?
    private(set) var segment = 0
    private(set) var lostOverlap = false

    mutating func reset() {
        lostOverlap = false
        lastTime = nil
        layer = nil
        segment += 1
    }

    mutating func add(_ times: [Int64], layer newLayer: String) -> [Int64] {
        lostOverlap = false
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
        var prior: Int64? = lostOverlap ? nil : previous
        var durations: [Int64] = []
        durations.reserveCapacity(times.count)
        for time in times where time > previous {
            if let prior, time > prior, time - prior <= 3_000_000_000 {
                durations.append(time - prior)
            }
            prior = time
        }
        return durations
    }
}

struct CPUCounters {
    let total: UInt64
    let idle: UInt64

    static func reading(_ output: String, baseline: inout CPUCounters?) -> Reading {
        let current = CPUCounters(output)
        defer { baseline = current }
        guard let current else { return Reading(detail: "设备未提供 CPU 计数") }
        guard let previous = baseline, current.total > previous.total, current.idle >= previous.idle else {
            return Reading(detail: "正在建立 CPU 基线")
        }
        let total = Double(current.total - previous.total)
        let idle = Double(current.idle - previous.idle)
        return Reading(value: max(0, min(100, 100 * (1 - idle / total))), detail: "整机 CPU · 所有核心平均")
    }

    init?(_ output: String) {
        guard let line = output.split(whereSeparator: { $0.isNewline }).first else { return nil }
        let system = line.split(whereSeparator: { $0.isWhitespace })
        guard system.first == "cpu", system.count >= 5 else { return nil }
        let fields = system.dropFirst().prefix(8).compactMap { UInt64($0) }
        guard fields.count >= 5 else { return nil }
        // Guest time is already included in the user and nice fields.
        total = fields.reduce(0, +)
        idle = fields[3] + fields[4]
    }
}
