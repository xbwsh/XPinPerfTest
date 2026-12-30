import Foundation

struct ChartPoint: Identifiable, Sendable {
    static let maximumInterval: Double = 2

    let id: Int
    let seconds: Double
    let value: Double
    let segment: Int
    let startsSegment: Bool
    var dashedBefore = false
}

extension Sample {
    // Keep provisional values out of summaries, selections and exports.
    func chartPreview(for metric: KeyPath<Sample, Reading>) -> Double? {
        guard wirelessGap != true, delivery?.disconnected != true else { return nil }
        if metric == \.lowFPS { return lowPreview }
        if metric == \Sample.[OptionalMetric.lowTail] { return tailPreview }
        return nil
    }

    func chartValue(for metric: KeyPath<Sample, Reading>) -> Double? {
        self[keyPath: metric].value ?? chartPreview(for: metric)
    }

    func missingMetricLabel(for metric: KeyPath<Sample, Reading>) -> String {
        if wirelessGap == true || delivery?.disconnected == true { return "断开" }
        if metric == \.lowFPS, let count = pendingLowIntervals {
            return "累计 \(count)/\(SlowFrames.onePercent)"
        }
        if metric == \Sample.[OptionalMetric.lowTail], let count = pendingTailIntervals {
            return "累计 \(count)/\(SlowFrames.oneTenthPercent)"
        }
        if delivery?.frameOnly == true { return "仅帧" }
        if metric == \.power && waitingForPowerRefresh { return "未刷新" }
        return "缺测"
    }

    fileprivate var repeatsDischarge: Bool {
        guard power.value == nil, power.batteryFlowWatts == nil,
              wirelessGap != true, delivery?.disconnected != true, delivery?.frameOnly != true,
              (delivery?.missing ?? 0) == 0 else { return false }
        return power.unchangedDischarge ?? ((powerUpdatedAt ?? 0) > 0 && power.detail.hasPrefix("电池未刷新"))
    }

    // Only a device timestamp can establish continuity for the chart.
    var waitingForPowerRefresh: Bool {
        (powerUpdatedAt ?? 0) > 0 && repeatsDischarge
    }
}

extension Array where Element == Sample {
    /// A dashed line is a visual link between measured endpoints only. Every
    /// intervening tick must explicitly confirm the same discharge snapshot.
    /// Do not assume a fixed iPhone refresh period or connect arbitrary gaps.
    func continuousDischarge(from first: Int, through last: Int) -> Bool {
        let start = self[first], end = self[last]
        guard let t = start.powerUpdatedAt, t > 0, let next = end.powerUpdatedAt, next > t,
              start.power.batteryFlowWatts == nil, end.power.batteryFlowWatts == nil,
              start.wirelessGap != true, start.delivery?.frameOnly != true else { return false }
        for i in (first + 1)...last {
            let s = self[i], prior = self[i - 1]
            guard !s.followsCut, s.wirelessGap != true, s.delivery?.disconnected != true,
                  (s.delivery?.missing ?? 0) == 0, s.delivery?.frameOnly != true,
                  s.id == prior.id + 1, s.seconds > prior.seconds,
                  s.seconds - prior.seconds <= ChartPoint.maximumInterval,
                  s.applicationPID == start.applicationPID, s.sameFrameSegment(as: start),
                  s.fps.layer == start.fps.layer else { return false }
            if i != last && (!s.waitingForPowerRefresh || s.powerUpdatedAt != t) { return false }
        }
        return true
    }

    func chartPoints(for metric: KeyPath<Sample, Reading>, visible: ClosedRange<Double>? = nil) -> [ChartPoint] {
        // Include one neighboring sample on either side so a line crossing
        // the viewport can be clipped at the true chart boundary.
        let isPower = metric == \Sample.power
        let slice: ArraySlice<Sample>
        if let visible {
            let window = samples(in: visible)
            var lo = Swift.max(0, window.startIndex - 1), hi = Swift.min(count, window.endIndex + 1)
            // Zooming into the middle of a refresh cycle should still show
            // the same clipped line between its two real observations.
            if isPower {
                while lo > 0 && lo < count && self[lo].waitingForPowerRefresh { lo -= 1 }
                while hi < count && hi > 0 && self[hi - 1].waitingForPowerRefresh { hi += 1 }
            }
            slice = self[lo..<hi]
        } else {
            slice = self[...]
        }
        var segment = 0
        var previous: Sample?
        var endpointIndex: Int?
        var interrupted = false
        let followsFrames = metric != \Sample.cpu && metric != \Sample.power && metric != \Sample.temperature
        let raw = slice.indices.compactMap { index -> ChartPoint? in
            let sample = self[index]
            let endpoint = endpointIndex.map { self[$0] }
            if sample.wirelessGap == true || sample.delivery?.disconnected == true ||
                (sample.delivery?.missing ?? 0) > 0 ||
                (metric == \Sample.cpu && sample.cpuRequested == false) ||
                (metric == \Sample.temperature && sample.temperatureRequested == false) ||
                (metric == \Sample.power && sample.power.value == nil &&
                    (sample.power.batteryFlowWatts != nil || sample.powerUpdatedAt != nil ||
                     sample.power.detail.contains("刷新时间未知"))) {
                interrupted = true
            }
            if let last = endpoint, !sample.sameFrameSegment(as: last) || sample.fps.layer != last.fps.layer {
                interrupted = true
            }
            guard let value = sample.chartValue(for: metric), value.isFinite else {
                previous = nil
                return nil
            }
            let stampedPower = isPower && (sample.powerUpdatedAt != nil || endpoint?.powerUpdatedAt != nil)
            let linked = stampedPower && endpointIndex.map { continuousDischarge(from: $0, through: index) } == true
            let startsSegment = previous.map {
                (stampedPower && !linked) || sample.seconds - $0.seconds > 1.5 || sample.delivery?.disconnected == true ||
                    (sample.delivery?.missing ?? 0) > 0 ||
                    (followsFrames && !sample.sameFrameSegment(as: $0))
            } ?? true
            if startsSegment { segment += 1 }
            let dashed = stampedPower ? startsSegment && linked : endpoint.map {
                startsSegment && !interrupted && !sample.followsCut && sample.seconds - $0.seconds <= 3.15 &&
                sample.seconds - $0.seconds > 1.5 && sample.id - $0.id <= 3
            } ?? false
            previous = sample
            endpointIndex = index
            interrupted = false
            return ChartPoint(id: sample.id, seconds: sample.seconds, value: value,
                              segment: segment, startsSegment: startsSegment, dashedBefore: dashed)
        }
        // Preserve extrema and breaks in long recordings. Selection and export
        // continue to work on the full sample array.
        guard raw.count > 1200 else { return raw }
        let width = (raw.count + 299) / 300
        var result: [ChartPoint] = []
        var start = 0
        while start < raw.count {
            var stop = start + 1
            var low = start
            var high = start
            // Keep both ends of a splice even when the two points share a line.
            while stop < Swift.min(start + width, raw.count), raw[stop].segment == raw[start].segment,
                  raw[stop].id == raw[stop - 1].id + 1 {
                if raw[stop].value < raw[low].value { low = stop }
                if raw[stop].value > raw[high].value { high = stop }
                stop += 1
            }
            for index in Set([start, low, high, stop - 1]).sorted() { result.append(raw[index]) }
            start = stop
        }
        return result
    }
}

/// Each metric can have its own gaps within the same selected samples.
struct MetricSummary: Sendable {
    private(set) var total = 0
    private(set) var count = 0
    private var sum = 0.0
    private var low = Double.infinity
    private var high = -Double.infinity

    var average: Double? { count > 0 ? sum / Double(count) : nil }
    var minimum: Double? { count > 0 ? low : nil }
    var maximum: Double? { count > 0 ? high : nil }

    init() {}

    init(_ samples: ArraySlice<Sample>, metric: KeyPath<Sample, Reading>) {
        for sample in samples { append(sample[keyPath: metric].value) }
    }

    mutating func append(_ value: Double?) {
        total += 1
        guard let value, value.isFinite else { return }
        count += 1
        sum += value
        low = min(low, value)
        high = max(high, value)
    }

    mutating func merge(_ other: Self) {
        total += other.total
        count += other.count
        sum += other.sum
        low = min(low, other.low)
        high = max(high, other.high)
    }
}

struct MetricSummaries: Sendable {
    var fps = MetricSummary()
    var lowFPS = MetricSummary()
    var cpu = MetricSummary()
    var power = MetricSummary()

    mutating func append(_ sample: Sample) {
        fps.append(sample.fps.value)
        lowFPS.append(sample.lowFPS.value)
        cpu.append(sample.cpu.value)
        power.append(sample.power.value)
    }

    mutating func merge(_ other: Self) {
        fps.merge(other.fps)
        lowFPS.merge(other.lowFPS)
        cpu.merge(other.cpu)
        power.merge(other.power)
    }
}

/// Summarize each full block once. A drag only reads individual samples
/// along the two edges; chart decimation never feeds these statistics.
struct MetricIndex: Sendable {
    private static let blockSize = 64
    private var blocks: [MetricSummaries] = []
    private(set) var all = MetricSummaries()
    private(set) var powerCadence = PowerCadence()
    private(set) var displayedPower: Reading?
    private var displayedPowerStamp: UInt64?

    var frameAxis: MetricAxis { .frames(peak: max(all.fps.maximum ?? 0, all.lowFPS.maximum ?? 0)) }
    var powerAxis: MetricAxis { .power(peak: all.power.maximum ?? 0) }

    mutating func append(_ sample: Sample) {
        // Hold only the displayed watts while iOS repeats the same discharge
        // snapshot. Keep the current wait message and the original sample gap.
        var power = sample.power
        if sample.repeatsDischarge, !sample.followsCut, sample.powerUpdatedAt == displayedPowerStamp {
            power.value = displayedPower?.value
        }
        displayedPower = power
        displayedPowerStamp = sample.powerUpdatedAt

        if all.fps.total.isMultiple(of: Self.blockSize) { blocks.append(MetricSummaries()) }
        blocks[blocks.count - 1].append(sample)
        powerCadence.add(sample)
        all.append(sample)
    }

    func summary(_ slice: ArraySlice<Sample>) -> MetricSummaries {
        if slice.count == all.fps.total { return all }
        var result = MetricSummaries()
        var i = slice.startIndex
        while i < slice.endIndex {
            if i.isMultiple(of: Self.blockSize), i + Self.blockSize <= slice.endIndex {
                result.merge(blocks[i / Self.blockSize])
                i += Self.blockSize
            } else {
                result.append(slice[i])
                i += 1
            }
        }
        return result
    }
}
