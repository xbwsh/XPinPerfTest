import Foundation
import XPinCore

extension Regression {
    static func harmonyReadings() throws {
        let listing = "A\t\tUSB\tUnauthorized\tlocalhost\thdc\r\n192.0.2.4:5555 TCP Connected localhost hdc\nB USB Offline localhost"
        let devices = try HDC.targets(listing)
        try require(devices.map(\.state) == ["unauthorized", "device", "offline"] &&
                    devices[1].platform == .harmonyOS && devices[1].isWireless, "HDC states")
        try require(try HDC.targets("[Empty]\n").isEmpty, "empty HDC")
        try require(try HDC.targets("[Empty]\r\n\thdc\r\n").isEmpty, "verbose HDC empty list")
        try require((try? HDC.targets("[Empty]\n[Fail] service unavailable")) == nil,
                    "HDC diagnostics must not be taken as a confirmed disconnect")
        try require((try? HDC.targets("[Fail] no HDC server")) == nil, "HDC server error treated as unplug")
        try require(HDC.wifiIPv4("wlan0   Link encap:Ethernet\n   inet addr:192.0.2.4  Bcast:192.0.2.255") == "192.0.2.4" &&
                    HDC.wifiIPv4("3: wlan0    inet 10.0.0.4/24 scope global") == "10.0.0.4", "Harmony Wi-Fi IP formats")
        for raw in ["0.0.0.0", "127.0.0.1", "224.0.0.1", "255.255.255.255", "256.0.1.1", "1.1.1.1:80", "1..1.1"] {
            try require(HDC.wifiIPv4("inet addr:\(raw) Bcast:192.0.2.255") == nil, "invalid Wi-Fi IP accepted")
        }
        try require(HDC.wifiIPv4("inet6 addr: ::ffff:192.0.2.4\nMask:255.255.255.0") == nil, "non-IPv4 matched")
        for raw in ["", "192.0.2.1", "192.0.2.4:0", "256.0.0.1:5555", "192.0.2.4:65536", "192.0.2.4:5555 -remove"] {
            try require((try? HDC.address(raw)) == nil, "invalid HDC address accepted")
        }
        try require(HDC.validBundle("com.example.APP_V2") && !HDC.validBundle("a;echo hello") &&
                    !HDC.validBundle("abc\ntrue") && !HDC.validBundle("a..b"), "unsafe bundle passed to pidof")
        let layer = "UnityPlayerSurface"
        let source = """
            cpu 10 20 30 40 50
            XPIN_PID
            123 337
             surface [GameOverlay] NodeId[4294967297] LayerId[1]:
             surface [\(layer)] NodeId[\(UInt64(337) << 32 | 11)] LayerId[2]:
            """
        try require(HarmonySampler.surfaces(source).map(\.name) == [layer], "non-game surface accepted")
        let repeated = HarmonySampler.surfaces(source + "\n surface [\(layer)] NodeId[\(UInt64(337) << 32 | 11)] LayerId[2]:")
        try require(repeated.count == 1 && repeated[0].nameIsUnique, "same node listed twice treated as a conflict")
        let duplicate = HarmonySampler.surfaces(source + "\n surface [\(layer)] NodeId[8589934593] LayerId[3]:")
        try require(duplicate.count == 1 && duplicate[0].node == (UInt64(337) << 32 | 11) && !duplicate[0].nameIsUnique,
                    "same-name game node must remain available by ID only")
        let raw = """
             surface [Other]:
            25:27
             surface [\(layer)]:
            21:24
            13:19
            13:19
            10
            0:0
            error
             surface [Other]:
            11:15
            """
        let times = HarmonySampler.timestamps(raw, name: layer)
        try require(times == [10, 19, 24], "submit time used instead of presentation, mixed surfaces or duplicate")
        try require(HarmonySampler.timestamps(raw + "\n surface [\(layer)]:\n25:28", name: layer).isEmpty,
                    "combined independent same-name frame buffers")
        var baseline = FrameWindow()
        try require(baseline.add(times, layer: layer).isEmpty &&
                    baseline.add([10, 19, 24, 33, 44], layer: layer) == [9, 11], "overlapping HDC buffers counted")
        func power(_ status: Int, _ plug: Int, _ voltage: Int, _ current: Int) -> Reading {
            var units = BatteryUnits()
            return HarmonySampler.power("chargingStatus: \(status)\npluggedType: \(plug)\nvoltage: \(voltage)\nnowCurrent: \(current)",
                                        units: &units)
        }
        let charging = power(1, 1, 4_000_000, 1500)
        try require(charging.value == nil && charging.batteryFlowWatts == 6 &&
                    power(2, 2, 4_000, -500).value == nil &&
                    power(0, 0, 4_000_000, -1000).value == 4 &&
                    power(2, 0, 4_000, -2_000_000).value == 8 &&
                    power(0, 0, 1, -2000).value == nil, "HDC charge, voltage or current units")
        try harmonyChargeUnits()
        print("PASS: HDC states and validation, RenderService PID matching, frame buffers, battery units")
    }

    static func harmonyChargeUnits() throws {
        func dump(_ now: String, average: String = "6580") -> String {
            """
            --------BatteryService--------
            Current time: 2026-12-26 15:14:05.114
            capacity: 75
            chargingStatus: 1
            pluggedType: 1
            voltage: 4500000
            present: 1
            nowCurrent: \(now)
            currentAverage: \(average)
            """
        }
        var units = BatteryUnits()
        for value in [6_770, 6_001, 6_520, 7_140, 5_990, 8_050] {
            let row = HarmonySampler.power(dump(String(value)), units: &units)
            try require(row.currentScale?.microamps == false && row.value == nil &&
                        row.batteryFlowWatts == Double(value) * 4.5 / 1000, "first fast-charge current pending or averaged")
        }
        var legacy = BatteryUnits()
        let old = "chargingStatus: 1\npluggedType: 1\nvoltage: 4500\nnowCurrent: 7000"
        let pending = HarmonySampler.power(old, units: &legacy)
        try require(pending.currentScale == nil && pending.batteryFlowWatts == nil && pending.rawPower != nil,
                    "ambiguous legacy current guessed without evidence")
        let supported = HarmonySampler.power(old + "\ncurrentAverage: 5210", units: &legacy)
        try require(supported.batteryFlowWatts == 31.5, "legacy mA corroboration")
        var micro = BatteryUnits()
        let tiny = HarmonySampler.power(dump("7000", average: "550000"), units: &micro)
        let large = HarmonySampler.power(dump("7500000", average: "6550000"), units: &micro)
        let later = HarmonySampler.power(dump("6500"), units: &micro)
        try require(tiny.batteryFlowWatts == 0.0315 && large.batteryFlowWatts == 33.75 &&
                    later.batteryFlowWatts == 0.02925, "legacy µA evidence lost")
        let tagged = HarmonySampler.power(dump("7000 mA"), units: &micro)
        try require(tagged.batteryFlowWatts == 31.5 &&
                    tagged.rawPower?.resolved(microamps: true).batteryFlowWatts == 31.5, "explicit mA lost on unit revision")
        for suffix in [" uA", "µA", "μA"] {
            let explicit = HarmonySampler.power(dump("7000" + suffix), units: &micro)
            try require(explicit.batteryFlowWatts == 0.0315 && explicit.value == nil, "explicit µA")
        }
        for text in [dump("6500 mA") + "\nnowCurrent: 600000",
                     dump("6500").replacingOccurrences(of: "present: 1", with: "present: false")] {
            var rejected = BatteryUnits()
            let row = HarmonySampler.power(text, units: &rejected)
            try require(row.rawPower == nil && row.batteryFlowWatts == nil && row.value == nil &&
                        rejected.scale(for: .service) == nil, "ambiguous current or absent battery treated as measured")
        }
        let sentinel = HarmonySampler.power(dump("-1"), units: &units)
        try require(sentinel.batteryFlowWatts == nil && sentinel.rawPower == nil,
                    "missing current sentinel incorrectly converted using an existing unit")
        for value in ["0", "-1", "", "NaN", "inf", "6569 W", "51500000"] {
            var blank = BatteryUnits()
            let row = HarmonySampler.power(dump(value), units: &blank)
            try require(row.batteryFlowWatts == nil && row.value == nil && blank.scale(for: .service) == nil,
                        "missing or invalid current replaced by an average")
        }
        print("PASS: Harmony fast-charge units, explicit units, prior µA evidence, unknowns and real current only")
    }

    static func harmonyFrameLookup(_ work: URL) async throws {
        let dir = work.appendingPathComponent("frame-lookup")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let executable = dir.appendingPathComponent("hdc")
        try fm.copyItem(at: work.appendingPathComponent("hdc"), to: executable)
        let device = TestDevice(id: "serial2", state: "device", model: "test", platform: .harmonyOS)
        let sampler = HarmonySampler(hdc: HDC(executable: executable), device: device, package: "com.example.game.hw")
        func flag(_ name: String, _ enabled: Bool) throws {
            let url = dir.appendingPathComponent(name)
            if enabled { try Data().write(to: url) } else { try fm.removeItem(at: url) }
        }
        func calls() throws -> [String] {
            try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
                .split(separator: "\n").map(String.init).filter { !$0.contains("3302") }
        }
        func tick() async -> FrameReadings { await sampler.readings(layer: nil, revision: 0, metrics: []).frames }

        // A single visible layer can still be ambiguous in RenderService.
        try flag("hidden-unity", true)
        let baseline = await tick()
        let live = await tick()
        let log = try calls()
        try require(!log.contains(where: { $0.contains("/proc/stat") }), "default HDC queried CPU")
        let node = (UInt64(337) << 32) + 11
        try require(baseline.fps.value == nil && live.intervals.count == 120 &&
                    abs((live.fps.value ?? 0) - 120) < 0.001 && log.count == 3 &&
                    log[1].contains("fps -id \(node)") && log[2].contains("fps -id \(node)") &&
                    !log.contains(where: { $0.contains("fps UnityPlayerSurface") }),
                    "did not prefer or cache the game's exact RenderService node")
        try flag("transient", true)
        let transientRecovery = await tick()
        try flag("transient", false)
        try require(transientRecovery.intervals.count == 120 && transientRecovery.segment == live.segment,
                    "transient missing layer dropped an overlapping frame batch")
        try flag("other-unity", true)
        let duplicate = await tick()
        try require(duplicate.intervals.count == 120 && duplicate.segment == live.segment,
                    "another app's same-name surface interrupted the game")
        try flag("new-unity", true)
        let switched = await tick()
        let resumed = await tick()
        try require(switched.fps.value == nil && switched.segment != live.segment && switched.intervals.isEmpty &&
                    resumed.segment == switched.segment && resumed.intervals.count == 120 &&
                    (try calls()).last?.contains("fps -id \(node + 1)") == true,
                    "stale same-name game surface hid a newer one or linked their intervals")
        try flag("background", true)
        let background = await tick()
        try require(background.fps.layer == nil && background.intervals.isEmpty && background.fps.value == nil,
                    "accepted stale cached frames after the game lost its surface")

        // Older systems only support lookup by name. Do not use a name shared
        // with any other process, even if the service would return a buffer.
        for name in ["background", "new-unity", "hidden-unity"] { try flag(name, false) }
        try flag("legacy-fps", true)
        let blocked = await tick()
        try require(blocked.fps.detail.contains("同名") && blocked.intervals.isEmpty &&
                    !(try calls()).contains(where: { $0.contains("fps UnityPlayerSurface") }),
                    "unsafe name fallback on a duplicate surface")
        try flag("other-unity", false)
        let legacyStart = await tick()
        let legacy = await tick()
        try require(legacyStart.intervals.isEmpty && legacy.intervals.count == 120 &&
                    (try calls()).last?.contains("fps UnityPlayerSurface") == true,
                    "unique-name fallback did not work on the old service")
        try flag("legacy-fps", false)
        try flag("hidden-unity", true)
        let recovered = await tick()
        try require(recovered.segment == legacy.segment && recovered.intervals.count == 120 &&
                    (try calls()).last?.contains("fps -id \(node)") == true,
                    "cached name conflict did not recover by ID")
        try flag("fail-battery", true)
        let framesOnly = await sampler.readings(layer: nil, revision: 0, metrics: [])
        try require(framesOnly.power.value == nil && framesOnly.frames.intervals.count == 120, "battery failure erased frames")
        try flag("fail-battery", false)
        try flag("fail-frames", true)
        let powerOnly = await sampler.readings(layer: nil, revision: 0, metrics: [])
        try require(powerOnly.power.value == 4.4 && powerOnly.frames.fps.value == nil, "frame failure erased battery")
        try flag("fail-frames", false)
        try flag("slow-frames", true)
        async let slow = sampler.readings(layer: nil, revision: 0, metrics: [])
        for _ in 0..<60 where !fm.fileExists(atPath: dir.appendingPathComponent("frames-busy").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(120))
        let next = await sampler.readings(layer: nil, revision: 0, metrics: [])
        try require(next.power.value == 4.4 && next.frames.intervals.isEmpty && next.frames.fps.detail.contains("未完成"),
                    "slow frame call starved the next counter sample or duplicated a frame batch")
        _ = await slow
        try flag("slow-frames", false)
        print("PASS: Harmony ID lookup, same-name collisions, cached polling, layer replacement and legacy fallback")
    }

    static func bundledHDC(_ work: URL) throws {
        let fm = FileManager.default
        let resources = work.appendingPathComponent("XPinPerfTest Fixture.app/Contents/Resources")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let external = work.appendingPathComponent("hdc")
        let embedded = resources.appendingPathComponent("hdc")
        try fm.copyItem(at: external, to: embedded)
        var env = ["HDC_SDK_PATH": work.path, "PATH": ""]
        try require(HDC.locate(resources: resources, environment: env)?.executable.path == external.path,
                    "incomplete HDC bundle shadowed a usable SDK")
        try Data().write(to: resources.appendingPathComponent("libusb-1.0.0.dylib"))
        try require(HDC.locate(resources: resources, environment: [:])?.executable.path == embedded.path &&
                    HDC.locate(resources: resources, environment: env)?.executable.path == embedded.path,
                    "bundled HDC must work without any SDK and take priority over installed tools")
        env["XPIN_HDC"] = external.path
        try require(HDC.locate(resources: resources, environment: env)?.executable.path == external.path,
                    "explicit HDC override ignored")
        env["XPIN_HDC"] = work.path
        try require(HDC.locate(resources: resources, environment: env)?.executable.path == embedded.path,
                    "directory accepted as HDC executable")
        print("PASS: bundled HDC, explicit override and incomplete bundle fallback")
    }

    static func harmonyConnections(_ adb: ADB, _ ios: IOSBridge, _ work: URL) async throws {
        let fm = FileManager.default
        let key = "192.0.2.4:5555", game = "com.example.game.hw"
        let hdc = HDC(executable: work.appendingPathComponent("hdc"))
        let center = DeviceCenter(adb: ADB(executable: adb.executable), ios: ios, hdc: hdc, catalog: nil)
        defer { center.stopAll() }
        func mark(_ name: String) throws { try Data().write(to: work.appendingPathComponent(name)) }
        func clear(_ name: String) throws { try fm.removeItem(at: work.appendingPathComponent(name)) }
        do {
            let check = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
            defer { check.stopAll() }
            try mark("wifi")
            try mark("unidentified-wifi")
            await check.refreshDevices()
            await check.connectFixtures()
            guard let usb = check.connected.first(where: { !$0.device.isWireless }),
                  let wifi = check.connected.first(where: { $0.device.isWireless }) else { throw Failed("identity fixtures") }
            usb.package = game
            wifi.package = game
            check.select(usb)
            check.start(usb)
            check.select(wifi)
            check.start(wifi)
            try require(check.selected === usb && usb.running && !wifi.canStart && !wifi.running, "unverified transport")
            try clear("unidentified-wifi")
            await check.refreshDevices()
            try require(check.otherRecording(on: wifi) === usb && !wifi.running, "verified transport lock")
            try clear("wifi")
        }
        try mark("unauthorized")
        await center.refreshDevices()
        try require(center.connected.isEmpty && center.deviceMessage.contains("HDC"), "unexpected auto-connect or missing authorization warning")
        await center.connectFixtures()
        try require(center.connected.count == 2, "HDC authorization warning")
        try clear("unauthorized")
        await center.refreshDevices()
        await center.connectFixtures()
        guard let usb = center.connected.first(where: { $0.selectedPlatform == .harmonyOS }),
              let android = center.connected.first(where: { $0.selectedPlatform == .android }),
              let apple = center.connected.first(where: { $0.selectedPlatform == .iPhone }) else {
            throw Failed("three-platform scan")
        }
        try require(usb.device.name == "华为 测试机" && usb.device.systemLabel.hasPrefix("Harmony 7.0.0") &&
                    !usb.device.isWireless && !usb.device.samePhone(as: android.device),
                    "wrong HDC model or identity")
        try mark("legacy")
        await usb.loadPackages(for: usb.selectedDevice)
        try require(usb.packages.first?.name == game, "old bm fallback")
        try clear("legacy")
        await center.connectHarmonyWireless(address: key)
        guard center.wirelessSuccess, let wifi = center.selected, wifi.device.hdcOwned == true,
              wifi.device.samePhone(as: usb.device), wifi.selectedDevice == key else { throw Failed("HDC Wi-Fi") }
        await wifi.loadPackages(for: key)
        let selected = await wifi.refreshForegroundApp(select: true)
        try require(selected && wifi.targetPackage == game && wifi.activeApp?.name == "示例游戏", "HDC foreground page")
        usb.package = game
        apple.package = "com.example.my-game"
        android.package = "org.test.app"
        wifi.optionalMetrics.insert(.cpu)
        center.start(wifi)
        center.select(usb)
        center.start(usb)
        await center.disconnectHarmonyWireless(wifi.device)
        try require(center.notice != nil && center.selected === wifi && center.running && !usb.running &&
                    !center.wirelessSuccess && center.wirelessMessage.contains("停止"), "HDC transport lock")
        await center.enableWireless(from: usb.device)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("停止") && center.selected === wifi,
                    "one-click switch ignored a running Wi-Fi session")
        center.select(apple)
        center.start(apple)
        center.select(android)
        center.start(android)
        try require(center.monitoring.count == 3 && center.selected === android, "mixed platform recording")
        for _ in 0..<130 where wifi.history.count < 3 { try await Task.sleep(for: .milliseconds(50)) }
        try require(wifi.history.count >= 3 && wifi.history.first?.fps.value == nil && wifi.history.first?.cpu.value == nil &&
                    wifi.history.last?.fps.layer == "UnityPlayerSurface" && wifi.history.last?.cpu.value == 40 &&
                    abs((wifi.history.last?.lowFPS.value ?? 0) - 120) < 0.001 && wifi.history.last?.power.value == 4.4,
                    "HDC live samples")
        try require(!apple.history.isEmpty && apple.history.allSatisfy { $0.cpu.value == nil } &&
                    android.optionalMetrics.isEmpty, "per-device optional CPU isolation")
        try mark("failure")
        await center.refreshDevices()
        try require(wifi.connection == .checking && wifi.running && android.connection == .online &&
                    apple.connection == .online, "HDC failure invalidated other platforms")
        try clear("failure")
        await center.refreshDevices()
        try require(wifi.connection == .online && wifi.running, "HDC query recovery")
        try clear("wifi")
        await center.refreshDevices(userInitiated: false)
        try require(wifi.running && wifi.connection == .checking && fm.fileExists(atPath: work.appendingPathComponent("wifi").path),
                    "owned HDC link did not retry during recording")
        await center.refreshDevices(userInitiated: false)
        try require(wifi.running && wifi.connection == .online && wifi.device.hdcOwned == true, "verified HDC recovery")
        wifi.stop()
        await wifi.export(to: work.appendingPathComponent("harmony.xlsx"))
        try require(!wifi.hasUnexportedChanges && wifi.exportRecording.platform == "Harmony" &&
                    SampleExcelExporter.suggestedFilename(for: wifi.exportRecording).contains("-Harmony-"), "HDC Excel metadata")
        wifi.selectedRange = 0...wifi.recordingDuration
        await wifi.deleteSelection()
        try require(wifi.history.isEmpty && wifi.hasUnexportedChanges, "all-deleted record not protected")
        await wifi.undoDeletion()
        try require(!wifi.hasUnexportedChanges && wifi.history.count >= 3, "undo export state")
        wifi.dualCell = true
        func androidScans() throws -> Int {
            try String(contentsOf: work.appendingPathComponent("calls"), encoding: .utf8)
                .split(separator: "\n").filter { $0 == "devices -l" }.count
        }
        let previousScans = try androidScans()
        try mark("hold-remove")
        try mark("refuse-remove")
        let pending = Task { await center.disconnect(wifi.device) }
        for _ in 0..<100 where !fm.fileExists(atPath: work.appendingPathComponent("removing").path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(center.wirelessBusy && center.isDisconnecting(wifi.device) &&
                    !center.isDisconnecting(usb.device) && !center.isDisconnecting(android.device) &&
                    !center.isDisconnecting(apple.device),
                    "disconnect progress must follow just the active Harmony transport")
        await center.disconnect(wifi.device)
        try clear("hold-remove")
        await pending.value
        try require(!center.wirelessSuccess && wifi.device.hdcOwned == true && !center.wirelessBusy &&
                    !center.isDisconnecting(wifi.device) && wifi.connection == .online,
                    "failed disconnect lost HDC ownership or did not clear progress")
        try clear("refuse-remove")
        await center.disconnectHarmonyWireless(wifi.device)
        try require(center.wirelessSuccess && wifi.connection == .offline && wifi.hasUnexportedChanges &&
                    usb.connection == .online && android.running && apple.connection == .online &&
                    !center.isDisconnecting(wifi.device) && center.records.contains(where: { $0 === wifi }),
                    "manual HDC disconnect affected other links or lost data")
        try require(try androidScans() == previousScans, "Harmony disconnect triggered an unrelated ADB scan")
        let removals = try String(contentsOf: work.appendingPathComponent("hdc-calls"), encoding: .utf8)
            .split(separator: "\n").filter { $0.contains("-remove") }
        try require(removals.count == 2, "duplicate disconnect ran more than once")
        await center.connectHarmonyWireless(address: key)
        try require(center.wirelessSuccess && center.selected !== wifi && center.selected?.device.hdcOwned == true,
                    "HDC Offline row prevented reconnect")
        await center.beginShutdown().value
        try require(!fm.fileExists(atPath: work.appendingPathComponent("wifi").path), "new HDC link leaked")
        print("PASS: Android + iPhone + Harmony, HDC auth, apps, simultaneous recording, lock, disconnect and reconnect")
    }

    static func harmonyWireless(_ work: URL) async throws {
        let fm = FileManager.default
        for mode in ["pending-usb", "direct", "existing", "needs-port", "port-denied", "no-ip", "wifi-unauthorized",
                     "auth-failed", "usb-changed", "replacement", "occupied", "unidentified-wifi", "pending"] {
            let dir = work.appendingPathComponent("hdc-usb-" + mode)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let path = dir.appendingPathComponent("hdc")
            try fm.copyItem(at: work.appendingPathComponent("hdc"), to: path)
            let center = DeviceCenter(adb: nil, ios: nil, hdc: HDC(executable: path), catalog: nil)
            func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
            func exists(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
            try mark(mode)
            if ["existing", "occupied"].contains(mode) { try mark("wifi") }
            if mode == "occupied" { try mark("replacement") }
            if mode == "needs-port" { try mark("retry-once") }
            if mode == "port-denied" { try mark("needs-port") }
            if mode == "direct" { try mark("was-connected") }
            if mode == "pending" { try mark("delayed") }
            await center.refreshDevices()
            if mode == "pending-usb" {
                guard let row = center.pendingDevices.first else { throw Failed("missing HDC USB row") }
                try require(row.name == "华为 测试机" && row.modelCode == "DEV-01" &&
                            row.hardwareSerial == String(repeating: "a", count: 64) && center.connected.isEmpty &&
                            center.remembered.isEmpty, "HDC discovery must identify without attaching or saving")
                _ = await center.switchPendingToWireless(row)
                try require(center.devices.map(\.id) == ["192.0.2.4:5555"] && center.pendingDevices.isEmpty,
                            "pending HDC did not switch directly to Wi-Fi")
                await center.beginShutdown().value
                continue
            }
            await center.connectFixtures()
            guard let usb = center.connected.first, !usb.device.isWireless else { throw Failed("USB source missing") }
            center.select(usb)
            let action = Task {
                if await center.enableWireless(from: usb.device) {
                    precondition(!exists("listening"), "HDC restarted before confirmation")
                    await center.enableWireless(from: usb.device, allowPortRestart: true)
                }
            }
            if mode == "pending" {
                for _ in 0..<80 where !exists("opening") { try await Task.sleep(for: .milliseconds(30)) }
                try require(exists("opening"), "USB tconn never started")
            } else {
                await action.value
                let success = ["direct", "existing", "needs-port"].contains(mode)
                try require(center.wirelessSuccess == success && center.selected?.device.isWireless == success,
                            "unsafe or failed Harmony switch for \(mode) \(center.wirelessMessage)")
                if success {
                    guard let selected = center.selected else { throw Failed("no Wi-Fi target") }
                    try require(selected.device.samePhone(as: usb.device) && selected.device.hdcOwned == (mode != "existing"),
                                "Harmony identity/owner mismatch in \(mode)")
                    if mode == "existing" {
                        await center.disconnect(selected.device)
                        await center.refreshDevices(userInitiated: false)
                        try require(exists("wifi") && center.connected.count == 1 && center.connected.first === usb,
                                    "shared HDC was removed or immediately returned")
                        await center.enableWireless(from: usb.device)
                        try require(center.wirelessSuccess && center.selected?.device.hdcOwned == false,
                                    "explicit reconnect failed to recover shared HDC")
                    }
                }
            }
            await center.beginShutdown().value
            await action.value
            let calls = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
            let commands = calls.split(separator: "\n")
            let portCount = commands.filter { $0.contains("tmode") }.count
            try require(portCount == (["needs-port", "port-denied"].contains(mode) ? 1 : 0) && !calls.contains("kill"),
                        "unexpected debug service restart for \(mode)")
            if ["occupied", "existing", "usb-changed", "wifi-unauthorized", "no-ip"].contains(mode) {
                try require(!calls.contains("tconn"), "unexpected connection attempt for \(mode)")
            }
            if mode == "needs-port" {
                try require(exists("retried") && exists("listening") && commands.contains { $0.contains(#""-t", "serial2", "tmode", "port", "5555""#) },
                            "tmode did not target USB or retry")
            }
            try require(exists("wifi") == ["occupied", "existing", "unidentified-wifi"].contains(mode),
                        "lost shared link or leaked a verified link for \(mode)")
        }
        print("PASS: Harmony USB to Wi-Fi, shared/owned sessions, retries, changed addresses, authorization and cancellation")
    }

    static func harmonyMove(_ work: URL) async throws {
        let fm = FileManager.default
        let old = "192.0.2.4:5555", moved = "192.0.2.44:38457"
        for mode in ["repeat", "reported-port", "lost-ack", "late-route", "move", "reuse-and-move", "port-reset"] {
            let dir = work.appendingPathComponent("hdc-recovery-" + mode)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let path = dir.appendingPathComponent("hdc")
            try fm.copyItem(at: work.appendingPathComponent("hdc"), to: path)
            let hdc = HDC(executable: path)
            let center = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
            func mark(_ name: String) throws { try Data().write(to: dir.appendingPathComponent(name)) }
            func exists(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
            try mark(mode)
            if mode == "port-reset" {
                try mark("no-usb")
                try mark("was-connected")
                try mark("delayed-wireless")
                let prior = TestDevice(id: "192.168.2.4:38457", state: "device", model: "test", transport: "Wi-Fi",
                                       platform: .harmonyOS, hardwareSerial: String(repeating: "a", count: 64))
                let key = try await hdc.reconnect(WirelessPeer(prior)!, known: [])
                guard let phone = try await hdc.devices(only: key).first else { throw Failed("missing HDC target") }
                try require(key == "192.168.2.4:5555" && phone.samePhone(as: prior), "known listener reset failed")
                let sampler = HarmonySampler(hdc: hdc, device: phone, package: "com.example.game.hw")
                let sample = await sampler.readings(layer: nil, revision: 0, metrics: [])
                try require(sample.power.value == 4.4, "valid delayed wireless measurement was lost")
            } else if mode.hasSuffix("move") {
                try mark("no-usb")
                try mark("wifi")
                await center.connectHarmonyWireless(address: old)
                guard let monitor = center.selected else { throw Failed("wireless monitor missing") }
                monitor.package = "com.example.game.hw"
                center.start(monitor)
                for _ in 0..<75 where monitor.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                let record = monitor.recordID, count = monitor.history.count
                try require(count > 0 && monitor.running, "recording did not start before route change")
                if mode == "move" {
                    try fm.removeItem(at: dir.appendingPathComponent("wifi"))
                    try mark("was-connected")
                } else { try mark("replacement") }
                try mark("moved")
                try mark("warming")
                await center.refreshDevices(userInitiated: false)
                try require(monitor.running && monitor.connection == .online && center.selected === monitor &&
                            monitor.device.id == moved && monitor.recordID == record &&
                            center.remembered.first?.address == moved, "moved device did not retain its recording: \(mode)")
                for _ in 0..<75 where monitor.history.count <= count { try await Task.sleep(for: .milliseconds(50)) }
                try require(monitor.history.count > count && monitor.running, "sampler did not restart on new address")
                monitor.stop()
                await center.disconnect(monitor.device)
                await center.refreshDevices(userInitiated: false)
                try require(center.connected.isEmpty, "manual disconnect was reversed")
            } else {
                if mode == "lost-ack" { try mark("needs-port") }
                await center.refreshDevices()
                guard let usb = center.pendingDevices.first else { throw Failed("USB row missing") }
                if mode == "late-route" { try mark("moved") }
                try mark("warming")
                let key = try await hdc.enableWireless(from: usb, allowPortRestart: mode == "lost-ack")
                let expected = mode == "reported-port" ? "192.0.2.4:38457" : mode == "late-route" ? moved : old
                let owned = await hdc.owns(key, identity: usb.hardwareSerial ?? "")
                try require(key == expected && owned == ["lost-ack", "reported-port"].contains(mode),
                            "incorrect HDC ownership or selected address for \(mode)")
            }
            await center.beginShutdown().value
            let log = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
            let calls = log.split(separator: "\n")
            try require(calls.filter { $0.contains("tmode") }.count == (mode == "lost-ack" ? 1 : 0),
                        "unexpected HDC restart \(mode)")
            if mode == "late-route" || mode.hasSuffix("move") {
                try require(!log.contains("tconn") && exists("moved"), "shared route was redialled or removed")
            } else if mode == "repeat" {
                try require(exists("wifi") && !log.contains("-remove"), "other client's winning tconn was removed")
            } else if mode == "reported-port" {
                try require(!log.contains("192.0.2.4:5555") && !exists("nonstandard"), "nonstandard listener ignored")
            }
        }
        print("PASS: Harmony live address changes, warmup, concurrent clients, custom ports and missing restart acknowledgement")
    }

    static func harmonyShutdown(_ work: URL) async throws {
        let fm = FileManager.default
        let key = "192.0.2.4:5555"
        for mode in ["existing", "replacement", "pending", "reassigned", "drop-offline", "shared-exit", "shared-detach", "idle-loss"] {
            let dir = work.appendingPathComponent("hdc-" + mode)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let path = dir.appendingPathComponent("hdc")
            try fm.copyItem(at: work.appendingPathComponent("hdc"), to: path)
            let hdc = HDC(executable: path)
            let center = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
            func mark(_ flag: String) throws { try Data().write(to: dir.appendingPathComponent(flag)) }
            try mark("no-usb")
            if mode == "existing" { try mark("wifi") }
            if mode == "pending" { try mark("delayed") }
            var otherClient: DeviceLease?
            defer { withExtendedLifetime(otherClient) {} }
            let connection = Task { await center.connectHarmonyWireless(address: key) }
            if mode == "pending" {
                let marker = dir.appendingPathComponent("opening")
                for _ in 0..<75 where !fm.fileExists(atPath: marker.path) {
                    try await Task.sleep(for: .milliseconds(30))
                }
                try require(fm.fileExists(atPath: marker.path), "delayed tconn not started")
            } else {
                await connection.value
                try require(center.wirelessSuccess && center.selected?.device.hdcOwned == (mode != "existing"),
                            "wrong HDC ownership")
                if mode.hasPrefix("shared-"), let wifi = center.selected {
                    otherClient = try DeviceLease(wifi.device.physicalID)
                    if mode == "shared-detach" {
                        await center.disconnect(wifi.device)
                        await center.refreshDevices(userInitiated: false)
                        try require(center.connected.isEmpty, "manually detached HDC link reattached")
                    }
                }
                if mode == "idle-loss", let wifi = center.selected {
                    try fm.removeItem(at: dir.appendingPathComponent("wifi"))
                    await center.refreshDevices(userInitiated: false)
                    try require(wifi.connection == .checking && !fm.fileExists(atPath: dir.appendingPathComponent("wifi").path),
                                "idle miss discarded the selection or initiated a connection")
                    try mark("wifi")
                    await center.refreshDevices(userInitiated: false)
                    try require(wifi.connection == .online && center.selected === wifi, "transient loss replaced selection")
                }
                if mode == "drop-offline", let wifi = center.selected {
                    try mark(mode)
                    await center.disconnect(wifi.device)
                    try require(center.wirelessSuccess && !center.wirelessBusy && center.connected.isEmpty,
                                "empty HDC list did not confirm last disconnect")
                }
                if mode == "replacement" { try mark("replacement") }
                if mode == "reassigned", let source = center.selected {
                    source.package = "com.example.game.hw"
                    center.start(source)
                    for _ in 0..<75 where source.history.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                    let original = source.device.hardwareSerial
                    try mark("unidentified")
                    await center.refreshDevices()
                    try require(source.connection == .checking && original != nil && source.device.hardwareSerial == original,
                                "temporary HDC identity failure erased prior identity")
                    try mark("replacement")
                    try fm.removeItem(at: dir.appendingPathComponent("unidentified"))
                    await center.refreshDevices()
                    try require(!source.running && center.records.first === source && source.hasUnexportedChanges &&
                                center.connected.isEmpty && center.pendingDevices.count == 1, "another handset took over an HDC recording")
                }
            }
            await center.beginShutdown().value
            await connection.value
            let log = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
            let removed = mode == "pending" || mode == "drop-offline"
            try require(log.contains("-remove") == removed &&
                        fm.fileExists(atPath: dir.appendingPathComponent("wifi").path) != removed &&
                        !log.contains("kill") && !log.contains("tmode"), "unsafe HDC cleanup in \(mode)")
        }
        print("PASS: existing HDC session, reassigned IP, shutdown while connecting")
    }
}
