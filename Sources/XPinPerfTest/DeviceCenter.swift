import Foundation
import Combine

/// Discovery and wireless operations are shared. Sampling is owned by the
/// individual Monitor so a selection change can never restart another device.
@MainActor
final class DeviceCenter: ObservableObject {
    struct Notice {
        let title: String
        let message: String
    }

    struct WirelessRetry: Identifiable {
        let id = UUID()
        let address: String
        let hardware: String?
    }

    @Published private(set) var monitors: [Monitor] = []
    @Published private(set) var selection: UUID?
    @Published var notice: Notice?
    @Published private(set) var refreshing = false
    @Published private(set) var hasSearched = false
    @Published private(set) var deviceMessage = ""
    @Published private var wirelessTarget: WirelessTarget?
    var wirelessBusy: Bool { wirelessTarget != nil }
    @Published private(set) var wirelessPlatform: DevicePlatform = .android
    @Published private(set) var wirelessMessage = ""
    @Published private(set) var wirelessSuccess = false
    @Published private(set) var wirelessRetry: WirelessRetry?
    @Published private(set) var shuttingDown = false

    private let adb: ADB?
    private var ios: IOSBridge?
    private var hdc: HDC?
    private var locateTools = false
    var hasHDC: Bool { hdc != nil }
    private let catalog: URL?
    private var scanning = false
    private var shutdownTask: Task<Void, Never>?
    private var suppressedHosts: Set<String> = []
    // USB, iPhone and shared HDC belong to the system or another tool.
    // Detach just this transport until an explicit Find Devices.
    private var detached: [DevicePlatform: Set<String>] = [:]
    private var harmonyScanSucceeded = false
    // A handset keeps its number across refreshes, transports and reconnects.
    // Numbers are local to this launch. Never expose serials or IPs as labels.
    private var modelNumbers: [String: [String: Int]] = [:]

    convenience init() {
        self.init(adb: ADB.locate(), ios: IOSBridge.locate(), hdc: HDC.locate())
        locateTools = true
    }

    init(adb: ADB?, ios: IOSBridge?, hdc: HDC? = nil,
         catalog: URL? = Bundle.main.url(forResource: "catalog", withExtension: "zip")) {
        self.adb = adb
        self.ios = ios
        self.hdc = hdc
        self.catalog = catalog
    }

    var selected: Monitor? { monitors.first { $0.id == selection } }
    var connected: [Monitor] { monitors.filter { $0.connection == .online } }
    var monitoring: [Monitor] { monitors.filter(\.running) }
    var running: Bool { monitors.contains(where: \.running) }
    var devices: [TestDevice] { connected.map(\.device) }
    var records: [Monitor] {
        monitors.filter { $0.connection == .offline && $0.hasRecording }.sorted { $0.recordedAt > $1.recordedAt }
    }
    var unexported: [Monitor] { monitors.filter(\.hasUnexportedChanges) }
    var writingRecords: Bool { monitors.contains { $0.exporting || $0.editing } }

    func displayName(for device: TestDevice) -> String {
        guard let numbers = modelNumbers[device.name], numbers.count > 1,
              let number = numbers[device.physicalID] else { return device.name }
        return "\(device.name) #\(number)"
    }

    func displayLabel(for device: TestDevice) -> String {
        displayName(for: device) + device.label.dropFirst(device.name.count)
    }

    func select(_ monitor: Monitor) {
        guard selected !== monitor, monitors.contains(where: { $0 === monitor }) else { return }
        if monitor.connection == .online && monitor.awaitingHarmonyIdentity {
            notice = Notice(title: "正在确认 Harmony 设备", message: "身份确认后即可切换或采集，请保持手机解锁并确认调试授权。")
            return
        }
        if monitor.connection != .offline, let active = otherRecording(on: monitor) {
            notice = Notice(title: "采集中，无法切换连接", message: lockedMessage(for: active))
            return
        }
        selection = monitor.id
    }

    private func lockedMessage(for active: Monitor) -> String {
        let name = displayName(for: active.device)
        return "「\(name)」正在通过 \(active.device.transport ?? "USB") 采集。请先停止这台设备的采集，再切换或断开连接。"
    }

    func connectionLock(for device: TestDevice) -> String? {
        monitoring.first { $0.device.samePhone(as: device) }.map(lockedMessage)
    }

    func otherRecording(on monitor: Monitor) -> Monitor? {
        monitoring.first { $0 !== monitor && $0.device.samePhone(as: monitor.device) }
    }

    func start(_ monitor: Monitor) {
        guard !shuttingDown, !wirelessBusy, otherRecording(on: monitor) == nil,
              connected.contains(where: { $0 === monitor }) else { return }
        monitor.start()
    }

    func reset(_ monitor: Monitor) {
        monitor.resetRecording()
        prune()
    }

    func stopAll() {
        for monitor in monitoring { monitor.stop() }
    }

    func beginShutdown() -> Task<Void, Never> {
        if let shutdownTask { return shutdownTask }
        shuttingDown = true
        stopAll()
        let task = Task.detached(priority: .userInitiated) { [adb, hdc] in
            async let android: Void = adb?.closeWirelessSession() ?? ()
            async let harmony: Void = hdc?.closeWirelessSession() ?? ()
            _ = await (android, harmony)
        }
        shutdownTask = task
        return task
    }

    func watchDevices() async {
        // Do not start device discovery until the user asks. After that the
        // sidebar should keep up with unplugged and newly attached phones
        // even while all sessions are idle. Only a manual search calls adb connect.
        while hasSearched && !shuttingDown && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(running ? 3 : 10)) }
            catch { return }
            await refreshDevices(discoverWireless: false, userInitiated: false)
        }
    }

    struct Scan: Sendable {
        var devices: [TestDevice] = []
        var issues: [String] = []
        var androidComplete = true
        var harmonyComplete = true
        var usbComplete = true
        var wifiComplete = true

        func complete(for device: TestDevice) -> Bool {
            if device.platform == .android { return androidComplete }
            if device.platform == .harmonyOS { return harmonyComplete }
            return device.isWireless ? wifiComplete : usbComplete
        }
    }

    func refreshDevices(discoverWireless: Bool = true, userInitiated: Bool = true) async {
        guard !shuttingDown else { return }
        if userInitiated {
            guard !refreshing, !wirelessBusy else { return }
            refreshing = true
            if discoverWireless { detached.removeAll() }
            if locateTools {
                if ios == nil { ios = IOSBridge.locate() }
                if hdc == nil { hdc = HDC.locate() }
            }
        } else if scanning || wirelessBusy {
            return
        }
        defer { if userInitiated { refreshing = false } }
        await scan(discoverWireless: discoverWireless, background: !userInitiated)
    }

    private func scan(discoverWireless: Bool, background: Bool = false) async {
        while scanning, !shuttingDown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !shuttingDown, !Task.isCancelled else { return }
        scanning = true
        defer { scanning = false }
        let skipped = detached
        async let android = Self.androidScan(adb: adb, discover: discoverWireless, excluding: suppressedHosts,
                                            excludingUSB: skipped[.android] ?? [])
        // Keep per-session hints for a paired phone when usbmuxd drops its Wi-Fi row.
        let known = monitors.filter { !$0.isArchived && $0.device.platform == .iPhone }.map { $0.device.id }
        async let apple = Self.iosScan(ios, known: known, excluding: Array(skipped[.iPhone] ?? []))
        async let harmony = Self.harmonyScan(hdc, excluding: skipped[.harmonyOS] ?? [])
        let (a, i, h) = await (android, apple, harmony)
        guard !shuttingDown, !Task.isCancelled else { return }
        reconcile(Scan(devices: a.devices + i.devices + h.devices, issues: a.issues + i.issues + h.issues,
                       androidComplete: a.androidComplete, harmonyComplete: h.harmonyComplete, usbComplete: i.usbComplete,
                       wifiComplete: i.wifiComplete), background: background)
    }

    nonisolated private static func harmonyScan(_ hdc: HDC?, excluding skipped: Set<String>) async -> Scan {
        guard let hdc else { return Scan(harmonyComplete: false) }
        do {
            return Scan(devices: try await hdc.devices(excluding: skipped))
        } catch {
            return Scan(issues: ["Harmony · \(error.localizedDescription)"], harmonyComplete: false)
        }
    }

    nonisolated private static func androidScan(adb: ADB?, discover: Bool, excluding: Set<String>,
                                               excludingUSB: Set<String>) async -> Scan {
        guard let adb else { return Scan(issues: ["找不到 ADB"], androidComplete: false) }
        if discover { _ = try? await adb.connectDiscoveredWireless(excluding: excluding) }
        do {
            return Scan(devices: try await adb.devices(excludingUSB: excludingUSB))
        } catch {
            return Scan(issues: ["Android · \(error.localizedDescription)"], androidComplete: false)
        }
    }

    nonisolated private static func iosScan(_ ios: IOSBridge?, known: [String], excluding skipped: [String]) async -> Scan {
        guard let ios else {
            return Scan(issues: ["内置 iPhone 采集组件缺失，请重新安装 XPinPerfTest"], usbComplete: false, wifiComplete: false)
        }
        do {
            let list = try await ios.devices(knownUDIDs: known, excluding: skipped)
            return Scan(devices: list.devices, usbComplete: list.usbComplete, wifiComplete: list.wifiComplete)
        } catch {
            return Scan(issues: ["iPhone · \(error.localizedDescription)"], usbComplete: false, wifiComplete: false)
        }
    }

    /// Keep USB and Wi-Fi as separate choices. Multiple ADB ports on the same
    /// handset collapse to one Wi-Fi row, preferring an active transport.
    private func uniqueDevices(_ devices: [TestDevice]) -> [TestDevice] {
        var result: [TestDevice] = []
        var indices: [String: Int] = [:]
        let active = monitoring
        let current = selected
        func rank(_ device: TestDevice) -> (Int, Int, Int) {
            func matches(_ monitor: Monitor) -> Bool {
                monitor.selectedPlatform == device.platform && monitor.selectedDevice == device.id
                    && monitor.device.adbSessionID == device.adbSessionID
            }
            return (active.contains(where: matches) ? 2 : current.map(matches) == true ? 1 : 0,
                    device.adbSessionID != nil ? 1 : 0, device.transportID ?? -1)
        }
        for device in devices where device.state == "device" {
            let key = device.platform == .android && device.isWireless
                ? "wifi/\(device.physicalID)" : "\(device.platform.rawValue)/\(device.id)"
            if let index = indices[key] {
                if rank(device) > rank(result[index]) { result[index] = device }
            } else {
                indices[key] = result.count
                result.append(device)
            }
        }
        return result
    }

    func reconcile(_ scan: Scan, background: Bool = false, only platform: DevicePlatform? = nil) {
        if platform == nil || platform == .harmonyOS { harmonyScanSucceeded = scan.harmonyComplete }
        hasSearched = true
        // A scan already in flight at the time of a local detach may still
        // return the old transport. Filter again before creating monitors.
        let visible = scan.devices.filter { detached[$0.platform]?.contains($0.id) != true }
        let online = uniqueDevices(visible)
        if let retry = wirelessRetry, let recovered = online.first(where: {
            $0.platform == .android && $0.isWireless && ADB.hostPart($0.id) == ADB.hostPart(retry.address)
                && (retry.hardware == nil || $0.hardwareSerial == retry.hardware)
        }) {
            wirelessRetry = nil
            if !wirelessBusy {
                wirelessPlatform = .android
                wirelessMessage = "「\(displayName(for: recovered))」的 Wi-Fi 连接已恢复。"
                wirelessSuccess = true
            }
        }
        var matched = Set<UUID>()
        for device in online {
            let existing = monitors.first {
                $0.connection != .offline && $0.selectedPlatform == device.platform && $0.selectedDevice == device.id
            }
            if device.platform == .harmonyOS, let existing, existing.device.hardwareSerial != nil,
               device.hardwareSerial == nil {
                // A transient bm failure must not erase the last verified
                // identity. A later occupant of this IP gets a new monitor.
                existing.missedScan(complete: false, background: background)
                matched.insert(existing.id)
                continue
            }
            if modelNumbers[device.name]?[device.physicalID] == nil {
                let next = (modelNumbers[device.name]?.count ?? 0) + 1
                modelNumbers[device.name, default: [:]][device.physicalID] = next
            }
            if let existing {
                let old = existing.device
                let changedIdentity = old.hardwareSerial != nil && device.hardwareSerial != nil
                    && old.hardwareSerial != device.hardwareSerial
                if !changedIdentity, old.transportID == device.transportID,
                   old.adbSessionID == device.adbSessionID {
                    existing.confirm(device, adb: adb)
                    matched.insert(existing.id)
                    continue
                }
                existing.disconnect()
            }
            let monitor = Monitor(device: device, adb: adb, ios: ios, hdc: hdc, catalog: catalog)
            monitor.onStateChange = { [weak self] in self?.objectWillChange.send() }
            monitor.onArchive = { [weak self] record in self?.monitors.append(record) }
            monitors.append(monitor)
            matched.insert(monitor.id)
        }
        for monitor in monitors where !matched.contains(monitor.id) &&
            (platform == nil || monitor.selectedPlatform == platform) {
            monitor.missedScan(complete: scan.complete(for: monitor.device), background: background)
        }
        prune()
        if visible.contains(where: { $0.platform == .harmonyOS && $0.state == "unauthorized" }) {
            deviceMessage = "请解锁 Harmony 设备，允许此电脑进行 HDC 调试。"
        } else if visible.contains(where: { $0.state == "unauthorized" }) {
            deviceMessage = "请解锁设备，允许 USB 调试或信任此电脑。"
        } else if monitors.contains(where: { $0.connection == .checking }) {
            deviceMessage = "部分连接待确认，请检查设备或重新查找。"
        } else if connected.isEmpty && detached.values.contains(where: { !$0.isEmpty }) {
            deviceMessage = "已断开连接。点击「查找设备」可重新连接。"
        } else if connected.isEmpty {
            deviceMessage = (["未找到在线设备，请检查连接后重试。"] + scan.issues).joined(separator: "\n")
        } else {
            deviceMessage = ""
        }
    }

    private func prune() {
        monitors.removeAll { $0.connection == .offline && !$0.hasRecording && !$0.running }
        if selected == nil {
            selection = monitoring.first?.id ?? connected.first?.id ?? records.first?.id
        }
    }

    private enum WirelessTarget {
        case phone(TestDevice)
        case disconnect(TestDevice)
        case address(String, DevicePlatform = .android)
        case allAndroid
        case restart(WirelessRetry)

        var platform: DevicePlatform {
            switch self {
            case .phone(let device), .disconnect(let device): device.platform
            case .address(_, let platform): platform
            case .allAndroid, .restart: .android
            }
        }

        var hardware: String? {
            switch self {
            case .phone(let device), .disconnect(let device): device.hardwareSerial
            case .restart(let retry): retry.hardware
            case .address, .allAndroid: nil
            }
        }
    }

    var disconnectingAllAndroid: Bool {
        if case .allAndroid = wirelessTarget { return true }
        return false
    }

    func isDisconnecting(_ device: TestDevice) -> Bool {
        switch wirelessTarget {
        case .disconnect(let target):
            return target.platform == device.platform && target.id == device.id &&
                target.adbSessionID == device.adbSessionID && target.transportID == device.transportID
        case .allAndroid:
            return device.platform == .android && device.isWireless && device.adbSessionID != nil
        default:
            return false
        }
    }

    private func lockedRecording(for target: WirelessTarget) -> Monitor? {
        switch target {
        case .phone(let device), .disconnect(let device):
            return monitoring.first { $0.device.samePhone(as: device) }
        case .address(let address, let platform):
            // Even if the USB row is recording, an existing Wi-Fi row can
            // identify the same phone before we ask ADB or HDC to connect.
            let host = ADB.hostPart(address)
            let matches = monitors.filter {
                $0.connection != .offline && $0.device.platform == platform && $0.device.isWireless
                    && (platform == .android ? ADB.hostPart($0.device.id) == host : $0.device.id == address)
            }
            return monitoring.first { active in matches.contains { active.device.samePhone(as: $0.device) } }
        case .allAndroid, .restart:
            return monitoring.first { $0.device.platform == .android }
        }
    }

    private func performWireless(_ message: String, target: WirelessTarget,
                                 operation: (ADB) async throws -> String) async {
        await performLink(message, target: target) {
            guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
            return try await operation(adb)
        }
    }

    private func performLink(_ message: String, target: WirelessTarget, waitForScan: Bool = true,
                             operation: () async throws -> String) async {
        guard !shuttingDown, !wirelessBusy, !refreshing else { return }
        wirelessSuccess = false
        wirelessPlatform = target.platform
        wirelessTarget = target
        wirelessMessage = message
        defer { wirelessTarget = nil }
        do {
            // A background scan may have started before we acquired wirelessBusy.
            while waitForScan && scanning && !shuttingDown { try await Task.sleep(for: .milliseconds(50)) }
            guard !shuttingDown else { return }
            try Task.checkCancellation()
            // A scan can also restore the connection while a confirmation is open.
            if case .restart(let retry) = target, wirelessRetry?.id != retry.id { return }
            if let active = lockedRecording(for: target) {
                wirelessMessage = lockedMessage(for: active)
                return
            }
            if target.platform == .android { wirelessRetry = nil }
            wirelessMessage = try await operation()
            wirelessSuccess = true
        } catch let error as ADB.Unreachable {
            wirelessMessage = error.localizedDescription
            wirelessRetry = WirelessRetry(address: error.address, hardware: target.hardware)
        } catch {
            wirelessMessage = error.localizedDescription
        }
    }

    func enableWireless(from source: TestDevice) async {
        await performLink("正在核对手机并连接 Wi-Fi…", target: .phone(source)) {
            guard source.transport == "USB", devices.contains(source) else {
                throw CommandError.failed("USB 连接已变化，请重新查找设备。")
            }
            let existing = devices.first { $0.isWireless && $0.samePhone(as: source) }
            switch source.platform {
            case .harmonyOS:
                guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
                let key = try await hdc.enableWireless(from: source, existing: existing)
                return try await confirmHarmonyWireless(key, hardware: source.hardwareSerial)
            case .android:
                guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
                if let existing {
                    return try await confirmWireless(existing.id, hardware: source.hardwareSerial)
                }
                let address = try await adb.pinned(to: source).enableWireless(device: source.id)
                return try await confirmWireless(address, hardware: source.hardwareSerial)
            case .iPhone:
                throw CommandError.failed("请通过 Finder 为 iPhone 启用 Wi-Fi 连接。")
            }
        }
    }

    func connectHarmonyWireless(address: String) async {
        let key = address.trimmingCharacters(in: .whitespacesAndNewlines)
        await performLink("正在通过 HDC 连接…", target: .address(key, .harmonyOS)) {
            if locateTools && hdc == nil { hdc = HDC.locate() }
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            try await hdc.connect(key)
            return try await confirmHarmonyWireless(key)
        }
    }

    private func confirmHarmonyWireless(_ key: String, hardware: String? = nil) async throws -> String {
        detached[.harmonyOS]?.remove(key)
        await scan(discoverWireless: false)
        guard !shuttingDown, harmonyScanSucceeded, let target = connected.first(where: {
            !$0.awaitingHarmonyIdentity && $0.selectedPlatform == .harmonyOS && $0.device.isWireless && $0.selectedDevice == key &&
                (hardware == nil || $0.device.hardwareSerial == hardware)
        }) else {
            throw CommandError.failed("尚未确认 Harmony 无线连接，请解锁手机并确认调试授权。")
        }
        if let active = otherRecording(on: target) { throw CommandError.failed(lockedMessage(for: active)) }
        select(target)
        return "「\(displayName(for: target.device))」已连接 Wi-Fi。" + (hardware == nil ? "" : "可以拔掉数据线了。")
    }

    func disconnect(_ device: TestDevice) async {
        if device.disconnectsLocally {
            await performLink("正在断开设备…", target: .disconnect(device), waitForScan: false) {
                guard let monitor = monitors.first(where: { $0.connection != .offline && $0.device == device }) else {
                    throw CommandError.failed("设备连接已变化，请重新查找。")
                }
                detached[device.platform, default: []].insert(device.id)
                monitor.disconnect()
                prune()
                if connected.isEmpty { deviceMessage = "已断开连接。点击「查找设备」可重新连接。" }
                return "已断开「\(displayName(for: device))」的 \(device.transport ?? "USB") 连接。"
            }
        } else if device.platform == .android {
            await disconnectAndroidWireless(device)
        } else {
            await disconnectHarmonyWireless(device)
        }
    }

    func disconnectHarmonyWireless(_ device: TestDevice) async {
        await performLink("正在断开 Harmony 无线连接…", target: .disconnect(device)) {
            guard let hdc, let monitor = connected.first(where: { $0.device == device }) else {
                throw CommandError.failed("设备连接已变化，请重新查找。")
            }
            do { try await hdc.disconnect(device) }
            catch {
                let result = await Self.harmonyScan(hdc, excluding: detached[.harmonyOS] ?? [])
                if !shuttingDown && !Task.isCancelled { reconcile(result, only: .harmonyOS) }
                throw error
            }
            // HDC.disconnect has already checked "list targets" after removal.
            // Avoid a second probe of every phone while closing this one row.
            monitor.disconnect()
            prune()
            if connected.isEmpty { deviceMessage = "已断开连接。" }
            return "已断开「\(displayName(for: device))」的 Wi-Fi 连接。"
        }
    }

    func restartADBAndReconnect(_ retry: WirelessRetry) async {
        guard wirelessRetry?.id == retry.id else { return }
        await performWireless("正在重启 ADB 并重新连接…", target: .restart(retry)) { adb in
            do {
                try await adb.restartWirelessServer()
                _ = try await adb.connect(address: retry.address)
            } catch {
                // Restarting can remove other transports even if the retry fails.
                await scan(discoverWireless: false)
                throw error
            }
            return try await confirmWireless(retry.address, hardware: retry.hardware)
        }
    }

    private func confirmWireless(_ address: String, hardware: String? = nil, paired: Bool = false) async throws -> String {
        let host = ADB.hostPart(address)
        suppressedHosts.remove(host)
        await scan(discoverWireless: false)
        let candidates = connected.filter { monitor in
            let device = monitor.device
            guard device.platform == .android, device.isWireless else { return false }
            if let hardware, let serial = device.hardwareSerial { return hardware == serial }
            return device.id == address || ADB.hostPart(device.id) == host
        }
        guard candidates.count == 1, let target = candidates.first else {
            if paired {
                throw CommandError.failed("配对成功，尚未确认连接。请填写手机无线调试主页上的连接地址。")
            }
            throw CommandError.failed("尚未确认目标设备，请核对连接地址后重新查找。")
        }
        if let active = otherRecording(on: target) { throw CommandError.failed(lockedMessage(for: active)) }
        suppressedHosts.remove(ADB.hostPart(target.device.id))
        select(target)
        return "已通过 Wi-Fi 连接 \(displayName(for: target.device))。如仍连接 USB 数据线，现在可以拔掉。"
    }

    func connectAndroidWireless(address: String) async {
        await performWireless("正在连接…", target: .address(address)) { adb in
            let normalized = ADB.normalizedConnectAddress(address)
            _ = try await adb.connect(address: normalized)
            return try await confirmWireless(normalized)
        }
    }

    func pairAndroidWireless(address: String, code: String) async {
        await performWireless("正在配对…", target: .address(address)) { adb in
            let digits = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard digits.range(of: #"^[0-9]{6}$"#, options: .regularExpression) != nil else {
                throw CommandError.failed("请输入 6 位数字配对码。")
            }
            _ = try await adb.pair(address: address, code: digits)
            let host = ADB.hostPart(address)
            suppressedHosts.remove(host)
            wirelessMessage = "配对成功，正在查找目标设备…"
            let found = try await adb.connectDiscoveredWireless(retries: 3, host: host)
            return try await confirmWireless(found.first ?? address, paired: true)
        }
    }

    // Only the affected platform needs verification. Unrelated transports may
    // still be recording, or take several seconds to answer a discovery probe.
    @discardableResult
    private func refreshAndroidAfterDisconnect() async -> Bool {
        let result = await Self.androidScan(adb: adb, discover: false, excluding: suppressedHosts,
                                            excludingUSB: detached[.android] ?? [])
        guard !shuttingDown, !Task.isCancelled else { return false }
        reconcile(result, only: .android)
        return result.androidComplete
    }

    func disconnectAndroidWireless(_ device: TestDevice) async {
        await performWireless("正在断开设备…", target: .disconnect(device)) { adb in
            guard devices.contains(device) else {
                throw CommandError.failed("设备连接已变化，请重新查找后再试。")
            }
            let hosts: Set<String>
            do {
                hosts = try await adb.disconnect(device)
            } catch {
                await refreshAndroidAfterDisconnect()
                throw error
            }
            guard await refreshAndroidAfterDisconnect(), !devices.contains(where: {
                $0.adbSessionID == device.adbSessionID && $0.sameAndroidWirelessDevice(as: device)
            }) else {
                throw CommandError.failed("无法确认已断开，请重新查找设备。")
            }
            suppressedHosts.formUnion(hosts)
            return "已断开「\(displayName(for: device))」的 Wi-Fi 连接。"
        }
    }

    func disconnectAllAndroidWireless() async {
        await performWireless("正在断开 XPinPerfTest 建立的无线连接…", target: .allAndroid) { adb in
            let before = devices.filter { $0.adbSessionID != nil }
            await adb.disconnectOwnedWireless()
            let androidScanSucceeded = await refreshAndroidAfterDisconnect()
            let remaining = devices.filter { $0.adbSessionID != nil }
            if androidScanSucceeded {
                for removed in before where !remaining.contains(removed) {
                    suppressedHosts.insert(ADB.hostPart(removed.id))
                }
            }
            guard androidScanSucceeded, remaining.isEmpty else {
                throw CommandError.failed("部分连接尚未确认断开，请重新查找设备。")
            }
            return "已断开 XPinPerfTest 建立的无线连接，共享 ADB 连接已保留。"
        }
    }
}
