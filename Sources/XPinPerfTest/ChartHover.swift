import XPinCore
import SwiftUI

struct ChartHover: View {
    let plot: MetricPlot
    @EnvironmentObject private var cursor: ChartCursor
    @ViewState private var chartID = UUID()

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point): cursor.move(point, in: size, from: chartID)
                    case .ended: cursor.leave(chartID)
                    }
                }
                .onDisappear { cursor.leave(chartID) }
                .overlay(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        if let position = cursor.position, size.width > 0, size.height > 0,
                           !plot.samples.isEmpty {
                            let time = plot.visible.time(at: position.x)
                            let sample = cursor.sample(in: plot.samples, visible: plot.visible)
                            let x = size.width * plot.visible.fraction(at: sample?.seconds ?? time)
                            let value = sample?.chartValue(for: plot.metric).flatMap { $0.isFinite ? $0 : nil }
                            let reason = value == nil ? sample?.missingMetricLabel(for: plot.metric) ?? "无采样"
                                : (sample?.chartPreview(for: plot.metric) == nil ? "" : "暂估")
                            marker(x: x, value: value, size: size)
                                .transition(.identity)
                            annotation(time: sample?.seconds ?? time, original: sample?.originalSeconds,
                                       x: x, value: value, reason: reason,
                                       cursorY: position.y * size.height, size: size)
                                .transition(.opacity)
                        }
                    }
                    .motion(cursor.position != nil, duration: 0.1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
    }

    private func marker(x: CGFloat, value: Double?, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            .stroke(plot.color.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            if let value {
                Circle().fill(panel)
                    .overlay(Circle().stroke(plot.color, lineWidth: 2))
                    .frame(width: 7, height: 7)
                    .position(x: x, y: plot.axis.plotY(value, height: size.height))
            }
        }
    }

    private func annotation(time: Double, original: Double?, x: CGFloat, value: Double?, reason: String,
                            cursorY: CGFloat, size: CGSize) -> some View {
        let gap: CGFloat = 10
        let low = plot.metric == \Sample.lowFPS || plot.metric == \Sample.[OptionalMetric.lowTail]
        let preferred: CGFloat = low || original != nil ? 174 : plot.metric == \Sample.fps ? 106 : 136
        let width = max(0, min(preferred, max(x, size.width - x) - gap))
        let height: CGFloat = 52
        let left = x + gap + width <= size.width ? x + gap : max(0, x - gap - width)
        let top = max(0, min(size.height - height, cursorY - height / 2))
        let stamp = elapsedTimeText(time) + (original.map { " · 原 " + elapsedTimeText($0) } ?? "")
        return tooltip(stamp: stamp, value: value, reason: reason)
            .frame(width: width, height: height)
            .xpinTooltip()
            .offset(x: left, y: top)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func tooltip(stamp: String, value: Double?, reason: String) -> some View {
        let fps = plot.metric == \Sample.fps
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: stamp)
                .font(.system(size: 11, weight: .medium)).foregroundStyle(muted)
            HStack(spacing: 4) {
                Circle().fill(plot.color).frame(width: 7, height: 7)
                Text(fps ? "FPS" : plot.title)
                Spacer(minLength: 2)
                if let value {
                    if !reason.isEmpty { Text(reason).foregroundStyle(muted) }
                    Text(verbatim: plot.format(value)).fontWeight(.bold)
                    if !fps { Text(plot.unit).font(.system(size: 10)).foregroundStyle(muted) }
                } else {
                    Text(reason).foregroundStyle(muted)
                }
            }
            .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.primary)
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 9)
    }
}
