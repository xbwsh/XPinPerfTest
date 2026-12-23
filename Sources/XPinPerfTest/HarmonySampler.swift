import Foundation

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

    init(hdc: HDC, device: TestDevice, package: String) {
        self.hdc = hdc
        self.device = device
        self.package = package
    }

    func resetSamplingState() {
        cpuBaseline = nil
        source = nil
        frameWindow.reset()
    }

    func readings(layer: String?, revision: Int) async -> (frames: FrameReadings, cpu: Reading, power: Reading) {
        do {
            guard HDC.validBundle(package) else { throw CommandError.failed("无效的 Harmony 应用包名") }
            // Read system counters and verify layer ownership on every tick.
            // Buffer names like UnityPlayerSurface are reused by other apps.
            var command = """
                head -n 1 /proc/stat
                hidumper -s 3302 -a "-i"
                echo
                echo XPIN_PID
                pidof \(package)
                hidumper -s 10 -a surface
                echo
                """
            if device.isWireless, device.hardwareSerial != nil { command += "\nbm get -u" }
            if let source { command += "\necho XPIN_FRAMES\n" + source.lookup.command(for: source.surface) }
            let output = try await hdc.shell(device.id, command, timeout: 4)
            let sections = output.components(separatedBy: "\nXPIN_FRAMES\n")
            let info = sections[0]
            if device.isWireless, let identity = device.hardwareSerial, HDC.identity(from: info) != identity {
                throw CommandError.failed("Harmony 无线设备身份已变化，请重新查找")
            }
            let cpu = CPUCounters.reading(info, baseline: &cpuBaseline)
            let power = Self.power(info, units: &batteryUnits)
            let data = sections.count == 2 ? sections[1] : nil
            let frames = await frames(info: info, data: data)
            return (frames, cpu, power)
        } catch {
            resetSamplingState()
            let missing = Reading(detail: error.localizedDescription)
            return (FrameReadings(fps: missing, intervals: [], segment: frameWindow.segment), missing, missing)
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

    private func frames(info: String, data: String?) async -> FrameReadings {
        var options = Self.surfaces(info)
        // The cached request was sent with the counters. Only use its reply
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
                        raw = try await hdc.shell(device.id, lookup.command(for: option), timeout: 2)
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
                if cached, let source, latest > source.latest { break search }
                break
            }
        }
        guard let (current, lookup, times, latest) = candidate else {
            if source != nil { frameWindow.reset() }
            source = nil
            let hint: String
            if options.isEmpty { hint = "等待应用图层 · 请将应用切到前台" }
            else if ambiguous { hint = "存在同名图层，按图层编号未读到帧时间" }
            else { hint = "渲染服务未返回有效帧时间" }
            return FrameReadings(fps: Reading(detail: hint, layer: options.count == 1 ? options[0].name : nil),
                                 intervals: [], segment: frameWindow.segment)
        }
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
        return FrameReadings(fps: fps, intervals: intervals, segment: frameWindow.segment)
    }

    static func power(_ output: String, units: inout BatteryUnits) -> Reading {
        var fields: [String: Double] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            if line == "XPIN_PID" { break }
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, let number = Double(pair[1].trimmingCharacters(in: .whitespaces)),
                  number.isFinite else { continue }
            fields[pair[0].trimmingCharacters(in: .whitespaces)] = number
        }
        guard fields["present"] != 0 else { return Reading(detail: "设备未检测到电池") }
        let status = fields["chargingStatus"]
        let plugged = fields["pluggedType"]
        let charging = status == 1
        let external = charging || status == 3 || (plugged ?? 0) > 0
        var watts: Double?
        if let voltage = fields["voltage"], let current = fields["nowCurrent"], current != 0,
           let amperes = units.convert(current, from: .service) {
            let volts = voltage >= 1_000_000 ? voltage / 1_000_000 : voltage / 1_000
            let value = volts * abs(amperes)
            if (2...10).contains(volts), value <= (external ? 150 : 40) { watts = value }
        }
        let scale = units.scale(for: .service)
        if external {
            let label = charging ? "充电中" : "外接供电"
            return Reading(detail: watts == nil ? label : "\(label) · 电池净功率", batteryFlowWatts: watts, currentScale: scale)
        }
        guard plugged == 0, status == 0 || status == 2 else {
            return Reading(detail: "无法确认电池放电状态", currentScale: scale)
        }
        guard let watts else { return Reading(detail: "设备未提供有效电池电压或电流", currentScale: scale) }
        return Reading(value: watts, detail: "电池放电 · 整机估算", currentScale: scale)
    }
}
