import Foundation

extension Regression {
    static func verificationChecks() async throws {
        try graphicsEnhancementChecks()
        try dynamicEnhancementChecks()
        try gameResolutionChecks()
        try await honorResolutionChecks()
        try await vendorEnhancementChecks()
        try q4OutputChecks()
        try await q2GraphicsChecks()
        func rejected<T>(_ body: () throws -> T) -> Bool {
            do { _ = try body(); return false } catch { return true }
        }
        func vint(_ n: UInt64) -> [UInt8] {
            var result: [UInt8] = [], n = n
            repeat {
                let b = UInt8(n & 127)
                n >>= 7
                result.append(n == 0 ? b : (b | 128))
            } while n != 0
            return result
        }
        func int(_ key: Int, _ value: UInt64) -> [UInt8] { vint(UInt64(key * 8)) + vint(value) }
        func field(_ key: Int, _ bytes: [UInt8]) -> [UInt8] {
            vint(UInt64(key * 8 + 2)) + vint(UInt64(bytes.count)) + bytes
        }
        let current = int(3, UInt64(bitPattern: -1_500_000))
        let voltage = int(7, 4_000_000)
        func battery(_ values: [UInt8], clock: UInt64 = 6) -> [UInt8] {
            field(1, int(8, 20_000_000_000) + int(58, clock) + field(38, values))
        }
        var input = battery(current + voltage)
        input += battery(current) + battery(voltage)
        input += battery(current + voltage, clock: 3)
        input += battery(current + voltage + field(5, Array("secondary".utf8)))
        let power = try PerfettoFrames.power(Data(input))
        try require(power.count == 1 && power[0].at == 20 && power[0].watts == 6 &&
                    rejected { try PerfettoFrames.power(Data(input.dropLast())) },
                    "Perfetto accepted partial fields, a different clock, a sub-pack or truncation")
        func packet(_ kind: Int, _ ts: UInt64, _ body: [UInt8]) -> [UInt8] {
            field(1, int(8, ts) + int(58, 6) + field(76, field(kind, body)))
        }
        let layer = "SurfaceView[x.game](BLAST)#91"
        try require(Sampler.ownsLayer(layer, package: "x.game") &&
                    !Sampler.ownsLayer(layer, package: "x.gam") &&
                    !Sampler.ownsLayer("SurfaceView[a.x.game]", package: "x.game") &&
                    !Sampler.ownsLayer(layer, package: ""), "Android package boundary is ambiguous")
        let mono = field(1, int(1, 3) + int(2, 9000))
        let boot = field(1, int(1, 6) + int(2, 10000))
        let snapshot = field(1, field(6, mono + boot))
        let display = packet(2, 11000, int(1, 99) + int(2, 3) + int(3, 72) + int(4, 1))
        let finish = packet(5, 12500, int(1, 99))
        let traced = snapshot + display + finish
        let app = int(1, 7) + int(2, 5) + int(3, 3) + int(4, 123) + field(5, Array(layer.utf8))
        let direct = packet(4, 10100, app + int(6, 1))
        func parse(_ bytes: [UInt8], _ pid: Int = 123) throws -> [Int64] {
            try PerfettoFrames.parse(Data(bytes), pid: pid, layer: layer).times
        }
        let target = try parse(traced + direct)
        try require(target == [11500], "FrameTimeline must use display end and convert boot to monotonic")
        try require(rejected { try parse(traced + direct, 321) } &&
                    rejected { try parse(traced + packet(4, 11000, app + int(6, 4))) } &&
                    rejected { try parse(traced + packet(4, 11000, app + int(6, 1) + int(11, 0))) } &&
                    rejected { try parse(display + direct + finish) } &&
                    rejected { try parse(traced + [10, 4, 1]) } &&
                    rejected { try parse([10] + Array(repeating: 255, count: 16)) },
                    "wrong PID, dropped, non-buffer, missing clock or invalid wire accepted")
        func mark(_ t: UInt64, _ label: String, _ thread: UInt64 = 72) -> [UInt8] {
            let printEvent = field(3, field(2, Array(label.utf8)))
            return field(2, int(1, t) + int(2, thread) + printEvent)
        }
        let commit = mark(11500, "B|72|commit 3")
        let latch = mark(11501, "I|72|latchBuffer \(layer) - 345")
        let close = mark(11502, "E|72")
        func graphics(_ bytes: [UInt8]) -> [UInt8] { traced + field(1, field(1, bytes)) }
        try onePlusChecks(mark: mark, graphics: graphics)
        let paired = try parse(graphics(latch + close + commit))
        let contradictory = graphics(commit + latch + close) + direct
        try require(paired == [11500] &&
                    rejected { try parse(contradictory, 321) } &&
                    rejected { try parse(graphics(commit + close)) } &&
                    rejected { try parse(graphics(latch + commit)) } &&
                    rejected { try parse(graphics(commit + latch + close + int(3, 1))) },
                    "cross-thread/unterminated/lost SF commits or display-only frames counted as game frames")
        let node = UInt64(123) << 32 | 54
        let layerInfo = FrameBatchInfo(source: "RenderService", surfaceNode: node, uniqueSurfaceName: false)
        let line = "rs: tracing_mark_write: B|1|H:RsDebug surfaceHandler(id: \(node)) AcquireBuffer success, parentNodeId = 1, acquireTimeStamp = 97000000123, seq = 12"
        let gas = "rs: tracing_mark_write: B|1|H:GAS::ReceiveRSLayerInfo, pid: 123, layerName: Game, timestamp: 97000000234|I38"
        let hi = try HiTraceFrames.parse([gas,line,line].joined(separator:"\n"), pid:123, layer:"Game", batch:layerInfo)
        try require(hi.times == [97000000123] &&
                    rejected { try HiTraceFrames.parse(line, pid:321, layer:"Game", batch:layerInfo) } &&
                    rejected { try HiTraceFrames.parse(gas, pid:123, layer:"Game", batch:layerInfo) },
                    "HiTrace mixed unrelated PIDs, nodes or repeated markers")
        let times = (0...160).map { Int64(10_000_000_000) + Int64($0) * 20_000_000 }
        // Keep both window boundaries identical. Only interior frames have jitter.
        var partial = times.map { $0 + 80 }
        partial[0] = times[0]
        partial[partial.count - 1] = times[times.count - 1]
        partial.remove(at: 70)
        let match = try FrameVerification.aligned(app: times, reference: partial, bundle: "x.game",
                                                  method: "test", scope: .presented)
        let exact = try FrameVerification.aligned(app: times, reference: times, bundle: "x.game",
                                                   method: "test", scope: .presented)
        try require(exact.low?.appFPS == 50 && exact.low?.referenceFPS == 50 &&
                    match.low?.referenceFPS == nil, "paired Low must exclude missing frames")
        try require(match.paired == match.referenceEndsNS?.count && match.appEndsNS!.count == match.paired! + 1 &&
                    match.maxPairedErrorMS == 0.00008 && (match.appFPS ?? -1) > (match.referenceFPS ?? .infinity),
                    "matching must be one-to-one without filling a missing frame")
        try require(rejected { try FrameVerification.aligned(app: times, reference: times.map { $0 + 10_000_000_000 },
                                bundle:"x.game",method:"test",scope:.presented) }, "misaligned clocks accepted")

        func recording(_ samples: [Sample]) -> SampleRecording {
            SampleRecording(platform: "", device: "", deviceModel: "", osVersion: "",
                            application: "", appVersion: "", bundleID: "x.game", startedAt: Date(), samples: samples)
        }
        let rs = times.map { line.replacingOccurrences(of: "97000000123", with: String($0 + 500_000)) }
        let trace = FrameTrace.hiTrace(rs.joined(separator: "\n"), pid: 123)
        var game = Sample(id: 0, seconds: 0, fps: Reading(value: 50, detail: "", layer: "Game"),
                          fpsRevision: 1, cpu: Reading(detail: ""))
        game.batchInfo = layerInfo
        game.batchInfo?.ends = times
        game.frameIntervalsNS = Array(repeating: 20_000_000, count: times.count)
        var summary = game
        summary.frameIntervalsNS = nil
        var recordingWithRawData = recording([summary])
        recordingWithRawData.originals = [game]
        let verified = try FrameVerification.compare(trace, recording: recordingWithRawData)
        try require(verified.scope == .consumed && verified.paired == nil && verified.appEndsNS != nil,
                    "HiTrace acquisition must not be reported as display timestamp pairs")
        game.batchInfo?.breakAt(60)
        try require(rejected { try FrameVerification.compare(trace, recording: recording([game])) },
                    "trace loss or a frame break silently passed")
        let old = Data(#"{"source":"RenderService","ends":[],"breaks":[],"lost":0,"repeated":0}"#.utf8)
        let legacy = try JSONDecoder().decode(FrameBatchInfo.self, from: old)
        try require(legacy.surfaceNode == nil && legacy.uniqueSurfaceName == nil &&
                    rejected { try HiTraceFrames.parse(gas, pid: 123, layer: "Game", batch: legacy) },
                    "legacy data must be readable without guessing a surface")

        let counters = (0...4).map { FrameTrace.Counter(at: 1000 + Double($0), fps: 120) }
        func check(_ rows: [Sample]) throws -> FrameVerification {
            try FrameVerification.compare(.coreAnimation(counters), recording: recording(rows))
        }
        var readings = (0...4).map { i in
            Sample(id: i, seconds: Double(i), fps: Reading(value: i == 2 ? nil : 60, detail: ""),
                   fpsRevision: 1, cpu: Reading(detail: ""), capturedAt: Date(timeIntervalSince1970: 1000 + Double(i)))
        }
        let system = try check(readings)
        try require(system.scope == .system && system.paired == nil && system.appEndsNS == nil &&
                    system.appFPS == 60 && system.referenceFPS == 120 &&
                    system.applicationReadings?.count == 4 && system.systemReadings?.count == 5 &&
                    rejected { try check([readings[2]]) },
                    "system FPS was substituted for application data")
        readings[2].wirelessGap = true
        try require(rejected { try check(readings) }, "system check crossed a connection gap")
        readings[2].wirelessGap = nil
        readings[3].frameSegment = 2
        try require(rejected { try check(readings) }, "system check crossed an app restart")

        let device = TestDevice(id: "phone", state: "device", model: "test", platform: .iPhone)
        let original = Monitor(device: device, adb: nil, ios: nil)
        original.verifyFrames { _,_,_,_,_ in throw Failed("must not run while idle") }
        try require(!original.verifyingFrames && original.frameVerification == nil, "check launched on idle monitor")
        print("PASS FrameTimeline, SurfaceView commits, HiTrace node identity, clock and coverage gates")
    }
}

extension Regression {
    /// Sanitized OnePlus VRR responses and synthetic trace markers.
    static func onePlusChecks(mark: (UInt64, String, UInt64) -> [UInt8],
                              graphics: ([UInt8]) -> [UInt8]) throws {
        typealias Probe = AndroidGraphicsProbe
        let app = "x.game"
        let base = "abc SurfaceView[x.game/.Main]"
        let layer = base + "(BLAST)#482"
        let now = Date(timeIntervalSince1970: 9000)
        let device = TestDevice(id: "usb", state: "device", model: "一加 15", modelCode: "PLK110", manufacturer: "OnePlus")
        try require(Probe.supports(device) && Probe.chipName(for: device) == nil, "OnePlus incorrectly treated as a display IC")
        func dump(_ i: Int, on: Bool = true) -> String {
            let policy = on ? "3, POLICY_MEMC" : "1, POLICY_SYSTEM"
            return """
            serial=test
            brand=OnePlus
            pid=321
            focus=    topResumedActivity=ActivityRecord{abc u0 x.game/.Main t1 d0}
            model=PLK110
            CurrPkgName=x.game
            mCurPolicy=\(policy)
            CurPolicy=\(policy)
            FrontApp=x.game
            PloliciesByRate=\(on ? "{0=[], 60=[], 120=[3]}" : "{0=[], 60=[1], 120=[]}")
            Sequence=\(on ? 36 : 38)
            CurPkgName=x.game
            Running=true
            GameName=x.game
            GameFps=60
            assistant=766
            begin=\(1000 + 2*i)
            surface=\(UInt64(321) << 32) \(2400 + i * (on ? 240 : 120)) \(layer)
            end=\(1000 + 2*i).06
            """
        }
        func parse(_ raw: String) -> Probe.Snapshot? {
            Probe.parse(raw, serial: "test", package: app, layer: layer, onePlus: true)
        }
        guard let first = parse(dump(0)), let on = parse(dump(1)),
              let off = parse(dump(0, on: false)), let original = parse(dump(1, on: false)) else {
            throw Failed("OnePlus VRR snapshots")
        }
        try previewChecks(dump(0), dump(1), dump(2, on: false))
        let ends = (0..<118).map { 1_000_000_000 + Int64($0) * 8_450_000 }
        let sample = Sample(id: 0, seconds: 1, fps: .init(value: 118.34, detail: "", layer: layer),
                            fpsRevision: 1, cpu: .disabled, capturedAt: now,
                            batchInfo: .init(source: "SurfaceFlinger", ends: ends))
        let plain = Probe.report(previous: off, current: original, sample: nil, now: now)
        let pending = Probe.report(previous: first, current: on, sample: sample, now: now)
        try require(plain.nativeFPS == 60 && plain.interpolation == .off && plain.source == .unknown &&
                    plain.interpolatedFPS == nil && pending.interpolation == .on && pending.nativeFPS == nil &&
                    pending.interpolatedFPS == 118.34 && pending.source == .unknown && pending.superResolution == .unknown,
                    "OnePlus surface rate or reported 60 fps was substituted for a native measurement")
        // The Wi-Fi ring sometimes loses overlap when rescanning at 120 Hz.
        // Check actual adjacent intervals, never the 90 ms hole between them.
        var stable = on
        stable.observe(after: nil, at: now.addingTimeInterval(-5))
        func rolled(_ cut: Int, lastInterval: Int64 = 8_300_000) -> Sample {
            var row = sample
            row.receivedAt = now
            row.delivery = DeliveryInfo(source: "Android 内存缓存", sequence: 9)
            row.continuousAndroidIntervals = true
            let intervals = (0..<110).map { $0 < cut ? Int64(8_300_000) : lastInterval }
            var end: Int64 = 2_000_000_000
            let times = intervals.enumerated().map { i, interval in
                if i == cut { end += 90_000_000 }
                end += interval
                return end
            }
            row.batchInfo = FrameBatchInfo(source: "SurfaceFlinger", ends: times, breaks: [cut], lost: 1)
            row.frameIntervalsNS = intervals
            row.fps.value = Double(intervals.count) * 1e9 / Double(intervals.reduce(0, +))
            return row
        }
        func output(_ row: Sample) -> Double? {
            Probe.report(previous: first, current: stable, sample: row, now: now).interpolatedFPS
        }
        let scanned = rolled(49)
        try require(output(scanned) == scanned.fps.value && output(rolled(0)) == scanned.fps.value &&
                    Probe.presentedFPS(scanned, layer: layer, since: now.addingTimeInterval(-3), now: now) == nil &&
                    Probe.presentedFPS(scanned, layer: layer, since: now.addingTimeInterval(-0.1), now: now, ofrcSubmissions: 120) == nil &&
                    Probe.presentedFPS(scanned, layer: layer, since: now.addingTimeInterval(-3), now: now, ofrcSubmissions: 60) == nil,
                    "rolled window lost its validated rate or crossed the OFRC mode boundary")
        var backfill = scanned, mismatch = scanned, misplaced = scanned, invalid = scanned, multiple = scanned
        backfill.delivery?.recovered = true
        mismatch.fps.value = 120
        misplaced.batchInfo?.breaks = [48]
        invalid.frameIntervalsNS?[54] += 1
        invalid.frameIntervalsNS?[55] -= 1
        multiple.batchInfo?.breakAt(63)
        for row in [backfill, mismatch, misplaced, invalid, multiple, rolled(91), rolled(81),
                    rolled(-1), rolled(111), rolled(49, lastInterval: 10_000_000)] {
            try require(output(row) == nil, "unconfirmed or stale post-break FPS accepted")
        }
        print("PASS OnePlus Wi-Fi rescan, verified frame intervals and post-break rate agreement")
        let tick = ContinuousClock.now
        var schedule = OnePlusGraphics.Schedule()
        let frozen = parse(dump(1).replacingOccurrences(of: " 2640 ", with: " 2400 "))!
        try require(!schedule.begin(original, after: off, at: tick) &&
                    !schedule.begin(on, after: nil, at: tick) &&
                    !schedule.begin(on, after: off, at: tick) &&
                    !schedule.begin(frozen, after: first, at: tick) &&
                    schedule.begin(on, after: first, at: tick) &&
                    !schedule.begin(on, after: nil, at: tick + .seconds(2)) &&
                    !schedule.begin(on, after: first, at: tick + .seconds(4)) &&
                    schedule.begin(on, after: first, at: tick + .seconds(6)),
                    "OnePlus traced an inactive layer or retried too soon after an interrupted baseline")
        for (a, b) in [("PLK110", "other"), ("FrontApp=x.game", "FrontApp=x.game.alt"), ("Running=true", "Running=false"),
                       ("GameName=x.game", "GameName=y.game"), ("mCurPolicy=3", "mCurPolicy=1"), ("120=[3]", "120=[]"),
                       ("60=[]", "60=[3]"), ("120=[3]", "120=[30]"), ("Sequence=36", "Sequence=bad"),
                       ("pid=321", "pid=123"), ("#482", "#483"), ("brand=OnePlus", "brand=vivo")] {
            try require(parse(dump(0).replacingOccurrences(of: a, with: b)) == nil, "unverified OnePlus owner/policy: " + a)
        }
        let config = OnePlusGraphics.configuration(pid: 321)
        try require(!Probe.command(package: app, onePlus: true).contains("perfetto") &&
                    !Probe.command(package: app, onePlus: true).contains("--latency") &&
                    config.contains("B|321|QueuePresentKHR") && config.contains("allow: false") && config.contains("duration_ms: 760"),
                    "OnePlus state inspection is not separate from filtered tracing")
        var native = [UInt8](), generated = [UInt8](), fences = [UInt8](), invalidFences = [UInt8]()
        for i in 0..<32 {
            let t = UInt64(1_000_000_000 + i * 17_000_000)
            let buffer = "B|321|onFrameAvailable - \(base)#1(f:0,a:3)"
            native += mark(t, "B|321|QueuePresentKHR", 555) + mark(t + 100, buffer, 555)
            generated += mark(t, buffer, 766) + mark(t + 200, "B|321|wait frc finished", 766)
            fences += mark(t + 100, "B|321|Trace GPU completion fence \(2 * i)", 766)
            invalidFences += mark(t + 100, "B|321|Trace GPU completion fence unknown", 766)
        }
        let valid = Data(graphics(native + generated + fences))
        guard let proof = try OnePlusGraphics.measure(valid, state: on, date: now) else { throw Failed("OnePlus GPU trace rejected") }
        let live = Probe.report(previous: first, current: on, sample: sample, now: now, measurement: proof)
        try require(live.source == .gpu && abs((live.nativeFPS ?? 0) - 1e3 / 17) < 0.00001 &&
                    live.interpolatedFPS == sample.fps.value && live.superResolution == .unknown,
                    "GPU trace used preset, inferred SR or changed measured frame rate")
        let changed = parse(dump(1).replacingOccurrences(of: "Sequence=36", with: "Sequence=37"))!
        let wrongWorker = parse(dump(1).replacingOccurrences(of: "assistant=766", with: "assistant=111"))!
        try require(!proof.applies(to: changed, at: now) && !proof.applies(to: off, at: now) &&
                    !proof.applies(to: on, at: now.addingTimeInterval(9)) &&
                    !proof.applies(to: on, at: now.addingTimeInterval(-1)) &&
                    Probe.report(previous: first, current: changed, sample: sample, now: now, measurement: proof).nativeFPS == nil,
                    "stale OnePlus measurement survived a transition")
        let otherQueue = mark(1_200_000_000, "B|321|onFrameAvailable - \(base)#2(f:0,a:3)", 766)
        for (trace, state) in [(Data(graphics(native)), on), (Data(graphics(native + generated)), on),
                               (Data(graphics(native + generated + invalidFences)), on),
                               (Data(graphics(native + generated + fences + otherQueue)), on),
                               (valid, wrongWorker), (valid, off), (Data(valid.dropLast()), on)] {
            let invalid = try? OnePlusGraphics.measure(trace, state: state, date: now)
            try require(invalid == nil, "inactive, partial or unrelated trace marked as GPU interpolation")
        }
        print("PASS OnePlus 15 GPU OFRC, Vulkan input vs presented FPS, filtered traces and mode boundaries")
    }

    static func previewChecks(_ first: String, _ next: String, _ disabled: String) throws {
        typealias Probe = AndroidGraphicsProbe
        let game = "com.miHoYo.Yuanshen"
        func fixture(_ text: String, _ clock: String) -> String {
            text.replacingOccurrences(of: "x.game", with: game) +
                "\nfirmware=PLK110_17.0.2.301(CN01)\nworkerTime=" + clock
        }
        func preview(_ raw: String, _ app: String = "") -> Probe.Snapshot? {
            Probe.parse(raw, serial: "test", package: app, layer: nil, onePlus: true, preview: true)
        }
        let a = fixture(first, "0:59.90"), b = fixture(next, "1:00.15")
        guard let start = preview(a), let end = preview(b, game), let off = preview(fixture(disabled, "1:00.32")) else {
            throw Failed("foreground detection requires neither an explicit package nor a sampled surface")
        }
        let auto = Probe.status(previous: start, current: end)
        let idle = Probe.status(previous: end, current: off)
        try require(start.surface == nil && end.surface == nil && auto.source == .gpu &&
                    auto.nativeFPS == nil && auto.interpolatedFPS == nil &&
                    auto.interpolationMethod(chip: nil).value == "GPU 插帧" &&
                    idle.interpolation == .off && idle.source == .unknown &&
                    idle.interpolationMethod(chip: nil).value == "—",
                    "preview mixed supported hardware with the active route or calculated idle FPS")
        let unbound = b.split(separator: "\n").filter { !$0.hasPrefix("surface=") }.joined(separator: "\n")
        try require(preview(unbound) != nil && preview(b, "x.other") == nil &&
                    Probe.parse(unbound, serial: "test", package: game, layer: nil, onePlus: true) == nil &&
                    Probe.parse(b, serial: "test", package: "", layer: nil, onePlus: true) == nil,
                    "preview bypassed a selected game or weakened live layer checks")
        for (old, replacement) in [("1:00.15", "0:59.90"), ("1:00.15", "0:00.15"), ("1:00.15", "invalid"),
                                   ("1:00.15", "1.00:15"), ("1:00.15", "1:60.15"), ("1:00.15", "1::00.15"),
                                   ("17.0.2.301", "other"), ("assistant=766", "assistant=767"),
                                   ("Sequence=36", "Sequence=39"), (game, "x.another")] {
            guard let other = preview(b.replacingOccurrences(of: old, with: replacement)) else {
                throw Failed("unexpected rejection of active mode in preview")
            }
            let value = Probe.status(previous: start, current: other)
            try require(value.source == .unknown && value.interpolationMethod(chip: "Q4").value == "未知",
                        "inferred GPU/IC without the current verified worker and matching policy")
        }
        for vendor in [true, false] {
            let query = Probe.command(package: "", onePlus: vendor, preview: true)
            try require(query.contains("geometry=") && !query.contains("surface=") &&
                        !query.contains("--latency") && !query.contains("perfetto") &&
                        !query.contains("settings put") && !query.contains("setprop"),
                        "preview sampled frame counters or changed phone settings")
        }
        print("PASS foreground graphics preview, verified OnePlus worker activity, explicit app and route isolation")
    }

    /// Exercise the actual phone-side filter. MagicOS dumps the composition
    /// before the layer tree and repeats the visible buffer in a second tree.
    static func honorResolutionChecks() async throws {
        typealias Probe = AndroidGraphicsProbe
        let game = "com.tencent.tmgp.sgame"
        let name = "37d4f31 SurfaceView[\(game)/\(game).SGameActivity](BLAST)#1264"
        let buffer = (UInt64(321) << 32) + 44
        let tree = """
          Layer [1264] \(name)
            visible reason= buffer=\(buffer) frame=406804 contentDirty
        """
        let output = """
          orientedDisplaySpace=ProjectionSpace{bounds=Rect(0, 0, 2800, 1272), content=Rect(0, 0, 2800, 1272)}
          - Output Layer 0xabc(\(name))
            clearClientTarget=false displayFrame=[0 0 1272 2800] sourceCrop=[0.000000 0.000000 970.000000 2136.000000] bufferTransform=0
        """
        let stub = #"""
        data=$1; game=$2; aps=$3
        getprop() {
          case "$1" in
            ro.serialno) echo test ;;
            ro.product.manufacturer) echo HONOR ;;
            sys.aps.game.pkgname) echo "$aps" ;;
          esac
        }
        pidof() { [ "$1" = "$game" ] && echo 321; }
        dumpsys() {
          case "$3" in
            activity) echo "topResumedActivity=ActivityRecord{ab u0 $game/.SGameActivity}" ;;
            SurfaceFlinger) printf '%s\n' "$data" ;;
          esac
        }
        """#
        func read(_ dump: String, aps: String? = nil, pick: String = "", preview: Bool = true) async throws -> Probe.Snapshot? {
            let command = Probe.command(package: pick, preview: preview, layerOnly: true)
                .replacingOccurrences(of: "read t rest < /proc/uptime", with: "t=20")
            let text = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + command, "test", dump, game, aps ?? game], timeout: 3)
            if preview {
                try require(!text.contains("surface="), "preview collected FPS counters")
            } else {
                try require(text.contains("surface=\(buffer) 406804 \(name)"), "lost the live FPS counter")
            }
            return Probe.parse(text, serial: "test", package: pick, layer: preview ? nil : name, preview: preview)
        }
        let first = [output, tree, tree].joined(separator: "\n")
        let automatic = try await read(first)
        let selected = try await read(tree + "\n" + output, aps: "", pick: game)
        let live = try await read(first, aps: "", pick: game, preview: false)
        guard let image = automatic?.resolution else { throw Failed("MagicOS output-first game missing") }
        try require(image.layer.image.label == "2136 × 970" && image.layer.display.label == "2800 × 1272" &&
                    !image.layer.scene && image.vnssOutput == nil && selected?.resolution == image && live?.resolution == image &&
                    automatic?.superResolution == .unknown && automatic?.interpolation == .unknown && live?.surface == nil,
                    "Honor layer, screen and enhancement status confused")
        if let live {
            try require(Probe.status(previous: nil, current: live).resolutionFields == nil,
                        "a MagicOS game buffer alone exposed enhancement dimensions")
        }
        let mismatch = try await read(first, aps: game + ".other")
        let missing = try await read(first, aps: "")
        let other = try await read(first, pick: "org.other.app")
        try require(mismatch == nil && missing == nil && other == nil, "unrelated activity accepted as the foreground game")
        let color = try await read(first + "\n  nameFlags={SurfaceView | PicassoColorSync | BLASTLayer}")
        let secondary = try await read(first + "\n  orientedDisplaySpace=ProjectionSpace{bounds=Rect(0, 0, 1920, 1080)}")
        try require(color?.resolution?.layer.scene == true && secondary?.resolution == image,
                    "deferred join lost the color layer role or used another display's bounds")
        for invalid in [output, output + "\n" + tree.replacingOccurrences(of: "#1264", with: "#1265"),
                        first.replacingOccurrences(of: String(buffer), with: "999"),
                        first.replacingOccurrences(of: "visible reason", with: "invisible reason"),
                        first.replacingOccurrences(of: "[0 0 1272 2800]", with: "[0 0 1272 2000]"),
                        first + "\n" + output.replacingOccurrences(of: "2136.", with: "2000."),
                        first + "\n  nameFlags={SurfaceView | PicassoMvd | BLASTLayer}"] {
            let result = try await read(invalid)
            try require(result == nil, "unowned, hidden, conflicting or partial game layer accepted")
        }
        print("PASS Honor game preview, both SurfaceFlinger orders, display rotation, ownership and conflicting outputs")
    }

    static func gameResolutionChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        let package = "x.sample"
        let base = "abcd SurfaceView[x.sample/.Game](BLAST)#123"
        let color = "a123 SurfaceView[x.sample/.Game](BLAST) 12-28 13:33:52.340#456"
        let buffer = (UInt64(321) << 32) + 44
        let ordinary = "\(buffer) game 2126.000000 975.000000 2772 1272 \(base)"
        let scene = "\(buffer) color 720.000000 1600.000000 3168 1440 \(color)"
        let high = "\(buffer) color 540.000000 1200.000000 3168 1440 \(color)"
        func picture(_ rows: [String], pick: String? = nil) -> GameResolution? {
            GameResolution.select(rows, package: package, pid: 321, selectedLayer: pick)
        }
        guard let op = picture([ordinary, ordinary]), let q4 = picture([ordinary, scene], pick: base),
              let lower = picture([high]) else { throw Failed("valid game geometry rejected") }
        try require(op.layer.image.label == "2126 × 975" && op.layer.display.label == "2772 × 1272" &&
                    !op.layer.scene && op.vnssOutput == nil && q4.layer.image.label == "1600 × 720" &&
                    q4.layer.display.label == "3168 × 1440" && q4.layer.name == color,
                    "UI dimensions, rotated color layer, screen size or SR output confused")
        for bad in [ordinary.replacingOccurrences(of: package, with: package + ".extra"),
                    ordinary.replacingOccurrences(of: String(buffer), with: "123"),
                    ordinary.replacingOccurrences(of: "game ", with: "skip "),
                    ordinary.replacingOccurrences(of: "975.000000", with: "974.75"),
                    ordinary.replacingOccurrences(of: "975.000000", with: "0"),
                    ordinary.replacingOccurrences(of: "2772", with: "999999")] {
            try require(picture([bad]) == nil, "invalid or unrelated crop accepted")
        }
        let other = ordinary.replacingOccurrences(of: "#123", with: "#124")
        try require(picture([ordinary, other]) == nil && picture([ordinary, other], pick: base) == op &&
                    picture([scene, high]) == nil, "ambiguous picture or conflicting output selected")
        let header = "clock=1000 100 100 1000\n"
        let events = """
        level 998.001 1
        reset
        reset
        size 998.028 241 1200 540 2400 1080
        draw 998.090 241
        """
        let evidence = header + events + "\nbound"
        let extreme = "level 999.010 2\nsize 999.015 242 1600 720 3200 1440\ndraw 999.118 242"
        let switched = header + events + "\n" + extreme + "\nbound"
        try require(lower.validatedOutput(evidence, level: 1)?.label == "2400 × 1080" &&
                    q4.validatedOutput(switched, level: 2)?.label == "3200 × 1440" &&
                    lower.validatedOutput(switched, level: 1) == nil && op.validatedOutput(evidence, level: 1) == nil,
                    "current successful VNSS request was not isolated by mode and source")
        let arbitrary = evidence.replacingOccurrences(of: "2400 1080", with: "1920 864")
        try require(lower.validatedOutput(arbitrary, level: 1)?.label == "1920 × 864",
                    "SR output was inferred from a fixed multiplier")
        for (match, replacement) in [("draw 998.090 241", ""), ("090 241", "090 243"),
                                     ("2400 1080", "1200 540"), ("1200 540", "1180 540"),
                                     ("998.090", "997.000"), ("1000 100 100 1000", "1000 100 100 9999"),
                                     ("bound", ""), ("bound", "reset\nbound"),
                                     ("bound", "level 999.020 0\nbound"), ("bound", "level 999.020 2\nbound"),
                                     ("bound", "size 998.200 241 1200 540 2400 1080\nbound")] {
            let invalid = evidence.replacingOccurrences(of: match, with: replacement)
            try require(lower.validatedOutput(invalid, level: 1) == nil, "stale or unsuccessful VNSS draw accepted")
        }
        let raw = "serial=test\nbrand=other\npid=321\nfocus=topResumedActivity=ActivityRecord{ab u0 x.sample/.Game}\ngeometry=" + ordinary
        let preview = Probe.parse(raw, serial: "test", package: package, layer: nil, preview: true)
        try require(preview?.resolution == op && preview?.surface == nil && preview?.interpolation == .unknown &&
                    preview?.superResolution == .unknown &&
                    Probe.parse(raw, serial: "test", package: "x.other", layer: nil, preview: true) == nil,
                    "unverified OEM state inferred from the resolution or wrong game")
        func snapshot(pid: Int = 321, level: GraphicsEnhancement.Resolution = .extreme,
                      picture: GameResolution) -> Probe.Snapshot {
            .init(pid: pid, interpolation: .unknown, superResolution: level, mode: nil,
                  surface: nil, time: nil, resolution: picture)
        }
        var prior = snapshot(picture: q4)
        prior.vnssChecked = .now
        prior.resolution?.upscaler = q4.validatedOutput(switched, level: 2).map(GameResolution.Upscaler.vnss)
        var stable = snapshot(picture: q4)
        try require(stable.reuseResolution(from: prior) &&
                    Probe.report(previous: prior, current: stable, sample: nil).resolution?.vnssOutput?.width == 3200,
                    "resolution depends on availability of FPS or interpolation mode")
        let srOnly = Probe.status(previous: nil, current: stable)
        try require(srOnly.interpolationMethod(chip: "Q4").value == "未知" &&
                    srOnly.superResolutionMethod.value == "VNSS",
                    "VNSS inferred a frame generator from an installed Q4")
        let pair = srOnly.resolutionFields
        try require(pair?.input.label == "输入分辨率" && pair?.input.value == "1600 × 720" &&
                    pair?.output.label == "输出分辨率" && pair?.output.value == "3200 × 1440",
                    "VNSS must show the input and generated texture, not the display area")
        let partial = Probe.status(previous: prior, current: snapshot(level: .high, picture: lower)).resolutionFields
        try require(partial?.input.value == "1200 × 540" && partial?.output.value == "未知",
                    "missing VNSS output must stay unknown while the input is visible")
        var combined = srOnly
        combined.interpolation = .on
        combined.source = .displayChip
        try require(combined.interpolationMethod(chip: "Q4").value == "独显 Q4" &&
                    combined.interpolationMethod(chip: nil).value == "独显" &&
                    combined.superResolutionMethod.value == "VNSS",
                    "frame and SR methods overwrote each other")
        combined.interpolation = .off
        try require(combined.interpolationMethod(chip: "Q4").value == "—" &&
                    combined.superResolutionMethod.value == "VNSS", "disabling FI dropped active SR")
        combined.superResolution = .off
        try require(combined.superResolutionMethod.value == "—" && !combined.superResolutionMethod.active &&
                    combined.resolutionFields == nil,
                    "disabled SR retained a previous upscaler")
        combined.superResolution = .unknown
        try require(combined.superResolutionMethod.value == "未知", "unconfirmed SR reported a cached module")
        try require(combined.resolutionFields == nil && GraphicsEnhancement(resolution: op).resolutionFields == nil,
                    "unconfirmed features leaked a cached scene or a game surface")
        for interpolation in [GraphicsEnhancement.Status.on, .off, .unknown] {
            for level in [GraphicsEnhancement.Resolution.on, .high, .extreme, .highResolution, .superResolution, .off, .unknown] {
                let value = GraphicsEnhancement(interpolation: interpolation, superResolution: level)
                let fields = value.resolutionFields
                if interpolation == .on || (level != .unknown && level != .off) {
                    try require(fields?.input.label == "输入分辨率" && fields?.input.value == "未知" &&
                                fields?.output.label == "输出分辨率" && fields?.output.value == "未知",
                                "confirmed enhancement lost its fields when telemetry was unavailable")
                } else {
                    try require(fields == nil, "inactive or unconfirmed features showed dimensions")
                }
            }
        }
        for var different in [snapshot(pid: 322, picture: q4), snapshot(level: .off, picture: q4),
                              snapshot(picture: lower), snapshot(picture: op)] {
            try require(!different.reuseResolution(from: prior) && different.resolution?.vnssOutput == nil,
                        "cached VNSS output survived a PID, level, layer or input change")
        }
        let query = q4.vnssQuery(serial: "test", pid: 321, level: 2)
        try require(query.contains("logcat -b main -d") && query.contains("--pid=") && query.contains("VNSSWrapper:I") &&
                    !query.contains("--latency") && !query.contains("settings put") && !query.contains("screencap"),
                    "VNSS metadata must remain read-only and restricted to the game")
        print("PASS Android game layers, rotated Picasso color, VNSS input/output, mode changes and stale evidence")
    }

    static func q4OutputChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        let game = "com.miHoYo.Yuanshen", name = "aa SurfaceView[com.miHoYo.Yuanshen/.Main](BLAST)#44"
        let phone = TestDevice(id: "usb", state: "device", model: "iQOO 16", hardwareSerial: "test",
                               modelCode: "V2606A", transportID: 3, manufacturer: "vivo")
        let target = Probe.Target(device: phone, package: game, layer: nil, record: UUID(), revision: 1, preview: true)
        func state(_ i: Int, _ variant: (String, String)? = nil, picasso: Bool = false,
                   preview: Bool = false) throws -> Probe.Snapshot {
            let color = "bc SurfaceView[\(game)/.Main](BLAST)#45"
            var input = """
            serial=test
            brand=vivo
            pid=321
            focus=ActivityRecord{bc u0 \(game)/.Main}
            current_game_package=\(game)
            sdk_game_scene=\(game)_321_1
            gamecube_frame_interpolation=1:3:321:60:120
            gamecube_frame_interpolation_for_sr=0:-1:0:0:0
            nova_memc_status=\(picasso ? 1 : 0)
            vivo_rms_active_request_reason=\(picasso ? "PicassoUsecaseController-picasso_memc_on" : "GPU_MEMC")|120
            gpu_memc_frame_rate=\(game)_0_321_\(picasso ? "0_-1_-1_-1" : "1_60_120_120")
            gpu_memc_switch_to_ic_memc=null
            gamecube_super_resolution=\(picasso ? 1 : 0):321
            vivo_sr_status=\(picasso ? 2 : 0)
            vsr_value_from_gamecube=0
            begin=\(100 + i * 2)
            surface=\(UInt64(321) << 32) \(500 + (picasso ? 120 : 240) * i) \(name)
            geometry=\(UInt64(321) << 32) \(picasso ? "color 1200 540" : "game 2136 971") 3168 1440 \(picasso ? color : name)
            end=\(100 + i * 2).04
            """
            if let variant { input = input.replacingOccurrences(of: variant.0, with: variant.1) }
            guard let snap = Probe.parse(input, serial: "test", package: preview ? "" : game, layer: preview ? nil : name,
                                         chip: "Q4", preview: preview) else {
                throw Failed("Q4 controller parser")
            }
            return snap
        }
        let first = try state(0), current = try state(1)
        let now = Date(timeIntervalSince1970: 2000)
        let ends = (1...120).map { Int64($0) * 8_333_333 }
        let sample = Sample(id: 0, seconds: 1, fps: .init(value: 119.4, detail: "", layer: name), fpsRevision: 1,
                            cpu: .disabled, capturedAt: now, batchInfo: .init(source: "SurfaceFlinger", ends: ends))
        let report = Probe.report(previous: first, current: current, sample: sample, now: now)
        try require(report.interpolation == .on && report.source == .gpu && report.superResolution == .off &&
                    report.controller == .gpuMEMC && report.interpolationMethod(chip: "Q4").value == "GPU MEMC" &&
                    report.interpolationMethod(chip: "Q4").hint.contains("GPU_MEMC") && report.superResolutionMethod.value == "—" &&
                    report.nativeFPS == nil && report.interpolatedFPS == 119.4,
                    "Q4 GPU route misclassified or generated frames counted as native")
        for variant in [("GPU_MEMC|120", "GPU_MEMC|144"), ("_0_321_1_", "_0_555_1_"),
                        ("_ic_memc=null", "_ic_memc=1"), ("vivo_sr_status=0", "vivo_sr_status=2"),
                        ("nova_memc_status=0", "nova_memc_status=1"), ("_1_60_120_120", "_0_-1_-1_-1"),
                        ("\(game)_321_1", "\(game)_123_1"), ("game 2136 971", "color 1200 540")] {
            let conflicting = try state(1, variant)
            try require(conflicting.interpolation == .unknown && conflicting.mode == nil &&
                        conflicting.needsConfirmation(after: first, for: target), "conflicting Q4 GPU state accepted")
        }
        // Same process, main surface and 60:120 request. Changing only the SR level
        // switched the live controller and halved submissions on the main queue.
        let dualStart = try state(2, picasso: true), dualEnd = try state(3, picasso: true)
        let dual = Probe.report(previous: dualStart, current: dualEnd, sample: sample, now: now)
        try require(dual.controller == .picasso && dual.source == .displayChip && dual.superResolution == .high &&
                    dual.interpolationMethod(chip: "Q4").value == "独显 Q4" &&
                    dual.interpolationMethod(chip: "Q4").hint.contains("Picasso") &&
                    dual.nativeFPS == 60 && dual.interpolatedFPS == 119.4 &&
                    dual.resolutionFields?.input.value == "1200 × 540" && dual.resolutionFields?.output.value == "未知",
                    "Q4 with high SR did not switch to the verified Picasso path")
        let back = try state(4)
        for (before, after) in [(current, dualStart), (dualEnd, back)] {
            let transition = Probe.report(previous: before, current: after, sample: sample, now: now)
            try require(!after.matches(before) && transition.controller == after.mode?.controller &&
                        transition.nativeFPS == nil && transition.interpolatedFPS == nil,
                        "Q4 reused frame rates across controller changes")
        }
        let preview = try state(0, preview: true), dualPreview = try state(1, picasso: true, preview: true)
        try require(preview.surface == nil && dualPreview.surface == nil &&
                    Probe.status(previous: nil, current: preview).controller == .gpuMEMC &&
                    Probe.status(previous: preview, current: dualPreview).controller == .picasso,
                    "Q4 preview required frame sampling or missed the new controller")
        let overlap = try state(1, ("_0_-1_-1_-1", "_1_60_120_120"), picasso: true)
        let pending = Probe.status(previous: current, current: overlap)
        try require(pending.source == .unknown && pending.controller == nil &&
                    pending.interpolationMethod(chip: "Q4").value == "未知",
                    "overlapping Q4 controllers retained a hardware attribution")
        let fields = report.resolutionFields
        try require(fields?.input.value == "未知" && fields?.output.value == "2136 × 971" &&
                    report.resolution?.layer.display.label == "3168 × 1440",
                    "GPU output must be the game buffer, with no panel or assumed input")
        var switched = report
        switched.resolution?.memcInput = .init(width: 1730, height: 786)
        switched.preset = .peak
        switched.source = .displayChip
        try require(switched.interpolationLabel == "极致帧率" &&
                    switched.resolutionFields?.input.value == "未知" && switched.resolutionFields?.output.value == "未知",
                    "a downstream chip reused GPU input, game buffer or panel dimensions")
        switched.source = .gpu
        switched.interpolation = .off
        try require(switched.resolutionFields == nil && switched.interpolationLabel == "未开启" &&
                    switched.interpolationMethod(chip: "Q4").value == "—",
                    "disabling interpolation left stale dimensions or a saved preset")
        switched.interpolation = .unknown
        try require(switched.resolutionFields == nil && switched.interpolationLabel == "未知",
                    "an unverified route showed dimensions or a saved preset")
        var live = target
        live.preview = false
        let changing = try state(1, ("gamecube_super_resolution=0:321", "gamecube_super_resolution=1:321"))
        try require(changing.needsConfirmation(after: first, for: target) &&
                    !current.needsConfirmation(after: first, for: target) &&
                    !changing.needsConfirmation(after: changing, for: target) &&
                    !changing.needsConfirmation(after: first, for: live) &&
                    changing.superResolution == .unknown && changing.mode == nil,
                    "Q4 transition retained the previous GPU route, retried continuously or changed live polling")
        let changed = try state(0, ("2136 971", "2100 961"))
        let output = Probe.status(previous: current, current: changed).resolutionFields
        try require(output?.input.value == "未知" && output?.output.value == "2100 × 961",
                    "GPU output did not follow the current layer")
        for preview in [false, true] {
            let query = Probe.command(package: game, preview: preview, previousPID: 321)
            try require(!query.contains("screencap") && !query.contains("RenderResolution"),
                        "Q4 collected images or listened for quality changes")
        }
        print("PASS Q4 GPU input/output, GPU_MEMC and Picasso switches, hidden dimensions outside confirmed enhancement")
    }

    static func vendorEnhancementChecks() async throws {
        typealias Probe = AndroidGraphicsProbe
        let game = "com.miHoYo.Yuanshen", king = "com.tencent.tmgp.sgame"
        let layer = "ab SurfaceView[\(game)/.Main](BLAST)#17"
        let stub = #"""
        pid=321; app=$1; brand=$2; data=$3
        logcat() { printf '%s\n' "$data"; }
        getprop() {
          case "$1" in
            ro.product.model) echo AAK-AN00 ;;
            ro.build.version.release) echo 17 ;;
            sys.aps.game.pkgname) echo "$app" ;;
          esac
        }
        pidof() { if [ "$1" = AGPService ]; then echo 55; else echo "$pid"; fi; }
        """#
        func query(_ logs: String, honor: Bool = false) async throws -> String {
            let code = (honor ? HonorGraphics.stateCommand : OnePlusGraphics.osrCommand)
                .replacingOccurrences(of: Probe.processClock, with: "now=200; start=100; born=300")
            return try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + code + "\n:", "test", honor ? king : game, honor ? "HONOR" : "OnePlus", logs],
                timeout: 3).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let decision = """
        198.123 55 4 D AGPService: SolutionManager-doFrameDecision: pkg \(king), GameMode 2, superRender 0, superFrame 2, iris 0, addFrameIndex: 9, targetFps: 165
        198.123 55 4 D AGPService: AddFrameController: SolutionName: 0, enable is 0
        198.124 55 4 D AGPService: AddFrameController: enableMode is: 0
        """
        let on = try await query(decision, honor: true)
        let off = try await query(decision.replacingOccurrences(of: "superFrame 2", with: "superFrame 0"), honor: true)
        let owner = UInt64(321) << 32
        let surface = layer.replacingOccurrences(of: game, with: king)
        func magic(_ state: String) -> Probe.Snapshot? {
            Probe.parse("""
                serial=test
                brand=HONOR
                pid=321
                focus=ActivityRecord{bc u0 \(king)/.Main}
                geometry=\(owner) game 970 2136 2800 1272 \(surface)
                surface=\(owner) 1000 \(surface)
                \(state)
                """, serial: "test", package: king, layer: surface)
        }
        guard let smart = magic(on) else { throw Failed("Honor smart switch") }
        let report = Probe.report(previous: smart, current: smart, sample: nil)
        try require(smart.interpolation == .on && smart.mode?.source == .unknown &&
                    smart.superResolution == .unknown && report.preset == .smart &&
                    report.interpolationMethod(chip: nil).value == "游戏联动" && report.superResolutionMethod.value == "未知" &&
                    report.nativeFPS == nil && report.interpolatedFPS == nil && magic(off)?.interpolation == .off &&
                    magic(on.replacingOccurrences(of: "321", with: "488"))?.interpolation == .unknown,
                    "Honor game cooperation was misreported as a chip, rate or SR")
        for (old, new) in [("superFrame 2", "superFrame 1"), ("iris 0", "iris 1"), (king, game),
                           ("198.", "150."), ("55 4", "43 4"), ("enableMode is: 0", "enableMode is: 1"),
                           ("198.124 55 4", "198.124 55 3"), ("enable is 0", "enable is 1")] {
            let text = try await query(decision.replacingOccurrences(of: old, with: new), honor: true)
            try require(text.isEmpty, "unverified Honor branch accepted: " + new)
        }
        print("PASS Honor WIN RT smart switch, controller, clock and process guards")

        let phone = TestDevice(id: "test", state: "device", modelCode: "PYB110", manufacturer: "OnePlus")
        try require(OnePlusGraphics.supports(phone), "OnePlus 16 profile missing")
        let logs = """
        190.000 321 12 D colorx  : [sr] GMSAsyncService GMSStatusListener: OSR [\(game)] [110]
        190.010 321 13 I colorx  : [OSR3D] [193, 0, 1, 1, 3, 1, 0]
        190.040 321 13 I colorx  : [OSR3DA] SDS -> [1722, 790], [2354, 1080]
        199.040 321 13 I colorx  : [OSR3D] [193, 0, 1, 1, 3, 1, 0]
        """
        let high = try await query(logs)
        let steady = try await query(String(logs.split(separator: "\n").last!))
        let disabled = try await query(logs + "\n199.5 321 13 D colorx : [sr] GMSAsyncService GMSStatusListener: OSR [\(game)] [0]\n" +
            "199.6 321 13 I colorx : [OSR3D] [0, 0, 0, 0, 3, 1, 0]")
        func onePlus(_ line: String, geometry: String = "2354 1080", active: Bool = true,
                     previous: Probe.Snapshot? = nil, policyOverride: String? = nil) -> Probe.Snapshot? {
            let policy = policyOverride ?? (active ? "3, POLICY_MEMC" : "1, POLICY_SYSTEM")
            return Probe.parse("""
                serial=test
                brand=OnePlus
                model=PYB110
                firmware=PYB110_17.0.2.302(CN01)
                pid=321
                focus=ActivityRecord{bc u0 \(game)/.Main}
                Running=true
                CurrPkgName=\(game)
                CurPkgName=\(game)
                FrontApp=\(game)
                GameName=\(game)
                GameFps=60
                Sequence=64
                mCurPolicy=\(policy)
                CurPolicy=\(policy)
                PloliciesByRate=\(active ? "{0=[], 60=[], 120=[], 185=[3]}" : "{0=[], 60=[1], 120=[], 185=[]}")
                assistant=77
                workerTime=0:00.80
                geometry=\(owner) game \(geometry) 2772 1272 \(layer)
                \(line)
                """, serial: "test", package: game, layer: nil, onePlus: true, preview: true, previous: previous)
        }
        guard let first = onePlus(high), let second = onePlus(steady, previous: first) else {
            throw Failed("OnePlus 16 OSR")
        }
        for policy in ["1, POLICY_SYSTEM", "unknown"] {
            guard let only = onePlus(steady, active: false, policyOverride: policy) else {
                throw Failed("ColorX lost on a MEMC change")
            }
            let value = Probe.status(previous: nil, current: only)
            try require(value.superResolutionMethod.value == "ColorX" && value.resolution?.osr == nil &&
                        value.resolutionFields?.input.value == "未知" && value.resolutionFields?.output.value == "未知" &&
                        value.interpolationMethod(chip: nil).value == (policy == "unknown" ? "未知" : "—"),
                        "ColorX module requires neither frame generation nor a fresh SDS pair")
        }
        let colorX = Probe.status(previous: first, current: second).resolutionFields
        try require(colorX?.input.value == "1722 × 790" && colorX?.output.value == "2354 × 1080",
                    "ColorX input or output was replaced by the display or game surface")
        try require(first.superResolution == .highResolution && first.interpolation == .on &&
                    first.ofrcTicks == 80 && first.mode?.request == 185 &&
                    first.resolution?.osr?.input.label == "1722 × 790" &&
                    first.resolution?.osr?.output.label == "2354 × 1080" &&
                    second.resolution?.osr == first.resolution?.osr &&
                    onePlus(high, active: false)?.interpolation == .off &&
                    onePlus(high, policyOverride: "unknown")?.superResolution == .highResolution &&
                    onePlus(steady)?.superResolution == .highResolution && onePlus(steady)?.resolution?.osr == nil &&
                    onePlus(disabled, previous: first)?.superResolution == .off &&
                    onePlus(disabled, previous: first)?.resolution?.osr == nil,
                    "OnePlus SR confused with frame vote or stale size pair")
        for (code, flags) in [("[230]", "[1, 1, 1, 3,"), ("[130]", "[1, 0, 0, 3,")] {
            let line = try await query(logs.replacingOccurrences(of: "[110]", with: code)
                .replacingOccurrences(of: "[193, 0, 1, 1,", with: flags)
                .replacingOccurrences(of: "[2354, 1080]", with: "[2772, 1272]"))
            let max = onePlus(line, geometry: "2772 1272")
            try require(max?.superResolution == .superResolution && max?.resolution?.osr?.output.width == 2772 &&
                        onePlus(line)?.superResolution == .unknown, "OnePlus SR output crossed a resize")
        }
        for (old, new) in [("321 ", "444 "), ("[110]", "[0]"), (game, "x.other"),
                           ("[193,", "[194,"), ("19", "05")] {
            let line = try await query(logs.replacingOccurrences(of: old, with: new))
            try require(onePlus(line)?.superResolution == .unknown, "stale or unsupported ColorX tuple accepted")
        }
        let cross = try await query(logs.replacingOccurrences(of: "190.040 321 13", with: "190.040 321 99"))
        try require(onePlus(cross, previous: first)?.resolution?.osr == nil &&
                    onePlus("osr=321 301 1 steady", previous: first)?.resolution?.osr == nil &&
                    onePlus("osr=321 300 1 1722 790 2772 1272")?.superResolution == .unknown,
                    "old output from a different thread or PID incarnation was reused")
        print("PASS OnePlus 16 ColorX high, super, original with and without MEMC and independent geometry")
    }

    static func q2GraphicsChecks() async throws {
        typealias Probe = AndroidGraphicsProbe
        let layer = "a123 SurfaceView[x.game_demo/.Main](BLAST) 12-28 11:18:58.134#1205"
        let buffer = (UInt64(321) << 32) + 52
        let base = """
        serial=test
        brand=vivo
        pid=321
        focus=topResumedActivity=ActivityRecord{abcd u0 x.game_demo/.Main}
        current_game_package=x.game_demo
        sdk_game_scene=x.game_demo_321_1
        gamecube_frame_interpolation_for_sr=0:3:321:0:0
        nova_sr_status=0
        vivo_sr_status=0
        vsr_value_from_gamecube=0
        q2_sr=0
        geometry=\(buffer) game 2136.000000 971.000000 3168 1440 \(layer)
        """
        let eco = """
        gamecube_frame_interpolation=1:3:321:30:60
        q2_preset=4
        nova_memc_status=0
        vivo_rms_active_request_reason=GPU_MEMC|120
        gpu_memc_frame_rate=x.game_demo_0_321_2_30_60_120
        gpu_memc_switch_to_ic_memc=0_0_0_0_0
        """
        let peak = """
        gamecube_frame_interpolation=1:3:321:72:144
        q2_preset=3
        nova_memc_status=1
        vivo_rms_active_request_reason=NovaMemcDisplayEnhancegame_memc_start|144
        gpu_memc_frame_rate=x.game_demo_0_321_0_-1_-1_-1
        gpu_memc_switch_to_ic_memc=1_0_0_0_0
        """
        let off = """
        gamecube_frame_interpolation=0:-1:321:0:0
        q2_preset=0
        nova_memc_status=0
        vivo_rms_active_request_reason=gameSdk:x.game_demo|60
        gpu_memc_frame_rate=x.game_demo_0_321_0_-1_-1_-1
        gpu_memc_switch_to_ic_memc=1_0_0_0_0
        """
        func parse(_ settings: String, _ i: Int = 0, event: String = "", prior: Probe.Snapshot? = nil,
                   common: String? = nil, game: String = "x.game_demo") throws -> Probe.Snapshot {
            let text = """
            \(common ?? base)
            \(settings)
            begin=\(100 + 2*i)
            surface=\(buffer) \(1000 + 120*i) \(layer)
            end=\(100 + 2*i).04
            q2_render=\(1000 + 2*i) \(100 + 2*i) 100 5000|\(event)
            """
            let actual = text.replacingOccurrences(of: "x.game_demo", with: game)
            let selected = layer.replacingOccurrences(of: "x.game_demo", with: game)
            guard let snap = Probe.parse(actual, serial: "test", package: game, layer: selected,
                                         chip: "Q2", previous: prior) else { throw Failed("missing Q2 sample") }
            return snap
        }
        let high = "size 999.500 2136 971 1730 786"
        let initial = try parse(eco, event: high)
        let stable = try parse(eco, 1, prior: initial)
        let ultrahigh = try parse(eco, 2, event: "size 1003.500 2136 971 2136 970", prior: stable)
        let invalidated = try parse(eco, 3, event: "reset 1005.500", prior: ultrahigh)
        let direct = try parse(peak, 4, event: high, prior: stable)
        let stopped = try parse(off, 5, event: high, prior: direct)
        try require(initial.mode?.preset == .efficient && initial.mode?.source == .gpu && initial.mode?.request == 60 &&
                    initial.superResolution == .off && stable.resolution?.memcInput?.label == "1730 × 786" &&
                    ultrahigh.resolution?.memcInput?.label == "2136 × 970" &&
                    stable.resolution?.layer == ultrahigh.resolution?.layer && stable.resolution?.vnssOutput == nil &&
                    invalidated.resolution?.memcInput == nil && direct.resolution?.memcInput == nil &&
                    direct.mode?.source == .displayChip && direct.mode?.preset == .peak &&
                    stopped.interpolation == .off && stopped.mode == nil && stopped.resolution?.memcInput == nil,
                    "Q2 confused render size, surface size, SR output or controller")
        let now = Date()
        let times = (0..<60).map { 1_000_000_000 + Int64($0) * 16_666_667 }
        let sample = Sample(id: 1, seconds: 2, fps: Reading(value: 60, detail: "", layer: layer), fpsRevision: 1,
                            cpu: .disabled, capturedAt: now, batchInfo: FrameBatchInfo(source: "SurfaceFlinger", ends: times))
        let gpu = Probe.report(previous: initial, current: stable, sample: sample, now: now)
        let gap = Probe.report(previous: initial, current: stable, sample: nil, now: now)
        let change = Probe.report(previous: stable, current: direct, sample: sample, now: now)
        try require(gpu.interpolatedFPS == 60 && gpu.nativeFPS == nil && gpu.measuredRatio == nil &&
                    gap.interpolatedFPS == nil && change.nativeFPS == nil && change.interpolatedFPS == nil,
                    "GPU display request or game setting was used as measured FPS")
        try require(gpu.resolutionFields?.input.value == "1730 × 786" && gpu.resolutionFields?.output.value == "2136 × 971" &&
                    Probe.status(previous: direct, current: stopped).resolutionFields == nil,
                    "GPU MEMC lost its measured input and output, or retained them after shutdown")
        let srHigh = base.replacingOccurrences(of: "q2_sr=0", with: "q2_sr=1\nq2_format=646")
            .replacingOccurrences(of: "vivo_sr_status=0", with: "vivo_sr_status=2")
            .replacingOccurrences(of: "2136.000000 971.000000", with: "2363.000000 1074.000000")
        let srExtreme = base.replacingOccurrences(of: "q2_sr=0", with: "q2_sr=2\nq2_format=450")
            .replacingOccurrences(of: "0:3:321:0:0", with: "1:3:321:30:60")
            .replacingOccurrences(of: "2136.000000 971.000000", with: "3163.000000 1438.000000")
        let srLinked = eco.replacingOccurrences(of: "_2_30_60_120", with: "_3_30_60_120")
        let overridden = srLinked.replacingOccurrences(of: "preset=4", with: "preset=3")
            .replacingOccurrences(of: "1:3:321:30:60", with: "1:3:321:72:144")
        let highGPU = try parse(eco, 1, event: "size 1001.1 2363 1074 2364 1074", prior: initial, common: srHigh)
        let highIC = try parse(peak, 2, event: "size 1003.5 2363 1074 2364 1074", prior: highGPU, common: srHigh)
        let peakHigh = srHigh.replacingOccurrences(of: "q2_format=646", with: "q2_format=135")
            .replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0")
            .replacingOccurrences(of: "2363.000000 1074.000000", with: "2143.000000 974.000000")
        let enabledVSR = "\nq2_vsr=321:5000:135:999.500"
        let highNova = try parse(peak, 3, prior: highIC, common: peakHigh + enabledVSR)
        let nova = Probe.status(previous: highIC, current: highNova)
        try require(nova.interpolation == .on && nova.preset == .peak && nova.source == .displayChip &&
                    nova.superResolution == .high && nova.superResolutionMethod.value == "VSR" &&
                    nova.resolution?.layer.image.label == "2143 × 974" &&
                    nova.resolutionFields?.input.value == "未知" && nova.resolutionFields?.output.value == "未知",
                    "Q2 peak + high lost VSR 135, confused the MEMC controller or invented SR dimensions")
        for row in ["", "322:5000:135:1", "321:0:135:1", "321:5000:646:1", "321:5001:135:0"] {
            let partial = try parse(peak, 4, prior: highNova, common: peakHigh + "\nq2_vsr=" + row)
            try require(partial.superResolution == .high && partial.resolution?.upscaler == nil,
                        "Q2 inferred an SR module without a matching game hook")
        }
        let conflict = try parse(peak, 4, prior: highNova, common: peakHigh + "\nq2_vsr=321:5000:135:-1")
        try require(conflict.interpolation == .on && conflict.superResolution == .unknown &&
                    conflict.resolution?.upscaler == nil, "VSR shutdown retained stale SR or dropped independent MEMC")
        let framebuffers = "\nq2_resize=2143 974 1730 786 2144 974"
        let proven = try parse(peak, 4, common: peakHigh + enabledVSR + framebuffers, game: Q2Graphics.genshin)
        let noSwitch = peakHigh + "\nq2_vsr=321:5000:135:0"
        let steady = try parse(peak, 5, prior: proven, common: noSwitch, game: Q2Graphics.genshin)
        let pair = Probe.status(previous: proven, current: steady).resolutionFields
        try require(pair?.input.value == "1730 × 786" && pair?.output.value == "2144 × 974" &&
                    steady.resolution?.layer.image.label == "2143 × 974" && steady.resolution?.memcInput == nil,
                    "VSR resize, native render and cropped output were interchanged")
        for (index, common) in [peakHigh + "\nq2_vsr=321:5000:135:1005.500", noSwitch + "\nq2_quality_time=1002.100",
                       peakHigh + enabledVSR + "\nq2_resize=2144 974 1730 786 2144 974",
                       peakHigh + enabledVSR + "\nq2_resize=2143 974 1730 786 3166 1438",
                       peakHigh + enabledVSR + "\nq2_resize=2143 974 2144 974 2144 974",
                       peakHigh + enabledVSR + "\nq2_resize=2143 974 800 786 2144 974"].enumerated() {
            let reset = try parse(peak, 6, prior: steady, common: common, game: Q2Graphics.genshin)
            try require(reset.resolution?.vsr == nil && reset.superResolution == .high,
                        "stale or mismatched VSR resize survived a new activation or quality change, case \(index)")
        }
        let device = TestDevice(id: "Q2", state: "device", model: "iQOO 13", modelCode: "V2408A", manufacturer: "vivo")
        var target = Probe.Target(device: device, package: Q2Graphics.genshin, layer: nil, record: UUID(),
                                  revision: 0, preview: true)
        let mixed = try parse(peak, common: peakHigh.replacingOccurrences(of: "q2_format=135", with: "q2_format=0"),
                              game: Q2Graphics.genshin)
        try require(mixed.needsConfirmation(after: steady, for: target) &&
                    !mixed.needsConfirmation(after: mixed, for: target), "Q2 preview transition retry was not bounded")
        target.preview = false
        try require(!mixed.needsConfirmation(after: steady, for: target), "Q2 recording repeated a preview check")
        for (setting, common) in [(eco, peakHigh), (off, peakHigh),
                                  (peak, peakHigh.replacingOccurrences(of: "q2_format=135", with: "q2_format=0")),
                                  (peak, peakHigh.replacingOccurrences(of: "q2_sr=1", with: "q2_sr=0")),
                                  (peak, peakHigh.replacingOccurrences(of: "0:3:321:0:0", with: "0:3:322:0:0")),
                                  (peak.replacingOccurrences(of: "start|144", with: "start|120"), peakHigh)] {
            let wrong = try parse(setting, prior: highNova, common: common + enabledVSR)
            try require(wrong.superResolution == .unknown && wrong.resolution?.upscaler == nil,
                        "Q2 applied Nova's VSR 135 profile to a different route or a stale setting")
        }
        let highMissing = try parse(eco, 1, prior: initial, common: srHigh)
        let srOffAgain = try parse(eco, 2, prior: highGPU)
        try require(highGPU.superResolution == .high && highGPU.mode?.preset == .efficient &&
                    highGPU.resolution?.vnssOutput == nil &&
                    highGPU.resolution?.memcInput?.label == "2364 × 1074" && highIC.superResolution == .high &&
                    highIC.mode?.source == .displayChip && highIC.resolution?.memcInput == nil &&
                    highMissing.resolution?.memcInput == nil && srOffAgain.resolution?.memcInput == nil,
                    "Q2 SR switch reused old native dimensions or attributed the MEMC input to SR")
        for mode in [overridden, srLinked] {
            let linked = try parse(mode, event: "size 999.5 3163 1438 3166 1438", common: srExtreme)
            let second = try parse(mode, 1, prior: linked, common: srExtreme)
            let result = Probe.report(previous: linked, current: second, sample: sample, now: now)
            try require(second.mode?.request == 60 && result.preset == .linked && result.source == .gpu &&
                        result.interpolationMethod(chip: "Q2").value == "GPU 插帧" && result.superResolutionMethod.value == "未知" &&
                        result.superResolution == .extreme && result.nativeFPS == nil && result.interpolatedFPS == 60 &&
                        result.resolution?.memcInput?.label == "3166 × 1438" &&
                        result.resolutionFields?.input.value == "未知" && result.resolutionFields?.output.value == "未知" &&
                        result.resolution?.layer.image.label == "3163 × 1438" && result.resolution?.vnssOutput == nil,
                        "Q2 SR linked GPU request was replaced by saved peak FPS or mislabelled as native")
        }
        for (from, to) in [("1:3:321:", "1:3:322:"), ("30:60", "30:90"), ("q2_format=450", "q2_format=0"),
                           ("q2_format=450", "q2_format=135"), ("q2_format=450", "q2_format=646"),
                           ("q2_sr=2", "q2_sr=0"), ("vivo_sr_status=0", "vivo_sr_status=2")] {
            let bad = try parse(overridden, event: "size 999.5 3163 1438 3166 1438",
                                common: srExtreme.replacingOccurrences(of: from, with: to))
            try require(bad.superResolution == .unknown && bad.resolution?.memcInput == nil, "accepted a stale or conflicting Q2 SR signal")
        }
        for value in [srHigh.replacingOccurrences(of: "q2_format=646", with: ""),
                      srHigh.replacingOccurrences(of: "q2_format=646", with: "q2_format=450"),
                      srHigh.replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0"),
                      base + "\nq2_format=135"] {
            let pending = try parse(eco, event: high, common: value)
            try require(pending.superResolution == .unknown && pending.resolution?.memcInput == nil, "Q2 saved SR preference was shown as a live measurement")
        }
        for (from, to) in [("_2_30_60_120", "_2_30_60_144"), ("_0_321_", "_0_322_"), ("preset=4", "preset=3"),
                           ("0_0_0_0_0", "1_0_0_0_0"), ("nova_memc_status=0", "nova_memc_status=1")] {
            let bad = try parse(eco.replacingOccurrences(of: from, with: to), event: high)
            try require(bad.mode == nil && bad.resolution?.memcInput == nil, "accepted conflicting Q2 GPU evidence")
        }
        for event in ["size 949.1 2136 971 1730 786", "size 1005 2136 971 1730 786",
                      "size 999 2126 975 1730 786", "size 999 2136 971 0 786", "size 999 2136 971 1730"] {
            let rejected = try parse(eco, event: event)
            try require(rejected.resolution?.memcInput == nil, "stale PID, surface mismatch or invalid render size")
        }
        let query = Probe.command(package: "x.game_demo", preview: true, q2Serial: "test", renderSince: 1000)
        try require(query.contains("MEMCManagerVk:I") && query.contains("--pid=\"$pid\" -T 999.000") &&
                    !query.contains("settings put") && !query.contains("perfetto") && !query.contains("--latency"),
                    "Q2 render probe scope or incremental read changed")
        let picks = #"""
        key_frame_interpolation_ecosystem=[{"pkg":"x.game_demo.other","switchState":3},{"pkg":"x.game_demo","switchState":4}]
        key_super_resolution_ecosystem=[{"pkg":"x.game_demo","switchState":0}]
        """#
        let filter = Q2Graphics.settingsFilter(keys: "^current_game_package=")
        let filtered = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
            ["-c", "app=x.game_demo; printf '%s\\n' \"$1\" | " + filter, "test", picks], timeout: 3)
        try require(filtered.split(whereSeparator: \.isNewline) == ["q2_preset=4", "q2_sr=0"],
                    "Q2 leaked preferences of other games or lost the current game")
        // Run the phone-side reducer with synthetic log lines. A stale size
        // must not outlive a reset, and an IC path must not report GPU MEMC input.
        let reducer = Q2Graphics.query(serial: "test", since: nil)
            .replacingOccurrences(of: "read up rest < /proc/uptime", with: "up=100")
            .replacingOccurrences(of: #"born=$(awk '{sub(/^.*\) /,"");print $20}' /proc/"$pid"/stat 2>/dev/null)"#,
                                  with: "born=5000")
        let stub = #"""
        pid=321; app=x.game_demo; state="$1"; events="$2"
        getprop() { case "$1" in ro.serialno) echo test ;; sys.game.vsr.vsr_output_format) echo 450 ;; esac; }
        settings() { echo 0_0_0_0_0; }
        date() { echo 1000; }
        getconf() { echo 100; }
        logcat() { printf '%s\n' "$events"; }
        pidof() { echo "$pid"; }
        """#
        let prefix = "999.500 321 321 I MEMCManagerVk: [x.game_demo, 321]"
        let line = prefix + " onPreQueuePresentKHR: mInitSuccess=true, mUsedFPSRank=60, surfaceSize=[3163x1438], renderSize=[3166x1438],"
        let foreign = line.replacingOccurrences(of: "x.game_demo,", with: "x.game_demo.other,")
            .replacingOccurrences(of: "3166", with: "1000")
        for (state, events, expected) in [
            (overridden + "\nq2_sr=2", line + "\n" + foreign, "size 999.500 3163 1438 3166 1438"),
            (eco + "\nq2_sr=1", line + "\n" + prefix + " reset: reason=reinit.", "reset 999.500"),
            (peak + "\nq2_sr=1", line, "")
        ] {
            let raw = try await Subprocess.run(URL(fileURLWithPath: "/bin/bash"),
                ["-c", stub + "\n" + reducer, "test", state, events], timeout: 3)
            let wanted = "q2_format=450" + (expected.isEmpty ? "" : "\nq2_render=1000 100 100 5000|" + expected)
            try require(raw.trimmingCharacters(in: .whitespacesAndNewlines) == wanted, "bad Q2 renderer log reduction")
        }
        try await q2VSREvents()
        print("PASS Q2 GPU energy, Nova peak, linked SR, native FPS isolation and renderer changes at constant surface size")
    }

    static func q2VSREvents() async throws {
        let query = Q2Graphics.vsrQuery(previousPID: 321)
            .replacingOccurrences(of: AndroidGraphicsProbe.processClock, with: "now=1000; start=950.5; born=5000")
        let stub = #"""
        pid=321; app=com.miHoYo.Yuanshen; fmt=135; events="$1"
        logcat() { printf '%s\n' "$events"; }
        """#
        func reduce(_ events: String) async throws -> String {
            try await Subprocess.run(URL(fileURLWithPath: "/bin/bash"),
                ["-c", stub + "\n" + query, "test", events], timeout: 3)
        }
        let hook = "999.500 321 321 I HookFramework(VK): VSREnabledListener::onVSRVulkanEnabled: enabled=135"
        let reset = "999.600 321 321 I HookFramework(VK): updateValues: gVSRValue=0, gMEMCValue=17,"
        for (events, stamp) in [(hook, "999.500"), (hook + "\n" + reset, "-1"),
                                (hook.replacingOccurrences(of: "999.500", with: "949.500"), "0"),
                                (hook.replacingOccurrences(of: "321 321", with: "322 321"), "0")] {
            let raw = try await reduce(events)
            try require(raw.contains("q2_vsr=321:5000:135:\(stamp)") && !raw.contains("q2_render="),
                        "Q2 confused the Vulkan SR listener with GPU MEMC or stale events")
        }
        let mode = "999.621 321 789 D VSRLog : in new QueuePresent, mCurrentTextureMode change from 3 to 1, " +
            "mVSROutputFormat change from: 450 to 135, mCurrentRenderMode:1, target width:2143, target height:974, " +
            "mCurrentWindowSizeTextureMode:1, , disable VSROutputFormat:0, error framebuffer count:0 bInitResolutionSuccess:1"
        let catchEvent = "999.622 321 789 D VSRLog : VSR1SRManager catch resolution state:1"
        let swap = "999.638 321 789 D VSRLog : in getSwapchainImages mBackFramebufferImages size:4, swapChain size:2143x974"
        let update = "999.648 321 789 D VSRLog : in updateFramebuffer, new framebuffer:- replace for old framebuffer:-, " +
            "width:1730 to 2144, height 786 to 974, is BackFrambuffer:0"
        let events = [hook, mode, catchEvent, swap, update, update].joined(separator: "\n")
        let telemetry = #"999.100 321 321 W mdk TelemetryReportWorker.reportTraceEvent(L:231): {"RenderResolution":3}"#
        let full = try await reduce(telemetry + "\n" + events)
        try require(full.contains("q2_resize=2143 974 1730 786 2144 974") && full.contains("q2_quality_time=999.100") && !full.contains("999.100 3") &&
                    !full.contains("framebuffer:"), "mixed game/VSR log lost a size, leaked raw events or dropped quality")
        for inactive in [stub.replacingOccurrences(of: "fmt=135", with: "fmt=0"),
                         stub.replacingOccurrences(of: Q2Graphics.genshin, with: "x.other")] {
            let raw = try await Subprocess.run(URL(fileURLWithPath: "/bin/bash"),
                ["-c", inactive + "\n" + query, "test", telemetry + "\n" + events], timeout: 3)
            try require(raw.isEmpty, "inactive VSR or an unrelated game triggered a VSR log scan")
        }
        for changed in [events + "\n" + reset, events + "\n" + hook.replacingOccurrences(of: "999.500", with: "999.800"),
                        events.replacingOccurrences(of: "321 789 D VSRLog : in update", with: "321 888 D VSRLog : in update"),
                        events.replacingOccurrences(of: "BackFrambuffer:0", with: "BackFrambuffer:1"),
                        events.replacingOccurrences(of: "2143x974", with: "3163x1438"),
                        events.replacingOccurrences(of: "state:1", with: "state:0"),
                        events + "\n" + update.replacingOccurrences(of: "1730", with: "2136")] {
            let raw = try await reduce(changed)
            try require(!raw.contains("q2_resize="), "accepted ambiguous or stale VSR framebuffer")
        }
        print("PASS Q2 VSR 135 activation, framebuffer changes, same-mode reset, renderer thread and quality isolation")
    }

    static func graphicsEnhancementChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        let layer = "ab123 SurfaceView[x.game/.Main](BLAST) 12-28 09:34:00.276#456"
        let buffer = (UInt64(321) << 32) + 4
        let now = Date(timeIntervalSince1970: 123456)
        func dump(_ counter: Int, _ time: Double, on: Bool = true) -> String {
            """
            serial=test
            brand=vivo
            pid=321
            focus=    topResumedActivity=ActivityRecord{abcd u0 x.game/.Main t1 d0}
            current_game_package=x.game
            gamecube_frame_interpolation=\(on ? "1:29:321:48:144" : "0:-1:321:0:0")
            nova_memc_status=\(on ? "1" : "0")
            sdk_game_scene=x.game_321_1
            vivo_rms_active_request_reason=\(on ? "NovaMemcDisplayEnhancegame_memc_start|144" : "gameSdk:x.game|60")
            begin=\(time)
            surface=\(buffer) \(counter) \(layer)
            surface=\(buffer) \(counter) \(layer)
            end=\(time + 0.04)
            """
        }
        func parse(_ text: String, name: String? = nil) -> Probe.Snapshot? {
            Probe.parse(text, serial: "test", package: "x.game", layer: name, chip: "Q2")
        }
        let a = dump(1000, 2000), b = dump(1095, 2002)
        guard let from = parse(a), let to = parse(b, name: layer) else { throw Failed("vivo capture unavailable") }
        try require(from.mode?.source == .displayChip, "Nova request lost its verified Q2 route")
        let value = Reading(value: 144.62, detail: "SurfaceFlinger", layer: layer)
        let ends = (0..<144).map { 1_000_000_000 + Int64($0) * 6_914_673 }
        let frame = Sample(id: 2, seconds: 2, fps: value, fpsRevision: 1, cpu: .disabled,
                           capturedAt: now, batchInfo: FrameBatchInfo(source: "SurfaceFlinger", ends: ends))
        func read(_ sample: Sample?) -> GraphicsEnhancement {
            Probe.report(previous: from, current: to, sample: sample, now: now)
        }
        let report = read(frame)
        try require(report.interpolation == .on && report.nativeFPS == 47.5 && report.interpolatedFPS == 144.62,
                    "independent rates must not come from the configured 48:144 pair")
        try require(Probe.report(previous: nil, current: from, sample: frame).nativeFPS == nil &&
                    read(nil).interpolatedFPS == nil && read(nil).nativeFPS == 47.5,
                    "missing baseline or missing presentation data was fabricated")
        let inactive = dump(1200, 2004, on: false)
        guard let off = parse(inactive), let off2 = parse(dump(1320, 2006, on: false)) else {
            throw Failed("inactive GameCube response")
        }
        let transition = Probe.report(previous: to, current: off, sample: frame, now: now)
        let original = Probe.report(previous: off, current: off2, sample: nil, now: now)
        try require(transition.interpolation == .off && transition.nativeFPS == nil && transition.interpolatedFPS == nil &&
                    original.nativeFPS == 60 && original.interpolatedFPS == nil, "mode change mixed frame counters")
        for reason in ["gameSdk:x.game.alt|60", "gameSdk:x.game|", "Permission denial", "null", ""] {
            let invalid = inactive.replacingOccurrences(of: "gameSdk:x.game|60", with: reason)
            try require(parse(invalid)?.interpolation == .unknown, "unrelated display request interpreted as off")
        }
        guard let changed = parse(b.replacingOccurrences(of: "1:29:321", with: "1:30:321")) else {
            throw Failed("changed interpolation method fixture")
        }
        let betweenModes = Probe.report(previous: from, current: changed, sample: frame, now: now)
        try require(betweenModes.nativeFPS == nil && betweenModes.interpolatedFPS == nil,
                    "different modes with the same nominal ratio shared one baseline")
        for (match, replacement) in [("serial=test", "serial=other"), ("brand=vivo", "brand=other"),
                                     ("pid=321", "pid=321 555"), ("u0 x.game/", "u0 x.game.alt/"),
                                     ("current_game_package=x.game", "current_game_package=x.game.alt"),
                                     ("sdk_game_scene=x.game_321", "sdk_game_scene=x.game_1")] {
            try require(parse(a.replacingOccurrences(of: match, with: replacement)) == nil,
                        "unverified identity: " + match)
        }
        for (match, replacement) in [("1:29:321:48:144", "1:29:444:48:144"), ("48:144", "0:144"),
                                     ("48:144", "48::144"), ("memc_start|144", "memc_start|120"),
                                     ("memc_status=1", "memc_status=0"), ("memc_status=1", "memc_status=null")] {
            guard let bad = parse(b.replacingOccurrences(of: match, with: replacement)) else { continue }
            let unknown = Probe.report(previous: from, current: bad, sample: frame, now: now)
            try require(unknown.interpolation == .unknown && unknown.nativeFPS == nil && unknown.interpolatedFPS == nil,
                        "wrong mode or stale state accepted: " + replacement)
        }
        let ambiguous = b + "\nsurface=\(buffer) 1095 SurfaceView[x.game/.Second]#444"
        try require(parse(ambiguous)?.surface == nil && parse(ambiguous, name: layer)?.surface == to.surface &&
                    parse(b, name: "Other")?.surface == nil &&
                    parse(b.replacingOccurrences(of: String(buffer), with: "1000"))?.surface == nil,
                    "ambiguous or foreign buffer selected")
        for text in [dump(1, 2002), dump(1000, 2002), dump(1095, 2050), dump(1095, 2000.1),
                     b.replacingOccurrences(of: "#456", with: "#457")] {
            guard let snapshot = parse(text) else { throw Failed("counter reset fixture") }
            let result = Probe.report(previous: from, current: snapshot, sample: frame, now: now)
            try require(result.nativeFPS == nil && result.interpolatedFPS == nil, "counter or layer discontinuity")
        }
        var gap = frame, stale = frame, other = frame, lost = frame, repeated = frame, slow = frame
        gap.wirelessGap = true
        stale.capturedAt = now.addingTimeInterval(-4)
        other.fps.layer = "SurfaceView[x.game/.Second]#444"
        lost.batchInfo?.lost = 1
        repeated.delivery = DeliveryInfo(source: "Android", recovered: true)
        slow.fps.value = 48
        var duplicate = frame, staleProcess = frame
        duplicate.batchInfo?.ends[6] = ends[5]
        staleProcess.applicationPID = 123
        for invalid in [gap, stale, other, lost, repeated, slow, duplicate, staleProcess] {
            try require(read(invalid).interpolatedFPS == nil, "unverified output was promoted to post-interpolation FPS")
        }
        // A current Wi-Fi ring head was captured 2.54 s ago but delivered just
        // 0.56 s ago. It is eligible only during the same uninterrupted mode.
        var cached = frame
        cached.capturedAt = now.addingTimeInterval(-2.54)
        cached.receivedAt = now.addingTimeInterval(-0.56)
        cached.delivery = DeliveryInfo(source: "Android 内存缓存", sequence: 22, latency: 0.02)
        guard var beginning = parse(dump(905, 1998)) else { throw Failed("cached baseline") }
        beginning.observe(after: nil, at: now.addingTimeInterval(-4))
        var middle = from, latest = to
        middle.observe(after: beginning, at: now.addingTimeInterval(-2))
        latest.observe(after: middle, at: now)
        func cachedFPS(_ row: Sample) -> Double? {
            Probe.report(previous: middle, current: latest, sample: row, now: now).interpolatedFPS
        }
        try require(cachedFPS(cached) == frame.fps.value, "fresh Wi-Fi head disappeared between pulls")
        var betweenPulls = cached
        betweenPulls.capturedAt = now.addingTimeInterval(-3.02)
        betweenPulls.receivedAt = now.addingTimeInterval(-2.01)
        try require(cachedFPS(betweenPulls) == frame.fps.value, "Wi-Fi pull phase jitter hid the latest sample")
        // Short Q4 ring head with two longer frame intervals. The chart omits
        // the raw intervals, so the panel must validate the matching original.
        var short = cached
        var intervals = Array(repeating: Int64(8_303_000), count: 26)
        intervals[4] *= 2
        intervals[17] *= 2
        var end: Int64 = 1_000_000_000
        short.batchInfo = FrameBatchInfo(source: "SurfaceFlinger", ends: intervals.map { end += $0; return end })
        short.frameIntervalsNS = intervals
        short.fps.value = Double(intervals.count) * 1e9 / Double(end - 1_000_000_000)
        try require(cachedFPS(short) == short.fps.value, "confirmed short high-rate window was hidden")
        var corrupt = short, unmatched = short, partial = short, tooBrief = short
        corrupt.frameIntervalsNS?[5] += 1
        corrupt.frameIntervalsNS?[6] -= 1
        unmatched.fps.value = 120
        partial.frameIntervalsNS = nil
        tooBrief.frameIntervalsNS = Array(repeating: 6_914_673, count: 26)
        tooBrief.batchInfo?.ends = Array(ends.prefix(26))
        tooBrief.fps.value = 1e9 / 6_914_673
        var directShort = short, recoveredShort = short, brokenShort = short
        directShort.delivery = DeliveryInfo(source: "ADB")
        directShort.capturedAt = now
        recoveredShort.delivery?.recovered = true
        brokenShort.batchInfo?.breakAt(12)
        for rejected in [corrupt, unmatched, partial, tooBrief, directShort, recoveredShort, brokenShort] {
            try require(cachedFPS(rejected) == nil, "incomplete or unverified short window displayed")
        }
        print("PASS short Android ring heads with verified presentation timestamps and original FPS")
        var direct = cached, expired = cached, idle = cached, backlog = cached, replay = cached, missing = cached
        var late = cached, undated = cached
        direct.delivery = DeliveryInfo(source: "ADB")
        expired.capturedAt = now.addingTimeInterval(-3.3)
        expired.receivedAt = now.addingTimeInterval(-1.5)
        idle.receivedAt = now.addingTimeInterval(-2.3)
        late.receivedAt = now.addingTimeInterval(-0.1)
        undated.receivedAt = nil
        backlog.delivery?.buffered = 1
        replay.delivery?.recovered = true
        missing.delivery?.missing = 1
        for invalid in [direct, expired, idle, late, undated, backlog, replay, missing] {
            try require(cachedFPS(invalid) == nil, "stale, direct or recovered FPS received cached-head grace")
        }
        middle.observe(after: parse(dump(905, 1998, on: false)), at: now.addingTimeInterval(-2))
        latest.observe(after: middle, at: now)
        try require(cachedFPS(cached) == nil && cachedFPS(frame) == frame.fps.value,
                    "used a cached presentation from before the new mode was observed")
        print("PASS live Android cache timing, replay rejection and mode boundaries")
        let command = Probe.command(package: "x.game")
        try require(!command.contains("--latency") && !command.contains("settings put") &&
                    !command.contains("setprop") && !command.contains("perfetto"),
                    "diagnostic probe competes with capture or changes device state")
        print("PASS iQOO interpolation, independent frame rates, identity and stale data guards")
    }

    /// The fixture knows only synthetic screen pixels and game metadata.
    /// The production Mac code must derive the dimensions itself.
    static func graphicsSessionChecks(_ adb: ADB) async throws {
        let honor = TestDevice(id: "serial2", state: "device", model: "荣耀WIN RT", transport: "USB",
                               hardwareSerial: "serial2", modelCode: "AAK-AN00", transportID: 2, manufacturer: "HONOR")
        let foreground = Monitor(device: honor, adb: adb, ios: nil, catalog: nil)
        try require(foreground.graphicsProbe?.target.preview == true && foreground.package.isEmpty &&
                    !AndroidGraphicsProbe.supports(honor) && !foreground.hasRecording,
                    "Honor automatic preview missing or assigned an unverified enhancement profile")
        let device = TestDevice(id: "serial2", state: "device", model: "iQOO 16", transport: "USB",
                                hardwareSerial: "serial2", modelCode: "V2606A", transportID: 2, manufacturer: "vivo")
        let monitor = Monitor(device: device, adb: adb, ios: nil, catalog: nil)
        guard let empty = monitor.graphicsProbe?.target, empty.preview && empty.package.isEmpty else {
            throw Failed("missing automatic foreground preview")
        }
        let status = AndroidGraphicsProbe.Snapshot(pid: 321, interpolation: .on, superResolution: .high,
            mode: .init(method: 3, request: 120, source: .displayChip), surface: nil, time: 22)
        let revision = monitor.sampleRevision
        monitor.observeGraphics(status, after: nil, for: empty)
        try require(monitor.graphicsReading?.source == .displayChip && monitor.graphicsReading?.nativeFPS == nil &&
                    monitor.sampleRevision == revision && !monitor.hasRecording && monitor.package.isEmpty,
                    "preview modified an app selection, recording or frame baseline")
        monitor.package = "org.test.app"
        monitor.observeGraphics(status, after: nil, for: empty)
        try require(monitor.graphicsReading == nil, "foreground state crossed an explicit app selection")
        guard let selected = monitor.graphicsProbe?.target, selected.preview else { throw Failed("selected preview") }
        monitor.onArchive = { _ in }
        monitor.start()
        defer { monitor.stop() }
        monitor.observeGraphics(status, after: nil, for: selected)
        try require(monitor.graphicsReading == nil && monitor.graphicsProbe?.target.preview == false,
                    "a late preview was mistaken for live capture data")
        for _ in 0..<80 where !monitor.hasRecording { try await Task.sleep(for: .milliseconds(50)) }
        guard monitor.hasRecording, let target = monitor.graphicsProbe?.target else { throw Failed("missing graphics session") }
        let layer = target.layer ?? "SurfaceView[org.test.app/Main]#12"
        func snapshot(_ i: Int) -> AndroidGraphicsProbe.Snapshot {
            .init(pid: 321, interpolation: .on, superResolution: .high,
                  mode: .init(method: 3, request: 120, source: .displayChip),
                  surface: .init(name: layer, frame: UInt64(i * 120)), time: Double(i * 2))
        }
        let before = monitor.sampleRevision
        monitor.observeGraphics(snapshot(2), after: snapshot(1), for: target)
        let live = monitor.graphicsReading
        monitor.stop()
        try require(live?.nativeFPS == 60 && live?.source == .displayChip && live?.superResolution == .high &&
                    monitor.graphicsReading == live && monitor.graphicsProbe == nil && monitor.sampleRevision == before,
                    "stop discarded the display reading, continued probing or changed statistics")
        monitor.start()
        guard let fresh = monitor.graphicsProbe?.target else { throw Failed("missing next graphics session") }
        monitor.observeGraphics(snapshot(2), after: snapshot(1), for: target)
        try require(fresh.record != target.record && monitor.graphicsReading == nil, "last session leaked into a new recording")
        monitor.observeGraphics(snapshot(2), after: snapshot(1), for: fresh)
        monitor.observeGraphics(nil, after: snapshot(2), for: fresh)
        try require(monitor.graphicsReading == nil, "failed probe retained a previous value")
        monitor.resetRecording()
        monitor.observeGraphics(snapshot(3), after: snapshot(2), for: fresh)
        try require(monitor.graphicsReading == nil, "late probe crossed the reset boundary")
        monitor.stop()
        monitor.package = "org.other.app"
        try require(monitor.graphicsReading == nil, "graphics state crossed applications")
        print("PASS Android graphics stop, failed reads, reset and recording isolation")
    }

    /// Sanitized Q3 and Q4 GameCube responses. A preset can stay unchanged
    /// while the live request and measured rate change.
    static func dynamicEnhancementChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        var phone = TestDevice(id: "usb", state: "device", model: "iQOO 15 Ultra",
                               manufacturer: "vivo", displayICVersion: "iQOO0301_DPIC1.0_Q3.0")
        try require(Probe.chipName(for: phone) == "Q3", "display chip version")
        phone.displayICVersion = "not-iQOO0301_DPIC1.0_Q3.0"
        try require(Probe.chipName(for: phone) == nil, "guessed an IC from ambiguous metadata")
        phone.displayICVersion = nil
        phone.modelCode = "V2408A"
        try require(Probe.chipName(for: phone) == nil, "mismatched name and model ID")
        phone.model = "iQOO 13"
        try require(Probe.chipName(for: phone) == "Q2", "verified Q2 variant")
        phone.manufacturer = "other"
        try require(Probe.chipName(for: phone) == nil, "unrelated vendor accepted")

        let layer = "ab23 SurfaceView[x.game_demo/.Main](BLAST)#10"
        let now = Date(timeIntervalSince1970: 9898)
        func data(_ index: Int, sr: Int, hz: Int, preset: String = "72:144") -> String {
            let on = hz > 60
            return """
            serial=test
            brand=vivo
            pid=321
            focus=topResumedActivity=ActivityRecord{bc u0 x.game_demo/.Main t1 d0}
            current_game_package=x.game_demo
            sdk_game_scene=x.game_demo_321_1
            gamecube_frame_interpolation=\(on ? "1:3:321:" + preset : "0:-1:321:0:0")
            nova_memc_status=\(on ? 1 : 0)
            vivo_rms_active_request_reason=\(on ? "PicassoUsecaseController-picasso_memc_on" : "gameSdk:x.game_demo")|\(hz)
            gpu_memc_frame_rate=x.game_demo_0_321_0_-1_-1_-1
            gpu_memc_switch_to_ic_memc=null
            gamecube_super_resolution=\(sr):321
            vivo_sr_status=\(sr == 0 ? 0 : 2)
            gamecube_frame_interpolation_for_sr=0:-1:0:0:0
            vsr_value_from_gamecube=0
            begin=\(100 + index * 2)
            surface=\(UInt64(321) << 32) \(1200 + index * 120) \(layer)
            surface=\(UInt64(321) << 32) \(3200 + index * 120) xy55 SurfaceView[x.game_demo/.Main](BLAST)#94
            end=\(100 + index * 2).04
            """
        }
        func parse(_ text: String, chip: String? = "Q3") throws -> Probe.Snapshot {
            guard let value = Probe.parse(text, serial: "test", package: "x.game_demo", layer: layer, chip: chip) else {
                throw Failed("GameCube sample rejected")
            }
            return value
        }
        func sample(_ fps: Double) -> Sample {
            let ends = (0..<Int(fps)).map { Int64(1e9 + Double($0) * 1e9 / fps) }
            return Sample(id: 4, seconds: 8, fps: Reading(value: fps, detail: "", layer: layer),
                          fpsRevision: 0, cpu: .disabled, capturedAt: now,
                          batchInfo: FrameBatchInfo(source: "SurfaceFlinger", ends: ends))
        }
        let pairs: [(Int, GraphicsEnhancement.Resolution, Int, Double)] = [
            (0, .off, 60, 60.2), (1, .high, 60, 60.2), (2, .extreme, 60, 60.2),
            (0, .off, 144, 143.25), (1, .high, 120, 117.8), (2, .extreme, 120, 118.65)
        ]
        for (sr, level, hz, fps) in pairs {
            let first = try parse(data(0, sr: sr, hz: hz))
            let end = try parse(data(1, sr: sr, hz: hz))
            let result = Probe.report(previous: first, current: end, sample: sample(fps), now: now)
            try require(result.superResolution == level && result.nativeFPS == 60,
                        "wrong SR level or game counter for \(level)")
            if hz == 60 {
                try require(result.interpolation == .off && result.interpolatedFPS == nil &&
                            result.source == .unknown && result.measuredRatio == nil,
                            "SR or a chip identity incorrectly enabled interpolation")
            } else {
                try require(result.interpolation == .on && result.source == .displayChip &&
                            result.interpolatedFPS == fps && result.measuredRatio == fps / 60,
                            "Q3 dynamic output replaced by preset or a fixed multiple")
            }
        }
        let raw = data(0, sr: 0, hz: 144)
        let first = try parse(raw)
        let next = try parse(data(1, sr: 2, hz: 120))
        let switched = Probe.report(previous: first, current: next, sample: sample(143.25), now: now)
        try require(switched.interpolatedFPS == nil && switched.nativeFPS == nil,
                    "used the previous output across a 144 to 120 request change")
        let settled = try parse(data(2, sr: 2, hz: 120))
        let oldRate = Probe.report(previous: next, current: settled, sample: sample(143.25), now: now)
        let variable = Probe.report(previous: next, current: settled, sample: sample(92.7), now: now)
        try require(oldRate.interpolatedFPS == nil && variable.interpolatedFPS == 92.7,
                    "live ceiling ignored or non-integer ratio rejected")
        let missingChip = try parse(raw, chip: nil)
        let wrongGPU = try parse(raw.replacingOccurrences(of: "_0_321_0_", with: "_0_444_0_"))
        let conflict = try parse(raw.replacingOccurrences(of: "_0_321_0_-1_-1_-1", with: "_0_321_1_60_120_1"))
        let switching = try parse(raw.replacingOccurrences(of: "_ic_memc=null", with: "_ic_memc=1"))
        for snapshot in [missingChip, wrongGPU, conflict, switching] {
            try require(snapshot.mode?.source == .unknown, "guessed the active path from conflicting or partial data")
        }
        let original = data(0, sr: 0, hz: 60)
        let initial = try parse(original.replacingOccurrences(of: "resolution=0:321", with: "resolution=0:0")
            .replacingOccurrences(of: "vivo_sr_status=0", with: "")
            .replacingOccurrences(of: "x.game_demo_0_321_0_-1_-1_-1", with: "null"))
        try require(initial.interpolation == .off && initial.superResolution == .off,
                    "Q3 defaults before enabling either feature")
        let staleSR = try parse(data(0, sr: 1, hz: 120).replacingOccurrences(of: "resolution=1:321", with: "resolution=1:222"))
        let invalidSR = try parse(data(0, sr: 3, hz: 120))
        let unexpected = try parse(data(0, sr: 1, hz: 120).replacingOccurrences(of: "sr_status=2", with: "sr_status=1"))
        let legacy = original.replacingOccurrences(of: "sr_status=0", with: "sr_status=1")
        let malformed = try parse(legacy.replacingOccurrences(of: "resolution=0:", with: "resolution=bad:"), chip: "Q2")
        let contradictory = try parse(legacy, chip: "Q2")
        for value in [staleSR, invalidSR, unexpected, malformed, contradictory] {
            try require(value.superResolution == .unknown, "stale, unsupported or conflicting SR state accepted")
        }

        // iQOO 16 shipped the Q4 marker and a 60:120 preset. The running game
        // reported VNSS level 1 with status 2 and a separate, idle GPU record.
        var iqoo16 = TestDevice(id: "wifi", state: "device", model: "iQOO 16", transport: "Wi-Fi",
                                modelCode: "V2606A", manufacturer: "vivo", displayICVersion: "iQOO0301_DPIC1.0_Q4.0")
        let chip = Probe.chipName(for: iqoo16)
        try require(chip == "Q4", "Q4 display IC version")
        iqoo16.displayICVersion = nil
        try require(Probe.chipName(for: iqoo16) == chip, "iQOO 16 retail fallback")
        iqoo16.model = "iQOO 16 Pro"
        try require(Probe.chipName(for: iqoo16) == nil, "unverified Q4 model fallback")
        let dual = data(0, sr: 1, hz: 120, preset: "60:120")
        let q4First = try parse(dual, chip: chip)
        let q4Next = try parse(data(1, sr: 1, hz: 120, preset: "60:120"), chip: chip)
        let measured = sample(115.456)
        let q4Report = Probe.report(previous: q4First, current: q4Next, sample: measured, now: now)
        let q4Preview = Probe.parse(dual, serial: "test", package: "", layer: nil, chip: chip, preview: true)
        try require(q4Preview?.mode?.source == .displayChip && q4Preview?.surface == nil &&
                    q4Preview?.superResolution == .high &&
                    q4Report.interpolationMethod(chip: chip).value == "独显 Q4",
                    "preview lost a verified Q4 route or started sampling frames")
        try require(q4Report.interpolation == .on && q4Report.source == .displayChip && q4Report.superResolution == .high &&
                    q4Report.superResolutionMethod.value == "未知" &&
                    q4Report.nativeFPS == 60 && q4Report.interpolatedFPS == measured.fps.value,
                    "Q4 simultaneous interpolation and SR lost their labels or replaced measured FPS")
        let pending = try parse(dual.replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0"), chip: chip)
        let stale = try parse(dual.replacingOccurrences(of: "resolution=1:321", with: "resolution=1:456"), chip: chip)
        for state in [pending, stale] {
            try require(state.superResolution == .unknown && state.mode?.source == .displayChip,
                        "Q4 selected but inactive or stale SR setting was treated as running")
        }
        let conflicted = try parse(dual.replacingOccurrences(of: "_ic_memc=null", with: "_ic_memc=1"), chip: chip)
        let unsupported = try parse(dual, chip: "Q99")
        try require(conflicted.mode?.source == .unknown && conflicted.superResolution == .high &&
                    unsupported.mode?.source == .unknown && unsupported.superResolution == .unknown,
                    "Q4 route inferred from hardware alone or unknown protocol accepted")
        let q4Off = try parse(original, chip: chip)
        let q4SR = try parse(data(0, sr: 2, hz: 60), chip: chip)
        try require(q4Off.superResolution == .off && q4Off.interpolation == .off &&
                    q4SR.superResolution == .extreme && q4SR.interpolation == .off,
                    "Q4 enabled interpolation from an independent SR level")
        print("PASS iQOO 16 Q4 and Q3 Picasso levels, independent status and active PID checks")

        // Synthetic iQOO GPU path, separate from OnePlus OFRC.
        let gpu = data(0, sr: 0, hz: 120)
            .replacingOccurrences(of: "PicassoUsecaseController-picasso_memc_on", with: "gpu_memc_on")
            .replacingOccurrences(of: "nova_memc_status=1", with: "nova_memc_status=0")
            .replacingOccurrences(of: "_0_321_0_-1_-1_-1", with: "_0_321_1_60_120_1")
        let explicit = try parse(gpu)
        let alternate = Probe.status(previous: nil, current: explicit).interpolationMethod(chip: "Q4")
        try require(explicit.mode?.source == .gpu && alternate.active && alternate.value == "GPU 插帧",
                    "a detected IC overrode an explicit GPU request")
        for start in [explicit, conflict, switching, missingChip] {
            guard let base = start.surface, let time = start.time else { throw Failed("missing layer counter") }
            let end = Probe.Snapshot(pid: start.pid, interpolation: start.interpolation, superResolution: start.superResolution,
                                     mode: start.mode, surface: .init(name: base.name, frame: base.frame + 240), time: time + 2)
            let result = Probe.report(previous: start, current: end, sample: sample(120), now: now)
            try require(end.submissionRate(after: start) != nil && result.source == start.mode?.source &&
                        result.nativeFPS == nil && result.interpolatedFPS == nil,
                        "a potentially mixed frame queue was treated as native rendering")
        }
        for (match, replacement) in [("_0_321_1_", "_0_999_1_"), ("60_120_1", "60_120_"),
                                     ("60_120_1", "60_144_1"), ("60_120_1", "60_120_1_2"),
                                     ("gpu_memc_on", "not_gpu_memc_on"), ("_ic_memc=null", "_ic_memc=1"),
                                     ("nova_memc_status=0", "nova_memc_status=1")] {
            let invalid = try parse(gpu.replacingOccurrences(of: match, with: replacement))
            try require(invalid.interpolation == .unknown && invalid.mode == nil, "unverified GPU state accepted")
        }
        let incomplete = try parse(original.replacingOccurrences(of: "_0_321_0_-1_-1_-1", with: "_0_321_1_"))
        try require(incomplete.interpolation == .unknown, "malformed GPU state treated as idle")
        print("PASS iQOO display IC, independent SR settings, multiple layers and variable frame ratios")
        print("PASS synthetic GPU request, process, transition and conflicting signal guards")
    }
}
