import XPinCore
import Foundation
import CoreGraphics
import Combine

typealias DevicePlatform = XPinCore.DevicePlatform

/// Only the four annotation overlays observe pointer motion. Relative coordinates
/// keep charts of different sizes aligned as the visible time range changes.
@MainActor
final class ChartCursor: ObservableObject {
    @Published private(set) var position: CGPoint?
    private var owner: UUID?

    func move(_ point: CGPoint, in size: CGSize, from chart: UUID) {
        guard size.width > 0, size.height > 0, CGRect(origin: .zero, size: size).contains(point) else {
            leave(chart)
            return
        }
        owner = chart
        let next = CGPoint(x: point.x / size.width, y: point.y / size.height)
        if position != next { position = next }
    }

    func leave(_ chart: UUID) {
        // A late exit from another chart must not erase the new hover.
        if owner == chart { clear() }
    }

    func clear() {
        owner = nil
        if position != nil { position = nil }
    }

    func sample(in samples: [Sample], visible: ClosedRange<Double>) -> Sample? {
        guard let position else { return nil }
        return samples.chartSample(at: visible.time(at: position.x), in: visible)
    }
}

/// Cursor movement should not redraw the sidebar and device controls.
@MainActor
final class ChartInteraction: ObservableObject {
    let cursor = ChartCursor()
    @Published var selection: ClosedRange<Double>? {
        didSet { if selection != nil { cursor.clear() } }
    }
    @Published var viewport = ChartViewport()

    func reset() {
        cursor.clear()
        selection = nil
        viewport = ChartViewport()
    }
}

/// A transport owns its app selection, sample loop and last recording.
/// Selecting a different row never mutates a running session.
@MainActor
final class Monitor: ObservableObject, Identifiable {
    enum Connection { case online, checking, offline }
    let id = UUID()
    @Published private(set) var device: TestDevice
    @Published private(set) var connection: Connection = .online
    @Published private var draftPackage = ""
    let chartInteraction = ChartInteraction()
    var selectedRange: ClosedRange<Double>? {
        get { chartInteraction.selection }
        set { chartInteraction.selection = newValue }
    }
    private(set) var editRevision: UInt64 = 0
    private(set) var exportSuccessRevision: UInt64 = 0
    private(set) var sampleRevision: UInt64 = 0
    var metricIndex: MetricIndex { timeline.metrics }
    @Published var exportMessage = ""
    @Published private(set) var exporting = false
    var selectedDevice: String { device.id }
    var selectedPlatform: DevicePlatform { device.platform }
    private(set) var isArchived = false
    var onArchive: ((Monitor) -> Void)?

    @Published private var automaticTarget = true

    var followsForeground: Bool {
        guard automaticTarget, !isArchived, connection == .online, !running, !hasRecording,
              !editing, !exporting else { return false }
        switch selectedPlatform {
        case .android: return adb != nil
        case .harmonyOS: return hdc != nil && !awaitingHarmonyIdentity
        case .iPhone: return false
        }
    }

    var package: String {
        get { running ? recordingMetadata.bundleID : draftPackage }
        set { choosePackage(newValue, follow: false) }
    }

    private func choosePackage(_ newValue: String, follow: Bool) {
        guard !running, !editing, !exporting, !isArchived, connection != .offline else { return }
        // Even choosing the same row explicitly pins it against later polls.
        if automaticTarget != follow { automaticTarget = follow }
        guard newValue != draftPackage else {
            if !follow && choosingForeground { invalidateForeground() }
            return
        }
        if hasRecording, newValue.trimmingCharacters(in: .whitespacesAndNewlines) != recordedBundleID {
            guard let onArchive else { return }
            onArchive(archivedRecording())
            clearRecording()
            recordingMetadata = RecordingMetadata()
        }
        let foreground = choosingForeground || follow
        let prior = graphicsTarget
        invalidateForeground()
        draftPackage = newValue
        resetLayers()
        // Confirming the already visible game shouldn't blank its preview.
        // Only the same verified foreground package can claim it.
        if let window = graphicsWindow, window.target == prior, prior.preview,
           prior.package.isEmpty, prior.layer == nil, window.isFresh,
           window.current.package == targetPackage {
            graphicsWindow?.target = graphicsTarget
        } else if graphicsWindow?.target != graphicsTarget {
            graphicsWindow = nil
        }
        resolveTarget(immediately: foreground)
    }
    @Published private(set) var packages: [InstalledApp] = []
    private var timeline = RecordingTimeline()
    let thermal = ThermalSession()
    var store: RecordingStore? {
        didSet {
            if isArchived, let store {
                thermal.restore(ThermalRecord.load(in: store.directoryURL, id: recordID))
            }
        }
    }
    private(set) var recordID = UUID()
    private(set) var unloaded: RecordingHeader?
    private var saveGeneration = 0
    var onSaveFailure: ((String) -> Void)?
    var shouldUnload: ((Monitor) -> Bool)?
    var sampleCount: Int { unloaded?.count ?? history.count }

    static func restored(_ header: RecordingHeader) -> Monitor {
        let meta = header.metadata
        let device = TestDevice(id: header.id.uuidString, state: "offline", model: meta.device,
                                transport: header.transport, platform: header.platform,
                                modelCode: meta.deviceModel, osVersion: meta.osVersion)
        let record = Monitor(device: device, adb: nil, ios: nil, catalog: nil)
        record.isArchived = true
        record.connection = .offline
        record.recordID = header.id
        record.recordingMetadata = meta
        record.draftPackage = meta.bundleID
        record.lastExport = header.exported
        record.unloaded = header
        return record
    }

    func loadRecording() async throws {
        guard let unloaded, let store else { return }
        let result = try await store.load(unloaded)
        guard self.unloaded?.id == unloaded.id else { return }
        objectWillChange.send()
        timeline = result
        timeline.configure(optionalMetrics)
        if isArchived {
            if result.metrics.all.cpu.count > 0 { optionalMetrics.insert(.cpu) }
            if result.visible.contains(where: { $0.batteryCelsius != nil }) { optionalMetrics.insert(.temperature) }
        }
        self.unloaded = nil
        sampleRevision &+= 1
    }

    func matchesCheckpoint(_ saved: RecordingHeader) -> Bool {
        saved.exported == lastExport && saved.state == (unloaded?.state ?? timeline.exportState) && saved.edits == (unloaded?.edits ?? timeline.edits)
    }

    func checkpoint() {
        guard let store, unloaded == nil, timeline.hasRecording else { return }
        let header = RecordingHeader(id: recordID, metadata: recordingMetadata,
                                     platform: selectedPlatform, transport: device.transport,
                                     date: recordedAt, duration: recordingDuration, state: timeline.exportState,
                                     edits: timeline.edits, exported: lastExport)
        saveGeneration &+= 1
        let generation = saveGeneration
        store.save(header, samples: timeline.originals) { [weak self] error in
            guard let self, self.recordID == header.id, self.saveGeneration == generation else { return }
            if let error { self.onSaveFailure?(error); return }
            guard self.connection == .offline, !self.editing, !self.exporting,
                  self.shouldUnload?(self) == true else { return }
            self.unloaded = header
            self.timeline.clear()
        }
    }

    private func retireRecording() -> Bool {
        thermal.stop()
        if let store, hasRecording || thermal.hasCapture {
            do { try store.remove(recordID) }
            catch { onSaveFailure?(error.localizedDescription); return false }
        }
        unloaded = nil
        thermal.restore(nil)
        recordID = UUID()
        return true
    }

    private var lastExport: RecordingTimeline.ExportState?
    @Published private(set) var editing = false
    var history: [Sample] { timeline.visible }

    func selectionLow(_ samples: ArraySlice<Sample>) async -> Double? {
        let job = Task.detached(priority: .userInitiated) { [timeline] in
            timeline.selectionLow(samples)
        }
        return await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
    }
    var hasRecording: Bool { unloaded != nil || timeline.hasRecording }
    var hasUnexportedChanges: Bool { hasRecording && lastExport != (unloaded?.state ?? timeline.exportState) }
    enum RecordStatus: String {
        case capturing = "采集中"
        case exporting = "导出中"
        case pending = "未导出"
        case exported = "已导出"
        case modified = "待重新导出"
    }

    var recordStatus: RecordStatus {
        if exporting { return .exporting }
        if running { return .capturing }
        if lastExport == nil { return .pending }
        return hasUnexportedChanges ? .modified : .exported
    }

    var canUndoDeletion: Bool { timeline.canUndo }
    var removedCount: Int { timeline.removedCount }
    var dualCell: Bool {
        get { timeline.dualCell }
        set {
            guard !editing, !exporting, newValue != dualCell else { return }
            objectWillChange.send()
            invalidateVerification()
            timeline.setDualCell(newValue)
            checkpoint()
            sampleRevision &+= 1
            exportMessage = ""
        }
    }
    private var wakeLock: CaptureWakeLock?
    private var announcedKey: String?
    private func beginThermal(at start: Date) {
        recordingMetadata.thermalRegionNames = thermal.enabled ? thermal.regionNames : nil
        thermal.begin(in: store?.directoryURL, id: recordID, at: start, samplePeaks: true)
    }

    @Published private(set) var running = false {
        didSet {
            guard running != oldValue else { return }
            if running {
                beginThermal(at: recordingMetadata.startedAt)
            } else {
                thermal.stop()
                if !hasRecording, thermal.hasCapture, let store {
                    try? ThermalRecord.remove(in: store.directoryURL, id: recordID)
                    thermal.restore(nil)
                }
            }
            wakeLock = running ? CaptureWakeLock() : nil
            let key = announcedKey ?? device.physicalID
            announcedKey = running ? key : nil
            CapturePresence.shared.set(key, kind: .performance, active: running)
            onStateChange?()
        }
    }
    var onStateChange: (() -> Void)?
    @Published private(set) var packageMessage = ""
    @Published private(set) var loadingPackages = false
    @Published private(set) var foregroundApp: InstalledApp?
    @Published private(set) var foregroundMessage = ""
    @Published private(set) var foregroundLoading = false
    @Published private(set) var choosingForeground = false
    @Published private var resolvingTarget = false
    // Keep targeted lookups separate from the full picker. A single resolved
    // foreground app must never be mistaken for a complete device catalog.
    @Published private var targetApps: [String: InstalledApp] = [:]
    var onAppArtwork: (([InstalledApp]) -> Void)?
    @Published var harmonyIcons = HarmonyAppIcons()

    func displayApp(_ app: InstalledApp) -> InstalledApp {
        selectedPlatform == .harmonyOS ? harmonyIcons.decorate(app) : app
    }
    private var targetTask: Task<Void, Never>?
    @Published private(set) var sessionMessage = ""

    @Published private(set) var fpsLayers: [String] = []
    @Published private(set) var selectedFPSLayer: String?
    @Published private(set) var refreshingLayers = false
    @Published private(set) var layerMessage = ""
    @Published private(set) var verifyingFrames = false
    @Published private(set) var verificationMessage = ""
    @Published private(set) var frameVerification: FrameVerification?
    private var verification: Task<Void, Never>?

    private let catalog: URL?
    private var adb: ADB?
    private let ios: IOSBridge?
    private let hdc: HDC?
    private(set) var misses = 0
    @Published private(set) var harmonyUnresponsive = false
    private var linkRevision = 0
    var recovery: WirelessRecovery? {
        WirelessRecovery(device, session: device.adbSessionID, transport: device.transportID)
    }
    private var cachedThrough: ContinuousClock.Instant?
    private var harmonyStream: HarmonyStream?
    var awaitingHarmonyStream: Bool {
        guard running, selectedPlatform == .harmonyOS, device.hardwareSerial != nil,
              let deadline = cachedThrough else { return false }
        return ContinuousClock.now < deadline
    }
    private var awaitingCachedAndroid: Bool {
        guard running, recovery != nil, let deadline = cachedThrough else { return false }
        return ContinuousClock.now < deadline
    }
    // Keep identity and transport validation in WirelessRecovery. Only extend
    // the cadence for a worker known to have acknowledged the last request.
    func retryCachedLink(_ link: WirelessRecovery, visible: [TestDevice]) -> Bool {
        guard link.session != nil, awaitingCachedAndroid, misses > 3, misses % 4 == 3 else { return false }
        return !visible.contains { $0.id == link.address ||
            ($0.platform == .android && $0.isWireless && $0.hardwareSerial == device.hardwareSerial) }
    }
    private var lastHeartbeat: Date?
    private var iosRecoveryDeadline: ContinuousClock.Instant?
    private var fpsRevision = 0
    private var layerRequest: UUID?
    private var layerRefreshInFlight = false
    private var session: Task<Void, Never>?
    private var packageRequest: UUID?
    private var packageTask: Task<[InstalledApp], Error>?
    private var harmonyCatalogUpdated: ContinuousClock.Instant?
    private var foregroundRequest: UUID?
    private var harmonyForegroundRead: (device: TestDevice, task: Task<String?, Error>)?
    private var recordingMetadata = RecordingMetadata()
    private var queue = DeliveryQueue()
    private var flushTask: Task<Void, Never>?
    var recorderArchive: URL? = Bundle.main.url(forResource: "catalog", withExtension: "zip")
    private var resetGeneration = 0
    private var pendingSamplerReset = false
    private var pendingIOSReset: Int?
    private var iosPower = IOSPowerTracker()
    private var iosResetControl: IOSSampleControl?
    private var sampleBaseSeconds: Double?

    init(device: TestDevice, adb: ADB?, ios: IOSBridge?, hdc: HDC? = nil,
         catalog: URL? = Bundle.main.url(forResource: "catalog", withExtension: "zip")) {
        self.device = device
        self.adb = adb?.pinned(to: device)
        self.ios = ios
        self.hdc = hdc
        self.catalog = catalog
        if adb != nil || hdc != nil { protectTransport() }
    }

    // Protect active transports even between recordings.
    var historyProtection: (id: String, lease: DeviceLease)?
    private var transportLeases: [DeviceLease] = []
    func releaseTransport() { transportLeases.removeAll() }

    func protectTransport() {
        guard device.isWireless, device.platform != .iPhone, device.hardwareSerial != nil else {
            releaseTransport()
            return
        }
        // Acquire before replacing so a refresh never opens a teardown window.
        if let leases = try? DeviceLease.reading(device.physicalID, endpoint: ADB.hostPart(device.id)) {
            transportLeases = leases
        }
    }

    /// Replace a transport under the existing recording and deletion lease.
    /// Keep old endpoint locks until the replacement has all its own locks.
    func resumeHarmony(on target: TestDevice) throws {
        guard running, connection == .checking, device.platform == .harmonyOS, device.isWireless,
              target.platform == .harmonyOS, target.state == "device", target.isWireless,
              let serial = device.hardwareSerial, target.hardwareSerial == serial else { throw CancellationError() }
        let held = try DeviceLease.reading(target.physicalID, endpoint: ADB.hostPart(target.id))
        transportLeases = held
        connectionLeases = held
        confirm(target, adb: nil)
    }

    func confirm(_ newDevice: TestDevice, adb: ADB?) {
        if running, selectedPlatform == .harmonyOS, device.isWireless,
           device.id != newDevice.id || (connection == .checking && misses > 0 && harmonyStream == nil) {
            // In-flight frame and battery batches still belong to the old link.
            linkRevision += 1
            if cachedThrough == nil { fpsRevision += 1 }
            harmonyStream?.close()
            sessionMessage = ""
        }
        let changedHost = device.platform == .android && device.sharedADBProtocol != newDevice.sharedADBProtocol
        if running, changedHost || (recovery != nil && (connection == .checking || device.transportID != newDevice.transportID)) {
            linkRevision += 1
            fpsRevision += 1
            sessionMessage = ""
        }
        misses = 0
        if harmonyUnresponsive { harmonyUnresponsive = false }
        if connection != .online { connection = .online }
        if transportLeases.isEmpty { protectTransport() }
        if newDevice != device {
            device = newDevice
            protectTransport()
            self.adb = adb?.pinned(to: newDevice)
        }
    }

    func missedScan(complete: Bool, background: Bool, noHarmonyReply: Bool = false) {
        guard connection != .offline else { return }
        // Discovery can miss the device while the helper is rebuilding its
        // verified tunnel. A status message is not a sample or a heartbeat.
        if running, selectedPlatform == .iPhone, let deadline = iosRecoveryDeadline,
           ContinuousClock.now < deadline { return }
        if running, selectedPlatform == .iPhone, let lastHeartbeat,
           Date().timeIntervalSince(lastHeartbeat) < 25 {
            return // The same Instruments read can span a transient Wi-Fi stall.
        }
        // A failed discovery command is not a confirmed loss of a live transport.
        if !complete, recovery != nil { return }
        if harmonyUnresponsive != noHarmonyReply { harmonyUnresponsive = noHarmonyReply }
        // A listed but silent handset gets a second check before retiring an
        // idle connection. A failed host-wide listing never counts as a miss.
        // Active captures retain their existing stream and recovery policy.
        let counted = complete || (noHarmonyReply && !running)
        if counted { misses += 1 }
        let threshold = running ? (device.isWireless ? 6 : 2) : (background || noHarmonyReply ? 2 : 1)
        if !counted || misses < threshold || awaitingCachedAndroid || awaitingHarmonyStream {
            if running, recovery != nil, connection != .checking {
                linkRevision += 1
                sessionMessage = "无线连接中断，正在确认设备身份…"
            }
            if graphicsWindow != nil { graphicsWindow = nil }
            connection = .checking
            return
        }
        disconnect()
    }

    func disconnect() {
        releaseTransport()
        connection = .offline
        graphicsWindow = nil
        packages = knownApp(recordedBundleID).map { [$0] } ?? []
        invalidateForeground()
        packageTask?.cancel()
        packageTask = nil
        packageRequest = nil
        harmonyCatalogUpdated = nil
        packageMessage = ""
        loadingPackages = false
        targetTask?.cancel()
        targetTask = nil
        resolvingTarget = false
        targetApps.removeAll()
        if running {
            stop()
            sessionMessage = "设备已断开，采集已停止。"
        }
        historyProtection = nil
        checkpoint()
    }

    var recordedAt: Date { unloaded?.date ?? history.first?.capturedAt ?? recordingMetadata.startedAt }
    var recordedApp: String { recordingMetadata.application }
    var recordedBundleID: String { recordingMetadata.bundleID }
    var recordedThermalDeviceName: String { recordingMetadata.thermalDeviceName ?? device.modelName }
    private func knownApp(_ id: String) -> InstalledApp? {
        let listed = packages.first { $0.id == id }
        if let listed, listed.name != id || listed.icon != nil {
            var app = listed
            if app.icon == nil { app.icon = targetApps[id]?.icon }
            return app
        }
        return targetApps[id] ?? listed
    }

    var activeApp: InstalledApp? { knownApp(targetPackage).map(displayApp) }

    var applicationProgress: String? {
        guard !isArchived, connection == .online else { return nil }
        if selectedPlatform == .harmonyOS, !packages.isEmpty { return nil }
        if choosingForeground { return "正在识别前台应用…" }
        if resolvingTarget && activeApp?.icon == nil || (loadingPackages && activeApp == nil && !targetPackage.isEmpty) {
            if selectedPlatform == .harmonyOS { return "正在读取应用信息…" }
            if let app = activeApp, app.name != app.id { return "\(app.name) · 正在加载图标…" }
            return "正在加载名称和图标…"
        }
        return nil
    }

    private func resolveTarget(immediately: Bool = false) {
        targetTask?.cancel()
        targetTask = nil
        resolvingTarget = false
        let id = targetPackage, device = selectedDevice
        guard !running, !isArchived, connection == .online, validPackage, id.contains("."),
              id.utf8.count <= 255 else { return }
        let selected = activeApp
        guard selected?.icon == nil, targetApps[id] == nil else { return }
        switch selectedPlatform {
        case .android: guard catalog != nil, adb != nil else { return }
        case .iPhone: guard ios != nil else { return }
        case .harmonyOS: guard packages.isEmpty, !loadingPackages else { return }
        }
        resolvingTarget = true
        targetTask = Task { [weak self] in
            if !immediately && selected == nil {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    resolvingTarget = false
                    targetTask = nil
                }
            }
            guard selectedDevice == device, connection == .online, targetPackage == id,
                  activeApp?.icon == nil else { return }
            let resolved: InstalledApp?
            switch selectedPlatform {
            case .android:
                guard let adb, let catalog else { return }
                resolved = try? await adb.application(id, device: device, catalog: catalog)
            case .iPhone:
                resolved = try? await ios?.apps(device: device, bundle: id).first
            case .harmonyOS:
                // The list belongs to the phone and remains useful even if
                // the user edits the package field while it is loading.
                if !loadingPackages && packages.isEmpty { await Task { await self.loadPackages(for: device) }.value }
                return
            }
            guard let app = resolved, app.id == id, !Task.isCancelled,
                  selectedDevice == device, targetPackage == id, connection == .online else { return }
            targetApps[id] = app
            onAppArtwork?([app])
            if foregroundApp?.id == id { foregroundApp = app }
            updateRecordingApp(app)
        }
    }

    private func updateRecordingApp(_ app: InstalledApp) {
        guard running, app.id == recordedBundleID else { return }
        if app.name != app.id { recordingMetadata.application = app.name }
        if let version = app.version { recordingMetadata.appVersion = version }
    }

    var targetPackage: String { package.trimmingCharacters(in: .whitespacesAndNewlines) }
    var recordingDuration: Double { unloaded?.duration ?? history.recordingDuration }
    /// Whole-recording global 1% Low, matching PerfDog's summary value (J9):
    /// the last sample's cumulative 1% Low over all frame intervals collected
    /// across retained segments, excluding gaps between sources.
    var summaryLowFPS: Reading? { history.cumulativeLow }
    var canReset: Bool { !editing && !exporting && (running || hasRecording) }
    var exportRecording: SampleRecording {
        SampleRecording(platform: recordingMetadata.platform, device: recordingMetadata.device,
                        deviceModel: recordingMetadata.deviceModel,
                        osVersion: recordingMetadata.osVersion,
                        application: recordingMetadata.application,
                        appVersion: recordingMetadata.appVersion,
                        bundleID: recordingMetadata.bundleID,
                        startedAt: recordedAt, samples: history, dualCell: dualCell, removedCount: removedCount,
                        originals: timeline.originals, thermalRegionNames: recordingMetadata.thermalRegionNames,
                        thermalRecord: thermal.record)
    }

    var validPackage: Bool {
        if selectedPlatform == .harmonyOS { return HDC.validBundle(targetPackage) }
        if selectedPlatform == .iPhone, activeApp != nil { return true }
        let pattern = selectedPlatform == .iPhone
            ? #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$"#
            : #"^[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*$"#
        return targetPackage.range(of: pattern, options: .regularExpression) != nil
    }

    var awaitingHarmonyIdentity: Bool {
        selectedPlatform == .harmonyOS && device.hardwareSerial == nil
    }

    var canStart: Bool {
        guard !editing, !exporting, connection == .online, validPackage else { return false }
        switch selectedPlatform {
        case .android: return adb != nil
        case .iPhone: return ios != nil
        case .harmonyOS: return hdc != nil && !awaitingHarmonyIdentity
        }
    }

    struct LayerTarget: Equatable {
        let device: String
        let package: String
    }

    var layerTarget: LayerTarget? {
        guard selectedPlatform == .android, canStart else { return nil }
        return LayerTarget(device: selectedDevice, package: targetPackage)
    }

    var currentFPS: Reading? {
        if !running || selectedPlatform == .iPhone { return history.last?.fps }
        guard let sample = history.last else { return nil }
        if sample.fpsRevision == fpsRevision { return sample.fps }
        return Reading(detail: "正在切换 FPS 图层", layer: selectedFPSLayer)
    }

    // Harmony can follow a unique foreground page without a visible
    // graphics panel or polling RenderService for an idle device.
    var harmonyForegroundTarget: TestDevice? {
        selectedPlatform == .harmonyOS && followsForeground ? device : nil
    }

    func pollHarmonyForeground(for target: TestDevice) async {
        guard !Task.isCancelled, let hdc, !foregroundLoading, harmonyForegroundTarget == target else { return }
        let request = foregroundRequest
        guard let app = try? await readHarmonyForeground(on: target, via: hdc), !Task.isCancelled, !foregroundLoading,
              harmonyForegroundTarget == target, request == foregroundRequest,
              app != targetPackage || foregroundApp?.id != app else { return }
        updateForeground(app)
    }

    // A click can arrive while an idle poll is still waiting for HDC.
    private func readHarmonyForeground(on target: TestDevice, via hdc: HDC) async throws -> String? {
        if let read = harmonyForegroundRead, read.device == target { return try await read.task.value }
        let task = Task { try await hdc.foregroundApplication(on: target) }
        harmonyForegroundRead = (target, task)
        defer { if harmonyForegroundRead?.task == task { harmonyForegroundRead = nil } }
        return try await task.value
    }

    // The panel owns the polling task. Keep its result on this monitor only,
    // never in the recording's samples, statistics or exported metadata.
    private struct GraphicsWindow {
        var target: AndroidGraphicsProbe.Target
        let current: AndroidGraphicsProbe.Snapshot
        let collected = ContinuousClock.now
        var isFresh: Bool { collected.duration(to: .now) < .seconds(target.preview ? 4 : 3) }
    }
    @Published private var graphicsWindow: GraphicsWindow?
    private var finalGraphics: (target: AndroidGraphicsProbe.Target, value: GraphicsEnhancement)?
    private var graphicsTarget: AndroidGraphicsProbe.Target {
        .init(device: device, package: targetPackage, layer: selectedFPSLayer ?? currentFPS?.layer,
              record: recordID, revision: fpsRevision, preview: !running && !hasRecording)
    }

    var graphicsProbe: AndroidGraphicsProbe? {
        guard !isArchived, connection == .online, device.platform == .android,
              running || (!hasRecording && (targetPackage.isEmpty || validPackage)),
              followsForeground || AndroidGraphicsProbe.canPreviewForeground(device), let adb else { return nil }
        if !followsForeground && (device.transportID == nil || device.hardwareSerial?.isEmpty != false) {
            return nil
        }
        return AndroidGraphicsProbe(adb: adb, target: graphicsTarget)
    }

    // A panel may be recreated when switching between one and several phones.
    // Reuse the same monitor's fresh observation without extending its lifetime.
    func graphicsBaseline(for target: AndroidGraphicsProbe.Target) -> AndroidGraphicsProbe.Snapshot? {
        guard let window = graphicsWindow, window.isFresh, graphicsProbe?.target == target else { return nil }
        return window.target == target ? window.current : nil
    }

    /// Use the same foreground read even on phones without enhancement
    /// counters. A manual selection or recording always wins a race with it.
    func observePanel(_ observation: AndroidGraphicsProbe.Observation?,
                      for target: AndroidGraphicsProbe.Target) {
        guard !Task.isCancelled, graphicsProbe?.target == target else { return }
        if target.preview, followsForeground, !foregroundLoading, let app = observation?.foreground,
           app != targetPackage {
            updateForeground(app)
            // A query for the former target stops at the focus check. A
            // first, untargeted query can already contain valid game data.
            if target.package.isEmpty, targetPackage == app, let current = observation?.snapshot,
               current.package == app {
                observeGraphics(current, for: graphicsTarget)
            }
            return
        }
        observeGraphics(observation?.snapshot, for: target)
    }

    func observeGraphics(_ current: AndroidGraphicsProbe.Snapshot?,
                         for target: AndroidGraphicsProbe.Target) {
        guard graphicsProbe?.target == target else { return }
        guard let current else {
            graphicsWindow = nil
            return
        }
        graphicsWindow = GraphicsWindow(target: target, current: current)
    }

    var graphicsReading: GraphicsEnhancement? {
        guard connection == .online else { return nil }
        if !running && hasRecording {
            guard let finalGraphics, finalGraphics.target == graphicsTarget else { return nil }
            return finalGraphics.value
        }
        guard let window = graphicsWindow, window.target == graphicsTarget, window.isFresh else { return nil }
        return window.current.state
    }

    func selectFPSLayer(_ layer: String?) {
        guard layer != selectedFPSLayer, layer.map(fpsLayers.contains) ?? true else { return }
        selectedFPSLayer = layer
        fpsRevision += 1
    }

    private func resetLayers() {
        selectFPSLayer(nil)
        layerRequest = nil
        fpsLayers = []
        layerMessage = ""
        refreshingLayers = false
        layerRefreshInFlight = false
    }

    func watchLayers(for target: LayerTarget?) async {
        guard let target else { return }
        // Give typed package names a short debounce before querying SurfaceFlinger.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, layerTarget == target else { return }
        await refreshLayers(for: target, userInitiated: false)
    }

    func refreshLayers(for target: LayerTarget?, userInitiated: Bool = true) async {
        guard !Task.isCancelled, let target, target == layerTarget, let adb,
              !layerRefreshInFlight else { return }
        let request = UUID()
        layerRequest = request
        layerRefreshInFlight = true
        if userInitiated { refreshingLayers = true }
        defer {
            if layerRequest == request {
                layerRefreshInFlight = false
                if userInitiated { refreshingLayers = false }
            }
        }

        do {
            let layers = try await Sampler.layers(adb: adb, device: target.device, package: target.package)
            guard layerRequest == request, layerTarget == target, !Task.isCancelled else { return }
            fpsLayers = layers
            layerMessage = layers.isEmpty ? "没有可选图层 · 请在手机上打开应用" : ""
        } catch is CancellationError {
            return
        } catch {
            guard layerRequest == request, layerTarget == target else { return }
            layerMessage = "无法刷新 FPS 图层"
        }
    }

    var pickerConnectionMessage: String? {
        switch connection {
        case .online: nil
        case .checking: "正在核对设备连接…"
        case .offline: "设备已断开，请重新连接。"
        }
    }

    func reuseHarmonyPackages(from source: Monitor) {
        guard selectedPlatform == .harmonyOS, source.selectedPlatform == .harmonyOS,
              !isArchived, !source.isArchived, source.connection == .online,
              let serial = device.hardwareSerial, serial == source.device.hardwareSerial,
              packages.isEmpty, !source.packages.isEmpty else { return }
        // A new transport always revalidates its own copy on first use.
        packages = source.packages
    }

    private func requestPickerPackages() {
        guard !loadingPackages else { return }
        if !packages.isEmpty {
            guard selectedPlatform == .harmonyOS else { return }
            if let updated = harmonyCatalogUpdated, updated.duration(to: .now) < .seconds(10) { return }
        }
        // A row can be chosen and the popover dismissed before its label arrives.
        let id = selectedDevice
        Task { await self.loadPackages(for: id) }
    }

    func prepareApplicationPicker(afterForegroundAttempt: Bool) async {
        guard !running, connection == .online, !Task.isCancelled else { return }
        // The Harmony foreground button already started both reads in parallel.
        if selectedPlatform == .harmonyOS && afterForegroundAttempt { return }
        requestPickerPackages()
        await refreshForegroundApp()
    }

    func loadPackages(for device: String) async {
        guard selectedDevice == device, !device.isEmpty, connection == .online, !loadingPackages else { return }
        packageTask?.cancel()
        let request = UUID()
        packageRequest = request
        packageMessage = ""
        loadingPackages = true
        defer {
            if packageRequest == request {
                packageTask = nil
                loadingPackages = false
            }
        }
        let devicePlatform = selectedPlatform
        // Single retry layer for the whole load. Individual ADB commands have
        // bounded timeouts and don't retry on their own, so worst-case wait
        // stays predictable instead of multiplying nested timeouts.
        let attempts = devicePlatform == .android ? 3 : 1
        var lastError: String?
        var partial: [InstalledApp]?
        for attempt in 0..<attempts {
            do {
                switch devicePlatform {
                case .android:
                    guard let adb else { return }
                    let result = try await adb.applications(device: device, catalog: catalog)
                    guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
                    if result.complete {
                        applyPackages(result.apps)
                        return
                    }
                    partial = result.apps
                    lastError = result.catalogError
                    // A few inaccessible packages should not delay every usable row.
                    if result.apps.contains(where: { $0.name != $0.id }) {
                        applyPackages(result.apps)
                        packageMessage = result.catalogError ?? ""
                        return
                    }
                case .iPhone, .harmonyOS:
                    let source = self.device
                    let query: Task<[InstalledApp], Error>
                    if devicePlatform == .harmonyOS {
                        guard let hdc else { return }
                        query = Task { try await hdc.apps(on: source) }
                    } else {
                        guard let ios else { return }
                        query = Task { try await ios.apps(device: device) }
                    }
                    packageTask = query
                    let result = try await withTaskCancellationHandler {
                        try await query.value
                    } onCancel: { query.cancel() }
                    guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
                    if devicePlatform == .harmonyOS {
                        guard source.hardwareSerial == self.device.hardwareSerial else { return }
                        harmonyCatalogUpdated = .now
                    }
                    applyPackages(result)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
                if devicePlatform == .harmonyOS {
                    if case CommandError.timeout = error {
                        packageMessage = packages.isEmpty ? "应用列表查询超时，请重试。" : "应用列表查询超时，已保留上次列表。"
                    } else {
                        packageMessage = (error as? HarmonyAppIssue)?.errorDescription ?? "应用列表查询失败，请检查调试授权后重试。"
                    }
                    return
                }
                lastError = error.localizedDescription
            }
            if attempt < attempts - 1 {
                // Wireless ADB can briefly go offline and come back; retry instead of
                // leaving the picker empty just because an attempt hit a gap.
                try? await Task.sleep(for: .milliseconds(1500))
                if Task.isCancelled { return }
            }
        }
        guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
        if let partial {
            applyPackages(partial)
            packageMessage = "部分应用仅显示包名"
                + (lastError.map { " · \($0)" } ?? "")
        } else if let lastError {
            packageMessage = "应用列表加载失败 · \(lastError)"
        }
    }

    private func applyPackages(_ result: [InstalledApp]) {
        // Keep a good label/icon through a partial refresh on a slow link.
        let previous = Dictionary(packages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        packages = result.map { app in
            guard let prior = targetApps[app.id] ?? previous[app.id] else { return app }
            if app.name == app.id, app.icon == nil { return prior }
            var merged = app
            if merged.icon == nil { merged.icon = prior.icon }
            return merged
        }
        onAppArtwork?(packages)
        if let app = activeApp { updateRecordingApp(app) }
        if let foregroundApp, let match = knownApp(foregroundApp.id) {
            self.foregroundApp = match
        }
        if packages.isEmpty { packageMessage = "未找到可选应用，可手动输入应用标识。" }
    }

    private func invalidateForeground() {
        harmonyForegroundRead?.task.cancel()
        harmonyForegroundRead = nil
        foregroundRequest = nil
        foregroundApp = nil
        foregroundMessage = ""
        foregroundLoading = false
        choosingForeground = false
    }

    private func updateForeground(_ app: String, select: Bool = false) {
        if select || followsForeground {
            let same = package == app
            choosePackage(app, follow: true)
            if select, same, !resolvingTarget { resolveTarget(immediately: true) }
        }
        foregroundMessage = ""
        foregroundApp = knownApp(app) ?? InstalledApp(id: app, name: app)
    }

    @discardableResult
    func refreshForegroundApp(select: Bool = false) async -> Bool {
        guard !running, connection == .online, selectedPlatform != .iPhone, !Task.isCancelled else { return false }
        // A reopened picker can take over a cancelled view's in-flight read.
        // Never supersede a foreground button that is choosing a target.
        if selectedPlatform == .harmonyOS, choosingForeground { return false }
        let device = selectedDevice
        let request = UUID()
        foregroundRequest = request
        let platform = selectedPlatform
        foregroundMessage = ""
        foregroundLoading = true
        choosingForeground = select
        defer {
            if foregroundRequest == request {
                foregroundLoading = false
                choosingForeground = false
            }
        }
        var packageName: String?
        var failure = ""
        switch platform {
        case .android:
            guard let adb else { return false }
            packageName = await adb.foregroundPackage(device: device)
        case .harmonyOS:
            guard let hdc else { return false }
            if select { requestPickerPackages() }
            let source = self.device
            do {
                packageName = try await readHarmonyForeground(on: source, via: hdc)
                if packageName == nil { failure = "未识别到前台应用，请打开应用或从列表选择。" }
            } catch is CancellationError {
                return false
            } catch CommandError.timeout {
                failure = "前台查询超时，请重试。"
            } catch {
                failure = (error as? HarmonyAppIssue)?.errorDescription ?? "前台查询失败，请检查调试授权后重试。"
            }
            guard source.hardwareSerial == self.device.hardwareSerial else { return false }
        case .iPhone:
            // The current iOS bridge has no reliable foreground-application query.
            packageName = nil
        }
        guard foregroundRequest == request, !running, connection == .online, selectedDevice == device, !Task.isCancelled else { return false }
        guard let packageName, !packageName.isEmpty else {
            foregroundApp = nil
            foregroundMessage = failure
            return false
        }
        updateForeground(packageName, select: select)
        return true
    }

    private var connectionLeases: [DeviceLease] = []

    func start(thermalDeviceName: String? = nil) {
        guard canStart, !running else { return }
        let leases: [DeviceLease]
        do {
            leases = device.platform == .iPhone ? [] : try DeviceLease.reading(
                device.physicalID, endpoint: device.isWireless ? ADB.hostPart(device.id) : nil)
        } catch {
            sessionMessage = error.localizedDescription
            return
        }
        invalidateForeground()
        sessionMessage = ""
        if hasRecording {
            guard let onArchive else { return }
            onArchive(archivedRecording())
        }
        connectionLeases = leases
        beginRecording(thermalDeviceName: thermalDeviceName)
        switch selectedPlatform {
        case .android:
            guard let adb else { return }
            startPolling(Sampler(adb: adb, device: selectedDevice, package: targetPackage))
        case .harmonyOS:
            guard let hdc else { return }
            startPolling(HarmonySampler(hdc: hdc, device: device, package: targetPackage))
        case .iPhone:
            startIOS()
        }
    }

    // One dashboard owns its sampling choices. Changing another device never
    // reconfigures a running session or an archived recording.
    @Published var optionalMetrics: Set<OptionalMetric> = [] {
        didSet {
            timeline.configure(optionalMetrics)
            sampleRevision &+= 1
            if oldValue.contains(.cpu) != optionalMetrics.contains(.cpu) {
                iosResetControl?.setCPU(optionalMetrics.contains(.cpu))
                harmonyStream?.close()
            }
        }
    }

    private(set) var capabilities = CaptureCapabilities()
    private func beginRecording(thermalDeviceName: String?) {
        finalGraphics = nil
        graphicsWindow = nil
        invalidateVerification()
        flushDelivery(discard: true)
        capabilities = CaptureCapabilities()
        let deviceName = device.name
        let app = activeApp
        let appName = app?.name ?? targetPackage
        let details = Self.deviceDetails(device)
        recordingMetadata = RecordingMetadata(platform: selectedPlatform.rawValue, device: deviceName,
                                              deviceModel: details.model, osVersion: details.os,
                                              application: appName, appVersion: app?.version ?? "",
                                              bundleID: targetPackage, startedAt: Date(),
                                              thermalDeviceName: thermal.enabled ? thermalDeviceName ?? device.modelName : nil)
        if selectedPlatform == .iPhone {
            recordingMetadata.referenceDevice = AppleReference.fingerprint(device.id)
        }
        timeline.clear()
        sampleRevision &+= 1
        lastExport = nil
        exportMessage = ""
        chartInteraction.reset()
        sampleBaseSeconds = nil
        pendingSamplerReset = false
        pendingIOSReset = nil
        lastHeartbeat = nil
    }

    private static func deviceDetails(_ device: TestDevice?) -> (model: String, os: String) {
        guard let device else { return ("", "") }
        if device.platform == .iPhone {
            return (device.modelCode ?? device.name, device.osVersion ?? device.iOSVersion ?? "")
        }
        return (device.modelCode ?? "", device.osVersion ?? "")
    }

    /// A real transport interruption is handled by the existing identity-checked
    /// reconnect logic. Keep the same cursor across transport ID changes.
    private func cachedAndroid(start: Double, archive: URL) async {
        guard let recorders = adb?.activeRecorders else { return }
        recorders.enter()
        defer { recorders.leave() }
        while !Task.isCancelled, let initial = adb {
            let worker = AndroidRecorder(package: targetPackage, layer: selectedFPSLayer)
            let generation = resetGeneration
            let originalDevice = selectedDevice
            let revision = fpsRevision
            var endpoint = (initial, originalDevice)
            do {
                let before = ProcessInfo.processInfo.systemUptime
                let origin = try await worker.start(initial, originalDevice, archive: archive, metrics: optionalMetrics)
                guard !Task.isCancelled else { throw CancellationError() }
                let ready = ProcessInfo.processInfo.systemUptime
                let offset = (before + ready) / 2 - start
                let anchor = Date().addingTimeInterval(offset - (ready - start))
                var ring = DeviceRing(token: worker.token, origin: origin)
                var cadence = CaptureSchedule()
                var retry = CacheRetry()
                cachedThrough = retry.deadline
                while !Task.isCancelled, generation == resetGeneration, worker.layer == selectedFPSLayer {
                    if connection == .online, let current = adb {
                        endpoint = (current, selectedDevice)
                        let link = linkRevision
                        let sent = ProcessInfo.processInfo.systemUptime
                        do {
                            let text = try await worker.pull(current, selectedDevice, from: ring.next, metrics: optionalMetrics)
                            guard !Task.isCancelled, generation == resetGeneration, worker.layer == selectedFPSLayer,
                                  link == linkRevision, connection == .online else { continue }
                            if text.hasPrefix("EXPIRED") { break }
                            let rtt = ProcessInfo.processInfo.systemUptime - sent
                            let rows = try text.hasPrefix("WAIT") ? [] : ring.decode(text, revision: revision, offset: offset, latency: rtt)
                            guard retry.received(rows: rows.count) else { break }
                            if !rows.isEmpty {
                                cachedThrough = retry.deadline
                                if !sessionMessage.isEmpty { sessionMessage = "" }
                                for sample in rows {
                                    append(sample, sampledAt: anchor.addingTimeInterval(sample.seconds - offset))
                                }
                            }
                        } catch {
                            if Task.isCancelled { break }
                            sessionMessage = "取数延迟，正在等待设备补传…"
                            // An unreachable link is not proof the phone stopped
                            // recording. Only count malformed replies on a live link.
                            guard link == linkRevision, connection == .online else { continue }
                            guard retry.shouldWait(after: error) else { break }
                        }
                    }
                    await cadence.wait()
                }
            } catch {
                if !Task.isCancelled { sessionMessage = "设备缓存不可用，使用直接采集" }
            }
            let (transport, target) = endpoint
            await Task.detached { await worker.stop(transport, target) }.value
            guard !Task.isCancelled else { return }
            cachedThrough = nil
            if generation == resetGeneration && worker.layer == selectedFPSLayer {
                fpsRevision += 1
                sessionMessage = "设备缓存不可用，使用直接采集"
                return
            }
            pendingSamplerReset = false
        }
    }

    /// One device clock and one read-only, identity-bound shell. Keep draining
    /// a working stream through discovery misses. A new transport must prove
    /// its serial and frame overlap before it can resume the old timeline.
    private func streamHarmony(start: Double, hdc: HDC) async {
        var cursor = 0
        var checkpoint: HarmonyStream.Checkpoint?
        var generation = resetGeneration
        var failures = 0
        var unmatched = 0
        while running, !Task.isCancelled {
            if generation != resetGeneration {
                generation = resetGeneration
                cursor = 0
                checkpoint = nil
                failures = 0
                unmatched = 0
            }
            let endpoint = device, link = linkRevision
            let cpu = optionalMetrics.contains(.cpu)
            func current() -> Bool {
                running && !Task.isCancelled && generation == resetGeneration && link == linkRevision &&
                    selectedDevice == endpoint.id && device.hardwareSerial == endpoint.hardwareSerial &&
                    cpu == optionalMetrics.contains(.cpu)
            }
            let resolver = HarmonySampler(hdc: hdc, device: endpoint, package: targetPackage)
            let target = await resolver.streamTarget()
            guard current() else { continue }
            pendingSamplerReset = false
            let worker: HarmonyStream
            do {
                worker = try HarmonyStream(hdc: hdc, device: endpoint, package: targetPackage,
                                           target: target, cpu: cpu, revision: fpsRevision, start: start,
                                           previous: checkpoint)
            } catch { break }
            harmonyStream = worker
            var received = 0
            var reselect = false
            var identityMismatch = false
            do {
                listen: for try await _ in worker.inbox.ready {
                    while let item = worker.inbox.next() {
                        guard current(), harmonyStream === worker, let index = item.sequence else { break listen }
                        let row = item.value
                        let interrupted = (received == 0 && cursor > 0 && !row.joined) || item.lost > 0
                        if interrupted { fpsRevision += 1 }
                        var sample = row.sample
                        sample.fpsRevision = fpsRevision
                        let age = item.age
                        sample.delivery = DeliveryInfo(source: "HDC", sequence: cursor + index,
                                                       latency: row.latency, buffered: age, recovered: age >= 1,
                                                       missing: item.lost, disconnected: interrupted)
                        append(sample, sampledAt: row.sampledAt)
                        checkpoint = row.checkpoint
                        received = index + 1
                        cachedThrough = ContinuousClock.now.advanced(by: .seconds(120))
                        if !sessionMessage.isEmpty { sessionMessage = "" }
                        if row.reselect { reselect = true; break listen }
                    }
                }
            } catch HarmonyStream.Failure.identity {
                identityMismatch = true
            } catch {
                // EOF, timeouts and broken records only end this shell.
            }
            worker.close()
            if harmonyStream === worker { harmonyStream = nil }
            cursor += received
            guard current() else { continue }
            if identityMismatch {
                stop()
                sessionMessage = "Harmony 设备身份不符，已停止采集。"
                return
            }
            if reselect {
                unmatched = received == 1 ? unmatched + 1 : 0
                if unmatched >= 3 { break }
                continue
            }
            // On unsupported shells retain the original polling sampler.
            // A previously authenticated session can recover for up to 120s.
            failures = received > 1 ? 0 : failures + 1
            if cursor == 0 || !awaitingHarmonyStream || failures >= 3 && connection == .online { break }
            sessionMessage = "正在恢复 Harmony 采集…"
            try? await Task.sleep(for: .seconds(1))
        }
        guard running, !Task.isCancelled else { return }
        fpsRevision += 1
        cachedThrough = nil
        sessionMessage = "连续采样不可用，已切换为逐秒读取"
    }

    private func startPolling(_ initial: any PollingSampler) {
        running = true
        let startingRevision = linkRevision
        session = Task {
            if selectedPlatform == .harmonyOS, let hdc {
                let version = await hdc.version(device: selectedDevice, package: targetPackage)
                guard !Task.isCancelled else { return }
                if let version { recordingMetadata.appVersion = version }
            }
            let start = ProcessInfo.processInfo.systemUptime
            var sampler = initial
            if selectedPlatform == .harmonyOS, let hdc, device.hardwareSerial != nil {
                await streamHarmony(start: start, hdc: hdc)
                guard running, !Task.isCancelled else { return }
                sampler = HarmonySampler(hdc: hdc, device: device, package: targetPackage)
            }
            if selectedPlatform == .android, device.isWireless, let recorderArchive {
                await cachedAndroid(start: start, archive: recorderArchive)
                guard !Task.isCancelled, let adb else { return }
                sampler = Sampler(adb: adb, device: selectedDevice, package: targetPackage)
            }
            var boundRevision = selectedPlatform == .harmonyOS ? startingRevision : linkRevision
            var frameTask = (sampler as? Sampler).map { android in
                Task { await android.pollFrames() }
            }
            var frameJobs: [Task<Void, Never>] = []
            defer {
                frameTask?.cancel()
                frameJobs.forEach { $0.cancel() }
            }
            var cadence = CaptureSchedule()
            while !Task.isCancelled {
                let generation = resetGeneration
                if boundRevision != linkRevision, let adb, selectedPlatform == .android {
                    frameTask?.cancel()
                    if connection == .checking {
                        let missing = Reading(detail: "无线连接中断，等待恢复")
                        append(Sample(id: history.count, seconds: ProcessInfo.processInfo.systemUptime - start,
                                      fps: missing, fpsRevision: fpsRevision, cpu: missing, lowFPS: missing,
                                      power: missing, wirelessGap: true), sampledAt: Date())
                        await cadence.wait()
                        continue
                    }
                    // Preserve the recording clock and leases but discard all old baselines.
                    let next = Sampler(adb: adb, device: selectedDevice, package: targetPackage)
                    sampler = next
                    boundRevision = linkRevision
                    frameTask = Task { await next.pollFrames() }
                }
                if pendingSamplerReset || (selectedPlatform == .harmonyOS && boundRevision != linkRevision) {
                    pendingSamplerReset = false
                    if sampler is HarmonySampler, let hdc {
                        boundRevision = linkRevision
                        frameJobs.forEach { $0.cancel() }
                        frameJobs.removeAll()
                        sampler = HarmonySampler(hdc: hdc, device: device, package: targetPackage)
                    } else {
                        await sampler.resetSamplingState()
                    }
                    guard !Task.isCancelled, generation == resetGeneration else { continue }
                }
                let tick = ProcessInfo.processInfo.systemUptime
                let sampledAt = Date()
                let layer = selectedFPSLayer
                let revision = fpsRevision
                let requested = optionalMetrics
                let harmony = sampler is HarmonySampler
                let prior = frameJobs.last
                let read = { @MainActor [self, sampler, boundRevision] in
                    let readings = await sampler.readings(layer: layer, revision: revision, metrics: requested)
                    let latency = ProcessInfo.processInfo.systemUptime - tick
                    // Commit in capture order even when one HDC lane finishes late.
                    await prior?.value
                    guard !Task.isCancelled, running, generation == resetGeneration,
                          boundRevision == linkRevision else { return }
                    let frames = readings.frames
                    let fps = revision == fpsRevision ? frames.fps : Reading(detail: "正在切换 FPS 图层")
                    let waiting = revision != fpsRevision || (harmony && fps.value == nil)
                    let geometry = revision == fpsRevision ? frames.geometry : nil
                    append(Sample(id: history.count, seconds: tick - start, fps: fps,
                                  fpsRevision: revision, cpu: readings.cpu,
                                  lowFPS: Reading(detail: waiting ? fps.detail : "等待 100 个有效帧间隔"),
                                  power: readings.power,
                                  frameIntervalsNS: revision == fpsRevision ? frames.intervals : [],
                                  continuousAndroidIntervals: harmony ? nil : true,
                                  frameSegment: frames.segment, batchInfo: revision == fpsRevision ? frames.info : nil,
                                  cpuRequested: requested.contains(.cpu) || (!harmony && requested.contains(.hardware)),
                                  temperatureRequested: !harmony && requested.contains(.temperature),
                                  gameOutput: geometry?.output, gameDisplay: geometry?.display,
                                  hardware: frames.hardware,
                                  delivery: DeliveryInfo(source: harmony ? "HDC" : "ADB", latency: latency)), sampledAt: sampledAt)
                }
                if harmony {
                    // The wireless lane has at most a 3.8 s budget. Keep the
                    // work bounded without generating catch-up samples.
                    frameJobs.append(Task { await read() })
                    if frameJobs.count >= 4 { await frameJobs.removeFirst().value }
                } else {
                    await read()
                }
                await cadence.wait()
            }
        }
    }

    private func startIOS() {
        iosPower = IOSPowerTracker()
        guard let ios else { return }
        let device = selectedDevice
        let bundle = targetPackage
        sessionMessage = "正在连接 iPhone 开发者诊断服务…"
        let control = IOSSampleControl()
        iosResetControl = control
        running = true
        session = Task {
            do {
                // No verified enhancement route on iOS. Keep the optional
                // Metal size trace out of normal frame and power sampling.
                try await ios.sample(device: device, bundle: bundle, control: control, cpu: optionalMetrics.contains(.cpu)) { event in
                    await self.consume(event, control: control)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, iosResetControl === control else { return }
                stop()
                sessionMessage = error.localizedDescription
            }
        }
    }

    private func consume(_ event: IOSBridge.Event, control: IOSSampleControl) {
        guard !Task.isCancelled, running, iosResetControl === control else { return }
        if event.isChannelRecovery {
            // One attempt includes backoff, a 15 s open and a 20 s first row.
            iosRecoveryDeadline = ContinuousClock.now.advanced(by: .seconds(42))
            sessionMessage = event.status ?? "正在恢复 iPhone 采集…"
            return
        }
        if event.buffering == true {
            sessionMessage = event.status ?? "等待 iPhone 返回采样数据…"
            return
        }
        if let resetID = event.resetID {
            guard resetID == pendingIOSReset else { return }
            pendingIOSReset = nil
            iosPower = IOSPowerTracker()
            sessionMessage = "等待重置后的首个样本…"
            return
        }
        guard pendingIOSReset == nil else { return }
        sessionMessage = event.status ?? ""
        guard let elapsed = event.elapsed, elapsed.isFinite else { return }
        let resumed = iosRecoveryDeadline != nil
        if iosRecoveryDeadline != nil {
            iosRecoveryDeadline = nil
            misses = 0
            if connection == .checking { connection = .online }
        }
        lastHeartbeat = Date()
        let battery = iosPower.consume(event, elapsed: elapsed)
        let sample = Sample(
            id: history.count, seconds: elapsed,
            fps: Reading(value: event.gameFPS, detail: event.gameFPSStatus ??
                (event.frameProbeVerified == true ? "应用呈现 · 已核对帧格式和时钟" : "应用进程 · 实际呈现")),
            fpsRevision: event.gameSegment ?? 0,
            cpu: optionalMetrics.contains(.cpu) ? Reading(value: event.cpu, detail: "整机 CPU · 所有核心平均") : .disabled,
            lowFPS: Reading(value: event.gameLowFPS, detail: event.gameLowFPS == nil
                ? event.gameFPSStatus ?? "等待 100 个有效帧间隔"
                : "全程累计 · 最慢 1% 帧间隔"),
            power: battery,
            frameIntervalsNS: event.gameIntervalsNS,
            continuousIOSIntervals: event.confirmedLongIntervals,
            batchInfo: FrameBatchInfo.ios(event), powerSequence: event.powerSequence,
            powerUpdatedAt: event.powerUpdatedAt,
            applicationPID: event.pid, applicationExecutable: event.applicationExecutable,
            delivery: DeliveryInfo(source: "iOS Instruments", sequence: event.deliverySequence,
                                   buffered: event.deliveryDelay ?? 0, recovered: (event.deliveryDelay ?? 0) > 1,
                                   missing: event.deliveryLost ?? 0, disconnected: resumed || (event.deliveryLost ?? 0) > 0)
        )
        let timestamp = event.sampledAt.map { Date(timeIntervalSince1970: $0) } ?? Date()
        append(sample, sampledAt: timestamp)
    }

    private func append(_ sample: Sample, sampledAt: Date) {
        if sampleBaseSeconds == nil {
            recordingMetadata.startedAt = sampledAt
            sampleBaseSeconds = sample.seconds
        }
        var raw = sample
        raw.seconds = max(0, sample.seconds - (sampleBaseSeconds ?? 0))
        raw.capturedAt = sampledAt
        raw.receivedAt = Date()
        raw.cpuRequested = sample.cpuRequested ?? (optionalMetrics.contains(.cpu) && sample.cpu.detail != Reading.disabled.detail)
        raw.temperatureRequested = sample.temperatureRequested ?? (selectedPlatform == .android && optionalMetrics.contains(.temperature))
        if raw.temperatureRequested != true { raw.power.temperatureC = nil }
        raw.batteryCelsius = raw.power.temperatureC
        commit(queue.offer(raw))
        if !queue.waiting {
            flushTask?.cancel()
            flushTask = nil
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.flushDelivery()
            }
        }
    }

    private func flushDelivery(discard: Bool = false) {
        flushTask?.cancel()
        flushTask = nil
        if !discard { commit(queue.release(force: true)) }
        if discard || !running { queue = DeliveryQueue() }
    }

    private func commit(_ rows: [Sample]) {
        guard !rows.isEmpty else { return }
        objectWillChange.send()
        for var raw in rows {
            if selectedPlatform != .iPhone { raw.powerSequence = UInt64(timeline.originals.count) }
            raw.profile = capabilities.observe(raw, device: device)
            for var part in raw.splitFrames(after: timeline.originals.last) {
                // Resolve temperatures after splitting buffered FPS batches. Arrival
                // time and the edited display clock need not match capture time.
                if let time = part.capturedAt { part.thermalPeaks = thermal.takePeaks(at: time) }
                timeline.append(part)
            }
        }
        checkpoint()
        sampleRevision &+= 1
    }

    func deleteSelection() async {
        guard let range = selectedRange else { return }
        await edit(.delete(range))
    }

    func undoDeletion() async {
        guard canUndoDeletion else { return }
        await edit(.undo)
    }

    private func edit(_ change: RecordingTimeline.Edit) async {
        guard !editing, !exporting else { return }
        invalidateVerification()
        editing = true
        defer { editing = false }
        let original = timeline
        var updated = await Task.detached(priority: .userInitiated) {
            var result = original
            result.apply(change)
            return result
        }.value
        updated.catchUp(with: timeline)
        updated.configure(optionalMetrics)
        timeline = updated
        finalGraphics = nil
        editRevision &+= 1
        checkpoint()
        sampleRevision &+= 1
        chartInteraction.reset()
        exportMessage = ""
        onStateChange?()
    }

    // Keep the value-typed timeline (including undo history) without retaining a device bridge.
    private func archivedRecording() -> Monitor {
        let record = Monitor(device: device, adb: nil, ios: nil, catalog: nil)
        record.isArchived = true
        record.connection = .offline
        record.draftPackage = recordedBundleID
        record.packages = knownApp(recordedBundleID).map { [$0] } ?? []
        record.recordingMetadata = recordingMetadata
        record.frameVerification = frameVerification
        record.timeline = timeline
        var displayed = optionalMetrics
        if displayed.remove(.hardware) != nil { displayed.insert(.cpu) }
        record.optionalMetrics = displayed
        record.recordID = recordID
        record.thermal.restore(thermal.record)
        thermal.restore(nil)
        recordID = UUID()
        record.sampleRevision = sampleRevision
        record.lastExport = lastExport
        record.exportMessage = exportMessage
        record.selectedRange = selectedRange
        record.chartInteraction.viewport = chartInteraction.viewport
        record.onStateChange = onStateChange
        return record
    }

    func resetRecording() {
        guard canReset, retireRecording() else { return }
        clearRecording()
        if running { beginThermal(at: Date()) }
    }

    private func clearRecording() {
        finalGraphics = nil
        graphicsWindow = nil
        invalidateVerification()
        flushDelivery(discard: true)
        capabilities = CaptureCapabilities()
        resetGeneration += 1
        timeline.clear()
        lastExport = nil
        sampleRevision &+= 1
        chartInteraction.reset()
        exportMessage = ""
        sampleBaseSeconds = nil
        sessionMessage = ""
        guard running else { return }
        if selectedPlatform != .iPhone {
            pendingSamplerReset = true
            harmonyStream?.close()
        } else {
            let generation = resetGeneration
            pendingIOSReset = generation
            iosResetControl?.requestReset(generation)
            sessionMessage = "正在重置 iPhone 采集…"
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.pendingIOSReset == generation else { return }
                self.sessionMessage = "尚未收到重置确认，已暂停记录。可重试重置或停止采集。"
            }
        }
    }

    func export(to url: URL) async {
        await export { _ in url }
    }

    func export(format: FrameExport = .report, onFailure: ((String) -> Void)? = nil, chooseDestination: (SampleRecording) -> URL?) async {
        guard !exporting, !editing, sampleCount > 0 else { return }
        exporting = true
        let archivedHeader = unloaded
        defer {
            exporting = false
            if let archivedHeader, unloaded == nil, shouldUnload?(self) == true,
               matchesCheckpoint(archivedHeader) {
                unloaded = archivedHeader
                timeline.clear()
            }
        }
        do {
            try await loadRecording()
            guard !history.isEmpty, !Task.isCancelled else { return }
            let snapshot = exportRecording
            let state = timeline.exportState
            guard let url = chooseDestination(snapshot) else { return }
            try await Task.detached(priority: .userInitiated) {
                try format.write(snapshot, to: url)
            }.value
            // Samples may have arrived while the workbook was being written.
            if format != .csv { lastExport = state }
            checkpoint()
            exportSuccessRevision &+= 1
            exportMessage = "已导出 \(snapshot.samples.count) 条记录 · \(url.lastPathComponent)"
        } catch {
            exportMessage = "导出失败：\(error.localizedDescription)"
            onFailure?(error.localizedDescription)
        }
    }

    var canVerifyFrames: Bool {
        running && !isArchived && connection == .online && !editing && !verifyingFrames &&
            !pendingSamplerReset && pendingIOSReset == nil && validPackage
    }

    var canImportInstruments: Bool {
        selectedPlatform == .iPhone && !running && !verifyingFrames && !editing && !history.isEmpty
    }

    func importInstruments(_ urls: [URL]) {
        guard canImportInstruments, !urls.isEmpty else { return }
        guard urls.count <= 2 else {
            verificationMessage = "每次可选择一份 Game Performance 和一份 Power Profiler 轨迹。"
            return
        }
        let id = recordID, revision = sampleRevision
        let snapshot = exportRecording, fingerprint = recordingMetadata.referenceDevice
        verificationMessage = ""
        verifyingFrames = true
        verification = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.verifyingFrames = false
                    self?.verification = nil
                }
            }
            var errors: [String] = []
            for url in urls {
                do {
                    let result = try await AppleReference.compare(url, fingerprint: fingerprint, recording: snapshot)
                    try Task.checkCancellation()
                    guard let self, self.recordID == id, self.sampleRevision == revision, !self.running else { return }
                    var report = self.frameVerification ?? FrameVerification(scope: .partial, method: "Instruments",
                        bundle: snapshot.bundleID, seconds: nil, appFPS: nil, referenceFPS: nil,
                        note: "已导入独立录制的官方轨迹。", recordingPowerAtCheck: self.metricIndex.powerCadence.summary)
                    var imports = report.instruments ?? []
                    imports.removeAll { $0.kind == result.kind }
                    imports.append(result)
                    report.instruments = imports
                    self.frameVerification = report
                } catch {
                    guard !Task.isCancelled else { return }
                    errors.append(String(error.localizedDescription.prefix(180)))
                }
            }
            if !Task.isCancelled { self?.verificationMessage = errors.joined(separator: "\n") }
        }
    }

    private func invalidateVerification() {
        verification?.cancel()
        verification = nil
        verifyingFrames = false
        frameVerification = nil
        verificationMessage = ""
    }

    /// Opt-in and bounded. The capture runs off the UI actor and has no way
    /// to write to the measurement timeline. A new recording never inherits it.
    func verifyFrames(capture: @escaping @Sendable (TestDevice, String, ADB?, HDC?, IOSBridge?) async throws -> FrameTrace =
                      { try await FrameTrace.capture($0, bundle: $1, adb: $2, hdc: $3, ios: $4) }) {
        guard canVerifyFrames else { return }
        let target = device, app = recordedBundleID, revision = fpsRevision
        let link = linkRevision, id = recordID
        invalidateVerification()
        verifyingFrames = true
        verification = Task { [weak self, adb, hdc, ios] in
            defer {
                if !Task.isCancelled {
                    self?.verifyingFrames = false
                    self?.verification = nil
                }
            }
            do {
                try Task.checkCancellation()
                let trace = try await capture(target, app, adb, hdc, ios)
                // Let the normal sampler flush its last complete window.
                try await Task.sleep(for: .milliseconds(1400))
                guard let snapshot = self?.exportRecording else { return }
                let calculation = Task.detached(priority: .userInitiated) {
                    try FrameVerification.compare(trace, recording: snapshot)
                }
                let result = try await withTaskCancellationHandler {
                    try await calculation.value
                } onCancel: { calculation.cancel() }
                try Task.checkCancellation()
                guard let self, self.running, self.connection == .online, self.recordID == id,
                      self.recordedBundleID == app, self.fpsRevision == revision, self.linkRevision == link,
                      self.device.id == target.id, self.device.hardwareSerial == target.hardwareSerial,
                      self.device.transportID == target.transportID,
                      self.device.adbSessionID == target.adbSessionID else {
                    throw CommandError.failed("设备、应用或图层已变化，已放弃本次核验")
                }
                self.frameVerification = result
            } catch {
                if !Task.isCancelled { self?.verificationMessage = String(error.localizedDescription.prefix(180)) }
            }
        }
    }

    func stop() {
        if verifyingFrames { invalidateVerification() }
        session?.cancel()
        harmonyStream?.close()
        harmonyStream = nil
        cachedThrough = nil
        flushDelivery()
        if running, let window = graphicsWindow {
            // Keep only a fresh status for this recording.
            finalGraphics = hasRecording ? graphicsReading.map { (window.target, $0) } : nil
            graphicsWindow = nil
        }
        session = nil
        connectionLeases.removeAll()
        running = false
        misses = 0
        sessionMessage = ""
        pendingSamplerReset = false
        pendingIOSReset = nil
        iosRecoveryDeadline = nil
        iosResetControl = nil
    }
}
