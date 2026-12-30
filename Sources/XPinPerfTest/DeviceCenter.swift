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

    private var harmonyIcons = HarmonyAppIcons()

    private func configure(_ monitor: Monitor) {
        monitor.store = store
        if monitor.selectedPlatform == .harmonyOS {
            monitor.harmonyIcons = harmonyIcons
            if let source = monitors.first(where: {
                $0.connection == .online && !$0.isArchived && !$0.packages.isEmpty &&
                $0.device.samePhone(as: monitor.device)
            }) {
                monitor.reuseHarmonyPackages(from: source)
            }
        } else {
            let platform = monitor.selectedPlatform
            monitor.onAppArtwork = { [weak self] apps in
                guard let self, self.harmonyIcons.remember(apps, from: platform) else { return }
                for target in self.monitors where target.selectedPlatform == .harmonyOS {
                    target.harmonyIcons = self.harmonyIcons
                }
            }
        }
        monitor.shouldUnload = { [weak self] record in self?.selected !== record }
        monitor.onSaveFailure = { [weak self] reason in self?.storageWarning(reason) }
        monitor.onStateChange = { [weak self] in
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
                                     visible: sidebarMonitors.map(\.device) + discoveredDevices, incomplete: incomplete,
                                     directADB: adb?.usesSharedHost == true)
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
        if device.state == "offline" { return device.name }
        let title = device.modelName
        guard let numbers = modelNumbers[title], numbers.count > 1,
              let number = numbers[device.physicalID] else { return title }
        return "\(title) #\(number)"
    }

    func displayLabel(for device: TestDevice) -> String {
        displayName(for: device) + device.label.dropFirst(device.name.count)
    }

    // The shared camera layout can have different selections on each phone.
    // Use the same physical phone and model numbering rules as the sidebar.
    func otherThermalDevices(for current: Monitor) -> [(name: String, session: ThermalSession)] {
        sidebarMonitors.compactMap { monitor in
            guard !monitor.device.samePhone(as: current.device), monitor.thermal.enabled else { return nil }
            return (displayName(for: monitor.device), monitor.thermal)
        }
    }

    func select(_ monitor: Monitor) {
        guard monitors.contains(where: { $0 === monitor }) else { return }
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

    // Both the sidebar and the session see this status. Passive HDC listings
    // can confirm a loss before the slower, cross-platform scan completes.
    func harmonyLinkIssue(for monitor: Monitor) -> (label: String, message: String)? {
        guard monitor.selectedPlatform == .harmonyOS, monitor.connection != .offline else { return nil }
        let link = monitor.device.isWireless ? "Wi-Fi" : "USB"
        if !monitor.running && missingLinks.contains(monitor.device) {
            return ("离线", "HDC 已报告 \(link) 离线，请检查连接后重新查找。")
        }
        if monitor.connection == .checking {
            if monitor.harmonyUnresponsive {
                return ("未响应", "HDC \(link) 通道未响应，正在重试。请检查手机的 \(link) 连接。")
            }
            if monitor.misses > 0 {
                return ("核对连接", "HDC 未找到这台设备，正在复查 \(link) 连接。")
            }
            return ("检查失败", "暂时无法读取 HDC 设备列表，正在重试。")
        }
        if monitor.awaitingHarmonyIdentity {
            return ("核对身份", "正在确认 Harmony 设备身份，请解锁手机并确认调试授权。")
        }
        if !monitor.running && checkingLinks.contains(monitor.device) {
            return ("核对连接", "正在复查这台设备的 \(link) 连接。")
        }
        return nil
    }

    func startBlocker(for monitor: Monitor) -> String? {
        if let issue = harmonyLinkIssue(for: monitor) { return issue.message }
        if monitor.choosingForeground { return "正在识别前台应用，请稍候。" }
        if wirelessBusy { return "正在连接设备，请稍候。" }
        if let active = otherRecording(on: monitor) { return lockedMessage(for: active) }
        guard monitor.canStart else {
            if monitor.connection != .online { return "请等待设备连接后再开始采集。" }
            if !monitor.validPackage { return "请先返回性能页选择待测应用。" }
            return "设备暂时无法开始采集，请在性能页检查设备状态。"
        }
        return nil
    }

    func start(_ monitor: Monitor) {
        guard !shuttingDown, !wirelessBusy, otherRecording(on: monitor) == nil, harmonyLinkIssue(for: monitor) == nil,
              connected.contains(where: { $0 === monitor }) else { return }
        probeTask?.cancel()
        monitor.start(thermalDeviceName: displayName(for: monitor.device))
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
        localLinks.publish([])
        discoveryTasks.shutdown()
        probeTask?.cancel()
        stopAll()
        for monitor in monitors { monitor.releaseTransport() }
        let task = Task.detached(priority: .userInitiated) { [adb, hdc, store] in
            store?.flush()
            async let android: Void = adb?.closeWirelessSession() ?? ()
            async let harmony: Void = hdc?.closeWirelessSession() ?? ()
            _ = await (android, harmony)
        }
        shutdownTask = task
        return task
    }

    @Published private(set) var localLinks = LocalConnections(.performance)
    @Published private(set) var missingLinks = Set<TestDevice>()
    @Published private(set) var checkingLinks = Set<TestDevice>()
    @Published private var listedPeers = Set<String>()

    var sharedCandidates: [WirelessPeer] {
        localLinks.candidates(remembered, excluding: monitors.filter { $0.connection != .offline }.map(\.device))
    }

    var discoveredDevices: [TestDevice] {
        let peers = sharedCandidates
        let rows = pendingDevices.filter { row in
            !missingLinks.contains(row) && localLinks.candidate(row, in: peers) == nil
        }
        let active = monitors.filter { $0.connection != .offline }.map(\.device)
        return ConnectionHistory.sidebarCandidates(rows + peers.map { $0.device }, active: active, history: remembered)
    }

    // A search can add connection choices to a saved card, never a second card.
    // USB-only history counts too. An IP or a matching model is not an identity.
    struct SidebarDiscovery {
        var newDevices: [TestDevice] = []
        var known: [String: TestDevice] = [:]
    }

    var sidebarDiscovery: SidebarDiscovery {
        let ids = Set(remembered.map(\.id))
        var results = SidebarDiscovery()
        for row in discoveredDevices {
            if let id = ConnectionHistory.sidebarIdentity(row), ids.contains(id) {
                results.known[id] = row
            } else {
                results.newDevices.append(row)
            }
        }
        return results
    }

    var sidebarPending: [TestDevice] { sidebarDiscovery.newDevices }

    func pendingUSB(for device: TestDevice) -> TestDevice? {
        pendingDevices.first {
            !$0.isWireless && !missingLinks.contains($0) && ($0 == device || $0.samePhone(as: device))
        }
    }

    func harmonyUSB(for peer: WirelessPeer) -> TestDevice? {
        guard peer.platform == .harmonyOS, !peer.address.isEmpty,
              let usb = pendingUSB(for: peer.device), usb.state == "device",
              usb.hardwareSerial == peer.serial, !checkingLinks.contains(usb) else { return nil }
        return usb
    }

    func watchLocalLinks() async {
        // Keep cross-app presence alive even when a platform probe exceeds the heartbeat TTL.
        let heartbeat = Task { @MainActor in
            while !self.shuttingDown && !Task.isCancelled {
                let next = self.localLinks.refreshed()
                if next != self.localLinks { self.localLinks = next }
                let current = self.monitors.filter { $0.connection != .offline }.map(\.device)
                self.localLinks.publish(current.compactMap { row in
                    guard !self.missingLinks.contains(row) else { return nil }
                    return LocalConnections.Entry(row, testing: self.monitoring.contains { $0.device == row })
                })
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        defer { heartbeat.cancel() }
        var watch = TransportWatch<TestDevice>()
        while !shuttingDown && !Task.isCancelled {
            syncHistory()
            let now = ProcessInfo.processInfo.systemUptime
            for (id, state) in availability where state == .reachable && now >= (probeSchedule[id]?.next ?? 0) {
                // Expiration is not a failed search. Hide the stale probe result.
                availability[id] = nil
            }
            let selected = monitors.filter { $0.connection != .offline }.map(\.device)
            let watched = selected + pendingDevices.filter { $0.state == "device" }
            // ADB's passive listing has transport IDs but no hardware serials.
            // Still watch known transports for loss, never promote a saved IP.
            let passiveHistory = remembered.filter { $0.platform != .android }
            await watch.pollSnapshot(watched, history: passiveHistory) { platform in
                switch platform {
                case .android: return .init(try await adb?.listedTransports() ?? [])
                case .harmonyOS: return .init(try await hdc?.targets(discovery: .existingOnly) ?? [])
                case .iPhone:
                    // A selected Bonjour endpoint can be absent from usbmuxd.
                    let known = selected.filter { $0.platform == .iPhone && $0.isWireless }.map(\.id)
                    guard let scan = try await ios?.devices(knownUDIDs: known, inspect: []) else { return .init([]) }
                    return .init(scan.devices, usbComplete: scan.usbComplete, wifiComplete: scan.wifiComplete)
                }
            }
            guard !shuttingDown, !Task.isCancelled else { return }
            let missing = watch.missing
            if listedPeers != watch.reachable { listedPeers = watch.reachable }
            if checkingLinks != watch.checking { checkingLinks = watch.checking }
            if missingLinks != missing { missingLinks = missing }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    private var searchStarted = Date.distantPast
    private func removeForgottenRows() {
        guard let store = sharedHistory else { return }
        let stale = pendingDevices.filter { store.forgotten($0, since: searchStarted) }
        guard !stale.isEmpty else { return }
        pendingDevices.removeAll { stale.contains($0) }
        for row in stale where row.isWireless && (row.hdcOwned == true || row.adbSessionID != nil) {
            guard let lease = store.cleanupLease(row, since: searchStarted) else { continue }
            Task { [hdc, adb] in
                defer { withExtendedLifetime(lease) {} }
                if row.hdcOwned == true { try? await hdc?.disconnect(row) }
                else { await adb?.releaseForgotten(row) }
            }
        }
    }

    private var sharedHistory: WirelessHistoryStore?
    private var connections = ConnectionHistory()

    @discardableResult private func syncHistory(importLegacy: Bool = false, adding: [WirelessPeer] = [], forgetting: Set<String> = []) -> Bool {
        guard let store = sharedHistory else { return false }
        do {
            let rows = try store.update(adding: importLegacy ? remembered : adding,
                                        forgetting: forgetting, importOnly: importLegacy)
            let paused = Set(remembered.filter(\.paused).map(\.id))
            let local = rows.map { peer in
                var copy = peer
                copy.paused = paused.contains(peer.id)
                return copy
            }
            if remembered != local {
                invalidateMovedAddresses(local)
                remembered = local
            }
            removeForgottenRows()
            preferences?.set(true, forKey: "sharedHistoryImported")
        } catch {
            if !forgetting.isEmpty { notice = Notice(title: "无法忘记设备", message: error.localizedDescription) }
            else { NSLog("历史设备同步失败 %@", error.localizedDescription) }
            return false
        }
        return true
    }

    private func invalidateMovedAddresses(_ rows: [WirelessPeer]) {
        for peer in rows where peer.platform != .iPhone &&
            remembered.contains(where: { $0.id == peer.id && $0.address != peer.address }) {
            availability[peer.id] = nil
            probeSchedule[peer.id] = nil
            listedPeers.remove(peer.id)
        }
    }

    private func refreshHarmonyAddresses(_ rows: [TestDevice], baseline: [WirelessPeer]) {
        if let sharedHistory {
            do { try sharedHistory.refreshHarmony(from: rows, baseline: baseline) }
            catch { NSLog("鸿蒙无线地址同步失败 %@", error.localizedDescription) }
            syncHistory()
        } else {
            let updated = ConnectionHistory.refreshingHarmony(remembered, from: rows, baseline: baseline)
            if updated != remembered {
                invalidateMovedAddresses(updated)
                remembered = updated
            }
        }
    }

    private var preferences: UserDefaults?
    // Connection history is shared with ChargeTest. Startup and recency belong to this app.
    private enum WiFiPreference {
        static let last = "lastWirelessPeerID"
        static let automatic = "automaticWirelessPeerID"
        static let enabledAt = "automaticWirelessEnabledAt"
        static let tipShown = "wirelessReconnectTipShown"
    }
    @Published private(set) var automaticPeerID: String?
    @Published private var lastWirelessPeerID: String?
    @Published private(set) var reconnectErrors: [String: String] = [:]
    @Published private(set) var showReconnectTip = false
    private var checkedStartup = false

    @Published private(set) var remembered: [WirelessPeer] = [] {
        didSet {
            let stale = ConnectionHistory.forgottenListings(pendingDevices, previous: oldValue, current: remembered)
            if !stale.isEmpty { pendingDevices.removeAll { stale.contains($0) } }
            let removed = Set(oldValue.map(\.id)).subtracting(remembered.map(\.id))
            for id in removed {
                reconnectErrors[id] = nil
                availability[id] = nil
                probeSchedule[id] = nil
            }
            validateWirelessChoices()
            if let data = try? JSONEncoder().encode(remembered) {
                preferences?.set(data, forKey: "wirelessPeers.v1")
            }
        }
    }
    private var probeSchedule: [String: RetrySchedule] = [:]
    private var probeTask: Task<Void, Never>?
    var visibleHistory = Set<String>()

    @Published private(set) var availability: [String: LinkAvailability] = [:]
    @Published private(set) var pendingDevices: [TestDevice] = []

    func loadHistory(_ defaults: UserDefaults, sharedStore: WirelessHistoryStore? = nil) {
        sharedHistory = nil
        preferences = defaults
        defaults.removeObject(forKey: "autoReconnect")
        defaults.removeObject(forKey: "wirelessIdleMinutes")
        if let data = defaults.data(forKey: "wirelessPeers.v1"),
           let saved = try? JSONDecoder().decode([WirelessPeer].self, from: data) {
            remembered = saved
            for peer in saved where peer.paused {
                detached[peer.platform, default: []].insert(peer.address)
            }
        }
        if let store = sharedStore ?? (defaults === UserDefaults.standard ? WirelessHistoryStore() : nil) {
            sharedHistory = store
            syncHistory(importLegacy: !defaults.bool(forKey: "sharedHistoryImported"))
        }
        lastWirelessPeerID = defaults.string(forKey: WiFiPreference.last)
        automaticPeerID = defaults.string(forKey: WiFiPreference.automatic)
        validateWirelessChoices()
    }

    func wirelessHistory(for device: TestDevice) -> WirelessPeer? {
        guard let id = ConnectionHistory.sidebarIdentity(device) else { return nil }
        return remembered.first { $0.id == id && !$0.address.isEmpty }
    }

    private func validateWirelessChoices() {
        if let id = lastWirelessPeerID, !remembered.contains(where: { $0.id == id && !$0.address.isEmpty }) {
            lastWirelessPeerID = nil
            preferences?.removeObject(forKey: WiFiPreference.last)
        }
        guard let id = automaticPeerID else { return }
        // A forget and re-add in the other app while we were closed revokes the old opt-in.
        guard let peer = remembered.first(where: { $0.id == id && !$0.address.isEmpty }) else {
            clearAutomaticReconnect()
            return
        }
        if let sharedHistory {
            guard let since = preferences?.object(forKey: WiFiPreference.enabledAt) as? Date,
                  !sharedHistory.forgotten(peer.device, since: since) else {
                clearAutomaticReconnect()
                return
            }
        }
    }

    private func clearAutomaticReconnect() {
        automaticPeerID = nil
        preferences?.removeObject(forKey: WiFiPreference.automatic)
        preferences?.removeObject(forKey: WiFiPreference.enabledAt)
    }

    func setAutomaticReconnect(_ enabled: Bool, for peer: WirelessPeer) {
        guard !shuttingDown else { return }
        if enabled {
            guard let index = remembered.firstIndex(where: { $0.id == peer.id && !$0.address.isEmpty }) else { return }
            preferences?.set(Date(), forKey: WiFiPreference.enabledAt)
            preferences?.set(peer.id, forKey: WiFiPreference.automatic)
            automaticPeerID = peer.id
            if remembered[index].paused { remembered[index].paused = false }
        } else if automaticPeerID == peer.id {
            clearAutomaticReconnect()
        }
    }

    var offlinePeers: [WirelessPeer] {
        ConnectionHistory.offline(remembered, connected: devices)
    }

    var sidebarPeers: [WirelessPeer] {
        let active = monitors.filter { $0.connection != .offline }.map(\.device)
        let available = ConnectionHistory.sidebarPeers(remembered, displayed: active)
        var peers = available.filter { !$0.address.isEmpty } + available.filter { $0.address.isEmpty }
        // Keep the opted-in phone within the five shortcuts even after another app added devices.
        for id in [automaticPeerID, lastWirelessPeerID].compactMap({ $0 }) {
            if let index = peers.firstIndex(where: { $0.id == id }), index != 0 {
                let recent = peers.remove(at: index)
                peers.insert(recent, at: 0)
            }
        }
        return peers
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
            reconnectErrors[peer.id] = nil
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
        if let wireless = arrivals.first(where: { !$0.address.isEmpty }),
           remembered.contains(where: { $0.id == wireless.id && !$0.address.isEmpty }) {
            lastWirelessPeerID = wireless.id
            preferences?.set(wireless.id, forKey: WiFiPreference.last)
        }
    }

    func forget(_ peer: WirelessPeer) {
        guard !monitors.contains(where: {
            ($0.connection != .offline || $0.running) && ConnectionHistory.sidebarIdentity($0.device) == peer.id
        }) else {
            notice = Notice(title: "无法忘记设备", message: "请先结束测试并断开这台设备。")
            return
        }
        if sharedHistory != nil { guard syncHistory(forgetting: [peer.id]) else { return } }
        else { remembered.removeAll { $0.id == peer.id } }
        pendingDevices.removeAll { ConnectionHistory.sidebarIdentity($0) == peer.id }
        probeSchedule.removeValue(forKey: peer.id)
        availability.removeValue(forKey: peer.id)
    }

    private var detachedUSB: [String: String] = [:]

    private func markDetached(_ device: TestDevice) {
        if device.platform == .iPhone {
            // Discard the old search's alternate route, never an attached monitor.
            pendingDevices.removeAll { $0.samePhone(as: device) }
        }
        guard let peer = WirelessPeer.verified(device),
              let index = remembered.firstIndex(where: { $0.id == peer.id }) else { return }
        let stillOnWiFi = devices.contains { $0.isWireless && $0.samePhone(as: device) }
        if device.isWireless || (automaticPeerID == peer.id && !stillOnWiFi) {
            remembered[index].paused = true
        }
        showReconnectTip = false
        if !device.isWireless { detachedUSB[peer.id] = device.id }
        availability[peer.id] = .detached
        _ = connections.arrivals(devices.filter { $0 != device })
    }

    func discoverAtLaunch() async {
        guard !checkedStartup, !shuttingDown, !Task.isCancelled else { return }
        checkedStartup = true
        guard sharedHistory == nil || syncHistory() else { return }
        validateWirelessChoices()
        guard let peer = remembered.first(where: { $0.id == automaticPeerID }),
              !hasSearched, canAutoReconnect(peer) else { return }
        await reconnect(peer, automatic: true)
    }

    private func canAutoReconnect(_ peer: WirelessPeer) -> Bool {
        peer.id == automaticPeerID && !peer.paused && !peer.address.isEmpty && !running &&
            !localLinks.refreshed().isTesting(peer) && CapturePresence.shared.kinds(for: peer.device.physicalID).isEmpty
    }

    var linkProbe: @Sendable (String) async -> Bool = { await LinkProbe.reachable($0) }

    // A new listing supersedes the passive watch. A previous disconnect still
    // pauses startup, even when the original phone is visible again.
    private func updateWirelessSearch(_ scan: Scan) {
        missingLinks.subtract(pendingDevices)
        checkingLinks.subtract(pendingDevices)
        listedPeers.removeAll()
        let shared = sharedCandidates.filter { $0.platform != .android }
        let found = Set(pendingDevices.compactMap { WirelessPeer($0)?.id }).union(shared.map(\.id))
        let denied = Set(scan.devices.filter { $0.state == "unauthorized" }.compactMap { ConnectionHistory.sidebarIdentity($0) })
        var results = availability
        for peer in remembered {
            if found.contains(peer.id) {
                results[peer.id] = nil
                probeSchedule[peer.id] = nil
                if reconnectErrors[peer.id] != nil { reconnectErrors[peer.id] = nil }
            } else if denied.contains(peer.id) {
                results[peer.id] = .authorization
            } else if peer.platform == .android, results[peer.id] == .reachable || results[peer.id] == .checking {
                // A new search supersedes the previous advertisement, even if
                // probing is skipped during capture or cancelled by the user.
                results[peer.id] = .unknown
                probeSchedule[peer.id] = nil
            } else if peer.platform == .iPhone && !peer.address.isEmpty {
                // iPhone uses a listed UDID, not a stored IP address.
                results[peer.id] = scan.wifiComplete ? .unavailable : .waiting
            } else if results[peer.id] == .authorization {
                results[peer.id] = nil
            }
        }
        if results != availability { availability = results }
    }

    func checkHistory(now: TimeInterval = ProcessInfo.processInfo.systemUptime, force: Bool = false, only: String? = nil) async {
        // The browser can become visible while a manual search is still probing.
        await probeTask?.value
        guard probeTask == nil, !refreshing, !running, !shuttingDown, !wirelessBusy, !Task.isCancelled else { return }
        // Match the actual shortcuts, including pinned phones and visible search results.
        let known = sidebarDiscovery.known
        let peers = sidebarPeers.enumerated().compactMap { index, peer -> WirelessPeer? in
            let row = known[peer.id]
            guard only.map({ $0 == peer.id }) ?? (index < 5 || row != nil || visibleHistory.contains(peer.id)),
                  peer.platform != .iPhone, !peer.address.isEmpty,
                  discoveredWirelessRow(for: peer, pending: row) == nil,
                  availability[peer.id] != .authorization, availabilityFor(peer) != .unverified else { return nil }
            guard force || now >= (probeSchedule[peer.id]?.next ?? 0) else { return nil }
            return peer
        }
        guard !peers.isEmpty else { return }
        let task = Task {
            defer { probeTask = nil }
            await probeHistory(peers, now: now)
        }
        probeTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func probeHistory(_ peers: [WirelessPeer], now: TimeInterval) async {
        guard !running, !Task.isCancelled else { return }
        let previous = availability
        var checking = previous
        for peer in peers { checking[peer.id] = .checking }
        availability = checking
        defer {
            // An explicit connection or a new search may interrupt a batch.
            for peer in peers where availability[peer.id] == .checking { availability[peer.id] = previous[peer.id] }
        }
        let services = peers.contains { $0.platform == .android } ? await adb?.historyServices() ?? "" : ""
        let probe = linkProbe
        var addresses: [String: [WirelessPeer]] = [:]
        // An offline ADB entry contradicts a cached broadcast at that address,
        // but cannot establish that a different handset now owns the address.
        let rows = (lastDiscovery?.devices ?? []) + devices
        let offlineADB = Set(rows.filter { $0.platform == .android && $0.isWireless && $0.state == "offline" })
        let visible = rows.filter { !offlineADB.contains($0) }
        for peer in peers where remembered.contains(peer) {
            guard !running, !wirelessBusy, !Task.isCancelled, !shuttingDown else { return }
            switch ConnectionHistory.probe(peer, services: services, visible: visible) {
            case .endpoint(let address):
                // A saved address can be reassigned, or answered by a proxy.
                // Match each Android phone before grouping probes by endpoint.
                if peer.platform != .android || (!offlineADB.contains { $0.id == address } &&
                    WirelessPeer.advertisedAddress(serial: peer.serial, services: services, stored: peer.address) == address) {
                    addresses[address, default: []].append(peer)
                    continue
                }
                availability[peer.id] = .unknown
            case .result(let state):
                availability[peer.id] = state
            }
            probeSchedule[peer.id, default: RetrySchedule()].update(now: now, reachable: false)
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

    func availabilityFor(_ peer: WirelessPeer) -> LinkAvailability {
        if availability[peer.id] != .connecting, verifiedWirelessRow(for: peer) != nil {
            return peer.paused ? .detached : .reachable
        }
        return ConnectionHistory.sidebarStatus(peer, last: availability[peer.id], listed: listedPeers.contains(peer.id),
                                               detached: false, visible: pendingDevices.filter { !missingLinks.contains($0) } + devices)
    }

    func historyAction(_ peer: WirelessPeer, action: HistoryAction) async {
        guard !refreshing, !wirelessBusy, !shuttingDown,
              let peer = offlinePeers.first(where: { $0.id == peer.id }) else { return }
        if action.requestsConnection {
            await reconnect(peer)
            return
        }
        reconnectErrors[peer.id] = nil
        if let usb = detachedUSB.removeValue(forKey: peer.id) { detached[peer.platform]?.remove(usb) }
        await refreshDevices(checking: peer)
        if sidebarPeers.contains(where: { $0.id == peer.id }), sidebarDiscovery.known[peer.id] == nil,
           availability[peer.id] != .reachable, !shuttingDown {
            reconnectErrors[peer.id] = availabilityFor(peer) == .changed
                ? "地址已由其他设备使用，请检查手机地址。" : "未找到设备，请检查同一网络和无线调试。"
        }
    }

    private func canReconnect(_ peer: WirelessPeer) -> Bool {
        remembered.contains { $0.id == peer.id } && !monitors.contains {
            $0.connection != .offline && $0.device.isWireless && ConnectionHistory.sidebarIdentity($0.device) == peer.id
        }
    }

    func reconnect(_ peer: WirelessPeer, automatic: Bool = false) async {
        guard !shuttingDown, !refreshing, !wirelessBusy, canReconnect(peer), !Task.isCancelled else { return }
        availability[peer.id] = .connecting
        reconnectErrors[peer.id] = nil
        await performLink("正在重连…", target: .phone(peer.device), expected: peer) {
            guard let current = remembered.first(where: { $0.id == peer.id }),
                  !automatic || canAutoReconnect(current) else { throw CancellationError() }
            let device = try await resolveWirelessPeer(current)
            try Task.checkCancellation()
            guard canReconnect(current), !automatic || canAutoReconnect(current) else { throw CancellationError() }
            guard WirelessPeer.verified(device)?.id == current.id else {
                throw CommandError.failed("设备身份不符，请重新查找设备。")
            }
            let result = try acceptWireless(device, selectOnSuccess: !automatic)
            pendingDevices.removeAll { !$0.isWireless && ConnectionHistory.sidebarIdentity($0) == current.id }
            return result
        }
        guard !wirelessSuccess else { return }
        if peer.platform == .android { wirelessRetry = nil }
        guard !shuttingDown, !Task.isCancelled, canReconnect(peer), !automatic || canAutoReconnect(peer) else {
            availability[peer.id] = nil
            return
        }
        availability[peer.id] = .failed
        reconnectErrors[peer.id] = wirelessMessage
        if !automatic, peer.platform == .harmonyOS {
            await offerHarmonyUSB(for: peer)
        }
    }

    // The USB source was only used to switch transports. If Wi-Fi dies,
    // offer the matching cable again without attaching it or starting a test.
    private func offerHarmonyUSB(for peer: WirelessPeer, listed: [TestDevice]? = nil) async {
        func stillNeeded() -> Bool {
            !shuttingDown && !Task.isCancelled && !wirelessBusy && !refreshing && !running &&
                harmonyUSB(for: peer) == nil && sidebarPeers.contains { $0.id == peer.id }
        }
        guard let hdc, stillNeeded() else { return }
        let rows: [TestDevice]
        if let listed { rows = listed }
        else { rows = (try? await hdc.targets(discovery: .existingOnly)) ?? [] }
        for row in rows where row.platform == .harmonyOS && row.transport == "USB" && row.state == "device" {
            guard stillNeeded() else { return }
            guard row.hardwareSerial == nil || row.hardwareSerial == peer.serial,
                  !monitors.contains(where: {
                      $0.connection != .offline && $0.selectedPlatform == .harmonyOS && $0.selectedDevice == row.id
                  }),
                  detached[.harmonyOS]?.contains(row.id) != true,
                  let usb = try? await hdc.devices(only: row.id, discovery: .existingOnly).first,
                  usb.transport == "USB", usb.state == "device", usb.hardwareSerial == peer.serial,
                  stillNeeded(), detached[.harmonyOS]?.contains(usb.id) != true,
                  sharedHistory?.forgotten(usb, since: searchStarted) != true else { continue }
            pendingDevices.removeAll { $0.platform == .harmonyOS && $0.id == usb.id }
            missingLinks.remove(usb)
            checkingLinks.remove(usb)
            pendingDevices.append(usb.withSavedName(in: remembered))
            return
        }
    }

    // Re-read history under the deletion lock. A stale card must neither restore a
    // forgotten phone nor override a newer address published by ChargeTest.
    private func protectWirelessChoice(_ peer: WirelessPeer?) throws -> DeviceLease? {
        guard let peer else { return nil }
        let protection = try sharedHistory?.protect(peer.id)
        guard sharedHistory == nil || syncHistory() else {
            throw CommandError.failed("无法读取设备历史，请稍后重试。")
        }
        guard canReconnect(peer) else { throw CommandError.failed("设备状态已变化，请重新查找。") }
        return protection
    }

    func discoveredWirelessRow(for peer: WirelessPeer, pending: TestDevice?) -> TestDevice? {
        // A cross-app heartbeat can synthesize a row using the historical
        // serial. Only a local ADB scan can confirm a live Android transport.
        if peer.platform == .android { return verifiedWirelessRow(for: peer) }
        guard let row = pending, row.isWireless, WirelessPeer.verified(row)?.id == peer.id else { return nil }
        return row
    }

    private func verifiedWirelessRow(for peer: WirelessPeer) -> TestDevice? {
        pendingDevices.first {
            $0.isWireless && !missingLinks.contains($0) && WirelessPeer.verified($0)?.id == peer.id
        }
    }

    private func resolveWirelessPeer(_ peer: WirelessPeer) async throws -> TestDevice {
        if let row = verifiedWirelessRow(for: peer) {
            do { return try await verifiedPending(row) }
            catch {
                // Discard stale discovery metadata, not the shared transport or saved address.
                pendingDevices.removeAll { $0 == row }
                throw error
            }
        }
        guard !peer.address.isEmpty || peer.platform == .iPhone else {
            throw CommandError.failed("请先为这台设备设置无线连接。")
        }
        switch peer.platform {
        case .android:
            guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
            let usb = devices.first { $0.platform == .android && $0.transport == "USB" && $0.hardwareSerial == peer.serial }
            return try await adb.resolveWireless(serial: peer.serial, usb: usb, stored: peer.address)
        case .harmonyOS:
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            let key = try await hdc.reconnect(peer, known: devices)
            return try await verifiedHarmonyWireless(key, expected: peer.serial)
        case .iPhone:
            guard let ios else { throw CommandError.failed("内置 iPhone 组件不可用，请检查安装。") }
            if peer.address.isEmpty { return try await ios.wirelessDevice(serial: peer.serial) }
            return try await ios.reconnect(peer)
        }
    }

    private func acceptWireless(_ incoming: TestDevice, selectOnSuccess: Bool = true) throws -> String {
        let device = incoming.withSavedName(in: remembered)
        guard !shuttingDown, device.isWireless, device.state == "device" else { throw CancellationError() }
        guard device.platform != .android || WirelessPeer.verified(device) != nil else {
            throw CommandError.failed("无法核实无线设备身份，请解锁手机并重新查找。")
        }
        detached[device.platform]?.remove(device.id)
        reconcile(Scan(devices: [device]), only: device.platform, onlyAddress: device.id)
        guard let match = connected.first(where: { $0.device == device }) else {
            throw CommandError.failed("连接状态已变化，请重新查找设备。")
        }
        if selectOnSuccess { select(match) }
        return "「\(displayName(for: device))」已连接 Wi-Fi。"
    }

    private func verifiedPending(_ row: TestDevice) async throws -> TestDevice {
        guard pendingDevices.contains(row) else { throw CommandError.failed("请重新查找设备。") }
        let rows: [TestDevice]
        switch row.platform {
        case .android:
            rows = try await adb?.devices(verifyWireless: true, onlySession: row.adbSessionID, onlyAddress: row.id,
                                          discovery: .existingOnly) ?? []
        case .harmonyOS:
            if row.isWireless, let expected = row.hardwareSerial {
                rows = [try await verifiedHarmonyWireless(row.id, expected: expected)]
            } else {
                rows = try await hdc?.devices(only: row.id) ?? []
            }
        case .iPhone:
            rows = try await ios?.devices(inspect: [row.id]).devices ?? []
        }
        guard !shuttingDown, !Task.isCancelled, let device = rows.first(where: {
            $0.id == row.id && $0.platform == row.platform && $0.state == "device" &&
            $0.adbSessionID == row.adbSessionID && $0.transportID == row.transportID &&
            (row.hardwareSerial == nil || $0.hardwareSerial == row.hardwareSerial)
        }) else { throw CommandError.failed("设备状态已变化，请解锁手机、确认授权后重新查找。") }
        if sharedHistory?.forgotten(device, since: searchStarted) == true {
            throw CommandError.failed("设备已被忘记，请重新查找。")
        }
        if let message = connectionLock(for: device) { throw CommandError.failed(message) }
        // HDC can finish identifying an attached row later, with capture disabled.
        guard device.platform != .android || !device.isWireless || WirelessPeer.verified(device) != nil else {
            throw CommandError.failed("无法核实无线设备身份，请解锁手机并重新查找。")
        }
        return device.withSavedName(in: remembered)
    }

    func connectPending(_ row: TestDevice) async {
        guard pendingDevices.contains(row) else { return }
        await performLink("正在连接设备…", target: .address(row.id, row.platform)) {
            let device = try await verifiedPending(row)
            detached[row.platform]?.remove(row.id)
            reconcile(Scan(devices: [device]), only: row.platform, onlyAddress: row.id)
            guard let monitor = connected.first(where: { $0.device == device }) else {
                throw CommandError.failed("连接失败，请重新查找设备。")
            }
            select(monitor)
            return "已连接「\(device.name)」。"
        }
        if !wirelessSuccess && !wirelessMessage.isEmpty {
            notice = Notice(title: "未能连接设备", message: wirelessMessage)
        }
    }

    func watchDevices() async {
        while hasSearched && !shuttingDown && !Task.isCancelled {
            let recheck = lastDiscovery?.harmonyComplete == true && monitors.contains {
                $0.selectedPlatform == .harmonyOS && !$0.running && $0.connection == .checking && $0.misses == 1
            }
            do { try await Task.sleep(for: .seconds(recheck ? 1 : running ? 3 : 10)) }
            catch { return }
            await refreshDevices(userInitiated: false)
        }
    }

    struct Scan: Sendable {
        var devices: [TestDevice] = []
        var issues: [String] = []
        var androidComplete = true
        var privateAndroidComplete: Bool?
        var harmonyComplete = true
        var usbComplete = true
        var wifiComplete = true

        func complete(for device: TestDevice) -> Bool {
            if device.platform == .android {
                return device.adbSessionID == nil ? androidComplete : (privateAndroidComplete ?? androidComplete)
            }
            if device.platform == .harmonyOS { return harmonyComplete }
            return device.isWireless ? wifiComplete : usbComplete
        }
    }

    func refreshDevices(userInitiated: Bool = true, checking peer: WirelessPeer? = nil) async {
        guard !shuttingDown else { return }
        if userInitiated {
            guard !refreshing, !wirelessBusy else { return }
            refreshing = true
            probeTask?.cancel()
            if peer == nil {
                searchStarted = Date()
                reconnectErrors.removeAll()
            }
            if locateTools {
                if ios == nil { ios = IOSBridge.locate() }
                if hdc == nil { hdc = HDC.locate() }
            }
        } else if scanning || wirelessBusy || !monitors.contains(where: { $0.connection != .offline }) {
            return
        }
        await scan(background: !userInitiated, discovery: userInitiated ? .automatic : .existingOnly)
        guard userInitiated else { return }
        // Don't block one-tap reconnect on a slow or unresponsive saved address.
        refreshing = false
        await checkHistory(force: true, only: peer?.id)
    }

    private let discoveryTasks = DiscoveryTasks()

    private func scan(background: Bool = false, discovery: DebugDiscovery = .automatic) async {
        await discoveryTasks.run { await self.performScan(background: background, discovery: discovery) }
    }

    private func performScan(background: Bool, discovery: DebugDiscovery) async {
        while scanning, !shuttingDown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !shuttingDown, !Task.isCancelled else { return }
        scanning = true
        defer { scanning = false }
        syncHistory()
        let baseline = remembered
        let live = monitors.filter { $0.connection != .offline }
        let androidIDs = Set(live.filter { $0.selectedPlatform == .android }.map(\.selectedDevice))
        let harmonyDevices = live.filter { $0.selectedPlatform == .harmonyOS }.map(\.device)
        let harmonyIDs = Set(harmonyDevices.map(\.id))
        let appleIDs = live.filter { $0.selectedPlatform == .iPhone && $0.running }.map(\.selectedDevice)
        let skip = background ? Array(detached[.iPhone] ?? []) : []
        async let android = Self.androidScan(adb: adb, discovery: discovery, excludingUSB: [], inspect: background ? androidIDs : nil)
        async let apple = Self.iosScan(ios, known: appleIDs, excluding: skip, includeModels: !background)
        async let harmony = Self.harmonyScan(hdc, discovery: discovery, excluding: [], inspect: background ? harmonyIDs : nil,
                                            includeNames: !background, rechecking: background ? harmonyDevices : [])
        let (a, i, firstHarmony) = await (android, apple, harmony)
        guard !shuttingDown, !Task.isCancelled else { return }
        var h = firstHarmony
        if background, h.devices.contains(where: { $0.state == "device" && !harmonyIDs.contains($0.id) }),
           live.contains(where: { monitor in
               let old = monitor.device
               return monitor.running && old.platform == .harmonyOS && old.isWireless && old.hardwareSerial != nil &&
                   h.devices.contains { $0.id == old.id && $0.hardwareSerial != nil && $0.hardwareSerial != old.hardwareSerial }
           }) {
            // A different handset has taken the old key. Only a verified
            // alternate, not an unrelated HDC listing, may keep this test alive.
            h = await Self.harmonyScan(hdc, discovery: .existingOnly, excluding: [])
            guard !shuttingDown, !Task.isCancelled else { return }
        }
        if !background, h.harmonyComplete { refreshHarmonyAddresses(h.devices, baseline: baseline) }
        reconcile(Scan(devices: a.devices + i.devices + h.devices, issues: a.issues + i.issues + h.issues,
                       androidComplete: a.androidComplete, privateAndroidComplete: a.privateAndroidComplete,
                       harmonyComplete: h.harmonyComplete, usbComplete: i.usbComplete,
                       wifiComplete: i.wifiComplete), background: background, admitNew: false)
        if background, h.harmonyComplete, !running, h.devices.contains(where: { $0.transport == "USB" }) {
            for lost in live where lost.connection == .offline && lost.selectedPlatform == .harmonyOS &&
                lost.device.isWireless && !lost.hasRecording {
                if let peer = WirelessPeer(lost.device) { await offerHarmonyUSB(for: peer, listed: h.devices) }
            }
        }
        guard background, running, !wirelessBusy, !refreshing else { return }
        if h.harmonyComplete, let hdc {
            for monitor in monitoring where monitor.selectedPlatform == .harmonyOS && monitor.device.isWireless &&
                monitor.connection == .checking && ([1, 3, 5].contains(monitor.misses) ||
                    (monitor.awaitingHarmonyStream && monitor.misses > 5 && monitor.misses % 4 == 1)) {
                await recoverHarmony(monitor, hdc: hdc, visible: h.devices)
            }
        }
        guard !Task.isCancelled, !wirelessBusy, !refreshing, let adb else { return }
        let retries = monitors.compactMap { monitor -> WirelessRecovery? in
            guard monitor.running, monitor.connection == .checking, a.complete(for: monitor.device), let link = monitor.recovery,
                  detached[.android]?.contains(link.address) != true,
                  link.shouldRetry(misses: monitor.misses, visible: a.devices) ||
                    monitor.retryCachedLink(link, visible: a.devices) else { return nil }
            return link
        }
        // Only retry the missing private endpoints. Do not replace the scan
        // with an unverified connect response or delay other devices serially.
        await withTaskGroup(of: Void.self) { group in
            for link in retries { group.addTask { await adb.retry(link) } }
        }
    }

    private func recoverHarmony(_ monitor: Monitor, hdc: HDC, visible: [TestDevice]) async {
        guard let original = WirelessPeer(monitor.device) else { return }
        let record = monitor.recordID
        func current() -> Bool {
            !shuttingDown && !Task.isCancelled && !wirelessBusy && !refreshing && monitor.running &&
                monitor.connection == .checking && monitor.recordID == record && monitor.selectedDevice == original.address
        }
        guard current() else { return }
        syncHistory()
        let latest = remembered.first { $0.id == original.id && !$0.address.isEmpty } ?? original
        do {
            let key = try await hdc.reconnect(latest, known: visible)
            // The normal scan confirms a restored link at the same address.
            // A different key would never match the old monitor, so rebind it here.
            guard current(), key != original.address,
                  let row = try await hdc.devices(only: key).first, row.hardwareSerial == original.serial,
                  current(), !monitors.contains(where: { $0 !== monitor && $0.connection != .offline &&
                    $0.selectedPlatform == .harmonyOS && $0.selectedDevice == key }) else { return }
            let old = monitor.device
            try monitor.resumeHarmony(on: row.withSavedName(in: remembered))
            detached[.harmonyOS]?.remove(key)
            pendingDevices.removeAll { $0.samePhone(as: row) }
            missingLinks.remove(old)
            checkingLinks.remove(old)
            rememberConnections()
        } catch {
            // Leave the original session and leases in place for the next retry.
        }
    }

    nonisolated private static func harmonyScan(_ hdc: HDC?, discovery: DebugDiscovery, excluding skipped: Set<String>,
                                                inspect: Set<String>? = nil, includeNames: Bool = false,
                                                rechecking known: [TestDevice] = []) async -> Scan {
        guard let hdc else { return Scan(harmonyComplete: false) }
        do {
            return Scan(devices: try await hdc.devices(excluding: skipped, discovery: discovery, inspect: inspect,
                                                       includeNames: includeNames, rechecking: known))
        } catch {
            return Scan(issues: ["鸿蒙 · \(error.localizedDescription)"], harmonyComplete: false)
        }
    }

    nonisolated private static func androidScan(adb: ADB?, discovery: DebugDiscovery,
                                               excludingUSB: Set<String>, inspect: Set<String>? = nil) async -> Scan {
        guard let adb else { return Scan(issues: ["Android · 未找到 ADB"], androidComplete: false) }
        do {
            return Scan(devices: try await adb.devices(excludingUSB: excludingUSB, discovery: discovery, inspect: inspect))
        } catch {
            let devices = try? await adb.privateDevices(inspect: inspect)
            return Scan(devices: devices ?? [], issues: ["Android · \(error.localizedDescription)"],
                        androidComplete: false, privateAndroidComplete: devices != nil)
        }
    }

    nonisolated private static func iosScan(_ ios: IOSBridge?, known: [String], excluding skipped: [String],
                                           includeModels: Bool) async -> Scan {
        guard let ios else {
            return Scan(issues: ["内置 iPhone 采集组件缺失，请重新安装 XPin PerfTest"], usbComplete: false, wifiComplete: false)
        }
        do {
            let list = try await ios.devices(excluding: skipped, inspect: known, includeModels: includeModels)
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
            let key = device.platform == .android && device.isWireless && device.hardwareSerial != nil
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
                   onlyAddress: String? = nil, admitNew: Bool = true) {
        let previous = selected.flatMap { $0.connection == .offline ? nil : $0 }
        if platform == nil && onlyAddress == nil { lastDiscovery = scan }
        hasSearched = true
        // A scan already in flight at the time of a local detach may still
        // return the old transport. Filter again before creating monitors.
        let visible = scan.devices.filter {
            (platform == nil || $0.platform == platform) && (onlyAddress == nil || $0.id == onlyAddress) &&
                detached[$0.platform]?.contains($0.id) != true
        }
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
        var silentLinks = [TestDevice]()
        let live = Dictionary(monitors.filter { $0.connection != .offline }.map {
            ("\($0.selectedPlatform.rawValue)/\($0.selectedDevice)", $0)
        }, uniquingKeysWith: { first, _ in first })
        for var device in online {
            let existing = live["\(device.platform.rawValue)/\(device.id)"]
            if !admitNew && existing == nil { continue }
            if !admitNew, device.platform == .iPhone, let existing, !existing.running {
                device = existing.device
            }
            // A public daemon can restart between two successful scans. Never
            // carry the old identity across an unverified wireless sample.
            if device.platform == .android, device.isWireless, device.adbSessionID == nil,
               device.hardwareSerial == nil, let existing, existing.device.hardwareSerial != nil,
               existing.running || device.sharedADBProtocol != nil {
                existing.missedScan(complete: scan.complete(for: device), background: background)
                matched.insert(existing.id)
                continue
            }
            // Only carry identity over a continuous, pinned ADB transport.
            if device.platform == .android, device.hardwareSerial == nil, let old = existing?.device,
               let transport = device.transportID, transport == old.transportID,
               device.adbSessionID == old.adbSessionID, device.sharedADBProtocol == old.sharedADBProtocol,
               existing?.connection == .online {
                device.hardwareSerial = old.hardwareSerial
            }
            if device.platform == .harmonyOS, let existing, existing.device.hardwareSerial != nil,
               device.hardwareSerial == nil {
                // A transient bm failure must not erase the last verified
                // identity. A later occupant of this IP gets a new monitor.
                existing.missedScan(complete: false, background: background, noHarmonyReply: true)
                if existing.connection == .offline { silentLinks.append(existing.device) }
                matched.insert(existing.id)
                continue
            }
            if device.platform == .harmonyOS, device.hardwareSerial != nil {
                // Fresh shell evidence supersedes stale passive list results.
                if missingLinks.contains(device) { missingLinks.remove(device) }
                if checkingLinks.contains(device) { checkingLinks.remove(device) }
            }
            device = device.withSavedName(in: remembered)
            var protection = existing?.historyProtection
            if let store = sharedHistory, let identity = ConnectionHistory.sidebarIdentity(device),
               protection?.id != identity {
                do { protection = (identity, try store.protect(identity)) }
                catch {
                    notice = Notice(title: "无法连接设备", message: error.localizedDescription)
                    if let existing { matched.insert(existing.id) }
                    continue
                }
            }
            let title = device.modelName
            if modelNumbers[title]?[device.physicalID] == nil {
                let next = (modelNumbers[title]?.count ?? 0) + 1
                modelNumbers[title, default: [:]][device.physicalID] = next
            }
            if let existing {
                let old = existing.device
                let changedIdentity = old.hardwareSerial != nil && device.hardwareSerial != nil
                    && old.hardwareSerial != device.hardwareSerial
                // A replacement public daemon can assign new transport IDs, or
                // reuse old ones. Resume only after an independent serial read.
                if old.platform == .android, old.sharedADBProtocol != nil, device.sharedADBProtocol != nil,
                   old.sharedADBProtocol != device.sharedADBProtocol, !changedIdentity {
                    if let serial = old.hardwareSerial, serial == device.hardwareSerial,
                       old.transport == device.transport, (device.transportID ?? 0) > 0 {
                        existing.historyProtection = protection
                        existing.confirm(device, adb: adb)
                    } else {
                        existing.missedScan(complete: scan.complete(for: device), background: background)
                    }
                    matched.insert(existing.id)
                    continue
                }
                if changedIdentity && existing.running && old.platform == .harmonyOS && old.isWireless,
                   let serial = old.hardwareSerial,
                   (visible.contains { $0.platform == .harmonyOS && $0.id != old.id && $0.state == "device" &&
                      $0.hardwareSerial == serial } ||
                    remembered.contains { $0.platform == .harmonyOS && $0.serial == serial &&
                      !$0.address.isEmpty && $0.address != old.id }) {
                    // Only wait for a possible new route. A confirmed replacement
                    // without one must immediately stop the original recording.
                    existing.missedScan(complete: scan.harmonyComplete, background: background)
                    matched.insert(existing.id)
                    continue
                }
                if existing.running, let link = existing.recovery, old.adbSessionID == device.adbSessionID,
                   old.transportID != device.transportID || existing.connection == .checking {
                    if link.accepts(device, session: device.adbSessionID, transport: device.transportID) {
                        existing.historyProtection = protection
                        existing.confirm(device, adb: adb)
                        matched.insert(existing.id)
                        continue
                    }
                    if !changedIdentity {
                        existing.missedScan(complete: scan.complete(for: device), background: background)
                        matched.insert(existing.id)
                        continue
                    }
                }
                if !changedIdentity, old.transportID == device.transportID,
                   old.adbSessionID == device.adbSessionID {
                    existing.historyProtection = protection
                    existing.confirm(device, adb: adb)
                    matched.insert(existing.id)
                    continue
                }
                existing.disconnect()
            }
            guard admitNew else { continue }
            let monitor = Monitor(device: device, adb: adb, ios: ios, hdc: hdc, catalog: catalog)
            monitor.historyProtection = protection
            configure(monitor)
            monitors.append(monitor)
            matched.insert(monitor.id)
        }
        for monitor in monitors where !matched.contains(monitor.id) &&
            (platform == nil || monitor.selectedPlatform == platform) &&
            (onlyAddress == nil || monitor.selectedDevice == onlyAddress) {
            let device = monitor.device
            if !admitNew && !monitor.running && device.platform == .iPhone && device.isWireless {
                // A manually opened Bonjour session need not appear in usbmuxd.
                continue
            } else if !admitNew && !background && !monitor.running && scan.complete(for: device) {
                monitor.disconnect()
            } else if device.transport == "USB", !monitor.running, scan.complete(for: device),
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
        let attached = monitors.filter { $0.connection != .offline }.map(\.device)
        if !admitNew && !background && platform == nil {
            pendingDevices = uniqueDevices(scan.devices).map { $0.withSavedName(in: remembered, aliases: scan.devices) }
            updateWirelessSearch(scan)
        }
        pendingDevices.removeAll { row in
            attached.contains { $0.platform == row.platform && $0.id == row.id }
        }
        removeForgottenRows()
        rememberConnections()
        // A single-device action cannot clear another platform's discovery failure.
        var messages = platform == nil ? scan.issues : (lastDiscovery?.issues ?? [])
        for row in silentLinks {
            let link = row.isWireless ? "Wi-Fi" : "USB"
            let message = "「\(displayName(for: row))」的 HDC \(link) 通道未响应，请检查连接后重试。"
            messages.append(message)
            if row.isWireless, let peer = WirelessPeer(row) {
                availability[peer.id] = .failed
                reconnectErrors[peer.id] = message
            }
        }
        // An idle monitor disappears with its picker when the link is gone.
        // Keep a confirmed wireless disconnect visible in the sidebar.
        if background, let previous, previous.selectedPlatform == .harmonyOS, previous.device.isWireless,
           previous.connection == .offline, !silentLinks.contains(previous.device),
           !attached.contains(where: { $0.samePhone(as: previous.device) }) {
            messages.append("「\(displayName(for: previous.device))」的 Wi-Fi 连接已断开，请重新连接。")
        }
        if visible.contains(where: { $0.platform == .harmonyOS && $0.state == "unauthorized" }) {
            messages.append("请解锁 Harmony 设备，允许此电脑进行 HDC 调试。")
        } else if visible.contains(where: { $0.state == "unauthorized" }) {
            messages.append("请解锁设备，允许 USB 调试或信任此电脑。")
        }
        deviceMessage = messages.joined(separator: "\n")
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

    private func performWireless(_ message: String, target: WirelessTarget, expected: WirelessPeer? = nil,
                                 operation: (ADB) async throws -> String) async {
        await performLink(message, target: target, expected: expected) {
            guard let adb else { throw CommandError.failed("找不到 ADB，请检查安装。") }
            return try await operation(adb)
        }
    }

    private func performLink(_ message: String, target: WirelessTarget, expected: WirelessPeer? = nil,
                             waitForScan: Bool = true,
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
            if let active = lockedRecording(for: target) ?? expected.flatMap({ lockedRecording(for: .phone($0.device)) }) {
                wirelessMessage = lockedMessage(for: active)
                return
            }
            if target.platform == .android { wirelessRetry = nil }
            let protection = try protectWirelessChoice(expected)
            defer { withExtendedLifetime(protection) {} }
            wirelessMessage = try await operation()
            wirelessSuccess = true
        } catch let error as ADB.Unreachable {
            wirelessMessage = error.localizedDescription
            if expected == nil { wirelessRetry = WirelessRetry(address: error.address, hardware: target.hardware) }
        } catch {
            wirelessMessage = error.localizedDescription
        }
    }

    // A pending USB row is only a bridge to Wi-Fi. Never create a wired monitor
    // unless the user explicitly chooses the wired menu item.
    func switchPendingToWireless(_ row: TestDevice, confirmed: TestDevice? = nil) async -> TestDevice? {
        var prompt: TestDevice?
        await performLink("正在核对设备并连接 Wi-Fi…", target: .phone(row)) {
            guard row.transport == "USB" else { throw CommandError.failed("请重新查找 USB 设备。") }
            let source = try await verifiedPending(row)
            if let confirmed, confirmed != source {
                throw CommandError.failed("USB 设备已变化，请重新确认。")
            }
            do {
                let result = try await switchToWiFi(source, allowPortRestart: confirmed != nil)
                pendingDevices.removeAll { $0 == row }
                return result
            } catch is WirelessPortClosed {
                if confirmed == nil { prompt = source }
                throw WirelessPortClosed()
            }
        }
        if prompt == nil && !wirelessSuccess && !shuttingDown {
            notice = Notice(title: "无法切换到 Wi-Fi", message: wirelessMessage)
        }
        return prompt
    }

    @discardableResult
    func enableWireless(from source: TestDevice, allowPortRestart: Bool = false) async -> Bool {
        var needsConfirmation = false
        await performLink("正在核对手机并连接 Wi-Fi…", target: .phone(source)) {
            guard source.transport == "USB", devices.contains(source) else {
                throw CommandError.failed("USB 连接已变化，请重新查找设备。")
            }
            do {
                return try await switchToWiFi(source, allowPortRestart: allowPortRestart)
            } catch is WirelessPortClosed {
                needsConfirmation = !allowPortRestart
                throw WirelessPortClosed()
            }
        }
        return needsConfirmation
    }

    private func switchToWiFi(_ source: TestDevice, allowPortRestart: Bool) async throws -> String {
        let result = try await connectUsingUSB(source, allowPortRestart: allowPortRestart)
        if let preferences, !preferences.bool(forKey: WiFiPreference.tipShown),
           wirelessHistory(for: source) != nil {
            preferences.set(true, forKey: WiFiPreference.tipShown)
            showReconnectTip = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.showReconnectTip = false
            }
        }
        return result
    }

    private func connectUsingUSB(_ source: TestDevice, allowPortRestart: Bool) async throws -> String {
        let existing = devices.first { $0.platform == source.platform && $0.isWireless && $0.samePhone(as: source) }
        switch source.platform {
        case .harmonyOS:
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            syncHistory()
            let saved = remembered.first { $0.platform == .harmonyOS && $0.serial == source.hardwareSerial }
            let key = try await hdc.enableWireless(from: source, existing: existing, saved: saved,
                                                   allowPortRestart: allowPortRestart)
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
                try await adb.checkPortRestart()
                guard allowPortRestart else { throw ADB.PortClosed() }
                guard !shuttingDown, !Task.isCancelled else { throw CancellationError() }
                return try acceptWireless(await adb.openConfirmedPort(source, serial: serial))
            }
        case .iPhone:
            guard let ios else { throw CommandError.failed("内置 iPhone 组件不可用。") }
            return try acceptWireless(await ios.wirelessDevice(serial: source.id))
        }
    }

    func connectHarmonyWireless(address: String, for peer: WirelessPeer? = nil) async {
        // Use the same full address for capture locks, HDC and the final check.
        let key = (try? HDC.manualAddress(address, previous: peer?.address)) ?? address
        await performLink("正在通过 HDC 连接…", target: .address(key, .harmonyOS), expected: peer) {
            if locateTools && hdc == nil { hdc = HDC.locate() }
            guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
            try await hdc.connect(key, expected: peer?.serial)
            return try await confirmHarmonyWireless(key, hardware: peer?.serial)
        }
    }

    private func verifiedHarmonyWireless(_ key: String, expected: String?) async throws -> TestDevice {
        guard let hdc else { throw CommandError.failed(HDC.missingToolMessage) }
        guard let device = try await hdc.devices(only: key).first(where: \.isWireless) else {
            throw CommandError.failed("鸿蒙设备已离线，请检查 Wi-Fi 连接后重试。")
        }
        if device.state == "unauthorized" {
            throw CommandError.failed("请解锁鸿蒙手机并确认无线调试授权。")
        }
        guard device.state == "device", let serial = device.hardwareSerial else {
            throw CommandError.failed("HDC 已建立无线通道，但手机未响应复核。请检查 Wi-Fi 或使用 USB 有线连接。")
        }
        guard expected == nil || serial == expected else {
            throw CommandError.failed("无线地址对应的设备身份已变化，请重新查找。")
        }
        return device
    }

    private func confirmHarmonyWireless(_ key: String, hardware: String? = nil) async throws -> String {
        let device = try await verifiedHarmonyWireless(key, expected: hardware)
        _ = try acceptWireless(device)
        guard !shuttingDown, let target = connected.first(where: {
            !$0.awaitingHarmonyIdentity && $0.selectedPlatform == .harmonyOS && $0.device.isWireless && $0.selectedDevice == key &&
                (hardware == nil || $0.device.hardwareSerial == hardware)
        }) else {
            throw CommandError.failed("尚未确认 Harmony 无线连接，请解锁手机并确认调试授权。")
        }
        if let active = otherRecording(on: target) { throw CommandError.failed(lockedMessage(for: active)) }
        select(target)
        return "「\(displayName(for: target.device))」已连接 Wi-Fi。" + (hardware == nil ? "" : "连接稳定后再拔掉数据线。")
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
            monitor.releaseTransport()
            do { try await hdc.disconnect(device) }
            catch {
                monitor.protectTransport()
                let result = await Self.harmonyScan(hdc, discovery: .existingOnly, excluding: detached[.harmonyOS] ?? [], inspect: [device.id])
                if !shuttingDown && !Task.isCancelled { reconcile(result, only: .harmonyOS, onlyAddress: device.id, admitNew: false) }
                throw error
            }
            markDetached(device)
            // HDC.disconnect has already checked "list targets" after removal.
            // Avoid a second probe of every phone while closing this one row.
            monitor.disconnect()
            prune()
            return "已断开「\(displayName(for: device))」的 Wi-Fi 连接。"
        }
    }

    func restartADBAndReconnect(_ retry: WirelessRetry) async {
        guard wirelessRetry?.id == retry.id else { return }
        await performWireless("正在重启独立无线 ADB 并重新连接…", target: .restart(retry)) { adb in
            let session: UUID?
            do {
                try await adb.restartWirelessServer()
                session = try await adb.connectWithSession(address: retry.address).session
            } catch {
                // Restarting can remove other transports even if the retry fails.
                await scan()
                throw error
            }
            return try await confirmWireless(retry.address, hardware: retry.hardware, session: session)
        }
    }

    private func confirmWireless(_ address: String, hardware: String? = nil, paired: Bool = false, session: UUID? = nil) async throws -> String {
        let host = ADB.hostPart(address)
        guard let adb else { throw CommandError.failed("未找到 ADB") }
        var endpoints: Set<String> = [address]
        if paired || hardware != nil {
            let rows = try await adb.devices(onlySession: session, discovery: .existingOnly, inspect: [])
            endpoints.formUnion(rows.filter { $0.isWireless && ADB.hostPart($0.id) == host }.map(\.id))
        }
        let rows = try await adb.devices(verifyWireless: true, onlySession: session, discovery: .existingOnly, inspect: endpoints)
        let matches = uniqueDevices(rows.filter {
            $0.isWireless && endpoints.contains($0.id) && (hardware == nil || $0.hardwareSerial == hardware)
        })
        guard matches.count == 1 else {
            throw CommandError.failed("未能确认唯一的目标设备，请核对无线调试地址。")
        }
        _ = try acceptWireless(matches[0])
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

    func connectAndroidWireless(address: String, for peer: WirelessPeer? = nil) async {
        await performWireless("正在连接…", target: .address(address), expected: peer) { adb in
            let normalized = ADB.normalizedConnectAddress(address)
            if let peer {
                let device = try await adb.reconnect(address: normalized, serial: peer.serial)
                return try acceptWireless(device)
            }
            let link = try await adb.connectWithSession(address: normalized)
            return try await confirmWireless(normalized, session: link.session)
        }
    }

    func pairAndroidWireless(address: String, code: String, for peer: WirelessPeer? = nil) async {
        await performWireless("正在配对…", target: .address(address), expected: peer) { adb in
            let digits = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard digits.range(of: #"^[0-9]{6}$"#, options: .regularExpression) != nil else {
                throw CommandError.failed("请输入 6 位数字配对码。")
            }
            _ = try await adb.pair(address: address, code: digits)
            let host = ADB.hostPart(address)
            wirelessMessage = "配对成功，正在查找目标设备…"
            let found = try await adb.connectDiscoveredWireless(retries: 3, host: host)
            return try await confirmWireless(found?.address ?? address, hardware: peer?.serial,
                                             paired: true, session: found?.session)
        }
    }

    // Only the affected platform needs verification. Unrelated transports may
    // still be recording, or take several seconds to answer a discovery probe.
    @discardableResult
    private func refreshAndroidAfterDisconnect() async -> Bool {
        let result = await Self.androidScan(adb: adb, discovery: .existingOnly,
                                            excludingUSB: detached[.android] ?? [],
                                            inspect: Set(devices.filter { $0.platform == .android }.map(\.id)))
        guard !shuttingDown, !Task.isCancelled else { return false }
        reconcile(result, only: .android, admitNew: false)
        return result.privateAndroidComplete ?? result.androidComplete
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
