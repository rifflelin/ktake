import Foundation
import AVFoundation

enum AudioContainerSniffer {
    private static let aliasLock = NSLock()
    private struct CacheEntry {
        let mtime: TimeInterval
        let size: UInt64
        let url: URL
    }
    private static var openableCache: [String: CacheEntry] = [:]
    private static let isoBMFFExtensions: Set<String> = ["m4a", "mp4", "m4v", "mov", "3gp", "mp4a", "m4b"]

    /// Sniffs actual container magic bytes (M4A/MP4, FLAC, WAV, OGG, ADTS AAC, MP3)
    /// so mislabeled files (e.g. raw ADTS AAC `FF F1` saved as `.mp3`) get their real format.
    static func sniffExtension(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 12)
        guard header.count >= 12 else { return nil }
        let b = [UInt8](header)
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return "m4a" }
        if b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43 { return "flac" }
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x41 && b[10] == 0x56 && b[11] == 0x45 { return "wav" }
        if b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53 { return "ogg" }
        if b[0] == 0xFF && (b[1] & 0xF6) == 0xF0 { return "aac" } // ADTS AAC (FF F0/F1/F8/F9)
        if b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33 { // ID3v2 tag — inspect payload sync
            let tagSize = (UInt64(b[6] & 0x7F) << 21) | (UInt64(b[7] & 0x7F) << 14) | (UInt64(b[8] & 0x7F) << 7) | UInt64(b[9] & 0x7F)
            if (try? handle.seek(toOffset: 10 + tagSize)) != nil {
                let next = handle.readData(ofLength: 2)
                if next.count == 2 {
                    let p = [UInt8](next)
                    if p[0] == 0xFF && (p[1] & 0xF6) == 0xF0 { return "aac" }
                }
            }
            return "mp3"
        }
        if b[0] == 0xFF && (b[1] & 0xE0) == 0xE0 && (b[1] & 0x06) != 0x00 && (b[1] & 0x18) != 0x08 {
            return "mp3"
        }
        return nil
    }

    private static func isCompatibleExtension(_ ext: String, forSniffed trueExt: String) -> Bool {
        if ext == trueExt { return true }
        // AVFoundation natively opens all ISO BMFF (`ftyp`) containers (.mp4, .mov, .m4v, .m4a, etc.)
        // without needing an `.m4a` alias or cross-volume file copy.
        if trueExt == "m4a" && isoBMFFExtensions.contains(ext) { return true }
        return false
    }

    /// Returns an AVAudioFile-friendly URL: if magic bytes disagree with the path extension,
    /// returns a thread-safe hard-linked (or symlinked across volumes) alias carrying the true extension.
    static func openableURL(for url: URL) -> URL {
        let fm = FileManager.default
        let path = url.path
        let srcAttrs = try? fm.attributesOfItem(atPath: path)
        let srcMtime = (srcAttrs?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let srcSize = (srcAttrs?[.size] as? UInt64) ?? 0

        aliasLock.lock()
        if let cached = openableCache[path], cached.mtime == srcMtime, cached.size == srcSize,
           (cached.url == url || fm.fileExists(atPath: cached.url.path)) {
            aliasLock.unlock()
            return cached.url
        }
        aliasLock.unlock()

        func cacheAndReturn(_ resolved: URL) -> URL {
            aliasLock.lock()
            if openableCache.count > 2048 { openableCache.removeAll(keepingCapacity: true) }
            openableCache[path] = CacheEntry(mtime: srcMtime, size: srcSize, url: resolved)
            aliasLock.unlock()
            return resolved
        }

        let currentExt = url.pathExtension.lowercased()
        guard let trueExt = sniffExtension(at: url),
              !isCompatibleExtension(currentExt, forSniffed: trueExt) else {
            return cacheAndReturn(url)
        }

        aliasLock.lock()
        defer { aliasLock.unlock() }

        let cacheDir = fm.temporaryDirectory.appendingPathComponent("ktake_audio_alias", isDirectory: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let parentTag = url.deletingLastPathComponent().lastPathComponent
        let baseName = url.deletingPathExtension().lastPathComponent
        let safePrefix = parentTag.isEmpty ? "" : "\(parentTag)_"
        let alias = cacheDir.appendingPathComponent("\(safePrefix)\(baseName).\(trueExt)")

        if fm.fileExists(atPath: alias.path),
           let dstAttrs = try? fm.attributesOfItem(atPath: alias.path) {
            let srcInode = srcAttrs?[.systemFileNumber] as? UInt64
            let dstInode = dstAttrs[.systemFileNumber] as? UInt64
            let dstSize = dstAttrs[.size] as? UInt64
            if (srcInode != nil && srcInode == dstInode) || (srcSize > 0 && dstSize == srcSize) {
                openableCache[path] = CacheEntry(mtime: srcMtime, size: srcSize, url: alias)
                return alias
            }
        }

        try? fm.removeItem(at: alias)
        do {
            try fm.linkItem(at: url, to: alias)
            openableCache[path] = CacheEntry(mtime: srcMtime, size: srcSize, url: alias)
            return alias
        } catch {
            // Cross-volume (e.g. external drive / NAS -> /tmp): prefer zero-copy symlink before copying.
            if (try? fm.createSymbolicLink(at: alias, withDestinationURL: url)) != nil,
               (try? AVAudioFile(forReading: alias)) != nil {
                openableCache[path] = CacheEntry(mtime: srcMtime, size: srcSize, url: alias)
                return alias
            }
            try? fm.removeItem(at: alias)
            try? fm.copyItem(at: url, to: alias)
            let finalURL = fm.fileExists(atPath: alias.path) ? alias : url
            openableCache[path] = CacheEntry(mtime: srcMtime, size: srcSize, url: finalURL)
            return finalURL
        }
    }
}

enum LibraryImporter {
    static let catalogLock = NSLock()

    /// Entries whose audio folder was trashed remain ignored by `refreshLibrary()` — duplicate detection must skip them too.
    private static func isAvailable(_ song: LibrarySong, in library: SongLibrary) -> Bool {
        audioFileURL(for: song, in: library) != nil
    }

    private static let knownAudioExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "aif", "aiff", "caf", "ogg", "opus", "alac", "wma", "audio"
    ]

    /// Resolves the actual audio file on disk for any song (including legacy cached `Playback.*` folders).
    static func audioFileURL(for song: LibrarySong, in library: SongLibrary) -> URL? {
        if let direct = try? library.url(song.accompaniment) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), !isDir.boolValue {
                return direct
            }
        }
        let relativeDir = "Songs/\(song.id)"
        if let dir = try? library.url(relativeDir),
           let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           let cached = entries.first(where: {
               $0.deletingPathExtension().lastPathComponent == "Playback"
                   && knownAudioExtensions.contains($0.pathExtension.lowercased())
           }) {
            return cached
        }
        return nil
    }

    /// Finds an existing live song whose audio file matches `fingerprint` (fast `fp1:` or legacy full SHA-256),
    /// lazily backfilling fast fingerprints on existing entries without full-file reads.
    private static func findByAudioHash(
        _ fingerprint: String,
        in library: SongLibrary,
        songs: inout [LibrarySong],
        mutated: inout Bool
    ) -> LibrarySong? {
        guard !fingerprint.isEmpty else { return nil }
        let isFast = fingerprint.hasPrefix("fp1:")
        for i in songs.indices {
            let song = songs[i]
            guard isAvailable(song, in: library) else { continue }
            if let stored = song.audioSha256, !stored.isEmpty {
                if stored == fingerprint { return song }
                // Legacy entry has full SHA-256 while we are checking fast fp1: compute fast fp1 (< 0.3ms) to match
                if isFast && !stored.hasPrefix("fp1:"),
                   let url = audioFileURL(for: song, in: library),
                   let fp = AudioMetadataReader.fastFingerprint(of: url), fp == fingerprint {
                    return song
                }
                continue
            }
            if let url = audioFileURL(for: song, in: library),
               let computed = isFast ? AudioMetadataReader.fastFingerprint(of: url) : LibrarySong.sha256Hex(of: url) {
                songs[i].audioSha256 = computed
                mutated = true
                if computed == fingerprint { return songs[i] }
            }
        }
        return nil
    }

    static func writeCatalog(_ songs: [LibrarySong], to root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(SongLibrary.Catalog(version: 1, songs: songs))
            .write(to: root.appendingPathComponent("catalog.json"), options: .atomic)
    }

    /// Checks whether any available song in `catalog.json` already has the exact same audio SHA-256.
    static func existingSong(matchingAudioSha256 sha256: String, root: URL) throws -> LibrarySong? {
        guard !sha256.isEmpty,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return nil }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        var mutated = false
        let match = findByAudioHash(sha256, in: library, songs: &songs, mutated: &mutated)
        if mutated { try? writeCatalog(songs, to: root) }
        return match
    }

    /// Backfills `audioSha256` on an existing catalog entry (e.g. legacy lazy music-dl song after first download).
    static func recordAudioSha256(_ sha256: String, for songID: String, root: URL) {
        guard !sha256.isEmpty,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return }
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }), songs[idx].audioSha256 != sha256 else { return }
        songs[idx].audioSha256 = sha256
        try? writeCatalog(songs, to: root)
    }

    /// Updates scraped metadata (`title`, `artist`, `album`) and/or caches compact `cover.jpg` inside `Songs/<id>/`
    /// without ever modifying the user's original external media file.
    @discardableResult
    static func applyScrapedMetadata(
        songID: String,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        artworkData: Data? = nil,
        root: URL
    ) -> LibrarySong? {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return nil }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return nil }
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }) else { return nil }
        var song = songs[idx]
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { song.title = t }
        if let a = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty { song.artist = a }
        if let rawAl = album {
            let al = rawAl.trimmingCharacters(in: .whitespacesAndNewlines)
            song.album = al.isEmpty ? nil : al
        }
        if let art = artworkData, art.count >= 512 && art.count <= 2_500_000 {
            let isJpeg = art[0] == 0xFF && art[1] == 0xD8
            let isPng = art.count >= 4 && art[0] == 0x89 && art[1] == 0x50 && art[2] == 0x4E && art[3] == 0x47
            let isWebp = art.count >= 12 && art[0] == 0x52 && art[1] == 0x49 && art[2] == 0x46 && art[3] == 0x46
                && art[8] == 0x57 && art[9] == 0x45 && art[10] == 0x42 && art[11] == 0x50
            let isGif = art.count >= 4 && art[0] == 0x47 && art[1] == 0x49 && art[2] == 0x46 && art[3] == 0x38
            if isJpeg || isPng || isWebp || isGif {
                let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let ext = isPng ? "png" : (isWebp ? "webp" : (isGif ? "gif" : "jpg"))
                let rel = "Songs/\(songID)/cover.\(ext)"
                if (try? art.write(to: root.appendingPathComponent(rel), options: .atomic)) != nil {
                    // Clean up previous cover file if extension changed (e.g., cover.jpg -> cover.png)
                    for oldExt in ["jpg", "jpeg", "png", "webp", "gif"] where oldExt != ext {
                        try? FileManager.default.removeItem(at: folder.appendingPathComponent("cover.\(oldExt)"))
                    }
                    song.artwork = rel
                }
            }
        }
        songs[idx] = song
        try? writeCatalog(songs, to: root)
        return song
    }

    /// Evicts locally downloaded Baidu cloud audio/video cache files while preserving cloud catalog entries.
    static func evictBaiduLocalCache(root: URL) -> (evictedCount: Int, freedBytes: Int64) {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else {
            return (0, 0)
        }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return (0, 0) }
        var songs = library.songs
        let fm = FileManager.default
        var evicted = 0
        var freed: Int64 = 0
        for i in songs.indices {
            guard songs[i].cloudRef?.provider == "baidu_netdisk", !songs[i].accompaniment.isEmpty else { continue }
            if let audioURL = try? library.url(songs[i].accompaniment), fm.fileExists(atPath: audioURL.path) {
                let sz = (try? fm.attributesOfItem(atPath: audioURL.path)[.size] as? Int64) ?? 0
                if (try? fm.removeItem(at: audioURL)) != nil { freed += sz }
            }
            if let vid = songs[i].video, !vid.isEmpty, let vidURL = try? library.url(vid), fm.fileExists(atPath: vidURL.path) {
                let sz = (try? fm.attributesOfItem(atPath: vidURL.path)[.size] as? Int64) ?? 0
                if (try? fm.removeItem(at: vidURL)) != nil { freed += sz }
            }
            songs[i].accompaniment = ""
            songs[i].video = nil
            evicted += 1
        }
        if evicted > 0 {
            try? writeCatalog(songs, to: root)
        }
        return (evicted, freed)
    }

    /// Removes linked catalog entries whose external file no longer exists on disk (never touches user files).
    @discardableResult
    static func pruneMissingLinkedSongs(inFolderID folderID: String? = nil, root: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return [] }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return [] }
        let fm = FileManager.default
        var removedIDs: [String] = []
        var kept: [LibrarySong] = []
        for song in library.songs {
            let isLinked = song.isLinkedReference == true || song.accompaniment.hasPrefix("/")
            let matchesFolder = folderID == nil || song.linkedFolderID == folderID
            if isLinked && matchesFolder && !fm.fileExists(atPath: song.accompaniment) {
                removedIDs.append(song.id)
                let cacheDir = root.appendingPathComponent("Songs/\(song.id)", isDirectory: true)
                try? fm.removeItem(at: cacheDir)
            } else {
                kept.append(song)
            }
        }
        if !removedIDs.isEmpty {
            try? writeCatalog(kept, to: root)
        }
        return removedIDs
    }

    /// Swaps title and artist on an existing song (great for fixing `Title - Artist` reversed filenames in one click).
    static func swapTitleAndArtist(songID: String, root: URL) throws -> LibrarySong {
        catalogLock.lock()
        let library = try SongLibrary(root: root)
        guard let song = library.songs.first(where: { $0.id == songID }) else {
            catalogLock.unlock()
            throw AppFailure(message: "找不到待整理的曲目。")
        }
        let oldTitle = song.title
        let oldArtist = song.artist
        catalogLock.unlock()
        guard !oldArtist.isEmpty, oldArtist != "未知歌手" else {
            throw AppFailure(message: "当前歌手为空，无法对调。")
        }
        return try rename(songID: songID, title: oldArtist, artist: oldTitle, root: root)
    }

    /// Removes all songs belonging to a bound Baidu Netdisk folder (preserving cached WAVs only if user unbinds? No, cleans KTake cache cleanly without touching cloud originals).
    static func removeCloudFolderSongs(groupId: String, root: URL) {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return }
        let removed = library.songs.filter { $0.sourceGroupId == groupId }
        guard !removed.isEmpty else { return }
        let kept = library.songs.filter { $0.sourceGroupId != groupId }
        for song in removed {
            let cacheDir = root.appendingPathComponent("Songs/\(song.id)", isDirectory: true)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        try? writeCatalog(kept, to: root)
    }

    /// Registers a batch of Baidu Netdisk cloud tracks instantaneously (lazy download on first play).
    /// Deduplicates by `cloudRef.fsId`, preserves already-cached songs, and returns newly added songs.
    @discardableResult
    static func registerBaiduCloudSongs(
        _ candidates: [BaiduCloudSongCandidate],
        boundFolder: BaiduBoundFolder,
        root: URL
    ) throws -> (added: [LibrarySong], totalInFolder: Int) {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = fm.fileExists(atPath: root.appendingPathComponent("catalog.json").path)
            ? try SongLibrary(root: root) : nil
        var existing = library?.songs ?? []
        let groupId = "baidu:\(boundFolder.id)"
        var existingByFsId: [Int64: Int] = [:]
        for (i, s) in existing.enumerated() {
            if let fs = s.cloudRef?.fsId { existingByFsId[fs] = i }
        }
        var added: [LibrarySong] = []
        var mutated = false
        for c in candidates {
            if let idx = existingByFsId[c.fsId] {
                // Keep cached audio/lyrics/artwork intact; backfill group metadata or sibling LRC if newly found
                if existing[idx].sourceGroupId == nil {
                    existing[idx].sourceKind = "baidu_netdisk"
                    existing[idx].sourceGroupId = groupId
                    existing[idx].sourceGroupName = boundFolder.displayName
                    mutated = true
                }
                if existing[idx].cloudRef?.lrcFsId == nil, let lrcFs = c.lrcFsId {
                    existing[idx].cloudRef?.lrcFsId = lrcFs
                    mutated = true
                }
                continue
            }
            let id = "baidu-\(c.fsId)"
            let ref = CloudTrackRef(
                provider: "baidu_netdisk",
                fsId: c.fsId,
                remotePath: c.remotePath,
                fileName: c.fileName,
                fileSize: c.fileSize,
                lrcFsId: c.lrcFsId,
                isVideo: c.isVideo,
                pairedVideoFsId: c.pairedVideoFsId,
                pairedVideoPath: c.pairedVideoPath
            )
            let song = LibrarySong(
                id: id,
                title: c.title,
                artist: c.artist,
                accompaniment: "",
                video: nil,
                lyrics: nil,
                duration: nil,
                sourceURL: "baidu://\(c.remotePath)",
                lyricsSourceURL: nil,
                lyricStatus: c.lrcFsId != nil ? "网盘含同名歌词（点播自动加载）" : nil,
                audioSha256: nil,
                album: c.album.isEmpty ? nil : c.album,
                artwork: nil,
                isLinkedReference: false,
                linkedFolderID: nil,
                isPreSeparatedAccompaniment: c.isAccompaniment ? true : nil,
                sourceKind: "baidu_netdisk",
                sourceGroupId: groupId,
                sourceGroupName: boundFolder.displayName,
                cloudRef: ref
            )
            existing.append(song)
            existingByFsId[c.fsId] = existing.count - 1
            added.append(song)
            mutated = true
        }
        if mutated {
            try writeCatalog(existing, to: root)
        }
        return (added, candidates.count)
    }

    /// Probes whether a media file actually contains at least one playable video track.
    /// Audio-only `.mp4` / `M4A` files (e.g. karaoke recordings saved with `.mp4` extension) return `false`.
    static func hasPlayableVideoTrack(at url: URL) async -> Bool {
        let ext = url.pathExtension.lowercased()
        let asset = AVURLAsset(url: url)
        if (try? await asset.load(.isPlayable)) == true {
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            if !tracks.isEmpty { return true }
        }
        guard KtvMvService.allSupportedVideoExtensions.contains(ext) else { return false }
        if let ffmpeg = KtvMvService.resolveFFmpegPath(),
           let probe = KtvMvService.probeWithFFmpeg(ffmpegPath: ffmpeg, fileURL: url) {
            return !probe.videoStreams.isEmpty
        }
        return KtvMvService.pureSwiftRemuxExtensions.contains(ext)
    }

    /// Materializes a cloud-only song after its file has been downloaded on-demand to `downloadedFile`.
    /// Extracts duration, embedded artwork/lyrics, and updates `catalog.json` atomically.
    static func materializeCloudSong(
        songID: String,
        downloadedFile: URL,
        isVideo: Bool,
        lrcText: String?,
        root: URL
    ) async throws -> LibrarySong {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        try StorageLocations.requireDataDirectory(for: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let effectiveIsVideo: Bool
        if isVideo {
            effectiveIsVideo = await hasPlayableVideoTrack(at: downloadedFile)
        } else {
            effectiveIsVideo = false
        }

        let origExt = downloadedFile.pathExtension.lowercased()
        let rawExt = effectiveIsVideo
            ? (supportedLocalVideoExtensions.contains(origExt) ? origExt : "mp4")
            : (AudioContainerSniffer.sniffExtension(at: downloadedFile) ?? origExt)
        let safeExt = !rawExt.isEmpty && rawExt.count <= 5 ? rawExt : (effectiveIsVideo ? "mp4" : "mp3")

        var relAudio: String
        var relVideo: String? = nil
        var relMvCompat: String? = nil
        var mvAudioMeta: KtvMvAudioMeta? = nil
        var mvProbeDone: Bool? = nil
        var durationSec: Double = 0
        var audioForTags: URL = downloadedFile

        if effectiveIsVideo {
            let vidRel = "Songs/\(songID)/MV.\(safeExt)"
            let vidDest = root.appendingPathComponent(vidRel)
            try? fm.removeItem(at: vidDest)
            try fm.copyItem(at: downloadedFile, to: vidDest)
            relVideo = vidRel

            let prep = try? await KtvMvService.prepareKtvMv(
                fileURL: vidDest,
                songFolder: folder,
                hasExistingAccompaniment: false,
                hasExistingMvTrack: false
            )
            if let prep, prep.probed {
                mvProbeDone = true
                mvAudioMeta = prep.mvAudioMeta
                if let compat = prep.mvCompatURL {
                    relMvCompat = "Songs/\(songID)/\(compat.lastPathComponent)"
                }
            }
            if let extractedOrig = prep?.extractedOrigURL, fm.fileExists(atPath: extractedOrig.path) {
                relAudio = "Songs/\(songID)/\(extractedOrig.lastPathComponent)"
                let audDest = root.appendingPathComponent(relAudio)
                if let af = try? AVAudioFile(forReading: AudioContainerSniffer.openableURL(for: audDest)), af.processingFormat.sampleRate > 0 {
                    durationSec = Double(af.length) / af.processingFormat.sampleRate
                } else if let d = prep?.durationSec, d > 0 {
                    durationSec = d
                }
                audioForTags = audDest
            } else {
                let playableForAudio = prep?.mvCompatURL ?? vidDest
                let extracted = try await extractAudioTrackFromVideo(playableForAudio)
                defer { try? fm.removeItem(at: extracted) }
                let audExt = extracted.pathExtension.lowercased()
                relAudio = "Songs/\(songID)/Playback.\(audExt)"
                let audDest = root.appendingPathComponent(relAudio)
                try? fm.removeItem(at: audDest)
                try fm.copyItem(at: extracted, to: audDest)
                if let af = try? AVAudioFile(forReading: AudioContainerSniffer.openableURL(for: audDest)), af.processingFormat.sampleRate > 0 {
                    durationSec = Double(af.length) / af.processingFormat.sampleRate
                }
                audioForTags = audDest
            }
        } else {
            relAudio = "Songs/\(songID)/Playback.\(safeExt)"
            let audDest = root.appendingPathComponent(relAudio)
            try? fm.removeItem(at: audDest)
            try fm.copyItem(at: downloadedFile, to: audDest)
            if let af = try? AVAudioFile(forReading: AudioContainerSniffer.openableURL(for: audDest)), af.processingFormat.sampleRate > 0 {
                durationSec = Double(af.length) / af.processingFormat.sampleRate
            }
            audioForTags = audDest
        }

        let meta = await AudioMetadataReader.resolve(file: audioForTags, watchRoot: nil, includeSidecarLyrics: false)
        let fp = AudioMetadataReader.fastFingerprint(of: audioForTags)

        var relArtwork: String? = nil
        if let art = AudioMetadataReader.extractEmbeddedArtwork(at: audioForTags) {
            let isPng = art[0] == 0x89 && art[1] == 0x50
            let artRel = "Songs/\(songID)/cover.\(isPng ? "png" : "jpg")"
            if (try? art.write(to: root.appendingPathComponent(artRel), options: .atomic)) != nil {
                relArtwork = artRel
            }
        }

        var relLyrics: String? = nil
        var lrcStatus: String? = nil
        let effectiveLrc = lrcText ?? meta.embeddedLyrics
        if let lrc = effectiveLrc, (try? Lyrics.parse(lrc)) != nil {
            let lrcRel = "Songs/\(songID)/Lyrics.lrc"
            if (try? lrc.write(to: root.appendingPathComponent(lrcRel), atomically: true, encoding: .utf8)) != nil {
                relLyrics = lrcRel
                lrcStatus = lrcText != nil ? "已自动关联网盘同名歌词" : "已读取音频内嵌歌词"
            }
        }

        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }) else {
            throw AppFailure(message: "曲库中找不到该云端曲目。")
        }
        songs[idx].accompaniment = relAudio
        if let relVideo {
            songs[idx].video = relVideo
            if let relMvCompat { songs[idx].mvCompatVideo = relMvCompat }
            if let mvAudioMeta { songs[idx].mvAudioMeta = mvAudioMeta }
            if let mvProbeDone { songs[idx].mvProbeDone = mvProbeDone }
        } else if !effectiveIsVideo {
            songs[idx].video = nil
            songs[idx].cloudRef?.isVideo = false
        }
        if durationSec > 0 { songs[idx].duration = durationSec }
        if let fp { songs[idx].audioSha256 = fp }
        if songs[idx].artwork == nil, let relArtwork { songs[idx].artwork = relArtwork }
        if songs[idx].lyrics == nil, let relLyrics {
            songs[idx].lyrics = relLyrics
            songs[idx].lyricStatus = lrcStatus
        }
        if AudioMetadataReader.isPlaceholderArtist(songs[idx].artist) && !AudioMetadataReader.isPlaceholderArtist(meta.artist) {
            songs[idx].artist = meta.artist
        }
        if (songs[idx].album ?? "").isEmpty && !meta.album.isEmpty {
            songs[idx].album = meta.album
        }
        try writeCatalog(songs, to: root)
        return songs[idx]
    }

    /// Removes a deleted song's metadata entry from `catalog.json` so trashed tracks never linger as ghosts.
    static func removeSongEntry(id: String, root: URL) {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return }
        let filtered = library.songs.filter { $0.id != id }
        guard filtered.count != library.songs.count else { return }
        try? writeCatalog(filtered, to: root)
    }

    /// Copies a downloaded or local MV video into the song's managed folder and updates `catalog.json`.
    static func attachVideo(_ videoFile: URL, to songID: String, root: URL) throws -> (song: LibrarySong, videoURL: URL) {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else {
            throw AppFailure(message: "曲库目录尚未初始化。")
        }
        let rawExt = videoFile.pathExtension.lowercased()
        let videoAsset = AVURLAsset(url: videoFile)
        var hasPlayableVideo = videoAsset.tracks(withMediaType: .video).contains { track in
            let sz = track.naturalSize
            return track.isPlayable && abs(sz.width) >= 32 && abs(sz.height) >= 32
        }
        if !hasPlayableVideo && KtvMvService.allSupportedVideoExtensions.contains(rawExt) {
            if let ffmpeg = KtvMvService.resolveFFmpegPath(),
               let probe = KtvMvService.probeWithFFmpeg(ffmpegPath: ffmpeg, fileURL: videoFile),
               !probe.videoStreams.isEmpty {
                hasPlayableVideo = true
            } else if KtvMvService.pureSwiftRemuxExtensions.contains(rawExt) {
                hasPlayableVideo = true
            }
        }
        guard hasPlayableVideo else {
            throw AppFailure(message: "该文件不含可播放的视频画面（可能为纯音频文件或失效网页），已跳过作为 MV 挂载。")
        }
        let fm = FileManager.default
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }) else {
            throw AppFailure(message: "曲库中找不到对应歌曲。")
        }
        let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = KtvMvService.allSupportedVideoExtensions.contains(rawExt) ? rawExt : "mp4"
        let rel = "Songs/\(songID)/MV.\(ext)"
        let dest = root.appendingPathComponent(rel)
        let tmp = folder.appendingPathComponent(".tmp-mv-\(UUID().uuidString).\(ext)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: videoFile, to: tmp)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dest)
        }
        songs[idx].video = rel
        songs[idx].mvCompatVideo = nil
        songs[idx].mvProbeDone = false
        try writeCatalog(songs, to: root)
        return (songs[idx], dest)
    }

    static func updateSongMvPrepared(
        songID: String,
        mvCompatRel: String? = nil,
        accompanimentRel: String? = nil,
        mvAudioMeta: KtvMvAudioMeta? = nil,
        mvProbeDone: Bool = true,
        root: URL
    ) throws -> LibrarySong {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }) else {
            throw AppFailure(message: "曲库中找不到对应歌曲。")
        }
        if let mvCompatRel, !mvCompatRel.isEmpty { songs[idx].mvCompatVideo = mvCompatRel }
        if let accompanimentRel, !accompanimentRel.isEmpty { songs[idx].accompaniment = accompanimentRel }
        if let mvAudioMeta { songs[idx].mvAudioMeta = mvAudioMeta }
        songs[idx].mvProbeDone = mvProbeDone
        try writeCatalog(songs, to: root)
        return songs[idx]
    }

    /// Attaches fetched lyrics to an existing song that currently has no lyrics file.
    static func attachMissingLyrics(_ attachment: LyricAttachment, to songID: String, root: URL) -> LibrarySong? {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path),
              (try? Lyrics.parse(attachment.lrc)) != nil else { return nil }
        catalogLock.lock()
        defer { catalogLock.unlock() }
        guard let library = try? SongLibrary(root: root) else { return nil }
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }), songs[idx].lyrics == nil else { return nil }
        let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.path) {
            if songs[idx].isLinkedReference == true || songs[idx].accompaniment.hasPrefix("/") || songs[idx].cloudRef != nil {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } else {
                return nil
            }
        }
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        let lyricPath = "Songs/\(songID)/Lyrics.lrc"
        do {
            try attachment.lrc.write(to: root.appendingPathComponent(lyricPath), atomically: true, encoding: .utf8)
            songs[idx].lyrics = lyricPath
            songs[idx].lyricsSourceURL = attachment.sourceURL
            songs[idx].lyricStatus = "已导入同步歌词"
            try writeCatalog(songs, to: root)
            return songs[idx]
        } catch {
            return nil
        }
    }

    static let supportedLocalAudioExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "aif", "aiff", "caf", "ogg", "opus", "alac"
    ]

    static let supportedLocalVideoExtensions: Set<String> = KtvMvService.allSupportedVideoExtensions

    /// Known third-party platform DRM / encrypted audio & video cache extensions (never decrypted; skipped with friendly guidance).
    static let encryptedPlatformExtensions: Set<String> = [
        "mflac", "mflac0", "mgg", "mgg1", "qmc0", "qmc3", "qmcflac", "qmcogg",
        "ncm", "kgm", "kgma", "vpr", "kwm", "tm0", "tm2", "tm3", "tm6",
        "qsv", "qlv", "kux"
    ]

    struct DroppedMediaItem: Equatable {
        let primaryURL: URL
        let isVideo: Bool
        let pairedVideoURL: URL?
        let matchedLyricsURL: URL?
    }

    struct DroppedMediaBatchPlan: Equatable {
        let directories: [URL]
        let items: [DroppedMediaItem]
        let unmatchedLyrics: [URL]
        let encryptedFiles: [URL]
        let unsupportedFiles: [URL]
    }

    /// Classifies and pairs a multi-file desktop drag-and-drop batch:
    /// - Merges matching audio + video files (same stem / normalized stem / parsed title+artist) into one song with MV.
    /// - Keeps unrelated audio and video files as separate songs.
    /// - Automatically matches dropped `.lrc` files to dropped audio/video tracks (by exact stem, normalized stem,
    ///   parsed title+artist, LRC `[ti:]/[ar:]` header tags, or 1-to-1 single-track fallback).
    static func planDroppedMediaBatch(_ rawURLs: [URL]) -> DroppedMediaBatchPlan {
        var seenPaths = Set<String>()
        var directories: [URL] = []
        var audioURLs: [URL] = []
        var videoURLs: [URL] = []
        var lyricURLs: [URL] = []
        var encryptedFiles: [URL] = []
        var unsupportedFiles: [URL] = []

        let fm = FileManager.default
        for raw in rawURLs where raw.isFileURL {
            let url = raw.standardizedFileURL
            guard seenPaths.insert(url.path).inserted else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                directories.append(url)
                continue
            }
            let ext = url.pathExtension.lowercased()
            if encryptedPlatformExtensions.contains(ext) {
                encryptedFiles.append(url)
            } else if ext == "lrc" {
                lyricURLs.append(url)
            } else if supportedLocalAudioExtensions.contains(ext) {
                audioURLs.append(url)
            } else if supportedLocalVideoExtensions.contains(ext) {
                videoURLs.append(url)
            } else {
                let uti = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
                if uti?.conforms(to: .audio) == true {
                    audioURLs.append(url)
                } else if uti?.conforms(to: .movie) == true {
                    videoURLs.append(url)
                } else {
                    unsupportedFiles.append(url)
                }
            }
        }

        struct MediaKey {
            let url: URL
            let rawStem: String
            let normStem: String
            let normTitle: String
            let normArtist: String
        }

        func makeMediaKey(_ url: URL) -> MediaKey {
            let stem = url.deletingPathExtension().lastPathComponent
            let parsed = AudioMetadataReader.parseFilenameIdentity(stem)
            let normArtist = AudioMetadataReader.isPlaceholderArtist(parsed.artist)
                ? ""
                : LyricMatcher.normalized(parsed.artist)
            return MediaKey(
                url: url,
                rawStem: stem.lowercased(),
                normStem: LyricMatcher.normalized(stem),
                normTitle: LyricMatcher.normalized(parsed.title),
                normArtist: normArtist
            )
        }

        struct LrcKey {
            let url: URL
            let rawStem: String
            let normStem: String
            let normTitle: String
            let normArtist: String
            let headerNormTitle: String
            let headerNormArtist: String
        }

        let lrcKeys: [LrcKey] = lyricURLs.map { url in
            let stem = url.deletingPathExtension().lastPathComponent
            let parsed = AudioMetadataReader.parseFilenameIdentity(stem)
            let normArtist = AudioMetadataReader.isPlaceholderArtist(parsed.artist)
                ? ""
                : LyricMatcher.normalized(parsed.artist)
            var hTitle = ""
            var hArtist = ""
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
               let text = AudioMetadataReader.decodeSidecarText(data) {
                let tags = AudioMetadataReader.extractLRCHeaderTags(text)
                if let t = tags.title, !t.isEmpty { hTitle = LyricMatcher.normalized(t) }
                if let a = tags.artist, !AudioMetadataReader.isPlaceholderArtist(a) {
                    hArtist = LyricMatcher.normalized(a)
                }
            }
            return LrcKey(
                url: url,
                rawStem: stem.lowercased(),
                normStem: LyricMatcher.normalized(stem),
                normTitle: LyricMatcher.normalized(parsed.title),
                normArtist: normArtist,
                headerNormTitle: hTitle,
                headerNormArtist: hArtist
            )
        }

        func mediaMatches(_ a: MediaKey, _ b: MediaKey) -> Bool {
            if a.rawStem == b.rawStem { return true }
            if !a.normStem.isEmpty && a.normStem == b.normStem { return true }
            if !a.normTitle.isEmpty && a.normTitle == b.normTitle {
                if a.normArtist.isEmpty || b.normArtist.isEmpty { return true }
                if a.normArtist == b.normArtist || a.normArtist.contains(b.normArtist) || b.normArtist.contains(a.normArtist) {
                    return true
                }
            }
            return false
        }

        // Step A: Build primary tracks (audio first, merge matching video as MV; unmatched videos become standalone tracks)
        struct DraftTrack {
            let primary: MediaKey
            let isVideo: Bool
            var pairedVideo: MediaKey?
            var matchedLyrics: URL?
        }

        var tracks: [DraftTrack] = audioURLs.map { DraftTrack(primary: makeMediaKey($0), isVideo: false, pairedVideo: nil, matchedLyrics: nil) }
        for vURL in videoURLs {
            let vKey = makeMediaKey(vURL)
            if let idx = tracks.firstIndex(where: { !$0.isVideo && $0.pairedVideo == nil && mediaMatches($0.primary, vKey) }) {
                tracks[idx].pairedVideo = vKey
            } else {
                tracks.append(DraftTrack(primary: vKey, isVideo: true, pairedVideo: nil, matchedLyrics: nil))
            }
        }

        // Step B: Score and greedily pair dropped `.lrc` files to dropped tracks
        func lrcMatchScore(track: DraftTrack, lrc: LrcKey) -> Int {
            let keys = [track.primary] + (track.pairedVideo.map { [$0] } ?? [])
            var best = 0
            for k in keys {
                if k.rawStem == lrc.rawStem { best = max(best, 100); continue }
                if !k.normStem.isEmpty && k.normStem == lrc.normStem { best = max(best, 92); continue }
                let lrcTitles = [lrc.normTitle, lrc.headerNormTitle].filter { !$0.isEmpty }
                let lrcArtists = [lrc.normArtist, lrc.headerNormArtist].filter { !$0.isEmpty }
                if !k.normTitle.isEmpty && lrcTitles.contains(k.normTitle) {
                    if !k.normArtist.isEmpty && !lrcArtists.isEmpty {
                        if lrcArtists.contains(where: { $0 == k.normArtist || $0.contains(k.normArtist) || k.normArtist.contains($0) }) {
                            best = max(best, 88)
                        }
                    } else {
                        best = max(best, 74)
                    }
                }
                if k.normStem.count >= 3 && lrc.normStem.count >= 3 &&
                    (k.normStem.contains(lrc.normStem) || lrc.normStem.contains(k.normStem)) {
                    best = max(best, 62)
                }
                if k.normTitle.count >= 3 && !lrc.normStem.isEmpty &&
                    (lrc.normStem.contains(k.normTitle) || k.normStem.contains(lrc.normTitle)) &&
                    lrc.normTitle.count >= 3 {
                    best = max(best, 60)
                }
            }
            return best
        }

        var usedLrcIndices = Set<Int>()
        struct PairCandidate { let trackIdx: Int; let lrcIdx: Int; let score: Int }
        var candidates: [PairCandidate] = []
        for tIdx in tracks.indices {
            for lIdx in lrcKeys.indices {
                let s = lrcMatchScore(track: tracks[tIdx], lrc: lrcKeys[lIdx])
                if s >= 60 { candidates.append(PairCandidate(trackIdx: tIdx, lrcIdx: lIdx, score: s)) }
            }
        }
        candidates.sort { $0.score > $1.score }
        var matchedTrackIndices = Set<Int>()
        for c in candidates {
            if matchedTrackIndices.contains(c.trackIdx) || usedLrcIndices.contains(c.lrcIdx) { continue }
            tracks[c.trackIdx].matchedLyrics = lrcKeys[c.lrcIdx].url
            matchedTrackIndices.insert(c.trackIdx)
            usedLrcIndices.insert(c.lrcIdx)
        }

        // Single-track convenience fallback: 1 media track + 1 unused .lrc dropped together always pair
        if tracks.count == 1 && tracks[0].matchedLyrics == nil && lrcKeys.count == 1 && usedLrcIndices.isEmpty {
            tracks[0].matchedLyrics = lrcKeys[0].url
            usedLrcIndices.insert(0)
        }

        let unmatchedLyrics = lrcKeys.indices
            .filter { !usedLrcIndices.contains($0) }
            .map { lrcKeys[$0].url }

        let items = tracks.map {
            DroppedMediaItem(
                primaryURL: $0.primary.url,
                isVideo: $0.isVideo,
                pairedVideoURL: $0.pairedVideo?.url,
                matchedLyricsURL: $0.matchedLyrics
            )
        }

        return DroppedMediaBatchPlan(
            directories: directories,
            items: items,
            unmatchedLyrics: unmatchedLyrics,
            encryptedFiles: encryptedFiles,
            unsupportedFiles: unsupportedFiles
        )
    }

    static func addLocalAccompaniment(_ file: URL, root: URL, includeAdjacentLyrics: Bool = true) async throws -> LibrarySong {
        try await addLocalMedia(file, root: root, includeAdjacentLyrics: includeAdjacentLyrics)
    }

    /// Imports either a standard local audio file or a standard local video file (.mp4/.mov/.m4v).
    /// Supports 4-tier metadata resolution, explicit/embedded/sidecar lyrics, zero-copy linked mode, and Audio+MV auto-pairing.
    static func addLocalMedia(
        _ file: URL,
        root: URL,
        includeAdjacentLyrics: Bool = true,
        watchRoot: URL? = nil,
        linkedFolderID: String? = nil,
        zeroCopyLink: Bool = false,
        explicitLyricsURL: URL? = nil,
        pairedVideoURL: URL? = nil
    ) async throws -> LibrarySong {
        let source = file.resolvingSymlinksInPath().standardizedFileURL
        guard source.isFileURL, FileManager.default.isReadableFile(atPath: source.path),
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw AppFailure(message: "找不到可读取的媒体文件。")
        }
        let ext = source.pathExtension.lowercased()
        if encryptedPlatformExtensions.contains(ext) {
            throw AppFailure(message: "「\(source.lastPathComponent)」为平台加密格式，暂不支持直接导入。你可以在原软件中播放并使用「实时捕获开唱」。")
        }

        let meta = await AudioMetadataReader.resolve(
            file: source,
            watchRoot: watchRoot,
            includeSidecarLyrics: includeAdjacentLyrics && explicitLyricsURL == nil
        )
        try Task.checkCancellation()

        // Priority: explicitly paired dropped .lrc -> sidecar .lrc -> embedded timed LRC in ID3/FLAC/MP4/OGG
        var attachment: LyricAttachment?
        var lyricStatus: String? = nil
        if let lrcURL = explicitLyricsURL,
           let data = try? Data(contentsOf: lrcURL),
           let decoded = AudioMetadataReader.decodeSidecarText(data),
           !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attachment = LyricAttachment(lrc: decoded, sourceURL: lrcURL.absoluteString)
            lyricStatus = "已自动匹配拖入歌词"
        } else if let sidecarText = meta.sidecarLyricsText, let sidecarURL = meta.sidecarLyricsURL {
            attachment = LyricAttachment(lrc: sidecarText, sourceURL: sidecarURL.absoluteString)
            lyricStatus = "已自动关联同目录歌词"
        } else if let embedded = meta.embeddedLyrics {
            attachment = LyricAttachment(lrc: embedded, sourceURL: "embedded://\(source.lastPathComponent)")
            lyricStatus = "已读取音频内嵌歌词"
        }

        let isVideo: Bool
        if supportedLocalVideoExtensions.contains(ext) {
            isVideo = await hasPlayableVideoTrack(at: source)
        } else {
            isVideo = false
        }

        // Smart same-folder Audio + MV auto-pairing: if importing a video whose matching audio song already exists
        // in the same directory (same stem or same normalized title+artist), attach as MV instead of duplicating.
        if isVideo, let paired = tryAttachPairedVideo(
            videoURL: source,
            title: meta.title,
            artist: meta.artist,
            root: root,
            zeroCopyLink: zeroCopyLink
        ) {
            if let att = attachment, paired.lyrics == nil,
               let withLyrics = attachMissingLyrics(att, to: paired.id, root: root) {
                return withLyrics
            }
            return paired
        }

        var resultSong: LibrarySong
        if zeroCopyLink {
            resultSong = try addLinked(
                file: source,
                isVideo: isVideo,
                meta: meta,
                linkedFolderID: linkedFolderID,
                root: root,
                attachment: attachment,
                lyricStatus: lyricStatus
            )
        } else if isVideo {
            let prepDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ktake-mv-import-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: prepDir) }
            let prep = try await KtvMvService.prepareKtvMv(
                fileURL: source,
                songFolder: prepDir,
                hasExistingAccompaniment: false,
                hasExistingMvTrack: false
            )
            let audioSourceURL: URL
            var ownedTempAudio: URL? = nil
            if let orig = prep.extractedOrigURL, FileManager.default.fileExists(atPath: orig.path) {
                audioSourceURL = orig
            } else {
                let extracted = try await extractAudioTrackFromVideo(prep.mvCompatURL ?? source)
                audioSourceURL = extracted
                ownedTempAudio = extracted
            }
            defer { if let ownedTempAudio { try? FileManager.default.removeItem(at: ownedTempAudio) } }
            try Task.checkCancellation()
            var song = try add(
                file: audioSourceURL,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                sourceURL: source,
                root: root,
                attachment: attachment,
                lyricStatus: lyricStatus,
                markAsAccompaniment: meta.isAccompaniment
            )
            if song.video == nil {
                song = try attachVideo(source, to: song.id, root: root).song
            }
            let managedDir = root.appendingPathComponent("Songs/\(song.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: managedDir, withIntermediateDirectories: true)
            var compatRel: String? = nil
            if let compat = prep.mvCompatURL, FileManager.default.fileExists(atPath: compat.path) {
                let dest = managedDir.appendingPathComponent("MV-Compat.mp4")
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.copyItem(at: compat, to: dest)
                if FileManager.default.fileExists(atPath: dest.path) {
                    compatRel = "Songs/\(song.id)/MV-Compat.mp4"
                }
            }
            if let back = prep.extractedBackingURL, FileManager.default.fileExists(atPath: back.path) {
                let backDest = managedDir.appendingPathComponent("KTake MV Track.\(back.pathExtension)")
                try? FileManager.default.removeItem(at: backDest)
                try? FileManager.default.copyItem(at: back, to: backDest)
            }
            if compatRel != nil || prep.mvAudioMeta != nil || prep.probed {
                song = (try? updateSongMvPrepared(
                    songID: song.id,
                    mvCompatRel: compatRel,
                    mvAudioMeta: prep.mvAudioMeta,
                    mvProbeDone: true,
                    root: root
                )) ?? song
            }
            resultSong = song
        } else {
            resultSong = try add(
                file: source,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                sourceURL: source,
                root: root,
                attachment: attachment,
                lyricStatus: lyricStatus,
                markAsAccompaniment: meta.isAccompaniment
            )
        }

        // If the song already existed in catalog, still backfill explicitly dropped lyrics / paired MV if missing
        if let att = attachment, resultSong.lyrics == nil,
           let withLyrics = attachMissingLyrics(att, to: resultSong.id, root: root) {
            resultSong = withLyrics
        }
        if let pairedMV = pairedVideoURL, resultSong.video == nil,
           let withMV = try? attachVideo(pairedMV, to: resultSong.id, root: root).song {
            resultSong = withMV
        }
        return resultSong
    }

    /// Pairs a newly scanned video file with an already-imported audio track from the same directory (same stem or title+artist).
    private static func tryAttachPairedVideo(
        videoURL: URL,
        title: String,
        artist: String,
        root: URL,
        zeroCopyLink: Bool
    ) -> LibrarySong? {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { return nil }
        let videoDir = videoURL.deletingLastPathComponent().standardizedFileURL.path
        let videoNormStem = LyricMatcher.normalized(videoURL.deletingPathExtension().lastPathComponent)

        catalogLock.lock()
        guard let library = try? SongLibrary(root: root) else { catalogLock.unlock(); return nil }
        var songs = library.songs
        let matchIdx = songs.firstIndex { song in
            guard song.video == nil, isAvailable(song, in: library) else { return false }
            let songSourcePath: String? = {
                if song.accompaniment.hasPrefix("/") { return song.accompaniment }
                if let src = song.sourceURL, let u = URL(string: src), u.isFileURL { return u.standardizedFileURL.path }
                return nil
            }()
            guard let srcPath = songSourcePath,
                  URL(fileURLWithPath: srcPath).deletingLastPathComponent().standardizedFileURL.path == videoDir else {
                return false
            }
            let srcNormStem = LyricMatcher.normalized(URL(fileURLWithPath: srcPath).deletingPathExtension().lastPathComponent)
            if !videoNormStem.isEmpty && srcNormStem == videoNormStem { return true }
            return song.matchesTrack(title: title, artist: artist)
        }
        guard let idx = matchIdx else {
            catalogLock.unlock()
            return nil
        }
        if zeroCopyLink {
            songs[idx].video = videoURL.path
            try? writeCatalog(songs, to: root)
            let updated = songs[idx]
            catalogLock.unlock()
            return updated
        }
        let targetID = songs[idx].id
        catalogLock.unlock()
        return (try? attachVideo(videoURL, to: targetID, root: root))?.song
    }

    /// Zero-copy linked registration: points directly to `file` on disk with zero media duplication.
    /// Extracted/sidecar `.lrc` lyrics and future AI separation stems live cleanly inside `SongLibrary/Songs/<id>/`.
    private static func addLinked(
        file: URL,
        isVideo: Bool,
        meta: LocalTrackMetadata,
        linkedFolderID: String?,
        root: URL,
        attachment: LyricAttachment?,
        lyricStatus: String?
    ) throws -> LibrarySong {
        let openURL = AudioContainerSniffer.openableURL(for: file)
        let seconds: Double
        if let audio = try? AVAudioFile(forReading: openURL), audio.length > 0, audio.processingFormat.sampleRate > 0 {
            seconds = Double(audio.length) / audio.processingFormat.sampleRate
        } else if isVideo {
            let asset = AVURLAsset(url: file)
            var dur = CMTimeGetSeconds(asset.duration)
            if !(dur.isFinite && dur > 0),
               let ffmpeg = KtvMvService.resolveFFmpegPath(),
               let probe = KtvMvService.probeWithFFmpeg(ffmpegPath: ffmpeg, fileURL: file),
               probe.durationSec > 0 {
                dur = probe.durationSec
            }
            if !(dur.isFinite && dur > 0) && KtvMvService.pureSwiftRemuxExtensions.contains(file.pathExtension.lowercased()) {
                dur = 1.0
            }
            guard dur.isFinite, dur > 0 else { throw AppFailure(message: "视频没有可用的音轨或时长无效。") }
            seconds = dur
        } else {
            throw AppFailure(message: "文件没有可用的音频。")
        }

        let fingerprint = AudioMetadataReader.fastFingerprint(of: file)
        let fm = FileManager.default
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = fm.fileExists(atPath: root.appendingPathComponent("catalog.json").path)
            ? try SongLibrary(root: root) : nil
        var existing = library?.songs ?? []
        var mutated = false

        // 1. Exact external path match
        if let idx = existing.firstIndex(where: { $0.accompaniment == file.path }) {
            // Backfill lyrics if newly discovered
            if existing[idx].lyrics == nil, let attachment {
                let folder = root.appendingPathComponent("Songs/\(existing[idx].id)", isDirectory: true)
                try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let relLrc = "Songs/\(existing[idx].id)/Lyrics.lrc"
                if (try? Lyrics.parse(attachment.lrc)) != nil,
                   (try? attachment.lrc.write(to: root.appendingPathComponent(relLrc), atomically: true, encoding: .utf8)) != nil {
                    existing[idx].lyrics = relLrc
                    existing[idx].lyricsSourceURL = attachment.sourceURL
                    existing[idx].lyricStatus = lyricStatus
                    mutated = true
                }
            }
            if mutated { try? writeCatalog(existing, to: root) }
            return existing[idx]
        }

        // 2. Content fingerprint dedup (< 0.3 ms)
        if let library, let fp = fingerprint,
           let duplicate = findByAudioHash(fp, in: library, songs: &existing, mutated: &mutated) {
            if mutated { try? writeCatalog(existing, to: root) }
            return duplicate
        }

        let resolvedTitle = meta.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? file.deletingPathExtension().lastPathComponent
            : meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistName = meta.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedArtist = artistName.isEmpty ? "未知歌手" : artistName
        let id = "link-" + UUID().uuidString.lowercased()

        var lyricPath: String? = nil
        if let attachment, (try? Lyrics.parse(attachment.lrc)) != nil {
            let folder = root.appendingPathComponent("Songs/\(id)", isDirectory: true)
            try StorageLocations.requireDataDirectory(for: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let rel = "Songs/\(id)/Lyrics.lrc"
            try attachment.lrc.write(to: root.appendingPathComponent(rel), atomically: true, encoding: .utf8)
            lyricPath = rel
        }

        // Extract embedded cover art offline (< 1 ms, 0 network) when present
        var artworkPath: String? = nil
        if let art = AudioMetadataReader.extractEmbeddedArtwork(at: file) {
            let folder = root.appendingPathComponent("Songs/\(id)", isDirectory: true)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let isPng = art[0] == 0x89 && art[1] == 0x50
            let rel = "Songs/\(id)/cover.\(isPng ? "png" : "jpg")"
            if (try? art.write(to: root.appendingPathComponent(rel), options: .atomic)) != nil {
                artworkPath = rel
            }
        }

        let folderDisplayName: String? = {
            if let fid = linkedFolderID, !fid.isEmpty {
                let p = file.deletingLastPathComponent().lastPathComponent
                return p.isEmpty ? "本地目录" : p
            }
            return nil
        }()
        let song = LibrarySong(
            id: id,
            title: resolvedTitle,
            artist: resolvedArtist,
            accompaniment: file.path,
            video: isVideo ? file.path : nil,
            lyrics: lyricPath,
            duration: seconds,
            sourceURL: file.absoluteString,
            lyricsSourceURL: attachment?.sourceURL,
            lyricStatus: lyricStatus,
            audioSha256: fingerprint,
            album: meta.album.isEmpty ? nil : meta.album,
            artwork: artworkPath,
            isLinkedReference: true,
            linkedFolderID: linkedFolderID,
            isPreSeparatedAccompaniment: meta.isAccompaniment ? true : nil,
            sourceKind: linkedFolderID != nil ? "watch_folder" : "local_import",
            sourceGroupId: linkedFolderID.map { "watch:\($0)" },
            sourceGroupName: folderDisplayName
        )
        try writeCatalog(existing + [song], to: root)
        return song
    }

    /// Extracts an audio track from a local video container (.mp4/.mov/.m4v) into a temporary `.m4a` (or `.wav` fallback).
    private static func extractAudioTrackFromVideo(_ videoURL: URL) async throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else {
            throw AppFailure(message: "视频「\(videoURL.lastPathComponent)」不包含可用音轨。")
        }
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-vid-audio-\(UUID().uuidString)")
        let m4aURL = tempBase.appendingPathExtension("m4a")
        if let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) {
            exporter.outputURL = m4aURL
            exporter.outputFileType = .m4a
            await exporter.export()
            if exporter.status == .completed,
               FileManager.default.fileExists(atPath: m4aURL.path),
               ((try? FileManager.default.attributesOfItem(atPath: m4aURL.path)[.size] as? NSNumber)?.int64Value ?? 0) > 1024 {
                return m4aURL
            }
            try? FileManager.default.removeItem(at: m4aURL)
        }
        // Fallback: decode PCM stereo 44.1kHz WAV via AVAssetReader
        let wavURL = tempBase.appendingPathExtension("wav")
        try decodeVideoAudioToWAV(asset: asset, track: audioTracks[0], destination: wavURL)
        return wavURL
    }

    private static func decodeVideoAudioToWAV(asset: AVURLAsset, track: AVAssetTrack, destination: URL) throws {
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AppFailure(message: "无法解码该视频的音轨。")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? AppFailure(message: "读取视频音轨失败。")
        }
        guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false) else {
            throw AppFailure(message: "无法初始化音频格式。")
        }
        let wavFile = try AVAudioFile(
            forWriting: destination,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        var totalFrames: AVAudioFrameCount = 0
        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0 else { continue }
            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(numSamples)) else { continue }
            pcmBuf.frameLength = AVAudioFrameCount(numSamples)
            var blockBuffer: CMBlockBuffer?
            var bufferListSize = 0
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: &bufferListSize,
                bufferListOut: nil,
                bufferListSize: 0,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: 0,
                blockBufferOut: nil
            )
            let rawList = UnsafeMutableRawPointer.allocate(byteCount: max(bufferListSize, MemoryLayout<AudioBufferList>.size), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawList.deallocate() }
            let ablPtr = rawList.assumingMemoryBound(to: AudioBufferList.self)
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPtr,
                bufferListSize: bufferListSize,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )
            guard status == noErr, let channels = pcmBuf.floatChannelData else { continue }
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            let copyBytes = numSamples * MemoryLayout<Float>.size
            if buffers.count >= 2, let l = buffers[0].mData, let r = buffers[1].mData {
                memcpy(channels[0], l, min(copyBytes, Int(buffers[0].mDataByteSize)))
                memcpy(channels[1], r, min(copyBytes, Int(buffers[1].mDataByteSize)))
            } else if let mono = buffers.first?.mData {
                let n = min(copyBytes, Int(buffers[0].mDataByteSize))
                memcpy(channels[0], mono, n)
                memcpy(channels[1], mono, n)
            }
            try wavFile.write(from: pcmBuf)
            totalFrames += AVAudioFrameCount(numSamples)
        }
        guard totalFrames > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw AppFailure(message: "视频音轨为空。")
        }
    }

    /// Copies validated audio first; atomically publishes the catalog only after the copy succeeds.
    static func add(file: URL, title: String, artist: String, album: String = "", sourceURL: URL?, root: URL,
                    attachment: LyricAttachment? = nil, lyricStatus: String? = nil,
                    markAsAccompaniment: Bool = true) throws -> LibrarySong {
        let openURL = AudioContainerSniffer.openableURL(for: file)
        let audio = try AVAudioFile(forReading: openURL)
        guard audio.length > 0, audio.processingFormat.sampleRate > 0 else {
            throw AppFailure(message: "文件没有可用的音频。")
        }
        let seconds = Double(audio.length) / audio.processingFormat.sampleRate
        let audioHash = AudioMetadataReader.fastFingerprint(of: file) ?? LibrarySong.sha256Hex(of: file)
        let fm = FileManager.default
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = fm.fileExists(atPath: root.appendingPathComponent("catalog.json").path)
            ? try SongLibrary(root: root) : nil
        var existing = library?.songs ?? []
        var mutated = false
        if let library, let hash = audioHash,
           let duplicate = findByAudioHash(hash, in: library, songs: &existing, mutated: &mutated) {
            if mutated { try? writeCatalog(existing, to: root) }
            return duplicate
        }
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? file.deletingPathExtension().lastPathComponent : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistName = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedArtist = artistName.isEmpty ? "未知歌手" : artistName
        let id = "download-" + UUID().uuidString.lowercased()
        let folder = root.appendingPathComponent("Songs/\(id)", isDirectory: true)
        try StorageLocations.requireDataDirectory(for: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = AudioContainerSniffer.sniffExtension(at: file) ?? file.pathExtension.lowercased()
        let safeExtension = !ext.isEmpty && ext.count <= 5 && ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? ext : "audio"
        let cleanTitle = markAsAccompaniment ? LyricMatcher.queryTitle(resolvedTitle) : resolvedTitle
        let filenameTitle = cleanTitle.isEmpty ? resolvedTitle : cleanTitle
        let suffix = markAsAccompaniment ? " (伴奏)" : ""
        let base = "Songs/\(id)/\(safeFilename("\(resolvedArtist) - \(filenameTitle)\(suffix)"))"
        let relative = "\(base).\(safeExtension)"
        do {
            try fm.copyItem(at: file, to: root.appendingPathComponent(relative))
            let lyricPath = attachment.map { _ in base + ".lrc" }
            if let attachment, let lyricPath {
                _ = try Lyrics.parse(attachment.lrc)
                try attachment.lrc.write(to: root.appendingPathComponent(lyricPath), atomically: true, encoding: .utf8)
            }
            var artworkPath: String? = nil
            if let art = AudioMetadataReader.extractEmbeddedArtwork(at: file) {
                let isPng = art[0] == 0x89 && art[1] == 0x50
                let rel = "Songs/\(id)/cover.\(isPng ? "png" : "jpg")"
                if (try? art.write(to: root.appendingPathComponent(rel), options: .atomic)) != nil {
                    artworkPath = rel
                }
            }
            let song = LibrarySong(id: id, title: resolvedTitle,
                                   artist: resolvedArtist,
                                   accompaniment: relative, video: nil, lyrics: lyricPath, duration: seconds,
                                   sourceURL: sourceURL?.absoluteString, lyricsSourceURL: attachment?.sourceURL,
                                   lyricStatus: lyricStatus, audioSha256: audioHash,
                                   album: album.isEmpty ? nil : album,
                                   artwork: artworkPath,
                                   isPreSeparatedAccompaniment: markAsAccompaniment ? true : nil)
            try writeCatalog(existing + [song], to: root)
            return song
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    static func safeFilename(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\<>\"|?*").union(.controlCharacters)
        let clean = value.replacingOccurrences(of: ":", with: "：").unicodeScalars.map { invalid.contains($0) ? " " : String($0) }.joined()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        var result = ""
        for character in clean {
            guard result.utf8.count + String(character).utf8.count <= 180 else { break }
            result.append(character)
        }
        return result.isEmpty ? "未命名伴奏" : result
    }

    static func saveLyrics(songID: String, attachment: LyricAttachment?, status: String, root: URL) throws -> LibrarySong {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        var songs = try SongLibrary(root: root).songs
        guard let index = songs.firstIndex(where: { $0.id == songID }) else { throw AppFailure(message: "曲目已不在曲库中。") }
        var song = songs[index]
        if let attachment {
            _ = try Lyrics.parse(attachment.lrc)
            let relative: String
            if song.isLinkedReference == true || song.accompaniment.hasPrefix("/") || song.accompaniment.isEmpty || song.isCloudOnly {
                guard !song.id.isEmpty, !song.id.contains("/"), !song.id.contains("..") else {
                    throw AppFailure(message: "曲目标识无效，无法保存歌词。")
                }
                let folder = root.appendingPathComponent("Songs/\(song.id)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                relative = "Songs/\(song.id)/Lyrics.lrc"
            } else {
                relative = (song.accompaniment as NSString).deletingPathExtension + ".lrc"
            }
            let destination = root.appendingPathComponent(relative)
            try attachment.lrc.write(to: destination, atomically: true, encoding: .utf8)
            song.lyrics = relative
            song.lyricsSourceURL = attachment.sourceURL
        }
        song.lyricStatus = status
        songs[index] = song
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(SongLibrary.Catalog(version: 1, songs: songs)).write(to: root.appendingPathComponent("catalog.json"), options: .atomic)
        return song
    }

    static func rename(songID: String, title: String, artist: String, root: URL) throws -> LibrarySong {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        guard let index = songs.firstIndex(where: { $0.id == songID }) else { throw AppFailure(message: "找不到待整理的曲目。") }
        var song = songs[index]
        // Zero-copy linked or cloud-only songs update catalog metadata without mutating external/unmaterialized files.
        if song.isLinkedReference == true || song.accompaniment.hasPrefix("/") || song.accompaniment.isEmpty || song.isCloudOnly {
            song.title = title
            song.artist = artist
            songs[index] = song
            try writeCatalog(songs, to: root)
            return song
        }
        let oldAudio = try library.url(song.accompaniment)
        let folder = (song.accompaniment as NSString).deletingLastPathComponent
        let name = safeFilename("\(artist) - \(title) (伴奏)")
        let relative = "\(folder)/\(name).\(oldAudio.pathExtension)"
        let newAudio = root.appendingPathComponent(relative)
        var moves: [(URL, URL)] = []
        do {
            if oldAudio.standardizedFileURL != newAudio.standardizedFileURL {
                try FileManager.default.moveItem(at: oldAudio, to: newAudio)
                moves.append((oldAudio, newAudio))
            }
            if let oldPath = song.lyrics {
                let oldLyric = try library.url(oldPath)
                let lyricPath = "\(folder)/\(name).lrc"
                let newLyric = root.appendingPathComponent(lyricPath)
                if oldLyric.standardizedFileURL != newLyric.standardizedFileURL {
                    try FileManager.default.moveItem(at: oldLyric, to: newLyric)
                    moves.append((oldLyric, newLyric))
                }
                song.lyrics = lyricPath
            }
            song.title = title; song.artist = artist; song.accompaniment = relative
            songs[index] = song
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(SongLibrary.Catalog(version: 1, songs: songs)).write(to: root.appendingPathComponent("catalog.json"), options: .atomic)
            return song
        } catch {
            for (old, new) in moves.reversed() { try? FileManager.default.moveItem(at: new, to: old) }
            throw error
        }
    }
}
