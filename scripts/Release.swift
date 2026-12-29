import CryptoKit
import Foundation

struct ReleaseError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

struct Release {
    let version: String
    let arch: String
    let notes: String
    let attach: Bool
    let check: Bool
    var tag: String { "v" + version }

    init(_ arguments: [String]) throws {
        var args = arguments.makeIterator()
        var positional = [String]()
        var upload = false
        var validate = false
        #if arch(arm64)
            var machine = "arm64"
        #else
            var machine = "x86_64"
        #endif
        while let arg = args.next() {
            switch arg {
            case "--arch": machine = args.next() ?? ""
            case "--attach": upload = true
            case "--check": validate = true
            default:
                guard !arg.hasPrefix("-") else { throw ReleaseError("参数有误") }
                positional.append(arg)
            }
        }
        guard let first = positional.first, positional.count <= 2,
            first.wholeMatch(of: /v?[0-9]+(?:\.[0-9]+){1,3}/) != nil,
            ["arm64", "x86_64"].contains(machine)
        else {
            throw ReleaseError("用法  publish-gitee.sh <版本> [更新说明] [--arch arm64|x86_64] [--attach|--check]")
        }
        version = first.hasPrefix("v") ? String(first.dropFirst()) : first
        arch = machine
        notes = positional.count == 2 && !positional[1].isEmpty ? positional[1] : "XPin PerfTest \(version)"
        attach = upload
        check = validate
    }

    func files(in dist: URL) throws -> [URL] {
        let base = "XPinPerfTest-\(version)-\(arch)"
        let files = [".dmg", ".zip.sha256", ".zip.sig", ".zip"].map { dist.appendingPathComponent(base + $0) }
        for file in files {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) > 0 else {
                throw ReleaseError("缺少发布文件或文件为空 \(file.lastPathComponent)")
            }
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/XPinPerfTest/Updater.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        guard let key = text.firstMatch(of: /updatePublicKeyBase64 = "([^"]+)"/),
            let bytes = Data(base64Encoded: String(key.1))
        else { throw ReleaseError("找不到内置更新公钥") }
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
        let archive = try Data(contentsOf: files[3], options: .mappedIfSafe)
        let checksum = try String(contentsOf: files[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined() == checksum.lowercased(),
            try verifier.isValidSignature(Data(contentsOf: files[2]), for: archive)
        else {
            throw ReleaseError("更新包摘要或签名不匹配")
        }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        func run(_ command: String, _ args: [String]) throws {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: command)
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { throw ReleaseError("本地校验失败 \(command)") }
        }
        try run("/usr/bin/ditto", ["-x", "-k", files[3].path, temp.path])
        let app = temp.appendingPathComponent("XPinPerfTest.app")
        let plist = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
            info["CFBundleShortVersionString"] as? String == version,
            info["XPinBuildChannel"] as? String == "release",
            info["CFBundleIdentifier"] as? String == "local.xpinperftest.monitor",
            let appName = info["CFBundleName"] as? String,
            ["XPin PerfTest", "XPinPerfTest"].contains(appName),
            info["CFBundleDisplayName"] as? String == appName,
            info["CFBundleExecutable"] as? String == "XPinPerfTest"
        else {
            throw ReleaseError("更新包内的应用渠道、版本、名称或标识不符")
        }
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path])
        for path in [
            "MacOS/XPinPerfTest", "Helpers/XPinPerfTestUpdate", "Helpers/XPinPerfTestIOS",
            "Resources/adb", "Resources/hdc", "Resources/libusb-1.0.0.dylib"
        ] {
            try run("/usr/bin/lipo", [app.appendingPathComponent("Contents/" + path).path, "-verify_arch", arch])
        }
        try run("/usr/bin/hdiutil", ["verify", files[0].path])
        // Keep the mount outside the recursively cleaned extraction folder.
        let mount = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        defer { _ = rmdir(mount.path) }
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                                     "-mountpoint", mount.path, files[0].path])
        do {
            let imageApp = mount.appendingPathComponent("\(appName).app")
            try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", imageApp.path])
            try run("/usr/bin/diff", ["-qr", app.path, imageApp.path])
        } catch {
            try run("/usr/bin/hdiutil", ["detach", mount.path])
            throw ReleaseError("DMG 内的应用校验失败或与 ZIP 不一致")
        }
        let shortcut = mount.appendingPathComponent("Applications")
        let destination = try? fm.destinationOfSymbolicLink(atPath: shortcut.path)
        try run("/usr/bin/hdiutil", ["detach", mount.path])
        guard destination == "/Applications" else {
            throw ReleaseError("DMG 缺少 Applications 快捷方式或目标路径错误")
        }
        return files
    }

    // Validate all local artifacts before consulting a token or making a request.
    func execute(dist: URL, remote: () throws -> ReleaseRemote) async throws {
        let local = attach || check ? try files(in: dist) : []
        if check {
            print("本地发布文件校验通过")
            return
        }
        try await publish(local, to: remote())
    }

    static func releaseID(_ json: Any) -> Int? {
        guard let object = json as? [String: Any], let id = object["id"] as? NSNumber,
            CFGetTypeID(id) != CFBooleanGetTypeID(), let number = id as? Int, number > 0
        else { return nil }
        return number
    }

    func publish(_ local: [URL], to remote: ReleaseRemote) async throws {
        let (status, existing) = try await remote.lookup(tag)
        let id: Int
        if status == 200, let number = Self.releaseID(existing) {
            id = number
        } else if status == 404 || (status == 200 && existing is NSNull) {
            id = try await remote.create(self)
        } else {
            throw ReleaseError("查询 Release 失败 (HTTP \(status))，已停止发布")
        }
        guard !local.isEmpty else { return }
        let old = try await remote.attachments(id)
        for file in local {
            guard let item = old[file.lastPathComponent] else { continue }
            guard let url = item, url.scheme == "https", url.host != nil,
                try await remote.download(url) == Data(contentsOf: file)
            else {
                throw ReleaseError("无法核实同名附件或内容有变化，请使用新版本 \(file.lastPathComponent)")
            }
        }
        for file in local where old[file.lastPathComponent] == nil {
            try await remote.upload(file, to: id)
        }
        let final = try await remote.attachments(id)
        guard local.allSatisfy({ final.keys.contains($0.lastPathComponent) }) else {
            throw ReleaseError("线上附件尚未齐全，请检查后重试")
        }
    }
}

protocol ReleaseRemote {
    func lookup(_ tag: String) async throws -> (Int, Any)
    func create(_ release: Release) async throws -> Int
    func attachments(_ id: Int) async throws -> [String: URL?]
    func download(_ url: URL) async throws -> Data
    func upload(_ file: URL, to id: Int) async throws
}
