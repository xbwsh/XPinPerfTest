import XPinCore
import AppKit
import SwiftUI

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    let center = DeviceCenter()
    private var requestedUpdate: PreparedUpdate?
    private var deciding = false

    func requestInstall(_ prepared: PreparedUpdate) {
        guard !deciding else { return }
        requestedUpdate = prepared
        NSApp.terminate(nil)
        requestedUpdate = nil
    }

    override init() {
        super.init()
        let background = CaptureBackground.shared
        background.menu { [center] in PerformanceMenu(center: center) }
        center.onMonitoringChange = { [weak center] in
            guard let center else { return }
            let finishedHidden = background.hidden && !center.running && !center.shuttingDown
            background.update(center.running ? .running : .idle)
            if finishedHidden && center.notice == nil {
                center.notice = .init(title: "后台采集已结束", message: center.canKeepRecords()
                    ? "可在「记录」中查看已保存的采样。" : "部分记录还未保存，请检查并导出重要数据。")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        CaptureBackground.shared.phase == .idle
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        !CaptureBackground.shared.reopen()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !deciding else { return .terminateCancel }
        deciding = true
        let update = requestedUpdate
        requestedUpdate = nil
        guard confirmExit(updating: update != nil) else {
            deciding = false
            return .terminateCancel
        }

        // Never launch a helper while the user can still cancel. The helper
        // waits for our PID to exit, including the wireless cleanup below.
        if let update {
            do { try UpdateInstaller.install(update) }
            catch {
                showMessage("无法安装更新", error.localizedDescription)
                deciding = false
                return .terminateCancel
            }
        }
        return CaptureBackground.shared.terminate { center.beginShutdown() }
    }

    private func showMessage(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func confirmExit(updating: Bool) -> Bool {
        if center.writingRecords {
            showMessage("正在处理记录", "请等待导出或选区重算完成后再试。")
            return false
        }
        if updating && center.running {
            showMessage("请先停止采集", "停止采集后再重启安装，未导出的记录会保存到本机。")
            return false
        }
        if center.running {
            guard CaptureBackground.shared.confirmQuit(
                title: "停止采集并退出？",
                message: "将停止当前 \(center.monitoring.count) 个采集任务。采样和剪辑历史会保存在本机，下次可在「记录」中查看。",
                action: "停止采集并退出"
            ) else { return false }
        }

        // Check the final committed state, including any samples received during confirmation.
        guard center.canKeepRecords() else {
            showMessage(updating ? "无法保存，已取消更新" : "无法保存，已取消退出",
                        "部分测试记录尚未完整写入本机。请检查磁盘空间和目录权限，并先导出重要数据。")
            return false
        }
        return true
    }
}

private struct PerformanceMenu: View {
    @ObservedObject var center: DeviceCenter
    var body: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(center.monitoring) { monitor in
                        PerformanceRow(monitor: monitor)
                    }
                }
            }.frame(height: CGFloat(min(5, center.monitoring.count)) * 60)
            if center.monitoring.count > 1 {
                Button("停止全部采集", action: center.stopAll)
            }
        }
    }
}

private struct PerformanceRow: View {
    @ObservedObject var monitor: Monitor
    var body: some View {
        let fps = monitor.currentFPS?.value.map { String(format: "%.1f", $0) } ?? "—"
        let watts = monitor.metricIndex.displayedPower?.value.map { String(format: "%.2f", $0) } ?? "—"
        CaptureMenuRow(monitor.device.name,
                       detail: "\(fps) fps · \(watts) W · \(elapsedTimeText(monitor.recordingDuration))",
                       stop: monitor.stop)
    }
}
