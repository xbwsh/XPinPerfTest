import Foundation

/// Dimensions belong to a visible game layer. They are unrelated to the
/// selected FPS counter on devices with separate UI, motion and color layers.
struct GameResolution: Equatable, Sendable {
    struct Pixels: Hashable, Codable, Sendable {
        let width: Int
        let height: Int

        init?(_ x: Substring, _ y: Substring) {
            func dimension(_ raw: Substring) -> Int? {
                let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
                guard raw.utf8.count <= 16, parts.count == 1 ||
                        (parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })),
                      let number = Int(parts[0]) else { return nil }
                return number
            }
            guard let width = dimension(x), let height = dimension(y) else { return nil }
            self.init(width: width, height: height)
        }

        init?(width: Int, height: Int) {
            guard (1...16384).contains(width), (1...16384).contains(height) else { return nil }
            self.width = width
            self.height = height
        }

        var label: String { "\(width) × \(height)" }
    }

    struct Layer: Hashable, Sendable {
        let name: String
        let package: String
        let scene: Bool
        let image: Pixels
        let display: Pixels
    }

    let layer: Layer
    var memcInput: Pixels?
    // Keep the SR module independent of the MEMC controller. ColorX can
    // report a live OSR3D mode even after the resize event has rolled out.
    struct Upscale: Equatable, Sendable {
        let input: Pixels
        let output: Pixels
    }
    enum Upscaler: Equatable, Sendable {
        case vnss(Pixels)
        case colorX(Upscale?)
        case ldsr
        case vsr(Upscale?)
    }
    var upscaler: Upscaler?

    var vnssOutput: Pixels? {
        guard case let .vnss(output) = upscaler else { return nil }
        return output
    }

    var osr: Upscale? {
        guard case let .colorX(size) = upscaler else { return nil }
        return size
    }

    var vsr: Upscale? {
        guard case let .vsr(size) = upscaler else { return nil }
        return size
    }

    // One read of SurfaceFlinger for both the existing FPS counter and geometry.
    // Only a visible app-owned layer can be joined to its Output Layer by full name.
    // MagicOS lists outputs first. Defer the join until both sections are complete.
    // Source crop is the displayed content, not the stride of the allocation.
    static func surfaceQuery(preview: Bool) -> String {
        let counter = preview ? "" : #"print "surface=" buf[n] " " substr($4,7) " " n"#
        return #"""
        dumpsys -t 2 SurfaceFlinger 2>/dev/null |
          grep -F -e "Layer [" -e "visible " -e "nameFlags=" -e "orientedDisplaySpace=" -e "Output Layer " -e "displayFrame=[" |
          awk -v app="$app" '
          index($0,"Layer [") && /^ *Layer \[[0-9]+\] / {
            name=""; out=""; n=""
            if (index($0,app) && index($0,"SurfaceView")) {
              n=$0; sub(/^ *Layer \[[0-9]+\] /,"",n)
            }
            next
          }
          n!="" {
            if ($1=="visible" && $3 ~ /^buffer=[0-9]+$/ && $4 ~ /^frame=[0-9]+$/) {
              name=n; buf[n]=substr($3,8)
              \#(counter)
            }
            n=""
          }
          name!="" && index($0,"nameFlags=") {
            if ($0 ~ /Picasso/) {
              role[name]="skip"
              for (i=1;i<=NF;i++) {
                if ($i=="PicassoColorSync") role[name]="color"
                if ($i=="PicassoUiColor") role[name]="base"
              }
            }
            name=""
          }
          index($0,"orientedDisplaySpace=") {
            space=$0; sub(/^.*bounds=Rect\(/,"",space); sub(/\).*/,"",space); gsub(/, */," ",space)
            split(space,xy," "); out=""; name=""
          }
          index($0,"- Output Layer ") {
            name=""
            out=$0; sub(/^[^(]*\(/,"",out); sub(/\)$/,"",out)
            if (!index(out,app) || !index(out,"SurfaceView")) out=""
            next
          }
          out!="" && index($0,"displayFrame=[") && index($0,"sourceCrop=[") {
            frame=$0; sub(/^.*displayFrame=\[/,"",frame); sub(/\].*/,"",frame)
            crop=$0; sub(/^.*sourceCrop=\[/,"",crop); sub(/\].*/,"",crop)
            if (split(frame,d," ")==4 && split(crop,c," ")==4 &&
                d[1]==0 && d[2]==0 && c[1]==0 && c[2]==0 && xy[1]==0 && xy[2]==0 &&
                ((d[3]==xy[3] && d[4]==xy[4]) || (d[3]==xy[4] && d[4]==xy[3]))) {
              names[++count]=out
              sizes[count]=c[3] " " c[4] " " xy[3] " " xy[4]
            }
            out=""
          }
          END {
            for (i=1;i<=count;i++) {
              n=names[i]
              if ((n in buf) && role[n]!="skip")
                print "geometry=" buf[n], (role[n]=="" ? "game" : role[n]), sizes[i], n
            }
          }'
        """#
    }

    static func select(_ rows: [String], package: String, pid: Int, selectedLayer: String?) -> GameResolution? {
        guard pid > 0 else { return nil }
        var layers = Set<Layer>()
        for row in rows {
            let f = row.split(separator: " ", maxSplits: 6)
            guard f.count == 7, let id = UInt64(f[0]), id >> 32 == UInt64(pid),
                  ["color", "game", "base"].contains(f[1]),
                  let display = Pixels(f[4], f[5]), let crop = Pixels(f[2], f[3]) else { continue }
            let name = String(f[6])
            guard AndroidGraphicsProbe.isGameLayer(name, package: package) else { continue }
            // Some vendors submit a portrait buffer while the game is in landscape.
            let rotated = (display.width > display.height) != (crop.width > crop.height)
            guard let image = rotated ? Pixels(f[3], f[2]) : crop else { continue }
            layers.insert(Layer(name: name, package: package, scene: f[1] == "color",
                                image: image, display: display))
        }
        let scenes = layers.filter(\.scene)
        let candidates = scenes.isEmpty ? layers.filter { selectedLayer == nil || $0.name == selectedLayer } : scenes
        guard candidates.count == 1, let layer = candidates.first else { return nil }
        return GameResolution(layer: layer)
    }

    /// Take the last live enable -> requested dimensions -> successful draw.
    /// A stale line in the log ring, an NPU model size or a panel resolution
    /// must never become a super-resolution result.
    func validatedOutput(_ evidence: String, level: Int) -> Pixels? {
        guard layer.scene, (1...2).contains(level), evidence.utf8.count <= 4096 else { return nil }
        let lines = evidence.split(whereSeparator: \.isNewline)
        guard lines.last == "bound", let first = lines.first, first.hasPrefix("clock=") else { return nil }
        let clock = first.dropFirst(6).split(separator: " ")
        guard clock.count == 4, let epoch = Double(clock[0]), let uptime = Double(clock[1]),
              let ticks = Double(clock[2]), let born = Double(clock[3]),
              epoch.isFinite, uptime.isFinite, ticks.isFinite, ticks > 0, born > 0,
              uptime > 0, born / ticks <= uptime else { return nil }
        let start = epoch - uptime + born / ticks
        var enabledAt: Double?
        var request: (time: Double, thread: UInt64, output: Pixels)?
        var confirmed: Pixels?
        for row in lines.dropFirst().dropLast() {
            let f = row.split(separator: " ")
            if f.first == "reset" {
                request = nil
                confirmed = nil
                continue
            }
            guard f.count >= 3, let time = Double(f[1]), time >= start, time <= epoch + 1 else {
                return nil
            }
            switch f[0] {
            case "level":
                enabledAt = Int(f[2]) == level ? time : nil
                request = nil
                confirmed = nil
            case "size":
                request = nil
                confirmed = nil
                guard f.count == 7, let enabledAt, (0...5).contains(time - enabledAt),
                      let thread = UInt64(f[2]), thread > 0,
                      Pixels(f[3], f[4]) == layer.image, let output = Pixels(f[5], f[6]),
                      output.width > layer.image.width, output.height > layer.image.height else { continue }
                request = (time, thread, output)
            case "draw":
                if let request, request.thread == UInt64(f[2]), (0...2).contains(time - request.time) {
                    confirmed = request.output
                }
            default: return nil
            }
        }
        return confirmed
    }

    /// Reduce just two vendor tags to numbers on the phone. Never transmit
    /// raw log messages or query other apps. Retry missing evidence sparingly.
    func vnssQuery(serial: String, pid: Int, level: Int) -> String {
        #"""
        app=\#(ADB.quote(layer.package))
        pid=\#(pid)
        [ "$(getprop ro.serialno)" = \#(ADB.quote(serial)) ] || exit 0
        [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] || exit 0
        now=$(date +%s)
        read up rest < /proc/uptime
        hz=$(getconf CLK_TCK 2>/dev/null)
        born=$(awk '{sub(/^.*\) /,"");print $20}' /proc/"$pid"/stat 2>/dev/null)
        printf 'clock=%s %s %s %s\n' "$now" "$up" "$hz" "$born"
        logcat -b main -d -v epoch --pid="$pid" EcoSdkManager:I VNSSWrapper:I '*:S' 2>/dev/null | awk -v p="$pid" -v a="$app" '
          $2!=p {next}
          $5=="EcoSdkManager:" && $6=="onVNSSEnabled:" {
            print "level", $1, ($7~/^enabled=[012]$/ ? substr($7,9) : 0)
            next
          }
          $5!="VNSSWrapper:" {next}
          $6=="deInitVNSS:" || $4=="E" || $4=="F" {print "reset";next}
          $6=="executeVNSS:" && $7~/^srcWidth=/ {
            if ($7~/^srcWidth=[0-9]+,$/ && $8~/^srcHeight=[0-9]+,$/ &&
                $9~/^dstWidth=[0-9]+,$/ && $10~/^dstHeight=[0-9]+,$/ &&
                ($13=="pkgName=" a "," || $13=="pkgName=" a)) {
              gsub(/,/,"")
              print "size", $1, $3, substr($7,10), substr($8,11), substr($9,10), substr($10,11)
            } else print "reset"
            next
          }
          $6=="vnss->draw()" {if ($7=="success.") print "draw", $1, $3;else print "reset"}' | tail -24
        [ "$(settings --user current get secure gamecube_super_resolution 2>/dev/null)" = "\#(level):$pid" ] &&
          [ "$(settings --user current get system vivo_sr_status 2>/dev/null)" = 2 ] &&
          [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] && echo bound
        """#
    }
}
