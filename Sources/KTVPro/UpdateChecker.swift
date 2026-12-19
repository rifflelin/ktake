import AppKit
import Foundation
import SwiftUI

struct GitHubReleaseUpdate: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let summary: String
    let releaseURL: URL
    let publishedAt: String?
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

    static let shared = AppUpdateChecker()

    @Published var state: CheckState = .idle
    @Published var bannerUpdate: GitHubReleaseUpdate?

    private static let lastAutoCheckKey = "ktake.update.lastAutoCheckAt"
    private static let dismissedVersionKey = "ktake.update.dismissedVersion"
    private static let autoCheckIntervalSec: TimeInterval = 12 * 3600

    private var didScheduleAutoCheck = false
    private var activeTask: Task<Void, Never>?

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

    /// Strictly ensures downloaded release URLs point only to the official GitHub repository.
    nonisolated static func sanitizeReleaseURL(_ raw: String?) -> URL {
        let fallback = URL(string: KTakeBrand.githubReleasesURLString)!
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else {
            return fallback
        }
        let pathLower = url.path.lowercased()
        let allowedPrefix = "/\(KTakeBrand.authorHandle.lowercased())/ktake"
        if pathLower == allowedPrefix || pathLower.hasPrefix(allowedPrefix + "/") {
            return url
        }
        return fallback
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
            publishedAt: publishedAt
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

    private func performCheck(manual: Bool) async {
        let current = Self.currentAppVersion
        if manual {
            state = .checking
        }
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
                    if manual { state = .failed("GitHub API HTTP \(http.statusCode)") }
                    return
                }
            }
            if !manual {
                QAEnvironment.defaults.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey)
            }
            if let update = Self.parseLatestRelease(data: data, currentVersion: current) {
                state = .available(update)
                let dismissed = QAEnvironment.defaults.string(forKey: Self.dismissedVersionKey)
                if manual || dismissed != update.version {
                    bannerUpdate = update
                }
            } else {
                state = .upToDate(currentVersion: current)
                bannerUpdate = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            if manual {
                state = .failed(L("网络连接失败，请稍后重试或直接前往 GitHub 查看。"))
            }
        }
    }
}
