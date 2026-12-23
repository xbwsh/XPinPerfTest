import SwiftUI

/// The cursor is local to one chart. Pointer movement must not redraw the
/// sampled series, change the selection, or refresh any other metric.
struct ChartHover: View {
    let plot: MetricPlot
    @ViewState private var cursor: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point): cursor = point
                    case .ended: cursor = nil
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let cursor, CGRect(origin: .zero, size: size).contains(cursor), size.width > 0,
                       let sample = plot.samples.hoverSample(at: plot.visible.time(at: cursor.x / size.width),
                                                             in: plot.visible) {
                        annotation(sample, cursor: cursor, size: size)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    private func annotation(_ sample: Sample, cursor: CGPoint, size: CGSize) -> some View {
        let x = size.width * plot.visible.fraction(at: sample.seconds)
        let value = sample[keyPath: plot.metric].value.flatMap { $0.isFinite ? $0 : nil }
        let gap: CGFloat = 10
        let width = max(0, min(plot.metric == \Sample.fps ? 106 : 136, size.width / 2 - gap))
        let height: CGFloat = 52
        let left = x + gap + width <= size.width ? x + gap : max(0, x - gap - width)
        let top = max(0, min(size.height - height, cursor.y - height / 2))
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            .stroke(plot.color.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            if let value {
                Circle().fill(.white)
                    .overlay(Circle().stroke(plot.color, lineWidth: 2))
                    .frame(width: 7, height: 7)
                    .position(x: x, y: plot.axis.plotY(value, height: size.height))
            }
            tooltip(time: sample.seconds, value: value)
                .frame(width: width, height: height)
                .background(canvas.opacity(0.97), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.white.opacity(0.16)))
                .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                .offset(x: left, y: top)
        }
    }

    private func tooltip(time: Double, value: Double?) -> some View {
        let fps = plot.metric == \Sample.fps
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: elapsedTimeText(time))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(muted)
            HStack(spacing: 4) {
                Circle().fill(plot.color).frame(width: 7, height: 7)
                Text(fps ? "FPS" : plot.title)
                Spacer(minLength: 2)
                if let value {
                    Text(verbatim: plot.format(value)).fontWeight(.bold)
                    if !fps { Text(plot.unit).font(.system(size: 10)).foregroundStyle(muted) }
                } else {
                    Text("缺测").foregroundStyle(muted)
                }
            }
            .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.white)
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 9)
    }
}
