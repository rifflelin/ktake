import AVFoundation
import Foundation

enum MusicDLInspectStatus: Equatable, Sendable {
    case pending
    case checking
    case valid
    case switching
    case invalid
}

struct MusicDLInspectResult: Equatable, Sendable {
    let valid: Bool
    let retryable: Bool
    let reason: String
    let size: String
    let bitrate: String
    let previewOnly: Bool
    let retryAfterMs: Int
}

struct MusicDLSearchItem: Identifiable, Equatable, Sendable {
    let slotId: String
    var trackId: String
    var source: String
    var title: String
    var artist: String
    var album: String
    var durationSec: Double
    var coverURL: String
    var bitrateLabel: String
    var sizeLabel: String
    var extra: String
    var inspectStatus: MusicDLInspectStatus
    var replacedFromSource: String?
    var previewOnly: Bool
    var invalidReason: String?

    init(
        slotId: String = UUID().uuidString,
        trackId: String,
        source: String,
        title: String,
        artist: String,
        album: String,
        durationSec: Double,
        coverURL: String,
        bitrateLabel: String,
        sizeLabel: String = "",
        extra: String,
        inspectStatus: MusicDLInspectStatus = .pending,
        replacedFromSource: String? = nil,
        previewOnly: Bool = false,
        invalidReason: String? = nil
    ) {
        self.slotId = slotId
        self.trackId = trackId
        self.source = source
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSec = durationSec
        self.coverURL = coverURL
        self.bitrateLabel = bitrateLabel
        self.sizeLabel = sizeLabel
        self.extra = extra
        self.inspectStatus = inspectStatus
        self.replacedFromSource = replacedFromSource
        self.previewOnly = previewOnly
        self.invalidReason = invalidReason
    }

    var id: String { slotId }
    var trackKey: String { "\(source)::\(trackId)" }

    func replacing(with replacement: MusicDLSearchItem) -> MusicDLSearchItem {
        MusicDLSearchItem(
            slotId: slotId,
            trackId: replacement.trackId,
            source: replacement.source,
            title: replacement.title.isEmpty ? title : replacement.title,
            artist: replacement.artist.isEmpty ? artist : replacement.artist,
            album: replacement.album.isEmpty ? album : replacement.album,
            durationSec: replacement.durationSec > 0 ? replacement.durationSec : durationSec,
            coverURL: replacement.coverURL.isEmpty ? coverURL : replacement.coverURL,
            bitrateLabel: replacement.bitrateLabel,
            sizeLabel: replacement.sizeLabel,
            extra: replacement.extra,
            inspectStatus: .valid,
            replacedFromSource: replacedFromSource ?? source,
            previewOnly: false,
            invalidReason: nil
        )
    }

    func toMusicDLTrack() -> MusicDLTrack? {
        MusicDLTrack(fields: [
            "id": trackId,
            "source": source,
            "title": title,
            "artist": artist,
            "album": album,
            "duration": durationSec > 0 ? String(Int(durationSec)) : "",
            "extra": extra
        ])
    }
}

struct MusicDLSourceOption: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let sources: [String]

    static let presets: [MusicDLSourceOption] = [
        MusicDLSourceOption(id: "all", label: "全部聚合", sources: ["netease", "qq", "kugou", "kuwo", "migu", "qianqian", "soda", "apple"]),
        MusicDLSourceOption(id: "netease", label: "网易云", sources: ["netease"]),
        MusicDLSourceOption(id: "qq", label: "QQ音乐", sources: ["qq"]),
        MusicDLSourceOption(id: "kuwo", label: "酷我", sources: ["kuwo"]),
        MusicDLSourceOption(id: "kugou", label: "酷狗", sources: ["kugou"]),
        MusicDLSourceOption(id: "migu", label: "咪咕", sources: ["migu"]),
        MusicDLSourceOption(id: "soda", label: "汽水", sources: ["soda"]),
        MusicDLSourceOption(id: "bilibili", label: "B站", sources: ["bilibili"])
    ]

    static func displayName(for source: String) -> String {
        switch source.lowercased() {
        case "netease": return "网易云"
        case "qq": return "QQ音乐"
        case "kuwo": return "酷我"
        case "kugou": return "酷狗"
        case "migu": return "咪咕"
        case "soda": return "汽水"
        case "qianqian": return "千千"
        case "bilibili": return "B站"
        case "apple": return "Apple"
        case "spotify": return "Spotify"
        case "local", "local-file": return "本地"
        default: return source.isEmpty ? "未知" : source
        }
    }
}

struct MusicDLTrack: Sendable {
    let id: String
    let source: String
    let title: String
    let artist: String
    let album: String
    let duration: Double?
    let extra: String?
    let metadata: [String: String]
    let originalURL: URL?

    init?(fields: [String: String]) {
        func field(_ key: String, limit: Int = 300) -> String {
            String((fields[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        }
        id = field("id", limit: 512)
        source = field("source", limit: 40)
        title = field("title")
        let performer = field("artist")
        artist = performer.isEmpty ? "未知歌手" : performer
        album = field("album")
        duration = Double(field("duration")).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        guard !id.isEmpty, id == fields["id"], !source.isEmpty, source == fields["source"], !title.isEmpty,
              source.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        if let value = fields["extra"], !value.isEmpty && value != "null" {
            guard value.utf8.count <= 16_384,
                  let object = (try? JSONSerialization.jsonObject(with: Data(value.utf8))) as? [String: Any] else { return nil }
            metadata = object.compactMapValues { $0 as? String }
            extra = value
        } else {
            metadata = [:]
            extra = nil
        }
        originalURL = fields["link"].flatMap { value in
            guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()),
                  url.host != nil, url.user == nil, url.password == nil else { return nil }
            return url
        }
    }

    var query: [URLQueryItem] {
        Self.query(id: id, source: source, title: title, artist: artist, album: album, duration: duration, extra: extra)
    }

    static func query(id: String, source: String, title: String, artist: String, album: String,
                      duration: Double?, extra: String?) -> [URLQueryItem] {
        var values = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "source", value: source),
                      URLQueryItem(name: "name", value: title), URLQueryItem(name: "artist", value: artist),
                      URLQueryItem(name: "album", value: album)]
        if let extra { values.append(URLQueryItem(name: "extra", value: extra)) }
        if let duration { values.append(URLQueryItem(name: "duration", value: String(Int(min(duration, 1_000_000))))) }
        return values
    }
}

actor MusicDLImporter {
    private let service: MusicDLService
    private let testBaseURL: URL?
    nonisolated let downloadLocation: MusicDLDownloadLocation
    private let testFolder: URL?
    private let libraryRoot: URL
    private let session: URLSession
    private let lyricClient: LyricSearchClient

    init(baseURL: URL? = nil, folder: URL? = nil,
         libraryRoot: URL = SongLibrary.userRoot, lyricClient: LyricSearchClient = .shared,
         serviceDirectory: URL? = nil) {
        let directory = serviceDirectory ?? libraryRoot.deletingLastPathComponent().appendingPathComponent("MusicDL", isDirectory: true)
        self.service = MusicDLService(directory: directory)
        self.testBaseURL = baseURL
        self.downloadLocation = MusicDLDownloadLocation(serviceDirectory: directory)
        self.testFolder = folder
        self.libraryRoot = libraryRoot
        self.lyricClient = lyricClient
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration)
    }

    func serviceURL() async throws -> URL {
        if let testBaseURL { return testBaseURL }
        return try await service.baseURL()
    }

    func stopService() async { await service.stop() }

    func previewStreamURL(for item: MusicDLSearchItem) async throws -> URL {
        let q = MusicDLTrack.query(
            id: item.trackId,
            source: item.source,
            title: item.title,
            artist: item.artist,
            album: item.album,
            duration: item.durationSec > 0 ? item.durationSec : nil,
            extra: (!item.extra.isEmpty && item.extra != "null") ? item.extra : nil
        )
        return try await endpoint("download", query: q + [URLQueryItem(name: "stream", value: "1")])
    }

    func search(query: String, sources: [String]) async throws -> [MusicDLSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let base = try await serviceURL()
        var queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "type", value: "song")
        ]
        for src in sources where !src.isEmpty && src.lowercased() != "fivesing" {
            queryItems.append(URLQueryItem(name: "sources", value: src))
        }
        let url = try await endpoint("search", query: queryItems)
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AppFailure(message: "搜歌请求失败（HTTP \(code)）")
        }
        guard let html = String(data: data, encoding: .utf8) else { return [] }
        return Self.parseSongCards(from: html, baseURL: base.absoluteString)
    }

    func inspectTrack(_ item: MusicDLSearchItem) async -> MusicDLInspectResult {
        var queryItems = [
            URLQueryItem(name: "id", value: item.trackId),
            URLQueryItem(name: "source", value: item.source)
        ]
        if item.durationSec > 0 {
            queryItems.append(URLQueryItem(name: "duration", value: String(Int(item.durationSec.rounded()))))
        }
        if !item.extra.isEmpty && item.extra != "null" {
            queryItems.append(URLQueryItem(name: "extra", value: item.extra))
        }
        guard let url = try? await endpoint("inspect", query: queryItems) else {
            return MusicDLInspectResult(valid: false, retryable: true, reason: "service_unavailable", size: "", bitrate: "", previewOnly: false, retryAfterMs: 1200)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return MusicDLInspectResult(valid: false, retryable: true, reason: "network", size: "", bitrate: "", previewOnly: false, retryAfterMs: 1200)
            }
            if http.statusCode == 404 {
                return MusicDLInspectResult(valid: false, retryable: false, reason: "not_found", size: "", bitrate: "", previewOnly: false, retryAfterMs: 0)
            }
            guard (200..<300).contains(http.statusCode),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return MusicDLInspectResult(valid: false, retryable: true, reason: "http_\(http.statusCode)", size: "", bitrate: "", previewOnly: false, retryAfterMs: 1200)
            }
            let valid = (json["valid"] as? Bool) ?? false
            let retryable = (json["retryable"] as? Bool) ?? false
            let reason = (json["reason"] as? String) ?? ""
            let size = ((json["size"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawBitrate = ((json["bitrate"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let previewOnly = (json["preview_only"] as? Bool) ?? false
            let retryAfterMs = (json["retry_after_ms"] as? Int) ?? 1200
            return MusicDLInspectResult(
                valid: valid,
                retryable: retryable,
                reason: reason,
                size: size,
                bitrate: Self.formatInspectBitrate(rawBitrate),
                previewOnly: previewOnly,
                retryAfterMs: retryAfterMs
            )
        } catch is CancellationError {
            return MusicDLInspectResult(valid: false, retryable: true, reason: "cancelled", size: "", bitrate: "", previewOnly: false, retryAfterMs: 0)
        } catch {
            return MusicDLInspectResult(valid: false, retryable: true, reason: "timeout", size: "", bitrate: "", previewOnly: false, retryAfterMs: 1200)
        }
    }

    func switchSource(for item: MusicDLSearchItem) async -> MusicDLSearchItem? {
        guard let base = try? await serviceURL() else { return nil }
        var queryItems = [
            URLQueryItem(name: "name", value: item.title),
            URLQueryItem(name: "artist", value: item.artist),
            URLQueryItem(name: "source", value: item.source)
        ]
        if item.durationSec > 0 {
            queryItems.append(URLQueryItem(name: "duration", value: String(Int(item.durationSec.rounded()))))
        }
        guard let url = try? await endpoint("switch_source", query: queryItems) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 22
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return Self.parseSwitchSourceJSON(data, baseURL: base.absoluteString)
        } catch {
            return nil
        }
    }

    static func parseSwitchSourceJSON(_ data: Data, baseURL: String) -> MusicDLSearchItem? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let trackId = stringValue(json["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = stringValue(json["source"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackId.isEmpty, !source.isEmpty, source.lowercased() != "fivesing" else { return nil }
        let title = stringValue(json["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = stringValue(json["artist"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let album = stringValue(json["album"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let duration: Double
        if let d = json["duration"] as? Double {
            duration = d
        } else if let i = json["duration"] as? Int {
            duration = Double(i)
        } else if let s = json["duration"] as? String, let parsed = Double(s) {
            duration = parsed
        } else {
            duration = 0
        }
        let rawCover = stringValue(json["cover"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let coverURL = resolveCoverURL(rawCover: rawCover, baseURL: baseURL)
        let extra = stringifyExtra(json["extra"])
        return MusicDLSearchItem(
            trackId: trackId,
            source: source,
            title: title.isEmpty ? "未知歌曲" : title,
            artist: artist.isEmpty ? "未知歌手" : artist,
            album: album,
            durationSec: duration.isFinite ? max(0, duration) : 0,
            coverURL: coverURL,
            bitrateLabel: "",
            sizeLabel: "",
            extra: extra,
            inspectStatus: .valid
        )
    }

    private static func stringValue(_ raw: Any?) -> String {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return ""
    }

    static func stringifyExtra(_ raw: Any?) -> String {
        guard let raw, !(raw is NSNull) else { return "" }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "null" ? "" : trimmed
        }
        if let dict = raw as? [String: Any], !dict.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: dict),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return ""
    }

    static func formatInspectBitrate(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "0", trimmed != "<no value>" else { return "" }
        let lower = trimmed.lowercased()
        if lower.contains("flac") || lower.contains("无损") { return "FLAC" }
        let digits = trimmed.prefix(while: { $0.isNumber })
        if let num = Int(digits), num > 0 {
            if num >= 700 { return "FLAC" }
            return "\(num)k"
        }
        return trimmed.uppercased()
    }

    static func parseSongCards(from html: String, baseURL: String) -> [MusicDLSearchItem] {
        guard let tagRegex = try? NSRegularExpression(
            pattern: #"<li\b[^>]*class="[^"]*\bsong-card\b[^"]*"[^>]*>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
        let attrRegex = try? NSRegularExpression(
            pattern: #"(data-[a-z0-9-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return []
        }

        let nsHTML = html as NSString
        let matches = tagRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var results: [MusicDLSearchItem] = []
        var seen = Set<String>()

        for match in matches {
            let tag = nsHTML.substring(with: match.range)
            let nsTag = tag as NSString
            var attrs: [String: String] = [:]
            for am in attrRegex.matches(in: tag, range: NSRange(location: 0, length: nsTag.length)) {
                let key = nsTag.substring(with: am.range(at: 1)).lowercased()
                let rawVal: String
                if am.range(at: 2).location != NSNotFound {
                    rawVal = nsTag.substring(with: am.range(at: 2))
                } else if am.range(at: 3).location != NSNotFound {
                    rawVal = nsTag.substring(with: am.range(at: 3))
                } else {
                    rawVal = ""
                }
                attrs[key] = decodeHTMLEntities(rawVal)
            }

            let trackId = attrs["data-id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let source = attrs["data-source"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trackId.isEmpty, !source.isEmpty, source.lowercased() != "fivesing" else { continue }
            let uid = "\(source)::\(trackId)"
            guard seen.insert(uid).inserted else { continue }

            let title = (attrs["data-name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (attrs["data-artist"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let album = (attrs["data-album"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let duration = Double(attrs["data-duration"] ?? "") ?? 0
            let rawCover = (attrs["data-cover"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let coverURL = resolveCoverURL(rawCover: rawCover, baseURL: baseURL)
            let bitrate = formatBitrateLabel(attrs["data-sort-bitrate"] ?? "")
            let extra = attrs["data-extra"] ?? ""

            results.append(MusicDLSearchItem(
                trackId: trackId,
                source: source,
                title: title.isEmpty ? "未知歌曲" : title,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: album,
                durationSec: duration.isFinite ? max(0, duration) : 0,
                coverURL: coverURL,
                bitrateLabel: bitrate,
                extra: extra
            ))
        }
        return results
    }

    static func resolveCoverURL(rawCover: String, baseURL: String) -> String {
        guard !rawCover.isEmpty else { return "" }
        if rawCover.hasPrefix("http://127.0.0.1") { return rawCover }
        if rawCover.hasPrefix("/") {
            if let base = URL(string: baseURL), let scheme = base.scheme, let host = base.host {
                let portPart = base.port.map { ":\($0)" } ?? ""
                return "\(scheme)://\(host)\(portPart)\(rawCover)"
            }
            return rawCover
        }
        if rawCover.hasPrefix("http://") || rawCover.hasPrefix("https://") {
            if let root = URL(string: baseURL),
               var comps = URLComponents(url: root.appendingPathComponent("cover_proxy"), resolvingAgainstBaseURL: false) {
                comps.queryItems = [URLQueryItem(name: "url", value: rawCover)]
                if let proxied = comps.url?.absoluteString { return proxied }
            }
            return rawCover
        }
        return ""
    }

    static func formatBitrateLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "0", trimmed != "<no value>" else { return "" }
        if let num = Int(trimmed) {
            if num >= 700 { return "FLAC" }
            if num > 0 { return "\(num)k" }
            return ""
        }
        return trimmed.uppercased()
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        return input
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    func setDownloadDirectory(_ folder: URL?) throws -> URL? {
        try downloadLocation.setCustomDirectory(folder)
    }

    private var downloadDirectory: URL {
        testFolder ?? downloadLocation.customDirectory ?? downloadLocation.defaultDirectory
    }

    func add(_ track: MusicDLTrack) async throws -> (song: LibrarySong, alreadyExisted: Bool) {
        try Task.checkCancellation()
        let folder = downloadDirectory
        let origin = track.originalURL ?? Self.attribution(id: track.id, source: track.source, kind: "track")
        let local: URL?
        let path: String?
        if track.source == "local" || track.source == "local-file" {
            let base64 = track.id.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            let padded = base64.padding(toLength: (base64.count + 3) / 4 * 4, withPad: "=", startingAt: 0)
            let decoded = Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .utf8) }
            path = track.metadata["rel_path"] ?? decoded
            local = path.flatMap { localFile(at: $0, in: folder) }
            guard local != nil else { throw AppFailure(message: "当前下载目录中找不到这首歌，请检查外置硬盘或重新加载列表。") }
        } else {
            local = nil
            path = nil
        }

        let files = FileManager.default
        var tempAudioURL: URL? = nil
        var downloadedAudio: (url: URL, ext: String)? = nil
        var seconds: Double? = nil
        var audioHash: String? = nil
        defer {
            if let tempAudioURL { try? files.removeItem(at: tempAudioURL) }
        }

        if let local {
            seconds = Self.audioDuration(local) ?? track.duration
            audioHash = LibrarySong.sha256Hex(of: local)
        } else {
            // Download actual audio bytes right away so we can deduplicate accurately by SHA-256
            // (allowing different bitrates/versions of the same song even from the same platform).
            let url = try await endpoint("download", query: track.query + [URLQueryItem(name: "stream", value: "1")])
            let (temporary, response) = try await session.download(from: url)
            defer { try? files.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
                  let suffix = AudioContainerSniffer.sniffExtension(at: temporary) ?? Self.audioExtension(response) else {
                throw AppFailure(message: "该来源暂时无法下载可播放音频，请换一个来源或版本。")
            }
            let staging = files.temporaryDirectory.appendingPathComponent("ktake-musicdl-\(UUID().uuidString).\(suffix)")
            try files.moveItem(at: temporary, to: staging)
            tempAudioURL = staging
            guard let dur = Self.audioDuration(staging) else {
                throw AppFailure(message: "该来源没有可用的音轨。")
            }
            if let expected = track.duration, expected > 75, dur <= 60, expected - dur > 20 {
                throw AppFailure(message: "该来源只提供试听片段，请选择其他来源。")
            }
            seconds = dur
            audioHash = LibrarySong.sha256Hex(of: staging)
            downloadedAudio = (staging, suffix)
        }

        // Fast-path hash deduplication; if the existing song is missing lyrics, automatically fill them in.
        if let audioHash,
           let existing = try LibraryImporter.existingSong(matchingAudioSha256: audioHash, root: libraryRoot) {
            if existing.lyrics == nil {
                var fetchedLyrics: LyricAttachment?
                if let source = await sourceLyric(for: track), LyricMatcher.usable(source.lrc, duration: seconds ?? .infinity) {
                    fetchedLyrics = source
                }
                if fetchedLyrics == nil, let seconds {
                    fetchedLyrics = try? await lyricClient.find(title: track.title, artist: track.artist, duration: seconds)
                }
                if let fetchedLyrics,
                   let updated = LibraryImporter.attachMissingLyrics(fetchedLyrics, to: existing.id, root: libraryRoot) {
                    return (updated, true)
                }
            }
            return (existing, true)
        }

        // Keep stable media identifiers only. The web page may also carry short-lived URLs or credentials.
        let identifierKeys: Set<String> = ["album_id", "media_mid", "mid", "songmid", "hash", "cid", "bvid", "aid", "audio_id", "isrc"]
        let reference = MusicDLReference(id: track.id, source: track.source, album: track.album,
                                         identifiers: track.metadata.filter { identifierKeys.contains($0.key) }, localPath: path,
                                         localDirectory: path != nil && folder != downloadLocation.defaultDirectory ? folder.path : nil)
        var lyrics: LyricAttachment?
        if let local {
            let sidecar = local.deletingPathExtension().appendingPathExtension("lrc")
            if let data = try? Data(contentsOf: sidecar), data.count <= 512_000,
               let lrc = String(data: data, encoding: .utf8), LyricMatcher.usable(lrc, duration: seconds ?? .infinity) {
                lyrics = LyricAttachment(lrc: lrc, sourceURL: sidecar.absoluteString)
            }
        }
        if lyrics == nil, let source = await sourceLyric(for: track), LyricMatcher.usable(source.lrc, duration: seconds ?? .infinity) {
            lyrics = source
        }
        if lyrics == nil, let seconds {
            lyrics = try? await lyricClient.find(title: track.title, artist: track.artist, duration: seconds)
        }
        try Task.checkCancellation()
        return try LibraryImporter.addMusicDL(
            reference: reference,
            origin: origin,
            title: track.title,
            artist: track.artist,
            duration: seconds,
            attachment: lyrics,
            downloadedAudio: downloadedAudio,
            audioSha256: audioHash,
            root: libraryRoot
        )
    }

    private func sourceLyric(for track: MusicDLTrack) async -> LyricAttachment? {
        guard let url = try? await endpoint("lyric", query: track.query + [URLQueryItem(name: "format", value: "lrc")]),
              let (data, response) = try? await session.data(from: url),
              let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              data.count <= 512_000, let lrc = String(data: data, encoding: .utf8) else { return nil }
        // Preserve source attribution without storing provider tokens that may be in extra.
        return LyricAttachment(lrc: lrc, sourceURL: Self.attribution(id: track.id, source: track.source, kind: "lyric").absoluteString)
    }

    nonisolated func availableAudio(for song: LibrarySong, library: SongLibrary) -> URL? {
        guard let reference = song.musicDL else {
            return (try? library.url(song.accompaniment)).map { AudioContainerSniffer.openableURL(for: $0) }
        }
        let folder = reference.localDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? testFolder ?? downloadLocation.defaultDirectory
        if let local = reference.localPath.flatMap({ localFile(at: $0, in: folder) }) {
            return AudioContainerSniffer.openableURL(for: local)
        }
        if let folder = playbackFolder(for: song, library: library),
           let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
           let cached = entries.first(where: {
               $0.deletingPathExtension().lastPathComponent == "Playback"
                   && Self.audioExtensions.contains($0.pathExtension.lowercased()) && Self.isRegularFile($0)
           }) { return AudioContainerSniffer.openableURL(for: cached) }
        // Older entries can carry the absolute URL of an LRC saved next to the audio.
        if let path = reference.localPath, let source = song.lyricsSourceURL,
           let sidecar = URL(string: source), sidecar.isFileURL, sidecar.pathExtension.lowercased() == "lrc" {
            let filename = URL(fileURLWithPath: path).lastPathComponent
            let audio = sidecar.deletingLastPathComponent().appendingPathComponent(filename)
            if Self.audioExtensions.contains(audio.pathExtension.lowercased()),
               audio.deletingPathExtension() == sidecar.deletingPathExtension(), Self.isRegularFile(audio) {
                return AudioContainerSniffer.openableURL(for: audio)
            }
        }
        return nil
    }

    func prepareAudio(for song: LibrarySong, library: SongLibrary) async throws -> URL {
        if let file = availableAudio(for: song, library: library) { return file }
        guard let reference = song.musicDL, !reference.isLocal,
              let cache = playbackFolder(for: song, library: library) else {
            throw AppFailure(message: "找不到原音频。若这首歌来自旧版 music-dl 的本地下载，请在曲库重新导入原文件。")
        }
        if let local = await matchingLocalFile(title: song.title, artist: song.artist, duration: song.duration, in: downloadDirectory) {
            return local
        }
        if let file = availableAudio(for: song, library: library) { return file }
        try Task.checkCancellation()
        let extra = reference.identifiers.isEmpty ? nil : try String(data: JSONEncoder().encode(reference.identifiers), encoding: .utf8)
        let query = MusicDLTrack.query(id: reference.id, source: reference.source, title: song.title, artist: song.artist,
                                       album: reference.album, duration: song.duration, extra: extra)
        // This is the service's playback route. It does not enqueue or save a music-dl download.
        let url = try await endpoint("download", query: query + [URLQueryItem(name: "stream", value: "1")])
        let (temporary, response) = try await session.download(from: url)
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let suffix = AudioContainerSniffer.sniffExtension(at: temporary) ?? Self.audioExtension(response) else {
            throw AppFailure(message: "该来源暂时无法播放，请稍后重试或换一个来源。")
        }
        if let file = availableAudio(for: song, library: library) { return file }
        let staging = cache.appendingPathComponent(".playback-\(UUID().uuidString)").appendingPathExtension(suffix)
        defer { try? files.removeItem(at: staging) }
        try files.moveItem(at: temporary, to: staging)
        guard let seconds = Self.audioDuration(staging) else { throw AppFailure(message: "该来源没有可用的音轨。") }
        if let expected = song.duration, expected > 75, seconds <= 60, expected - seconds > 20 {
            throw AppFailure(message: "该来源只提供试听片段，请选择其他来源。")
        }
        try Task.checkCancellation()
        let destination = cache.appendingPathComponent("Playback").appendingPathExtension(suffix)
        try files.moveItem(at: staging, to: destination)
        if let hash = LibrarySong.sha256Hex(of: destination) {
            LibraryImporter.recordAudioSha256(hash, for: song.id, root: library.root)
        }
        return destination
    }

    private nonisolated func playbackFolder(for song: LibrarySong, library: SongLibrary) -> URL? {
        let relative = "Songs/\(song.id)"
        guard song.id.hasPrefix("musicdl-"), UUID(uuidString: String(song.id.dropFirst(8))) != nil,
              song.accompaniment == relative + "/Playback", let cache = try? library.url(relative),
              cache.path == library.root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(relative).path else {
            return nil
        }
        return cache
    }

    private nonisolated func localFile(at relative: String, in folder: URL) -> URL? {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let url = root.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(Self.directoryPrefix(root)), Self.audioExtensions.contains(url.pathExtension.lowercased()),
              Self.isRegularFile(url) else { return nil }
        return url
    }

    private static func directoryPrefix(_ folder: URL) -> String {
        folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
    }

    private struct IndexedTracks: Decodable {
        struct Track: Decodable {
            let name: String
            let artist: String
            let rel_path: String
        }
        let tracks: [Track]
    }

    private func matchingLocalFile(title: String, artist: String, duration: Double?, in folder: URL) async -> URL? {
        guard !LyricMatcher.searchArtist(artist).isEmpty else { return nil }
        func key(_ value: String) -> String {
            value.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        }
        let names = Set(["\(artist) - \(title)", "\(title) - \(artist)"].map { key(LibraryImporter.safeFilename($0)) })
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.path),
              let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var matches: [(URL, Double, Int)] = []
        func addMatch(_ relative: String) {
            guard let url = localFile(at: relative, in: root), let seconds = Self.audioDuration(url) else { return }
            let difference = duration.map { abs(seconds - $0) } ?? 0
            if difference <= 5 {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                matches.append((url, difference, size))
            }
        }
        while let entry = entries.nextObject() as? URL {
            if Task.isCancelled { return nil }
            if Self.audioExtensions.contains(entry.pathExtension.lowercased()),
               names.contains(key(entry.deletingPathExtension().lastPathComponent)) {
                addMatch(String(entry.path.dropFirst(Self.directoryPrefix(root).count)))
            }
        }
        if matches.isEmpty, let url = try? await endpoint("local_music", query: []) {
            // The service's index also recognizes tracks with a custom filename or subfolder.
            let request = URLRequest(url: url, timeoutInterval: 5)
            if let (data, response) = try? await session.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               downloadDirectory == folder, let index = try? JSONDecoder().decode(IndexedTracks.self, from: data) {
                let titleKey = key(title), artistKey = key(artist)
                for track in index.tracks where key(track.name) == titleKey && key(track.artist) == artistKey {
                    addMatch(track.rel_path)
                }
            }
        }
        return matches.sorted { ($0.1, -$0.2, $0.0.path) < ($1.1, -$1.2, $1.0.path) }.first?.0
    }

    private static func audioDuration(_ url: URL) -> Double? {
        let openURL = AudioContainerSniffer.openableURL(for: url)
        guard let audio = try? AVAudioFile(forReading: openURL), audio.processingFormat.sampleRate > 0 else { return nil }
        let seconds = Double(audio.length) / audio.processingFormat.sampleRate
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
            .map { $0.isRegularFile == true && $0.isSymbolicLink != true } ?? false
    }

    private func endpoint(_ name: String, query: [URLQueryItem]) async throws -> URL {
        let baseURL = try await serviceURL()
        var url = URLComponents(url: baseURL.appendingPathComponent(name), resolvingAgainstBaseURL: false)!
        url.queryItems = query
        return url.url!
    }

    private static func attribution(id: String, source: String, kind: String) -> URL {
        var url = URLComponents()
        url.scheme = "music-dl"
        url.host = kind
        url.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "source", value: source)]
        return url.url!
    }

    private static let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "wav", "aac", "aif", "aiff", "caf", "ogg", "opus", "alac", "wma"]

    private static func audioExtension(_ response: URLResponse) -> String? {
        let ext = ((response.suggestedFilename ?? "") as NSString).pathExtension.lowercased()
        if audioExtensions.contains(ext) { return ext }
        let mimeExtensions = ["audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/x-m4a": "m4a",
                              "audio/flac": "flac", "audio/x-flac": "flac", "audio/wav": "wav",
                              "audio/x-wav": "wav", "audio/aac": "aac", "audio/ogg": "ogg"]
        return response.mimeType.flatMap { mimeExtensions[$0.lowercased()] }
    }
}
