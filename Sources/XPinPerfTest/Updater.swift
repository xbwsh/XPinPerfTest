import Foundation
import CryptoKit

/// An archive and its matching validation files always travel together.
struct UpdateSource: Sendable, Hashable {
    let archive: URL
    let signature: URL
    let checksum: URL?
    let digest: String?
}

struct UpdateRelease: Identifiable, Sendable {
    let version: String
    let tag: String
    let pageURL: URL
    let notes: String
    var sources: [UpdateSource]

    var id: String { tag }
    var supportsInAppUpdate: Bool { !sources.isEmpty }
    var archiveURL: URL? { sources.first?.archive }
}

struct UpdateChannelResult: Sendable {
    let version: String?
    let error: String?
}

struct UpdateCheckResult: Sendable {
    let currentVersion: String
    let gitee: UpdateChannelResult
    let github: UpdateChannelResult
    let release: UpdateRelease?
}

struct PreparedUpdate: Sendable {
    let release: UpdateRelease
    let appURL: URL
    let workDirectory: URL

    func markOwner(_ pid: Int32) {
        try? String(pid).write(to: workDirectory.appendingPathComponent("owner.pid"), atomically: true, encoding: .utf8)
    }

    init(release: UpdateRelease, appURL: URL, workDirectory: URL) {
        self.release = release
        self.appURL = appURL
        self.workDirectory = workDirectory
        markOwner(getpid())
    }
}

enum UpdateError: LocalizedError {
    case noRelease
    case rateLimited
    case http(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .noRelease: "仓库还没有发布版本"
        case .rateLimited: "GitHub API 请求过于频繁，请稍后再试"
        case .http(let code): "服务器返回错误（HTTP \(code)）"
        case .invalidResponse: "版本信息格式无法解析"
        }
    }
}

enum UpdateInstallError: LocalizedError {
    case noArchive
    case http(Int)
    case missingDigest
    case digestMismatch
    case invalidSignature
    case unzipFailed
    case notNewer(String)
    case installLocationBlocked(String)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .noArchive: "该版本没有提供应用内更新包，请前往 Release 页面下载"
        case .http(let code): "下载更新失败（HTTP \(code)）"
        case .missingDigest: "更新包缺少 SHA-256 校验信息"
        case .digestMismatch: "更新包 SHA-256 校验失败，下载内容可能已损坏"
        case .invalidSignature: "更新包签名校验失败，已拒绝安装"
        case .unzipFailed: "更新包解压失败"
        case .notNewer(let message): message
        case .installLocationBlocked(let message): message
        case .launchFailed(let message): "无法启动更新助手：\(message)"
        }
    }
}

enum UpdateService {
    static let repository = "xbwsh/XPinPerfTest"
    static let giteeRepository = "xbwsh/XPinPerfTest"
    /// Ed25519 public key for verifying in-app update archives.
    /// The matching private key stays outside the repository at
    /// `~/.config/xpinperftest/update-signing-key.pem`.
    static let updatePublicKeyBase64 = "qQ7zqUEbz+0L62bxYzWD8rrGn0iwhHtdcJXgsyHTKLU="

    static func appVersion() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard !version.isEmpty else { return "dev" }
        return Bundle.main.infoDictionary?["XPinBuildChannel"] as? String == "development" ? version + "-dev" : version
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        compareVersions(candidate, current) > 0
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        let left = versionParts(lhs)
        let right = versionParts(rhs)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r ? 1 : -1 }
        }
        if lhs.hasSuffix("-dev") != rhs.hasSuffix("-dev") { return lhs.hasSuffix("-dev") ? -1 : 1 }
        return 0
    }

    private static func versionParts(_ value: String) -> [Int] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        return cleaned.split(whereSeparator: { $0 == "." || $0 == "-" }).map { part in
            let digits = part.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }

    enum MirrorKind {
        case api
        case download
    }

    /// Built-in mirrors, verified for API JSON and/or Release downloads.
    /// API mirrors must proxy `api.github.com`; download mirrors only need
    /// `github.com`/`objects.githubusercontent.com`.
    private static let defaultAPIMirrors = [
        "https://gh-proxy.com/",
        "https://gh-proxy.org/",
    ]
    private static let defaultDownloadMirrors = [
        "https://gh-proxy.com/",
        "https://gh-proxy.org/",
        "https://ghproxy.net/",
        "https://tvv.tw/",
        "https://ghproxy.imciel.com/",
        "https://fastgit.cc/",
        "https://xsadwsd.kdns.fr/",
        "https://github.ednovas.xyz/",
    ]

    private static func normalizedMirror(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") else {
            return nil
        }
        if !value.contains("{url}"), !value.hasSuffix("/") { value += "/" }
        return value
    }

    private static func mirrorKey(_ mirror: String) -> String {
        var key = mirror.lowercased()
        if !key.contains("{url}") {
            while key.hasSuffix("/") { key.removeLast() }
        }
        return key
    }

    /// Order: direct GitHub, user mirrors (env/config), built-in mirrors.
    /// Config file lines may be `all <url>`, `api <url>`, `download <url>`
    /// or a bare URL (treated as `all`). `#` starts a comment.
    static func mirrors(for kind: MirrorKind) -> [String] {
        var candidates: [String] = []
        let settings = AppSettings()
        for key in ["UPDATE_MIRROR", "UPDATE_MIRRORS"] {
            if let value = settings[key] {
                for item in value.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
                    if let normalized = normalizedMirror(String(item)) {
                        candidates.append(normalized)
                    }
                }
            }
        }
        if let configURL = settings.existingFiles("update-mirrors.txt").first,
           let text = try? String(contentsOf: configURL, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
                var role = "all"
                var value = trimmed
                if parts.count == 2 {
                    let head = parts[0].lowercased()
                    if ["all", "api", "download", "both"].contains(head) {
                        role = head == "both" ? "all" : head
                        value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                let applies = role == "all"
                    || (role == "api" && kind == .api)
                    || (role == "download" && kind == .download)
                guard applies, let normalized = normalizedMirror(value) else { continue }
                candidates.append(normalized)
            }
        }
        candidates += (kind == .api ? defaultAPIMirrors : defaultDownloadMirrors)
        var seen = Set<String>()
        var result: [String] = []
        for mirror in candidates {
            let key = mirrorKey(mirror)
            if seen.insert(key).inserted { result.append(mirror) }
        }
        return result
    }

    private static func isGitHubURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "github.com" || host == "api.github.com" || host.hasSuffix(".githubusercontent.com")
    }

    static func candidateURLs(for url: URL, kind: MirrorKind) -> [URL] {
        var urls = [url]
        guard isGitHubURL(url) else { return urls }
        for mirror in mirrors(for: kind) {
            let original = url.absoluteString
            let candidate: String
            if mirror.contains("{url}") {
                candidate = mirror.replacingOccurrences(of: "{url}", with: original)
            } else {
                candidate = mirror + original
            }
            if let mirrored = URL(string: candidate), !urls.contains(mirrored) {
                urls.append(mirrored)
            }
        }
        return urls
    }

    static func downloads(for release: UpdateRelease) -> [UpdateSource] {
        var candidates: [UpdateSource] = []
        for source in release.sources {
            let zips = candidateURLs(for: source.archive, kind: .download)
            let signatures = candidateURLs(for: source.signature, kind: .download)
            let sums = source.checksum.map { candidateURLs(for: $0, kind: .download) } ?? []
            for (index, archive) in zips.enumerated() {
                guard signatures.indices.contains(index) else { continue }
                let checksum = sums.indices.contains(index) ? sums[index] : nil
                guard checksum != nil || source.digest != nil else { continue }
                let group = UpdateSource(archive: archive, signature: signatures[index],
                                         checksum: checksum, digest: source.digest)
                if !candidates.contains(group) { candidates.append(group) }
            }
        }
        return candidates
    }

    static func preferred(gitee: UpdateRelease?, github: UpdateRelease?) -> UpdateRelease? {
        guard var gitee else { return github }
        guard let github else { return gitee }
        if gitee.version == github.version {
            if gitee.sources.isEmpty { return github }
            // Prefer the actual GitHub assets to inferred fallback URLs.
            if !github.sources.isEmpty { gitee.sources = [gitee.sources[0]] + github.sources }
            return gitee
        }
        return isNewer(github.version, than: gitee.version) ? github : gitee
    }

    static func checkForUpdates() async -> UpdateCheckResult {
        let current = appVersion()
        async let giteeFetch = fetchGiteeChannel()
        async let githubFetch = fetchGitHubChannel()
        let (gitee, github) = await (giteeFetch, githubFetch)
        let latest = preferred(gitee: gitee.release, github: github.release)
        let available = latest.flatMap { isNewer($0.version, than: current) ? $0 : nil }
        return UpdateCheckResult(
            currentVersion: current,
            gitee: gitee.result,
            github: github.result,
            release: available
        )
    }

    private struct ChannelFetch: Sendable {
        let result: UpdateChannelResult
        let release: UpdateRelease?
    }

    private static func fetchGiteeChannel() async -> ChannelFetch {
        do {
            let release = try await latestGiteeRelease()
            return ChannelFetch(result: UpdateChannelResult(version: release.version, error: nil), release: release)
        } catch {
            return ChannelFetch(result: UpdateChannelResult(version: nil, error: friendlyMessage(error)), release: nil)
        }
    }

    private static func fetchGitHubChannel() async -> ChannelFetch {
        do {
            let release = try await withTimeout(seconds: 8) {
                try await latestGitHubRelease()
            }
            return ChannelFetch(result: UpdateChannelResult(version: release.version, error: nil), release: release)
        } catch {
            return ChannelFetch(result: UpdateChannelResult(version: nil, error: friendlyMessage(error)), release: nil)
        }
    }

    static func friendlyMessage(_ error: Error?) -> String {
        guard let error else { return "未知错误" }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "请求超时"
            case .notConnectedToInternet: return "网络不可用"
            case .cannotFindHost, .dnsLookupFailed: return "无法解析服务器域名"
            case .cannotConnectToHost: return "无法连接服务器"
            case .networkConnectionLost: return "网络连接中断"
            case .cancelled: return "请求已取消"
            default: break
            }
        }
        return error.localizedDescription
    }

    private static func withTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw URLError(.timedOut) }
            return result
        }
    }

    private static func latestGiteeRelease() async throws -> UpdateRelease {
        guard let url = URL(string: "https://gitee.com/api/v5/repos/\(giteeRepository)/releases/latest") else {
            throw UpdateError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("XPinPerfTest/\(appVersion())", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
        if http.statusCode == 404 { throw UpdateError.noRelease }
        guard (200..<300).contains(http.statusCode) else { throw UpdateError.http(http.statusCode) }

        return try parseRelease(data, gitee: true)
    }

    private static func latestGitHubRelease() async throws -> UpdateRelease {
        guard let baseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw UpdateError.invalidResponse
        }
        var lastError: Error = UpdateError.invalidResponse
        let endpoints = candidateURLs(for: baseURL, kind: .api)
        let deadline = ProcessInfo.processInfo.systemUptime + 7.8
        for (index, endpoint) in endpoints.enumerated() {
            try Task.checkCancellation()
            var request = URLRequest(url: endpoint)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            request.timeoutInterval = max(0.25, remaining / Double(endpoints.count - index))
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("XPinPerfTest/\(appVersion())", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
                if http.statusCode == 404 { throw UpdateError.noRelease }
                if http.statusCode == 403 || http.statusCode == 429 { throw UpdateError.rateLimited }
                guard (200..<300).contains(http.statusCode) else { throw UpdateError.http(http.statusCode) }
                return try parseRelease(data)
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                lastError = error
            }
        }
        throw lastError
    }

    static func parseRelease(_ data: Data, gitee: Bool = false,
                             architecture: String = UpdateTransaction.architecture) throws -> UpdateRelease {
        struct Payload: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL?
                let digest: String?
            }
            let tag_name: String
            let body: String?
            let assets: [Asset]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw UpdateError.invalidResponse
        }
        let tag = payload.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        guard version.range(of: #"^[0-9]+(\.[0-9]+){1,3}$"#, options: .regularExpression) != nil else {
            throw UpdateError.invalidResponse
        }
        let repo = gitee ? "gitee.com/\(giteeRepository)" : "github.com/\(repository)"
        guard let page = URL(string: "https://\(repo)/releases/tag/\(tag)") else { throw UpdateError.invalidResponse }
        let assets = (payload.assets ?? []).filter { item in
            guard let url = item.browser_download_url, url.scheme == "https",
                  let host = url.host?.lowercased(), !url.path.contains("/archive/") else { return false }
            return gitee ? (host == "gitee.com" || host.hasSuffix(".gitee.com")) : isGitHubURL(url)
        }
        func resource(_ name: String) -> URL? {
            assets.first { $0.name == name }?.browser_download_url
        }
        var sources: [UpdateSource] = []
        for arch in [architecture, "universal"] {
            let name = "XPinPerfTest-\(version)-\(arch).zip"
            guard let archive = resource(name), let signature = resource(name + ".sig") else { continue }
            let checksum = resource(name + ".sha256")
            let digest = assets.first { $0.name == name }?.digest.flatMap(parseDigest)
            guard checksum != nil || digest != nil else { continue }
            sources.append(UpdateSource(archive: archive, signature: signature, checksum: checksum, digest: digest))
            if gitee, let github = URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(name)") {
                sources.append(UpdateSource(archive: github, signature: github.appendingPathExtension("sig"),
                                            checksum: github.appendingPathExtension("sha256"), digest: nil))
            }
            break
        }
        return UpdateRelease(version: version, tag: tag, pageURL: page,
                             notes: payload.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                             sources: sources)
    }

    static func parseDigest(_ text: String) -> String? {
        guard var token = text.lowercased().split(whereSeparator: { $0.isWhitespace }).first else { return nil }
        if token.hasPrefix("sha256:") { token = token.dropFirst(7) }
        guard token.count == 64, token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return String(token)
    }

}

@MainActor
enum UpdateInstaller {
    // Only prune our own completed downloads, never a live app's staging area
    // or the installer's separate replacement/rollback directory.
    nonisolated static func pruneDownloads(in root: URL = UpdateTransaction.root) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        for folder in folders {
            let name = folder.lastPathComponent
            guard UUID(uuidString: name) != nil || (name.hasPrefix("local-") && name.count == 12 &&
                  name.suffix(6).allSatisfy({ $0.isHexDigit })),
                  let attrs = try? folder.resourceValues(forKeys: keys),
                  attrs.isDirectory == true, attrs.isSymbolicLink != true,
                  let entries = try? fm.contentsOfDirectory(atPath: folder.path),
                  Set(entries).isSubset(of: ["update.zip", "staging", "owner.pid"]),
                  entries.contains("update.zip"), entries.contains("staging") else { continue }
            if let owner = try? String(contentsOf: folder.appendingPathComponent("owner.pid"), encoding: .utf8),
               let pid = Int32(owner), pid > 0 {
                guard kill(pid, 0) != 0 && errno == ESRCH else { continue }
            } else {
                guard let date = attrs.contentModificationDate, date.timeIntervalSinceNow < -86400 else { continue }
            }
            try? fm.removeItem(at: folder)
        }
    }

    /// Explains why in-place replacement isn't possible from the current location.
    static func installBlockReason() -> String? {
        let bundleURL = Bundle.main.bundleURL
        let path = bundleURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix("/Volumes/") {
            return "当前是从磁盘映像或只读卷运行，请先把 XPinPerfTest 拖到「应用程序」文件夹后再更新。"
        }
        if path.contains("/AppTranslocation/") {
            return "系统正从临时挂载位置运行 XPinPerfTest，请先把应用移到「应用程序」文件夹并重新打开。"
        }
        let protected: [(String, String)] = [
            ("Desktop", "桌面"), ("Documents", "文稿"), ("Downloads", "下载"),
        ]
        for (folder, name) in protected where path.hasPrefix(home + "/" + folder + "/") {
            return "当前应用位于「\(name)」目录，macOS 会限制自动替换。请把 XPinPerfTest 拖到「应用程序」文件夹后再更新。"
        }
        let parent = bundleURL.deletingLastPathComponent()
        if !FileManager.default.isWritableFile(atPath: parent.path) {
            return "没有写入 \(parent.path) 的权限，无法自动替换应用。请把 XPinPerfTest 移到有写权限的位置（如「应用程序」）后重试。"
        }
        return nil
    }

    static func prepare(_ release: UpdateRelease,
                        onStage: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws -> PreparedUpdate {
        guard release.supportsInAppUpdate else { throw UpdateInstallError.noArchive }
        let fileManager = FileManager.default
        let workDirectory = UpdateTransaction.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            let zipURL = workDirectory.appendingPathComponent("update.zip")
            var acceptedURL: URL?
            var lastError: Error = UpdateInstallError.noArchive
            for (index, source) in UpdateService.downloads(for: release).enumerated() {
                try Task.checkCancellation()
                if index > 0 { onStage(nil, "正在切换备用下载源…") }
                do {
                    let expected = try await expectedDigest(for: source)
                    let signature = try await fetchData(source.signature)
                    guard signature.count == 64 else { throw UpdateInstallError.invalidSignature }
                    onStage(0, "正在下载更新…")
                    _ = try await downloadArchiveOnce(from: source.archive, destination: zipURL) { fraction in
                        onStage(fraction, "正在下载更新…")
                    }
                    onStage(nil, "正在校验更新包…")
                    let data = try Data(contentsOf: zipURL)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard digest == expected else { throw UpdateInstallError.digestMismatch }
                    try verifySignature(signature, archiveData: data)
                    acceptedURL = zipURL
                    break
                } catch {
                    lastError = error
                    try? fileManager.removeItem(at: zipURL)
                }
            }
            guard let acceptedURL else { throw lastError }

            let (appURL, _) = try await unzipAndVerify(archiveURL: acceptedURL, workDirectory: workDirectory,
                                                       expectedVersion: release.version, onStage: onStage)
            return PreparedUpdate(release: release, appURL: appURL, workDirectory: workDirectory)
        } catch {
            try? fileManager.removeItem(at: workDirectory)
            throw error
        }
    }

    static func prepareLocal(zipURL: URL, signatureURL: URL,
                             onStage: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws -> PreparedUpdate {
        let fileManager = FileManager.default
        let workDirectory = UpdateTransaction.root.appendingPathComponent(
            "local-\(UUID().uuidString.prefix(6))", isDirectory: true)
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            onStage(nil, "正在校验更新包…")
            let archiveData = try Data(contentsOf: zipURL)
            let signature = try Data(contentsOf: signatureURL)
            try verifySignature(signature, archiveData: archiveData)

            let verifiedCopy = workDirectory.appendingPathComponent("update.zip")
            try archiveData.write(to: verifiedCopy, options: .atomic)
            let (appURL, version) = try await unzipAndVerify(archiveURL: verifiedCopy, workDirectory: workDirectory,
                                                             expectedVersion: nil, onStage: onStage)
            let current = UpdateService.appVersion()
            guard UpdateService.isNewer(version, than: current) else {
                throw UpdateInstallError.notNewer("所选更新包是 v\(version)，当前已是 v\(current)，无需更新")
            }
            let pageURL = URL(string: "https://github.com/\(UpdateService.repository)/releases/tag/v\(version)")
                ?? URL(string: "https://github.com/\(UpdateService.repository)/releases")!
            let release = UpdateRelease(
                version: version,
                tag: "v\(version)",
                pageURL: pageURL,
                notes: "本地更新包：\(zipURL.lastPathComponent)",
                sources: []
            )
            return PreparedUpdate(release: release, appURL: appURL, workDirectory: workDirectory)
        } catch {
            try? fileManager.removeItem(at: workDirectory)
            throw error
        }
    }

    private static func downloadArchiveOnce(from url: URL, destination: URL,
                                            onProgress: @escaping @MainActor @Sendable (Double?) -> Void) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("XPinPerfTest/\(UpdateService.appVersion())", forHTTPHeaderField: "User-Agent")
        let delegate = UpdateDownloadDelegate(destination: destination) { written, expected in
            let total = expected > 0 ? expected : 0
            let fraction: Double? = total > 0 ? min(1, Double(written) / Double(total)) : nil
            Task { @MainActor in onProgress(fraction) }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request)
            delegate.setCompletion { result in
                switch result {
                case .success(let url): continuation.resume(returning: url)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
            task.resume()
        }
    }

    private static func fetchData(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("XPinPerfTest/\(UpdateService.appVersion())", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw UpdateInstallError.http(http.statusCode) }
        return data
    }

    private static func expectedDigest(for source: UpdateSource) async throws -> String {
        if let digest = source.digest.flatMap(UpdateService.parseDigest) { return digest }
        guard let url = source.checksum,
              let text = String(data: try await fetchData(url), encoding: .utf8),
              let digest = UpdateService.parseDigest(text) else { throw UpdateInstallError.missingDigest }
        return digest
    }

    private static func verifySignature(_ signature: Data, archiveData: Data) throws {
        guard signature.count == 64,
              let publicKeyData = Data(base64Encoded: UpdateService.updatePublicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else {
            throw UpdateInstallError.invalidSignature
        }
        guard publicKey.isValidSignature(signature, for: archiveData) else {
            throw UpdateInstallError.invalidSignature
        }
    }

    private static func unzipAndVerify(archiveURL: URL, workDirectory: URL, expectedVersion: String?,
                                       onStage: @escaping @MainActor @Sendable (Double?, String) -> Void) async throws -> (URL, String) {
        let fileManager = FileManager.default
        onStage(nil, "正在解压更新…")
        let staging = workDirectory.appendingPathComponent("staging", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        _ = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/ditto"),
                                     ["-x", "-k", archiveURL.path, staging.path], timeout: 90)
        let appURL = staging.appendingPathComponent("XPinPerfTest.app", isDirectory: true)
        guard fileManager.fileExists(atPath: appURL.path) else {
            throw UpdateInstallError.unzipFailed
        }

        onStage(nil, "正在验证新版本…")
        let version = try await Task.detached(priority: .userInitiated) {
            try UpdateTransaction.validate(appURL, version: expectedVersion)
        }.value
        return (appURL, version)
    }

    static func install(_ prepared: PreparedUpdate) throws {
        if let reason = installBlockReason() { throw UpdateInstallError.installLocationBlocked(reason) }
        let target = Bundle.main.bundleURL
        let process = Process()
        process.executableURL = target.appendingPathComponent("Contents/Helpers/XPinPerfTestUpdate")
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), target.path,
                             prepared.workDirectory.path, prepared.release.version]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            prepared.markOwner(process.processIdentifier)
        }
        catch { throw UpdateInstallError.launchFailed(error.localizedDescription) }
    }

}


private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var completion: ((Result<URL, Error>) -> Void)?
    private var finished = false

    init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func setCompletion(_ handler: @escaping (Result<URL, Error>) -> Void) {
        lock.lock()
        completion = handler
        lock.unlock()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        if let http = task.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(UpdateInstallError.http(http.statusCode)))
            return
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            finish(.success(destination))
        } else {
            finish(.failure(UpdateInstallError.http(0)))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let handler = completion
        completion = nil
        lock.unlock()
        handler?(result)
    }
}
