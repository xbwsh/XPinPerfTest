import Foundation
import Darwin

enum Subprocess {
    static func run(_ executable: URL, _ arguments: [String], timeout: Double, input: URL? = nil,
                    environment: [String: String]? = nil) async throws -> String {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        defer { try? stdout.close() }
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderr.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = stdout
        process.standardError = stderr
        let stdin = try input.map { try FileHandle(forReadingFrom: $0) }
        defer { try? stdin?.close() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CommandError.timeout }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard process.terminationStatus == 0 else {
            let stderrMessage = (try? String(contentsOf: stderrURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stdoutMessage = (try? String(contentsOf: stdoutURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: stdoutURL))
            if let error = response?["error"] { throw CommandError.failed(error) }
            let message = [stderrMessage, stdoutMessage].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw CommandError.failed(message.isEmpty ? "退出码 \(process.terminationStatus)" : message)
        }
        return try String(contentsOf: stdoutURL, encoding: .utf8)
    }
}

enum CommandError: LocalizedError {
    case timeout
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timeout: "设备命令超时"
        case .failed(let message): message
        }
    }
}
