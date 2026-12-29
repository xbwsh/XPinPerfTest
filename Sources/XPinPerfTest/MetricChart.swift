import SwiftUI

struct MetricChart: View {
    let height: CGFloat
    let compact: Bool
    let title: String
    let symbol: String
    let unit: String
    let color: Color
    let samples: [Sample]
    let metric: KeyPath<Sample, Reading>
    let reading: Reading?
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
        let displayValue: Double? = intervalLow ? selectedLow : (selection != nil ? stats?.average : reading?.value)
        let detailText: String? = {
            guard !compact else { return nil }
            if intervalLow {
                return selectedLow == nil ? "区间需至少 100 个有效帧间隔" : "区间最慢 1% · 曲线为累计读数"
            }
            if let stats {
                guard stats.total > 0 else { return "选区内无采样" }
                guard let low = stats.minimum, let high = stats.maximum else { return "选区内无有效读数" }
                return "选区均值 · 范围 \(plot.format(low))–\(plot.format(high))"
            }
            return reading?.detail
        }()

        VStack(alignment: .leading, spacing: height < 190 ? 5 : 9) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: symbol).foregroundStyle(color)
                        Text(title).font(.system(size: 14, weight: .semibold))
                        if intervalLow {
                            Text("选区").font(.caption).foregroundStyle(color)
                        } else if let stats {
                            let coverage = stats.count < stats.total ? " · 有效 \(stats.count)/\(stats.total)" : ""
                            Text("选区\(coverage)")
                                .font(.caption).foregroundStyle(color)
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .help("选区共 \(stats.total) 条采样，\(title)有 \(stats.count) 条有效读数。缺测不参与统计。")
                        } else if let cadence = powerCadence, cadence.total > 0 {
                            Text(cadence.shortText)
                                .font(.caption).foregroundStyle(color)
                                .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                                .help(cadence.explanation)
                        }
                    }
                    if let detailText {
                        Text(detailText).font(.caption).foregroundStyle(muted)
                            .lineLimit(1).truncationMode(.tail).help(detailText)
                    }
                }
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(displayValue.map(plot.format) ?? "—")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(color)
                    Text(unit).font(.caption).foregroundStyle(muted)
                }.fixedSize()
            }.frame(height: detailText == nil ? 32 : 41)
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
                .contentShape(Rectangle())
                .gesture(drag(width: width))
                .onChange(of: dragging == nil) { ended in
                    if ended { dragAnchor = nil }
                }
        }
    }

    private func drag(width: CGFloat) -> some Gesture {
        func range(_ value: DragGesture.Value) -> ClosedRange<Double> {
            let anchor = dragAnchor ?? visible.time(at: value.startLocation.x / width)
            let current = visible.time(at: value.location.x / width)
            return min(anchor, current)...max(anchor, current)
        }
        func update(_ value: DragGesture.Value) {
            let region = range(value)
            let snapped = plot.samples.chartSelection(from: region.lowerBound, to: region.upperBound)
            if selection != snapped { selection = snapped }
        }
        return DragGesture(minimumDistance: 2)
            .updating($dragging) { value, state, _ in state = range(value) }
            .onChanged { value in
                // Incoming samples can move the time axis during a live drag.
                // Keep the timestamp through mouse-up, even if GestureState resets first.
                if dragAnchor == nil { dragAnchor = visible.time(at: value.startLocation.x / width) }
                update(value)
            }
            .onEnded { value in
                if dragAnchor != nil { update(value) }
                dragAnchor = nil
            }
    }
}
