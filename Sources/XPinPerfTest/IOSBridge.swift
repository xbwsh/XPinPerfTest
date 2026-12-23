import Foundation
import Darwin

final class IOSSampleControl: @unchecked Sendable {
    private let lock = NSLock()
    private var input: FileHandle?
    private var pendingReset: Int?

    func attach(input: FileHandle) {
        lock.lock()
        defer { lock.unlock() }
        self.input = input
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
        let elapsed: Double?
        let cpu: Double?
        let gameFPS: Double?
        let gameFPSStatus: String?
        let gameLowFPS: Double?
        let gameIntervalsNS: [Int64]?
        let deviceWatts: Double?
        let batteryFlowWatts: Double?
        let powerStatus: String?
        let status: String?
        let error: String?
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

    func devices(knownUDIDs: [String] = [], excluding skipped: [String] = []) async throws -> DeviceList {
        var arguments = ["devices"]
        for id in Set(knownUDIDs).sorted() where !id.isEmpty { arguments += ["--known", id] }
        for id in skipped { arguments += ["--exclude", id] }
        return try await list(arguments, timeout: 12)
    }

    func reconnect(_ peer: WirelessPeer) async throws -> TestDevice {
        let result: DeviceList = try await list(["devices", "--only", peer.address], timeout: 12)
        guard let match = result.devices.first(where: { WirelessPeer($0)?.id == peer.id }) else {
            throw CommandError.failed("未发现目标 iPhone，请唤醒手机并检查同一 Wi-Fi 和信任状态。")
        }
        return match
    }

    func apps(device: String) async throws -> [InstalledApp] {
        let items: [InstalledApp] = try await list(["apps", device], timeout: 18)
        return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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

    func sample(device: String, bundle: String, control: IOSSampleControl? = nil,
                consume: @Sendable (Event) async -> Void) async throws {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = executable
        process.arguments = ["sample", device, bundle, "--frame-batches"]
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
            for try await event in Self.events(from: output.fileHandleForReading) {
                try Task.checkCancellation()
                if let error = event.error { throw CommandError.failed(error) }
                await consume(event)
            }
            try Task.checkCancellation()
            throw CommandError.failed("iPhone 采集连接已结束")
        } onCancel: {
            Self.terminate(process)
        }
    }

    // FileHandle.bytes can serialize reads across different pipes. A phone
    // waiting for its next sample must never stall another phone's stream.
    private static func events(from pipe: FileHandle) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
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
                            if case .terminated = continuation.yield(event) { return }
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(try decoder.decode(Event.self, from: buffer)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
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
