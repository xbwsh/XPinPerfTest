import Foundation

/// Live system switches. Never added to the recording or its statistics.
struct GraphicsEnhancement: Equatable, Sendable {
    enum Status: String, Sendable {
        case on = "已开启", off = "未开启", unknown = "未知"
    }

    var interpolation: Status = .unknown
    var superResolution: Status = .unknown
}

/// Android graphics probes. All settings are filtered on the phone. Never infer an
/// active feature from supported modes, a game whitelist, resolution or Hz.
struct AndroidGraphicsProbe: Sendable {
    struct Target: Hashable, Sendable {
        let device: TestDevice
        let package: String
        let layer: String?
        let record: UUID
        let revision: Int
        var preview = false
    }

    let adb: ADB
    let target: Target

    // Bound vendor events to this incarnation of the game, even after
    // Android reuses a PID. Logcat uses wall time, procfs uses boot ticks.
    static let processClock = #"""
    now=$(date +%s)
    read up rest < /proc/uptime
    hz=$(getconf CLK_TCK 2>/dev/null)
    born=$(awk '{sub(/^.*\) /,"");print $20}' /proc/"$pid"/stat 2>/dev/null)
    start=$(awk -v now="$now" -v up="$up" -v hz="$hz" -v born="$born" 'BEGIN {
      if (hz+0>0 && born+0>0 && up+0>=born/hz) printf "%.3f", now-up+born/hz
    }')
    [ -n "$start" ] || exit 0
    """#

    private static func gameCube(_ manufacturer: String?) -> Bool {
        ["vivo", "iqoo"].contains(manufacturer?.lowercased() ?? "")
    }

    static func supports(_ device: TestDevice) -> Bool {
        device.platform == .android && (gameCube(device.manufacturer) || OnePlusGraphics.supports(device) ||
                                       RedmiGraphics.supports(device))
    }

    /// MagicOS can identify the foreground game on models where no
    /// enhancement state is available.
    static func canPreviewForeground(_ device: TestDevice) -> Bool {
        supports(device) || (device.platform == .android && device.manufacturer?.lowercased() == "honor")
    }

    /// Hardware identity is independent of the active game and its processing path.
    /// A version such as iQOO0301_DPIC1.0_Q3.0 names the display IC directly.
    static func chipName(for device: TestDevice) -> String? {
        if RedmiGraphics.supports(device) { return "D2" }
        guard device.platform == .android, gameCube(device.manufacturer) else { return nil }
        if let version = device.displayICVersion {
            guard version.range(of: #"^iQOO[0-9]+_DPIC[0-9]+\.[0-9]+_Q[1-9][0-9]?\.0$"#,
                                options: .regularExpression) != nil,
                  let suffix = version.split(separator: "_").last else { return nil }
            return String(suffix.dropLast(2))
        }
        // Exact retail variants only, never infer the active route from this fallback.
        switch (device.modelCode, device.model) {
        case ("V2408A", "iQOO 13"): return "Q2"
        case ("V2546A", "iQOO 15 Ultra"): return "Q3"
        case ("V2606A", "iQOO 16"): return "Q4"
        default: return nil
        }
    }

    /// Q3 and Q4 use the same Picasso / VNSS status fields, even when their
    /// frame presets differ. A profile only selects how to read runtime signals.
    private enum GameCubeProfile {
        case nova, picasso, unknown

        init(chip: String?) {
            switch chip {
            case "Q2": self = .nova
            case "Q3", "Q4": self = .picasso
            default: self = .unknown
            }
        }
    }

    struct Snapshot: Sendable {
        let pid: Int
        let package: String
        let state: GraphicsEnhancement
        var redmiClock: Int?
        let readAt = ContinuousClock.now

        // OriginOS changes the controller and SR flags in separate transactions.
        func needsConfirmation(after prior: Snapshot?, for target: Target) -> Bool {
            guard target.preview, let chip = AndroidGraphicsProbe.chipName(for: target.device),
                  chip == "Q4" || chip == "Q2", let prior, pid == prior.pid,
                  package == "com.miHoYo.Yuanshen", prior.package == package,
                  prior.readAt.duration(to: readAt) < .seconds(6),
                  prior.state.interpolation != .unknown, prior.state.superResolution != .unknown else { return false }
            return state.interpolation == .unknown || state.superResolution == .unknown
        }
    }

    private static func focusQuery(preview: Bool) -> String {
        """
        printf 'serial=%s\\n' "$(getprop ro.serialno)"
        brand=$(getprop ro.product.manufacturer)
        printf 'brand=%s\\n' "$brand"
        focus=$(dumpsys -t 2 activity activities 2>/dev/null | awk '/topResumedActivity=|mResumedActivity:|ResumedActivity:/ && index($0, "/") {print; exit}')
        \(preview ? #"[ -n "$focus" ] || focus=$(dumpsys -t 1 window windows 2>/dev/null | awk '/mCurrentFocus=|mFocusedApp=/ && index($0, "/") {print; exit}')"# : "")
        printf 'focus=%s\\n' "$focus"
        """
    }

    // Only the visible buffer owner and Picasso role are needed to
    // disambiguate app surfaces. No geometry or frame counters leave the device.
    private static let visibleLayers = #"""
    dumpsys -t 2 SurfaceFlinger 2>/dev/null |
      grep -F -e "Layer [" -e "visible " -e "nameFlags=" |
      awk -v app="$app" '
        /^ *Layer \[[0-9]+\] / {
          name=""
          if (index($0,app) && index($0,"SurfaceView")) {
            name=$0; sub(/^ *Layer \[[0-9]+\] /,"",name)
          }
          next
        }
        name!="" && $1=="visible" && $3~/^buffer=[0-9]+$/ {buf[name]=substr($3,8)}
        name!="" && index($0,"nameFlags=") {
          if ($0~/Picasso/) role[name]=($0~/PicassoColorSync/ ? "color" : "skip")
          name=""
        }
        END {
          for (n in buf) if (role[n]!="skip")
            print "appLayer=" buf[n], (role[n]=="color" ? "color" : "game"), n
        }'
    """#

    static func command(package: String, onePlus: Bool = false, preview: Bool = false,
                        honor: Bool = false, chip: String? = nil, redmiSince: Int? = nil) -> String {
        // Only pass an extracted, validated package name to pidof.
        let application = preview && package.isEmpty ? """
        app=$(printf '%s\\n' "$focus" | awk '{
          for (i=1; i<NF; i++) if ($i ~ /^u[0-9]+$/) {
            split($(i+1), a, "/"); if (a[1] ~ /^[A-Za-z0-9_]+([.][A-Za-z0-9_]+)+$/) print a[1]; exit
          }
        }')
        [ -n "$app" ] || exit 0
        """ : "app=\(ADB.quote(package))"
        let keys = "^(current_game_package|gamecube_frame_interpolation|gamecube_frame_interpolation_for_sr|nova_memc_status|nova_sr_status|vivo_sr_status|sdk_game_scene)="
        let vendor: String
        if chip == "D2" {
            vendor = RedmiGraphics.query(since: redmiSince)
        } else if honor {
            vendor = HonorGraphics.stateCommand
        } else if onePlus {
            vendor = OnePlusGraphics.stateCommand
        } else {
            let filter = chip == "Q2" ? Q2Graphics.settingsFilter(keys: keys) : "grep -E '\(keys)'"
            vendor = """
            case "$brand" in vivo|VIVO|iQOO|iqoo) ;; *) exit 0 ;; esac
            state=$(settings --user current list system 2>/dev/null | \(filter))
            printf '%s\\n' "$state" | grep -Fxq "current_game_package=$app" || exit 0
            printf '%s\\n' "$state"
            settings --user current list secure 2>/dev/null | grep -E '^(gamecube_super_resolution|vivo_rms_active_request_reason)='
            settings list global 2>/dev/null | grep -E '^(vsr_value_from_gamecube|gpu_memc_frame_rate|gpu_memc_switch_to_ic_memc)='
            \(chip == "Q2" ? Q2Graphics.stateCommand : "")
            """
        }
        let checkLayer = honor || onePlus || chip == "D2" || chip == "Q4"
        return """
        \(focusQuery(preview: preview))
        \(application)
        case "$focus" in *" $app/"*) ;; *) exit 0 ;; esac
        pid=$(pidof "$app" 2>/dev/null)
        case "$pid" in ''|*[!0-9]*) exit 0 ;; esac
        \(vendor)
        \(checkLayer ? visibleLayers : "")
        [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] && printf 'pid=%s\\n' "$pid"
        """
    }

    static func isGameLayer(_ name: String, package: String) -> Bool {
        name.utf8.count <= 1024 && !name.contains("\0") && name.contains("SurfaceView") &&
            name.range(of: #"#[0-9]+$"#, options: .regularExpression) != nil &&
            Sampler.ownsLayer(name, package: package)
    }

    static func parse(_ text: String, serial: String, package requested: String, layer: String?, chip: String? = nil,
                      onePlus: Bool = false, preview: Bool = false) -> Snapshot? {
        var values = [String: String]()
        var layers = [Substring]()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equal = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equal]), value = line[line.index(after: equal)...]
            if key == "appLayer" { layers.append(value) }
            else if values.updateValue(String(value), forKey: key) != nil { return nil }
        }
        guard !serial.isEmpty, values["serial"] == serial,
              let package = ADB.foregroundPackage(from: values["focus"] ?? ""),
              package == requested || (preview && requested.isEmpty),
              let pid = Int(values["pid"] ?? ""), pid > 0 else { return nil }

        // The high 32 bits of an Android GraphicBuffer ID identify its allocator.
        var visible = Set<String>()
        var color = false
        for row in layers {
            let fields = row.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, let id = UInt64(fields[0]), id >> 32 == UInt64(pid) else { continue }
            let name = String(fields[2])
            guard isGameLayer(name, package: package) else { continue }
            if fields[1] == "color" { color = true }
            if fields[1] == "game", layer == nil || layer == name { visible.insert(name) }
        }
        let hasGame = visible.count == 1 && !color
        func snapshot(_ interpolation: GraphicsEnhancement.Status, _ sr: GraphicsEnhancement.Status) -> Snapshot {
            Snapshot(pid: pid, package: package, state: .init(interpolation: interpolation, superResolution: sr))
        }
        if chip == "D2" {
            guard values["brand"] == "Xiaomi", hasGame,
                  let redmi = RedmiGraphics(values, package: package, pid: pid) else { return nil }
            return Snapshot(pid: pid, package: package, state: redmi.state, redmiClock: redmi.clock)
        }
        if onePlus {
            guard preview || hasGame else { return nil }
            return snapshot(OnePlusGraphics.interpolation(values, package: package),
                            hasGame ? OnePlusGraphics.superResolution(values, package: package) : .unknown)
        }
        if values["brand"] == "HONOR", hasGame, let status = HonorGraphics.status(values, package: package) {
            return snapshot(status, .unknown)
        }
        guard gameCube(values["brand"]), values["current_game_package"] == package else { return nil }
        let fields = (values["gamecube_frame_interpolation"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: false)
        let bound = fields.count == 5 && Int(fields[2]) == pid
        let scene = values["sdk_game_scene"]
        let matchesScene = scene?.hasPrefix("\(package)_\(pid)_") == true
        guard (bound || matchesScene), scene == nil || matchesScene else { return nil }

        let profile = GameCubeProfile(chip: chip)
        let (interpolation, route) = interpolationState(values, fields: fields, bound: bound,
                                                         package: package, pid: pid, profile: profile, chip: chip)
        // A visible Picasso scene contradicts the SR-off GPU request during a switch.
        if chip == "Q4", color, values["vivo_rms_active_request_reason"]?.hasPrefix("GPU_MEMC|") == true {
            return snapshot(.unknown, .unknown)
        }
        return snapshot(interpolation, resolutionState(values, pid: pid, profile: profile, mode: route))
    }

    /// The preset can be 72:144 on Q3 and 60:120 on Q4 for the same live request.
    private static func interpolationState(_ values: [String: String], fields: [Substring], bound: Bool,
                                           package: String, pid: Int, profile: GameCubeProfile, chip: String?) -> (GraphicsEnhancement.Status, Q2Graphics.Route?) {
        let reason = values["vivo_rms_active_request_reason"] ?? ""
        let request = reason.split(separator: "|", omittingEmptySubsequences: false)
        guard bound, let method = Int(fields[1]), let input = Int(fields[3]), let output = Int(fields[4]),
              request.count == 2, let rate = Int(request[1]), (1...480).contains(rate) else { return (.unknown, nil) }

        let controller = String(request[0])
        let nova = values["nova_memc_status"]
        let gpu = values["gpu_memc_frame_rate"] ?? "null"
        let switching = !["0", "null", ""].contains(values["gpu_memc_switch_to_ic_memc"] ?? "")
        // Anchor the prefix so a package containing underscores cannot shift the PID.
        let gpuIdle = gpu == "\(package)_0_\(pid)_0_-1_-1_-1"
        if profile == .nova, let result = Q2Graphics.route(values, package: package, pid: pid, enabled: fields[0],
                                                          method: method, input: input, output: output,
                                                          controller: controller, rate: rate) {
            return result
        }
        if fields[0] == "0", method == -1, input == 0, output == 0,
           nova == "0", controller == "gameSdk:\(package)", (gpu == "null" || gpuIdle), !switching {
            return (.off, nil)
        }
        guard fields[0] == "1", method >= 0, input > 0, output > input, output <= 480 else {
            return (.unknown, nil)
        }
        switch controller {
        case "GPU_MEMC" where chip == "Q4" && package == "com.miHoYo.Yuanshen":
            // With SR off the same Q4 phone can select the Vulkan GPU
            // pipeline. Its game queue already contains generated frames.
            guard nova == "0", !switching, method == 3, rate == output,
                  gpu == "\(package)_0_\(pid)_1_\(input)_\(output)_\(rate)",
                  resolutionState(values, pid: pid, profile: profile, mode: nil) == .off else {
                return (.unknown, nil)
            }
            return (.on, nil)
        case "PicassoUsecaseController-picasso_memc_on" where nova == "1",
             "NovaMemcDisplayEnhancegame_memc_start" where nova == "1" && rate == output:
            return (.on, nil)
        case "gpu_memc_on", "gpu_memc_start":
            // Legacy controller names. Require an explicit live request
            // and a complete, matching record. A prefix or an idle IC is insufficient.
            let prefix = "\(package)_0_\(pid)_1_"
            guard nova == "0", !switching, gpu.hasPrefix(prefix) else { return (.unknown, nil) }
            let detail = gpu.dropFirst(prefix.count).split(separator: "_", omittingEmptySubsequences: false)
            guard detail.count == 3, let from = Int(detail[0]), from > 0, from < rate,
                  Int(detail[1]) == rate, let flag = Int(detail[2]), flag >= 0 else { return (.unknown, nil) }
            return (.on, nil)
        default:
            return (.unknown, nil)
        }
    }

    private static func resolutionState(_ values: [String: String], pid: Int, profile: GameCubeProfile,
                                        mode: Q2Graphics.Route?) -> GraphicsEnhancement.Status {
        let nova = values["nova_sr_status"], vivo = values["vivo_sr_status"]
        let config = values["gamecube_super_resolution"]
        if profile == .nova, values["q2_sr"] != nil {
            return Q2Graphics.superResolution(values, pid: pid, mode: mode)
        }
        let inactive = values["vsr_value_from_gamecube"] == "0" &&
            values["gamecube_frame_interpolation_for_sr"] == "0:-1:0:0:0"
        if profile == .picasso {
            // VNSS reports status 2 for both levels. The secure setting carries the
            // selected level and process. A never-enabled session starts at 0:0.
            if vivo == "2" {
                if config == "1:\(pid)" || config == "2:\(pid)" { return .on }
            }
            if inactive, nova == nil || nova == "0",
               (config == "0:\(pid)" && vivo == "0") ||
               (config == "0:0" && (vivo == nil || vivo == "0")) { return .off }
            return .unknown
        }
        let enabled = nova == "1" || vivo == "1"
        if let config, config != "null" {
            switch config {
            case "0:0", "0:\(pid)": if enabled { return .unknown }
            case "1:\(pid)", "2:\(pid)": return enabled ? .on : .unknown
            default: return .unknown
            }
        }
        if enabled { return .on }
        return nova == "0" && vivo == "0" && inactive ? .off : .unknown
    }

    /// The resumed activity is useful even when the app has no game layer
    /// or has changed since the last poll. Never take it from another phone.
    struct Observation {
        let foreground: String?
        let snapshot: Snapshot?

        static func foreground(in text: String, serial: String) -> String? {
            let rows = text.split(whereSeparator: \.isNewline)
            let serials = rows.filter { $0.hasPrefix("serial=") }
            let focus = rows.filter { $0.hasPrefix("focus=") }
            guard !serial.isEmpty, serials.count == 1, serials[0].dropFirst(7) == serial,
                  focus.count == 1, focus[0].utf8.count <= 4096,
                  let app = ADB.foregroundPackage(from: String(focus[0].dropFirst(6))),
                  app.utf8.count <= 255 else { return nil }
            return app
        }
    }

    func observe(previous: Snapshot?) async throws -> Observation? {
        let current = try await readOnce(previous: previous)
        guard current?.snapshot?.needsConfirmation(after: previous, for: target) == true else { return current }
        try await Task.sleep(for: .milliseconds(350))
        return try await readOnce(previous: nil)
    }

    private func readOnce(previous: Snapshot?) async throws -> Observation? {
        let device = target.device
        guard device.platform == .android else { return nil }
        guard device.transportID != nil, let serial = device.hardwareSerial, !serial.isEmpty else {
            // Some devices hide ro.serialno. A pinned connection can still
            // report its resumed app without claiming verified layer data.
            guard target.preview, device.transportID != nil || !device.isWireless else { return nil }
            let app = await adb.pinned(to: device).foregroundPackage(device: device.id)
            try Task.checkCancellation()
            return Observation(foreground: app, snapshot: nil)
        }
        if !Self.canPreviewForeground(device) {
            // Unsupported phones can follow the foreground app without
            // polling game surfaces, vendor settings or frame counters.
            guard target.preview else { return nil }
            let text = try await adb.pinned(to: device).shell(device.id, Self.focusQuery(preview: true), timeout: 3)
            try Task.checkCancellation()
            return Observation(foreground: Observation.foreground(in: text, serial: serial), snapshot: nil)
        }
        let onePlus = OnePlusGraphics.supports(device)
        let chip = Self.chipName(for: device)
        let prior = previous.flatMap { $0.readAt.duration(to: .now) < .seconds(6) ? $0 : nil }
        let command = Self.command(package: target.package, onePlus: onePlus, preview: target.preview,
                                   honor: !Self.supports(device), chip: chip, redmiSince: prior?.redmiClock)
        let text = try await adb.pinned(to: device).shell(device.id, command, timeout: 3)
        try Task.checkCancellation()
        let foreground = target.preview ? Observation.foreground(in: text, serial: serial) : nil
        let snapshot = Self.parse(text, serial: serial, package: target.package, layer: target.layer,
                                  chip: chip, onePlus: onePlus, preview: target.preview)
        return Observation(foreground: foreground, snapshot: snapshot)
    }
}
