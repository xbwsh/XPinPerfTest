import Darwin
import Foundation
import XPinCore

/// Resolve address hints only. AndroidLink still checks the recorded serial,
/// port and live device identity before accepting a connection.
@MainActor
final class AndroidBonjour: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let type: String
    private let browser = NetServiceBrowser()
    private var pending: [String: NetService] = [:]
    private var resolved: [String: Set<String>] = [:]

    private init(type: String) {
        self.type = type
    }

    static func services() async -> String {
        // USB-to-Wi-Fi can leave a classic ADB listener. Browse both service
        // types within the same deadline, including when no shared daemon exists.
        let searches = [AndroidBonjour(type: "_adb-tls-connect._tcp"), AndroidBonjour(type: "_adb._tcp")]
        for search in searches {
            search.browser.delegate = search
            search.browser.searchForServices(ofType: search.type + ".", inDomain: "local.")
        }
        defer {
            for search in searches {
                search.browser.stop()
                search.pending.values.forEach { $0.stop() }
            }
        }
        do { try await Task.sleep(for: .milliseconds(1200)) } catch { return "" }
        return searches.flatMap { $0.resolved.values.joined().sorted() }.joined(separator: "\n")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard service.name.hasPrefix("adb-"), !service.name.contains(where: \.isWhitespace),
              pending[service.name] == nil else { return }
        pending[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 1)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        pending.removeValue(forKey: service.name)?.stop()
        resolved[service.name] = nil
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        // A late callback must not resurrect a withdrawn service.
        guard pending[sender.name] === sender else { return }
        var rows = Set<String>()
        for data in sender.addresses ?? [] {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
            var address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard address.sin_family == AF_INET else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
            let endpoint = "\(String(cString: text)):\(sender.port)"
            guard WirelessPeer.isLAN(endpoint) else { continue }
            rows.insert("\(sender.name) \(type) \(endpoint)")
        }
        resolved[sender.name] = rows
    }
}
