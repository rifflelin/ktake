import Foundation

/// Candidate returned by the multi-source compliant metadata scraper
/// (LRCLIB primary -> MusicBrainz secondary -> Apple iTunes low-frequency fallback).
struct ScrapedTrackCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let durationSec: Double
    let artworkURL: String?
    let source: String
    var syncedLyrics: String? = nil
    var artistAliases: [String] = []
}

/// Multi-source, commercial-compliant, zero-API-key metadata scraper:
/// 1. LRCLIB (primary): one-shot calibrated title/artist/album/duration + synced LRC, generous rate limits, China-direct.
/// 2. MusicBrainz (secondary): CC0 catalog with multilingual artist aliases & multi-artist credits (handles EN/CN/JP aliases & instrumentals).
/// 3. Apple iTunes Search (low-frequency tertiary backup): only used when primary & secondary miss, with strict 403/429 backoff.
actor MusicMetadataScraper {
    static let shared = MusicMetadataScraper()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6.5
        cfg.timeoutIntervalForResource = 10.0
        return URLSession(configuration: cfg)
    }()

    private var lrcCache: [String: [ScrapedTrackCandidate]] = [:]
    private var mbCache: [String: [ScrapedTrackCandidate]] = [:]
    private var itunesCache: [String: [ScrapedTrackCandidate]] = [:]

    private var lastLrcReq = Date.distantPast
    private var lrcCooldown = Date.distantPast

    private var lastMbReq = Date.distantPast
    private var mbCooldown = Date.distantPast

    private var lastITunesReq = Date.distantPast
    private var itunesCooldown = Date.distantPast

    private struct LrcLibItem: Decodable {
        let id: Int?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
    }

    private struct MBSearchResponse: Decodable {
        let recordings: [MBRecording]?
    }

    private struct MBRecording: Decodable {
        let id: String
        let title: String?
        let length: Double?
        let artistCredit: [MBArtistCredit]?
        let releases: [MBRelease]?

        enum CodingKeys: String, CodingKey {
            case id, title, length, releases
            case artistCredit = "artist-credit"
        }
    }

    private struct MBArtistCredit: Decodable {
        let name: String?
        let joinphrase: String?
        let artist: MBArtist?
    }

    private struct MBArtist: Decodable {
        let name: String?
        let sortName: String?
        let aliases: [MBAlias]?

        enum CodingKeys: String, CodingKey {
            case name, aliases
            case sortName = "sort-name"
        }
    }

    private struct MBAlias: Decodable {
        let name: String?
    }

    private struct MBRelease: Decodable {
        let title: String?
    }

    private struct ITunesResponse: Decodable {
        let results: [ITunesItem]
    }

    private struct ITunesItem: Decodable {
        let trackId: Int?
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let trackTimeMillis: Double?
        let artworkUrl100: String?
    }

    // MARK: - Public Entry Points

    /// Interactive search (manual match sheet): merges LRCLIB (primary, with synced lyrics),
    /// MusicBrainz (multilingual aliases), and optional Apple Music fallback.
    func search(query: String) async throws -> [ScrapedTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var combined: [ScrapedTrackCandidate] = []
        var lastError: Error?

        do {
            let lrcHits = try await searchLRCLIB(query: trimmed, title: nil, artist: nil)
            combined.append(contentsOf: lrcHits)
        } catch {
            lastError = error
        }

        if combined.count < 8 {
            do {
                let mbHits = try await searchMusicBrainz(query: trimmed, title: nil, artist: nil)
                combined.append(contentsOf: mbHits)
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        if combined.count < 6 && Date() >= itunesCooldown {
            do {
                let itHits = try await searchITunesChina(query: trimmed)
                combined.append(contentsOf: itHits)
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        let deduped = Self.deduplicateCandidates(combined)
        if deduped.isEmpty, let lastError {
            throw lastError
        }
        return Array(deduped.prefix(16))
    }

    /// Automatic multi-source cascade for batch scraping:
    /// LRCLIB (metadata + synced LRC in 1 request) -> MusicBrainz (CC0 aliases/instrumentals) -> Apple iTunes (low-freq backup).
    func autoScrape(
        title: String,
        artist: String,
        durationSec: Double?,
        allowITunesFallback: Bool = true
    ) async -> ScrapedTrackCandidate? {
        let cleanTitle = Self.stripTitleDecorations(title)
        guard Self.normalizedKey(cleanTitle).count >= 2 else { return nil }
        let knownArtist = !AudioMetadataReader.isPlaceholderArtist(artist)
        let qArtist = knownArtist ? artist.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let combinedQuery = qArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(qArtist)"

        // 1. Primary: LRCLIB (gives calibrated artist/album/title + synced LRC in one shot)
        if let lrcHits = try? await searchLRCLIB(query: combinedQuery, title: cleanTitle, artist: qArtist.isEmpty ? nil : qArtist),
           let hit = Self.bestAutoMatch(candidates: lrcHits, title: title, artist: artist, durationSec: durationSec) {
            return hit
        }

        // 2. Secondary: MusicBrainz (handles instrumentals, EN/CN/JP aliases, multi-artist credits)
        if !Task.isCancelled,
           let mbHits = try? await searchMusicBrainz(query: combinedQuery, title: cleanTitle, artist: qArtist.isEmpty ? nil : qArtist),
           let hit = Self.bestAutoMatch(candidates: mbHits, title: title, artist: artist, durationSec: durationSec) {
            return hit
        }

        // 3. Tertiary low-frequency backup: Apple iTunes China (skipped automatically during cooldown)
        if allowITunesFallback && !Task.isCancelled && Date() >= itunesCooldown,
           let itHits = try? await searchITunesChina(query: combinedQuery),
           let hit = Self.bestAutoMatch(candidates: itHits, title: title, artist: artist, durationSec: durationSec) {
            return hit
        }

        return nil
    }

    // MARK: - Provider 1: LRCLIB

    func searchLRCLIB(query: String, title: String?, artist: String?) async throws -> [ScrapedTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cacheKey = "\(trimmed.lowercased())|\((title ?? "").lowercased())|\((artist ?? "").lowercased())"
        if let hit = lrcCache[cacheKey] { return hit }
        guard Date() >= lrcCooldown else { return [] }

        var items: [LrcLibItem] = []
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            items = try await fetchLRCLIB(trackName: t, artistName: artist, freeQuery: nil)
            if items.isEmpty {
                items = try await fetchLRCLIB(trackName: nil, artistName: nil, freeQuery: trimmed)
            }
        } else {
            items = try await fetchLRCLIB(trackName: nil, artistName: nil, freeQuery: trimmed)
        }

        // Traditional Chinese fallback (common for HK/TW catalog on LRCLIB)
        if items.isEmpty {
            let trad = trimmed.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? trimmed
            if trad != trimmed {
                items = (try? await fetchLRCLIB(trackName: nil, artistName: nil, freeQuery: trad)) ?? []
            }
        }

        let candidates: [ScrapedTrackCandidate] = items.compactMap { item in
            guard let name = item.trackName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let artistName = item.artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !artistName.isEmpty else {
                return nil
            }
            let validSynced: String?
            if item.instrumental != true,
               let lrc = item.syncedLyrics,
               !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               lrc.utf8.count <= 512_000,
               let parsed = try? Lyrics.parse(lrc),
               parsed.lines.contains(where: { !$0.text.isEmpty }) {
                validSynced = lrc
            } else {
                validSynced = nil
            }
            return ScrapedTrackCandidate(
                id: "lrclib:\(item.id ?? (name + artistName).hashValue)",
                title: name,
                artist: artistName,
                album: item.albumName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                durationSec: item.duration ?? 0,
                artworkURL: nil,
                source: "LRCLIB",
                syncedLyrics: validSynced
            )
        }
        if lrcCache.count >= 160 { lrcCache.removeAll(keepingCapacity: true) }
        lrcCache[cacheKey] = candidates
        return candidates
    }

    private func fetchLRCLIB(trackName: String?, artistName: String?, freeQuery: String?) async throws -> [LrcLibItem] {
        let wait = 0.25 - Date().timeIntervalSince(lastLrcReq)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        try Task.checkCancellation()
        lastLrcReq = Date()

        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        var items: [URLQueryItem] = []
        if let q = freeQuery, !q.isEmpty {
            items.append(URLQueryItem(name: "q", value: q))
        } else if let t = trackName, !t.isEmpty {
            items.append(URLQueryItem(name: "track_name", value: t))
            if let a = artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                items.append(URLQueryItem(name: "artist_name", value: a))
            }
        }
        comps.queryItems = items
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")

        var req = URLRequest(url: comps.url!)
        req.setValue("KTake/1.0 (https://github.com/rifflelin/ktake)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AppFailure(message: "LRCLIB 响应无效。")
        }
        if http.statusCode == 429 || http.statusCode == 503 {
            let retryAfter = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 30.0
            lrcCooldown = Date().addingTimeInterval(min(120, max(5, retryAfter)))
            throw AppFailure(message: "LRCLIB 暂时限流（HTTP \(http.statusCode)）。")
        }
        guard http.statusCode == 200, data.count <= 4_000_000 else {
            throw AppFailure(message: "LRCLIB 响应异常（HTTP \(http.statusCode)）。")
        }
        return (try? JSONDecoder().decode([LrcLibItem].self, from: data)) ?? []
    }

    // MARK: - Provider 2: MusicBrainz (CC0, Multilingual Aliases)

    func searchMusicBrainz(query: String, title: String?, artist: String?) async throws -> [ScrapedTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cacheKey = "\(trimmed.lowercased())|\((title ?? "").lowercased())|\((artist ?? "").lowercased())"
        if let hit = mbCache[cacheKey] { return hit }
        guard Date() >= mbCooldown else { return [] }

        let wait = 1.1 - Date().timeIntervalSince(lastMbReq)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        try Task.checkCancellation()
        lastMbReq = Date()

        let luceneQuery: String
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            let et = Self.escapeLucene(t)
            if let a = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                luceneQuery = "recording:\"\(et)\" AND artist:\"\(Self.escapeLucene(a))\""
            } else {
                luceneQuery = "recording:\"\(et)\""
            }
        } else {
            luceneQuery = Self.escapeLucene(trimmed)
        }

        var comps = URLComponents(string: "https://musicbrainz.org/ws/2/recording")!
        comps.queryItems = [
            URLQueryItem(name: "query", value: luceneQuery),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "10")
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 7.0
        req.setValue("KTake/1.0 (https://github.com/rifflelin/ktake)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AppFailure(message: "MusicBrainz 响应无效。")
        }
        if http.statusCode == 429 || http.statusCode == 503 {
            let retryAfter = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 45.0
            mbCooldown = Date().addingTimeInterval(min(180, max(10, retryAfter)))
            return []
        }
        guard http.statusCode == 200 else { return [] }
        let decoded = try JSONDecoder().decode(MBSearchResponse.self, from: data)
        let candidates: [ScrapedTrackCandidate] = (decoded.recordings ?? []).compactMap { rec in
            guard let name = rec.title?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let credits = rec.artistCredit, !credits.isEmpty else {
                return nil
            }
            var joinedArtist = ""
            var aliases: [String] = []
            for credit in credits {
                let piece = (credit.name ?? credit.artist?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    joinedArtist += piece + (credit.joinphrase ?? "")
                    aliases.append(piece)
                }
                if let canonical = credit.artist?.name, !canonical.isEmpty { aliases.append(canonical) }
                if let sortName = credit.artist?.sortName, !sortName.isEmpty { aliases.append(sortName) }
                for alias in credit.artist?.aliases ?? [] {
                    if let an = alias.name, !an.isEmpty { aliases.append(an) }
                }
            }
            let artistStr = joinedArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artistStr.isEmpty else { return nil }
            let albumStr = rec.releases?.compactMap { $0.title?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? ""
            return ScrapedTrackCandidate(
                id: "mb:\(rec.id)",
                title: name,
                artist: artistStr,
                album: albumStr,
                durationSec: (rec.length ?? 0) / 1000.0,
                artworkURL: nil,
                source: "MusicBrainz",
                syncedLyrics: nil,
                artistAliases: Array(Set(aliases))
            )
        }
        if mbCache.count >= 120 { mbCache.removeAll(keepingCapacity: true) }
        mbCache[cacheKey] = candidates
        return candidates
    }

    // MARK: - Provider 3: Apple iTunes Search (Low-Frequency Backup)

    func searchITunesChina(query: String) async throws -> [ScrapedTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cacheKey = trimmed.lowercased()
        if let hit = itunesCache[cacheKey] { return hit }
        guard Date() >= itunesCooldown else { return [] }

        let wait = 1.5 - Date().timeIntervalSince(lastITunesReq)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        try Task.checkCancellation()
        lastITunesReq = Date()

        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            URLQueryItem(name: "term", value: trimmed),
            URLQueryItem(name: "country", value: "cn"),
            URLQueryItem(name: "lang", value: "zh_cn"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "12")
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("KTake/1.0.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AppFailure(message: "Apple Music 刮削服务响应无效。")
        }
        if http.statusCode == 403 || http.statusCode == 429 || http.statusCode == 503 {
            itunesCooldown = Date().addingTimeInterval(60.0)
            return []
        }
        guard http.statusCode == 200 else {
            throw AppFailure(message: "元数据刮削服务暂时不可用。")
        }

        let decoded = try JSONDecoder().decode(ITunesResponse.self, from: data)
        let candidates: [ScrapedTrackCandidate] = decoded.results.compactMap { item in
            guard let name = item.trackName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let artist = item.artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty else {
                return nil
            }
            let art = item.artworkUrl100?
                .replacingOccurrences(of: "100x100bb", with: "300x300bb")
                .replacingOccurrences(of: "http://", with: "https://")
            return ScrapedTrackCandidate(
                id: "itunes:\(item.trackId ?? name.hashValue)",
                title: name,
                artist: artist,
                album: item.collectionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                durationSec: (item.trackTimeMillis ?? 0) / 1000.0,
                artworkURL: art,
                source: "Apple Music"
            )
        }
        if itunesCache.count >= 120 { itunesCache.removeAll(keepingCapacity: true) }
        itunesCache[cacheKey] = candidates
        return candidates
    }

    /// Downloads compact 300x300 JPEG artwork (~15-30 KB, strict 6s timeout & 1.5 MB cap).
    func downloadArtwork(from urlString: String) async -> Data? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6.0
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              data.count >= 512 && data.count <= 1_500_000 else { return nil }
        let head = Array(data.prefix(4))
        let isJpeg = head.count >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF
        let isPng = head.count >= 4 && head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E && head[3] == 0x47
        guard isJpeg || isPng else { return nil }
        return data
    }

    // MARK: - Smart Matching & Cleaning

    nonisolated static func escapeLucene(_ raw: String) -> String {
        let specials = CharacterSet(charactersIn: "+-&|!(){}[]^\"~*?:\\/")
        var out = ""
        for scalar in raw.unicodeScalars {
            if specials.contains(scalar) { out.append("\\") }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Strips karaoke/live/feat/OST/remaster parenthetical decorations for cleaner search and matching.
    nonisolated static func stripTitleDecorations(_ raw: String) -> String {
        var s = LyricMatcher.queryTitle(raw)
        let patterns = [
            #"(?i)[\(\[（【][^\)\]）】]*(?:live|现场|feat\.?|ft\.?|remaster(?:ed)?|acoustic|unplugged|dj|remix|ost|ver(?:sion)?|主题曲|片尾曲|片头曲|插曲|推广曲|纯音乐|电影|电视剧|动画|动漫|游戏|综艺)[^\)\]）】]*[\)\]）】]"#,
            #"(?i)\s+(?:feat\.?|ft\.?)\s+.+$"#,
            #"(?i)\s*[-–—]\s*(?:live|现场版?|纯音乐|remaster(?:ed)?).*$"#
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: "", options: .regularExpression)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func normalizedKey(_ raw: String) -> String {
        LyricMatcher.normalized(raw)
    }

    nonisolated static func splitArtistTokens(_ raw: String) -> [String] {
        let unified = raw
            .replacingOccurrences(of: #"(?i)\b(?:feat\.?|ft\.?|with|vs\.?)\b"#, with: "|", options: .regularExpression)
            .replacingOccurrences(of: #"[&、/／,，;；×+]"#, with: "|", options: .regularExpression)
        var out: [String] = []
        for part in unified.split(separator: "|") {
            let norm = normalizedKey(String(part))
            if norm.count >= 1, !out.contains(norm) {
                out.append(norm)
            }
        }
        return out
    }

    nonisolated static func deduplicateCandidates(_ list: [ScrapedTrackCandidate]) -> [ScrapedTrackCandidate] {
        var seen = Set<String>()
        var out: [ScrapedTrackCandidate] = []
        for c in list {
            let bucket = Int((c.durationSec / 3.0).rounded())
            let key = "\(normalizedKey(stripTitleDecorations(c.title)))|\(normalizedKey(c.artist))|\(bucket)"
            if seen.insert(key).inserted {
                out.append(c)
            }
        }
        return out
    }

    /// High-confidence automatic matcher for batch scraping:
    /// - Supports cleaned subtitle comparison (Live/feat/OST), multi-artist token overlap, and MusicBrainz aliases.
    /// - Enforces strict ±5.5s duration gate when artist is unknown, and ±12s when both title & artist match strongly.
    /// - Rewards candidates that include ready-to-use synced lyrics.
    nonisolated static func bestAutoMatch(
        candidates: [ScrapedTrackCandidate],
        title: String,
        artist: String,
        durationSec: Double?
    ) -> ScrapedTrackCandidate? {
        let rawTitle = LyricMatcher.queryTitle(title)
        let normRawTitle = normalizedKey(rawTitle)
        let normCoreTitle = normalizedKey(stripTitleDecorations(title))
        let targetTitle = normCoreTitle.count >= 2 ? normCoreTitle : normRawTitle
        guard targetTitle.count >= 2 else { return nil }

        let knownArtist = !AudioMetadataReader.isPlaceholderArtist(artist)
        let normArtist = normalizedKey(artist)
        let targetArtistTokens = knownArtist ? splitArtistTokens(artist) : []
        let hasDur = (durationSec ?? 0) > 15.0

        var best: (candidate: ScrapedTrackCandidate, score: Double)? = nil
        for c in candidates {
            let cRawTitle = normalizedKey(LyricMatcher.queryTitle(c.title))
            let cCoreTitle = normalizedKey(stripTitleDecorations(c.title))
            guard !cRawTitle.isEmpty else { continue }

            // Title match score
            let titleScore: Double
            if cRawTitle == normRawTitle {
                titleScore = 60.0
            } else if !cCoreTitle.isEmpty && cCoreTitle == targetTitle {
                titleScore = 56.0
            } else if cRawTitle.hasPrefix(targetTitle) || targetTitle.hasPrefix(cRawTitle)
                        || (!cCoreTitle.isEmpty && (cCoreTitle.hasPrefix(targetTitle) || targetTitle.hasPrefix(cCoreTitle))) {
                titleScore = 45.0
            } else if cRawTitle.contains(targetTitle) || targetTitle.contains(cRawTitle) {
                titleScore = 32.0
            } else {
                continue
            }

            // Artist check (supports multi-artist splits and MusicBrainz aliases)
            let artistScore: Double
            if knownArtist {
                let cArtist = normalizedKey(c.artist)
                let cTokens = Set(splitArtistTokens(c.artist) + c.artistAliases.flatMap { splitArtistTokens($0) })
                let cAliasesNorm = Set(c.artistAliases.map { normalizedKey($0) }.filter { !$0.isEmpty })
                if cArtist == normArtist {
                    artistScore = 40.0
                } else if cAliasesNorm.contains(normArtist) || (!targetArtistTokens.isEmpty && targetArtistTokens.allSatisfy { cTokens.contains($0) }) {
                    artistScore = 36.0
                } else if cArtist.contains(normArtist) || normArtist.contains(cArtist)
                            || targetArtistTokens.contains(where: { $0.count >= 2 && cTokens.contains($0) }) {
                    artistScore = 28.0
                } else {
                    continue // Never overwrite when known artist disagrees
                }
            } else {
                // Unknown artist: require exact title match + duration check (or single unambiguous exact match)
                if titleScore < 56.0 { continue }
                if !hasDur && candidates.filter({ normalizedKey(stripTitleDecorations($0.title)) == targetTitle }).count > 1 {
                    continue
                }
                artistScore = 15.0
            }

            // Adaptive duration safety gate:
            // - Strict ±5.5s when artist is unknown or match is partial (prevents wrong covers/remixes).
            // - Relaxed ±12.0s when BOTH title & artist match strongly (handles MV intros/outros & Live versions).
            var durBonus = 0.0
            if hasDur && c.durationSec > 15.0, let targetDur = durationSec {
                let diff = abs(c.durationSec - targetDur)
                let maxAllowed = (knownArtist && titleScore >= 56.0 && artistScore >= 36.0) ? 12.0 : 5.5
                if diff > maxAllowed { continue }
                durBonus = max(0, 30.0 - diff * 3.5)
            }

            let lrcBonus = (c.syncedLyrics != nil && !(c.syncedLyrics?.isEmpty ?? true)) ? 5.0 : 0.0
            let artBonus = c.artworkURL != nil ? 2.0 : 0.0
            let total = titleScore + artistScore + durBonus + lrcBonus + artBonus
            if best == nil || total > best!.score {
                best = (c, total)
            }
        }

        guard let winner = best, winner.score >= 82.0 else { return nil }
        return winner.candidate
    }
}
