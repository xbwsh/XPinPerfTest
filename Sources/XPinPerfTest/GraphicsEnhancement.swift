import Foundation

/// Live Android diagnostics. Never appended to the timeline or used in performance statistics.
struct GraphicsEnhancement: Equatable, Sendable {
    enum Status: String, Sendable {
        case on = "已开启", off = "未开启", unknown = "未知"
    }

    enum Source: String, Sendable {
        case displayChip = "独显", gpu = "GPU", unknown = "未知"
    }

    /// An active OriginOS request verified against the game process and IC state.
    /// A controller identifies a path, not the complete division of work between chips.
    enum Controller: Sendable {
        case gpuMEMC, picasso
    }

    enum Preset: String, Sendable {
        case efficient = "节能稳帧", peak = "极致帧率", linked = "超分联动", smart = "智能插帧"
    }

    enum Resolution: String, Sendable {
        case high = "超高", extreme = "极致", on = "已开启", off = "未开启", unknown = "未知"

        case highResolution = "高分辨率", superResolution = "超级分辨率"

        var enabled: Bool { self != .off && self != .unknown }
    }

    var interpolation: Status = .unknown
    var source: Source = .unknown
    var controller: Controller?
    var superResolution: Resolution = .unknown
    var preset: Preset?
    var nativeFPS: Double?
    var interpolatedFPS: Double?
    var resolution: GameResolution?
    var note = ""

    var interpolationLabel: String {
        if interpolation == .on, let preset { return preset.rawValue }
        return interpolation.rawValue
    }

    struct Method {
        let value: String
        let hint: String
        var active = true
    }

    static func displayChipLabel(_ model: String?) -> String {
        let name = Source.displayChip.rawValue
        return model.map { "\(name) \($0)" } ?? name
    }

    /// Only use the installed IC as the method name on a verified display-chip route.
    func interpolationMethod(chip: String?) -> Method {
        if interpolation == .off { return Method(value: "—", hint: "插帧未开启。", active: false) }
        guard interpolation == .on else {
            return Method(value: "未知", hint: "尚未确认插帧状态。", active: false)
        }
        if preset == .smart {
            return Method(value: "游戏联动", hint: "荣耀侧栏与《王者荣耀》的渲染加速联动，现有信号只能确认游戏联动状态。")
        }
        switch source {
        case .displayChip:
            if controller == .picasso {
                return Method(value: Self.displayChipLabel(chip),
                              hint: "系统上报 Picasso，独显插帧标志已开启，当前游戏的 GPU 插帧记录为空闲。")
            }
            return Method(value: Self.displayChipLabel(chip), hint: "当前由独显插帧。")
        case .gpu:
            if controller == .gpuMEMC {
                return Method(value: "GPU MEMC",
                              hint: "系统上报 GPU_MEMC，当前游戏的 GPU 插帧记录与帧率请求一致，独显插帧标志关闭。无法据此判断独显是否还参与其他处理。")
            }
            return Method(value: "GPU 插帧", hint: "当前游戏的 GPU 参与插帧。超分方式单独检测。")
        case .unknown:
            return Method(value: "未知", hint: "插帧已开启，暂时无法确认插帧来源。", active: false)
        }
    }

    /// Only a verified SR module can identify the upscale path. Never infer
    /// it from the interpolation source, a saved level, or the output size.
    var superResolutionMethod: Method {
        if superResolution == .off { return Method(value: "—", hint: "游戏超分未开启。", active: false) }
        guard superResolution.enabled else {
            return Method(value: "未知", hint: "尚未确认超分状态。", active: false)
        }
        switch resolution?.upscaler {
        case .vnss:
            return Method(value: "VNSS", hint: "已核实 VNSS 在当前游戏中完成超分。屏幕直出的处理芯片未单独上报。")
        case .colorX:
            return Method(value: "ColorX", hint: "一加 ColorX 的 OSR3D 模块已开启。无法单独确认执行超分的芯片。")
        case .ldsr:
            return Method(value: "D2 · LDSR", hint: "D2 已确认启用 LDSR。设备没有单独上报超分前后的尺寸。")
        case .vsr:
            return Method(value: "VSR", hint: "当前游戏进程的 Vulkan 事件与系统 VSR 格式一致。无法单独确认执行超分的芯片。")
        case nil:
            return Method(value: "未知", hint: "超分已开启，暂时无法确认超分模块。", active: false)
        }
    }

    struct ResolutionField {
        let label: String
        let pixels: GameResolution.Pixels?
        let hint: String
        var value: String { pixels?.label ?? "未知" }
    }

    /// Both views use the same evidence and the same processing stage.
    /// When both features are active a MEMC input cannot fill a missing SR field.
    var resolutionFields: (input: ResolutionField, output: ResolutionField)? {
        let layer = resolution?.layer
        let input: GameResolution.Pixels?
        let output: GameResolution.Pixels?
        let inputHint: String
        let outputHint: String
        if superResolution.enabled {
            let pair = resolution?.vsr ?? resolution?.osr
            input = pair?.input ?? (layer?.scene == true ? layer?.image : nil)
            output = pair?.output ?? resolution?.vnssOutput
            inputHint = input == nil ? "设备未提供可核实的超分输入尺寸。" :
                (resolution?.vsr != nil ? "VSR 调整前的场景帧缓冲尺寸。" : "超分模块接收的画面大小。")
            if resolution?.vsr != nil {
                outputHint = "VSR 调整后的帧缓冲尺寸，可能包含对齐像素。"
            } else if resolution?.vnssOutput != nil {
                outputHint = "VNSS 成功生成的纹理尺寸。独显最终输出未单独上报。"
            } else if resolution?.osr != nil {
                outputHint = "一加 ColorX 超分模块上报的输出尺寸，已核对游戏图层。"
            } else {
                outputHint = "设备未提供可核实的超分输出尺寸。"
            }
        } else if interpolation == .on {
            input = source == .gpu ? resolution?.memcInput : nil
            // GPU interpolation writes back to the game surface. External
            // display chips operate downstream, so this surface cannot prove
            // their output size.
            output = source == .gpu && layer?.scene == false ? layer?.image : nil
            inputHint = input == nil ? "设备未提供可核实的插帧输入尺寸。" : "当前游戏的 Vulkan 插帧模块上报的输入尺寸。"
            outputHint = output == nil ? "设备未提供可核实的插帧输出尺寸。" : "插帧后游戏提交给系统的输出图层尺寸。"
        } else {
            return nil
        }
        return (ResolutionField(label: "输入分辨率", pixels: input, hint: inputHint),
                ResolutionField(label: "输出分辨率", pixels: output, hint: outputHint))
    }

    var measuredRatio: Double? {
        guard interpolation == .on, let nativeFPS, nativeFPS > 0, let interpolatedFPS else { return nil }
        return interpolatedFPS / nativeFPS
    }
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

    struct Mode: Equatable, Sendable {
        let method: Int
        let request: Int
        let source: GraphicsEnhancement.Source
        var preset: GraphicsEnhancement.Preset?
        // The GPU path may submit both kinds of frames to the app's queue.
        // A declared input can invalidate a reading but never supplies native FPS.
        var combinedInput: Int?
        var controller: GraphicsEnhancement.Controller?
    }

    struct Surface: Hashable, Sendable {
        let name: String
        let frame: UInt64
    }

    struct Snapshot: Sendable {
        let pid: Int
        let interpolation: GraphicsEnhancement.Status
        let superResolution: GraphicsEnhancement.Resolution
        let mode: Mode?
        let surface: Surface?
        let time: Double?
        var onePlus: OnePlusGraphics?
        var redmi: RedmiGraphics?
        var ofrcTicks: UInt64?
        var osrBirth: Int?
        var resolution: GameResolution?
        var vnssChecked: ContinuousClock.Instant?
        var renderCheck: Q2Graphics.Check?
        var vsrCheck: Q2Graphics.VSRCheck?
        var vsrQualityTime: Double?
        let readAt = ContinuousClock.now
        private(set) var observedSince: Date?

        /// A VNSS initialization is logged once. The color layer, its active
        /// crop and the game's current SR setting are verified on every poll.
        mutating func reuseResolution(from prior: Snapshot) -> Bool {
            guard let lastCheck = prior.vnssChecked, let last = prior.resolution,
                  pid == prior.pid, superResolution == prior.superResolution,
                  resolution?.layer == last.layer, prior.readAt.duration(to: readAt) < .seconds(6),
                  last.vnssOutput != nil || lastCheck.duration(to: readAt) < .seconds(20) else { return false }
            resolution?.upscaler = last.vnssOutput.map(GameResolution.Upscaler.vnss)
            vnssChecked = lastCheck
            return true
        }

        func matches(_ prior: Snapshot) -> Bool {
            pid == prior.pid && osrBirth == prior.osrBirth && mode == prior.mode && interpolation == prior.interpolation &&
                superResolution == prior.superResolution && surface?.name == prior.surface?.name && onePlus == prior.onePlus &&
                redmi?.session == prior.redmi?.session
        }

        // OriginOS updates the SR level, VNSS status and MEMC controller in
        // separate transactions. Confirm a mixed preview once, never infer a
        // new method from either the old read or an incomplete transition.
        func needsConfirmation(after prior: Snapshot?, for target: Target) -> Bool {
            guard target.preview, let chip = AndroidGraphicsProbe.chipName(for: target.device),
                  chip == "Q4" || chip == "Q2",
                  let prior, pid == prior.pid, prior.readAt.duration(to: readAt) < .seconds(6),
                  prior.resolution?.layer.package == "com.miHoYo.Yuanshen",
                  prior.interpolation != .unknown, prior.superResolution != .unknown,
                  prior.mode?.source != .unknown else { return false }
            return interpolation == .unknown || superResolution == .unknown || mode?.source == .unknown
        }

        func submissionRate(after prior: Snapshot) -> Double? {
            guard matches(prior), let start = prior.time, let time,
                  (1.2...4.0).contains(time - start), let before = prior.surface,
                  let surface, surface.frame > before.frame else { return nil }
            let fps = Double(surface.frame - before.frame) / (time - start)
            return fps <= 480 ? fps : nil
        }

        // Device uptime measures frame deltas. The Mac clock bounds which
        // recorder samples belong to this uninterrupted run of the mode.
        mutating func observe(after prior: Snapshot?, at date: Date) {
            observedSince = date
            guard let prior, submissionRate(after: prior) != nil else { return }
            observedSince = prior.observedSince ?? date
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

    /// Keep the layer's original name intact, including spaces and the #node suffix.
    /// A full SF dump stays on device. Only the target's visible buffer counters leave it.
    static func command(package: String, onePlus: Bool = false, preview: Bool = false,
                        layerOnly: Bool = false, q2Serial: String? = nil, renderSince: Int? = nil,
                        previousPID: Int? = nil,
                        redmi: Bool = false, redmiSince: Int? = nil) -> String {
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
        let filter = q2Serial != nil ? Q2Graphics.settingsFilter(keys: keys) : "grep -E '\(keys)'"
        var vendor = onePlus ? OnePlusGraphics.stateCommand : """
        case "$brand" in vivo|VIVO|iQOO|iqoo) ;; *) exit 0 ;; esac
        state=$(settings --user current list system 2>/dev/null | \(filter))
        printf '%s\\n' "$state" | grep -Fxq "current_game_package=$app" || exit 0
        printf '%s\\n' "$state"
        settings --user current list secure 2>/dev/null | grep -E '^(gamecube_super_resolution|vivo_rms_active_request_reason)='
        settings list global 2>/dev/null | grep -E '^(vsr_value_from_gamecube|gpu_memc_frame_rate|gpu_memc_switch_to_ic_memc)='
        printf '%s\\n' "$state" | grep -Eq '^gamecube_frame_interpolation=[01]:' || exit 0
        """
        if redmi {
            vendor = RedmiGraphics.query(since: redmiSince)
        } else if let q2Serial, !layerOnly, !onePlus {
            vendor += "\n" + Q2Graphics.query(serial: q2Serial, since: renderSince)
            if package.isEmpty || package == Q2Graphics.genshin {
                vendor += "\n" + Q2Graphics.vsrQuery(previousPID: previousPID)
            }
        }
        if layerOnly {
            // With an empty picker, require MagicOS's game identity to agree
            // with the resumed activity. An explicit selection is checked above.
            vendor = preview && package.isEmpty ? #"[ "$(getprop sys.aps.game.pkgname)" = "$app" ] || exit 0"# : ":"
            vendor += "\n(\n\(HonorGraphics.stateCommand)\n)"
        } else if !package.isEmpty {
            // Isolate vendor exits so a partial response can still be
            // checked against the selected game's actual layer.
            vendor = "(\n\(vendor)\n)"
        } else if onePlus {
            vendor = """
            state=$(
            \(vendor)
            )
            printf '%s\\n' "$state" | grep -Fxq "GameName=$app" || exit 0
            printf '%s\\n' "$state" | grep -Fxq 'Running=true' || exit 0
            printf '%s\\n' "$state"
            """
        }
        let status = """
        \(focusQuery(preview: preview))
        \(application)
        case "$focus" in *" $app/"*) ;; *) exit 0 ;; esac
        pid=$(pidof "$app" 2>/dev/null)
        case "$pid" in ''|*[!0-9]*) exit 0 ;; esac
        printf 'pid=%s\\n' "$pid"
        \(vendor)
        read t rest < /proc/uptime; echo "begin=$t"
        """
        return status + "\n" + """
        \(GameResolution.surfaceQuery(preview: preview))
        read t rest < /proc/uptime; echo "end=$t"
        """
    }

    static func isGameLayer(_ name: String, package: String) -> Bool {
        name.utf8.count <= 1024 && !name.contains("\0") && name.contains("SurfaceView") &&
            name.range(of: #"#[0-9]+$"#, options: .regularExpression) != nil &&
            Sampler.ownsLayer(name, package: package)
    }

    /// AOSP GraphicBuffer::getUniqueId places the allocator PID in the high
    /// 32 bits. Require an app-owned buffer as well as the exact layer name.
    /// The same layer is listed in both the composition and input sections of dumpsys.
    private static func surface(_ line: String, package: String, pid: Int) -> Surface? {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, let buffer = UInt64(parts[0]), buffer >> 32 == UInt64(pid),
              let frame = UInt64(parts[1]), frame > 0 else { return nil }
        let name = String(parts[2])
        guard isGameLayer(name, package: package) else { return nil }
        return Surface(name: name, frame: frame)
    }

    static func parse(_ text: String, serial: String, package requested: String, layer: String?, chip: String? = nil,
                      onePlus: Bool = false, preview: Bool = false, previous: Snapshot? = nil) -> Snapshot? {
        var values = [String: String]()
        var lines = [String]()
        var geometry = [String]()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equal = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equal]), value = String(line[line.index(after: equal)...])
            if key == "surface" { lines.append(value) }
            else if key == "geometry" { geometry.append(value) }
            else if values.updateValue(value, forKey: key) != nil { return nil }
        }
        guard !serial.isEmpty, values["serial"] == serial,
              let package = ADB.foregroundPackage(from: values["focus"] ?? ""),
              package == requested || (preview && requested.isEmpty),
              let pid = Int(values["pid"] ?? ""), pid > 0 else { return nil }

        let candidates = Set(lines.compactMap { surface($0, package: package, pid: pid) }
            .filter { layer == nil || $0.name == layer })
        let selected = !preview && candidates.count == 1 ? candidates.first : nil
        var resolution = GameResolution.select(geometry, package: package, pid: pid, selectedLayer: layer)
        let time: Double?
        if let begin = Double(values["begin"] ?? ""), let end = Double(values["end"] ?? ""),
           begin > 0, end >= begin, end - begin <= 0.20 {
            time = (begin + end) / 2
        } else { time = nil }
        func pictureOnly(_ sr: GraphicsEnhancement.Resolution = .unknown) -> Snapshot? {
            guard let resolution else { return nil }
            return Snapshot(pid: pid, interpolation: .unknown, superResolution: sr, mode: nil,
                            surface: nil, time: nil, resolution: resolution)
        }
        if chip == "D2" {
            guard values["brand"] == "Xiaomi", let layer = resolution?.layer, preview || selected?.name == layer.name,
                  let redmi = RedmiGraphics(values, layer: layer, pid: pid, previous: previous) else { return pictureOnly() }
            if redmi.ldsr { resolution?.upscaler = .ldsr }
            return Snapshot(pid: pid, interpolation: redmi.interpolation, superResolution: redmi.superResolution,
                            mode: redmi.mode, surface: selected, time: time, redmi: redmi, resolution: resolution)
        }
        if onePlus {
            // A VRR policy transition can temporarily hide the frame vote.
            // A verified ColorX report remains usable independently.
            let sr = OnePlusGraphics.resolutionState(values, package: package, picture: &resolution, previous: previous)
            guard preview || selected != nil, let route = OnePlusGraphics(values, package: package) else {
                return pictureOnly(sr)
            }
            let birth = values["osr"]?.split(separator: " ").dropFirst().first.flatMap { Int($0) }
            return Snapshot(pid: pid, interpolation: route.mode == nil ? .off : .on, superResolution: sr,
                            mode: route.mode, surface: selected, time: time, onePlus: route,
                            ofrcTicks: route.verifiedWorkerTicks(values, package: package), osrBirth: birth, resolution: resolution)
        }
        if values["brand"] == "HONOR", resolution != nil, preview || selected != nil,
           let status = HonorGraphics.status(values, package: package) {
            let mode = status == .on ? Mode(method: 2, request: 0, source: .unknown, preset: .smart) : nil
            return Snapshot(pid: pid, interpolation: status, superResolution: .unknown,
                            mode: mode, surface: selected, time: time, resolution: resolution)
        }
        guard gameCube(values["brand"]), values["current_game_package"] == package else { return pictureOnly() }
        let fields = (values["gamecube_frame_interpolation"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: false)
        let bound = fields.count == 5 && Int(fields[2]) == pid
        let scene = values["sdk_game_scene"]
        let matchesScene = scene?.hasPrefix("\(package)_\(pid)_") == true
        guard (bound || matchesScene), scene == nil || matchesScene else { return pictureOnly() }

        let profile = GameCubeProfile(chip: chip)
        let (interpolation, mode) = interpolationState(values, fields: fields, bound: bound,
                                                        package: package, pid: pid, profile: profile, chip: chip)
        // Settings and SurfaceFlinger are read in succession. A live Picasso
        // color layer contradicts the SR-off GPU_MEMC snapshot during a switch.
        if mode?.controller == .gpuMEMC, resolution?.layer.scene == true { return pictureOnly() }
        let sr = resolutionState(values, pid: pid, profile: profile, mode: mode)

        var result = Snapshot(pid: pid, interpolation: interpolation, superResolution: sr, mode: mode,
                              surface: selected, time: time, resolution: resolution)
        if chip == "Q2", sr.enabled, let picture = resolution {
            if package == Q2Graphics.genshin {
                // A game setting change can invalidate a VSR size even if
                // the visible layer and the active format remain unchanged.
                let prior = previous.flatMap { $0.pid == pid && $0.resolution?.layer.package == package ? $0.vsrQualityTime : nil }
                let observed = values["q2_quality_time"].flatMap(Double.init)
                result.vsrQualityTime = max(prior ?? 0, observed ?? 0)
            }
            let prior = previous.flatMap { last in
                result.matches(last) && last.resolution?.layer == picture.layer &&
                    last.readAt.duration(to: result.readAt) < .seconds(6) ? last.vsrCheck : nil
            }
            if let check = Q2Graphics.VSRCheck(values, pid: pid, layer: picture.layer,
                                               qualityTime: result.vsrQualityTime, prior: prior) {
                result.vsrCheck = check
                result.resolution?.upscaler = .vsr(check.resize)
            }
        }
        if mode?.combinedInput != nil, sr != .unknown, let picture = resolution,
           let row = values["q2_render"] {
            let previousCheck = previous.flatMap { prior in
                result.matches(prior) && prior.resolution?.layer == picture.layer &&
                    prior.readAt.duration(to: result.readAt) < .seconds(6) ? prior.renderCheck : nil
            }
            result.renderCheck = Q2Graphics.read(row[...], layer: picture.layer, prior: previousCheck)
            result.resolution?.memcInput = result.renderCheck?.pixels
        }
        return result
    }

    /// The preset can be 72:144 on Q3 and 60:120 on Q4 for the same live request.
    private static func interpolationState(_ values: [String: String], fields: [Substring], bound: Bool,
                                           package: String, pid: Int, profile: GameCubeProfile, chip: String?) -> (GraphicsEnhancement.Status, Mode?) {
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
        let source: GraphicsEnhancement.Source
        switch controller {
        case "GPU_MEMC" where chip == "Q4" && package == "com.miHoYo.Yuanshen":
            // With SR off the same Q4 phone can select the Vulkan GPU
            // pipeline. Its game queue already contains generated frames.
            guard nova == "0", !switching, method == 3, rate == output,
                  gpu == "\(package)_0_\(pid)_1_\(input)_\(output)_\(rate)",
                  resolutionState(values, pid: pid, profile: profile, mode: nil) == .off else {
                return (.unknown, nil)
            }
            return (.on, Mode(method: method, request: rate, source: .gpu, combinedInput: input, controller: .gpuMEMC))
        case "PicassoUsecaseController-picasso_memc_on" where nova == "1":
            // The IC controller's live request is separate from GPU MEMC.
            source = profile == .picasso && gpuIdle && !switching ? .displayChip : .unknown
            return (.on, Mode(method: method, request: rate, source: source,
                              controller: source == .displayChip ? .picasso : nil))
        case "NovaMemcDisplayEnhancegame_memc_start" where nova == "1" && rate == output:
            source = profile == .nova && (gpu == "null" || gpuIdle) && !switching ? .displayChip : .unknown
        case "gpu_memc_on", "gpu_memc_start":
            // Legacy controller names. Require an explicit live request
            // and a complete, matching record. A prefix or an idle IC is insufficient.
            let prefix = "\(package)_0_\(pid)_1_"
            guard nova == "0", !switching, gpu.hasPrefix(prefix) else { return (.unknown, nil) }
            let detail = gpu.dropFirst(prefix.count).split(separator: "_", omittingEmptySubsequences: false)
            guard detail.count == 3, let from = Int(detail[0]), from > 0, from < rate,
                  Int(detail[1]) == rate, let flag = Int(detail[2]), flag >= 0 else { return (.unknown, nil) }
            source = .gpu
        default:
            return (.unknown, nil)
        }
        return (.on, Mode(method: method, request: rate, source: source))
    }

    private static func resolutionState(_ values: [String: String], pid: Int, profile: GameCubeProfile,
                                        mode: Mode?) -> GraphicsEnhancement.Resolution {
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
                if config == "1:\(pid)" { return .high }
                if config == "2:\(pid)" { return .extreme }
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

    /// A device-ring sample can wait for the next 1 Hz pull. Only the head of
    /// the live batch gets a receipt-based window, with a hard capture-age cap.
    private static func fresh(_ sample: Sample, since: Date?, now: Date) -> Bool {
        guard let captured = sample.capturedAt, captured <= now,
              captured >= (since ?? .distantPast) else { return false }
        let age = now.timeIntervalSince(captured)
        guard let delivery = sample.delivery, delivery.sequence != nil else { return age <= 1.6 }
        guard delivery.buffered == 0, !delivery.frameOnly, let received = sample.receivedAt,
              received >= captured, received <= now else { return false }
        // The 1 Hz producer and pull can be out of phase by one tick. Allow
        // two ticks plus jitter on either side, and at most three ticks total.
        let twoTicks = 2.2
        return age <= 3.2 && received.timeIntervalSince(captured) <= twoTicks &&
            now.timeIntervalSince(received) <= twoTicks
    }

    /// Reuse the recorder's last complete batch. A second --latency reader can
    /// change the history on iQOO, even though the command appears read-only.
    static func presentedFPS(_ sample: Sample?, layer: String, since: Date? = nil, now: Date,
                             ofrcSubmissions: Double? = nil) -> Double? {
        guard let sample, fresh(sample, since: since, now: now),
              sample.fps.layer == layer, let fps = sample.fps.value, fps > 0, fps <= 480,
              sample.wirelessGap != true, !sample.followsCut, sample.delivery?.disconnected != true,
              sample.delivery?.recovered != true, (sample.delivery?.missing ?? 0) == 0,
              let batch = sample.batchInfo, batch.source == "SurfaceFlinger", batch.ends.count >= 10,
              let first = batch.ends.first, first > 0, let last = batch.ends.last, last > first,
              zip(batch.ends, batch.ends.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        if batch.lost != 0 || !batch.breaks.isEmpty {
            guard let ofrcSubmissions, let since,
                  OnePlusGraphics.confirmsResumedWindow(sample, batch: batch, since: since,
                                                        submissions: ofrcSubmissions, fps: fps) else { return nil }
            return fps
        }
        // A ring pull can end in a short, complete window (e.g. 26 frames in
        // 232 ms on Q4). Verify every interval, including the one crossing the
        // batch boundary, before showing the recorder's original rate.
        if last - first < 400_000_000 {
            guard sample.delivery?.sequence != nil, last - first >= 200_000_000,
                  batch.ends.count >= 20, let intervals = sample.frameIntervalsNS,
                  intervals.count == batch.ends.count, let leading = intervals.first,
                  leading > 0, leading < first else { return nil }
            let origin = first - leading
            var prior = origin
            for (end, interval) in zip(batch.ends, intervals) {
                guard end - prior == interval else { return nil }
                prior = end
            }
            let measured = Double(intervals.count) * 1e9 / Double(last - origin)
            guard abs(fps - measured) < 0.001 else { return nil }
        }
        return fps
    }

    /// Route and SR identification do not require an FPS measurement.
    static func status(previous: Snapshot?, current: Snapshot) -> GraphicsEnhancement {
        var report = GraphicsEnhancement(interpolation: current.interpolation, source: current.mode?.source ?? .unknown,
                                         controller: current.mode?.controller,
                                         superResolution: current.superResolution, preset: current.mode?.preset,
                                         resolution: current.resolution,
                                         note: "正在核对同一游戏图层的两次读数…")
        if current.interpolation == .on, current.onePlus != nil, let previous, current.matches(previous),
           let first = previous.ofrcTicks, let last = current.ofrcTicks, last > first,
           let start = previous.time, let end = current.time, (1...4.5).contains(end - start) {
            report.source = .gpu
        }
        return report
    }

    static func report(previous: Snapshot?, current: Snapshot, sample: Sample?, now: Date = Date(),
                       measurement: OnePlusGraphics.Measurement? = nil) -> GraphicsEnhancement {
        var report = status(previous: previous, current: current)
        if current.mode?.preset == .smart {
            report.note = "已核实智能插帧开关，无法独立区分《王者荣耀》的原生帧和生成帧。"
            return report
        }
        guard current.interpolation != .unknown else {
            report.note = "缺少可核实的插帧状态，无法区分两种帧率。"
            return report
        }
        guard let surface = current.surface, current.time != nil else {
            report.note = "无法唯一确认游戏画面或读取帧计数，请检查 FPS 图层。"
            return report
        }
        guard let previous, current.matches(previous) else { return report }
        guard let submitted = current.submissionRate(after: previous) else {
            report.note = "图层没有连续更新，等待新画面。"
            return report
        }
        // OFRC queues both original and generated buffers on the game's own
        // layer. Its SurfaceFlinger frame counter must never be called native.
        let ofrc = current.onePlus != nil && current.interpolation == .on
        let combinedInput = current.mode?.combinedInput.map(Double.init)
        if ofrc {
            if let measurement, measurement.applies(to: current, at: now) {
                report.nativeFPS = measurement.fps
                report.source = .gpu
            }
        } else if combinedInput != nil {
            report.note = "游戏图层已包含生成帧，无法单独核实原生帧率。"
        } else if current.interpolation == .off || current.mode?.source == .displayChip {
            report.nativeFPS = submitted
        } else {
            // A GPU or unresolved path may already include generated frames
            // on the app layer. No independent native counter is known here.
            report.note = "当前图层可能包含生成帧，暂时无法分离原生和插帧后帧率。"
            return report
        }
        guard let mode = current.mode, current.interpolation == .on else {
            report.note = "原生帧率来自游戏图层的提交计数。"
            return report
        }
        if let redmi = current.redmi {
            // MEMC is downstream of SurfaceFlinger on D2. Neither a display
            // refresh vote nor the app's presentation rate measures its output.
            guard let fps = redmi.outputFPS, fps - submitted > max(2, submitted * 0.03) else {
                report.note = "等待 D2 芯片上报有效的输出帧率。"
                return report
            }
            report.interpolatedFPS = fps
            report.note = "原生按游戏图层提交计数，插帧后取 D2 的 Tx0 输出速率，可能包含重复帧。"
            return report
        }
        guard sample?.applicationPID == nil || sample?.applicationPID == current.pid,
              let fps = presentedFPS(sample, layer: surface.name, since: current.observedSince, now: now,
                                     ofrcSubmissions: ofrc ? submitted : nil) else {
            report.note = "等待当前游戏图层连续的呈现帧。"
            return report
        }
        // The two windows are sampled independently. A small lead can be timing
        // jitter. Require a real increase and reject readings above the live request.
        // A declared base rate can veto an unconfirmed increase. It is
        // never displayed as a measurement or multiplied into an output.
        guard let reference = report.nativeFPS ?? current.onePlus?.baseRate ?? combinedInput,
              combinedInput == nil || abs(fps - submitted) <= max(2, fps * 0.05),
              fps - reference > max(2, reference * 0.03), fps <= Double(mode.request) * 1.03 else {
            report.note = "暂时无法确认插帧后的呈现速率。"
            return report
        }
        report.interpolatedFPS = fps
        if combinedInput != nil { return report }
        report.note = ofrc ? "系统插帧已开启。原生帧率需单独核对游戏渲染线程。" : "原生按游戏提交计数，插帧后按图层呈现时间计算。"
        return report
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

    func read(previous: Snapshot?) async throws -> Snapshot? {
        try await observe(previous: previous)?.snapshot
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
                                   layerOnly: !Self.supports(device), q2Serial: chip == "Q2" ? serial : nil,
                                   renderSince: prior?.renderCheck?.clock,
                                   previousPID: prior?.pid,
                                   redmi: chip == "D2", redmiSince: prior?.redmi?.clock)
        let text = try await adb.pinned(to: device).shell(device.id, command, timeout: 3)
        try Task.checkCancellation()
        let foreground = target.preview ? Observation.foreground(in: text, serial: serial) : nil
        guard var snapshot = Self.parse(text, serial: serial, package: target.package, layer: target.layer,
                                        chip: chip, onePlus: onePlus, preview: target.preview, previous: previous) else {
            return Observation(foreground: foreground, snapshot: nil)
        }
        snapshot.observe(after: previous, at: Date())
        if let picture = snapshot.resolution, picture.layer.scene,
           snapshot.superResolution == .high || snapshot.superResolution == .extreme {
            if let previous, snapshot.reuseResolution(from: previous) {
                return Observation(foreground: foreground, snapshot: snapshot)
            }
            let level = snapshot.superResolution == .high ? 1 : 2
            let query = picture.vnssQuery(serial: serial, pid: snapshot.pid, level: level)
            snapshot.vnssChecked = .now
            if let evidence = try? await adb.pinned(to: device).shell(device.id, query, timeout: 2) {
                snapshot.resolution?.upscaler = picture.validatedOutput(evidence, level: level).map(GameResolution.Upscaler.vnss)
            }
            try Task.checkCancellation()
        }
        return Observation(foreground: foreground, snapshot: snapshot)
    }
}
