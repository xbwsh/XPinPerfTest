import Foundation
import Darwin

/// Shared by the application and its small detached installer.
enum UpdateTransaction {
    // Installed versions check this before upgrading.
    static let identifier = "local.xpinperftest.monitor"
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/XPinPerfTest/Updates", isDirectory: true)
    static let failureLog = root.appendingPathComponent("last-update-error.txt")

    #if arch(arm64)
    static let architecture = "arm64"
    private static let cpu = Int(CPU_TYPE_ARM64)
    #else
    static let architecture = "x86_64"
    private static let cpu = Int(CPU_TYPE_X86_64)
    #endif

    enum Failure: LocalizedError {
        case incompatible, invalidBundle, startup, restore(URL), timeout

        var errorDescription: String? {
            switch self {
            case .incompatible: "更新包与本机架构或 macOS 版本不兼容。"
            case .invalidBundle: "更新包的应用标识、版本或签名不正确。"
            case .startup: "新版启动失败，已恢复旧版本。"
            case .restore(let url): "未能自动恢复，请保留并手动恢复旧版：\(url.path)"
            case .timeout: "等待应用退出超时，未执行替换。"
            }
        }
    }

    static func validate(_ app: URL, version: String? = nil) throws -> String {
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == identifier,
              let actual = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !actual.isEmpty, version == nil || actual == version,
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path)
        else { throw Failure.invalidBundle }
        guard bundle.executableArchitectures?.contains(where: { $0.intValue == cpu }) == true else {
            throw Failure.incompatible
        }
        if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String {
            let parts = minimum.split(separator: ".").compactMap { Int($0) }
            guard let major = parts.first, ProcessInfo.processInfo.isOperatingSystemAtLeast(
                OperatingSystemVersion(majorVersion: major, minorVersion: parts.dropFirst().first ?? 0,
                                       patchVersion: parts.dropFirst(2).first ?? 0)
            ) else { throw Failure.incompatible }
        }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        check.arguments = ["--verify", "--strict", app.path]
        try check.run()
        check.waitUntilExit()
        guard check.terminationStatus == 0 else { throw Failure.invalidBundle }
        return actual
    }

    /// The two paths always reside on the same volume. A failed exchange
    /// leaves both bundles untouched, including when rollback itself fails.
    static func exchange(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    @MainActor
    static func replace(target: URL, staged: URL, launch: (URL) async throws -> Void) async throws {
        try exchange(target, staged)
        do {
            try await launch(target)
        } catch {
            do { try exchange(target, staged) }
            catch { throw Failure.restore(staged) }
            throw Failure.startup
        }
        // Only the verified launch path may discard the previous installation.
        try? FileManager.default.removeItem(at: staged)
    }
}
