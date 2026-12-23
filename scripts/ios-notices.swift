// Build a deterministic notice file from the target-specific locked package graph.
import Foundation

struct Graph: Decodable {
    struct Package: Decodable {
        let name, version, manifest_path: String
        let license, source, repository: String?
        let authors: [String]
    }
    let packages: [Package]
}
let graph = try JSONDecoder().decode(Graph.self, from: FileHandle.standardInput.readDataToEndOfFile())
var texts: [String: [String]] = [:]
var summary = ["XPinPerfTestIOS • Third-party software", ""]
for package in graph.packages where package.source != nil {
    let key = "\(package.name) \(package.version)"
    let root = URL(fileURLWithPath: package.manifest_path).deletingLastPathComponent()
    summary.append("\(key) — \(package.license ?? "")")
    summary.append(package.repository ?? "https://crates.io/crates/\(package.name)/\(package.version)")
    var files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        .filter { file in
            let name = file.lastPathComponent.uppercased()
            return ["LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT"].contains(where: name.hasPrefix)
                && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    if files.isEmpty, ["idevice", "plist-macro"].contains(package.name),
        package.license == "MIT", package.authors == ["Jackson Coxson"]
    {
        // These crates declare MIT and identify the author without including the text.
        files = [URL(fileURLWithPath: "ios/MIT-Jackson-Coxson.txt")]
    }
    guard !files.isEmpty else { fatalError("Missing license notices for \(key)") }
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { fatalError("Empty notice for \(key)") }
        texts[text, default: []].append("\(key) • \(file.lastPathComponent)")
    }
}
print(summary.joined(separator: "\n"))
for (text, packages) in texts.sorted(by: { $0.value.sorted().first! < $1.value.sorted().first! }) {
    print("\n===== \(packages.sorted().joined(separator: ", ")) =====\n\n\(text)")
}
