import Foundation

/// Pin the duration to the right edge, then fit selection times and regular ticks.
struct ChartTimeLabel {
    enum Kind { case tick, selection, duration }

    let text: String
    let center: CGFloat
    let width: CGFloat
    let kind: Kind
    let tickTime: Double?

    private static let spacing: CGFloat = 5

    private func overlaps(_ other: Self) -> Bool {
        abs(center - other.center) < (width + other.width) / 2 + Self.spacing
    }

    static func layout(width: CGFloat, duration: Double, ticks: [Double], selection: ClosedRange<Double>?,
                       position: (Double) -> CGFloat?) -> [Self] {
        guard width > 0 else { return [] }
        func label(_ text: String, at x: CGFloat, kind: Kind, limit: CGFloat, tickTime: Double? = nil) -> Self {
            // Monospaced 11 pt time labels, with padding on the colored badges.
            let size = min(limit, CGFloat(text.count) * 7 + (kind == .selection ? 10 : 0))
            let center = min(limit - size / 2, max(size / 2, x))
            return Self(text: text, center: center, width: size, kind: kind, tickTime: tickTime)
        }

        let total = label(elapsedTimeText(duration), at: width, kind: .duration, limit: width, tickTime: duration)
        var labels = [total]
        let first = selection.flatMap { position($0.lowerBound) }
        let last = selection.flatMap { position($0.upperBound) }
        if let selection, let left = first, let right = last {
            // A selection ending at the last displayed second doubles as the
            // duration label. Otherwise keep its badges clear of the duration.
            let endText = elapsedTimeText(selection.upperBound)
            let sharesEnd = endText == total.text
            let limit = sharesEnd ? width : width - total.width - spacing
            guard limit > 0 else { return labels }
            if sharesEnd { labels.removeAll() }
            let start = label(elapsedTimeText(selection.lowerBound), at: left, kind: .selection, limit: limit)
            let end = label(endText, at: sharesEnd ? width : right, kind: .selection, limit: limit)
            if start.overlaps(end) || start.text == end.text {
                let text = start.text == end.text ? start.text : "\(start.text)–\(end.text)"
                labels.append(label(text, at: sharesEnd ? width : (left + right) / 2, kind: .selection, limit: limit))
            } else {
                labels += [start, end]
            }
        } else if let selection, let x = first ?? last {
            // A clipped edge is not a selection endpoint.
            let time = elapsedTimeText(first != nil ? selection.lowerBound : selection.upperBound)
            if time == total.text { labels.removeAll() }
            let limit = labels.isEmpty ? width : width - total.width - spacing
            if limit > 0 { labels.append(label(time, at: x, kind: .selection, limit: limit)) }
        }
        for time in ticks where time < duration {
            let text = elapsedTimeText(time)
            guard !labels.contains(where: { $0.text == text }), let x = position(time) else { continue }
            let tick = label(text, at: x, kind: .tick, limit: width, tickTime: time)
            if !labels.contains(where: tick.overlaps) { labels.append(tick) }
        }
        return labels
    }
}
