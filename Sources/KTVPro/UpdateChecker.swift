import AppKit
import CryptoKit
import Foundation
import SwiftUI

struct ReleaseAsset: Equatable, Sendable {
    let url: URL
    let sha256: String
    let size: Int64
    let fileName: String
}

struct GitHubReleaseUpdate: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let summary: String
    let releaseURL: URL
    let publishedAt: String?
    let asset: ReleaseAsset?
    let source: String

    init(
        version: String,
        tagName: String,
        title: String,
        summary: String,
        releaseURL: URL,
        publishedAt: String?,
        asset: ReleaseAsset? = nil,
        source: String = "github"
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.summary = summary
        self.releaseURL = releaseURL
        self.publishedAt = publishedAt
        self.asset = asset
        self.source = source
    }
}

@MainActor
final class AppUpdateChecker: ObservableObject {
    enum CheckState: Equatable {
        case idle
        case checking
        case upToDate(currentVersion: String)
        case available(GitHubReleaseUpdate)
        case failed(String)
    }

    enum DownloadState: Equatable {
        case idle
        case downloading(progress: Double, downloadedBytes: Int64, totalBytes: Int64)
        case verifying
        case completed(URL)
        case failed(String)
    }

    enum ManifestVerificationError: Error, Equatable {
        case invalidEnvelope
        case invalidPublicKey
        case invalidSignature
        case invalidPayload
    }

    static let shared = AppUpdateChecker()

    @Published var state: CheckState = .idle
    @Published var downloadState: DownloadState = .idle
    @Published var bannerUpdate: GitHubReleaseUpdate?

    private static let lastAutoCheckKey = "ktake.update.lastAutoCheckAt"
    private static let dismissedVersionKey = "ktake.update.dismissedVersion"
    private static let autoCheckIntervalSec: TimeInterval = 12 * 3600

    private var didScheduleAutoCheck = false
    private var activeTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?

    private init() {}

    nonisolated static var currentAppVersion: String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "1.0.0"
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    /// SemVer comparator: returns 1 if `lhs > rhs`, -1 if `lhs < rhs`, 0 if equal.
    /// Stable releases rank higher than prereleases of the same core version (`1.0.0 > 1.0.0-beta.1`).
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        func split(_ v: String) -> ([Int], String?) {
            let clean = normalizeVersion(v).split(separator: "+", maxSplits: 1).first.map(String.init) ?? ""
            let parts = clean.split(separator: "-", maxSplits: 1)
            let core = parts[0].split(separator: ".").map { seg -> Int in
                let digits = seg.prefix(while: { $0.isNumber })
                return Int(digits) ?? 0
            }
            let pre = parts.count > 1 ? String(parts[1]) : nil
            return (core, pre)
        }
        let (aCore, aPre) = split(lhs)
        let (bCore, bPre) = split(rhs)
        let n = max(aCore.count, bCore.count)
        for i in 0..<n {
            let av = i < aCore.count ? aCore[i] : 0
            let bv = i < bCore.count ? bCore[i] : 0
            if av != bv { return av > bv ? 1 : -1 }
        }
        switch (aPre, bPre) {
        case (nil, nil): return 0
        case (nil, .some): return 1
        case (.some, nil): return -1
        case (.some(let ap), .some(let bp)):
            if ap == bp { return 0 }
            return ap > bp ? 1 : -1
        }
    }

    nonisolated static func isAllowedOfficialURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        if host == KTakeBrand.updateAllowedHost.lowercased() {
            return true
        }
        if host == "github.com" {
            let pathLower = url.path.lowercased()
            let allowedPrefix = "/\(KTakeBrand.authorHandle.lowercased())/ktake"
            return pathLower == allowedPrefix || pathLower.hasPrefix(allowedPrefix + "/")
        }
        return false
    }

    /// Strictly ensures release/download URLs point only to the official update CDN or GitHub repository.
    nonisolated static func sanitizeReleaseURL(_ raw: String?) -> URL {
        let fallback = URL(string: KTakeBrand.githubReleasesURLString)!
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              isAllowedOfficialURL(url) else {
            return fallback
        }
        return url
    }

    nonisolated static func sanitizeOptionalDownloadURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              isAllowedOfficialURL(url) else {
            return nil
        }
        return url
    }

    nonisolated static func isValidSHA256Hex(_ raw: String?) -> Bool {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), s.count == 64 else {
            return false
        }
        return s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    nonisolated static func formatByteSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 * 1024 {
            return "\(max(1, bytes / 1024)) KB"
        }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    nonisolated static func extractSummary(from body: String?) -> String {
        guard let body, !body.isEmpty else { return "" }
        for rawLine in body.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("---") || trimmed.hasPrefix("<!--") { continue }
            var cleaned = trimmed
            while cleaned.hasPrefix("#") || cleaned.hasPrefix(">") || cleaned.hasPrefix("-") || cleaned.hasPrefix("*") {
                cleaned.removeFirst()
                cleaned = cleaned.trimmingCharacters(in: .whitespaces)
            }
            cleaned = cleaned.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned.count > 96 ? String(cleaned.prefix(95)) + "…" : cleaned
            }
        }
        return ""
    }

    /// Verifies an Ed25519-signed manifest envelope (`schema == 1`, `alg == "Ed25519"`) using CryptoKit.
    nonisolated static func verifySignedManifestEnvelope(
        data: Data,
        publicKeyBase64: String = KTakeBrand.updatePublicKeyBase64
    ) throws -> [String: Any] {
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (envelope["schema"] as? Int) == 1,
              (envelope["alg"] as? String) == "Ed25519",
              let payloadB64 = envelope["payload"] as? String,
              let sigB64 = envelope["signature"] as? String,
              let payloadData = Data(base64Encoded: payloadB64),
              let sigData = Data(base64Encoded: sigB64),
              !payloadData.isEmpty,
              sigData.count == 64 else {
            throw ManifestVerificationError.invalidEnvelope
        }
        guard let pubRaw = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              pubRaw.count == 32,
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw) else {
            throw ManifestVerificationError.invalidPublicKey
        }
        guard pubKey.isValidSignature(sigData, for: payloadData) else {
            throw ManifestVerificationError.invalidSignature
        }
        guard let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw ManifestVerificationError.invalidPayload
        }
        return payload
    }

    nonisolated static func parseSignedManifest(
        data: Data,
        currentVersion: String,
        publicKeyBase64: String = KTakeBrand.updatePublicKeyBase64
    ) throws -> GitHubReleaseUpdate? {
        let payload = try verifySignedManifestEnvelope(data: data, publicKeyBase64: publicKeyBase64)
        let platforms = payload["platforms"] as? [String: Any]
        let mac = platforms?["macos"] as? [String: Any]
        let platformVersionRaw = (mac?["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPlatformVersion = (platformVersionRaw?.isEmpty == false)
        let rawVersion = (hasPlatformVersion ? platformVersionRaw! : nil)
            ?? (payload["version"] as? String)
            ?? (payload["tagName"] as? String)
            ?? ""
        let remoteVersion = normalizeVersion(rawVersion)
        guard !remoteVersion.isEmpty, compareVersions(remoteVersion, currentVersion) > 0 else {
            return nil
        }
        let topTag = (payload["tagName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagName = hasPlatformVersion
            ? "v\(remoteVersion)"
            : (topTag?.isEmpty == false ? topTag! : "v\(remoteVersion)")
        let topTitle = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (!hasPlatformVersion && topTitle?.isEmpty == false) ? topTitle! : "KTake v\(remoteVersion)"
        let summaryDirect = (payload["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = summaryDirect.isEmpty ? extractSummary(from: payload["notes"] as? String) : summaryDirect
        let releaseURL = sanitizeReleaseURL((payload["releaseUrl"] as? String) ?? (payload["fallbackReleaseUrl"] as? String))
        let publishedAt = payload["publishedAt"] as? String

        var asset: ReleaseAsset? = nil
        if let mac,
           let dlURL = sanitizeOptionalDownloadURL(mac["url"] as? String),
           let sha = mac["sha256"] as? String,
           isValidSHA256Hex(sha) {
            let size = (mac["size"] as? NSNumber)?.int64Value ?? 0
            let rawName = (mac["fileName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName = (rawName?.isEmpty == false ? URL(fileURLWithPath: rawName!).lastPathComponent : "KTake-\(remoteVersion)-macOS.dmg")
            asset = ReleaseAsset(url: dlURL, sha256: sha.lowercased(), size: size, fileName: fileName)
        }

        return GitHubReleaseUpdate(
            version: remoteVersion,
            tagName: tagName,
            title: title,
            summary: summary,
            releaseURL: releaseURL,
            publishedAt: publishedAt,
            asset: asset,
            source: "r2"
        )
    }

    nonisolated static func parseLatestRelease(data: Data, currentVersion: String) -> GitHubReleaseUpdate? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if (json["draft"] as? Bool) == true || (json["prerelease"] as? Bool) == true {
            return nil
        }
        guard let tagName = (json["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tagName.isEmpty else {
            return nil
        }
        let remoteVersion = normalizeVersion(tagName)
        guard compareVersions(remoteVersion, currentVersion) > 0 else {
            return nil
        }
        let title = ((json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "KTake v\(remoteVersion)"
        let summary = extractSummary(from: json["body"] as? String)
        let releaseURL = sanitizeReleaseURL(json["html_url"] as? String)
        let publishedAt = json["published_at"] as? String
        return GitHubReleaseUpdate(
            version: remoteVersion,
            tagName: tagName,
            title: title,
            summary: summary,
            releaseURL: releaseURL,
            publishedAt: publishedAt,
            asset: nil,
            source: "github"
        )
    }

    func scheduleAutoCheckIfNeeded() {
        guard !didScheduleAutoCheck else { return }
        didScheduleAutoCheck = true
        if QAEnvironment.isActive { return }
        let defaults = QAEnvironment.defaults
        let last = defaults.double(forKey: Self.lastAutoCheckKey)
        if last > 0 && Date().timeIntervalSince1970 - last < Self.autoCheckIntervalSec {
            return
        }
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, let self else { return }
            await self.performCheck(manual: false)
        }
    }

    func checkManually() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.performCheck(manual: true)
        }
    }

    func dismissBanner(ignoreVersion: Bool) {
        if ignoreVersion, let v = bannerUpdate?.version {
            QAEnvironment.defaults.set(v, forKey: Self.dismissedVersionKey)
        }
        bannerUpdate = nil
    }

    func openDownloadPage(_ update: GitHubReleaseUpdate? = nil) {
        let target = update?.releaseURL ?? URL(string: KTakeBrand.githubReleasesURLString)!
        NSWorkspace.shared.open(target)
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadState = .idle
    }

    func downloadAndOpenUpdate(_ update: GitHubReleaseUpdate) {
        guard let asset = update.asset else {
            openDownloadPage(update)
            return
        }
        downloadTask?.cancel()
        downloadState = .downloading(progress: 0, downloadedBytes: 0, totalBytes: asset.size)
        downloadTask = Task { [weak self] in
            guard let self else { return }
            await self.performDownloadAndVerify(asset: asset)
        }
    }

    private func performDownloadAndVerify(asset: ReleaseAsset) async {
        guard Self.isAllowedOfficialURL(asset.url), Self.isValidSHA256Hex(asset.sha256) else {
            downloadState = .failed(L("更新包地址或校验信息无效"))
            return
        }
        let fm = FileManager.default
        let downloadsDir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let destURL = downloadsDir.appendingPathComponent(asset.fileName)
        let partURL = downloadsDir.appendingPathComponent(asset.fileName + ".part")
        try? fm.removeItem(at: partURL)

        var request = URLRequest(url: asset.url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\(KTakeBrand.appName)/\(Self.currentAppVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard !Task.isCancelled else {
                downloadState = .idle
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                downloadState = .failed("HTTP \(http.statusCode)")
                return
            }
            let expectedLength = asset.size > 0 ? asset.size : max(0, response.expectedContentLength)
            fm.createFile(atPath: partURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: partURL)
            defer { try? handle.close() }

            var hasher = SHA256()
            var downloaded: Int64 = 0
            var buffer = Data()
            buffer.reserveCapacity(65536)
            var lastReport = Date.distantPast

            for try await byte in bytes {
                if Task.isCancelled {
                    try? fm.removeItem(at: partURL)
                    downloadState = .idle
                    return
                }
                buffer.append(byte)
                if buffer.count >= 65536 {
                    try handle.write(contentsOf: buffer)
                    hasher.update(data: buffer)
                    downloaded += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    let now = Date()
                    if now.timeIntervalSince(lastReport) >= 0.12 {
                        lastReport = now
                        let prog = expectedLength > 0 ? min(0.99, Double(downloaded) / Double(expectedLength)) : 0
                        downloadState = .downloading(progress: prog, downloadedBytes: downloaded, totalBytes: expectedLength)
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                hasher.update(data: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll()
            }
            try handle.synchronize()
            downloadState = .verifying

            let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digestHex == asset.sha256.lowercased() else {
                try? fm.removeItem(at: partURL)
                downloadState = .failed(L("更新包 SHA-256 校验失败，请重试"))
                return
            }

            try? fm.removeItem(at: destURL)
            try fm.moveItem(at: partURL, to: destURL)
            downloadState = .completed(destURL)
            NSWorkspace.shared.open(destURL)
        } catch is CancellationError {
            try? fm.removeItem(at: partURL)
            downloadState = .idle
        } catch {
            try? fm.removeItem(at: partURL)
            if !Task.isCancelled {
                downloadState = .failed(L("下载失败，请重试或前往官网下载。"))
            }
        }
    }

    private func performCheck(manual: Bool) async {
        let current = Self.currentAppVersion
        if manual {
            state = .checking
        }

        // 1. Primary: Ed25519-signed manifest at ktake-update.rosewoodrin.com
        if let manifestURL = URL(string: KTakeBrand.updateManifestURLString) {
            var req = URLRequest(url: manifestURL)
            req.timeoutInterval = 8.0
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("\(KTakeBrand.appName)/\(current) (\(KTakeBrand.githubURLString))", forHTTPHeaderField: "User-Agent")

            if let (data, response) = try? await URLSession.shared.data(for: req) {
                guard !Task.isCancelled else { return }
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    do {
                        let update = try Self.parseSignedManifest(data: data, currentVersion: current)
                        if !manual {
                            QAEnvironment.defaults.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey)
                        }
                        applyCheckResult(update: update, current: current, manual: manual)
                        return
                    } catch {
                        // Strict security: never ignore a tampered manifest signature
                        if manual {
                            state = .failed(L("更新清单签名校验失败，已拒绝本次更新。"))
                        }
                        return
                    }
                }
            }
        }

        // 2. Fallback: GitHub Releases API
        guard let apiURL = URL(string: KTakeBrand.githubLatestReleaseAPIString) else {
            if manual { state = .failed(L("更新地址配置无效")) }
            return
        }
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 8.0
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(KTakeBrand.appName)/\(current) (\(KTakeBrand.githubURLString))", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return }
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    if !manual { QAEnvironment.defaults.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey) }
                    state = .upToDate(currentVersion: current)
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    if manual { state = .failed("HTTP \(http.statusCode)") }
                    return
                }
            }
            if !manual {
                QAEnvironment.defaults.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey)
            }
            let update = Self.parseLatestRelease(data: data, currentVersion: current)
            applyCheckResult(update: update, current: current, manual: manual)
        } catch {
            guard !Task.isCancelled else { return }
            if manual {
                state = .failed(L("网络连接失败，请稍后重试或前往官网查看。"))
            }
        }
    }

    private func applyCheckResult(update: GitHubReleaseUpdate?, current: String, manual: Bool) {
        if let update {
            state = .available(update)
            let dismissed = QAEnvironment.defaults.string(forKey: Self.dismissedVersionKey)
            if manual || dismissed != update.version {
                bannerUpdate = update
            }
        } else {
            state = .upToDate(currentVersion: current)
            bannerUpdate = nil
        }
    }
}
