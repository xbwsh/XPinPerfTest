import Foundation

/// One device's original samples and editable, time-compressed presentation.
/// IDs always refer to the original samples, including after repeated cuts.
struct RecordingTimeline: Sendable {
    enum Edit: Sendable {
        case delete(ClosedRange<Double>)
        case undo
    }

    private(set) var originals: [Sample] = []
    private var unresolvedSources: Set<BatteryUnits.Source> = []
    private var lastCurrentUnits: [BatteryUnits.Source: Bool] = [:]
    private var excluded = IndexSet()
    private(set) var edits: [IndexSet] = []
    private var walker = FrameWalker()
    private var derived: Set<OptionalMetric> = []
    private var tail = SlowFrames(tail: SlowFrames.oneTenthPercent)

    // Only derived metrics can be reconstructed from the mandatory frame batches.
    // CPU and battery temperature always retain their actual acquisition gaps.
    mutating func configure(_ enabled: Set<OptionalMetric>) {
        let next = enabled.intersection(OptionalMetric.frameMetrics).subtracting([.frameTime])
        guard next != derived else { return }
        derived = next
        walker = FrameWalker()
        tail = SlowFrames(tail: SlowFrames.oneTenthPercent)
        for index in visible.indices {
            var row = visible[index]
            decorate(&row, raw: originals[row.id])
            visible[index] = row
        }
    }
    private var slowFrames = SlowFrames()
    private(set) var visible: [Sample] = []
    private(set) var metrics = MetricIndex()
    private(set) var dualCell = false

    var hasRecording: Bool { !originals.isEmpty }
    var canUndo: Bool { !edits.isEmpty }
    var removedCount: Int { excluded.count }

    // Originals only grow until the next recording/reset. Saving the actual
    // set of cuts also recognizes an undo back to the exported data.
    struct ExportState: Equatable, Codable, Sendable {
        let count: Int
        let excluded: IndexSet
        let dualCell: Bool
    }

    var exportState: ExportState {
        ExportState(count: originals.count, excluded: excluded, dualCell: dualCell)
    }

    mutating func clear() {
        let selected = derived
        self = RecordingTimeline(dualCell: dualCell)
        derived = selected
    }

    init(dualCell: Bool = false) {
        self.dualCell = dualCell
    }

    mutating func setDualCell(_ enabled: Bool) {
        guard enabled != dualCell else { return }
        dualCell = enabled
        refreshPower()
    }

    private mutating func refreshPower() {
        metrics = MetricIndex()
        for index in visible.indices {
            let raw = originals[visible[index].id].power
            visible[index].power = raw.scaledPower(dualCell: dualCell)
            metrics.append(visible[index])
        }
    }

    mutating func append(_ sample: Sample) {
        guard sample.seconds.isFinite, sample.seconds >= 0,
              originals.last.map({ sample.seconds > $0.seconds }) ?? true else { return }
        // Keep ambiguous readings so later unit evidence can recover even a clipped point.
        if let raw = sample.power.rawPower, sample.power.currentScale == nil {
            unresolvedSources.insert(raw.source)
        }
        if let scale = sample.power.currentScale {
            let resolve = unresolvedSources.remove(scale.source) != nil
            let previous = lastCurrentUnits.updateValue(scale.microamps, forKey: scale.source)
            let revise = previous != nil && previous != scale.microamps
            if resolve || revise {
                for i in originals.indices {
                    guard let raw = originals[i].power.rawPower, raw.source == scale.source else { continue }
                    var resolved = raw.resolved(microamps: scale.microamps)
                    resolved.temperatureC = originals[i].power.temperatureC
                    resolved.retainPolls(from: originals[i].power, microamps: scale.microamps)
                    originals[i].power = resolved
                }
                refreshPower()
            }
        }
        var raw = sample
        raw.id = originals.count
        originals.append(raw)
        present(raw)
    }

    private mutating func present(_ raw: Sample) {
        var sample = raw
        sample.originalSeconds = raw.id > visible.count ? raw.seconds - originals[0].seconds : nil
        sample.pendingLowIntervals = nil
        sample.lowPreview = nil
        sample.power = raw.power.scaledPower(dualCell: dualCell)
        if let previous = visible.last {
            sample.followsCut = previous.id + 1 != raw.id
            // Retain each kept sample's own interval. Never bridge the two
            // sides of a cut with a fabricated long or zero-length frame.
            let delta = raw.seconds - originals[raw.id - 1].seconds
            sample.seconds = previous.seconds + delta
            // Samplers already split batches at source changes. Never create a cross-source interval.
        } else {
            sample.seconds = 0
            slowFrames = SlowFrames()
        }

        if raw.wirelessGap == true {
            // Leave a hole in every series without resetting cumulative statistics.
            sample.lowFPS = raw.fps
        } else if raw.frameIntervalsNS != nil || slowFrames.lowFPS != nil {
            let intervals = raw.frameIntervalsNS ?? []
            for interval in intervals where raw.acceptsInterval(interval) {
                slowFrames.add(interval)
            }
            sample.frameIntervalsNS = nil // Only the original needs the batch.
            if let low = slowFrames.lowFPS {
                sample.lowFPS = Reading(value: low, detail: "全程累计 · 最慢 1% 帧间隔")
            } else {
                sample.pendingLowIntervals = slowFrames.intervalCount
                sample.lowPreview = slowFrames.previewFPS
                sample.lowFPS = Reading(detail: "已累计 \(slowFrames.intervalCount)/\(SlowFrames.onePercent) 个有效帧间隔")
            }
        } else if canUndo, raw.lowFPS.value != nil {
            // Never reuse a pre-cut aggregate from a legacy bridge.
            sample.lowFPS = Reading(detail: "缺少逐帧数据")
        }
        decorate(&sample, raw: raw)
        visible.append(sample)
        metrics.append(sample)
    }

    private mutating func decorate(_ sample: inout Sample, raw: Sample) {
        var peak: Double?
        var janks = 0, big = 0, judged = false
        var stalled = 0.0, total = 0.0
        var times: [Int64] = []
        let needsDistribution = !derived.isDisjoint(with: [.p95, .p99, .p999])
        let needsTail = derived.contains(.lowTail)
        walker.consume(sample, raw: raw) { frame in
            peak = max(peak ?? 0, frame.ms)
            if needsTail { tail.add(frame.ns) }
            if needsDistribution { times.append(frame.ns) }
            total += frame.ms
            if frame.jank != nil { judged = true }
            if frame.jank == true { janks += 1; stalled += frame.ms }
            if frame.big { big += 1 }
        }
        sample.peakMS = peak
        sample.jankCount = janks
        sample.extraValues = nil
        sample.pendingTailIntervals = nil
        sample.tailPreview = nil
        guard !derived.isEmpty, sample.wirelessGap != true else { return }
        if needsDistribution { times.sort() }
        var values: [String: Double] = [:]
        for metric in derived {
            switch metric {
            case .lowTail:
                values[metric.rawValue] = tail.lowFPS
                if raw.frameIntervalsNS != nil, tail.intervalCount < SlowFrames.oneTenthPercent {
                    sample.pendingTailIntervals = tail.intervalCount
                    sample.tailPreview = tail.previewFPS
                }
            case .jank where judged: values[metric.rawValue] = Double(janks)
            case .bigJank where judged: values[metric.rawValue] = Double(big)
            case .stutter where judged: values[metric.rawValue] = 100 * stalled / total
            case .p95, .p99, .p999:
                guard !times.isEmpty else { continue }
                let rank = metric == .p95 ? 950 : metric == .p99 ? 990 : 999
                values[metric.rawValue] = Double(times[(times.count * rank - 1) / 1000]) / 1e6
            default: break
            }
        }
        sample.extraValues = values
    }

    func selectionLow(_ samples: ArraySlice<Sample>) -> Double? {
        var slow = SlowFrames()
        for sample in samples {
            guard !Task.isCancelled, originals.indices.contains(sample.id) else { return nil }
            guard let batch = originals[sample.id].frameIntervalsNS else { continue }
            for interval in batch where sample.acceptsInterval(interval) {
                slow.add(interval)
            }
        }
        return slow.lowFPS
    }

    mutating func restoreEdits(_ saved: [IndexSet]) throws {
        var combined = IndexSet()
        for cut in saved {
            guard !cut.isEmpty, let end = cut.last, end < originals.count,
                  combined.intersection(cut).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            combined.formUnion(cut)
        }
        edits = saved
        excluded = combined
        rebuild()
    }

    @discardableResult
    mutating func apply(_ edit: Edit) -> Int {
        let ids: IndexSet
        switch edit {
        case .delete(let range):
            ids = IndexSet(visible.samples(in: range).lazy.map(\.id))
            guard !ids.isEmpty else { return 0 }
            edits.append(ids)
            excluded.formUnion(ids)
        case .undo:
            guard let last = edits.popLast() else { return 0 }
            ids = last
            excluded.subtract(ids)
        }
        rebuild()
        return ids.count
    }

    private mutating func rebuild() {
        tail = SlowFrames(tail: SlowFrames.oneTenthPercent)
        walker = FrameWalker()
        visible = []
        metrics = MetricIndex()
        visible.reserveCapacity(originals.count - excluded.count)
        slowFrames = SlowFrames()
        for raw in originals where !excluded.contains(raw.id) { present(raw) }
    }

    /// A background rebuild can race with a live sampler. Only append the new
    /// tail, without reintroducing anything the user has cut out.
    mutating func catchUp(with newer: RecordingTimeline) {
        for raw in newer.originals.dropFirst(originals.count) { append(raw) }
    }
}

extension Array where Element == Sample {
    /// Elapsed time on the edited timeline, even when the last metric is missing.
    var recordingDuration: Double { last?.seconds ?? 0 }

    /// Hover and single-click must identify the same row even when that metric is nil.
    func chartSample(at time: Double, in visible: ClosedRange<Double>) -> Sample? {
        guard let sample = hoverSample(at: time, in: visible), abs(sample.seconds - time) <= 0.60 else { return nil }
        return sample
    }

    /// Allow a small inset at the first and last plotted points. Never pull
    /// neighboring samples into a drag through a gap or outside a zoomed view.
    func chartSelection(from anchor: Double, to current: Double, in visible: ClosedRange<Double>,
                        width: Double) -> ClosedRange<Double> {
        var start = Swift.min(anchor, current)
        var end = Swift.max(anchor, current)
        let inset = 6 * visible.span / Swift.max(1, width)
        if let first, first.seconds == visible.lowerBound, start - first.seconds <= inset,
           chartSample(at: start, in: visible)?.id == first.id { start = first.seconds }
        if let last, last.seconds == visible.upperBound, last.seconds - end <= inset,
           chartSample(at: end, in: visible)?.id == last.id { end = last.seconds }
        return chartSelection(from: start, to: end)
    }

    /// Use the same two samples as the selection steppers, even during a
    /// backwards drag. Keep the dragged region visible across an empty gap.
    func chartSelection(from anchor: Double, to current: Double) -> ClosedRange<Double> {
        let drag = Swift.min(anchor, current)...Swift.max(anchor, current)
        // Inverting a panned axis can turn a tick such as 540 into
        // 540.0000000000001. Preserve the sample at that exact endpoint.
        let tolerance = Swift.max(drag.upperBound.ulp * 8, 1e-10)
        let window = samples(in: (drag.lowerBound - tolerance)...(drag.upperBound + tolerance))
        guard let first = window.first, let last = window.last else { return drag }
        return first.seconds...last.seconds
    }

    private func boundary(_ predicate: (Double) -> Bool) -> Int {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(self[middle].seconds) { upper = middle }
            else { lower = middle + 1 }
        }
        return lower
    }

    /// Pick a timestamp before looking at any metric so a missing value
    /// cannot silently borrow a reading from another sample.
    func hoverSample(at time: Double, in visible: ClosedRange<Double>) -> Sample? {
        guard visible.contains(time) else { return nil }
        let next = boundary { $0 >= time }
        var closest: Sample?
        if next < endIndex, self[next].seconds <= visible.upperBound { closest = self[next] }
        if next > startIndex, self[next - 1].seconds >= visible.lowerBound,
           time - self[next - 1].seconds <= (closest?.seconds ?? .infinity) - time {
            closest = self[next - 1]
        }
        guard let closest, abs(closest.seconds - time) <= ChartPoint.maximumInterval / 2 else { return nil }
        return closest
    }

    /// All four charts, the preview and the destructive action must agree on
    /// which timestamps belong to the selection, including both endpoints.
    func samples(in range: ClosedRange<Double>) -> ArraySlice<Sample> {
        let start = boundary { $0 >= range.lowerBound }
        let end = boundary { $0 > range.upperBound }
        return self[start..<end]
    }

    func durationAfterDeleting(_ window: ArraySlice<Sample>) -> Double {
        let current = recordingDuration
        guard let end = window.last else { return current }
        if window.startIndex == startIndex {
            return window.endIndex == endIndex ? 0 : current - self[window.endIndex].seconds
        }
        return Swift.max(0, current - (end.seconds - self[window.startIndex - 1].seconds))
    }
}
