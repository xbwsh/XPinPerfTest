import Foundation
import XPinCore

extension Monitor {
    /// Loading another record for comparison must not select a device, change
    /// its metric settings or unarchive an otherwise unloaded monitor.
    func analysisRecord(displayName: String) -> AnalysisRecord {
        let key = recordID
        let title = recordedApp.isEmpty ? recordedBundleID : recordedApp
        let regions = thermal.record.map { "热像 \($0.regionNames.count) 框" } ?? ""
        return AnalysisRecord(id: key, name: displayName, date: recordedAt,
                              subtitle: [selectedPlatform.rawValue, title, regions].filter { !$0.isEmpty }.joined(separator: " · "),
                              duration: recordingDuration, revision: "\(sampleCount)-\(unloaded?.state.dualCell ?? dualCell)") { [weak self] in
            guard let self, !self.running, !self.editing, self.recordID == key, self.hasRecording else {
                throw AnalysisError("记录已变更，请重新选择")
            }
            let snapshot: SampleRecording
            if let header = self.unloaded {
                guard let store = self.store else { throw AnalysisError("无法打开本地记录") }
                let t = try await store.load(header)
                try Task.checkCancellation()
                let m = header.metadata
                snapshot = SampleRecording(platform: m.platform, device: m.device, deviceModel: m.deviceModel,
                                           osVersion: m.osVersion, application: m.application, appVersion: m.appVersion,
                                           bundleID: m.bundleID, startedAt: header.date, samples: t.visible,
                                           dualCell: t.dualCell, removedCount: t.removedCount, originals: t.originals)
            } else {
                snapshot = self.exportRecording
            }
            let regions: [AnalysisRun]
            if let thermal = self.thermal.record { regions = try await snapshot.thermalRuns(thermal, name: displayName) }
            else { regions = [] }
            do {
                let main = try await snapshot.analysisRun(displayName: displayName)
                return [main] + regions
            } catch is AnalysisError where !regions.isEmpty {
                // Even if every phone reading is absent the camera may have captured usable data.
                return regions
            }
        }
    }
}

extension SampleRecording {
    nonisolated func analysisRun(displayName: String) async throws -> AnalysisRun {
        var fps = AnalysisTrace(.fps), low = AnalysisTrace(.low), power = AnalysisTrace(.power)
        var totalCPU = AnalysisTrace(.cpu), temp = AnalysisTrace(.temperature)
        var frames: [AnalysisFrame] = []
        var previous: Sample?
        var lastPower: Int?
        var cadence = PowerCadence()
        for (i, sample) in samples.enumerated() {
            if i % 256 == 0 { try Task.checkCancellation() }
            let t = sample.seconds
            let gap = sample.wirelessGap == true
            let split = sample.followsCut || gap || sample.delivery?.disconnected == true || (sample.delivery?.missing ?? 0) > 0
            let layerBreak = previous.map { !sample.sameFrameSegment(as: $0) || sample.fps.layer != $0.fps.layer } ?? false
            fps.append(gap ? nil : sample.fps.value, at: t, split: split || layerBreak)
            low.append(gap ? nil : sample.lowFPS.value, at: t, split: split || layerBreak)
            totalCPU.append(gap || sample.cpuRequested == false ? nil : sample.cpu.value, at: t, split: split)
            temp.append(gap || sample.temperatureRequested == false ? nil : sample.batteryCelsius, at: t, split: split)
            let before = cadence.valid
            cadence.add(sample)
            if cadence.valid > before {
                let verified = lastPower.map { samples.continuousDischarge(from: $0, through: i) } ?? false
                let stamped = sample.powerUpdatedAt != nil || lastPower.flatMap { samples[$0].powerUpdatedAt } != nil
                // Already scaled by RecordingTimeline, exactly as displayed and exported.
                power.append(sample.power.value, at: t, split: split || (stamped && !verified),
                             verifiedRefresh: verified && lastPower.map { t - samples[$0].seconds > 1.5 } == true)
                lastPower = i
            } else { power.breakLine() }
            previous = sample
        }
        walk { event in
            frames.append(AnalysisFrame(time: event.sampleTime, milliseconds: event.ms, segment: event.segment))
        }
        try Task.checkCancellation()
        var notes: [String] = []
        if dualCell { notes.append("双电芯已修正") }
        if removedCount > 0 { notes.append("已剪辑 \(removedCount) 条") }
        if frames.isEmpty { notes.append("不含逐帧间隔") }
        let detail = [platform, application.isEmpty ? bundleID : application, appVersion,
                      startedAt.formatted(date: .numeric, time: .standard)].filter { !$0.isEmpty }.joined(separator: " · ")
        return try AnalysisRun(kind: .performance, title: displayName.isEmpty ? device : displayName, detail: detail,
                               duration: samples.recordingDuration, traces: [fps, low, power, totalCPU, temp],
                               frames: frames, reportedLow: removedCount == 0 ? samples.cumulativeLow?.value : nil, notes: notes)
    }
}

extension SampleRecording {
    /// Keep each retained observation's own sampling interval. A cut compresses
    /// the test display, never the original thermal file or its wall clock.
    nonisolated func thermalRuns(_ record: ThermalRecord, name: String) async throws -> [AnalysisRun] {
        guard let first = originals.first, !samples.isEmpty else { return [] }
        let origin = (first.capturedAt ?? startedAt).addingTimeInterval(-first.seconds)
        var spans: [ThermalSpan] = []
        var rawStart = 0.0, visibleStart = 0.0
        for (index, sample) in samples.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            guard originals.indices.contains(sample.id) else { return [] }
            if index == 0 {
                rawStart = originals[sample.id].seconds
            } else if sample.followsCut {
                let prior = samples[index - 1]
                guard sample.id > prior.id, originals[prior.id].seconds >= rawStart else { return [] }
                spans.append(ThermalSpan(original: rawStart...originals[prior.id].seconds, visibleStart: visibleStart))
                visibleStart = prior.seconds
                rawStart = originals[sample.id - 1].seconds
            }
        }
        if let last = samples.last {
            guard originals[last.id].seconds >= rawStart else { return [] }
            spans.append(ThermalSpan(original: rawStart...originals[last.id].seconds, visibleStart: visibleStart))
        }
        return try await record.analysisRuns(kind: .performance, duration: samples.recordingDuration,
                                             name: name, origin: origin, spans: spans)
    }
}
