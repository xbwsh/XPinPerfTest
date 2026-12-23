import Foundation

struct AppSettings {
    let environment: [String: String]
    let home: URL

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.environment = environment
        self.home = home
    }

    subscript(_ key: String) -> String? {
        if let value = environment["XPIN_" + key], !value.isEmpty { return value }
        return nil
    }

    func existingFiles(_ relativePath: String) -> [URL] {
        let file = home.appendingPathComponent("Library/Application Support/XPinPerfTest/\(relativePath)")
        return FileManager.default.fileExists(atPath: file.path) ? [file] : []
    }
}
