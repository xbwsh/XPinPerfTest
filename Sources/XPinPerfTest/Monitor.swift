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
        return samples.hoverSample(at: visible.time(at: position.x), in: visible)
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

    var package: String {
        get { running ? recordingMetadata.bundleID : draftPackage }
        set {
            guard !running, !editing, !exporting, connection != .offline, newValue != draftPackage else { return }
            if hasRecording, newValue.trimmingCharacters(in: .whitespacesAndNewlines) != recordedBundleID {
                guard let onArchive else { return }
                onArchive(archivedRecording())
                clearRecording()
                recordingMetadata = RecordingMetadata()
            }
            invalidateForeground()
            draftPackage = newValue
            resetLayers()
        }
    }
    @Published private(set) var packages: [InstalledApp] = []
    private var timeline = RecordingTimeline()
    var store: RecordingStore?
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
        if let store, hasRecording {
            do { try store.remove(recordID) }
            catch { onSaveFailure?(error.localizedDescription); return false }
        }
        unloaded = nil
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
    @Published private(set) var running = false {
        didSet {
            guard running != oldValue else { return }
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
    @Published private(set) var foregroundLoading = false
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
    private var linkRevision = 0
    var recovery: WirelessRecovery? {
        WirelessRecovery(device, session: device.adbSessionID, transport: device.transportID)
    }
    private var cachedThrough: ContinuousClock.Instant?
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
    private var iosPackageTask: Task<[InstalledApp], Error>?
    private var foregroundRequest: UUID?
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
           device.id != newDevice.id || (connection == .checking && misses > 0) {
            // In-flight frame and battery batches still belong to the old link.
            linkRevision += 1
            fpsRevision += 1
            sessionMessage = ""
        }
        if running, recovery != nil, connection == .checking || device.transportID != newDevice.transportID {
            linkRevision += 1
            fpsRevision += 1
            sessionMessage = ""
        }
        misses = 0
        if connection != .online { connection = .online }
        if transportLeases.isEmpty { protectTransport() }
        if newDevice != device {
            device = newDevice
            protectTransport()
            self.adb = adb?.pinned(to: newDevice)
        }
    }

    func missedScan(complete: Bool, background: Bool) {
        guard connection != .offline else { return }
        // Discovery can miss the device while the helper is rebuilding its
        // verified tunnel. A status message is not a sample or a heartbeat.
        if running, selectedPlatform == .iPhone, let deadline = iosRecoveryDeadline,
           ContinuousClock.now < deadline { return }
        if running, selectedPlatform == .iPhone, let lastHeartbeat,
           Date().timeIntervalSince(lastHeartbeat) < 15 {
            return // Allow the helper’s 12 s sample timeout and cleanup before declaring loss.
        }
        // A failed discovery command is not a confirmed loss of a live transport.
        if !complete, recovery != nil { return }
        if complete { misses += 1 }
        let threshold = running ? (device.isWireless ? 6 : 2) : (background ? 2 : 1)
        if !complete || misses < threshold || awaitingCachedAndroid {
            if running, recovery != nil, connection != .checking {
                linkRevision += 1
                sessionMessage = "无线连接中断，正在确认设备身份…"
            }
            connection = .checking
            return
        }
        disconnect()
    }

    func disconnect() {
        releaseTransport()
        connection = .offline
        packages = packages.filter { $0.id == recordedBundleID }
        invalidateForeground()
        iosPackageTask?.cancel()
        iosPackageTask = nil
        packageRequest = nil
        loadingPackages = false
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
    var activeApp: InstalledApp? { packages.first { $0.id == targetPackage } }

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
                        startedAt: recordedAt, samples: history, dualCell: dualCell, removedCount: removedCount, originals: timeline.originals)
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

    func loadPackages(for device: String) async {
        guard selectedDevice == device, connection == .online else { return }
        iosPackageTask?.cancel()
        let request = UUID()
        packageRequest = request
        packages = []
        packageMessage = ""
        loadingPackages = false
        guard !device.isEmpty else { return }
        loadingPackages = true
        defer {
            if packageRequest == request {
                iosPackageTask = nil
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
                case .iPhone:
                    guard let ios else { return }
                    let query = Task { try await ios.apps(device: device) }
                    iosPackageTask = query
                    let result = try await withTaskCancellationHandler {
                        try await query.value
                    } onCancel: { query.cancel() }
                    guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
                    applyPackages(result)
                    return
                case .harmonyOS:
                    guard let hdc else { return }
                    let result = try await hdc.apps(device: device)
                    guard packageRequest == request, selectedDevice == device, !Task.isCancelled else { return }
                    applyPackages(result)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard packageRequest == request, selectedDevice == device else { return }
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
        packages = result
        if let foregroundApp, let match = result.first(where: { $0.id == foregroundApp.id }) {
            self.foregroundApp = match
        }
        if packages.isEmpty { packageMessage = "未找到可选应用，可手动输入应用标识。" }
    }

    private func invalidateForeground() {
        foregroundRequest = nil
        foregroundApp = nil
        foregroundLoading = false
    }

    @discardableResult
    func refreshForegroundApp(select: Bool = false) async -> Bool {
        guard !running, connection == .online else { return false }
        let device = selectedDevice
        let request = UUID()
        foregroundRequest = request
        let platform = selectedPlatform
        foregroundLoading = true
        foregroundApp = nil
        defer {
            if foregroundRequest == request { foregroundLoading = false }
        }
        var packageName: String?
        switch platform {
        case .android:
            guard let adb else { return false }
            packageName = await adb.foregroundPackage(device: device)
        case .harmonyOS:
            packageName = await hdc?.foregroundPackage(device: device)
        case .iPhone:
            // The current iOS bridge has no reliable foreground-application query.
            packageName = nil
        }
        guard foregroundRequest == request, !running, connection == .online, !Task.isCancelled else { return false }
        guard let packageName, !packageName.isEmpty else { return false }
        if select { package = packageName }
        foregroundApp = packages.first { $0.id == packageName }
            ?? InstalledApp(id: packageName, name: packageName)
        return true
    }

    private var connectionLeases: [DeviceLease] = []

    func start() {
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
        beginRecording()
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
            }
        }
    }

    private(set) var capabilities = CaptureCapabilities()
    private func beginRecording() {
        invalidateVerification()
        flushDelivery(discard: true)
        capabilities = CaptureCapabilities()
        let deviceName = device.name
        let app = packages.first { $0.id == targetPackage }
        let appName = app?.name ?? targetPackage
        let details = Self.deviceDetails(device)
        recordingMetadata = RecordingMetadata(platform: selectedPlatform.rawValue, device: deviceName,
                                              deviceModel: details.model, osVersion: details.os,
                                              application: appName, appVersion: app?.version ?? "",
                                              bundleID: targetPackage, startedAt: Date())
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
                                sessionMessage = "设备端内存缓存 · 最近 120 秒"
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
                    append(Sample(id: history.count, seconds: tick - start, fps: fps,
                                  fpsRevision: revision, cpu: optionalMetrics.contains(.cpu) ? readings.cpu : .disabled,
                                  lowFPS: Reading(detail: waiting ? fps.detail : "等待 100 个有效帧间隔"),
                                  power: readings.power,
                                  frameIntervalsNS: revision == fpsRevision ? frames.intervals : [],
                                  continuousAndroidIntervals: harmony ? nil : true,
                                  frameSegment: frames.segment, batchInfo: revision == fpsRevision ? frames.info : nil,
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
            // One attempt includes backoff, a 15 s open and a 12 s first row.
            iosRecoveryDeadline = ContinuousClock.now.advanced(by: .seconds(32))
            sessionMessage = event.status ?? "正在恢复 iPhone 采集…"
            return
        }
        if let resetID = event.resetID {
            guard resetID == pendingIOSReset else { return }
            pendingIOSReset = nil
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
        let battery = iosPower.consume(event, elapsed: ProcessInfo.processInfo.systemUptime)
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
            delivery: DeliveryInfo(source: "iOS Instruments", buffered: event.deliveryDelay ?? 0,
                                   recovered: (event.deliveryDelay ?? 0) > 1, disconnected: resumed)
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
            for part in raw.splitFrames(after: timeline.originals.last) { timeline.append(part) }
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
        record.packages = packages.filter { $0.id == recordedBundleID }
        record.recordingMetadata = recordingMetadata
        record.frameVerification = frameVerification
        record.timeline = timeline
        record.optionalMetrics = optionalMetrics
        record.recordID = recordID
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
    }

    private func clearRecording() {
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

    func export(format: FrameExport = .legacy, onFailure: ((String) -> Void)? = nil, chooseDestination: (SampleRecording) -> URL?) async {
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
        cachedThrough = nil
        flushDelivery()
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
