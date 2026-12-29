import Foundation
import XPinCore
import XPinCore

extension Regression {
    /// Run in a child process whose ANDROID_ADB_SERVER_PORT points at the
    /// isolated loopback fixture. Never use the developer's actual daemon.
    static func sharedADB(_ work: URL, version: Int) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["ANDROID_ADB_SERVER_PORT"].flatMap(UInt16.init), port > 1024, port != 5037,
              env["ADB_SERVER_SOCKET"] == nil, env["ANDROID_ADB_SERVER_ADDRESS"] == "127.0.0.1" else {
            throw Failed("missing isolated ADB endpoint")
        }
        let tool = work.appendingPathComponent("adb")
        let base = ADB(executable: tool, checkSharedServer: true)
        if version == 42 {
            do {
                _ = try await base.listedTransports()
                throw Failed("allowed unknown shared protocol")
            } catch CommandError.failed(let message) { try require(message.contains("42"), "missing protocol in diagnosis") }
            let center = DeviceCenter(adb: base, ios: nil, catalog: nil)
            await center.connectAndroidWireless(address: "192.0.2.3:44444")
            try require(center.wirelessSuccess && center.selected?.device.adbSessionID != nil,
                        "shared daemon blocked independent Wi-Fi: \(center.wirelessMessage)")
            let privatePhone = try await base.reconnect(address: "192.0.2.3:44444", serial: "serial9")
            try require(privatePhone.adbSessionID != nil, "failed to reconnect on private daemon")
            guard let selected = center.selected else { throw Failed("lost private phone") }
            await center.disconnect(selected.device)
            try require(center.wirelessSuccess && center.devices.isEmpty, "private disconnect blocked by public probe")
            await base.closeWirelessSession()
            return
        }

        let devices = try await base.devices(discovery: .existingOnly)
        try require(!devices.isEmpty && devices.allSatisfy { $0.hardwareSerial == "serial9" && $0.transportID != nil },
                    "shared identity not read: \(devices)")
        let target = devices[0]
        let adb = base.pinned(to: target)
        if env["XPIN_ADB_FIXTURE"] == "smart" {
            try require(try await base.shell(target.id, "echo 非 ASCII") == "收到\n", "serial selector")
            if version == 41 {
                let service = try await base.connectDiscoveredWireless(host: "192.168.1.9")
                try require(service?.address == "adb-serial9-abcd._adb-tls-connect._tcp" && service?.session == nil,
                            "opened a second transport for an existing Bonjour service")
            }
        }
        if let wifi = devices.first(where: \.isWireless) {
            let reuse = try await base.connectWithSession(address: wifi.id)
            try require(reuse.session == nil, "borrowed Wi-Fi was claimed")
            try require(await base.diagnosticServer.runningID == nil, "started a second daemon for a shared Wi-Fi device")
            try require(wifi.disconnectsLocally, "shared Wi-Fi must be detached locally")
            do {
                _ = try await base.disconnect(wifi)
                throw Failed("disconnected another client's Wi-Fi")
            } catch CommandError.failed(let message) { try require(message.contains("共享"), "incorrect disconnect failure") }
        }
        let archive = work.appendingPathComponent("archive.zip")
        try Data(repeating: 0x61, count: 131073).write(to: archive)
        let list = try await adb.applications(device: target.id, catalog: archive)
        try require(list.complete && list.apps.first?.name == "游戏", "catalog over sync v1: \(list.catalogError ?? "")")
        try require(try await adb.shell(target.id, "echo 非 ASCII") == "收到\n", "incorrect UTF-8 byte length or mixed stderr")
        do {
            _ = try await adb.shell(target.id, "exit 17")
            throw Failed("lost shell exit status")
        } catch CommandError.failed(let message) { try require(message.contains("denied"), "lost shell stderr") }
        let sampler = Sampler(adb: adb, device: target.id, package: "org.test")
        let frames = Task { await sampler.pollFrames() }
        defer { frames.cancel() }
        for index in 0..<6 {
            let readings = await sampler.readings(layer: "fixture", revision: 0, metrics: [.cpu, .temperature])
            try require(readings.power.value != nil && readings.power.temperatureC == 32.8, "empty battery sample")
            if index > 0 { try require(readings.cpu.value != nil, "empty concurrent CPU sample") }
            try await Task.sleep(for: .milliseconds(75))
        }
        frames.cancel()
        await frames.value

        let recorded = devices.first(where: \.isWireless) ?? target
        let capture = base.pinned(to: recorded)
        let recorder = AndroidRecorder(package: "org.test", layer: nil)
        let origin = try await recorder.start(capture, recorded.id, archive: archive, metrics: [])
        let reply = try await recorder.pull(capture, recorded.id, from: 0, metrics: [])
        var ring = DeviceRing(token: recorder.token, origin: origin)
        let samples = try ring.decode(reply, revision: 0, offset: 0, latency: 0)
        try require(samples.count == 1 && samples[0].power.value != nil, "device cache socket")
        await recorder.stop(capture, recorded.id)

        if version == 39 {
            do {
                try await adb.checkPortRestart()
                throw Failed("offered to restart debugging on a shared legacy server")
            } catch CommandError.failed(let message) { try require(message.contains("有线连接"), "no non-disruptive option") }
            do {
                try await adb.sharedDevice(target.id).openConfirmedPort()
                throw Failed("restarted phone debugging on the legacy shared daemon")
            } catch CommandError.failed(let message) { try require(message.contains("共用"), "missing coexistence warning") }
        }
        if env["XPIN_ADB_FIXTURE"] == "smart" {
            do {
                _ = try await adb.shell(target.id, "incomplete")
                throw Failed("accepted truncated shell output")
            } catch CommandError.failed(_) {}
            do {
                _ = try await adb.shell(target.id, "stall", timeout: 0.12)
                throw Failed("ignored shell deadline")
            } catch CommandError.timeout {}
            let pending = Task { try await adb.shell(target.id, "stall", timeout: 3) }
            try await Task.sleep(for: .milliseconds(80))
            pending.cancel()
            do { _ = try await pending.value; throw Failed("ignored cancellation") } catch is CancellationError {}
            let marker = work.appendingPathComponent("reused-id")
            try Data().write(to: marker)
            do {
                _ = try await adb.shell(target.id, "wrong phone")
                throw Failed("transport id reused for another serial")
            } catch CommandError.failed(let detail) { try require(detail.contains("变化"), "serial guard") }
            try FileManager.default.removeItem(at: marker)
            try await switchSharedHost(work: work, base: base, target: target)
            try await reuseWirelessAddress(work: work, base: base, phone: recorded)
        }
        try require(try await base.listedTransports().count == devices.count, "lost phone after stop")
        // Quit with a live shared wireless recording. The stop file must reach
        // the handset before the shared check closes, without any disconnect.
        let center = DeviceCenter(adb: base, ios: nil, catalog: nil)
        center.reconcile(.init(devices: [recorded]))
        guard let monitor = center.connected.first else { throw Failed("missing wireless monitor") }
        monitor.recorderArchive = archive
        monitor.package = "org.test"
        center.start(monitor)
        for _ in 0..<60 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try require(monitor.running && monitor.history.last?.power.value != nil, "wireless capture did not start")
        await center.beginShutdown().value
        try require(!monitor.running, "still recording on quit")
        do { _ = try await adb.shell(target.id, "after close"); throw Failed("closed check accepted work") }
        catch is CancellationError {}
    }

    private static func reuseWirelessAddress(work: URL, base: ADB, phone: TestDevice) async throws {
        let center = DeviceCenter(adb: base, ios: nil, catalog: nil)
        center.reconcile(.init(devices: [phone]))
        guard phone.transportID == 19, let monitor = center.connected.first else { throw Failed("missing shared Wi-Fi") }
        monitor.recorderArchive = nil
        monitor.package = "org.test"
        center.start(monitor)
        defer { center.stopAll() }
        for _ in 0..<60 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        let client = base.pinned(to: phone)
        let direct = Sampler(adb: client, device: phone.id, package: "org.test")
        let initial = await direct.readings(layer: nil, revision: 0, metrics: [.cpu])
        let polls = Task { await direct.pollFrames() }
        defer { polls.cancel() }
        var before = initial
        for _ in 0..<25 where before.frames.fps.value == nil {
            try await Task.sleep(for: .milliseconds(80))
            before = await direct.readings(layer: nil, revision: 0, metrics: [.cpu])
        }
        polls.cancel()
        await polls.value
        try require(before.frames.fps.value != nil && before.cpu.value != nil, "missing direct sampling baseline")
        try require(monitor.history.first?.power.value == 2, "missing first phone")
        let swapped = work.appendingPathComponent("other-phone")
        try Data().write(to: swapped)
        defer { try? FileManager.default.removeItem(at: swapped) }
        // Reads can race ahead of the next background scan.
        let wrong = await direct.readings(layer: nil, revision: 0, metrics: [.cpu, .temperature])
        try require(wrong.power.value == nil && wrong.power.temperatureC == nil && wrong.cpu.value == nil &&
                    wrong.frames.fps.value == nil && wrong.frames.segment > before.frames.segment,
                    "accepted payload from a different physical device")
        do {
            _ = try await Sampler.layers(adb: client, device: phone.id, package: "org.test")
            throw Failed("accepted frame layers from a reused wireless transport")
        } catch is ADBIdentityError { }
        try FileManager.default.removeItem(at: swapped)
        let returned = await direct.readings(layer: nil, revision: 0, metrics: [.cpu, .temperature])
        let resumed = await direct.readings(layer: nil, revision: 0, metrics: [.cpu])
        try require(returned.cpu.value == nil && returned.power.value == 2 && resumed.cpu.value != nil,
                    "the original phone did not resume with a fresh CPU baseline")
        try Data().write(to: swapped)
        await center.refreshDevices(userInitiated: false)
        try require(!monitor.running && monitor.connection == .offline && monitor.history.first?.power.value == 2 &&
                    monitor.history.compactMap(\.power.value).allSatisfy { $0 == 2 },
                    "background scan retained a recycled identity")
        print("PASS shared Wi-Fi rejects same-protocol, same-address and same-ID phone replacement")
    }

    private static func switchSharedHost(work: URL, base: ADB, target: TestDevice) async throws {
        let center = DeviceCenter(adb: base, ios: nil, catalog: nil)
        await center.refreshDevices()
        guard let usb = center.pendingDevices.first(where: { !$0.isWireless }) else { throw Failed("missing shared USB") }
        await center.connectPending(usb)
        guard let monitor = center.selected else { throw Failed("failed to select shared USB") }
        monitor.package = "org.test"
        center.start(monitor)
        defer { monitor.stop() }
        for _ in 0..<60 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try require(monitor.running && monitor.history.last?.power.value != nil, "shared USB did not start")
        let record = monitor.recordID
        let before = monitor.history.count
        let change = work.appendingPathComponent("change-protocol")
        try Data().write(to: change)
        do {
            _ = try await base.pinned(to: target).shell(target.id, "wrong phone")
            throw Failed("old selector followed a daemon replacement")
        } catch CommandError.failed(let message) { try require(message.contains("更换"), "missing replacement diagnostic") }
        await center.refreshDevices(userInitiated: false)
        try require(monitor.running && monitor.device.hardwareSerial == "serial9" &&
                    monitor.device.sharedADBProtocol != target.sharedADBProtocol, "did not verify the new host")
        for _ in 0..<60 where monitor.history.count == before { try await Task.sleep(for: .milliseconds(50)) }
        try require(monitor.history.count > before && monitor.history.last?.power.value != nil &&
                    monitor.recordID == record, "recording did not continue on the verified phone")
        monitor.stop()
        await center.disconnect(monitor.device)
        try require(center.wirelessSuccess && center.devices.isEmpty, "USB detach was not local")
        try FileManager.default.removeItem(at: change)
    }
}
