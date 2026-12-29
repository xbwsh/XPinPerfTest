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

    enum Route { case peak, linked, efficient }

    static func route(_ values: [String: String], package: String, pid: Int, enabled: Substring,
                      method: Int, input: Int, output: Int, controller: String, rate: Int)
        -> (GraphicsEnhancement.Status, Route?)? {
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
            return (.on, .peak)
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
            return (.on, .linked)
        }
        if preset == "4", linked == "0:3:\(pid):0:0", output <= rate,
           gpu == "\(package)_0_\(pid)_2_\(input)_\(output)_\(rate)" {
            return (.on, .efficient)
        }
        return (.unknown, nil)
    }

    /// A nonzero VSR format corroborates activity, never dimensions. Both
    /// Nova + high SR and linked GPU MEMC can leave vivo_sr_status at zero.
    static func superResolution(_ values: [String: String], pid: Int, mode: Route?)
        -> GraphicsEnhancement.Status {
        let config = values["gamecube_super_resolution"]
        guard values["nova_sr_status"] == "0", values["vsr_value_from_gamecube"] == "0",
              config == nil || config == "0:\(pid)" || config == "0:0" else { return .unknown }
        let inactive = values["gamecube_frame_interpolation_for_sr"] == "0:3:\(pid):0:0"
        let format = values["q2_format"]
        // An explicit, contradictory listener update during a switch takes
        // precedence over settings read earlier in the same shell.
        if values["q2_vsr_conflict"] == "1" { return .unknown }
        switch (values["q2_sr"], values["vivo_sr_status"]) {
        case ("0", "0") where inactive && (format == nil || format == "0"): return .off
        // On Q2, selecting peak frame rate switches high SR from VSR 646
        // to 135. The selected game, PID and live Nova controller must agree.
        case ("1", "0") where inactive && format == "135" && mode == .peak: return .on
        case ("1", "2") where inactive && format != "450" && (Int(format ?? "") ?? 0) > 0: return .on
        case ("2", "0") where mode == .linked && format != "135" && format != "646" &&
                (Int(format ?? "") ?? 0) > 0: return .on
        default: return .unknown
        }
    }

    // The active format and switch events are enough to detect SR.
    // Do not collect framebuffer, render quality or swapchain details.
    static let stateCommand = #"""
    fmt=$(getprop sys.game.vsr.vsr_output_format 2>/dev/null)
    case "$fmt" in ''|*[!0-9]*) ;; *) printf 'q2_format=%s\n' "$fmt" ;; esac
    if [ "$app" = com.miHoYo.Yuanshen ] && [ "$fmt" -gt 0 ] 2>/dev/null; then (
      \#(AndroidGraphicsProbe.processClock)
      logcat -b main -d -v epoch --pid="$pid" -T "$((now-12)).000" 'HookFramework(VK):I' '*:S' 2>/dev/null |
        awk -v p="$pid" -v start="$start" -v now="$now" -v fmt="$fmt" '
          $2==p && $1+0>=start && $1+0<=now+1 && $5=="HookFramework(VK):" && $4=="I" {
            if ($6=="VSREnabledListener::onVSRVulkanEnabled:") conflict=($7!="enabled=" fmt)
            if ($6=="updateValues:" && $7~/^gVSRValue=/ && $7!="gVSRValue=" fmt ",") conflict=1
          }
          END {if (conflict) print "q2_vsr_conflict=1"}'
    ); fi
    """#
}
