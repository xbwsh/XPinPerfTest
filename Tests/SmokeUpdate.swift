// Optional macOS desktop test. The test helper uses a unique app ID and
// staging root. An installed copy or pending user update cannot be replaced.
import Foundation

let files = FileManager.default
let base = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
    "XPinSmoke-\(UUID())", isDirectory: true)
let identifier = "local.xpinperftest.test.\(UUID())"
let compiler = ["swiftc", "-swift-version", "5", "-module-cache-path", root.appendingPathComponent("module-cache").path]

func start(_ command: String, _ args: [String]) throws -> Process {
    let process = Process()
    process.currentDirectoryURL = base
    process.executableURL = URL(fileURLWithPath: command)
    process.arguments = args
    try process.run()
    return process
}

func wait(_ process: Process, _ seconds: TimeInterval) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    guard !process.isRunning else {
        process.terminate()
        throw CocoaError(.executableRuntimeMismatch, userInfo: [NSLocalizedDescriptionKey: "Test timed out"])
    }
    guard process.terminationStatus == 0 else {
        throw CocoaError(
            .executableLoad, userInfo: [NSLocalizedDescriptionKey: "Test exited \(process.terminationStatus)"])
    }
}

func run(_ command: String, _ args: [String]) throws {
    try wait(start(command, args), 90)
}

func compile() throws {
    var source = try String(
        contentsOf: base.appendingPathComponent("Sources/XPinPerfTest/UpdateTransaction.swift"), encoding: .utf8)
    guard let begin = source.range(of: "    static let identifier"),
        let end = source.range(of: "    static let failureLog"), begin.lowerBound < end.lowerBound
    else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let settings = """
            static let identifier = \(String(reflecting: identifier))
            static let root = URL(fileURLWithPath: \(String(reflecting: root.path)), isDirectory: true)

        """
    source.replaceSubrange(begin.lowerBound..<end.lowerBound, with: settings)
    let transaction = root.appendingPathComponent("UpdateTransaction.swift")
    try source.write(to: transaction, atomically: true, encoding: .utf8)
    let dummy = root.appendingPathComponent("Dummy.swift")
    try """
    import AppKit
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let info = Bundle.main.infoDictionary!
    let marker = URL(fileURLWithPath: info["TestMarker"] as! String)
    let lifetime = info["TestLifetime"] as! Double
    DispatchQueue.main.async {
        try! Data().write(to: marker)
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { app.terminate(nil) }
    }
    app.run()
    """.write(to: dummy, atomically: true, encoding: .utf8)
    let helper = root.appendingPathComponent("XPinPerfTestUpdate")
    try run("/usr/bin/xcrun", compiler + [dummy.path, "-o", root.appendingPathComponent("Dummy").path])
    try run(
        "/usr/bin/xcrun",
        compiler + ["-parse-as-library", transaction.path, "Sources/XPinPerfTestUpdate/main.swift", "-o", helper.path])
    try run("/usr/bin/codesign", ["--force", "--sign", "-", helper.path])
}

func bundle(_ path: URL, version: String, marker: URL, lifetime: Double) throws {
    let contents = path.appendingPathComponent("Contents")
    for subdirectory in ["Helpers", "MacOS"] {
        try files.createDirectory(at: contents.appendingPathComponent(subdirectory), withIntermediateDirectories: true)
    }
    let info: [String: Any] = [
        "CFBundleExecutable": "Dummy", "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version, "CFBundleVersion": version, "LSUIElement": true,
        "LSMinimumSystemVersion": "13.0", "TestMarker": marker.path, "TestLifetime": lifetime
    ]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(
        to: contents.appendingPathComponent("Info.plist"))
    try files.copyItem(
        at: root.appendingPathComponent("XPinPerfTestUpdate"),
        to: contents.appendingPathComponent("Helpers/XPinPerfTestUpdate"))
    try files.copyItem(at: root.appendingPathComponent("Dummy"), to: contents.appendingPathComponent("MacOS/Dummy"))
    try run("/usr/bin/codesign", ["--force", "--sign", "-", path.path])
}

func check(rollback: Bool) throws {
    let name = rollback ? "rollback" : "success"
    let target = root.appendingPathComponent(name + ".app")
    let work = root.appendingPathComponent(name)
    let current = root.appendingPathComponent(name + ".new")
    let previous = root.appendingPathComponent(name + ".old")
    let log = root.appendingPathComponent("last-update-error.txt")
    try bundle(target, version: "1.0", marker: previous, lifetime: 0.4)
    try bundle(
        work.appendingPathComponent("staging/XPinPerfTest.app"), version: "1.1", marker: current,
        lifetime: rollback ? 0.15 : 3.5)
    let parent = try start("/bin/sleep", ["0.3"])
    let helper = try start(
        target.appendingPathComponent("Contents/Helpers/XPinPerfTestUpdate").path,
        [String(parent.processIdentifier), target.path, work.path, "1.1"])
    try wait(parent, 5)
    try wait(helper, 45)
    let error = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    let bytes = try Data(contentsOf: target.appendingPathComponent("Contents/Info.plist"))
    let info = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
    guard files.fileExists(atPath: current.path),
        info?["CFBundleShortVersionString"] as? String == (rollback ? "1.0" : "1.1"),
        !error.isEmpty == rollback, files.fileExists(atPath: work.path) == rollback
    else {
        throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "Unexpected \(name) state \(error)"])
    }
    if rollback {
        for _ in 0..<60 {
            if files.fileExists(atPath: previous.path) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard files.fileExists(atPath: previous.path) else { throw CocoaError(.executableNotLoadable) }
    }
    try run("/usr/bin/codesign", ["--verify", "--strict", target.path])
    Thread.sleep(forTimeInterval: rollback ? 0.8 : 2)
    print("PASS \(name)")
}

do {
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    try compile()
    try check(rollback: false)
    try check(rollback: true)
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
