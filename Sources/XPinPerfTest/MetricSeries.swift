import Foundation

struct ChartPoint: Identifiable, Sendable {
    static let maximumInterval: Double = 2

    let id: Int
    let seconds: Double
    let value: Double
    let segment: Int
    let startsSegment: Bool
}

extension Array where Element == Sample {
    func chartPoints(for metric: KeyPath<Sample, Reading>, visible: ClosedRange<Double>? = nil) -> [ChartPoint] {
        // Include one neighboring sample on either side so a line crossing
        // the viewport can be clipped at the true chart boundary.
        let slice: ArraySlice<Sample>
        if let visible {
            let window = samples(in: visible)
            slice = self[Swift.max(0, window.startIndex - 1)..<Swift.min(count, window.endIndex + 1)]
        } else {
            slice = self[...]
        }
        var segment = 0
        var previous: Sample?
        let followsFrames = metric == \Sample.fps || metric == \Sample.lowFPS
        let raw = slice.compactMap { sample -> ChartPoint? in
            guard let value = sample[keyPath: metric].value, value.isFinite else {
                previous = nil
                return nil
            }
            // Use edited time. A cut alone does not mean a missing reading.
            let startsSegment = previous.map {
                sample.seconds - $0.seconds > ChartPoint.maximumInterval ||
                    (followsFrames && !sample.sameFrameSegment(as: $0))
            } ?? true
            if startsSegment { segment += 1 }
            previous = sample
            return ChartPoint(id: sample.id, seconds: sample.seconds, value: value,
                              segment: segment, startsSegment: startsSegment)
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

    var frameAxis: MetricAxis { .frames(peak: max(all.fps.maximum ?? 0, all.lowFPS.maximum ?? 0)) }
    var powerAxis: MetricAxis { .power(peak: all.power.maximum ?? 0) }

    mutating func append(_ sample: Sample) {
        if all.fps.total.isMultiple(of: Self.blockSize) { blocks.append(MetricSummaries()) }
        blocks[blocks.count - 1].append(sample)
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
