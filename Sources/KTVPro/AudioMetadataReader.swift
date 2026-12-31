import CoreFoundation
import CryptoKit
import Foundation
import AVFoundation

/// Parsed rich metadata for a local audio or video track, combining embedded binary tags,
/// sidecar `.lrc` headers, smart filename cleaning, and folder hierarchy inference.
struct LocalTrackMetadata: Sendable, Equatable {
    var title: String
    var artist: String
    var album: String = ""
    var embeddedLyrics: String? = nil
    var sidecarLyricsURL: URL? = nil
    var sidecarLyricsText: String? = nil
    var isAccompaniment: Bool = false
}

enum AudioMetadataReader {
    // MARK: - Fast Partial Fingerprint (< 0.3 ms even on 1 GB media)

    /// Computes a collision-resistant fast fingerprint: `fp1:<sha256(size_le64 || head64K || mid64K || tail64K)>`.
    static func fastFingerprint(of url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber else { return nil }
        let fileSize = fileSizeNum.uint64Value
        guard fileSize > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        var leSize = fileSize.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(data: $0) }

        let chunk = 65_536
        if fileSize <= UInt64(chunk * 3) {
            while true {
                let data = handle.readData(ofLength: chunk)
                if data.isEmpty { break }
                hasher.update(data: data)
            }
        } else {
            // Head 64 KB
            let head = handle.readData(ofLength: chunk)
            hasher.update(data: head)
            // Mid 64 KB
            let midOffset = (fileSize / 2) - UInt64(chunk / 2)
            if (try? handle.seek(toOffset: midOffset)) != nil {
                hasher.update(data: handle.readData(ofLength: chunk))
            }
            // Tail 64 KB
            let tailOffset = fileSize - UInt64(chunk)
            if (try? handle.seek(toOffset: tailOffset)) != nil {
                hasher.update(data: handle.readData(ofLength: chunk))
            }
        }
        return "fp1:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 4-Tier Reliable Metadata Resolution

    /// Resolves `(title, artist, album, lyrics, isAccompaniment)` using:
    /// 1) Fast native binary tag parser (ID3v2/v1 with GBK recovery, FLAC Vorbis, MP4 atoms, OGG/Opus, WAV RIFF) + AVURLAsset fallback
    /// 2) Adjacent / smart-matched `.lrc` header `[ti:]`/`[ar:]`
    /// 3) Smart filename parser (strips track indices, quality tags, detects accompaniment)
    /// 4) Folder hierarchy inference (`Artist/Album/01 Title.flac` or `Artist/Title.flac`)
    static func resolve(
        file: URL,
        watchRoot: URL? = nil,
        includeSidecarLyrics: Bool = true
    ) async -> LocalTrackMetadata {
        let stem = file.deletingPathExtension().lastPathComponent
        let ext = file.pathExtension.lowercased()
        let isAccomp = detectAccompanimentHint(stem)

        // Tier 1: Fast native binary tag reader (zero full-file decode)
        var tags = readBinaryTags(at: file, ext: ext)

        // Supplement via AVURLAsset only if title or artist is still empty (fast header inspection)
        if tags.title.isEmpty || tags.artist.isEmpty {
            let av = await readAVAssetTags(at: file)
            if tags.title.isEmpty && !av.title.isEmpty { tags.title = av.title }
            if tags.artist.isEmpty && !av.artist.isEmpty { tags.artist = av.artist }
            if tags.album.isEmpty && !av.album.isEmpty { tags.album = av.album }
            if tags.lyrics == nil, let l = av.lyrics, !l.isEmpty { tags.lyrics = l }
        }

        var title = cleanTagValue(tags.title)
        var artist = isPlaceholderArtist(tags.artist) ? "" : cleanTagValue(tags.artist)
        var album = cleanTagValue(tags.album)
        let embeddedLyrics = normalizeEmbeddedLyrics(tags.lyrics)

        // Tier 2: Smart sidecar `.lrc` discovery + `[ti:]`/`[ar:]` extraction
        var sidecarURL: URL? = nil
        var sidecarText: String? = nil
        if includeSidecarLyrics {
            if let found = findSidecarLRC(for: file, titleHint: title, artistHint: artist) {
                sidecarURL = found.url
                sidecarText = found.text
                let lrcTags = extractLRCHeaderTags(found.text)
                if title.isEmpty, let t = lrcTags.title, !t.isEmpty { title = t }
                if artist.isEmpty, let a = lrcTags.artist, !a.isEmpty, !isPlaceholderArtist(a) { artist = a }
                if album.isEmpty, let al = lrcTags.album, !al.isEmpty { album = al }
            }
        }

        // Tier 3: Smart filename parsing
        let (fnTitle, fnArtist) = parseFilenameIdentity(stem)
        if artist.isEmpty && !fnArtist.isEmpty {
            artist = fnArtist
            if title.isEmpty || LyricMatcher.normalized(title) == LyricMatcher.normalized(stem) {
                title = fnTitle
            }
        }
        // Handle embedded title that itself contains "Artist - Title" while artist is missing
        if artist.isEmpty && !title.isEmpty {
            let (splitT, splitA) = parseFilenameIdentity(title)
            if !splitA.isEmpty && !splitT.isEmpty {
                artist = splitA
                title = splitT
            }
        }
        if title.isEmpty {
            title = fnTitle.isEmpty ? stem : fnTitle
        }

        // Tier 4: Folder hierarchy inference (Artist/Album/01 Title.flac or Artist/Title.flac)
        if artist.isEmpty {
            let inferred = inferFromFolderHierarchy(file: file, watchRoot: watchRoot)
            if !inferred.artist.isEmpty {
                artist = inferred.artist
            }
            if album.isEmpty && !inferred.album.isEmpty {
                album = inferred.album
            }
        }

        let finalAccomp = isAccomp || detectAccompanimentHint(title)
        return LocalTrackMetadata(
            title: title.isEmpty ? stem : title,
            artist: artist,
            album: album,
            embeddedLyrics: embeddedLyrics,
            sidecarLyricsURL: sidecarURL,
            sidecarLyricsText: sidecarText,
            isAccompaniment: finalAccomp
        )
    }

    // MARK: - Accompaniment & Filename Intelligence

    static func detectAccompanimentHint(_ text: String) -> Bool {
        let lower = text.lowercased()
        let patterns = [
            "(伴奏)", "（伴奏）", "[伴奏]", "【伴奏】", "纯伴奏", "消音伴奏", "ktv伴奏", "原版伴奏",
            "- 伴奏", "_伴奏", " 伴奏",
            "(instrumental)", "[instrumental]", "instrumental ver", " off vocal", "(off vocal)",
            "[off vocal]", "(karaoke)", "[karaoke]", "カラオケ", "backing track"
        ]
        if patterns.contains(where: { lower.contains($0) }) { return true }
        return lower.hasSuffix("-伴奏") || lower.hasSuffix(" - instrumental")
    }

    static func isPlaceholderArtist(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || [
            "unknown", "<unknown>", "unknown artist", "various", "various artists",
            "未知歌手", "未知", "未知艺人", "群星", "本地视频", "本地音频", "未命名", "无", "-"
        ].contains(lower)
    }

    static func cleanTagValue(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return repairMojibakeIfNeeded(trimmed)
    }

    /// Parses common song filename conventions into `(title, artist)`.
    /// Strips leading track indices (`01. `, `CD1-02 `, `[03] `) and trailing quality/MV tags (`[FLAC]`, `(Hi-Res)`, `[4K]`, `(Official Video)`).
    static func parseFilenameIdentity(_ rawStem: String) -> (title: String, artist: String) {
        var s = rawStem.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading disc/track index like "CD1-01 ", "01. ", "01 - ", "01_", "1、", "[01] ", "(01) "
        s = s.replacingOccurrences(
            of: #"^(?:(?:cd|disc)\s*\d+\s*[-_.\s]+)?(?:[\[\(【（]?\d{1,3}[\]\)】）]?\s*[\.、_]\s*|\d{1,2}\s+-\s+)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Iteratively strip trailing quality/source/MV brackets like [FLAC], [Hi-Res], (320k), (Official MV), [1080P]
        let noiseRegex = #"(?i)\s*[\[\(【（][^\]\)】）]{0,24}(?:flac|hi-?res|320k|256k|192k|128k|hq|sq|lossless|24bit|16bit|48khz|96khz|master|母带|无损|极高|标准|超清|高清|蓝光|4k|1080p|720p|official\s*(?:mv|music\s*video|video|audio|lyric)|mv版|高清mv|完整版|纯享版)[^\]\)】）]{0,12}[\]\)】）]\s*$"#
        for _ in 0..<3 {
            let next = s.replacingOccurrences(of: noiseRegex, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if next == s || next.isEmpty { break }
            s = next
        }

        // Pattern A: "歌手《歌名》..." or "《歌名》- 歌手" or "歌手「歌名」"
        for (openCh, closeCh): (Character, Character) in [("《", "》"), ("「", "」")] {
            if let open = s.firstIndex(of: openCh), let close = s.firstIndex(of: closeCh), open < close {
                let inside = String(s[s.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
                let before = String(s[..<open]).trimmingCharacters(in: CharacterSet(charactersIn: " -—–·|_"))
                let after = String(s[s.index(after: close)...]).trimmingCharacters(in: CharacterSet(charactersIn: " -—–·|_"))
                if !inside.isEmpty {
                    let cleanAfter = after.replacingOccurrences(
                        of: #"(?i)^[\(\（\[\【]?(?:伴奏|纯伴奏|消音|无损|原版|官方|live|mv|off\s*vocal|inst(?:rumental)?|karaoke)[\)\）\]\】]?$"#,
                        with: "",
                        options: .regularExpression
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                    let candidateArtist = !before.isEmpty ? before : cleanAfter
                    if !candidateArtist.isEmpty && !isPlaceholderArtist(candidateArtist) && !detectAccompanimentHint(candidateArtist) {
                        return (inside, candidateArtist)
                    }
                    return (inside, "")
                }
            }
        }

        // Pattern B: spaced separators "歌手 - 歌名" / "歌手 — 歌名" / "歌手 – 歌名" / "歌手 | 歌名"
        for sep in [" - ", " — ", " – ", " ― ", "－", " | "] {
            if let range = s.range(of: sep) {
                let left = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(s[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    if left.allSatisfy(\.isNumber) {
                        return parseFilenameIdentity(right)
                    }
                    if !isPlaceholderArtist(left) {
                        return (right, left)
                    }
                }
            }
        }

        // Pattern C: tight hyphen "歌手-歌名" (very common in Chinese downloads, e.g. "周杰伦-晴天")
        let hyphenParts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if hyphenParts.count == 2 {
            let left = String(hyphenParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(hyphenParts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCJK = (left + right).unicodeScalars.contains { isCJKScalar($0) }
            if !left.isEmpty && !right.isEmpty && !left.allSatisfy(\.isNumber) && (hasCJK || (left.count >= 2 && right.count >= 2)) {
                if !isPlaceholderArtist(left) {
                    return (right, left)
                }
            }
        }

        // Pattern D: underscore "歌手_歌名" (only when clean 2-part and contains CJK or clean names)
        let underParts = s.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        if underParts.count == 2 {
            let left = String(underParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(underParts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let hasCJK = (left + right).unicodeScalars.contains { isCJKScalar($0) }
            if hasCJK && !left.isEmpty && !right.isEmpty && !left.allSatisfy(\.isNumber) && !isPlaceholderArtist(left) {
                return (right, left)
            }
        }

        return (s, "")
    }

    // MARK: - Folder Hierarchy Inference

    private static let genericFolderNames: Set<String> = [
        "music", "音乐", "downloads", "download", "下载", "desktop", "桌面", "documents", "文稿", "文档",
        "movies", "videos", "video", "影片", "视频", "mv", "audio", "音频", "media", "媒体",
        "songs", "song", "歌曲", "曲库", "新歌", "收藏", "喜欢的音乐", "我的音乐", "本地音乐", "本机媒体",
        "qqmusic", "qq音乐", "cloudmusic", "网易云音乐", "netease", "kugou", "酷狗音乐", "kwdownload", "酷我音乐",
        "apple music", "itunes", "itunes media", "media.localized", "automatically add to music",
        "ktv", "karaoke", "伴奏", "纯音乐", "无损", "flac", "mp3", "wav", "hires", "hi-res", "lossless",
        "icloud drive", "onedrive", "baidunetdisk", "百度网盘", "quark", "夸克网盘", "aliyundrive", "阿里云盘",
        "dropbox", "google drive", "nas", "shared", "public", "users", "home", "volumes", "tmp", "temp", "cache",
        "recordings", "录音", "wechat", "微信", "dingtalk", "钉钉", "tim", "qq", "ktake", "songlibrary"
    ]

    private static func isGenericFolderName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count <= 1 { return true }
        let lower = trimmed.lowercased()
        if genericFolderNames.contains(lower) { return true }
        // Bare years like "2024", "2020-2025", or disc markers like "CD1", "Disc 2"
        if trimmed.range(of: #"^(?:19|20)\d{2}(?:\s*[-~]\s*(?:19|20)\d{2})?$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(?:cd|disc|disk|vol\.?|volume)\s*\d+$"#, options: .regularExpression) != nil { return true }
        return false
    }

    private static func isDiscOrYearAlbumFolder(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.range(of: #"^(?:cd|disc|disk|vol\.?|volume)\s*\d+$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^(?:19|20)\d{2}[\s._-]+"#, options: .regularExpression) != nil { return true }
        return false
    }

    /// Infers `(artist, album)` from `.../Artist/Album/01 Title.flac` or `.../Artist - Album/01 Title.flac` or `.../Artist/01 Title.flac`.
    static func inferFromFolderHierarchy(file: URL, watchRoot: URL? = nil) -> (artist: String, album: String) {
        let parentURL = file.deletingLastPathComponent()
        let grandURL = parentURL.deletingLastPathComponent()
        let greatGrandURL = grandURL.deletingLastPathComponent()

        let watchPath = watchRoot?.resolvingSymlinksInPath().standardizedFileURL.path
        func isAtOrAboveWatchRoot(_ dir: URL) -> Bool {
            guard let watchPath else { return false }
            let p = dir.resolvingSymlinksInPath().standardizedFileURL.path
            return p == watchPath || !p.hasPrefix(watchPath + "/")
        }

        let parentName = parentURL.lastPathComponent
        let grandName = grandURL.lastPathComponent

        // Case 1: Parent is "CD1" / "Disc 2" -> step up one level (`Artist/Album/CD1/01.flac`)
        if isDiscOrYearAlbumFolder(parentName) && !isAtOrAboveWatchRoot(grandURL) {
            let albumName = grandName
            if !isAtOrAboveWatchRoot(greatGrandURL) {
                let candidateArtist = greatGrandURL.lastPathComponent
                if !isGenericFolderName(candidateArtist) && !isPlaceholderArtist(candidateArtist) {
                    return (candidateArtist, isGenericFolderName(albumName) ? "" : albumName)
                }
            }
            if !isGenericFolderName(albumName) {
                let (parsedAlbum, parsedArtist) = parseFilenameIdentity(albumName)
                if !parsedArtist.isEmpty { return (parsedArtist, parsedAlbum) }
            }
        }

        // Case 2: Parent itself is "周杰伦 - 叶惠美"
        if !isAtOrAboveWatchRoot(parentURL) && !isGenericFolderName(parentName) {
            let (parsedAlbum, parsedArtist) = parseFilenameIdentity(parentName)
            if !parsedArtist.isEmpty && !isGenericFolderName(parsedArtist) {
                return (parsedArtist, parsedAlbum)
            }
        }

        // Case 3: Grandparent is Artist & Parent is Album (e.g. `watchRoot/周杰伦/叶惠美/01 晴天.flac`)
        if !isAtOrAboveWatchRoot(grandURL) && !isGenericFolderName(grandName) && !isPlaceholderArtist(grandName) {
            if !isAtOrAboveWatchRoot(parentURL) && !isGenericFolderName(parentName) {
                return (grandName, parentName)
            }
        }

        // Case 4: Parent is Artist (e.g. `watchRoot/周杰伦/01 晴天.flac`)
        if !isAtOrAboveWatchRoot(parentURL) && !isGenericFolderName(parentName) && !isPlaceholderArtist(parentName) {
            return (parentName, "")
        }

        return ("", "")
    }

    // MARK: - Sidecar `.lrc` Matching & Header Tags

    private static func findSidecarLRC(for file: URL, titleHint: String, artistHint: String) -> (url: URL, text: String)? {
        let fm = FileManager.default
        let dir = file.deletingLastPathComponent()
        let stem = file.deletingPathExtension().lastPathComponent

        // 1. Direct same-stem `.lrc` / `.LRC`
        for ext in ["lrc", "LRC"] {
            let candidate = dir.appendingPathComponent("\(stem).\(ext)")
            if fm.fileExists(atPath: candidate.path), let text = readValidLRCText(from: candidate) {
                return (candidate, text)
            }
        }

        // 2. Normalized fuzzy stem match in same directory or sibling `Lyrics`/`歌词`/`LRC` folder
        let targetKeys: Set<String> = {
            var keys = Set<String>()
            let normStem = LyricMatcher.normalized(stem)
            if !normStem.isEmpty { keys.insert(normStem) }
            let (fnT, fnA) = parseFilenameIdentity(stem)
            let normFnT = LyricMatcher.normalized(fnT)
            if !normFnT.isEmpty { keys.insert(normFnT) }
            if !fnA.isEmpty && !fnT.isEmpty {
                keys.insert(LyricMatcher.normalized("\(fnA) \(fnT)"))
                keys.insert(LyricMatcher.normalized("\(fnT) \(fnA)"))
            }
            let normTitle = LyricMatcher.normalized(titleHint)
            if !normTitle.isEmpty {
                keys.insert(normTitle)
                if !artistHint.isEmpty {
                    keys.insert(LyricMatcher.normalized("\(artistHint) \(titleHint)"))
                    keys.insert(LyricMatcher.normalized("\(titleHint) \(artistHint)"))
                }
            }
            return keys
        }()
        guard !targetKeys.isEmpty else { return nil }

        let searchDirs = [
            dir,
            dir.appendingPathComponent("Lyrics", isDirectory: true),
            dir.appendingPathComponent("lyrics", isDirectory: true),
            dir.appendingPathComponent("歌词", isDirectory: true),
            dir.appendingPathComponent("LRC", isDirectory: true)
        ]

        for searchDir in searchDirs {
            guard let entries = try? fm.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "lrc" {
                let lrcStem = entry.deletingPathExtension().lastPathComponent
                let normLRC = LyricMatcher.normalized(lrcStem)
                if targetKeys.contains(normLRC), let text = readValidLRCText(from: entry) {
                    return (entry, text)
                }
                let (lt, la) = parseFilenameIdentity(lrcStem)
                if !lt.isEmpty && targetKeys.contains(LyricMatcher.normalized(lt)) {
                    if la.isEmpty || artistHint.isEmpty || LyricMatcher.normalized(la) == LyricMatcher.normalized(artistHint) {
                        if let text = readValidLRCText(from: entry) {
                            return (entry, text)
                        }
                    }
                }
            }
        }
        return nil
    }

    static func readValidLRCText(from url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 2_000_000 else { return nil }
        guard let text = decodeSidecarText(data),
              let parsed = try? Lyrics.parse(text),
              parsed.lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        return text
    }

    /// Decodes UTF-8 (with/without BOM), UTF-16, or GB18030 `.lrc` text cleanly.
    static func decodeSidecarText(_ data: Data) -> String? {
        let head = Array(data.prefix(3))
        if head.count >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF {
            if let s = String(data: data.dropFirst(3), encoding: .utf8) { return s }
        }
        if head.count >= 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)) {
            if let s = String(data: data, encoding: .utf16) { return s }
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let gbk = decodeGB18030(data) { return gbk }
        return String(data: data, encoding: .isoLatin1)
    }

    static func extractLRCHeaderTags(_ lrc: String) -> (title: String?, artist: String?, album: String?) {
        var title: String?
        var artist: String?
        var album: String?
        for rawLine in lrc.components(separatedBy: .newlines).prefix(20) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let inside = String(line[line.index(after: line.startIndex)..<close])
            guard let colon = inside.firstIndex(of: ":") else { continue }
            let key = String(inside[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let val = String(inside[inside.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "ti": if title == nil { title = val }
            case "ar": if artist == nil && !isPlaceholderArtist(val) { artist = val }
            case "al": if album == nil { album = val }
            default: break
            }
        }
        return (title, artist, album)
    }

    private static func normalizeEmbeddedLyrics(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512_000 else { return nil }
        guard let parsed = try? Lyrics.parse(trimmed),
              parsed.lines.filter({ !$0.text.isEmpty }).count >= 2 else { return nil }
        return trimmed
    }

    // MARK: - Fast Native Binary Tag Readers (ID3v2/v1, FLAC, MP4, OGG/Opus, WAV)

    private struct RawTagBag {
        var title: String = ""
        var artist: String = ""
        var album: String = ""
        var lyrics: String? = nil
    }

    private static func readBinaryTags(at url: URL, ext: String) -> RawTagBag {
        switch ext {
        case "mp3", "aac":
            return readID3Tags(at: url)
        case "flac":
            let flac = readFLACVorbisTags(at: url)
            if !flac.title.isEmpty || !flac.artist.isEmpty || flac.lyrics != nil { return flac }
            return readID3Tags(at: url) // Some FLAC files carry prepended ID3v2
        case "m4a", "mp4", "mov", "m4v", "alac":
            return readMP4Tags(at: url)
        case "ogg", "opus":
            return readOggOpusTags(at: url)
        case "wav", "wave":
            return readWAVTags(at: url)
        default:
            return readID3Tags(at: url)
        }
    }

    private static func readAVAssetTags(at url: URL) async -> RawTagBag {
        var bag = RawTagBag()
        let asset = AVURLAsset(url: url)
        var allItems: [AVMetadataItem] = []
        if let common = try? await asset.load(.commonMetadata) {
            allItems.append(contentsOf: common)
        }
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for fmt in formats {
                if let items = try? await asset.loadMetadata(for: fmt) {
                    allItems.append(contentsOf: items)
                }
            }
        }
        for item in allItems {
            guard let rawVal = try? await item.load(.stringValue) else { continue }
            let value = cleanTagValue(rawVal)
            guard !value.isEmpty else { continue }
            let idRaw = item.identifier?.rawValue.lowercased() ?? ""
            let keyStr = (item.key as? String)?.lowercased() ?? ""

            if bag.title.isEmpty && (item.commonKey == .commonKeyTitle
                || idRaw.contains("title") || idRaw.hasSuffix("tit2") || idRaw.hasSuffix("nam")
                || keyStr == "tit2" || keyStr == "©nam") {
                bag.title = value
            }
            if bag.artist.isEmpty && (item.commonKey == .commonKeyArtist
                || item.commonKey == .commonKeyCreator
                || item.commonKey == .commonKeyAuthor
                || idRaw.contains("artist") || idRaw.contains("performer")
                || idRaw.hasSuffix("tpe1") || idRaw.hasSuffix("tpe2") || idRaw.hasSuffix("art")
                || keyStr == "tpe1" || keyStr == "tpe2" || keyStr == "©art" || keyStr == "aart") {
                if !isPlaceholderArtist(value) { bag.artist = value }
            }
            if bag.album.isEmpty && (item.commonKey == .commonKeyAlbumName
                || idRaw.contains("album") || idRaw.hasSuffix("talb") || keyStr == "talb" || keyStr == "©alb") {
                bag.album = value
            }
            if bag.lyrics == nil && (idRaw.contains("lyrics") || idRaw.hasSuffix("uslt") || idRaw.hasSuffix("lyr")
                || keyStr == "uslt" || keyStr == "©lyr") {
                bag.lyrics = value
            }
        }
        return bag
    }

    // --- ID3v2 (v2.2 / v2.3 / v2.4) + ID3v1 ---

    private static func readID3Tags(at url: URL) -> RawTagBag {
        var bag = RawTagBag()
        guard let handle = try? FileHandle(forReadingFrom: url) else { return bag }
        defer { try? handle.close() }

        let header = handle.readData(ofLength: 10)
        if header.count == 10 && header[0] == 0x49 && header[1] == 0x44 && header[2] == 0x33 {
            let major = header[3]
            let flags = header[5]
            let tagSize = Int(syncSafe32(header, at: 6))
            if (major == 2 || major == 3 || major == 4) && tagSize > 0 {
                var offset: UInt64 = 10
                let tagEnd = min(UInt64(10 + tagSize), UInt64(10 + 16_000_000))
                // Skip extended header if present
                if (flags & 0x40) != 0 && major >= 3 {
                    let extHdr = handle.readData(ofLength: 4)
                    if extHdr.count == 4 {
                        let extSize = major == 4 ? syncSafe32(extHdr, at: 0) : bigEndian32(extHdr, at: 0)
                        // ID3v2.3 extSize excludes the 4-byte size field itself; ID3v2.4 syncsafe includes it.
                        let skipBytes: UInt64 = major == 4 ? UInt64(max(4, extSize)) : UInt64(4) + UInt64(extSize)
                        offset += skipBytes
                        try? handle.seek(toOffset: offset)
                    }
                }

                var framesRead = 0
                while offset < tagEnd && framesRead < 256 {
                    framesRead += 1
                    let frameHdrSize = major == 2 ? 6 : 10
                    guard offset + UInt64(frameHdrSize) <= tagEnd else { break }
                    let fh = handle.readData(ofLength: frameHdrSize)
                    guard fh.count == frameHdrSize else { break }
                    if fh[0] == 0 { break } // Padding

                    let frameID: String
                    let frameSize: Int
                    if major == 2 {
                        frameID = String(bytes: fh[0..<3], encoding: .ascii) ?? ""
                        frameSize = (Int(fh[3]) << 16) | (Int(fh[4]) << 8) | Int(fh[5])
                    } else {
                        frameID = String(bytes: fh[0..<4], encoding: .ascii) ?? ""
                        frameSize = Int(major == 4 ? syncSafe32(fh, at: 4) : bigEndian32(fh, at: 4))
                    }
                    offset += UInt64(frameHdrSize)
                    guard frameSize > 0, offset + UInt64(frameSize) <= tagEnd else { break }

                    let interesting: Set<String> = ["TIT2", "TT2", "TPE1", "TP1", "TPE2", "TP2", "TALB", "TAL", "USLT", "ULT", "TXXX"]
                    if interesting.contains(frameID) && frameSize <= 512_000 {
                        let payload = handle.readData(ofLength: frameSize)
                        offset += UInt64(frameSize)
                        guard payload.count == frameSize else { break }
                        parseID3Frame(id: frameID, payload: payload, into: &bag)
                    } else {
                        // Skip large frames (like APIC album art) with zero allocation
                        offset += UInt64(frameSize)
                        try? handle.seek(toOffset: offset)
                    }
                }
            }
        }

        // ID3v1 fallback (last 128 bytes)
        if bag.title.isEmpty || bag.artist.isEmpty {
            if let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value,
               fileSize >= 128,
               (try? handle.seek(toOffset: fileSize - 128)) != nil {
                let tail = handle.readData(ofLength: 128)
                if tail.count == 128 && tail[0] == 0x54 && tail[1] == 0x41 && tail[2] == 0x47 { // "TAG"
                    if bag.title.isEmpty {
                        bag.title = decodeLegacyTagBytes(tail.subdata(in: 3..<33))
                    }
                    if bag.artist.isEmpty {
                        let a = decodeLegacyTagBytes(tail.subdata(in: 33..<63))
                        if !isPlaceholderArtist(a) { bag.artist = a }
                    }
                    if bag.album.isEmpty {
                        bag.album = decodeLegacyTagBytes(tail.subdata(in: 63..<93))
                    }
                }
            }
        }

        return bag
    }

    private static func parseID3Frame(id: String, payload: Data, into bag: inout RawTagBag) {
        guard payload.count >= 2 else { return }
        let enc = payload[0]
        switch id {
        case "TIT2", "TT2":
            if bag.title.isEmpty { bag.title = decodeID3Text(payload.subdata(in: 1..<payload.count), encodingByte: enc) }
        case "TPE1", "TP1":
            let a = decodeID3Text(payload.subdata(in: 1..<payload.count), encodingByte: enc)
            if !isPlaceholderArtist(a) { bag.artist = a }
        case "TPE2", "TP2":
            if bag.artist.isEmpty {
                let a = decodeID3Text(payload.subdata(in: 1..<payload.count), encodingByte: enc)
                if !isPlaceholderArtist(a) { bag.artist = a }
            }
        case "TALB", "TAL":
            if bag.album.isEmpty { bag.album = decodeID3Text(payload.subdata(in: 1..<payload.count), encodingByte: enc) }
        case "USLT", "ULT":
            // Format: [encoding:1][lang:3][content descriptor\0(\0)][lyrics text]
            guard payload.count > 5 else { return }
            let rest = payload.subdata(in: 4..<payload.count)
            let isUTF16 = (enc == 1 || enc == 2)
            let lyricBytes = stripNullTerminatedPrefix(rest, utf16: isUTF16)
            let text = decodeID3Text(lyricBytes, encodingByte: enc)
            if !text.isEmpty && (bag.lyrics == nil || text.count > (bag.lyrics?.count ?? 0)) {
                bag.lyrics = text
            }
        case "TXXX":
            let rest = payload.subdata(in: 1..<payload.count)
            let isUTF16 = (enc == 1 || enc == 2)
            let (descBytes, valBytes) = splitNullTerminated(rest, utf16: isUTF16)
            let desc = decodeID3Text(descBytes, encodingByte: enc).uppercased()
            if desc.contains("LYRIC") {
                let text = decodeID3Text(valBytes, encodingByte: enc)
                if !text.isEmpty && (bag.lyrics == nil || text.count > (bag.lyrics?.count ?? 0)) {
                    bag.lyrics = text
                }
            }
        default:
            break
        }
    }

    // --- FLAC Vorbis Comments ---

    private static func readFLACVorbisTags(at url: URL) -> RawTagBag {
        var bag = RawTagBag()
        guard let handle = try? FileHandle(forReadingFrom: url) else { return bag }
        defer { try? handle.close() }
        guard handle.readData(ofLength: 4) == Data("fLaC".utf8) else { return bag }

        var isLast = false
        var safety = 0
        while !isLast && safety < 32 {
            safety += 1
            let hdr = handle.readData(ofLength: 4)
            guard hdr.count == 4 else { break }
            isLast = (hdr[0] & 0x80) != 0
            let blockType = hdr[0] & 0x7F
            let blockLen = (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            guard blockLen >= 0 && blockLen <= 4_194_304 else { break }
            if blockType == 4 {
                let payload = handle.readData(ofLength: blockLen)
                if payload.count == blockLen {
                    parseVorbisCommentPayload(payload, into: &bag)
                }
                break
            } else {
                try? handle.seek(toOffset: handle.offsetInFile + UInt64(blockLen))
            }
        }
        return bag
    }

    private static func parseVorbisCommentPayload(_ payload: Data, into bag: inout RawTagBag) {
        var offset = 0
        func readU32LE() -> Int? {
            guard offset + 4 <= payload.count else { return nil }
            let v = Int(payload[offset])
                | (Int(payload[offset + 1]) << 8)
                | (Int(payload[offset + 2]) << 16)
                | (Int(payload[offset + 3]) << 24)
            offset += 4
            return v
        }
        guard let vendorLen = readU32LE(), vendorLen >= 0, offset + vendorLen <= payload.count else { return }
        offset += vendorLen
        guard let count = readU32LE(), count >= 0 && count <= 512 else { return }
        for _ in 0..<count {
            guard let len = readU32LE(), len >= 0, offset + len <= payload.count else { break }
            let slice = payload.subdata(in: offset..<(offset + len))
            offset += len
            guard let entry = String(data: slice, encoding: .utf8) ?? decodeGB18030(slice),
                  let eq = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<eq]).uppercased()
            let val = String(entry[entry.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "TITLE": if bag.title.isEmpty { bag.title = val }
            case "ARTIST": if !isPlaceholderArtist(val) { bag.artist = val }
            case "ALBUMARTIST", "PERFORMER": if bag.artist.isEmpty && !isPlaceholderArtist(val) { bag.artist = val }
            case "ALBUM": if bag.album.isEmpty { bag.album = val }
            case "LYRICS", "UNSYNCEDLYRICS", "SYNCEDLYRICS":
                if bag.lyrics == nil || val.count > (bag.lyrics?.count ?? 0) { bag.lyrics = val }
            default: break
            }
        }
    }

    // --- OGG / Opus Vorbis Comment Header ---

    private static func readOggOpusTags(at url: URL) -> RawTagBag {
        var bag = RawTagBag()
        guard let handle = try? FileHandle(forReadingFrom: url) else { return bag }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 65_536)
        guard data.count > 32 else { return bag }
        let markers: [Data] = [Data("OpusTags".utf8), Data([0x03, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73])]
        for marker in markers {
            if let range = data.range(of: marker) {
                let sub = data.subdata(in: range.upperBound..<data.count)
                parseVorbisCommentPayload(sub, into: &bag)
                break
            }
        }
        return bag
    }

    // --- MP4 / M4A / MOV Atom Parser (skips `mdat` via seek) ---

    private static func readMP4Tags(at url: URL) -> RawTagBag {
        var bag = RawTagBag()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              let handle = try? FileHandle(forReadingFrom: url) else { return bag }
        defer { try? handle.close() }

        func walkBoxes(start: UInt64, end: UInt64, depth: Int) {
            guard depth < 6 else { return }
            var pos = start
            var steps = 0
            while pos + 8 <= end && steps < 128 {
                steps += 1
                guard (try? handle.seek(toOffset: pos)) != nil else { break }
                let hdr = handle.readData(ofLength: 8)
                guard hdr.count == 8 else { break }
                var size = UInt64(bigEndian32(hdr, at: 0))
                let typeBytes = Array(hdr[4..<8])
                var headerLen: UInt64 = 8
                if size == 1 {
                    let ext = handle.readData(ofLength: 8)
                    guard ext.count == 8 else { break }
                    size = bigEndian64(ext, at: 0)
                    headerLen = 16
                } else if size == 0 {
                    size = end - pos
                }
                guard size >= headerLen, size <= end - pos else { break }
                let boxEnd = pos + size
                let fourCC = String(bytes: typeBytes, encoding: .isoLatin1) ?? ""

                if fourCC == "moov" || fourCC == "udta" || fourCC == "ilst" {
                    walkBoxes(start: pos + headerLen, end: boxEnd, depth: depth + 1)
                } else if fourCC == "meta" {
                    // FullBox: skip 4 bytes version+flags before child atoms
                    if pos + headerLen + 4 <= boxEnd {
                        walkBoxes(start: pos + headerLen + 4, end: boxEnd, depth: depth + 1)
                    }
                } else if typeBytes == [0xA9, 0x6E, 0x61, 0x6D] // ©nam
                       || typeBytes == [0xA9, 0x41, 0x52, 0x54] // ©ART
                       || fourCC == "aART"
                       || typeBytes == [0xA9, 0x61, 0x6C, 0x62] // ©alb
                       || typeBytes == [0xA9, 0x6C, 0x79, 0x72] // ©lyr
                {
                    let bodyLen = Int(min(boxEnd - (pos + headerLen), 512_000))
                    if bodyLen > 16 {
                        let body = handle.readData(ofLength: bodyLen)
                        if let text = extractMP4DataAtomText(body) {
                            if typeBytes == [0xA9, 0x6E, 0x61, 0x6D] && bag.title.isEmpty {
                                bag.title = text
                            } else if typeBytes == [0xA9, 0x41, 0x52, 0x54] && !isPlaceholderArtist(text) {
                                bag.artist = text
                            } else if fourCC == "aART" && bag.artist.isEmpty && !isPlaceholderArtist(text) {
                                bag.artist = text
                            } else if typeBytes == [0xA9, 0x61, 0x6C, 0x62] && bag.album.isEmpty {
                                bag.album = text
                            } else if typeBytes == [0xA9, 0x6C, 0x79, 0x72] && bag.lyrics == nil {
                                bag.lyrics = text
                            }
                        }
                    }
                }
                pos = boxEnd
            }
        }

        walkBoxes(start: 0, end: fileSize, depth: 0)
        return bag
    }

    private static func extractMP4DataAtomText(_ body: Data) -> String? {
        var pos = 0
        while pos + 16 <= body.count {
            let size = Int(bigEndian32(body, at: pos))
            guard size >= 16, pos + size <= body.count else { break }
            let fourCC = String(bytes: body[(pos + 4)..<(pos + 8)], encoding: .isoLatin1)
            if fourCC == "data" {
                let textData = body.subdata(in: (pos + 16)..<(pos + size))
                let text = String(data: textData, encoding: .utf8) ?? decodeGB18030(textData)
                return text?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            pos += size
        }
        return nil
    }

    // --- RIFF WAV LIST/INFO Reader (skips `data` via seek) ---

    private static func readWAVTags(at url: URL) -> RawTagBag {
        var bag = RawTagBag()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              let handle = try? FileHandle(forReadingFrom: url) else { return bag }
        defer { try? handle.close() }

        let hdr = handle.readData(ofLength: 12)
        guard hdr.count == 12,
              String(bytes: hdr[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: hdr[8..<12], encoding: .ascii) == "WAVE" else { return bag }

        var pos: UInt64 = 12
        var steps = 0
        while pos + 8 <= fileSize && steps < 64 {
            steps += 1
            guard (try? handle.seek(toOffset: pos)) != nil else { break }
            let ch = handle.readData(ofLength: 8)
            guard ch.count == 8 else { break }
            let id = String(bytes: ch[0..<4], encoding: .ascii) ?? ""
            let sz = UInt64(littleEndian32(ch, at: 4))
            pos += 8
            guard pos + sz <= fileSize else { break }
            if id == "LIST" && sz >= 4 && sz <= 131_072 {
                let listData = handle.readData(ofLength: Int(sz))
                if listData.count >= 4, String(bytes: listData[0..<4], encoding: .ascii) == "INFO" {
                    var sub = 4
                    while sub + 8 <= listData.count {
                        let sid = String(bytes: listData[sub..<(sub + 4)], encoding: .ascii) ?? ""
                        let ssz = Int(littleEndian32(listData, at: sub + 4))
                        sub += 8
                        guard ssz >= 0 && sub + ssz <= listData.count else { break }
                        let val = decodeLegacyTagBytes(listData.subdata(in: sub..<(sub + ssz)))
                        if sid == "INAM" && bag.title.isEmpty { bag.title = val }
                        if sid == "IART" && bag.artist.isEmpty && !isPlaceholderArtist(val) { bag.artist = val }
                        if sid == "IPRD" && bag.album.isEmpty { bag.album = val }
                        sub += ssz + (ssz & 1)
                    }
                }
            }
            pos += sz + (sz & 1)
        }
        return bag
    }

    // MARK: - Encoding & GBK Recovery Helpers

    private static func decodeGB18030(_ data: Data) -> String? {
        let cfEnc = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
        return String(data: data, encoding: nsEnc)
    }

    private static func decodeLegacyTagBytes(_ raw: Data) -> String {
        let trimmed = raw.prefix { $0 != 0 }
        guard !trimmed.isEmpty else { return "" }
        let data = Data(trimmed)
        if let utf8 = String(data: data, encoding: .utf8), !utf8.contains("\u{FFFD}") {
            return utf8.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let bytes = Array(data)
        let hasAdjacentHigh = zip(bytes, bytes.dropFirst()).contains { $0 >= 0x80 && $1 >= 0x80 }
        if hasAdjacentHigh, let gbk = decodeGB18030(data),
           gbk.unicodeScalars.contains(where: { isCJKScalar($0) }) {
            return gbk.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (String(data: data, encoding: .isoLatin1) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeID3Text(_ data: Data, encodingByte: UInt8) -> String {
        switch encodingByte {
        case 0x00: // ISO-8859-1 (frequently GBK in Chinese MP3s)
            return decodeLegacyTagBytes(data)
        case 0x01: // UTF-16 with BOM
            return (String(data: data, encoding: .utf16) ?? String(data: data, encoding: .utf16LittleEndian) ?? "")
                .replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        case 0x02: // UTF-16BE
            return (String(data: data, encoding: .utf16BigEndian) ?? "")
                .replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        case 0x03: // UTF-8
            return (String(data: data, encoding: .utf8) ?? decodeLegacyTagBytes(data))
                .replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return decodeLegacyTagBytes(data)
        }
    }

    /// Recovers strings like `"ÖÜ½ÜÂ×"` (GBK bytes mistakenly decoded as ISO-8859-1 by AVFoundation).
    static func repairMojibakeIfNeeded(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        var highCount = 0
        for s in value.unicodeScalars {
            if s.value > 0xFF { return value } // Already contains real non-Latin1 Unicode (e.g. CJK)
            if s.value >= 0x80 { highCount += 1 }
        }
        guard highCount >= 2, let latinBytes = value.data(using: .isoLatin1) else { return value }
        if let utf8 = String(data: latinBytes, encoding: .utf8),
           utf8.unicodeScalars.contains(where: { isCJKScalar($0) }) {
            return utf8
        }
        // Valid GBK/GB2312 Chinese strings always contain adjacent high-byte pairs (>= 0x80),
        // whereas legitimate Western Latin-1 strings (e.g. "Déjà vu", "Mötley Crüe") have isolated accented bytes between ASCII letters.
        let bytes = Array(latinBytes)
        let hasAdjacentHigh = zip(bytes, bytes.dropFirst()).contains { $0 >= 0x80 && $1 >= 0x80 }
        if hasAdjacentHigh,
           let gbk = decodeGB18030(latinBytes),
           gbk.unicodeScalars.contains(where: { isCJKScalar($0) }),
           !gbk.contains("\u{FFFD}") {
            return gbk
        }
        return value
    }

    private static func stripNullTerminatedPrefix(_ data: Data, utf16: Bool) -> Data {
        splitNullTerminated(data, utf16: utf16).1
    }

    private static func splitNullTerminated(_ data: Data, utf16: Bool) -> (Data, Data) {
        if utf16 {
            var i = 0
            while i + 1 < data.count {
                if data[i] == 0 && data[i + 1] == 0 {
                    return (data.subdata(in: 0..<i), data.subdata(in: (i + 2)..<data.count))
                }
                i += 2
            }
            return (Data(), data)
        } else {
            if let idx = data.firstIndex(of: 0) {
                return (data.subdata(in: 0..<idx), data.subdata(in: (idx + 1)..<data.count))
            }
            return (Data(), data)
        }
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }

    private static func syncSafe32(_ data: Data, at i: Int) -> UInt32 {
        (UInt32(data[i] & 0x7F) << 21)
            | (UInt32(data[i + 1] & 0x7F) << 14)
            | (UInt32(data[i + 2] & 0x7F) << 7)
            | UInt32(data[i + 3] & 0x7F)
    }

    private static func bigEndian32(_ data: Data, at i: Int) -> UInt32 {
        (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16) | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    private static func bigEndian64(_ data: Data, at i: Int) -> UInt64 {
        (UInt64(bigEndian32(data, at: i)) << 32) | UInt64(bigEndian32(data, at: i + 4))
    }

    private static func littleEndian32(_ data: Data, at i: Int) -> UInt32 {
        UInt32(data[i]) | (UInt32(data[i + 1]) << 8) | (UInt32(data[i + 2]) << 16) | (UInt32(data[i + 3]) << 24)
    }

    // MARK: - Fast Local Embedded Cover Art Extractor (0 network, < 1 ms)

    /// Extracts embedded JPEG/PNG artwork from ID3v2 (`APIC`), FLAC (`PICTURE` block 6), or MP4 (`covr`) without decoding audio.
    static func extractEmbeddedArtwork(at url: URL) -> Data? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mp3", "aac": return extractID3Artwork(at: url)
        case "flac": return extractFLACArtwork(at: url) ?? extractID3Artwork(at: url)
        case "m4a", "mp4", "mov", "m4v", "alac": return extractMP4Artwork(at: url)
        default: return extractID3Artwork(at: url)
        }
    }

    /// Extracts local artwork without network: embedded audio tag first, then sibling cover files (`<stem>.jpg`, `cover.jpg`, `folder.jpg`, etc.).
    static func extractLocalArtwork(at url: URL) -> Data? {
        if let embedded = extractEmbeddedArtwork(at: url) { return embedded }
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        let names = [
            "\(stem).jpg", "\(stem).jpeg", "\(stem).png",
            "cover.jpg", "cover.jpeg", "cover.png",
            "folder.jpg", "folder.jpeg", "folder.png",
            "front.jpg", "front.png"
        ]
        for name in names {
            let candidate = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: candidate.path),
                  let attrs = try? fm.attributesOfItem(atPath: candidate.path),
                  let sz = (attrs[.size] as? NSNumber)?.intValue,
                  sz >= 512 && sz <= 2_500_000,
                  let data = try? Data(contentsOf: candidate),
                  isValidImageHeader(data) else { continue }
            return data
        }
        return nil
    }

    private static func isValidImageHeader(_ data: Data) -> Bool {
        guard data.count >= 512 && data.count <= 2_500_000 else { return false }
        let head = Array(data.prefix(4))
        // JPEG FF D8 FF or PNG 89 50 4E 47
        if head.count >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF { return true }
        if head.count >= 4 && head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E && head[3] == 0x47 { return true }
        return false
    }

    private static func extractID3Artwork(at url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let hdr = h.readData(ofLength: 10)
        guard hdr.count == 10, hdr[0] == 0x49, hdr[1] == 0x44, hdr[2] == 0x33 else { return nil }
        let major = hdr[3]; let flags = hdr[5]
        let tagSize = Int(syncSafe32(hdr, at: 6))
        guard (major == 3 || major == 4), tagSize > 0 else { return nil }
        var off: UInt64 = 10
        let tagEnd = min(UInt64(10 + tagSize), UInt64(10 + 16_000_000))
        if (flags & 0x40) != 0 {
            let eh = h.readData(ofLength: 4)
            if eh.count == 4 {
                let extSize = major == 4 ? syncSafe32(eh, at: 0) : bigEndian32(eh, at: 0)
                off += major == 4 ? UInt64(max(4, extSize)) : UInt64(4) + UInt64(extSize)
                try? h.seek(toOffset: off)
            }
        }
        for _ in 0..<256 where off + 10 <= tagEnd {
            let fh = h.readData(ofLength: 10)
            guard fh.count == 10, fh[0] != 0 else { break }
            let id = String(bytes: fh[0..<4], encoding: .ascii) ?? ""
            let sz = Int(major == 4 ? syncSafe32(fh, at: 4) : bigEndian32(fh, at: 4))
            off += 10
            guard sz > 0, off + UInt64(sz) <= tagEnd else { break }
            if id == "APIC" && sz <= 2_500_000 {
                let p = h.readData(ofLength: sz)
                off += UInt64(sz)
                if p.count == sz, p.count > 16, let mimeEnd = p[1...].firstIndex(of: 0) {
                    let enc = p[0]
                    let descStart = mimeEnd + 2
                    if descStart < p.count {
                        let (_, img) = splitNullTerminated(p.subdata(in: descStart..<p.count), utf16: enc == 1 || enc == 2)
                        if isValidImageHeader(img) { return img }
                    }
                }
            } else {
                off += UInt64(sz)
                try? h.seek(toOffset: off)
            }
        }
        return nil
    }

    private static func extractFLACArtwork(at url: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url), h.readData(ofLength: 4) == Data("fLaC".utf8) else { return nil }
        defer { try? h.close() }
        var isLast = false
        for _ in 0..<32 where !isLast {
            let hdr = h.readData(ofLength: 4)
            guard hdr.count == 4 else { break }
            isLast = (hdr[0] & 0x80) != 0
            let type = hdr[0] & 0x7F
            let len = (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            guard len >= 0 && len <= 4_194_304 else { break }
            if type == 6 && len <= 2_500_000 {
                let p = h.readData(ofLength: len)
                guard p.count == len, p.count > 32 else { return nil }
                var o = 4 // picType
                let mimeLen = Int(bigEndian32(p, at: o)); o += 4 + mimeLen
                guard o + 4 <= p.count else { return nil }
                let descLen = Int(bigEndian32(p, at: o)); o += 4 + descLen + 16 // width, height, depth, colors
                guard o + 4 <= p.count else { return nil }
                let imgLen = Int(bigEndian32(p, at: o)); o += 4
                guard imgLen > 512, o + imgLen <= p.count else { return nil }
                let img = p.subdata(in: o..<(o + imgLen))
                return isValidImageHeader(img) ? img : nil
            } else {
                try? h.seek(toOffset: h.offsetInFile + UInt64(len))
            }
        }
        return nil
    }

    private static func extractMP4Artwork(at url: URL) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var found: Data? = nil
        func walk(_ start: UInt64, _ end: UInt64, _ depth: Int) {
            guard found == nil, depth < 6 else { return }
            var pos = start
            for _ in 0..<128 where pos + 8 <= end && found == nil {
                guard (try? h.seek(toOffset: pos)) != nil else { break }
                let hdr = h.readData(ofLength: 8); guard hdr.count == 8 else { break }
                var size = UInt64(bigEndian32(hdr, at: 0)); var hlen: UInt64 = 8
                let cc = String(bytes: hdr[4..<8], encoding: .isoLatin1) ?? ""
                if size == 1 {
                    let ext = h.readData(ofLength: 8); guard ext.count == 8 else { break }
                    size = bigEndian64(ext, at: 0); hlen = 16
                } else if size == 0 { size = end - pos }
                guard size >= hlen, size <= end - pos else { break }
                let boxEnd = pos + size
                if cc == "moov" || cc == "udta" || cc == "ilst" { walk(pos + hlen, boxEnd, depth + 1) }
                else if cc == "meta" { if pos + hlen + 4 <= boxEnd { walk(pos + hlen + 4, boxEnd, depth + 1) } }
                else if cc == "covr" {
                    let bl = Int(min(boxEnd - (pos + hlen), 2_500_000))
                    if bl > 16 {
                        let body = h.readData(ofLength: bl)
                        var p = 0
                        while p + 16 <= body.count {
                            let s = Int(bigEndian32(body, at: p)); guard s >= 16, p + s <= body.count else { break }
                            if String(bytes: body[(p + 4)..<(p + 8)], encoding: .isoLatin1) == "data" {
                                let img = body.subdata(in: (p + 16)..<(p + s))
                                if isValidImageHeader(img) { found = img }
                                break
                            }
                            p += s
                        }
                    }
                }
                pos = boxEnd
            }
        }
        walk(0, fileSize, 0)
        return found
    }

    // MARK: - Common Music Folder Discovery (macOS)

    struct SuggestedFolder: Identifiable, Equatable {
        let label: String
        let path: String
        var id: String { path }
        var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    }

    static func discoverCommonMusicFolders() -> [SuggestedFolder] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [(String, URL)] = [
            ("音乐 (Music)", home.appendingPathComponent("Music")),
            ("下载 (Downloads)", home.appendingPathComponent("Downloads")),
            ("影片 / MV (Movies)", home.appendingPathComponent("Movies")),
            ("Apple Music 媒体库", home.appendingPathComponent("Music/Music/Media.localized/Music")),
            ("QQ 音乐下载", home.appendingPathComponent("Music/QQMusic")),
            ("网易云音乐", home.appendingPathComponent("Music/网易云音乐")),
            ("CloudMusic", home.appendingPathComponent("Music/CloudMusic")),
            ("酷狗音乐", home.appendingPathComponent("Music/KuGou"))
        ]
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [SuggestedFolder] = []
        for (label, url) in candidates {
            let std = url.resolvingSymlinksInPath().standardizedFileURL
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue, seen.insert(std.path).inserted {
                result.append(SuggestedFolder(label: label, path: std.path))
            }
        }
        return result
    }
}

// MARK: - KTV-Style Pinyin Full & Initials Search Index (100% Offline, Cached)

enum PinyinSearch {
    private struct Key {
        let folded: String
        let pinyinFull: String
        let pinyinInitials: String
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: Key] = [:]

    private static func key(for raw: String) -> Key {
        cacheLock.lock()
        if let hit = cache[raw] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let simplified = raw.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? raw
        let folded = simplified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)

        let hasCJK = simplified.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
        }
        var full = ""
        var initials = ""
        if hasCJK {
            let mutable = NSMutableString(string: simplified)
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            let latin = (mutable as String).lowercased()
            let tokens = latin.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber) })
            full = tokens.joined()
            initials = tokens.compactMap { $0.first }.map(String.init).joined()
        } else {
            let compact = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
            full = compact
            initials = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).compactMap { $0.first }.map(String.init).joined()
        }

        let computed = Key(folded: folded, pinyinFull: full, pinyinInitials: initials)
        cacheLock.lock()
        if cache.count > 8000 { cache.removeAll(keepingCapacity: true) }
        cache[raw] = computed
        cacheLock.unlock()
        return computed
    }

    static func matches(query: String, in fields: [String]) -> Bool {
        let simplifiedQuery = query.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? query
        let tokens = simplifiedQuery
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return true }
        let keys = fields.filter { !$0.isEmpty }.map { key(for: $0) }
        return tokens.allSatisfy { token in
            let asciiToken = token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            return keys.contains { k in
                if k.folded.contains(token) { return true }
                if asciiToken {
                    if k.pinyinInitials.contains(token) { return true }
                    if k.pinyinFull.contains(token) { return true }
                }
                return false
            }
        }
    }
}
