import Foundation
import Darwin

final class IOSSampleControl: @unchecked Sendable {
    private let lock = NSLock()
    private var input: FileHandle?
    private var pendingReset: Int?
    private var pendingCPU: Bool?

    func setCPU(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let input else { pendingCPU = enabled; return }
        try? input.write(contentsOf: Data((enabled ? "cpu on\n" : "cpu off\n").utf8))
    }

    func attach(input: FileHandle) {
        lock.lock()
        defer { lock.unlock() }
        self.input = input
        if let pendingCPU {
            self.pendingCPU = nil
            try? input.write(contentsOf: Data((pendingCPU ? "cpu on\n" : "cpu off\n").utf8))
        }
        if let pendingReset {
            self.pendingReset = nil
            try? input.write(contentsOf: Data("reset \(pendingReset)\n".utf8))
        }
    }

    func requestReset(_ generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let input else {
            pendingReset = generation
            return
        }
        try? input.write(contentsOf: Data("reset \(generation)\n".utf8))
    }

    func detach() {
        lock.lock()
        defer { lock.unlock() }
        input = nil
        pendingReset = nil
    }
}

struct IOSBridge: Sendable {
    let executable: URL

    struct Event: Decodable, Sendable {
        var deliveryDelay: Double?
        var deliverySequence: Int?
        var deliveryLost: Int?
        let buffering: Bool?
        let elapsed: Double?
        let cpu: Double?
        let gameFPS: Double?
        let pid: Int?
        let applicationExecutable: String?
        let gameOutputWidth: Int?
        let gameOutputHeight: Int?
        let gameOutputUnavailable: Bool?
        var gameOutput: GameResolution.Pixels? {
            guard let pid, pid > 0, let width = gameOutputWidth, let height = gameOutputHeight,
                  gameOutputUnavailable != true, !isChannelRecovery, (traceLosses ?? 0) == 0 else { return nil }
            return GameResolution.Pixels(width: width, height: height)
        }
        let batteryCurrentMA: Double?
        let batteryVoltageMV: Double?
        let batteryCapacityMAH: Double?
        let gameFPSStatus: String?
        let frameProbeVerified: Bool?
        let gameLowFPS: Double?
        let traceLosses: Int?
        let frameRepeats: Int?
        let batchVersion: Int?
        let frameEndsNS: [Int64]?
        let frameCuts: [Int]?
        let powerSequence: UInt64?
        let powerUpdatedAt: UInt64?
        let gameIntervalsNS: [Int64]?
        let deviceWatts: Double?
        let batteryFlowWatts: Double?
        let powerStatus: String?
        let status: String?
        let error: String?
        let recovering: Bool?
        let lookupPending: Bool?
        var isChannelRecovery: Bool {
            // Older helpers marked a slow PID query as recovery too.
            recovering == true && lookupPending != true && status != "iPhone 进程查询响应较慢，正在等待…"
        }
        let confirmedLongIntervals: Bool?
        let resetID: Int?
        let gameSegment: Int?
        let sampledAt: Double?
    }

    static func locate(bundleURL: URL = Bundle.main.bundleURL) -> IOSBridge? {
        let helper = bundleURL.appendingPathComponent("Contents/Helpers/XPinPerfTestIOS")
        let files = FileManager.default
        guard files.isExecutableFile(atPath: helper.path),
              (try? helper.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                  $0.isRegularFile == true && $0.isSymbolicLink != true
              }) == true else { return nil }
        return IOSBridge(executable: helper)
    }

    struct DeviceList: Decodable, Sendable {
        let devices: [TestDevice]
        let usbComplete: Bool
        let wifiComplete: Bool
    }

    func devices(knownUDIDs: [String] = [], excluding skipped: [String] = [], inspect: [String]? = nil,
                 includeModels: Bool = false) async throws -> DeviceList {
        var arguments = ["devices"]
        if let inspect { arguments += ["--list-only"] + inspect.flatMap { ["--inspect", $0] } }
        if includeModels { arguments.append("--models") }
        for id in Set(knownUDIDs).sorted() where !id.isEmpty { arguments += ["--known", id] }
        for id in skipped { arguments += ["--exclude", id] }
        return try await list(arguments, timeout: 12)
    }

    func reconnect(_ peer: WirelessPeer) async throws -> TestDevice {
        guard peer.platform == .iPhone, peer.address == "wifi:" + peer.serial else {
            throw CommandError.failed("请重新查找目标 iPhone。")
        }
        return try await wirelessDevice(serial: peer.serial)
    }

    func wirelessDevice(serial: String) async throws -> TestDevice {
        let address = "wifi:" + serial
        let result: DeviceList = try await list(["devices", "--only", address], timeout: 12)
        guard let match = result.devices.first(where: {
            $0.platform == .iPhone && $0.isWireless && $0.state == "device" && $0.id == address
        }) else {
            throw CommandError.failed("未发现目标 iPhone，请唤醒手机并检查同一 Wi-Fi 和信任状态。")
        }
        return match
    }

    func apps(device: String, bundle: String? = nil) async throws -> [InstalledApp] {
        let arguments = ["apps", device] + (bundle.map { [$0] } ?? [])
        let timeout: Double = bundle == nil ? 18 : (device.hasPrefix("wifi:") ? 15 : 9)
        let items: [InstalledApp] = try await list(arguments, timeout: timeout)
        if let bundle, items.count != 1 || items.first?.id != bundle { return [] }
        return items.map { app -> InstalledApp in
            // Keep the device's own localized name searchable even when it
            // reports an English executable name on a Chinese phone.
            let title: String
            let aliases: String
            switch app.id.lowercased() {
            case "com.apple.preferences":
                (title, aliases) = ("设置", "设置 设定 設定 Settings Preferences")
            case "com.apple.mobileslideshow":
                (title, aliases) = ("照片", "照片 相册 相簿 相片 Photos MobileSlideShow")
            default: return app
            }
            let useTitle = app.name == app.id || ["settings", "preferences", "photos", "mobileslideshow"]
                .contains(app.name.lowercased())
            return InstalledApp(id: app.id, name: useTitle ? title : app.name, version: app.version,
                                icon: app.icon, searchAliases: aliases + " " + app.name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func list<T: Decodable>(_ arguments: [String], timeout: Double) async throws -> T {
        do {
            let output = try await Subprocess.run(executable, arguments, timeout: timeout)
            return try JSONDecoder().decode(T.self, from: Data(output.utf8))
        } catch CommandError.timeout {
            let operation = arguments.first == "devices" ? "查找 iPhone 设备" : "读取 iPhone 应用列表"
            throw CommandError.failed("\(operation)超时（\(Int(timeout)) 秒），请检查设备连接后重试。（Command timed out）")
        }
    }

    func sample(device: String, bundle: String, control: IOSSampleControl? = nil, cpu: Bool = false,
                consume: @Sendable (Event) async -> Void) async throws {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = executable
        process.arguments = ["sample", device, bundle, "--frame-batches"] + (cpu ? [] : ["--no-cpu"])
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input
        try process.run()
        try? input.fileHandleForReading.close()
        control?.attach(input: input.fileHandleForWriting)
        defer {
            control?.detach()
            try? input.fileHandleForWriting.close()
            if !Task.isCancelled { Self.terminate(process) }
        }
        try output.fileHandleForWriting.close()

        try await withTaskCancellationHandler {
            let inbox = Self.events(from: output.fileHandleForReading)
            defer { inbox.finish() }
            for try await _ in inbox.ready {
                try Task.checkCancellation()
                while let item = inbox.next() {
                    try Task.checkCancellation()
                    var event = item.value
                    if let error = event.error { throw CommandError.failed(error) }
                    if let index = item.sequence {
                        event.deliveryDelay = item.age
                        event.deliverySequence = index
                        event.deliveryLost = item.lost
                    }
                    await consume(event)
                }
            }
            try Task.checkCancellation()
            throw CommandError.failed("iPhone 采集连接已结束")
        } onCancel: {
            Self.terminate(process)
        }
    }

    // FileHandle.bytes can serialize reads across different pipes. A phone
    // waiting for its next sample must never stall another phone's stream.
    private static func events(from pipe: FileHandle) -> SampleInbox<Event> {
        let inbox = SampleInbox<Event>()
        let accept: @Sendable (Event) -> Bool = { event in
            let now = ProcessInfo.processInfo.systemUptime
            let acquired = event.elapsed.map { _ in now - max(0, event.deliveryDelay ?? 0) }
            return inbox.send(event, acquired: acquired, reset: event.resetID != nil, now: now)
        }
        DispatchQueue(label: "XPinPerfTest.iPhone.samples", qos: .userInitiated).async {
            defer { try? pipe.close() }
            do {
                let decoder = JSONDecoder()
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 32_768)
                while true {
                    // Consume just the bytes currently written, even when
                    // the helper keeps stdout open waiting for a reset.
                    let count = Darwin.read(pipe.fileDescriptor, &chunk, chunk.count)
                    if count == 0 { break }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    buffer.append(contentsOf: chunk.prefix(count))
                    while let end = buffer.firstIndex(of: 0x0a) {
                        let event = try decoder.decode(Event.self, from: buffer[..<end])
                        buffer.removeSubrange(...end)
                        if !accept(event) { return }
                    }
                }
                if !buffer.isEmpty { _ = accept(try decoder.decode(Event.self, from: buffer)) }
                inbox.finish()
            } catch {
                inbox.finish(error)
            }
        }
        return inbox
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        Task.detached {
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
    }
}


/// The relay can return the same battery snapshot across many successful
/// polls. Only an advancing device timestamp proves another measurement.
struct IOSPowerTracker {
    private var lastStamp: UInt64?
    private var lastWatts: Double?
    private var lastFlow: Double?
    private var lastSeen: Double?

    mutating func consume(_ event: IOSBridge.Event, elapsed: Double) -> Reading {
        let detail = event.powerStatus ?? "等待读取电池数据"
        guard event.deviceWatts != nil || event.batteryFlowWatts != nil else {
            return Reading(detail: detail)
        }
        let stamp = event.powerUpdatedAt.flatMap { $0 > 0 ? $0 : nil }
        let duplicate: Bool
        if let stamp {
            duplicate = lastStamp.map { stamp <= $0 } ?? false
        } else {
            // Legacy helper or device: count only observable changes.
            duplicate = lastSeen != nil && lastWatts == event.deviceWatts && lastFlow == event.batteryFlowWatts
        }
        if duplicate {
            let age = Int(min(86400, max(0, elapsed - (lastSeen ?? elapsed))))
            let reason = stamp == nil ? "刷新时间未知" : "电池未刷新"
            // Without UpdateTime, duplicate already requires identical readings.
            let sameDischarge = (stamp == nil || stamp == lastStamp) && lastWatts != nil &&
                event.deviceWatts != nil && event.batteryFlowWatts == nil
            return Reading(detail: "\(reason) · 已等待 \(age) 秒", unchangedDischarge: sameDischarge)
        }
        let first = lastSeen == nil
        if let stamp { lastStamp = stamp }
        lastSeen = elapsed
        lastWatts = event.deviceWatts
        lastFlow = event.batteryFlowWatts
        let source = stamp == nil ? "刷新时间未知" : (first ? "首次快照" : "设备已刷新")
        var result = Reading(value: event.deviceWatts, detail: detail + " · " + source,
                             batteryFlowWatts: event.batteryFlowWatts)
        if event.deviceWatts != nil, let current = event.batteryCurrentMA,
           let voltage = event.batteryVoltageMV, current.isFinite, voltage.isFinite, voltage > 0 {
            result.appleBattery = AppleBattery(currentMA: current, voltageMV: voltage, capacityMAH: event.batteryCapacityMAH)
        }
        return result
    }
}
