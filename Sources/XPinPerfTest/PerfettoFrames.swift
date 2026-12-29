import Foundation

/// Small, read-only decoder for the FrameTimeline and ClockSnapshot fields of
/// a plain Perfetto Trace. Other producers and unknown extensions are skipped.
/// See AOSP protos/perfetto/trace/{trace_packet,android/frame_timeline_event}.proto.
enum PerfettoFrames {
    private static var malformed: CommandError { .failed("Perfetto 轨迹截断或格式不兼容") }
    private struct Wire {
        var data: ArraySlice<UInt8>
        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, data.count >= n else { throw malformed }
            defer { data = data.dropFirst(n) }
            return data.prefix(n)
        }
        mutating func number() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard let b = data.popFirst(), shift < 63 || b < 2 else { throw malformed }
                result |= UInt64(b & 127) << shift
                if b < 128 { return result }
            }
            throw malformed
        }
        mutating func next() throws -> (Int, UInt64, ArraySlice<UInt8>)? {
            if data.isEmpty { return nil }
            let tag = try number()
            guard tag >= 8, tag <= UInt32.max else { throw malformed }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0: return (field, try number(), [])
            case 1: _ = try take(8)
            case 2:
                let size = try number()
                guard size <= data.count else { throw malformed }
                return (field, 0, try take(Int(size)))
            case 5: _ = try take(4)
            default: throw malformed
            }
            return (field, 0, [])
        }
    }

    private struct Display {
        var token: UInt64
        var start: Int64
        var clock: UInt64
    }
    private struct Decoder {
        let pid: Int
        var offsets: [Int64] = []
        var surfaces: [String: Set<UInt64>] = [:]
        var otherProcesses = Set<String>()
        var started: [UInt64: Display] = [:]
        var ends: [UInt64: (Int64, UInt64)] = [:]
        var displayPIDs = Set<UInt64>()
        var ftrace: [ArraySlice<UInt8>] = []

        mutating func snapshot(_ bytes: ArraySlice<UInt8>) throws {
            var snapshot = Wire(data: bytes)
            var boot: Int64?, mono: Int64?
            while let (field, _, b) = try snapshot.next() {
                guard field == 1 else { continue }
                var clock = Wire(data: b)
                var id: UInt64 = 0, time: UInt64 = 0, unit: UInt64 = 1
                while let (key, n, _) = try clock.next() {
                    switch key {
                    case 1: id = n
                    case 2: time = n
                    case 4: unit = n
                    default: break
                    }
                }
                guard (id == 3 || id == 6), time > 0, unit > 0,
                      time <= UInt64(Int64.max) / unit else { continue }
                if id == 6 { boot = Int64(time * unit) }
                if id == 3 { mono = Int64(time * unit) }
            }
            if let boot, let mono { offsets.append(boot - mono) }
        }

        mutating func packet(_ bytes: ArraySlice<UInt8>) throws {
            var p = Wire(data: bytes)
            var timestamp: UInt64 = 0, clock: UInt64 = 6
            var frame: ArraySlice<UInt8>?
            while let (field, n, b) = try p.next() {
                switch field {
                case 1: ftrace.append(b)
                case 6: try snapshot(b)
                case 8: timestamp = n
                case 58: clock = n
                case 76: frame = b
                case 50: throw CommandError.failed("本机核验需要未压缩的 Perfetto 轨迹")
                default: break
                }
            }
            guard let frame else { return }
            guard timestamp > 0, let ts = Int64(exactly: timestamp) else { throw malformed }
            var event = Wire(data: frame)
            while let (kind, _, e) = try event.next() {
                // Expected slices and producer finish times are not display times.
                guard kind == 2 || kind == 4 || kind == 5 else { continue }
                var part = Wire(data: e)
                var values: [Int: UInt64] = [:]
                var name: String?
                while let (key, n, b) = try part.next() {
                    if key <= 11 { values[key] = n }
                    if kind == 4 && key == 5 && b.count <= 2048 { name = String(bytes: b, encoding: .utf8) }
                }
                guard let cookie = values[1] else { throw malformed }
                if kind == 5 {
                    guard let display = started.removeValue(forKey: cookie) else { continue }
                    guard display.clock == clock, display.start < ts, ends[display.token] == nil else { throw malformed }
                    ends[display.token] = (ts, clock)
                } else if kind == 2, let token = values[2], token <= Int64.max,
                          (1...3).contains(values[4] ?? 0) {
                    guard started[cookie] == nil else { throw malformed }
                    if let sf = values[3], sf > 0 { displayPIDs.insert(sf) }
                    started[cookie] = Display(token: token, start: ts, clock: clock)
                } else if kind == 4, let name, !name.isEmpty {
                    // A contradictory PID is evidence against using a fallback
                    // latch for this name, even if the layer was dropped.
                    if let owner = values[4], owner != UInt64(pid) {
                        otherProcesses.insert(name)
                    } else if values[4] == UInt64(pid), values[11] != 0,
                              (1...3).contains(values[6] ?? 0), let token = values[3],
                              token <= Int64.max {
                        surfaces[name, default: []].insert(token)
                    }
                }
            }
        }

        func prints(thread: UInt64? = nil, _ visit: (UInt64, UInt64, String) throws -> Void) throws {
            for bytes in ftrace {
                try Task.checkCancellation()
                var bundle = Wire(data: bytes)
                while let (key, n, b) = try bundle.next() {
                    if key == 3 && n != 0 { throw CommandError.failed("Perfetto 图形事件有丢失，请重新核验") }
                    guard key == 2 else { continue }
                    var event = Wire(data: b)
                    var ts: UInt64 = 0, tid: UInt64 = 0
                    var printData: ArraySlice<UInt8>?
                    while let (field, number, bytes) = try event.next() {
                        if field == 1 { ts = number }
                        if field == 2 { tid = number }
                        if field == 3 { printData = bytes }
                    }
                    guard thread == nil || tid == thread, ts > 0, tid > 0, let printData else { continue }
                    var printEvent = Wire(data: printData)
                    while let (id, _, name) = try printEvent.next() {
                        guard id == 2, name.count <= 4096,
                              let text = String(bytes: name, encoding: .utf8)?.trimmingCharacters(in: .newlines) else { continue }
                        try visit(ts, tid, text)
                    }
                }
            }
        }

        // Android games using SurfaceView may omit application FrameTimeline
        // slices. Pair the target layer's latch with its enclosing SF commit
        // on the compositor's own thread. Only a completed actual display
        // slice for that very token can supply a presentation timestamp.
        func latched(_ layer: String) throws -> Set<UInt64> {
            guard displayPIDs.count == 1, let sf = displayPIDs.first,
                  layer.range(of: "#[0-9]+$", options: .regularExpression) != nil else { return [] }
            enum Marker { case begin(UInt64?), end, latch }
            var markers: [(UInt64, Marker)] = []
            let begin = "B|\(sf)|", commit = begin + "commit ", end = "E|\(sf)"
            let latch = "I|\(sf)|latchBuffer \(layer) - "
            try prints(thread: sf) { ts, _, text in
                if text.hasPrefix(begin) {
                    let token = text.hasPrefix(commit) ? UInt64(text.dropFirst(commit.count)) : nil
                    markers.append((ts, .begin(token)))
                } else if text == end || text == "E" {
                    markers.append((ts, .end))
                } else if text.hasPrefix(latch), UInt64(text.dropFirst(latch.count)) != nil {
                    markers.append((ts, .latch))
                }
                guard markers.count < 300_000 else { throw malformed }
            }
            var tokens = Set<UInt64>()
            var stack: [(token: UInt64?, latched: Bool)] = []
            for (_, marker) in markers.sorted(by: { $0.0 < $1.0 }) {
                switch marker {
                case .begin(let token): stack.append((token, false))
                case .latch:
                    if !stack.isEmpty { stack[stack.count - 1].latched = true }
                case .end:
                    if let closed = stack.popLast(), closed.latched, let token = closed.token {
                        tokens.insert(token)
                    }
                }
            }
            return tokens
        }
    }

    /// Only for a bounded, on-device filtered graphics trace. Reuse the
    /// frame verification decoder and the same lost-event rejection.
    static func graphicsMarkers(_ data: Data, visit: (UInt64, UInt64, String) throws -> Void) throws {
        guard !data.isEmpty, data.count <= 384 * 1024 else { throw malformed }
        var trace = Wire(data: Array(data)[...])
        var decoder = Decoder(pid: 0)
        while let (field, _, bytes) = try trace.next() {
            if field == 1 { try decoder.packet(bytes) }
        }
        try decoder.prints(visit)
    }

    /// Android BatteryCounters uses microamps and microvolts. Only combine
    /// fields in one aggregate battery packet, preserving its native BOOTTIME.
    static func power(_ trace: Data) throws -> [BatteryPoll] {
        guard !trace.isEmpty, trace.count <= 16 * 1024 * 1024 else { throw malformed }
        var trace = Wire(data: Array(trace)[...])
        var result: [BatteryPoll] = []
        var packets = 0
        while let (field, _, bytes) = try trace.next() {
            guard field == 1 else { continue }
            packets += 1
            guard packets <= 250_000 else { throw malformed }
            if packets % 512 == 0 { try Task.checkCancellation() }
            var packet = Wire(data: bytes)
            var stamp: UInt64 = 0, clock: UInt64 = 6
            var block: ArraySlice<UInt8>?
            while let (tag, n, b) = try packet.next() {
                if tag == 8 { stamp = n }
                if tag == 58 { clock = n }
                if tag == 38 { block = b }
            }
            guard let block, clock == 6, stamp > 0, stamp <= Int64.max else { continue }
            var battery = Wire(data: block)
            var current: Double?, voltage: Double?, named = false
            while let (tag, n, b) = try battery.next() {
                if tag == 3 { current = Double(Int64(bitPattern: n)) }
                if tag == 7 { voltage = Double(Int64(bitPattern: n)) }
                if tag == 5 && !b.isEmpty { named = true }
            }
            guard !named, let current, current != 0, let voltage, (2e6...10e6).contains(voltage) else { continue }
            let w = abs(current * voltage) / 1e12
            guard w <= 40 else { continue }
            result.append(.init(clock: .androidBoot, at: Double(stamp) / 1e9, watts: w))
        }
        return result
    }

    static func parse(_ trace: Data, pid: Int, layer: String) throws -> (times: [Int64], viaLatch: Bool) {
        guard pid > 0, !layer.isEmpty, !trace.isEmpty, trace.count <= 16 * 1024 * 1024 else { throw malformed }
        var wire = Wire(data: Array(trace)[...])
        var decoder = Decoder(pid: pid)
        var packets = 0
        while let (field, _, b) = try wire.next() {
            if field == 1 {
                packets += 1
                guard packets <= 250_000 else { throw malformed }
                if packets % 512 == 0 { try Task.checkCancellation() }
                try decoder.packet(b)
            }
        }
        // A name without the SF node suffix is accepted only if unambiguous.
        let base = layer.replacingOccurrences(of: "#[0-9]+$", with: "", options: .regularExpression)
        guard !decoder.otherProcesses.contains(layer), !decoder.otherProcesses.contains(base) else {
            throw CommandError.failed("Perfetto 中的同名图层属于其他进程，已放弃核验")
        }
        let names = decoder.surfaces.keys.filter { $0 == layer || $0 == base }
        let tokens: Set<UInt64>
        if names.count == 1, let name = names.first, let direct = decoder.surfaces[name] {
            tokens = direct
        } else if names.isEmpty {
            tokens = try decoder.latched(layer)
        } else {
            throw CommandError.failed("Perfetto 存在多个同名图层，无法唯一定位")
        }
        guard !tokens.isEmpty else {
            throw CommandError.failed("Perfetto 未提供目标进程、同一图层的 FrameTimeline 帧。部分游戏图层不支持此项。")
        }
        let stable = decoder.offsets.first.flatMap { offset -> Int64? in
            guard offset >= 0, decoder.offsets.allSatisfy({ $0 >= 0 && abs($0 - offset) <= 1_000_000 }) else { return nil }
            return offset
        }
        var timestamps = Set<Int64>()
        for token in tokens {
            guard let (end, clock) = decoder.ends[token] else { continue }
            if clock == 3 { timestamps.insert(end); continue }
            guard clock == 6, let offset = stable, offset < end else {
                throw CommandError.failed("Perfetto 缺少稳定的设备时钟映射，无法对齐")
            }
            timestamps.insert(end - offset)
        }
        guard !timestamps.isEmpty else { throw CommandError.failed("Perfetto 没有返回对应的实际显示帧") }
        return (timestamps.sorted(), names.isEmpty)
    }
}
