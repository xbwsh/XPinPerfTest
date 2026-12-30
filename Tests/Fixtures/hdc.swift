import Darwin
// Local HDC transcript. Never send these commands to a device.
import Foundation

let fm = FileManager.default
let args = Array(CommandLine.arguments.dropFirst())
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
precondition(fm.changeCurrentDirectoryPath(root.path))
let wifi = fm.fileExists(atPath: "port-reset") ? "192.168.2.4:5555" : "192.0.2.4:5555"
let moved = "192.0.2.44:38457"
let nonstandard = "192.0.2.4:38457"
let game = "com.example.game.hw"
let node = (337 << 32) + 11
let period = 8_333_333
let log = open("hdc-calls", O_CREAT | O_APPEND | O_WRONLY, 0o600)
precondition(log >= 0)
let record = "[" + args.map { String(reflecting: $0) }.joined(separator: ", ") + "]\n"
try FileHandle(fileDescriptor: log, closeOnDealloc: true).write(contentsOf: Data(record.utf8))

func flag(_ key: String) -> Bool { fm.fileExists(atPath: key) }
func touch(_ key: String) { _ = fm.createFile(atPath: key, contents: nil) }
// Real HDC can report errors on stdout and still return zero.
func fail(_ message: String = "[Fail] target unavailable") -> Never {
    print(message)
    exit(0)
}

if args == ["list", "targets", "-v"] {
    if flag("failure") { fail() }
    if !flag("no-usb") {
        print("serial2\t\tUSB\t\(flag("unauthorized") ? "Unauthorized" : "Connected")\tlocalhost\thdc")
    }
    if flag("wifi") {
        print("\(wifi)\t\tTCP\tConnected\tlocalhost\thdc")
    } else if flag("wifi-unauthorized") {
        print("\(wifi)\t\tTCP\tUnauthorized\tlocalhost\thdc")
    } else if flag("was-connected") && !flag("drop-offline") {
        print("\(wifi)\t\tTCP\tOffline\tlocalhost\thdc")
    } else if flag("no-usb") && !flag("moved") && !flag("nonstandard") {
        print("[Empty]\n\thdc")
    }
    if flag("moved") { print("\(moved) TCP Connected localhost hdc") }
    if flag("nonstandard") { print("\(nonstandard) TCP Connected localhost hdc") }
} else if args == ["tconn", "192.168.2.4:38457"] && flag("port-reset") {
    fail("[Fail]Connect failed")
} else if args == ["tconn", nonstandard] && flag("reported-port") {
    touch("nonstandard")
    print("Connect OK")
} else if args == ["tconn", nonstandard, "-remove"] {
    try fm.removeItem(atPath: "nonstandard")
    print("Remove OK")
} else if args == ["tconn", wifi] {
    if flag("auth-failed") { fail("[Fail]Connect failed: Auth failed") }
    if flag("late-listener") { touch("hidden-listener") }
    if flag("needs-port") && !flag("listening") { fail("[Fail]Connect failed") }
    if flag("retry-once") && !flag("retried") {
        touch("retried")
        fail("Connect failed")
    }
    if flag("delayed") {
        touch("opening")
        Thread.sleep(forTimeInterval: 0.5)
    }
    touch("wifi")
    if flag("repeat") { fail("[Fail]Target is connected, repeat operation") }
    print("Connect OK")
} else if args == ["-t", "serial2", "tmode", "port", "5555"] {
    if flag("port-denied") || flag("no-usb") || flag("unauthorized") { fail() }
    touch("listening")
    if flag("lost-ack") { fail() }
    print("Set device run mode successful.")
} else if args == ["tconn", wifi, "-remove"] {
    if flag("hold-remove") {
        touch("removing")
        for _ in 0..<100 {
            if !flag("hold-remove") { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
    if flag("refuse-remove") { fail("Remove failed") }
    try fm.removeItem(atPath: "wifi")
    touch("was-connected")
    print("Remove OK")
} else if args.count == 4 && args[0] == "-t" && args[2] == "shell" {
    let key = args[1]
    let command = args[3]
    if key == wifi {
        if !flag("wifi") { fail() }
    } else if key == moved || key == nonstandard {
        if !flag(key == moved ? "moved" : "nonstandard") { fail() }
    } else if key != "serial2" || flag("no-usb") || flag("unauthorized") {
        fail()
    }
    var id = String(repeating: key == wifi && flag("replacement") ? "d" : "a", count: 64)
    if flag("unidentified") || (flag("unidentified-wifi") && key == wifi) { id = "" }
    if flag("different-usb") && key == "serial2" { id = String(repeating: "e", count: 64) }
    if flag("stalled-wifi") && key == wifi { Thread.sleep(forTimeInterval: 7) }
    let primary = command.hasPrefix("aa dump -a")
    let fallback = command.hasPrefix("hidumper -s AbilityManagerService")
    func appIdentity() {
        if command.contains("echo XPIN_APP_ID") { print("\nXPIN_APP_ID") }
        if command.contains("bm get -u") { print("udid of current device is :\n" + id) }
    }
    if (primary || fallback || command.hasPrefix("bm dump -a")) && flag("query-timeout") {
        Thread.sleep(forTimeInterval: 6)
    }
    if primary || fallback {
        let front = flag("focus-other") ? "com.example.empty" : game
        if flag("focus-slow") { touch("focus-started"); Thread.sleep(forTimeInterval: 0.35) }
        print("  AbilityRecord ID #1\n    bundle name [com.example.other]\n    ability type [PAGE]\n    state #BACKGROUND")
        print("  AbilityRecord ID #2\n    bundle name [com.example.helper]\n    ability type [SERVICE]\n    app state #FOREGROUND")
        print("  AbilityRecord ID #3\n    bundle name [com.example.starting]\n    ability type [PAGE]\n    state #FOREGROUNDING")
        if flag("focus-home") {
            print("  AbilityRecord ID #31 state #FOREGROUND  start time [123]\n    bundle name [com.ohos.sceneboard]\n    ability type [UIEXTENSION]\n    app state #FOREGROUND")
        } else if primary && flag("focus-legacy") {
            print("  AbilityRecord ID #3 state #ACTIVE\n    bundle name [com.ohos.sceneboard]\n    ability type [SERVICE]\n    app state #FOREGROUND")
        } else if !flag("focus-none") {
            print("  AbilityRecord ID #4\n    bundle name [\(front)]\n    ability type [PAGE]\n    state #FOREGROUND  start time [123]")
            if flag("focus-multiple") {
                print("  AbilityRecord ID #5\n    bundle name [com.example.split]\n    ability type [PAGE]\n    state #FOREGROUND")
            }
        }
        appIdentity()
        exit(0)
    }
    if command.contains("param get") && !command.contains("ifconfig wlan0") {
        print("const.product.name=华为 测试机 ")
        print("const.product.model=DEV-01")
        print("const.product.os.dist.name=HarmonyOS")
        print("const.product.os.dist.version=7.0.0")
        print("const.product.software.version=DEV-01 7.0.0.100")
        print("const.ohos.fullname=OpenHarmony-7.0.0.100")
        print("udid of current device is :\n" + id)
    } else if command.contains("ifconfig wlan0") && command.contains("bm get -u") {
        if flag("usb-changed") { id = String(repeating: "b", count: 64) }
        print("udid of current device is :\n" + id)
        print("wlan0     Link encap:Ethernet")
        if flag("reported-port") { print("XPIN_HDC_PORT=38457") }
        if flag("hidden-listener") && command.contains("grep LISTEN") {
            print("XPIN_HDC_PORT=Get parameter \"persist.hdc.port\" fail! errNum is:1002!")
            print("tcp  0  0 0.0.0.0:5555  0.0.0.0:*  LISTEN  -")
            print("tcp  0  0 0.0.0.0:12345 0.0.0.0:*  LISTEN  -")
        }
        if !flag("no-ip") { print("          inet addr:192.0.2.4  Bcast:192.0.2.255  Mask:255.255.255.0") }
    } else if command == "bm get -u" {
        if key != "serial2" && flag("warming") && !flag("warm") { touch("warm"); exit(0) }
        if key == wifi && flag("silent-after-handshake") { touch("unidentified-wifi") }
        print("udid of current device is :\n" + id)
    } else if command.hasPrefix("bm dump -a -l") {
        if flag("legacy") { fail("[Fail] unsupported option -l") }
        if flag("slow-catalog") { touch("catalog-started"); Thread.sleep(forTimeInterval: 0.4) }
        print(#"[{"bundleName":"com.example.game.hw","label":"示例游戏"},{"bundleName":"com.example.empty","label":""}]"#)
        appIdentity()
    } else if command.hasPrefix("bm dump -a") {
        print("ID: 100:\n\t\(game)")
        appIdentity()
    } else if command == "bm dump -n \(game)" {
        print(game + ":")
        print(#"{"applicationInfo":{"bundleName":"com.example.game.hw","versionName":"1.2.3"}}"#)
    } else if command.contains("3302") {
        if flag("delayed-wireless") { Thread.sleep(forTimeInterval: 2.72) }
        if flag("slow-battery") { touch("battery-busy"); Thread.sleep(forTimeInterval: 1.4) }
        if flag("fail-battery") { fail() }
        let tick = (Int((try? String(contentsOfFile: "battery-tick", encoding: .utf8)) ?? "") ?? 0) + 1
        try String(tick).write(toFile: "battery-tick", atomically: true, encoding: .utf8)
        if command.contains("/proc/stat") { print("cpu  \(30*tick) 0 \(10*tick) \(60*tick) 0 0 0 0 0 0") }
        print("chargingStatus: 0\npluggedType: 0\nvoltage: 4000000\npresent: 1\nnowCurrent: -1100")
        if command.contains("bm get -u") { print("udid of current device is :\n" + id) }
    } else if command.contains("XPIN_PID") || command.contains("fps UnityPlayerSurface")
        || command.contains("fps -id ")
    {
        var tick = Int((try? String(contentsOfFile: "tick", encoding: .utf8)) ?? "") ?? 0
        if command.contains("XPIN_PID") {
            if command.contains("pidof com.example.empty") {
                print("XPIN_PID\n")
                if command.contains("bm get -u") { print("udid of current device is :\n" + id) }
                exit(0)
            }
            if !command.contains("pidof \(game)") { fail() }
            if flag("slow-frames") { touch("frames-busy"); Thread.sleep(forTimeInterval: 1.4) }
            if flag("fail-frames") { fail() }
            let transient = flag("transient") && command.contains("XPIN_FRAMES")
            if !flag("transient") || transient { tick += 1 }
            try String(tick).write(toFile: "tick", atomically: true, encoding: .utf8)
            print("XPIN_PID\n337")
            print(" surface [OtherWindow] NodeId[4294967297] LayerId[4294967297]:")
            if !flag("background") && !transient {
                print(" surface [UnityPlayerSurface] NodeId[\(node)] LayerId[\(node)]:")
                print("""
                 layerRect = [0, 0, 1320, 2848], cropRect = [0, 0, 786, 1692],visibleRegions[0] = [0, 0, 1320, 2848],
                   BufferQueue:
                    default-size = [2848x1320], FIFO = 5, name = UnityPlayerSurface
                    bufferQueueCache:
                      sequence = 8, bufferId = 45, state = 0, timestamp = 0, config = [1320x2848, 8, 12, 0]
                      sequence = 7, bufferId = 44, state = 3, timestamp = 0, config = [786x1692, 8, 12, 0]
                """)
                if flag("other-unity") {
                    print(" surface [UnityPlayerSurface] NodeId[8589934593] LayerId[8589934593]:")
                }
                if flag("new-unity") {
                    print(" surface [UnityPlayerSurface] NodeId[\(node + 1)] LayerId[\(node + 1)]:")
                }
            }
            if command.contains("bm get -u") { print("udid of current device is :\n" + id) }
            if command.contains("XPIN_FRAMES") { print("XPIN_FRAMES") }
        }
        if !command.contains("XPIN_PID") && command.contains("bm get -u") { print("udid of current device is :\n" + id) }
        let byName = command.contains("fps UnityPlayerSurface")
        if command.contains("fps -id ") || byName {
            if byName && flag("hidden-unity") {
                fail(#"There are multiple surfaces with the same name, please use "fps -id NodeId" to query."#)
            }
            if !byName {
                if flag("legacy-fps") { fail("-- The recently fps records info of screens:") }
                if command.contains("fps -id \(node)'") {
                    if flag("new-unity") { tick -= 1 }
                } else if !flag("new-unity") || !command.contains("fps -id \(node + 1)'") {
                    fail()
                }
            }
            print(" surface [UnityPlayerSurface]:")
            for i in 0..<384 {
                let stamp = (1000 + tick * 120 - i) * period
                print("\(stamp - 12_000_000):\(stamp)")
            }
        }
    } else {
        fail()
    }
} else {
    fail()
}
