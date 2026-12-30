import Foundation
import XPinCore

extension Regression {
    static func sidebarDeviceGroups() async throws {
        let suite = "XPinPerfTest.device-groups." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        // The serial and the model are deliberately identical across platforms.
        func row(_ platform: DevicePlatform, _ serial: String, wifi: Bool) -> TestDevice {
            let address = platform == .iPhone ? "wifi:" + serial : "192.168.1.\(serial):5555"
            return TestDevice(id: wifi ? address : serial, state: "device", model: "Phone",
                              transport: wifi ? "Wi-Fi" : "USB", platform: platform,
                              hardwareSerial: platform == .iPhone ? nil : serial)
        }
        let platforms = DevicePlatform.allCases
        let saved = platforms.map { row($0, "11", wifi: true) }
        let cables = platforms.map { row($0, "12", wifi: false) }
        let peers = (saved + cables).compactMap(WirelessPeer.verified)
        prefs.set(try JSONEncoder().encode(peers), forKey: "wirelessPeers.v1")
        let center = DeviceCenter(adb: nil, ios: nil, catalog: nil)
        center.loadHistory(prefs)
        let fresh = platforms.map { row($0, "13", wifi: true) }
        let results = platforms.flatMap { [row($0, "11", wifi: false), row($0, "13", wifi: false)] }
            + saved + cables + fresh
        center.reconcile(.init(devices: results), admitNew: false)
        try require(center.sidebarPending == fresh && center.sidebarPeers == peers && center.connected.isEmpty,
                    "discovery promoted a known phone or duplicated its USB alias")
        for peer in peers {
            guard let listed = center.sidebarDiscovery.known[peer.id] else {
                throw Failed("discovery lost the known route for \(peer.platform)")
            }
            try require(listed.isWireless == !peer.address.isEmpty &&
                        center.wirelessStatus(for: peer, pending: listed) == (peer.address.isEmpty ? nil : .ready) &&
                        center.shortcut(for: peer) == (peer.address.isEmpty ? .transfer : .reconnect) &&
                        center.pendingUSB(for: listed)?.id == peer.serial,
                        "wrong shortcut or USB alternative for \(peer.platform)")
        }
        let newWireless = platforms.map { row($0, "12", wifi: true) }
        center.reconcile(.init(devices: newWireless), admitNew: false)
        try require(center.sidebarPending.isEmpty && center.sidebarPeers == peers &&
                    peers.filter { $0.address.isEmpty }.allSatisfy {
                        center.shortcut(for: $0) == .connect &&
                        center.wirelessStatus(for: $0, pending: center.sidebarDiscovery.known[$0.id]) == nil
                    },
                    "USB history with newly available Wi-Fi lost the direct connection action")
        let denied = platforms.map { TestDevice(id: "11", state: "unauthorized", transport: "USB", platform: $0) }
        center.reconcile(.init(devices: denied), admitNew: false)
        try require(peers.filter { !$0.address.isEmpty }.allSatisfy {
            center.wirelessStatus(for: $0, pending: center.sidebarDiscovery.known[$0.id]) == nil &&
            center.reconnectHint(for: $0) != nil
        }, "unauthorized phones were treated as absent or ready")
        let replacement = TestDevice(id: row(.android, "11", wifi: true).id, state: "device", model: "Phone",
                                     transport: "Wi-Fi", hardwareSerial: "other")
        center.reconcile(.init(devices: [replacement]), admitNew: false)
        let android = WirelessPeer(row(.android, "11", wifi: true))!
        try require(center.sidebarPending == [replacement] && center.sidebarDiscovery.known.isEmpty &&
                    center.sidebarPeers == peers && center.wirelessStatus(for: android, pending: nil) == nil &&
                    center.reconnectHint(for: android) != nil &&
                    center.shortcut(for: android) == .find, "reassigned address was mistaken for a saved phone")
        let moved = TestDevice(id: "192.168.1.21:5555", state: "device", model: "Phone",
                               transport: "Wi-Fi", hardwareSerial: android.serial)
        center.reconcile(.init(devices: [replacement, moved]), admitNew: false)
        try require(center.wirelessStatus(for: android, pending: center.sidebarDiscovery.known[android.id]) == .ready &&
                    center.shortcut(for: android) == .reconnect, "saved IP conflict hid the verified new Wi-Fi route")
        for phone in saved {
            center.reconcile(.init(devices: [phone]), only: phone.platform, onlyAddress: phone.id)
        }
        center.reconcile(.init(devices: results), admitNew: false)
        try require(center.sidebarMonitors.count == platforms.count && center.sidebarPending == fresh &&
                    center.sidebarPeers.map(\.id) == peers.filter { $0.address.isEmpty }.map(\.id),
                    "connected, recent and new phones were counted together")
        for phone in center.devices {
            await center.disconnect(phone)
            try require(center.wirelessSuccess, "failed to detach \(phone.platform)")
        }
        try require(center.sidebarPeers.filter(\.paused).count == saved.count &&
                    center.sidebarPeers.filter(\.paused).allSatisfy {
                        center.wirelessStatus(for: $0, pending: center.sidebarDiscovery.known[$0.id]) == nil &&
                        center.shortcut(for: $0) == .reconnect
                    }, "manual disconnect left a label or removed the reconnect button")
        center.reconcile(.init(devices: results), admitNew: false)
        try require(center.sidebarMonitors.isEmpty && center.sidebarPending == fresh &&
                    Set(center.sidebarPeers.map(\.id)) == Set(peers.map(\.id)) &&
                    center.sidebarPeers.filter(\.paused).count == saved.count &&
                    center.sidebarPeers.filter(\.paused).allSatisfy {
                        center.wirelessStatus(for: $0, pending: center.sidebarDiscovery.known[$0.id]) == .ready
                    },
                    "manual detach and Find moved a known phone out of Recents")
        center.reconcile(.init(devices: []), admitNew: false)
        try require(center.sidebarPending.isEmpty && center.sidebarPeers.count == peers.count &&
                    peers.filter { $0.address.isEmpty }.allSatisfy { center.shortcut(for: $0) == .setup },
                    "empty search failed to clear new phones or lost recent phones")
        await center.beginShutdown().value
        print("PASS: Android, Harmony and iPhone keep connected, new and recent devices separate")
    }

    static func wirelessSearchResults(_ work: URL) async throws {
        let suite = "XPinPerfTest.wireless-search." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let folder = work.appendingPathComponent("wireless-search")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("bridge")
        try FileManager.default.copyItem(at: work.appendingPathComponent("bridge"), to: tool)
        let signal = folder.appendingPathComponent("apple-wifi")
        try Data().write(to: signal)
        var apple = WirelessPeer(TestDevice(id: "wifi:phone", state: "device", transport: "Wi-Fi", platform: .iPhone))!
        apple.paused = true
        var android = WirelessPeer(TestDevice(id: "192.168.1.11:5555", state: "device", transport: "Wi-Fi", hardwareSerial: "a"))!
        android.paused = true
        let harmony = WirelessPeer(TestDevice(id: "192.168.1.12:5555", state: "device", transport: "Wi-Fi",
                                             platform: .harmonyOS, hardwareSerial: "h"))!
        let missing = WirelessPeer(TestDevice(id: "wifi:missing", state: "device", transport: "Wi-Fi", platform: .iPhone))!
        let history = [apple, android, harmony, missing]
        prefs.set(try JSONEncoder().encode(history), forKey: "wirelessPeers.v1")
        let center = DeviceCenter(adb: nil, ios: IOSBridge(executable: tool), catalog: nil)
        center.loadHistory(prefs)
        func status(_ peer: WirelessPeer) -> DeviceCenter.WirelessStatus? {
            center.wirelessStatus(for: peer, pending: center.sidebarDiscovery.known[peer.id])
        }
        center.linkProbe = { $0 == "192.168.1.11:5555" }
        await center.discoverAtLaunch()
        try require(history.allSatisfy { status($0) == nil } &&
                    !center.hasSearched, "history alone advertised wireless availability")
        await center.refreshDevices()
        try require(status(apple) == .ready && status(android) == .notFound && status(harmony) == .notFound &&
                    status(missing) == .notFound && center.sidebarPending.map(\.id) == ["wifi:other"] &&
                    center.devices.isEmpty && center.remembered == history,
                    "Find promoted a saved Android port without ADB or missed a discovered iPhone")
        try require(try String(contentsOf: folder.appendingPathComponent("apple-args"), encoding: .utf8) == "--list-only --models",
                    "search attempted to connect to an iPhone")
        try FileManager.default.removeItem(at: signal)
        center.linkProbe = { $0 == "192.168.1.12:5555" }
        await center.refreshDevices()
        try require(status(apple) == .notFound && status(missing) == .notFound && status(android) == .notFound &&
                    status(harmony) == .ready && history.allSatisfy { center.shortcut(for: $0) == .reconnect },
                    "new Find kept stale availability, ignored a paused phone or hid the manual action")
        center.linkProbe = { _ in
            try? await Task.sleep(for: .seconds(5))
            return true
        }
        let search = Task { await center.refreshDevices() }
        for _ in 0..<100 where status(harmony) != .checking { try await Task.sleep(for: .milliseconds(10)) }
        try require(status(harmony) == .checking && !center.refreshing && center.shortcut(for: harmony) == .reconnect,
                    "a slow port check blocked one-tap reconnect")
        search.cancel()
        await search.value
        try require(status(android) == .notFound && status(harmony) == .ready && center.devices.isEmpty &&
                    center.remembered == history, "cancelled search left a spinner, attached a phone or changed preferences")
        await center.beginShutdown().value
        print("PASS: wireless Find shows two outcomes, preserves manual pause and allows direct reconnect")
    }

    static func wirelessADBFixture(_ work: URL, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("adb")
        let script = try String(contentsOf: work.appendingPathComponent("adb"), encoding: .utf8)
        try script.replacingOccurrences(of: "192.0.2.3", with: "192.168.2.3").write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return tool
    }

    static func androidWirelessSearch(_ work: URL) async throws {
        let suite = "XPinPerfTest.android-search." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let folder = work.appendingPathComponent("android-search")
        let tool = try wirelessADBFixture(work, in: folder)
        func mark(_ flag: String) throws { try Data().write(to: folder.appendingPathComponent(flag)) }
        func clear(_ flag: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(flag)) }
        let address = "192.168.2.3:44444"
        func saved(_ serial: String) -> WirelessPeer {
            WirelessPeer(TestDevice(id: address, state: "device", transport: "Wi-Fi", hardwareSerial: serial))!
        }
        let phone = saved("serial9"), other = saved("serial91")
        prefs.set(try JSONEncoder().encode([phone, other]), forKey: "wirelessPeers.v1")
        let adb = ADB(executable: tool)
        let center = DeviceCenter(adb: adb, ios: nil, catalog: nil)
        center.loadHistory(prefs)
        func status(_ peer: WirelessPeer) -> DeviceCenter.WirelessStatus? {
            center.wirelessStatus(for: peer, pending: center.sidebarDiscovery.known[peer.id])
        }
        let meter = ProbeMeter()
        center.linkProbe = { endpoint in
            _ = await meter.probe()
            return endpoint == address
        }
        try mark("usb")
        await center.refreshDevices()
        try require(await meter.count == 0 && status(phone) == .notFound && status(other) == .notFound &&
                    center.wirelessStatus(for: phone, pending: phone.device) == .notFound &&
                    center.shortcut(for: phone) == .reconnect, "USB, a heartbeat or a stored Android IP was treated as live Wi-Fi")
        try mark("fresh-advert")
        await center.refreshDevices()
        try require(await meter.count == 1 && status(phone) == .ready && status(other) == .notFound,
                    "an Android advertisement enabled both phones that previously used its address")
        let offline = TestDevice(id: address, state: "offline", transport: "Wi-Fi")
        center.reconcile(.init(devices: [offline]), admitNew: false)
        await center.checkHistory(force: true)
        try require(status(phone) == .notFound && center.shortcut(for: phone) == .reconnect &&
                    center.reconnectHint(for: phone) == nil, "an offline ADB listing implied availability or address reuse")
        try clear("fresh-advert")
        await center.refreshDevices()
        try require(await meter.count == 1 && status(phone) == .notFound && status(other) == .notFound,
                    "Find reused a stale advertisement after Wi-Fi was disabled")
        // The background list sees a new transport at the saved IP without reading its serial.
        try clear("usb")
        try mark("shared-target")
        let watch = Task { await center.watchLocalLinks() }
        for _ in 0..<150 where center.checkingLinks.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        watch.cancel()
        await watch.value
        try require(center.checkingLinks.contains { $0.id == phone.serial } &&
                    status(phone) == .notFound && status(other) == .notFound,
                    "the passive ADB list promoted a saved address without an identity")
        try clear("shared-target")

        try mark("fresh-advert")
        await center.refreshDevices()
        try require(status(phone) == .ready, "Android advertisement was not rediscovered")
        center.linkProbe = { _ in
            try? await Task.sleep(for: .seconds(5))
            return true
        }
        let search = Task { await center.refreshDevices() }
        for _ in 0..<150 where center.availability[phone.id] != .checking { try await Task.sleep(for: .milliseconds(10)) }
        try require(status(phone) == .checking && !center.refreshing && center.shortcut(for: phone) == .reconnect,
                    "stale Android status or blocked reconnect during a new search")
        search.cancel()
        await search.value
        try require(status(phone) == .notFound, "a cancelled Android search restored stale availability")
        center.linkProbe = { _ in false }
        await center.refreshDevices()
        try require(status(phone) == .notFound && center.availability[phone.id] == .unavailable,
                    "an advertisement alone enabled reconnect on a closed port")
        try clear("fresh-advert")
        let calls = try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)
        try require(!calls.contains("connect ") && !calls.contains("tcpip") && center.devices.isEmpty,
                    "Find opened or restarted an Android transport")

        // A private daemon can keep the exact same transport ID after the phone goes offline.
        _ = try await adb.connect(address: address)
        await center.refreshDevices()
        try require(status(phone) == .ready && status(other) != .ready, "verified private ADB Wi-Fi was not recognized")
        try mark("stale-target")
        await center.refreshDevices()
        try require(status(phone) == .notFound && status(other) != .ready,
                    "a stale private ADB transport inherited the phone's cached identity")
        try clear("stale-target")
        await center.reconnect(phone)
        try require(center.wirelessSuccess && center.devices.contains { $0.isWireless && $0.hardwareSerial == phone.serial },
                    "a phone without a broadcast could not be reconnected manually")
        await center.beginShutdown().value
        print("PASS: Android Wi-Fi discovery requires a matching live route and preserves manual reconnect")
    }

    static func iphoneRediscovery(_ work: URL) async throws {
        let suite = "XPinPerfTest.iphone-search." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let folder = work.appendingPathComponent("iphone-search")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("bridge")
        try FileManager.default.copyItem(at: work.appendingPathComponent("bridge"), to: tool)
        try Data().write(to: folder.appendingPathComponent("apple-wifi"))
        func open() -> DeviceCenter {
            let center = DeviceCenter(adb: nil, ios: IOSBridge(executable: tool), catalog: nil)
            center.loadHistory(prefs)
            return center
        }
        let center = open()
        await center.refreshDevices()
        guard let usb = center.pendingDevices.first(where: { !$0.isWireless }),
              let other = center.sidebarPending.first(where: { $0.id == "wifi:other" }) else {
            throw Failed("iPhone discovery missing USB or second phone")
        }
        _ = await center.switchPendingToWireless(usb)
        guard let wifi = center.devices.first, let peer = center.wirelessHistory(for: wifi) else {
            throw Failed("iPhone USB conversion did not create wireless history")
        }
        center.setAutomaticReconnect(true, for: peer)
        await center.disconnect(wifi)
        await center.refreshDevices()
        try require(center.connected.isEmpty && center.sidebarPending == [other] &&
                    center.sidebarPeers.first?.id == peer.id && center.sidebarPeers.first?.paused == true &&
                    center.shortcut(for: peer) == .reconnect, "Find moved the disconnected iPhone out of recent devices")
        try require(center.pendingUSB(for: peer.device)?.id == usb.id && center.pendingUSB(for: other) == nil,
                    "paused iPhone lost its wired option or assigned it to another phone")
        await center.beginShutdown().value

        let reopened = open()
        await reopened.discoverAtLaunch()
        try require(!reopened.hasSearched && reopened.connected.isEmpty, "iPhone detach did not pause startup")
        reopened.reconcile(.init(devices: [wifi]), admitNew: false)
        try require(reopened.sidebarPending.isEmpty && reopened.sidebarPeers.first?.paused == true &&
                    reopened.discoveredDevices == [wifi] && reopened.pendingUSB(for: peer.device) == nil,
                    "Wi-Fi-only discovery restored a paused iPhone as pending")
        await reopened.historyAction(peer, action: .rediscover)
        try require(reopened.reconnectErrors.isEmpty && reopened.sidebarPending == [other], "paused iPhone reported missing")
        await reopened.historyAction(peer, action: .reconnect)
        try require(reopened.devices == [wifi] && reopened.remembered.first?.paused == false &&
                    reopened.sidebarPending == [other] && reopened.sidebarPeers.isEmpty,
                    "manual wireless reconnect did not restore only the chosen iPhone")
        // Searching while attached leaves the other transport hidden behind the active row.
        await reopened.refreshDevices()
        await reopened.disconnect(wifi)
        try require(reopened.sidebarPending == [other] && !reopened.pendingDevices.contains { $0.samePhone(as: wifi) },
                    "old USB listing surfaced after Wi-Fi disconnect")
        await reopened.refreshDevices()
        guard let cable = reopened.pendingUSB(for: peer.device) else { throw Failed("wired option not restored by Find") }
        await reopened.connectPending(cable)
        try require(reopened.devices.map(\.id) == [usb.id] && reopened.sidebarPending == [other],
                    "wired choice connected a different iPhone")
        await reopened.enableWireless(from: cable)
        try require(reopened.devices.contains(wifi), "connected USB iPhone could not switch to Wi-Fi")
        await reopened.disconnect(wifi)
        try require(reopened.devices.map(\.id) == [usb.id] && reopened.sidebarPeers.isEmpty,
                    "wireless detach hid or disconnected the active cable")
        reopened.reconcile(.init(devices: [wifi, other]), admitNew: false)
        try require(reopened.devices.isEmpty && reopened.sidebarPending == [other] &&
                    reopened.sidebarPeers.first?.paused == true && reopened.pendingUSB(for: peer.device) == nil,
                    "unplugging after a wireless disconnect restored an old connection choice")
        await reopened.beginShutdown().value

        // A previously wired phone can acquire its first Wi-Fi route directly from Recents.
        let wired = DeviceCenter(adb: nil, ios: IOSBridge(executable: tool), catalog: nil)
        await wired.refreshDevices()
        await wired.connectPending(usb)
        guard let firstCable = wired.devices.first, let usbPeer = wired.remembered.first,
              usbPeer.address.isEmpty else { throw Failed("missing USB-only iPhone history") }
        await wired.disconnect(firstCable)
        await wired.refreshDevices()
        try require(wired.sidebarPending == [other] && wired.sidebarPeers == [usbPeer] &&
                    wired.shortcut(for: usbPeer) == .connect, "wired history lost the discovered Wi-Fi action")
        await wired.historyAction(usbPeer, action: .reconnect)
        try require(wired.devices == [wifi] && wired.remembered.map(\.address) == [wifi.id] &&
                    wired.sidebarPending == [other], "first wireless connection from a USB history card failed")
        await wired.beginShutdown().value
        print("PASS: iPhone USB to Wi-Fi, manual disconnect, rediscovery, startup pause and one-tap reconnect")
    }

    static func wirelessShortcuts(_ work: URL) async throws {
        let suite = "XPinPerfTest.wireless." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let folder = work.appendingPathComponent("wireless-shortcuts")
        let fm = FileManager.default
        let tool = try wirelessADBFixture(work, in: folder)
        let bridge = folder.appendingPathComponent("bridge")
        try fm.copyItem(at: work.appendingPathComponent("bridge"), to: bridge)
        func mark(_ flag: String) throws { try Data().write(to: folder.appendingPathComponent(flag)) }
        func clear(_ flag: String) throws { try fm.removeItem(at: folder.appendingPathComponent(flag)) }
        func log() throws -> String { try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8) }
        func attempts() throws -> [String] {
            try log().split(separator: "\n").filter { $0.hasPrefix("connect ") }.map(String.init)
        }
        func reopen(_ shared: WirelessHistoryStore? = nil) -> DeviceCenter {
            let center = DeviceCenter(adb: ADB(executable: tool), ios: IOSBridge(executable: bridge), catalog: nil)
            center.loadHistory(prefs, sharedStore: shared)
            center.linkProbe = { _ in false }
            return center
        }

        // Generate real history through USB conversion, not through a synthetic Wi-Fi row.
        try mark("usb")
        try mark("default-port")
        let first = reopen()
        await first.refreshDevices()
        guard let cable = first.sidebarPending.first(where: { $0.id == "serial9" }) else { throw Failed("missing USB fixture") }
        _ = await first.switchPendingToWireless(cable)
        guard let original = first.wirelessHistory(for: cable) else { throw Failed("wireless history not saved") }
        try require(original.address == "192.168.2.3:5555" && first.showReconnectTip, "USB shortcut onboarding")
        await first.beginShutdown().value
        try clear("usb")

        let other = WirelessPeer(TestDevice(id: "wifi:phone", state: "device", transport: "Wi-Fi", platform: .iPhone))!
        let usbOnly = WirelessPeer.verified(TestDevice(id: "only", state: "device", transport: "USB", hardwareSerial: "only"))!
        prefs.set(try JSONEncoder().encode([other, usbOnly, original]), forKey: "wirelessPeers.v1")
        let manual = reopen()
        await manual.discoverAtLaunch()
        try require(!manual.hasSearched && manual.sidebarPeers.first == original && manual.automaticPeerID == nil,
                    "startup default or shared order overrode app recency")
        try require(manual.shortcut(for: original) == .reconnect && manual.shortcut(for: usbOnly) == .setup,
                    "unknown availability hid a usable shortcut")
        manual.setAutomaticReconnect(true, for: usbOnly)
        try require(manual.automaticPeerID == nil, "USB-only auto connection")
        await manual.historyAction(original, action: .reconnect)
        try require(manual.selected?.device.id == original.address && !manual.running && !manual.showReconnectTip,
                    "one tap on an unprobed history row should connect")
        manual.setAutomaticReconnect(true, for: other)
        manual.setAutomaticReconnect(true, for: original)
        try require(manual.automaticPeerID == original.id, "automatic selection did not replace prior phone")
        await manual.beginShutdown().value

        try clear("default-port")
        try mark("fresh-advert")
        try mark("apple-wifi")
        let automatic = reopen()
        await automatic.discoverAtLaunch()
        await automatic.discoverAtLaunch()
        guard let wifi = automatic.selected?.device, let current = automatic.wirelessHistory(for: wifi) else {
            throw Failed("opted-in startup did not connect")
        }
        let moved = "192.168.2.3:44444"
        try require(current.id == original.id && current.address == moved && automatic.connected.count == 1 &&
                    !automatic.running && !fm.fileExists(atPath: folder.appendingPathComponent("apple-args").path),
                    "automatic connection touched an unrelated phone or ignored the new port")
        try require(try attempts() == ["connect " + original.address, "connect " + original.address, "connect " + moved],
                    "unexpected extra connect attempt")
        await automatic.disconnect(wifi)
        try require(automatic.devices.isEmpty, "could not manually disconnect an automatically connected device")
        await automatic.beginShutdown().value
        let paused = reopen()
        await paused.discoverAtLaunch()
        try require(!paused.hasSearched && paused.automaticPeerID == original.id && paused.sidebarPeers.first?.paused == true,
                    "manual disconnect did not suspend auto connect across launches")
        await paused.historyAction(original, action: .reconnect)
        try require(paused.wirelessSuccess && paused.remembered.first?.paused == false, "explicit resume from a stale row")
        await paused.beginShutdown().value

        try mark("port-closed")
        let retry = reopen()
        await retry.discoverAtLaunch()
        let failedAttempts = try attempts()
        await retry.discoverAtLaunch()
        try require(try attempts() == failedAttempts && retry.notice == nil && retry.devices.isEmpty &&
                    retry.shortcut(for: current) == .retry && retry.reconnectHint(for: current) != nil,
                    "failed startup retried, showed a modal or hid retry")
        try clear("port-closed")
        await retry.historyAction(current, action: .reconnect)
        try require(retry.wirelessSuccess && retry.reconnectErrors.isEmpty, "in-place retry failed")
        retry.setAutomaticReconnect(false, for: current)
        await retry.beginShutdown().value
        let disabled = reopen()
        await disabled.discoverAtLaunch()
        try require(disabled.devices.isEmpty && disabled.automaticPeerID == nil, "disabled auto-connect restored")
        disabled.setAutomaticReconnect(true, for: current)
        disabled.forget(current)
        await disabled.historyAction(current, action: .reconnect)
        try require(disabled.devices.isEmpty && reopen().automaticPeerID == nil, "forgotten peer remained selected")
        await disabled.beginShutdown().value

        let apple = reopen()
        let records = folder.appendingPathComponent("records")
        apple.enableRecovery(at: records)
        await apple.historyAction(other, action: .rediscover)
        try require(apple.notice == nil && apple.reconnectErrors.isEmpty &&
                    apple.discoveredDevices.contains { $0.id == other.address } &&
                    !apple.sidebarPending.contains { $0.id == other.address } &&
                    apple.sidebarPeers.contains { $0.id == other.id }, "found iPhone reported missing")
        await apple.historyAction(other, action: .reconnect)
        guard let attached = apple.selected, attached.device.id == other.address && !apple.running else {
            throw Failed("failed to reuse discovered Wi-Fi")
        }
        apple.setAutomaticReconnect(true, for: other)
        attached.package = "com.example.my-game"
        apple.start(attached)
        for _ in 0..<80 where attached.history.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        attached.stop()
        try require(attached.hasRecording, "missing mock recording")
        await apple.beginShutdown().value
        let targeted = reopen()
        targeted.enableRecovery(at: records)
        guard let archived = targeted.selected else { throw Failed("missing restored selection") }
        await targeted.discoverAtLaunch()
        let args = try String(contentsOf: folder.appendingPathComponent("apple-args"), encoding: .utf8)
        try require(args == "--only wifi:phone" && targeted.connected.count == 1 &&
                    targeted.connected.first?.device.id == other.address, "iPhone auto-connect was not directed")
        try require(targeted.selected === archived && !targeted.running, "startup replaced a selected recording")
        await targeted.beginShutdown().value

        // Simulate another client forgetting and adding the same serial while PerfTest is closed.
        let shared = WirelessHistoryStore(directory: folder.appendingPathComponent("shared"))
        let migrated = reopen(shared)
        try require(migrated.automaticPeerID == other.id, "sharing history erased local opt-in")
        await migrated.beginShutdown().value
        try shared.update(forgetting: [other.id])
        try shared.update(adding: [other])
        let revoked = reopen(shared)
        await revoked.discoverAtLaunch()
        try require(revoked.automaticPeerID == nil && revoked.connected.isEmpty, "forget restored old opt-in")
        try shared.update(forgetting: [other.id])
        await revoked.historyAction(other, action: .reconnect)
        try require(try revoked.connected.isEmpty && !shared.load().contains(where: { $0.id == other.id }),
                    "stale shortcut undid a cross-app forget")
        await revoked.beginShutdown().value

        let wrong = WirelessPeer(TestDevice(id: moved, state: "device", transport: "Wi-Fi", hardwareSerial: "wrong"))!
        prefs.set(try JSONEncoder().encode([wrong]), forKey: "wirelessPeers.v1")
        let mismatch = reopen()
        mismatch.setAutomaticReconnect(true, for: wrong)
        await mismatch.discoverAtLaunch()
        try require(try mismatch.connected.isEmpty && mismatch.notice == nil && !mismatch.wirelessSuccess &&
                    mismatch.remembered == [wrong] && log().contains("disconnect " + moved),
                    "startup accepted or retained a different phone at the saved address")
        await mismatch.beginShutdown().value
        let calls = try log()
        try require(!calls.contains("kill-server") && !calls.contains("tcpip "), "shortcut restarted a debug service")
        print("PASS: one-tap Wi-Fi, startup opt-in, disconnect pause, changed address, retry, forget and targeted iPhone")
        print("PASS: startup preserves archived selection, honors cross-app deletion and rejects a replaced handset")
    }
}
