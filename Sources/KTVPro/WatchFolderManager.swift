import CoreServices
import Darwin
import Foundation

struct WatchedFolder: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var path: String
    var name: String
    var includeSubfolders: Bool = true
    var zeroCopyLink: Bool = true
    var enabled: Bool = true
    var lastScanAt: Date? = nil
    var importedCount: Int = 0
    var skippedEncryptedCount: Int = 0

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    enum CodingKeys: String, CodingKey {
        case id, path, name, includeSubfolders, zeroCopyLink, enabled, lastScanAt, importedCount, skippedEncryptedCount
    }

    init(
        id: UUID = UUID(),
        path: String,
        name: String,
        includeSubfolders: Bool = true,
        zeroCopyLink: Bool = true,
        enabled: Bool = true,
        lastScanAt: Date? = nil,
        importedCount: Int = 0,
        skippedEncryptedCount: Int = 0
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.includeSubfolders = includeSubfolders
        self.zeroCopyLink = zeroCopyLink
        self.enabled = enabled
        self.lastScanAt = lastScanAt
        self.importedCount = importedCount
        self.skippedEncryptedCount = skippedEncryptedCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        path = try c.decode(String.self, forKey: .path)
        name = try c.decode(String.self, forKey: .name)
        includeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includeSubfolders) ?? true
        zeroCopyLink = try c.decodeIfPresent(Bool.self, forKey: .zeroCopyLink) ?? true
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        lastScanAt = try c.decodeIfPresent(Date.self, forKey: .lastScanAt)
        importedCount = try c.decodeIfPresent(Int.self, forKey: .importedCount) ?? 0
        skippedEncryptedCount = try c.decodeIfPresent(Int.self, forKey: .skippedEncryptedCount) ?? 0
    }
}

struct WatchedFileFingerprint: Codable, Equatable, Sendable {
    var size: Int64
    var mtime: TimeInterval
    var songID: String?
}

struct WatchScanProgress: Equatable, Sendable {
    var current: Int
    var total: Int
    var currentFileName: String
    var folderName: String
}

struct WatchFolderScanResult: Sendable {
    var importedSongs: [LibrarySong] = []
    var alreadyPresentCount: Int = 0
    var skippedEncryptedCount: Int = 0
    var skippedEncryptedNames: [String] = []
    var prunedMissingCount: Int = 0
    var deferredWritingCount: Int = 0
    var failedCount: Int = 0
    var cancelled: Bool = false
}

private struct WatchFolderPersistence: Codable {
    var version: Int = 1
    var folders: [WatchedFolder] = []
    var seenFiles: [String: WatchedFileFingerprint] = [:]
}

private struct ScannedCandidate: Sendable {
    let url: URL
    let path: String
    let size: Int64
    let mtime: TimeInterval
    let isEncrypted: Bool
    let isVideo: Bool
}

@MainActor
final class WatchFolderStore: ObservableObject {
    @Published private(set) var folders: [WatchedFolder] = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var scanProgress: WatchScanProgress? = nil
    @Published private(set) var lastSummary: String? = nil
    @Published private(set) var lastSkippedEncryptedNames: [String] = []

    private var seenFiles: [String: WatchedFileFingerprint] = [:]
    private let storageURL: URL
    private let watchQueue = DispatchQueue(label: "com.ktake.watchfolders.fsevents", qos: .utility)
    private var fsEventStream: FSEventStreamRef? = nil
    private var debounceTask: Task<Void, Never>?
    private var retryWritingTask: Task<Void, Never>?
    private var scanCancelRequested: Bool = false
    private var changeCallback: (@MainActor () -> Void)?

    nonisolated private static let tempDownloadExtensions: Set<String> = [
        "crdownload", "part", "download", "tmp", "temp", "aria2", "qb", "incomplete", "downloading", "opdownload"
    ]

    nonisolated private static let noiseFolderTokens: [String] = [
        "ringtone", "notification", "alarm", "callrecord", "wechat", "weixin", "dingtalk", "voice_note", ".trash"
    ]

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? StorageLocations.dataRoot.appendingPathComponent("watch-folders.json")
        load()
    }

    var enabledFolderCount: Int {
        folders.filter(\.enabled).count
    }

    var totalSkippedEncryptedCount: Int {
        folders.filter(\.enabled).reduce(0) { $0 + $1.skippedEncryptedCount }
    }

    @discardableResult
    func addFolder(_ url: URL, includeSubfolders: Bool = true, zeroCopyLink: Bool = true) -> WatchedFolder? {
        let std = url.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        if let existing = folders.first(where: { $0.path == std.path }) {
            return existing
        }
        let item = WatchedFolder(
            path: std.path,
            name: std.lastPathComponent.isEmpty ? std.path : std.lastPathComponent,
            includeSubfolders: includeSubfolders,
            zeroCopyLink: zeroCopyLink,
            enabled: true
        )
        folders.append(item)
        save()
        rebuildWatchers()
        return item
    }

    func removeFolder(id: UUID) {
        if let target = folders.first(where: { $0.id == id }) {
            let prefix = target.path.hasSuffix("/") ? target.path : target.path + "/"
            seenFiles = seenFiles.filter { !$0.key.hasPrefix(prefix) }
        }
        folders.removeAll { $0.id == id }
        save()
        rebuildWatchers()
    }

    func toggleEnabled(id: UUID) {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].enabled.toggle()
        save()
        rebuildWatchers()
    }

    func toggleSubfolders(id: UUID) {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].includeSubfolders.toggle()
        save()
        rebuildWatchers()
    }

    func toggleZeroCopy(id: UUID) {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].zeroCopyLink.toggle()
        save()
    }

    func cancelScan() {
        scanCancelRequested = true
    }

    func clearSeenCache(for folderID: UUID? = nil) {
        if let folderID, let target = folders.first(where: { $0.id == folderID }) {
            let prefix = target.path.hasSuffix("/") ? target.path : target.path + "/"
            seenFiles = seenFiles.filter { !$0.key.hasPrefix(prefix) }
        } else {
            seenFiles.removeAll()
        }
        save()
    }

    func startWatching(onChange: @escaping @MainActor () -> Void) {
        changeCallback = onChange
        rebuildWatchers()
    }

    func stopWatching() {
        debounceTask?.cancel()
        debounceTask = nil
        retryWritingTask?.cancel()
        retryWritingTask = nil
        teardownFSEvents()
    }

    private func teardownFSEvents() {
        guard let stream = fsEventStream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        fsEventStream = nil
    }

    /// Uses macOS CoreServices FSEventStream for true arbitrary-depth recursive watching with 1 single OS stream.
    private func rebuildWatchers() {
        teardownFSEvents()
        guard changeCallback != nil else { return }

        let fm = FileManager.default
        var paths: [String] = []
        var seen = Set<String>()
        for folder in folders where folder.enabled {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue, seen.insert(folder.path).inserted {
                paths.append(folder.path)
            }
        }
        guard !paths.isEmpty else { return }

        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, clientInfo, _, _, _, _ in
            guard let clientInfo else { return }
            let store = Unmanaged<WatchFolderStore>.fromOpaque(clientInfo).takeUnretainedValue()
            Task { @MainActor [weak store] in
                store?.scheduleDebouncedChange()
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &ctx,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.6,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, watchQueue)
        if FSEventStreamStart(stream) {
            fsEventStream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func scheduleDebouncedChange(delayNs: UInt64 = 1_100_000_000) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.changeCallback?()
        }
    }

    private func scheduleRetryForWritingFiles() {
        retryWritingTask?.cancel()
        retryWritingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled, let self else { return }
            self.changeCallback?()
        }
    }

    func scanEnabledFolders(
        userLibraryRoot: URL,
        onlyFolderID: UUID? = nil,
        forceRescan: Bool = false
    ) async -> WatchFolderScanResult {
        guard !isScanning else { return WatchFolderScanResult() }
        let targetFolders = folders.filter { folder in
            if let onlyFolderID { return folder.id == onlyFolderID }
            return folder.enabled
        }
        guard !targetFolders.isEmpty else { return WatchFolderScanResult() }

        isScanning = true
        scanCancelRequested = false
        scanProgress = nil
        defer {
            isScanning = false
            scanProgress = nil
        }

        if forceRescan {
            clearSeenCache(for: onlyFolderID)
        }

        var aggregate = WatchFolderScanResult()
        let snapshotSeen = seenFiles
        var updatedSeen = seenFiles
        let libraryRoot = userLibraryRoot

        for folder in targetFolders {
            if scanCancelRequested || Task.isCancelled {
                aggregate.cancelled = true
                break
            }

            // Prune deleted external files belonging to this watched folder off @MainActor (only when mounted/online)
            let folderPath = folder.path
            let folderUUIDString = folder.id.uuidString
            let folderMountCheck: (online: Bool, prunedCount: Int) = await Task.detached(priority: .utility) {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue else {
                    return (false, 0)
                }
                let pruned = LibraryImporter.pruneMissingLinkedSongs(inFolderID: folderUUIDString, root: libraryRoot)
                return (true, pruned.count)
            }.value
            if folderMountCheck.online {
                aggregate.prunedMissingCount += folderMountCheck.prunedCount
            } else {
                // External drive / NAS offline: skip scanning without pruning user's entries
                continue
            }

            let scanned = await Task.detached(priority: .utility) {
                Self.enumerateFolder(folder)
            }.value

            // Filter out files already up-to-date in `seenFiles` (and verify linked song still exists)
            let nowTs = Date().timeIntervalSince1970
            var workItems: [ScannedCandidate] = []
            var folderEncrypted = 0

            for item in scanned {
                if item.isEncrypted {
                    folderEncrypted += 1
                    aggregate.skippedEncryptedCount += 1
                    if aggregate.skippedEncryptedNames.count < 24 {
                        aggregate.skippedEncryptedNames.append(item.url.lastPathComponent)
                    }
                    continue
                }
                if let prev = snapshotSeen[item.path],
                   prev.size == item.size,
                   abs(prev.mtime - item.mtime) < 1.0 {
                    aggregate.alreadyPresentCount += 1
                    continue
                }
                // File stability guard: if file was modified in the last 1.2s, verify it isn't still actively downloading
                if nowTs - item.mtime < 1.2 {
                    let stillGrowing = await Self.isFileActivelyGrowing(item.url, initialSize: item.size)
                    if stillGrowing {
                        aggregate.deferredWritingCount += 1
                        continue
                    }
                }
                workItems.append(item)
            }

            var folderImported = 0
            let totalWork = workItems.count
            let folderWatchRoot = folder.url
            let folderIDStr = folder.id.uuidString
            let useZeroCopy = folder.zeroCopyLink

            for (idx, item) in workItems.enumerated() {
                if scanCancelRequested || Task.isCancelled {
                    aggregate.cancelled = true
                    break
                }
                if totalWork > 1 {
                    scanProgress = WatchScanProgress(
                        current: idx + 1,
                        total: totalWork,
                        currentFileName: item.url.lastPathComponent,
                        folderName: folder.name
                    )
                }

                do {
                    let song = try await LibraryImporter.addLocalMedia(
                        item.url,
                        root: libraryRoot,
                        includeAdjacentLyrics: true,
                        watchRoot: folderWatchRoot,
                        linkedFolderID: folderIDStr,
                        zeroCopyLink: useZeroCopy
                    )
                    updatedSeen[item.path] = WatchedFileFingerprint(
                        size: item.size,
                        mtime: item.mtime,
                        songID: song.id
                    )
                    let isNewImport = !aggregate.importedSongs.contains(where: { $0.id == song.id })
                    if isNewImport {
                        aggregate.importedSongs.append(song)
                        folderImported += 1
                    }
                } catch {
                    aggregate.failedCount += 1
                }
            }

            if let idx = folders.firstIndex(where: { $0.id == folder.id }) {
                folders[idx].lastScanAt = Date()
                if folderImported > 0 {
                    folders[idx].importedCount += folderImported
                }
                folders[idx].skippedEncryptedCount = folderEncrypted
            }
        }

        // Remove stale seenFiles entries off @MainActor ONLY inside online watched folders
        let enabledPaths = folders.filter(\.enabled).map(\.path)
        let seenSnapshotForPrune = updatedSeen
        let prunedSeen = await Task.detached(priority: .utility) { () -> [String: WatchedFileFingerprint] in
            let fm = FileManager.default
            let onlineRoots = enabledPaths.filter { fm.fileExists(atPath: $0) }.map {
                $0.hasSuffix("/") ? $0 : $0 + "/"
            }
            return seenSnapshotForPrune.filter { path, _ in
                let underOnlineRoot = onlineRoots.contains { path.hasPrefix($0) }
                return !underOnlineRoot || fm.fileExists(atPath: path)
            }
        }.value
        let didStateChange = !aggregate.importedSongs.isEmpty
            || aggregate.prunedMissingCount > 0
            || prunedSeen.count != seenFiles.count
            || forceRescan
        seenFiles = prunedSeen
        lastSkippedEncryptedNames = aggregate.skippedEncryptedNames
        if didStateChange {
            save()
        }

        if aggregate.deferredWritingCount > 0 {
            scheduleRetryForWritingFiles()
        }

        if aggregate.cancelled {
            lastSummary = "扫描已中止（本次已入库 \(aggregate.importedSongs.count) 首）"
        } else if !aggregate.importedSongs.isEmpty {
            var parts = ["自动发现并入库 \(aggregate.importedSongs.count) 首新曲目"]
            if aggregate.prunedMissingCount > 0 { parts.append("清理 \(aggregate.prunedMissingCount) 首已删除原文件") }
            if aggregate.skippedEncryptedCount > 0 { parts.append("跳过 \(aggregate.skippedEncryptedCount) 个加密格式") }
            if aggregate.deferredWritingCount > 0 { parts.append("\(aggregate.deferredWritingCount) 个正在下载，稍后自动重试") }
            lastSummary = parts.joined(separator: " · ")
        } else if aggregate.prunedMissingCount > 0 {
            lastSummary = "已同步清理 \(aggregate.prunedMissingCount) 首原文件已移除的曲目"
        } else if aggregate.skippedEncryptedCount > 0 {
            lastSummary = "扫描完成，无新增标准曲目（跳过 \(aggregate.skippedEncryptedCount) 个平台加密格式）"
        } else if aggregate.deferredWritingCount > 0 {
            lastSummary = "检测到 \(aggregate.deferredWritingCount) 个文件正在写入，稍后自动重试"
        } else {
            lastSummary = "扫描完成，所有标准曲目均已同步"
        }

        return aggregate
    }

    private nonisolated static func isFileActivelyGrowing(_ url: URL, initialSize: Int64) async -> Bool {
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let nextSize = vals.fileSize else { return true }
        return Int64(nextSize) != initialSize
    }

    private nonisolated static func enumerateFolder(_ folder: WatchedFolder) -> [ScannedCandidate] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return [] }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !folder.includeSubfolders {
            options.insert(.skipsSubdirectoryDescendants)
        }
        guard let enumerator = fm.enumerator(at: folder.url, includingPropertiesForKeys: keys, options: options) else {
            return []
        }

        var results: [ScannedCandidate] = []
        let audioExts = LibraryImporter.supportedLocalAudioExtensions
        let videoExts = LibraryImporter.supportedLocalVideoExtensions
        let encryptedExts = LibraryImporter.encryptedPlatformExtensions
        let rootLower = folder.path.lowercased()

        while let fileURL = enumerator.nextObject() as? URL {
            let ext = fileURL.pathExtension.lowercased()
            if ext.isEmpty || tempDownloadExtensions.contains(ext) { continue }
            let isAudio = audioExts.contains(ext)
            let isVideo = videoExts.contains(ext)
            let isEncrypted = encryptedExts.contains(ext)
            guard isAudio || isVideo || isEncrypted else { continue }

            // Skip noise folders (ringtones, call recordings, WeChat voice caches) unless user explicitly added that folder
            let relPathLower = fileURL.deletingLastPathComponent().path.lowercased().replacingOccurrences(of: rootLower, with: "")
            if noiseFolderTokens.contains(where: { relPathLower.contains($0) }) { continue }

            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isHidden != true else { continue }
            let size = Int64(values.fileSize ?? 0)
            if !isEncrypted && size < 32_768 { continue } // Skip < 32 KB tiny alerts/clicks
            let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let std = fileURL.resolvingSymlinksInPath().standardizedFileURL
            results.append(ScannedCandidate(
                url: std,
                path: std.path,
                size: size,
                mtime: mtime,
                isEncrypted: isEncrypted,
                isVideo: isVideo
            ))
            if results.count >= 20_000 { break }
        }

        // Process audio before video so same-folder Audio+MV pairs cleanly into 1 song with MV!
        return results.sorted { a, b in
            if a.isVideo != b.isVideo { return !a.isVideo }
            return a.mtime > b.mtime
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let state = try? JSONDecoder().decode(WatchFolderPersistence.self, from: data) else { return }
        folders = state.folders
        seenFiles = state.seenFiles
    }

    private func save() {
        let state = WatchFolderPersistence(version: 1, folders: folders, seenFiles: seenFiles)
        let dest = storageURL
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(state) {
                try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: dest, options: .atomic)
            }
        }
    }
}
