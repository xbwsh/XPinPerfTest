import XPinCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SessionPane: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    @ViewState private var exported = false
    private let panelInset: CGFloat = 24
    @ViewState private var showResetConfirm = false
    @ViewState private var deletion: UUID?
    @ViewState private var showApplications = false
    @ViewState private var applicationSearch = ""
    @ViewState private var showFPSLayers = false
    @ViewState private var detailedFPSLayer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 18) {
                titleBar
                controls
            }
            .padding(.horizontal, panelInset)

            MetricPane(monitor: monitor, interaction: monitor.chartInteraction, panelInset: panelInset)
        }
        .padding(.top, 24)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: monitor.exportSuccessRevision) { _ in exported = true }
        .onChange(of: monitor.exporting) { if $0 { exported = false } }
        .task(id: exported) {
            guard exported else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { exported = false }
        }
        .task(id: monitor.layerTarget) { await monitor.watchLayers(for: monitor.layerTarget) }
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
        let status = monitor.isArchived ? "历史记录" : monitor.connection == .offline ? "已断开" :
            monitor.connection == .checking ? "检测中" :
            monitor.running ? "监控中" : monitor.history.isEmpty ? "待采集" : "已停止"
        let color = monitor.isArchived || monitor.connection == .checking ? muted :
            monitor.connection == .offline ? warningColor : monitor.running ? accent : muted
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) {
                    Text(center.displayName(for: device))
                        .font(.system(size: 23, weight: .semibold)).lineLimit(1)
                        .truncationMode(.middle).help(center.displayLabel(for: device))
                    HStack(spacing: 5) {
                        StatusDot(live: monitor.running && monitor.connection == .online)
                        Text(status).font(.system(size: 11, weight: .medium)).fadingLabel(status)
                    }
                    .foregroundStyle(color).padding(.horizontal, 9).frame(height: 22)
                    .background(color.opacity(0.1), in: Capsule())
                    .fixedSize()
                }
                HStack(spacing: 8) {
                    Label {
                        Text(device.transport ?? "USB")
                    } icon: {
                        Image(systemName: device.isWireless ? "wifi" : "cable.connector")
                            .frame(width: 15, height: 14)
                    }
                    .fixedSize()
                    Text("·")
                    Text(device.systemLabel).lineLimit(1)
                        .truncationMode(.tail).help(device.systemLabel)
                }.foregroundStyle(muted).font(.system(size: 12))
            }
            Spacer(minLength: 5)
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
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                HStack(spacing: 10) {
                    appTarget.disabled(monitor.editing || monitor.exporting)
                    if !monitor.running {
                        Button {
                            applicationSearch = ""
                            showApplications.toggle()
                        } label: {
                            Label("选择应用", systemImage: "list.bullet")
                        }
                        .buttonStyle(MonitorButtonStyle())
                        .disabled(monitor.connection != .online || monitor.editing || monitor.exporting)
                        .popover(isPresented: $showApplications, arrowEdge: .bottom) { applicationPicker }

                        if monitor.selectedPlatform != .iPhone {
                            Button {
                                let original = monitor.targetPackage
                                Task {
                                    let found = await monitor.refreshForegroundApp(select: true)
                                    if !found, !monitor.running, original == monitor.targetPackage,
                                       center.selected === monitor, monitor.connection == .online {
                                        applicationSearch = ""
                                        showApplications = true
                                    }
                                }
                            } label: {
                                Label(monitor.foregroundLoading ? "检测中" : "前台应用", systemImage: "scope")
                            }
                            .buttonStyle(MonitorButtonStyle())
                            .disabled(monitor.foregroundLoading || monitor.connection != .online || monitor.editing || monitor.exporting)
                            .help("读取并选择手机当前的前台应用")
                        }
                    }
                    recordButton
                }
                // Reserve the same second row on every platform.
                VStack(alignment: .leading, spacing: 12) {
                    if monitor.awaitingHarmonyIdentity {
                        message("正在确认 Harmony 设备身份，请解锁手机并确认调试授权。", color: warningColor)
                    } else if monitor.selectedPlatform == .android {
                        layerControls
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
            if !monitor.exportMessage.isEmpty {
                message(monitor.exportMessage, color: muted)
            }
        }
        .motion(monitor.sessionMessage.isEmpty)
        .motion(monitor.packageMessage.isEmpty)
        .motion(monitor.exportMessage.isEmpty)
        .motion(monitor.validPackage)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(hairline))
    }

    private var recordButton: some View {
        Button {
            if monitor.running { monitor.stop() }
            else { center.start(monitor) }
        } label: {
            Label(monitor.running ? "停止采集" : "开始采集",
                  systemImage: monitor.running ? "stop.fill" : "play.fill")
                .fontWeight(.semibold).frame(minWidth: 84)
                .fadingLabel(monitor.running)
        }
        .buttonStyle(MonitorButtonStyle(tint: monitor.running ? destructiveFill : accent))
        .motion(monitor.running, duration: 0.2)
        .disabled(!monitor.running && (!monitor.canStart || center.wirelessBusy ||
                                      center.otherRecording(on: monitor) != nil || monitor.exporting))
    }

    private var appTarget: some View {
        let app = monitor.isArchived ? (monitor.activeApp ?? InstalledApp(id: monitor.recordedBundleID, name: monitor.recordedApp)) : monitor.activeApp
        return HStack(spacing: 10) {
            Group {
                if let app { ApplicationIcon(app: app, size: 34) }
                else {
                    Image(systemName: "square.grid.2x2").font(.system(size: 17)).foregroundStyle(muted)
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }.fadingLabel(app?.id)
            VStack(alignment: .leading, spacing: 4) {
                Text(app?.name ?? (monitor.selectedPlatform == .iPhone ? "Bundle ID" : "应用包名"))
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .fadingLabel(app?.name)
                if monitor.running || monitor.isArchived {
                    Text(monitor.recordedBundleID).foregroundStyle(muted)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                } else {
                    TextField("输入标识或从列表选择", text: $monitor.package)
                        .font(.system(size: 12, design: .monospaced))
                        .textFieldStyle(.plain)
                        .accessibilityLabel("应用标识")
                        .help("可输入应用标识，或从已安装应用中选择")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func message(_ text: String, color: Color) -> some View {
        Text(text).font(.caption).foregroundStyle(color).textSelection(.enabled)
            .lineLimit(2).help(text).transition(.opacity)
    }

    private var resetConfirmationText: String {
        "将清空当前 \(monitor.history.count) 条样本和删除历史，从 00:00 继续采集。重置不可撤销，已导出的文件不受影响。"
    }

    private var applicationPicker: some View {
        let query = applicationSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let foreground = monitor.foregroundApp
        let matching = monitor.packages.filter {
            $0.id != foreground?.id && $0.matchesSearch(query)
        }
        return VStack(alignment: .leading, spacing: 10) {
            if monitor.selectedPlatform != .iPhone {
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
                    if let foreground {
                        foregroundAppRow(foreground)
                    } else if monitor.foregroundLoading {
                        Text("正在读取前台应用…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("未读取到前台应用").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
                Divider()
            }
            XPinSearchField("搜索应用名或标识", text: $applicationSearch)
                .padding(.horizontal)
            if !monitor.packages.isEmpty {
                HStack {
                    Text(monitor.packageMessage.isEmpty ? "\(matching.count) 个应用" : monitor.packageMessage)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("重新加载") { Task { await monitor.loadPackages(for: monitor.selectedDevice) } }
                        .buttonStyle(.link).disabled(monitor.loadingPackages)
                }.padding(.horizontal)
            }
            if monitor.loadingPackages {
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
                List(matching) { app in
                    Button {
                        monitor.package = app.id
                        showApplications = false
                    } label: {
                        HStack(spacing: 10) {
                            ApplicationIcon(app: app, size: 32)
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 12)
        .frame(width: 380, height: 360)
        .task { await monitor.refreshForegroundApp() }
        .task {
            if monitor.packages.isEmpty && !monitor.loadingPackages {
                await monitor.loadPackages(for: monitor.selectedDevice)
            }
        }
    }

    private func foregroundAppRow(_ app: InstalledApp) -> some View {
        Button {
            monitor.package = app.id
            showApplications = false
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

        return HStack(spacing: 8) {
            Text("FPS 图层").font(.caption.weight(.medium)).foregroundStyle(muted)
            Button {
                detailedFPSLayer = nil
                showFPSLayers.toggle()
            } label: {
                HStack(spacing: 8) {
                    Text(chosen.map { "\($0.title)\($0.available ? "" : "（已消失）")" } ?? "自动")
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(monitor.layerTarget == nil)
            .accessibilityLabel("FPS 图层")
            .accessibilityValue(chosen?.title ?? "自动")
            .popover(isPresented: $showFPSLayers, arrowEdge: .bottom) {
                fpsLayerPicker(layers: layers, current: current)
            }

            Button {
                Task { await monitor.refreshLayers(for: monitor.layerTarget) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(monitor.layerTarget == nil || monitor.refreshingLayers)
            .help("刷新 FPS 图层")
            .accessibilityLabel("刷新 FPS 图层")

            if selected == nil, let current {
                Text("当前：\(current.role.rawValue) · \(current.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if !monitor.layerMessage.isEmpty {
                Text(monitor.layerMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func fpsLayerPicker(layers: [FPSLayer], current: FPSLayer?) -> some View {
        List {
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
                    Section(role.rawValue) {
                        ForEach(group) { layer in
                            fpsLayerRow(layer, active: monitor.selectedFPSLayer == nil && current?.id == layer.id)
                        }
                    }
                }
            }
        }
        .frame(width: 365, height: 340)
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
            consequence: "将永久删除这份记录及其编辑历史。", enabled: monitor.canReset && !monitor.running
        ) { id in
            center.deleteRecord(monitor, id: id)
        }
    }
}

extension DeviceCenter {
    func exportExcel(_ monitor: Monitor, format: FrameExport = .full) {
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
                panel.nameFieldStringValue = SampleExcelExporter.suggestedFilename(for: preview)
                panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                if format == .csv {
                    panel.nameFieldStringValue = (panel.nameFieldStringValue as NSString).deletingPathExtension + ".csv"
                }
                if let type = UTType(filenameExtension: format == .csv ? "csv" : "xlsx") {
                    panel.allowedContentTypes = [type]
                }
                return panel.runModal() == .OK ? panel.url : nil
            }
        }
    }
}
