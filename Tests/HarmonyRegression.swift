import Foundation
import XPinCore

extension Regression {
    static func harmonyReadings() throws {
        try harmonyArtwork()
        try harmonyGeometry()
        try harmonyStreamChecks()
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

    static func harmonyArtwork() throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let game = "com.miHoYo.Yuanshen"
        let rows = HDC.apps(from: """
            [{"bundleName":"\(game)","label":"原神","icon":"$media:app_icon"},
             {"bundleName":"com.tencent.tmgp.sgame.hw","label":"王者荣耀"},
             {"bundleName":"com.other.game","label":"原神","icon":"not an icon"},
             {"bundleName":"com.native.game","label":"原神","iconBase64":"data:image/png;base64,\(png)"}]
            """)
        var icons = HarmonyAppIcons()
        let ios = [InstalledApp(id: game, name: "原神", icon: Data([4])),
                   InstalledApp(id: "com.tencent.smoba", name: "王者荣耀", icon: Data([5]))]
        try require(icons.remember(ios, from: .iPhone) &&
                    icons.decorate(InstalledApp(id: game, name: "原神")).icon == Data([4]) &&
                    icons.decorate(InstalledApp(id: "com.tencent.tmgp.sgame.hw", name: "王者荣耀")).icon == Data([5]) &&
                    icons.decorate(InstalledApp(id: "com.tencent.tmgp.sgame.hw", name: "其他")).icon == nil,
                    "known iPhone artwork was missing or confused with a different game")
        let matches = [InstalledApp(id: game, name: "原神", version: "Android", icon: Data([1])),
                       InstalledApp(id: "com.tencent.tmgp.sgame", name: "王者荣耀", icon: Data([2])),
                       InstalledApp(id: "com.native.game", name: "原神", icon: Data([3]))]
        try require(icons.remember(matches) && !icons.remember(matches), "duplicate artwork refresh")
        let rendered = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, icons.decorate($0)) })
        try require(rows.count == 4 && rendered[game]?.icon == Data([1]) && rendered[game]?.version == nil &&
                    rendered["com.tencent.tmgp.sgame.hw"]?.icon == Data([2]) &&
                    rendered["com.native.game"]?.icon == Data(base64Encoded: png) &&
                    rendered["com.other.game"]?.icon == nil &&
                    icons.decorate(InstalledApp(id: game, name: "其他")).icon == nil &&
                    icons.decorate(InstalledApp(id: game + ".hw", name: "原神")).icon == nil,
                    "Harmony icon did not respect bundle, label, native artwork or platform metadata")
        print("PASS Harmony native icons and local Android/iPhone artwork, bundle and label guards")
    }

    static func harmonyGeometry() throws {
        let node: UInt64 = 42 << 32 | 7
        let header = " surface [UnityPlayerSurface] NodeId[\(node)] LayerId[123]:"
        let foreign = " surface [UnityPlayerSurface] NodeId[8589934593] LayerId[124]:"
        let details = """
             layerRect = [0, 0, 1320, 2848], cropRect = [0, 0, 786, 1692],visibleRegions[0] = [0, 0, 1320, 2848], dirtyRegions[0] = [0, 0, 98, 21],
              BufferQueue:
               default-size = [2848x1320], FIFO = 5, name = UnityPlayerSurface
               bufferQueueCache:
                 sequence = 6, bufferId = 40, state = 0, config = [1320x2848, 8, 12, 0]
                 sequence = 7, bufferId = 41, state = 3, timestamp = 0, config = [786x1692, 8, 12, 0]
                 sequence = 9, bufferId = 43, state = 2, config = [1120x2416, 8, 12, 0]
            """
        func surface(_ body: String) -> HarmonySampler.Surface? {
            HarmonySampler.surfaces("\nXPIN_PID\n42\n" + header + "\n" + body).first
        }
        let other = details.replacingOccurrences(of: "786, 1692", with: "1320, 2848")
            .replacingOccurrences(of: "786x1692", with: "1320x2848")
        let same = surface(details + "\n" + foreign + "\n" + other)
        for pid in ["", "error 42", "0", "4294967296"] {
            let incomplete = "\nXPIN_PID\n" + pid + "\n42\n" + header + "\n" + details
            try require(HarmonySampler.surfaces(incomplete).isEmpty, "HDC used unrelated numbers as a process id")
        }
        try require(same?.geometry?.output?.label == "1692 × 786" && same?.geometry?.display.label == "2848 × 1320" &&
                    same?.nameIsUnique == false, "HDC used a queue default, dirty region or another game's buffer")
        let noDefault = details.replacingOccurrences(of: "2848x1320", with: "0x0")
        try require(surface(noDefault)?.geometry?.output?.label == "786 × 1692" &&
                    surface(noDefault)?.geometry?.display.label == "1320 × 2848", "assumed all surfaces are landscape")
        let acquired = "\n sequence = 11, bufferId = 44, state = 3, config = [786x1692, 8, 12, 0]"
        try require(surface(details + acquired)?.geometry?.output == same?.geometry?.output,
                    "two same-size acquired buffers hid a valid output")
        for body in [details + acquired.replacingOccurrences(of: "786x1692", with: "1320x2848"),
                     details.replacingOccurrences(of: "state = 3,", with: "state = 1,"),
                     details.replacingOccurrences(of: "state = 3,", with: "state = 30,"),
                     details.replacingOccurrences(of: "786x1692", with: "0x0"),
                     details.replacingOccurrences(of: "cropRect = [0, 0", with: "cropRect = [5, 0"),
                     details.replacingOccurrences(of: "786x1692", with: "786x1693"),
                     details + "\n" + header + "\n" + other,
                     "surface [invalid]\n" + details, foreign + "\n" + details] {
            try require(surface(body)?.geometry?.output == nil, "HDC used an inactive or conflicting allocation")
        }
        try require(surface("")?.geometry == nil &&
                    surface(details.replacingOccurrences(of: "visibleRegions[0]", with: "dirtyRegions[1]"))?.geometry == nil,
                    "HDC reported an invisible surface or fabricated missing dimensions")
        var window = FrameWindow()
        guard let stable = surface(details), let resized = surface(other) else { throw Failed("HDC geometry fixture") }
        func frame(_ item: HarmonySampler.Surface, _ end: Int64) -> FrameReadings {
            HarmonySampler.frameReading(item, times: Array(1...end), frameWindow: &window)
        }
        let first = frame(stable, 3), live = frame(stable, 4), next = frame(resized, 6), stale = frame(resized, 6)
        try require(first.geometry == nil && live.geometry?.output?.label == "1692 × 786" &&
                    next.geometry?.output?.label == "2848 × 1320" && next.segment == live.segment &&
                    next.intervals.count == 2 && stale.geometry == nil, "HDC geometry was cached or changed FPS history")
        print("PASS: Harmony visible game output, rotation, resize, stale buffers and foreign same-name nodes")
    }

    static func harmonyStreamChecks() throws {
        let token = UUID().uuidString, serial = String(repeating: "a", count: 64)
        let node: UInt64 = 42 << 32 | 7
        let target = HarmonySampler.StreamTarget(surface: .init(name: "游戏", node: node),
                                                  lookup: .node, nodes: [node])
        for cpu in [true, false] {
            let command = try HarmonyStream.command(package: "com.example.game.hw", target: target, cpu: cpu, token: token)
            try require(command.components(separatedBy: "hidumper -s 3302").count == 2 &&
                        !command.contains("XPIN_BATTERY_NEXT") && command.contains("next=$((next+1000))"),
                        "Harmony stream must issue exactly one battery request per second")
        }
        func decoder(_ previous: HarmonyStream.Checkpoint? = nil) -> HarmonyStream.Decoder {
            .init(token: token, identity: serial, target: target, cpu: true, revision: 3, start: 0,
                  opened: 0, wall: Date(timeIntervalSince1970: 1000), previous: previous)
        }
        func packet(_ seq: Int, _ first: Int, _ end: Int, pid: Int = 42) -> Data {
            let ms = 1_700_000_000_000 + seq * 1000
            let frames = (first...end).map { String($0 * 20_000_000) }.joined(separator: "\n")
            return Data("""
            XPIN_BEGIN_\(token) \(seq) \(ms)
            udid of current device is :
            \(serial)
            XPIN_ZONE=+0800
            cpu  \(40*seq) 0 0 \(60*seq) 0 0 0 0 0 0
            chargingStatus: 0
            pluggedType: 0
            voltage: 4000000
            nowCurrent: -1000mA
            XPIN_PID
            \(pid)
            surface [游戏] NodeId[\(node)]
            layerRect = [0, 0, 2848, 1320], cropRect = [0, 0, 1692, 786],visibleRegions[0] = [0, 0, 2848, 1320],
            sequence = 12, state = 3, config = [1692x786, 8, 12, 0]
            XPIN_FRAMES
            surface [游戏]:
            \(frames)
            XPIN_END_\(token) \(seq) \(ms + 500)

            """.utf8)
        }
        var d = decoder(), rows: [HarmonyStream.Row] = []
        let bytes = packet(0, 1, 50) + packet(1, 1, 100) + packet(2, 51, 150)
        // Fragment the first multibyte layer name. The next two complete
        // records arrive together ten seconds after the first.
        let cut = bytes.range(of: Data("游戏".utf8))!.lowerBound + 1
        try d.receive(bytes[..<cut], at: 1) { _,_ in throw Failed("partial HDC read") }
        let boundary = packet(0,1,50).count
        try d.receive(bytes[cut..<boundary], at: 1) { row,_ in rows.append(row) }
        try d.receive(bytes[boundary...], at: 11) { row,_ in rows.append(row) }
        try require(rows.map { $0.sample.seconds } == [1,2,3] && rows.last?.sample.fps.value == 50 &&
                    rows.last?.sample.cpu.value == 40 && rows.last?.sample.power.value == 4 &&
                    rows[2].sampledAt.timeIntervalSince1970 == 1003, "HDC clock, frame, CPU or power")
        try require(rows[0].sample.gameOutput == nil && rows[1].sample.gameOutput?.label == "1692 × 786" &&
                    rows[2].sample.gameDisplay?.label == "2848 × 1320", "HDC stream used the initial target geometry")
        func resume(_ start: Int, _ end: Int, time: Double, pid: Int = 42) throws -> [Sample] {
            var next = decoder(rows.last?.checkpoint)
            var split: [Sample] = []
            try next.receive(packet(0,start,end,pid:pid), at: time) { row,_ in
                var sample = row.sample
                sample.delivery = DeliveryInfo(source:"HDC", sequence:3, disconnected: !row.joined)
                split = sample.splitFrames(after: rows.last?.sample)
            }
            return split
        }
        let joined = try resume(120, 300, time: 6)
        try require(joined.dropLast().allSatisfy { $0.gameOutput == nil && $0.gameDisplay == nil } &&
                    joined.last?.gameOutput?.label == "1692 × 786", "backfilled a current size into historical frames")
        try require(joined.map(\.seconds) == [4,5,6] && joined.first?.delivery?.frameOnly == true &&
                    joined.first?.cpu.value == nil && joined.first?.power.value == nil && joined.last?.power.value == 4 &&
                    joined.allSatisfy { $0.batchInfo?.surfaceNode == node }, "resumed HDC window metadata")
        let tail = try resume(450, 650, time: 13)
        try require(tail.map(\.seconds) == [10,11,12,13] && tail.first?.delivery?.disconnected == true &&
                    tail.first?.batchInfo?.lost == 1 && tail.last?.delivery?.disconnected == false &&
                    tail.flatMap { $0.frameIntervalsNS ?? [] }.count == 200 &&
                    tail.dropLast().allSatisfy { $0.power.value == nil && $0.cpu.value == nil },
                    "unverified prefix or lost retained frames after reconnect")
        try require(try resume(450,650,time:24).first?.fps.value == nil &&
                    resume(120,300,time:6,pid:43).first?.fps.value == nil, "HDC reused stale or foreign frames")
        var replaced = decoder()
        let wrong = Data(String(decoding: packet(0,1,50), as: UTF8.self)
            .replacingOccurrences(of: serial, with: String(repeating:"b",count:64)).utf8)
        do {
            try replaced.receive(wrong, at: 1) { _,_ in throw Failed("wrong HDC phone") }
            throw Failed("identity mismatch ignored")
        } catch HarmonyStream.Failure.identity {}
        do {
            try d.receive(packet(2,51,150), at: 12) { _,_ in throw Failed("duplicate HDC cursor") }
            throw Failed("repeated HDC reply accepted")
        } catch HarmonyStream.Failure.incomplete {}
        print("PASS: HDC stream identity, partial UTF-8, burst clock, exact overlap, retained suffix and gaps")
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
        let counters = try String(contentsOf: dir.appendingPathComponent("hdc-calls"), encoding: .utf8)
            .split(separator: "\n").filter { $0.contains("3302") }
        try require(counters.count == 2 && counters.allSatisfy {
            $0.components(separatedBy: "hidumper -s 3302").count == 2 && !$0.contains("XPIN_BATTERY_NEXT")
        }, "Harmony fallback must issue just one battery request on both initial and steady ticks")
        let log = try calls()
        try require(!log.contains(where: { $0.contains("/proc/stat") }), "default HDC queried CPU")
        let node = (UInt64(337) << 32) + 11
        try require(baseline.fps.value == nil && live.intervals.count == 120 &&
                    baseline.geometry == nil && live.geometry?.output?.label == "1692 × 786" &&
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
        try require(duplicate.intervals.count == 120 && duplicate.segment == live.segment && duplicate.geometry == live.geometry,
                    "another app's same-name surface interrupted the game")
        try flag("new-unity", true)
        let switched = await tick()
        let resumed = await tick()
        try require(switched.fps.value == nil && switched.segment != live.segment && switched.intervals.isEmpty &&
                    switched.geometry == nil && resumed.geometry == nil &&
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

    static func harmonyAutomaticForeground(_ work: URL) async throws {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("harmony-focus")
        func file(_ key: String) -> URL { dir.appendingPathComponent(key) }
        func mark(_ key: String) throws { try Data().write(to: file(key)) }
        func clear(_ key: String) throws { try fm.removeItem(at: file(key)) }
        func calls() throws -> [Substring] {
            try String(contentsOf: file("hdc-calls"), encoding: .utf8).split(separator: "\n")
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.copyItem(at: work.appendingPathComponent("hdc"), to: file("hdc"))
        let game = "com.example.game.hw", other = "com.example.empty"
        let hdc = HDC(executable: file("hdc"))
        let phone = TestDevice(id: "serial2", state: "device", model: "test", transport: "USB",
                               platform: .harmonyOS, hardwareSerial: String(repeating: "a", count: 64))
        let monitor = Monitor(device: phone, adb: nil, ios: nil, hdc: hdc, catalog: nil)
        func poll() async throws {
            guard let target = monitor.harmonyForegroundTarget else { throw Failed("missing idle HDC focus target") }
            await monitor.pollHarmonyForeground(for: target)
        }

        try require(monitor.followsForeground && monitor.package.isEmpty && !monitor.canStart, "HDC cold start")
        try await poll()
        for _ in 0..<80 where monitor.activeApp == nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(monitor.package == game && monitor.canStart && monitor.activeApp?.name == "示例游戏",
                    "HDC did not automatically select and resolve the foreground page")
        try await poll()
        let log = try calls()
        try require(monitor.history.isEmpty && log.filter { $0.contains("aa dump -a") }.count >= 2 &&
                    !log.contains { line in
                        ["pidof", "XPIN_PID", "fps -id", "3302", "snapshot_display", "hidumper -s 10 -a surface"]
                            .contains { line.contains($0) }
                    }, "HDC idle selection polled surfaces, images or power")

        try mark("focus-other")
        for flag in ["focus-none", "focus-multiple"] {
            try mark(flag)
            try await poll()
            try require(monitor.package == game && monitor.followsForeground, "ambiguous HDC focus changed the target")
            try clear(flag)
        }
        try mark("focus-legacy")
        try await poll()
        try require(monitor.package == other && monitor.followsForeground,
                    "legacy HDC focus missed a switch")
        try clear("focus-legacy")
        try clear("focus-other")
        guard let target = monitor.harmonyForegroundTarget else { throw Failed("missing changed HDC target") }
        try mark("focus-slow")
        let delayed = Task { await monitor.pollHarmonyForeground(for: target) }
        for _ in 0..<80 where !fm.fileExists(atPath: file("focus-started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(fm.fileExists(atPath: file("focus-started").path), "HDC focus request never started")
        monitor.package = other
        await delayed.value
        try clear("focus-slow")
        try require(!monitor.followsForeground && monitor.package == other, "late HDC focus replaced a manual pin")
        let count = try calls().count
        try require(monitor.harmonyForegroundTarget == nil, "pinned HDC target still follows")
        await monitor.pollHarmonyForeground(for: target)
        try require(try !calls().dropFirst(count).contains { $0.contains("aa dump -a") },
                    "pinned HDC preview kept polling focus")
        _ = await monitor.refreshForegroundApp()
        try require(monitor.package == other && !monitor.followsForeground, "opening the HDC picker unpinned the target")
        _ = await monitor.refreshForegroundApp(select: true)
        try require(monitor.package == game && monitor.followsForeground, "HDC foreground button did not resume following")
        monitor.disconnect()
        try require(monitor.harmonyForegroundTarget == nil && !monitor.followsForeground, "offline HDC poll")

        try mark("wifi")
        try mark("replacement")
        var wireless = TestDevice(id: "192.0.2.4:5555", state: "device", model: "test", transport: "Wi-Fi",
                                  platform: .harmonyOS)
        let unknown = Monitor(device: wireless, adb: nil, ios: nil, hdc: hdc, catalog: nil)
        try require(unknown.harmonyForegroundTarget == nil, "unverified HDC link polled focus")
        wireless.hardwareSerial = phone.hardwareSerial
        let wifi = Monitor(device: wireless, adb: nil, ios: nil, hdc: hdc, catalog: nil)
        guard let first = wifi.harmonyForegroundTarget else { throw Failed("missing wireless HDC preview") }
        await wifi.pollHarmonyForeground(for: first)
        try require(wifi.package.isEmpty, "HDC focus accepted a different wireless device")
        await wifi.loadPackages(for: wireless.id)
        try require(wifi.packages.isEmpty && wifi.packageMessage.contains("身份"),
                    "HDC picker accepted another phone at the same address")
        try clear("replacement")
        await wifi.pollHarmonyForeground(for: first)
        try require(wifi.package == game && wifi.followsForeground, "HDC Wi-Fi automatic recovery")
        for _ in 0..<80 where wifi.packages.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try require(wifi.packages.count == 2, "HDC focus did not load a verified catalog")

        try mark("focus-home")
        try mark("focus-slow")
        try clear("focus-started")
        let homeStart = try calls().count
        let auto = Task { await wifi.pollHarmonyForeground(for: first) }
        for _ in 0..<80 where !fm.fileExists(atPath: file("focus-started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let home = await wifi.refreshForegroundApp(select: true)
        await wifi.prepareApplicationPicker(afterForegroundAttempt: true)
        await auto.value
        let homeLog = try calls().dropFirst(homeStart)
        try require(!home && wifi.foregroundApp == nil && wifi.foregroundMessage.contains("未识别") &&
                    wifi.targetPackage == game && wifi.pickerConnectionMessage == nil &&
                    homeLog.filter { $0.contains("aa dump -a") }.count == 1 &&
                    !homeLog.contains { $0.contains("AbilityManagerService") || $0.contains("bm dump -a") },
                    "Home polled twice, refreshed a fresh cache or erased the current target")
        try clear("focus-home")
        try clear("focus-started")
        try mark("focus-other")
        let reopenStart = try calls().count
        let dismissed = Task { await wifi.prepareApplicationPicker(afterForegroundAttempt: false) }
        for _ in 0..<80 where !fm.fileExists(atPath: file("focus-started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        dismissed.cancel()
        await wifi.prepareApplicationPicker(afterForegroundAttempt: false)
        await dismissed.value
        try require(try calls().dropFirst(reopenStart).filter { $0.contains("aa dump -a") }.count == 1 &&
                    wifi.foregroundApp?.id == other && !wifi.foregroundLoading, "reopened HDC picker lost the shared read")
        try clear("focus-other")
        try clear("focus-slow")
        try mark("focus-multiple")
        await wifi.refreshForegroundApp(select: true)
        try require(wifi.foregroundMessage.contains("多个") && wifi.targetPackage == other, "HDC split screen message")
        try clear("focus-multiple")

        let center = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
        center.reconcile(.init(devices: [wireless]))
        guard let cold = center.selected else { throw Failed("missing HDC picker target") }
        try mark("query-timeout")
        let firstCommand = try calls().count
        let start = ContinuousClock.now
        let warm = Task { await wifi.loadPackages(for: wireless.id) }
        let button = Task { await cold.refreshForegroundApp(select: true) }
        for _ in 0..<80 where !wifi.loadingPackages || !cold.loadingPackages {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(wifi.loadingPackages && wifi.packages.count == 2 && wifi.applicationProgress == nil &&
                    cold.loadingPackages && cold.foregroundLoading, "HDC picker blocked the cache or serialized reads")
        wifi.package = game
        let found = await button.value
        await cold.prepareApplicationPicker(afterForegroundAttempt: true)
        await warm.value
        for _ in 0..<80 where cold.loadingPackages { try await Task.sleep(for: .milliseconds(10)) }
        let elapsed = start.duration(to: .now)
        try clear("query-timeout")
        let delayedCalls = try calls().dropFirst(firstCommand)
        try require(!found && elapsed < .seconds(HDC.wirelessReadTimeout + 2) &&
                    delayedCalls.filter { $0.contains("aa dump -a") }.count == 1 &&
                    delayedCalls.filter { $0.contains("bm dump -a") }.count == 2 &&
                    !delayedCalls.contains { $0.contains("AbilityManagerService") || $0.contains("-remove") },
                    "HDC picker multiplied the timeout or removed Wi-Fi")
        try require(!cold.loadingPackages && !cold.foregroundLoading && !cold.choosingForeground &&
                    cold.foregroundMessage.contains("超时") && cold.packageMessage.contains("超时") &&
                    cold.pickerConnectionMessage == nil && cold.connection == .online &&
                    wifi.packages.count == 2 && wifi.packageMessage.contains("保留") && wifi.targetPackage == game &&
                    !wifi.followsForeground && center.deviceMessage.isEmpty,
                    "HDC timeout lost the selected row, cache or connection")
        await cold.prepareApplicationPicker(afterForegroundAttempt: false)
        for _ in 0..<80 where cold.loadingPackages { try await Task.sleep(for: .milliseconds(10)) }
        try require(cold.foregroundMessage.isEmpty && cold.packageMessage.isEmpty &&
                    cold.packages.count == 2 && cold.foregroundApp?.id == game, "HDC picker retry failed")
        try mark("slow-catalog")
        try mark("focus-slow")
        let listing = Task { await cold.loadPackages(for: wireless.id) }
        let focus = Task { await cold.refreshForegroundApp(select: true) }
        for _ in 0..<80 where !fm.fileExists(atPath: file("catalog-started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(cold.loadingPackages && cold.foregroundLoading, "missing in-flight HDC read")
        center.reconcile(.init(), background: true)
        try require(cold.pickerConnectionMessage?.contains("核对") == true && center.deviceMessage.isEmpty,
                    "HDC transient scan reported a disconnect")
        center.reconcile(.init(), background: true)
        await listing.value
        _ = await focus.value
        try require(cold.pickerConnectionMessage?.contains("断开") == true && !cold.loadingPackages &&
                    !cold.foregroundLoading && cold.foregroundMessage.isEmpty && cold.packages.isEmpty &&
                    center.selected == nil && center.deviceMessage.contains("Wi-Fi 连接已断开"),
                    "HDC disconnect was hidden or a late read repopulated the picker")
        print("PASS: HDC picker reuses foreground reads, keeps cached rows and bounds timeout to \(elapsed)")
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
        try require(wifi.packages.first?.name == game && wifi.package.isEmpty, "HDC USB catalog did not follow Wi-Fi")
        try mark("slow-catalog")
        await wifi.prepareApplicationPicker(afterForegroundAttempt: false)
        try require(wifi.loadingPackages && wifi.packages.first?.name == game &&
                    wifi.applicationProgress == nil, "HDC background refresh hid USB catalog")
        for _ in 0..<80 where wifi.loadingPackages { try await Task.sleep(for: .milliseconds(20)) }
        try clear("slow-catalog")
        try require(wifi.packages.count == 2 && usb.packages.count == 1, "HDC refreshed an unrelated transport")
        let selected = await wifi.refreshForegroundApp(select: true)
        try require(selected && wifi.targetPackage == game && wifi.activeApp?.name == "示例游戏", "HDC foreground page")
        apple.onAppArtwork?([InstalledApp(id: game, name: "示例游戏", version: "iOS", icon: Data([3]))])
        try require(wifi.activeApp?.icon == Data([3]) && wifi.activeApp?.version != "iOS",
                    "late iPhone artwork did not update the Harmony card")
        android.onAppArtwork?([InstalledApp(id: game, name: "示例游戏", version: "other", icon: Data([1, 2]))])
        try require(wifi.activeApp?.icon == Data([1, 2]) && wifi.activeApp?.version != "other" &&
                    wifi.packages.first(where: { $0.id == game })?.icon == nil,
                    "late Android icon missed the active Harmony app or mutated the HDC catalog")
        guard let target = wifi.harmonyForegroundTarget else { throw Failed("missing HDC focus target") }
        await wifi.pollHarmonyForeground(for: target)
        try require(wifi.package == game && wifi.history.isEmpty, "HDC focus selection started a recording")
        usb.package = game
        apple.package = "com.example.my-game"
        android.package = "org.test.app"
        wifi.optionalMetrics.insert(.cpu)
        center.start(wifi)
        try require(!wifi.followsForeground && wifi.harmonyForegroundTarget == nil, "HDC focus continued during recording")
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
        try require(wifi.harmonyForegroundTarget == nil && wifi.history.last?.gameOutput?.label == "1692 × 786" &&
                    wifi.history.last?.gameDisplay?.label == "2848 × 1320",
                    "HDC lost recorded metadata from the existing FPS query")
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
        try require(!wifi.followsForeground && wifi.harmonyForegroundTarget == nil && wifi.package == game,
                    "HDC focus changed a stopped recording")
        await wifi.export(format: .report) { _ in work.appendingPathComponent("harmony.xlsx") }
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

    static func harmonyIdleHealth(_ work: URL) async throws {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("hdc-idle-health")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func mark(_ name: String) throws { try Data().write(to: file(name)) }
        func calls() throws -> [String] {
            try String(contentsOf: file("hdc-calls"), encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }
        }
        try fm.copyItem(at: work.appendingPathComponent("hdc"), to: file("hdc"))
        try mark("no-usb")
        try mark("wifi")
        let hdc = HDC(executable: file("hdc"))
        let center = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
        let address = "192.0.2.4:5555"
        await center.connectHarmonyWireless(address: address)
        guard let handset = center.selected, let peer = WirelessPeer(handset.device) else {
            throw Failed("missing idle Harmony phone")
        }
        handset.package = "com.example.game.hw"
        let verified = handset.device
        try mark("warming")
        let before = try calls().count
        await center.refreshDevices(userInitiated: false)
        let probes = try calls().dropFirst(before)
        try require(handset.connection == .online && handset.device == verified && handset.canStart &&
                    center.harmonyLinkIssue(for: handset) == nil &&
                    probes.filter { $0.contains("\"bm get -u\"") }.count == 2 &&
                    !probes.contains { $0.contains("param get") || $0.contains("tconn") },
                    "temporary empty shell result invalidated a verified idle HDC link")
        try mark("unidentified-wifi")
        await center.refreshDevices(userInitiated: false)
        try require(handset.connection == .checking && handset.misses == 1 && !handset.canStart &&
                    center.harmonyLinkIssue(for: handset)?.label == "未响应" &&
                    handset.device == verified && center.startBlocker(for: handset) != nil,
                    "silent HDC listing was usable or lost its verified identity")
        try fm.removeItem(at: file("unidentified-wifi"))
        await center.refreshDevices(userInitiated: false)
        try require(handset.connection == .online && center.selected === handset && handset.canStart &&
                    handset.misses == 0 && center.harmonyLinkIssue(for: handset) == nil, "idle recovery lost selection")
        try mark("failure")
        for _ in 0..<2 { await center.refreshDevices(userInitiated: false) }
        try require(handset.connection == .checking && handset.misses == 0 &&
                    center.harmonyLinkIssue(for: handset)?.label == "检查失败", "host errors counted as device loss")
        try fm.removeItem(at: file("failure"))
        try mark("unidentified-wifi")
        for _ in 0..<2 { await center.refreshDevices(userInitiated: false) }
        try require(handset.connection == .offline && center.sidebarMonitors.isEmpty &&
                    center.deviceMessage.contains("未响应") && center.shortcut(for: peer) == .retry &&
                    center.reconnectHint(for: peer)?.contains("未响应") == true &&
                    !(try calls().contains { $0.contains("tconn") }), "stale Connected entry stuck checking or redialed")
        try fm.removeItem(at: file("unidentified-wifi"))
        try mark("silent-after-handshake")
        await center.reconnect(peer)
        try require(center.connected.isEmpty && center.reconnectHint(for: peer)?.contains("未响应") == true &&
                    !center.wirelessMessage.contains("解锁"), "silent wireless handshake reported as authorization failure")
        try fm.removeItem(at: file("silent-after-handshake"))
        try fm.removeItem(at: file("unidentified-wifi"))
        await center.connectHarmonyWireless(address: address)
        guard let restored = center.selected else { throw Failed("failed to reopen verified HDC link") }
        try mark("replacement")
        let start = try calls().count
        await center.refreshDevices(userInitiated: false)
        try require(restored.connection == .offline && center.connected.isEmpty &&
                    (try calls().dropFirst(start).filter { $0.contains("\"bm get -u\"") }.count) == 1,
                    "positive HDC identity change retried or retained old phone")
        try fm.removeItem(at: file("no-usb"))
        await center.refreshDevices()
        guard let wired = center.harmonyUSB(for: peer) else { throw Failed("missing verified USB alternative") }
        try require(wired.hardwareSerial == peer.serial && wired.transport == "USB" && center.connected.isEmpty,
                    "automatic USB switch or matched replacement phone")
        await center.connectPending(wired)
        try require(center.selected?.device == wired && center.connected.count == 1 &&
                    center.harmonyUSB(for: peer) == nil, "explicit USB selection failed")
        await center.beginShutdown().value
        print("PASS: HDC idle identity retry, stale Connected timeout, mismatch, verified USB alternative")
    }

    static func harmonyStalledWireless(_ work: URL) async throws {
        let dir = work.appendingPathComponent("hdc-stalled-wireless")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func mark(_ name: String) throws { try Data().write(to: file(name)) }
        func clear(_ name: String) throws { try fm.removeItem(at: file(name)) }
        func calls() throws -> [String] {
            try String(contentsOf: file("hdc-calls"), encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }
        }
        try fm.copyItem(at: work.appendingPathComponent("hdc"), to: file("hdc"))
        let hdc = HDC(executable: file("hdc"))
        let center = DeviceCenter(adb: nil, ios: nil, hdc: hdc, catalog: nil)
        let address = "192.0.2.4:5555"
        try mark("hidden-listener")
        try mark("needs-port")
        await center.refreshDevices()
        guard let source = center.pendingDevices.first else { throw Failed("missing HDC cable") }
        let prompt = await center.switchPendingToWireless(source)
        try require(prompt == nil && !center.wirelessSuccess && center.wirelessMessage.contains("监听") &&
                    center.pendingDevices == [source], "open phone listener prompted a restart or lost USB")
        _ = await center.switchPendingToWireless(source, confirmed: source)
        try require(!center.wirelessSuccess && !(try calls()).contains(where: { $0.contains("tmode") || $0.contains("12345") }),
                    "restarted a listening port or tried an unrelated socket")
        try clear("hidden-listener")
        try mark("late-listener")
        _ = await center.switchPendingToWireless(source, confirmed: source)
        try require(!center.wirelessSuccess && !(try calls()).contains(where: { $0.contains("tmode") }),
                    "restarted a port that began listening while connecting")
        try clear("late-listener")
        try clear("needs-port")
        _ = await center.switchPendingToWireless(source)
        guard center.wirelessSuccess, let wifi = center.selected, let peer = WirelessPeer(wifi.device) else {
            throw Failed("wireless handoff failed")
        }
        try mark("unidentified-wifi")
        for _ in 0..<2 { await center.refreshDevices(userInitiated: false) }
        try require(wifi.connection == .offline && center.connected.isEmpty && center.harmonyUSB(for: peer) == source &&
                    center.shortcut(for: peer) == .retry && center.sidebarPending.isEmpty,
                    "idle Wi-Fi loss did not restore the verified cable choice")
        try clear("unidentified-wifi")
        await center.reconnect(peer)
        guard let second = center.selected, center.wirelessSuccess else { throw Failed("HDC reconnect failed") }
        try mark("different-usb")
        try mark("unidentified-wifi")
        for _ in 0..<2 { await center.refreshDevices(userInitiated: false) }
        try require(second.connection == .offline && center.harmonyUSB(for: peer) == nil &&
                    center.connected.isEmpty, "offered the wrong USB handset")
        try clear("different-usb")
        try clear("unidentified-wifi")
        try mark("stalled-wifi")
        let before = try calls().count
        let start = ContinuousClock.now
        await center.reconnect(peer)
        let elapsed = start.duration(to: .now)
        let requests = try calls().dropFirst(before)
        try require(!center.wirelessSuccess && center.wirelessMessage.contains("未响应") &&
                    center.harmonyUSB(for: peer) == source && center.connected.isEmpty &&
                    requests.filter { $0.contains(address) && $0.contains("bm get -u") }.count == 2 &&
                    !requests.contains { $0.contains("tconn") || $0.contains("tmode") } && elapsed < .seconds(9),
                    "silent Connected endpoint was retried twice or restarted: \(elapsed)")
        try clear("stalled-wifi")
        try mark("replacement")
        await center.connectHarmonyWireless(address: "192.0.2.4", for: peer)
        try require(!center.wirelessSuccess && center.connected.isEmpty && center.harmonyUSB(for: peer) == source,
                    "an IP-only retry accepted the wrong phone or discarded USB")
        try clear("replacement")
        await center.connectHarmonyWireless(address: " 192.0.2.4 ", for: peer)
        try require(center.wirelessSuccess && center.selected?.selectedDevice == address,
                    "bare IP did not resolve to the verified HDC address")
        await center.beginShutdown().value
        print("PASS: HDC hidden listener, IP-only input, silent route bounded to \(elapsed), exact USB fallback")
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
