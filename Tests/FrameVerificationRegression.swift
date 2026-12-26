import Foundation

extension Regression {
    static func verificationChecks() async throws {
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
        func mark(_ t: UInt64, _ label: String) -> [UInt8] {
            let printEvent = field(3, field(2, Array(label.utf8)))
            return field(2, int(1, t) + int(2, 72) + printEvent)
        }
        let commit = mark(11500, "B|72|commit 3")
        let latch = mark(11501, "I|72|latchBuffer \(layer) - 345")
        let close = mark(11502, "E|72")
        func graphics(_ bytes: [UInt8]) -> [UInt8] { traced + field(1, field(1, bytes)) }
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
