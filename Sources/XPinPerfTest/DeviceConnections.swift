import XPinCore
import SwiftUI

private enum RowActions {
    static let badge: CGFloat = 62
    static let menu: CGFloat = 26
    static let gap: CGFloat = 5
    static let inset = badge + menu + 2 * gap
}

/// Selection, USB-to-Wi-Fi and disconnection are separate hit targets.
struct ConnectedDeviceRow: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let name: String
    @ViewState private var connecting = false
    @ViewState private var restartTarget: TestDevice?

    private var selected: Bool { center.selection == monitor.id }

    var body: some View {
        let device = monitor.device
        let issue = center.harmonyLinkIssue(for: monitor)
        let usePassiveStatus = device.platform != .harmonyOS || !monitor.running
        let missing = usePassiveStatus && center.missingLinks.contains(device)
        let online = monitor.connection == .online && issue == nil && !missing &&
            !(usePassiveStatus && center.checkingLinks.contains(device))
        let disconnecting = center.isDisconnecting(device)
        let canSwitch = online && device.transport == "USB"
        let unplug = online && selected && device.platform != .iPhone && device.isWireless &&
            center.connected.contains { !$0.device.isWireless && !$0.running && $0.device.samePhone(as: device) }
        let showsBadge = !disconnecting && (canSwitch || unplug)
        let compact = showsBadge && (monitor.running || monitor.hasRecording)
        ZStack(alignment: .bottomTrailing) {
            Button { center.select(monitor) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    DeviceCardTitle(name, selected: selected)
                    LocalConnectionNotice(center.localLinks.label(device), device.physicalID)
                    HStack(spacing: compact ? 3 : 5) {
                        if online && monitor.running {
                            Image(systemName: "waveform").foregroundStyle(accent).help("采集中")
                        } else if online && monitor.hasRecording {
                            Image(systemName: "chart.xyaxis.line").foregroundStyle(muted).help("有采集记录")
                        }
                        if missing { Text("离线") } else { DeviceLinkLabel(device) }
                        if device.isWireless, online, !unplug, let id = center.automaticPeerID,
                           ConnectionHistory.sidebarIdentity(device) == id {
                            Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(accent)
                                .help("启动时自动重连").accessibilityLabel("启动时自动重连")
                        }
                        if disconnecting {
                            Spacer(minLength: 2)
                            DisconnectProgress()
                        } else if let issue, !missing {
                            Spacer(minLength: 2)
                            Text(issue.label).foregroundStyle(warningColor).help(issue.message)
                        } else if !online && !missing {
                            Spacer(minLength: 2)
                            DeviceCheckIndicator()
                        }
                    }
                    .font(.system(size: 11)).lineLimit(1).foregroundStyle(muted)
                    .frame(height: 24)
                    .minimumScaleFactor(0.9)
                    .padding(.trailing, showsBadge ? RowActions.inset :
                             (!online && !disconnecting && (device.disconnectsLocally || monitor.connection == .online)
                              ? RowActions.menu + RowActions.gap : 0))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(center.displayLabel(for: device))

            if !disconnecting && (monitor.connection == .online || (device.disconnectsLocally && monitor.connection == .checking)) {
                HStack(spacing: RowActions.gap) {
                    if canSwitch {
                        wifiButton(device)
                    } else if unplug {
                        Text(device.platform == .harmonyOS ? "已切换" : "可拔线").connectionBadge()
                            .help("当前使用 Wi-Fi，连接稳定后可拔掉 USB 数据线。")
                    }
                    DisconnectButton(center: center, device: device)
                }
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 58)
        .sidebarHighlight(selected: selected)
    }

    private func wifiButton(_ device: TestDevice) -> some View {
        let connected = center.devices.contains { $0.isWireless && $0.samePhone(as: device) }
        let known = center.wirelessHistory(for: device) != nil
        let title = connected ? "切换至 Wi-Fi" : known ? "无线重连" : "一键无线连接"
        let detail = connected ? "使用已连接的 Wi-Fi" : device.platform == .iPhone ?
            "请在访达中启用通过 Wi-Fi 显示此 iPhone。" : device.platform == .android ?
            "先尝试已有无线端口，需要重启手机调试服务时会请你确认。" :
            "手机与 Mac 需连接同一 Wi-Fi。先使用手机已有的调试端口，无需手动设置。"
        return Button {
            switchWireless(device)
        } label: {
            Group {
                if connecting {
                    ProgressView().controlSize(.small)
                } else {
                    HStack(spacing: 3) {
                        if connected || !known { Image(systemName: "wifi") }
                        Text(connected ? "切换" : known ? "无线重连" : "转无线")
                    }
                }
            }
            .connectionBadge()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(center.wirelessBusy || center.refreshing || connecting)
        .accessibilityLabel("\(title) · \(name)")
        .help("\(title)\n\(detail)")
        .alert("开启 5555 端口并重启手机调试服务？", isPresented: Binding(
            get: { restartTarget != nil }, set: { if !$0 { restartTarget = nil } }
        ), presenting: restartTarget) { target in
            Button("取消", role: .cancel) {}
            Button("开启并重启", role: .destructive) { switchWireless(target, confirmed: true) }
        } message: { target in
            Text("「\(target.name)」未接受无线连接。继续会短暂中断这台手机的 USB 调试，可能影响性能狗等工具的采集。也可以取消后使用手动连接。")
        }
    }

    private func switchWireless(_ device: TestDevice, confirmed: Bool = false) {
        connecting = true
        Task {
            defer { connecting = false }
            if await center.enableWireless(from: device, allowPortRestart: confirmed) {
                restartTarget = device
            } else if !center.wirelessSuccess {
                center.notice = .init(title: "无法切换到 Wi-Fi", message: center.wirelessMessage)
            }
        }
    }
}

struct DisconnectProgress: View {
    var body: some View {
        HStack(spacing: 5) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text("正在断开").font(.system(size: 11, weight: .medium)).foregroundStyle(accent)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

struct DisconnectButton: View {
    @ObservedObject var center: DeviceCenter
    let device: TestDevice
    @ViewState private var presented = false

    var body: some View {
        Button { presented = true } label: {
            LinkMenuIcon(presented: presented)
                .accessibilityLabel("管理连接 · \(center.displayLabel(for: device))")
                .help("管理连接与断开设备")
        }
        .buttonStyle(.plain)
        .disabled(center.wirelessBusy || center.refreshing)
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            DisconnectPanel(center: center, device: device)
        }
        .onChange(of: device) { _ in presented = false }
    }
}

struct AutomaticReconnectToggle: View {
    @ObservedObject var center: DeviceCenter
    let peer: WirelessPeer

    var body: some View {
        let enabled = center.automaticPeerID == peer.id
        VStack(alignment: .leading, spacing: 5) {
            Toggle("启动时自动重连", isOn: Binding(
                get: { center.automaticPeerID == peer.id },
                set: { center.setAutomaticReconnect($0, for: peer) }
            ))
            .toggleStyle(.switch).controlSize(.small)
            .disabled(center.wirelessBusy || center.refreshing)
            .help("启动时只尝试连接这一台手机，不会自动开始采集。手动断开后暂停。")
            if enabled && peer.paused {
                Text("已暂停，手动连回后恢复。").font(.callout).foregroundStyle(muted)
            } else if !enabled, let other = center.remembered.first(where: { $0.id == center.automaticPeerID }) {
                Text("开启后将替换「\(other.cardName(among: center.remembered))」。")
                    .font(.callout).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct DisconnectPanel: View {
    @ObservedObject var center: DeviceCenter
    let device: TestDevice
    @Environment(\.dismiss) private var dismiss

    private var lock: String? { center.connectionLock(for: device) }

    private var detail: String {
        if device.platform == .iPhone {
            return "只断开 XPin PerfTest 中的这条连接，保留配对和采集记录。"
        }
        if !device.isWireless {
            return "只断开 XPin PerfTest 中的 USB 连接，保留采集记录。"
        }
        if device.platform == .harmonyOS && device.hdcOwned != true {
            return "只在 XPin PerfTest 中断开，保留共享 HDC 连接和采集记录。"
        }
        if device.platform == .android && device.adbSessionID == nil {
            return "只在 XPin PerfTest 中移除，其他工具的共享 ADB 连接和采集记录会保留。"
        }
        return "断开本软件的 Wi-Fi 连接，保留其他应用正在使用的通道、USB 连接和采集记录。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(lock == nil ? "管理连接" : "采集中，无法断开", systemImage: lock == nil ? "link" : "lock.fill")
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(center.displayName(for: device)).font(.system(size: 14, weight: .semibold))
                Text("\(device.platform.rawValue) · \(device.transport ?? "USB")").font(.caption).foregroundStyle(muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            if let peer = center.wirelessHistory(for: device) {
                AutomaticReconnectToggle(center: center, peer: peer)
                Divider()
            }
            Text(lock ?? detail)
                .font(.system(size: 12)).foregroundStyle(lock == nil ? muted : warningColor)
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
            HStack(spacing: 8) {
                Spacer()
                Button(lock == nil ? "完成" : "知道了") { dismiss() }
                    .buttonStyle(MonitorButtonStyle()).keyboardShortcut(.cancelAction)
                if lock == nil {
                    Button("断开") {
                        dismiss()
                        Task {
                            guard !center.wirelessBusy, !center.refreshing, !center.shuttingDown else { return }
                            await center.disconnect(device)
                            if !center.wirelessSuccess && !center.shuttingDown {
                                center.notice = .init(title: "无法断开连接", message: center.wirelessMessage)
                            }
                        }
                    }
                    .buttonStyle(MonitorButtonStyle(tint: destructiveFill))
                    .disabled(center.wirelessBusy || center.refreshing)
                }
            }
        }
        .padding(18).frame(width: 318, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .xpinPanelSurface()
    }
}
