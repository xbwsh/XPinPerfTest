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
    @ViewState private var showHistory = false

    var body: some View {
        let devices = center.sidebarMonitors
        let checking = devices.filter { $0.connection == .checking }.count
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
                          keywords: [monitor.sidebarTitle(labels), monitor.recordedBundleID])
        }
        DeviceSections(connected: devices.count - checking, checking: checking,
                       peers: center.sidebarPeers, live: live.count, saved: saved,
                       selection: selection, message: center.selected == nil ? "" : center.deviceMessage,
                       showHistory: $showHistory) {
            rows(devices, connected: true)
        } peer: { peer in
            WirelessHistoryRow(center: center, peer: peer)
        } browser: {
            HistoryBrowser(center: center)
        } monitoring: {
            rows(live)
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

    private func rows(_ monitors: [Monitor], connected: Bool = false) -> some View {
        ForEach(monitors) { monitor in
            let name = center.displayName(for: monitor.device)
            if connected {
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
        ApplicationIcon(app: packages.first { $0.id == recordedBundleID }
                        ?? InstalledApp(id: recordedBundleID, name: recordedApp), size: 21)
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
        SidebarRecordRow(title: title, subtitle: name,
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
        VStack(alignment: .leading, spacing: 12) {
            DeviceHistorySearch(peers: center.sidebarPeers) { peer in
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
        let status = ConnectionHistory.status(peer, last: center.availability[peer.id], detached: false)
        HistoryCard(peer, status: status, blocked: center.wirelessBusy || center.refreshing,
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
