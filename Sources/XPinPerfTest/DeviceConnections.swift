import SwiftUI

private enum RowActions {
    static let badge: CGFloat = 62
    static let menu: CGFloat = 26
    static let gap: CGFloat = 5
    static let inset = badge + menu + 2 * gap
}

private extension View {
    func connectionBadge() -> some View {
        font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .frame(width: RowActions.badge, height: 24)
            .foregroundStyle(accent)
            .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Selection, USB-to-Wi-Fi and disconnection are separate hit targets.
struct ConnectedDeviceRow: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let name: String
    @ViewState private var hovered = false
    @ViewState private var connecting = false

    private var selected: Bool { center.selection == monitor.id }

    var body: some View {
        let device = monitor.device
        let online = monitor.connection == .online
        let disconnecting = center.isDisconnecting(device)
        let canSwitch = online && device.transport == "USB" && device.platform != .iPhone
        let unplug = online && selected && device.platform != .iPhone && device.isWireless &&
            center.connected.contains { !$0.device.isWireless && !$0.running && $0.device.samePhone(as: device) }
        let showsBadge = !disconnecting && (canSwitch || unplug)
        let compact = showsBadge && (monitor.running || monitor.hasRecording)
        ZStack(alignment: .bottomTrailing) {
            Button { center.select(monitor) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? accent : Color.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: compact ? 3 : 5) {
                        if !online {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        } else if monitor.running {
                            Image(systemName: "waveform").foregroundStyle(accent).help("采集中")
                        } else if monitor.hasRecording {
                            Image(systemName: "chart.xyaxis.line").foregroundStyle(muted).help("有采集记录")
                        }
                        Text(device.platform.rawValue)
                        if !compact { Text("·") }
                        Image(systemName: device.isWireless ? "wifi" : "cable.connector")
                        Text(device.transport ?? "USB")
                        if disconnecting {
                            Spacer(minLength: 2)
                            DisconnectProgress()
                        }
                    }
                    .font(.system(size: 11)).lineLimit(1).foregroundStyle(muted)
                    .frame(height: 24)
                    .minimumScaleFactor(0.9)
                    .padding(.trailing, showsBadge ? RowActions.inset : 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(center.displayLabel(for: device))

            if !disconnecting && (online || (device.disconnectsLocally && monitor.connection == .checking)) {
                HStack(spacing: RowActions.gap) {
                    if canSwitch {
                        wifiButton(device)
                    } else if unplug {
                        Text("可拔线").connectionBadge()
                            .help("已确认这台设备的 Wi-Fi 连接，可以拔掉 USB 数据线。")
                    }
                    DisconnectButton(center: center, target: .device(device))
                }
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 58)
        .background(selected ? accent.opacity(0.11) : Color.white.opacity(hovered ? 0.05 : 0),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent.opacity(0.29) : .clear))
        .onHover { hovered = $0 }
    }

    private func wifiButton(_ device: TestDevice) -> some View {
        let connected = center.devices.contains { $0.isWireless && $0.samePhone(as: device) }
        let title = connected ? "切换至 Wi-Fi" : "一键无线连接"
        let detail = connected ? "使用已连接的 Wi-Fi" :
            "手机与 Mac 需连接同一 Wi-Fi。必要时会开启手机的 5555 端口，调试服务将短暂重连。"
        return Button {
            connecting = true
            Task {
                defer { connecting = false }
                await center.enableWireless(from: device)
                if !center.wirelessSuccess {
                    center.notice = .init(title: "无法切换到 Wi-Fi", message: center.wirelessMessage)
                }
            }
        } label: {
            Group {
                if connecting {
                    ProgressView().controlSize(.small)
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "wifi")
                        Text(connected ? "切换" : "转无线")
                    }
                }
            }
            .connectionBadge()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(center.wirelessBusy || center.refreshing || connecting)
        .accessibilityLabel("\(title) · \(name)")
        .help("\(title)\n\(detail)")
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
    enum Target: Equatable {
        case device(TestDevice)
        case androidGroup([TestDevice])
    }

    @ObservedObject var center: DeviceCenter
    let target: Target
    @ViewState private var presented = false

    var body: some View {
        Button { presented = true } label: {
            switch target {
            case .device(let device):
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(presented ? accent : muted)
                    .frame(width: RowActions.menu, height: 24)
                    .background(Color.white.opacity(presented ? 0.11 : 0.05), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                    .accessibilityLabel("断开 \(center.displayLabel(for: device)) 的连接")
                    .help("断开 \(center.displayLabel(for: device)) 的连接")
            case .androidGroup:
                Text("断开 Android Wi-Fi").font(.caption)
                    .help("断开 XPinPerfTest 建立的全部 Android 无线连接")
            }
        }
        .buttonStyle(.plain)
        .disabled(center.wirelessBusy || center.refreshing)
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            DisconnectPanel(center: center, target: target)
        }
        .onChange(of: target) { _ in presented = false }
    }
}

struct DisconnectPanel: View {
    @ObservedObject var center: DeviceCenter
    let target: DisconnectButton.Target
    @Environment(\.dismiss) private var dismiss

    private var lock: String? {
        switch target {
        case .device(let device):
            return center.connectionLock(for: device)
        case .androidGroup:
            return center.monitoring.contains { $0.selectedPlatform == .android }
                ? "请先停止 Android 设备的采集，再断开全部无线连接。" : nil
        }
    }

    private var detail: String {
        switch target {
        case .androidGroup(let devices):
            return "将断开 XPinPerfTest 建立的 \(devices.count) 条 Android 无线连接。共享 ADB、USB 和其他平台的连接会保留。"
        case .device(let device):
            if device.platform == .iPhone {
                return "只断开 XPinPerfTest 中的这条连接，保留配对和采集记录。点击「查找设备」可重新连接。"
            }
            if !device.isWireless {
                return "只断开 XPinPerfTest 中的 USB 连接，保留采集记录。点击「查找设备」可重新连接。"
            }
            if device.platform == .harmonyOS && device.hdcOwned != true {
                return "只在 XPinPerfTest 中断开，保留共享 HDC 连接和采集记录。点击「查找设备」可重新连接。"
            }
            if device.platform == .android && device.adbSessionID == nil {
                return "其他工具也可能在使用这条共享 ADB 连接。断开后它们需要重新连接，采集记录会保留。"
            }
            return "将断开这台手机的 Wi-Fi 调试连接，保留 USB 连接和采集记录。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(lock == nil ? "断开连接" : "采集中，无法断开", systemImage: lock == nil ? "link" : "lock.fill")
                .font(.headline)
            if case .device(let device) = target {
                VStack(alignment: .leading, spacing: 4) {
                    Text(center.displayName(for: device)).font(.system(size: 14, weight: .semibold))
                    Text("\(device.platform.rawValue) · \(device.transport ?? "USB")").font(.caption).foregroundStyle(muted)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(lock ?? detail)
                .font(.system(size: 12)).foregroundStyle(lock == nil ? muted : Color.orange)
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
            HStack(spacing: 8) {
                Spacer()
                Button(lock == nil ? "取消" : "知道了") { dismiss() }
                    .buttonStyle(MonitorButtonStyle()).keyboardShortcut(.cancelAction)
                if lock == nil {
                    Button("断开") {
                        dismiss()
                        Task {
                            guard !center.wirelessBusy, !center.refreshing, !center.shuttingDown else { return }
                            switch target {
                            case .device(let device): await center.disconnect(device)
                            case .androidGroup: await center.disconnectAllAndroidWireless()
                            }
                            if !center.wirelessSuccess && !center.shuttingDown {
                                center.notice = .init(title: "无法断开连接", message: center.wirelessMessage)
                            }
                        }
                    }
                    .buttonStyle(MonitorButtonStyle(tint: Color(red: 1, green: 0.53, blue: 0.51)))
                    .disabled(center.wirelessBusy || center.refreshing)
                }
            }
        }
        .padding(18).frame(width: 318, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(panel.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}
