import Foundation

/// Compare interval populations, not averages of per-second FPS. Keep the
/// actual inputs so a saved JSON report can be recomputed independently.
struct LowVerification: Codable, Sendable {
    let method: String
    let appIntervalsNS: [Int64]
    let referenceIntervalsNS: [Int64]
    let appFPS: Double?
    let referenceFPS: Double?
    let note: String

    init(_ method: String, app: [Int64], reference: [Int64] = [], note: String) {
        self.method = method
        var slow = SlowFrames()
        appIntervalsNS = app.filter { $0 > 0 && $0 <= 60_000_000_000 }
        for t in appIntervalsNS { slow.add(t) }
        appFPS = slow.lowFPS
        referenceIntervalsNS = reference.filter { $0 > 0 && $0 <= 60_000_000_000 }
        referenceFPS = Self.sortedLow(referenceIntervalsNS)
        self.note = note
    }

    static func sortedLow(_ times: [Int64]) -> Double? {
        guard times.count >= 100, times.allSatisfy({ $0 > 0 }) else { return nil }
        let slow = times.sorted(by: >).prefix((times.count + 99) / 100)
        return Double(slow.count) * 1e9 / slow.reduce(0.0) { $0 + Double($1) }
    }

    static func android(_ app: [Int64], _ reference: [Int64], paired: Int) -> Self {
        let x = zip(app, app.dropFirst()).map { $1 - $0 }
        let y = zip(reference, reference.dropFirst()).map { $1 - $0 }
        let full = paired == app.count && paired == reference.count
        return Self("Perfetto", app: x, reference: full ? y : [],
                    note: full ? "仅用同窗内连续显示帧的间隔，两侧分别计算。"
                               : "存在未配对显示帧，无法确认参照间隔连续，跳过参照值。")
    }

    static func apple(_ recording: SampleRecording, from: Double, to: Double) -> Self {
        var walker = FrameWalker()
        var times: [Int64] = []
        for s in recording.samples.suffix(60) {
            guard let t = s.capturedAt?.timeIntervalSince1970, t >= from, t <= to else { continue }
            walker.consume(s, raw: recording.raw(s)) { times.append($0.ns) }
        }
        return Self("应用逐帧", app: times, note: "系统帧率没有应用逐帧间隔。停止后可导入 Instruments 独立核对。")
    }
}

/// No interpolation, zero fill, reuse across disconnections or implicit
/// conversion from percentage per hour to watts.
struct PowerVerification: Codable, Sendable {
    struct Snapshot: Codable, Sendable {
        let updatedAt: UInt64
        let watts: Double
        let raw: AppleBattery?
    }
    let method: String
    let appWatts: Double?
    let referenceWatts: Double?
    let appCount: Int
    let referenceCount: Int
    let note: String
    var appPolls: [BatteryPoll]?
    var referencePolls: [BatteryPoll]?
    var snapshots: [Snapshot]?
    var conversionErrorWatts: Double?
    var maxSkewMS: Double?

    static func missing(_ method: String, _ message: String) -> Self {
        .init(method: method, appWatts: nil, referenceWatts: nil, appCount: 0,
              referenceCount: 0, note: message)
    }

    static func apple(_ recording: SampleRecording, from: Double, to: Double) -> Self {
        var snapshots: [Snapshot] = []
        var error: Double?
        for s in recording.samples.suffix(60) {
            guard let t = s.capturedAt?.timeIntervalSince1970, t >= from, t <= to,
                  s.wirelessGap != true, s.delivery?.frameOnly != true,
                  let stamp = s.powerUpdatedAt, stamp > (snapshots.last?.updatedAt ?? 0),
                  let w = s.power.value, w.isFinite, w > 0, s.power.batteryFlowWatts == nil else { continue }
            let raw = s.power.appleBattery
            snapshots.append(Snapshot(updatedAt: stamp, watts: w, raw: raw))
            if let raw, raw.currentMA < 0, raw.voltageMV > 0 {
                let delta = abs(w - abs(raw.currentMA * raw.voltageMV) / 1e6)
                if delta.isFinite { error = max(error ?? 0, delta) }
            }
        }
        let watts = snapshots.isEmpty ? nil : snapshots.reduce(0) { $0 + $1.watts } / Double(snapshots.count)
        var note = snapshots.isEmpty ? "本次核验期间未收到新的带时间戳放电快照。" : "仅统计核验期间收到的不同放电快照。"
        if let error { note += String(format: " 电压 × 电流换算最大偏差 %.4f W。", error) }
        note += "Instruments 的整机读数单位是 %/h，单独展示。"
        return .init(method: "iPhone 电池快照", appWatts: watts, referenceWatts: nil, appCount: snapshots.count,
                     referenceCount: 0, note: note, snapshots: snapshots, conversionErrorWatts: error)
    }

    static func compare(_ recording: SampleRecording, reference: [BatteryPoll], clock: BatteryPoll.Clock) -> Self {
        let harmony = clock == .harmonyEpoch
        let method = harmony ? "SmartPerf" : "Perfetto"
        func skip(_ reason: String) -> Self { missing(method, reason) }
        guard !recording.dualCell else { return skip("已启用手动双电芯修正，与原始设备计数口径不同。") }
        func valid(_ p: BatteryPoll) -> Bool {
            p.clock == clock && p.at.isFinite && p.at > 0 && p.watts.isFinite && p.watts > 0 && p.watts <= 40
        }
        guard reference.count >= 3, reference.allSatisfy(valid),
              zip(reference, reference.dropFirst()).allSatisfy({ $0.at < $1.at }),
              let start = reference.first?.at, let end = reference.last?.at else {
            return skip("参照缺少至少 3 个同一时钟下的有效电压、电流读数。")
        }
        var polls: [BatteryPoll] = []
        for s in recording.samples.suffix(60) {
            if s.wirelessGap == true || s.followsCut || s.delivery?.disconnected == true ||
               (s.delivery?.missing ?? 0) > 0 { polls.removeAll() }
            if s.delivery?.frameOnly == true { continue }
            guard s.power.value != nil, s.power.batteryFlowWatts == nil else {
                if s.power.batteryFlowWatts != nil || s.power.detail.contains("充电中") ||
                    s.power.detail.contains("外接供电") { polls.removeAll() }
                continue
            }
            for p in s.power.batteryPolls ?? [] where valid(p) {
                if let prior = polls.last, p.at <= prior.at { polls.removeAll() }
                polls.append(p)
            }
        }
        var app: [BatteryPoll] = [], ref: [BatteryPoll] = []
        var skew: Double?
        if harmony {
            for other in reference {
                // SmartPerf reports one instantaneous sample per second. Pair
                // it to one actual sub-reading, never to a fabricated midpoint.
                let after = app.last?.at ?? 0
                let candidates = polls.filter { $0.at > after && abs($0.at - other.at) <= 0.30 }
                guard let hit = candidates.min(by: { abs($0.at - other.at) < abs($1.at - other.at) }) else { continue }
                app.append(hit)
                ref.append(other)
                skew = max(skew ?? 0, abs(hit.at - other.at) * 1000)
            }
        } else if let first = polls.first?.at, let last = polls.last?.at {
            let lo = max(start, first), hi = min(end, last)
            app = polls.filter { $0.at >= lo && $0.at <= hi }
            ref = reference.filter { $0.at >= lo && $0.at <= hi }
        }
        guard app.count >= 3, ref.count >= 3 else {
            return skip("同一放电区间可核对的读数不足 3 个，请检查供电状态和电池时间戳。")
        }
        let note = harmony
            ? String(format: "按设备时间一对一匹配单次实测，容差 300 ms，最大时差 %.1f ms。", skew ?? 0)
            : "按设备启动时钟取重叠区间，各自计算电池端读数均值。"
        return .init(method: method, appWatts: app.reduce(0) { $0 + $1.watts } / Double(app.count),
                     referenceWatts: ref.reduce(0) { $0 + $1.watts } / Double(ref.count),
                     appCount: app.count, referenceCount: ref.count, note: note,
                     appPolls: app, referencePolls: ref, maxSkewMS: skew)
    }
}
