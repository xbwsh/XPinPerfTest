import Foundation

struct DeliveryInfo: Sendable, Codable {
    let source: String
    var sequence: Int?
    var latency: Double?
    var buffered: Double = 0
    var recovered = false
    var missing = 0
    var frameOnly = false
    var disconnected = false
    var lateDiscarded = 0
}

/// The transport reader keeps draining its pipe while the consumer is busy.
/// Only wake-ups are coalesced. Real samples are bounded by both clock and
/// count, and control replies (especially reset acknowledgements) stay ordered.
final class SampleInbox<Value: Sendable>: @unchecked Sendable {
    private enum Failure: Error { case badTimestamp, controlOverflow }
    struct Item: Sendable {
        let value: Value
        let sequence: Int?
        let acquired: Double?
        var lost = 0
        var age: Double {
            acquired.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0
        }
    }

    private let lock = NSLock()
    private var pending: [Item] = []
    private var sequence = 0
    private var samples = 0
    private var dropped = 0
    private var closed = false
    private let pulse = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var ready: AsyncThrowingStream<Void, Error> { pulse.stream }

    private func trim(now: Double) {
        while let i = pending.firstIndex(where: { $0.acquired != nil }),
              samples > 120 || now - (pending[i].acquired ?? now) >= 120 {
            pending.remove(at: i)
            samples -= 1
            dropped += 1
        }
    }

    @discardableResult
    func send(_ value: Value, acquired: Double?, reset: Bool = false,
              now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        guard !closed else { lock.unlock(); return false }
        guard now.isFinite, acquired?.isFinite != false else {
            lock.unlock()
            finish(Failure.badTimestamp)
            return false
        }
        if reset {
            pending.removeAll(keepingCapacity: true)
            samples = 0
            dropped = 0
            sequence = 0
        }
        if acquired != nil {
            pending.append(Item(value: value, sequence: sequence, acquired: acquired))
            samples += 1
            sequence += 1
        } else {
            // Status-only helpers must not grow the queue indefinitely.
            // Never silently evict an ordered acknowledgement.
            if pending.count - samples >= 120 {
                lock.unlock()
                finish(Failure.controlOverflow)
                return false
            }
            pending.append(Item(value: value, sequence: nil, acquired: nil))
        }
        trim(now: now)
        lock.unlock()
        if case .terminated = pulse.continuation.yield(()) { return false }
        return true
    }

    func next(now: Double = ProcessInfo.processInfo.systemUptime) -> Item? {
        lock.lock()
        defer { lock.unlock() }
        trim(now: now)
        guard !pending.isEmpty else { return nil }
        var item = pending.removeFirst()
        if item.acquired != nil {
            samples -= 1
            item.lost = dropped
            dropped = 0
        }
        return item
    }

    func finish(_ error: Error? = nil) {
        lock.lock()
        closed = true
        lock.unlock()
        pulse.continuation.finish(throwing: error)
    }
}

struct CaptureSchedule {
    private var next = ContinuousClock.now
    mutating func wait() async {
        // Retain the original phase. Do not issue a burst of stale requests.
        let now = ContinuousClock.now
        let elapsed = max(1, next.duration(to: now).components.seconds)
        next = next.advanced(by: .seconds(elapsed))
        try? await Task.sleep(until: next, clock: .continuous)
    }
}

/// Keep SQLite append-only, including when edits are being made during capture.
/// Contiguous rows are released immediately. Hold only a suspected hole for
/// up to two seconds; an expired row never overwrites a committed timestamp.
struct DeliveryQueue {
    private var pending: [Sample] = []
    private var last: Double?
    private var discarded = 0
    var waiting: Bool { !pending.isEmpty }

    mutating func offer(_ row: Sample) -> [Sample] {
        guard row.seconds.isFinite, last.map({ row.seconds > $0 }) ?? true,
              !pending.contains(where: { $0.seconds == row.seconds }) else {
            discarded += 1
            return []
        }
        var row = row
        if let latest = pending.last, latest.seconds > row.seconds { row.delivery?.recovered = true }
        pending.append(row)
        pending.sort { $0.seconds < $1.seconds }
        return release(force: pending.count > 8 || row.wirelessGap == true)
    }

    mutating func release(force: Bool) -> [Sample] {
        var output: [Sample] = []
        while let row = pending.first {
            if !force, let last, row.seconds - last > 1.5, row.batchInfo != nil,
               row.delivery?.sequence == nil, row.delivery?.disconnected != true { break }
            var accepted = pending.removeFirst()
            accepted.delivery?.lateDiscarded = discarded
            discarded = 0
            output.append(accepted)
            last = row.seconds
        }
        return output
    }
}

extension Sample {
    /// Rebucket actual frame endpoints, never interpolating a missing value.
    /// Use a common monotonic clock and require proof that the batch begins
    /// at the preceding endpoint. A long stall remains one real interval.
    func splitFrames(after previous: Sample?) -> [Sample] {
        guard let prev = previous, seconds - prev.seconds > 1.5, fps.layer == prev.fps.layer,
              wirelessGap != true, prev.wirelessGap != true,
              delivery?.missing == 0, let info = batchInfo,
              info.source == prev.batchInfo?.source, let priorEnd = prev.batchInfo?.ends.last, priorEnd > 0,
              let durations = frameIntervalsNS, durations.count == info.ends.count,
              let last = info.ends.last, last > priorEnd else { return [self] }
        let span = Double(last - priorEnd) / 1e9
        guard abs(span - (seconds - prev.seconds)) <= 0.35 else { return [self] }
        let origin: Int64
        if info.source == "RenderService", let node = info.surfaceNode, node == prev.batchInfo?.surfaceNode,
           delivery?.disconnected == true, info.breaks == [0], info.lost == 1,
           let first = info.ends.first, let duration = durations.first, acceptsInterval(duration),
           first > duration, first - duration > priorEnd {
            // The OS overwrote the beginning of the gap. Rebucket only the
            // retained real intervals and keep the cut on the first one.
            origin = first - duration
        } else {
            guard sameFrameSegment(as: prev), delivery?.disconnected != true,
                  info.breaks.isEmpty, info.lost == 0 else { return [self] }
            origin = priorEnd
        }
        var prior = origin
        var ranges: [Range<Int>] = []
        var start = 0
        for (i,end) in info.ends.enumerated() {
            guard end > prior, acceptsInterval(durations[i]), abs((end - prior) - durations[i]) <= 1000 else { return [self] }
            if i > start && (end - origin - 1) / 1_000_000_000 != (prior - origin - 1) / 1_000_000_000 {
                ranges.append(start..<i)
                start = i
            }
            prior = end
        }
        guard !ranges.isEmpty else { return [self] }
        ranges.append(start..<durations.count)
        // Do not leave a tiny trailing bucket due only to clock phase jitter.
        if ranges.count > 1, let tail = ranges.last, let before = ranges.dropLast().last,
           last - info.ends[tail.lowerBound - 1] < 300_000_000 {
            ranges.removeLast(2)
            ranges.append(before.lowerBound..<tail.upperBound)
        }
        guard ranges.count > 1 else { return [self] }
        var result: [Sample] = []
        for range in ranges {
            let end = info.ends[range.upperBound - 1]
            let delta = Double(last - end) / 1e9
            let t = seconds - delta
            guard t > (result.last?.seconds ?? prev.seconds) else { return [self] }
            let intervals = Array(durations[range])
            let fps = Reading(value: Double(intervals.count) * 1e9 / intervals.reduce(0.0) { $0 + Double($1) },
                              detail: info.source + " · 按设备帧时间归组", layer: self.fps.layer)
            var part = self
            if end != last {
                let missing = Reading(detail: "仅收到呈现帧，无对应读数")
                part = Sample(id: id, seconds: t, fps: fps, fpsRevision: fpsRevision, cpu: missing,
                              power: missing, continuousAndroidIntervals: continuousAndroidIntervals,
                              continuousIOSIntervals: continuousIOSIntervals, frameSegment: frameSegment,
                              capturedAt: capturedAt?.addingTimeInterval(-delta), cpuRequested: cpuRequested,
                              temperatureRequested: temperatureRequested, profile: profile, receivedAt: receivedAt)
                part.delivery = DeliveryInfo(source: info.source, recovered: true, frameOnly: true)
            }
            part.fps = fps
            part.frameIntervalsNS = intervals
            part.batchInfo = FrameBatchInfo(source: info.source, ends: Array(info.ends[range]),
                                            repeated: end == last ? info.repeated : 0,
                                            surfaceNode: info.surfaceNode, uniqueSurfaceName: info.uniqueSurfaceName)
            if origin != priorEnd {
                part.delivery?.disconnected = result.isEmpty
                if result.isEmpty { part.batchInfo?.breakAt(0) }
            }
            result.append(part)
        }
        return result
    }
}

struct TransportReport: Sendable {
    var observations = 0
    var polls = 0, latency = 0.0, maximum = 0.0
    var delayed = 0, recovered = 0, missing = 0, lostWindows = 0, discarded = 0, frameOnly = 0
    var longest = 0.0
    var sources = Set<String>()
    var meanMS: Double? { polls > 0 ? latency * 1000 / Double(polls) : nil }
    var metrics: [(String,Double?)] {
        [("时间轴完整率 %", observations + missing > 0 ? 100 * Double(observations) / Double(observations + missing) : nil),
         ("平均请求耗时 ms",meanMS), ("最长请求耗时 ms",polls > 0 ? maximum * 1000 : nil),
         ("延迟批次",Double(delayed)), ("补录样本",Double(recovered)), ("仅帧补录",Double(frameOnly)),
         ("时间轴缺秒",Double(missing)), ("最长缺口 s",longest),
         ("帧窗口丢失",Double(lostWindows)), ("重复或过晚",Double(discarded))]
    }
    mutating func add(_ s: Sample, after prev: Sample?) {
        if s.wirelessGap != true { observations += 1 }
        if let d = s.delivery {
            sources.insert(d.source)
            if let ms = d.latency {
                latency += ms
                polls += 1
                maximum = max(maximum,ms)
            }
            if (d.latency ?? 0) > 1 || d.buffered >= 1 { delayed += 1 }
            if d.recovered { recovered += 1 }
            if d.frameOnly { frameOnly += 1 }
            discarded += d.lateDiscarded
        }
        lostWindows += s.batchInfo?.lost ?? 0
        if s.wirelessGap == true { missing += 1 }
        guard !s.followsCut else { return }
        guard let prev else {
            missing += max(0, s.delivery?.missing ?? 0)
            return
        }
        let dt = s.seconds - prev.seconds
        let holes = max(0, min(86_400_000,dt.rounded()) - 1)
        missing += max(s.delivery?.missing ?? 0, Int(holes))
        if dt > 1.5 { longest = max(longest,dt - 1) }
    }
}
