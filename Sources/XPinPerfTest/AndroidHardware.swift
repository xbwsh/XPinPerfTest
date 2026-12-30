import Foundation
import XPinCore

/// A non-nil record means the probe was requested, even if the device denied
/// every node. Core numbers are actual Linux CPU IDs, never column positions.
struct AndroidHardware: Codable, Sendable {
    var coreUsage: [Int: Double] = [:]
    var coreMHz: [Int: Double] = [:]
    var appCPU: Double?
    var rssMiB: Double?
    var gpuUsage: Double?
    var gpuMHz: Double?
    var gpuCelsius: Double?

    static let script: String? = Bundle.main.url(forResource: "XPinHardware", withExtension: "sh")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    static func command(package: String) -> String? {
        guard let script, !package.isEmpty,
              package.range(of: "^[a-zA-Z0-9_.]+$", options: .regularExpression) != nil else { return nil }
        return "xpin_pkg=\(ADB.quote(package))\n" + script
    }
}

/// Both Android transports feed this decoder in device acquisition order.
/// Every missing or disabled counter invalidates just its own next delta.
struct AndroidCounters: Sendable {
    private struct ProcessTicks: Sendable {
        let pid: UInt64, start: UInt64, ticks: UInt64
    }
    private var aggregate: CPUCounters?
    private var cores: [Int: CPUCounters] = [:]
    private var process: ProcessTicks?
    private var lastTime: Double?

    mutating func read(_ text: String, details: Bool, time: Double) -> (cpu: Reading, hardware: AndroidHardware?) {
        if let lastTime, time <= lastTime || time - lastTime > ChartPoint.maximumInterval { self = Self() }
        lastTime = time
        let previous = aggregate
        let cpu = CPUCounters.reading(text, baseline: &aggregate)
        guard details else {
            cores.removeAll()
            process = nil
            return (cpu, nil)
        }

        var result = AndroidHardware()
        var current: [Int: CPUCounters] = [:]
        var app: ProcessTicks?
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("XPIN_") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let fields = parts[1].split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            switch parts[0] {
            case "XPIN_CORE":
                guard let id = Int(first), (0..<256).contains(id),
                      let counters = CPUCounters(ticks: fields.dropFirst()) else { continue }
                current[id] = counters
                result.coreUsage[id] = counters.usage(since: cores[id])
            case "XPIN_KHZ":
                guard fields.count == 2, let id = Int(first), (0..<256).contains(id),
                      let kHz = UInt64(fields[1]), (1_000...10_000_000).contains(kHz) else { continue }
                result.coreMHz[id] = Double(kHz) / 1_000
            case "XPIN_PROC":
                guard fields.count == 4, let pid = UInt64(first), pid > 0, let start = UInt64(fields[1]),
                      let user = UInt64(fields[2]), let system = UInt64(fields[3]), user <= UInt64.max - system else { continue }
                app = ProcessTicks(pid: pid, start: start, ticks: user + system)
            case "XPIN_RSS_KB":
                if fields.count == 1, let kb = UInt64(first), kb > 0 { result.rssMiB = Double(kb) / 1_024 }
            case "XPIN_GPU_HZ":
                if fields.count == 1, let hz = UInt64(first), (10_000_000...10_000_000_000).contains(hz) {
                    result.gpuMHz = Double(hz) / 1_000_000
                }
            case "XPIN_GPU_PERCENT":
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                let number = value.hasSuffix("%") ? String(value.dropLast()).trimmingCharacters(in: .whitespaces) : value
                if let percent = Double(number), (0...100).contains(percent) { result.gpuUsage = percent }
            case "XPIN_GPU_MC":
                // Only accept millidegrees from explicitly named GPU zones.
                if fields.count == 1, let mc = Int(first), (1_000...150_000).contains(mc) {
                    result.gpuCelsius = max(result.gpuCelsius ?? 0, Double(mc) / 1_000)
                }
            default: break
            }
        }
        if let app, let prior = process, prior.pid == app.pid, prior.start == app.start, app.ticks >= prior.ticks,
           let previous, let aggregate, cpu.value != nil {
            let elapsed = aggregate.total - previous.total
            let ticks = app.ticks - prior.ticks
            if ticks <= elapsed { result.appCPU = 100 * Double(ticks) / Double(elapsed) }
        }
        process = app
        cores = current
        return (cpu, result)
    }
}
