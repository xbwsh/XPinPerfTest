import Foundation

extension Regression {
    static func redmiGraphics(_ adb: ADB) async throws {
        typealias Probe = AndroidGraphicsProbe
        var phone = TestDevice(id: "redmi", state: "device", model: "REDMI K90 Pro Max",
                               modelCode: "25102RKBEC", manufacturer: "Xiaomi")
        try require(Probe.supports(phone) && Probe.chipName(for: phone) == "D2", "Redmi D2 hardware identification")
        phone.modelCode = nil
        try require(Probe.chipName(for: phone) == nil, "marketing name alone identified D2")
        phone.manufacturer = "HONOR"
        phone.model = "HONOR WIN RT"
        phone.modelCode = "AAK-AN00"
        let linked = GraphicsEnhancement(interpolation: .on, preset: .smart).interpolationMethod(chip: nil)
        try require(Probe.chipName(for: phone) == nil && linked.value == "游戏联动" && !linked.hint.contains("独显"),
                    "Honor linked rendering mislabeled as an external chip")

        let game = "com.miHoYo.Yuanshen"
        let layer = "ab SurfaceView[\(game)/.Main](BLAST)#17"
        let buffer = UInt64(321) << 32
        let stub = #"""
        app=$1; pid=321; brand=Xiaomi; joy=$2; logs=$3; frc=$4
        date() { echo 100; }
        getprop() { case "$1" in ro.product.model) echo 25102RKBEC ;; ro.product.device) echo myron ;; esac; }
        dumpsys() { printf '%s\n' "$joy"; }
        logcat() { printf '%s\n' "$logs"; }
        settings() { echo "$frc"; }
        pidof() {
          case "$1" in
            vendor.xiaomi.hardware.displayfeature_aidl-service) echo 2110 ;;
            vendor.novatek.hardware.visdisplaysrv-service) echo 2122 ;;
            com.novatek.novavis) echo 8334 ;;
            "$app") echo 321 ;;
          esac
        }
        """#
        // Replay the four K90 Pro Max captures through the same on-device
        // filter, with shortened clocks, thread IDs and unrelated fields omitted.
        func query(_ strategy: String, _ command: String, memc: Int, extra: String = "",
                   tail: String = "", start: Int = 80) async throws -> String {
            let joy = """
            The GameBoosterRecord packageName is \(game)
            SmallWindows: ForePkgName: \(game) , IsGameForeground: true, actionName: leave
            joyose local log start:
            2026-12-28T17:01:12.728462 - onGameForeground: \(game) reMode=-1
            2026-12-28T17:04:12.330251 - SmartPhoneTag_c: Current game： \(game), \(strategy)
            \(tail)
            joyose local log end
            """
            let logs = """
            100.570 2110 2435 D FrameMaster-DualDpuHandler: sendDualdpuCmd featureId = DUALDPU_GAMEMEMC, status=\(command == "SceneID:0000" ? 0 : 1) value=120 cmd="\(command)"
            100.601 2110 2435 I NVTICController: NVTICController_setParameters(137) ret is (0)
            100.601 2110 2435 D FrameMaster-DualDpuHandler: sendDualdpuCmd cmd="\(command)", ret=0
            117.300 2122 2278 I IC_LOG  : [10.31](Rx0:40,Tx0:165,TE:165, FR:165)
            119.600 8334 8365 I VisdisplaySetting_AIDLClient: IVisdisplaysrv-AIDL getMemcEnable : ID: (\(memc))
            119.600 8334 8365 I VisdisplaySetting_AIDLClient: IVisdisplaysrv-AIDL getMemcMode : ID: (\(memc))
            119.600 11 83 I IC_LOG  : [11.31](Rx0:40,Tx0:165,TE:165, FR:165)
            \(extra)
            """
            let code = RedmiGraphics.query(since: nil).replacingOccurrences(
                of: Probe.processClock, with: "now=120; start=\(start); born=300")
            return try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + code, "test", game, joy, logs, String(memc)], timeout: 3)
        }
        func read(_ values: String, prior: Probe.Snapshot? = nil, preview: Bool = false) throws -> Probe.Snapshot {
            let time = prior == nil ? 20 : 22
            let raw = """
            serial=redmi
            brand=Xiaomi
            focus=topResumedActivity=ActivityRecord{123 u0 \(game)/.Main t7}
            pid=321
            \(values)
            begin=\(time)
            end=\(time)
            surface=\(buffer) \(prior == nil ? 100 : 178) \(layer)
            geometry=\(buffer) game 2123 977 2608 1200 \(layer)
            """
            guard let s = Probe.parse(raw, serial: "redmi", package: preview ? "" : game, layer: nil, chip: "D2",
                                      preview: preview, previous: prior) else { throw Failed("Redmi missing layer") }
            return s
        }
        let both = "Category:0,InputFPS:40,TargetFPS:120,MEMC:1,MEMCMode:0x2114,LDSR:1,LDSRMode:0x55,GEX:1,GEXMode:0x1"
        let fi = "Category:0,InputFPS:40,TargetFPS:120,MEMC:1,MEMCMode:0x2114,LDSR:0,LDSRMode:0"
        let sr = "Category:0,InputFPS:0,TargetFPS:0,MEMC:0,MEMCMode:0,LDSR:1,LDSRMode:0x55,GEX:1,GEXMode:0x1"
        let meter = "119.628 2122 2278 I IC_LOG  : [11.31](Rx0:41,Tx0:119,TE:120, FR:120)"
        let values = try await query("running strategy is fiAndsr", both, memc: 1, extra: meter)
        let first = try read(values)
        let next = values.split(separator: "\n").filter { !$0.hasPrefix("d2_command=") }.joined(separator: "\n")
        let device = TestDevice(id: "serial2", state: "device", model: "REDMI K90 Pro Max", transport: "USB",
                                hardwareSerial: "serial2", modelCode: "25102RKBEC", transportID: 2, manufacturer: "Xiaomi")
        let panel = Monitor(device: device, adb: adb, ios: nil, catalog: nil)
        guard let automatic = panel.graphicsProbe?.target else { throw Failed("D2 automatic preview") }
        let preview = try read(values, preview: true)
        panel.observeGraphics(preview, after: nil, for: automatic)
        panel.package = game
        guard let explicit = panel.graphicsProbe?.target, explicit.package == game,
              let recent = panel.graphicsBaseline(for: explicit) else { throw Failed("lost D2 preview on selection") }
        try require(recent.readAt == preview.readAt && panel.graphicsBaseline(for: automatic) == nil &&
                    panel.graphicsReading?.superResolutionMethod.value == "D2 · LDSR",
                    "selecting the previewed app refreshed its age or dropped its D2 method")
        panel.start()
        defer { panel.stop() }
        guard let live = panel.graphicsProbe?.target, !live.preview,
              let prior = panel.graphicsBaseline(for: live) else { throw Failed("missing D2 handoff") }
        try require(prior.surface == nil && panel.graphicsReading == nil, "preview leaked a counter into live data")
        let confirmed = try read(next, prior: prior)
        panel.observeGraphics(confirmed, after: prior, for: live)
        try require(panel.graphicsBaseline(for: live)?.readAt == confirmed.readAt &&
                    panel.graphicsReading?.superResolutionMethod.value == "D2 · LDSR" &&
                    panel.graphicsReading?.nativeFPS == nil, "remount lost D2 confirmation or used preview as FPS baseline")
        panel.stop()
        panel.package = "com.other.game"
        panel.package = game
        try require(panel.graphicsReading == nil && panel.graphicsBaseline(for: explicit) == nil,
                    "D2 data survived switching games")
        let second = try read(next, prior: first)
        let report = Probe.report(previous: first, current: second, sample: nil)
        try require(report.interpolation == .on && report.source == .displayChip && report.superResolution == .on &&
                    report.interpolationMethod(chip: "D2").value == "独显 D2" &&
                    report.superResolutionMethod.value == "D2 · LDSR" && report.nativeFPS == 39 && report.interpolatedFPS == 119 &&
                    report.resolution?.layer.image.label == "2123 × 977" &&
                    report.resolutionFields?.input.value == "未知" && report.resolutionFields?.output.value == "未知" &&
                    report.resolution?.vnssOutput == nil && report.resolution?.osr == nil,
                    "D2 must use measured submissions and Tx0, never the request, Rx0, TE, or panel size")
        let interpolated = try read(await query("running strategy is frameInsert", fi, memc: 1))
        let upscaled = try read(await query("running strategy is super resolution", sr, memc: 0), preview: true)
        let disabled = try read(await query("stopping strategy is frameInsert with bypass", "SceneID:0000", memc: 0))
        try require(interpolated.mode?.source == .displayChip && interpolated.superResolution == .off &&
                    interpolated.redmi?.outputFPS == nil && upscaled.interpolation == .off &&
                    upscaled.resolution?.upscaler == .ldsr && upscaled.mode == nil &&
                    disabled.interpolation == .off && disabled.superResolution == .off && disabled.mode == nil,
                    "D2 individual toggles, off, preview or stale Tx0")
        let expired = try read(next)
        let changed = try read(next.replacingOccurrences(of: " 8334 ", with: " 8350 "), prior: first)
        let noMeter = try read(next.replacingOccurrences(of: "d2_rates=41 119", with: ""), prior: first)
        let overTarget = try read(next.replacingOccurrences(of: "d2_rates=41 119", with: "d2_rates=41 165"), prior: first)
        let noIncrease = try read(next.replacingOccurrences(of: "d2_rates=41 119", with: "d2_rates=120 120"), prior: first)
        let noMemc = try read(next.replacingOccurrences(of: "d2_memc=1", with: ""), prior: first)
        let noFrc = try read(next.replacingOccurrences(of: "d2_frc=1", with: ""), prior: first)
        try require(expired.superResolution == .on && expired.resolution?.upscaler == nil &&
                    changed.resolution?.upscaler == nil && !changed.matches(first) &&
                    noMemc.interpolation == .unknown && noMemc.resolution?.upscaler == .ldsr &&
                    noFrc.interpolation == .unknown && noFrc.resolution?.upscaler == .ldsr &&
                    overTarget.redmi?.outputFPS == nil && noIncrease.redmi?.outputFPS == nil &&
                    Probe.report(previous: first, current: noMeter, sample: nil).interpolatedFPS == nil,
                    "D2 reused old hardware evidence across service restarts or invented the output rate")
        let failed = try await query("running strategy is fiAndsr", both, memc: 1,
            extra: "119.700 2110 2435 D FrameMaster-DualDpuHandler: sendDualdpuCmd cmd=\"SceneID:0000\", ret=-1")
        let background = try await query("running strategy is fiAndsr", both, memc: 1,
            tail: "2026-12-28T17:04:13.330251 - onGameForeground: com.other.app reMode=-1")
        let replay = try await query("running strategy is fiAndsr", both, memc: 1, start: 101)
        for invalid in [failed, background, replay, values.replacingOccurrences(of: "LDSR:1,", with: "LDSR:0,"),
                        values.replacingOccurrences(of: "MEMC:1,", with: "MEMC:1,MEMC:1,")] {
            let s = try read(invalid, prior: first)
            try require(s.interpolation == .unknown && s.superResolution == .unknown && s.resolution?.layer.name == layer,
                        "D2 stale/contradictory activation or lost independently verified layer")
        }
        print("PASS Redmi K90 Pro Max D2 strategy, hardware readback, interpolation, LDSR and frame rates")
    }
}
