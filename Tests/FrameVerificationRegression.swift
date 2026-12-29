import Foundation

extension Regression {
    static func verificationChecks() async throws {
        try graphicsEnhancementChecks()
        try dynamicEnhancementChecks()
        try await statusQueryChecks()
        try await vendorEnhancementChecks()
        try q4SwitchChecks()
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
        try onePlusChecks()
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
    static func statusQueryChecks() async throws {
        typealias Probe = AndroidGraphicsProbe
        for preview in [true, false] {
            let game = preview ? "" : "com.miHoYo.Yuanshen"
            let queries = ["Q2", "Q3", "Q4", "D2"].map { Probe.command(package: game, preview: preview, chip: $0) } +
                [Probe.command(package: game, onePlus: true, preview: preview),
                 Probe.command(package: game, preview: preview, honor: true)]
            for query in queries {
                for key in ["geometry=", "surface=", "sourceCrop", "displayFrame", "renderSize", "swapChain",
                            "VNSSWrapper", "updateFramebuffer", "MEMCManagerVk", "OSR3DA", "IC_LOG", "Rx0:", "Tx0:",
                            "--latency", "perfetto", "settings put", "setprop"] {
                    try require(!query.contains(key), "status probe still requests " + key)
                }
                _ = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"), ["-n", "-c", query], timeout: 3)
            }
        }
        let game = "com.tencent.tmgp.sgame"
        let name = "37d4f31 SurfaceView[\(game)/.Main](BLAST)#1264"
        let id = (UInt64(321) << 32) + 44
        let tree = """
          Layer [1264] \(name)
            visible reason= buffer=\(id) frame=406804 contentDirty
        """
        let stub = #"""
        data=$1; game=$2
        getprop() {
          case "$1" in
            ro.serialno) echo test ;;
            ro.product.manufacturer) echo HONOR ;;
            ro.product.model) echo AAK-AN00 ;;
            ro.build.version.release) echo 17 ;;
            sys.aps.game.pkgname) echo "$game" ;;
          esac
        }
        pidof() { if [ "$1" = AGPService ]; then echo 55; else echo 321; fi; }
        dumpsys() {
          case "$3" in
            activity) echo "topResumedActivity=ActivityRecord{ab u0 $game/.Main}" ;;
            SurfaceFlinger) printf '%s\n' "$data" ;;
          esac
        }
        logcat() {
          echo "198.123 55 4 D AGPService: SolutionManager-doFrameDecision: pkg $game, GameMode 2, superRender 0, superFrame 2, iris 0, addFrameIndex: 9, targetFps: 165"
          echo "198.123 55 4 D AGPService: AddFrameController: SolutionName: 0, enable is 0"
          echo "198.124 55 4 D AGPService: AddFrameController: enableMode is: 0"
        }
        """#
        func read(_ dump: String, preview: Bool = true) async throws -> GraphicsEnhancement? {
            let pick = preview ? "" : game
            let command = Probe.command(package: pick, preview: preview, honor: true)
                .replacingOccurrences(of: Probe.processClock, with: "now=200; start=100; born=300")
            let text = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + command, "test", dump, game], timeout: 3)
            try require(!text.contains("406804"), "status read exported a frame counter")
            return Probe.parse(text, serial: "test", package: pick, layer: preview ? nil : name, preview: preview)?.state
        }
        let auto = try await read(tree + "\n" + tree)
        let live = try await read(tree, preview: false)
        try require(auto == .init(interpolation: .on, superResolution: .unknown) && live == auto,
                    "visible game layer required dimensions or changed across capture")
        for invalid in ["", tree.replacingOccurrences(of: String(id), with: "999"),
                        tree.replacingOccurrences(of: "visible reason", with: "invisible reason"),
                        tree.replacingOccurrences(of: game, with: game + ".other"),
                        tree + "\n  nameFlags={SurfaceView | PicassoMvd | BLASTLayer}",
                        tree + "\n" + tree.replacingOccurrences(of: "#1264", with: "#1265")] {
            let result = try await read(invalid)
            try require(result == nil, "unowned, hidden or ambiguous game layer accepted")
        }
        print("PASS status-only probes, visible layer ownership and no geometry, FPS or automatic traces")
    }

    static func onePlusChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        let app = "x.game"
        let base = "abc SurfaceView[x.game/.Main]"
        let layer = base + "(BLAST)#482"
        let device = TestDevice(id: "usb", state: "device", model: "一加 15", modelCode: "PLK110", manufacturer: "OnePlus")
        try require(Probe.supports(device) && Probe.chipName(for: device) == nil, "OnePlus incorrectly treated as a display IC")
        func dump(on: Bool = true) -> String {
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
            assistant=766
            appLayer=\(UInt64(321) << 32) game \(layer)
            """
        }
        func parse(_ raw: String) -> Probe.Snapshot? {
            Probe.parse(raw, serial: "test", package: app, layer: layer, onePlus: true)
        }
        try require(parse(dump())?.state == .init(interpolation: .on, superResolution: .unknown) &&
                    parse(dump(on: false))?.state.interpolation == .off, "OnePlus switch detection")
        let unbound = dump().split(separator: "\n").filter { !$0.hasPrefix("appLayer=") }.joined(separator: "\n")
        try require(Probe.parse(unbound, serial: "test", package: "", layer: nil, onePlus: true, preview: true)?.state.interpolation == .on &&
                    Probe.parse(unbound, serial: "test", package: "x.other", layer: nil, onePlus: true, preview: true) == nil &&
                    parse(unbound) == nil && Probe.parse(dump(), serial: "test", package: "", layer: nil, onePlus: true) == nil,
                    "OnePlus preview bypassed a selected game or weakened live layer checks")
        for (a, b) in [("PLK110", "other"), ("FrontApp=x.game", "FrontApp=x.game.alt"), ("Running=true", "Running=false"),
                       ("GameName=x.game", "GameName=y.game"), ("mCurPolicy=3", "mCurPolicy=1"), ("120=[3]", "120=[]"),
                       ("60=[]", "60=[3]"), ("120=[3]", "120=[30]"), ("Sequence=36", "Sequence=bad"),
                       ("pid=321", "pid=123"), ("#482", "#483"), ("brand=OnePlus", "brand=vivo")] {
            try require(parse(dump().replacingOccurrences(of: a, with: b))?.state.interpolation != .on, "unverified OnePlus owner/policy: " + a)
        }
    }

    static func q4SwitchChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        let game = "com.miHoYo.Yuanshen", name = "aa SurfaceView[com.miHoYo.Yuanshen/.Main](BLAST)#44"
        let phone = TestDevice(id: "usb", state: "device", model: "iQOO 16", hardwareSerial: "test",
                               modelCode: "V2606A", transportID: 3, manufacturer: "vivo")
        let target = Probe.Target(device: phone, package: game, layer: nil, record: UUID(), revision: 1, preview: true)
        func state(_ variant: (String, String)? = nil, picasso: Bool = false,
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
            appLayer=\(UInt64(321) << 32) \(picasso ? "color" : "game") \(picasso ? color : name)
            """
            if let variant { input = input.replacingOccurrences(of: variant.0, with: variant.1) }
            guard let snap = Probe.parse(input, serial: "test", package: preview ? "" : game, layer: preview ? nil : name,
                                         chip: "Q4", preview: preview) else {
                throw Failed("Q4 controller parser")
            }
            return snap
        }
        let first = try state(), dual = try state(picasso: true)
        let preview = try state(preview: true), dualPreview = try state(picasso: true, preview: true)
        try require(first.state == .init(interpolation: .on, superResolution: .off) &&
                    dual.state == .init(interpolation: .on, superResolution: .on) &&
                    first.state == preview.state && dual.state == dualPreview.state, "Q4 GPU and Picasso switches")
        for variant in [("GPU_MEMC|120", "GPU_MEMC|144"), ("_0_321_1_", "_0_555_1_"),
                        ("_ic_memc=null", "_ic_memc=1"), ("vivo_sr_status=0", "vivo_sr_status=2"),
                        ("nova_memc_status=0", "nova_memc_status=1"), ("_1_60_120_120", "_0_-1_-1_-1"),
                        (" game ", " color ")] {
            let conflicting = try state(variant)
            try require(conflicting.state.interpolation == .unknown &&
                        conflicting.needsConfirmation(after: first, for: target), "conflicting Q4 GPU state accepted")
        }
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
                appLayer=\(owner) game \(surface)
                \(state)
                """, serial: "test", package: king, layer: surface)
        }
        try require(magic(on)?.state == .init(interpolation: .on, superResolution: .unknown) &&
                    magic(off)?.state.interpolation == .off &&
                    magic(on.replacingOccurrences(of: "321", with: "488")) == nil, "Honor status and identity")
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
        func onePlus(_ line: String, active: Bool = true, policyOverride: String? = nil) -> GraphicsEnhancement? {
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
                Sequence=64
                mCurPolicy=\(policy)
                CurPolicy=\(policy)
                PloliciesByRate=\(active ? "{0=[], 60=[], 120=[], 185=[3]}" : "{0=[], 60=[1], 120=[], 185=[]}")
                assistant=77
                appLayer=\(owner) game \(layer)
                \(line)
                """, serial: "test", package: game, layer: nil, onePlus: true, preview: true)?.state
        }
        try require(high == steady && high == "osr=321 1" &&
                    onePlus(high) == .init(interpolation: .on, superResolution: .on) &&
                    onePlus(high, active: false) == .init(interpolation: .off, superResolution: .on) &&
                    onePlus(high, policyOverride: "unknown") == .init(interpolation: .unknown, superResolution: .on) &&
                    onePlus(disabled)?.superResolution == .off && onePlus("osr=322 1")?.superResolution == .unknown,
                    "OnePlus SR depended on MEMC, dimensions or another PID")
        for (code, flags) in [("[230]", "[1, 1, 1, 3,"), ("[130]", "[1, 0, 0, 3,")] {
            let line = try await query(logs.replacingOccurrences(of: "[110]", with: code)
                .replacingOccurrences(of: "[193, 0, 1, 1,", with: flags)
                .replacingOccurrences(of: "[2354, 1080]", with: "[2772, 1272]"))
            try require(onePlus(line)?.superResolution == .on, "OnePlus super resolution variant")
        }
        for (old, new) in [("321 ", "444 "), ("[110]", "[0]"), (game, "x.other"),
                           ("[193,", "[194,"), ("19", "05")] {
            let line = try await query(logs.replacingOccurrences(of: old, with: new))
            try require(onePlus(line)?.superResolution == .unknown, "stale or unsupported ColorX tuple accepted")
        }
        print("PASS OnePlus 16 ColorX on/off with independent MEMC")
    }

    static func q2GraphicsChecks() async throws {
        typealias Probe = AndroidGraphicsProbe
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
        func parse(_ settings: String, common: String? = nil, game: String = "x.game_demo") throws -> Probe.Snapshot {
            let actual = ((common ?? base) + "\n" + settings).replacingOccurrences(of: "x.game_demo", with: game)
            guard let snap = Probe.parse(actual, serial: "test", package: game, layer: nil, chip: "Q2") else {
                throw Failed("missing Q2 status")
            }
            return snap
        }
        let initial = try parse(eco), direct = try parse(peak), stopped = try parse(off)
        try require(initial.state == .init(interpolation: .on, superResolution: .off) && initial.state == direct.state &&
                    stopped.state == .init(interpolation: .off, superResolution: .off), "Q2 MEMC presets")
        let srHigh = base.replacingOccurrences(of: "q2_sr=0", with: "q2_sr=1\nq2_format=646")
            .replacingOccurrences(of: "vivo_sr_status=0", with: "vivo_sr_status=2")
        let srExtreme = base.replacingOccurrences(of: "q2_sr=0", with: "q2_sr=2\nq2_format=450")
            .replacingOccurrences(of: "0:3:321:0:0", with: "1:3:321:30:60")
        let srLinked = eco.replacingOccurrences(of: "_2_30_60_120", with: "_3_30_60_120")
        let overridden = srLinked.replacingOccurrences(of: "preset=4", with: "preset=3")
            .replacingOccurrences(of: "1:3:321:30:60", with: "1:3:321:72:144")
        let peakHigh = srHigh.replacingOccurrences(of: "q2_format=646", with: "q2_format=135")
            .replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0")
        let game = "com.miHoYo.Yuanshen"
        let steady = try parse(peak, common: peakHigh, game: game)
        let conflict = try parse(peak, common: peakHigh + "\nq2_vsr_conflict=1", game: game)
        try require(steady.state == .init(interpolation: .on, superResolution: .on) &&
                    conflict.state == .init(interpolation: .on, superResolution: .unknown), "Q2 VSR conflict changed MEMC")
        let device = TestDevice(id: "Q2", state: "device", model: "iQOO 13", modelCode: "V2408A", manufacturer: "vivo")
        var target = Probe.Target(device: device, package: game, layer: nil, record: UUID(),
                                  revision: 0, preview: true)
        let mixed = try parse(peak, common: peakHigh.replacingOccurrences(of: "q2_format=135", with: "q2_format=0"),
                              game: game)
        try require(mixed.needsConfirmation(after: steady, for: target) &&
                    !mixed.needsConfirmation(after: mixed, for: target), "Q2 preview transition retry was not bounded")
        target.preview = false
        try require(!mixed.needsConfirmation(after: steady, for: target), "Q2 recording repeated a preview check")
        for (setting, common) in [(eco, peakHigh), (off, peakHigh),
                                  (peak, peakHigh.replacingOccurrences(of: "q2_format=135", with: "q2_format=0")),
                                  (peak, peakHigh.replacingOccurrences(of: "q2_sr=1", with: "q2_sr=0")),
                                  (peak, peakHigh.replacingOccurrences(of: "0:3:321:0:0", with: "0:3:322:0:0")),
                                  (peak.replacingOccurrences(of: "start|144", with: "start|120"), peakHigh)] {
            let wrong = try parse(setting, common: common)
            try require(wrong.state.superResolution == .unknown, "Q2 VSR 135 on a stale or unrelated request")
        }
        for (setting, common) in [(eco, srHigh), (peak, srHigh), (overridden, srExtreme), (srLinked, srExtreme)] {
            let dual = try parse(setting, common: common)
            try require(dual.state == .init(interpolation: .on, superResolution: .on), "Q2 linked or independent SR")
        }
        for (from, to) in [("1:3:321:", "1:3:322:"), ("30:60", "30:90"), ("q2_format=450", "q2_format=0"),
                           ("q2_format=450", "q2_format=135"), ("q2_format=450", "q2_format=646"),
                           ("q2_sr=2", "q2_sr=0"), ("vivo_sr_status=0", "vivo_sr_status=2")] {
            let bad = try parse(overridden, common: srExtreme.replacingOccurrences(of: from, with: to))
            try require(bad.state.superResolution == .unknown, "accepted a stale or conflicting Q2 SR signal")
        }
        for value in [srHigh.replacingOccurrences(of: "q2_format=646", with: ""),
                      srHigh.replacingOccurrences(of: "q2_format=646", with: "q2_format=450"),
                      srHigh.replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0"),
                      base + "\nq2_format=135"] {
            let pending = try parse(eco, common: value)
            try require(pending.state.superResolution == .unknown, "Q2 saved SR preference was shown as a live measurement")
        }
        for (from, to) in [("_2_30_60_120", "_2_30_60_144"), ("_0_321_", "_0_322_"), ("preset=4", "preset=3"),
                           ("0_0_0_0_0", "1_0_0_0_0"), ("nova_memc_status=0", "nova_memc_status=1")] {
            let bad = try parse(eco.replacingOccurrences(of: from, with: to))
            try require(bad.state.interpolation == .unknown, "accepted conflicting Q2 GPU evidence")
        }
        let picks = #"""
        key_frame_interpolation_ecosystem=[{"pkg":"x.game_demo.other","switchState":3},{"pkg":"x.game_demo","switchState":4}]
        key_super_resolution_ecosystem=[{"pkg":"x.game_demo","switchState":0}]
        """#
        let filter = Q2Graphics.settingsFilter(keys: "^current_game_package=")
        let filtered = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
            ["-c", "app=x.game_demo; printf '%s\\n' \"$1\" | " + filter, "test", picks], timeout: 3)
        try require(filtered.split(whereSeparator: \.isNewline) == ["q2_preset=4", "q2_sr=0"],
                    "Q2 leaked preferences of other games or lost the current game")
        let reducer = Q2Graphics.stateCommand.replacingOccurrences(of: Probe.processClock, with: "now=1000; start=950.5; born=5000")
        let stub = #"""
        pid=321; app=com.miHoYo.Yuanshen; events="$1"
        getprop() { echo 135; }
        logcat() { printf '%s\n' "$events"; }
        """#
        let prefix = "999.1 321 32 I HookFramework(VK): VSREnabledListener::onVSRVulkanEnabled: enabled="
        for (event, conflict) in [(prefix + "135", false), (prefix + "0", true),
                                  (prefix.replacingOccurrences(of: "321", with: "322") + "0", false),
                                  (prefix.replacingOccurrences(of: "999.1", with: "930") + "0", false),
                                  (prefix + "0\n" + prefix + "135", false)] {
            let raw = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + reducer, "test", event], timeout: 3)
            try require(raw.contains("q2_format=135") && raw.contains("q2_vsr_conflict=1") == conflict,
                        "Q2 conflicting activation or wrong process")
        }
        print("PASS Q2 GPU, Nova, linked SR, PID, format and independent switch checks")
    }

    static func graphicsEnhancementChecks() throws {
        typealias Probe = AndroidGraphicsProbe
        func dump(on: Bool = true) -> String {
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
            """
        }
        func parse(_ text: String) -> GraphicsEnhancement? {
            Probe.parse(text, serial: "test", package: "x.game", layer: nil, chip: "Q2")?.state
        }
        let a = dump(), inactive = dump(on: false)
        try require(parse(a)?.interpolation == .on && parse(inactive)?.interpolation == .off, "Nova switch")
        for reason in ["gameSdk:x.game.alt|60", "gameSdk:x.game|", "Permission denial", "null", ""] {
            let invalid = inactive.replacingOccurrences(of: "gameSdk:x.game|60", with: reason)
            try require(parse(invalid)?.interpolation == .unknown, "unrelated display request interpreted as off")
        }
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
            try require(parse(a.replacingOccurrences(of: match, with: replacement))?.interpolation == .unknown,
                        "wrong mode or stale state accepted: " + replacement)
        }
        print("PASS iQOO interpolation, identity and stale data guards")
    }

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
        let status = AndroidGraphicsProbe.Snapshot(pid: 321, package: "org.auto",
            state: .init(interpolation: .on, superResolution: .on))
        let revision = monitor.sampleRevision
        monitor.observeGraphics(status, for: empty)
        try require(monitor.graphicsReading == status.state &&
                    monitor.sampleRevision == revision && !monitor.hasRecording && monitor.package.isEmpty,
                    "preview modified an app selection, recording or frame baseline")
        monitor.package = "org.test.app"
        monitor.observeGraphics(status, for: empty)
        try require(monitor.graphicsReading == nil, "foreground state crossed an explicit app selection")
        guard let selected = monitor.graphicsProbe?.target, selected.preview else { throw Failed("selected preview") }
        monitor.onArchive = { _ in }
        monitor.start()
        defer { monitor.stop() }
        monitor.observeGraphics(status, for: selected)
        try require(monitor.graphicsReading == nil && monitor.graphicsProbe?.target.preview == false,
                    "a late preview was mistaken for live capture data")
        for _ in 0..<80 where !monitor.hasRecording { try await Task.sleep(for: .milliseconds(50)) }
        guard monitor.hasRecording, let target = monitor.graphicsProbe?.target else { throw Failed("missing graphics session") }
        let snapshot = AndroidGraphicsProbe.Snapshot(pid: 321, package: "org.test.app",
            state: .init(interpolation: .off, superResolution: .on))
        let before = monitor.sampleRevision
        monitor.observeGraphics(snapshot, for: target)
        let live = monitor.graphicsReading
        monitor.stop()
        try require(live == snapshot.state &&
                    monitor.graphicsReading == live && monitor.graphicsProbe == nil && monitor.sampleRevision == before,
                    "stop discarded the display reading, continued probing or changed statistics")
        monitor.start()
        guard let fresh = monitor.graphicsProbe?.target else { throw Failed("missing next graphics session") }
        monitor.observeGraphics(snapshot, for: target)
        try require(fresh.record != target.record && monitor.graphicsReading == nil, "last session leaked into a new recording")
        monitor.observeGraphics(snapshot, for: fresh)
        monitor.observeGraphics(nil, for: fresh)
        try require(monitor.graphicsReading == nil, "failed probe retained a previous value")
        monitor.resetRecording()
        monitor.observeGraphics(snapshot, for: fresh)
        try require(monitor.graphicsReading == nil, "late probe crossed the reset boundary")
        monitor.stop()
        monitor.package = "org.other.app"
        try require(monitor.graphicsReading == nil, "graphics state crossed applications")
        print("PASS Android graphics stop, failed reads, reset and recording isolation")
    }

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

        func data(sr: Int, hz: Int, preset: String = "72:144") -> String {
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
            """
        }
        func parse(_ text: String, chip: String? = "Q3") throws -> GraphicsEnhancement {
            guard let value = Probe.parse(text, serial: "test", package: "x.game_demo", layer: nil, chip: chip) else {
                throw Failed("GameCube sample rejected")
            }
            return value.state
        }
        for chip in ["Q3", "Q4"] {
            for sr in 0...2 {
                for hz in [60, 120, 144] {
                    let preset = chip == "Q3" ? "72:144" : "60:120"
                    let raw = data(sr: sr, hz: hz, preset: preset)
                    let live = try parse(raw, chip: chip)
                    let preview = Probe.parse(raw, serial: "test", package: "", layer: nil, chip: chip, preview: true)
                    try require(live == .init(interpolation: hz == 60 ? .off : .on, superResolution: sr == 0 ? .off : .on)
                                && preview?.state == live, "Q3/Q4 switches depend on preview, level or preset")
                }
            }
        }
        let original = data(sr: 0, hz: 60)
        let initial = try parse(original.replacingOccurrences(of: "resolution=0:321", with: "resolution=0:0")
            .replacingOccurrences(of: "vivo_sr_status=0", with: "")
            .replacingOccurrences(of: "x.game_demo_0_321_0_-1_-1_-1", with: "null"))
        try require(initial.interpolation == .off && initial.superResolution == .off,
                    "Q3 defaults before enabling either feature")
        let staleSR = try parse(data(sr: 1, hz: 120).replacingOccurrences(of: "resolution=1:321", with: "resolution=1:222"))
        let invalidSR = try parse(data(sr: 3, hz: 120))
        let unexpected = try parse(data(sr: 1, hz: 120).replacingOccurrences(of: "sr_status=2", with: "sr_status=1"))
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
        let dual = data(sr: 1, hz: 120, preset: "60:120")
        let pending = try parse(dual.replacingOccurrences(of: "vivo_sr_status=2", with: "vivo_sr_status=0"), chip: chip)
        let stale = try parse(dual.replacingOccurrences(of: "resolution=1:321", with: "resolution=1:456"), chip: chip)
        for state in [pending, stale] {
            try require(state.superResolution == .unknown && state.interpolation == .on,
                        "Q4 selected but inactive or stale SR setting was treated as running")
        }
        let gpu = data(sr: 0, hz: 120)
            .replacingOccurrences(of: "PicassoUsecaseController-picasso_memc_on", with: "gpu_memc_on")
            .replacingOccurrences(of: "nova_memc_status=1", with: "nova_memc_status=0")
            .replacingOccurrences(of: "_0_321_0_-1_-1_-1", with: "_0_321_1_60_120_1")
        let explicit = try parse(gpu)
        try require(explicit.interpolation == .on, "independent GPU request")
        for (match, replacement) in [("_0_321_1_", "_0_999_1_"), ("60_120_1", "60_120_"),
                                     ("60_120_1", "60_144_1"), ("60_120_1", "60_120_1_2"),
                                     ("gpu_memc_on", "not_gpu_memc_on"), ("_ic_memc=null", "_ic_memc=1"),
                                     ("nova_memc_status=0", "nova_memc_status=1")] {
            let invalid = try parse(gpu.replacingOccurrences(of: match, with: replacement))
            try require(invalid.interpolation == .unknown, "unverified GPU state accepted")
        }
        let incomplete = try parse(original.replacingOccurrences(of: "_0_321_0_-1_-1_-1", with: "_0_321_1_"))
        try require(incomplete.interpolation == .unknown, "malformed GPU state treated as idle")
        print("PASS Q3 and Q4 independent SR and interpolation states, active PID and GPU request checks")
    }
}
