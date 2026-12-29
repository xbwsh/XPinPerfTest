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
        try require(Probe.chipName(for: phone) == nil, "Honor identified as D2")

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
            119.600 8334 8365 I VisdisplaySetting_AIDLClient: IVisdisplaysrv-AIDL getMemcEnable : ID: (\(memc))
            119.600 8334 8365 I VisdisplaySetting_AIDLClient: IVisdisplaysrv-AIDL getMemcMode : ID: (\(memc))
            \(extra)
            """
            let code = RedmiGraphics.query(since: nil).replacingOccurrences(
                of: Probe.processClock, with: "now=120; start=\(start); born=300")
            return try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                ["-c", stub + "\n" + code, "test", game, joy, logs, String(memc)], timeout: 3)
        }
        func read(_ values: String, preview: Bool = false, owner: UInt64? = nil,
                  selected: String? = nil) -> Probe.Snapshot? {
            let raw = """
            serial=redmi
            brand=Xiaomi
            focus=topResumedActivity=ActivityRecord{123 u0 \(game)/.Main t7}
            pid=321
            \(values)
            appLayer=\(owner ?? buffer) game \(layer)
            """
            return Probe.parse(raw, serial: "redmi", package: preview ? "" : game, layer: selected,
                               chip: "D2", preview: preview)
        }
        let both = "Category:0,InputFPS:40,TargetFPS:120,MEMC:1,MEMCMode:0x2114,LDSR:1,LDSRMode:0x55,GEX:1,GEXMode:0x1"
        let fi = "Category:0,InputFPS:40,TargetFPS:120,MEMC:1,MEMCMode:0x2114,LDSR:0,LDSRMode:0"
        let sr = "Category:0,InputFPS:0,TargetFPS:0,MEMC:0,MEMCMode:0,LDSR:1,LDSRMode:0x55,GEX:1,GEXMode:0x1"
        let values = try await query("running strategy is fiAndsr", both, memc: 1)
        let onlyFI = try await query("running strategy is frameInsert", fi, memc: 1)
        let onlySR = try await query("running strategy is super resolution", sr, memc: 0)
        let neither = try await query("stopping strategy is frameInsert with bypass", "SceneID:0000", memc: 0)
        for (sample, expected) in [(values, GraphicsEnhancement(interpolation: .on, superResolution: .on)),
                                   (onlyFI, .init(interpolation: .on, superResolution: .off)),
                                   (onlySR, .init(interpolation: .off, superResolution: .on)),
                                   (neither, .init(interpolation: .off, superResolution: .off))] {
            let rolled = sample.split(separator: "\n").filter { !$0.hasPrefix("d2_command=") }.joined(separator: "\n")
            try require(read(sample, preview: true)?.state == expected && read(sample, selected: layer)?.state == expected &&
                        read(rolled)?.state == expected, "D2 switch state changed without chip rate or size logs")
        }
        let device = TestDevice(id: "serial2", state: "device", model: "REDMI K90 Pro Max", transport: "USB",
                                hardwareSerial: "serial2", modelCode: "25102RKBEC", transportID: 2, manufacturer: "Xiaomi")
        let panel = Monitor(device: device, adb: adb, ios: nil, catalog: nil)
        guard let automatic = panel.graphicsProbe?.target, let preview = read(values, preview: true) else {
            throw Failed("D2 automatic preview")
        }
        panel.observeGraphics(preview, for: automatic)
        panel.package = game
        guard let explicit = panel.graphicsProbe?.target, explicit.package == game,
              let recent = panel.graphicsBaseline(for: explicit) else { throw Failed("lost D2 preview on selection") }
        try require(recent.readAt == preview.readAt && panel.graphicsBaseline(for: automatic) == nil &&
                    panel.graphicsReading == preview.state, "selecting the previewed app refreshed its age or lost status")
        panel.start()
        defer { panel.stop() }
        guard let live = panel.graphicsProbe?.target, !live.preview else { throw Failed("missing D2 live probe") }
        try require(panel.graphicsReading == nil, "preview reused as live data")
        panel.observeGraphics(read(onlyFI), for: live)
        try require(panel.graphicsReading == .init(interpolation: .on, superResolution: .off), "D2 switch ignored")
        panel.stop()
        panel.package = "com.other.game"
        panel.package = game
        try require(panel.graphicsReading == nil && panel.graphicsBaseline(for: explicit) == nil,
                    "D2 data survived switching games")
        for key in ["d2_memc=1", "d2_frc=1"] {
            try require(read(values.replacingOccurrences(of: key, with: ""))?.state ==
                        .init(interpolation: .unknown, superResolution: .on), "D2 mixed MEMC and SR")
        }
        try require(read(values, owner: 123) == nil && read(values, selected: "other") == nil &&
                    read(values + "\nappLayer=\(buffer) game \(layer)2") == nil, "D2 accepted an unrelated or ambiguous layer")
        let failed = try await query("running strategy is fiAndsr", both, memc: 1,
            extra: "119.700 2110 2435 D FrameMaster-DualDpuHandler: sendDualdpuCmd cmd=\"SceneID:0000\", ret=-1")
        let background = try await query("running strategy is fiAndsr", both, memc: 1,
            tail: "2026-12-28T17:04:13.330251 - onGameForeground: com.other.app reMode=-1")
        let replay = try await query("running strategy is fiAndsr", both, memc: 1, start: 101)
        for invalid in [failed, background, replay, values.replacingOccurrences(of: "LDSR:1,", with: "LDSR:0,"),
                        values.replacingOccurrences(of: "MEMC:1,", with: "MEMC:1,MEMC:1,")] {
            try require(read(invalid) == nil, "D2 accepted stale or contradictory activation")
        }
        print("PASS Redmi K90 Pro Max D2 four switch combinations, hardware readback and foreground identity")
    }
}
