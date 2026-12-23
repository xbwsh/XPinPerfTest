// Stand-in for the native helper. All state is scoped to the test directory.
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
func emit(_ value: Any) throws {
    var data = try JSONSerialization.data(withJSONObject: value)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

switch args.first {
case "devices":
    let usb = [
        "id": "phone", "platform": "iPhone", "transport": "USB", "state": "device", "model": "iPhone17,2 · iOS 27.3"
    ]
    let wifi = FileManager.default.fileExists(atPath: root.appendingPathComponent("apple-wifi").path)
    var items = [usb]
    var excluded = Set<String>()
    for i in args.indices where args[i] == "--exclude" { excluded.insert(args[i + 1]) }
    if wifi {
        for id in ["wifi:phone", "wifi:other"] {
            items.append(usb.merging(["id": id, "transport": "Wi-Fi"], uniquingKeysWith: { _, b in b }))
        }
        try args.dropFirst().joined(separator: " ").write(
            to: root.appendingPathComponent("apple-args"), atomically: true, encoding: .utf8)
    }
    if args.contains("--only") { items = items.filter { $0["id"] == args.last } }
    try emit(["devices": items.filter { !excluded.contains($0["id"]!) }, "usbComplete": true, "wifiComplete": wifi])
case "apps":
    try emit([["id": "com.example.my-game", "name": "A&B 游戏"]])
case "sample":
    precondition(args.contains("--frame-batches"))
    try emit(["status": "准备镜像"])
    Thread.sleep(forTimeInterval: 0.12)
    try emit([
        "elapsed": 0, "sampledAt": 1_700_000_000, "cpu": 15, "gameFPS": 60,
        "gameIntervalsNS": Array(repeating: 20_833_333, count: 100), "gameSegment": 1, "deviceWatts": 2.3
    ])
    try emit([
        "elapsed": 1, "sampledAt": 1_700_000_001, "cpu": 16, "gameFPSStatus": "等待应用呈现帧",
        "gameSegment": 1, "gameIntervalsNS": [Int]()
    ])
    while let line = readLine(), let number = Int(line.split(separator: " ")[1]) {
        try emit(["resetID": number - 1])
        try emit(["elapsed": 10, "cpu": 95, "deviceWatts": 6.8])
        try emit(["resetID": number])
        try emit(["elapsed": 0, "sampledAt": 1_700_000_020, "cpu": 17, "gameSegment": 2])
    }
default: exit(1)
}
