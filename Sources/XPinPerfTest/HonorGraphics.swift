import Foundation

/// WIN RT / Honor of Kings. The MagicOS switch is relayed to the game.
/// Neither the panel refresh rate nor the AGP target identifies a processor.
enum HonorGraphics {
    static let stateCommand = #"""
    [ "$brand" = HONOR ] && [ "$app" = com.tencent.tmgp.sgame ] &&
      [ "$(getprop ro.product.model)" = AAK-AN00 ] &&
      [ "$(getprop ro.build.version.release)" = 17 ] &&
      [ "$(getprop sys.aps.game.pkgname)" = "$app" ] || exit 0
    svc=$(pidof AGPService 2>/dev/null)
    case "$svc" in ''|*[!0-9]*) exit 0 ;; esac
    \#(AndroidGraphicsProbe.processClock)
    result=$(logcat -b main -b system -d -v epoch --pid="$svc" -T "$((now-9)).000" AGPService:D '*:S' 2>/dev/null |
      awk -v p="$svc" -v a="$app" -v start="$start" -v now="$now" '
      $2!=p || $5!="AGPService:" || $1<start || $1<now-8 || $1>now+1 {next}
      $6=="GameDynamicSwitchManager-SetSurperFrameStatus:" || index($6,"UpdateV2GTXSuperFrameSwitchState") {
        step=0; next
      }
      $6=="SolutionManager-doFrameDecision:" {
        step=0
        if ($7=="pkg" && $8==a "," && $9=="GameMode" && $10=="2," && $11=="superRender" &&
            $13=="superFrame" && ($14=="0," || $14=="2,") && $15=="iris" && $16=="0,") {
          state=substr($14,1,1); thread=$3; when=$1; step=1
        }
        next
      }
      $6=="AddFrameController:" && ($7=="SolutionName:" || $7=="enableMode") {
        if ($3!=thread || $1<when || $1-when>0.2) step=0
        else if (step==1 && $7=="SolutionName:" && $8=="0," && $9=="enable" && $10=="is" && $11=="0") step=2
        else if (step==2 && $7=="enableMode" && $8=="is:" && $9=="0") step=3
        else step=0
      }
      END { if (step==3) print state }')
    [ -n "$result" ] && [ "$(pidof AGPService 2>/dev/null)" = "$svc" ] &&
      [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] && [ "$(getprop sys.aps.game.pkgname)" = "$app" ] &&
      echo "honor=AAK-AN00 $pid $result"
    """#

    static func status(_ values: [String: String], package: String) -> GraphicsEnhancement.Status? {
        guard package == "com.tencent.tmgp.sgame", let pid = values["pid"] else { return nil }
        switch values["honor"] {
        case "AAK-AN00 \(pid) 0": return .off
        case "AAK-AN00 \(pid) 2": return .on
        default: return nil
        }
    }
}
