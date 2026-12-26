import XPinCore
import Foundation

/// HarmonyOS uses HDC connect keys, independent of the Android ADB server.
/// Keep one client per dashboard so that only links opened here are released.
actor HDC {
    nonisolated let executable: URL
    private var owned: [String: String] = [:] // TCP connect key -> device identity
    private var pending: Task<String, Error>?
    private var closed = false

    // Only the bundled build is known to support the unpublished -p switch.
    nonisolated private let bundled: Bool
    nonisolated private let managed: Bool

    init(executable: URL, managed: Bool = false, bundled: Bool = false) {
        self.managed = managed
        self.bundled = bundled
        self.executable = executable
    }

    static let missingToolMessage = "未找到可用的 HDC。请重新安装完整的 XPinPerfTest，或用 XPIN_HDC 指定本机工具。"

    static func locate(resources: URL? = Bundle.main.resourceURL,
                       environment env: [String: String] = ProcessInfo.processInfo.environment) -> HDC? {
        let fm = FileManager.default
        func tool(at path: String?, bundled: Bool = false) -> HDC? {
            var directory: ObjCBool = false
            guard let path, path.hasPrefix("/"), fm.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue, fm.isExecutableFile(atPath: path) else { return nil }
            return HDC(executable: URL(fileURLWithPath: path), managed: true, bundled: bundled)
        }
        // The shipped host loads libusb relative to its own executable. An
        // explicit override wins, just like XPIN_ADB. Avoid probing external
        // SDK directories at startup when the bundled tool is available.
        if let override = tool(at: AppSettings(environment: env)["HDC"]) { return override }
        if let resources, fm.isReadableFile(atPath: resources.appendingPathComponent("libusb-1.0.0.dylib").path),
           let bundled = tool(at: resources.appendingPathComponent("hdc").path, bundled: true) {
            return bundled
        }
        let home = fm.homeDirectoryForCurrentUser.path
        var paths: [String] = []
        for base in [env["HDC_SDK_PATH"], env["DEVECO_SDK_HOME"], env["OHOS_SDK_HOME"]].compactMap({ $0 }) {
            paths += [base, "\(base)/hdc", "\(base)/toolchains/hdc", "\(base)/openharmony/toolchains/hdc",
                      "\(base)/default/openharmony/toolchains/hdc"]
        }
        for root in ["/Applications", "\(home)/Applications"] {
            paths.append("\(root)/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc")
        }
        for root in ["\(home)/Library/OpenHarmony/Sdk", "\(home)/Library/Huawei/Sdk"] {
            let versions = (try? fm.contentsOfDirectory(atPath: root)) ?? []
            for version in versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                paths += ["\(root)/\(version)/toolchains/hdc", "\(root)/\(version)/openharmony/toolchains/hdc"]
            }
        }
        paths += ["/opt/homebrew/bin/hdc", "/usr/local/bin/hdc"]
        paths += (env["PATH"] ?? "").split(separator: ":").map { "\($0)/hdc" }
        for path in paths {
            if let hdc = tool(at: path) { return hdc }
        }
        return nil
    }

    nonisolated private func run(_ args: [String], timeout: Double = 5) async throws -> String {
        let command = bundled && args.first != "-p" ? ["-p"] + args : args
        let output = try await Subprocess.run(executable, command, timeout: timeout)
            .replacingOccurrences(of: "\r", with: "")
        let first = output.prefix(100).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if first.hasPrefix("[fail]") || first.hasPrefix("[error]") || first.hasPrefix("connect failed") ||
            first.hasPrefix("no target") || first.hasPrefix("target not found") {
            throw CommandError.failed("HDC 无法访问设备，请检查调试授权和连接状态。")
        }
        return output
    }

    nonisolated func shell(_ key: String, _ command: String, timeout: Double = 5) async throws -> String {
        guard !key.isEmpty, !key.hasPrefix("-") else { throw CommandError.failed("无效的 HDC 设备标识。") }
        return try await run(["-t", key, "shell", command], timeout: timeout)
    }

    static func targets(_ output: String) throws -> [TestDevice] {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // With -v the 3.2.0f client also appends a tab and the backend name
        // on its own line for an empty list, including after the last removal.
        let fields = text.split(whereSeparator: \.isWhitespace)
        if fields.first?.lowercased() == "[empty]",
           fields.count == 1 || (fields.count == 2 && fields[1].lowercased() == "hdc") { return [] }
        var found: [TestDevice] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, !parts[0].hasPrefix("-") else { continue }
            let kind = parts[1].uppercased()
            let wifi = ["TCP", "TCP/IP", "WIFI", "WI-FI"].contains(kind)
            guard wifi || kind == "USB" else { continue }
            let state: String
            switch parts[2].lowercased() {
            case "connected": state = "device"
            case "unauthorized", "unauthorised": state = "unauthorized"
            case "offline": state = "offline"
            default: state = "unavailable"
            }
            let device = TestDevice(id: String(parts[0]), state: state, model: nil,
                                    transport: wifi ? "Wi-Fi" : "USB", platform: .harmonyOS)
            if !found.contains(where: { $0.id == device.id }) { found.append(device) }
        }
        // An HDC diagnostic can arrive on stdout with exit status 0.
        guard !found.isEmpty else { throw CommandError.failed("无法读取 HDC 设备列表，请检查调试连接后重新查找。") }
        return found
    }

    func targets(discovery: DebugDiscovery = .explicit) async throws -> [TestDevice] {
        var args = ["list", "targets", "-v"]
        if managed {
            guard let command = try await discovery.hdcListArguments(executable: executable, bundled: bundled) else { return [] }
            args = command
        }
        guard !closed || discovery == .existingOnly else { throw CancellationError() }
        return try Self.targets(await run(args))
    }

    nonisolated private func describe(_ target: TestDevice, nameOnly: Bool = false) async throws -> TestDevice {
        // Explicit discovery reads the label and identity on an already
        // authorized transport. Manual connection verifies identity again.
        let labels = "const.product.name const.product.model"
        let keys = nameOnly ? labels : "const.product.name const.product.model const.product.os.dist.name const.product.os.dist.version const.product.software.version const.ohos.fullname"
        let command = """
            for k in \(keys); do
                echo "$k=$(param get $k)"
            done
            \(nameOnly ? "" : "bm get -u")
            """
        let output = try await shell(target.id, command, timeout: nameOnly ? 2 : 5)
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty && !value.hasPrefix("Get parameter") && value.lowercased() != "unknown" {
                fields[String(pair[0])] = value
            }
        }
        var device = target
        if !nameOnly { device.hardwareSerial = Self.identity(from: output) }
        device.modelCode = fields["const.product.model"]
        device.model = fields["const.product.name"] ?? device.modelCode
        if nameOnly { return device }
        let system = fields["const.product.os.dist.name"] ?? DevicePlatform.harmonyOS.rawValue
        if let version = fields["const.product.os.dist.version"] {
            device.osVersion = "\(system) \(version)"
        } else {
            device.osVersion = fields["const.ohos.fullname"] ?? system
        }
        if let build = fields["const.product.software.version"], build != device.osVersion {
            device.osVersion = "\(device.osVersion ?? system) (\(build))"
        }
        return device
    }

    func devices(excluding skipped: Set<String> = [], only scope: String? = nil, discovery: DebugDiscovery = .explicit,
                 inspect: Set<String>? = nil, includeNames: Bool = false) async throws -> [TestDevice] {
        let list = try await targets(discovery: discovery).filter { !skipped.contains($0.id) && (scope == nil || $0.id == scope) }
        var result = list
        let indices = list.indices.filter { list[$0].state == "device" && (includeNames || (inspect?.contains(list[$0].id) ?? true)) }
        for start in stride(from: 0, to: indices.count, by: 4) {
            try Task.checkCancellation()
            await withTaskGroup(of: (Int, TestDevice).self) { group in
                for index in indices[start...].prefix(4) {
                    let device = list[index]
                    let nameOnly = inspect?.contains(device.id) == false
                    group.addTask { (index, (try? await self.describe(device, nameOnly: nameOnly)) ?? device) }
                }
                for await (index, device) in group { result[index] = device }
            }
        }
        try Task.checkCancellation()
        owned = owned.filter { key, identity in
            if let scope, scope != key { return true }
            return result.contains { $0.isWireless && $0.id == key && $0.state == "device" &&
                ($0.hardwareSerial == nil || $0.hardwareSerial == identity) }
        }
        for index in result.indices {
            result[index].hdcOwned = owned[result[index].id] != nil
        }
        return result
    }

    static func validBundle(_ bundle: String) -> Bool {
        bundle.utf8.count <= 255 &&
            bundle.range(of: #"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)*\z"#, options: .regularExpression) != nil
    }

    static func apps(from output: String) -> [InstalledApp] {
        var names: [String: String] = [:]
        if let list = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] {
            for item in list {
                guard let id = item["bundleName"] as? String, validBundle(id) else { continue }
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                names[id] = label.isEmpty || label.hasPrefix("$") ? id : label
            }
        } else {
            for line in output.split(whereSeparator: \.isNewline) {
                let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if id.contains("."), validBundle(id) { names[id] = id }
            }
        }
        return names.map { InstalledApp(id: $0.key, name: $0.value) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    nonisolated func apps(device: String) async throws -> [InstalledApp] {
        if let raw = try? await shell(device, "bm dump -a -l", timeout: 10) {
            let list = Self.apps(from: raw)
            if !list.isEmpty { return list }
        }
        let list = try Self.apps(from: await shell(device, "bm dump -a", timeout: 10))
        guard !list.isEmpty else { throw CommandError.failed("Harmony 设备未返回应用列表，请确认调试授权。") }
        return list
    }

    // bm dump -a -l supplies labels only. Look up details once for the
    // chosen app, instead of running a full dump for every installed bundle.
    nonisolated func version(device: String, package: String) async -> String? {
        guard Self.validBundle(package),
              let output = try? await shell(device, "bm dump -n \(package)", timeout: 3),
              let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let root = try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) as? [String: Any],
              let app = root["applicationInfo"] as? [String: Any],
              app["bundleName"] as? String == package else { return nil }
        return app["versionName"] as? String
    }

    static func foregroundPackage(from output: String) -> String? {
        var bundle: String?
        var page = false
        for row in output.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("AbilityRecord ") || line.hasPrefix("Mission ID ") {
                bundle = nil
                page = false
            } else if line.hasPrefix("bundle name ["), let end = line.firstIndex(of: "]") {
                let id = String(line[..<end].dropFirst("bundle name [".count))
                bundle = validBundle(id) ? id : nil
            } else if line.hasPrefix("ability type ") {
                page = line.contains("[PAGE]")
            } else if line.hasPrefix("state #FOREGROUND"), page, let bundle {
                return bundle
            }
        }
        return nil
    }

    nonisolated func foregroundPackage(device: String) async -> String? {
        for cmd in ["aa dump -a", "hidumper -s AbilityManagerService -a \"-a\""] {
            if let output = try? await shell(device, cmd), let package = Self.foregroundPackage(from: output) {
                return package
            }
        }
        return nil
    }


    private func usbAddress(_ source: TestDevice) async throws -> String {
        let output = try await shell(source.id, """
            bm get -u
            ifconfig wlan0 2>/dev/null || ip -4 addr show dev wlan0 2>/dev/null
            """)
        guard let id = Self.identity(from: output), id == source.hardwareSerial else {
            throw CommandError.failed("无法核实这台 Harmony 手机的身份，请重新查找并授权 USB 调试。")
        }
        guard let host = Self.wifiIPv4(output) else {
            throw CommandError.failed("未读到手机的 Wi-Fi 地址，请与 Mac 连接同一 Wi-Fi，或改用「输入地址」。")
        }
        return "\(host):5555"
    }

    private struct Unreachable: LocalizedError {
        var errorDescription: String? { "HDC 连接失败，请检查无线调试开关、IP 地址和端口。" }
    }

    func enableWireless(from source: TestDevice, existing: TestDevice? = nil, allowPortRestart: Bool = false) async throws -> String {
        guard source.platform == .harmonyOS, source.transport == "USB", source.state == "device",
              let identity = source.hardwareSerial else {
            throw CommandError.failed("请先连接 Harmony 手机并授权 USB 调试，再重新查找设备。")
        }
        return try await perform {
            if let existing, existing.isWireless, existing.samePhone(as: source) {
                let key = try Self.address(existing.id)
                if try await self.targets().contains(where: { $0.id == key && $0.state == "device" }) {
                    try await self.checkIdentity(key, expected: identity)
                    return key
                }
            }
            let key = try await self.usbAddress(source)
            do {
                return try await self.open(key, expected: identity)
            } catch is Unreachable {
                guard allowPortRestart else { throw WirelessPortClosed() }
                return try await self.enablePortAndConnect(source, key: key, identity: identity)
            }
        }
    }

    private func enablePortAndConnect(_ source: TestDevice, key: String, identity: String) async throws -> String {
        // tmode restarts the phone's debug service. Never send it for auth
        // failures, an occupied address, a changed USB phone, or on exit.
        let list = try await targets()
        if list.contains(where: { $0.id == key && $0.state != "offline" }) {
            return try await open(key, expected: identity)
        }
        guard list.contains(where: { $0.id == source.id && !$0.isWireless && $0.state == "device" }),
              !list.contains(where: { $0.isWireless && $0.state != "offline" && ADB.hostPart($0.id) == ADB.hostPart(key) }),
              try await usbAddress(source) == key else {
            throw CommandError.failed("设备连接或 Wi-Fi 地址已变化，请重新查找，或改用「输入地址」。")
        }
        guard !closed else { throw CancellationError() }
        let reply: String?
        do {
            let lease = try DeviceLease("hdc:" + identity, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            reply = try? await run(["-t", source.id, "tmode", "port", "5555"])
        }
        guard reply?.localizedCaseInsensitiveContains("set device run mode successful") == true else {
            throw CommandError.failed("无法自动开启无线调试，请在手机「开发者选项」中开启后重试，或改用「输入地址」。")
        }
        for attempt in 1...3 {
            try await Task.sleep(for: .milliseconds(800))
            guard !closed else { throw CancellationError() }
            do {
                return try await open(key, expected: identity)
            } catch is Unreachable where attempt < 3 { continue }
        }
        throw Unreachable()
    }

    // History retries may read existing transports but must never switch debug modes.
    func reconnect(_ peer: WirelessPeer, known: [TestDevice]) async throws -> String {
        return try await perform {
            let key = try await peer.harmonyEndpoint(live: self.targets(), known: known,
                identity: { try await self.shell($0, "bm get -u", timeout: 3) },
                currentAddress: { target in
                    var usb = target
                    usb.hardwareSerial = peer.serial
                    return try await self.usbAddress(usb)
                })
            try Task.checkCancellation()
            do {
                return try await self.open(key, expected: peer.serial, history: true)
            } catch CommandError.timeout {
                throw CommandError.failed("连接 \(key) 超时。请检查同一 Wi-Fi 和手机无线调试端口，或接 USB 授权后重试。")
            } catch is Unreachable {
                throw CommandError.failed("无法连接 \(key)。请确认手机和 Mac 在同一 Wi-Fi，并在「开发者选项 → 无线调试」检查开关与端口。地址变化时可接 USB 授权后重连，或在「手动连接 → Harmony」输入新地址。")
            }
        }
    }

    func connect(_ input: String, expected: String? = nil) async throws {
        let key = try Self.address(input)
        _ = try await perform { try await self.open(key, expected: expected) }
    }

    private func perform(_ operation: @escaping @Sendable () async throws -> String) async throws -> String {
        guard !closed, pending == nil else { throw CancellationError() }
        let task = Task { try await operation() }
        pending = task
        defer { pending = nil }
        return try await task.value
    }

    private func checkIdentity(_ key: String, expected: String) async throws {
        let output = try await shell(key, "bm get -u", timeout: 3)
        guard Self.identity(from: output) == expected else {
            throw CommandError.failed("无法核实目标设备身份，已保留现有连接。请核对无线调试地址或通过 USB 确认原设备。")
        }
    }

    private func open(_ key: String, expected: String? = nil, history: Bool = false) async throws -> String {
        // HDC can retain an Offline row long after -remove has succeeded.
        if let previous = try await targets().first(where: { $0.id == key && $0.state != "offline" }) {
            guard previous.isWireless, previous.state == "device" else {
                throw CommandError.failed("请在 Harmony 手机上确认无线调试授权后重试。")
            }
            if let expected { try await checkIdentity(key, expected: expected) }
            return key // A connection made by another client stays with that client.
        }
        guard !closed else { throw CancellationError() }
        owned.removeValue(forKey: key)
        let reply = try await Subprocess.run(executable, (bundled ? ["-p"] : []) + ["tconn", key], timeout: 8)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard reply.hasPrefix("connect ok") else {
            if reply.contains("auth") || reply.contains("permission") || reply.contains("授权") {
                throw CommandError.failed("请解锁 Harmony 手机并确认无线调试授权后重试。")
            }
            if reply.contains("connect failed") || reply.contains("connection refused") { throw Unreachable() }
            throw CommandError.failed("HDC 未确认连接，请检查手机的无线调试设置后重试。")
        }
        // A successful tconn alone cannot protect against address reuse.
        // Do not claim a connection if the target cannot be identified.
        let output = try? await shell(key, "bm get -u", timeout: 3)
        if let identity = output.flatMap(Self.identity) {
            if let expected, expected != identity {
                if !history { _ = try? await remove(key, identity: identity) }
                throw CommandError.failed("地址对应的是另一台手机，已取消连接。请核对无线调试地址或接入原手机的 USB 后重试。")
            }
            owned[key] = identity
        } else if expected != nil {
            throw CommandError.failed("尚未核实 Wi-Fi 设备身份，请确认手机上的调试授权后再试。")
        }
        return key
    }

    func disconnect(_ device: TestDevice) async throws {
        guard device.platform == .harmonyOS, device.isWireless, device.hdcOwned == true,
              let identity = device.hardwareSerial, owned[device.id] == identity else {
            throw CommandError.failed("这条连接由共享 HDC 管理，已保留。")
        }
        _ = try await perform {
            guard try await self.remove(device.id, identity: identity) else { return device.id }
            if try await self.targets().contains(where: { $0.id == device.id && $0.state == "device" }) {
                throw CommandError.failed("HDC 尚未断开此设备，请重试。")
            }
            return device.id
        }
        owned.removeValue(forKey: device.id)
    }

    // A peer using this transport keeps it alive. Only detach locally in that case.
    @discardableResult
    nonisolated private func remove(_ key: String, identity: String) async throws -> Bool {
        guard let lease = try? DeviceLease("hdc:" + identity, exclusive: true),
              let endpoint = try? DeviceLease("wifi:" + ADB.hostPart(key), exclusive: true) else { return false }
        defer { withExtendedLifetime(endpoint) {} }
        defer { withExtendedLifetime(lease) {} }
        let output = try await shell(key, "bm get -u", timeout: 2)
        guard Self.identity(from: output) == identity else {
            throw CommandError.failed("Harmony 设备身份已变更，已保留当前连接。")
        }
        // Only detach locally if another XPin app is recording or discovery failed.
        guard (try? CapturePresence.requireIdle("hdc:" + identity)) != nil else { return false }
        _ = try await run(["tconn", key, "-remove"], timeout: 3)
        return true
    }

    func closeWirelessSession() async {
        closed = true
        // A tconn in progress may publish a new transport after exit starts.
        // Let it finish identifying the target before taking our snapshot.
        _ = await pending?.result
        let links = owned
        owned.removeAll()
        guard !links.isEmpty, !managed || bundled,
              let current = try? await targets(discovery: .existingOnly) else { return }
        await withTaskGroup(of: Void.self) { group in
            for target in current where target.isWireless && target.state == "device" {
                guard let identity = links[target.id] else { continue }
                group.addTask { _ = try? await self.remove(target.id, identity: identity) }
            }
        }
    }
}

extension HDC: HDCParsing {}
