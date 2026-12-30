import XPinCore
import AppKit
import SwiftUI

typealias MonitorButtonStyle = XPinCore.XPinButton

extension MonitorButtonStyle {
    init(tint: Color?) { self.init(fill: tint) }
}

struct DeviceSidebar: View {
    @ObservedObject var center: DeviceCenter
    let search: () -> Void
    let analysis: AnalysisWorkspace
    @Binding var showAnalysis: Bool
    @ViewState private var showHistory = false
    @ViewState private var restart: USBRestart?

    private struct USBRestart {
        let row: TestDevice
        let confirmed: TestDevice
    }

    var body: some View {
        let devices = center.sidebarMonitors
        let discovery = center.sidebarDiscovery
        let pending = discovery.newDevices
        let visible = devices.map(\.device) + pending
        let peers = center.sidebarPeers
        let selection = center.selection
        let live = center.monitoring
        let records = center.records
        // Use the newest known label for the same platform and package, without changing stored records.
        let labels = records.reduce(into: [DevicePlatform: [String: String]]()) { names, record in
            let id = record.recordedBundleID
            guard !id.isEmpty, !record.recordedApp.isEmpty, record.recordedApp != id,
                  names[record.selectedPlatform]?[id] == nil else { return }
            names[record.selectedPlatform, default: [:]][id] = record.recordedApp
        }
        let saved = records.map { monitor in
            SidebarRecord(monitor, id: monitor.id, date: monitor.recordedAt,
                          devices: [center.displayName(for: monitor.device)], status: monitor.sidebarStatus,
                          keywords: [monitor.sidebarTitle(labels), monitor.recordedBundleID, monitor.device.name])
        }
        // A transient check stays on the existing session's row until disconnect is confirmed.
        DeviceSections(connected: devices.count, discovered: pending.count,
                       peers: peers, discoveredPeerIDs: Set(discovery.known.keys), live: live.count, saved: saved,
                       selection: selection, message: center.deviceMessage,
                       showHistory: $showHistory, recentFirst: true, showAnalysis: $showAnalysis,
                       analysis: AnalysisSidebar(analysis, records: records.map {
                           $0.analysisRecord(displayName: center.displayName(for: $0.device))
                       })) {
            rows(devices, among: visible)
            if center.showReconnectTip {
                Text("Wi-Fi 连接稳定后可拔线。下次直接点「无线重连」。")
                    .font(.callout).foregroundStyle(accent)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 9)
            }
        } discovery: {
            ForEach(pending, id: \.self) { device in
                PerformancePendingCard(center: center, device: device, visible: visible, transfer: switchToWireless)
                    .disabled(center.refreshing || center.wirelessBusy).sidebarTransition()
            }
        } peer: { peer in
            WirelessHistoryRow(center: center, peer: peer, peers: peers,
                               pending: discovery.known[peer.id], transfer: switchToWireless)
        } browser: {
            HistoryBrowser(center: center, transfer: switchToWireless)
        } monitoring: {
            rows(live, among: visible, monitoring: true)
        } records: { monitor in
            SavedPerformanceRow(center: center, monitor: monitor, title: monitor.sidebarTitle(labels),
                                name: center.displayName(for: monitor.device),
                                selected: selection == monitor.id)
        } tools: {
            HStack(spacing: 8) {
                FindDevicesButton(scanning: center.refreshing, action: search)
                    .disabled(center.refreshing || center.wirelessBusy)
                ManualConnectionButton(center: center)
            }.padding(.horizontal, 2)
        }
        .alert("开启 5555 端口并重启手机调试服务？", isPresented: Binding(
            get: { restart != nil }, set: { if !$0 { restart = nil } }
        ), presenting: restart) { request in
            Button("取消", role: .cancel) {}
            Button("开启并重启", role: .destructive) {
                Task { _ = await center.switchPendingToWireless(request.row, confirmed: request.confirmed) }
            }
        } message: { request in
            Text("「\(request.confirmed.name)」未接受无线连接。继续会短暂中断这台设备的 USB 调试，可能影响其他采集工具。取消后可在「…」中选择「有线连接」。")
        }
        .alert(center.notice?.title ?? "", isPresented: Binding(
            get: { center.notice != nil }, set: { if !$0 { center.notice = nil } }
        ), presenting: center.notice) { _ in
            Button("知道了", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func switchToWireless(_ row: TestDevice) {
        Task {
            if let target = await center.switchPendingToWireless(row) {
                showHistory = false
                restart = USBRestart(row: row, confirmed: target)
            }
        }
    }

    private func rows(_ monitors: [Monitor], among visible: [TestDevice], monitoring: Bool = false) -> some View {
        ForEach(monitors) { monitor in
            let name = monitor.device.cardName(among: visible)
            if !monitoring {
                ConnectedDeviceRow(center: center, monitor: monitor, name: name)
                    .sidebarTransition()
            } else {
                DeviceRow(center: center, monitor: monitor, name: name, selected: center.selection == monitor.id) {
                    center.select(monitor)
                }
                .sidebarTransition()
            }
        }
    }
}

private struct PerformancePendingCard: View {
    @ObservedObject var center: DeviceCenter
    let device: TestDevice
    let visible: [TestDevice]
    let transfer: (TestDevice) -> Void

    var body: some View {
        PendingDeviceCard(device, among: visible, requiresWiFi: true, otherStatus: center.localLinks.label(device), connect: {
            if device.isWireless { Task { await center.connectPending(device) } }
            else { transfer(device) }
        }) {
            if let usb = center.pendingUSB(for: device) {
                Menu {
                    Button { Task { await center.connectPending(usb) } } label: {
                        Label("有线连接", systemImage: "cable.connector")
                    }
                } label: {
                    LinkMenuIcon(presented: false)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("更多连接方式 · \(device.cardName(among: visible))")
                .help("有线连接")
            }
            if let peer = WirelessPeer.verified(device) {
                ForgetDeviceButton(peer, title: device.cardName(among: visible), blocked: center.wirelessBusy || center.refreshing) {
                    center.forget(peer)
                }
            }
        }
    }
}

extension Monitor {
    fileprivate func sidebarTitle(_ labels: [DevicePlatform: [String: String]]) -> String {
        if !recordedApp.isEmpty && recordedApp != recordedBundleID { return recordedApp }
        return labels[selectedPlatform]?[recordedBundleID] ?? recordedBundleID
    }

    var sidebarStatus: SidebarExport {
        switch recordStatus {
        case .exporting: return .exporting
        case .exported: return .exported
        case .modified: return .modified
        case .pending, .capturing: return .pending
        }
    }

    fileprivate var sidebarIcon: some View {
        let app = (activeApp?.id == recordedBundleID ? activeApp : nil)
                        ?? packages.first { $0.id == recordedBundleID }
                        ?? InstalledApp(id: recordedBundleID, name: recordedApp)
        return ApplicationIcon(app: displayApp(app), size: 21)
    }
}

private struct SavedPerformanceRow: View {
    let center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let title: String
    let name: String
    let selected: Bool
    @ViewState private var deletion: UUID?

    var body: some View {
        let detail = monitor.thermal.record.map { name + " · 热像 \($0.regionNames.count) 框" } ?? name
        SidebarRecordRow(title: title, subtitle: detail,
                         duration: elapsedTimeText(monitor.recordingDuration), date: monitor.recordedAt,
                         status: monitor.sidebarStatus, selected: selected,
                         select: { center.select(monitor) }) {
            RecordActions(format: "Excel", context: title + " · " + name,
                          canExport: monitor.sampleCount > 0, export: { center.exportExcel(monitor) }) {
                deletion = monitor.recordID
            }.disabled(!monitor.canReset)
        }
        .modifier(DeleteRecordConfirmation(center: center, monitor: monitor, deletion: $deletion))
    }
}

private struct DeviceRow: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let name: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    monitor.sidebarIcon
                    Text(monitor.recordedApp).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(elapsedTimeText(monitor.recordingDuration))
                        .font(.caption.monospacedDigit()).foregroundStyle(accent).fixedSize()
                }
                HStack {
                    Text(name).foregroundStyle(muted).lineLimit(2)
                    Spacer(minLength: 0)
                    if let issue = center.harmonyLinkIssue(for: monitor) {
                        Text(issue.label).foregroundStyle(warningColor).help(issue.message)
                    } else if monitor.connection == .checking {
                        DeviceCheckIndicator()
                    }
                }.font(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, 9).padding(.vertical, 7)
        .sidebarHighlight(selected: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HistoryBrowser: View {
    @ObservedObject var center: DeviceCenter
    let transfer: (TestDevice) -> Void
    @ViewState private var visible = Set<String>()

    var body: some View {
        let peers = center.sidebarPeers
        let known = center.sidebarDiscovery.known
        VStack(alignment: .leading, spacing: 12) {
            DeviceHistorySearch(peers: peers) { peer in
                WirelessHistoryRow(center: center, peer: peer, peers: peers, pending: known[peer.id], transfer: transfer)
                    .onAppear { visible.insert(peer.id) }
                    .onDisappear { visible.remove(peer.id) }
            }
        }
        .padding(16).frame(width: 360, height: 460)
        .task(id: visible) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            center.visibleHistory = visible
            await center.checkHistory()
        }
        .onDisappear { center.visibleHistory.removeAll() }
    }
}

private struct WirelessHistoryRow: View {
    @ObservedObject var center: DeviceCenter
    let peer: WirelessPeer
    let peers: [WirelessPeer]
    let pending: TestDevice?
    let transfer: (TestDevice) -> Void
    @ViewState private var showingMenu = false
    @ViewState private var setup = false

    private var title: String { peer.cardName(among: peers) }
    private var blocked: Bool { center.wirelessBusy || center.refreshing }
    private var automatic: Bool { center.automaticPeerID == peer.id && !peer.paused }

    var body: some View {
        let status = center.wirelessStatus(for: peer, pending: pending)
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    VStack(alignment: .leading, spacing: 4) {
                        heading
                        details(status)
                    }.fixedSize()
                    Spacer(minLength: 0)
                    actions(status)
                }
                VStack(alignment: .leading, spacing: 2) {
                    heading
                    HStack(spacing: 5) {
                        details(status)
                        Spacer(minLength: 0)
                        actions(status)
                    }
                }
            }
            if let pending {
                LocalConnectionNotice(center.localLinks.label(pending), pending.physicalID)
            } else if let status = center.localLinks.usbLabel(peer) {
                Text(status).font(.caption).foregroundStyle(accent)
            }
            if let hint = center.reconnectHint(for: peer) {
                Text(hint).font(.callout).foregroundStyle(warningColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(center.reconnectErrors[peer.id] ?? hint)
            }
            if let usb = center.harmonyUSB(for: peer) {
                Button { Task { await center.connectPending(usb) } } label: {
                    Label("有线连接", systemImage: "cable.connector")
                }
                .buttonStyle(.link).controlSize(.small).disabled(blocked)
                .accessibilityLabel("有线连接 · \(title)")
                .help("已核实这台手机的 USB 连接。通过 USB 采集时，手机可能处于充电状态。")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(hairline).allowsHitTesting(false))
        .popover(isPresented: $showingMenu, arrowEdge: .trailing) {
            if setup { setupPanel } else { options }
        }
    }

    private var heading: some View {
        HStack(spacing: 4) {
            DeviceCardTitle(title)
            if automatic {
                Image(systemName: "arrow.clockwise.circle.fill").font(.caption).foregroundStyle(accent)
                    .help("启动时自动重连").accessibilityLabel("启动时自动重连")
            }
        }
    }

    private func details(_ status: DeviceCenter.WirelessStatus?) -> some View {
        HStack(spacing: 4) {
            Text(peer.platform.rawValue)
            if status == .checking {
                ProgressView().controlSize(.mini)
                    .accessibilityLabel("正在检测无线连接")
                    .help(DeviceCenter.WirelessStatus.checking.help)
            } else if let status {
                HStack(spacing: 3) {
                    Circle().frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(status.rawValue).fontWeight(.medium)
                }
                .foregroundStyle(status == .ready ? wirelessReadyColor : muted)
                .layoutPriority(1).help(status.help)
            }
        }.font(.system(size: 11)).foregroundStyle(muted).lineLimit(1).minimumScaleFactor(0.85)
    }

    private func actions(_ status: DeviceCenter.WirelessStatus?) -> some View {
        let action = center.shortcut(for: peer)
        let secondary = action == .reconnect && status != .ready
        return HStack(spacing: 5) {
            Button { perform(action) } label: {
                HStack(spacing: 4) {
                    if action == .connecting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: action == .find ? "magnifyingglass" : "wifi")
                    }
                    Text(action.rawValue)
                }
                .font(.system(size: 11, weight: .semibold)).fixedSize()
                .padding(.horizontal, 7).frame(minWidth: 76).frame(height: LinkMenuIcon.height)
                .foregroundStyle(secondary ? accent : XPin.background)
                .background(secondary ? accent.opacity(0.10) : accent,
                            in: RoundedRectangle(cornerRadius: LinkMenuIcon.cornerRadius))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(blocked || action == .connecting)
            .accessibilityLabel("\(action.rawValue) · \(title)")
            Button {
                setup = false
                showingMenu = true
            } label: { LinkMenuIcon(presented: showingMenu) }
            .buttonStyle(.plain).disabled(blocked)
            .help("更多连接方式与设备管理")
            .accessibilityLabel("更多操作 · \(title)")
        }.fixedSize()
    }

    private func perform(_ action: DeviceCenter.WirelessShortcut) {
        switch action {
        case .connecting: break
        case .setup:
            setup = true
            showingMenu = true
        case .find:
            Task { await center.historyAction(peer, action: .rediscover) }
        case .transfer:
            if let pending, pending.transport == "USB" { transfer(pending) }
        case .connect, .reconnect, .retry:
            Task { await center.historyAction(peer, action: .reconnect) }
        }
    }

    @ViewBuilder private var setupPanel: some View {
        if peer.platform == .iPhone {
            VStack(alignment: .leading, spacing: 12) {
                Text("设置无线 · \(title)").font(.headline)
                Text("在访达中选中这台 iPhone，勾选「在 Wi-Fi 下显示此 iPhone」并应用。请让手机与 Mac 连接同一 Wi-Fi。")
                    .fixedSize(horizontal: false, vertical: true)
                Button("无线连接") {
                    showingMenu = false
                    Task { await center.reconnect(peer) }
                }.buttonStyle(MonitorButtonStyle(tint: accent)).disabled(blocked)
            }.padding(16).frame(width: 298).xpinPanelSurface()
        } else {
            WirelessPanel(center: center, peer: peer)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeviceCardTitle(title)
            if !peer.address.isEmpty {
                AutomaticReconnectToggle(center: center, peer: peer)
            }
            Divider()
            Button { setup = true } label: {
                Label("设置无线…", systemImage: "wifi")
            }
            if let usb = center.pendingUSB(for: pending ?? peer.device), usb.state == "device" {
                if pending?.transport == "USB", !peer.address.isEmpty {
                    Button {
                        showingMenu = false
                        transfer(usb)
                    } label: { Label("通过 USB 转无线", systemImage: "arrow.triangle.2.circlepath") }
                }
                Button {
                    showingMenu = false
                    Task { await center.connectPending(usb) }
                } label: { Label("有线连接", systemImage: "cable.connector") }
            }
            Divider()
            ForgetDeviceButton(peer, title: title, blocked: blocked, showsTitle: true) { center.forget(peer) }
        }
        .buttonStyle(.plain).disabled(blocked)
        .padding(16).frame(width: 268, alignment: .leading).xpinPanelSurface()
    }
}

struct ConnectionGuide: View {
    @ObservedObject var center: DeviceCenter
    let search: () -> Void
    @ViewState private var showingThermal = false

    var body: some View {
        if showingThermal {
            ThermalLayoutPage { showingThermal = false }
        } else {
            guide
        }
    }

    private var guide: some View {
        VStack(spacing: 0) {
            ZStack {
                RadialGradient(colors: [accent.opacity(0.10), .clear], center: .center,
                               startRadius: 6, endRadius: 175)
                    .frame(width: 360, height: 360).allowsHitTesting(false)
                HStack(spacing: 14) {
                    Image(systemName: "laptopcomputer").font(.system(size: 53, weight: .light))
                    ForEach(0..<3) { index in
                        Circle().fill(accent.opacity(0.4 + Double(index) * 0.25))
                            .frame(width: 5, height: 5)
                    }
                    Image(systemName: "iphone").font(.system(size: 53, weight: .light))
                }.foregroundStyle(accent)
            }.frame(height: 120)
            Text(center.refreshing ? "正在查找设备" : "连接设备，开始监控")
                .font(.system(size: 25, weight: .semibold))
            Text(center.remembered.contains { !$0.address.isEmpty } ?
                 "在左侧点「无线重连」，即可连接用过的手机。" :
                 "新设备可手动配对，或在查找后选择连接方式。")
                .font(.system(size: 14)).foregroundStyle(muted).padding(.top, 10)
            HStack(spacing: 12) {
                Button(action: search) {
                    Label(center.refreshing ? "查找中…" : "查找设备", systemImage: "arrow.triangle.2.circlepath")
                        .frame(width: 102)
                }.buttonStyle(MonitorButtonStyle(tint: accent))
                    .disabled(center.refreshing || center.wirelessBusy)
                ManualConnectionButton(center: center, edge: .bottom).frame(width: 126)
                    .disabled(center.refreshing || center.wirelessBusy)
                Button { showingThermal = true } label: {
                    Label("温枪采集", systemImage: "viewfinder")
                }.buttonStyle(MonitorButtonStyle())
                    .help("连接温枪即可预览并设置测温框，连接手机后可同步采集")
            }
            .padding(.top, 24)
            VStack(spacing: 15) {
                guideRow("smartphone", "Android", "开启无线调试后用配对码连接，也可通过 USB 转无线。")
                Divider()
                guideRow("iphone", "iPhone", "通过 USB 信任此电脑，在 iPhone 上打开开发者模式。")
                Divider()
                guideRow("smartphone", DevicePlatform.harmonyOS.rawValue, center.hasHDC ?
                    "开启无线调试后输入地址，也可通过 USB 转无线。" : HDC.missingToolMessage)
            }
            .padding(18).frame(maxWidth: 470)
            .background(panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(hairline))
            .padding(.top, 44)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 50)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func guideRow(_ symbol: String, _ name: String, _ description: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title3).frame(width: 22).foregroundStyle(muted)
            Text(name).fontWeight(.medium).frame(width: 66, alignment: .leading)
            Text(description).foregroundStyle(muted).font(.system(size: 12))
            Spacer(minLength: 0)
        }
    }
}
