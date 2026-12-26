import Accessibility
import SwiftUI

/// Only sample, scale and time-window changes invalidate the plotted series.
/// The parent session is keyed by device, and each history edit advances revision.
struct MetricPlot: View, Equatable {
    let title: String
    let unit: String
    let color: Color
    let samples: [Sample]
    let metric: KeyPath<Sample, Reading>
    let revision: UInt64
    let axis: MetricAxis
    let visible: ClosedRange<Double>
    let ticks: [Double]
    static let leading: CGFloat = 34
    static let trailing: CGFloat = 3

    func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(unit == "W" ? 2 : 1)))
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.title == rhs.title && lhs.unit == rhs.unit && lhs.visible == rhs.visible
            && lhs.axis == rhs.axis && lhs.color == rhs.color
    }

    var body: some View {
        let points = samples.chartPoints(for: metric, visible: visible)
        Canvas { context, size in
            let gutter = Self.leading
            let width = max(1, size.width - gutter - Self.trailing)
            let baseline = size.height - 6
            let height = max(1, baseline - 6)
            func x(_ seconds: Double) -> CGFloat { gutter + width * visible.fraction(at: seconds) }
            func y(_ value: Double) -> CGFloat { 6 + axis.plotY(value, height: height) }
            var grid = Path()
            for value in axis.ticks {
                let row = y(value)
                grid.move(to: CGPoint(x: gutter, y: row))
                grid.addLine(to: CGPoint(x: gutter + width, y: row))
                let label = Text(verbatim: value.formatted(.number.precision(.fractionLength(0...3))))
                    .font(.system(size: 11)).monospacedDigit().foregroundColor(muted)
                context.draw(label, at: CGPoint(x: gutter - 5, y: row), anchor: .trailing)
            }
            context.stroke(grid, with: .color(.primary.opacity(0.115)), lineWidth: 0.7)
            if metric == \Sample.frameTime || metric == \Sample.fps {
                var stalls = Path()
                for sample in samples.samples(in: visible) where (sample.jankCount ?? 0) > 0 {
                    let px = x(sample.seconds)
                    stalls.move(to: CGPoint(x: px, y: 6))
                    stalls.addLine(to: CGPoint(x: px, y: baseline))
                }
                context.stroke(stalls, with: .color(.red.opacity(0.65)), lineWidth: 1.2)
            }
            var vertical = Path()
            for tick in ticks {
                vertical.move(to: CGPoint(x: x(tick), y: 6))
                vertical.addLine(to: CGPoint(x: x(tick), y: baseline))
            }
            context.stroke(vertical, with: .color(.primary.opacity(0.085)), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

            var bridges = Path()
            var line = Path()
            var area = Path()
            var markers = Path()
            var lastX: CGFloat?
            for (index, point) in points.enumerated() {
                let location = CGPoint(x: x(point.seconds), y: y(point.value))
                if point.dashedBefore && index > 0 {
                    let before = points[index - 1]
                    bridges.move(to: CGPoint(x: x(before.seconds), y: y(before.value)))
                    bridges.addLine(to: location)
                }
                if point.startsSegment {
                    if let lastX { area.addLine(to: CGPoint(x: lastX, y: baseline)) }
                    area.move(to: CGPoint(x: location.x, y: baseline))
                    line.move(to: location)
                } else {
                    line.addLine(to: location)
                }
                area.addLine(to: location)
                lastX = location.x
                let final = index == points.count - 1
                if visible.contains(point.seconds), points.count < 50 || point.startsSegment || final {
                    let radius: CGFloat = final ? 2.6 : 1.5
                    markers.addEllipse(in: CGRect(x: location.x - radius, y: location.y - radius,
                                                  width: 2 * radius, height: 2 * radius))
                }
            }
            if let lastX { area.addLine(to: CGPoint(x: lastX, y: baseline)) }
            var plot = context
            plot.clip(to: Path(CGRect(x: gutter, y: 0, width: width, height: baseline + 1)))
            let fill = Gradient(colors: [color.opacity(0.2), color.opacity(0.01)])
            plot.fill(area, with: .linearGradient(fill, startPoint: .zero, endPoint: CGPoint(x: 0, y: baseline)))
            plot.stroke(bridges, with: .color(color.opacity(0.65)), style: StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
            plot.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
            context.fill(markers, with: .color(color))
        }
        .accessibilityElement()
        .accessibilityChartDescriptor(SeriesDescriptor(title: title, unit: unit, axis: axis, visible: visible,
                                                       ticks: ticks, points: points))
    }
}

private struct SeriesDescriptor: AXChartDescriptorRepresentable {
    let title: String
    let unit: String
    let axis: MetricAxis
    let visible: ClosedRange<Double>
    let ticks: [Double]
    let points: [ChartPoint]

    func makeChartDescriptor() -> AXChartDescriptor {
        let x = AXNumericDataAxisDescriptor(title: "时间", range: visible.span > 0 ? visible : 0...1,
                                             gridlinePositions: ticks, valueDescriptionProvider: elapsedTimeText)
        let y = AXNumericDataAxisDescriptor(title: title, range: 0...axis.upper, gridlinePositions: axis.ticks) {
            "\($0.formatted(.number.precision(.fractionLength(0...2)))) \(unit)"
        }
        let series = AXDataSeriesDescriptor(name: title, isContinuous: true, dataPoints: points.compactMap {
            visible.contains($0.seconds) ? AXDataPoint(x: $0.seconds, y: $0.value) : nil
        })
        return AXChartDescriptor(title: "\(title)走势", xAxis: x, yAxis: y, series: [series])
    }
}
