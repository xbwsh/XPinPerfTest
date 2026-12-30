import SwiftUI
import XPinCore

/// Observe camera frames here, independently of the performance charts.
struct DeviceThermalButtons: View {
    @ObservedObject var session: ThermalSession
    let running: Bool
    let configurable: Bool
    let compact: Bool
    let open: (ThermalRecord?) -> Void

    private var title: String {
        if running && session.issue != nil { return "温枪异常" }
        if running && session.recording { return "温枪采集中" }
        if session.enabled { return compact ? "温枪 · \(session.regionCount) 框" : "温枪已绑定 · \(session.regionCount) 框" }
        return "温枪采集"
    }

    var body: some View {
        if compact {
            buttons.font(.callout).controlSize(.small).xpinToolButton()
        } else {
            buttons.buttonStyle(MonitorButtonStyle())
        }
    }

    private var buttons: some View {
        HStack(spacing: compact ? 5 : 8) {
            if !running, let file = session.record {
                let replay = Button { open(file) } label: {
                    Label("温枪回放", systemImage: "play.rectangle")
                }.help("温枪回放、重新测温或导出 MP4 和温度表")
                if compact && configurable { replay.labelStyle(.iconOnly) }
                else { replay }
            }
            if configurable {
                Button { open(nil) } label: {
                    Label(title, systemImage: session.issue == nil ? "viewfinder" : "exclamationmark.triangle")
                        .foregroundStyle(session.issue != nil ? warningColor : session.enabled ? accent : .primary)
                }
                .help(session.issue ?? (session.enabled ? "已绑定「\(session.regionNames.joined(separator: "、"))」，随性能采集启停。每个框的每秒最高温会写入 Excel 末列。" :
                    running ? "本次未绑定温枪，请在下次测试前设置" : "预览热像并绑定这台设备的测温框"))
            }
        }.fixedSize()
    }
}

struct DeviceThermalPage: View {
    @ObservedObject var center: DeviceCenter
    @ObservedObject var monitor: Monitor
    let back: () -> Void

    var body: some View {
        let phone = center.displayName(for: monitor.device)
        let app = monitor.running ? monitor.recordedApp : monitor.activeApp?.name ?? monitor.targetPackage
        ThermalCapturePage(monitor.thermal, testing: monitor.running,
                           target: phone + "  ·  " + (app.isEmpty ? "未选择应用" : app),
                           deviceName: phone, otherDevices: center.otherThermalDevices(for: monitor),
                           canRecord: monitor.store != nil, back: back)
        .onChange(of: monitor.running) { if !$0 { back() } }
        .onChange(of: monitor.connection) { if $0 == .offline { back() } }
    }
}
