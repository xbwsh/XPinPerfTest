import Foundation

/// The OnePlus 15 and 16 queue OFRC buffers into the game's own SurfaceView.
/// A game-capability flag and a preferred refresh rate both persist when off.
enum OnePlusGraphics {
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
      $1=="GameName:" || $1=="Running:" || $1=="Sequence:" ||
      $1=="mCurPolicy:" || $1=="CurPolicy:" || $1=="PloliciesByRate:" || $1=="PoliciesByRate:" {
        key=$1; sub(/:$/, "", key); sub(/^[^:]+: */, ""); print key "=" $0
      }'
    ps -T -p "$pid" -o PID,TID,COMM 2>/dev/null | awk -v p="$pid" '
      $1==p && ($3=="[GameAssistant0]" || $3=="GameAssistant0") {print "assistant=" $2}'
    if [ "$model" = PYB110 ] && [ "$app" = com.miHoYo.Yuanshen ]; then (
    \(osrCommand)
    ); fi
    """

    // ColorX repeats the active OSR3D tuple roughly every 10 s.
    // A change notification by itself only signals a request.
    // Only reduce these records from the game process, never export logs.
    static let osrCommand = #"""
    \#(AndroidGraphicsProbe.processClock)
    result=$(logcat -b main -d -v epoch --pid="$pid" colorx:D '*:S' 2>/dev/null |
      awk -v p="$pid" -v a="$app" -v start="$start" -v now="$now" '
      $2!=p || $5!="colorx" || $6!=":" || $1<start || $1>now+1 {next}
      $7=="[sr]" && $10=="OSR" {
        state=""
        if ($11=="[" a "]") request=$12
        else request="invalid"
        next
      }
      $7=="[OSR3D]" && $8 ~ /^\[/ {
        if ($4!="I" || NF!=14 || $9!~/^[01],$/ || $10!~/^[01],$/ || $12!="3," || $13!="1," || $14!="0]") {
          state=""; next
        }
        level=""
        if ($8=="[0," && $11=="0," && (request=="" || request=="[0]")) level="0"
        if ($8=="[193," && $11=="1," && (request=="" || request=="[110]")) level="1"
        if ($8=="[1," && $11=="3," && (request=="" || request=="[130]" || request=="[230]")) level="3"
        stamp=$1; state=level
      }
      END {if (state!="" && stamp>=now-15) print state}')
    [ -n "$result" ] && [ "$(pidof "$app" 2>/dev/null)" = "$pid" ] && echo "osr=$pid $result"
    """#

    static func superResolution(_ values: [String: String], package: String) -> GraphicsEnhancement.Status {
        guard values["brand"] == "OnePlus", values["model"] == "PYB110", values["firmware"] == firmware["PYB110"],
              package == "com.miHoYo.Yuanshen", let pid = values["pid"] else { return .unknown }
        switch values["osr"] {
        case "\(pid) 0": return .off
        case "\(pid) 1", "\(pid) 3": return .on
        default: return .unknown
        }
    }

    static func interpolation(_ values: [String: String], package: String) -> GraphicsEnhancement.Status {
        guard values["brand"] == "OnePlus", Self.firmware[values["model"] ?? ""] != nil,
              values["Running"] == "true", values["GameName"] == package,
              values["CurrPkgName"] == package, values["FrontApp"] == package,
              values["CurPkgName"] == package, let policy = values["mCurPolicy"],
              values["CurPolicy"] == policy, UInt64(values["Sequence"] ?? "") != nil,
              let votes = Self.votes(values["PloliciesByRate"] ?? values["PoliciesByRate"]) else { return .unknown }
        switch policy {
        case "3, POLICY_MEMC" where (votes[3] ?? 0) > 0: return .on
        case "1, POLICY_SYSTEM" where votes[3] == nil && (votes[1] ?? 0) > 0 &&
            (UInt64(values["assistant"] ?? "") ?? 0) > 0: return .off
        default: return .unknown
        }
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
}
