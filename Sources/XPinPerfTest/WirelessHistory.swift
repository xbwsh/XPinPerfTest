import Foundation
import Network

/// Only verified Wi-Fi transports are remembered. Never store a pairing code.
struct WirelessPeer: Identifiable, Equatable, Codable, Sendable {
    let platform: DevicePlatform
    let serial: String
    let name: String
    let address: String
    var paused = false

    var id: String { platform.rawValue + "/" + serial }
    var device: TestDevice {
        TestDevice(id: address, state: "device", model: name, transport: "Wi-Fi",
                   platform: platform, hardwareSerial: platform == .iPhone ? nil : serial)
    }

    init?(_ device: TestDevice) {
        guard device.state == "device", device.isWireless else { return nil }
        platform = device.platform
        name = device.name
        address = device.id
        if platform == .iPhone {
            guard address.hasPrefix("wifi:"), address.count > 5 else { return nil }
            serial = String(address.dropFirst(5))
        } else {
            guard let hardware = device.hardwareSerial, !hardware.isEmpty else { return nil }
            serial = hardware
        }
    }

    // Only accept the recorded LAN endpoint or a service advertising the same serial.
    func endpoint(services: String) -> String? {
        if platform == .android {
            for line in services.split(whereSeparator: \.isNewline) {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count >= 3, fields[1] == "_adb-tls-connect._tcp",
                      fields[0].hasPrefix("adb-\(serial)-") || "\(fields[0]).\(fields[1])" == address,
                      let candidate = fields.last, Self.isLAN(String(candidate)) else { continue }
                return String(candidate)
            }
        }
        return Self.isLAN(address) ? address : nil
    }

    static func isLAN(_ address: String) -> Bool {
        guard (try? HDC.address(address)) == address else { return false }
        let parts = ADB.hostPart(address).split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
    }
}

enum LinkAvailability: String, Sendable {
    case checking = "检测中"
    case reachable = "可尝试重连"
    case unavailable = "暂不可达"
    case unknown = "未发现"
    case changed = "地址已变更"
    case detached = "已断开"
    case failed = "重连失败"
    case connecting = "重连中"
}

/// A short TCP handshake to a previously recorded endpoint, without a debug command.
enum LinkProbe {
    static func reachable(_ address: String) async -> Bool {
        guard WirelessPeer.isLAN(address), let raw = address.split(separator: ":").last,
              let port = NWEndpoint.Port(String(raw)) else { return false }
        let link = NWConnection(host: NWEndpoint.Host(ADB.hostPart(address)), port: port, using: .tcp)
        let queue = DispatchQueue(label: "XPinPerfTest.reachability")
        let results = AsyncStream<Bool> { result in
            result.onTermination = { _ in link.cancel() }
            link.stateUpdateHandler = { state in
                switch state {
                case .ready: result.yield(true)
                case .failed, .cancelled: result.yield(false)
                default: return
                }
                result.finish()
            }
            link.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.2) { result.finish() }
        }
        for await ready in results { return ready }
        return false
    }
}

struct RetrySchedule {
    private(set) var next: TimeInterval = 0
    private var failures = 0

    mutating func update(now: TimeInterval, reachable: Bool) {
        failures = reachable ? 0 : min(3, failures + 1)
        next = now + [15.0, 30, 60, 300][failures]
    }
}

extension TestDevice {
    var ownsWirelessLink: Bool {
        isWireless && hardwareSerial != nil &&
            ((platform == .android && adbSessionID != nil) || (platform == .harmonyOS && hdcOwned == true))
    }
}

extension WirelessPeer {
    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) ||
            platform.rawValue.localizedCaseInsensitiveContains(query) || address.localizedCaseInsensitiveContains(query)
    }
}
