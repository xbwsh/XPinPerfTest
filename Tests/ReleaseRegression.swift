import Foundation

private final class Remote: ReleaseRemote {
    let response: (Int, Any)
    var calls = [String]()
    var files: [String: URL?] = [:]
    var uploads = [URL]()
    var recordUploads = true

    init(_ response: (Int, Any) = (200, ["id": 9])) { self.response = response }
    func lookup(_ tag: String) async throws -> (Int, Any) {
        precondition(tag == "v0.0.2")
        calls.append("lookup")
        return response
    }
    func create(_ release: Release) async throws -> Int {
        precondition(release.tag == "v0.0.2" && release.notes == "notes")
        calls.append("create")
        return 9
    }
    func attachments(_ id: Int) async throws -> [String: URL?] {
        precondition(id == 9)
        calls.append("list")
        return files
    }
    func download(_ url: URL) async throws -> Data {
        calls.append("download")
        return Data("already uploaded".utf8)
    }
    func upload(_ file: URL, to id: Int) async throws {
        precondition(id == 9)
        calls.append("upload")
        uploads.append(file)
        if recordUploads { files.updateValue(nil, forKey: file.lastPathComponent) }
    }
}

@main enum ReleaseRegression {
    static func fails(_ body: () async throws -> Void) async throws {
        do { try await body() } catch is ReleaseError { return }
        throw ReleaseError("Expected a rejected release operation")
    }

    static func main() async throws {
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let release = try Release(["v0.0.2", "notes", "--attach"])
        for args in [["unknown"], ["0.0.2", "--arch", "bad"], ["0.0.2", "--typo"]] {
            try await fails { _ = try Release(args) }
        }
        for mode in ["--check", "--attach"] {
            try await fails {
                try await Release(["0.0.2", mode]).execute(dist: work) { fatalError("access before validation") }
            }
        }
        let absent: [(Int, Any)] = [(200, NSNull()), (404, "not found")]
        for result in absent {
            let remote = Remote(result)
            try await release.publish([], to: remote)
            precondition(remote.calls == ["lookup", "create"])
        }
        let invalid: [(Int, Any)] = [
            (403, NSNull()), (503, [:]), (200, [:]), (200, []), (200, "null"),
            (200, ["id": true]), (200, ["id": 0])
        ]
        for result in invalid {
            let remote = Remote(result)
            try await fails { try await release.publish([], to: remote) }
            precondition(remote.calls == ["lookup"])
        }
        let local = ["update.sha256", "update.sig", "update.dmg", "update.zip"].map { work.appendingPathComponent($0) }
        let first = local[0].lastPathComponent
        let https = URL(string: "https://example.invalid/digest")!
        try Data("different content".utf8).write(to: local[0])
        for url in [nil, URL(string: "http://example.invalid/digest"), https] {
            let remote = Remote()
            remote.files.updateValue(url, forKey: first)
            try await fails { try await release.publish(local, to: remote) }
            precondition(remote.uploads.isEmpty)
        }
        try Data("already uploaded".utf8).write(to: local[0])
        for success in [true, false] {
            let remote = Remote()
            remote.recordUploads = success
            remote.files[first] = https
            if success {
                try await release.publish(local, to: remote)
            } else {
                try await fails { try await release.publish(local, to: remote) }
            }
            precondition(remote.calls == ["lookup", "list", "download", "upload", "upload", "upload", "list"])
            precondition(remote.uploads == Array(local.dropFirst()))
        }
        print("PASS local validation before credentials, release lookup, existing attachments, retry and final check")
    }
}
