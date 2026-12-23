import Foundation
import XPinCore

typealias UpdateSource = XPinCore.UpdateSource
typealias UpdateRelease = XPinCore.UpdateRelease
typealias UpdateChannelResult = XPinCore.UpdateChannelResult
typealias UpdateCheckResult = XPinCore.UpdateCheckResult
typealias PreparedUpdate = XPinCore.PreparedUpdate
typealias UpdateInstallError = XPinCore.UpdateInstallError
typealias UpdateError = XPinCore.UpdateError
typealias UpdateService = XPinCore.UpdateService<UpdateProfile>
typealias UpdateInstaller = XPinCore.UpdateInstaller<UpdateProfile>

enum UpdateProfile: UpdateConfiguration {
    static let application = "XPinPerfTest"
    static let architecture = UpdateTransaction.architecture
    static let root = UpdateTransaction.root
    static let repository = "xbwsh/XPinPerfTest"
    static let giteeRepository = "xbwsh/XPinPerfTest"
    /// Ed25519 public key for verifying in-app update archives.
    /// The matching private key stays outside the repository at
    /// `~/.config/xpinperftest/update-signing-key.pem`.
    static let updatePublicKeyBase64 = "qQ7zqUEbz+0L62bxYzWD8rrGn0iwhHtdcJXgsyHTKLU="

    /// Built-in mirrors, verified for API JSON and/or Release downloads.
    /// API mirrors must proxy `api.github.com`; download mirrors only need
    /// `github.com`/`objects.githubusercontent.com`.
    static let defaultAPIMirrors = [
        "https://gh-proxy.com/",
        "https://gh-proxy.org/",
    ]
    static let defaultDownloadMirrors = [
        "https://gh-proxy.com/",
        "https://gh-proxy.org/",
        "https://ghproxy.net/",
        "https://tvv.tw/",
        "https://ghproxy.imciel.com/",
        "https://fastgit.cc/",
        "https://xsadwsd.kdns.fr/",
        "https://github.ednovas.xyz/",
    ]


    static func validate(_ app: URL, version: String?) throws -> String {
        try UpdateTransaction.validate(app, version: version)
    }
}
