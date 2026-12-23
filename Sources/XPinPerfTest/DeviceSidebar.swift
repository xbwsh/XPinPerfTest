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
            .background(tint ?? Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(hairline))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.68 : 1)
    }
}

struct DeviceSidebar: View {
    @ObservedObject var center: DeviceCenter
    @ViewState private var contentHeights: [DeviceRow.Kind: CGFloat] = [:]

    var body: some View {
        GeometryReader { geometry in
            let checking = center.monitors.filter { $0.connection == .checking }
            let saved = center.records
            // The headings stay visible even with a large lab of phones.
            // Leave at least one full row in each list at the minimum height.
            let hasSaved = !saved.isEmpty
            let rowSpace = max(195, geometry.size.height - 48 - (hasSaved ? 3 : 2) * 26
                               - (hasSaved ? 2 : 1) * 33)
            let savedHeight = hasSaved ? min(max(height(saved.count), contentHeights[.saved] ?? 0), rowSpace * 0.25) : 0
            let remaining = rowSpace - savedHeight
            let connectedHeight = height(center.connected.count + checking.count)
                + (checking.isEmpty ? 0 : 26)
                + (center.deviceMessage.isEmpty || center.selected == nil ? 0 : 38)
            let liveHeight = max(height(center.monitoring.count), contentHeights[.recording] ?? 0)
            let first = min(max(connectedHeight, contentHeights[.connected] ?? 0), remaining - min(liveHeight, remaining * 0.48))
            VStack(alignment: .leading, spacing: 16) {
                group("已连接", center.connected, type: .connected, height: first,
                      empty: "暂无已连接设备", checking: checking)
                Divider().padding(.horizontal, 8)
                group("监控中", center.monitoring, type: .recording,
                      height: min(liveHeight, remaining - first), empty: "暂无监控任务")
                if hasSaved {
                    Divider().padding(.horizontal, 8)
                    group("测试记录", saved, type: .saved, height: max(savedHeight, rowSpace - first - liveHeight))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 24)
        }
        .alert(center.notice?.title ?? "", isPresented: Binding(
            get: { center.notice != nil }, set: { if !$0 { center.notice = nil } }
        ), presenting: center.notice) { _ in
            Button("知道了", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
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
                    .background(Color.white.opacity(0.065), in: Capsule())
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
                                .foregroundStyle(.orange).padding(.horizontal, 9).frame(height: 21)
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
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help("正在确认设备连接，采集尚未停止")
                    } else if monitor.running {
                        Circle().fill(accent).frame(width: 6, height: 6)
                    } else {
                        Text(monitor.recordedAt, style: .time).font(.caption2).foregroundStyle(muted)
                    }
                    Text(elapsedTimeText(monitor.recordingDuration))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(monitor.running ? accent : muted)
                        .fixedSize()
                }
                Text(name)
                    .font(.system(size: 11)).foregroundStyle(muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 58)
            .background(selected ? accent.opacity(0.11) : Color.white.opacity(hovered ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent.opacity(0.29) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(monitor.recordedApp) · \(name) · \(monitor.recordedAt.formatted())")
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
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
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
