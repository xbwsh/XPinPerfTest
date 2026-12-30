import Foundation
import XPinCore

struct FrameBatchInfo: Codable, Sendable {
    let source: String
    var ends: [Int64] = []
    var breaks: [Int] = []
    var lost = 0
    var repeated = 0
    // Older recordings have neither. A trace must never guess a surface node.
    var surfaceNode: UInt64?
    var uniqueSurfaceName: Bool?

    mutating func breakAt(_ offset: Int) {
        lost += 1
        if breaks.last != offset { breaks.append(offset) }
    }

    static func ios(_ event: IOSBridge.Event) -> Self? {
        guard event.batchVersion == 1, let ends = event.frameEndsNS,
              let cuts = event.frameCuts, ends.count == event.gameIntervalsNS?.count,
              cuts.allSatisfy({ (0...ends.count).contains($0) }) else { return nil }
        return Self(source: "CoreProfile", ends: ends, breaks: cuts, lost: cuts.count + max(0, event.traceLosses ?? 0), repeated: event.frameRepeats ?? 0)
    }
}

struct CaptureCapabilities {
    private(set) var profiles: [String: [String: ObservationQuality]] = [:]
    mutating func observe(_ sample: Sample, device: TestDevice) -> String {
        let key = [device.platform.rawValue, device.systemLabel, device.modelCode ?? device.name,
                   device.transport ?? "?", "v1"].joined(separator: "/")
        for metric in CaptureMetric.allCases where metric.requested(in: sample) {
            let point = metric.point(sample)
            profiles[key, default: [:]][point.descriptor.name] = point.quality
        }
        return key
    }
}

enum CaptureMetric: String, CaseIterable {
    case fps = "FPS", frames = "逐帧", cpu = "CPU", power = "整机功耗", temperature = "电池温度"

    func requested(in sample: Sample) -> Bool {
        switch self {
        case .cpu: return sample.cpuRequested != false
        case .temperature: return sample.temperatureRequested != false
        default: return true
        }
    }

    func point(_ s: Sample) -> MetricObservation {
        let reading: Reading
        let unit: String
        switch self {
        case .fps: reading = s.fps; unit = "fps"
        case .frames:
            let n = s.frameIntervalsNS?.count ?? 0
            reading = Reading(value: n > 0 ? Double(n) : nil, detail: s.fps.detail)
            unit = "frames"
        case .cpu: reading = s.cpu; unit = "%"
        case .power: reading = s.power; unit = "W"
        case .temperature: reading = Reading(value: s.batteryCelsius, detail: ""); unit = "°C"
        }
        let frame = self == .fps || self == .frames
        let detail = reading.detail
        let q: ObservationQuality
        if s.wirelessGap == true || (frame && ((s.batchInfo?.lost ?? 0) > 0 || s.fps.detail.contains("不连续"))) { q = .gap }
        else if let v = reading.value { q = !v.isFinite ? .invalidFormat : v == 0 ? .zero : .valid }
        else if detail.contains("未刷新") || detail.contains("刷新时间未知") { q = .stale }
        else if detail.contains("权限") || detail.contains("denied") { q = .denied }
        else if detail.contains("基线") || detail.contains("等待") { q = .warming }
        else if detail.contains("超时") { q = .timeout }
        else if detail.contains("格式") { q = .invalidFormat }
        else if detail.contains("过期") { q = .stale }
        else if detail.contains("未验证") || detail.contains("不支持") { q = .unsupported }
        else { q = .missing }
        let source = frame ? s.batchInfo?.source ?? "unknown" : s.profile ?? "unknown"
        let scope = frame ? (source == "CoreProfile" ? "pid" : "layer") : "device"
        let desc = MetricDescriptor(rawValue, source: source, scope: scope,
                                    rawUnit: self == .temperature ? "0.1 °C" : unit, unit: unit)
        return MetricObservation(desc, sequence: s.id, value: reading.value, quality: q,
                                 deviceNS: frame ? s.batchInfo?.ends.last : nil, received: s.receivedAt,
                                 validFor: s.receivedAt == nil ? nil : 1.5)
    }
}

struct MetricCoverage: Sendable {
    var total = 0, valid = 0, updates = 0
    var duration = 0.0, covered = 0.0, maxGap = 0.0, gap = 0.0, stable = 0.0
    var unknown = false
    var reasons: [String: Int] = [:]
    var percent: Double? { duration > 0 ? 100 * covered / duration : nil }
    var eligible: Bool { !unknown && (percent ?? 0) >= 95 }
    mutating func add(_ s: Sample, previous: Sample?, metric: CaptureMetric, target: Double) {
        let p = metric.point(s)
        total += 1
        reasons[p.quality.rawValue, default: 0] += 1
        let ok = p.quality == .valid || p.quality == .zero
        if ok {
            valid += 1
            if metric != .power || s.powerSequence == nil || previous?.powerSequence != s.powerSequence { updates += 1 }
            if metric == .power && (s.powerSequence == nil || s.power.detail.contains("刷新时间未知")) { unknown = true }
        }
        guard let prev = previous, !s.followsCut else { gap = 0; return }
        let dt = max(0, s.seconds - prev.seconds)
        duration += dt
        // Each sample owns a disjoint interval ending at its timestamp. Never fill transport stalls.
        let span = ok && prev.wirelessGap != true ? min(dt, p.validFor ?? 1.5) : 0
        covered += span
        gap += dt - span
        maxGap = max(maxGap, gap)
        if span > 0 { gap = 0 }
        if metric == .fps, (p.value ?? -1) >= target { stable += span }
    }
}

struct FrameEvent: Sendable {
    let sample: Int, index: Int, segment: Int
    let sampleTime: Double, ns: Int64
    let time: Double?
    let jank: Bool?, big: Bool
    var ms: Double { Double(ns) / 1e6 }
}

struct FrameWalker {
    private var recent: [Int64] = []
    private var segment = 0
    private var firstNS: Int64?
    private var lastNS: Int64?
    private var previous: Sample?
    private mutating func reset() {
        recent.removeAll(keepingCapacity: true)
        segment += 1
        firstNS = nil
        lastNS = nil
    }

    mutating func consume(_ s: Sample, raw: Sample, emit: (FrameEvent) throws -> Void) rethrows {
        if let prev = previous, !s.sameFrameSegment(as: prev) || s.fps.layer != prev.fps.layer ||
            s.followsCut || prev.wirelessGap == true || s.batchInfo?.source != prev.batchInfo?.source { reset() }
        previous = s
        guard s.wirelessGap != true, let batch = raw.frameIntervalsNS else { reset(); return }
        let info = raw.batchInfo
        if info == nil && (s.fps.detail.contains("不连续") || batch.isEmpty && s.fps.value == nil) { reset() }
        let cuts = Set(info?.breaks ?? [])
        for (i, ns) in batch.enumerated() {
            if cuts.contains(i) { reset() }
            guard s.acceptsInterval(ns), ns <= Int64.max / 8 else { reset(); continue }
            var time: Double?
            if let ends = info?.ends, ends.count == batch.count {
                let end = ends[i]
                guard end >= ns, end > (lastNS ?? 0) else { reset(); continue }
                if let lastNS, abs(end - lastNS - ns) > 1000 { reset() }
                if firstNS == nil { firstNS = end - ns }
                if let firstNS { time = Double(end - firstNS) / 1e9 }
                lastNS = end
            }
            let sum = recent.reduce(0,+)
            let jank = recent.count == 3 ? ns > 83_333_333 && ns * 3 > sum * 2 : nil
            let big = jank == true && ns > 125_000_000 && ns > sum
            try emit(FrameEvent(sample: s.id, index: i, segment: segment, sampleTime: s.seconds,
                                ns: ns, time: time, jank: jank, big: big))
            if recent.count == 3 { recent.removeFirst() }
            recent.append(ns)
        }
        if cuts.contains(batch.count) || (info == nil && s.fps.detail.contains("不连续")) { reset() }
    }
}

extension SampleRecording {
    func raw(_ sample: Sample) -> Sample {
        originals.indices.contains(sample.id) ? originals[sample.id] : sample
    }
    func walk(_ emit: (FrameEvent) throws -> Void) rethrows {
        var walker = FrameWalker()
        for s in samples {
            if Task.isCancelled { return }
            try walker.consume(s, raw: raw(s), emit: emit)
        }
    }
}

struct FrameStatistics: Sendable {
    var powerCadence = PowerCadence()
    var transport = TransportReport()
    var intervals: [Int64] = []
    var slowest: [FrameEvent] = []
    var events: [FrameEvent] = []
    struct Batch: Sendable {
        var count = 0, jank = 0, big = 0
        var duration = 0.0, peak = 0.0, stalled = 0.0
        var judged = false

        mutating func add(_ event: FrameEvent) {
            count += 1
            duration += event.ms
            peak = max(peak, event.ms)
            if event.jank != nil { judged = true }
            if event.jank == true { jank += 1; stalled += event.ms }
            if event.big { big += 1 }
        }
    }
    var batches: [Int: Batch] = [:]
    var quality: [CaptureMetric: MetricCoverage] = [:]
    var jank = 0, big = 0, judged = 0, long50 = 0, long100 = 0, long200 = 0
    var duration = 0.0, stalled = 0.0
    var stable: Double? {
        guard let fps = quality[.fps], fps.covered > 0 else { return nil }
        return fps.stable / fps.covered * 100
    }
    func percentile(_ p: Double) -> Double? {
        guard !intervals.isEmpty, p > 0, p <= 1 else { return nil }
        return Double(intervals[Int(ceil(Double(intervals.count) * p)) - 1]) / 1e6
    }
    var onePercentLow: Double? {
        guard intervals.count >= 100 else { return nil }
        let tail = intervals.suffix((intervals.count + 99) / 100)
        return Double(tail.count) * 1e9 / tail.reduce(0.0) { $0 + Double($1) }
    }
    var low: Double? {
        guard intervals.count >= 1000 else { return nil }
        let tail = intervals.suffix((intervals.count + 999) / 1000)
        return Double(tail.count) * 1e9 / tail.reduce(0.0) { $0 + Double($1) }
    }
    var summary: [(String, Double?)] {
        let has = judged > 0
        return [("有效帧间隔", Double(intervals.count)), ("可判定间隔", Double(judged)),
                ("1% Low FPS", onePercentLow), ("0.1% Low FPS", low), ("P50 ms", percentile(0.5)), ("P95 ms", percentile(0.95)),
                ("P99 ms", percentile(0.99)), ("P99.9 ms", percentile(0.999)), ("最慢帧 ms", percentile(1)),
                ("Jank", has ? Double(jank) : nil), ("BigJank", has ? Double(big) : nil),
                ("Stutter %", has ? 100 * stalled / duration : nil),
                ("Jank /10min 折算", has ? 600 * Double(jank) / duration : nil),
                ("BigJank /10min 折算", has ? 600 * Double(big) / duration : nil),
                ("≥50 ms", intervals.isEmpty ? nil : Double(long50)), ("≥100 ms", intervals.isEmpty ? nil : Double(long100)),
                ("≥200 ms", intervals.isEmpty ? nil : Double(long200)), ("稳帧率 %", stable), ("有效呈现 s", duration)]
    }

    init(_ recording: SampleRecording, range: ClosedRange<Double>? = nil, target: Double = 57) {
        var prev: Sample?
        for s in recording.samples where range?.contains(s.seconds) != false {
            transport.add(s, after: prev)
            powerCadence.add(s)
            var point = s
            point.frameIntervalsNS = recording.raw(s).frameIntervalsNS
            for metric in CaptureMetric.allCases where metric.requested(in: point) {
                let preceding = prev.flatMap { metric.requested(in: $0) ? $0 : nil }
                quality[metric, default: MetricCoverage()].add(point, previous: preceding, metric: metric, target: target)
            }
            prev = s
        }
        recording.walk { e in
            guard range?.contains(e.sampleTime) != false else { return }
            intervals.append(e.ns)
            duration += Double(e.ns) / 1e9
            batches[e.sample, default: Batch()].add(e)
            if e.jank != nil { judged += 1 }
            if e.jank == true {
                events.append(e)
                jank += 1
                stalled += Double(e.ns) / 1e9
            }
            if e.big { big += 1 }
            if e.ns >= 50_000_000 { long50 += 1 }
            if e.ns >= 100_000_000 { long100 += 1 }
            if e.ns >= 200_000_000 { long200 += 1 }
            if slowest.count < 30 || e.ns > (slowest.last?.ns ?? 0) {
                slowest.append(e)
                slowest.sort { $0.ns > $1.ns }
                if slowest.count > 30 { slowest.removeLast() }
            }
        }
        if !Task.isCancelled { intervals.sort() }
    }
}
