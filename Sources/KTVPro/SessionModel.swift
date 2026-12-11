import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import AppKit
import Combine
import CryptoKit

struct LyricSearchContext: Identifiable {
    let id = UUID()
    let songID: String?
    let sourceURL: URL
    let title: String
    let artist: String
    let duration: Double
}

enum RecordLeadIn: String, CaseIterable, Identifiable {
    case immediate = "直接录制", three = "倒数 3 秒", five = "倒数 5 秒", listen = "提前听 3 秒"
    var id: Self { self }
}

enum LibraryAudioVersion: String, Codable, CaseIterable {
    case original, hqKaraoke, hqInst, fastRoformer, mvsepInst, mvsepKaraoke, karaoke2, standard, highQuality, instHQ3, mdx23c, smallKaraoke

    static let extracted: [Self] = allCases.filter { $0 != .original }

    var label: String {
        switch self {
        case .original: "原唱 / 原音频"
        case .hqKaraoke: "高品质带和声"
        case .hqInst: "高品质不带和声"
        case .fastRoformer: "极速提取"
        case .mvsepInst: "MVSEP 云端纯伴奏"
        case .mvsepKaraoke: "MVSEP 云端留和声"
        case .karaoke2: "Karaoke 2（历史伴奏）"
        case .standard: "标准伴奏"
        case .highQuality: "Kim Vocal 2 伴奏"
        case .instHQ3: "UVR Inst HQ 3 伴奏"
        case .smallKaraoke: "Small Karaoke（历史伴奏）"
        case .mdx23c: "MDX23C-InstVoc HQ 伴奏"
        }
    }

    var extractionModel: AccompanimentExtractor.Model? {
        switch self {
        // Retired models remain valid audio versions for existing selections and WAVs.
        case .original, .mvsepInst, .mvsepKaraoke, .standard, .mdx23c, .karaoke2, .highQuality, .instHQ3, .smallKaraoke: nil
        case .hqKaraoke: .hqKaraoke
        case .hqInst: .hqInst
        case .fastRoformer: .fastRoformer
        }
    }

    var mvsepModel: MvsepCloudModel? {
        switch self {
        case .mvsepInst: .bsRoformer
        case .mvsepKaraoke: .karaoke
        default: nil
        }
    }
}

struct ModelDownloadRequest {
    let song: LibrarySong
    let version: LibraryAudioVersion
    let model: AccompanimentExtractor.Model
    let directory: URL
}

private struct SongPracticeSettings: Codable, Equatable {
    let semitones: Int
    let lyricDelay: Double
    let position: Double
    let lyricsPath: String?
    var usesExtractedAccompaniment: Bool? = nil
    var audioVersion: LibraryAudioVersion? = nil
}

private struct SongPracticeFile: Codable {
    var songs: [String: SongPracticeSettings] = [:]
    var lastSongID: String?
}

private struct MonitorPreferences: Codable {
    static let key = "monitorPreferences"

    let preset: String
    let effects: VocalSettings
    var lowLatencyMonitor: Bool? = nil
}

struct MicTestResult {
    let url: URL
    let level: MicTestLevel
    let frames: AVAudioFramePosition
    let issue: String?

    var summary: String {
        if let issue { return issue }
        if frames == 0 { return "没有收到音频，请检查输入设备和通道。" }
        if level.nearClipping { return "电平接近爆音，请调低声卡增益。" }
        if level.peakDB < -48 { return "输入很弱，请检查麦克风和增益。" }
        return String(format: "收到声音，峰值 %.1f dBFS。", level.peakDB)
    }
}

@MainActor
final class SessionModel: ObservableObject {
    private static let playbackTimescale: CMTimeScale = 48_000
    let player = AVPlayer()
    let audio = AudioEngine()
    private let takePlayer = TakePlayer()
    @Published var devices: [AudioDevice] = []
    @Published var inputID: UInt32 = 0
    @Published var outputID: UInt32 = 0
    @Published var inputChannel = 0
    @Published var microphoneEnabled = false
    @Published var enablingMicrophone = false
    @Published var monitoring = false { didSet { updateEffects() } }
    @Published var lowLatencyMonitor = false { didSet { lowLatencyMonitorChanged() } }
    @Published var monitorGain: Float = 0.8 { didSet { monitorParametersChanged() } }
    @Published var brightness: Float = 2 { didSet { monitorParametersChanged() } }
    @Published var compression: Float = 0.35 { didSet { monitorParametersChanged() } }
    @Published var reverb: Float = 18 { didSet { monitorParametersChanged() } }
    @Published var vocalTuning = VocalTuning() { didSet { monitorParametersChanged() } }
    @Published var videoVolume: Float = 0.65 { didSet { player.volume = videoVolume } }
    static let lyricFontScaleKey = "ktake.lyricFontScale"
    static let mvsepApiTokenKey = "ktake.mvsepApiToken"
    static let mvsepUsageDateKey = "ktake.mvsepUsageDate"
    static let mvsepUsageCountKey = "ktake.mvsepUsageCount"
    @Published var showSettings = false
    @Published var mvsepApiToken: String = {
        UserDefaults.standard.string(forKey: "ktake.mvsepApiToken") ?? ""
    }() {
        didSet {
            UserDefaults.standard.set(mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.mvsepApiTokenKey)
            mvsepAccountStatus = nil
        }
    }
    @Published private(set) var mvsepTodayCount: Int = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date())
        if UserDefaults.standard.string(forKey: "ktake.mvsepUsageDate") == today {
            return max(0, UserDefaults.standard.integer(forKey: "ktake.mvsepUsageCount"))
        }
        return 0
    }()
    @Published private(set) var mvsepAccountStatus: String? = nil
    @Published private(set) var mvsepCheckingAccount = false
    @Published var lyricFontScale: Double = {
        let saved = UserDefaults.standard.object(forKey: "ktake.lyricFontScale") as? Double
        return min(1.50, max(0.75, saved ?? 1.0))
    }() {
        didSet {
            let clamped = min(1.50, max(0.75, lyricFontScale))
            if clamped != lyricFontScale {
                lyricFontScale = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.lyricFontScaleKey)
        }
    }
    @Published private(set) var preset = "自然人声"
    @Published var mediaURL: URL?
    @Published var accompanimentURL: URL?
    @Published var lyricsURL: URL?
    @Published var lyrics = Lyrics.empty
    @Published var customLyricsVersions: [CustomLyricsVersion] = []
    @Published var activeCustomLyricsId: String? = nil
    private var originalLyricsURL: URL? = nil
    @Published var lyricDelay = 0.0 { didSet { savePracticeSettings() } }
    @Published var videoDuration = 0.0
    @Published var mediaReady = false
    @Published var loadingMedia = false
    @Published var isPlaying = false
    @Published private(set) var isPlayAlongActive = false
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var isRecording = false
    @Published var isRecordingPaused = false
    @Published var showFinishRecordConfirm = false
    @Published private(set) var recordedRanges: [RecordedTimelineRange] = []
    @Published var isFinalizing = false
    @Published var recordingSeconds = 0.0
    @Published var meter = AudioMeter()
    @Published var takes: [Take] = []
    @Published var playingTakeID: UUID?
    @Published var recordLeadIn: RecordLeadIn = .three
    @Published private(set) var recordCountdown: Int?
    @Published private(set) var isRecordArmed = false
    @Published private(set) var loopA: Double?
    @Published private(set) var loopB: Double?
    @Published private(set) var loopEnabled = false
    @Published private(set) var punchRange: PracticeRange?
    @Published private(set) var isTestingMic = false
    @Published private(set) var isFinishingMicTest = false
    @Published private(set) var playingMicTest = false
    @Published private(set) var micTestResult: MicTestResult?
    @Published private(set) var micTestRemaining = 5
    @Published var status = "导入一首 MV，准备开始。"
    @Published var errorMessage: String?
    @Published var permissionDenied = false
    @Published private(set) var songs: [LibrarySong] = []
    @Published private(set) var hiddenSongIDs: Set<String> = []
    @Published private(set) var selectedSongID: String?
    struct ToastNotice: Equatable {
        enum Kind: Equatable { case success, info, error }
        let id = UUID()
        let text: String
        let kind: Kind
    }

    @Published private(set) var semitones = 0
    @Published private(set) var preparingPitch = false
    @Published private(set) var pitchProgress = 0.0
    @Published private(set) var extractedAccompaniments: [String: [LibraryAudioVersion: URL]] = [:]
    @Published private(set) var lastBackingVersions: [String: LibraryAudioVersion] = [:]
    @Published private(set) var singingScore = SingingScoreSnapshot()
    @Published private(set) var separatingSongID: String?
    @Published private(set) var accompanimentProgress: AccompanimentExtractor.Progress?
    @Published var modelDownloadRequest: ModelDownloadRequest?
    @Published private(set) var toastNotice: ToastNotice?
    private var toastClearTask: Task<Void, Never>?
    private(set) var separatingModel: AccompanimentExtractor.Model?
    private(set) var separatingLabel: String?
    @Published private(set) var pendingAudioVersion: LibraryAudioVersion?
    private var separationTask: Task<Void, Never>?
    private var separationGeneration: UUID?
    private let scoreEngine = SingingScoreEngine()
    private var pitchGuideTask: Task<Void, Never>?
    private var scoreLoopTask: Task<Void, Never>?
    private var audioVersionTask: Task<Void, Never>?
    private let libraryRoot: URL?
    private var songLibraries: [String: SongLibrary] = [:]
    private let userLibraryRoot: URL?
    let musicDLImporter: MusicDLImporter?
    @Published private(set) var musicDLDownloadDirectory: URL?
    private let takesDirectory: URL
    private let moveToTrash: (URL) throws -> URL
    private let monitorDefaults: UserDefaults
    private let practiceSettingsURL: URL?
    private var practice = SongPracticeFile()
    private var lastPracticeWrite = Date.distantPast
    private var writer: RecordingWriter?
    private var activeTake: Take?
    private var recordingAnchor: (host: CMTime, song: Double)?
    private var recordArm: (id: UUID, start: Double, preRollBacking: Bool, continuingSession: Bool)?
    private var recordArmTask: Task<Void, Never>?
    private var recordBoundary: Any?
    private var recordingSessionID: UUID?
    private var liveSegmentURL: URL?
    private var liveSegmentStartSongSec: Double?
    private var sealedSegments: [RecordedSegmentFile] = []
    private var pendingSegmentFinishes = 0
    private var pendingFinishAction: (() -> Void)?
    private var acapellaCursorSec: Double = 0
    private var segmentCounter = 0
    private var loopBoundary: Any?
    private var loopingSeek = false
    private var punch: (take: Take, sourceRange: PracticeRange, restore: () -> Void)?
    private var micTestWriter: RecordingWriter?
    private var micTestURL: URL?
    private var micTestStarted = 0.0
    private var recordStarted = Date()
    private var timer: Timer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?
    private var loadingGeneration = UUID()
    let didImportAccompaniment = PassthroughSubject<String, Never>()
    let didSeekPlayback = PassthroughSubject<Void, Never>()
    private var installedSong: SongComposition?
    private var livePitchTap: LivePitchTapController?
    private var takePlaybackRestoresMonitoring = false
    private var takeReviewActive = false
    private var takeReviewRestoresMonitoring = false
    private var captureBusy: Bool { isRecording || isFinalizing || enablingMicrophone || isTestingMic || isFinishingMicTest || takeReviewActive }
    var busy: Bool { captureBusy || isRecordArmed || punchRange != nil }
    var canSeekOnStage: Bool {
        mediaReady && !isFinalizing && !enablingMicrophone && !isTestingMic && !isFinishingMicTest && !takeReviewActive && punchRange == nil
    }
    var canToggleStagePlayback: Bool {
        (mediaReady || isRecording) && !isFinalizing && !enablingMicrophone && !isTestingMic && !isFinishingMicTest && !takeReviewActive && punchRange == nil
    }
    var canPressRecord: Bool {
        isRecording || isRecordArmed || (microphoneEnabled && !captureBusy && separatingSongID == nil
            && pendingAudioVersion == nil && !loadingMedia && (!hasSong || mediaReady))
    }
    var practiceRange: PracticeRange? {
        guard let loopA, let loopB else { return nil }
        let range = PracticeRange(start: loopA, end: loopB)
        return range.isValid ? range : nil
    }
    var inputs: [AudioDevice] { devices.filter { $0.inputChannels > 0 } }
    var outputs: [AudioDevice] { devices.filter { $0.outputChannels > 0 } }
    var inputDevice: AudioDevice? { inputs.first { $0.id == inputID } }
    var outputDevice: AudioDevice? { outputs.first { $0.id == outputID } }
    var librarySong: LibrarySong? { songs.first { $0.id == selectedSongID } }
    func playAlongChartURL(for songID: String) -> URL? {
        try? songLibraries[songID]?.url("PlayAlong/\(songID).json")
    }
    var playAlongAnalysisCache: URL? {
        userLibraryRoot?.appendingPathComponent("PlayAlongAnalysis", isDirectory: true)
    }

    func setPlayAlongActive(_ active: Bool) {
        guard isPlayAlongActive != active else { return }
        if active { stopTakePlayback() }
        player.isMuted = active
        isPlayAlongActive = active
    }
    var songTitle: String { librarySong?.displayName ?? (accompanimentURL ?? mediaURL)?.deletingPathExtension().lastPathComponent ?? "未选择歌曲" }
    var pitchLabel: String { semitones == 0 ? "原调" : String(format: "%+d 半音", semitones) }
    var audioSourceLabel: String {
        if isPlayAlongActive { return "弹唱 · 歌曲音频已静音" }
        if accompanimentURL != nil {
            let source = selectedSongID.flatMap { id in
                extractedAccompaniments[id].map { _ in libraryAudioVersion(for: id).label }
            } ?? "独立伴奏"
            return source + (mediaURL != nil ? " · MV 原音已关闭" : " · 人声单独录制")
        }
        return mediaURL != nil ? "播放 MV 自带音轨" : "导入伴奏后即可跟唱"
    }
    var currentLyricIndex: Int? {
        // AVPlayer can report an exact seek one 48 kHz tick before the requested time.
        lyrics.index(at: position - lyricDelay + 2.0 / Double(Self.playbackTimescale))
    }

    /// High-frequency playback position for 60fps lyric sweep and stage animations without triggering @Published diffs.
    func livePlaybackPosition() -> Double {
        guard mediaReady, !loadingMedia else { return position }
        if player.rate > 0 {
            let seconds = player.currentTime().seconds
            if seconds.isFinite { return min(max(0, seconds), max(duration, 0)) }
        }
        return position
    }

    /// High-frequency lyric clock aligned with lyricDelay.
    func liveLyricSeconds() -> Double {
        livePlaybackPosition() - lyricDelay + 2.0 / Double(Self.playbackTimescale)
    }
    var showsVideo: Bool { mediaReady && mediaURL != nil && position < videoDuration }
    var hasSong: Bool { mediaURL != nil || accompanimentURL != nil }
    var canSearchLyrics: Bool { hasSong && !busy && !loadingMedia }

    init(libraryRoot: URL? = SongLibrary.bundledRoot, userLibraryRoot: URL? = SongLibrary.userRoot,
         takesDirectory: URL = Take.directory, musicDLImporter: MusicDLImporter? = nil,
         monitorDefaults: UserDefaults = .standard,
         moveToTrash: @escaping (URL) throws -> URL = Take.moveToSystemTrash) {
        self.libraryRoot = libraryRoot
        self.userLibraryRoot = userLibraryRoot
        self.musicDLImporter = musicDLImporter ?? userLibraryRoot.map { MusicDLImporter(libraryRoot: $0) }
        self.musicDLDownloadDirectory = self.musicDLImporter?.downloadLocation.customDirectory
        self.takesDirectory = takesDirectory
        self.moveToTrash = moveToTrash
        self.monitorDefaults = monitorDefaults
        practiceSettingsURL = userLibraryRoot?.appendingPathComponent("practice-settings.json")
        if let data = monitorDefaults.data(forKey: MonitorPreferences.key),
           let saved = try? JSONDecoder().decode(MonitorPreferences.self, from: data) {
            let effects = saved.effects.bounded
            preset = saved.preset
            monitorGain = effects.gain
            brightness = effects.brightness
            compression = effects.compression
            reverb = effects.reverb
            vocalTuning = effects.tuning
            lowLatencyMonitor = saved.lowLatencyMonitor ?? false
        }
        if let practiceSettingsURL, let data = try? Data(contentsOf: practiceSettingsURL) {
            practice = (try? JSONDecoder().decode(SongPracticeFile.self, from: data)) ?? SongPracticeFile()
        }
        player.volume = videoVolume
        takes = Take.loadAll(in: takesDirectory)
        backfillMissingTakeScores()
        refreshDevices()
        audio.configurationChanged = { [weak self] in self?.handleDeviceChange() }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mediaReady, !self.loadingMedia else { return }
                // A callback queued before a track switch can carry the old item's timestamp.
                let time = self.player.currentTime().seconds
                if time.isFinite { self.position = time }
                self.isPlaying = self.player.rate > 0
                self.syncScoreLoopState()
                if self.isRecording, let punch = self.punchRange, self.position >= punch.end {
                    self.stopRecording()
                } else if let arm = self.recordArm, arm.preRollBacking, self.player.rate > 0 {
                    let rem = arm.start - self.position
                    if rem <= 0.03 {
                        self.commitArmedRecording(arm.id, continuingPlayback: true)
                    } else {
                        self.recordCountdown = max(1, Int(ceil(rem)))
                    }
                } else if self.isRecording, self.writer != nil, self.punchRange == nil {
                    self.refreshLiveRecordedRanges()
                } else if self.loopEnabled, self.isPlaying, let range = self.practiceRange, self.position >= range.end {
                    self.restartLoop()
                }
                if self.isPlaying, Date().timeIntervalSince(self.lastPracticeWrite) >= 5 {
                    self.savePracticeSettings()
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.isPlaying = false
                if self.isRecording { self.stopRecording() }
                else if self.isRecordArmed { self.cancelRecordPreparation() }
                else if self.loopEnabled { self.restartLoop(resume: true) }
                else { self.position = self.duration; self.savePracticeSettings() }
            }
        }
        stallObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if self.isRecording { self.stopRecording(interrupted: true, reason: "伴奏播放中断，已保留目前录到的人声。") }
                else if self.isRecordArmed { self.cancelRecordPreparation() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refreshLibrary(autoSelect: true)
    }

    func setMusicDLDownloadDirectory(_ url: URL?) async throws {
        guard let musicDLImporter else { return }
        musicDLDownloadDirectory = try await musicDLImporter.setDownloadDirectory(url)
    }

    func refreshLibrary(autoSelect: Bool = false) {
        guard !busy, !loadingMedia else { return }
        do {
            let hidden: Set<String>
            if let file = hiddenSongsFile, FileManager.default.fileExists(atPath: file.path) {
                hidden = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
            } else { hidden = [] }
            var loadedSongs: [LibrarySong] = []
            var libraries: [String: SongLibrary] = [:]
            for root in [libraryRoot, userLibraryRoot].compactMap({ $0 }) {
                guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { continue }
                let loaded = try SongLibrary(root: root)
                for song in loaded.songs where libraries[song.id] == nil && !hidden.contains(song.id) {
                    let isAvailable: Bool
                    if song.musicDL != nil {
                        isAvailable = !song.id.hasPrefix("musicdl-") || (try? loaded.url("Songs/\(song.id)")) != nil
                    } else {
                        isAvailable = (try? loaded.url(song.accompaniment)) != nil
                    }
                    guard isAvailable else { continue }
                    libraries[song.id] = loaded
                    loadedSongs.append(song)
                }
            }
            songLibraries = libraries
            extractedAccompaniments = loadedSongs.reduce(into: [:]) { tracks, song in
                for version in LibraryAudioVersion.extracted {
                    guard let destination = extractedDestination(for: song, version: version),
                          let info = try? destination.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
                          info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) > 44 else { continue }
                    tracks[song.id, default: [:]][version] = destination
                }
            }
            hiddenSongIDs = hidden
            songs = loadedSongs
            if autoSelect {
                let recent = songs.first(where: { $0.id == practice.lastSongID })
                let canOpenImmediately: (LibrarySong) -> Bool = { song in
                    self.extractedAccompaniments[song.id]?[self.preferredAudioVersion(for: song.id)] != nil
                        || self.availableLibraryAudio(for: song) != nil
                }
                if let recent, canOpenImmediately(recent) {
                    selectSong(recent.id)
                } else if let song = songs.first(where: canOpenImmediately) {
                    selectSong(song.id)
                }
            }
        } catch { errorMessage = "无法读取曲库：\(error.localizedDescription)" }
    }

    private var hiddenSongsFile: URL? { userLibraryRoot?.appendingPathComponent("hidden-songs.json") }

    private func saveHiddenSongs(_ ids: Set<String>) throws {
        guard let file = hiddenSongsFile else { throw AppFailure(message: "无法访问本地曲库。") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ids.sorted()).write(to: file, options: .atomic)
    }

    private func managedSongFolder(_ song: LibrarySong) -> URL? {
        guard let library = songLibraries[song.id], let userLibraryRoot,
              library.root.resolvingSymlinksInPath().path == userLibraryRoot.resolvingSymlinksInPath().path else { return nil }
        return library.managedFolder(for: song)
    }

    func canTrashLibrarySong(_ song: LibrarySong) -> Bool { managedSongFolder(song) != nil }

    func removeLibrarySong(_ id: String, moveFiles: Bool) {
        guard !busy, !loadingMedia, separatingSongID != id, let song = songs.first(where: { $0.id == id }) else { return }
        do {
            if moveFiles {
                guard let folder = managedSongFolder(song) else {
                    throw AppFailure(message: "曲目文件已变动。请刷新曲库后重试。")
                }
                _ = try moveToTrash(folder)
                if let userLibraryRoot {
                    LibraryImporter.removeSongEntry(id: id, root: userLibraryRoot)
                }
                if hiddenSongIDs.contains(id) {
                    try? saveHiddenSongs(hiddenSongIDs.subtracting([id]))
                }
            } else {
                try saveHiddenSongs(hiddenSongIDs.union([id]))
            }
            if selectedSongID == id {
                selectedSongID = nil
                rebuildSong(videoURL: nil, accompanimentURL: nil)
                clearLyrics()
            }
            refreshLibrary()
            status = moveFiles ? "已将曲目移到废纸篓。" : "已隐藏曲目，可从曲库菜单恢复。"
        } catch { errorMessage = "无法移出曲目：\(error.localizedDescription)" }
    }

    func restoreHiddenSongs() {
        guard !busy, !loadingMedia, !hiddenSongIDs.isEmpty else { return }
        do {
            try saveHiddenSongs([])
            refreshLibrary()
            status = "已恢复隐藏的曲目。"
        } catch { errorMessage = "无法恢复曲目：\(error.localizedDescription)" }
    }

    func revealLibrarySong(_ song: LibrarySong) {
        let url = extractedAccompaniments[song.id]?[libraryAudioVersion(for: song.id)] ?? availableLibraryAudio(for: song)
        guard let url else {
            errorMessage = song.musicDL == nil ? "找不到曲目的伴奏文件。" : "这首歌暂无本地音频。请先在曲库中打开它。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func availableLibraryAudio(for song: LibrarySong) -> URL? {
        guard let library = songLibraries[song.id] else { return nil }
        if song.musicDL != nil { return musicDLImporter?.availableAudio(for: song, library: library) }
        return (try? library.url(song.accompaniment)).map { AudioContainerSniffer.openableURL(for: $0) }
    }

    private func originalMix(for backing: URL?, songID: String?) -> URL? {
        guard let backing, let songID, let song = songs.first(where: { $0.id == songID }) else { return nil }
        let location = backing.resolvingSymlinksInPath().standardizedFileURL
        guard extractedAccompaniments[songID]?.values.contains(where: {
            $0.resolvingSymlinksInPath().standardizedFileURL == location
        }) == true else { return nil }
        return availableLibraryAudio(for: song)
    }

    func selectSong(_ id: String, audioVersion: LibraryAudioVersion? = nil) {
        guard !busy, !loadingMedia, let library = songLibraries[id], let song = songs.first(where: { $0.id == id }) else { return }
        if id == selectedSongID, let audioVersion {
            setLibraryAudioVersion(for: song, version: audioVersion)
            return
        }
        cancelAudioVersionSwitch()
        let version = audioVersion ?? preferredAudioVersion(for: id)
        if let audio = extractedAccompaniments[id]?[version] ?? availableLibraryAudio(for: song) {
            openLibrarySong(song, in: library, audio: audio)
            return
        }
        guard song.musicDL != nil, let musicDLImporter else {
            errorMessage = "找不到曲目的伴奏文件。"
            return
        }
        guard separatingSongID != id else { return }
        if isPlaying { togglePlayback() }
        loadingMedia = true
        status = "正在准备「\(song.title)」的播放音频…"
        loadTask?.cancel()
        let generation = UUID()
        loadingGeneration = generation
        loadTask = Task {
            do {
                let audio = try await musicDLImporter.prepareAudio(for: song, library: library)
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                loadingMedia = false
                if selectedSongID == id {
                    rebuildSong(videoURL: mediaURL, accompanimentURL: audio, preservePlayback: true)
                } else {
                    openLibrarySong(song, in: library, audio: audio)
                }
            } catch {
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                loadingMedia = false
                status = "未能打开「\(song.title)」。"
                errorMessage = "无法打开曲目：\(error.localizedDescription)"
            }
        }
    }

    private func openLibrarySong(_ song: LibrarySong, in library: SongLibrary, audio: URL, importedFrom file: URL? = nil) {
        do {
            let video = try song.video.map { try library.url($0) } ?? (file == nil ? nil : mediaURL)
            let manualLyric = savedSearchLyricsURL(key: "song:\(song.id)")
                .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            let lyric = try manualLyric ?? song.lyrics.map { try library.url($0) }
            let previousKey = file.flatMap { practiceKey(songID: nil, videoURL: nil, accompanimentURL: $0) }
            changePracticeSong(to: song.id, videoURL: video, accompanimentURL: audio, defaultLyrics: lyric,
                               keepUnassignedLyrics: file != nil && accompanimentURL == nil, fallbackPracticeKey: previousKey)
        } catch { errorMessage = "无法打开曲目：\(error.localizedDescription)" }
    }

    private func extractedDestination(for song: LibrarySong, version: LibraryAudioVersion) -> URL? {
        guard let userLibraryRoot else { return nil }
        let filenames: (managed: String, separate: String)
        switch version {
        case .original: return nil
        case .hqKaraoke: filenames = ("KTake HQ Karaoke.wav", "hq-karaoke.wav")
        case .hqInst: filenames = ("KTake HQ Instrumental.wav", "hq-instrumental.wav")
        case .fastRoformer: filenames = ("KTake Fast Instrumental.wav", "fast-instrumental.wav")
        case .mvsepInst: filenames = ("KTake MVSEP Instrumental.wav", "mvsep-instrumental.wav")
        case .mvsepKaraoke: filenames = ("KTake MVSEP Karaoke.wav", "mvsep-karaoke.wav")
        case .karaoke2: filenames = ("KTake Karaoke 2.wav", "karaoke-2.wav")
        case .standard: filenames = ("KTake Instrumental.wav", "instrumental.wav")
        case .highQuality: filenames = ("KTake Instrumental HQ.wav", "instrumental-hq.wav")
        case .instHQ3: filenames = ("KTake Instrumental UVR.wav", "instrumental-uvr.wav")
        case .smallKaraoke: filenames = ("KTake Small Karaoke.wav", "small-karaoke.wav")
        case .mdx23c: filenames = ("KTake Instrumental MDX23C.wav", "instrumental-mdx23c.wav")
        }
        if let folder = managedSongFolder(song) {
            return folder.appendingPathComponent(filenames.managed)
        }
        // Bundled songs live in the signed app and use separate writable storage.
        let key = SHA256.hash(data: Data(song.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return userLibraryRoot.appendingPathComponent("ExtractedAccompaniments", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
            .appendingPathComponent(filenames.separate)
    }

    private func preferredAudioVersion(for id: String) -> LibraryAudioVersion {
        let saved = practice.songs["song:\(id)"]
        let versions = extractedAccompaniments[id]
        if let version = saved?.audioVersion {
            if version == .original || versions?[version] != nil { return version }
        } else if saved?.usesExtractedAccompaniment == false { return .original }
        return LibraryAudioVersion.extracted.first { versions?[$0] != nil } ?? .original
    }

    func libraryAudioVersion(for id: String) -> LibraryAudioVersion {
        if selectedSongID == id {
            return extractedAccompaniments[id]?.first { $0.value == accompanimentURL }?.key ?? .original
        }
        return preferredAudioVersion(for: id)
    }

    func availableAudioVersions(for id: String) -> [LibraryAudioVersion] {
        [.original] + LibraryAudioVersion.extracted.filter { extractedAccompaniments[id]?[$0] != nil }
    }

    func extractedVersions(for id: String) -> [LibraryAudioVersion] {
        LibraryAudioVersion.extracted.filter { extractedAccompaniments[id]?[$0] != nil }
    }

    func preferredExtractedVersion(for id: String) -> LibraryAudioVersion? {
        let versions = extractedAccompaniments[id]
        if let current = selectedSongID == id ? libraryAudioVersion(for: id) : nil,
           current != .original, versions?[current] != nil {
            return current
        }
        if let last = lastBackingVersions[id], last != .original, versions?[last] != nil {
            return last
        }
        if let saved = practice.songs["song:\(id)"]?.audioVersion, saved != .original, versions?[saved] != nil {
            return saved
        }
        return LibraryAudioVersion.extracted.first { versions?[$0] != nil }
    }

    private func cancelAudioVersionSwitch() {
        audioVersionTask?.cancel()
        audioVersionTask = nil
        pendingAudioVersion = nil
    }

    func setLibraryAudioVersion(for song: LibrarySong, version: LibraryAudioVersion) {
        guard !busy, !loadingMedia, let library = songLibraries[song.id],
              version == .original || extractedAccompaniments[song.id]?[version] != nil else { return }
        if version != .original { lastBackingVersions[song.id] = version }
        if selectedSongID != song.id {
            selectSong(song.id, audioVersion: version)
            return
        }
        if pendingAudioVersion == version { return }
        cancelAudioVersionSwitch()
        if libraryAudioVersion(for: song.id) == version { return }

        let target = extractedAccompaniments[song.id]?[version] ?? availableLibraryAudio(for: song)
        let video = mediaURL
        let pitch = semitones
        pendingAudioVersion = version
        audioVersionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.cancelAudioVersionSwitch() }
            }
            do {
                let audio: URL
                if let target { audio = target }
                else if song.musicDL != nil, self.separatingSongID != song.id, let importer = self.musicDLImporter {
                    audio = try await importer.prepareAudio(for: song, library: library)
                } else {
                    throw AppFailure(message: "原音频暂不可用。")
                }
                let prepared = try await self.prepareSong(videoURL: video, accompanimentURL: audio, semitones: pitch)
                guard !Task.isCancelled, self.selectedSongID == song.id, !self.busy, !self.loadingMedia else { return }
                let previous = self.installedSong
                let previousPosition = self.player.currentTime().seconds
                let wasPlaying = self.player.rate > 0
                self.audioVersionTask = nil
                self.pendingAudioVersion = nil
                self.rebuildSong(videoURL: video, accompanimentURL: audio, preservePlayback: true, preparedSong: prepared,
                                 onFailure: { [weak self] in
                    guard let self, let previous else { return }
                    self.rebuildSong(videoURL: previous.videoURL, accompanimentURL: previous.accompanimentURL,
                                     restorePosition: previousPosition, preparedSong: previous, onReady: { [weak self] in
                        if wasPlaying { self?.togglePlayback() }
                    })
                })
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = "无法切换音轨：\(error.localizedDescription)"
            }
        }
    }

    func extractAccompaniment(for song: LibrarySong, version: LibraryAudioVersion, approvedModelDirectory: URL? = nil) {
        if let mvsepModel = version.mvsepModel {
            extractWithMvsep(for: song, version: version, mvsepModel: mvsepModel)
            return
        }
        guard let model = version.extractionModel, model.isSupported, !busy, !loadingMedia, separatingSongID == nil,
              extractedAccompaniments[song.id]?[version] == nil, let library = songLibraries[song.id],
              let destination = extractedDestination(for: song, version: version),
              let userLibraryRoot else { return }
        let available = availableLibraryAudio(for: song)
        guard available != nil || (song.musicDL != nil && musicDLImporter != nil) else {
            errorMessage = "找不到曲目的原音频。"
            return
        }
        let engineDirectory = userLibraryRoot.deletingLastPathComponent().appendingPathComponent("Separation", isDirectory: true)
        let location: AccompanimentExtractor.ModelLocation
        do {
            location = try AccompanimentExtractor.modelLocation(for: model, engineDirectory: engineDirectory,
                                                               modelDirectory: StorageLocations.modelRoot)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if location.installed == nil && approvedModelDirectory != location.destination {
            modelDownloadRequest = ModelDownloadRequest(song: song, version: version, model: model, directory: location.destination)
            return
        }
        let startingVersion = libraryAudioVersion(for: song.id)
        let generation = UUID()
        separationGeneration = generation
        separatingModel = model
        separatingLabel = version.label
        separatingSongID = song.id
        status = "正在准备提取「\(song.title)」的伴奏…"
        separationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.accompanimentProgress = nil
                self.separatingModel = nil
                self.separatingLabel = nil
                self.separatingSongID = nil
                self.separationGeneration = nil
                self.separationTask = nil
            }
            do {
                if location.installed == nil {
                    self.accompanimentProgress = .init(phase: .downloadingModel, completed: nil, total: nil, remainingSeconds: nil)
                    try await AccompanimentExtractor.downloadModel(model, to: location.destination, engineDirectory: engineDirectory) { _ in }
                    self.accompanimentProgress = nil
                }
                let source: URL
                if let available { source = available }
                else if let importer = self.musicDLImporter { source = try await importer.prepareAudio(for: song, library: library) }
                else { throw AppFailure(message: "找不到曲目的原音频。") }
                try await AccompanimentExtractor.extract(source: source, destination: destination,
                                                         engineDirectory: engineDirectory, model: model,
                                                         weights: location.installed ?? location.destination,
                                                         progress: { [weak self] progress in
                    guard let self, self.separationGeneration == generation,
                          self.separationTask?.isCancelled == false else { return }
                    self.accompanimentProgress = progress
                }) { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.separationGeneration == generation,
                              self.separationTask?.isCancelled == false else { return }
                        self.status = message
                    }
                }
                self.extractedAccompaniments[song.id, default: [:]][version] = destination
                self.lastBackingVersions[song.id] = version
                self.status = "「\(song.title)」的\(version.label)已就绪。"
                var switched = false
                if !Task.isCancelled, self.selectedSongID == song.id {
                    self.loadPitchGuideForCurrentSong()
                    if !self.isPlaying, self.pendingAudioVersion == nil,
                       self.libraryAudioVersion(for: song.id) == startingVersion {
                        self.setLibraryAudioVersion(for: song, version: version)
                        switched = true
                    }
                }
                self.showToast(
                    switched
                        ? "「\(song.title)」\(version.label)已提取完成并自动切换"
                        : "「\(song.title)」\(version.label)已提取完成，可在音轨菜单切换",
                    kind: .success,
                    seconds: 5.0
                )
            } catch is CancellationError {
                self.status = "已取消提取伴奏。"
                self.showToast("已取消提取「\(song.title)」伴奏", kind: .info, seconds: 3.0)
            } catch {
                self.status = "提取伴奏失败。"
                self.errorMessage = error.localizedDescription
                self.showToast("提取伴奏失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
            }
        }
    }

    private func incrementMvsepTodayUsage() {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date())
        let prevDate = UserDefaults.standard.string(forKey: Self.mvsepUsageDateKey)
        let next = (prevDate == today ? max(0, UserDefaults.standard.integer(forKey: Self.mvsepUsageCountKey)) : 0) + 1
        UserDefaults.standard.set(today, forKey: Self.mvsepUsageDateKey)
        UserDefaults.standard.set(next, forKey: Self.mvsepUsageCountKey)
        mvsepTodayCount = next
    }

    func checkMvsepAccountStatus() {
        let token = mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            mvsepAccountStatus = "请先填写 MVSEP API Token"
            return
        }
        mvsepCheckingAccount = true
        mvsepAccountStatus = "正在查询 MVSEP 账号额度…"
        Task { [weak self] in
            let res = await MvsepCloudExtractor.fetchAccountStatus(apiToken: token)
            await MainActor.run {
                self?.mvsepCheckingAccount = false
                self?.mvsepAccountStatus = res.summary
            }
        }
    }

    private func extractWithMvsep(for song: LibrarySong, version: LibraryAudioVersion, mvsepModel: MvsepCloudModel) {
        guard !busy, !loadingMedia, separatingSongID == nil,
              extractedAccompaniments[song.id]?[version] == nil,
              let library = songLibraries[song.id],
              let destination = extractedDestination(for: song, version: version) else { return }
        let token = mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            showSettings = true
            showToast("请先在「设置 → MVSEP 云端伴奏分离」填入免费 API Token", kind: .info, seconds: 5.0)
            return
        }
        let available = availableLibraryAudio(for: song)
        guard available != nil || (song.musicDL != nil && musicDLImporter != nil) else {
            errorMessage = "找不到曲目的原音频。"
            return
        }
        let startingVersion = libraryAudioVersion(for: song.id)
        let generation = UUID()
        separationGeneration = generation
        separatingModel = nil
        separatingLabel = version.label
        separatingSongID = song.id
        status = "正在连接 MVSEP 云端提取「\(song.title)」…"
        separationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.accompanimentProgress = nil
                self.separatingModel = nil
                self.separatingLabel = nil
                self.separatingSongID = nil
                self.separationGeneration = nil
                self.separationTask = nil
            }
            do {
                let source: URL
                if let available { source = available }
                else if let importer = self.musicDLImporter { source = try await importer.prepareAudio(for: song, library: library) }
                else { throw AppFailure(message: "找不到曲目的原音频。") }
                try await MvsepCloudExtractor.extract(
                    source: source,
                    destination: destination,
                    model: mvsepModel,
                    apiToken: token,
                    progress: { [weak self] progress in
                        guard let self, self.separationGeneration == generation,
                              self.separationTask?.isCancelled == false else { return }
                        self.accompanimentProgress = progress
                    },
                    status: { [weak self] message in
                        Task { @MainActor in
                            guard let self, self.separationGeneration == generation,
                                  self.separationTask?.isCancelled == false else { return }
                            self.status = message
                        }
                    }
                )
                self.extractedAccompaniments[song.id, default: [:]][version] = destination
                self.lastBackingVersions[song.id] = version
                self.incrementMvsepTodayUsage()
                self.status = "「\(song.title)」的\(version.label)已就绪。"
                var switched = false
                if !Task.isCancelled, self.selectedSongID == song.id {
                    self.loadPitchGuideForCurrentSong()
                    if !self.isPlaying, self.pendingAudioVersion == nil,
                       self.libraryAudioVersion(for: song.id) == startingVersion {
                        self.setLibraryAudioVersion(for: song, version: version)
                        switched = true
                    }
                }
                self.showToast(
                    switched
                        ? "「\(song.title)」\(version.label)已提取完成并自动切换"
                        : "「\(song.title)」\(version.label)已提取完成，可在音轨菜单切换",
                    kind: .success,
                    seconds: 5.0
                )
            } catch is CancellationError {
                self.status = "已取消 MVSEP 云端分离。"
                self.showToast("已取消「\(song.title)」MVSEP 云端分离", kind: .info, seconds: 3.0)
            } catch {
                self.status = "MVSEP 云端分离失败。"
                self.errorMessage = error.localizedDescription
                self.showToast("MVSEP 分离失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
            }
        }
    }

    func showToast(_ text: String, kind: ToastNotice.Kind = .info, seconds: Double = 4.0) {
        toastClearTask?.cancel()
        let notice = ToastNotice(text: text, kind: kind)
        toastNotice = notice
        toastClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.5, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.toastNotice?.id == notice.id else { return }
            self.toastNotice = nil
        }
    }

    func dismissToast() {
        toastClearTask?.cancel()
        toastNotice = nil
    }

    func cancelAccompanimentExtraction() { separationTask?.cancel() }

    func downloadedSongAdded(_ song: LibrarySong) {
        guard !busy, !loadingMedia else { status = "已下载到曲库，录音结束后刷新曲库即可选择。"; return }
        refreshLibrary()
        selectSong(song.id)
    }

    func musicDLSongAdded(_ song: LibrarySong) {
        guard !busy, !loadingMedia else { status = "已加入曲库，录音结束后刷新曲库即可选择。"; return }
        do {
            if hiddenSongIDs.contains(song.id) { try saveHiddenSongs(hiddenSongIDs.subtracting([song.id])) }
            refreshLibrary()
            status = "已加入曲库：\(song.displayName)"
            showToast("已加入曲库：\(song.displayName)", kind: .success, seconds: 3.5)
        } catch { errorMessage = "无法显示已加入的曲目：\(error.localizedDescription)" }
    }

    func setPitch(_ value: Int) {
        guard !busy, !loadingMedia, mediaReady, accompanimentURL != nil,
              PitchRenderer.range.contains(value), value != semitones else { return }
        if let tap = livePitchTap {
            // Instant 0 ms real-time key switch via Signalsmith Stretch MTAudioProcessingTap!
            tap.setSemitones(value)
            semitones = value
            status = "歌曲已就绪。独立伴奏 · \(pitchLabel)"
            savePracticeSettings()
            return
        }
        rebuildSong(videoURL: mediaURL, accompanimentURL: accompanimentURL, targetSemitones: value, preservePlayback: true)
    }

    private func practiceKey(songID: String?, videoURL: URL?, accompanimentURL: URL?) -> String? {
        if let songID { return "song:\(songID)" }
        return (accompanimentURL ?? videoURL).map { "file:\($0.resolvingSymlinksInPath().standardizedFileURL.path)" }
    }

    private func savePracticeSettings() {
        guard !loadingMedia, mediaReady, !busy, let file = practiceSettingsURL,
              let key = practiceKey(songID: selectedSongID, videoURL: mediaURL, accompanimentURL: accompanimentURL) else { return }
        // Returning to a completed song should leave it ready to sing again.
        let resume = position.isFinite && position < duration - 0.15 ? max(0, position) : 0
        let version = selectedSongID.flatMap { id in
            extractedAccompaniments[id].map { _ in libraryAudioVersion(for: id) }
        }
        let value = SongPracticeSettings(semitones: semitones, lyricDelay: lyricDelay,
                                         position: resume, lyricsPath: lyricsURL?.path,
                                         audioVersion: version)
        lastPracticeWrite = Date()
        guard practice.songs[key] != value || practice.lastSongID != selectedSongID else { return }
        var updated = practice
        updated.songs[key] = value
        updated.lastSongID = selectedSongID
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            practice = updated
        } catch { status = "无法保存这首歌的练唱设置。" }
    }

    private func changePracticeSong(to id: String?, videoURL: URL?, accompanimentURL: URL?,
                                    defaultLyrics: URL? = nil, keepUnassignedLyrics: Bool = false, fallbackPracticeKey: String? = nil) {
        savePracticeSettings()
        clearPracticeLoop()
        let saved = practiceKey(songID: id, videoURL: videoURL, accompanimentURL: accompanimentURL).flatMap { practice.songs[$0] }
            ?? fallbackPracticeKey.flatMap { practice.songs[$0] }
        let previous = (selectedSongID, lyrics, lyricsURL, lyricDelay)
        selectedSongID = id
        let pitch = saved?.semitones ?? 0
        rebuildSong(videoURL: videoURL, accompanimentURL: accompanimentURL,
                    targetSemitones: PitchRenderer.range.contains(pitch) ? pitch : 0,
                    restorePosition: saved?.position, onFailure: { [weak self] in
            guard let self else { return }
            (self.selectedSongID, self.lyrics, self.lyricsURL, self.lyricDelay) = previous
        })
        if !keepUnassignedLyrics || saved != nil { clearLyrics() }
        originalLyricsURL = defaultLyrics
        let savedLyrics = saved?.lyricsPath.flatMap {
            let url = Take.recordedMediaURL($0)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        if let lyric = savedLyrics ?? defaultLyrics { loadLyrics(lyric) }
        if let delay = saved?.lyricDelay, delay.isFinite, lyricsURL != nil { lyricDelay = min(10, max(-10, delay)) }
        refreshCustomLyricsState()
        loadPitchGuideForCurrentSong(explicitAudioURL: accompanimentURL ?? videoURL)
    }

    // MARK: - Singing Pitch Guide & Scoring

    private var pitchGuidesDirectory: URL {
        StorageLocations.dataRoot.appendingPathComponent("PitchGuides", isDirectory: true)
    }

    private func pitchGuideCacheURL(songKey: String, isIsolated: Bool) -> URL {
        let digest = SHA256.hash(data: Data(songKey.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return pitchGuidesDirectory.appendingPathComponent("\(digest)_\(isIsolated ? "vocal" : "orig").json")
    }

    private func resolvePitchGuideSource(explicitAudioURL: URL? = nil) -> (songKey: String, audioURL: URL, isIsolated: Bool)? {
        if let songID = selectedSongID, let song = songs.first(where: { $0.id == songID }) {
            let versions = extractedAccompaniments[songID] ?? [:]
            for version in LibraryAudioVersion.extracted {
                if let backingURL = versions[version] {
                    let vocalURL = AccompanimentExtractor.referenceVocalURL(for: backingURL)
                    if FileManager.default.isReadableFile(atPath: vocalURL.path) {
                        return (songID, vocalURL, true)
                    }
                }
            }
            if let orig = availableLibraryAudio(for: song) ?? explicitAudioURL {
                return (songID, orig, false)
            }
        }
        if let audio = explicitAudioURL ?? accompanimentURL ?? mediaURL {
            return (audio.standardizedFileURL.path, audio, false)
        }
        return nil
    }

    func loadPitchGuideForCurrentSong(explicitAudioURL: URL? = nil) {
        pitchGuideTask?.cancel()
        scoreEngine.loadGuide(nil)
        guard let source = resolvePitchGuideSource(explicitAudioURL: explicitAudioURL) else {
            singingScore = scoreEngine.snapshot
            return
        }
        scoreEngine.setAnalyzing(true)
        singingScore = scoreEngine.snapshot
        let cacheURL = pitchGuideCacheURL(songKey: source.songKey, isIsolated: source.isIsolated)
        pitchGuideTask = Task { [weak self] in
            let guide = await Task.detached(priority: .utility) {
                PitchGuideExtractor.extractOrLoad(
                    audioURL: source.audioURL,
                    cacheURL: cacheURL,
                    isIsolatedVocal: source.isIsolated
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.scoreEngine.loadGuide(guide)
            self.singingScore = self.scoreEngine.snapshot
        }
    }

    private func syncScoreLoopState() {
        let shouldRun = mediaReady && (isRecording || isTestingMic || (isPlaying && microphoneEnabled))
        if shouldRun && scoreLoopTask == nil {
            scoreLoopTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let active = self.mediaReady && (self.isRecording || self.isTestingMic || (self.isPlaying && self.microphoneEnabled))
                    if !active { break }
                    let metrics = self.audio.bridge.stageMetrics
                    let songSec = self.livePlaybackPosition()
                    let updated = self.scoreEngine.step(
                        songSec: songSec,
                        sungMidi: metrics.voiceActive ? metrics.pitchMidi : nil,
                        isSingingActive: self.isRecording || self.microphoneEnabled || self.isTestingMic,
                        pitchSemitones: self.semitones,
                        lyrics: self.lyrics,
                        lyricDelaySec: self.lyricDelay
                    )
                    if updated != self.singingScore {
                        self.singingScore = updated
                    }
                    try? await Task.sleep(nanoseconds: 36_000_000)
                }
                await MainActor.run { [weak self] in
                    self?.scoreLoopTask = nil
                }
            }
        } else if !shouldRun, let task = scoreLoopTask {
            task.cancel()
            scoreLoopTask = nil
        }
    }

    private func backfillMissingTakeScores() {
        let pending = takes.filter { $0.score == nil && $0.duration >= 0.5 && $0.parentTakeID == nil }
        guard !pending.isEmpty else { return }
        let takesDir = takesDirectory
        let guidesDir = pitchGuidesDirectory
        Task.detached(priority: .utility) { [weak self] in
            var updates: [UUID: (Int, String)] = [:]
            for take in pending {
                let vocalURL = take.url(in: takesDir)
                guard FileManager.default.isReadableFile(atPath: vocalURL.path) else { continue }
                var guide: PitchGuideTrack? = nil
                let key = take.librarySongID ?? take.accompanimentPath ?? take.mediaPath
                if let key {
                    let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                    let vocalCache = guidesDir.appendingPathComponent("\(digest)_vocal.json")
                    let origCache = guidesDir.appendingPathComponent("\(digest)_orig.json")
                    if let data = (try? Data(contentsOf: vocalCache)) ?? (try? Data(contentsOf: origCache)) {
                        guide = try? JSONDecoder().decode(PitchGuideTrack.self, from: data)
                    }
                }
                let captureSec = take.captureSongSeconds ?? take.videoStartSeconds
                if let res = SingingScoreEngine.evaluateOffline(
                    vocalURL: vocalURL,
                    captureSongSec: captureSec,
                    pitchSemitones: take.pitchSemitones ?? 0,
                    guide: guide
                ) {
                    updates[take.id] = res
                }
            }
            guard !updates.isEmpty else { return }
            let resolvedUpdates = updates
            await MainActor.run { [weak self] in
                guard let self else { return }
                var changed = false
                for idx in self.takes.indices {
                    if self.takes[idx].score == nil, let res = resolvedUpdates[self.takes[idx].id] {
                        self.takes[idx].score = res.0
                        self.takes[idx].grade = res.1
                        try? self.takes[idx].save(in: takesDir)
                        changed = true
                    }
                }
                if changed {
                    self.takes = Take.loadAll(in: takesDir)
                }
            }
        }
    }

    func refreshDevices() {
        guard !busy else { return }
        devices = AudioDevice.all()
        if !inputs.contains(where: { $0.id == inputID }) { inputID = AudioDevice.defaultID(input: true); inputChannel = 0 }
        if !outputs.contains(where: { $0.id == outputID }) { outputID = AudioDevice.defaultID(input: false) }
        routeVideo()
        if inputs.isEmpty { status = "未检测到音频输入。连接声卡或麦克风后点击刷新。" }
    }

    func deviceSelectionChanged(input: Bool) {
        guard !busy else { return }
        stopTakePlayback()
        if input { inputChannel = 0 }
        if microphoneEnabled {
            stopTakePlayback()
            monitoring = false
            audio.stop()
            microphoneEnabled = false
            status = "设备已切换，请重新启用麦克风。"
        }
        routeVideo()
    }

    private func routeVideo() { player.audioOutputDeviceUniqueID = outputDevice?.uid }

    func enableMicrophone() {
        guard !enablingMicrophone, !microphoneEnabled else { return }
        enablingMicrophone = true
        Task {
            defer { enablingMicrophone = false }
            let allowed: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: allowed = true
            case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .audio)
            default: allowed = false
            }
            guard allowed else {
                permissionDenied = true
                errorMessage = "请在系统设置 → 隐私与安全性 → 麦克风中允许 KTake 访问麦克风。"
                return
            }
            guard let input = inputDevice, let output = outputDevice else { errorMessage = "没有可用的音频输入或输出，请连接设备后刷新。"; return }
            do {
                try audio.start(input: input, output: output, channel: inputChannel, lowLatency: lowLatencyMonitor)
                microphoneEnabled = true
                monitoring = false
                updateEffects()
                status = "麦克风已就绪。戴上耳机后可开启监听。"
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func disableMicrophone() {
        guard !busy else { return }
        stopTakePlayback()
        monitoring = false
        audio.stop()
        microphoneEnabled = false
        meter = AudioMeter()
        status = "麦克风已关闭。"
    }

    static let vocalPresets = ["自然人声", "温暖抒情", "清晰干声", "舞台回声"]

    func selectPreset(_ value: String) {
        preset = value
        switch value {
        case "温暖抒情":
            brightness = 0
            compression = 0.45
            reverb = 26
            vocalTuning = VocalTuning(warmth: 1.5, room: .hall)
        case "清晰干声":
            brightness = 3
            compression = 0.25
            reverb = 0
            vocalTuning = VocalTuning(lowCut: 95, warmth: -1, air: 1)
        case "舞台回声":
            brightness = 2
            compression = 0.4
            reverb = 20
            vocalTuning = VocalTuning(lowCut: 95, warmth: -1, air: 1, room: .hall, echo: 14, echoTimeMS: 260, echoFeedback: 30)
        default:
            brightness = 2
            compression = 0.35
            reverb = 18
            vocalTuning = VocalTuning()
        }
    }

    func updateEffects() {
        audio.update(monitoring: monitoring && playingTakeID == nil, settings: monitorEffects)
    }

    private func lowLatencyMonitorChanged() {
        persistMonitorPreferences()
        guard microphoneEnabled, !isRecording, !isTestingMic,
              let input = inputDevice, let output = outputDevice else { return }
        let wasMonitoring = monitoring
        do {
            try audio.start(input: input, output: output, channel: inputChannel, lowLatency: lowLatencyMonitor)
            monitoring = wasMonitoring
            updateEffects()
            objectWillChange.send()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persistMonitorPreferences() {
        let preferences = MonitorPreferences(preset: preset, effects: monitorEffects, lowLatencyMonitor: lowLatencyMonitor)
        if let data = try? JSONEncoder().encode(preferences) {
            monitorDefaults.set(data, forKey: MonitorPreferences.key)
        }
    }

    private func monitorParametersChanged() {
        updateEffects()
        persistMonitorPreferences()
    }

    private var monitorEffects: VocalSettings {
        VocalSettings(brightness: brightness, compression: compression, reverb: reverb,
                      gain: monitorGain, advanced: vocalTuning).bounded
    }

    var vocalSettings: VocalSettings {
        var settings = monitorEffects
        settings.enabled = monitoring
        return settings
    }

    func importVideo() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.message = "选择本地 MV；导入独立伴奏后将关闭 MV 原音"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadVideo(url)
    }

    func loadVideo(_ url: URL) {
        guard !busy else { return }
        if accompanimentURL != nil { rebuildSong(videoURL: url, accompanimentURL: accompanimentURL, preservePlayback: true) }
        else { changePracticeSong(to: nil, videoURL: url, accompanimentURL: nil, keepUnassignedLyrics: !hasSong) }
    }

    func importAccompaniment() {
        guard !busy, !loadingMedia else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "选择本地伴奏（MP3、M4A、WAV、AIFF 等）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadAccompaniment(url)
    }

    func loadAccompaniment(_ url: URL) {
        guard !busy, !loadingMedia else { return }
        guard let userLibraryRoot else {
            changePracticeSong(to: nil, videoURL: mediaURL, accompanimentURL: url, keepUnassignedLyrics: accompanimentURL == nil)
            return
        }
        loadingMedia = true
        status = "正在将伴奏加入曲库…"
        loadTask?.cancel()
        let generation = UUID()
        loadingGeneration = generation
        loadTask = Task { [weak self] in
            do {
                let song = try await LibraryImporter.addLocalAccompaniment(
                    url, root: userLibraryRoot, includeAdjacentLyrics: PlayAlongAnalysis.configured() != nil
                )
                guard let self, !Task.isCancelled, self.loadingGeneration == generation else { return }
                self.loadingMedia = false
                guard !self.busy else { self.status = "伴奏已加入曲库，可在录音结束后刷新查看。"; return }
                if self.hiddenSongIDs.contains(song.id) {
                    try self.saveHiddenSongs(self.hiddenSongIDs.subtracting([song.id]))
                }
                self.refreshLibrary()
                guard let library = self.songLibraries[song.id] else { return }
                let audio = try library.url(song.accompaniment)
                if self.selectedSongID == song.id, self.accompanimentURL == audio {
                    self.status = "「\(song.title)」已在曲库中。"
                } else {
                    self.openLibrarySong(song, in: library, audio: audio, importedFrom: url)
                }
                self.didImportAccompaniment.send(song.id)
            } catch {
                guard let self, !Task.isCancelled, self.loadingGeneration == generation else { return }
                self.loadingMedia = false
                self.status = "伴奏导入失败。"
                self.errorMessage = "无法导入伴奏：\(error.localizedDescription)"
            }
        }
    }

    func importLyrics() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "lrc") ?? .text]
        panel.message = "选择带时间戳的 LRC 歌词"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadLyrics(url)
    }

    func lyricSearchContext() -> LyricSearchContext? {
        guard canSearchLyrics, let sourceURL = accompanimentURL ?? mediaURL else { return nil }
        let title = librarySong?.title ?? sourceURL.deletingPathExtension().lastPathComponent
        return LyricSearchContext(songID: selectedSongID, sourceURL: sourceURL, title: LyricMatcher.queryTitle(title),
                                  artist: LyricMatcher.searchArtist(librarySong?.artist ?? ""), duration: duration)
    }

    func importSearchedLyrics(_ record: LyricRecord, for context: LyricSearchContext) throws {
        guard canSearchLyrics, selectedSongID == context.songID, (accompanimentURL ?? mediaURL) == context.sourceURL else {
            throw AppFailure(message: "当前曲目已切换或正在录音。请关闭后重新打开歌词搜索。")
        }
        guard let lrc = record.timedLRC else { throw AppFailure(message: "这条结果没有可用的同步歌词。") }
        let parsed = try Lyrics.parse(lrc)
        let key = context.songID.map { "song:\($0)" } ?? "record:\(record.id)"
        guard let url = savedSearchLyricsURL(key: key) else { throw AppFailure(message: "无法访问本地歌词目录。") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lrc.write(to: url, atomically: true, encoding: .utf8)
        applyLyrics(parsed, url: url)
        status = "已从 LRCLIB 导入 \(parsed.lines.count) 行同步歌词。"
    }

    private func savedSearchLyricsURL(key: String) -> URL? {
        // Keep manual choices separate from the catalogs, including the read-only bundled library.
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return userLibraryRoot?.appendingPathComponent("ManualLyrics/\(digest)/LRCLIB.lrc")
    }

    func loadLyrics(_ url: URL, forPunch: Bool = false) {
        guard !busy || (forPunch && punch != nil && !captureBusy) else { return }
        do {
            applyLyrics(try Lyrics.parse(Lyrics.readText(from: url)), url: url)
        } catch { errorMessage = "歌词导入失败：\(error.localizedDescription)" }
    }

    private func applyLyrics(_ parsed: Lyrics, url: URL) {
        lyrics = parsed
        lyricsURL = url
        lyricDelay = 0
        let customRoot = StorageLocations.dataRoot.appendingPathComponent("CustomLyrics", isDirectory: true).path
        if url.path.hasPrefix(customRoot) {
            let fileName = url.lastPathComponent
            let versions = CustomLyricsStore.loadVersions(songKey: currentLyricistSongKey)
            customLyricsVersions = versions
            activeCustomLyricsId = versions.first(where: { $0.lrcFileName == fileName })?.id
        } else {
            originalLyricsURL = url
            activeCustomLyricsId = nil
        }
        status = "已导入 \(parsed.lines.count) 行同步歌词。"
    }

    // MARK: - Lyricist Mode (Custom Lyrics Versions & Audio Sources)

    var currentLyricistSongKey: String {
        practiceKey(songID: selectedSongID, videoURL: mediaURL, accompanimentURL: accompanimentURL) ?? "unsaved-song"
    }

    var lyricistOriginalAudioURL: URL? {
        if let song = librarySong, let orig = availableLibraryAudio(for: song) {
            return orig
        }
        if let backing = accompanimentURL, let orig = originalMix(for: backing, songID: selectedSongID) {
            return orig
        }
        return accompanimentURL ?? mediaURL
    }

    var lyricistBackingAudioURL: URL? {
        if let id = selectedSongID, let map = extractedAccompaniments[id] {
            for version in LibraryAudioVersion.extracted {
                if let url = map[version], FileManager.default.fileExists(atPath: url.path) {
                    return url
                }
            }
        }
        return nil
    }

    var lyricistIsolatedVocalURL: URL? {
        guard let backing = lyricistBackingAudioURL else { return nil }
        let ref = AccompanimentExtractor.referenceVocalURL(for: backing)
        return FileManager.default.fileExists(atPath: ref.path) ? ref : nil
    }

    var originalLyricsForLyricist: Lyrics {
        if let url = originalLyricsURL, let text = try? Lyrics.readText(from: url), let parsed = try? Lyrics.parse(text) {
            return parsed
        }
        if activeCustomLyricsId == nil {
            return lyrics
        }
        if let song = librarySong, let rel = song.lyrics, let url = try? songLibraries[song.id]?.url(rel),
           let text = try? Lyrics.readText(from: url), let parsed = try? Lyrics.parse(text) {
            return parsed
        }
        return .empty
    }

    func refreshCustomLyricsState() {
        let versions = CustomLyricsStore.loadVersions(songKey: currentLyricistSongKey)
        customLyricsVersions = versions
        if let url = lyricsURL {
            let customRoot = StorageLocations.dataRoot.appendingPathComponent("CustomLyrics", isDirectory: true).path
            if url.path.hasPrefix(customRoot) {
                activeCustomLyricsId = versions.first(where: { $0.lrcFileName == url.lastPathComponent })?.id
            } else {
                activeCustomLyricsId = nil
            }
        } else {
            activeCustomLyricsId = nil
        }
    }

    func applyCustomLyricsVersion(_ version: CustomLyricsVersion, songKey: String? = nil) {
        let key = songKey ?? currentLyricistSongKey
        let url = CustomLyricsStore.lrcURL(songKey: key, version: version)
        customLyricsVersions = CustomLyricsStore.loadVersions(songKey: key)
        if let text = try? Lyrics.readText(from: url), let parsed = try? Lyrics.parse(text) {
            lyrics = parsed
            lyricsURL = url
            activeCustomLyricsId = version.id
            savePracticeSettings()
            status = "已切换自填词版本「\(version.name)」"
        }
    }

    func switchToOriginalLyrics() {
        activeCustomLyricsId = nil
        if let orig = originalLyricsURL, FileManager.default.fileExists(atPath: orig.path) {
            loadLyrics(orig)
            savePracticeSettings()
            status = "已切回原版歌词"
        } else if let song = librarySong, let rel = song.lyrics, let url = try? songLibraries[song.id]?.url(rel) {
            loadLyrics(url)
            savePracticeSettings()
            status = "已切回原版歌词"
        } else {
            lyrics = .empty
            lyricsURL = nil
            savePracticeSettings()
            status = "已切回原版（无内置歌词）"
        }
    }

    func loadDroppedFile(_ url: URL) {
        guard !busy, !loadingMedia else { return }
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if url.pathExtension.lowercased() == "lrc" || type?.conforms(to: .plainText) == true { loadLyrics(url) }
        else if type?.conforms(to: .audio) == true { loadAccompaniment(url) }
        else { loadVideo(url) }
    }

    func clearVideo() {
        guard !busy else { return }
        if accompanimentURL != nil { rebuildSong(videoURL: nil, accompanimentURL: accompanimentURL, preservePlayback: true) }
        else { savePracticeSettings(); rebuildSong(videoURL: nil, accompanimentURL: nil) }
    }
    func clearAccompaniment() {
        guard !busy else { return }
        savePracticeSettings()
        selectedSongID = nil
        rebuildSong(videoURL: mediaURL, accompanimentURL: nil, targetSemitones: 0)
    }
    func clearLyrics() {
        guard !busy else { return }
        lyrics = .empty; lyricsURL = nil; lyricDelay = 0
    }

    private func prepareSong(videoURL: URL?, accompanimentURL: URL?, semitones: Int,
                             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> SongComposition {
        var audioOverride: URL?
        if let accompanimentURL {
            // Only convert non-seekable FLAC here; pitch shifting runs in real time (0 ms) via LivePitchAudioTap.
            audioOverride = try await PitchRenderer.prepare(source: accompanimentURL, semitones: 0, progress: progress)
        }
        try Task.checkCancellation()
        return try await SongComposition.build(videoURL: videoURL, accompanimentURL: accompanimentURL, audioOverrideURL: audioOverride)
    }

    private func rebuildSong(videoURL: URL?, accompanimentURL: URL?, targetSemitones: Int? = nil,
                             preservePlayback: Bool = false, restorePosition: Double? = nil,
                             preparedSong: SongComposition? = nil,
                             forPunch: Bool = false, onReady: (() -> Void)? = nil, onFailure: (() -> Void)? = nil) {
        guard !busy || (forPunch && !captureBusy && !isRecordArmed) else { return }
        cancelAudioVersionSwitch()
        if let loopBoundary { player.removeTimeObserver(loopBoundary); self.loopBoundary = nil }
        loopingSeek = false
        if videoURL == nil && accompanimentURL == nil { clearPracticeLoop() }
        let desiredPitch = accompanimentURL == nil ? 0 : (targetSemitones ?? semitones)
        let savedPosition = restorePosition ?? (preservePlayback && player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0)
        let resumePlaying = preservePlayback && player.rate > 0
        loadTask?.cancel()
        stopTakePlayback()
        player.pause()
        isPlaying = false
        mediaReady = false
        let generation = UUID()
        loadingGeneration = generation
        mediaURL = videoURL
        self.accompanimentURL = accompanimentURL
        guard videoURL != nil || accompanimentURL != nil else {
            player.replaceCurrentItem(with: nil)
            itemStatusObservation = nil
            installedSong = nil
            livePitchTap = nil
            semitones = 0; preparingPitch = false; pitchProgress = 0
            loadingMedia = false; position = 0; duration = 0; videoDuration = 0
            status = "导入伴奏后，可以配合歌词或 MV 录唱。"
            return
        }
        loadingMedia = true
        preparingPitch = desiredPitch != 0 && preparedSong == nil
        pitchProgress = 0
        loadTask = Task {
            do {
                let song: SongComposition
                if let preparedSong { song = preparedSong }
                else {
                    song = try await prepareSong(videoURL: videoURL, accompanimentURL: accompanimentURL, semitones: desiredPitch) { [weak self] value in
                        Task { @MainActor in
                            guard let self, self.loadingGeneration == generation else { return }
                            self.pitchProgress = value
                        }
                    }
                }
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                duration = song.duration
                videoDuration = song.videoDuration
                let restoredPosition = min(max(0, savedPosition.isFinite ? savedPosition : 0), duration)
                position = restoredPosition
                installedSong = song
                let item = AVPlayerItem(asset: song.asset)
                let tap = await LivePitchAudioTap.attach(to: item, asset: song.asset, initialSemitones: desiredPitch)
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                livePitchTap = tap
                let hasAudio = song.hasAudio
                itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    Task { @MainActor in
                        guard let self, self.loadingGeneration == generation, self.player.currentItem === item else { return }
                        if item.status == .readyToPlay {
                            self.player.seek(to: CMTime(seconds: restoredPosition, preferredTimescale: Self.playbackTimescale),
                                             toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                                Task { @MainActor in
                                    guard let self, self.loadingGeneration == generation else { return }
                                    self.preparingPitch = false
                                    self.mediaReady = completed
                                    self.loadingMedia = false
                                    self.semitones = desiredPitch
                                    self.position = restoredPosition
                                    self.status = hasAudio ? "歌曲已就绪。\(self.accompanimentURL != nil ? "独立伴奏 · \(self.pitchLabel)" : "正在使用 MV 原音轨。")" : "MV 没有音轨，请导入独立伴奏。"
                                    if completed {
                                        self.savePracticeSettings()
                                        self.configureLoopObserver()
                                        onReady?()
                                    } else { onFailure?() }
                                    if completed && resumePlaying { self.player.play(); self.isPlaying = true }
                                }
                            }
                        } else if item.status == .failed {
                            self.loadingMedia = false; self.mediaReady = false; self.preparingPitch = false
                            if self.isRecording { self.stopRecording(interrupted: true, reason: "歌曲播放失败，录音已提前结束。") }
                            onFailure?()
                            self.errorMessage = item.error?.localizedDescription ?? "歌曲加载失败。"
                        }
                    }
                }
                player.replaceCurrentItem(with: item)
                routeVideo()
            } catch {
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                loadingMedia = false
                preparingPitch = false
                mediaURL = installedSong?.videoURL
                self.accompanimentURL = installedSong?.accompanimentURL
                mediaReady = player.currentItem?.status == .readyToPlay
                onFailure?()
                errorMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }

    func togglePlayback() {
        if isRecording && punchRange == nil {
            guard !isFinalizing else { return }
            if isRecordArmed || writer != nil || player.rate > 0 {
                clearRecordingArm()
                sealLiveSegmentIfNeeded()
                player.pause()
                isPlaying = false
                isRecordingPaused = true
            } else {
                isRecordingPaused = false
                armRecording(at: position, continuingSession: true)
            }
            return
        }
        guard mediaReady, !busy, !loadingMedia else { return }
        stopTakePlayback()
        if player.rate > 0 { player.pause(); isPlaying = false; savePracticeSettings() }
        else {
            if loopEnabled, let range = practiceRange, !range.contains(position) {
                performSeek(to: range.start)
            } else if position >= duration - 0.15 { seek(to: 0) }
            player.play(); isPlaying = true
        }
    }

    func beginStageScrub() {
        guard isRecording && punchRange == nil && !isFinalizing else { return }
        clearRecordingArm()
        sealLiveSegmentIfNeeded()
        player.pause()
        isPlaying = false
        isRecordingPaused = true
    }

    func finishStageScrub(at seconds: Double) {
        seek(to: seconds)
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        if isRecording && punchRange == nil {
            guard mediaReady && !isFinalizing else { return }
            let target = min(max(0, seconds), max(0, duration - 0.08))
            clearRecordingArm()
            sealLiveSegmentIfNeeded()
            scoreEngine.resetFrom(timeSec: target, lyrics: lyrics, lyricDelaySec: lyricDelay)
            singingScore = scoreEngine.snapshot
            isRecordingPaused = false
            armRecording(at: target, continuingSession: true)
            return
        }
        guard !busy else { return }
        let target = min(max(0, seconds), duration)
        if loopEnabled, let range = practiceRange, !range.contains(target) { stopPracticeLoop() }
        performSeek(to: target)
        savePracticeSettings()
    }

    func isLyricLineRecorded(_ lineTime: Double) -> Bool {
        guard isRecording && punchRange == nil else { return false }
        let songSec = lineTime + lyricDelay + 0.25
        return recordedRanges.contains { songSec >= $0.startSec && songSec <= $0.endSec }
    }

    private func performSeek(to target: Double, completion: ((Bool) -> Void)? = nil) {
        didSeekPlayback.send()
        position = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: Self.playbackTimescale),
                    toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            Task { @MainActor in completion?(finished) }
        }
    }

    func seekToLyric(_ line: LyricLine) { seek(to: line.time + lyricDelay) }

    func setLoopA() {
        guard !busy, mediaReady else { return }
        stopPracticeLoop()
        loopA = min(max(0, position), max(0, duration - 0.25))
        if let loopB, let loopA, loopB < loopA + 0.25 { self.loopB = nil }
    }

    func setLoopB() {
        guard !busy, mediaReady, let loopA else { return }
        let end = min(position, duration)
        guard end >= loopA + 0.25 else { status = "B 点要比 A 点晚至少 0.25 秒。"; return }
        stopPracticeLoop()
        loopB = end
        togglePracticeLoop()
    }

    func togglePracticeLoop() {
        guard !busy, mediaReady, let range = practiceRange else { return }
        if loopEnabled { stopPracticeLoop() }
        else {
            loopEnabled = true
            if !range.contains(position) { performSeek(to: range.start) }
            configureLoopObserver()
        }
    }

    func clearPracticeLoop() {
        stopPracticeLoop()
        loopA = nil
        loopB = nil
    }

    private func stopPracticeLoop() {
        loopEnabled = false
        if let loopBoundary { player.removeTimeObserver(loopBoundary); self.loopBoundary = nil }
    }

    private func configureLoopObserver() {
        guard loopEnabled, let range = practiceRange, range.end <= duration else {
            stopPracticeLoop()
            return
        }
        if let loopBoundary { player.removeTimeObserver(loopBoundary) }
        loopBoundary = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: range.end, preferredTimescale: 48_000))], queue: .main) { [weak self] in
            Task { @MainActor in self?.restartLoop() }
        }
    }

    private func restartLoop(resume: Bool = false) {
        guard loopEnabled, !busy, !loopingSeek, let range = practiceRange,
              resume || player.rate > 0 else { return }
        loopingSeek = true
        performSeek(to: range.start) { [weak self] finished in
            guard let self else { return }
            self.loopingSeek = false
            if finished && resume && self.loopEnabled && !self.busy { self.player.play() }
        }
    }

    func startRecording() {
        guard microphoneEnabled, audio.isRunning, !captureBusy, !isRecordArmed, separatingSongID == nil else { return }
        if loadingMedia || pendingAudioVersion != nil || (hasSong && !mediaReady) { errorMessage = "请等待歌曲加载完成。"; return }
        let livePosition = player.currentTime().seconds
        let start = punchRange?.start ?? (mediaReady ? min(duration, max(0, player.rate > 0 && livePosition.isFinite ? livePosition : position)) : 0)
        if mediaReady, start >= duration - 0.1 {
            errorMessage = "歌曲已播放结束，请回到开头或选择录唱位置。"
            return
        }
        stopPracticeLoop()
        stopTakePlayback()
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        isPlaying = false
        isRecordingPaused = false
        recordedRanges = []
        sealedSegments = []
        segmentCounter = 0
        acapellaCursorSec = 0
        recordingSessionID = UUID()
        scoreEngine.resetScores()
        singingScore = scoreEngine.snapshot
        armRecording(at: start, continuingSession: false)
    }

    private func armRecording(at start: Double, continuingSession: Bool) {
        clearRecordingArm()
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        isPlaying = false
        if recordLeadIn == .immediate {
            beginRecording(at: start, continuingPlayback: false, continuingSession: continuingSession)
            return
        }
        let id = UUID()
        let usePreRollBacking = mediaReady && start >= 0.35
        recordArm = (id, start, usePreRollBacking, continuingSession)
        isRecordArmed = true
        if usePreRollBacking {
            let maxLead: Double = recordLeadIn == .five ? 5 : 3
            let lead = min(maxLead, start)
            recordCountdown = max(1, Int(ceil(lead)))
            status = "准备进唱…"
            performSeek(to: start - lead) { [weak self] finished in
                guard let self, self.recordArm?.id == id else { return }
                guard finished else { self.cancelRecordPreparation(); return }
                self.recordBoundary = self.player.addBoundaryTimeObserver(
                    forTimes: [NSValue(time: CMTime(seconds: start, preferredTimescale: 48_000))], queue: .main
                ) { [weak self] in Task { @MainActor in self?.commitArmedRecording(id, continuingPlayback: true) } }
                self.player.play()
                self.isPlaying = true
            }
            recordArmTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(lead + 5)) } catch { return }
                guard let self, self.recordArm?.id == id else { return }
                self.cancelRecordPreparation()
            }
        } else {
            let count = recordLeadIn == .five ? 5 : 3
            recordCountdown = count
            status = "准备进唱…"
            if mediaReady { performSeek(to: start) }
            recordArmTask = Task { [weak self] in
                for remaining in stride(from: count - 1, through: 0, by: -1) {
                    do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                    guard let self, self.recordArm?.id == id else { return }
                    if remaining == 0 { self.commitArmedRecording(id, continuingPlayback: false) }
                    else { self.recordCountdown = remaining }
                }
            }
        }
    }

    private func clearRecordingArm() {
        recordArm = nil
        isRecordArmed = false
        recordCountdown = nil
        recordArmTask?.cancel()
        recordArmTask = nil
        if let recordBoundary { player.removeTimeObserver(recordBoundary); self.recordBoundary = nil }
    }

    func cancelRecordPreparation() {
        guard let arm = recordArm else { return }
        clearRecordingArm()
        player.pause()
        isPlaying = false
        if isRecording {
            isRecordingPaused = true
        } else {
            recordingSessionID = nil
            if mediaReady { performSeek(to: arm.start) }
            status = "已取消录前准备。"
        }
    }

    private func commitArmedRecording(_ id: UUID, continuingPlayback: Bool) {
        guard let arm = recordArm, arm.id == id else { return }
        clearRecordingArm()
        beginRecording(at: arm.start, continuingPlayback: continuingPlayback, continuingSession: arm.continuingSession)
    }

    private func beginRecording(at start: Double, continuingPlayback: Bool, continuingSession: Bool = false) {
        guard microphoneEnabled, audio.isRunning, let format = audio.captureFormat else {
            player.pause()
            errorMessage = "麦克风未就绪，请重新启用后再录制。"
            return
        }
        if !continuingSession && captureBusy { return }
        do {
            try StorageLocations.requireDataDirectory(for: takesDirectory)
            try FileManager.default.createDirectory(at: takesDirectory, withIntermediateDirectories: true)
            let isSegmented = (punch == nil)
            let take: Take
            let createdTake: Take?
            if continuingSession, let existing = activeTake {
                take = existing
                createdTake = nil
            } else {
                let id = UUID()
                let stamp = DateFormatter()
                stamp.dateFormat = "yyyyMMdd-HHmmss"
                let name = "Take-\(stamp.string(from: Date()))-\(id.uuidString.prefix(6)).wav"
                let created = Take(id: id, createdAt: Date(), filename: name,
                                   songName: punch?.take.songName ?? (hasSong ? songTitle : "自由录音"),
                                   mediaPath: mediaURL?.path, videoStartSeconds: start,
                                   duration: 0, sampleRate: format.sampleRate, interrupted: true, issue: "录音未正常完成",
                                   accompanimentPath: accompanimentURL?.path, lyricsPath: lyricsURL?.path,
                                   pitchSemitones: semitones, librarySongID: punch?.take.librarySongID ?? selectedSongID,
                                   backingVolume: videoVolume, hasBacking: installedSong?.hasAudio == true && mediaReady,
                                   parentTakeID: punch?.take.id, punchRange: punch?.sourceRange,
                                   recordedLyricDelay: lyricDelay, recordedEffects: vocalSettings,
                                   originalMixPath: punch?.take.originalMixPath ?? originalMix(for: accompanimentURL, songID: selectedSongID)?.path)
                try created.save(in: takesDirectory)
                take = created
                createdTake = created
            }

            let targetURL: URL
            if isSegmented {
                segmentCounter += 1
                let sessID = (recordingSessionID ?? take.id).uuidString.prefix(8)
                targetURL = takesDirectory.appendingPathComponent(".seg-\(sessID)-\(segmentCounter).wav")
                liveSegmentURL = targetURL
            } else {
                targetURL = take.url(in: takesDirectory)
                liveSegmentURL = nil
            }

            let writer: RecordingWriter
            do {
                writer = try RecordingWriter(url: targetURL, format: format)
            } catch {
                if let createdTake {
                    let metaURL = createdTake.url(in: takesDirectory).deletingPathExtension().appendingPathExtension("json")
                    try? FileManager.default.removeItem(at: metaURL)
                }
                liveSegmentURL = nil
                throw error
            }
            if let createdTake {
                activeTake = createdTake
                recordStarted = Date()
                recordingSeconds = 0
            }
            self.writer = writer
            audio.bridge.writer = writer
            isRecording = true
            isRecordingPaused = false
            if mediaReady {
                let anchor = CMClockGetTime(CMClockGetHostTimeClock())
                let live = player.currentTime().seconds
                let anchorSong = continuingPlayback && live.isFinite ? live : start
                recordingAnchor = (anchor, anchorSong)
                liveSegmentStartSongSec = anchorSong
                player.automaticallyWaitsToMinimizeStalling = false
                if let range = punchRange {
                    player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: range.end, preferredTimescale: 48_000)
                }
                if !continuingPlayback { player.setRate(1, time: CMTime(seconds: start, preferredTimescale: 48_000), atHostTime: anchor) }
                isPlaying = true
            } else {
                recordingAnchor = nil
                liveSegmentStartSongSec = acapellaCursorSec
            }
            refreshLiveRecordedRanges()
            status = punch == nil ? "正在录唱" : "正在补录，到 B 点自动结束。"
        } catch {
            player.pause()
            isPlaying = false
            errorMessage = "无法开始录音：\(error.localizedDescription)"
        }
    }

    private func sealLiveSegmentIfNeeded() {
        guard let activeWriter = writer else { return }
        audio.bridge.writer = nil
        writer = nil
        let sessionID = recordingSessionID
        let segURL = liveSegmentURL
        let anchor = recordingAnchor
        let fallbackStart = liveSegmentStartSongSec ?? position
        let rate = activeTake?.sampleRate ?? audio.captureFormat?.sampleRate ?? 48_000
        liveSegmentURL = nil
        liveSegmentStartSongSec = nil
        recordingAnchor = nil

        guard let segURL else {
            activeWriter.finish { _ in }
            return
        }
        pendingSegmentFinishes += 1
        activeWriter.finish { [weak self] result in
            guard let self else {
                try? FileManager.default.removeItem(at: segURL)
                return
            }
            guard sessionID != nil, self.recordingSessionID == sessionID else {
                try? FileManager.default.removeItem(at: segURL)
                return
            }
            self.pendingSegmentFinishes = max(0, self.pendingSegmentFinishes - 1)
            let dur = Double(result.frames) / max(1.0, rate)
            var startSong = fallbackStart
            if let anchor, let firstHostTime = result.firstHostTime {
                let capturedAt = CMClockMakeHostTimeFromSystemUnits(firstHostTime)
                let delta = CMTimeSubtract(capturedAt, anchor.host).seconds
                if delta.isFinite { startSong = max(0, anchor.song + delta) }
            }
            if dur >= 0.08 {
                let seg = RecordedSegmentFile(url: segURL, startSongSec: startSong, durationSec: dur, sampleRate: rate)
                self.sealedSegments.append(seg)
                self.acapellaCursorSec = seg.endSongSec
            } else {
                try? FileManager.default.removeItem(at: segURL)
            }
            self.refreshLiveRecordedRanges()
            if self.pendingSegmentFinishes == 0, let action = self.pendingFinishAction {
                self.pendingFinishAction = nil
                action()
            }
        }
    }

    private func refreshLiveRecordedRanges() {
        guard isRecording && punch == nil else {
            if !recordedRanges.isEmpty { recordedRanges = [] }
            return
        }
        let liveEnd: Double? = (writer != nil && liveSegmentStartSongSec != nil)
            ? (mediaReady ? max(liveSegmentStartSongSec!, position) : nil)
            : nil
        recordedRanges = RecordingSegmentCompositor.mergedCoverageRanges(
            sealed: sealedSegments,
            liveStartSec: writer != nil ? liveSegmentStartSongSec : nil,
            liveEndSec: liveEnd
        )
    }

    func requestStopRecording() {
        if isRecordArmed && !isRecording {
            cancelRecordPreparation()
            return
        }
        guard isRecording else { return }
        if punch != nil {
            stopRecording()
            return
        }
        // If still in initial pre-roll with zero audio recorded, cancel directly
        if isRecordArmed && sealedSegments.isEmpty && writer == nil && pendingSegmentFinishes == 0 {
            discardRecordingSession()
            return
        }
        clearRecordingArm()
        sealLiveSegmentIfNeeded()
        player.pause()
        isPlaying = false
        isRecordingPaused = true
        showFinishRecordConfirm = true
    }

    func confirmFinishRecording() {
        showFinishRecordConfirm = false
        stopRecording()
    }

    func resumeAfterCancelFinish() {
        showFinishRecordConfirm = false
        guard isRecording else { return }
        isRecordingPaused = false
        armRecording(at: position, continuingSession: true)
    }

    func discardRecordingSession() {
        showFinishRecordConfirm = false
        clearRecordingArm()
        if let activeWriter = writer {
            audio.bridge.writer = nil
            writer = nil
            activeWriter.finish { _ in }
        }
        player.pause()
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.automaticallyWaitsToMinimizeStalling = true
        isPlaying = false
        isRecording = false
        isRecordingPaused = false
        recordingAnchor = nil
        pendingFinishAction = nil
        pendingSegmentFinishes = 0
        if let url = liveSegmentURL { try? FileManager.default.removeItem(at: url) }
        liveSegmentURL = nil
        liveSegmentStartSongSec = nil
        for seg in sealedSegments { try? FileManager.default.removeItem(at: seg.url) }
        sealedSegments = []
        recordedRanges = []
        if let take = activeTake {
            let wavURL = take.url(in: takesDirectory)
            let metaURL = wavURL.deletingPathExtension().appendingPathExtension("json")
            try? FileManager.default.removeItem(at: metaURL)
            try? FileManager.default.removeItem(at: wavURL)
        }
        activeTake = nil
        recordingSessionID = nil
        status = "已取消本次录唱。"
    }

    func stopRecording(interrupted: Bool = false, reason: String? = nil, completion: (() -> Void)? = nil) {
        showFinishRecordConfirm = false
        clearRecordingArm()
        guard isRecording, let takeTemplate = activeTake else { completion?(); return }

        // Punch mode (single direct writer) keeps exact original path
        if punch != nil, let directWriter = writer {
            isRecording = false
            isRecordingPaused = false
            isFinalizing = true
            audio.bridge.writer = nil
            player.pause()
            player.currentItem?.forwardPlaybackEndTime = .invalid
            player.automaticallyWaitsToMinimizeStalling = true
            isPlaying = false
            let anchor = recordingAnchor
            recordingAnchor = nil
            self.writer = nil
            activeTake = nil
            var take = takeTemplate
            directWriter.finish { [weak self] result in
                guard let self else { completion?(); return }
                take.duration = Double(result.frames) / take.sampleRate
                if let anchor, let firstHostTime = result.firstHostTime {
                    let capturedAt = CMClockMakeHostTimeFromSystemUnits(firstHostTime)
                    let delta = CMTimeSubtract(capturedAt, anchor.host).seconds
                    if delta.isFinite { take.captureSongSeconds = anchor.song + delta }
                }
                take.interrupted = interrupted || result.issue != nil || result.frames == 0
                take.issue = result.issue ?? (result.frames == 0 ? "没有收到麦克风音频，请检查设备和输入通道。" : interrupted ? reason ?? "音频设备发生变化，录音已提前结束。" : nil)
                do { try take.save(in: self.takesDirectory) } catch { self.errorMessage = "音频已保存，但录音信息保存失败：\(error.localizedDescription)" }
                self.takes = Take.loadAll(in: self.takesDirectory)
                self.isFinalizing = false
                self.savePracticeSettings()
                self.restorePunchWorkspace()
                if !take.interrupted { self.status = "补录已单独保存，打开原录音即可比较。" }
                if let issue = take.issue { self.errorMessage = issue }
                completion?()
            }
            return
        }

        // Normal multi-segment session: seal active segment (if any), wait for flush, composite into one WAV
        sealLiveSegmentIfNeeded()
        isRecording = false
        isRecordingPaused = false
        isFinalizing = true
        player.pause()
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.automaticallyWaitsToMinimizeStalling = true
        isPlaying = false
        activeTake = nil

        let finalizeComposite: () -> Void = { [weak self] in
            guard let self else { completion?(); return }
            self.recordingSessionID = nil
            let segments = self.sealedSegments
            self.sealedSegments = []
            self.recordedRanges = []
            let destURL = takeTemplate.url(in: self.takesDirectory)
            let takesDir = self.takesDirectory
            let finalizedSnap = self.scoreEngine.finalizePending(lyrics: self.lyrics, lyricDelaySec: self.lyricDelay)
            self.singingScore = finalizedSnap
            let liveScore: Int? = finalizedSnap.scoredLineCount > 0 ? finalizedSnap.averageScore : nil
            let liveGrade: String? = finalizedSnap.scoredLineCount > 0 ? finalizedSnap.grade : nil
            let activeGuide = finalizedSnap.guideTrack

            Task.detached(priority: .userInitiated) {
                var take = takeTemplate
                do {
                    if let composed = try RecordingSegmentCompositor.composite(segments: segments, to: destURL) {
                        for seg in segments {
                            if seg.url != destURL { try? FileManager.default.removeItem(at: seg.url) }
                        }
                        take.duration = composed.durationSec
                        take.videoStartSeconds = composed.captureSongSec
                        take.captureSongSeconds = composed.captureSongSec
                        take.interrupted = interrupted || composed.durationSec < 0.3
                        take.issue = composed.durationSec < 0.3
                            ? "录音时间过短，未保存有效人声。"
                            : (interrupted ? (reason ?? "音频设备发生变化，录音已提前结束。") : nil)
                        let metaURL = destURL.deletingPathExtension().appendingPathExtension("json")
                        if composed.durationSec < 0.3 {
                            try? FileManager.default.removeItem(at: destURL)
                            try? FileManager.default.removeItem(at: metaURL)
                            await MainActor.run {
                                self.isFinalizing = false
                                self.status = "录音时间过短，未保存。"
                                completion?()
                            }
                            return
                        }
                        var finalScore = liveScore
                        var finalGrade = liveGrade
                        if finalScore == nil,
                           let offline = SingingScoreEngine.evaluateOffline(
                               vocalURL: destURL,
                               captureSongSec: composed.captureSongSec,
                               pitchSemitones: take.pitchSemitones ?? 0,
                               guide: activeGuide
                           ) {
                            finalScore = offline.score
                            finalGrade = offline.grade
                        }
                        take.score = finalScore
                        take.grade = finalGrade
                        try take.save(in: takesDir)
                        let allTakes = Take.loadAll(in: takesDir)
                        let wasInterrupted = take.interrupted
                        let finalIssue = take.issue
                        let savedScore = finalScore
                        let savedGrade = finalGrade
                        await MainActor.run {
                            self.takes = allTakes
                            self.isFinalizing = false
                            self.savePracticeSettings()
                            if wasInterrupted {
                                self.status = "录音提前结束，已保留收到的人声。"
                            } else if let savedScore, let savedGrade {
                                self.status = "录音已保存 · 评分 \(savedScore) 分（\(savedGrade)），可在「我的录音」中回听与混音。"
                            } else {
                                self.status = "录音已保存，可在「我的录音」中回听与混音。"
                            }
                            if let finalIssue { self.errorMessage = finalIssue }
                            completion?()
                        }
                    } else {
                        for seg in segments { try? FileManager.default.removeItem(at: seg.url) }
                        let metaURL = destURL.deletingPathExtension().appendingPathExtension("json")
                        try? FileManager.default.removeItem(at: metaURL)
                        await MainActor.run {
                            self.isFinalizing = false
                            self.status = "没有收到足够的麦克风录音。"
                            completion?()
                        }
                    }
                } catch {
                    for seg in segments { try? FileManager.default.removeItem(at: seg.url) }
                    let metaURL = destURL.deletingPathExtension().appendingPathExtension("json")
                    try? FileManager.default.removeItem(at: metaURL)
                    await MainActor.run {
                        self.isFinalizing = false
                        self.errorMessage = "保存录音失败：\(error.localizedDescription)"
                        completion?()
                    }
                }
            }
        }

        if pendingSegmentFinishes > 0 {
            pendingFinishAction = finalizeComposite
        } else {
            finalizeComposite()
        }
    }

    func toggleTake(_ take: Take) {
        guard !busy else { return }
        if playingTakeID == take.id { stopTakePlayback(); return }
        guard let output = outputDevice else { errorMessage = "没有可用的音频输出设备。"; return }
        stopTakePlayback()
        player.pause(); isPlaying = false
        let settings = take.quickPlaybackEffects(fallback: vocalSettings)
        takePlaybackRestoresMonitoring = monitoring
        monitoring = false
        do {
            playingTakeID = take.id
            try takePlayer.play(url: take.url(in: takesDirectory), output: output, effects: settings,
                                reverbOnly: take.recordedEffects == nil) { [weak self] error in
                self?.stopTakePlayback()
                if let error { self?.errorMessage = error.localizedDescription }
            }
            if settings.enabled, take.recordedEffects != nil {
                status = "正在回听 · 录制时的人声效果"
            } else if settings.enabled {
                let source = take.recordedReverb == nil ? "当前混响" : "录制时混响"
                status = "正在回听 · \(source) \(Int(settings.reverb.rounded()))%"
            } else { status = "正在回听干声。" }
        } catch { stopTakePlayback(); errorMessage = error.localizedDescription }
    }

    func stopTakePlayback() {
        guard playingTakeID != nil || playingMicTest else { return }
        if playingTakeID != nil { status = "回听已结束。" }
        takePlayer.stop()
        playingTakeID = nil
        playingMicTest = false
        monitoring = takePlaybackRestoresMonitoring
        takePlaybackRestoresMonitoring = false
    }

    func garageBandExportRequest(for take: Take) -> GarageBandExportRequest? {
        guard !busy, !loadingMedia, let anchor = takes.first(where: { $0.id == take.id }), anchor.duration > 0 else { return nil }
        stopTakePlayback()
        player.pause()
        isPlaying = false
        savePracticeSettings()
        return GarageBandExportRequest(anchor: anchor, takes: takes.filter { $0.songGroupKey == anchor.songGroupKey },
                                       takesDirectory: takesDirectory)
    }

    func beginTakeReview(_ take: Take) -> TakeReviewRequest? {
        guard !busy, !loadingMedia, take.duration > 0, takes.contains(where: { $0.id == take.id }) else { return nil }
        var settings = take.recordedEffects?.bounded ?? vocalSettings
        if take.recordedEffects == nil {
            settings.reverb = take.quickPlaybackEffects(fallback: settings).reverb
            settings.enabled = false
        }
        stopTakePlayback()
        player.pause()
        isPlaying = false
        savePracticeSettings()
        takeReviewRestoresMonitoring = monitoring
        takeReviewActive = true
        monitoring = false
        let versions = takes.compactMap { child -> TakePatch? in
            guard child.parentTakeID == take.id, child.duration > 0, let range = child.punchRange, range.isValid else { return nil }
            return TakePatch(take: child, url: child.url(in: takesDirectory), range: range)
        }
        let savedOriginal = take.originalMixPath.map { Take.recordedMediaURL($0) }
            .flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }
        let backing = (take.accompanimentPath ?? take.mediaPath).map { Take.recordedMediaURL($0) }
        let resolvedSong = take.librarySongID.flatMap { sid in songs.first { $0.id == sid } }
            ?? songs.first { $0.displayName == take.songName || $0.title == take.songName }
        func readableReferenceVocal(for url: URL) -> URL? {
            let ref = AccompanimentExtractor.referenceVocalURL(for: url)
            guard let values = try? ref.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
            return ref
        }
        var backingOptions: [TakeBackingOption] = []
        var seenPaths = Set<String>()
        func addOption(id: String, label: String, url: URL, isOriginal: Bool) {
            let std = url.resolvingSymlinksInPath().standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: std.path), !seenPaths.contains(std.path) else { return }
            seenPaths.insert(std.path)
            backingOptions.append(TakeBackingOption(
                id: id, label: label, url: url, isOriginal: isOriginal,
                referenceVocalURL: isOriginal ? nil : readableReferenceVocal(for: url)
            ))
        }
        if let song = resolvedSong {
            if let origAudio = availableLibraryAudio(for: song) {
                addOption(id: LibraryAudioVersion.original.rawValue, label: LibraryAudioVersion.original.label,
                          url: origAudio, isOriginal: true)
            }
            for version in LibraryAudioVersion.extracted {
                if let url = extractedAccompaniments[song.id]?[version] {
                    addOption(id: version.rawValue, label: version.label, url: url, isOriginal: false)
                }
            }
        }
        if let backing, take.hasBacking != false {
            let stdBacking = backing.resolvingSymlinksInPath().standardizedFileURL.path
            if !seenPaths.contains(stdBacking), FileManager.default.isReadableFile(atPath: backing.path) {
                addOption(id: "recorded", label: "录制时音轨", url: backing, isOriginal: false)
            }
        }
        let initialBackingID: String?
        if let backing {
            let stdBacking = backing.resolvingSymlinksInPath().standardizedFileURL.path
            initialBackingID = backingOptions.first {
                $0.url.resolvingSymlinksInPath().standardizedFileURL.path == stdBacking
            }?.id ?? backingOptions.first?.id
        } else {
            initialBackingID = backingOptions.first?.id
        }
        let original = savedOriginal
            ?? backingOptions.first(where: { $0.isOriginal })?.url
            ?? originalMix(for: backing, songID: resolvedSong?.id ?? take.librarySongID)
        let isolated = backing.flatMap(readableReferenceVocal(for:))
            ?? backingOptions.compactMap(\.referenceVocalURL).first
        return TakeReviewRequest(take: take, vocalURL: take.url(in: takesDirectory), outputUID: outputDevice?.uid,
                                 versions: versions, microphoneReady: microphoneEnabled && audio.isRunning,
                                 reviewEffects: settings, originalMixURL: original, referenceVocalURL: isolated,
                                 backingOptions: backingOptions, initialBackingID: initialBackingID,
                                 songArtist: resolvedSong?.artist ?? "")
    }

    func endTakeReview() {
        guard takeReviewActive else { return }
        takeReviewActive = false
        monitoring = takeReviewRestoresMonitoring && microphoneEnabled
        takeReviewRestoresMonitoring = false
    }

    func stagePunch(_ original: Take, range: PracticeRange) {
        guard !busy, !loadingMedia, microphoneEnabled, audio.isRunning, original.parentTakeID == nil,
              takes.contains(where: { $0.id == original.id }), range.isValid, range.end <= original.duration + 0.001 else {
            errorMessage = "请先启用麦克风，并从原录音选择至少 0.25 秒的片段。"
            return
        }
        func existing(_ path: String?) -> URL? {
            path.flatMap {
                let url = Take.recordedMediaURL($0)
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
        }
        let backing = existing(original.accompanimentPath)
        let video = existing(original.mediaPath)
        guard original.hasBacking != false, original.accompanimentPath != nil ? backing != nil : video != nil else {
            errorMessage = "找不到原录音使用的伴奏，无法补录这段。"
            return
        }
        let origin = original.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? original.videoStartSeconds
        let songRange = PracticeRange(start: max(0, origin + range.start), end: origin + range.end)
        guard origin.isFinite, songRange.isValid else { errorMessage = "这段没有足够的伴奏可供补录。"; return }
        savePracticeSettings()
        let previous = (songID: selectedSongID, video: mediaURL, backing: accompanimentURL,
                        position: position, pitch: semitones, lyrics: lyrics, lyricsURL: lyricsURL,
                        lyricDelay: lyricDelay, volume: videoVolume)
        clearPracticeLoop()
        punch = (original, range, { [weak self] in
            guard let self else { return }
            self.selectedSongID = previous.songID
            self.videoVolume = previous.volume
            self.rebuildSong(videoURL: previous.video, accompanimentURL: previous.backing,
                             targetSemitones: previous.pitch, restorePosition: previous.position)
            self.lyrics = previous.lyrics
            self.lyricsURL = previous.lyricsURL
            self.lyricDelay = previous.lyricDelay
        })
        punchRange = songRange
        selectedSongID = original.librarySongID
        if let volume = original.backingVolume, volume.isFinite { videoVolume = min(1, max(0, volume)) }
        lyrics = .empty
        lyricsURL = nil
        lyricDelay = 0
        if let lyric = existing(original.lyricsPath) { loadLyrics(lyric, forPunch: true) }
        if let delay = original.recordedLyricDelay, delay.isFinite { lyricDelay = min(10, max(-10, delay)) }
        rebuildSong(videoURL: video, accompanimentURL: backing, targetSemitones: original.pitchSemitones ?? 0,
                    restorePosition: songRange.start, forPunch: true, onReady: { [weak self] in
            guard let self else { return }
            let bounds = PracticeRange(start: songRange.start, end: min(songRange.end, self.duration))
            guard bounds.isValid, self.installedSong?.hasAudio == true else {
                self.restorePunchWorkspace()
                self.errorMessage = "所选片段超出可用伴奏，无法补录。"
                return
            }
            self.punchRange = bounds
            self.status = "补录就绪：\(bounds.label)。到 B 点自动结束。"
        }, onFailure: { [weak self] in self?.restorePunchWorkspace() })
    }

    func cancelPunch() {
        guard !isRecording, !isFinalizing, punch != nil else { return }
        cancelRecordPreparation()
        restorePunchWorkspace()
        status = "已取消补录。"
    }

    private func restorePunchWorkspace() {
        guard let restore = punch?.restore else { return }
        punch = nil
        punchRange = nil
        restore()
    }

    func saveTakeNote(_ id: UUID, _ note: String) {
        guard !busy, let take = takes.first(where: { $0.id == id }) else { return }
        var updated = take
        let value = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        updated.note = value.isEmpty ? nil : value
        do { try updated.save(in: takesDirectory); refreshTakes() }
        catch { errorMessage = "无法保存备注：\(error.localizedDescription)" }
    }

    func togglePreferredTake(_ id: UUID) {
        guard !busy, let take = takes.first(where: { $0.id == id }) else { return }
        var updated = take
        updated.preferred = take.preferred != true ? true : nil
        var written: [Take] = []
        do {
            if updated.preferred == true {
                for previous in takes where previous.songGroupKey == take.songGroupKey && previous.id != take.id && previous.preferred == true {
                    var cleared = previous
                    cleared.preferred = nil
                    try cleared.save(in: takesDirectory)
                    written.append(previous)
                }
            }
            try updated.save(in: takesDirectory)
        } catch {
            for previous in written { try? previous.save(in: takesDirectory) }
            errorMessage = "无法保存首选录音：\(error.localizedDescription)"
        }
        refreshTakes()
    }

    func adoptPunch(parentID: UUID, versionID: UUID?) throws {
        guard let original = takes.first(where: { $0.id == parentID }), original.parentTakeID == nil else {
            throw AppFailure(message: "找不到原录音。")
        }
        if let versionID, !takes.contains(where: { $0.id == versionID && $0.parentTakeID == parentID }) {
            throw AppFailure(message: "找不到这条补录。")
        }
        var updated = original
        updated.adoptedPunchID = versionID
        try updated.save(in: takesDirectory)
        takes = Take.loadAll(in: takesDirectory)
    }

    func updateTakeBacking(takeID: UUID, option: TakeBackingOption, originalMixURL: URL?) throws {
        guard let existing = takes.first(where: { $0.id == takeID }) else {
            throw AppFailure(message: "找不到原录音。")
        }
        var updated = existing
        updated.accompanimentPath = option.url.path
        updated.hasBacking = true
        if !option.isOriginal, let orig = originalMixURL {
            updated.originalMixPath = orig.path
        }
        try updated.save(in: takesDirectory)
        takes = Take.loadAll(in: takesDirectory)
    }

    func startMicTest() {
        guard microphoneEnabled, audio.isRunning, !busy, !loadingMedia, let format = audio.captureFormat else { return }
        stopTakePlayback()
        player.pause()
        isPlaying = false
        savePracticeSettings()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ktv-mic-test-\(UUID().uuidString)")
        let url = folder.appendingPathComponent("试音.wav")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let writer = try RecordingWriter(url: url, format: format)
            if let old = micTestResult { try? FileManager.default.removeItem(at: old.url.deletingLastPathComponent()) }
            micTestResult = nil
            micTestWriter = writer
            micTestURL = url
            micTestStarted = ProcessInfo.processInfo.systemUptime
            micTestRemaining = 5
            audio.bridge.beginMicTest(writer)
            isTestingMic = true
            status = "正在试音，请用平时唱歌的音量唱几秒。"
        } catch {
            try? FileManager.default.removeItem(at: folder)
            errorMessage = "无法开始试音：\(error.localizedDescription)"
        }
    }

    func stopMicTest() {
        guard let writer = micTestWriter, let url = micTestURL, isTestingMic else { return }
        let level = audio.bridge.endMicTest()
        micTestWriter = nil
        micTestURL = nil
        isTestingMic = false
        isFinishingMicTest = true
        writer.finish { [weak self] output in
            guard let self else { return }
            let result = MicTestResult(url: url, level: level, frames: output.frames, issue: output.issue)
            self.micTestResult = result
            self.isFinishingMicTest = false
            self.status = "试音：\(result.summary)"
        }
    }

    func toggleMicTestPlayback() {
        guard !busy, let test = micTestResult, test.frames > 0 else { return }
        if playingMicTest { stopTakePlayback(); return }
        stopTakePlayback()
        player.pause()
        isPlaying = false
        takePlaybackRestoresMonitoring = monitoring
        monitoring = false
        playingMicTest = true
        do {
            try takePlayer.play(url: test.url, outputUID: outputDevice?.uid) { [weak self] error in
                self?.stopTakePlayback()
                if let error { self?.errorMessage = error.localizedDescription }
            }
        } catch { stopTakePlayback(); errorMessage = "试音回听失败：\(error.localizedDescription)" }
    }

    func exportTake(_ take: Take) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = take.filename
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let data = try Data(contentsOf: take.url(in: takesDirectory), options: .mappedIfSafe)
            try data.write(to: destination, options: .atomic)
            status = "已导出 \(destination.lastPathComponent)。"
        } catch { errorMessage = "导出失败：\(error.localizedDescription)" }
    }

    func revealTakes() {
        try? FileManager.default.createDirectory(at: takesDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(takesDirectory)
    }

    func refreshTakes() {
        guard !busy else { return }
        takes = Take.loadAll(in: takesDirectory)
        if let id = playingTakeID, !takes.contains(where: { $0.id == id }) { stopTakePlayback() }
    }

    func removeTake(_ id: UUID) {
        guard !busy, let take = takes.first(where: { $0.id == id }) else { return }
        if playingTakeID == id { stopTakePlayback() }
        do {
            try take.trash(in: takesDirectory, using: moveToTrash)
            status = "已将录音移到废纸篓。"
        } catch { errorMessage = "无法移除录音：\(error.localizedDescription)" }
        refreshTakes()
    }

    func removeTakes(_ ids: Set<UUID>) {
        guard !busy, !ids.isEmpty else { return }
        let targets = takes.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        if let playing = playingTakeID, ids.contains(playing) { stopTakePlayback() }
        var removedCount = 0
        var firstError: Error?
        for take in targets {
            do {
                try take.trash(in: takesDirectory, using: moveToTrash)
                removedCount += 1
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        refreshTakes()
        if let firstError {
            errorMessage = removedCount > 0
                ? "已将 \(removedCount) 条录音移到废纸篓，部分录音删除失败：\(firstError.localizedDescription)"
                : "无法移除录音：\(firstError.localizedDescription)"
        } else if removedCount > 0 {
            status = "已将 \(removedCount) 条录音移到废纸篓。"
            showToast("已将 \(removedCount) 条录音移到废纸篓", kind: .success)
        }
    }

    private func tick() {
        if microphoneEnabled { meter = audio.bridge.meter }
        if isTestingMic {
            let remaining = max(0, Int(ceil(5 - (ProcessInfo.processInfo.systemUptime - micTestStarted))))
            if micTestRemaining != remaining { micTestRemaining = remaining }
            if remaining == 0 || micTestWriter?.issue != nil || !audio.isRunning { stopMicTest() }
        }
        if isRecording {
            recordingSeconds = Date().timeIntervalSince(recordStarted)
            if writer?.issue != nil { stopRecording(interrupted: true) }
            else if !audio.isRunning { handleDeviceChange() }
        }
    }

    private func handleDeviceChange() {
        if isRecordArmed { cancelRecordPreparation() }
        if !isRecording, punch != nil { cancelPunch() }
        guard microphoneEnabled else { return }
        stopTakePlayback()
        monitoring = false
        if isRecording { stopRecording(interrupted: true) }
        if isTestingMic { stopMicTest() }
        audio.stop()
        microphoneEnabled = false
        meter = AudioMeter()
        status = "音频设备发生变化，请刷新设备并重新启用麦克风。"
    }

    func prepareToQuit(_ completion: @escaping () -> Void) {
        cancelAudioVersionSwitch()
        if let separationTask {
            separationTask.cancel()
            Task {
                await separationTask.value
                prepareToQuit(completion)
            }
            return
        }
        cancelRecordPreparation()
        stopPracticeLoop()
        savePracticeSettings()
        let pendingLoad = loadTask
        pendingLoad?.cancel()
        player.pause()
        stopTakePlayback()
        timer?.invalidate()
        if isTestingMic { stopMicTest() }
        let finish: () -> Void = { [musicDLImporter] in
            Task {
                await pendingLoad?.value
                await musicDLImporter?.stopService()
                completion()
            }
        }
        if isRecording { stopRecording { [weak self] in self?.audio.stop(); finish() } }
        else if isFinalizing || isFinishingMicTest {
            // Termination is deferred until the outstanding WAV close has completed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.prepareToQuit(completion) }
        } else {
            audio.stop()
            if let test = micTestResult { try? FileManager.default.removeItem(at: test.url.deletingLastPathComponent()) }
            finish()
        }
    }
}
