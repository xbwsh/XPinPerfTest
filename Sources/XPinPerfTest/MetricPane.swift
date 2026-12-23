import XPinCore
import SwiftUI

struct MetricPane: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var interaction: ChartInteraction
    let panelInset: CGFloat
    @AppStorage("metricColumns") private var metricColumns = 2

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
            selectionSummary(window, stats: stats ?? monitor.metricIndex.all)
                .contextMenu { chartMenu }
                .padding(.horizontal, panelInset)
            metricToolbar
                .padding(.horizontal, panelInset)
                .padding(.top, 8)
            metricGrid(stats)
                .environmentObject(interaction.cursor)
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

    private var metricToolbar: some View {
        HStack(spacing: 12) {
            Text(monitor.running || monitor.history.isEmpty ? "实时指标" : "采集记录")
                .font(.title3.bold()).fixedSize()
            Rectangle().fill(hairline).frame(width: 1, height: 18)
            HStack(spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    Label("记录时长", systemImage: "timer").fixedSize()
                    Image(systemName: "timer").accessibilityLabel("记录时长")
                }
                .font(.callout.weight(.medium)).foregroundStyle(muted)
                Text(verbatim: elapsedTimeText(monitor.recordingDuration))
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(accent).fixedSize()
            }
            .accessibilityElement(children: .combine)
            .help("当前设备的有效记录时长，不含已删除的时段")
            if interaction.viewport != ChartViewport() {
                Button { interaction.viewport = ChartViewport() } label: {
                    Image(systemName: "arrow.left.and.right").frame(width: 16)
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help("恢复全程视图").accessibilityLabel("恢复全程视图")
            }
            Spacer(minLength: 0)
            if monitor.editing {
                ProgressView().controlSize(.small)
                Text("重新计算中").font(.caption).foregroundStyle(muted)
            } else if monitor.canUndoDeletion {
                undoDeletion.buttonStyle(.bordered).controlSize(.small)
            }
            Toggle(isOn: $monitor.dualCell) {
                Text(monitor.dualCell ? "双电芯 ×2" : "双电芯").font(.callout)
            }
            .toggleStyle(.switch).controlSize(.small)
            .tint(accent).fixedSize().disabled(monitor.editing || monitor.exporting)
            .help("仅在设备上报单电芯功率时开启。当前记录和后续样本的功率统一乘 2，关闭可还原。")
            Picker("指标布局", selection: $metricColumns) {
                Text("一行一列").tag(1)
                Text("一行两列").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
        }
    }

    private enum Card { case fps, low, power, cpu }

    private func metricGrid(_ stats: MetricSummaries?) -> some View {
        GeometryReader { viewport in
            // Fit the rows to the space left by the fixed controls and selection.
            // A small window scrolls the cards instead of shrinking the plots.
            let spacing: CGFloat = 10
            let columns = metricColumns == 1 ? 1 : 2
            let rows = CGFloat(4 / columns)
            let borderInset: CGFloat = 1
            let available = viewport.size.height - (rows - 1) * spacing - 2 * borderInset
            let cardHeight = max(columns == 1 ? 232 : 190, floor(available / rows))
            let grid = Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns)

            ScrollView(.vertical) {
                LazyVGrid(columns: grid, spacing: spacing) {
                    ForEach(columns == 1 ? [Card.fps, .low, .power, .cpu] : [.fps, .power, .low, .cpu], id: \.self) { card in
                        switch card {
                        case .fps: fpsChart(cardHeight, stats?.fps)
                        case .low: lowFPSChart(cardHeight, stats?.lowFPS)
                        case .power: powerChart(cardHeight, stats?.power)
                        case .cpu: cpuChart(cardHeight, stats?.cpu)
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

    private func fpsChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "帧率", symbol: "waveform.path.ecg", unit: "fps", color: accent,
                    samples: monitor.history, metric: \.fps, reading: monitor.currentFPS,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.frameAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
    }

    private func lowFPSChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "1% Low", symbol: "arrow.down.to.line", unit: "fps", color: lowColor,
                    samples: monitor.history, metric: \.lowFPS, reading: monitor.history.last?.lowFPS,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.frameAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport, selectedLow: selectedLow)
    }

    private func powerChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "整机功耗", symbol: "bolt.fill", unit: "W", color: powerColor,
                    samples: monitor.history, metric: \.power, reading: monitor.history.last?.power,
                    revision: monitor.sampleRevision, axis: monitor.metricIndex.powerAxis, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
    }

    private func cpuChart(_ height: CGFloat, _ stats: MetricSummary?) -> some View {
        MetricChart(height: height, title: "CPU", symbol: "cpu", unit: "%", color: cpuColor,
                    samples: monitor.history, metric: \.cpu, reading: monitor.history.last?.cpu,
                    revision: monitor.sampleRevision, axis: .cpu, stats: stats,
                    selection: $interaction.selection, viewport: $interaction.viewport)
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
                    Text(monitor.history.isEmpty ? "等待采样" : "\(monitor.history.count) 条采样 · 拖动图表框选")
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
                    selectionStat("平均 CPU", text(stats.cpu.average), "%", cpuColor)
                }
                .frame(maxHeight: .infinity)
            }
            if window != nil {
                Button {
                    monitor.selectedRange = nil
                } label: {
                    Label("清除选区", systemImage: "xmark").fixedSize()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(monitor.editing)
                .help("取消高亮，恢复全程统计")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 110)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
        .help(window == nil ? "全程统计使用所有保留的采样，缩放只改变显示范围。拖动图表查看区间，右键可删除选中时段。" :
                  "按选区内各项有效读数统计。右键可删除选中时段。")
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
