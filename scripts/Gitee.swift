import Foundation

// Credentials are read only for an explicit publication, never for --check.
// Disallow redirects on authenticated requests and never log request URLs.
final class Gitee: NSObject, ReleaseRemote, URLSessionTaskDelegate, @unchecked Sendable {
    private let api = URL(string: "https://gitee.com/api/v5/repos/xbwsh/XPinPerfTest")!
    private let token: String
    static func connected() throws -> Gitee {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            ".config/xpinperftest/gitee-token")
        let env =
            ProcessInfo.processInfo.environment["GITEE_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let token =
            env.isEmpty
            ? (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            : env
        guard !token.isEmpty else {
            throw ReleaseError("缺少 Gitee 令牌，请配置 ~/.config/xpinperftest/gitee-token 或 GITEE_TOKEN")
        }
        return Gitee(token)
    }
    private init(_ token: String) { self.token = token }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    private func request(_ path: String, body: Data? = nil, contentType: String = "application/json") async throws -> (
        Int, Any
    ) {
        var components = URLComponents(url: api.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if body == nil { components.queryItems = [URLQueryItem(name: "access_token", value: token)] }
        var request = URLRequest(url: components.url!, timeoutInterval: body == nil ? 30 : 180)
        if let body {
            request.httpMethod = "POST"
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request, delegate: self)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) ?? [:]
            return (status, parsed)
        } catch { throw ReleaseError("Gitee 请求失败，已停止发布") }
    }

    func lookup(_ tag: String) async throws -> (Int, Any) { try await request("releases/tags/\(tag)") }

    func create(_ release: Release) async throws -> Int {
        let payload: [String: Any] = [
            "access_token": token, "tag_name": release.tag, "target_commitish": "main",
            "name": "XPin PerfTest \(release.version)", "body": release.notes, "prerelease": false
        ]
        let (status, json) = try await request("releases", body: JSONSerialization.data(withJSONObject: payload))
        guard [200, 201].contains(status), let id = Release.releaseID(json)
        else { throw ReleaseError("创建 Release 失败 (HTTP \(status))") }
        return id
    }

    func attachments(_ id: Int) async throws -> [String: URL?] {
        let (status, json) = try await request("releases/\(id)/attach_files")
        guard status == 200, let items = json as? [[String: Any]] else { throw ReleaseError("无法读取现有附件") }
        var files = [String: URL?]()
        for item in items {
            guard let name = item["name"] as? String, !files.keys.contains(name) else { throw ReleaseError("线上附件列表有误") }
            files.updateValue((item["browser_download_url"] as? String).flatMap(URL.init(string:)), forKey: name)
        }
        return files
    }

    func download(_ url: URL) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 60))
        guard response.url?.scheme == "https", (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ReleaseError("无法核对线上附件")
        }
        return bytes
    }

    func upload(_ file: URL, to id: Int) async throws {
        let boundary = "----XPinBoundary\(UUID().uuidString)"
        var body = Data()
        func line(_ value: String) { body.append(Data((value + "\r\n").utf8)) }
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"access_token\"\r\n")
        line(token)
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"file\"; filename=\"\(file.lastPathComponent)\"")
        line("Content-Type: application/octet-stream\r\n")
        body.append(try Data(contentsOf: file))
        line("\r\n--\(boundary)--")
        let (status, _) = try await request(
            "releases/\(id)/attach_files", body: body, contentType: "multipart/form-data; boundary=\(boundary)")
        guard (200..<300).contains(status) else {
            throw ReleaseError("上传失败 (HTTP \(status)) \(file.lastPathComponent)")
        }
        print("已上传 \(file.lastPathComponent)")
    }
}

@main enum Publish {
    static func main() async {
        do {
            let release = try Release(Array(CommandLine.arguments.dropFirst()))
            try await release.execute(dist: URL(fileURLWithPath: "dist", isDirectory: true), remote: Gitee.connected)
            if !release.check { print("https://gitee.com/xbwsh/XPinPerfTest/releases/tag/\(release.tag)") }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
