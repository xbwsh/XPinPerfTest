import XPinCore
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
    @Published private(set) var selection: UUID? {
        didSet {
            guard oldValue != selection else { return }
            if let previous = monitors.first(where: { $0.id == oldValue }), previous.connection == .offline {
                previous.checkpoint()
            }
            guard let record = selected, record.unloaded != nil else { return }
            Task {
                do {
                    try await record.loadRecording()
                    if selected !== record { record.checkpoint() }
                    objectWillChange.send()
                } catch {
                    if selected === record { selection = nil }
                    notice = Notice(title: "记录读取失败", message: "原文件已保留。"+error.localizedDescription)
                }
            }
        }
    }

    private(set) var store: RecordingStore?
    private var warnedAboutStorage = false

    func enableRecovery(at directory: URL = RecordingStore.directory) {
        guard store == nil else { return }
        do {
            let storage = try RecordingStore(directory: directory)
            store = storage
            for header in try storage.headers() {
                let record = Monitor.restored(header)
                configure(record)
                monitors.append(record)
            }
            if !records.isEmpty { selection = records.first?.id }
        } catch { storageWarning(error.localizedDescription) }
    }

    func canKeepRecords() -> Bool {
        let retained = monitors.filter(\.hasRecording)
        guard !retained.isEmpty else { return true }
        guard let store, let saved = try? store.headers() else { return false }
        let headers = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        return retained.allSatisfy { monitor in
            guard let header = headers[monitor.recordID] else { return false }
            return monitor.matchesCheckpoint(header)
        }
    }

    private func storageWarning(_ reason: String) {
        guard !warnedAboutStorage else { return }
        warnedAboutStorage = true
        notice = Notice(title: "本地记录保存或读取失败", message: "请及时导出 Excel，并检查可用空间。"+reason)
    }

    var onMonitoringChange: (() -> Void)?

    private func configure(_ monitor: Monitor) {
        monitor.store = store
        monitor.shouldUnload = { [weak self] record in self?.selected !== record }
        monitor.onSaveFailure = { [weak self] reason in self?.storageWarning(reason) }
        monitor.onStateChange = { [weak self, weak monitor] in
            if let monitor { self?.touch(monitor) }
            self?.onMonitoringChange?()
            self?.objectWillChange.send()
        }
        monitor.onArchive = { [weak self] record in
            guard let self else { return }
            self.configure(record)
            self.monitors.append(record)
            record.checkpoint()
        }
    }
    @Published var notice: Notice?
    @Published private(set) var refreshing = false
    @Published private(set) var hasSearched = false
    private let disconnectedHint = "设备已断开。\n点击「查找设备」刷新列表。"
    @Published private(set) var deviceMessage = ""
    @Published private var wirelessTarget: WirelessTarget?
    var wirelessBusy: Bool { wirelessTarget != nil }
    @Published private(set) var wirelessPlatform: DevicePlatform = .android
    @Published private(set) var wirelessMessage = ""
    @Published private(set) var wirelessSuccess = false
    @Published private(set) var wirelessRetry: WirelessRetry?
    @Published private(set) var shuttingDown = false

    private var lastDiscovery: Scan?

    func diagnostics() -> ConnectionDiagnostics {
        var incomplete = Set<DevicePlatform>()
        if let scan = lastDiscovery {
            if !scan.androidComplete { incomplete.insert(.android) }
            if !scan.harmonyComplete { incomplete.insert(.harmonyOS) }
            if !scan.usbComplete || !scan.wifiComplete { incomplete.insert(.iPhone) }
        }
        return ConnectionDiagnostics(adb: adb?.executable, hdc: hdc?.executable, helper: ios?.executable,
                                     wireless: adb?.diagnosticServer, scanned: lastDiscovery?.devices,
                                     visible: devices, incomplete: incomplete)
    }

    private let adb: ADB?
    private var ios: IOSBridge?
    private var hdc: HDC?
    private var locateTools = false
    var hasHDC: Bool { hdc != nil }
    private let catalog: URL?
    private var scanning = false
    private var shutdownTask: Task<Void, Never>?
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
        loadHistory(.standard)
        enableRecovery()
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
        monitors.filter { !$0.running && $0.hasRecording }.sorted { $0.recordedAt > $1.recordedAt }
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
        guard monitors.contains(where: { $0 === monitor }) else { return }
        touch(monitor)
        guard selected !== monitor else { return }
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
        monitoring.first { $0.device.conflictsWithCapture(on: device) }.map(lockedMessage)
    }

    func otherRecording(on monitor: Monitor) -> Monitor? {
        monitoring.first { $0 !== monitor && $0.device.conflictsWithCapture(on: monitor.device) }
    }

    func start(_ monitor: Monitor) {
        guard !shuttingDown, !wirelessBusy, otherRecording(on: monitor) == nil,
              connected.contains(where: { $0 === monitor }) else { return }
        probeTask?.cancel()
        monitor.start()
    }

    func deleteRecord(_ monitor: Monitor, id: UUID) {
        guard monitor.recordID == id, !monitor.running, monitor.canReset,
              monitors.contains(where: { $0 === monitor }) else { return }
        reset(monitor)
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
        discoveryTasks.shutdown()
        probeTask?.cancel()
        stopAll()
        let task = Task.detached(priority: .userInitiated) { [adb, hdc, store] in
            store?.flush()
            async let android: Void = adb?.closeWirelessSession() ?? ()
            async let harmony: Void = hdc?.closeWirelessSession() ?? ()
            _ = await (android, harmony)
        }
        shutdownTask = task
        return task
    }

    private var sharedHistory: WirelessHistoryStore?
    private var connections = ConnectionHistory()

    private func syncHistory(importLegacy: Bool = false, adding: [WirelessPeer] = [], forgetting: Set<String> = []) {
        guard let store = sharedHistory else { return }
        do {
            let rows = try store.update(adding: importLegacy ? remembered : adding,
                                        forgetting: forgetting, importOnly: importLegacy)
            let paused = Set(remembered.filter(\.paused).map(\.id))
            let local = rows.map { peer in
                var copy = peer
                copy.paused = paused.contains(peer.id)
                return copy
            }
            if remembered != local { remembered = local }
            preferences?.set(true, forKey: "sharedHistoryImported")
        } catch { NSLog("历史设备同步失败 %@", error.localizedDescription) }
    }

    private var preferences: UserDefaults?
    @Published private(set) var remembered: [WirelessPeer] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(remembered) {
                preferences?.set(data, forKey: "wirelessPeers.v1")
            }
        }
    }
    @Published var idleMinutes = 10 {
        didSet { preferences?.set(idleMinutes, forKey: "wirelessIdleMinutes") }
    }
    private var lastUse: [UUID: TimeInterval] = [:]
    private var probeSchedule: [String: RetrySchedule] = [:]
    private var probeTask: Task<Void, Never>?
    var visibleHistory = Set<String>()

    func touch(_ monitor: Monitor, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard monitor.connection == .online, monitor.device.ownsWirelessLink else { return }
        lastUse[monitor.id] = now
    }

    func releaseIdle(now: TimeInterval = ProcessInfo.processInfo.systemUptime) async {
        guard idleMinutes > 0, !shuttingDown, !running, !scanning, !refreshing, !wirelessBusy else { return }
        for monitor in connected where monitor.device.ownsWirelessLink {
            guard !Task.isCancelled, !running, !shuttingDown, !scanning, !wirelessBusy, !refreshing else { return }
            guard monitor.connection == .online, !monitor.editing, !monitor.exporting,
                  !monitor.foregroundLoading, !monitor.loadingPackages, !monitor.refreshingLayers,
                  let since = lastUse[monitor.id], now - since >= Double(idleMinutes) * 60 else { continue }
            // Release at most one verified link per maintenance cycle.
            lastUse[monitor.id] = now
            await disconnect(monitor.device)
            return
        }
    }

    @Published private(set) var availability: [String: LinkAvailability] = [:]
    private var discoveredOnce = false

    func loadHistory(_ defaults: UserDefaults) {
        sharedHistory = nil
        preferences = defaults
        defaults.removeObject(forKey: "autoReconnect")
        if let minutes = defaults.object(forKey: "wirelessIdleMinutes") as? Int, [0, 5, 10, 15, 30, 60].contains(minutes) {
            idleMinutes = minutes
        }
        if let data = defaults.data(forKey: "wirelessPeers.v1"),
           let saved = try? JSONDecoder().decode([WirelessPeer].self, from: data) {
            remembered = saved
            for peer in saved where peer.paused {
                detached[peer.platform, default: []].insert(peer.address)
            }
        }
        if defaults === UserDefaults.standard {
            sharedHistory = WirelessHistoryStore()
            syncHistory(importLegacy: !defaults.bool(forKey: "sharedHistoryImported"))
        }
    }

    var offlinePeers: [WirelessPeer] {
        ConnectionHistory.offline(remembered, connected: devices)
    }

    var sidebarPeers: [WirelessPeer] {
        ConnectionHistory.sidebarPeers(remembered, displayed: monitors.filter { $0.connection != .offline }.map(\.device))
    }

    var sidebarMonitors: [Monitor] {
        // Keep one stable slot per phone without changing the underlying capture transports.
        var rows: [Monitor] = []
        func rank(_ item: Monitor) -> (Int, Int, Int, Int) {
            (item.running ? 1 : 0, item.connection == .online ? 1 : 0,
             item.id == selection ? 1 : 0, item.device.isWireless ? 1 : 0)
        }
        for monitor in monitors where monitor.connection != .offline {
            if let index = rows.firstIndex(where: { $0.device.samePhone(as: monitor.device) }) {
                if rank(monitor) > rank(rows[index]) { rows[index] = monitor }
            } else {
                rows.append(monitor)
            }
        }
        return rows
    }

    private func rememberConnections() {
        let paused = Set(remembered.filter(\.paused).map(\.id))
        let arrivals = connections.arrivals(devices).filter { !$0.address.isEmpty || !paused.contains($0.id) }
        guard !arrivals.isEmpty else { return }
        for peer in arrivals {
            availability[peer.id] = nil
            probeSchedule[peer.id] = nil
        }
        if sharedHistory != nil {
            for peer in arrivals {
                if let index = remembered.firstIndex(where: { $0.id == peer.id && $0.paused }) {
                    remembered[index].paused = false
                }
            }
            syncHistory(adding: arrivals)
        } else {
            remembered = ConnectionHistory.merging(arrivals, into: remembered)
        }
    }

    func forget(_ peer: WirelessPeer) {
        if sharedHistory != nil { syncHistory(forgetting: [peer.id]) }
        else { remembered.removeAll { $0.id == peer.id } }
        probeSchedule.removeValue(forKey: peer.id)
        availability.removeValue(forKey: peer.id)
    }

    private var detachedUSB: [String: String] = [:]

    private func markDetached(_ device: TestDevice) {
        guard let peer = WirelessPeer.verified(device),
              let index = remembered.firstIndex(where: { $0.id == peer.id }) else { return }
        if device.isWireless { remembered[index].paused = true }
        else { detachedUSB[peer.id] = device.id }
        availability[peer.id] = .detached
        _ = connections.arrivals(devices.filter { $0 != device })
    }

    func discoverAtLaunch() async {
        guard !discoveredOnce else { return }
        discoveredOnce = true
        await refreshDevices(includeDetached: false)
    }

    var linkProbe: @Sendable (String) async -> Bool = { await LinkProbe.reachable($0) }

    func checkHistory(now: TimeInterval = ProcessInfo.processInfo.systemUptime, force: Bool = false, only: String? = nil) async {
        guard probeTask == nil, !running, !shuttingDown, !wirelessBusy else { return }
        let offline = offlinePeers
        let peers = offline.enumerated().compactMap { index, peer -> WirelessPeer? in
            guard only.map({ $0 == peer.id }) ?? (index < 5 || visibleHistory.contains(peer.id)) else { return nil }
            guard force || now >= (probeSchedule[peer.id]?.next ?? 0) else { return nil }
            return peer
        }
        guard !peers.isEmpty else { return }
        let task = Task { await probeHistory(peers, now: now) }
        probeTask = task
        defer { probeTask = nil }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func probeHistory(_ peers: [WirelessPeer], now: TimeInterval) async {
        guard !running, !Task.isCancelled else { return }
        let services = peers.contains { $0.platform == .android } ? await adb?.historyServices() ?? "" : ""
        let probe = linkProbe
        var addresses: [String: [WirelessPeer]] = [:]
        let visible = (lastDiscovery?.devices ?? []) + devices
        for peer in peers where remembered.contains(peer) {
            guard !running, !wirelessBusy, !Task.isCancelled, !shuttingDown else { return }
            switch ConnectionHistory.probe(peer, services: services, visible: visible) {
            case .result(let state):
                availability[peer.id] = state
                probeSchedule[peer.id, default: RetrySchedule()].update(now: now, reachable: false)
            case .endpoint(let address):
                addresses[address, default: []].append(peer)
            }
        }
        let keys = Array(addresses.keys)
        for start in stride(from: 0, to: keys.count, by: 4) {
            guard !running, !wirelessBusy, !Task.isCancelled, !shuttingDown else { return }
            await withTaskGroup(of: (String, Bool).self) { group in
                for address in keys[start...].prefix(4) {
                    _ = group.addTaskUnlessCancelled { (address, await probe(address)) }
                }
                for await (address, reachable) in group {
                    guard !running, !wirelessBusy, !Task.isCancelled, !shuttingDown else { group.cancelAll(); return }
                    for peer in addresses[address] ?? [] where remembered.contains(peer) {
                        let status: LinkAvailability = reachable ? .reachable : .unavailable
                        if availability[peer.id] != status { availability[peer.id] = status }
                        probeSchedule[peer.id, default: RetrySchedule()].update(now: now, reachable: reachable)
                    }
                }
            }
        }
    }

    func historyAction(_ peer: WirelessPeer, action: HistoryAction) async {
        guard !refreshing, !wirelessBusy, !shuttingDown, offlinePeers.contains(peer) else { return }
        if action.requestsConnection {
            guard ConnectionHistory.status(peer, last: availability[peer.id], detached: false).action == action else { return }
            await reconnect(peer)
            return
        }
        if let usb = detachedUSB.removeValue(forKey: peer.id) { detached[peer.platform]?.remove(usb) }
        await refreshDevices(includeDetached: false, checking: peer)
        if offlinePeers.contains(peer), availability[peer.id] != .reachable, !shuttingDown {
            notice = Notice(title: "未连接「\(peer.name)」", message: peer.connectionGuide)
        }
    }

    private func canReconnect(_ peer: WirelessPeer) -> Bool {
        remembered.contains(peer) && !devices.contains { WirelessPeer($0)?.id == peer.id }
    }

    func reconnect(_ peer: WirelessPeer) async {
        guard !shuttingDown, !refreshing, !wirelessBusy, canReconnect(peer) else { return }
        availability[peer.id] = .connecting
        await performLink("正在重连…", target: .phone(peer.device)) {
            guard canReconnect(peer) else { throw CancellationError() }
            let device: TestDevice
            switch peer.platform {
            case .android:
                guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
                let usb = devices.first { $0.platform == .android && $0.transport == "USB" && $0.hardwareSerial == peer.serial }
                device = try await adb.resolveWireless(serial: peer.serial, usb: usb, stored: peer.address)
            case .harmonyOS:
                guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
                let key = try await hdc.reconnect(peer, known: devices)
                guard let verified = try await hdc.devices(only: key).first(where: {
                    $0.isWireless && $0.state == "device" && $0.hardwareSerial == peer.serial
                }) else {
                    throw CommandError.failed("未能再次确认 Harmony 设备，请解锁手机并确认无线调试授权。")
                }
                device = verified
            case .iPhone:
                guard let ios else { throw CommandError.failed("内置 iPhone 组件不可用，请检查安装。") }
                device = try await ios.reconnect(peer)
            }
            return try acceptWireless(device)
        }
        guard !shuttingDown else { return }
        if !wirelessSuccess {
            availability[peer.id] = .failed
            if peer.platform == .android { wirelessRetry = nil }
            notice = Notice(title: "无法重连「\(peer.name)」", message: wirelessMessage + "\n" + peer.connectionGuide)
        }
    }

    private func acceptWireless(_ device: TestDevice) throws -> String {
        guard !shuttingDown, device.isWireless, device.state == "device" else { throw CancellationError() }
        detached[device.platform]?.remove(device.id)
        reconcile(Scan(devices: [device]), only: device.platform, onlyAddress: device.id)
        guard let match = connected.first(where: { $0.device == device }) else {
            throw CommandError.failed("连接状态已变化，请重新查找设备。")
        }
        select(match)
        return "「\(displayName(for: device))」已连接 Wi-Fi。"
    }

    func watchDevices() async {
        while hasSearched && !shuttingDown && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(running ? 3 : 10)) }
            catch { return }
            await refreshDevices(userInitiated: false, includeDetached: false)
            await releaseIdle()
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

    func refreshDevices(userInitiated: Bool = true, includeDetached: Bool = true, checking peer: WirelessPeer? = nil) async {
        guard !shuttingDown else { return }
        if userInitiated {
            guard !refreshing, !wirelessBusy else { return }
            refreshing = true
            if includeDetached { detached.removeAll(); detachedUSB.removeAll() }
            if locateTools {
                if ios == nil { ios = IOSBridge.locate() }
                if hdc == nil { hdc = HDC.locate() }
            }
        } else if scanning || wirelessBusy {
            return
        }
        let discovery: DebugDiscovery = userInitiated && includeDetached ? .explicit : .automatic
        await scan(background: !userInitiated, checking: peer, discovery: discovery)
        if userInitiated { refreshing = false }
        if !running { await checkHistory(force: userInitiated, only: peer?.id) }
    }

    private let discoveryTasks = DiscoveryTasks()

    private func scan(background: Bool = false, checking peer: WirelessPeer? = nil, discovery: DebugDiscovery = .automatic) async {
        await discoveryTasks.run { await self.performScan(background: background, checking: peer, discovery: discovery) }
    }

    private func performScan(background: Bool, checking peer: WirelessPeer?, discovery: DebugDiscovery) async {
        while scanning, !shuttingDown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !shuttingDown, !Task.isCancelled else { return }
        scanning = true
        defer { scanning = false }
        syncHistory()
        let skipped = detached
        async let android = Self.androidScan(adb: adb, discovery: discovery,
                                            excludingUSB: skipped[.android] ?? [])
        // Keep per-session hints for a paired phone when usbmuxd drops its Wi-Fi row.
        let activeIDs = monitors.filter { !$0.isArchived && $0.device.platform == .iPhone }.map { $0.device.id }
        let pairedIDs = running ? [] : remembered.prefix(5).filter { $0.platform == .iPhone && !$0.paused && !$0.address.isEmpty }.map { $0.address }
        let known = activeIDs + (peer.map { $0.platform == .iPhone ? ["wifi:" + $0.serial] : [] } ?? pairedIDs)
        async let apple = Self.iosScan(ios, known: known, excluding: Array(skipped[.iPhone] ?? []))
        async let harmony = Self.harmonyScan(hdc, discovery: discovery, excluding: skipped[.harmonyOS] ?? [])
        let (a, i, h) = await (android, apple, harmony)
        guard !shuttingDown, !Task.isCancelled else { return }
        reconcile(Scan(devices: a.devices + i.devices + h.devices, issues: a.issues + i.issues + h.issues,
                       androidComplete: a.androidComplete, harmonyComplete: h.harmonyComplete, usbComplete: i.usbComplete,
                       wifiComplete: i.wifiComplete), background: background)
        guard background, a.androidComplete, !wirelessBusy, !refreshing, let adb else { return }
        let retries = monitors.compactMap { monitor -> WirelessRecovery? in
            guard monitor.connection == .checking, let link = monitor.recovery,
                  detached[.android]?.contains(link.address) != true,
                  link.shouldRetry(misses: monitor.misses, visible: a.devices) else { return nil }
            return link
        }
        // Only retry the missing private endpoints. Do not replace the scan
        // with an unverified connect response or delay other devices serially.
        await withTaskGroup(of: Void.self) { group in
            for link in retries { group.addTask { await adb.retry(link) } }
        }
    }

    nonisolated private static func harmonyScan(_ hdc: HDC?, discovery: DebugDiscovery, excluding skipped: Set<String>) async -> Scan {
        guard let hdc else { return Scan(harmonyComplete: false) }
        do {
            return Scan(devices: try await hdc.devices(excluding: skipped, discovery: discovery))
        } catch {
            return Scan(issues: ["Harmony · \(error.localizedDescription)"], harmonyComplete: false)
        }
    }

    nonisolated private static func androidScan(adb: ADB?, discovery: DebugDiscovery,
                                               excludingUSB: Set<String>) async -> Scan {
        guard let adb else { return Scan(issues: ["找不到 ADB"], androidComplete: false) }
        do {
            return Scan(devices: try await adb.devices(excludingUSB: excludingUSB, discovery: discovery))
        } catch {
            let devices = await adb.privateDevices()
            return Scan(devices: devices, issues: ["Android · \(error.localizedDescription)"], androidComplete: false)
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

    func reconcile(_ scan: Scan, background: Bool = false, only platform: DevicePlatform? = nil,
                   onlyAddress: String? = nil) {
        if onlyAddress == nil && (platform == nil || platform == .harmonyOS) { harmonyScanSucceeded = scan.harmonyComplete }
        if platform == nil && onlyAddress == nil { lastDiscovery = scan }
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
        let live = Dictionary(monitors.filter { $0.connection != .offline }.map {
            ("\($0.selectedPlatform.rawValue)/\($0.selectedDevice)", $0)
        }, uniquingKeysWith: { first, _ in first })
        for var device in online {
            let existing = live["\(device.platform.rawValue)/\(device.id)"]
            // Only carry identity over a continuous, pinned ADB transport.
            if device.platform == .android, device.hardwareSerial == nil, let old = existing?.device,
               let transport = device.transportID, transport == old.transportID,
               device.adbSessionID == old.adbSessionID, existing?.connection == .online {
                device.hardwareSerial = old.hardwareSerial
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
                if let link = existing.recovery, old.adbSessionID == device.adbSessionID,
                   old.transportID != device.transportID || existing.connection == .checking {
                    if link.accepts(device, session: device.adbSessionID, transport: device.transportID) {
                        existing.confirm(device, adb: adb)
                        matched.insert(existing.id)
                        continue
                    }
                    if !changedIdentity {
                        existing.missedScan(complete: scan.androidComplete, background: background)
                        matched.insert(existing.id)
                        continue
                    }
                }
                if !changedIdentity, old.transportID == device.transportID,
                   old.adbSessionID == device.adbSessionID {
                    existing.confirm(device, adb: adb)
                    matched.insert(existing.id)
                    continue
                }
                existing.disconnect()
            }
            let monitor = Monitor(device: device, adb: adb, ios: ios, hdc: hdc, catalog: catalog)
            configure(monitor)
            monitors.append(monitor)
            touch(monitor)
            matched.insert(monitor.id)
        }
        for monitor in monitors where !matched.contains(monitor.id) &&
            (platform == nil || monitor.selectedPlatform == platform) &&
            (onlyAddress == nil || monitor.selectedDevice == onlyAddress) {
            let device = monitor.device
            if device.transport == "USB", !monitor.running, scan.complete(for: device),
               let wifi = connected.first(where: {
                   matched.contains($0.id) && $0.device.isWireless && $0.selectedPlatform == device.platform &&
                   $0.device.samePhone(as: device) && (device.platform == .iPhone ||
                       (device.hardwareSerial != nil && device.hardwareSerial == $0.device.hardwareSerial))
               }) {
                if selected === monitor && !monitor.hasRecording { selection = wifi.id }
                monitor.disconnect()
            } else {
                monitor.missedScan(complete: scan.complete(for: device), background: background)
            }
        }
        prune()
        rememberConnections()
        if visible.contains(where: { $0.platform == .harmonyOS && $0.state == "unauthorized" }) {
            deviceMessage = "请解锁 Harmony 设备，允许此电脑进行 HDC 调试。"
        } else if visible.contains(where: { $0.state == "unauthorized" }) {
            deviceMessage = "请解锁设备，允许 USB 调试或信任此电脑。"
        } else if monitors.contains(where: { $0.connection == .checking }) {
            deviceMessage = scan.issues.joined(separator: "\n")
        } else if connected.isEmpty && detached.values.contains(where: { !$0.isEmpty }) {
            deviceMessage = disconnectedHint
        } else if connected.isEmpty {
            deviceMessage = (["未找到在线设备，请检查连接后重试。"] + scan.issues).joined(separator: "\n")
        } else {
            deviceMessage = ""
        }
    }

    private func prune() {
        let online = Set(monitors.lazy.filter { $0.connection != .offline }.map(\.id))
        lastUse = lastUse.filter { online.contains($0.key) }
        monitors.removeAll { $0.connection == .offline && !$0.hasRecording && !$0.running }
        if selected == nil {
            selection = monitoring.first?.id ?? connected.first?.id ?? records.first?.id
        }
    }

    private enum WirelessTarget {
        case phone(TestDevice)
        case disconnect(TestDevice)
        case address(String, DevicePlatform = .android)
        case restart(WirelessRetry)

        var platform: DevicePlatform {
            switch self {
            case .phone(let device), .disconnect(let device): device.platform
            case .address(_, let platform): platform
            case .restart: .android
            }
        }

        var hardware: String? {
            switch self {
            case .phone(let device), .disconnect(let device): device.hardwareSerial
            case .restart(let retry): retry.hardware
            case .address: nil
            }
        }
    }

    func isDisconnecting(_ device: TestDevice) -> Bool {
        switch wirelessTarget {
        case .disconnect(let target):
            return target.platform == device.platform && target.id == device.id &&
                target.adbSessionID == device.adbSessionID && target.transportID == device.transportID
        default:
            return false
        }
    }

    private func lockedRecording(for target: WirelessTarget) -> Monitor? {
        switch target {
        case .phone(let device), .disconnect(let device):
            return monitoring.first { $0.device.conflictsWithCapture(on: device) }
        case .address(let address, let platform):
            // Even if the USB row is recording, an existing Wi-Fi row can
            // identify the same phone before we ask ADB or HDC to connect.
            let host = ADB.hostPart(address)
            let matches = monitors.filter {
                $0.connection != .offline && $0.device.platform == platform && $0.device.isWireless
                    && (platform == .android ? ADB.hostPart($0.device.id) == host : $0.device.id == address)
            }
            return monitoring.first { active in matches.contains { active.device.conflictsWithCapture(on: $0.device) } }
        case .restart:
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
        probeTask?.cancel()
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

    @discardableResult
    func enableWireless(from source: TestDevice, allowPortRestart: Bool = false) async -> Bool {
        var needsConfirmation = false
        await performLink("正在核对手机并连接 Wi-Fi…", target: .phone(source)) {
            guard source.transport == "USB", devices.contains(source) else {
                throw CommandError.failed("USB 连接已变化，请重新查找设备。")
            }
            let existing = devices.first { $0.isWireless && $0.samePhone(as: source) }
            switch source.platform {
            case .harmonyOS:
                guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
                let key: String
                do {
                    key = try await hdc.enableWireless(from: source, existing: existing, allowPortRestart: allowPortRestart)
                } catch is WirelessPortClosed {
                    needsConfirmation = true
                    throw WirelessPortClosed()
                }
                return try await confirmHarmonyWireless(key, hardware: source.hardwareSerial)
            case .android:
                guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
                guard let serial = source.hardwareSerial else {
                    throw CommandError.failed("未能确认 Android 手机身份，请先通过 USB 授权并重新查找。")
                }
                if let existing { return try acceptWireless(existing) }
                do {
                    let wifi = try await adb.resolveWireless(serial: serial, usb: source, stored: nil)
                    return try acceptWireless(wifi)
                } catch is ADB.PortClosed {
                    guard allowPortRestart else {
                        needsConfirmation = true
                        throw ADB.PortClosed()
                    }
                    guard !shuttingDown, devices.contains(source) else { throw CancellationError() }
                    return try acceptWireless(await adb.openConfirmedPort(source, serial: serial))
                }
            case .iPhone:
                throw CommandError.failed("请通过 Finder 为 iPhone 启用 Wi-Fi 连接。")
            }
        }
        return needsConfirmation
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
        await scan()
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
                markDetached(device)
                detached[device.platform, default: []].insert(device.id)
                monitor.disconnect()
                prune()
                if connected.isEmpty { deviceMessage = disconnectedHint }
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
                let result = await Self.harmonyScan(hdc, discovery: .existingOnly, excluding: detached[.harmonyOS] ?? [])
                if !shuttingDown && !Task.isCancelled { reconcile(result, only: .harmonyOS) }
                throw error
            }
            markDetached(device)
            // HDC.disconnect has already checked "list targets" after removal.
            // Avoid a second probe of every phone while closing this one row.
            monitor.disconnect()
            prune()
            if connected.isEmpty { deviceMessage = disconnectedHint }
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
                await scan()
                throw error
            }
            return try await confirmWireless(retry.address, hardware: retry.hardware)
        }
    }

    private func confirmWireless(_ address: String, hardware: String? = nil, paired: Bool = false) async throws -> String {
        let host = ADB.hostPart(address)
        detached[.android]?.remove(address)
        await scan()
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
            wirelessMessage = "配对成功，正在查找目标设备…"
            let found = try await adb.connectDiscoveredWireless(retries: 3, host: host)
            return try await confirmWireless(found.first ?? address, paired: true)
        }
    }

    // Only the affected platform needs verification. Unrelated transports may
    // still be recording, or take several seconds to answer a discovery probe.
    @discardableResult
    private func refreshAndroidAfterDisconnect() async -> Bool {
        let result = await Self.androidScan(adb: adb, discovery: .existingOnly,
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
            do {
                _ = try await adb.disconnect(device)
            } catch {
                await refreshAndroidAfterDisconnect()
                throw error
            }
            guard await refreshAndroidAfterDisconnect(), !devices.contains(where: {
                $0.adbSessionID == device.adbSessionID && $0.sameAndroidWirelessDevice(as: device)
            }) else {
                throw CommandError.failed("无法确认已断开，请重新查找设备。")
            }
            markDetached(device)
            return "已断开「\(displayName(for: device))」的 Wi-Fi 连接。"
        }
    }
}
