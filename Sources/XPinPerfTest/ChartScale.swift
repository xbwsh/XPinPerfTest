import Foundation

struct MetricAxis: Equatable, Sendable {
    let ticks: [Double]
    let upper: Double

    static let cpu = MetricAxis(ticks: [0, 25, 50, 75, 100], upper: 100)
    static let gameRates: [Double] = [30, 45, 60, 90, 120, 144, 165, 185, 240]

    func plotY(_ value: Double, height: CGFloat) -> CGFloat {
        height * (1 - value / upper)
    }

    /// Reference lines describe game modes, not limits on measured values.
    /// An extra 6% leaves room for timing jitter and the last-point marker.
    static func frames(peak: Double) -> Self {
        let value = peak.isFinite && peak > 0 ? peak : 60
        let tier = gameRates.first { value <= $0 + max(1, $0 * 0.02) }
            ?? ceil(value / 30) * 30
        let step: Double
        if tier.truncatingRemainder(dividingBy: 4) == 0 { step = tier / 4 }
        else if tier.truncatingRemainder(dividingBy: 3) == 0 { step = tier / 3 }
        else { step = (tier / 40).rounded() * 10 }
        var marks = stride(from: 0.0, to: tier - step * 0.5, by: step).map { $0 }
        marks.append(tier)
        return Self(ticks: marks, upper: tier * 1.06)
    }

    static func power(peak: Double) -> Self {
        let value = peak.isFinite && peak > 0 ? max(0.1, peak) : 5
        // Choose a readable interval close to a quarter of the measured range.
        let ideal = value / 4
        let unit = pow(10, floor(log10(ideal)))
        let steps = [1.0, 2, 2.5, 5, 10].map { $0 * unit }
        let step = steps.first { $0 * 5 >= value } ?? unit * 10
        let count = max(1, Int(ceil(value / step)))
        return Self(ticks: (0...count).map { Double($0) * step }, upper: Double(count) * step * 1.06)
    }
}

/// Keep the two grips operable even for a three-second view of an hour-long recording.
struct ChartThumb {
    let left: CGFloat
    let width: CGFloat
    let secondsPerPoint: Double

    init(track: CGFloat, visible: ClosedRange<Double>, duration: Double) {
        guard track > 0, duration > visible.span else {
            left = 0
            width = max(0, track)
            secondsPerPoint = 0
            return
        }
        width = min(track, max(28, track * visible.span / duration))
        let travel = track - width
        left = travel * (visible.lowerBound / (duration - visible.span))
        secondsPerPoint = travel > 0 ? (duration - visible.span) / travel : 0
    }

    func drag(at x: CGFloat) -> ChartViewport.Drag {
        if abs(x - left) <= 9 { return .start }
        if abs(x - left - width) <= 9 { return .end }
        return .pan
    }
}

/// All four metrics share a time window. A view pinned at the right follows
/// new samples. Panning back to an earlier interval freezes that interval.
struct ChartViewport: Equatable, Sendable {
    private var interval: ClosedRange<Double>?
    private var followsLatest = false
    static let minimumSpan: Double = 3

    func visible(duration: Double) -> ClosedRange<Double> {
        guard let interval, duration > interval.span else { return 0...max(0, duration) }
        if followsLatest || interval.upperBound > duration { return (duration - interval.span)...duration }
        return interval
    }

    mutating func show(start: Double, length: Double, duration: Double) {
        let span = max(Self.minimumSpan, length)
        guard span < duration - 0.0001 else { self = Self(); return }
        let lower = min(max(0, start), duration - span)
        interval = lower...min(duration, lower + span)
        followsLatest = lower + span >= duration - 0.0001
    }

    mutating func zoom(factor: Double, anchor: Double, duration: Double) {
        guard factor.isFinite, factor > 0, duration > Self.minimumSpan else { return }
        let old = visible(duration: duration)
        let length = min(duration, max(Self.minimumSpan, old.span / factor))
        let position = min(1, max(0, anchor))
        show(start: old.lowerBound + (old.span - length) * position, length: length, duration: duration)
    }

    enum Drag: Equatable { case start, end, pan }

    mutating func drag(_ mode: Drag, from original: ClosedRange<Double>, by shift: Double, duration: Double) {
        switch mode {
        case .start:
            let lower = max(0, min(original.upperBound - Self.minimumSpan, original.lowerBound + shift))
            show(start: lower, length: original.upperBound - lower, duration: duration)
        case .end:
            let upper = min(duration, original.upperBound + shift)
            show(start: original.lowerBound, length: upper - original.lowerBound, duration: duration)
        case .pan:
            show(start: original.lowerBound + shift, length: original.span, duration: duration)
        }
    }

    static func ticks(in visible: ClosedRange<Double>) -> [Double] {
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400]
        let step = steps.first { $0 * 5 >= visible.span } ?? max(86400, ceil(visible.span / 5))
        var result = [visible.lowerBound]
        var value = (floor(visible.lowerBound / step) + 1) * step
        while value < visible.upperBound - 0.0001 {
            result.append(value)
            value += step
        }
        return result
    }
}

extension ClosedRange where Bound == Double {
    var span: Double { upperBound - lowerBound }

    func time(at fraction: Double) -> Double {
        lowerBound + Swift.min(1, Swift.max(0, fraction)) * span
    }

    func fraction(at time: Double) -> Double {
        span > 0 ? (time - lowerBound) / span : 0
    }
}
