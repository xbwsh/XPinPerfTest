import XPinCore
import Foundation
import ImageIO

typealias HDC = HarmonyClient<TestDevice>

enum HarmonyAppIssue: LocalizedError {
    case identity, multiplePages, noCatalog

    var errorDescription: String? {
        switch self {
        case .identity: "无法核对鸿蒙设备身份，请重新查找设备。"
        case .multiplePages: "有多个前台应用，请从列表选择。"
        case .noCatalog: "未读到应用列表，请检查调试授权后重试。"
        }
    }
}

/// Some Harmony versions only list a bundle name and a label. Reuse artwork
/// already available locally, without importing any other app metadata.
struct HarmonyAppIcons {
    private struct Key: Hashable {
        let bundle: String
        let label: String
        var platform: DevicePlatform = .android
    }
    private var icons: [Key: Data] = [:]

    mutating func remember(_ apps: [InstalledApp], from platform: DevicePlatform = .android) -> Bool {
        guard platform == .android || platform == .iPhone else { return false }
        var changed = false
        for app in apps {
            guard let data = app.icon, data.count <= 256 * 1024, !data.isEmpty,
                  !app.name.isEmpty, app.name != app.id else { continue }
            let key = Key(bundle: app.id, label: app.name, platform: platform)
            if icons[key] != data {
                icons[key] = data
                changed = true
            }
        }
        return changed
    }

    func decorate(_ app: InstalledApp) -> InstalledApp {
        guard app.icon == nil else { return app }
        var result = app
        result.icon = icons[Key(bundle: app.id, label: app.name)] ??
            icons[Key(bundle: app.id, label: app.name, platform: .iPhone)]
        // Only this verified game has channel-specific bundle IDs. Never
        // strip a suffix from unrelated packages or match on the label alone.
        if result.icon == nil, app.id == "com.tencent.tmgp.sgame.hw", app.name == "王者荣耀" {
            result.icon = icons[Key(bundle: "com.tencent.tmgp.sgame", label: app.name)] ??
                icons[Key(bundle: "com.tencent.smoba", label: app.name, platform: .iPhone)]
        }
        return result
    }

    static func embeddedPNG(_ value: Any?) -> Data? {
        guard var text = value as? String, text.utf8.count <= 350_000 else { return nil }
        let prefix = "data:image/png;base64,"
        if text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        guard text.hasPrefix("iVBORw0KGgo"), let data = Data(base64Encoded: text),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = fields[kCGImagePropertyPixelWidth] as? Int, let h = fields[kCGImagePropertyPixelHeight] as? Int,
              (1...1024).contains(w), (1...1024).contains(h),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
        return data
    }
}

extension TestDevice: HarmonyDevice {
    init(hdcKey: String, state: String, wireless: Bool) {
        self.init(id: hdcKey, state: state, model: nil,
                  transport: wireless ? "Wi-Fi" : "USB", platform: .harmonyOS)
    }
}

extension HarmonyClient where Row == TestDevice {
    static var missingToolMessage: String { "未找到可用的 HDC。请重新安装完整的 XPin PerfTest，或用 XPIN_HDC 指定本机工具。" }

    static func locate(resources: URL? = Bundle.main.resourceURL,
                       environment env: [String: String] = ProcessInfo.processInfo.environment) -> HDC? {
        locate(resources: resources, override: AppSettings(environment: env)["HDC"], environment: env)
    }

    static func validBundle(_ bundle: String) -> Bool {
        bundle.utf8.count <= 255 &&
            bundle.range(of: #"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)*\z"#, options: .regularExpression) != nil
    }

    static func apps(from output: String) -> [InstalledApp] {
        var apps: [String: InstalledApp] = [:]
        if let list = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] {
            for item in list {
                guard let id = item["bundleName"] as? String, validBundle(id) else { continue }
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = label.isEmpty || label.hasPrefix("$") ? id : label
                let icon = HarmonyAppIcons.embeddedPNG(item["iconBase64"] ?? item["icon"])
                apps[id] = InstalledApp(id: id, name: name, icon: icon)
            }
        } else {
            for line in output.split(whereSeparator: \.isNewline) {
                let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if id.contains("."), validBundle(id) { apps[id] = InstalledApp(id: id, name: id) }
            }
        }
        return apps.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    // A compatibility command gets only the time left by the first command.
    // Read the ID in the same session and keep it out of the JSON parser.
    private nonisolated func appOutput(_ command: String, on device: TestDevice,
                                       until deadline: ContinuousClock.Instant) async throws -> String {
        try Task.checkCancellation()
        let remaining = ContinuousClock.now.duration(to: deadline) / .seconds(1)
        guard remaining > 0 else { throw CommandError.timeout }
        guard let serial = device.hardwareSerial else {
            guard !device.isWireless else { throw HarmonyAppIssue.identity }
            return try await shell(device.id, command, timeout: remaining)
        }
        let output = try await shell(device.id, command + "\necho\necho XPIN_APP_ID\nbm get -u", timeout: remaining)
        try Task.checkCancellation()
        guard let marker = output.range(of: "\nXPIN_APP_ID\n", options: .backwards),
              Self.identity(from: String(output[marker.upperBound...])) == serial else {
            throw HarmonyAppIssue.identity
        }
        return String(output[..<marker.lowerBound])
    }

    nonisolated func apps(on device: TestDevice) async throws -> [InstalledApp] {
        let deadline = ContinuousClock.now + .seconds(Self.wirelessReadTimeout)
        let raw: String
        do { raw = try await appOutput("bm dump -a -l", on: device, until: deadline) }
        catch CommandError.failed { raw = "" } // Older bm versions reject -l.
        let labeled = Self.apps(from: raw)
        if !labeled.isEmpty { return labeled }
        let list = try Self.apps(from: await appOutput("bm dump -a", on: device, until: deadline))
        guard !list.isEmpty else { throw HarmonyAppIssue.noCatalog }
        return list
    }

    nonisolated func foregroundApplication(on device: TestDevice) async throws -> String? {
        let deadline = ContinuousClock.now + .seconds(device.isWireless ? Self.wirelessReadTimeout : 2.5)
        let raw: String
        do { raw = try await appOutput("aa dump -a", on: device, until: deadline) }
        catch CommandError.failed { raw = "" }
        var state = Self.foregroundState(from: raw)
        // SceneBoard can be in the foreground without a user PAGE (e.g. Home).
        // Older dumps can omit page records and need the legacy interface.
        if state.pages.isEmpty && !state.sceneBoard {
            let legacy = try await appOutput("hidumper -s AbilityManagerService -a \"-a\"", on: device, until: deadline)
            state = Self.foregroundState(from: legacy)
        }
        guard state.pages.count <= 1 else { throw HarmonyAppIssue.multiplePages }
        return state.pages.first
    }

    // bm dump -a -l supplies labels only. Look up details once for the
    // chosen app, instead of running a full dump for every installed bundle.
    nonisolated func version(device: String, package: String) async -> String? {
        guard Self.validBundle(package),
              let output = try? await shell(device, "bm dump -n \(package)", timeout: 3),
              let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let root = try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) as? [String: Any],
              let app = root["applicationInfo"] as? [String: Any],
              app["bundleName"] as? String == package else { return nil }
        return app["versionName"] as? String
    }

    private static func foregroundState(from output: String) -> (pages: Set<String>, sceneBoard: Bool) {
        var pages = Set<String>()
        var sceneBoard = false
        var foregroundRecord = false
        var bundle: String?
        var page = false
        for row in output.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("AbilityRecord ") || line.hasPrefix("Mission ID ") {
                bundle = nil
                page = false
                foregroundRecord = line.hasPrefix("AbilityRecord ") && line.split(separator: " ").contains("#FOREGROUND")
            } else if line.hasPrefix("bundle name ["), let end = line.firstIndex(of: "]") {
                let id = String(line[..<end].dropFirst("bundle name [".count))
                bundle = validBundle(id) ? id : nil
            } else if line.hasPrefix("ability type ") {
                page = line.contains("[PAGE]")
                if foregroundRecord, bundle == "com.ohos.sceneboard", line.contains("[UIEXTENSION]") {
                    sceneBoard = true
                }
            } else if page, let bundle, line.hasPrefix("state "),
                      line.dropFirst("state ".count).prefix(while: { !$0.isWhitespace }) == "#FOREGROUND" {
                pages.insert(bundle)
            }
        }
        return (pages, sceneBoard)
    }
}
