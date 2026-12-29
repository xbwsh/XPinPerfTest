import Foundation

/// OriginOS on Q2 can use either the Nova display chip or a Vulkan GPU path.
/// A saved preset alone says nothing about the controller currently in use.
enum Q2Graphics {
    static func settingsFilter(keys: String) -> String {
        // Never send the lists of other games or their preferences to the host.
        #"""
        awk -v a="$app" '
          /\#(keys)/ {print; next}
          /^key_(frame_interpolation|super_resolution)_ecosystem=/ {
            key=($0~/^key_frame_/ ? "q2_preset" : "q2_sr")
            n=split($0,arr,/[{}]/); prefix="\"pkg\":\"" a "\",\"switchState\":"
            for (i=1;i<=n;i++) if (index(arr[i],prefix)==1) {
              v=substr(arr[i],length(prefix)+1)
              if (v~/^[0-9]+$/) print key "=" v
            }
          }'
        """#
    }

    static func route(_ values: [String: String], package: String, pid: Int, enabled: Substring,
                      method: Int, input: Int, output: Int, controller: String, rate: Int)
        -> (GraphicsEnhancement.Status, AndroidGraphicsProbe.Mode?)? {
        let handoff = values["gpu_memc_switch_to_ic_memc"]
        let gpu = values["gpu_memc_frame_rate"]
        let idle = gpu == "\(package)_0_\(pid)_0_-1_-1_-1"
        let nova = values["nova_memc_status"]
        let preset = values["q2_preset"]
        // The five-field record persists even when both controllers are off.
        // Older firmware and other games retain the original parser.
        guard handoff == "1_0_0_0_0" || handoff == "0_0_0_0_0" || controller == "GPU_MEMC" else { return nil }
        guard values["sdk_game_scene"]?.hasPrefix("\(package)_\(pid)_") == true else { return (.unknown, nil) }
        if enabled == "0", method == -1, input == 0, output == 0, preset == "0", idle, nova == "0",
           controller == "gameSdk:\(package)", handoff == "1_0_0_0_0" {
            return (.off, nil)
        }
        guard enabled == "1", method == 3, input > 0, input < output, output <= 480 else { return (.unknown, nil) }
        if controller == "NovaMemcDisplayEnhancegame_memc_start", rate == output, nova == "1", idle,
           handoff == "1_0_0_0_0", preset == "3" {
            return (.on, .init(method: method, request: output, source: .displayChip, preset: .peak))
        }
        // GPU_MEMC's controller value is the display request. The GPU record
        // separately binds the game, input, output and display rate to this PID.
        guard controller == "GPU_MEMC", nova == "0", handoff == "0_0_0_0_0" else { return (.unknown, nil) }
        let linked = values["gamecube_frame_interpolation_for_sr"]
        if values["q2_sr"] == "2", preset == "3" || preset == "4", let linked {
            // Extreme SR can override a saved 72:144 preset with a separate
            // live GPU request. Never treat either setting as measured FPS.
            let fields = linked.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0] == "1", fields[1] == "3", Int(fields[2]) == pid,
                  let from = Int(fields[3]), let to = Int(fields[4]), from > 0, from < to, to <= rate,
                  gpu == "\(package)_0_\(pid)_3_\(from)_\(to)_\(rate)" else { return (.unknown, nil) }
            return (.on, .init(method: method, request: to, source: .gpu, preset: .linked, combinedInput: from))
        }
        if preset == "4", linked == "0:3:\(pid):0:0", output <= rate,
           gpu == "\(package)_0_\(pid)_2_\(input)_\(output)_\(rate)" {
            return (.on, .init(method: method, request: output, source: .gpu, preset: .efficient,
                               combinedInput: input))
        }
        return (.unknown, nil)
    }

    /// A nonzero VSR format corroborates activity, never dimensions. Both
    /// Nova + high SR and linked GPU MEMC can leave vivo_sr_status at zero.
    static func superResolution(_ values: [String: String], pid: Int, mode: AndroidGraphicsProbe.Mode?)
        -> GraphicsEnhancement.Resolution {
        let config = values["gamecube_super_resolution"]
        guard values["nova_sr_status"] == "0", values["vsr_value_from_gamecube"] == "0",
              config == nil || config == "0:\(pid)" || config == "0:0" else { return .unknown }
        let inactive = values["gamecube_frame_interpolation_for_sr"] == "0:3:\(pid):0:0"
        let format = values["q2_format"]
        // An explicit, contradictory listener update during a switch takes
        // precedence over settings read earlier in the same shell.
        if values["q2_vsr"]?.hasSuffix(":-1") == true { return .unknown }
        switch (values["q2_sr"], values["vivo_sr_status"]) {
        case ("0", "0") where inactive && (format == nil || format == "0"): return .off
        // On Q2, selecting peak frame rate switches high SR from VSR 646
        // to 135. The selected game, PID and live Nova controller must agree.
        case ("1", "0") where inactive && format == "135" && mode?.preset == .peak &&
                mode?.source == .displayChip: return .high
        case ("1", "2") where inactive && format != "450" && (Int(format ?? "") ?? 0) > 0: return .high
        case ("2", "0") where mode?.preset == .linked && format != "135" && format != "646" &&
                (Int(format ?? "") ?? 0) > 0: return .extreme
        default: return .unknown
        }
    }

    struct Check: Sendable {
        let clock: Int
        let birth: Int
        let pixels: GameResolution.Pixels?
    }

    static let genshin = "com.miHoYo.Yuanshen"

    /// A change only invalidates a measured resize. No size is inferred
    /// from the quality level, and an inactive renderer needs no log scan.
    static func vsrQuery(previousPID: Int?) -> String {
        #"""
        if [ "$app" = "\#(genshin)" ] && [ "$fmt" -gt 0 ] 2>/dev/null; then (
          \#(AndroidGraphicsProbe.processClock)
          since=$start
          if [ "$pid" = "\#(previousPID ?? 0)" ]; then since=$((now-12)).000; fi
          logcat -b main -d -v epoch --pid="$pid" -T "$since" \#(vsrFilter) 2>/dev/null |
          awk -v p="$pid" -v start="$start" -v since="$since" -v now="$now" -v fmt="$fmt" -v born="$born" '
            $2==p && $5=="mdk" && $6~/^TelemetryReportWorker[.]reportTraceEvent/ &&
            $1+0>=start && $1+0>=since && $1+0<=now+1 {
              gsub(/\\/,"")
              if ($0~/"RenderResolution"[[:space:]]*:[[:space:]]*("[0-4]"|[0-4])[[:space:]]*[,}]/ && $1+0>=t+0) t=$1
            }
            END {if(t!="") print "q2_quality_time=" t}
            \#(vsrReducer)'
        ); fi
        """#
    }

    // Only the numeric fields needed for the current activation leave the phone.
    // Keep the original warning filter. The game's telemetry tag contains
    // more than the first field "mdk" on retail builds.
    private static let vsrFilter = #"-e 'RenderResolution|onVSRVulkanEnabled|gVSRValue=|mVSROutputFormat|catch resolution|swapChain size|updateFramebuffer' 'HookFramework(VK):I' 'VSRLog:D' '*:W'"#
    private static let vsrReducer = #"""
    $2==p && $1+0>=start && $1+0>=since && $1+0<=now+1 && fmt+0>0 {
      if ($5=="HookFramework(VK):" && $4=="I") {
        if ($6=="VSREnabledListener::onVSRVulkanEnabled:") {
          tick=($7=="enabled=" fmt ? $1 : -1); thread=0
        } else if ($6=="updateValues:" && $7~/^gVSRValue=/ && $7!="gVSRValue=" fmt ",") {
          tick=-1; thread=0
        }
      }
      if ($5!="VSRLog" || $6!=":" || $4!="D" || tick<=0) next
      if ($9=="QueuePresent," && $16=="mVSROutputFormat") {
        thread=0; hits=0; caught=0; chain=""; pair=""; conflict=0
        if ($21==fmt "," && $1-tick>=0 && $1-tick<=2 &&
            $22=="mCurrentRenderMode:1," && $30=="VSROutputFormat:0," && $NF=="bInitResolutionSuccess:1" &&
            $24~/^width:[0-9]+,$/ && $26~/^height:[0-9]+,$/) {
          thread=$3; begun=$1
          w=substr($24,7)+0; h=substr($26,8)+0
        }
      }
      if ($3!=thread || $1<begun || $1-begun>1) next
      if ($7=="VSR1SRManager" && $8=="catch" && $9=="resolution") caught=($10=="state:1")
      if (caught && $8=="getSwapchainImages" && $11=="swapChain") chain=$12
      if (chain=="size:" w "x" h && $8=="updateFramebuffer," && $23=="BackFrambuffer:0" &&
          $15~/^width:[0-9]+$/ && $16=="to" && $17~/^[0-9]+,$/ &&
          $18=="height" && $19~/^[0-9]+$/ && $20=="to" && $21~/^[0-9]+,$/) {
        dims=(substr($15,7)+0) " " $19 " " ($17+0) " " ($21+0)
        if (pair!="" && dims!=pair) conflict=1
        pair=dims; hits++
      }
    }
    END {
      if (fmt+0>0 && born+0>0) {
        print "q2_vsr=" p ":" born ":" fmt ":" (tick=="" ? 0 : tick)
        if (tick>0 && thread && caught && chain=="size:" w "x" h && hits>=2 && !conflict)
          print "q2_resize=" w " " h " " pair
      }
    }
    """#

    /// Re-activating the same format creates a new measurement boundary,
    /// even if the game layer did not change size. A zero timestamp means
    /// the overlapping log window contained no new switch.
    struct VSRCheck: Sendable {
        let birth: Int
        let format: Int
        let activation: Double
        var resize: GameResolution.Upscale?

        init?(_ values: [String: String], pid: Int, layer: GameResolution.Layer,
              qualityTime: Double?, prior: VSRCheck?) {
            guard !layer.scene, let row = values["q2_vsr"] else { return nil }
            let fields = row.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4, Int(fields[0]) == pid, let birth = Int(fields[1]), birth > 0,
                  let format = Int(fields[2]), format > 0, String(format) == values["q2_format"],
                  let stamp = Double(fields[3]), stamp.isFinite, stamp >= 0 else { return nil }
            if stamp == 0 {
                guard let prior, prior.birth == birth, prior.format == format else { return nil }
                self = prior
                if (qualityTime ?? 0) > activation { resize = nil }
                return
            }
            self.birth = birth
            self.format = format
            activation = stamp
            guard (qualityTime ?? 0) <= stamp, let record = values["q2_resize"] else { return }
            let parts = record.split(separator: " ")
            guard parts.count == 6, GameResolution.Pixels(parts[0], parts[1]) == layer.image,
                  let input = GameResolution.Pixels(parts[2], parts[3]),
                  let output = GameResolution.Pixels(parts[4], parts[5]),
                  input.width < output.width, input.height < output.height,
                  (0...3).contains(output.width - layer.image.width),
                  (0...3).contains(output.height - layer.image.height),
                  abs(input.width * output.height - input.height * output.width) <= 2 * output.width else { return }
            resize = .init(input: input, output: output)
        }
    }

    /// Active GPU MEMC reports renderSize when it first sees a new render
    /// target. Poll only the delta with a small overlap while identity is stable.
    static func query(serial: String, since: Int?) -> String {
        let limit = since.map { "-T \($0 - 1).000" } ?? ""
        return #"""
        fmt=$(getprop sys.game.vsr.vsr_output_format 2>/dev/null)
        case "$fmt" in ''|*[!0-9]*) ;; *) printf 'q2_format=%s\n' "$fmt" ;; esac
        if printf '%s\n' "$state" | grep -Exq 'q2_preset=4|q2_sr=2' &&
           printf '%s\n' "$state" | grep -Fq "gamecube_frame_interpolation=1:3:$pid:"; then (
        set -o pipefail
        [ "$(getprop ro.serialno)" = \#(ADB.quote(serial)) ] || exit 0
        now=$(date +%s)
        read up rest < /proc/uptime
        hz=$(getconf CLK_TCK 2>/dev/null)
        born=$(awk '{sub(/^.*\) /,"");print $20}' /proc/"$pid"/stat 2>/dev/null)
        event=$(logcat -b main -d -v epoch --pid="$pid" \#(limit) MEMCManagerVk:I '*:S' 2>/dev/null |
        awk -v p="$pid" -v a="$app" '
          $2!=p || $5!="MEMCManagerVk:" || $6!=("[" a ",") {next}
          $8=="onMEMCVulkanEnabled:" || $8=="updateMEMCErrorCode:" ||
          ($8=="reset:" && ($9=="reason=reinit." || ($9=="reason=memc" && $10=="disable."))) {
            last="reset " $1; next
          }
          $8=="onPreQueuePresentKHR:" {
            last="reset " $1
            if ($4=="I" && $9=="mInitSuccess=true," && $11~/^surfaceSize=\[[0-9]+x[0-9]+\],$/ &&
                $12~/^renderSize=\[[0-9]+x[0-9]+\],$/) {
              s=$11; r=$12; sub(/^surfaceSize=\[/,"",s); sub(/^renderSize=\[/,"",r)
              sub(/\],$/,"",s); sub(/\],$/,"",r); sub(/x/," ",s); sub(/x/," ",r)
              last="size " $1 " " s " " r
            }
          }
          END {if(last!="")print last}') || exit 0
        [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] &&
          [ "$(getprop sys.game.vsr.vsr_output_format 2>/dev/null)" = "$fmt" ] &&
          [ "$(settings get global gpu_memc_switch_to_ic_memc 2>/dev/null)" = 0_0_0_0_0 ] &&
          printf 'q2_render=%s %s %s %s|%s\n' "$now" "$up" "$hz" "$born" "$event"
        ); fi
        """#
    }

    static func read(_ evidence: Substring, layer: GameResolution.Layer, prior: Check?) -> Check? {
        guard !layer.scene, evidence.utf8.count <= 512 else { return nil }
        let lines = evidence.split(separator: "|", omittingEmptySubsequences: false)
        guard lines.count == 2 else { return nil }
        let clock = lines[0].split(separator: " ")
        guard clock.count == 4, let epoch = Int(clock[0]), epoch > 1,
              let uptime = Double(clock[1]), uptime.isFinite, uptime > 0,
              let hz = Int(clock[2]), hz > 0, let birth = Int(clock[3]), birth > 0,
              Double(birth) / Double(hz) <= uptime else { return nil }
        if let prior {
            guard prior.birth == birth, (0...7).contains(epoch - prior.clock) else { return nil }
        }
        if lines[1].isEmpty {
            return Check(clock: epoch, birth: birth, pixels: prior?.pixels)
        }
        let parts = lines[1].split(separator: " ")
        let start = Double(epoch) - uptime + Double(birth) / Double(hz)
        guard parts.count >= 2, let time = Double(parts[1]), time >= start, time <= Double(epoch) + 1 else { return nil }
        if parts[0] == "reset", parts.count == 2 { return Check(clock: epoch, birth: birth, pixels: nil) }
        guard parts.count == 6, parts[0] == "size", GameResolution.Pixels(parts[2], parts[3]) == layer.image,
              let pixels = GameResolution.Pixels(parts[4], parts[5]) else { return nil }
        return Check(clock: epoch, birth: birth, pixels: pixels)
    }
}
