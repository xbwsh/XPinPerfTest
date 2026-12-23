import AppKit
import SwiftUI

struct MonitorButtonStyle: ButtonStyle {
    var tint: Color?
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(tint == nil ? Color.primary : canvas)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(tint ?? Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(hairline))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.68 : 1)
    }
}

struct DeviceSidebar: View {
    @ObservedObject var center: DeviceCenter
    @ViewState private var showHistory = false
    @ViewState private var contentHeights: [DeviceRow.Kind: CGFloat] = [:]

    var body: some View {
        GeometryReader { geometry in
            let checking = center.monitors.filter { $0.connection == .checking }
            let saved = center.records
            let peers = center.offlinePeers
            let peerHeight = peers.isEmpty ? CGFloat.zero : min(height(peers.count), max(60, geometry.size.height * 0.19))
            // The headings stay visible even with a large lab of phones.
            // Leave at least one full row in each list at the minimum height.
            let hasSaved = !saved.isEmpty
            let compact = !peers.isEmpty && geometry.size.height < 600
            let spacing: CGFloat = compact ? 10 : 16
            let inset: CGFloat = compact ? 14 : 24
            let sections: CGFloat = hasSaved ? 4 : 3
            let headings = sections * 26 + (sections - 1) * (2 * spacing + 1)
            let rowSpace = max(174, geometry.size.height - inset * 2 - headings - peerHeight)
            let savedHeight = hasSaved ? min(max(height(saved.count), contentHeights[.saved] ?? 0), rowSpace * 0.25) : 0
            let remaining = rowSpace - savedHeight
            let connectedHeight = height(center.connected.count + checking.count)
                + (checking.isEmpty ? 0 : 26)
                + (center.deviceMessage.isEmpty || center.selected == nil ? 0 : 38)
            let liveHeight = max(height(center.monitoring.count), contentHeights[.recording] ?? 0)
            let first = min(max(connectedHeight, contentHeights[.connected] ?? 0), remaining - min(liveHeight, remaining * 0.48))
            VStack(alignment: .leading, spacing: spacing) {
                group("已连接", center.connected, type: .connected, height: first,
                      empty: "暂无已连接设备", checking: checking)
                Divider().padding(.horizontal, 8)
                historySection(peers, height: peerHeight)
                Divider().padding(.horizontal, 8)
                group("监控中", center.monitoring, type: .recording,
                      height: min(liveHeight, remaining - first), empty: "暂无监控任务")
                if hasSaved {
                    Divider().padding(.horizontal, 8)
                    group("测试记录", saved, type: .saved, height: max(savedHeight, rowSpace - first - liveHeight))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, inset)
        }
        .alert(center.notice?.title ?? "", isPresented: Binding(
            get: { center.notice != nil }, set: { if !$0 { center.notice = nil } }
        ), presenting: center.notice) { _ in
            Button("知道了", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func historySection(_ peers: [WirelessPeer], height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("历史设备").font(.system(size: 13, weight: .semibold))
                Text("\(peers.count)").font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 6).frame(height: 17)
                    .background(Color.primary.opacity(0.065), in: Capsule())
                Spacer(minLength: 2)
                Button("查看全部") { showHistory = true }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(accent)
                    .popover(isPresented: $showHistory) { HistoryBrowser(center: center) }
            }
            .foregroundStyle(muted)
            .padding(.horizontal, 9)
            if !peers.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(Array(peers.prefix(5))) { peer in
                            WirelessHistoryRow(center: center, peer: peer)
                        }
                    }
                }
                .frame(height: height)
            }
        }
    }

    private func height(_ count: Int) -> CGFloat {
        count == 0 ? 32 : CGFloat(count) * 63 - 5
    }

    private func group(_ title: String, _ monitors: [Monitor], type: DeviceRow.Kind,
                       height: CGFloat, empty: String = "", checking: [Monitor] = []) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text("\(monitors.count)").font(.system(size: 11, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 6).frame(height: 17)
                    .background(Color.primary.opacity(0.065), in: Capsule())
                Spacer()
                if type == .connected {
                    let owned = center.devices.filter { $0.platform == .android && $0.adbSessionID != nil }
                    if center.disconnectingAllAndroid {
                        DisconnectProgress()
                    } else if owned.count > 1 {
                        DisconnectButton(center: center, target: .androidGroup(owned))
                    }
                }
            }
            .foregroundStyle(type == .recording && !monitors.isEmpty ? accent : muted)
            .padding(.horizontal, 9)

            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        if monitors.isEmpty && checking.isEmpty {
                            Text(empty)
                                .font(.system(size: 12)).foregroundStyle(muted.opacity(0.78))
                                .padding(.horizontal, 9).frame(height: 32)
                        }
                        rows(monitors, type: type)
                        if !checking.isEmpty {
                            Text("确认连接中 · \(checking.count)").font(.caption)
                                .foregroundStyle(warningColor).padding(.horizontal, 9).frame(height: 21)
                            rows(checking, type: type)
                        }
                        if type == .connected, !center.deviceMessage.isEmpty, center.selected != nil {
                            Text(center.deviceMessage).font(.caption).foregroundStyle(muted)
                                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 9)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        GeometryReader { content in
                            Color.clear
                                .onAppear { contentHeights[type] = content.size.height }
                                .onChange(of: content.size.height) { contentHeights[type] = $0 }
                        }
                    }
                }
                .frame(height: height)
                .onAppear {
                    if let id = center.selection { reader.scrollTo(id) }
                }
                .onChange(of: center.selection) { id in
                    if let id { reader.scrollTo(id) }
                }
                .onChange(of: monitors.map(\.id)) { _ in
                    if let id = center.selection { reader.scrollTo(id) }
                }
            }
        }
    }

    private func rows(_ monitors: [Monitor], type: DeviceRow.Kind) -> some View {
        ForEach(monitors) { monitor in
            let name = center.displayName(for: monitor.device)
            if type == .connected {
                ConnectedDeviceRow(center: center, monitor: monitor, name: name)
                    .id(monitor.id)
            } else {
                DeviceRow(monitor: monitor, name: name, selected: center.selection == monitor.id) {
                    center.select(monitor)
                }
                .id(monitor.id)
            }
        }
    }
}

private struct DeviceRow: View {
    enum Kind { case connected, recording, saved }

    @ObservedObject var monitor: Monitor
    let name: String
    let selected: Bool
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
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
                    } else if !monitor.running {
                        Text(monitor.recordedAt, style: .time).font(.caption2).foregroundStyle(muted)
                    }
                    Text(elapsedTimeText(monitor.recordingDuration))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(monitor.running ? accent : muted)
                        .fixedSize()
                }
                HStack(alignment: .bottom, spacing: 6) {
                    Text(name)
                        .font(.system(size: 11)).foregroundStyle(muted)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    statusLabel.fixedSize()
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 58)
            .background(selected ? accent.opacity(0.11) : Color.primary.opacity(hovered ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent.opacity(0.29) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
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
    @ViewState private var query = ""
    @ViewState private var visible = Set<String>()

    var body: some View {
        let peers = center.offlinePeers.filter { $0.matches(query.trimmingCharacters(in: .whitespaces)) }
        VStack(alignment: .leading, spacing: 12) {
            Text("历史设备 · \(peers.count)").font(.headline)
            TextField("搜索设备名称、平台或地址", text: $query)
            ScrollView {
                LazyVStack(spacing: 5) {
                    if peers.isEmpty { Text("暂无匹配的离线设备").foregroundStyle(muted) }
                    ForEach(peers) { peer in
                        WirelessHistoryRow(center: center, peer: peer)
                            .help(peer.platform == .iPhone ? peer.name : peer.address)
                            .onAppear { visible.insert(peer.id) }
                            .onDisappear { visible.remove(peer.id) }
                    }
                }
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
    @ViewState private var confirming = false

    var body: some View {
        let status = center.availability[peer.id] ?? .unknown
        VStack(alignment: .leading, spacing: 4) {
            Text(peer.name)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 5) {
                Text(peer.platform.rawValue).foregroundStyle(muted)
                if status == .checking || status == .connecting {
                    ProgressView().controlSize(.mini)
                }
                Text(status.rawValue)
                    .foregroundStyle(status == .reachable ? accent : muted)
                    .help("仅表示上次检测的调试端口能否访问。暂不可达也可能是换网、休眠或未开启无线调试。")
                Spacer(minLength: 0)
                Button("重连") { Task { await center.reconnect(peer) } }
                    .buttonStyle(.plain).foregroundStyle(accent)
                    .padding(.horizontal, 7).frame(height: 23)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .disabled(center.wirelessBusy || center.refreshing || status == .changed)
                    .accessibilityLabel("重连\(peer.name)")
                Button { confirming = true } label: {
                    Image(systemName: "trash").frame(width: 20, height: 23)
                }
                .buttonStyle(.plain).foregroundStyle(muted)
                .disabled(center.wirelessBusy)
                .help("忘记设备").accessibilityLabel("忘记\(peer.name)")
            }
            .font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .alert("忘记「\(peer.name)」？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("忘记设备", role: .destructive) { center.forget(peer) }
        } message: {
            Text("仅移除本机保存的无线连接信息，保留测试记录和系统配对。")
        }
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
