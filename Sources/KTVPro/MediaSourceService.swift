import CryptoKit
import Foundation

enum MediaSourceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case webdav = "webdav"
    case subsonic = "subsonic"
    case customHTTP = "custom_http"
    case localCLI = "local_cli"
    case localWeb = "local_web"
    case jsWeb = "js_web"

    var id: String { rawValue }

    var isLocalExecutable: Bool { self == .localCLI || self == .localWeb }
    var isLocalPath: Bool { self == .localCLI || self == .localWeb || self == .jsWeb }
    var isWebPlugin: Bool { self == .localWeb || self == .jsWeb }

    var displayName: String {
        switch self {
        case .webdav: return "WebDAV（NAS / 网盘）"
        case .subsonic: return "Subsonic / Navidrome"
        case .customHTTP: return "HTTP 搜歌插件（API v1）"
        case .localCLI: return "本地命令行搜歌插件（CLI）"
        case .localWeb: return "本地 Web 界面插件（完整页面）"
        case .jsWeb: return "通用 JS 界面插件（四端通用 .zip）"
        }
    }

    var shortName: String {
        switch self {
        case .webdav: return "WebDAV"
        case .subsonic: return "Subsonic"
        case .customHTTP: return "HTTP API v1"
        case .localCLI: return "本地 CLI"
        case .localWeb: return "Web 界面"
        case .jsWeb: return "JS 插件"
        }
    }

    var placeholderURL: String {
        switch self {
        case .webdav: return "https://nas.local:5006/music"
        case .subsonic: return "https://music.example.com"
        case .customHTTP: return "http://127.0.0.1:18080"
        case .localCLI: return "/path/to/ktake-search-plugin"
        case .localWeb: return "/path/to/ktake-web-plugin"
        case .jsWeb: return "/path/to/plugin/index.html"
        }
    }

    var secretLabel: String {
        switch self {
        case .webdav: return "密码（可选）"
        case .subsonic: return "密码"
        case .customHTTP: return "Bearer Token（可选）"
        case .localCLI: return "插件密钥（可选，经 KTAKE_PLUGIN_SECRET 传入）"
        case .localWeb: return "插件密钥（可选，经 KTAKE_PLUGIN_SECRET 传入）"
        case .jsWeb: return "插件密钥（可选）"
        }
    }

    var supportsBrowse: Bool { self == .webdav }
}

struct MediaSourceConfig: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var kind: MediaSourceKind
    var baseURL: String
    var username: String = ""
    var secret: String = ""
    var rootPath: String = "/"
    var enabled: Bool = true
    /// Optional explicit domain allow-list for `js_web` / `local_web` plugins (e.g. `["bilibili.com", "*.bilibili.com", "b23.tv"]`).
    /// Empty means this plugin NEVER intercepts URLs (strict matching, no catch-all).
    var domains: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, username, secret, rootPath, enabled, domains
    }

    init(
        id: UUID = UUID(),
        name: String,
        kind: MediaSourceKind,
        baseURL: String,
        username: String = "",
        secret: String = "",
        rootPath: String = "/",
        enabled: Bool = true,
        domains: [String] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.username = username
        self.secret = secret
        self.rootPath = rootPath
        self.enabled = enabled
        self.domains = domains
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(MediaSourceKind.self, forKey: .kind)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        secret = try c.decodeIfPresent(String.self, forKey: .secret) ?? ""
        rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? "/"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        domains = try c.decodeIfPresent([String].self, forKey: .domains) ?? []
    }

    var normalizedDomains: [String] {
        domains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// Strictly matches explicit declared domains. Never acts as a wildcard catch-all.
    func matchesDomain(host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rules = normalizedDomains
        guard !h.isEmpty, !rules.isEmpty else { return false }
        for raw in rules {
            let pattern = raw.hasPrefix("*.") ? String(raw.dropFirst(2)) : raw
            guard !pattern.isEmpty, pattern != "*" else { continue }
            if h == pattern || h.hasSuffix("." + pattern) {
                return true
            }
        }
        return false
    }

    var supportsBrowse: Bool { kind.supportsBrowse }

    var normalizedBaseURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }
}

struct MediaSourceItem: Identifiable, Sendable, Equatable {
    enum MediaType: String, Sendable {
        case audio
        case video
        case directory
    }

    let id: String
    let title: String
    let artist: String
    let album: String
    let durationSec: Double?
    let mediaType: MediaType
    let format: String
    let streamURL: String?
    let lrcURL: String?
    let remotePath: String?
}

@MainActor
final class MediaSourceStore: ObservableObject {
    private static let storageKey = "ktake.mediaSources.v1"

    /// Strictly empty by default — zero bundled third-party music sources.
    @Published private(set) var sources: [MediaSourceConfig] = []

    init() {
        load()
    }

    func load() {
        guard let data = QAEnvironment.defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([MediaSourceConfig].self, from: data) else {
            sources = []
            return
        }
        sources = decoded
    }

    func save(_ config: MediaSourceConfig) {
        if let idx = sources.firstIndex(where: { $0.id == config.id }) {
            sources[idx] = config
        } else {
            sources.append(config)
        }
        persist()
    }

    var enabledSources: [MediaSourceConfig] {
        sources.filter(\.enabled)
    }

    /// Returns the enabled `js_web` / `local_web` plugin whose explicit `domains` allow-list matches `url`.
    /// Never matches direct media URLs or plugins without explicit `domains`.
    func matchingWebPlugin(for url: URL) -> MediaSourceConfig? {
        guard let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else { return nil }
        return enabledSources.first { $0.kind.isWebPlugin && $0.matchesDomain(host: host) }
    }

    func toggle(id: UUID) {
        if let idx = sources.firstIndex(where: { $0.id == id }) {
            sources[idx].enabled.toggle()
            persist()
        }
    }

    func remove(id: UUID) {
        let removed = sources.first { $0.id == id }
        sources.removeAll { $0.id == id }
        persist()
        guard let removed else { return }
        let fm = FileManager.default
        let pluginsBase: URL = {
            if let qa = QAEnvironment.dataDirectoryOverride {
                return qa.appendingPathComponent("Plugins", isDirectory: true)
            }
            if let custom = UserDefaults.standard.string(forKey: "storage.dataDirectory"), !custom.isEmpty {
                return URL(fileURLWithPath: custom, isDirectory: true).appendingPathComponent("Plugins", isDirectory: true)
            }
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            return appSupport.appendingPathComponent("KTV Pro/Plugins", isDirectory: true)
        }()
        let pluginsRoot = pluginsBase.resolvingSymlinksInPath().standardizedFileURL
        // Clean up per-plugin runtime data directory (Plugins/_data/<id>)
        let dataDir = pluginsRoot.appendingPathComponent("_data/\(removed.id.uuidString)", isDirectory: true)
        try? fm.removeItem(at: dataDir)
        // If installed under KTake's managed Plugins/<pluginID>/ and no remaining source uses it, remove it too
        if removed.kind.isLocalPath, !removed.baseURL.isEmpty {
            let entryURL = URL(fileURLWithPath: removed.baseURL).resolvingSymlinksInPath().standardizedFileURL
            let rootPrefix = pluginsRoot.path.hasSuffix("/") ? pluginsRoot.path : pluginsRoot.path + "/"
            if entryURL.path.hasPrefix(rootPrefix) {
                let rel = String(entryURL.path.dropFirst(rootPrefix.count))
                if let topFolder = rel.split(separator: "/").first.map(String.init),
                   !topFolder.isEmpty, topFolder != "_data" {
                    let pluginDir = pluginsRoot.appendingPathComponent(topFolder, isDirectory: true)
                    let pluginPrefix = pluginDir.path.hasSuffix("/") ? pluginDir.path : pluginDir.path + "/"
                    let stillReferenced = sources.contains {
                        $0.kind.isLocalPath && URL(fileURLWithPath: $0.baseURL).resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(pluginPrefix)
                    }
                    if !stillReferenced {
                        try? fm.removeItem(at: pluginDir)
                    }
                }
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(sources) {
            QAEnvironment.defaults.set(data, forKey: Self.storageKey)
        }
    }
}

actor MediaSourceClient {
    static let shared = MediaSourceClient()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 180
        return URLSession(configuration: config)
    }()

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "aif", "aiff", "alac", "caf"
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]

    func testConnection(_ config: MediaSourceConfig) async throws -> String {
        if config.kind == .jsWeb {
            let p = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty, FileManager.default.fileExists(atPath: p) else {
                throw AppFailure(message: "找不到 JS 插件入口文件：\(p)")
            }
            return "插件就绪（\(config.name) · 四端通用 JS 插件）"
        }
        if config.kind.isLocalExecutable {
            let obj = try await runLocalCLI(
                executablePath: config.baseURL,
                arguments: ["--health"],
                stdinJSON: ["action": "health"],
                secret: config.secret,
                outputDir: nil
            )
            let name = (obj?["name"] as? String) ?? config.name
            let ver = (obj?["version"] as? String) ?? (config.kind == .localWeb ? "Web" : "CLI")
            let webTag = ((obj?["webUi"] as? Bool) == true || (obj?["webUI"] as? Bool) == true) ? " [WebUI]" : ""
            return "连接成功（\(name) \(ver)\(webTag)）"
        }
        guard let base = config.normalizedBaseURL else {
            throw AppFailure(message: "请输入有效的 http:// 或 https:// 地址。")
        }
        switch config.kind {
        case .localCLI, .localWeb, .jsWeb:
            return "连接成功（本地插件）"
        case .webdav:
            let items = try await browseWebDAV(config, path: config.rootPath)
            return "连接成功（WebDAV，当前目录共 \(items.count) 项）"
        case .subsonic:
            let url = try subsonicURL(base: base, endpoint: "ping.view", config: config, extra: [])
            let (data, response) = try await session.data(from: url)
            try checkHTTP(response)
            let obj = try parseJSONObject(data)
            let sub = obj["subsonic-response"] as? [String: Any]
            guard (sub?["status"] as? String) == "ok" else {
                let err = (sub?["error"] as? [String: Any])?["message"] as? String ?? "认证失败"
                throw AppFailure(message: "Subsonic 校验失败：\(err)")
            }
            let version = sub?["version"] as? String ?? ""
            return "连接成功（Subsonic \(version)）"
        case .customHTTP:
            let url = base.appendingPathComponent("v1/health")
            var req = URLRequest(url: url)
            applyBearer(&req, secret: config.secret)
            let (data, response) = try await session.data(for: req)
            try checkHTTP(response)
            if let obj = try? parseJSONObject(data) {
                let name = obj["name"] as? String ?? config.name
                let ver = obj["version"] as? String ?? "v1"
                return "连接成功（\(name) \(ver)）"
            }
            return "连接成功（HTTP API v1）"
        }
    }

    func browseWebDAV(_ config: MediaSourceConfig, path: String) async throws -> [MediaSourceItem] {
        guard let base = config.normalizedBaseURL else {
            throw AppFailure(message: "无效的 WebDAV 地址。")
        }
        let targetURL = webDAVTargetURL(base: base, path: path)
        var req = URLRequest(url: targetURL)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        applyBasicAuth(&req, username: config.username, secret: config.secret)
        req.httpBody = """
        <?xml version="1.0" encoding="utf-8" ?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:displayname/>
            <d:resourcetype/>
            <d:getcontentlength/>
          </d:prop>
        </d:propfind>
        """.data(using: .utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AppFailure(message: "WebDAV 请求失败（HTTP \(code)）。")
        }

        let entries = WebDAVXMLParser.parse(data: data)
        let requestPath = normalizedSlashPath(targetURL.path)
        var lrcByStem: [String: String] = [:]
        for entry in entries where !entry.isDirectory {
            guard let itemURL = resolveHref(entry.href, against: targetURL) else { continue }
            if itemURL.pathExtension.lowercased() == "lrc" {
                let stem = itemURL.deletingPathExtension().lastPathComponent.lowercased()
                lrcByStem[stem] = itemURL.absoluteString
            }
        }

        var result: [MediaSourceItem] = []
        for entry in entries {
            guard let itemURL = resolveHref(entry.href, against: targetURL) else { continue }
            let itemPath = normalizedSlashPath(itemURL.path)
            if itemPath == requestPath { continue }

            let name = entry.displayName.isEmpty
                ? (itemURL.lastPathComponent.removingPercentEncoding ?? itemURL.lastPathComponent)
                : entry.displayName
            if name.isEmpty || name.hasPrefix(".") { continue }

            if entry.isDirectory {
                let rel = relativePath(of: itemURL, base: base)
                result.append(MediaSourceItem(
                    id: "dir:\(itemPath)",
                    title: name,
                    artist: "文件夹",
                    album: "",
                    durationSec: nil,
                    mediaType: .directory,
                    format: "",
                    streamURL: nil,
                    lrcURL: nil,
                    remotePath: rel
                ))
                continue
            }

            let ext = itemURL.pathExtension.lowercased()
            let mediaType: MediaSourceItem.MediaType
            if Self.audioExtensions.contains(ext) {
                mediaType = .audio
            } else if Self.videoExtensions.contains(ext) {
                mediaType = .video
            } else {
                continue
            }

            let stem = itemURL.deletingPathExtension().lastPathComponent
            let (artist, title) = splitArtistAndTitle(stem)
            result.append(MediaSourceItem(
                id: "dav:\(itemURL.absoluteString)",
                title: title,
                artist: artist,
                album: "",
                durationSec: nil,
                mediaType: mediaType,
                format: ext,
                streamURL: itemURL.absoluteString,
                lrcURL: lrcByStem[stem.lowercased()],
                remotePath: itemPath
            ))
        }

        return result.sorted { lhs, rhs in
            if lhs.mediaType == .directory && rhs.mediaType != .directory { return true }
            if lhs.mediaType != .directory && rhs.mediaType == .directory { return false }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    func search(_ config: MediaSourceConfig, query: String, path: String? = nil) async throws -> [MediaSourceItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.kind == .localCLI {
            guard !trimmed.isEmpty else { return [] }
            guard let obj = try await runLocalCLI(
                executablePath: config.baseURL,
                arguments: ["--search", trimmed],
                stdinJSON: ["action": "search", "query": trimmed, "limit": 30],
                secret: config.secret,
                outputDir: nil
            ) else {
                throw AppFailure(message: "本地搜歌插件未返回有效 JSON 搜索结果。")
            }
            let rawItems = obj["items"] as? [[String: Any]] ?? []
            return rawItems.compactMap { dict -> MediaSourceItem? in
                guard let id = dict["id"].map({ "\($0)" }), !id.isEmpty else { return nil }
                let title = (dict["title"] as? String) ?? "未命名"
                let artist = (dict["artist"] as? String) ?? "未知歌手"
                let album = (dict["album"] as? String) ?? ""
                let duration = (dict["durationSec"] as? NSNumber)?.doubleValue
                let mediaTypeStr = ((dict["mediaType"] as? String) ?? "audio").lowercased()
                let format = ((dict["format"] as? String) ?? (mediaTypeStr == "video" ? "mp4" : "m4a")).lowercased()
                let localAudioPath = (dict["audioPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let stream = (dict["streamUrl"] as? String) ?? (localAudioPath?.isEmpty == false ? "file://\(localAudioPath!)" : nil)
                return MediaSourceItem(
                    id: id,
                    title: title,
                    artist: artist,
                    album: album,
                    durationSec: duration,
                    mediaType: mediaTypeStr == "video" ? .video : .audio,
                    format: format,
                    streamURL: stream,
                    lrcURL: dict["lrcUrl"] as? String,
                    remotePath: dict["videoPath"] as? String
                )
            }
        }
        guard let base = config.normalizedBaseURL else {
            throw AppFailure(message: "无效的曲库地址。")
        }
        switch config.kind {
        case .localCLI, .localWeb, .jsWeb:
            return []
        case .webdav:
            let items = try await browseWebDAV(config, path: path ?? config.rootPath)
            guard !trimmed.isEmpty else { return items }
            let lower = trimmed.lowercased()
            return items.filter {
                $0.title.lowercased().contains(lower) || $0.artist.lowercased().contains(lower)
            }

        case .subsonic:
            guard !trimmed.isEmpty else { return [] }
            let url = try subsonicURL(
                base: base,
                endpoint: "search3.view",
                config: config,
                extra: [
                    URLQueryItem(name: "query", value: trimmed),
                    URLQueryItem(name: "songCount", value: "30"),
                    URLQueryItem(name: "artistCount", value: "0"),
                    URLQueryItem(name: "albumCount", value: "0")
                ]
            )
            let (data, response) = try await session.data(from: url)
            try checkHTTP(response)
            let obj = try parseJSONObject(data)
            let sub = obj["subsonic-response"] as? [String: Any]
            guard (sub?["status"] as? String) == "ok" else {
                let err = (sub?["error"] as? [String: Any])?["message"] as? String ?? "搜索失败"
                throw AppFailure(message: err)
            }
            let sr = sub?["searchResult3"] as? [String: Any]
            let songs = sr?["song"] as? [[String: Any]] ?? []
            return songs.compactMap { s -> MediaSourceItem? in
                guard let id = s["id"].map({ "\($0)" }), !id.isEmpty else { return nil }
                let title = (s["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "未命名"
                let artist = (s["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知歌手"
                let album = (s["album"] as? String) ?? ""
                let duration = (s["duration"] as? NSNumber)?.doubleValue
                let suffix = ((s["suffix"] as? String) ?? "mp3").lowercased()
                return MediaSourceItem(
                    id: id,
                    title: title,
                    artist: artist,
                    album: album,
                    durationSec: duration,
                    mediaType: Self.videoExtensions.contains(suffix) ? .video : .audio,
                    format: suffix,
                    streamURL: nil,
                    lrcURL: nil,
                    remotePath: nil
                )
            }

        case .customHTTP:
            guard !trimmed.isEmpty else { return [] }
            var comps = URLComponents(url: base.appendingPathComponent("v1/search"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "q", value: trimmed),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "limit", value: "30")
            ]
            guard let url = comps?.url else { throw AppFailure(message: "无法构造搜索地址。") }
            var req = URLRequest(url: url)
            applyBearer(&req, secret: config.secret)
            let (data, response) = try await session.data(for: req)
            try checkHTTP(response)
            let obj = try parseJSONObject(data)
            let rawItems = obj["items"] as? [[String: Any]] ?? []
            return rawItems.compactMap { dict -> MediaSourceItem? in
                guard let id = dict["id"].map({ "\($0)" }), !id.isEmpty else { return nil }
                let title = (dict["title"] as? String) ?? "未命名"
                let artist = (dict["artist"] as? String) ?? "未知歌手"
                let album = (dict["album"] as? String) ?? ""
                let duration = (dict["durationSec"] as? NSNumber)?.doubleValue
                let mediaTypeStr = ((dict["mediaType"] as? String) ?? "audio").lowercased()
                let format = ((dict["format"] as? String) ?? (mediaTypeStr == "video" ? "mp4" : "m4a")).lowercased()
                return MediaSourceItem(
                    id: id,
                    title: title,
                    artist: artist,
                    album: album,
                    durationSec: duration,
                    mediaType: mediaTypeStr == "video" ? .video : .audio,
                    format: format,
                    streamURL: dict["streamUrl"] as? String,
                    lrcURL: dict["lrcUrl"] as? String,
                    remotePath: nil
                )
            }
        }
    }

    func downloadAndImport(
        _ item: MediaSourceItem,
        from config: MediaSourceConfig,
        to libraryRoot: URL
    ) async throws -> LibrarySong {
        guard item.mediaType != .directory else {
            throw AppFailure(message: "无法直接导入文件夹。")
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        var mediaURL: URL?
        var videoURL: URL?
        var localAudioResolved: URL?
        var localVideoResolved: URL?
        var extraHeaders: [String: String] = [:]
        var inlineLRC: String?
        var lrcURLString: String? = item.lrcURL
        var fileExt = sanitizedExtension(item.format, fallback: item.mediaType == .video ? "mp4" : "m4a")

        if config.kind == .localCLI {
            if let s = item.streamURL, s.hasPrefix("file://") {
                let path = URL(string: s)?.path ?? String(s.dropFirst("file://".count)).removingPercentEncoding ?? String(s.dropFirst("file://".count))
                if FileManager.default.fileExists(atPath: path) {
                    localAudioResolved = URL(fileURLWithPath: path)
                }
            }
            if let vp = item.remotePath, !vp.isEmpty, FileManager.default.fileExists(atPath: vp) {
                localVideoResolved = URL(fileURLWithPath: vp)
            }
            if localAudioResolved == nil && mediaURL == nil {
                guard let obj = try await runLocalCLI(
                    executablePath: config.baseURL,
                    arguments: ["--resolve", item.id],
                    stdinJSON: ["action": "resolve", "id": item.id, "outputDir": staging.path],
                    secret: config.secret,
                    outputDir: staging.path
                ) else {
                    throw AppFailure(message: "本地搜歌插件未返回有效解析结果。")
                }
                if let ap = (obj["audioPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !ap.isEmpty, FileManager.default.fileExists(atPath: ap) {
                    localAudioResolved = URL(fileURLWithPath: ap)
                }
                if let vp = (obj["videoPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !vp.isEmpty, FileManager.default.fileExists(atPath: vp) {
                    localVideoResolved = URL(fileURLWithPath: vp)
                }
                if let uStr = (obj["audioUrl"] as? String) ?? (obj["url"] as? String),
                   let u = URL(string: uStr), isAllowedHTTP(u) {
                    mediaURL = u
                }
                if let vStr = obj["videoUrl"] as? String, let v = URL(string: vStr), isAllowedHTTP(v) {
                    videoURL = v
                }
                if let fmt = obj["format"] as? String, !fmt.isEmpty {
                    fileExt = sanitizedExtension(fmt, fallback: fileExt)
                }
                if let hdrs = obj["headers"] as? [String: String] {
                    extraHeaders = hdrs
                }
                inlineLRC = (obj["lrcText"] as? String) ?? (obj["lrc"] as? String)
                if let lStr = obj["lrcUrl"] as? String, !lStr.isEmpty {
                    lrcURLString = lStr
                }
            }
        } else {
            guard let base = config.normalizedBaseURL else {
                throw AppFailure(message: "无效的曲库地址。")
            }
            switch config.kind {
            case .localCLI, .localWeb, .jsWeb:
                break
            case .webdav:
                guard let raw = item.streamURL, let u = URL(string: raw) else {
                    throw AppFailure(message: "缺少 WebDAV 文件地址。")
                }
                mediaURL = u

            case .subsonic:
                mediaURL = try subsonicURL(
                    base: base,
                    endpoint: "download.view",
                    config: config,
                    extra: [URLQueryItem(name: "id", value: item.id)]
                )

            case .customHTTP:
                if let direct = item.streamURL, let u = URL(string: direct), isAllowedHTTP(u) {
                    mediaURL = u
                } else {
                    var comps = URLComponents(url: base.appendingPathComponent("v1/resolve"), resolvingAgainstBaseURL: false)
                    comps?.queryItems = [URLQueryItem(name: "id", value: item.id)]
                    guard let resolveURL = comps?.url else { throw AppFailure(message: "无法构造解析地址。") }
                    var req = URLRequest(url: resolveURL)
                    applyBearer(&req, secret: config.secret)
                    let (data, response) = try await session.data(for: req)
                    try checkHTTP(response)
                    let obj = try parseJSONObject(data)
                    if let uStr = (obj["audioUrl"] as? String) ?? (obj["url"] as? String), let u = URL(string: uStr), isAllowedHTTP(u) {
                        mediaURL = u
                    }
                    if let vStr = obj["videoUrl"] as? String, let v = URL(string: vStr), isAllowedHTTP(v) {
                        videoURL = v
                    }
                    if let fmt = obj["format"] as? String, !fmt.isEmpty {
                        fileExt = sanitizedExtension(fmt, fallback: fileExt)
                    }
                    if let hdrs = obj["headers"] as? [String: String] {
                        extraHeaders = hdrs
                    }
                    inlineLRC = (obj["lrcText"] as? String) ?? (obj["lrc"] as? String)
                    if let lStr = obj["lrcUrl"] as? String, !lStr.isEmpty {
                        lrcURLString = lStr
                    }
                }
            }
        }

        let localAudio: URL
        if let alreadyLocal = localAudioResolved {
            localAudio = alreadyLocal
        } else if let downloadURL = mediaURL, isAllowedHTTP(downloadURL) {
            let dest = staging.appendingPathComponent("media.\(fileExt)")
            try await downloadFile(from: downloadURL, to: dest, config: config, extraHeaders: extraHeaders)
            localAudio = dest
        } else {
            throw AppFailure(message: "媒体源未返回有效的音频文件或 http/https 地址。")
        }

        var localVideo: URL? = localVideoResolved
        if localVideo == nil {
            if item.mediaType == .video {
                localVideo = localAudio
            } else if let videoURL, isAllowedHTTP(videoURL) {
                let vDest = staging.appendingPathComponent("mv.mp4")
                if (try? await downloadFile(from: videoURL, to: vDest, config: config, extraHeaders: extraHeaders)) != nil {
                    localVideo = vDest
                }
            }
        }

        let sourceURLForMeta = mediaURL ?? URL(fileURLWithPath: localAudio.path)

        var lyricAttachment: LyricAttachment?
        if let inlineLRC, !inlineLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (try? Lyrics.parse(inlineLRC)) != nil {
            lyricAttachment = LyricAttachment(lrc: inlineLRC, sourceURL: sourceURLForMeta.absoluteString)
        } else if let lrcURLString, let lrcURL = URL(string: lrcURLString), isAllowedHTTP(lrcURL) {
            var req = URLRequest(url: lrcURL)
            applyAuth(&req, config: config)
            if let (lrcData, lrcResp) = try? await session.data(for: req),
               let http = lrcResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let text = String(data: lrcData, encoding: .utf8),
               (try? Lyrics.parse(text)) != nil {
                lyricAttachment = LyricAttachment(lrc: text, sourceURL: lrcURL.absoluteString)
            }
        }

        if lyricAttachment == nil {
            let cleanArtist = LyricMatcher.searchArtist(item.artist)
            if let results = try? await LyricSearchClient.shared.search(title: item.title, artist: cleanArtist) {
                if let dur = item.durationSec,
                   let best = LyricMatcher.best(results, title: item.title, artist: item.artist, duration: dur),
                   let lrc = best.timedLRC {
                    lyricAttachment = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(best.id)")
                } else if let first = results.first(where: { $0.timedLRC != nil }), let lrc = first.timedLRC {
                    lyricAttachment = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(first.id)")
                }
            }
        }

        var song = try LibraryImporter.add(
            file: localAudio,
            title: item.title,
            artist: item.artist,
            sourceURL: sourceURLForMeta,
            root: libraryRoot,
            attachment: lyricAttachment,
            lyricStatus: lyricAttachment == nil ? "未找到匹配的同步歌词" : "已导入同步歌词",
            markAsAccompaniment: false
        )
        if let localVideo {
            song = (try? LibraryImporter.attachVideo(localVideo, to: song.id, root: libraryRoot).song) ?? song
        }
        return song
    }

    /// Imports a track pushed from a `local_web` plugin page via `window.ktakePlugin.importTrack(...)`.
    func importTrackFromWebPlugin(
        payload: [String: Any],
        to libraryRoot: URL
    ) async throws -> LibrarySong {
        let titleRaw = ((payload["title"] as? String) ?? (payload["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = titleRaw.isEmpty ? "插件导入曲目" : titleRaw
        let artistRaw = ((payload["artist"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artistRaw.isEmpty ? "未知歌手" : artistRaw
        let albumRaw = ((payload["album"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let album: String? = albumRaw.isEmpty ? nil : albumRaw
        let durationSec = (payload["durationSec"] as? NSNumber)?.doubleValue
        let urlHintExt: String = {
            if let uStr = (payload["audioUrl"] as? String) ?? (payload["url"] as? String),
               let u = URL(string: uStr) {
                let e = u.pathExtension.lowercased()
                if ["mp3", "m4a", "flac", "wav", "ogg", "aac", "mp4", "aiff", "caf", "opus"].contains(e) { return e }
            }
            return "mp3"
        }()
        let rawFormat = ((payload["format"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").lowercased()
        let fileExt = sanitizedExtension(rawFormat.isEmpty ? urlHintExt : rawFormat, fallback: urlHintExt)
        func coerceHeaders(_ obj: Any?) -> [String: String] {
            guard let dict = obj as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in dict {
                if let s = v as? String { out[k] = s }
                else if let n = v as? NSNumber { out[k] = n.stringValue }
            }
            return out
        }
        let extraHeaders = coerceHeaders(payload["headers"])
        let coverHeaders = coerceHeaders(payload["coverHeaders"])
        let inlineLRC = ((payload["lrcText"] as? String) ?? (payload["lrc"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lrcURLString = (payload["lrcUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCoverStr = ((payload["coverUrl"] as? String) ?? (payload["artworkUrl"] as? String) ?? (payload["cover"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCoverStr = rawCoverStr.hasPrefix("//") ? "https:\(rawCoverStr)" : rawCoverStr

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-webplugin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let dummyConfig = MediaSourceConfig(name: "web", kind: .customHTTP, baseURL: "http://127.0.0.1")
        let localAudio: URL
        let sourceURLForMeta: URL

        // Start cover download concurrently with audio download so it adds zero extra wall time
        let coverTask: Task<Data?, Never> = Task { [session = self.session] in
            guard !normalizedCoverStr.isEmpty,
                  let coverURL = URL(string: normalizedCoverStr),
                  self.isAllowedHTTP(coverURL) else { return nil }
            let fetchCover: ([String: String]) async -> Data? = { hdrs in
                var req = URLRequest(url: coverURL, timeoutInterval: 12)
                req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                for (k, v) in hdrs {
                    let lk = k.lowercased()
                    if lk == "range" || lk == "host" || lk == "content-length" { continue }
                    req.setValue(v, forHTTPHeaderField: k)
                }
                guard let (data, resp) = try? await session.data(for: req),
                      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      data.count >= 512, data.count <= 2_500_000 else { return nil }
                let isJpeg = data[0] == 0xFF && data[1] == 0xD8
                let isPng = data.count >= 4 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47
                let isWebp = data.count >= 12 && data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46
                    && data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50
                let isGif = data.count >= 4 && data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x38
                return (isJpeg || isPng || isWebp || isGif) ? data : nil
            }
            if let d = await fetchCover(coverHeaders) { return d }
            if !extraHeaders.isEmpty {
                var fallbackHdrs: [String: String] = [:]
                for (k, v) in extraHeaders {
                    let lk = k.lowercased()
                    if lk == "referer" || lk == "user-agent" || lk == "origin" { fallbackHdrs[k] = v }
                }
                if !fallbackHdrs.isEmpty, let d = await fetchCover(fallbackHdrs) { return d }
            }
            return nil
        }

        if let audioPath = (payload["audioPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !audioPath.isEmpty, FileManager.default.fileExists(atPath: audioPath) {
            localAudio = URL(fileURLWithPath: audioPath)
            sourceURLForMeta = localAudio
        } else if let uStr = ((payload["audioUrl"] as? String) ?? (payload["url"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let u = URL(string: uStr), isAllowedHTTP(u) {
            let dest = staging.appendingPathComponent("media.\(fileExt)")
            try await downloadFile(from: u, to: dest, config: dummyConfig, extraHeaders: extraHeaders)
            localAudio = dest
            sourceURLForMeta = u
        } else {
            coverTask.cancel()
            throw AppFailure(message: "插件未提供有效的音频直链（audioUrl）或本地音频路径（audioPath）。")
        }

        var localVideo: URL?
        if let vp = (payload["videoPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !vp.isEmpty, FileManager.default.fileExists(atPath: vp) {
            localVideo = URL(fileURLWithPath: vp)
        } else if let vStr = (payload["videoUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let vu = URL(string: vStr), isAllowedHTTP(vu) {
            let vDest = staging.appendingPathComponent("mv.mp4")
            if (try? await downloadFile(from: vu, to: vDest, config: dummyConfig, extraHeaders: extraHeaders)) != nil {
                localVideo = vDest
            }
        }

        var lyricAttachment: LyricAttachment?
        if let inlineLRC, !inlineLRC.isEmpty, (try? Lyrics.parse(inlineLRC)) != nil {
            lyricAttachment = LyricAttachment(lrc: inlineLRC, sourceURL: sourceURLForMeta.absoluteString)
        } else if let lrcURLString, let lrcURL = URL(string: lrcURLString), isAllowedHTTP(lrcURL) {
            var req = URLRequest(url: lrcURL)
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let (lrcData, lrcResp) = try? await session.data(for: req),
               let http = lrcResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let text = String(data: lrcData, encoding: .utf8),
               (try? Lyrics.parse(text)) != nil {
                lyricAttachment = LyricAttachment(lrc: text, sourceURL: lrcURL.absoluteString)
            }
        }
        if lyricAttachment == nil {
            let cleanArtist = LyricMatcher.searchArtist(artist)
            if let results = try? await LyricSearchClient.shared.search(title: title, artist: cleanArtist) {
                if let dur = durationSec,
                   let best = LyricMatcher.best(results, title: title, artist: artist, duration: dur),
                   let lrc = best.timedLRC {
                    lyricAttachment = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(best.id)")
                } else if let first = results.first(where: { $0.timedLRC != nil }), let lrc = first.timedLRC {
                    lyricAttachment = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(first.id)")
                }
            }
        }

        var song = try LibraryImporter.add(
            file: localAudio,
            title: title,
            artist: artist,
            sourceURL: sourceURLForMeta,
            root: libraryRoot,
            attachment: lyricAttachment,
            lyricStatus: lyricAttachment == nil ? "未找到匹配的同步歌词" : "已导入同步歌词",
            markAsAccompaniment: false
        )
        if let localVideo {
            song = (try? LibraryImporter.attachVideo(localVideo, to: song.id, root: libraryRoot).song) ?? song
        }
        let downloadedCover = await coverTask.value
        let needCover = (song.artwork == nil || song.artwork?.isEmpty == true) && downloadedCover != nil
        let needAlbum = (song.album == nil || song.album?.isEmpty == true) && album != nil
        if needCover || needAlbum {
            song = LibraryImporter.applyScrapedMetadata(
                songID: song.id,
                album: needAlbum ? album : nil,
                artworkData: needCover ? downloadedCover : nil,
                root: libraryRoot
            ) ?? song
        }
        return song
    }

    // MARK: - Local CLI Search Plugin Runner

    private func runLocalCLI(
        executablePath: String,
        arguments: [String],
        stdinJSON: [String: Any],
        secret: String,
        outputDir: String?
    ) async throws -> [String: Any]? {
        let exe = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !exe.isEmpty, FileManager.default.isExecutableFile(atPath: exe) else {
            throw AppFailure(message: "找不到可执行的本地搜歌插件：\(exe.isEmpty ? "路径为空" : exe)（请确认文件存在并有 chmod +x 权限）。")
        }
        let payload = try? JSONSerialization.data(withJSONObject: stdinJSON)
        let (outData, errText, exitCode) = try await Task.detached(priority: .userInitiated) { () -> (Data, String, Int32) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: exe)
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            let extraPaths = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
            let pathParts = existingPath.split(separator: ":").map(String.init)
            env["PATH"] = (extraPaths.filter { !pathParts.contains($0) } + pathParts).joined(separator: ":")
            if !secret.isEmpty { env["KTAKE_PLUGIN_SECRET"] = secret }
            if let outputDir { env["KTAKE_OUTPUT_DIR"] = outputDir }
            proc.environment = env

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            try proc.run()
            if let payload {
                try? inPipe.fileHandleForWriting.write(contentsOf: payload)
                try? inPipe.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
            }
            try? inPipe.fileHandleForWriting.close()

            let ioGroup = DispatchGroup()
            let ioLock = NSLock()
            var outBuf = Data()
            var errBuf = Data()
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); outBuf = d; ioLock.unlock()
                ioGroup.leave()
            }
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); errBuf = d; ioLock.unlock()
                ioGroup.leave()
            }

            let deadline = Date().addingTimeInterval(60)
            while proc.isRunning && Date() < deadline {
                if Task.isCancelled {
                    proc.terminate()
                    throw CancellationError()
                }
                Thread.sleep(forTimeInterval: 0.06)
            }
            if proc.isRunning {
                proc.terminate()
                throw AppFailure(message: "本地搜歌插件执行超时（> 60 秒）。")
            }
            proc.waitUntilExit()
            _ = ioGroup.wait(timeout: .now() + 2.0)
            ioLock.lock()
            let out = outBuf
            let err = String(data: errBuf, encoding: .utf8) ?? ""
            ioLock.unlock()
            return (out, err, proc.terminationStatus)
        }.value

        guard exitCode == 0 else {
            let tail = errText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(180)
            throw AppFailure(message: "本地搜歌插件退出异常（code \(exitCode)）\(tail.isEmpty ? "" : "：\(tail)")")
        }
        guard let text = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        if let direct = try? parseJSONObject(outData) {
            return direct
        }
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.hasPrefix("{"), let d = trimmedLine.data(using: .utf8),
               let obj = try? parseJSONObject(d) {
                return obj
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func downloadFile(
        from url: URL,
        to destination: URL,
        config: MediaSourceConfig,
        extraHeaders: [String: String]
    ) async throws {
        var req = URLRequest(url: url)
        if let base = config.normalizedBaseURL,
           base.host?.lowercased() == url.host?.lowercased(),
           base.scheme?.lowercased() == url.scheme?.lowercased() {
            applyAuth(&req, config: config)
        }
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (tmpURL, response) = try await session.download(for: req)
        try checkHTTP(response)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tmpURL, to: destination)
    }

    private func applyAuth(_ request: inout URLRequest, config: MediaSourceConfig) {
        switch config.kind {
        case .webdav:
            applyBasicAuth(&request, username: config.username, secret: config.secret)
        case .customHTTP:
            applyBearer(&request, secret: config.secret)
        case .subsonic, .localCLI, .localWeb, .jsWeb:
            break
        }
    }

    private func applyBasicAuth(_ request: inout URLRequest, username: String, secret: String) {
        guard !username.isEmpty || !secret.isEmpty else { return }
        let token = Data("\(username):\(secret)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
    }

    private func applyBearer(_ request: inout URLRequest, secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
    }

    private func subsonicURL(
        base: URL,
        endpoint: String,
        config: MediaSourceConfig,
        extra: [URLQueryItem]
    ) throws -> URL {
        let salt = String(UUID().uuidString.prefix(10)).lowercased()
        let token = md5Hex(config.secret + salt)
        var comps = URLComponents(url: base.appendingPathComponent("rest/\(endpoint)"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "u", value: config.username),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "KTake"),
            URLQueryItem(name: "f", value: "json")
        ]
        items.append(contentsOf: extra)
        comps?.queryItems = items
        guard let url = comps?.url else { throw AppFailure(message: "无法构造 Subsonic 请求地址。") }
        return url
    }

    private func md5Hex(_ input: String) -> String {
        Insecure.MD5.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func checkHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppFailure(message: "未收到有效的 HTTP 响应。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppFailure(message: "服务器返回错误（HTTP \(http.statusCode)）。")
        }
    }

    private func parseJSONObject(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "服务器返回的不是有效 JSON。")
        }
        return obj
    }

    private func isAllowedHTTP(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func sanitizedExtension(_ raw: String, fallback: String) -> String {
        let cleaned = raw.lowercased().filter { $0.isLetter || $0.isNumber }
        return cleaned.isEmpty ? fallback : cleaned
    }

    private func webDAVTargetURL(base: URL, path: String) -> URL {
        let cleaned = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleaned.isEmpty { return base }
        var url = base
        for component in cleaned.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    private func resolveHref(_ href: String, against target: URL) -> URL? {
        if let abs = URL(string: href), abs.scheme != nil { return abs }
        var comps = URLComponents()
        comps.scheme = target.scheme
        comps.host = target.host
        comps.port = target.port
        guard let root = comps.url else { return nil }
        return URL(string: href, relativeTo: root)?.absoluteURL
    }

    private func normalizedSlashPath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        let trimmed = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/\(trimmed)"
    }

    private func relativePath(of itemURL: URL, base: URL) -> String {
        let basePath = normalizedSlashPath(base.path)
        let itemPath = normalizedSlashPath(itemURL.path)
        if basePath != "/" && itemPath.hasPrefix(basePath) {
            let suffix = String(itemPath.dropFirst(basePath.count))
            return suffix.isEmpty ? "/" : suffix
        }
        return itemPath
    }

    private func splitArtistAndTitle(_ stem: String) -> (artist: String, title: String) {
        for sep in [" - ", " — ", " – "] {
            let parts = stem.components(separatedBy: sep)
            if parts.count >= 2 {
                let left = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let right = parts.dropFirst().joined(separator: sep).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    return (left, right)
                }
            }
        }
        return ("未知歌手", stem)
    }
}

// MARK: - Minimal DAV PROPFIND XML Parser

private final class WebDAVXMLParser: NSObject, XMLParserDelegate {
    struct Entry {
        var href: String = ""
        var displayName: String = ""
        var isDirectory: Bool = false
    }

    private var entries: [Entry] = []
    private var current: Entry?
    private var elementName: String = ""
    private var buffer: String = ""

    static func parse(data: Data) -> [Entry] {
        let delegate = WebDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.entries
    }

    private func localName(_ raw: String) -> String {
        raw.split(separator: ":").last.map(String.init)?.lowercased() ?? raw.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(name)
        elementName = local
        buffer = ""
        if local == "response" {
            current = Entry()
        } else if local == "collection" {
            current?.isDirectory = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(name)
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "href":
            if current?.href.isEmpty == true { current?.href = text }
        case "displayname":
            if current?.displayName.isEmpty == true { current?.displayName = text }
        case "response":
            if let entry = current, !entry.href.isEmpty {
                entries.append(entry)
            }
            current = nil
        default:
            break
        }
        buffer = ""
        elementName = ""
    }
}
