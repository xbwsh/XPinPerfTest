import Foundation
import XPinCore

/// Apply acquisition validity once, for both native analysis and Excel.
/// The displayed wattage already includes the chosen battery multiplier.
struct PerformancePoint {
    let sample: Sample
    var marks = Set<PerformanceReport.Mark>()
    var watts: Double?
    var milliamps: Double?
    var volts: Double?

    var hardware: AndroidHardware? {
        sample.wirelessGap == true || sample.delivery?.frameOnly == true ? nil : sample.hardware
    }

    subscript(metric: AnalysisMetric) -> Double? {
        guard sample.wirelessGap != true else { return nil }
        switch metric {
        case .fps: return sample.fps.value
        case .low: return sample.lowFPS.value
        case .power: return watts
        case .cpu: return sample.cpuRequested == false ? nil : sample.cpu.value
        case .temperature: return sample.temperatureRequested == false ? nil : sample.batteryCelsius
        case .appCPU: return hardware?.appCPU
        case .appRSS: return hardware?.rssMiB
        case .gpuLoad: return hardware?.gpuUsage
        case .gpuClock: return hardware?.gpuMHz
        case .gpuTemperature: return hardware?.gpuCelsius
        case .batteryCurrent: return milliamps
        case .batteryVoltage: return volts
        case .frameEnergy:
            guard let watts, let fps = sample.fps.value, fps.isFinite, fps > 0 else { return nil }
            return 1_000 * watts / fps
        default: return nil
        }
    }

    mutating func discharge(_ reading: Reading) {
        watts = reading.value
        if let apple = reading.appleBattery {
            milliamps = abs(apple.currentMA)
            volts = apple.voltageMV / 1_000
        } else if let raw = reading.rawPower, let scale = reading.currentScale, scale.source == raw.source {
            let polls = reading.batteryPolls?.compactMap(\.raw) ?? []
            let readings = polls.count > 1 ? polls : [raw]
            guard readings.allSatisfy({ $0.source == scale.source }) else { return }
            volts = readings.reduce(0) { $0 + $1.volts } / Double(readings.count)
            let sum = readings.reduce(0.0) { partial, value in
                partial + abs(value.current) / ((value.declaredMicroamps ?? scale.microamps) ? 1_000 : 1)
            }
            milliamps = sum / Double(readings.count)
        }
    }

    var annotation: String {
        var text = marks.map(\.rawValue).sorted()
        if let d = sample.delivery {
            if d.recovered { text.append(d.frameOnly ? "仅逐帧补录" : "设备数据补录") }
        }
        if watts == nil && sample.delivery?.frameOnly != true && sample.wirelessGap != true {
            let power = sample.power
            if power.batteryFlowWatts != nil || power.detail.contains("充电中") || power.detail.contains("外接供电") {
                text.append("外接供电")
            } else if sample.waitingForPowerRefresh || power.detail.contains("未刷新") {
                text.append("电池未刷新")
            } else { text.append("功耗缺测") }
        }
        if (sample.batchInfo?.lost ?? 0) > 0 { text.append("帧窗口缺失") }
        return text.joined(separator: " · ")
    }
}

extension SampleRecording {
    func forEachPoint(_ consume: (PerformancePoint) throws -> Void) throws {
        var previous: Sample?
        var lastPower: Int?
        var cadence = PowerCadence()
        for (i, sample) in samples.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            var point = PerformancePoint(sample: sample)
            if sample.followsCut { point.marks.insert(.cut) }
            if sample.wirelessGap == true || sample.delivery?.disconnected == true { point.marks.insert(.gap) }
            if (sample.delivery?.missing ?? 0) > 0 { point.marks.insert(.missing) }
            if let previous, !sample.sameFrameSegment(as: previous) || sample.fps.layer != previous.fps.layer {
                point.marks.insert(.layer)
            }
            let before = cadence.valid
            cadence.add(sample)
            if cadence.valid > before && sample.power.batteryFlowWatts == nil {
                point.discharge(sample.power)
                if let lastPower, sample.powerUpdatedAt != nil || samples[lastPower].powerUpdatedAt != nil {
                    if !samples.continuousDischarge(from: lastPower, through: i) {
                        point.marks.insert(.powerBreak)
                    } else if sample.seconds - samples[lastPower].seconds > 1.5 {
                        point.marks.insert(.refresh)
                    }
                }
                lastPower = i
            }
            try consume(point)
            previous = sample
        }
    }
}
