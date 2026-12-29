import Darwin
import Foundation
import XPinCore

/// One foreground HDC shell schedules all measurements on the phone. Some
/// retail systems strip service output when hidumper is piped or redirected.
/// Keep it on the shell's stdout and frame each complete second there.
final class HarmonyStream: Sendable {
    struct Checkpoint: Sendable {
        let window: FrameWindow
        let measured: Double
    }

    struct Row: Sendable {
        var sample: Sample
        let sampledAt: Date
        let reselect: Bool
        let checkpoint: Checkpoint
        let latency: Double
        let joined: Bool
    }

    enum Failure: Error { case identity, invalidClock, incomplete }

    let inbox = SampleInbox<Row>()
    private let process = Process()

    init(hdc: HDC, device: TestDevice, package: String, target: HarmonySampler.StreamTarget?,
         cpu: Bool, revision: Int, start: Double, previous: Checkpoint? = nil) throws {
        guard let identity = device.hardwareSerial, HDC.identity(from: identity) == identity,
              !device.id.isEmpty, !device.id.hasPrefix("-") else { throw Failure.identity }
        let token = UUID().uuidString
        let command = try Self.command(package: package, target: target, cpu: cpu, token: token)
        let pipe = Pipe()
        process.executableURL = hdc.executable
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("hdc").standardizedFileURL
        process.arguments = (hdc.executable.standardizedFileURL == bundled ? ["-p"] : []) +
                            ["-t", device.id, "shell", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let decoder = Decoder(token: token, identity: identity, target: target, cpu: cpu, revision: revision,
                              start: start, opened: ProcessInfo.processInfo.systemUptime, wall: Date(), previous: previous)
        try process.run()
        try? pipe.fileHandleForWriting.close()
        DispatchQueue(label: "XPinPerfTest.hdc.samples", qos: .userInitiated).async { [inbox, process] in
            let input = pipe.fileHandleForReading
            defer {
                try? input.close()
                if process.isRunning { process.terminate() }
            }
            do {
                var reader = decoder
                var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
                var bytes = [UInt8](repeating: 0, count: 32_768)
                var deadline = ProcessInfo.processInfo.systemUptime + 5
                while true {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else { throw CommandError.timeout }
                    let ready = poll(&fd, 1, Int32(ceil(remaining * 1000)))
                    if ready < 0 && errno == EINTR { continue }
                    guard ready > 0 else { throw CommandError.timeout }
                    let n = Darwin.read(fd.fd, &bytes, bytes.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Failure.incomplete }
                    let now = ProcessInfo.processInfo.systemUptime
                    try reader.receive(Data(bytes.prefix(n)), at: now) { row, acquired in
                        deadline = now + 20
                        guard inbox.send(row, acquired: acquired, now: now) else { throw CancellationError() }
                    }
                }
            } catch { inbox.finish(error) }
        }
    }

    func close() {
        inbox.finish()
        if process.isRunning { process.terminate() }
    }

    static func command(package: String, target: HarmonySampler.StreamTarget?, cpu: Bool, token: String) throws -> String {
        guard HDC.validBundle(package), UUID(uuidString: token) != nil else { throw Failure.identity }
        let lookup = target.map { $0.lookup.command(for: $0.surface) } ?? ":"
        return """
        # This shell lives on one transport. Authenticate each new process,
        # including every reconnect. Avoid an extra bm process on each tick.
        uid=$(bm get -u) || exit
        zone=$(date +%z) || exit
        clock_ms() {
            raw=$EPOCHREALTIME
            case "$raw" in
                *.*) us=${raw#*.}000; ms=${raw%.*}${us:0:3} ;;
                *) ms=$(date +%s%3N) || exit ;;
            esac
            [ "${#ms}" = 13 ] || exit
        }
        clock_ms
        next=$ms
        n=0
        while :; do
            clock_ms
            stamp=$ms
            echo "XPIN_BEGIN_\(token) $n $stamp" || exit
            echo "$uid"
            echo "XPIN_ZONE=$zone" || exit
            \(cpu ? "read -r counters < /proc/stat && echo \"$counters\"" : ":")
            \(HarmonySampler.batteryCommand)
            echo XPIN_PID || exit
            pidof \(package)
            hidumper -s 10 -a surface
            echo
            echo XPIN_FRAMES || exit
            \(lookup)
            echo
            clock_ms
            end=$ms
            echo "XPIN_END_\(token) $n $end" || exit
            n=$((n+1))
            next=$((next+1000))
            left=$((next-end))
            if [ "$left" -le 0 ]; then
                next=$end
            elif [ "$left" -le 1000 ]; then
                delay=$((1000+left%1000))
                sleep "$((left/1000)).${delay#1}" || exit
            else
                exit
            fi
        done
        """
    }

    struct Decoder {
        let token: String
        let identity: String
        let target: HarmonySampler.StreamTarget?
        let cpu: Bool
        let revision: Int
        let start: Double
        let opened: Double
        let wall: Date
        private var pending = Data()
        private var lines = ""
        private var number = 0
        private var origin: Int64?
        private var previousEnd: Int64?
        private var hostOrigin = 0.0
        private var window = FrameWindow()
        private var resume: Checkpoint?
        private var counters: CPUCounters?
        private var units = BatteryUnits()

        init(token: String, identity: String, target: HarmonySampler.StreamTarget?, cpu: Bool,
             revision: Int, start: Double, opened: Double, wall: Date, previous: Checkpoint? = nil) {
            self.token = token
            self.identity = identity
            self.target = target
            self.cpu = cpu
            self.revision = revision
            self.start = start
            self.opened = opened
            self.wall = wall
            self.resume = previous
        }

        // Keep partial UTF-8 and partial records across reads. Validate the
        // identity, cursor and clock before mutating any measurement baseline.
        mutating func receive(_ chunk: Data, at now: Double, emit: (Row, Double) throws -> Void) throws {
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                guard let raw = String(data: pending[..<end], encoding: .utf8) else { throw Failure.incomplete }
                pending.removeSubrange(...end)
                let line = raw.replacingOccurrences(of: "\r", with: "")
                if line.hasPrefix("XPIN_END_\(token) ") {
                    let row = try decode(line, now: now)
                    lines.removeAll(keepingCapacity: true)
                    try emit(row, start + row.sample.seconds)
                } else {
                    lines.append(line)
                    lines.append("\n")
                    guard lines.utf8.count <= 1024 * 1024 else { throw Failure.incomplete }
                }
            }
            guard pending.count <= 1024 * 1024 else { throw Failure.incomplete }
        }

        private mutating func decode(_ footer: String, now: Double) throws -> Row {
            let prefix = "XPIN_BEGIN_\(token) \(number) "
            let suffix = "XPIN_END_\(token) \(number) "
            guard lines.hasPrefix(prefix), footer.hasPrefix(suffix),
                  let lineEnd = lines.firstIndex(of: "\n"),
                  let stamp = Int64(lines[..<lineEnd].dropFirst(prefix.count)),
                  let end = Int64(footer.dropFirst(suffix.count)),
                  (1_000_000_000_000...9_999_999_999_999).contains(stamp),
                  end >= stamp, end - stamp <= 5_000, end > (previousEnd ?? 0), stamp >= (previousEnd ?? 0),
                  let battery = lines.range(of: "\nXPIN_ZONE="),
                  let pid = lines.range(of: "\nXPIN_PID\n"),
                  let frames = lines.range(of: "\nXPIN_FRAMES\n"),
                  lineEnd < battery.lowerBound, battery.upperBound < pid.lowerBound, pid.upperBound <= frames.lowerBound
            else { throw Failure.incomplete }
            guard HDC.identity(from: String(lines[lineEnd..<battery.lowerBound])) == identity else { throw Failure.identity }
            // Anchor once at the completion of the first frame query. Do not
            // count shell startup or measurement time as buffered delivery.
            if origin == nil { origin = end; hostOrigin = now }
            let measured = hostOrigin + Double(end - (origin ?? end)) / 1000
            guard measured <= now + 0.5 else { throw Failure.invalidClock }
            let batteryData = String(lines[battery.lowerBound..<pid.lowerBound])
            let surfaces = HarmonySampler.surfaces(String(lines[pid.lowerBound..<frames.lowerBound]))
            let times = target.map { HarmonySampler.timestamps(String(lines[frames.upperBound...]), name: $0.surface.name) } ?? []
            let reading: FrameReadings
            let reselect: Bool
            var joined = false
            if let target,
               let verified = surfaces.first(where: { $0.node == target.surface.node && $0.name == target.surface.name }),
               target.lookup == .node || verified.nameIsUnique, !times.isEmpty {
                if let resume {
                    let key = "\(verified.node)/\(verified.name)"
                    joined = resume.window.overlaps(times, layer: key)
                    if joined || resume.window.retainsSuffix(times, layer: key, elapsed: measured - resume.measured) {
                        // FrameWindow marks a missing prefix and never bridges
                        // the previous timestamp to a rolled-over first point.
                        window = resume.window
                    }
                }
                reading = HarmonySampler.frameReading(verified, times: times, frameWindow: &window)
                reselect = Set(surfaces.map(\.node)) != target.nodes
            } else {
                window.reset()
                let hint = surfaces.isEmpty ? "等待应用图层 · 请将应用切到前台" : "正在重新匹配应用图层"
                reading = FrameReadings(fps: Reading(detail: hint), intervals: [], segment: window.segment)
                reselect = target != nil || !surfaces.isEmpty
            }
            let power = HarmonySampler.powerBatch(batteryData, units: &units)
            let ticks = cpu ? batteryData.split(whereSeparator: \.isNewline).first { $0.hasPrefix("cpu ") } : nil
            let load = cpu ? CPUCounters.reading(String(ticks ?? ""), baseline: &counters) : Reading.disabled
            let sample = Sample(id: 0, seconds: measured - start,
                                fps: reading.fps, fpsRevision: revision, cpu: load,
                                lowFPS: Reading(detail: reading.fps.value == nil ? reading.fps.detail : "等待 100 个有效帧间隔"),
                                power: power, frameIntervalsNS: reading.intervals, frameSegment: reading.segment,
                                batchInfo: reading.info, cpuRequested: cpu, temperatureRequested: false,
                                gameOutput: reading.geometry?.output, gameDisplay: reading.geometry?.display)
            previousEnd = end
            resume = nil
            number += 1
            return Row(sample: sample, sampledAt: wall.addingTimeInterval(measured - opened), reselect: reselect,
                       checkpoint: Checkpoint(window: window, measured: measured), latency: Double(end - stamp) / 1000, joined: joined)
        }
    }
}
