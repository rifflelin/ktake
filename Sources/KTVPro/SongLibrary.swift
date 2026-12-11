import CryptoKit
import Foundation

struct MusicDLReference: Codable, Sendable {
    let id: String
    let source: String
    let album: String
    let identifiers: [String: String]
    let localPath: String?
    var localDirectory: String? = nil

    var isLocal: Bool { source == "local" || source == "local-file" }
}

struct LibrarySong: Identifiable, Codable {
    let id: String
    var title: String
    var artist: String
    var accompaniment: String
    let video: String?
    var lyrics: String?
    let duration: Double?
    var sourceURL: String? = nil
    var lyricsSourceURL: String? = nil
    var lyricStatus: String? = nil
    var musicDL: MusicDLReference? = nil
    var audioSha256: String? = nil
    var displayName: String { "\(artist) — \(title)" }

    /// Computes streaming SHA-256 hex digest of an audio file (64 KB chunks).
    static func sha256Hex(of file: URL) -> String? {
        guard let stream = InputStream(url: file) else { return nil }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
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

    func matchesTrack(source: String?, id: String?, title candidateTitle: String, artist candidateArtist: String) -> Bool {
        if let s = source, !s.isEmpty, let tid = id, !tid.isEmpty,
           let saved = musicDL, saved.source == s && saved.id == tid {
            return true
        }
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
    let songs: [LibrarySong]
    static var bundledRoot: URL? { Bundle.main.resourceURL?.appendingPathComponent("SongLibrary", isDirectory: true) }
    static var userRoot: URL {
        StorageLocations.dataRoot.appendingPathComponent("SongLibrary", isDirectory: true)
    }

    init(root: URL) throws {
        let data = try Data(contentsOf: root.appendingPathComponent("catalog.json"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard catalog.version == 1 else { throw AppFailure(message: "不支持此曲库版本。") }
        guard Set(catalog.songs.map(\.id)).count == catalog.songs.count else { throw AppFailure(message: "曲库中存在重复的曲目编号。") }
        self.root = root
        self.songs = catalog.songs
    }

    func url(_ relativePath: String) throws -> URL {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let url = root.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(base.path + "/"), FileManager.default.fileExists(atPath: url.path) else {
            throw AppFailure(message: "曲库文件不存在或路径无效：\(relativePath)")
        }
        return url
    }

    /// Folders created by local import (`download-<uuid>`) or music-dl (`musicdl-<uuid>`) are owned by the app.
    func managedFolder(for song: LibrarySong) -> URL? {
        let isDownload = song.id.hasPrefix("download-") && UUID(uuidString: String(song.id.dropFirst("download-".count))) != nil
        let isMusicDL = song.id.hasPrefix("musicdl-") && UUID(uuidString: String(song.id.dropFirst("musicdl-".count))) != nil
        guard isDownload || isMusicDL else { return nil }
        let relative = "Songs/\(song.id)"
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let folder = base.appendingPathComponent(relative, isDirectory: true)
        let pathPrefix = folder.path + "/"
        var isDir: ObjCBool = false
        guard folder.resolvingSymlinksInPath().path == folder.path,
              FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let accompanimentValid: Bool
        if isMusicDL {
            accompanimentValid = song.accompaniment.hasPrefix(relative + "/")
        } else {
            accompanimentValid = (try? url(song.accompaniment)).map { $0.path.hasPrefix(pathPrefix) } ?? false
        }
        guard accompanimentValid,
              [song.video, song.lyrics].compactMap({ $0 }).allSatisfy({
                  $0.hasPrefix(relative + "/") &&
                  base.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(pathPrefix)
              }),
              !songs.contains(where: { other in
                  other.id != song.id && [other.accompaniment, other.video, other.lyrics].compactMap { $0 }.contains {
                      base.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(pathPrefix)
                  }
              }) else { return nil }
        return folder
    }
}
