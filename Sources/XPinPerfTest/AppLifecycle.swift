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

    // SwiftUI may close the last window without routing through performClose.
    // Ask AppKit to use the same termination checks and cleanup as Command-Q.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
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
            showMessage("请先停止采集", "停止采集后再重启安装，未导出的记录会保存到本机。")
            return false
        }
        if center.running {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "停止采集并退出？"
            alert.informativeText = "将停止当前 \(center.monitoring.count) 个采集任务。采样和剪辑历史会保存在本机，下次可在「测试记录」中查看。"
            alert.addButton(withTitle: "停止采集并退出").keyEquivalent = "\r"
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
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
