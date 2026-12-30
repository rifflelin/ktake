import CryptoKit
import Foundation

/// Single source of truth for KTake author attribution, official links, and
/// copyright metadata. Its canonical SHA-256 digest is cryptographically bound
/// into `RosewoodModelVault` (`KTM3`) master key reconstruction so tampering
/// with displayed author/brand strings naturally breaks `.ktm` key unwrap.
enum KTakeBrand {
    nonisolated static let appName = "KTake"
    nonisolated static let authorDisplay = "木木花梨 (rifflelin)"
    nonisolated static let authorHandle = "rifflelin"
    nonisolated static let githubHostPath = "github.com/rifflelin/ktake"
    nonisolated static let githubURLString = "https://github.com/rifflelin/ktake"
    nonisolated static let githubReleasesURLString = "https://github.com/rifflelin/ktake/releases/latest"
    nonisolated static let githubLatestReleaseAPIString = "https://api.github.com/repos/rifflelin/ktake/releases/latest"
    nonisolated static let updateBaseURLString = "https://ktake-update.rosewoodrin.com"
    nonisolated static let updateManifestURLString = "https://ktake-update.rosewoodrin.com/latest.json"
    nonisolated static let updateAllowedHost = "ktake-update.rosewoodrin.com"
    nonisolated static let updatePublicKeyBase64 = "EMlmuZOy21oo91SaF06LP+9FMz1hvDcrRextnrIsaZ0="
    nonisolated static let bilibiliURLString = "https://space.bilibili.com/346356193"
    nonisolated static let copyrightNotice = "Copyright © 2026 木木花梨 (rifflelin). All Rights Reserved."
    nonisolated static let authorLine = "作者：\(authorDisplay)"
    nonisolated static let officialChannelNotice = "官方发布渠道仅限 GitHub (rifflelin/ktake) 与作者主页，如在其他渠道付费购得请谨防盗卖。"

    nonisolated static var canonicalPayload: String {
        [
            appName,
            authorDisplay,
            authorHandle,
            githubHostPath,
            githubURLString,
            bilibiliURLString,
            copyrightNotice
        ].joined(separator: "|")
    }

    nonisolated static func canonicalDigest() -> [UInt8] {
        Array(SHA256.hash(data: Data(canonicalPayload.utf8)))
    }
}
