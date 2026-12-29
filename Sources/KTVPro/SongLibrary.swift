import CryptoKit
import Foundation

struct CloudTrackRef: Codable, Equatable, Sendable {
    var provider: String         // "baidu_netdisk"
    var fsId: Int64
    var remotePath: String
    var fileName: String
    var fileSize: Int64? = nil
    var lrcFsId: Int64? = nil
    var isVideo: Bool? = nil
    var pairedVideoFsId: Int64? = nil
    var pairedVideoPath: String? = nil
}

struct LibrarySourceBucket: Identifiable, Hashable {
    let id: String
    let kind: String             // "baidu_netdisk", "watch_folder", "webdav", "local_import", "capture", "link"
    let label: String
    let icon: String
}

struct LibrarySong: Identifiable, Codable {
    let id: String
    var title: String
    var artist: String
    var accompaniment: String
    var video: String?
    var lyrics: String?
    var duration: Double?
    var sourceURL: String? = nil
    var lyricsSourceURL: String? = nil
    var lyricStatus: String? = nil
    var audioSha256: String? = nil
    var album: String? = nil
    var artwork: String? = nil
    var isLinkedReference: Bool? = nil
    var linkedFolderID: String? = nil
    var isPreSeparatedAccompaniment: Bool? = nil
    var sourceKind: String? = nil
    var sourceGroupId: String? = nil
    var sourceGroupName: String? = nil
    var cloudRef: CloudTrackRef? = nil
    var mvCompatVideo: String? = nil
    var mvAudioMeta: KtvMvAudioMeta? = nil
    var mvProbeDone: Bool? = nil
    var displayName: String { "\(artist) — \(title)" }

    var isCloudOnly: Bool { cloudRef != nil && accompaniment.isEmpty }
    var isCloudCached: Bool { cloudRef != nil && !accompaniment.isEmpty }

    func resolvedSourceBucket(watchFolderNames: [String: String] = [:]) -> LibrarySourceBucket {
        if let kind = sourceKind, let gid = sourceGroupId, !gid.isEmpty {
            let name = (sourceGroupName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "未命名来源"
            switch kind {
            case "baidu_netdisk":
                return LibrarySourceBucket(id: gid, kind: kind, label: "百度 · \(name)", icon: "cloud.fill")
            case "watch_folder":
                let fid = linkedFolderID ?? ""
                let resolved = watchFolderNames[fid] ?? watchFolderNames[fid.lowercased()] ?? name
                return LibrarySourceBucket(id: gid, kind: kind, label: resolved, icon: "folder.fill")
            case "webdav", "subsonic":
                return LibrarySourceBucket(id: gid, kind: kind, label: name, icon: "externaldrive.connected.to.line.below")
            case "capture":
                return LibrarySourceBucket(id: "src:capture", kind: "capture", label: "实时捕获", icon: "dot.radiowaves.left.and.right")
            case "link":
                return LibrarySourceBucket(id: "src:link", kind: "link", label: "链接导入", icon: "link")
            default:
                return LibrarySourceBucket(id: gid, kind: kind, label: name, icon: "music.note.list")
            }
        }
        if cloudRef?.provider == "baidu_netdisk" {
            let name = sourceGroupName ?? "百度网盘"
            return LibrarySourceBucket(id: sourceGroupId ?? "baidu:default", kind: "baidu_netdisk", label: "百度 · \(name)", icon: "cloud.fill")
        }
        if let fid = linkedFolderID, !fid.isEmpty {
            let folderName = watchFolderNames[fid] ?? watchFolderNames[fid.lowercased()] ?? (accompaniment.hasPrefix("/") ? URL(fileURLWithPath: accompaniment).deletingLastPathComponent().lastPathComponent : "本地目录")
            return LibrarySourceBucket(id: "watch:\(fid)", kind: "watch_folder", label: folderName, icon: "folder.fill")
        }
        if isLinkedReference == true || accompaniment.hasPrefix("/") {
            let parent = URL(fileURLWithPath: accompaniment).deletingLastPathComponent().lastPathComponent
            let name = parent.isEmpty ? "本地目录" : parent
            return LibrarySourceBucket(id: "dir:\(name)", kind: "watch_folder", label: name, icon: "folder.fill")
        }
        if let src = sourceURL?.lowercased() {
            if src.hasPrefix("http://") || src.hasPrefix("https://") {
                return LibrarySourceBucket(id: "src:web", kind: "link", label: "网络 / 私有源", icon: "globe")
            }
        }
        return LibrarySourceBucket(id: "src:local", kind: "local_import", label: "本地导入", icon: "music.note")
    }

    /// Fast partial content fingerprint (< 0.3 ms even on huge FLAC/MP4 files).
    static func fastFingerprint(of file: URL) -> String? {
        AudioMetadataReader.fastFingerprint(of: file)
    }

    /// Computes streaming SHA-256 hex digest of an audio file (64 KB chunks).
    static func sha256Hex(of file: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue,
              let stream = InputStream(url: file) else { return nil }
        stream.open()
        defer { stream.close() }
        if stream.streamStatus == .error || stream.streamError != nil { return nil }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
        if stream.streamStatus == .error || stream.streamError != nil { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func normalizedTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    static func normalizedArtist(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "未知歌手" || trimmed == "unknown" || trimmed == "-" {
            return ""
        }
        return trimmed
            .replacingOccurrences(of: #"[、,&/\\]+"#, with: "/", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    func matchesTrack(title candidateTitle: String, artist candidateArtist: String) -> Bool {
        let t1 = Self.normalizedTitle(self.title)
        let t2 = Self.normalizedTitle(candidateTitle)
        guard !t1.isEmpty, t1 == t2 else { return false }
        let a1 = Self.normalizedArtist(self.artist)
        let a2 = Self.normalizedArtist(candidateArtist)
        return a1 == a2 || a1.isEmpty || a2.isEmpty
    }
}

struct SongLibrary {
    struct Catalog: Codable { let version: Int; let songs: [LibrarySong] }
    let root: URL
    let resolvedRoot: URL
    let songs: [LibrarySong]
    /// Number of distinct songs in this catalog whose relative media paths point inside `Songs/<folderName>/`.
    private let folderReferenceCounts: [String: Int]
    static var bundledRoot: URL? { Bundle.main.resourceURL?.appendingPathComponent("SongLibrary", isDirectory: true) }
    static var userRoot: URL {
        StorageLocations.dataRoot.appendingPathComponent("SongLibrary", isDirectory: true)
    }

    init(root: URL) throws {
        let data = try Data(contentsOf: root.appendingPathComponent("catalog.json"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard catalog.version == 1 else { throw AppFailure(message: "不支持此曲库版本。") }
        guard Set(catalog.songs.map(\.id)).count == catalog.songs.count else { throw AppFailure(message: "曲库中存在重复的曲目编号。") }
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        let songsDirPrefix = resolved.appendingPathComponent("Songs", isDirectory: true).path + "/"
        var counts: [String: Int] = [:]
        counts.reserveCapacity(catalog.songs.count)
        for song in catalog.songs {
            var touchedFolders = Set<String>()
            for rel in [song.accompaniment, song.video, song.lyrics].compactMap({ $0 }) where !rel.isEmpty && !rel.hasPrefix("/") {
                let candidatePath = resolved.appendingPathComponent(rel).standardizedFileURL.path
                if candidatePath.hasPrefix(songsDirPrefix) {
                    let rest = candidatePath.dropFirst(songsDirPrefix.count)
                    if let slash = rest.firstIndex(of: "/") {
                        touchedFolders.insert(String(rest[..<slash]))
                    }
                }
            }
            for folderName in touchedFolders {
                counts[folderName, default: 0] += 1
            }
        }
        self.root = root
        self.resolvedRoot = resolved
        self.songs = catalog.songs
        self.folderReferenceCounts = counts
    }

    func url(_ relativePath: String) throws -> URL {
        // Zero-copy linked external media path (starts with "/")
        if relativePath.hasPrefix("/") {
            let external = URL(fileURLWithPath: relativePath).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: external.path, isDirectory: &isDir),
                  !isDir.boolValue,
                  FileManager.default.isReadableFile(atPath: external.path) else {
                throw AppFailure(message: "外部曲目文件不存在或不可读取：\(external.lastPathComponent)")
            }
            return external
        }
        let base = resolvedRoot
        let url = base.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(base.path + "/"), FileManager.default.fileExists(atPath: url.path) else {
            throw AppFailure(message: "曲库文件不存在或路径无效：\(relativePath)")
        }
        return url
    }

    /// Folders created by local/private-source imports (`download-<uuid>`) or legacy managed folders are owned by the app.
    /// Zero-copy linked references NEVER return an external folder so trashing a song never deletes user originals.
    func managedFolder(for song: LibrarySong) -> URL? {
        if song.isLinkedReference == true || song.accompaniment.hasPrefix("/") { return nil }
        let isDownload = song.id.hasPrefix("download-") && UUID(uuidString: String(song.id.dropFirst("download-".count))) != nil
        let isBaidu = song.id.hasPrefix("baidu-") && !song.accompaniment.isEmpty
        let isLegacyManaged = song.id.hasPrefix("musicdl-") && UUID(uuidString: String(song.id.dropFirst("musicdl-".count))) != nil
        guard isDownload || isBaidu || isLegacyManaged else { return nil }
        // O(1) check that no other song in this catalog shares this Songs/<id>/ folder.
        guard (folderReferenceCounts[song.id] ?? 0) <= 1 else { return nil }
        let relative = "Songs/\(song.id)"
        let base = resolvedRoot
        let folder = base.appendingPathComponent(relative, isDirectory: true)
        let pathPrefix = folder.path + "/"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue,
              folder.resolvingSymlinksInPath().path == folder.path else {
            return nil
        }
        let accompanimentValid: Bool
        if isLegacyManaged {
            accompanimentValid = song.accompaniment.hasPrefix(relative + "/")
        } else {
            accompanimentValid = (try? url(song.accompaniment)).map { $0.path.hasPrefix(pathPrefix) } ?? false
        }
        guard accompanimentValid,
              [song.video, song.lyrics].compactMap({ $0 }).allSatisfy({
                  $0.hasPrefix(relative + "/") &&
                  base.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(pathPrefix)
              }) else { return nil }
        return folder
    }
}
