import Foundation
import AVFoundation

enum AudioContainerSniffer {
    private static let aliasLock = NSLock()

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

    /// Returns an AVAudioFile-friendly URL: if magic bytes disagree with the path extension,
    /// returns a thread-safe hard-linked alias carrying the true extension.
    static func openableURL(for url: URL) -> URL {
        guard let trueExt = sniffExtension(at: url),
              url.pathExtension.lowercased() != trueExt else { return url }

        aliasLock.lock()
        defer { aliasLock.unlock() }

        let fm = FileManager.default
        let cacheDir = fm.temporaryDirectory.appendingPathComponent("ktake_audio_alias", isDirectory: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let parentTag = url.deletingLastPathComponent().lastPathComponent
        let baseName = url.deletingPathExtension().lastPathComponent
        let safePrefix = parentTag.isEmpty ? "" : "\(parentTag)_"
        let alias = cacheDir.appendingPathComponent("\(safePrefix)\(baseName).\(trueExt)")

        if fm.fileExists(atPath: alias.path),
           let srcAttrs = try? fm.attributesOfItem(atPath: url.path),
           let dstAttrs = try? fm.attributesOfItem(atPath: alias.path) {
            let srcInode = srcAttrs[.systemFileNumber] as? UInt64
            let dstInode = dstAttrs[.systemFileNumber] as? UInt64
            let srcSize = srcAttrs[.size] as? UInt64
            let dstSize = dstAttrs[.size] as? UInt64
            if (srcInode != nil && srcInode == dstInode) || (srcSize != nil && srcSize == dstSize) {
                return alias
            }
        }

        try? fm.removeItem(at: alias)
        do {
            try fm.linkItem(at: url, to: alias)
            return alias
        } catch {
            try? fm.copyItem(at: url, to: alias)
            return alias
        }
    }
}

enum LibraryImporter {
    private static let catalogLock = NSLock()

    /// Entries whose audio folder was trashed remain ignored by `refreshLibrary()` — duplicate detection must skip them too.
    private static func isAvailable(_ song: LibrarySong, in library: SongLibrary) -> Bool {
        if song.musicDL != nil {
            if song.id.hasPrefix("musicdl-") {
                return (try? library.url("Songs/\(song.id)")) != nil
            }
            return true
        }
        return (try? library.url(song.accompaniment)) != nil
    }

    private static let knownAudioExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "aif", "aiff", "caf", "ogg", "opus", "alac", "wma", "audio"
    ]

    /// Resolves the actual audio file on disk for any song (local download or cached music-dl playback).
    static func audioFileURL(for song: LibrarySong, in library: SongLibrary) -> URL? {
        if let direct = try? library.url(song.accompaniment) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), !isDir.boolValue {
                return direct
            }
        }
        if let ref = song.musicDL {
            if let localPath = ref.localPath, !localPath.isEmpty {
                let folder = ref.localDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
                if let folder {
                    let candidate = folder.appendingPathComponent(localPath).resolvingSymlinksInPath().standardizedFileURL
                    if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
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
        }
        return nil
    }

    /// Finds an existing live song whose audio file matches `sha256`, lazily backfilling hashes on legacy entries.
    private static func findByAudioHash(
        _ sha256: String,
        in library: SongLibrary,
        songs: inout [LibrarySong],
        mutated: inout Bool
    ) -> LibrarySong? {
        guard !sha256.isEmpty else { return nil }
        for i in songs.indices {
            let song = songs[i]
            guard isAvailable(song, in: library) else { continue }
            if let stored = song.audioSha256, !stored.isEmpty {
                if stored == sha256 { return song }
                continue
            }
            if let url = audioFileURL(for: song, in: library),
               let computed = LibrarySong.sha256Hex(of: url) {
                songs[i].audioSha256 = computed
                mutated = true
                if computed == sha256 { return songs[i] }
            }
        }
        return nil
    }

    private static func writeCatalog(_ songs: [LibrarySong], to root: URL) throws {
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

    static func addMusicDL(
        reference: MusicDLReference,
        origin: URL,
        title: String,
        artist: String,
        duration: Double?,
        attachment: LyricAttachment?,
        downloadedAudio: (url: URL, ext: String)? = nil,
        audioSha256: String? = nil,
        root: URL
    ) throws -> (song: LibrarySong, alreadyExisted: Bool) {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        let files = FileManager.default
        let catalog = root.appendingPathComponent("catalog.json")
        let library = files.fileExists(atPath: catalog.path) ? try SongLibrary(root: root) : nil
        var songs = library?.songs ?? []
        var mutated = false
        if let library, let hash = audioSha256, !hash.isEmpty,
           let existing = findByAudioHash(hash, in: library, songs: &songs, mutated: &mutated) {
            if mutated { try? writeCatalog(songs, to: root) }
            return (existing, true)
        }
        let id = "musicdl-" + UUID().uuidString.lowercased()
        let path = "Songs/\(id)"
        let folder = root.appendingPathComponent(path, isDirectory: true)
        try StorageLocations.requireDataDirectory(for: folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            if let downloadedAudio {
                let dest = folder.appendingPathComponent("Playback").appendingPathExtension(downloadedAudio.ext)
                try files.copyItem(at: downloadedAudio.url, to: dest)
            }
            let lyricPath = attachment.map { _ in path + "/Lyrics.lrc" }
            if let attachment, let lyricPath {
                _ = try Lyrics.parse(attachment.lrc)
                try attachment.lrc.write(to: root.appendingPathComponent(lyricPath), atomically: true, encoding: .utf8)
            }
            let song = LibrarySong(id: id, title: title, artist: artist, accompaniment: path + "/Playback",
                                   video: nil, lyrics: lyricPath, duration: duration, sourceURL: origin.absoluteString,
                                   lyricsSourceURL: attachment?.sourceURL,
                                   lyricStatus: attachment == nil ? "未找到匹配的同步歌词" : "已导入同步歌词",
                                   musicDL: reference, audioSha256: audioSha256)
            try writeCatalog(songs + [song], to: root)
            return (song, false)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    static func addLocalAccompaniment(_ file: URL, root: URL, includeAdjacentLyrics: Bool = false) async throws -> LibrarySong {
        let source = file.resolvingSymlinksInPath().standardizedFileURL
        guard source.isFileURL, FileManager.default.isReadableFile(atPath: source.path),
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw AppFailure(message: "找不到可读取的伴奏文件。")
        }
        let (title, artist) = await LyricMatcher.audioIdentity(file: source, title: "", artist: "")
        try Task.checkCancellation()
        let lyrics = source.deletingPathExtension().appendingPathExtension("lrc")
        var attachment: LyricAttachment?
        if includeAdjacentLyrics, let text = try? Lyrics.readText(from: lyrics),
           let parsed = try? Lyrics.parse(text), parsed.lines.contains(where: { !$0.text.isEmpty }) {
            attachment = LyricAttachment(lrc: text, sourceURL: lyrics.absoluteString)
        }
        return try add(file: source, title: title, artist: artist, sourceURL: source, root: root,
                       attachment: attachment, markAsAccompaniment: false)
    }

    /// Copies validated audio first; atomically publishes the catalog only after the copy succeeds.
    static func add(file: URL, title: String, artist: String, sourceURL: URL?, root: URL,
                    attachment: LyricAttachment? = nil, lyricStatus: String? = nil,
                    markAsAccompaniment: Bool = true) throws -> LibrarySong {
        let openURL = AudioContainerSniffer.openableURL(for: file)
        let audio = try AVAudioFile(forReading: openURL)
        guard audio.length > 0, audio.processingFormat.sampleRate > 0 else {
            throw AppFailure(message: "文件没有可用的音频。")
        }
        let seconds = Double(audio.length) / audio.processingFormat.sampleRate
        let audioHash = LibrarySong.sha256Hex(of: file)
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
            let song = LibrarySong(id: id, title: resolvedTitle,
                                   artist: resolvedArtist,
                                   accompaniment: relative, video: nil, lyrics: lyricPath, duration: seconds,
                                   sourceURL: sourceURL?.absoluteString, lyricsSourceURL: attachment?.sourceURL,
                                   lyricStatus: lyricStatus, audioSha256: audioHash)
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
            let relative = (song.accompaniment as NSString).deletingPathExtension + ".lrc"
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
