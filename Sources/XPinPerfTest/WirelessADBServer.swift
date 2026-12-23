import Foundation
import Darwin

/// Only new Wi-Fi transports live here. A client of the default ADB server
/// cannot tell whether another program has started using the same transport.
/// Own a foreground server on a private socket instead of disconnecting by IP.
actor WirelessADBServer {
    private struct Session: Sendable {
        let id: UUID
        let directory: URL
        let process: Process
        var socket: String { directory.appendingPathComponent("adb").path }
        var arguments: [String] { ["-L", "localfilesystem:" + socket] }
    }

    private let executable: URL
    private var session: Session?
    private var clients: [UUID: Task<String, Error>] = [:]
    private var stopping: Task<Void, Never>?
    private var closed = false

    init(executable: URL) {
        self.executable = executable
    }

    deinit {
        if let session {
            if session.process.isRunning { session.process.terminate() }
            try? FileManager.default.removeItem(at: session.directory)
        }
    }

    // Keep adb's normal pairing keys. Never claim USB devices, emulators or
    // automatically discovered devices in the second server.
    private static let environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        for key in ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ANDROID_ADB_SERVER_PORT", "ANDROID_SERIAL"] {
            env.removeValue(forKey: key)
        }
        for key in ["ADB_USB", "ADB_EMU", "ADB_MDNS", "ADB_MDNS_AUTO_CONNECT", "ADB_LOCAL_TRANSPORT_MAX_PORT"] {
            env[key] = "0"
        }
        return env
    }()

    var runningID: UUID? {
        guard let session, session.process.isRunning,
              FileManager.default.fileExists(atPath: session.socket) else { return nil }
        return session.id
    }

    func start() async throws -> UUID {
        guard !closed, stopping == nil else { throw CancellationError() }
        if let session, !session.process.isRunning {
            try? FileManager.default.removeItem(at: session.directory)
            self.session = nil
        }
        if session == nil {
            // AF_UNIX paths are short on macOS. The user's normal temporary
            // directory can itself be longer than the socket path limit.
            let id = UUID()
            let directory = URL(fileURLWithPath: "/private/tmp/xpin-adb-\(id.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let process = Process()
            let server = Session(id: id, directory: directory, process: process)
            process.executableURL = executable
            process.arguments = server.arguments + ["--one-device", "xpin-no-usb-\(id)", "server", "nodaemon"]
            process.environment = Self.environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            session = server
        }
        guard let server = session else { throw CancellationError() }
        for _ in 0..<120 {
            guard session?.id == server.id else { throw CancellationError() }
            if runningID == server.id { return server.id }
            if !server.process.isRunning { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if session?.id == server.id { await stop() }
        throw CommandError.failed("无法启动 XPinPerfTest 的独立无线 ADB 服务，请检查 ADB 版本。")
    }

    func run(on id: UUID, _ arguments: [String], timeout: Double, input: URL?) async throws -> String {
        try Task.checkCancellation()
        guard let server = session, runningID == id else { throw CancellationError() }
        let request = UUID()
        let client = Task {
            try await Subprocess.run(executable, server.arguments + arguments, timeout: timeout,
                                     input: input, environment: Self.environment)
        }
        clients[request] = client
        defer { clients.removeValue(forKey: request) }
        return try await withTaskCancellationHandler {
            try await client.value
        } onCancel: {
            client.cancel()
        }
    }

    func stop(permanently: Bool = false) async {
        if permanently { closed = true }
        if let stopping { await stopping.value; return }
        guard let server = session else { return }
        session = nil
        let pending = Array(clients.values)
        let cleanup = Task {
            // Drain clients before removing the listener. Otherwise a late
            // adb command can spawn a replacement server on the old socket.
            for client in pending { client.cancel() }
            for client in pending { _ = await client.result }
            let process = server.process
            if process.isRunning { process.terminate() }
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: server.directory)
        }
        stopping = cleanup
        await cleanup.value
        stopping = nil
    }
}
