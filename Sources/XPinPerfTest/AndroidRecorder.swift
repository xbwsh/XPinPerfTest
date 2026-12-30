import Darwin
import Foundation

/// A device-local, session-scoped ring. Only the Mac owns the next unread
/// sequence; a failed transfer cannot acknowledge anything on the device.
actor AndroidRecorder {
    init(package: String, layer: String?) {
        self.package = package
        self.layer = layer
    }
    let token = UUID().uuidString
    let package: String
    let layer: String?
    nonisolated var path: String { "/data/local/tmp/xpin-perf-" + token }
    static func flags(_ metrics: Set<OptionalMetric>) -> String {
        "b" + (metrics.isDisjoint(with: [.cpu, .hardware]) ? "" : "c") +
            (metrics.contains(.temperature) ? "t" : "") + (metrics.contains(.hardware) ? "h" : "")
    }

    func start(_ adb: ADB, _ device: String, archive: URL, metrics: Set<OptionalMetric>) async throws -> Int64 {
        let flags = Self.flags(metrics)
        _ = try await adb.shell(device, "umask 077; mkdir \(path)")
        do {
            try await adb.pushArchive(archive, to: path + "/worker.zip", device: device)
            let command = """
                cd \(path) || exit 1
                umask 077
                chmod 400 worker.zip || exit 1
                (CLASSPATH=\(path)/worker.zip nohup app_process /system/bin XPinRecorder \(token) \(ADB.quote(package)) \(ADB.quote(layer ?? "")) \(flags) </dev/null >/dev/null 2>&1 &)
                for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                    [ -f ready ] && break
                    sleep 0.15
                done
                cat ready
                """
            // Bind the worker's per-session token to the phone that actually launched it.
            let ready = try await adb.samplingShell(device, command, timeout: 6).split(whereSeparator: \.isWhitespace)
            guard ready.count == 3, let channel = UUID(uuidString: String(ready[2])), ready[0] == token,
                  let start = Int64(ready[1]), start > 0 else {
                throw CommandError.failed("设备未提供本地缓存")
            }
            self.channel = channel
            if !adb.usesSharedHost { try await open(adb, device) }
            guard try await request("ping", adb, device) == "OK\n" else { throw CommandError.failed("设备缓存握手失败") }
            return start
        } catch {
            await Task.detached { await self.stop(adb, device) }.value
            throw error
        }
    }

    private var port: UInt16?
    private var channel: UUID?
    private var target: String { "localabstract:xpin-" + (channel?.uuidString.lowercased() ?? "") }
    private var selector: [String] = []

    private func open(_ adb: ADB, _ device: String) async throws {
        let args = adb.selector(device)
        let raw = try await adb.run(args + ["forward", "tcp:0", target], timeout: 4)
        guard let value = UInt16(raw.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0 else {
            throw CommandError.failed("缓存通道不可用")
        }
        port = value
        selector = args
    }

    // ADB removes forwards on disconnect. Never remove a reused local port
    // belonging to a different session, even if the transport ID changed.
    private func close(_ adb: ADB) async {
        guard let port else { return }
        self.port = nil
        let local = "tcp:\(port)"
        if let list = try? await adb.run(["forward", "--list"], timeout: 2),
           list.split(whereSeparator: \.isNewline).contains(where: {
               let parts = $0.split(whereSeparator: \.isWhitespace)
               return parts.count == 3 && parts[1] == local && parts[2] == target
           }) {
            _ = try? await adb.run(selector + ["forward", "--remove", local], timeout: 2)
        }
    }

    func stop(_ adb: ADB, _ device: String) async {
        await close(adb)
        _ = try? await adb.shell(device, """
            cd \(path) || exit 0
            : > stop
            if [ ! -f ready ]; then rm -f worker.zip stop; rmdir \(path) 2>/dev/null; fi
            """, timeout: 3)
    }

    func pull(_ adb: ADB, _ device: String, from: Int, metrics: Set<OptionalMetric>) async throws -> String {
        if selector != adb.selector(device) { await close(adb) }
        for _ in 0..<2 {
            try Task.checkCancellation()
            if !adb.usesSharedHost, port == nil { try await open(adb, device) }
            do {
                return try await request("\(Self.flags(metrics)) \(from)", adb, device)
            } catch {
                try Task.checkCancellation()
                await close(adb)
                if let status = try? await adb.shell(device, "[ -f \(path)/ready ] || echo EXPIRED"),
                   status.contains("EXPIRED") { return "EXPIRED" }
            }
        }
        throw CommandError.failed("缓存通道中断")
    }

    private func request(_ command: String, _ adb: ADB, _ device: String) async throws -> String {
        let request = "\(token) \(command)\n"
        if adb.usesSharedHost, let channel {
            return try await adb.sharedDevice(device).recorder(channel: channel, message: request)
        }
        guard let port else { throw CommandError.failed("缓存通道未建立") }
        let message = Array(request.utf8)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try Self.exchange(port, message) })
            }
        }
    }

    private static func exchange(_ port: UInt16, _ message: [UInt8]) throws -> String {
        let failure = CommandError.failed("缓存传输失败")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw failure }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0, Darwin.send(fd, message, message.count, 0) == message.count else { throw failure }
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while ContinuousClock.now < deadline && reply.count < 8 * 1024 * 1024 {
            let count = Darwin.recv(fd, &chunk, chunk.count, 0)
            if count == 0, !reply.isEmpty, let value = String(data: reply, encoding: .utf8) { return value }
            guard count > 0 else { throw failure }
            reply.append(contentsOf: chunk.prefix(count))
        }
        throw failure
    }
}

struct DeviceRecord: Sendable {
    let seq: Int
    let clock: Int64
    let flags: String
    let data: String
    let windows: [(String,[Int64])]
    init?(_ line: Substring, token: String) {
        let f = line.split(separator: "|", omittingEmptySubsequences: false)
        guard f.count == 8, f[0] == "XP1", f[1] == token, f[7] == "end",
              let seq = Int(f[2]), seq >= 0, let clock = Int64(f[3]), clock > 0,
              ["b","bc","bt","bct","bch","bcth"].contains(String(f[4])),
              let bytes = Data(base64Encoded: String(f[5])), let data = String(data: bytes, encoding: .utf8) else { return nil }
        var windows: [(String,[Int64])] = []
        for window in f[6].split(separator: ";") {
            let fields = window.split(separator: ",")
            guard fields.count >= 2, let name = Data(base64Encoded: String(fields[0])),
                  let layer = String(data: name, encoding: .utf8), !layer.isEmpty else { return nil }
            let times = fields.dropFirst().compactMap { Int64($0) }
            guard times.count == fields.count - 1, times[0] > 0, times.last != Int64.max,
                  zip(times,times.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
            windows.append((layer,times))
        }
        self.seq = seq
        self.clock = clock
        self.data = data
        self.flags = String(f[4])
        self.windows = windows
    }
}

enum CacheReplyError: Error {
    case incomplete, invalidRecord, gapOrClock
}

struct CacheRetry {
    private var malformed = 0
    private var empty = 0
    private(set) var deadline = ContinuousClock.now.advanced(by: .seconds(120))

    mutating func received(rows: Int) -> Bool {
        malformed = 0
        if rows > 0 {
            empty = 0
            deadline = ContinuousClock.now.advanced(by: .seconds(120))
        } else {
            empty += 1
        }
        return empty < 5
    }

    mutating func shouldWait(after error: Error, now: ContinuousClock.Instant = .now) -> Bool {
        if error is CacheReplyError { malformed += 1 }
        return malformed < 3 && now < deadline
    }
}

struct DeviceRing: Sendable {
    let token: String
    let origin: Int64
    private(set) var next = 0
    private var previous: Int64 = 0
    private var batch = AndroidFrameBatch()
    private var counters = AndroidCounters()
    private var units = BatteryUnits()

    init(token: String, origin: Int64) {
        self.token = token
        self.origin = origin
    }

    mutating func decode(_ response: String, revision: Int, offset: Double, latency: Double) throws -> [Sample] {
        let lines = response.split(whereSeparator: \.isNewline)
        let header = lines.first?.split(separator: " ") ?? []
        guard header.count == 3, header[0] == "XPHEAD", header[1] == token,
              let head = Int(header[2]), head >= 0, head < Int.max - 1, lines.last == "XPEND"
        else { throw CacheReplyError.incomplete }
        guard head >= next else { return [] }
        var rows: [Int:DeviceRecord] = [:]
        for line in lines.dropFirst().dropLast() {
            guard let row = DeviceRecord(line, token: token), row.seq <= head else {
                throw CacheReplyError.invalidRecord
            }
            rows[row.seq] = row
        }
        // Validate the entire transaction before mutating any sampling baseline.
        let first = max(next, head - 119)
        var last = previous
        for i in first...head {
            guard let r = rows[i], r.clock >= origin, r.clock > last else {
                throw CacheReplyError.gapOrClock
            }
            last = r.clock
        }
        let lost = first - next
        if lost > 0 { batch.reset(); counters = AndroidCounters() }
        var result: [Sample] = []
        for i in first...head {
            guard let r = rows[i] else { continue }
            if r.data.hasPrefix("XPIN_RESUMED=1\n") {
                batch.reset()
                counters = AndroidCounters()
            }
            for (layer, times) in r.windows { batch.add(times, layer: layer) }
            if r.windows.isEmpty { batch.unavailable("设备未返回图层帧时间", layer: batch.layer) }
            let frames = batch.take()
            let cpuOn = r.flags.contains("c"), tempOn = r.flags.contains("t")
            if !cpuOn { counters = AndroidCounters() }
            let snapshot = cpuOn ? counters.read(r.data, details: r.flags.contains("h"), time: Double(r.clock) / 1e9) : nil
            var power = Sampler.parsePower(r.data, temperature: tempOn, units: &units,
                                           timestamp: Double(r.clock) / 1e9)
            power.tagAndroidPower(at: Double(r.clock) / 1e9)
            let age = Double(last - r.clock) / 1e9
            var sample = Sample(id: 0, seconds: offset + Double(r.clock - origin) / 1e9,
                                fps: frames.fps, fpsRevision: revision, cpu: snapshot?.cpu ?? .disabled, power: power,
                                frameIntervalsNS: frames.intervals, continuousAndroidIntervals: true,
                                frameSegment: frames.segment, batchInfo: frames.info,
                                cpuRequested: cpuOn, temperatureRequested: tempOn, hardware: snapshot?.hardware)
            sample.delivery = DeliveryInfo(source: "Android 内存缓存", sequence: i, latency: i == head ? latency : nil,
                buffered: age, recovered: i < head, missing: i == first ? lost : 0)
            result.append(sample)
            next = i + 1
            previous = r.clock
        }
        return result
    }
}
