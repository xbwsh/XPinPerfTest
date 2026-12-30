import XPinCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Measure before applying shared heights. Android dividers line up, and
/// all charts start at the same height even on mixed-platform boards.
struct CompactControlHeights: PreferenceKey, Equatable {
    var actions: CGFloat = 0
    var card: CGFloat = 0
    static let defaultValue = Self()
    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.actions = max(value.actions, next.actions)
        value.card = max(value.card, next.card)
    }
}

struct SessionPane: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let openThermal: (ThermalRecord?) -> Void
    var showBoard: (() -> Void)?
    var expand: (() -> Void)?
    var columnWidth: CGFloat = 354
    var controlHeights = CompactControlHeights()
    var chartHeight: CGFloat = 194
    private var compact: Bool { expand != nil }
    // With an Android neighbour, use the space beside its enhancement
    // readings for the existing sample count, start time and FPS layer.
    private var separateProgress: Bool {
        compact && monitor.running && monitor.selectedPlatform != .android && controlHeights.actions > 0
    }
    private var inlineActions: Bool { compact && columnWidth >= 744 && !separateProgress }
    @ViewState private var exported = false
    private let panelInset: CGFloat = 24
    @ViewState private var showResetConfirm = false
    @ViewState private var deletion: UUID?
    private enum PickerOrigin: Identifiable {
        case list, foreground
        var id: Self { self }
    }
    @ViewState private var pickerOrigin: PickerOrigin?
    @ViewState private var applicationSearch = ""
    @ViewState private var showFPSLayers = false
    @ViewState private var detailedFPSLayer: String?

    private var harmonyTarget: TestDevice? {
        guard let target = monitor.harmonyForegroundTarget, center.otherRecording(on: monitor) == nil else { return nil }
        return target
    }

    var body: some View {
        let harmonyTarget = pickerOrigin == nil ? self.harmonyTarget : nil
        Group {
            if compact {
                VStack(spacing: 10) {
                    titleBar
                    controls
                    MetricPane(monitor: monitor, interaction: monitor.chartInteraction, panelInset: 0,
                               compactHeight: chartHeight)
                }
                .padding(.horizontal, columnWidth >= 560 ? 16 : 12)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 18) {
                        titleBar
                        controls
                    }
                    .padding(.horizontal, panelInset)
                    MetricPane(monitor: monitor, interaction: monitor.chartInteraction, panelInset: panelInset)
                }
            }
        }
        .padding(.top, compact ? 12 : 24)
        .padding(.bottom, compact ? 8 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: monitor.exportSuccessRevision) { _ in exported = true }
        .onChange(of: monitor.exporting) { if $0 { exported = false } }
        .task(id: exported) {
            guard exported else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { exported = false }
        }
        .task(id: monitor.layerTarget) { await monitor.watchLayers(for: monitor.layerTarget) }
        .task(id: harmonyTarget) {
            guard let harmonyTarget else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                while !Task.isCancelled {
                    let deadline = ContinuousClock.now + .seconds(3)
                    await monitor.pollHarmonyForeground(for: harmonyTarget)
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
            } catch { return }
        }
        .alert("重置这台设备的记录？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { if monitor.running { center.reset(monitor) } }
        } message: {
            let warning = monitor.hasUnexportedChanges ? "这份记录有尚未导出的数据，重置后无法恢复。\n" : ""
            Text(warning + resetConfirmationText)
        }
    }

    private var titleBar: some View {
        let device = monitor.device
        let inline = compact && columnWidth >= 640
        // Allow for both replay and capture without squeezing the model or OS.
        let stackActions = !compact && columnWidth < (showBoard == nil ? 820 : 920)
        let header = stackActions ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                  : AnyLayout(HStackLayout(spacing: compact ? 8 : 10))
        let layout = inline || stackActions ? AnyLayout(HStackLayout(spacing: 12))
                                            : AnyLayout(VStackLayout(alignment: .leading, spacing: compact ? 5 : 7))
        let system = device.systemLabel
        let shortSystem = system.range(of: " (").map { String(system[..<$0.lowerBound]) } ?? system
        let issue = center.harmonyLinkIssue(for: monitor)
        let status = issue?.label ?? (monitor.isArchived ? "历史记录" : monitor.connection == .offline ? "已断开" :
            monitor.connection == .checking ? "检测中" :
            monitor.running ? "监控中" : monitor.history.isEmpty ? "待采集" : "已停止")
        let color = issue != nil ? warningColor : monitor.isArchived || monitor.connection == .checking ? muted :
            monitor.connection == .offline ? warningColor : monitor.running ? accent : muted
        let badge = HStack(spacing: 5) {
            StatusDot(live: monitor.running && monitor.connection == .online)
            Text(status).font(.system(size: 11, weight: .medium)).fadingLabel(status)
        }
        .foregroundStyle(color).padding(.horizontal, 9).frame(height: 22)
        .background(color.opacity(0.1), in: Capsule())
        .fixedSize()
        return header {
            layout {
                HStack(spacing: compact ? 8 : 10) {
                    Text(center.displayName(for: device))
                        .font(.system(size: compact ? 17 : 23, weight: .semibold)).lineLimit(1)
                        .minimumScaleFactor(compact ? 0.82 : 1)
                        .truncationMode(compact ? .tail : .middle).help(center.displayLabel(for: device))
                    if compact && !inline {
                        Spacer(minLength: 0)
                        thermalButtons
                    } else {
                        badge
                    }
                }
                .frame(minHeight: compact ? 22 : nil, alignment: .leading)
                if inline || stackActions { Spacer(minLength: 0) }
                HStack(spacing: 8) {
                    Label {
                        Text(device.transport ?? "USB")
                    } icon: {
                        Image(systemName: device.isWireless ? "wifi" : "cable.connector")
                            .frame(width: 15, height: 14)
                    }
                    .fixedSize()
                    Text("·")
                    Text(compact ? shortSystem : system).lineLimit(1)
                        .truncationMode(.tail).help(system)
                    if compact && !inline { badge }
                }.foregroundStyle(muted).font(.system(size: 12))
            }.frame(maxWidth: .infinity, alignment: .leading)
            if inline {
                Divider().frame(height: 18).padding(.horizontal, 3)
            } else if !compact && !stackActions {
                Spacer(minLength: 5)
            }
            HStack(spacing: compact ? 8 : 10) {
                titleActions(inline: inline, stackActions: stackActions)
            }
            .fixedSize(horizontal: !stackActions, vertical: false)
        }.frame(minHeight: inline ? 30 : nil)
    }

    @ViewBuilder private func titleActions(inline: Bool, stackActions: Bool) -> some View {
        if let showBoard {
            Button(action: showBoard) { Label("多机并排", systemImage: "rectangle.split.3x1") }
                .buttonStyle(MonitorButtonStyle()).fixedSize()
        }
        if !compact || inline { thermalButtons }
        if stackActions { Spacer(minLength: 0) }
        if let expand {
            Button(action: expand) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .frame(width: 23, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(muted)
                .help("单独查看这台设备").accessibilityLabel("单独查看这台设备")
            Menu {
                ForEach(FrameExport.allCases, id: \.self) { format in
                    Button(format.rawValue) { center.exportExcel(monitor, format: format) }
                        .disabled(monitor.history.isEmpty || monitor.exporting || monitor.editing)
                }
                Divider()
                Button(monitor.running || !monitor.hasRecording ? "重置" : "删除记录", role: .destructive) {
                    if monitor.running { showResetConfirm = true } else { deletion = monitor.recordID }
                }
                .disabled(!monitor.canReset || monitor.exporting)
            } label: {
                Image(systemName: exported ? "checkmark.circle.fill" : "ellipsis.circle")
                    .frame(width: 23, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("导出或重置这台设备的记录").accessibilityLabel("设备记录操作")
            .modifier(DeleteRecordConfirmation(center: center, monitor: monitor, deletion: $deletion, edge: .bottom))
        } else {
            recordActions
        }
    }

    private var thermalButtons: some View {
        DeviceThermalButtons(session: monitor.thermal, running: monitor.running,
                             configurable: !monitor.isArchived && monitor.connection != .offline,
                             compact: compact, open: openThermal)
            .disabled(monitor.editing || monitor.exporting)
    }

    @ViewBuilder private var recordActions: some View {
        Button {
            if monitor.running { showResetConfirm = true } else { deletion = monitor.recordID }
        } label: {
            Label(monitor.running || !monitor.hasRecording ? "重置" : "删除记录",
                  systemImage: monitor.running || !monitor.hasRecording ? "arrow.counterclockwise" : "trash")
        }
        .foregroundStyle(monitor.running || !monitor.hasRecording ? Color.primary : XPin.danger)
        .buttonStyle(MonitorButtonStyle()).disabled(!monitor.canReset || monitor.exporting)
        .modifier(DeleteRecordConfirmation(center: center, monitor: monitor, deletion: $deletion, edge: .bottom))
        Menu {
            ForEach(FrameExport.allCases, id: \.self) { format in
                Button(format.rawValue) { center.exportExcel(monitor, format: format) }
            }
        } label: {
            HStack(spacing: 5) {
                if monitor.exporting {
                    ProgressView().controlSize(.small)
                    Text("导出中")
                } else {
                    Label(exported ? "已导出" : "导出 Excel",
                          systemImage: exported ? "checkmark.circle.fill" : "square.and.arrow.up")
                }
            }
            .frame(minWidth: 76)
            .fadingLabel(monitor.exporting ? 2 : exported ? 1 : 0)
        } primaryAction: { center.exportExcel(monitor) }
        .keyboardShortcut("e", modifiers: .command)
        .buttonStyle(MonitorButtonStyle(tint: accent))
        .disabled(monitor.history.isEmpty || monitor.exporting || monitor.editing)
    }

    private var applicationControls: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            if monitor.isArchived {
                appTarget
                Label("采集时间 " + monitor.recordedAt.formatted(date: .abbreviated, time: .standard),
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(muted).frame(minHeight: 24)
            } else if monitor.connection == .offline {
                let status = monitor.history.isEmpty ? "已删除全部采样，可在下方撤销删除。" :
                    "已保留「\(monitor.recordedApp)」的记录，可继续查看或导出。"
                Label(status, systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(muted)
                    .lineLimit(2).help(status)
            } else {
                HStack(spacing: inlineActions ? 14 : 10) {
                    appTarget
                        .frame(minWidth: inlineActions ? 180 : nil)
                        .disabled(monitor.editing || monitor.exporting)
                    if inlineActions {
                        compactActions.layoutPriority(1)
                    } else if !compact && !monitor.running {
                        applicationButtons.buttonStyle(MonitorButtonStyle())
                    }
                    recordButton
                }
                if compact {
                    if !inlineActions && !separateProgress { compactActions }
                    if monitor.selectedPlatform == .android, !monitor.layerMessage.isEmpty,
                       monitor.selectedFPSLayer != nil || !monitor.running || monitor.currentFPS?.layer == nil {
                        message(monitor.layerMessage, color: muted)
                    }
                    if let issue = center.harmonyLinkIssue(for: monitor) {
                        message(issue.message, color: warningColor)
                    } else if !monitor.sessionMessage.isEmpty {
                        message(monitor.sessionMessage, color: monitor.running ? muted : warningColor)
                    }
                } else if monitor.selectedPlatform != .iPhone || !monitor.sessionMessage.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        if let issue = center.harmonyLinkIssue(for: monitor) {
                            message(issue.message, color: warningColor)
                        } else if monitor.selectedPlatform == .android {
                            layerControls
                            GraphicsEnhancementPane(monitor: monitor)
                        } else if monitor.selectedPlatform == .harmonyOS && monitor.sessionMessage.isEmpty {
                            Label(monitor.running ? (monitor.currentFPS?.layer ?? "正在查找应用图层") :
                                "HDC · 自动匹配应用图层", systemImage: "square.stack.3d.up")
                                .font(.caption).foregroundStyle(muted).lineLimit(1)
                        }
                        if !monitor.sessionMessage.isEmpty {
                            message(monitor.sessionMessage, color: monitor.running ? muted : warningColor)
                        }
                    }
                    .frame(minHeight: 24)
                }
                if let other = center.otherRecording(on: monitor) {
                    Button("此设备正在通过 \(other.device.transport ?? "USB") 采集，查看监控") {
                        center.select(other)
                    }.buttonStyle(.link)
                }
                if !monitor.running, !monitor.targetPackage.isEmpty, !monitor.validPackage {
                    message("应用标识格式有误，请检查后再试。", color: warningColor)
                }
                if !monitor.running, !monitor.packageMessage.isEmpty {
                    message(monitor.packageMessage, color: muted)
                }
            }
            ThermalReadouts(monitor.thermal)
            if !monitor.exportMessage.isEmpty {
                message(monitor.exportMessage, color: muted)
            }
        }
        .motion(monitor.sessionMessage.isEmpty)
        .motion(monitor.packageMessage.isEmpty)
        .motion(monitor.exportMessage.isEmpty)
        .motion(monitor.validPackage)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if compact && monitor.selectedPlatform == .android {
                applicationControls
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { space in
                            Color.clear.preference(key: CompactControlHeights.self, value: .init(actions: space.size.height))
                        }
                    }
                    .frame(minHeight: controlHeights.actions, alignment: .topLeading)
                Divider()
                GraphicsEnhancementPane(monitor: monitor, compact: true)
            } else {
                applicationControls
                    .frame(minHeight: separateProgress ? controlHeights.actions : nil, alignment: .topLeading)
                if separateProgress {
                    Divider()
                    recordingInfo
                }
            }
        }
        .fixedSize(horizontal: false, vertical: compact)
        .background {
            if compact {
                GeometryReader { space in
                    Color.clear.preference(key: CompactControlHeights.self, value: .init(card: space.size.height))
                }
            }
        }
        .frame(minHeight: compact ? controlHeights.card : nil, alignment: .topLeading)
        .padding(.horizontal, compact ? 14 : 16).padding(.vertical, compact ? 12 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
    }

    private var recordingInfo: some View {
        func field(_ label: String, _ value: String) -> some View {
            VStack(spacing: 4) {
                Text(label).font(.callout).foregroundStyle(muted)
                Text(value).font(.system(size: 16, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
        return VStack(spacing: 10) {
            HStack {
                Text("采集信息").font(.body.weight(.semibold)).fixedSize()
                Spacer()
                if monitor.selectedPlatform == .harmonyOS, let layer = monitor.currentFPS?.layer {
                    Label(layer, systemImage: "square.stack.3d.up")
                        .font(.callout).foregroundStyle(muted).lineLimit(1).truncationMode(.middle)
                        .accessibilityLabel("FPS 图层，" + layer).help("FPS 图层 · " + layer)
                }
            }
            HStack(spacing: 0) {
                field("采样数", "\(monitor.sampleCount) 条")
                Divider().frame(height: 30)
                field("开始时间", monitor.recordedAt.formatted(date: .omitted, time: .standard))
            }
        }
    }

    private var compactActions: some View {
        let android = monitor.selectedPlatform == .android
        return HStack(spacing: inlineActions ? 10 : 6) {
            if !monitor.running {
                let buttons = HStack(spacing: 8) { applicationButtons }.fixedSize()
                ViewThatFits(in: .horizontal) {
                    buttons
                    buttons.labelStyle(.titleOnly)
                    buttons.labelStyle(.iconOnly)
                }
                .xpinToolButton()
            } else {
                compactProgress
            }
            if android {
                if inlineActions {
                    Divider().frame(height: 20).padding(.horizontal, 4)
                } else {
                    Spacer(minLength: 0)
                }
                layerControls.layoutPriority(1)
            }
        }
        .font(.callout)
        .controlSize(.small).frame(minHeight: 26)
    }

    private var compactProgress: some View {
        let samples = "\(monitor.sampleCount) 条采样"
        let count = Label(samples, systemImage: "waveform").fixedSize()
        let started = "开始于 " + monitor.recordedAt.formatted(date: .omitted, time: .standard)
        return Group {
            if monitor.selectedPlatform == .android {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { count; Text(started) }.fixedSize()
                    count
                    Text(samples).fixedSize()
                    Text("\(monitor.sampleCount) 条").lineLimit(1).minimumScaleFactor(0.8)
                }
                .help(samples + " · " + started)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(samples + " · " + started)
            } else {
                let showLayer = monitor.selectedPlatform == .harmonyOS
                let detail = showLayer ? monitor.currentFPS?.layer ?? started : started
                count
                if !inlineActions { Spacer(minLength: 0) }
                Text(detail).lineLimit(1).truncationMode(.middle).help(detail)
            }
        }
        .monospacedDigit().foregroundStyle(muted)
    }

    @ViewBuilder private var applicationButtons: some View {
        Button {
            applicationSearch = ""
            pickerOrigin = .list
        } label: {
            Label("选择应用", systemImage: "list.bullet")
        }
        .help("选择应用")
        .disabled(monitor.connection != .online || monitor.editing || monitor.exporting)
        .popover(item: $pickerOrigin, arrowEdge: .bottom) { origin in
            applicationPicker
                .task { await monitor.prepareApplicationPicker(afterForegroundAttempt: origin == .foreground) }
        }

        if monitor.selectedPlatform != .iPhone {
            Button {
                let original = monitor.targetPackage
                Task {
                    let found = await monitor.refreshForegroundApp(select: true)
                    if !found, pickerOrigin == nil, !monitor.choosingForeground, !monitor.running, original == monitor.targetPackage,
                       (compact || center.selected === monitor), monitor.connection == .online {
                        applicationSearch = ""
                        pickerOrigin = .foreground
                    }
                }
            } label: {
                Label(monitor.foregroundLoading ? "检测中…" : "前台应用",
                      systemImage: monitor.followsForeground ? "checkmark.circle.fill" : "scope")
                    .frame(minWidth: compact ? nil : 70)
            }
            .disabled(monitor.foregroundLoading || monitor.connection != .online || monitor.editing || monitor.exporting)
            .help(monitor.followsForeground ? "正在自动选择前台应用。手动选择或输入包名可固定目标。" : "读取当前应用并恢复自动跟随前台应用")
        }
    }

    private var recordButton: some View {
        Button {
            if monitor.running { monitor.stop() }
            else { center.start(monitor) }
        } label: {
            Label(monitor.running ? "停止采集" : "开始采集",
                  systemImage: monitor.running ? "stop.fill" : "play.fill")
                .fontWeight(.semibold).frame(minWidth: compact ? 70 : 84)
                .fadingLabel(monitor.running)
        }
        .buttonStyle(MonitorButtonStyle(tint: monitor.running ? destructiveFill : accent))
        .fixedSize()
        .motion(monitor.running, duration: 0.2)
        .disabled(!monitor.running && center.startBlocker(for: monitor) != nil)
        .help(monitor.thermal.enabled
              ? (monitor.running ? "同时停止性能和温枪采集" : "同时采集性能和已绑定测温框的每秒最高温")
              : (monitor.running ? "停止性能采集" : "开始性能采集"))
    }

    private var appTarget: some View {
        let app = monitor.isArchived ? (monitor.activeApp ?? InstalledApp(id: monitor.recordedBundleID, name: monitor.recordedApp)) : monitor.activeApp
        let progress = monitor.applicationProgress
        let iconSize: CGFloat = compact ? 30 : 34
        let identifierFont = Font.system(size: compact && columnWidth < 400 ? 11 : 12, design: .monospaced)
        return HStack(spacing: compact ? 8 : 10) {
            Group {
                if progress != nil {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                        .frame(width: iconSize, height: iconSize)
                        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                } else if let app { ApplicationIcon(app: app, size: iconSize) }
                else {
                    Image(systemName: "square.grid.2x2").font(.system(size: 17)).foregroundStyle(muted)
                        .frame(width: iconSize, height: iconSize)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }.frame(width: iconSize, height: iconSize)
            VStack(alignment: .leading, spacing: 4) {
                Text(progress ?? app.flatMap { $0.name == $0.id ? nil : $0.name }
                     ?? (monitor.selectedPlatform == .iPhone ? "Bundle ID" : "应用包名"))
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(progress == nil ? Color.primary : accent)
                    .truncationMode(.middle)
                if monitor.running || monitor.isArchived {
                    Text(monitor.recordedBundleID).foregroundStyle(muted)
                        .font(identifierFont)
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .help(monitor.recordedBundleID)
                } else {
                    TextField("输入标识或从列表选择", text: $monitor.package)
                        .font(identifierFont)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("应用标识")
                        .help(compact && !monitor.targetPackage.isEmpty ? monitor.targetPackage : "可输入应用标识，或从已安装应用中选择")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 36)
        .transaction { $0.animation = nil }
    }

    private func message(_ text: String, color: Color) -> some View {
        Text(text).font(.caption).foregroundStyle(color).textSelection(.enabled)
            .lineLimit(2).help(text).transition(.opacity)
    }

    private var resetConfirmationText: String {
        "将清空当前 \(monitor.history.count) 条样本、关联热像和删除历史，从 00:00 继续采集。重置不可撤销，已导出的文件不受影响。"
    }

    private var applicationPicker: some View {
        let query = applicationSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let harmony = monitor.selectedPlatform == .harmonyOS
        let foreground = harmony && monitor.foregroundLoading ? nil : monitor.foregroundApp.map(monitor.displayApp)
        let matching = monitor.packages.filter {
            $0.id != foreground?.id && $0.matchesSearch(query)
        }
        return VStack(alignment: .leading, spacing: 10) {
            if let message = monitor.pickerConnectionMessage {
                Text(message).font(.callout).foregroundStyle(.secondary).padding(.horizontal)
            } else if monitor.selectedPlatform != .iPhone {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("当前前台应用").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await monitor.refreshForegroundApp() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                        .controlSize(.small)
                        .disabled(monitor.foregroundLoading)
                        .help("重新读取当前前台应用")
                    }
                    Group {
                        if harmony && monitor.foregroundLoading {
                            Text("正在读取前台应用…").font(.caption).foregroundStyle(.secondary)
                        } else if monitor.foregroundLoading {
                            ProgressView("正在读取前台应用…").controlSize(.small)
                        } else if let foreground {
                            foregroundAppRow(foreground)
                        } else {
                            Text(monitor.foregroundMessage.isEmpty ? "未读取到前台应用" : monitor.foregroundMessage)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(height: 40)
                }
                .padding(.horizontal)
                Divider()
            }
            XPinSearchField("搜索应用名或标识", text: $applicationSearch)
                .padding(.horizontal)
            if !monitor.packages.isEmpty {
                let count = "\(matching.count) 个应用"
                let status = monitor.packageMessage.isEmpty ? count : monitor.packageMessage
                HStack {
                    if monitor.loadingPackages && !harmony { ProgressView().controlSize(.small) }
                    Text(monitor.loadingPackages ? (harmony ? count + "，正在后台更新…" : "正在刷新应用列表…") : status)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("重新加载") { Task { await monitor.loadPackages(for: monitor.selectedDevice) } }
                        .buttonStyle(.link).disabled(monitor.loadingPackages)
                }.padding(.horizontal)
            }
            if monitor.loadingPackages && monitor.packages.isEmpty {
                ProgressView("正在读取应用…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if monitor.packages.isEmpty, !monitor.packageMessage.isEmpty {
                VStack(spacing: 10) {
                    Text(monitor.packageMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button {
                        Task { await monitor.loadPackages(for: monitor.selectedDevice) }
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if matching.isEmpty {
                Text(query.isEmpty ? "没有可选应用" : "没有匹配的应用")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let rows = ForEach(matching) { app in
                    Button {
                        monitor.package = app.id
                        pickerOrigin = nil
                    } label: {
                        HStack(spacing: 10) {
                            ApplicationIcon(app: monitor.displayApp(app), size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).fontWeight(.medium)
                                if app.name != app.id {
                                    Text(app.id).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if app.id == monitor.targetPackage {
                                Image(systemName: "checkmark").foregroundStyle(accent)
                            }
                        }
                        .padding(.vertical, harmony ? 4 : 0)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if harmony {
                    // A background catalog update during popover layout can
                    // re-enter NSTableView's delegate with a large List.
                    ScrollView {
                        LazyVStack(spacing: 0) { rows }
                            .padding(.horizontal)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                } else {
                    List { rows }
                }
            }
        }
        .padding(.top, 12)
        .frame(width: 380, height: 360)
        .disabled(monitor.connection != .online)
    }

    private func foregroundAppRow(_ app: InstalledApp) -> some View {
        Button {
            monitor.package = app.id
            pickerOrigin = nil
        } label: {
            HStack(spacing: 10) {
                ApplicationIcon(app: app, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name).fontWeight(.medium)
                        Text("前台")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.15), in: Capsule())
                    }
                    if app.name != app.id {
                        Text(app.id)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if app.id == monitor.targetPackage {
                    Image(systemName: "checkmark").foregroundStyle(accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var layerControls: some View {
        let selected = monitor.selectedFPSLayer
        let active = monitor.running ? monitor.currentFPS?.layer : nil
        let layers = FPSLayer.describe(monitor.fpsLayers, package: monitor.targetPackage,
                                       including: [selected, active].compactMap { $0 })
        let chosen = layers.first { $0.id == selected }
        let current = layers.first { $0.id == active }
        let automatic = compact ? current.map { "自动 · \($0.title)" } ?? "自动" : "自动"
        let choice = chosen.map { "\($0.title)\($0.available ? "" : "（已消失）")" } ?? automatic

        return HStack(spacing: compact ? 5 : 8) {
            Text("FPS 图层").font((compact ? Font.callout : .body).weight(.medium)).foregroundStyle(muted)
                .fixedSize()
            Button {
                detailedFPSLayer = nil
                showFPSLayers.toggle()
            } label: {
                HStack(spacing: compact ? 4 : 8) {
                    Text(choice).lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2).fixedSize()
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(monitor.layerTarget == nil)
            .help(chosen?.id ?? current?.id ?? "根据画面帧选择图层")
            .accessibilityLabel("FPS 图层")
            .accessibilityValue(choice)
            .popover(isPresented: $showFPSLayers, arrowEdge: .bottom) {
                fpsLayerPicker(layers: layers, current: current)
            }

            Button {
                Task { await monitor.refreshLayers(for: monitor.layerTarget) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .fixedSize()
            .disabled(monitor.layerTarget == nil || monitor.refreshingLayers)
            .help("刷新 FPS 图层")
            .accessibilityLabel("刷新 FPS 图层")

            if !compact, selected == nil, let current {
                Text(current.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(current.id)
            } else if !compact, !monitor.layerMessage.isEmpty {
                Text(monitor.layerMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder private func fpsLayerPicker(layers: [FPSLayer], current: FPSLayer?) -> some View {
        let items = Group {
            Button {
                monitor.selectFPSLayer(nil)
                showFPSLayers = false
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动").fontWeight(.medium)
                        Text("根据画面帧选择图层").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if monitor.selectedFPSLayer == nil {
                        Image(systemName: "checkmark").foregroundStyle(accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if layers.isEmpty {
                Text(monitor.refreshingLayers ? "正在读取图层…" :
                     (monitor.layerMessage.isEmpty ? "请先在手机上打开应用" : monitor.layerMessage))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(FPSLayer.Role.allCases, id: \.self) { role in
                let group = layers.filter { $0.role == role }
                if !group.isEmpty {
                    Section {
                        ForEach(group) { layer in
                            fpsLayerRow(layer, active: monitor.selectedFPSLayer == nil && current?.id == layer.id)
                        }
                    } header: {
                        if compact {
                            Divider()
                            Text(role.rawValue).font(.caption.weight(.medium)).foregroundStyle(muted)
                        } else {
                            Text(role.rawValue)
                        }
                    }
                }
            }
        }
        if compact {
            let choices = VStack(alignment: .leading, spacing: 8) { items }.padding(14)
            ViewThatFits(in: .vertical) {
                choices.fixedSize(horizontal: false, vertical: true)
                ScrollView { choices }
            }
            .frame(width: min(365, columnWidth - 24))
            .frame(maxHeight: 340)
        } else {
            List { items }.frame(width: 365, height: 340)
        }
    }

    private func fpsLayerRow(_ layer: FPSLayer, active: Bool) -> some View {
        let expanded = detailedFPSLayer == layer.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    monitor.selectFPSLayer(layer.id)
                    showFPSLayers = false
                } label: {
                    HStack(spacing: 6) {
                        Text(layer.title)
                        if !layer.available {
                            Text("已消失").font(.caption).foregroundStyle(.secondary)
                        } else if active {
                            Text("自动选中").font(.caption).foregroundStyle(accent)
                        }
                        Spacer()
                        if monitor.selectedFPSLayer == layer.id {
                            Image(systemName: "checkmark").foregroundStyle(accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!layer.available)

                Button(expanded ? "收起详情" : "详情") {
                    detailedFPSLayer = expanded ? nil : layer.id
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .accessibilityLabel(expanded ? "收起\(layer.title)详情" : "查看\(layer.title)详情")
            }
            if expanded {
                Text("原始名称").font(.caption).foregroundStyle(.secondary)
                Text(layer.id)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}

struct DeleteRecordConfirmation: ViewModifier {
    let center: DeviceCenter
    @ObservedObject var monitor: Monitor
    @Binding var deletion: UUID?

    var edge: Edge = .trailing

    func body(content: Content) -> some View {
        content.recordDeletionPopover(
            pending: $deletion, id: monitor.recordID, edge: edge,
            title: monitor.recordedApp, detail: center.displayName(for: monitor.device),
            date: monitor.recordedAt, status: monitor.sidebarStatus,
            consequence: "将永久删除这份记录、编辑历史及关联热像。", enabled: monitor.canReset && !monitor.running
        ) { id in
            center.deleteRecord(monitor, id: id)
        }
    }
}

extension DeviceCenter {
    func exportExcel(_ monitor: Monitor, format: FrameExport = .report) {
        let id = monitor.recordID
        Task {
            guard monitor.recordID == id, !shuttingDown else { return }
            await monitor.export(format: format, onFailure: { reason in
                self.notice = Notice(title: "导出失败", message: reason)
            }) { preview in
                let panel = NSSavePanel()
                panel.title = format.rawValue
                panel.prompt = "导出"
                panel.canCreateDirectories = true
                panel.nameFieldStringValue = SampleExcelExporter.suggestedFilename(for: preview, format: format)
                panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                if let type = UTType(filenameExtension: format.fileExtension) {
                    panel.allowedContentTypes = [type]
                }
                return panel.runModal() == .OK ? panel.url : nil
            }
        }
    }
}
