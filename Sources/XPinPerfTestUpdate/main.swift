import AppKit
import Darwin

@main
struct XPinPerfTestUpdate {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 5, let pid = Int32(args[1]), pid > 1 else { return }
        let target = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL
        let work = URL(fileURLWithPath: args[3], isDirectory: true).standardizedFileURL
        let version = args[4]
        let root = UpdateTransaction.root.standardizedFileURL
        guard work.deletingLastPathComponent().path == root.path,
              target.pathExtension == "app", Bundle(url: target)?.bundleIdentifier == UpdateTransaction.identifier,
              Bundle.main.executableURL?.resolvingSymlinksInPath().path ==
                target.appendingPathComponent("Contents/Helpers/XPinPerfTestUpdate").resolvingSymlinksInPath().path
        else { return }
        let manager = FileManager.default
        var temporary: URL?
        var preserveBackup = false
        defer {
            if let temporary, !preserveBackup { try? manager.removeItem(at: temporary) }
        }
        do {
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            while kill(pid, 0) == 0 {
                if ProcessInfo.processInfo.systemUptime > deadline { throw UpdateTransaction.Failure.timeout }
                try await Task.sleep(for: .milliseconds(200))
            }
            let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                         appropriateFor: target, create: true)
            temporary = folder
            let staged = folder.appendingPathComponent("XPinPerfTest.app", isDirectory: true)
            try manager.copyItem(at: work.appendingPathComponent("staging/XPinPerfTest.app"), to: staged)
            _ = try UpdateTransaction.validate(staged, version: version)
            try await UpdateTransaction.replace(target: target, staged: staged) { url in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                for _ in 0..<100 {
                    if app.isTerminated { throw UpdateTransaction.Failure.startup }
                    if app.isFinishedLaunching {
                        try await Task.sleep(for: .seconds(2))
                        if !app.isTerminated { return }
                        throw UpdateTransaction.Failure.startup
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
                app.terminate()
                throw UpdateTransaction.Failure.startup
            }
            try? manager.removeItem(at: work)
        } catch {
            if case UpdateTransaction.Failure.restore = error { preserveBackup = true }
            try? error.localizedDescription.write(to: UpdateTransaction.failureLog, atomically: true, encoding: .utf8)
            if !preserveBackup, kill(pid, 0) != 0 {
                _ = try? await NSWorkspace.shared.openApplication(at: target, configuration: .init())
            }
        }
    }
}
