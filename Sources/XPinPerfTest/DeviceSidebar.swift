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

    var body: some View {
        let devices = center.sidebarMonitors
        let pending = center.sidebarPending
        let visible = devices.map(\.device) + pending
        let peers = center.sidebarPeers
        let checking = devices.filter { $0.connection == .checking || center.checkingLinks.contains($0.device) || center.missingLinks.contains($0.device) }.count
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
        DeviceSections(connected: devices.count - checking, checking: checking, pending: pending.count,
                       peers: peers, live: live.count, saved: saved,
                       selection: selection, message: center.deviceMessage,
                       showHistory: $showHistory, showAnalysis: $showAnalysis,
                       analysis: AnalysisSidebar(analysis, records: records.map {
                           $0.analysisRecord(displayName: center.displayName(for: $0.device))
                       })) {
            rows(devices, among: visible)
            ForEach(pending, id: \.self) { device in
                PerformancePendingCard(center: center, device: device, visible: visible)
                    .disabled(center.refreshing || center.wirelessBusy).sidebarTransition()
            }
        } peer: { peer in
            WirelessHistoryRow(center: center, peer: peer, peers: peers)
        } browser: {
            HistoryBrowser(center: center)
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
        .alert(center.notice?.title ?? "", isPresented: Binding(
            get: { center.notice != nil }, set: { if !$0 { center.notice = nil } }
        ), presenting: center.notice) { _ in
            Button("知道了", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func rows(_ monitors: [Monitor], among visible: [TestDevice], monitoring: Bool = false) -> some View {
        ForEach(monitors) { monitor in
            let name = monitor.device.cardName(among: visible)
            if !monitoring {
                ConnectedDeviceRow(center: center, monitor: monitor, name: name)
                    .sidebarTransition()
            } else {
                DeviceRow(monitor: monitor, name: name, selected: center.selection == monitor.id) {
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
    @ViewState private var restartTarget: TestDevice?

    var body: some View {
        PendingDeviceCard(device, among: visible, requiresWiFi: true, otherStatus: center.localLinks.label(device), connect: {
            Task {
                if let peer = center.localLinks.candidate(device, in: center.sharedCandidates) {
                    await center.reconnect(peer)
                } else if device.isWireless { await center.connectPending(device) }
                else { restartTarget = await center.switchPendingToWireless(device) }
            }
        }) {
            if let usb = center.pendingDevices.first(where: {
                !$0.isWireless && ($0 == device || $0.samePhone(as: device))
            }) {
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
            if let id = ConnectionHistory.sidebarIdentity(device),
               let peer = center.remembered.first(where: { $0.id == id }) ?? WirelessPeer.verified(device) {
                ForgetDeviceButton(peer, title: device.cardName(among: visible), blocked: center.wirelessBusy || center.refreshing) {
                    center.forget(peer)
                }
            }
        }
        .alert("开启 5555 端口并重启手机调试服务？", isPresented: Binding(
            get: { restartTarget != nil }, set: { if !$0 { restartTarget = nil } }
        ), presenting: restartTarget) { target in
            Button("取消", role: .cancel) {}
            Button("开启并重启", role: .destructive) {
                Task { _ = await center.switchPendingToWireless(device, confirmed: target) }
            }
        } message: { target in
            Text("「\(target.name)」未接受无线连接。继续会短暂中断这台设备的 USB 调试，可能影响其他采集工具。取消后可在「…」中选择「有线连接」。")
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
                    if monitor.connection == .checking {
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
    @ViewState private var visible = Set<String>()

    var body: some View {
        let peers = center.sidebarPeers
        VStack(alignment: .leading, spacing: 12) {
            DeviceHistorySearch(peers: peers) { peer in
                WirelessHistoryRow(center: center, peer: peer, peers: peers)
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
    var body: some View {
        let status = center.availabilityFor(peer)
        HistoryCard(peer, among: peers, status: status, usbStatus: center.localLinks.usbLabel(peer),
                    blocked: center.wirelessBusy || center.refreshing,
                    perform: { action in Task { await center.historyAction(peer, action: action) } }, forget: { center.forget(peer) })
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
            Text("点击「转无线」或「无线连接」。如需有线测试，点「…」选择「有线连接」。")
                .font(.system(size: 14)).foregroundStyle(muted).padding(.top, 10)
            HStack(spacing: 12) {
                Button(action: search) {
                    Label(center.refreshing ? "查找中…" : "查找设备", systemImage: "arrow.triangle.2.circlepath")
                        .frame(width: 102)
                }.buttonStyle(MonitorButtonStyle(tint: accent))
                ManualConnectionButton(center: center, edge: .bottom).frame(width: 126)
                ThermalLayoutButton()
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
