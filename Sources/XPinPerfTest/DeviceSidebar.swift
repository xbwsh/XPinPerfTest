import XPinCore
import AppKit
import SwiftUI

typealias MonitorButtonStyle = XPinCore.XPinButton

extension MonitorButtonStyle {
    init(tint: Color?) { self.init(fill: tint) }
}

struct DeviceSidebar: View {
    @ObservedObject var center: DeviceCenter
    @ViewState private var showHistory = false

    var body: some View {
        let checking = center.monitors.filter { $0.connection == .checking }
        let connected = center.connected
        let live = center.monitoring
        let saved = center.records
        DeviceSections(connected: connected.map(\.id.uuidString), checking: checking.map(\.id.uuidString),
                       peers: center.offlinePeers, live: live.map(\.id.uuidString), saved: saved.map(\.id.uuidString),
                       selection: center.selection?.uuidString, message: center.selected == nil ? "" : center.deviceMessage,
                       showHistory: $showHistory) {
            rows(connected, connected: true)
            if !checking.isEmpty {
                Text("确认连接中 · \(checking.count)").font(.caption)
                    .foregroundStyle(warningColor).padding(.horizontal, 9).frame(height: 21)
                rows(checking, connected: true)
            }
        } peer: { peer in
            WirelessHistoryRow(center: center, peer: peer)
        } browser: {
            HistoryBrowser(center: center)
        } monitoring: {
            rows(live)
        } records: {
            rows(saved)
        } tools: { EmptyView() }
        .alert(center.notice?.title ?? "", isPresented: Binding(
            get: { center.notice != nil }, set: { if !$0 { center.notice = nil } }
        ), presenting: center.notice) { _ in
            Button("知道了", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func rows(_ monitors: [Monitor], connected: Bool = false) -> some View {
        ForEach(monitors) { monitor in
            let name = center.displayName(for: monitor.device)
            if connected {
                ConnectedDeviceRow(center: center, monitor: monitor, name: name)
                    .id(monitor.id.uuidString)
                    .sidebarTransition()
            } else {
                DeviceRow(center: center, monitor: monitor, name: name, selected: center.selection == monitor.id) {
                    center.select(monitor)
                }
                .id(monitor.id.uuidString)
                .sidebarTransition()
            }
        }
    }
}

private struct DeviceRow: View {
    let center: DeviceCenter
    @ViewState private var deletion: UUID?

    @ObservedObject var monitor: Monitor
    let name: String
    let selected: Bool
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            selector
            if !monitor.running {
                RecordActions(format: "Excel", context: monitor.recordedApp + " · " + name,
                              canExport: monitor.sampleCount > 0, export: { center.exportExcel(monitor) }) {
                    deletion = monitor.recordID
                }
                .disabled(!monitor.canReset)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 7).frame(minHeight: 58)
        .background(selected ? accent.opacity(0.11) : Color.primary.opacity(hovered ? 0.05 : 0),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent.opacity(0.29) : .clear))
        .motion(selected)
        .motion(hovered, duration: 0.1)
        .onHover { hovered = $0 }
        .modifier(DeleteRecordConfirmation(center: center, monitor: monitor, deletion: $deletion))
    }

    private var selector: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    ApplicationIcon(app: monitor.packages.first { $0.id == monitor.recordedBundleID }
                                    ?? InstalledApp(id: monitor.recordedBundleID, name: monitor.recordedApp),
                                    size: 23)
                    Text(monitor.recordedApp)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? accent : Color.primary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if monitor.connection == .checking {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(warningColor)
                            .help("正在确认设备连接，采集尚未停止")
                    }
                    if monitor.running {
                        Text(elapsedTimeText(monitor.recordingDuration)).transaction { $0.animation = nil }
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(accent).fixedSize()
                    } else {
                        statusLabel.fixedSize()
                    }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    Text(name)
                        .font(.system(size: 11)).foregroundStyle(muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if monitor.running { statusLabel.fixedSize() }
                }
                if !monitor.running {
                    HStack(spacing: 6) {
                        Text(monitor.recordedAt, format: .dateTime.month().day().hour().minute())
                        Text("·")
                        Text(elapsedTimeText(monitor.recordingDuration)).monospacedDigit()
                    }
                    .font(.system(size: 11)).foregroundStyle(muted).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(monitor.recordedApp) · \(name) · \(monitor.recordedAt.formatted())")
    }

    private var statusLabel: some View {
        let status = monitor.recordStatus
        return HStack(spacing: 4) {
            switch status {
            case .exporting:
                ProgressView().controlSize(.mini).tint(cpuColor)
            case .exported:
                Image(systemName: "checkmark")
            case .pending, .modified, .capturing:
                Circle().frame(width: 5, height: 5)
            }
            Text(status.rawValue)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(statusColor(status))
    }

    private func statusColor(_ status: Monitor.RecordStatus) -> Color {
        switch status {
        case .capturing, .exported: return accent
        case .exporting: return cpuColor
        case .pending, .modified: return warningColor
        }
    }
}

private struct HistoryBrowser: View {
    @ObservedObject var center: DeviceCenter
    @ViewState private var visible = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeviceHistorySearch(peers: center.offlinePeers) { peer in
                WirelessHistoryRow(center: center, peer: peer)
                    .onAppear { visible.insert(peer.id) }
                    .onDisappear { visible.remove(peer.id) }
            }
            Divider()
            Picker("空闲释放", selection: $center.idleMinutes) {
                Text("不自动释放").tag(0)
                ForEach([5, 10, 15, 30, 60], id: \.self) { Text("\($0) 分钟").tag($0) }
            }
            Text("仅释放本软件建立且已核实的无线连接。采集期间暂停释放和历史端口检测。")
                .font(.caption).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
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
    var body: some View {
        let usb = peer.platform != .iPhone && center.devices.contains {
            $0.platform == peer.platform && !$0.isWireless && $0.hardwareSerial == peer.serial
        }
        let last = center.availability[peer.id] ?? .unknown
        let status: LinkAvailability = usb && last != .connecting && last != .failed ? .usbReady : last
        HistoryCard(peer, status: status, blocked: center.wirelessBusy || center.refreshing,
                    reconnect: { Task { await center.reconnect(peer) } }, forget: { center.forget(peer) })
    }
}

struct ConnectionGuide: View {
    @ObservedObject var center: DeviceCenter
    let search: () -> Void

    var body: some View {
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
            Text("连接手机后查找设备，选择应用即可开始采集。")
                .font(.system(size: 14)).foregroundStyle(muted).padding(.top, 10)
            HStack(spacing: 12) {
                Button(action: search) {
                    Label(center.refreshing ? "查找中…" : "查找设备", systemImage: "arrow.triangle.2.circlepath")
                        .frame(width: 102)
                }.buttonStyle(MonitorButtonStyle(tint: accent))
                ManualConnectionButton(center: center, edge: .bottom).frame(width: 126)
            }
            .disabled(center.refreshing || center.wirelessBusy)
            .padding(.top, 24)
            VStack(spacing: 15) {
                guideRow("smartphone", "Android", "授权 USB 调试后可一键转无线，也可手动配对。")
                Divider()
                guideRow("iphone", "iPhone", "通过 USB 信任此电脑，在 iPhone 上打开开发者模式。")
                Divider()
                guideRow("smartphone", DevicePlatform.harmonyOS.rawValue, center.hasHDC ?
                    "授权 USB 调试后可一键转无线，也可手动输入地址。" : HDC.missingToolMessage)
            }
            .padding(18).frame(maxWidth: 470)
            .background(panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(hairline))
            .padding(.top, 44)
            if !center.deviceMessage.isEmpty {
                Text(center.deviceMessage)
                    .font(.callout).foregroundStyle(warningColor).textSelection(.enabled)
                    .multilineTextAlignment(.center).frame(maxWidth: 500)
                    .padding(.top, 18)
            }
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
