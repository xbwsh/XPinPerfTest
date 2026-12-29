import Foundation

/// REDMI K90 Pro Max (China). The retail model identifies installed
/// hardware only. A running game still needs independent MEMC and SR evidence.
struct RedmiGraphics: Sendable {
    static func supports(_ device: TestDevice) -> Bool {
        device.platform == .android && device.manufacturer?.lowercased() == "xiaomi" &&
            device.modelCode == "25102RKBEC"
    }

    // Joyose retains its per-game strategy after FrameMaster's command leaves
    // logcat. Discard events for earlier games, foregrounds and processes.
    private static let strategyFilter = #"""
    $1=="The" && $2=="GameBoosterRecord" && $3=="packageName" && $4=="is" {record=($5==app)}
    $1=="SmallWindows:" && $2=="ForePkgName:" {front=($3==app && $5=="IsGameForeground:" && $6=="true,")}
    /^joyose local log start:/ {inside=1; next}
    /^joyose local log end/ {inside=0; done=1; next}
    !inside {next}
    $3=="onGameForeground:" || $3=="onGameBackground:" {
      owner=($3=="onGameForeground:" && $4==app); policy=""; next
    }
    $3~/^SmartPhoneTag_/ && $4=="Current" && $5~/^game/ {
      policy=""; stamp=$1
      if ($6!=app "," || $8!="strategy" || $9!="is") next
      if ($7=="running") {
        if (NF==10 && ($10=="fiAndsr" || $10=="frameInsert")) policy=$10
        if (NF==11 && $10=="super" && $11=="resolution") policy="sr"
      }
      if ($7=="stopping" && $(NF-1)=="with" && $NF=="bypass" &&
          ((NF==12 && ($10=="fiAndsr" || $10=="frameInsert")) ||
           (NF==13 && $10=="super" && $11=="resolution"))) policy="off"
    }
    END {if (done && record && front && owner && policy!="") print stamp, policy}
    """#

    // Require a successful controller return and a matching command on the
    // same thread. Only filtered readings from live service PIDs leave the phone.
    private static let telemetryFilter = #"""
    $1+0<event || $1+0>now+1 {next}
    $2==hal && $5=="FrameMaster-DualDpuHandler:" && ($6=="handleGameMemc" || $6=="sendDualdpuCmd") {
      last="invalid"; enabled=""; mode=""; rates=""
      if ($6=="sendDualdpuCmd" && $7=="featureId" && $9=="DUALDPU_GAMEMEMC," &&
          (($10=="status=0" && $NF=="cmd=\"SceneID:0000\"") || ($10=="status=1" && $NF~/^cmd="Category:0,/))) {
        tid=$3; request=$NF; ok=0
      } else {
        if ($6=="sendDualdpuCmd" && $3==tid && ok && $7==request "," && $8=="ret=0" &&
            request~/^cmd="[A-Za-z0-9,:]+"$/) last=substr(request,6,length(request)-6)
        tid=0; ok=0
      }
      next
    }
    $2==hal && $3==tid && $5=="NVTICController:" && $6~/^NVTICController_setParameters\(/ {
      ok=($7=="ret" && $8=="is" && $9=="(0)"); next
    }
    $1+0<now-2 {next}
    $2==client && $5=="VisdisplaySetting_AIDLClient:" && $6=="IVisdisplaysrv-AIDL" && $9=="ID:" {
      value=($10~/^\([01]\)$/ ? substr($10,2,1) : "?")
      if ($7=="getMemcEnable") enabled=value
      if ($7=="getMemcMode") mode=value
    }
    $2==driver && $5=="IC_LOG" && match($0,/\(Rx0:[0-9]+,Tx0:[0-9]+,/) {
      rates=substr($0,RSTART+5,RLENGTH-6); sub(/,Tx0:/," ",rates)
    }
    END {
      if (last!="") print "d2_command=" last
      if (enabled!="" && enabled==mode) print "d2_memc=" enabled
      if (rates!="") print "d2_rates=" rates
    }
    """#

    static func query(since: Int?) -> String {
        // Keep the complete command/return pair in the first few windows.
        // A delta starting between them would look like a failed command.
        let delta = since.map { #"""
        if [ "$now" -ge \#($0) ] && [ "$now" -le \#($0 + 7) ] && [ "$sec" -lt \#($0 - 6) ]; then
          from=\#($0 - 3)
        fi
        """# } ?? ""
        return #"""
        set -o pipefail
        [ "$brand" = Xiaomi ] && [ "$(getprop ro.product.model)" = 25102RKBEC ] &&
          [ "$(getprop ro.product.device)" = myron ] || exit 0
        \#(AndroidGraphicsProbe.processClock)
        policy=$(dumpsys -t 1 xiaomi.joyose 2>/dev/null | awk -v app="$app" '\#(strategyFilter)') || exit 0
        stamp=${policy% *}
        case "$stamp" in ''|*[!0-9T:.-]*) exit 0 ;; esac
        sec=$(date -d "${stamp%.*}" +%s 2>/dev/null) || exit 0
        event="$sec.${stamp##*.}"
        awk -v e="$event" -v start="$start" -v now="$now" 'BEGIN{exit !(e+0>=start+0 && e+0<now)}' || exit 0
        hal=$(pidof vendor.xiaomi.hardware.displayfeature_aidl-service)
        driver=$(pidof vendor.novatek.hardware.visdisplaysrv-service)
        client=$(pidof com.novatek.novavis)
        frc=$(settings --user current get global gamebooster_frc_switch_cross_process 2>/dev/null)
        from=$sec
        \#(delta)
        data=$(logcat -b main -d -v epoch -T "$from.000" FrameMaster-DualDpuHandler:D NVTICController:I \
          VisdisplaySetting_AIDLClient:I IC_LOG:I '*:S' 2>/dev/null |
          awk -v hal="$hal" -v driver="$driver" -v client="$client" -v event="$event" -v now="$now" '\#(telemetryFilter)') || exit 0
        [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] || exit 0
        printf 'd2_session=%s %s %s %s %s %s %s\nd2_policy=%s\nd2_clock=%s\nd2_frc=%s\n%s\n' \
          "$app" "$pid" "$born" "$hal" "$driver" "$client" "$event" "${policy#* }" "$now" "$frc" "$data"
        """#
    }

    let session: String
    let clock: Int
    let interpolation: GraphicsEnhancement.Status
    let superResolution: GraphicsEnhancement.Resolution
    let mode: AndroidGraphicsProbe.Mode?
    let outputFPS: Double?
    let ldsr: Bool
    private let command: String?

    init?(_ values: [String: String], layer: GameResolution.Layer, pid: Int, previous: AndroidGraphicsProbe.Snapshot?) {
        guard !layer.scene, let session = values["d2_session"], let now = Int(values["d2_clock"] ?? ""),
              now > 0, now < Int.max - 10 else { return nil }
        let id = session.split(separator: " ", omittingEmptySubsequences: false)
        guard id.count == 7, id[0] == layer.package, Int(id[1]) == pid,
              id[2...5].allSatisfy({ (Int($0) ?? 0) > 0 }), Set(id[3...5]).count == 3,
              let event = Double(id[6]), event > 0, event < Double(now) else { return nil }
        self.session = session
        clock = now
        let memc: Bool, sr: Bool
        switch values["d2_policy"] {
        case "fiAndsr": (memc, sr) = (true, true)
        case "frameInsert": (memc, sr) = (true, false)
        case "sr": (memc, sr) = (false, true)
        case "off": (memc, sr) = (false, false)
        default: return nil
        }
        // Reuse acknowledgments only on uninterrupted observations of the
        // same game, layer, services and strategy. Never carry over FPS.
        let prior = previous?.redmi
        let continuous = previous?.resolution?.layer == layer && prior?.session == session &&
            previous.map { $0.readAt.duration(to: .now) < .seconds(6) } == true &&
            prior.map { (0...7).contains(now - $0.clock) } == true
        command = values["d2_command"] ?? (continuous ? prior?.command : nil)
        var target = 0
        if let command {
            if command == "SceneID:0000" {
                guard !sr && !memc else { return nil }
            } else {
                var fields = [Substring: Substring]()
                for field in command.split(separator: ",", omittingEmptySubsequences: false) {
                    let pair = field.split(separator: ":", omittingEmptySubsequences: false)
                    guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty,
                          fields.updateValue(pair[1], forKey: pair[0]) == nil else { return nil }
                }
                guard fields["Category"] == "0", fields["MEMC"] == (memc ? "1" : "0"),
                      fields["LDSR"] == (sr ? "1" : "0"),
                      let input = Int(fields["InputFPS"] ?? ""), let output = Int(fields["TargetFPS"] ?? ""),
                      memc ? (input > 0 && input < output && output <= 480) : (input == 0 && output == 0) else { return nil }
                target = output
            }
        }
        superResolution = sr ? .on : .off
        ldsr = sr && command != nil
        let verified = values["d2_frc"] == (memc ? "1" : "0") && values["d2_memc"] == values["d2_frc"]
        interpolation = verified ? (memc ? .on : .off) : .unknown
        mode = verified && memc ? .init(method: 1, request: target, source: .displayChip) : nil
        // Rx0 includes overlays. Use it as a veto, never as the native game FPS.
        let rates = (values["d2_rates"] ?? "").split(separator: " ")
        if verified, memc, rates.count == 2, let rx = Int(rates[0]), let tx = Int(rates[1]),
           rx > 0, rx < tx, tx <= 480, target == 0 || Double(tx) <= 1.03 * Double(target) {
            outputFPS = Double(tx)
        } else { outputFPS = nil }
    }
}
