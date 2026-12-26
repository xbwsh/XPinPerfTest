import Foundation

/// These are device clocks. Never match a server timestamp to Mac wall time.
struct BatteryPoll: Codable, Sendable {
    enum Clock: String, Codable, Sendable { case androidBoot, harmonyEpoch }
    let clock: Clock
    let at: Double
    let watts: Double
    var raw: BatteryUnits.Raw?
}

struct AppleBattery: Codable, Sendable {
    let currentMA: Double
    let voltageMV: Double
    let capacityMAH: Double?
}

extension Reading {
    mutating func tagAndroidPower(at t: Double) {
        guard t.isFinite, t > 0, let value, value.isFinite, value >= 0 else { return }
        batteryPolls = [.init(clock: .androidBoot, at: t, watts: value)]
    }

    mutating func retainPolls(from prior: Reading, microamps: Bool) {
        guard let polls = prior.batteryPolls, let value else { return }
        let updated = polls.compactMap { poll -> BatteryPoll? in
            let w = poll.raw.map { $0.resolved(microamps: microamps).value } ?? value
            guard let w else { return nil }
            return .init(clock: poll.clock, at: poll.at, watts: w, raw: poll.raw)
        }
        guard !updated.isEmpty else { return }
        batteryPolls = updated
        self.value = updated.reduce(0) { $0 + $1.watts } / Double(updated.count)
        if updated.count > 1 { detail += " · \(updated.count) 次实测均值" }
    }
}

/// Counts actual discharge readings. A sample synthesized from real frame
/// timestamps alone is never counted as an attempted battery measurement.
struct PowerCadence: Sendable {
    private(set) var total = 0, valid = 0, readings = 0, stale = 0, external = 0
    private(set) var lastUpdate: UInt64?
    private(set) var deviceIntervals = 0, readIntervals = 0
    private var deviceSeconds = 0.0, readSeconds = 0.0, totalWatts = 0.0
    var average: Double? { valid > 0 ? totalWatts / Double(valid) : nil }
    private var previousUpdate: UInt64?
    private var previousRead: Double?
    private var previousClock: BatteryPoll.Clock?
    var validPercent: Double? { total > 0 ? 100 * Double(valid) / Double(total) : nil }
    var refresh: Double? { deviceIntervals > 0 ? deviceSeconds / Double(deviceIntervals) : nil }
    var readPeriod: Double? { readIntervals > 0 ? readSeconds / Double(readIntervals) : nil }

    mutating func add(_ s: Sample) {
        if s.followsCut || s.wirelessGap == true || s.delivery?.disconnected == true ||
            (s.delivery?.missing ?? 0) > 0 {
            previousUpdate = nil
            previousRead = nil
        }
        guard s.delivery?.frameOnly != true else { return }
        total += 1
        guard s.wirelessGap != true, let w = s.power.value, w.isFinite, w >= 0 else {
            if s.power.batteryFlowWatts != nil || s.power.detail.contains("充电中") || s.power.detail.contains("外接供电") {
                external += 1
                previousUpdate = nil
                previousRead = nil
            } else if s.power.detail.contains("未刷新") || s.power.detail.contains("刷新时间未知") {
                stale += 1
            }
            return
        }
        if let t = s.powerUpdatedAt, t > 0 {
            if let lastUpdate, t <= lastUpdate { stale += 1; return }
            if let prev = previousUpdate {
                deviceSeconds += Double(t - prev)
                deviceIntervals += 1
            }
            lastUpdate = t
            previousUpdate = t
        } else {
            previousUpdate = nil
        }
        valid += 1
        totalWatts += w
        if let polls = s.power.batteryPolls, !polls.isEmpty {
            for p in polls { observe(p.at, clock: p.clock) }
        } else {
            observe(s.seconds, clock: nil)
        }
    }

    private mutating func observe(_ t: Double, clock: BatteryPoll.Clock?) {
        guard t.isFinite else { return }
        if let previousRead, clock == previousClock, t > previousRead {
            readSeconds += t - previousRead
            readIntervals += 1
        }
        readings += 1
        previousRead = t
        previousClock = clock
    }

    struct Summary: Codable, Sendable {
        let valid: Int
        let total: Int
        let measuredReadings: Int
        let validPercent: Double?
        let deviceRefreshSeconds: Double?
        let observedReadSeconds: Double?
        let unchanged: Int
        let external: Int
    }
    var summary: Summary {
        Summary(valid: valid, total: total, measuredReadings: readings, validPercent: validPercent,
                deviceRefreshSeconds: refresh, observedReadSeconds: readPeriod, unchanged: stale, external: external)
    }

    var shortText: String {
        let count = validPercent.map { String(format: "有效 %.1f%%", $0) } ?? "有效率未知"
        if let refresh { return count + String(format: " · 刷新 %.1f s", refresh) }
        if lastUpdate != nil { return count + " · 刷新待确认" }
        if let readPeriod { return count + String(format: " · 读数 %.2f s", readPeriod) }
        return count
    }
    var explanation: String {
        let rate = validPercent.map { String(format: "%.1f%%", $0) } ?? "—"
        var parts = ["有效功耗 \(valid)/\(total)（\(rate)）", "放电读数 \(readings) 个"]
        if let refresh {
            parts.append(String(format: "设备更新间隔均值 %.2f 秒（%d 段）", refresh, deviceIntervals))
        } else {
            parts.append("设备刷新间隔未知")
            if let readPeriod { parts.append(String(format: "有效读数间隔均值 %.2f 秒", readPeriod)) }
        }
        if let lastUpdate {
            let date = Date(timeIntervalSince1970: Double(lastUpdate))
            parts.append("最近有效快照 " + date.formatted(date: .omitted, time: .standard))
        }
        if stale > 0 { parts.append("未刷新 \(stale) 次") }
        if lastUpdate != nil { parts.append("虚线连接相邻快照，中间不计入均值") }
        if external > 0 { parts.append("外接供电 \(external) 次") }
        return parts.joined(separator: " · ")
    }
}
