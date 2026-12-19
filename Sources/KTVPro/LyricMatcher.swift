import Foundation
import AVFoundation

struct LyricAttachment {
    let lrc: String
    let sourceURL: String
}

struct LyricRecord: Decodable, Identifiable {
    let id: Int
    let trackName: String
    let artistName: String
    let duration: Double
    let instrumental: Bool
    let syncedLyrics: String?
    var albumName: String? = nil

    var timedLRC: String? {
        guard !instrumental, let lrc = syncedLyrics, lrc.utf8.count <= 512_000,
              let lyrics = try? Lyrics.parse(lrc),
              lyrics.lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        return lrc
    }
}

enum LyricMatcher {
    static func queryTitle(_ value: String) -> String {
        value.replacingOccurrences(of: #"(?i)[\(\[（【][^\)\]）】]*(?:伴奏|instrumental|off\s*vocal|karaoke|カラオケ)[^\)\]）】]*[\)\]）】]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func normalized(_ value: String) -> String {
        let base = queryTitle(value)
        let simplified = base.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? base
        return simplified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
    static func searchArtist(_ value: String) -> String {
        let artist = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["", "5sing", "未知歌手", "无", "纯音乐"].contains(normalized(artist)) ? "" : artist
    }
    static func usable(_ lrc: String, duration: Double) -> Bool {
        guard lrc.utf8.count <= 512_000, let parsed = try? Lyrics.parse(lrc),
              parsed.lines.filter({ !$0.text.isEmpty }).count >= 2,
              let last = parsed.lines.last, last.time <= duration + 3,
              (parsed.lines.first?.time ?? -1) >= -3 else { return false }
        return true
    }
    static func best(_ records: [LyricRecord], title: String, artist: String, duration: Double) -> LyricRecord? {
        let titleKey = normalized(title), artistKey = normalized(artist)
        let knownArtist = !searchArtist(artist).isEmpty
        let candidates = records.filter {
            !$0.instrumental && normalized($0.trackName) == titleKey &&
            (!knownArtist || normalized($0.artistName) == artistKey) &&
            $0.duration.isFinite && abs($0.duration - duration) <= 3 &&
            $0.syncedLyrics.map { usable($0, duration: duration) } == true
        }.sorted { abs($0.duration - duration) < abs($1.duration - duration) }
        // Unknown artist with multiple artists is ambiguous, even if the titles match.
        guard knownArtist || Set(candidates.map { normalized($0.artistName) }).count == 1 else { return nil }
        return candidates.first
    }

    static func audioIdentity(file: URL, title: String, artist: String) async -> (String, String) {
        let explicitTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitTitle.isEmpty && !explicitArtist.isEmpty {
            return (explicitTitle, explicitArtist)
        }
        let resolved = await AudioMetadataReader.resolve(file: file, watchRoot: nil, includeSidecarLyrics: false)
        return (
            explicitTitle.isEmpty ? resolved.title : explicitTitle,
            explicitArtist.isEmpty ? resolved.artist : explicitArtist
        )
    }

    static func parseFilenameIdentity(_ rawStem: String) -> (title: String, artist: String) {
        AudioMetadataReader.parseFilenameIdentity(rawStem)
    }
}

/// Serializes anonymous read-only searches and keeps a small cache for repeat downloads.
actor LyricSearchClient {
    static let shared = LyricSearchClient()
    private let baseURL: URL
    private let session: URLSession
    private var cache: [String: [LyricRecord]] = [:]
    private var lastRequest = Date.distantPast
    private var cooldown = Date.distantPast
    private var inFlight = false
    init(baseURL: URL = URL(string: "https://lrclib.net/api/search")!, session: URLSession? = nil) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 15
        self.session = session ?? URLSession(configuration: configuration)
    }

    func find(title: String, artist: String, duration: Double) async throws -> LyricAttachment? {
        let title = LyricMatcher.queryTitle(title)
        guard !LyricMatcher.normalized(title).isEmpty else { return nil }
        let records = try await search(title: title, artist: LyricMatcher.searchArtist(artist))
        guard let record = LyricMatcher.best(records, title: title, artist: artist, duration: duration),
              let lrc = record.syncedLyrics else { return nil }
        let source = record.id < 0 ? "community://verbatim/\(-record.id)" : "https://lrclib.net/api/get/\(record.id)"
        return LyricAttachment(lrc: lrc, sourceURL: source)
    }

    func search(title: String, artist: String) async throws -> [LyricRecord] {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return [] }
        let key = title + "\n" + artist
        if let records = cache[key] { return records }
        while inFlight { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        if let records = cache[key] { return records }
        guard Date() >= cooldown else { throw AppFailure(message: "歌词服务请求较多，请稍后再试。") }
        inFlight = true
        defer { inFlight = false; lastRequest = Date() }
        let delay = 0.3 - Date().timeIntervalSince(lastRequest)
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        let cleanedTitle = LyricMatcher.queryTitle(title)
            .replacingOccurrences(of: #"[《》「」『』【】\[\]\(\)（）]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effTitle = cleanedTitle.isEmpty ? title : cleanedTitle
        var specs: [(title: String, artist: String, freeQ: String?)] = []
        var seenSpec = Set<String>()
        func addSpec(_ t: String, _ a: String, freeQ: String? = nil) {
            let k = "\(t)\u{0}\(a)\u{0}\(freeQ ?? "")"
            if seenSpec.insert(k).inserted { specs.append((t, a, freeQ)) }
        }

        let tTrad = effTitle.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? effTitle
        let tSimp = effTitle.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? effTitle
        let aTrad = artist.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? artist
        let aSimp = artist.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? artist

        addSpec(effTitle, artist)
        if tTrad != effTitle || aTrad != artist { addSpec(tTrad, aTrad) }
        if tSimp != effTitle || aSimp != artist { addSpec(tSimp, aSimp) }
        // Fuzzy fallback: when artist is stored in English (e.g. "Jay Chou" vs "周杰伦") or query contains both
        // artist + title in one field, also search by `track_name` alone and free-text `q`.
        if !artist.isEmpty {
            addSpec(effTitle, "")
            if tTrad != effTitle { addSpec(tTrad, "") }
        } else {
            addSpec("", "", freeQ: effTitle)
            if tTrad != effTitle { addSpec("", "", freeQ: tTrad) }
            let tokens = effTitle.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if tokens.count >= 2 {
                for tok in tokens.prefix(2) where tok.count >= 2 || tok.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                    addSpec(tok, "")
                    let tokTrad = tok.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? tok
                    if tokTrad != tok { addSpec(tokTrad, "") }
                }
            }
        }

        // Launch community verbatim lyrics search concurrently with LRCLIB so users get
        // one unified search result list (with millisecond word-level lyrics ranked first when matched).
        let communityTask = Task {
            await CommunityVerbatimLyrics.shared.search(title: effTitle, artist: artist)
        }
        defer { communityTask.cancel() }

        var merged: [LyricRecord] = []
        var seenIds = Set<Int>()
        var firstError: Error?
        var anySucceeded = false
        for (idx, sp) in specs.prefix(8).enumerated() {
            try Task.checkCancellation()
            if idx > 0 {
                try await Task.sleep(for: .milliseconds(120))
            }
            do {
                let batch = try await fetchSearch(title: sp.title, artist: sp.artist, freeQuery: sp.freeQ)
                anySucceeded = true
                for rec in batch where seenIds.insert(rec.id).inserted {
                    merged.append(rec)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        try Task.checkCancellation()
        let communityHits = await communityTask.value
        try Task.checkCancellation()
        if !communityHits.isEmpty {
            anySucceeded = true
            var combined: [LyricRecord] = []
            for rec in communityHits where seenIds.insert(rec.id).inserted {
                combined.append(rec)
            }
            combined.append(contentsOf: merged)
            merged = combined
        }
        if merged.count < 3 {
            let queryForExpand = artist.isEmpty ? effTitle : "\(effTitle) \(artist)"
            let expandedTitles = await expandTitlesViaITunes(query: queryForExpand)
            try Task.checkCancellation()
            if !expandedTitles.isEmpty {
                let communityExpanded = await CommunityVerbatimLyrics.shared.search(
                    title: expandedTitles.first ?? effTitle,
                    artist: artist
                )
                try Task.checkCancellation()
                if !communityExpanded.isEmpty {
                    anySucceeded = true
                    for rec in communityExpanded where seenIds.insert(rec.id).inserted {
                        merged.insert(rec, at: 0)
                    }
                }
                var expSpecs: [(title: String, artist: String, freeQ: String?)] = []
                for expTitle in expandedTitles {
                    let eTrad = expTitle.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? expTitle
                    let eSimp = expTitle.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? expTitle
                    for cand in [expTitle, eTrad, eSimp] {
                        let k = "\(cand)\u{0}\u{0}"
                        if seenSpec.insert(k).inserted { expSpecs.append((cand, "", nil)) }
                    }
                }
                for sp in expSpecs.prefix(6) {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(90))
                    do {
                        let batch = try await fetchSearch(title: sp.title, artist: "", freeQuery: nil)
                        anySucceeded = true
                        for rec in batch where seenIds.insert(rec.id).inserted {
                            merged.append(rec)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let urlErr as URLError where urlErr.code == .cancelled {
                        throw CancellationError()
                    } catch {
                        // Best-effort expansion query; ignore network errors.
                    }
                }
            }
        }
        try Task.checkCancellation()
        if !anySucceeded, let err = firstError {
            throw err
        }
        if cache.count >= 40 { cache.removeAll() }
        cache[key] = merged
        return merged
    }

    private func expandTitlesViaITunes(query: String) async -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let qNorm = LyricMatcher.normalized(q)

        func queryStore(country: String?) async -> [String] {
            var comps = URLComponents(string: "https://itunes.apple.com/search")!
            var items = [
                URLQueryItem(name: "term", value: q),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "6")
            ]
            if let country { items.append(URLQueryItem(name: "country", value: country)) }
            else { items.append(URLQueryItem(name: "lang", value: "zh_cn")) }
            comps.queryItems = items
            guard let url = comps.url else { return [] }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4.5
            req.setValue("KTake/1.0.0 (local macOS app)", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else { return [] }
            var titles: [String] = []
            var seenNorm = Set<String>()
            for row in results {
                guard let raw = row["trackName"] as? String else { continue }
                let cleaned = raw.replacingOccurrences(of: #"\s*[\(\[（【][^)\]）】]*[\)\]）】]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = LyricMatcher.normalized(cleaned)
                guard !norm.isEmpty, norm != qNorm, seenNorm.insert(norm).inserted else { continue }
                let artistRaw = (row["artistName"] as? String) ?? ""
                let combinedNorm = LyricMatcher.normalized("\(cleaned) \(artistRaw)")
                let hasOverlap = norm.contains(qNorm) || qNorm.contains(norm) || combinedNorm.contains(qNorm)
                    || {
                        let qSet = Set(qNorm)
                        let nSet = Set(combinedNorm)
                        let shared = qSet.intersection(nSet).count
                        return shared >= 2 && Double(shared) / Double(max(qSet.count, 1)) >= 0.5
                    }()
                guard hasOverlap else { continue }
                titles.append(cleaned)
                if titles.count >= 3 { break }
            }
            return titles
        }

        let tw = await queryStore(country: "tw")
        if !tw.isEmpty { return tw }
        return await queryStore(country: nil)
    }

    private func fetchSearch(title: String, artist: String, freeQuery: String? = nil) async throws -> [LyricRecord] {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        if let freeQuery, !freeQuery.isEmpty {
            components.queryItems = [URLQueryItem(name: "q", value: freeQuery)]
        } else {
            components.queryItems = [URLQueryItem(name: "track_name", value: title)]
            if !artist.isEmpty { components.queryItems?.append(URLQueryItem(name: "artist_name", value: artist)) }
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        request.setValue("KTake/1.0.0 (local macOS app)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppFailure(message: "歌词服务响应无效。") }
        if http.statusCode == 429 || http.statusCode == 503 {
            let value = http.value(forHTTPHeaderField: "Retry-After") ?? ""
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            cooldown = Date().addingTimeInterval(max(1, Double(value) ?? formatter.date(from: value)?.timeIntervalSinceNow ?? 60))
            throw AppFailure(message: "歌词服务繁忙，请稍后再试。")
        }
        guard http.statusCode == 200, data.count <= 8_000_000 else { throw AppFailure(message: "歌词服务暂时不可用（\(http.statusCode)）。") }
        return try JSONDecoder().decode([LyricRecord].self, from: data)
    }
}

// MARK: - Community Verbatim Lyrics (AMLL TTML DB -> Enhanced LRC)

actor CommunityVerbatimLyrics {
    static let shared = CommunityVerbatimLyrics()

    private struct IndexEntry: Sendable {
        let rawLyricFile: String
        let primaryName: String
        let primaryArtist: String
        let album: String?
        let normNames: [String]
        let normArtists: [String]
    }

    private static let mirrorBases = [
        "https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/",
        "https://fastly.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/",
        "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/"
    ]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 7
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    private var entries: [IndexEntry]?
    private var lastIndexAttempt: Date = .distantPast
    private var preferredBase: String = mirrorBases[0]
    private var ttmlCache: [String: LyricRecord] = [:]

    private static var diskCacheURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ktake-community-lyrics-index.jsonl")
    }

    func search(title: String, artist: String) async -> [LyricRecord] {
        let idx = await loadIndexIfNeeded()
        guard !idx.isEmpty else { return [] }

        let titleNorm = LyricMatcher.normalized(title)
        let artistNorm = LyricMatcher.normalized(artist)
        let fullNorm = LyricMatcher.normalized(artist.isEmpty ? title : "\(title) \(artist)")
        guard !titleNorm.isEmpty else { return [] }

        let rawTokens = (artist.isEmpty ? title : "\(title) \(artist)")
            .split(whereSeparator: { $0.isWhitespace })
            .map { LyricMatcher.normalized(String($0)) }
            .filter { !$0.isEmpty }

        var scored: [(entry: IndexEntry, score: Double)] = []
        scored.reserveCapacity(16)

        for entry in idx {
            var bestTitleScore = 0.0
            for n in entry.normNames where !n.isEmpty {
                if n == titleNorm || n == fullNorm {
                    bestTitleScore = max(bestTitleScore, 100)
                } else if titleNorm.count >= 2 && n.contains(titleNorm) {
                    let ratio = Double(titleNorm.count) / Double(max(n.count, 1))
                    let titleIsASCII = titleNorm.unicodeScalars.allSatisfy(\.isASCII)
                    if !titleIsASCII || titleNorm.count >= 3 || ratio >= 0.5 {
                        bestTitleScore = max(bestTitleScore, 58 + ratio * 28)
                    }
                } else if n.count >= 2 && titleNorm.contains(n) {
                    let ratio = Double(n.count) / Double(max(titleNorm.count, 1))
                    let nIsASCII = n.unicodeScalars.allSatisfy(\.isASCII)
                    // Prevent short 2-char titles (e.g. "TA") from matching long random ASCII gibberish queries.
                    let minCoverage = nIsASCII ? 0.55 : 0.40
                    let minLen = nIsASCII ? 4 : 2
                    if n.count >= minLen && ratio >= minCoverage {
                        bestTitleScore = max(bestTitleScore, 52 + ratio * 24)
                    }
                }
            }

            var artistMatched = false
            if !artistNorm.isEmpty {
                for a in entry.normArtists where !a.isEmpty {
                    if a == artistNorm || a.contains(artistNorm) || artistNorm.contains(a) {
                        artistMatched = true
                        break
                    }
                }
            } else if rawTokens.count >= 2 {
                // Single search field containing both artist and title (e.g. "周杰伦 晴天")
                var tHit = false
                var aHit = false
                for tok in rawTokens {
                    if entry.normNames.contains(where: { $0 == tok || ($0.count >= 2 && tok.count >= 2 && ($0.contains(tok) || tok.contains($0))) }) {
                        tHit = true
                    }
                    if entry.normArtists.contains(where: { $0 == tok || ($0.count >= 2 && tok.count >= 2 && ($0.contains(tok) || tok.contains($0))) }) {
                        aHit = true
                    }
                }
                if tHit && aHit {
                    bestTitleScore = max(bestTitleScore, 92)
                    artistMatched = true
                }
            }

            guard bestTitleScore >= 52 else { continue }
            var total = bestTitleScore
            if !artistNorm.isEmpty {
                total += artistMatched ? 35 : -20
            } else if artistMatched {
                total += 25
            }
            if total >= 50 {
                scored.append((entry, total))
            }
        }

        guard !scored.isEmpty else { return [] }
        scored.sort { $0.score > $1.score }
        let top = Array(scored.prefix(3))

        var out: [LyricRecord] = []
        for item in top {
            if let rec = await fetchAndConvert(entry: item.entry) {
                out.append(rec)
            }
        }
        return out
    }

    private func loadIndexIfNeeded() async -> [IndexEntry] {
        if let entries { return entries }
        // Check 24h disk cache first
        let cacheURL = Self.diskCacheURL
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let mtime = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mtime) < 24 * 3600,
           let data = try? Data(contentsOf: cacheURL), data.count > 1024 {
            let parsed = Self.parseIndexJSONL(data)
            if !parsed.isEmpty {
                self.entries = parsed
                return parsed
            }
        }
        guard Date().timeIntervalSince(lastIndexAttempt) >= 120 else { return [] }
        lastIndexAttempt = Date()

        for base in Self.mirrorBases {
            guard let url = URL(string: base + "metadata/raw-lyrics-index.jsonl") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 7
            req.setValue("KTake/1.0.0", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count > 1024, data.count <= 16_000_000 else { continue }
            let parsed = Self.parseIndexJSONL(data)
            if !parsed.isEmpty {
                self.preferredBase = base
                self.entries = parsed
                try? data.write(to: cacheURL, options: .atomic)
                return parsed
            }
        }
        return []
    }

    private func fetchAndConvert(entry: IndexEntry) async -> LyricRecord? {
        if let cached = ttmlCache[entry.rawLyricFile] { return cached }
        guard let encodedFile = entry.rawLyricFile.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let orderedBases = [preferredBase] + Self.mirrorBases.filter { $0 != preferredBase }
        for base in orderedBases {
            guard let url = URL(string: base + "raw-lyrics/" + encodedFile) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            req.setValue("KTake/1.0.0", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count > 64, data.count <= 2_000_000 else { continue }
            guard let converted = Self.convertTTMLToEnhancedLRC(data) else { continue }
            let stableID = -1_000_000 - abs(Self.stableHash(entry.rawLyricFile)) % 900_000_000
            let record = LyricRecord(
                id: stableID,
                trackName: entry.primaryName,
                artistName: entry.primaryArtist,
                duration: converted.duration,
                instrumental: false,
                syncedLyrics: converted.lrc,
                albumName: entry.album
            )
            if ttmlCache.count >= 64 { ttmlCache.removeAll() }
            ttmlCache[entry.rawLyricFile] = record
            return record
        }
        return nil
    }

    private static func stableHash(_ s: String) -> Int {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return Int(h & 0x3FFF_FFFF)
    }

    private static func parseIndexJSONL(_ data: Data) -> [IndexEntry] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        // Later rows in raw-lyrics-index.jsonl are newer revisions — keep latest file per (primaryName, primaryArtist)
        var dedupOrder: [String] = []
        var byKey: [String: IndexEntry] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.first == "{",
                  let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let rawFile = obj["rawLyricFile"] as? String, !rawFile.isEmpty,
                  let metaPairs = obj["metadata"] as? [[Any]] else { continue }
            var names: [String] = []
            var artists: [String] = []
            var albums: [String] = []
            for pair in metaPairs where pair.count >= 2 {
                guard let key = pair[0] as? String, let vals = pair[1] as? [String] else { continue }
                switch key {
                case "musicName": names.append(contentsOf: vals)
                case "artists": artists.append(contentsOf: vals)
                case "album": albums.append(contentsOf: vals)
                default: break
                }
            }
            guard let firstName = names.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { continue }
            let firstArtist = artists.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
            let normNames = Array(Set(names.map { LyricMatcher.normalized($0) }.filter { !$0.isEmpty }))
            let normArtists = Array(Set(artists.map { LyricMatcher.normalized($0) }.filter { !$0.isEmpty }))
            guard !normNames.isEmpty else { continue }
            let dedupKey = "\(LyricMatcher.normalized(firstName))|\(LyricMatcher.normalized(firstArtist))"
            if let prev = byKey[dedupKey] {
                let mergedNames = Array(Set(prev.normNames + normNames))
                let mergedArtists = Array(Set(prev.normArtists + normArtists))
                byKey[dedupKey] = IndexEntry(
                    rawLyricFile: rawFile,
                    primaryName: firstName,
                    primaryArtist: firstArtist.isEmpty ? prev.primaryArtist : firstArtist,
                    album: albums.first ?? prev.album,
                    normNames: mergedNames,
                    normArtists: mergedArtists
                )
            } else {
                dedupOrder.append(dedupKey)
                byKey[dedupKey] = IndexEntry(
                    rawLyricFile: rawFile,
                    primaryName: firstName,
                    primaryArtist: firstArtist,
                    album: albums.first,
                    normNames: normNames,
                    normArtists: normArtists
                )
            }
        }
        return dedupOrder.compactMap { byKey[$0] }
    }

    static func convertTTMLToEnhancedLRC(_ data: Data) -> (duration: Double, lrc: String)? {
        let parser = TTMLToLRCXMLDelegate()
        let xml = XMLParser(data: data)
        xml.shouldProcessNamespaces = false
        xml.delegate = parser
        guard xml.parse(), parser.lines.count >= 2 else { return nil }
        let sorted = parser.lines.sorted { $0.time < $1.time }
        let duration = parser.bodyDuration ?? ((sorted.last?.time ?? 0) + 5.0)
        let lrc = sorted.map(\.formatted).joined(separator: "\n")
        return (duration, lrc)
    }
}

private final class TTMLToLRCXMLDelegate: NSObject, XMLParserDelegate {
    struct Line {
        let time: Double
        let formatted: String
    }

    var bodyDuration: Double?
    var lines: [Line] = []

    private var inP = false
    private var pBegin: Double?
    private var pEnd: Double?
    private var pPlainText = ""
    private var skipSpanDepth = 0
    private var activeTranslationDepth = 0
    private var activeRomanDepth = 0
    private var pTranslationText = ""
    private var pRomanText = ""
    private var activeWordDepth = 0
    private var activeWordBegin: Double?
    private var activeWordEnd: Double?
    private var activeWordText = ""
    private var currentWords: [(begin: Double, end: Double?, text: String)] = []

    private static func localTag(_ name: String) -> String {
        if let idx = name.lastIndex(of: ":") {
            return String(name[name.index(after: idx)...]).lowercased()
        }
        return name.lowercased()
    }

    private static func parseTime(_ raw: String?) -> Double? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasSuffix("s") {
            s.removeLast()
            return Double(s)
        }
        let parts = s.split(separator: ":").map(String.init)
        switch parts.count {
        case 1:
            return Double(parts[0])
        case 2:
            guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
            return m * 60 + sec
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + sec
        default:
            return nil
        }
    }

    private static func formatTS(_ seconds: Double) -> String {
        let clamped = max(0.0, seconds)
        let mins = Int(clamped / 60.0)
        let secs = clamped - Double(mins) * 60.0
        return String(format: "%02d:%05.2f", mins, secs)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let tag = Self.localTag(elementName)
        if tag == "body" && bodyDuration == nil {
            bodyDuration = Self.parseTime(attributeDict["dur"])
        } else if tag == "p" {
            inP = true
            pBegin = Self.parseTime(attributeDict["begin"])
            pEnd = Self.parseTime(attributeDict["end"])
            pPlainText = ""
            skipSpanDepth = 0
            activeTranslationDepth = 0
            activeRomanDepth = 0
            pTranslationText = ""
            pRomanText = ""
            activeWordDepth = 0
            activeWordBegin = nil
            activeWordEnd = nil
            activeWordText = ""
            currentWords = []
        } else if inP && tag == "span" {
            if skipSpanDepth > 0 {
                skipSpanDepth += 1
                return
            }
            if activeTranslationDepth > 0 {
                activeTranslationDepth += 1
                return
            }
            if activeRomanDepth > 0 {
                activeRomanDepth += 1
                return
            }
            let role = attributeDict.first(where: { Self.localTag($0.key) == "role" })?.value.lowercased() ?? ""
            if role == "x-translation" {
                activeTranslationDepth = 1
                return
            }
            if role == "x-roman" {
                activeRomanDepth = 1
                return
            }
            if role == "x-bg" {
                skipSpanDepth = 1
                return
            }
            if activeWordDepth == 0 {
                if let sb = Self.parseTime(attributeDict["begin"]) {
                    activeWordDepth = 1
                    activeWordBegin = sb
                    activeWordEnd = Self.parseTime(attributeDict["end"])
                    activeWordText = ""
                }
            } else {
                activeWordDepth += 1
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inP, skipSpanDepth == 0 else { return }
        let cleaned = string.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        if activeTranslationDepth > 0 {
            pTranslationText += cleaned
            return
        }
        if activeRomanDepth > 0 {
            pRomanText += cleaned
            return
        }
        if activeWordDepth > 0 {
            activeWordText += cleaned
        } else if !currentWords.isEmpty {
            // Preserve inter-word whitespace (e.g. spaces between English words or Chinese phrase pauses)
            if cleaned.contains(" ") || cleaned.contains("\t") {
                if !currentWords[currentWords.count - 1].text.hasSuffix(" ") {
                    currentWords[currentWords.count - 1].text += " "
                }
            }
        } else {
            pPlainText += cleaned
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let tag = Self.localTag(elementName)
        if inP && tag == "span" {
            if skipSpanDepth > 0 {
                skipSpanDepth -= 1
                return
            }
            if activeTranslationDepth > 0 {
                activeTranslationDepth -= 1
                return
            }
            if activeRomanDepth > 0 {
                activeRomanDepth -= 1
                return
            }
            if activeWordDepth > 0 {
                activeWordDepth -= 1
                if activeWordDepth == 0, let wb = activeWordBegin, !activeWordText.isEmpty {
                    currentWords.append((wb, activeWordEnd, activeWordText))
                    activeWordBegin = nil
                    activeWordEnd = nil
                    activeWordText = ""
                }
            }
        } else if tag == "p" && inP {
            inP = false
            let subRaw = !pTranslationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? pTranslationText.trimmingCharacters(in: .whitespacesAndNewlines)
                : pRomanText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !currentWords.isEmpty {
                let lineTime = pBegin ?? currentWords[0].begin
                let lastEnd = currentWords.last?.end ?? pEnd
                // Trim trailing space on final word
                currentWords[currentWords.count - 1].text = currentWords[currentWords.count - 1].text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
                var body = ""
                for w in currentWords where !w.text.isEmpty {
                    body += "<\(Self.formatTS(w.begin))>\(w.text)"
                }
                if !body.isEmpty {
                    if let end = lastEnd, let lastB = currentWords.last?.begin, end > lastB {
                        body += "<\(Self.formatTS(end))>"
                    }
                    let ts = Self.formatTS(lineTime)
                    lines.append(Line(time: lineTime, formatted: "[\(ts)]\(body)"))
                    if !subRaw.isEmpty {
                        lines.append(Line(time: lineTime, formatted: "[\(ts)]\(subRaw)"))
                    }
                }
            } else if let lineTime = pBegin {
                let plain = pPlainText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !plain.isEmpty {
                    let ts = Self.formatTS(lineTime)
                    lines.append(Line(time: lineTime, formatted: "[\(ts)]\(plain)"))
                    if !subRaw.isEmpty {
                        lines.append(Line(time: lineTime, formatted: "[\(ts)]\(subRaw)"))
                    }
                }
            }
        }
    }
}
