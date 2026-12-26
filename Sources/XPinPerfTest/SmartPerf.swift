import Foundation

/// The foreground SmartPerf CLI emits simple CSV and omits the interval
/// spanning each pair of rows. Never use its FPS field to invent that interval.
struct SmartPerf: Sendable {
    private(set) var polls: [BatteryPoll] = []
    private(set) var batches: [[Int64]] = []

    init(_ csv: String?) {
        guard let csv, csv.utf8.count <= 256 * 1024 else { return }
        let rows = csv.split(whereSeparator: \.isNewline)
        guard (2...61).contains(rows.count), let first = rows.first else { return }
        let keys = first.split(separator: ",", omittingEmptySubsequences: false)
        func column(_ name: String) -> Int? {
            let hits = keys.indices.filter { keys[$0].trimmingCharacters(in: .whitespaces) == name }
            return hits.count == 1 ? hits[0] : nil
        }
        let stamp = column("timestamp"), current = column("currentNow"), voltage = column("voltageNow")
        let fps = column("fps"), jitters = column("fpsJitters")
        var units = BatteryUnits()
        var raw: [(Double, Double, Double)] = []
        var complete = true
        for row in rows.dropFirst() {
            let items = row.split(separator: ",", omittingEmptySubsequences: false)
            func field(_ i: Int?) -> String? {
                guard let i, items.indices.contains(i) else { return nil }
                return items[i].trimmingCharacters(in: .whitespaces)
            }
            if let ms = field(stamp).flatMap(Int64.init), (1_000_000_000_000...9_999_999_999_999).contains(ms),
               let v = field(voltage).flatMap(Double.init), let i = field(current).flatMap(Double.init),
               i.isFinite, i != 0, abs(i) <= 50_000_000 {
                let volts = v / (v >= 1_000_000 ? 1e6 : 1e3)
                if (2...10).contains(volts) {
                    _ = units.convert(i, from: .service)
                    raw.append((Double(ms) / 1000, i, volts))
                }
            }
            guard let count = field(fps).flatMap(Int.init), (2...500).contains(count),
                  let values = field(jitters) else { complete = false; continue }
            var parts = values.components(separatedBy: ";;")
            if parts.last == "" { parts.removeLast() }
            let times = parts.compactMap(Int64.init)
            guard times.count == count - 1, parts.count == times.count,
                  times.allSatisfy({ (1...3_000_000_000).contains($0) }) else {
                complete = false
                continue
            }
            batches.append(times)
        }
        if !complete { batches.removeAll() }
        if let scale = units.scale(for: .service) {
            for (time, current, volts) in raw {
                let w = abs(current) * volts / (scale.microamps ? 1e6 : 1e3)
                if w > 0 && w <= 40 { polls.append(.init(clock: .harmonyEpoch, at: time, watts: w)) }
            }
        }
    }

    func low(_ recording: SampleRecording, pid: Int) -> LowVerification {
        func unavailable(_ detail: String) -> LowVerification {
            LowVerification("SmartPerf", app: [], note: detail)
        }
        guard pid > 0, !batches.isEmpty else {
            return unavailable("SmartPerf 未返回完整逐帧间隔。HiTrace 取帧时刻仅用于帧率对照。")
        }
        let samples = recording.samples.suffix(60)
        guard let selected = samples.last(where: { recording.raw($0).batchInfo?.surfaceNode != nil }),
              let layer = selected.fps.layer, let node = recording.raw(selected).batchInfo?.surfaceNode,
              node >> 32 == UInt64(pid) else { return unavailable("图层或进程无法确认。") }
        var walker = FrameWalker(), intervals: [Int64] = []
        var segment: Int?
        for s in samples {
            let raw = recording.raw(s)
            walker.consume(s, raw: raw) { frame in
                guard frame.time != nil, raw.batchInfo?.source == "RenderService",
                      raw.batchInfo?.surfaceNode == node, raw.batchInfo?.lost == 0,
                      s.fps.layer == layer, s.delivery?.disconnected != true else {
                    intervals.removeAll()
                    return
                }
                if segment != frame.segment { intervals.removeAll(); segment = frame.segment }
                intervals.append(frame.ns)
            }
        }
        return pairedLow(intervals)
    }

    func pairedLow(_ intervals: [Int64]) -> LowVerification {
        func skip() -> LowVerification {
            LowVerification("SmartPerf", app: [], note: "未唯一匹配连续批次，未比较 1% Low。")
        }
        guard let first = batches.first, let last = batches.last, first.count >= 4, last.count >= 4 else { return skip() }
        let span = batches.reduce(0) { $0 + $1.count } + batches.count - 1
        guard intervals.count >= span else { return skip() }
        // Anchor only the outer edges. Differences inside a matched window
        // must remain observable; do not select rows based on identical Low.
        let starts = (0...(intervals.count - span)).filter { i in
            intervals[i..<(i + 4)].elementsEqual(first.prefix(4)) &&
                intervals[(i + span - 4)..<(i + span)].elementsEqual(last.suffix(4))
        }
        guard starts.count == 1, var i = starts.first else { return skip() }
        var app: [Int64] = [], reference: [Int64] = []
        for batch in batches {
            let slice = intervals[i..<(i + batch.count)]
            guard slice.prefix(4).elementsEqual(batch.prefix(4)) || slice.suffix(4).elementsEqual(batch.suffix(4)) else {
                return skip()
            }
            app.append(contentsOf: slice)
            reference.append(contentsOf: batch)
            i += batch.count + 1
        }
        let different = zip(app, reference).filter { $0 != $1 }.count
        return LowVerification("SmartPerf", app: app, reference: reference,
            note: "匹配 \(batches.count) 批，排除 \(batches.count - 1) 个未返回的跨批间隔。\(different) 个间隔不同。")
    }
}
