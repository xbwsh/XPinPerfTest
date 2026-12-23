import Foundation
import Darwin

struct TestDevice: Identifiable, Hashable, Decodable, Sendable {
    let id: String
    let state: String
    var model: String?
    var transport: String? = nil
    var platform: DevicePlatform = .android
    var hardwareSerial: String? = nil
    var modelCode: String? = nil
    var osVersion: String? = nil
    var transportID: Int? = nil
    // Transport IDs are only unique within a particular ADB server.
    var adbSessionID: UUID? = nil
    var hdcOwned: Bool? = nil

    var isWireless: Bool { transport == "Wi-Fi" }
    var disconnectsLocally: Bool {
        !isWireless || platform == .iPhone || (platform == .android && adbSessionID == nil) || (platform == .harmonyOS && hdcOwned != true)
    }

    var systemLabel: String {
        let system = osVersion ?? iOSVersion ?? platform.rawValue
        // Keep the vendor's original OS version for exported reports.
        if platform == .harmonyOS, system.hasPrefix("HarmonyOS") {
            return platform.rawValue + system.dropFirst("HarmonyOS".count)
        }
        return system
    }

    // A missing Wi-Fi serial cannot establish that two transports are different phones.
    // Use this conservative check for locks only, never to select a connection.
    func conflictsWithCapture(on other: TestDevice) -> Bool {
        if samePhone(as: other) { return true }
        guard platform == .android, other.platform == .android else { return false }
        return (isWireless && hardwareSerial == nil) || (other.isWireless && other.hardwareSerial == nil)
    }

    func samePhone(as other: TestDevice) -> Bool {
        physicalID == other.physicalID || sameAndroidWirelessDevice(as: other)
    }

    func sameAndroidWirelessDevice(as other: TestDevice) -> Bool {
        guard platform == .android, isWireless, other.platform == .android, other.isWireless else { return false }
        if let hardwareSerial, let serial = other.hardwareSerial { return hardwareSerial == serial }
        return ADB.hostPart(id) == ADB.hostPart(other.id)
    }

    var physicalID: String {
        if platform == .iPhone {
            return "ios:" + (id.hasPrefix("wifi:") ? String(id.dropFirst(5)) : id)
        }
        if platform == .harmonyOS { return "hdc:" + (hardwareSerial ?? id) }
        if let hardwareSerial { return "android:" + hardwareSerial }
        return isWireless ? "wifi:" + ADB.hostPart(id) : "android:" + id
    }

    private var displayModel: String {
        let displayModel = model?.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return displayModel.flatMap { $0.isEmpty ? nil : $0 } ?? platform.rawValue
    }

    // Only the Apple bridge encodes the OS version in the model string.
    // Other separators may be part of the actual user-visible device name.
    var iOSVersion: String? {
        guard platform == .iPhone, let model, let split = model.range(of: " · iOS ", options: .backwards) else { return nil }
        return "iOS " + model[split.upperBound...]
    }

    var name: String {
        let base = displayModel
        if platform == .iPhone, let split = base.range(of: " · iOS ", options: .backwards) {
            return String(base[..<split.lowerBound])
        }
        return base
    }

    var label: String {
        let base = displayModel
        if let transport, !transport.isEmpty { return "\(base) · \(transport)" }
        return base
    }
}

struct InstalledApp: Identifiable, Decodable, Sendable {
    let id: String
    let name: String
    var version: String? = nil
    var icon: Data? = nil
}

struct ApplicationList: Sendable {
    let apps: [InstalledApp]
    /// Non-nil when the package list was read but the name/icon catalog failed.
    let catalogError: String?
    var complete: Bool { catalogError == nil }
}

struct ADB: Sendable {
    let executable: URL
    private let identityCache = IdentityCache()
    private let wireless: WirelessADBServer
    private var sessionID: UUID?
    private var pinnedTransport: Int?

    private let sharedCheck: SharedADBCheck?
    init(executable: URL, checkSharedServer: Bool = false) {
        sharedCheck = checkSharedServer ? SharedADBCheck() : nil
        self.executable = executable
        wireless = WirelessADBServer(executable: executable)
    }

    /// Use a specific transport while recording. Reusing an IP should never
    /// silently redirect the running sampler to a different handset.
    func pinned(to device: TestDevice) -> ADB {
        var copy = scoped(to: device.adbSessionID)
        copy.pinnedTransport = device.transportID
        return copy
    }

    private func scoped(to sessionID: UUID?) -> ADB {
        var copy = self
        copy.sessionID = sessionID
        copy.pinnedTransport = nil
        return copy
    }

    private func selector(_ device: String) -> [String] {
        pinnedTransport.map { ["-t", String($0)] } ?? ["-s", device]
    }

    private actor IdentityCache {
        struct Key: Hashable {
            let session: UUID?
            let serial: String

            init(_ device: TestDevice) {
                session = device.adbSessionID
                serial = device.id
            }
        }

        private var entries: [Key: (Int, String?, DeviceIdentity)] = [:]

        func prune(to online: Set<Key>) {
            entries = entries.filter { online.contains($0.key) }
        }

        func get(_ device: TestDevice) -> DeviceIdentity? {
            guard let (transport, model, identity) = entries[Key(device)],
                  device.transportID == transport, device.model == model else { return nil }
            return identity
        }

        func store(_ identity: DeviceIdentity, for device: TestDevice) {
            guard let transport = device.transportID, identity.serial != nil else { return }
            entries[Key(device)] = (transport, device.model, identity)
        }
    }

    private static let nameProperties = [
        "ro.product.marketname",
        "ro.vivo.market.name",
        "ro.oppo.market.name",
        "ro.vendor.oplus.market.name",
        "ro.vendor.oplus.market.enname",
        "ro.oplus.market.name",
        "ro.product.market_name",
        "ro.config.marketing_name",
        "ro.semc.product.name",
        "ro.product.vendor.marketname",
        "ro.product.odm.marketname",
        "ro.product.system.marketname",
        "persist.sys.device_name",
    ]

    static func locate() -> ADB? {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = [
            environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"]
        ].compactMap { $0 }.map { "\($0)/platform-tools/adb" }
        // Prefer the copy bundled inside the app so XPinPerfTest works on Macs
        // without Android Platform Tools installed; XPIN_ADB still overrides.
        let bundled = Bundle.main.url(forResource: "adb", withExtension: nil)?.path
        let paths = [AppSettings(environment: environment)["ADB"]].compactMap { $0 }
            + [bundled].compactMap { $0 }
            + directories
            + ["\(home)/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
            + (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" }
        return paths.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { ADB(executable: URL(fileURLWithPath: $0), checkSharedServer: true) }
    }

    private func transports() async throws -> [TestDevice] {
        let output = try await run(["devices", "-l"])
        return output.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("List of devices"), !line.hasPrefix("*") else { return nil }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2 else { return nil }
            let serial = String(fields[0])
            let model = fields.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            let transportID = fields.first { $0.hasPrefix("transport_id:") }
                .flatMap { Int($0.dropFirst("transport_id:".count)) }
            return TestDevice(id: serial, state: String(fields[1]), model: model,
                              transport: Self.isWirelessSerial(serial) ? "Wi-Fi" : "USB",
                              transportID: transportID, adbSessionID: sessionID)
        }
    }

    func privateDevices() async -> [TestDevice] {
        guard let id = await wireless.runningID else { return [] }
        return (try? await devices(onlySession: id)) ?? []
    }

    func devices(verifyWireless: Bool = false, excludingUSB skipped: Set<String> = [],
                 onlySession: UUID? = nil, onlyAddress: String? = nil) async throws -> [TestDevice] {
        var result: [TestDevice] = []
        if onlySession == nil {
            result = try await scoped(to: nil).transports().filter { !skipped.contains($0.id) }
        }
        if let id = await wireless.runningID, onlySession == nil || onlySession == id {
            result += try await scoped(to: id).transports().filter(\.isWireless)
        }
        if let onlyAddress {
            result.removeAll { $0.id != onlyAddress }
        } else if onlySession == nil {
            await identityCache.prune(to: Set(result.filter { $0.state == "device" }.map(IdentityCache.Key.init)))
        }
        let indices = result.indices.filter { result[$0].state == "device" }
        for start in stride(from: 0, to: indices.count, by: 4) {
            try Task.checkCancellation()
            await withTaskGroup(of: (Int, DeviceIdentity).self) { group in
                for index in indices[start...].prefix(4) {
                    let device = result[index]
                    group.addTask {
                        if !(verifyWireless && device.isWireless), let cached = await identityCache.get(device) {
                            return (index, cached)
                        }
                        let identity = await pinned(to: device).lookupIdentity(device: device.id)
                        await identityCache.store(identity, for: device)
                        return (index, identity)
                    }
                }
                for await (index, identity) in group {
                    if let name = identity.name { result[index].model = name }
                    result[index].hardwareSerial = identity.serial
                    result[index].modelCode = identity.modelCode
                    result[index].osVersion = identity.osVersion
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private struct DeviceIdentity: Sendable {
        var name: String?
        var serial: String?
        var modelCode: String?
        var osVersion: String?
    }

    private func lookupIdentity(device: String) async -> DeviceIdentity {
        let command = """
            printf 'XPIN_SERIAL=%s\\n' "$(getprop ro.serialno 2>/dev/null)"
            printf 'XPIN_MODEL=%s\\n' "$(getprop ro.product.model 2>/dev/null)"
            printf 'XPIN_OS=%s\\n' "$(getprop ro.build.version.release 2>/dev/null)"
            printf 'XPIN_BUILD=%s\\n' "$(getprop ro.build.display.id 2>/dev/null)"
            printf 'XPIN_INCREMENTAL=%s\\n' "$(getprop ro.build.version.incremental 2>/dev/null)"
            for p in \(Self.nameProperties.joined(separator: " ")); do
                v=$(getprop "$p" 2>/dev/null)
                [ -n "$v" ] && printf '%s=%s\\n' "$p" "$v"
            done
            exit 0
            """
        guard let output = try? await shell(device, command, timeout: 6) else {
            return DeviceIdentity()
        }
        let release = Self.marketingName(from: output, key: "XPIN_OS")
        let build = Self.mergedBuild(Self.marketingName(from: output, key: "XPIN_BUILD"),
                                     Self.marketingName(from: output, key: "XPIN_INCREMENTAL"))
        var osVersion: String?
        if let release, !release.isEmpty {
            osVersion = build.map { "Android \(release) (\($0))" } ?? "Android \(release)"
        } else {
            osVersion = build
        }
        return DeviceIdentity(
            name: Self.marketingName(from: output),
            serial: Self.hardwareSerial(from: output),
            modelCode: Self.marketingName(from: output, key: "XPIN_MODEL"),
            osVersion: osVersion
        )
    }

    private static func mergedBuild(_ first: String?, _ second: String?) -> String? {
        let a = first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let b = second?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if a.isEmpty { return b.isEmpty ? nil : b }
        if b.isEmpty || a == b || a.contains(b) { return a }
        if b.contains(a) { return b }
        return "\(a)/\(b)"
    }

    static func hardwareSerial(from output: String) -> String? {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix("XPIN_SERIAL=") else { continue }
            let value = text.dropFirst("XPIN_SERIAL=".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, value.lowercased() != "unknown" { return value }
        }
        return nil
    }

    static func marketingName(from output: String) -> String? {
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals = text.firstIndex(of: "="), equals > text.startIndex else { continue }
            let key = String(text[..<equals])
            let value = text[text.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { values[key] = value }
        }
        for key in nameProperties {
            if let value = values[key], !value.isEmpty { return value }
        }
        return nil
    }

    static func marketingName(from output: String, key: String) -> String? {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix(key + "=") else { continue }
            let value = text.dropFirst(key.count + 1)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, value.lowercased() != "unknown" { return value }
        }
        return nil
    }

    static func isWirelessSerial(_ serial: String) -> Bool {
        serial.contains(":") || serial.contains("_adb-tls-connect._tcp")
    }

    static func normalizedConnectAddress(_ raw: String) -> String {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.contains(":") else { return address }
        return address + ":5555"
    }

    static func mdnsWirelessAddresses(_ output: String, excluding: Set<String> = []) -> [String] {
        var seen = Set<String>()
        var addresses: [String] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 3, String(fields[1]) == "_adb-tls-connect._tcp" else { continue }
            let address = String(fields[fields.count - 1])
            // adb devices can list a service name instead of its IP address.
            let service = "\(fields[0]).\(fields[1])"
            guard address.contains(":"), !excluding.contains(service),
                  !isExcluded(address, excluding: excluding) else { continue }
            if seen.insert(address).inserted { addresses.append(address) }
        }
        return addresses
    }

    static func wifiIPv4(_ output: String) -> String? {
        var interface = ""
        var preferred: String?
        var fallback: String?
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !line.hasPrefix("inet ") && !line.hasPrefix("inet6 ") {
                if let colon = line.firstIndex(of: ":") {
                    let tail = line[line.index(after: colon)...]
                        .drop(while: { $0 == " " || $0 == "\t" })
                    if let end = tail.firstIndex(where: { $0 == ":" || $0 == " " || $0 == "<" }) {
                        let name = String(tail[..<end])
                        if !name.isEmpty { interface = name }
                    }
                }
            }
            guard !line.hasPrefix("inet6 "),
                  let range = line.range(of: #"(?<![0-9])(?:\d{1,3}\.){3}\d{1,3}(?![0-9])"#,
                                         options: .regularExpression) else { continue }
            let ip = String(line[range])
            if ip.hasPrefix("127.") { continue }
            if interface.localizedCaseInsensitiveContains("wlan") || interface.localizedCaseInsensitiveContains("wifi") {
                if preferred == nil { preferred = ip }
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
    }

    private func connectOnce(address: String) async throws -> String {
        let output = try await run(["connect", address], timeout: 8)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.contains("connected to"), !lower.contains("failed"), !lower.contains("cannot") {
            return text
        }
        throw CommandError.failed(text.isEmpty ? "无法连接 \(address)" : text)
    }

    struct Unreachable: LocalizedError {
        let address: String
        var errorDescription: String? {
            "无法访问 \(address)（No route to host）。请检查手机和 Mac 是否在同一网络，并允许 XPinPerfTest 访问本地网络。"
        }
    }

    func connect(address rawAddress: String) async throws -> String {
        let address = Self.normalizedConnectAddress(rawAddress)
        guard !address.isEmpty else { throw CommandError.failed("请输入连接地址（IP:端口）") }
        do {
            // Share a pre-existing connection without taking ownership of it.
            if let list = try? await scoped(to: nil).transports(),
               list.contains(where: { $0.isWireless && $0.id == address && $0.state == "device" }) {
                return "already connected to \(address)"
            }
            let id = try await wireless.start()
            return try await scoped(to: id).connectOnce(address: address)
        } catch let error as CommandError where error.localizedDescription.localizedCaseInsensitiveContains("no route to host") {
            // adb can report this on stdout with a zero exit code or on stderr.
            throw Unreachable(address: address)
        }
    }

    func advertisedServices() async -> String {
        (try? await run(["mdns", "services"], timeout: 3)) ?? ""
    }

    func reconnect(address: String, serial: String) async throws {
        let before = try await devices(verifyWireless: true, onlyAddress: address)
        if before.contains(where: { $0.isWireless && $0.state == "device" && $0.hardwareSerial == serial }) { return }
        guard !before.contains(where: { $0.id == address && $0.state != "offline" }) else {
            throw CommandError.failed("无线地址已占用，无法确认原设备。")
        }
        _ = try await connect(address: address)
        let after = try await devices(verifyWireless: true, onlyAddress: address)
        guard let link = after.first(where: { $0.id == address && $0.state == "device" }) else {
            throw CommandError.failed("尚未确认无线连接，请检查手机的调试授权。")
        }
        guard link.hardwareSerial == serial else {
            // Never remove a shared transport or other ports of a different phone.
            if let session = link.adbSessionID, let transport = link.transportID {
                let client = scoped(to: session)
                if let list = try? await client.transports(),
                   list.contains(where: { $0.id == address && $0.transportID == transport }) {
                    _ = try? await client.run(["disconnect", address], timeout: 3)
                }
            }
            throw CommandError.failed("无线地址对应的设备身份不符或无法确认，请检查手机地址。")
        }
    }

    func restartWirelessServer() async throws {
        await wireless.stop()
        _ = try await wireless.start()
    }

    func closeWirelessSession() async {
        await wireless.stop(permanently: true)
    }

    private func pairOnce(address: String, code: String) async throws -> String {
        let output = try await run(["pair", address, code], timeout: 20)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.contains("successfully paired") || lower.contains("already paired") { return text }
        throw CommandError.failed(text.isEmpty ? "配对失败，请检查地址、配对码和 Wi‑Fi 连接" : text)
    }

    func pair(address rawAddress: String, code rawCode: String) async throws -> String {
        let address = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !code.isEmpty else {
            throw CommandError.failed("请输入配对地址和 6 位配对码")
        }
        let id = try await wireless.start()
        return try await scoped(to: id).pairOnce(address: address, code: code)
    }

    static func isExcluded(_ address: String, excluding: Set<String>) -> Bool {
        if excluding.contains(address) { return true }
        let host = hostPart(address)
        return excluding.contains(host) || excluding.contains { $0.hasPrefix(host + ":") }
    }

    func connectDiscoveredWireless(retries: Int = 1, excluding: Set<String> = [], host: String) async throws -> [String] {
        var unreachable: Unreachable?
        for attempt in 0..<max(1, retries) {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            guard let output = try? await run(["mdns", "services"], timeout: 5) else { continue }
            let existing = (try? await scoped(to: nil).transports()) ?? []
            let shared = existing.filter { $0.isWireless && $0.state == "device" }.map(\.id)
            var batch: [String] = []
            for address in Self.mdnsWirelessAddresses(output, excluding: excluding.union(shared)) {
                guard host == Self.hostPart(address) else { continue }
                do {
                    _ = try await connect(address: address)
                    batch.append(address)
                    break
                } catch let error as Unreachable {
                    unreachable = error
                } catch {
                    try Task.checkCancellation()
                }
            }
            if !batch.isEmpty { return batch }
        }
        // Offer recovery only for a phone the user explicitly paired.
        if let unreachable { throw unreachable }
        return []
    }

    static func hostPart(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let bracket = trimmed.firstIndex(of: "]") {
            return String(trimmed[...bracket])
        }
        guard let colon = trimmed.lastIndex(of: ":"), !trimmed[..<colon].contains(":") else { return trimmed }
        return String(trimmed[..<colon])
    }

    func disconnect(_ device: TestDevice) async throws -> Set<String> {
        guard device.platform == .android, device.isWireless, !device.id.isEmpty else {
            throw CommandError.failed("请选择 Android 无线设备。")
        }
        // Recheck the actual transport before disconnecting. A confirmation can
        // stay open while the device at this address is replaced.
        // Only recheck the private session. A shared server can contain hundreds of other phones.
        let list = try await devices(verifyWireless: true, onlySession: device.adbSessionID)
        guard let current = list.first(where: { $0.id == device.id && $0.adbSessionID == device.adbSessionID &&
                                                $0.state == "device" && $0.isWireless }),
              current.transportID == device.transportID,
              device.hardwareSerial == nil || current.hardwareSerial == device.hardwareSerial else {
            throw CommandError.failed("设备连接已变化，请重新查找后再试。")
        }
        // Disconnect extra ports only when the phone's serial confirms them.
        guard current.adbSessionID != nil else {
            throw CommandError.failed("共享 ADB 连接仅允许在本软件内移除。")
        }
        // A shared IP alone isn't enough to disconnect an unrelated transport.
        let targets = list.filter {
            $0.adbSessionID == current.adbSessionID && $0.state == "device" && $0.isWireless &&
                ($0.id == current.id || (current.hardwareSerial != nil && $0.hardwareSerial == current.hardwareSerial))
        }
        for target in targets {
            let output = try await scoped(to: target.adbSessionID).run(["disconnect", target.id], timeout: 8)
            guard output.localizedCaseInsensitiveContains("disconnected") else {
                throw CommandError.failed("未能断开 \(device.name) 的 Wi-Fi 连接，请重新查找后再试。")
            }
        }
        return Set(targets.map { Self.hostPart($0.id) })
    }

    func disconnectOwnedWireless() async {
        await wireless.stop()
    }

    func wifiIPv4Address(device: String) async throws -> String {
        let output = try await shell(device,
            "ip -f inet addr show wlan0 2>/dev/null || ip -f inet addr show 2>/dev/null")
        guard let ip = Self.wifiIPv4(output) else {
            throw CommandError.failed("未找到手机的 Wi‑Fi IP，请确认手机和 Mac 连接同一 Wi‑Fi。")
        }
        return ip
    }

    func enableWireless(device: String, port: Int = 5555) async throws -> String {
        let ip = try await wifiIPv4Address(device: device)
        _ = try await run(selector(device) + ["tcpip", String(port)], timeout: 10)
        let address = "\(ip):\(port)"
        var lastError: Error = CommandError.failed("无法连接 \(address)")
        for attempt in 0..<5 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(800)) }
            do {
                _ = try await connect(address: address)
                return address
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func applications(device: String, catalog: URL?) async throws -> ApplicationList {
        let packages = try await packageList(device: device)
        let fallback = packages.sorted().map { InstalledApp(id: $0, name: $0) }
        guard let catalog, !packages.isEmpty else {
            return ApplicationList(apps: fallback, catalogError: nil)
        }

        // `adb shell -T` with stdin is unreliable over Android wireless debugging:
        // on this device it drops the TLS transport after a few seconds. Push the
        // tiny catalog jar first and run it through a normal shell instead.
        // Retries live in the caller so timeouts don't multiply.
        let remote = "/data/local/tmp/xpin-apps-\(UUID().uuidString.prefix(8)).zip"
        let command = """
            trap 'rm -f \(remote)' EXIT
            CLASSPATH=\(Self.quote(remote)) app_process /system/bin XPinAppCatalog \(packages.map(Self.quote).joined(separator: " "))
            """
        do {
            _ = try await run(selector(device) + ["push", catalog.path, remote], timeout: 8)
            let output = try await run(selector(device) + ["shell", command], timeout: 20)
            let decoder = JSONDecoder()
            let entries = output.split(separator: "\n").compactMap { line -> InstalledApp? in
                guard line.hasPrefix("XPIN_APP ") else { return nil }
                return try? decoder.decode(InstalledApp.self, from: Data(line.dropFirst(9).utf8))
            }
            var byID: [String: InstalledApp] = [:]
            for app in entries { byID[app.id] = app }
            let apps = fallback.map { byID[$0.id] ?? $0 }.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
            let missing = packages.filter { byID[$0] == nil }.count
            let issue = missing == 0 ? nil : "\(missing) 个应用未返回名称或图标"
            return ApplicationList(apps: apps, catalogError: issue)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ApplicationList(apps: fallback, catalogError: error.localizedDescription)
        }
    }

    private func packageList(device: String) async throws -> [String] {
        let output = try await shell(device, "pm list packages -3", timeout: 8)
        return output.split(separator: "\n")
            .filter { $0.hasPrefix("package:") }
            .map { String($0.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func foregroundPackage(device: String) async -> String? {
        let command = """
            dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity=|mResumedActivity:|ResumedActivity:' || true
            dumpsys window 2>/dev/null | grep -m1 -E 'mCurrentFocus=|mFocusedApp=' || true
            """
        for attempt in 0..<2 {
            if let output = try? await shell(device, command, timeout: 5),
               let package = Self.foregroundPackage(from: output) {
                return package
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
        return nil
    }

    static func foregroundPackage(from output: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"\bu\d+\s+([A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+)/"#) else { return nil }
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  let packageRange = Range(match.range(at: 1), in: line) else { continue }
            return String(line[packageRange])
        }
        return nil
    }

    func shell(_ device: String, _ command: String, timeout: Double = 4) async throws -> String {
        try await run(selector(device) + ["shell", command], timeout: timeout)
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func run(_ arguments: [String], timeout: Double = 6, input: URL? = nil) async throws -> String {
        if let sessionID {
            return try await wireless.run(on: sessionID, arguments, timeout: timeout, input: input)
        }
        try await sharedCheck?.validate(executable)
        // If our client has to launch a server, do not request paired Wi-Fi connections.
        var environment = ProcessInfo.processInfo.environment
        environment["ADB_MDNS_AUTO_CONNECT"] = "0"
        return try await Subprocess.run(executable, arguments, timeout: timeout, input: input, environment: environment)
    }
}

/// Query the shared server without invoking an ADB client that could restart it.
/// Only the independently managed private server bypasses this check.
actor SharedADBCheck {
    private var clientVersion: Int?
    static let incompatible = CommandError.failed("共享 ADB 版本不兼容或无法核实，已跳过访问以保护其他工具的连接。请使用与现有服务兼容的 ADB。")

    static func version(_ reply: [UInt8]) throws -> Int {
        guard reply.count == 12, reply.starts(with: "OKAY0004".utf8),
              let value = Int(String(decoding: reply.suffix(4), as: UTF8.self), radix: 16),
              value > 0 else { throw incompatible }
        return value
    }

    func validate(_ executable: URL) async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ADB_SERVER_SOCKET"] == nil,
              ["localhost", "127.0.0.1"].contains(env["ANDROID_ADB_SERVER_ADDRESS"] ?? "127.0.0.1"),
              let port = UInt16(env["ANDROID_ADB_SERVER_PORT"] ?? "5037"), port > 0 else {
            throw Self.incompatible
        }
        if clientVersion == nil {
            let output = try await Subprocess.run(executable, ["version"], timeout: 2)
            guard let first = output.split(separator: "\n").first, first.hasPrefix("Android Debug Bridge version "),
                  let number = first.split(separator: ".").last, let value = Int(number) else {
                throw Self.incompatible
            }
            clientVersion = value
        }
        // Keep blocking socket I/O off the main actor and the sampling executor.
        let server = try await Task.detached(priority: .utility) { try Self.readVersion(port: port) }.value
        try Self.check(server: server, client: clientVersion)
    }

    static func check(server: Int?, client: Int?) throws {
        if let server, server != client { throw incompatible }
    }

    static func readVersion(port: UInt16) throws -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw incompatible }
        defer { Darwin.close(fd) }
        var limit = timeval(tv_sec: 0, tv_usec: 500000)
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw incompatible }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            if errno == ECONNREFUSED { return nil }
            throw incompatible
        }
        let request = Array("000chost:version".utf8)
        var response = [UInt8](repeating: 0, count: 12)
        guard Darwin.send(fd, request, request.count, 0) == request.count,
              Darwin.recv(fd, &response, 12, MSG_WAITALL) == 12 else { throw incompatible }
        return try version(response)
    }
}
