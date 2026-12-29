import XPinCore
import Foundation
import ImageIO

typealias HDC = HarmonyClient<TestDevice>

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

    nonisolated func apps(device: String) async throws -> [InstalledApp] {
        if let raw = try? await shell(device, "bm dump -a -l", timeout: 10) {
            let list = Self.apps(from: raw)
            if !list.isEmpty { return list }
        }
        let list = try Self.apps(from: await shell(device, "bm dump -a", timeout: 10))
        guard !list.isEmpty else { throw CommandError.failed("Harmony 设备未返回应用列表，请确认调试授权。") }
        return list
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

    static func foregroundPages(from output: String) -> [String] {
        var result: [String] = []
        var bundle: String?
        var page = false
        for row in output.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("AbilityRecord ") || line.hasPrefix("Mission ID ") {
                bundle = nil
                page = false
            } else if line.hasPrefix("bundle name ["), let end = line.firstIndex(of: "]") {
                let id = String(line[..<end].dropFirst("bundle name [".count))
                bundle = validBundle(id) ? id : nil
            } else if line.hasPrefix("ability type ") {
                page = line.contains("[PAGE]")
            } else if page, let bundle, line.hasPrefix("state "),
                      line.dropFirst("state ".count).prefix(while: { !$0.isWhitespace }) == "#FOREGROUND" {
                result.append(bundle)
            }
        }
        return result
    }
}
