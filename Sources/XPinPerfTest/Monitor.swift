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

    private let catalog: URL?
    private var adb: ADB?
    private let ios: IOSBridge?
    private let hdc: HDC?
    private(set) var misses = 0
    private var linkRevision = 0
    var recovery: WirelessRecovery? {
        WirelessRecovery(device, session: device.adbSessionID, transport: device.transportID)
    }
    private var lastHeartbeat: Date?
    private var fpsRevision = 0
    private var layerRequest: UUID?
    private var layerRefreshInFlight = false
    private var session: Task<Void, Never>?
    private var packageRequest: UUID?
    private var iosPackageTask: Task<[InstalledApp], Error>?
    private var foregroundRequest: UUID?
    private var recordingMetadata = RecordingMetadata()
    private let pollInterval = 1.0
    private var resetGeneration = 0
    private var pendingSamplerReset = false
    private var pendingIOSReset: Int?
    private var iosResetControl: IOSSampleControl?
    private var sampleBaseSeconds: Double?

    init(device: TestDevice, adb: ADB?, ios: IOSBridge?, hdc: HDC? = nil,
         catalog: URL? = Bundle.main.url(forResource: "catalog", withExtension: "zip")) {
        self.device = device
        self.adb = adb?.pinned(to: device)
        self.ios = ios
        self.hdc = hdc
        self.catalog = catalog
        protectSharedHarmony()
    }

    // Preserve a link borrowed from another dashboard even between recordings.
    private var borrowedLink: DeviceLease?
    private func protectSharedHarmony() {
        borrowedLink = nil
        guard hdc != nil, device.platform == .harmonyOS, device.isWireless,
              device.hdcOwned != true, let serial = device.hardwareSerial else { return }
        borrowedLink = try? DeviceLease("hdc:" + serial)
    }

    func confirm(_ newDevice: TestDevice, adb: ADB?) {
        if running, recovery != nil, connection == .checking || device.transportID != newDevice.transportID {
            linkRevision += 1
            fpsRevision += 1
            sessionMessage = ""
        }
        misses = 0
        if connection != .online { connection = .online; protectSharedHarmony() }
        if newDevice != device {
            device = newDevice
            protectSharedHarmony()
            self.adb = adb?.pinned(to: newDevice)
        }
    }

    func missedScan(complete: Bool, background: Bool) {
        guard connection != .offline else { return }
        if running, selectedPlatform == .iPhone, let lastHeartbeat,
           Date().timeIntervalSince(lastHeartbeat) < 8 {
            return // A recent live sample is stronger evidence than Bonjour.
        }
        // A failed discovery command is not a confirmed loss of a live transport.
        if !complete, recovery != nil { return }
        if complete { misses += 1 }
        let threshold = running ? (device.isWireless ? 6 : 2) : (background ? 2 : 1)
        if !complete || misses < threshold {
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
        borrowedLink = nil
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
                        startedAt: recordedAt, samples: history, dualCell: dualCell, removedCount: removedCount)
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
        if packages.isEmpty { packageMessage = "未找到第三方应用，可手动输入应用标识。" }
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

    private func beginRecording() {
        let deviceName = device.name
        let app = packages.first { $0.id == targetPackage }
        let appName = app?.name ?? targetPackage
        let details = Self.deviceDetails(device)
        recordingMetadata = RecordingMetadata(platform: selectedPlatform.rawValue, device: deviceName,
                                              deviceModel: details.model, osVersion: details.os,
                                              application: appName, appVersion: app?.version ?? "",
                                              bundleID: targetPackage, startedAt: Date())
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
            return (device.name, device.osVersion ?? device.iOSVersion ?? "")
        }
        return (device.modelCode ?? "", device.osVersion ?? "")
    }

    private func startPolling(_ initial: any PollingSampler) {
        running = true
        session = Task {
            if selectedPlatform == .harmonyOS, let hdc {
                let version = await hdc.version(device: selectedDevice, package: targetPackage)
                guard !Task.isCancelled else { return }
                if let version { recordingMetadata.appVersion = version }
            }
            var sampler = initial
            var boundRevision = linkRevision
            var frameTask = (sampler as? Sampler).map { android in
                Task { await android.pollFrames() }
            }
            defer { frameTask?.cancel() }
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let generation = resetGeneration
                if boundRevision != linkRevision, let adb, selectedPlatform == .android {
                    frameTask?.cancel()
                    if connection == .checking {
                        let missing = Reading(detail: "无线连接中断，等待恢复")
                        append(Sample(id: history.count, seconds: ProcessInfo.processInfo.systemUptime - start,
                                      fps: missing, fpsRevision: fpsRevision, cpu: missing, lowFPS: missing,
                                      power: missing, wirelessGap: true), sampledAt: Date())
                        try? await Task.sleep(for: .seconds(pollInterval))
                        continue
                    }
                    // Preserve the recording clock and leases but discard all old baselines.
                    let next = Sampler(adb: adb, device: selectedDevice, package: targetPackage)
                    sampler = next
                    boundRevision = linkRevision
                    frameTask = Task { await next.pollFrames() }
                }
                if pendingSamplerReset {
                    pendingSamplerReset = false
                    await sampler.resetSamplingState()
                    guard !Task.isCancelled, generation == resetGeneration else { continue }
                }
                let tick = ProcessInfo.processInfo.systemUptime
                let sampledAt = Date()
                let layer = selectedFPSLayer
                let revision = fpsRevision
                let readings = await sampler.readings(layer: layer, revision: revision)
                guard !Task.isCancelled else { return }
                guard generation == resetGeneration, boundRevision == linkRevision else { continue }
                let frameReadings = readings.frames
                let fpsReading = revision == fpsRevision ? frameReadings.fps : Reading(detail: "正在切换 FPS 图层")
                let waitingForSource = revision != fpsRevision || (selectedPlatform == .harmonyOS && fpsReading.value == nil)
                let lowDetail = waitingForSource ? fpsReading.detail : "等待 100 个有效帧间隔"
                append(Sample(id: history.count, seconds: tick - start, fps: fpsReading,
                              fpsRevision: fpsRevision, cpu: readings.cpu,
                              lowFPS: Reading(detail: lowDetail), power: readings.power,
                              frameIntervalsNS: revision == fpsRevision ? frameReadings.intervals : [],
                              continuousAndroidIntervals: frameTask == nil ? nil : true,
                              frameSegment: frameReadings.segment), sampledAt: sampledAt)
                let delay = pollInterval - (ProcessInfo.processInfo.systemUptime - tick)
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            }
        }
    }

    private func startIOS() {
        guard let ios else { return }
        let device = selectedDevice
        let bundle = targetPackage
        sessionMessage = "正在连接 iPhone 开发者诊断服务…"
        let control = IOSSampleControl()
        iosResetControl = control
        running = true
        session = Task {
            do {
                try await ios.sample(device: device, bundle: bundle, control: control) { event in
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
        if let resetID = event.resetID {
            guard resetID == pendingIOSReset else { return }
            pendingIOSReset = nil
            sessionMessage = "等待重置后的首个样本…"
            return
        }
        guard pendingIOSReset == nil else { return }
        sessionMessage = event.status ?? ""
        guard let elapsed = event.elapsed, elapsed.isFinite else { return }
        lastHeartbeat = Date()
        let detail = event.powerStatus ?? "等待读取电池数据"
        let sample = Sample(
            id: history.count, seconds: elapsed,
            fps: Reading(value: event.gameFPS, detail: event.gameFPSStatus ?? "应用进程 · 实际呈现"),
            fpsRevision: event.gameSegment ?? 0,
            cpu: Reading(value: event.cpu, detail: "整机 CPU · 所有核心平均"),
            lowFPS: Reading(value: event.gameLowFPS, detail: event.gameLowFPS == nil
                ? event.gameFPSStatus ?? "等待 100 个有效帧间隔"
                : "全程累计 · 最慢 1% 帧间隔"),
            power: Reading(value: event.deviceWatts, detail: detail, batteryFlowWatts: event.batteryFlowWatts),
            frameIntervalsNS: event.gameIntervalsNS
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
        objectWillChange.send()
        timeline.append(raw)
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
        editing = true
        defer { editing = false }
        let original = timeline
        var updated = await Task.detached(priority: .userInitiated) {
            var result = original
            result.apply(change)
            return result
        }.value
        updated.catchUp(with: timeline)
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
        record.timeline = timeline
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

    func export(onFailure: ((String) -> Void)? = nil, chooseDestination: (SampleRecording) -> URL?) async {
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
                let data = try SampleExcelExporter.workbookData(for: snapshot)
                try data.write(to: url, options: .atomic)
            }.value
            // Samples may have arrived while the workbook was being written.
            lastExport = state
            checkpoint()
            exportSuccessRevision &+= 1
            exportMessage = "已导出 \(snapshot.samples.count) 条记录 · \(url.lastPathComponent)"
        } catch {
            exportMessage = "导出失败：\(error.localizedDescription)"
            onFailure?(error.localizedDescription)
        }
    }

    func stop() {
        session?.cancel()
        session = nil
        connectionLeases.removeAll()
        running = false
        misses = 0
        sessionMessage = ""
        pendingSamplerReset = false
        pendingIOSReset = nil
        iosResetControl = nil
    }
}
