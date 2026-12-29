import Darwin
import Foundation
import XPinCore

/// Older shared servers do not know about Android wireless debugging. Resolve
/// Bonjour records only. Pairing/connecting still goes through the private server.
@MainActor
final class AndroidBonjour: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var pending: [NetService] = []
    private var rows = Set<String>()

    static func services() async -> String {
        let search = AndroidBonjour()
        search.browser.delegate = search
        search.browser.searchForServices(ofType: "_adb-tls-connect._tcp.", inDomain: "local.")
        defer {
            search.browser.stop()
            search.pending.forEach { $0.stop() }
        }
        do { try await Task.sleep(for: .milliseconds(1200)) } catch { return "" }
        return search.rows.sorted().joined(separator: "\n")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard service.name.hasPrefix("adb-"), !service.name.contains(where: \.isWhitespace) else { return }
        pending.append(service)
        service.delegate = self
        service.resolve(withTimeout: 1)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        for data in sender.addresses ?? [] {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
            var address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard address.sin_family == AF_INET else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
            let endpoint = "\(String(cString: text)):\(sender.port)"
            guard WirelessPeer.isLAN(endpoint) else { continue }
            rows.insert("\(sender.name) _adb-tls-connect._tcp \(endpoint)")
        }
    }
}
