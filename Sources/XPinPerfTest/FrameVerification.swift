import Foundation

/// A trace check has its own timing and scope. Its measurements are never
/// appended to a Sample, used as gap fill, or included in recording averages.
struct FrameVerification: Codable, Sendable {
    enum Scope: String, Codable, Sendable {
        case presented = "目标图层实际显示"
        case consumed = "目标图层取帧"
        case system = "全系统图形计数器"
        case partial = "无可比帧率"
    }
    let scope: Scope
    let method: String
    let bundle: String
    let seconds: Double?
    let appFPS: Double?
    let referenceFPS: Double?
    let note: String
    var fromNS: Int64?
    var untilNS: Int64?
    var appEndsNS: [Int64]?
    var referenceEndsNS: [Int64]?
    var paired: Int?
    var maxPairedErrorMS: Double?
    var applicationReadings: [FrameTrace.Counter]?
    var systemReadings: [FrameTrace.Counter]?

    // Optional additions keep reports embedded in old session archives readable.
    var low: LowVerification?
    var power: PowerVerification?
    var instruments: [AppleReference.Report]?
    var recordingPowerAtCheck: PowerCadence.Summary?

    static func compare(_ trace: FrameTrace, recording: SampleRecording) throws -> Self {
        var report = try measure(trace, recording: recording)
        var cadence = PowerCadence()
        for s in recording.samples {
            try Task.checkCancellation()
            cadence.add(s)
        }
        report.recordingPowerAtCheck = cadence.summary
        return report
    }

    private static func measure(_ trace: FrameTrace, recording: SampleRecording) throws -> Self {
        try Task.checkCancellation()
        var low: LowVerification?
        let power: PowerVerification
        switch trace {
        case .coreAnimation(let rows):
            var report = try counters(rows, samples: recording.samples.suffix(60), bundle: recording.bundleID)
            if let start = rows.first?.at, let end = rows.last?.at {
                report.low = .apple(recording, from: start, to: end)
                report.power = .apple(recording, from: start, to: end)
            }
            return report
        case .perfetto(let data, _):
            let polls = (try? PerfettoFrames.power(data)) ?? []
            power = .compare(recording, reference: polls, clock: .androidBoot)
        case .hiTrace(_, let pid, let csv):
            let sp = SmartPerf(csv)
            power = .compare(recording, reference: sp.polls, clock: .harmonyEpoch)
            low = sp.low(recording, pid: pid)
        }
        try Task.checkCancellation()
        do {
            var report = try compareFPS(trace, recording: recording)
            report.power = power
            if let low { report.low = low }
            return report
        } catch let error as CommandError {
            guard power.referenceWatts != nil || low?.referenceFPS != nil else { throw error }
            let method = low == nil ? "Perfetto" : "SmartPerf"
            return Self(scope: .partial, method: method, bundle: recording.bundleID,
                        seconds: nil, appFPS: nil, referenceFPS: nil,
                        note: "帧率未核验。" + error.localizedDescription, low: low, power: power)
        }
    }

    private static func compareFPS(_ trace: FrameTrace, recording: SampleRecording) throws -> Self {
        let samples = recording.samples.suffix(60)
        guard let sample = samples.last(where: { !(recording.raw($0).batchInfo?.ends.isEmpty ?? true) }),
              let layer = sample.fps.layer, !layer.isEmpty, let batch = recording.raw(sample).batchInfo else {
            throw CommandError.failed("没有目标图层的逐帧时间，请保持应用在前台并显示连续动画")
        }
        let reference: [Int64], method: String, scope: Scope
        switch trace {
        case .perfetto(let data, let pid):
            guard batch.source == "SurfaceFlinger", Sampler.ownsLayer(layer, package: recording.bundleID) else {
                throw CommandError.failed("所选图层不属于当前 Android 应用")
            }
            let parsed = try PerfettoFrames.parse(data, pid: pid, layer: layer)
            reference = parsed.times
            method = parsed.viaLatch ? "Perfetto · 图层 latch → 显示帧" : "Perfetto · SurfaceFrame → 显示帧"
            scope = .presented
        case .hiTrace(let text, let pid, _):
            guard batch.source == "RenderService" else { throw CommandError.failed("缺少鸿蒙图层数据") }
            let parsed = try HiTraceFrames.parse(text, pid: pid, layer: layer, batch: batch)
            reference = parsed.times
            method = parsed.method
            scope = .consumed
        case .coreAnimation: throw CommandError.failed("不适用的图形计数器")
        }
        guard let start = reference.first, let end = reference.last else { throw insufficient }
        var walker = FrameWalker()
        var segment: Int?
        var app: [Int64] = []
        for s in samples {
            let raw = recording.raw(s)
            try walker.consume(s, raw: raw) { event in
                guard event.time != nil, let info = raw.batchInfo, info.ends.indices.contains(event.index) else { return }
                let t = info.ends[event.index]
                guard t >= start, t <= end else { return }
                guard s.fps.layer == layer, batch.source == info.source, batch.surfaceNode == info.surfaceNode,
                      segment == nil || segment == event.segment, info.lost == 0, s.delivery?.disconnected != true else {
                    throw CommandError.failed("核验区间内有换层、剪辑或追踪缺口，请重新核验")
                }
                segment = event.segment
                app.append(t)
            }
        }
        return try aligned(app: app, reference: reference, bundle: recording.bundleID, method: method, scope: scope)
    }

    static var insufficient: CommandError {
        .failed("可对齐的真实帧不足，请保持应用前台连续运行后重试")
    }

    static func aligned(app: [Int64], reference: [Int64], bundle: String, method: String, scope: Scope) throws -> Self {
        // Compare the same half-open window. Discard boundary regions once,
        // regardless of the observed frame rates. Never fit an offset to data.
        guard scope == .presented || scope == .consumed, let a = app.first, let b = reference.first,
              let c = app.last, let d = reference.last, min(a, b) > 0,
              zip(app, app.dropFirst()).allSatisfy(<), zip(reference, reference.dropFirst()).allSatisfy(<),
              min(c, d) - max(a, b) >= 1_700_000_000 else { throw insufficient }
        let lo = max(a, b) + 100_000_000, hi = min(c, d) - 100_000_000
        let span = Double(hi - lo) / 1e9
        let x = app.filter { $0 >= lo && $0 < hi }, y = reference.filter { $0 >= lo && $0 < hi }
        guard x.count >= 3, y.count >= 3 else { throw insufficient }
        var report = Self(scope: scope, method: method, bundle: bundle, seconds: span,
            appFPS: Double(x.count) / span, referenceFPS: Double(y.count) / span,
            note: scope == .presented
                ? "按设备时钟核对同一图层。配对容差为 2 毫秒，每帧最多使用一次。"
                : "HiTrace 记录渲染服务取得缓冲区的时刻，与显示时刻有阶段差异，仅对照相同窗口的帧数和速率。",
            fromNS: lo, untilNS: hi, appEndsNS: x, referenceEndsNS: y)
        if scope == .presented {
            var j = 0, paired = 0, worst: Int64 = 0
            for t in x {
                while j < y.count && t - y[j] > 2_000_000 { j += 1 }
                guard j < y.count, abs(t - y[j]) <= 2_000_000 else { continue }
                worst = max(worst, abs(t - y[j]))
                paired += 1
                j += 1
            }
            report.paired = paired
            report.low = .android(x, y, paired: paired)
            if paired > 0 { report.maxPairedErrorMS = Double(worst) / 1e6 }
        }
        return report
    }

    private static func counters(_ system: [FrameTrace.Counter], samples: ArraySlice<Sample>, bundle: String) throws -> Self {
        guard let first = system.first, let last = system.last, first.at.isFinite, first.at > 0,
              last.at - first.at >= 1.5, last.at - first.at <= 12,
              system.allSatisfy({ $0.fps.isFinite && $0.fps >= 0 }),
              zip(system, system.dropFirst()).allSatisfy({ $0.at < $1.at }) else { throw insufficient }
        var app: [FrameTrace.Counter] = []
        var previous: Sample?
        for s in samples {
            guard let t = s.capturedAt?.timeIntervalSince1970, t >= first.at, t <= last.at else { continue }
            guard s.delivery?.disconnected != true, s.wirelessGap != true, !s.followsCut,
                  s.batchInfo?.lost ?? 0 == 0,
                  previous.map({ s.sameFrameSegment(as: $0) }) ?? true else {
                throw CommandError.failed("核验期间应用帧追踪发生中断，请重新核验")
            }
            previous = s
            guard let fps = s.fps.value, fps.isFinite, fps >= 0 else { continue }
            app.append(.init(at: t, fps: fps))
        }
        guard let a = app.first, let b = app.last, b.at - a.at >= 1.5,
              zip(app, app.dropFirst()).allSatisfy({ $0.at <= $1.at }) else {
            throw CommandError.failed("同时段的应用帧率不足。系统读数不能代替应用帧。")
        }
        let average = { (readings: [FrameTrace.Counter]) in readings.reduce(0.0) { $0 + $1.fps } / Double(readings.count) }
        return Self(scope: .system, method: "Core Animation · 辅助核对", bundle: bundle,
            seconds: last.at - first.at, appFPS: average(app), referenceFPS: average(system),
            note: "按 Mac 接收时间分别计算应用 \(app.count) 个读数和系统 \(system.count) 个读数的均值。系统包含其他图层，不能验证应用逐帧精度，也不代表 Instruments 报告。",
            applicationReadings: app, systemReadings: system)
    }
}

enum HiTraceFrames {
    // The suffixes and whitespace in HiTrace text vary across Harmony builds.
    static func parse(_ text: String, pid: Int, layer: String, batch: FrameBatchInfo) throws -> (times: [Int64], method: String) {
        guard pid > 0, let node = batch.surfaceNode, node >> 32 == UInt64(pid), !layer.isEmpty else {
            throw CommandError.failed("无法确认鸿蒙进程与图层编号")
        }
        let acquire = "|H:RsDebug surfaceHandler(id: \(node)) AcquireBuffer success"
        let gas = "|H:GAS::ReceiveRSLayerInfo,"
        var acquired = Set<Int64>(), events = Set<Int64>()
        for line in text.split(whereSeparator: \.isNewline) {
            if line.contains("LOST ") && line.contains(" EVENTS") { throw CommandError.failed("HiTrace 有丢失事件，请重试") }
            guard line.contains("tracing_mark_write: B|") else { continue }
            if line.contains(acquire), let marker = line.range(of: "acquireTimeStamp = "),
               let ns = Int64(line[marker.upperBound...].prefix(while: \.isNumber)), ns > 0 {
                acquired.insert(ns)
            } else if batch.uniqueSurfaceName == true, let marker = line.range(of: gas) {
                let target = "pid: \(pid), layerName: \(layer), timestamp: "
                let payload = line[marker.upperBound...].drop(while: \.isWhitespace)
                if payload.hasPrefix(target), let ns = Int64(payload.dropFirst(target.count).prefix(while: \.isNumber)), ns > 0 {
                    events.insert(ns)
                }
            }
        }
        if !acquired.isEmpty { return (acquired.sorted(), "HiTrace · AcquireBuffer") }
        if !events.isEmpty { return (events.sorted(), "HiTrace · RS 图层事件") }
        throw CommandError.failed("HiTrace 未返回该进程和图层的可用事件，请检查设备追踪权限和格式")
    }
}
