import Foundation

/// The OnePlus 15 and 16 queue OFRC buffers into the game's own SurfaceView.
/// A game-capability flag and a preferred refresh rate both persist when off.
struct OnePlusGraphics: Equatable, Sendable {
    let sequence: UInt64
    let assistant: UInt64?
    let baseRate: Double?
    let mode: AndroidGraphicsProbe.Mode?

    private static let firmware = ["PLK110": "PLK110_17.0.2.301(CN01)", "PYB110": "PYB110_17.0.2.302(CN01)"]

    static func supports(_ device: TestDevice) -> Bool {
        device.platform == .android && device.manufacturer?.lowercased() == "oneplus" &&
            firmware[device.modelCode ?? ""] != nil
    }

    // Only export the current vote, its owner and the worker for that PID.
    // "PloliciesByRate" is the spelling in the device's Android 17 dump.
    static let stateCommand = """
    [ "$brand" = OnePlus ] || exit 0
    model=$(getprop ro.product.model)
    echo "model=$model"
    echo "firmware=$(getprop ro.build.display.id)"
    dumpsys -t 2 oplus_vrr_service 2>/dev/null | awk '
      $1=="CurrPkgName:" || $1=="FrontApp:" || $1=="CurPkgName:" ||
      $1=="GameName:" || $1=="Running:" || $1=="GameFps:" || $1=="Sequence:" ||
      $1=="mCurPolicy:" || $1=="CurPolicy:" || $1=="PloliciesByRate:" || $1=="PoliciesByRate:" {
        key=$1; sub(/:$/, "", key); sub(/^[^:]+: */, ""); print key "=" $0
      }'
    ps -T -p "$pid" -o PID,TID,COMM,TIME+ 2>/dev/null | awk -v p="$pid" '
      $1==p && ($3=="[GameAssistant0]" || $3=="GameAssistant0") {print "assistant=" $2; print "workerTime=" $4}'
    if [ "$model" = PYB110 ] && [ "$app" = com.miHoYo.Yuanshen ]; then (
    \(osrCommand)
    ); fi
    """

    // ColorX repeats the active OSR3D tuple roughly every 10 s. The
    // notification alone is only a request. SDS is emitted on a resize.
    // Only reduce these records from the game process, never export logs.
    static let osrCommand = #"""
    \#(AndroidGraphicsProbe.processClock)
    result=$(logcat -b main -d -v epoch --pid="$pid" colorx:D '*:S' 2>/dev/null |
      awk -v p="$pid" -v a="$app" -v start="$start" -v now="$now" '
      $2!=p || $5!="colorx" || $6!=":" || $1<start || $1>now+1 {next}
      $7=="[sr]" && $10=="OSR" {
        state=""; size=""; invalid=1
        if ($11=="[" a "]") request=$12
        else request="invalid"
        next
      }
      $7=="[OSR3D]" && $8 ~ /^\[/ {
        if ($4!="I" || NF!=14 || $9!~/^[01],$/ || $10!~/^[01],$/ || $12!="3," || $13!="1," || $14!="0]") {
          state=""; size=""; invalid=1; next
        }
        level=""
        if ($8=="[0," && $11=="0," && (request=="" || request=="[0]")) level="0"
        if ($8=="[193," && $11=="1," && (request=="" || request=="[110]")) level="1"
        if ($8=="[1," && $11=="3," && (request=="" || request=="[130]" || request=="[230]")) level="3"
        if (state!=level || thread!=$3) size=""
        thread=$3; stamp=$1; state=level; next
      }
      $7=="[OSR3DA]" && $8=="SDS" {
        size=""; invalid=1
        if ($4=="I" && $3==thread && $1>=stamp && NF==13 && $9=="->" &&
            $10~/^\[[0-9]+,$/ && $11~/^[0-9]+\],$/ && $12~/^\[[0-9]+,$/ && $13~/^[0-9]+\]$/) {
          gsub(/[\[\],]/,""); size=$10 " " $11 " " $12 " " $13
        }
      }
      END {
        if (state!="" && stamp>=now-15)
          print state, (size!="" ? size : (invalid ? "reset" : "steady"))
      }')
    [ -n "$result" ] && [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] && echo "osr=$pid $born $result"
    """#

    static func resolutionState(_ values: [String: String], package: String, picture: inout GameResolution?,
                                previous: AndroidGraphicsProbe.Snapshot?) -> GraphicsEnhancement.Resolution {
        guard values["brand"] == "OnePlus", values["model"] == "PYB110", values["firmware"] == firmware["PYB110"],
              package == "com.miHoYo.Yuanshen", let pid = values["pid"],
              let layer = picture?.layer, !layer.scene,
              let osr = values["osr"], osr.utf8.count <= 128 else { return .unknown }
        let fields = osr.split(separator: " ")
        guard (fields.count == 4 && (fields[3] == "reset" || fields[3] == "steady")) || fields.count == 7,
              fields[0] == pid,
              let born = Int(fields[1]), born > 0 else { return .unknown }
        let level: GraphicsEnhancement.Resolution
        switch fields[2] {
        case "0": return fields.count == 4 ? .off : .unknown
        case "1": level = .highResolution
        case "3": level = .superResolution
        default: return .unknown
        }
        var size: GameResolution.Upscale?
        if fields.count == 7 {
            guard let input = GameResolution.Pixels(fields[3], fields[4]),
                  let output = GameResolution.Pixels(fields[5], fields[6]),
                  output == layer.image, input.width < output.width, input.height < output.height,
                  abs(input.width * output.height - input.height * output.width) <= output.width * 2 else { return .unknown }
            size = .init(input: input, output: output)
        } else if fields[3] == "steady", let previous, previous.pid == Int(pid),
                  previous.osrBirth == born, previous.superResolution == level, previous.resolution?.layer == layer,
                  previous.readAt.duration(to: .now) < .seconds(6) {
            size = previous.resolution?.osr
        }
        picture?.upscaler = .colorX(size)
        return level
    }

    init?(_ values: [String: String], package: String) {
        guard values["brand"] == "OnePlus", Self.firmware[values["model"] ?? ""] != nil,
              values["Running"] == "true", values["GameName"] == package,
              values["CurrPkgName"] == package, values["FrontApp"] == package,
              values["CurPkgName"] == package, let policy = values["mCurPolicy"],
              values["CurPolicy"] == policy, let sequence = UInt64(values["Sequence"] ?? ""),
              let votes = Self.votes(values["PloliciesByRate"] ?? values["PoliciesByRate"]) else { return nil }
        self.sequence = sequence
        assistant = UInt64(values["assistant"] ?? "").flatMap { $0 > 0 ? $0 : nil }
        baseRate = Double(values["GameFps"] ?? "").flatMap { (1...480).contains($0) ? $0 : nil }
        switch policy {
        case "3, POLICY_MEMC":
            guard let rate = votes[3], rate > 0 else { return nil }
            mode = .init(method: 3, request: rate, source: .unknown)
        case "1, POLICY_SYSTEM":
            guard votes[3] == nil, let rate = votes[1], rate > 0, assistant != nil else { return nil }
            mode = nil
        default: return nil
        }
    }

    // On this build/game we matched GameAssistant0 to the GPU fences, FRC
    // waits and generated frames in an on/off trace. The thread survives
    // when off. Its CPU counter only tests activity, never a frame rate.
    func verifiedWorkerTicks(_ values: [String: String], package: String) -> UInt64? {
        guard mode != nil, assistant != nil, package == "com.miHoYo.Yuanshen",
              let firmware = Self.firmware[values["model"] ?? ""], values["firmware"] == firmware,
              let time = values["workerTime"], time.utf8.count <= 12,
              time.range(of: #"^[0-9]{1,6}:[0-5][0-9]\.[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
        let parts = time.split(whereSeparator: { $0 == ":" || $0 == "." })
        guard parts.count == 3, let minutes = UInt64(parts[0]),
              let seconds = UInt64(parts[1]), let ticks = UInt64(parts[2]) else { return nil }
        return (minutes * 60 + seconds) * 100 + ticks
    }

    /// Map each voting policy to its single active target, never to a
    /// supported mode whose bucket happens to be present but empty.
    private static func votes(_ text: String?) -> [Int: Int]? {
        guard let text, text.first == "{", text.last == "}", text.utf8.count <= 1024 else { return nil }
        var result: [Int: Int] = [:]
        var seen = Set<Int>()
        let entries = text.dropFirst().dropLast().replacingOccurrences(of: " ", with: "")
            .components(separatedBy: "],")
        guard entries.last?.last == "]" else { return nil }
        for (index, entry) in entries.enumerated() {
            let pair = entry.dropLast(index == entries.count - 1 ? 1 : 0).components(separatedBy: "=[")
            guard pair.count == 2, let rate = Int(pair[0]), (0...480).contains(rate), seen.insert(rate).inserted else { return nil }
            if pair[1].isEmpty { continue }
            for id in pair[1].split(separator: ",", omittingEmptySubsequences: false) {
                guard let key = Int(id), key >= 0, result.updateValue(rate, forKey: key) == nil else { return nil }
            }
        }
        return result
    }

    struct Measurement: Sendable {
        let state: AndroidGraphicsProbe.Snapshot
        let fps: Double
        let date: Date

        func applies(to current: AndroidGraphicsProbe.Snapshot, at now: Date) -> Bool {
            current.matches(state) && (0...8).contains(now.timeIntervalSince(date))
        }
    }

    /// Keep the time limit separate from the evidence. Losing a poll must
    /// invalidate a reading without causing more frequent traces.
    struct Schedule {
        private var next: ContinuousClock.Instant?

        mutating func begin(_ current: AndroidGraphicsProbe.Snapshot, after previous: AndroidGraphicsProbe.Snapshot?,
                            at now: ContinuousClock.Instant = .now) -> Bool {
            guard current.interpolation == .on, current.onePlus?.assistant != nil,
                  let previous, current.submissionRate(after: previous) != nil,
                  next.map({ $0 <= now }) ?? true else { return false }
            // Three normal two-second polls, allowing for scheduling jitter.
            next = now + .milliseconds(5600)
            return true
        }
    }

    /// A 120 Hz device ring can roll over during an automatic layer scan.
    /// AndroidFrameBatch already excludes the missing interval. Only accept
    /// its rate if a fresh, continuous run after the break corroborates it
    /// and OFRC's independent combined buffer count agrees as well.
    static func confirmsResumedWindow(_ sample: Sample, batch: FrameBatchInfo, since: Date,
                                      submissions: Double, fps: Double) -> Bool {
        guard sample.delivery?.sequence != nil, sample.continuousAndroidIntervals == true,
              let captured = sample.capturedAt, batch.lost == 1, batch.breaks.count == 1,
              let cut = batch.breaks.first, cut >= 0, cut <= batch.ends.count - 20,
              let intervals = sample.frameIntervalsNS, intervals.count == batch.ends.count,
              let last = batch.ends.last, last - batch.ends[cut] >= 400_000_000 else { return false }
        var covered = 0.0
        for (i, duration) in intervals.enumerated() {
            guard duration > 0, duration < batch.ends[i] else { return false }
            let start = batch.ends[i] - duration
            if i > 0 {
                let previous = batch.ends[i - 1]
                guard i == cut ? start > previous : start == previous else { return false }
            }
            covered += Double(duration)
        }
        let span = last - (batch.ends[0] - intervals[0])
        guard span <= 2_200_000_000, captured.timeIntervalSince(since) >= Double(span) / 1e9,
              abs(Double(intervals.count) * 1e9 / covered - fps) < 0.001 else { return false }
        let tail = last - (batch.ends[cut] - intervals[cut])
        let recent = Double(intervals.count - cut) * 1e9 / Double(tail)
        return abs(recent - fps) <= fps * 0.03 && abs(submissions - fps) <= fps * 0.03
    }

    // Restrict ftrace/print on the device before transfer. The fixed duration
    // bounds work even if the user closes the panel or the USB link goes away.
    static func configuration(pid: Int) -> String {
        let events = ["QueuePresentKHR", "onFrameAvailable - ", "wait frc finished", "Trace GPU completion fence "]
        let rules = events.map { "rules { prefix: \"B|\(pid)|\($0)\" allow: true }" }.joined(separator: "\n")
        return """
        buffers { size_kb: 256 fill_policy: DISCARD }
        data_sources { config { name: "linux.ftrace" ftrace_config {
          ftrace_events: "ftrace/print" atrace_categories: "gfx"
          print_filter {
            \(rules)
            rules { prefix: "" allow: false }
          }
        } } }
        duration_ms: 760
        """
    }

    /// Vulkan presents on one renderer, while a distinct GameAssistant
    /// thread queues generated buffers, waits for FRC and submits GPU fences.
    /// Both paths have to name the selected SurfaceView during the same window.
    static func measure(_ data: Data, state: AndroidGraphicsProbe.Snapshot, date: Date) throws -> Measurement? {
        guard state.interpolation == .on, let worker = state.onePlus?.assistant,
              let name = state.surface?.name,
              let suffix = name.range(of: #"\(BLAST\)#[0-9]+$"#, options: .regularExpression) else { return nil }
        let target = "onFrameAvailable - " + name[..<suffix.lowerBound] + "#"
        let prefix = "B|\(state.pid)|"
        let fence = "Trace GPU completion fence "
        var presents = [UInt64: [UInt64]](), frames = [UInt64: [UInt64]]()
        var queues = Set<UInt64>()
        var waits = [UInt64](), fences = [UInt64]()
        try PerfettoFrames.graphicsMarkers(data) { time, thread, text in
            guard text.hasPrefix(prefix) else { return }
            let event = text.dropFirst(prefix.count)
            if event == "QueuePresentKHR" { presents[thread, default: []].append(time) }
            if event.hasPrefix(target), let split = event.dropFirst(target.count).firstIndex(of: "("),
               let queue = UInt64(event[..<split].dropFirst(target.count)) {
                queues.insert(queue)
                frames[thread, default: []].append(time)
            }
            guard thread == worker else { return }
            if event == "wait frc finished" { waits.append(time) }
            if event.hasPrefix(fence), UInt64(event.dropFirst(fence.count)) != nil { fences.append(time) }
        }
        guard presents.count == 1, let (renderer, times) = presents.first, renderer != worker,
              queues.count == 1, frames.count == 2, let real = frames[renderer], let generated = frames[worker],
              let start = times.min(), let end = times.max(), end - start >= 350_000_000,
              end - start <= 1_000_000_000, times.count >= 10, Set(times).count == times.count,
              abs(real.count - times.count) <= 2 else { return nil }
        // Ignore partial frames at the edges, but require both paths to span
        // the measurement. No fixed relationship between their counts.
        for series in [real, generated, waits, fences] {
            guard series.count >= 6, let first = series.min(), let last = series.max(),
                  first <= start + 125_000_000, last >= end - 125_000_000 else { return nil }
        }
        let rate = Double(times.count - 1) * 1e9 / Double(end - start)
        guard rate > 0, rate <= 480 else { return nil }
        return Measurement(state: state, fps: rate, date: date)
    }
}

extension AndroidGraphicsProbe {
    func measureOnePlus(_ state: Snapshot) async throws -> OnePlusGraphics.Measurement? {
        let device = target.device
        guard !target.preview, OnePlusGraphics.supports(device), device.transportID != nil,
              let serial = device.hardwareSerial, !serial.isEmpty,
              state.interpolation == .on, state.onePlus?.assistant != nil, state.pid > 0,
              let layer = target.layer, layer == state.surface?.name else { return nil }
        let command = """
        [ "$(getprop ro.serialno)" = \(ADB.quote(serial)) ] || exit 0
        [ "$(pidof \(ADB.quote(target.package)) 2>/dev/null)" = \(state.pid) ] || exit 0
        printf '%s' \(ADB.quote(OnePlusGraphics.configuration(pid: state.pid))) | perfetto --txt -c - -o - 2>/dev/null | base64
        """
        let output = try await adb.pinned(to: device).shell(device.id, command, timeout: 3)
        try Task.checkCancellation()
        let date = Date()
        guard output.utf8.count < 540_000,
              let trace = Data(base64Encoded: Data(output.utf8.filter { $0 != 10 && $0 != 13 })),
              let measurement = try OnePlusGraphics.measure(trace, state: state, date: date),
              let after = try await read(previous: state), after.matches(state),
              let beforeFrame = state.surface?.frame, let afterFrame = after.surface?.frame,
              afterFrame > beforeFrame else { return nil }
        return measurement
    }
}
