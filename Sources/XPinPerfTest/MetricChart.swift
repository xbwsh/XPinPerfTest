import SwiftUI

struct MetricChart: View {
    let height: CGFloat
    let title: String
    let symbol: String
    let unit: String
    let color: Color
    let samples: [Sample]
    let metric: KeyPath<Sample, Reading>
    let currentValue: Double?
    let revision: UInt64
    let axis: MetricAxis
    let stats: MetricSummary?
    @Binding var selection: ClosedRange<Double>?
    @Binding var viewport: ChartViewport
    var selectedLow: Double? = nil
    var powerCadence: PowerCadence? = nil

    var body: some View {
        let duration = samples.recordingDuration
        let visible = viewport.visible(duration: duration)
        let ticks = ChartViewport.ticks(in: visible)
        let plot = MetricPlot(title: title, unit: unit, color: color, samples: samples,
                              metric: metric, revision: revision, axis: axis, visible: visible, ticks: ticks)
        let intervalLow = selection != nil && metric == \.lowFPS
        let preview = selection == nil ? samples.last?.chartPreview(for: metric) : nil
        let displayValue = intervalLow ? selectedLow : (selection != nil ? stats?.average : currentValue ?? preview)

        VStack(alignment: .leading, spacing: height < 190 ? 5 : 9) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(title).font(.system(size: 14, weight: .semibold))
                if intervalLow {
                    Text(selectedLow == nil ? "选区需 100 个帧间隔" : "选区")
                        .font(.caption).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
                        .help("选区内累计至少 100 个有效帧间隔后才能计算 1% Low。")
                } else if preview != nil, let last = samples.last {
                    Text("暂估 · " + last.missingMetricLabel(for: metric))
                        .font(.caption).foregroundStyle(muted).lineLimit(1).minimumScaleFactor(0.8)
                        .layoutPriority(-1)
                        .help("从保留的第一条采样重新累计。1% Low 不足 100 个、0.1% Low 不足 1000 个有效间隔时，曲线用最慢一帧暂估，不计入汇总。")
                } else if let stats {
                    let coverage = stats.count < stats.total ? " · 有效 \(stats.count)/\(stats.total)" : ""
                    Text("选区\(coverage)")
                        .font(.caption).foregroundStyle(color)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .help(selectionHelp(stats, plot: plot))
                } else if let cadence = powerCadence, cadence.total > 0 {
                    Text(cadence.shortText)
                        .font(.caption).foregroundStyle(color)
                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                        .help(cadence.explanation)
                }
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(displayValue.map(plot.format) ?? "—")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(color)
                    Text(unit).font(.caption).foregroundStyle(muted)
                }.fixedSize()
            }.frame(height: 32)
            GeometryReader { space in
                let width = max(1, space.size.width - MetricPlot.leading - MetricPlot.trailing)
                let height = max(1, space.size.height - 44)
                ZStack(alignment: .topLeading) {
                    plot
                        .equatable()
                        .frame(height: height + 12)
                    VStack(spacing: 0) {
                        ChartSelection(plot: plot, selection: $selection)
                            .frame(height: height + 22)
                        ChartRangeBar(color: color, duration: duration, viewport: $viewport)
                            .frame(height: 16)
                    }
                    .frame(width: width)
                    .background(ChartZoomSurface(duration: duration, viewport: $viewport))
                    .offset(x: MetricPlot.leading, y: 6)
                }
            }
            .allowsHitTesting(!samples.isEmpty)
        }
        .padding(.vertical, height < 190 ? 8 : 14)
        .padding(.horizontal, 16)
        .transaction { $0.animation = nil }
        .frame(height: height)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
    }

    private func selectionHelp(_ stats: MetricSummary, plot: MetricPlot) -> String {
        let counts = "选区共 \(stats.total) 条采样，\(title)有 \(stats.count) 条有效读数。缺测不参与统计。"
        guard let low = stats.minimum, let high = stats.maximum else { return counts }
        return "\(counts)范围 \(plot.format(low))–\(plot.format(high)) \(unit)"
    }
}

/// Drag feedback is separate from the stable grid and series. Statistics and
/// endpoint labels use the actual retained samples, even for a reverse drag.
private struct ChartSelection: View {
    let plot: MetricPlot
    private var visible: ClosedRange<Double> { plot.visible }
    @Binding var selection: ClosedRange<Double>?
    @ViewState private var dragAnchor: Double?
    @GestureState private var dragging: ClosedRange<Double>?

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = max(1, geometry.size.height - 22)
            let color = plot.color
            let labels = ChartTimeLabel.layout(width: width, duration: visible.upperBound,
                                               ticks: plot.ticks, selection: selection) { seconds in
                visible.contains(seconds) ? width * visible.fraction(at: seconds) : nil
            }
            ZStack(alignment: .topLeading) {
                if let range = dragging ?? selection, range.overlaps(visible) {
                    let start = max(0, width * visible.fraction(at: range.lowerBound))
                    let end = min(width, width * visible.fraction(at: range.upperBound))
                    Rectangle()
                        .fill(color.opacity(0.13))
                        .frame(width: max(1, end - start), height: height)
                        .offset(x: start)
                    Path { path in
                        for time in [range.lowerBound, range.upperBound] where visible.contains(time) {
                            let x = width * visible.fraction(at: time)
                            path.move(to: CGPoint(x: x, y: 0))
                            path.addLine(to: CGPoint(x: x, y: height + 4))
                        }
                    }
                    .stroke(color.opacity(0.85), lineWidth: 1)
                }
                ForEach(labels.indices, id: \.self) { index in
                    let label = labels[index]
                    let selected = label.kind == .selection
                    Text(verbatim: label.text)
                        .font(.system(size: 11, weight: label.kind == .tick ? .regular : .semibold, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(selected ? canvas : label.kind == .duration ? color : muted)
                        .frame(width: label.width, height: 18)
                        .background(selected ? color : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .position(x: label.center, y: height + 12)
                }
            }
            .allowsHitTesting(false)
            Color.clear
                .overlay(alignment: .topLeading) {
                    if selection == nil, dragging == nil {
                        ChartHover(plot: plot)
                            .frame(width: width, height: height)
                    }
                }
                .contentShape(Path(CGRect(x: -5, y: 0, width: width + 10, height: height + 22)))
                .gesture(select(width: width, height: height, labels: labels))
                .onChange(of: dragging == nil) { ended in
                    if ended { dragAnchor = nil }
                }
        }
    }

    private func select(width: CGFloat, height: CGFloat, labels: [ChartTimeLabel]) -> some Gesture {
        // The 00:00 text extends right of its tick. Clicking the label should
        // select the first row even on a very dense chart.
        func time(_ point: CGPoint) -> Double {
            if point.y >= height, let label = labels.first(where: { abs($0.center - point.x) <= $0.width / 2 }),
               let tick = label.tickTime { return tick }
            return visible.time(at: point.x / width)
        }
        func range(_ value: DragGesture.Value) -> ClosedRange<Double> {
            let anchor = dragAnchor ?? time(value.startLocation)
            let current = visible.time(at: value.location.x / width)
            return min(anchor, current)...max(anchor, current)
        }
        func update(_ value: DragGesture.Value) {
            let region = range(value)
            let snapped = plot.samples.chartSelection(from: region.lowerBound, to: region.upperBound,
                                                      in: visible, width: width)
            if selection != snapped { selection = snapped }
        }
        let drag = DragGesture(minimumDistance: 2)
            .updating($dragging) { value, state, _ in state = range(value) }
            .onChanged { value in
                // Incoming samples can move the time axis during a live drag.
                // Keep the timestamp through mouse-up, even if GestureState resets first.
                if dragAnchor == nil { dragAnchor = time(value.startLocation) }
                update(value)
            }
            .onEnded { value in
                if dragAnchor != nil { update(value) }
                dragAnchor = nil
            }
        let click = SpatialTapGesture().onEnded { value in
            let sample = plot.samples.chartSample(at: time(value.location), in: visible)
            selection = sample.map { $0.seconds...$0.seconds }
        }
        return drag.exclusively(before: click)
    }
}
