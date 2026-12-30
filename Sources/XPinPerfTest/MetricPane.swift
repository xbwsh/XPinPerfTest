import XPinCore
import SwiftUI

/// Size the three default plots to the shortest viewport so adjacent tracks stay aligned.
struct CompactChartHeight: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

struct MetricPane: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var interaction: ChartInteraction
    let panelInset: CGFloat
    var compactHeight: CGFloat?
    private var compact: Bool { compactHeight != nil }
    @AppStorage("metricColumns") private var metricColumns = 2

    @ViewState private var analysis = false

    private struct LowKey: Equatable {
        let first: Int?
        let last: Int?
        let start: Date
        let removed: Int
    }
    @ViewState private var lowResult: (key: LowKey, value: Double?)?

    private var lowKey: LowKey? {
        guard let range = interaction.selection else { return nil }
        let samples = monitor.history.samples(in: range)
        return LowKey(first: samples.first?.id, last: samples.last?.id,
                      start: monitor.recordedAt, removed: monitor.removedCount)
    }

    private var selectedLow: Double? {
        lowResult?.key == lowKey ? lowResult?.value : nil
    }

    var body: some View {
        let window = interaction.selection.map { monitor.history.samples(in: $0) }
        let stats = window.map { monitor.metricIndex.summary($0) }
        VStack(alignment: .leading, spacing: 10) {
            if compact {
                compactSummary(window, stats: stats ?? monitor.metricIndex.all)
                    .contextMenu { chartMenu }
                HStack(spacing: 8) {
                    metricMenu
                    Button { analysis = true } label: { Label("流畅度", systemImage: "waveform.path") }
                        .xpinToolButton().controlSize(.small)
                    Spacer(minLength: 0)
                    if interaction.viewport != ChartViewport() {
                        Button { interaction.viewport = ChartViewport() } label: {
                            Image(systemName: "arrow.left.and.right")
                        }.buttonStyle(.plain).help("恢复全程视图").accessibilityLabel("恢复全程视图")
                    }
                    Label(elapsedTimeText(monitor.recordingDuration), systemImage: "timer")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundStyle(accent).fixedSize()
                }
                let spacing: CGFloat = 9
                let inset: CGFloat = 1
                ScrollView(.vertical) {
                    LazyVStack(spacing: spacing) {
                        ForEach(cards, id: \.self) { item in
                            card(item, height: compactHeight ?? 194, stats: stats)
                        }
                    }
                    .modifier(EditFeedback(revision: monitor.editRevision))
                    .allowsHitTesting(!monitor.editing)
                    .contextMenu { chartMenu }
                    .padding(inset)
                }
                .background {
                    GeometryReader { viewport in
                        let usable = viewport.size.height - 2 * inset - 2 * spacing
                        Color.clear.preference(key: CompactChartHeight.self, value: max(164, floor(usable / 3)))
                    }
                }
                .environmentObject(interaction.cursor)
            } else {
                selectionSummary(window, stats: stats ?? monitor.metricIndex.all)
                    .contextMenu { chartMenu }
                    .padding(.horizontal, panelInset)
                metricToolbar
                    .padding(.horizontal, panelInset)
                    .padding(.top, 8)
                metricGrid(stats)
                    .environmentObject(interaction.cursor)
            }
        }
        .sheet(isPresented: $analysis) {
            FrameAnalysisPane(monitor: monitor, range: interaction.selection)
        }
        .task(id: lowKey) {
            guard let window, let key = lowKey else { lowResult = nil; return }
            // Keep dragging responsive. No new device queries are needed.
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            let value = await monitor.selectionLow(window)
            if !Task.isCancelled { lowResult = (key, value) }
        }
    }

    private var canDelete: Bool {
        guard let range = monitor.selectedRange, !monitor.editing, !monitor.exporting else { return false }
        return !monitor.history.samples(in: range).isEmpty
    }

    private var deleteSelection: some View {
        Button(role: .destructive) {
            Task { await monitor.deleteSelection() }
        } label: {
            Label("删除选区", systemImage: "trash").fixedSize()
        }
        .disabled(!canDelete)
        .help("从这台设备的所有指标中移除选中样本并重新统计，可撤销")
    }

    private var undoDeletion: some View {
        Button {
            Task { await monitor.undoDeletion() }
        } label: {
            Label("撤销删除", systemImage: "arrow.uturn.backward").fixedSize()
        }
        .disabled(monitor.editing || monitor.exporting)
        .help("已移除 \(monitor.removedCount) 条样本，撤销最近一次删除")
    }

    @ViewBuilder private var chartMenu: some View {
        if monitor.selectedRange != nil {
            deleteSelection
            Button("清除选区") { monitor.selectedRange = nil }
        }
        if monitor.canUndoDeletion { undoDeletion }
    }

    private func option(_ metric: OptionalMetric) -> some View {
        Toggle(metric.rawValue, isOn: Binding(
            get: { monitor.optionalMetrics.contains(metric) || (metric == .cpu && monitor.optionalMetrics.contains(.hardware)) },
            set: { enabled in
                if enabled { monitor.optionalMetrics.insert(metric) }
                else { monitor.optionalMetrics.remove(metric) }
            }))
    }

    private var metricMenu: some View {
        Menu {
            Section("默认指标") {
                Text("帧率 · 1% Low · 整机功耗")
            }
            Section(monitor.isArchived ? "已采集指标" : "可选采集") {
                option(.cpu).disabled(monitor.optionalMetrics.contains(.hardware) ||
                                      (monitor.isArchived && monitor.metricIndex.all.cpu.count == 0))
                if monitor.selectedPlatform == .android {
                    option(.temperature).disabled(monitor.isArchived && !monitor.history.contains { $0.batteryCelsius != nil })
                }
            }
            if monitor.selectedPlatform == .android && !monitor.isArchived {
                Section("Excel 附加采集") {
                    option(.hardware)
                }
            }
            Section("由逐帧数据计算") {
                ForEach(OptionalMetric.frameMetrics, id: \.self) { metric in option(metric) }
            }
            if compact {
                Toggle("双电芯 ×2", isOn: $monitor.dualCell).disabled(monitor.exporting)
                if monitor.canUndoDeletion { undoDeletion }
            }
            Button("恢复默认三项") { monitor.optionalMetrics.removeAll() }
                .disabled(monitor.optionalMetrics.isEmpty)
        } label: {
            Label(monitor.isArchived ? "显示指标" : "采集指标", systemImage: "slider.horizontal.3")
        }
        .fixedSize().controlSize(.small).disabled(monitor.editing)
        .help("只更改当前设备。硬件明细包含整机 CPU，从开启后开始记录，Excel 仅列出设备可读的项。帧统计可以回算。")
    }

    private var metricToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                metricHeader
                Spacer(minLength: 0)
                metricActions
                layoutControls
            }
            VStack(alignment: .leading, spacing: 8) {
                metricHeader
                HStack(spacing: 12) {
                    metricActions
                    Spacer(minLength: 0)
                    layoutControls
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                metricHeader
                metricActions
                layoutControls
            }
        }
    }

    private var metricHeader: some View {
        HStack(spacing: 8) {
            Text(monitor.running || monitor.history.isEmpty ? "实时指标" : "采集记录")
                .font(.title3.bold()).fixedSize()
            metricMenu
            HStack(spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    Label("记录时长", systemImage: "timer").fixedSize()
                    Color.clear.frame(width: 0, height: 1)
                }
                .font(.callout.weight(.medium)).foregroundStyle(muted)
                Text(verbatim: elapsedTimeText(monitor.recordingDuration))
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(accent).fixedSize()
            }
            .accessibilityElement(children: .combine)
            .help("当前设备的有效记录时长，不含已删除的时段")
            if interaction.viewport != ChartViewport() {
                Button { interaction.viewport = ChartViewport() } label: {
                    Image(systemName: "arrow.left.and.right").frame(width: 16)
                }
                .xpinToolButton().controlSize(.small)
                .help("恢复全程视图").accessibilityLabel("恢复全程视图")
            }
        }
    }

    private var metricActions: some View {
        HStack(spacing: 8) {
            Button { analysis = true } label: {
                Label("流畅度", systemImage: "waveform.path").fixedSize()
            }
            .xpinToolButton().controlSize(.small)
            if monitor.editing {
                ProgressView().controlSize(.small)
                Text("重新计算中").font(.caption).foregroundStyle(muted)
            } else if monitor.canUndoDeletion {
                undoDeletion.xpinToolButton().controlSize(.small)
            }
        }.fixedSize()
    }

    private var layoutControls: some View {
        HStack(spacing: 16) {
            Toggle(isOn: $monitor.dualCell) {
                Text(monitor.dualCell ? "双电芯 ×2" : "双电芯").font(.callout)
            }
            .toggleStyle(.switch).controlSize(.small)
            .tint(accent).fixedSize().disabled(monitor.editing || monitor.exporting)
            .help("仅在设备上报单电芯功率时开启。当前记录和后续样本的功率统一乘 2，关闭可还原。")
            XPinSegments("指标布局", selection: $metricColumns, options: [1, 2]) {
                $0 == 1 ? "一行一列" : "一行两列"
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 156)
        }.fixedSize()
    }

    private enum Card: Hashable { case fps, low, power, extra(OptionalMetric) }

    private var cards: [Card] {
        let defaults: [Card] = [.fps, .low, .power]
        var selected = monitor.optionalMetrics
        if selected.remove(.hardware) != nil { selected.insert(.cpu) }
        return defaults + OptionalMetric.allCases.filter { selected.contains($0) }.map(Card.extra)
    }

    @ViewBuilder private func card(_ item: Card, height: CGFloat, stats: MetricSummaries?) -> some View {
        switch item {
        case .fps: fpsChart(height, stats?.fps)
        case .low: lowFPSChart(height, stats?.lowFPS)
        case .power: powerChart(height, stats?.power)
        case .extra(.cpu): cpuChart(height, stats?.cpu)
        case .extra(let metric): extraChart(height, metric)
        }
    }

    private func metricGrid(_ stats: MetricSummaries?) -> some View {
        GeometryReader { viewport in
            // Fit the rows to the space left by the fixed controls and selection.
            // A small window scrolls the cards instead of shrinking the plots.
            let spacing: CGFloat = 10
            let columns = metricColumns == 1 ? 1 : 2
            let items = cards
            let rowCount = (items.count + columns - 1) / columns
            let rows = CGFloat(rowCount)
            let borderInset: CGFloat = 1
            let available = viewport.size.height - (rows - 1) * spacing - 2 * borderInset
            let cardHeight = max(columns == 1 ? 232 : 190, floor(available / rows))

            ScrollView(.vertical) {
                LazyVStack(spacing: spacing) {
                    ForEach(0..<rowCount, id: \.self) { row in
                        HStack(spacing: spacing) {
                            ForEach(Array(items.dropFirst(row * columns).prefix(columns)), id: \.self) { item in
                                card(item, height: cardHeight, stats: stats)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .motion(columns, duration: 0.25)
                .modifier(EditFeedback(revision: monitor.editRevision))
                .allowsHitTesting(!monitor.editing)
                .contextMenu { chartMenu }
                // Leave the trailing margin for Macs with always-visible scroll bars.
                .frame(width: max(0, viewport.size.width - 2 * panelInset))
                .padding(.leading, panelInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, borderInset)
            }
        }
    }

    private func extraChart(_ height: CGFloat, _ metric: OptionalMetric) -> some View {
        let key: KeyPath<Sample, Reading>
        let unit: String
        switch metric {
        case .temperature: key = \.temperature; unit = "°C"
        case .frameTime: key = \.frameTime; unit = "ms"
        default:
            key = \Sample.[metric]
            switch metric {
            case .lowTail: unit = "fps"
            case .stutter: unit = "%"
            case .jank, .bigJank: unit = "次"
            default: unit = "ms"
            }
        }
        let stats = interaction.selection.map { MetricSummary(monitor.history.samples(in: $0), metric: key) }
        let peak = monitor.history.lazy.compactMap { $0.chartValue(for: key) }.max() ?? 60
        return MetricChart(height: height, title: metric.rawValue,
                    symbol: metric == .temperature ? "thermometer.medium" : "waveform.path",
                    unit: unit, color: metric == .temperature ? .pink : .orange,
                    samples: monitor.history, metric: key, currentValue: monitor.history.last?[keyPath: key].value,
                    revision: monitor.sampleRevision, axis: metric == .stutter ? .cpu : .power(peak: max(1,peak)), stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
    }

    private func fpsChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "帧率", symbol: "waveform.path.ecg", unit: "fps", color: accent,
                    samples: monitor.history, metric: \.fps, currentValue: monitor.currentFPS?.value,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.frameAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
    }

    private func lowFPSChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "1% Low", symbol: "arrow.down.to.line", unit: "fps", color: lowColor,
                    samples: monitor.history, metric: \.lowFPS, currentValue: monitor.history.last?.lowFPS.value,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.frameAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport, selectedLow: selectedLow)
    }

    private func powerChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "整机功耗", symbol: "bolt.fill", unit: "W", color: powerColor,
                    samples: monitor.history, metric: \.power, currentValue: monitor.metricIndex.displayedPower?.value,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.powerAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport,
                    powerCadence: monitor.metricIndex.powerCadence)
    }

    private func cpuChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "CPU", symbol: "cpu", unit: "%", color: cpuColor,
                    samples: monitor.history, metric: \.cpu, currentValue: monitor.history.last?.cpu.value,
                    revision: monitor.sampleRevision, axis: .cpu, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
    }

    private func compactSummary(_ window: ArraySlice<Sample>?, stats: MetricSummaries) -> some View {
        func value(_ number: Double?, digits: Int = 1) -> String {
            number.map { String(format: "%.*f", digits, $0) } ?? "—"
        }
        let low = window == nil ? monitor.summaryLowFPS?.value : selectedLow
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(window == nil ? "全程统计" : "选区统计").font(.body.weight(.semibold))
                if monitor.dualCell { Text("双电芯 ×2").foregroundStyle(powerColor) }
                Spacer(minLength: 0)
                if let window {
                    Text("\(window.count) 条采样").foregroundStyle(muted)
                    deleteSelection.xpinToolButton().controlSize(.small)
                    Button { monitor.selectedRange = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help("清除选区").accessibilityLabel("清除选区")
                } else if monitor.canUndoDeletion {
                    undoDeletion.xpinToolButton().controlSize(.small)
                } else if stats.fps.minimum != nil, stats.fps.maximum != nil {
                    Text("帧率 \(value(stats.fps.minimum)) – \(value(stats.fps.maximum))")
                        .monospacedDigit().foregroundStyle(muted)
                }
            }
            .font(.callout).lineLimit(1)
            HStack(spacing: 0) {
                compactStat("平均帧率", value(stats.fps.average), "fps", accent)
                Divider().frame(height: 30)
                compactStat("1% Low", value(low), "fps", lowColor)
                Divider().frame(height: 30)
                compactStat("平均功耗", value(stats.power.average, digits: 2), "W", powerColor)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
    }

    private func compactStat(_ label: String, _ value: String, _ unit: String, _ tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(label).font(.callout).foregroundStyle(muted)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(tint)
                Text(unit).font(.caption).foregroundStyle(muted)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func selectionSummary(_ window: ArraySlice<Sample>?, stats: MetricSummaries) -> some View {
        func text(_ value: Double?, format: String = "%.1f") -> String {
            value.map { String(format: format, $0) } ?? "—"
        }
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.dashed").font(.caption2)
                    Text("选区信息").font(.caption.weight(.semibold))
                    if let window, window.count == 1, let original = window.first?.originalSeconds {
                        Text("· 原 \(elapsedTimeText(original))").font(.caption.monospacedDigit())
                    }
                }
                .foregroundStyle(.secondary)
                if let window {
                    if window.isEmpty {
                        Text("选区内无采样").font(.headline)
                        Text("请扩大选区后重试").font(.caption).foregroundStyle(muted)
                    } else {
                        HStack(spacing: 5) {
                            endpoint(window, start: true)
                            Text("–").foregroundStyle(muted)
                            endpoint(window, start: false)
                        }
                        let remaining = monitor.history.durationAfterDeleting(window)
                        Text("\(window.count) 条采样 · 删除后 \(elapsedTimeText(remaining))")
                            .font(.caption.monospacedDigit()).foregroundStyle(muted)
                    }
                } else {
                    Text("全程统计").font(.system(size: 17, weight: .semibold))
                    Text(monitor.history.isEmpty ? "等待采样" : "\(monitor.history.count) 条采样 · 单击选点，拖动框选")
                        .font(.caption.monospacedDigit()).foregroundStyle(muted)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: 202, alignment: .leading)
            .fadingLabel(window != nil, duration: 0.15)
            Rectangle()
                .fill(hairline)
                .frame(width: 1)
                .frame(maxHeight: 72)
            GeometryReader { space in
                let count = space.size.width >= 6 * 76 + 5 * 8 ? 6 : 3
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                    selectionStat("平均帧率", text(stats.fps.average), "fps", accent)
                    selectionStat("最低帧率", text(stats.fps.minimum), "fps", accent)
                    selectionStat("最高帧率", text(stats.fps.maximum), "fps", accent)
                    selectionStat(window == nil ? "1% Low" : "区间 1% Low", text(window == nil ? monitor.history.cumulativeLow?.value : selectedLow), "fps", lowColor)
                        .help("框选后仅计算区间内的逐帧间隔，至少需要 100 个。未框选和 Excel 汇总使用最后统计段的累计结果。")
                    selectionStat("平均功耗", text(stats.power.average, format: "%.2f"), "W", powerColor)
                    if !monitor.optionalMetrics.isDisjoint(with: [.cpu, .hardware]) {
                        selectionStat("平均 CPU", text(stats.cpu.average), "%", cpuColor)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            if window != nil {
                VStack(spacing: 8) {
                    deleteSelection.xpinToolButton()
                    Button {
                        monitor.selectedRange = nil
                    } label: {
                        Label("清除选区", systemImage: "xmark").fixedSize()
                    }
                    .xpinToolButton()
                    .disabled(monitor.editing)
                    .help("取消高亮，恢复全程统计")
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 110)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
        .help(window == nil ? "单击图表选中一条采样，拖动可框选多条。也可以点击 00:00 选中第一条。" :
                  "删除会移除该时段的所有指标。保留的第一条采样从 00:00 开始，1% Low 重新累计。")
    }

    private func endpoint(_ window: ArraySlice<Sample>, start: Bool) -> some View {
        let first = window.startIndex
        let last = window.endIndex - 1
        let index = start ? first : last
        let bounds = start ? 0...last : first...(monitor.history.count - 1)
        let seconds = elapsedTimeText(window[index].seconds)
        let title = start ? "选区起点" : "选区终点"
        let binding = Binding(get: { index }, set: { (next: Int) in
            let data = monitor.history
            let lower = start ? next : first
            let upper = start ? last : next
            guard !monitor.editing, lower <= upper, data.indices.contains(lower),
                  data.indices.contains(upper) else { return }
            monitor.selectedRange = data[lower].seconds...data[upper].seconds
        })
        return HStack(spacing: 3) {
            Text(seconds).font(.system(size: 17, weight: .semibold, design: .monospaced))
            Stepper(title, value: binding, in: bounds)
                .labelsHidden().controlSize(.mini).fixedSize()
                .disabled(monitor.editing)
                .accessibilityValue(seconds)
                .help("逐条微调\(title)")
        }
    }

    private func selectionStat(_ label: String, _ value: String, _ unit: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    .foregroundStyle(color)
                if !unit.isEmpty { Text(unit).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}
