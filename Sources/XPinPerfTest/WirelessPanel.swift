import SwiftUI

struct ManualConnectionButton: View {
    @ObservedObject var center: DeviceCenter
    var edge: Edge = .trailing
    @ViewState private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("手动连接", systemImage: "wifi").frame(maxWidth: .infinity)
        }
        .buttonStyle(MonitorButtonStyle())
        .disabled(center.refreshing || center.wirelessBusy)
        .help("通过配对码或地址手动连接 Android、Harmony 设备")
        .accessibilityLabel("手动连接")
        .popover(isPresented: $showing, arrowEdge: edge) { WirelessPanel(center: center) }
    }
}

@MainActor
struct WirelessPanel: View {
    private enum Method: String {
        case pair = "配对码"
        case address = "输入地址"
    }

    @ObservedObject var center: DeviceCenter
    @ViewState private var platform: DevicePlatform
    @ViewState private var method: Method
    @Environment(\.dismiss) private var dismiss
    @ViewState private var showStatus = false
    @ViewState private var pairAddress = ""
    @ViewState private var pairCode = ""
    @ViewState private var androidAddress = ""
    @ViewState private var harmonyAddress = ""
    @ViewState private var restartConfirmation: DeviceCenter.WirelessRetry?

    init(center: DeviceCenter) {
        self.center = center
        let selected = center.selected?.selectedPlatform
        let available = center.devices.first { $0.platform != .iPhone }?.platform
        let platform = (selected == .iPhone ? available : selected) ?? .android
        _platform = .init(initialValue: platform)
        _method = .init(initialValue: .pair)
    }

    private var busy: Bool { center.wirelessBusy || center.refreshing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "wifi").foregroundStyle(accent)
                Text("手动连接").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(muted).accessibilityLabel("关闭手动连接")
            }
            platformPicker
            Group {
                if platform == .android { methodPicker }
                else { harmonyHeader }
            }
            .frame(height: 26, alignment: .bottom)
            VStack(alignment: .leading, spacing: 10) {
                feedback.frame(height: 44, alignment: .center)
                Group {
                    if platform == .harmonyOS && !center.hasHDC {
                        Button(center.refreshing ? "正在检测…" : "重新检测 HDC") {
                            Task { await center.refreshDevices(discoverWireless: false) }
                        }
                        .buttonStyle(MonitorButtonStyle())
                        .frame(maxWidth: .infinity, minHeight: 78)
                    } else if platform == .android && method == .pair {
                        pairingForm
                    } else {
                        addressForm
                    }
                }.disabled(busy)
            }
        }
        .padding(20)
        // Match the Android pairing page, including while waiting or retrying.
        .frame(width: 412, height: 296, alignment: .topLeading)
        .background(panel.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("重启 XPinPerfTest 的无线 ADB 服务？", isPresented: Binding(
            get: { restartConfirmation != nil }, set: { if !$0 { restartConfirmation = nil } }
        ), presenting: restartConfirmation) { retry in
            Button("取消", role: .cancel) {}
            Button("重启并重连", role: .destructive) {
                showStatus = true
                Task { await center.restartADBAndReconnect(retry) }
            }
        } message: { retry in
            Text("XPinPerfTest 会断开自己建立的无线连接并重连 \(retry.address)，其他无线设备可能需要手动重连。USB 和共享 ADB 连接会保留。")
        }
    }

    private var platformPicker: some View {
        HStack(spacing: 4) {
            ForEach([DevicePlatform.android, .harmonyOS]) { item in
                let selected = platform == item
                Button {
                    if !selected { platform = item; showStatus = false }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? accent : muted)
                        .frame(maxWidth: .infinity).frame(height: 32)
                        .background(selected ? accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(canvas, in: RoundedRectangle(cornerRadius: 10))
        .disabled(busy)
    }

    private var methodPicker: some View {
        let methods: [Method] = [.pair, .address]
        return HStack(spacing: 0) {
            ForEach(methods, id: \.self) { item in
                let selected = method == item
                Button {
                    method = item
                    showStatus = false
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : muted)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            Capsule().fill(selected ? accent : .clear).frame(width: 40, height: 2)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .background(alignment: .bottom) { Rectangle().fill(hairline).frame(height: 1) }
        .disabled(busy)
    }

    private func hint(_ message: String, color: Color = muted) -> some View {
        Text(message).font(.system(size: 12)).foregroundStyle(color).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func input(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .textFieldStyle(.plain).font(.system(size: 13).monospacedDigit())
            .padding(.horizontal, 10).frame(height: 34)
            .background(canvas, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(hairline))
            .accessibilityLabel(title)
    }

    private var harmonyHeader: some View {
        HStack(spacing: 6) {
            Label("无线调试", systemImage: "wifi").font(.system(size: 13, weight: .semibold))
            Spacer()
            Circle().fill(center.hasHDC ? accent : Color.orange).frame(width: 6, height: 6)
            Text(center.hasHDC ? "HDC 可用" : "HDC 不可用").font(.caption).foregroundStyle(muted)
        }
        .padding(.bottom, 10)
        .background(alignment: .bottom) { Rectangle().fill(hairline).frame(height: 1) }
    }

    private var instructions: String {
        if platform == .harmonyOS {
            return "手机和 Mac 连接同一 Wi-Fi。在手机「开发者选项 → 无线调试」查看 IP 地址和端口。"
        }
        return method == .pair
            ? "在手机「无线调试」中选「使用配对码配对设备」。配对后若未连上，可切换到「输入地址」。"
            : "已配对的手机可直接连接。请填写「无线调试」主页上的 IP 地址和端口。"
    }

    private var addressForm: some View {
        let address = platform == .harmonyOS ? $harmonyAddress : $androidAddress
        let value = address.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 10) {
            input("IP 地址和端口，例如 192.168.1.20:5555", text: address)
            HStack(spacing: 10) {
                Label(platform == .harmonyOS ? "连接时请在手机上允许调试" : "请使用无线调试主页的连接端口",
                      systemImage: platform == .harmonyOS ? "iphone" : "info.circle")
                    .font(.caption).foregroundStyle(muted)
                Spacer()
                Button {
                    showStatus = true
                    let target = platform
                    Task {
                        if target == .harmonyOS { await center.connectHarmonyWireless(address: value) }
                        else { await center.connectAndroidWireless(address: value) }
                    }
                } label: {
                    Text("连接").frame(width: 65)
                }
                .buttonStyle(MonitorButtonStyle(tint: accent)).disabled(value.isEmpty)
            }
        }
    }

    private var pairingForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            input("配对地址（IP:端口）", text: $pairAddress)
            HStack(spacing: 10) {
                input("6 位配对码", text: $pairCode)
                Button("配对并连接") {
                    showStatus = true
                    Task { await center.pairAndroidWireless(address: pairAddress, code: pairCode) }
                }
                .buttonStyle(MonitorButtonStyle(tint: accent))
                .disabled(pairAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pairCode.isEmpty)
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        let retry = platform == .android ? center.wirelessRetry : nil
        if platform == .harmonyOS && !center.hasHDC {
            hint(HDC.missingToolMessage, color: .orange)
        } else if (showStatus || retry != nil), center.wirelessPlatform == platform,
                  !center.wirelessMessage.isEmpty {
            HStack(spacing: 8) {
                if center.wirelessBusy { ProgressView().controlSize(.small) }
                let locked = retry != nil && center.monitoring.contains { $0.selectedPlatform == .android }
                let message = center.wirelessMessage + (locked ? "\n请先停止 Android 采集，再重启无线 ADB 服务。" : "")
                let color = center.wirelessBusy ? muted : center.wirelessSuccess ? accent : Color.orange
                ViewThatFits(in: .vertical) {
                    hint(message, color: color)
                    ScrollView { hint(message, color: color).padding(.trailing, 10) }
                        .frame(height: 34)
                }
                .textSelection(.enabled)
                .help(message)
                if let retry, !locked {
                    Button("重启并重连…") { restartConfirmation = retry }
                        .fixedSize()
                        .help("重启无线 ADB 服务并重连")
                        .disabled(busy)
                }
            }
        } else {
            hint(instructions)
        }
    }
}
