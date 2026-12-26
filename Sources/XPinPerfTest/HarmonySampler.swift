import Foundation
import XPinCore

/// Read only the selected application's RenderService buffers. A screen's
/// VSYNC rate can be much higher than the number of new frames from the game.
actor HarmonySampler: PollingSampler {
    struct Surface: Equatable, Sendable {
        let name: String
        let node: UInt64
        var nameIsUnique = true
    }

    private enum Lookup {
        case node, name

        func command(for surface: Surface) -> String {
            let argument = self == .node ? "fps -id \(surface.node)" : "fps \(surface.name)"
            return "hidumper -s 10 -a " + ADB.quote(argument)
        }
    }

    private let hdc: HDC
    private let device: TestDevice
    private let package: String
    private var cpuBaseline: CPUCounters?
    private var frameWindow = FrameWindow()
    private var source: (surface: Surface, lookup: Lookup, latest: Int64)?
    private var batteryUnits = BatteryUnits()
    private var retriesRemaining = 0
    private var previousNodes = Set<UInt64>()

    init(hdc: HDC, device: TestDevice, package: String) {
        self.hdc = hdc
        self.device = device
        self.package = package
    }

    func resetSamplingState() {
        cpuBaseline = nil
        source = nil
        retriesRemaining = 0
        previousNodes.removeAll()
        frameWindow.reset()
    }

    private var shellTimeout: Double { device.isWireless ? HDC.wirelessReadTimeout : 2.5 }
    private var readingCounters = false
    // The first frame query also resolves the layer and warms up HDC.
    // Measure this link once before scheduling any extra battery work.
    private var singlePollTicks = 1
    private var pollDelay = 0.18
    private var readingFrames = false

    // A slow HDC command may overlap the next tick. Each lane owns at most one
    // command. Only the originating tick receives its result.
    func readings(layer: String?, revision: Int, metrics: Set<OptionalMetric>) async -> (frames: FrameReadings, cpu: Reading, power: Reading) {
        async let counters = readCounters(cpu: metrics.contains(.cpu))
        let frame = await readFrames()
        let values = await counters
        return (frame, values.cpu, values.power)
    }

    private func checkedShell(_ command: String, timeout: Double) async throws -> String {
        let serial = device.isWireless ? device.hardwareSerial : nil
        let output = try await hdc.shell(device.id, command + (serial == nil ? "" : "\necho\nbm get -u"), timeout: timeout)
        try Task.checkCancellation()
        if let serial, HDC.identity(from: output) != serial {
            throw CommandError.failed("Harmony 无线设备身份已变化，请重新查找")
        }
        return output
    }

    private func readCounters(cpu: Bool) async -> (cpu: Reading, power: Reading) {
        // A slow previous request may finish a little past the tick. Let
        // this tick take a fresh reading instead of reusing its predecessor.
        let waitingForPrior = readingCounters
        if waitingForPrior {
            for _ in 0..<10 where readingCounters && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        guard !readingCounters, !Task.isCancelled else {
            let waiting = Reading(detail: "上一轮设备计数读取未完成")
            return (cpu ? waiting : .disabled, waiting)
        }
        readingCounters = true
        defer { readingCounters = false }
        if !cpu { cpuBaseline = nil }
        do {
            // One HDC round trip. Space the battery reads within this tick, on
            // the device, without stalling the independent frame lane. Older
            // shells without fractional sleep still return the first reading.
            let pair = !waitingForPrior && singlePollTicks == 0
            if singlePollTicks > 0 { singlePollTicks -= 1 }
            let pause = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), pollDelay)
            let battery = "hidumper -s 3302 -a \"-i\""
            let command = (cpu ? "head -n 1 /proc/stat\n" : "") +
                "echo XPIN_ZONE=$(date +%z 2>/dev/null)\n" + battery +
                (pair ? "\nif sleep \(pause) 2>/dev/null; then echo XPIN_BATTERY_NEXT; \(battery); fi" : "")
            let started = ProcessInfo.processInfo.systemUptime
            let output = try await checkedShell(command, timeout: shellTimeout)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if pair {
                // Budget for HDC transport and serial validation as well as
                // hidumper. Leave margin for the next one-second frame tick.
                pollDelay = min(0.32, max(0.08, pollDelay + 0.5 * (0.74 - elapsed)))
                if !output.contains("XPIN_BATTERY_NEXT") { singlePollTicks = 30 }
                else if elapsed > 0.9 { singlePollTicks = 3 }
            } else if elapsed > 0.7 {
                singlePollTicks = max(singlePollTicks, 3)
            }
            let load = cpu ? CPUCounters.reading(output, baseline: &cpuBaseline) : Reading.disabled
            let power = Self.powerBatch(output, units: &batteryUnits)
            // A second poll only contributes to a discharge average. Avoid
            // competing with the charging reader for an unused second dump.
            if power.rawPower?.external == true { singlePollTicks = max(singlePollTicks, 1) }
            return (load, power)
        } catch {
            singlePollTicks = 5
            cpuBaseline = nil
            let missing = Reading(detail: "设备计数 · " + error.localizedDescription)
            return (cpu ? missing : .disabled, missing)
        }
    }

    private func readFrames() async -> FrameReadings {
        guard !readingFrames else {
            return FrameReadings(fps: Reading(detail: "上一轮图层查询未完成"), intervals: [], segment: frameWindow.segment)
        }
        readingFrames = true
        defer { readingFrames = false }
        let deadline = ProcessInfo.processInfo.systemUptime + shellTimeout + 0.3
        do {
            guard HDC.validBundle(package) else { throw CommandError.failed("无效的 Harmony 应用包名") }
            var command = "echo XPIN_PID\npidof \(package)\nhidumper -s 10 -a surface\necho"
            if let source { command += "\necho XPIN_FRAMES\n" + source.lookup.command(for: source.surface) }
            let output = try await checkedShell(command, timeout: shellTimeout)
            let sections = ("\n" + output).components(separatedBy: "\nXPIN_FRAMES\n")
            return await frames(info: sections[0], data: sections.count == 2 ? sections[1] : nil,
                                retry: true, deadline: deadline)
        } catch {
            source = nil
            previousNodes.removeAll()
            retriesRemaining = 0
            frameWindow.reset()
            return FrameReadings(fps: Reading(detail: "图层查询 · " + error.localizedDescription),
                                 intervals: [], segment: frameWindow.segment)
        }
    }

    static func surfaces(_ output: String) -> [Surface] {
        guard let marker = output.range(of: "\nXPIN_PID\n") else { return [] }
        let lines = output[marker.upperBound...].split(whereSeparator: \.isNewline)
        guard let first = lines.first else { return [] }
        let pids = Set(first.split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }.filter { $0 > 0 })
        guard !pids.isEmpty else { return [] }
        var names: [String: Set<UInt64>] = [:]
        var surfaces: [Surface] = []
        for line in lines.dropFirst() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("surface ["), let split = text.range(of: "] NodeId["),
                  let end = text[split.upperBound...].firstIndex(of: "]"),
                  let node = UInt64(text[split.upperBound..<end]) else { continue }
            let name = String(text[..<split.lowerBound].dropFirst("surface [".count))
            guard !name.isEmpty, name.utf8.count <= 256,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            guard names[name, default: []].insert(node).inserted else { continue }
            // RenderService encodes the process id in the high 32 bits.
            if pids.contains(node >> 32) {
                surfaces.append(Surface(name: name, node: node))
            }
        }
        // Duplicates are safe to query by node, never by name. The service
        // may also know about hidden nodes absent from this listing.
        for i in surfaces.indices {
            surfaces[i].nameIsUnique = names[surfaces[i].name]?.count == 1
        }
        return surfaces
    }

    static func timestamps(_ output: String, name: String) -> [Int64] {
        var matching = false
        var found = false
        var points = Set<Int64>()
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("surface [") {
                matching = text == "surface [\(name)]:"
                if matching {
                    guard !found else { return [] } // Never merge same-name buffers.
                    found = true
                }
                continue
            }
            guard matching else { continue }
            let row = text.split(separator: ":", omittingEmptySubsequences: false)
            // Recent HarmonyOS builds report submit:present in nanoseconds,
            // newest first. Older versions expose one timestamp per line.
            guard row.count == 1 || row.count == 2, let field = row.last, let time = Int64(field),
                  time > 0, time < Int64.max, Int64(row[0]) != nil else { continue }
            points.insert(time)
        }
        return points.sorted()
    }

    private func frames(info: String, data: String?, retry: Bool, deadline: Double) async -> FrameReadings {
        var options = Self.surfaces(info)
        let nodes = Set(options.map(\.node))
        let changed = nodes != previousNodes
        previousNodes = nodes
        if changed, source != nil { retriesRemaining = 3 }
        // The cached request was sent with the surface list. Only use its reply
        // after checking this tick's PID and node, even if the name is unchanged.
        if let source, let index = options.firstIndex(where: { $0.node == source.surface.node }) {
            options.swapAt(0, index)
        }
        var candidate: (surface: Surface, lookup: Lookup, times: [Int64], latest: Int64)?
        var ambiguous = false
        search: for option in options.prefix(4) {
            let cached = source?.surface.node == option.node && source?.surface.name == option.name
            let lookups: [Lookup] = cached && source?.lookup == .name ? [.name, .node] : [.node, .name]
            for lookup in lookups {
                if lookup == .name && !option.nameIsUnique {
                    ambiguous = true
                    continue
                }
                let raw: String
                if cached, lookup == source?.lookup, let data {
                    raw = data
                } else {
                    do {
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        guard remaining > 0.05 else { break search }
                        raw = try await checkedShell(lookup.command(for: option), timeout: min(2, remaining))
                    } catch CommandError.timeout {
                        // A stalled connection should not cost one timeout per possible layer.
                        break search
                    } catch {
                        if Task.isCancelled { break search }
                        continue
                    }
                }
                if raw.contains("multiple surfaces with the same name") {
                    ambiguous = true
                    continue
                }
                let times = Self.timestamps(raw, name: option.name)
                guard let latest = times.last else { continue }
                if latest > (candidate?.latest ?? 0) { candidate = (option, lookup, times, latest) }
                // One HDC call per tick while the selected node advances.
                // A stale buffer must not hide an active replacement layer.
                if cached, !changed, let source, latest > source.latest { break search }
                break
            }
        }
        guard let (current, lookup, times, latest) = candidate else {
            // RenderService may briefly omit a layer while switching scenes.
            // Confirm PID and identity again; do not reuse the cached FPS reply.
            if retry, options.isEmpty, retriesRemaining > 0, !Task.isCancelled {
                retriesRemaining -= 1
                let query = "echo XPIN_PID\npidof \(package)\nhidumper -s 10 -a surface\necho"
                if (try? await Task.sleep(for: .milliseconds(120))) != nil,
                   deadline - ProcessInfo.processInfo.systemUptime > 0.05,
                   let fresh = try? await checkedShell(query, timeout: min(1, deadline - ProcessInfo.processInfo.systemUptime)),
                   !Task.isCancelled {
                    return await frames(info: "\n" + fresh, data: nil, retry: false, deadline: deadline)
                }
            }
            if source != nil { frameWindow.reset() }
            source = nil
            let hint: String
            if options.isEmpty { hint = "等待应用图层 · 请将应用切到前台" }
            else if ambiguous { hint = "存在同名图层，按图层编号未读到帧时间" }
            else { hint = "渲染服务未返回有效帧时间" }
            return FrameReadings(fps: Reading(detail: hint, layer: options.count == 1 ? options[0].name : nil),
                                 intervals: [], segment: frameWindow.segment)
        }
        retriesRemaining = 3
        source = (current, lookup, latest)
        let previousSegment = frameWindow.segment
        let intervals = frameWindow.add(times, layer: "\(current.node)/\(current.name)")
        let fps: Reading
        if previousSegment != frameWindow.segment {
            fps = Reading(detail: "已匹配应用图层 · 正在建立基线", layer: current.name)
        } else if intervals.isEmpty {
            fps = Reading(value: 0, detail: "RenderService · 无新画面帧", layer: current.name)
        } else {
            let span = intervals.reduce(0.0) { $0 + Double($1) }
            fps = Reading(value: Double(intervals.count) * 1e9 / span,
                          detail: frameWindow.lostOverlap ? "RenderService · 帧窗口不连续，仅统计可用帧" : "RenderService · 应用画面呈现速率", layer: current.name)
        }
        var info = frameWindow.info
        info.surfaceNode = current.node
        info.uniqueSurfaceName = current.nameIsUnique
        return FrameReadings(fps: fps, intervals: intervals, segment: frameWindow.segment, info: info)
    }

    static func powerBatch(_ output: String, units: inout BatteryUnits) -> Reading {
        let chunks = output.components(separatedBy: "XPIN_BATTERY_NEXT")
        let zone = output.split(whereSeparator: \.isNewline).first { $0.hasPrefix("XPIN_ZONE=") }
            .map { String($0.dropFirst("XPIN_ZONE=".count)).trimmingCharacters(in: .whitespaces) }
        var results: [(reading: Reading, time: Double?)] = []
        for text in chunks.prefix(2) {
            let reading = power(text, units: &units)
            let time = zone.flatMap { HarmonyBatteryObservation.deviceTime(in: text, zone: $0) }
            results.append((reading, time?.timeIntervalSince1970))
        }
        guard let last = results.last else { return Reading(detail: "未获取电池信息") }
        // Do not mix power sources or units. A missing second response
        // cannot erase a valid first observation, but a state change can.
        var result = last.reading
        if result.value == nil && result.batteryFlowWatts == nil && results.count == 2,
           result.detail == "设备未提供有效电池电压或电流" || chunks.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            results.removeLast()
            result = results[0].reading
        }
        guard let scale = result.currentScale, result.value != nil else { return result }
        var polls: [BatteryPoll] = []
        for item in results {
            guard let t = item.time, t > 0, let raw = item.reading.rawPower,
                  let w = raw.resolved(microamps: scale.microamps).value else {
                polls.removeAll()
                continue
            }
            if let prior = polls.last, t <= prior.at || t - prior.at > 0.9 { polls.removeAll() }
            polls.append(.init(clock: .harmonyEpoch, at: t, watts: w, raw: raw))
        }
        if !polls.isEmpty { result.batteryPolls = polls }
        if polls.count == 2 {
            result.value = (polls[0].watts + polls[1].watts) / 2
            result.detail += " · 2 次实测均值"
        }
        return result
    }

    static func power(_ output: String, units: inout BatteryUnits) -> Reading {
        var fields: [String: Double] = [:]
        var declared: Bool?
        var seenCurrent = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line == "XPIN_PID" { break }
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces)
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if key == "present" {
                if value.lowercased() == "true" { value = "1" }
                guard Double(value) == 1 else { return Reading(detail: "设备未检测到电池") }
            }
            if key == "nowCurrent" {
                // Do not combine one report's unit with another report's value.
                guard !seenCurrent else { return Reading(detail: "设备返回了多条瞬时电流，无法确认功率") }
                seenCurrent = true
                if let suffix = ["mA", "uA", "µA", "μA"].first(where: { value.hasSuffix($0) }) {
                    declared = suffix != "mA"
                    value = value.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
                }
            }
            if let number = Double(value), number.isFinite { fields[key] = number }
        }
        let status = fields["chargingStatus"]
        let plugged = fields["pluggedType"]
        let charging = status == 1
        let external = charging || status == 3 || (plugged ?? 0) > 0
        let discharging = plugged == 0 && (status == 0 || status == 2)
        // BatteryService uses -1 for an unavailable integer. Never turn a
        // sentinel into a near-zero reading, even with a known current unit.
        if let voltage = fields["voltage"], let current = fields["nowCurrent"], current != 0,
           current != -1, abs(current) <= 50_000_000, external || discharging {
            let volts = voltage >= 1_000_000 ? voltage / 1_000_000 : voltage / 1_000
            if (2...10).contains(volts) {
                let raw = BatteryUnits.Raw(source: .service, current: current, volts: volts,
                                           external: external, charging: charging, inferredStatus: false,
                                           declaredMicroamps: declared)
                let standard = fields["present"] == 1 && (0...100).contains(fields["capacity"] ?? -1)
                    && (output.contains("BatteryService") || fields["currentAverage"] != nil)
                return units.harmonyPower(raw, standardService: standard, average: fields["currentAverage"])
            }
        }
        if external { return Reading(detail: charging ? "充电中" : "外接供电") }
        return Reading(detail: discharging ? "设备未提供有效电池电压或电流" : "无法确认电池放电状态")
    }
}
