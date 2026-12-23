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
        // AppKit may enter a nested modal run loop before a main-actor Task
        // can run, especially for a quit initiated from an update action.
        let cleanup = center.beginShutdown()
        Task.detached {
            await cleanup.value
            RunLoop.main.perform(inModes: [.modalPanel, .common, .default]) {
                MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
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
            showMessage("请先停止采集", "停止采集并导出需要保留的记录后，再重启安装。")
            return false
        }
        let records = center.unexported
        guard !records.isEmpty || center.running else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let action = updating ? "重启安装" : "退出"
        alert.messageText = records.isEmpty ? "采集仍在进行，要退出吗？" : "有 \(records.count) 份记录尚未导出"
        var lines = records.prefix(5).map { monitor in
            let count = monitor.history.isEmpty ? "已全部删除，可撤销" : "\(monitor.history.count) 条采样"
            return "\(center.displayLabel(for: monitor.device)) · \(monitor.recordedApp) · \(count)"
        }
        if records.count > 5 { lines.append("另有 \(records.count - 5) 份记录") }
        if center.running { lines.append("退出会停止 \(center.monitoring.count) 个采集任务。") }
        lines.append("\(action)后，未导出的数据和剪辑历史将丢失。已导出的文件会保留。")
        alert.informativeText = lines.joined(separator: "\n")
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        if !records.isEmpty { alert.addButton(withTitle: "返回查看记录") }
        let discard = alert.addButton(withTitle: records.isEmpty ? "停止采集并退出" : "不导出并\(action)")
        discard.hasDestructiveAction = true
        let response = alert.runModal()
        if !records.isEmpty, response == .alertSecondButtonReturn, let first = records.first {
            center.select(first)
        }
        return response == (records.isEmpty ? .alertSecondButtonReturn : .alertThirdButtonReturn)
    }
}

/// Keep the window alive when closing is cancelled. SwiftUI's onDisappear
/// runs too late to veto a red-button or Command-W close.
struct DashboardCloseHandler: NSViewRepresentable {
    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) {}

    final class Host: NSView {
        private let closeDelegate = CloseDelegate()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== closeDelegate else { return }
            closeDelegate.original = window.delegate
            window.delegate = closeDelegate
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window.delegate === closeDelegate { window.delegate = closeDelegate.original }
            super.viewWillMove(toWindow: newWindow)
        }
    }

    final class CloseDelegate: NSObject {
        weak var original: NSWindowDelegate?

        // Preserve SwiftUI's sizing, fullscreen and window restoration hooks.
        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original
        }
    }
}

extension DashboardCloseHandler.CloseDelegate: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }
}
