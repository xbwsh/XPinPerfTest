import XPinCore
import Foundation

typealias HDC = HarmonyClient<TestDevice>

extension TestDevice: HarmonyDevice {
    init(hdcKey: String, state: String, wireless: Bool) {
        self.init(id: hdcKey, state: state, model: nil,
                  transport: wireless ? "Wi-Fi" : "USB", platform: .harmonyOS)
    }
}

extension HarmonyClient where Row == TestDevice {
    static var missingToolMessage: String { "未找到可用的 HDC。请重新安装完整的 XPinPerfTest，或用 XPIN_HDC 指定本机工具。" }

    static func locate(resources: URL? = Bundle.main.resourceURL,
                       environment env: [String: String] = ProcessInfo.processInfo.environment) -> HDC? {
        locate(resources: resources, override: AppSettings(environment: env)["HDC"], environment: env)
    }

    static func validBundle(_ bundle: String) -> Bool {
        bundle.utf8.count <= 255 &&
            bundle.range(of: #"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)*\z"#, options: .regularExpression) != nil
    }

    static func apps(from output: String) -> [InstalledApp] {
        var names: [String: String] = [:]
        if let list = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] {
            for item in list {
                guard let id = item["bundleName"] as? String, validBundle(id) else { continue }
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                names[id] = label.isEmpty || label.hasPrefix("$") ? id : label
            }
        } else {
            for line in output.split(whereSeparator: \.isNewline) {
                let id = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if id.contains("."), validBundle(id) { names[id] = id }
            }
        }
        return names.map { InstalledApp(id: $0.key, name: $0.value) }.sorted {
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

    static func foregroundPackage(from output: String) -> String? {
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
            } else if line.hasPrefix("state #FOREGROUND"), page, let bundle {
                return bundle
            }
        }
        return nil
    }

    nonisolated func foregroundPackage(device: String) async -> String? {
        for cmd in ["aa dump -a", "hidumper -s AbilityManagerService -a \"-a\""] {
            if let output = try? await shell(device, cmd), let package = Self.foregroundPackage(from: output) {
                return package
            }
        }
        return nil
    }
}
