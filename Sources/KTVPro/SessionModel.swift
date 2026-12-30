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
    case original, mvTrack, hqKaraoke, hqInst, fastRoformer, mvsepKaraoke, mvsepInst

    static let extracted: [Self] = allCases.filter { $0 != .original }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .original
    }

    var label: String {
        switch self {
        case .original: "原唱 / 原音频"
        case .mvTrack: "MV 自带伴奏"
        case .hqKaraoke: "高品质带和声"
        case .hqInst: "高品质不带和声"
        case .fastRoformer: "极速消人声"
        case .mvsepKaraoke: "MVSEP 云端带和声"
        case .mvsepInst: "MVSEP 云端不带和声"
        }
    }

    var extractionModel: AccompanimentExtractor.Model? {
        switch self {
        case .original, .mvTrack, .mvsepKaraoke, .mvsepInst: nil
        case .hqKaraoke: .hqKaraoke
        case .hqInst: .hqInst
        case .fastRoformer: .fastRoformer
        }
    }

    var mvsepModel: MvsepCloudModel? {
        switch self {
        case .mvsepKaraoke: .karaoke
        case .mvsepInst: .bsRoformer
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
    var vocalBlend: Float? = nil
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
    var monitorEffectsEnabled: Bool? = nil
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
final class MicMeterStore: ObservableObject {
    @Published var meter = AudioMeter()

    func update(to next: AudioMeter) {
        let cur = meter
        if abs(next.peakDB - cur.peakDB) >= 0.4
            || abs(next.rmsDB - cur.rmsDB) >= 0.4
            || (next.clipUntil > cur.clipUntil)
            || (next.peakDB <= -59.5 && cur.peakDB > -59.5) {
            meter = next
        }
    }

    func reset() {
        if meter.peakDB != -60 || meter.rmsDB != -60 || meter.clipUntil != 0 {
            meter = AudioMeter()
        }
    }
}

/// Dedicated high-frequency observable store so 10–25 Hz playback position, recording timer,
/// and recorded timeline range updates never trigger full-window SwiftUI redraws on `SessionModel`.
@MainActor
final class PlaybackClockStore: ObservableObject {
    @Published var position: Double = 0.0
    @Published var recordingSeconds: Double = 0.0
    @Published var recordedRanges: [RecordedTimelineRange] = []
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
    @Published var inputChannel: InputChannelSelection = .single(0)
    @Published var microphoneEnabled = false
    @Published var enablingMicrophone = false
    @Published var monitoring = false {
        didSet {
            updateEffects()
            if monitoring && !oldValue && outputDevice?.isLikelyBuiltInSpeaker == true {
                showToast("⚠️ 当前输出为扬声器外放，开启耳返易产生啸叫，建议佩戴耳机", kind: .info, seconds: 4.5)
            }
        }
    }
    @Published var lowLatencyMonitor = false { didSet { lowLatencyMonitorChanged() } }
    @Published var monitorEffectsEnabled = true { didSet { monitorParametersChanged() } }
    @Published var proModeEnabled: Bool = QAEnvironment.defaults.bool(forKey: "ktake.proModeEnabled") {
        didSet {
            QAEnvironment.defaults.set(proModeEnabled, forKey: "ktake.proModeEnabled")
            updateEffects()
        }
    }
    @Published var proRackSettings: ProRackSettings = {
        if let data = QAEnvironment.defaults.data(forKey: "ktake.proRackSettings"),
           let decoded = try? JSONDecoder().decode(ProRackSettings.self, from: data) {
            return decoded
        }
        return ProRackSettings()
    }() {
        didSet {
            updateEffects()
            scheduleProRackSettingsSave()
        }
    }
    @Published var showProRackSheet = false
    @Published var proHardwareBufferFrames: Int = QAEnvironment.defaults.integer(forKey: "ktake.proHardwareBufferFrames") {
        didSet { QAEnvironment.defaults.set(proHardwareBufferFrames, forKey: "ktake.proHardwareBufferFrames") }
    }
    @Published var proHardwareSampleRate: Int = QAEnvironment.defaults.integer(forKey: "ktake.proHardwareSampleRate") {
        didSet { QAEnvironment.defaults.set(proHardwareSampleRate, forKey: "ktake.proHardwareSampleRate") }
    }
    let proAUHost = ProAudioUnitHost()
    private var proRackSaveTask: Task<Void, Never>?
    @Published var monitorGain: Float = 0.8 { didSet { monitorParametersChanged() } }
    @Published var brightness: Float = 2 { didSet { monitorParametersChanged() } }
    @Published var compression: Float = 0.35 { didSet { monitorParametersChanged() } }
    @Published var reverb: Float = 18 { didSet { monitorParametersChanged() } }
    @Published var vocalTuning = VocalTuning() { didSet { monitorParametersChanged() } }
    @Published var videoVolume: Float = 0.65 { didSet { player.volume = videoVolume } }
    static let lyricFontScaleKey = "ktake.lyricFontScale"
    static let showJapaneseRomajiKey = "ktake.showJapaneseRomaji"
    static let lyricScriptModeKey = LyricScriptMode.defaultsKey
    static let mvsepApiTokenKey = "ktake.mvsepApiToken"
    static let mvsepRegionKey = "ktake.mvsepRegion"
    static let mvsepUsageDateKey = "ktake.mvsepUsageDate"
    static let mvsepUsageCountKey = "ktake.mvsepUsageCount"
    @Published var showSettings = false
    @Published var hideLyricsOverMV = false
    @Published var mvsepApiToken: String = {
        QAEnvironment.defaults.string(forKey: "ktake.mvsepApiToken") ?? ""
    }() {
        didSet {
            QAEnvironment.defaults.set(mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.mvsepApiTokenKey)
            mvsepAccountStatus = nil
        }
    }
    @Published var mvsepRegion: MvsepServerRegion = {
        MvsepServerRegion.resolve(QAEnvironment.defaults.string(forKey: "ktake.mvsepRegion"))
    }() {
        didSet {
            QAEnvironment.defaults.set(mvsepRegion.rawValue, forKey: Self.mvsepRegionKey)
            mvsepAccountStatus = nil
        }
    }
    @Published private(set) var mvsepTodayCount: Int = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date())
        if QAEnvironment.defaults.string(forKey: "ktake.mvsepUsageDate") == today {
            return max(0, QAEnvironment.defaults.integer(forKey: "ktake.mvsepUsageCount"))
        }
        return 0
    }()
    @Published private(set) var mvsepAccountStatus: String? = nil
    @Published private(set) var mvsepCheckingAccount = false
    @Published var lyricFontScale: Double = {
        let saved = QAEnvironment.defaults.object(forKey: "ktake.lyricFontScale") as? Double
        return min(1.50, max(0.75, saved ?? 1.0))
    }() {
        didSet {
            let clamped = min(1.50, max(0.75, lyricFontScale))
            if clamped != lyricFontScale {
                lyricFontScale = clamped
                return
            }
            QAEnvironment.defaults.set(clamped, forKey: Self.lyricFontScaleKey)
        }
    }
    @Published var showJapaneseRomaji: Bool = {
        if let saved = QAEnvironment.defaults.object(forKey: "ktake.showJapaneseRomaji") as? Bool {
            return saved
        }
        return true
    }() {
        didSet {
            QAEnvironment.defaults.set(showJapaneseRomaji, forKey: Self.showJapaneseRomajiKey)
        }
    }
    @Published var lyricScriptMode: LyricScriptMode = LyricScriptMode.loadSaved() {
        didSet {
            lyricScriptMode.save()
            lyrics = rawLyrics.converted(to: lyricScriptMode)
        }
    }
    @Published private(set) var preset = "自然人声"
    @Published var mediaURL: URL?
    @Published var accompanimentURL: URL?
    @Published var lyricsURL: URL?
    private var rawLyrics = Lyrics.empty
    @Published var lyrics = Lyrics.empty

    private func setRawLyrics(_ parsed: Lyrics) {
        rawLyrics = parsed
        lyrics = parsed.converted(to: lyricScriptMode)
    }

    func cycleLyricScriptMode() {
        lyricScriptMode = lyricScriptMode.next
    }
    @Published var customLyricsVersions: [CustomLyricsVersion] = []
    @Published var activeCustomLyricsId: String? = nil
    private var originalLyricsURL: URL? = nil
    @Published var lyricDelay = 0.0 { didSet { savePracticeSettings() } }
    @Published var videoDuration = 0.0 { didSet { updateVideoWithinDuration() } }
    @Published var mediaReady = false { didSet { updateVideoWithinDuration() } }
    @Published var loadingMedia = false
    @Published var isPlaying = false
    @Published private(set) var isPlayAlongActive = false
    @Published private(set) var videoWithinDuration = false
    /// Isolated high-frequency store for playhead position, recording timer, and recorded timeline spans.
    let clockStore = PlaybackClockStore()
    var position: Double {
        get { clockStore.position }
        set {
            if abs(clockStore.position - newValue) > 1e-6 || (newValue == 0 && clockStore.position != 0) {
                clockStore.position = newValue
            }
            updateVideoWithinDuration()
        }
    }
    @Published var duration = 0.0
    @Published var isRecording = false
    @Published private(set) var isRecordingLiveCapture = false
    @Published var isRecordingPaused = false
    @Published private(set) var isLiveCapturingStage = false
    @Published var showFinishRecordConfirm = false
    var recordedRanges: [RecordedTimelineRange] {
        get { clockStore.recordedRanges }
        set {
            if clockStore.recordedRanges != newValue {
                clockStore.recordedRanges = newValue
            }
        }
    }
    @Published var isFinalizing = false
    var recordingSeconds: Double {
        get { clockStore.recordingSeconds }
        set {
            if abs(clockStore.recordingSeconds - newValue) >= 0.08 || (newValue == 0 && clockStore.recordingSeconds != 0) {
                clockStore.recordingSeconds = newValue
            }
        }
    }
    /// Dedicated high-frequency observable store so 30–60 Hz mic meter ticks never trigger full-window
    /// SwiftUI AttributeGraph re-evaluations on `SessionModel` (drops idle mic CPU from ~100% to <5%).
    let meterStore = MicMeterStore()
    var meter: AudioMeter { meterStore.meter }
    @Published var takes: [Take] = []
    @Published var playingTakeID: UUID?
    @Published var recordLeadIn: RecordLeadIn = .three
    @Published private(set) var recordCountdown: Int?
    @Published private(set) var isRecordArmed = false
    @Published private(set) var loopA: Double?
    @Published private(set) var loopB: Double?
    @Published private(set) var loopEnabled = false
    struct PendingPunchCapture: Identifiable {
        let id: UUID
        let parentTake: Take
        let draftTake: Take
        let draftURL: URL
        let sourceRange: PracticeRange
        let songRange: PracticeRange
        let lyricSnippet: String?
        var offsetMS: Int = 0
        var gainDB: Float = 0

        init(
            id: UUID = UUID(),
            parentTake: Take,
            draftTake: Take,
            draftURL: URL,
            sourceRange: PracticeRange,
            songRange: PracticeRange,
            lyricSnippet: String?,
            offsetMS: Int = 0,
            gainDB: Float = 0
        ) {
            self.id = id
            self.parentTake = parentTake
            self.draftTake = draftTake
            self.draftURL = draftURL
            self.sourceRange = sourceRange
            self.songRange = songRange
            self.lyricSnippet = lyricSnippet
            self.offsetMS = offsetMS
            self.gainDB = gainDB
        }
    }

    @Published private(set) var punchRange: PracticeRange?
    @Published private(set) var punchLyricSnippet: String?
    @Published var pendingPunchCapture: PendingPunchCapture?
    @Published private(set) var pendingPunchHint: String = ""
    @Published var reopenReviewTakeID: UUID?
    @Published private(set) var pendingPunchAuditionMode: String? = nil // "new" | "original" | nil
    private var punchAuditionPlayer: LiveTakeReviewPlayer?
    private var punchAuditionRestoresMonitoring = false
    private var isExitingLiveCapture = false
    weak var activeLocalWebPlugin: LocalWebPluginController?
    private var punchAuditionCache: (draftID: UUID, origMono: [Float], draftMono: [Float], backingPCM: LiveTakeReviewPlayer.StereoPCM?, parentOffsetMS: Int)?
    @Published private(set) var isTestingMic = false
    @Published private(set) var isFinishingMicTest = false
    @Published private(set) var playingMicTest = false
    @Published private(set) var micTestResult: MicTestResult?
    @Published private(set) var micTestRemaining = 5
    @Published var status = "导入一首 MV，准备开始。"
    @Published var errorMessage: String?
    @Published var permissionDenied = false
    @Published private(set) var songs: [LibrarySong] = []
    @Published private(set) var customSongOrder: [String] = []
    @Published private(set) var hiddenSongIDs: Set<String> = []
    @Published private(set) var favoriteSongIDs: Set<String> = Set(QAEnvironment.defaults.stringArray(forKey: "ktake.favoriteSongs") ?? [])
    @Published private(set) var singingQueue: [String] = []
    @Published var autoAdvanceQueue: Bool = QAEnvironment.defaults.bool(forKey: "ktake.autoAdvanceQueue") {
        didSet { QAEnvironment.defaults.set(autoAdvanceQueue, forKey: "ktake.autoAdvanceQueue") }
    }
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
    /// Polled directly at 30 fps by `DesktopPitchGuideStripView`'s `TimelineView`, so updating it at ~28 Hz
    /// does not broadcast `SessionModel.objectWillChange` to unrelated views.
    private(set) var singingScore = SingingScoreSnapshot() {
        didSet {
            let has = singingScore.scoredLineCount > 0
            if hasSingingScore != has { hasSingingScore = has }
        }
    }
    @Published private(set) var hasSingingScore = false
    @Published var showKeyboardShortcuts = false
    @Published var requestOpenAddSongHub = false
    @Published var requestToggleFocusStage = false
    @Published var requestOpenSystemCapture = false
    @Published private(set) var separatingSongID: String?
    @Published private(set) var accompanimentProgress: AccompanimentExtractor.Progress?
    @Published private(set) var isLiveStreamingBacking = false
    @Published private(set) var liveStreamingSongID: String?
    @Published private(set) var liveStreamingVersion: LibraryAudioVersion?
    @Published private(set) var liveStreamingPreferOriginal = false
    @Published private(set) var isLiveBackingBuffering = false
    @Published private(set) var isLiveBackingGateOpen = false
    @Published private(set) var liveBackingBufferedFraction: Double? = nil
    /// Unified continuous vocal guide level for the active song: `0.0` = pure accompaniment, `1.0` = full original.
    @Published var stageVocalBlend: Float = 1.0
    @Published private(set) var isStreamingMV = false
    let streamingMVPlayer = AVPlayer()
    private var streamingMVProxy: StreamingVideoProxy?
    private var streamingMVSongID: String?
    private var streamingMVStagingDir: URL?
    struct ClipboardLinkPrompt: Equatable {
        let url: String
        let plugin: MediaSourceConfig?
    }

    @Published var modelDownloadRequest: ModelDownloadRequest?
    @Published private(set) var toastNotice: ToastNotice?
    @Published private(set) var clipboardLinkPrompt: ClipboardLinkPrompt?
    @Published var pendingConfigBundle: ImportedSourceConfigBundle?
    @Published var activeWebPlugin: MediaSourceConfig?
    var activeWebPluginInitialQuery: String?
    private var toastClearTask: Task<Void, Never>?
    private var clipboardPromptTask: Task<Void, Never>?
    private var lastSeenClipboardURL: String?
    private(set) var separatingModel: AccompanimentExtractor.Model?
    private(set) var separatingLabel: String?
    private var activeProgressiveBuffer: MacProgressiveBackingBuffer?
    private var pendingLiveBackfillTakeIDs: [String: [UUID]] = [:]
    @Published private(set) var pendingAudioVersion: LibraryAudioVersion?
    private var separationTask: Task<Void, Never>?
    private var separationGeneration: UUID?
    private let scoreEngine = SingingScoreEngine()
    private var pitchGuideTask: Task<Void, Never>?
    private var scoreLoopTask: Task<Void, Never>?
    private var audioVersionTask: Task<Void, Never>?
    private var vocalOverlayTask: Task<Void, Never>?
    private var loadedOverlayKey: String?
    private var loadedOverlayBuffer: MacVocalOverlayBuffer?
    private let libraryRoot: URL?
    private var songLibraries: [String: SongLibrary] = [:]
    private var cachedArtworkURLs: [String: URL] = [:]
    private var cachedHiddenSongs: [LibrarySong] = []
    private var resolvedUserLibraryRoot: URL?
    private var libraryRefreshGeneration: UInt64 = 0
    private var monitorPrefsSaveTask: Task<Void, Never>?
    private var songOrderSaveTask: Task<Void, Never>?
    private var lastSilentWatchScanAt: Date = .distantPast
    private let userLibraryRoot: URL?
    let mediaSourceStore = MediaSourceStore()
    let linkResolverStore = MediaLinkResolverStore()
    let watchFolderStore = WatchFolderStore()
    let baiduNetdiskStore = BaiduNetdiskStore()
    let systemCapture = SystemAudioCaptureService()
    private var liveCaptureSub: AnyCancellable?
    private var liveCaptureForwardSub: AnyCancellable?
    @Published private(set) var batchLyricsStatus: String? = nil
    @Published private(set) var batchScrapeStatus: String? = nil
    @Published private(set) var cloudDownloadSongID: String? = nil
    @Published private(set) var cloudDownloadProgress: Double = 0
    private var cloudDownloadAutoOpenSongID: String? = nil
    private var cloudDownloadTask: Task<Void, Never>?
    private var batchLyricsTask: Task<Void, Never>?
    private var batchScrapeTask: Task<Void, Never>?
    private var watchFolderSub: AnyCancellable?
    private let takesDirectory: URL
    private let moveToTrash: (URL) throws -> URL
    private let monitorDefaults: UserDefaults
    private let practiceSettingsURL: URL?
    private var practice = SongPracticeFile()
    private var lastPracticeWrite = Date.distantPast
    private var writer: RecordingWriter?
    private var activeTake: Take?
    private static let punchCaptureHandleSec: Double = 0.55
    private var recordingAnchor: (host: CMTime, song: Double, latencySec: Double)?
    private var recordArm: (id: UUID, start: Double, captureStart: Double, preRollBacking: Bool, continuingSession: Bool)?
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
    private var punch: (take: Take, sourceRange: PracticeRange, lyricSnippet: String?, restore: () -> Void)?
    private var micTestWriter: RecordingWriter?
    private var micTestURL: URL?
    private var micTestStarted = 0.0
    private var recordStarted = Date()
    private var accumulatedRecordingSeconds = 0.0
    private var activeSegmentRecordStarted: Date?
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
    /// True whenever the user is actively playing, recording, armed, live-capturing, or playing back a take.
    /// No background/async song load, download, or import may interrupt or switch the active stage song while true.
    var isStageActivelyBusy: Bool {
        busy || isRecording || isPlaying || player.rate > 0 || isRecordArmed
            || systemCapture.isCapturing || isLiveCapturingStage || playingTakeID != nil
    }
    var canSeekOnStage: Bool {
        !isLiveCapturingStage && mediaReady && !isFinalizing && !enablingMicrophone && !isTestingMic && !isFinishingMicTest && !takeReviewActive && punchRange == nil
    }
    var canToggleStagePlayback: Bool {
        !isRecordingLiveCapture && (mediaReady || isRecording) && !isFinalizing && !enablingMicrophone && !isTestingMic && !isFinishingMicTest && !takeReviewActive && punchRange == nil
    }
    var canAdjustStageVocalBlend: Bool {
        !loadingMedia && !isFinalizing && !enablingMicrophone && !isTestingMic && !isFinishingMicTest && !takeReviewActive && punchRange == nil
    }
    private var isLiveBackingReadyForRecording: Bool {
        guard isLiveStreamingBacking,
              isLiveBackingGateOpen,
              let sid = selectedSongID,
              liveStreamingSongID == sid,
              let buf = activeProgressiveBuffer,
              buf.isPlaybackGateOpen else { return false }
        return true
    }
    var canPressRecord: Bool {
        if isRecording || isRecordArmed { return true }
        if isPlayAlongActive { return false }
        if isLiveCapturingStage || systemCapture.isCapturing {
            return microphoneEnabled && !captureBusy && separatingSongID == nil && !loadingMedia
        }
        let separationBlocksRecord = (separatingSongID != nil && separatingSongID == selectedSongID) && !isLiveBackingReadyForRecording
        return microphoneEnabled && !captureBusy && !separationBlocksRecord
            && pendingAudioVersion == nil && !loadingMedia && (!hasSong || mediaReady)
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
    var songTitle: String { librarySong?.displayName ?? (accompanimentURL ?? mediaURL)?.deletingPathExtension().lastPathComponent ?? L("未选择歌曲") }
    var pitchLabel: String { semitones == 0 ? L("原调") : (AppLocalization.shared.language == .en ? String(format: "%+d st", semitones) : String(format: "%+d 半音", semitones)) }
    var audioSourceLabel: String {
        if isPlayAlongActive { return L("弹唱 · 歌曲音频已静音") }
        if accompanimentURL != nil {
            let source: String = {
                if let id = selectedSongID {
                    if isLiveStreamingBacking && liveStreamingSongID == id {
                        return stageVocalBlend >= 0.99 ? L("原唱音频") : L((liveStreamingVersion ?? .fastRoformer).label)
                    }
                    let ver = libraryAudioVersion(for: id)
                    if ver == .original { return L("原唱音频") }
                    return stageVocalBlend >= 0.99 ? L("原唱音频") : L(ver.label)
                }
                return L("原唱音频")
            }()
            return source + L(mediaURL != nil ? " · MV 原音已关闭" : " · 人声单独录制")
        }
        return L(mediaURL != nil ? "播放 MV 自带音轨" : "导入伴奏后即可跟唱")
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
    private func updateVideoWithinDuration() {
        let within = mediaReady && mediaURL != nil && position < videoDuration
        if videoWithinDuration != within {
            videoWithinDuration = within
        }
    }

    var showsVideo: Bool {
        (mediaReady && mediaURL != nil && videoWithinDuration)
            || (isStreamingMV && streamingMVSongID == selectedSongID)
    }
    var hasSong: Bool { mediaURL != nil || accompanimentURL != nil }
    var canSearchLyrics: Bool { hasSong && !busy && !loadingMedia }

    init(libraryRoot: URL? = SongLibrary.bundledRoot, userLibraryRoot: URL? = SongLibrary.userRoot,
         takesDirectory: URL = Take.directory,
         monitorDefaults: UserDefaults = .standard,
         moveToTrash: @escaping (URL) throws -> URL = Take.moveToSystemTrash) {
        self.libraryRoot = libraryRoot
        self.userLibraryRoot = userLibraryRoot
        self.resolvedUserLibraryRoot = userLibraryRoot?.resolvingSymlinksInPath().standardizedFileURL
        self.takesDirectory = takesDirectory
        self.moveToTrash = moveToTrash
        self.monitorDefaults = monitorDefaults
        practiceSettingsURL = userLibraryRoot?.appendingPathComponent("practice-settings.json")
        if let data = monitorDefaults.data(forKey: MonitorPreferences.key),
           let saved = try? JSONDecoder().decode(MonitorPreferences.self, from: data) {
            let effects = saved.effects.bounded
            preset = saved.preset == "清晰干声" ? "清晰无混响" : saved.preset
            monitorEffectsEnabled = saved.monitorEffectsEnabled ?? effects.enabled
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
        streamingMVPlayer.isMuted = true
        streamingMVPlayer.automaticallyWaitsToMinimizeStalling = false
        takes = Take.loadAll(in: takesDirectory)
        backfillMissingTakeScores()
        refreshDevices()
        audio.configurationChanged = { [weak self] in self?.handleDeviceChange() }
        liveCaptureSub = systemCapture.$isCapturing.sink { [weak self] capturing in
            if self?.isLiveCapturingStage != capturing {
                self?.isLiveCapturingStage = capturing
            }
        }
        systemCapture.onStreamStoppedExternally = { [weak self] reason in
            guard let self else { return }
            if self.isRecording && self.isRecordingLiveCapture {
                self.stopRecording(interrupted: true, reason: "\(reason)，已自动保存刚才的录音") { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.systemCapture.cancelAndDiscard()
                        self?.isLiveCapturingStage = false
                        self?.showToast("捕获目标已关闭，已自动保存刚才的录音", kind: .info, seconds: 5.0)
                    }
                }
            } else if self.isLiveCapturingStage || self.systemCapture.isCapturing {
                Task { @MainActor [weak self] in
                    await self?.systemCapture.cancelAndDiscard()
                    self?.isLiveCapturingStage = false
                    self?.showToast("捕获目标窗口已关闭，已退出实时捕获", kind: .info, seconds: 4.0)
                }
            }
        }
        liveCaptureForwardSub = Publishers.MergeMany(
            systemCapture.$liveMonitorPreferOriginal.map { _ in () }.eraseToAnyPublisher(),
            systemCapture.$liveVocalBlend.map { _ in () }.eraseToAnyPublisher(),
            systemCapture.$liveMonitorVolume.map { _ in () }.eraseToAnyPublisher(),
            systemCapture.$livePitchSemitones.map { _ in () }.eraseToAnyPublisher(),
            systemCapture.$liveMonitorActive.map { _ in () }.eraseToAnyPublisher(),
            systemCapture.$canInteractWithTargetWindow.map { _ in () }.eraseToAnyPublisher()
        ).sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        watchFolderSub = watchFolderStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        watchFolderStore.startWatching { [weak self] in
            self?.triggerWatchFolderScan(silent: true)
        }
        if watchFolderStore.enabledFolderCount > 0 {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.triggerWatchFolderScan(silent: true)
            }
        }
        let sweepTakesDir = takesDirectory
        Task.detached(priority: .utility) {
            Self.sweepOrphanedTempFiles(takesDir: sweepTakesDir)
            let recovered = Self.recoverOrphanedRecordingSegments(takesDir: sweepTakesDir)
            if !recovered.isEmpty {
                let refreshed = Take.loadAll(in: sweepTakesDir)
                await MainActor.run { [weak self] in
                    self?.takes = refreshed
                    self?.showToast("已自动恢复 \(recovered.count) 条上次中断的录唱至「我的录音」", kind: .info, seconds: 5.0)
                }
            }
        }
        AccompanimentExtractor.prewarmFastModelInBackground(delaySec: 0.6)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mediaReady, !self.loadingMedia else { return }
                // A callback queued before a track switch can carry the old item's timestamp.
                let time = self.player.currentTime().seconds
                if time.isFinite { self.position = time }
                let playing = self.player.rate > 0
                if self.isPlaying != playing { self.isPlaying = playing }
                self.syncStreamingMVClock()
                let liveBuffering = self.isPlaying && (self.livePitchTap?.isBufferingLiveBacking == true)
                if self.isLiveBackingBuffering != liveBuffering {
                    self.isLiveBackingBuffering = liveBuffering
                }
                self.syncScoreLoopState()
                if self.isRecording, let punch = self.punchRange {
                    let stopAt = min(self.duration, punch.end + Self.punchCaptureHandleSec)
                    if self.position >= stopAt - 0.02 {
                        self.stopRecording()
                    } else if self.position < punch.start - 0.03 {
                        self.recordCountdown = 1
                    } else if self.recordCountdown != nil {
                        self.recordCountdown = nil
                        self.status = "正在补录，到 B 点自动结束。"
                    }
                } else if let arm = self.recordArm, arm.preRollBacking, self.player.rate > 0 {
                    let triggerRem = arm.captureStart - self.position
                    let displayRem = arm.start - self.position
                    if triggerRem <= 0.03 {
                        self.commitArmedRecording(arm.id, continuingPlayback: true)
                    } else {
                        self.recordCountdown = max(1, Int(ceil(max(0.05, displayRem))))
                    }
                } else if self.isRecording, self.writer != nil, self.punchRange == nil {
                    self.refreshLiveRecordedRanges()
                } else if self.loopEnabled, self.isPlaying, let range = self.practiceRange, self.position >= range.end {
                    self.restartLoop()
                }
                if self.isPlaying, Date().timeIntervalSince(self.lastPracticeWrite) >= 5 {
                    self.savePracticeSettings(asynchronous: true)
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.isPlaying = false
                if self.isRecording {
                    self.stopRecording { [weak self] in
                        if let self, self.autoAdvanceQueue && !self.singingQueue.isEmpty {
                            self.playNextInQueue()
                        }
                    }
                } else if self.isRecordArmed {
                    self.cancelRecordPreparation()
                } else if self.autoAdvanceQueue && !self.singingQueue.isEmpty {
                    self.playNextInQueue()
                }
                else if self.loopEnabled { self.restartLoop(resume: true) }
                else {
                    self.activeProgressiveBuffer?.setBackpressureEnabled(false)
                    self.position = self.duration
                    self.savePracticeSettings()
                }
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

    private struct LibrarySnapshot {
        let hidden: Set<String>
        let hiddenSongs: [LibrarySong]
        let loadedSongs: [LibrarySong]
        let libraries: [String: SongLibrary]
        let extractedAccompaniments: [String: [LibraryAudioVersion: URL]]
        let artworkURLs: [String: URL]
        let customSongOrder: [String]?
    }

    private nonisolated static func extractedStemFilenames(for version: LibraryAudioVersion) -> (managed: String, separate: String)? {
        switch version {
        case .original: return nil
        case .mvTrack: return ("KTake MV Track", "mv-track")
        case .hqKaraoke: return ("KTake HQ Karaoke", "hq-karaoke")
        case .hqInst: return ("KTake HQ Instrumental", "hq-instrumental")
        case .fastRoformer: return ("KTake Fast Instrumental", "fast-instrumental")
        case .mvsepKaraoke: return ("KTake MVSEP Karaoke", "mvsep-karaoke")
        case .mvsepInst: return ("KTake MVSEP Instrumental", "mvsep-instrumental")
        }
    }

    /// Scans all extracted accompaniment files for a song using at most 1 directory listing syscall
    /// instead of 18 repeated `managedFolder` + `stat` probes.
    private nonisolated static func scanExtractedAccompaniments(
        for song: LibrarySong,
        library: SongLibrary,
        userLibraryRoot: URL?,
        resolvedUserRoot: URL?
    ) -> [LibraryAudioVersion: URL] {
        guard let userLibraryRoot, let resolvedUserRoot else { return [:] }
        let fm = FileManager.default
        let isManaged = (library.resolvedRoot.path == resolvedUserRoot.path) ? library.managedFolder(for: song) : nil
        let targetDir: URL
        let useManagedNames: Bool
        if let managed = isManaged {
            targetDir = managed
            useManagedNames = true
        } else {
            let key = SHA256.hash(data: Data(song.id.utf8)).map { String(format: "%02x", $0) }.joined()
            targetDir = userLibraryRoot
                .appendingPathComponent("ExtractedAccompaniments", isDirectory: true)
                .appendingPathComponent(key, isDirectory: true)
            useManagedNames = false
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: targetDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ), !entries.isEmpty else {
            return [:]
        }
        var validFilesByName: [String: URL] = [:]
        validFilesByName.reserveCapacity(entries.count)
        for entry in entries {
            guard let info = try? entry.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) > 44 else { continue }
            validFilesByName[entry.lastPathComponent] = entry
        }
        guard !validFilesByName.isEmpty else { return [:] }

        var found: [LibraryAudioVersion: URL] = [:]
        for version in LibraryAudioVersion.extracted {
            guard let stems = extractedStemFilenames(for: version) else { continue }
            let stem = useManagedNames ? stems.managed : stems.separate
            for ext in ["m4a", "flac", "wav"] {
                if let url = validFilesByName["\(stem).\(ext)"] {
                    found[version] = url
                    break
                }
            }
        }
        return found
    }

    private nonisolated static func buildLibrarySnapshot(
        libraryRoot: URL?,
        userLibraryRoot: URL?,
        resolvedUserRoot: URL?
    ) throws -> LibrarySnapshot {
        let fm = FileManager.default
        let hidden: Set<String>
        if let file = userLibraryRoot?.appendingPathComponent("hidden-songs.json"),
           fm.fileExists(atPath: file.path) {
            hidden = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
        } else {
            hidden = []
        }

        var loadedSongs: [LibrarySong] = []
        var hiddenSongs: [LibrarySong] = []
        var seenHidden = Set<String>()
        var libraries: [String: SongLibrary] = [:]
        var extracted: [String: [LibraryAudioVersion: URL]] = [:]
        var artworkURLs: [String: URL] = [:]

        for root in [libraryRoot, userLibraryRoot].compactMap({ $0 }) {
            guard fm.fileExists(atPath: root.appendingPathComponent("catalog.json").path) else { continue }
            let loaded = try SongLibrary(root: root)
            for song in loaded.songs {
                if hidden.contains(song.id) {
                    if seenHidden.insert(song.id).inserted {
                        hiddenSongs.append(song)
                    }
                    continue
                }
                guard libraries[song.id] == nil else { continue }
                let isAvailable = LibraryImporter.audioFileURL(for: song, in: loaded) != nil || song.isCloudOnly
                guard isAvailable else { continue }
                libraries[song.id] = loaded
                loadedSongs.append(song)
                let stems = scanExtractedAccompaniments(
                    for: song,
                    library: loaded,
                    userLibraryRoot: userLibraryRoot,
                    resolvedUserRoot: resolvedUserRoot
                )
                if !stems.isEmpty {
                    extracted[song.id] = stems
                }
                if let relArt = song.artwork, let artURL = try? loaded.url(relArt) {
                    artworkURLs[song.id] = artURL
                }
            }
        }

        var resolvedOrder: [String]? = nil
        if let file = userLibraryRoot?.appendingPathComponent("song-order.json"),
           fm.fileExists(atPath: file.path),
           let saved = try? JSONDecoder().decode([String].self, from: Data(contentsOf: file)),
           !saved.isEmpty {
            let validIDs = Set(loadedSongs.map(\.id))
            var seen = Set<String>()
            let kept = saved.filter { validIDs.contains($0) && seen.insert($0).inserted }
            let newlyAdded = loadedSongs.reversed().map(\.id).filter { !seen.contains($0) }
            resolvedOrder = newlyAdded + kept
        }

        return LibrarySnapshot(
            hidden: hidden,
            hiddenSongs: hiddenSongs,
            loadedSongs: loadedSongs,
            libraries: libraries,
            extractedAccompaniments: extracted,
            artworkURLs: artworkURLs,
            customSongOrder: resolvedOrder
        )
    }

    private func applyLibrarySnapshot(_ snapshot: LibrarySnapshot, autoSelect: Bool) {
        songLibraries = snapshot.libraries
        extractedAccompaniments = snapshot.extractedAccompaniments
        cachedArtworkURLs = snapshot.artworkURLs
        cachedHiddenSongs = snapshot.hiddenSongs
        hiddenSongIDs = snapshot.hidden
        songs = snapshot.loadedSongs
        if let order = snapshot.customSongOrder {
            customSongOrder = order
        }
        if autoSelect && !isStageActivelyBusy {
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
    }

    func refreshLibrary(autoSelect: Bool = false) {
        guard !busy, !loadingMedia else { return }
        libraryRefreshGeneration &+= 1
        do {
            let snapshot = try Self.buildLibrarySnapshot(
                libraryRoot: libraryRoot,
                userLibraryRoot: userLibraryRoot,
                resolvedUserRoot: resolvedUserLibraryRoot
            )
            applyLibrarySnapshot(snapshot, autoSelect: autoSelect)
        } catch { errorMessage = "无法读取曲库：\(error.localizedDescription)" }
    }

    /// Non-blocking library refresh for background batch tasks (scraping, watch-folder sync, lyrics backfill).
    func refreshLibraryAsync(autoSelect: Bool = false) {
        guard !busy, !loadingMedia else { return }
        libraryRefreshGeneration &+= 1
        let gen = libraryRefreshGeneration
        let libRoot = libraryRoot
        let userRoot = userLibraryRoot
        let resolvedUser = resolvedUserLibraryRoot
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let snapshot = try Self.buildLibrarySnapshot(
                    libraryRoot: libRoot,
                    userLibraryRoot: userRoot,
                    resolvedUserRoot: resolvedUser
                )
                await MainActor.run { [weak self] in
                    guard let self, self.libraryRefreshGeneration == gen, !self.busy, !self.loadingMedia else { return }
                    self.applyLibrarySnapshot(snapshot, autoSelect: autoSelect)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.libraryRefreshGeneration == gen else { return }
                    self.errorMessage = "无法读取曲库：\(error.localizedDescription)"
                }
            }
        }
    }

    private var hiddenSongsFile: URL? { userLibraryRoot?.appendingPathComponent("hidden-songs.json") }
    private var songOrderFile: URL? { userLibraryRoot?.appendingPathComponent("song-order.json") }

    private func loadCustomSongOrder(for loadedSongs: [LibrarySong]) {
        guard let file = songOrderFile, FileManager.default.fileExists(atPath: file.path),
              let saved = try? JSONDecoder().decode([String].self, from: Data(contentsOf: file)),
              !saved.isEmpty else {
            return
        }
        let validIDs = Set(loadedSongs.map(\.id))
        var seen = Set<String>()
        let kept = saved.filter { validIDs.contains($0) && seen.insert($0).inserted }
        // Newly added songs not yet in customSongOrder appear at the top (newest first)
        let newlyAdded = loadedSongs.reversed().map(\.id).filter { !seen.contains($0) }
        customSongOrder = newlyAdded + kept
    }

    func saveCustomSongOrder(_ orderedIDs: [String]) {
        let validIDs = Set(songs.map(\.id))
        var seen = Set<String>()
        var merged = orderedIDs.filter { validIDs.contains($0) && seen.insert($0).inserted }
        for song in songs.reversed() where !seen.contains(song.id) {
            merged.append(song.id)
        }
        customSongOrder = merged
        guard let file = songOrderFile else { return }
        songOrderSaveTask?.cancel()
        let snapshot = merged
        songOrderSaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

    func moveSongToTop(_ id: String, currentVisibleIDs: [String]) {
        // Preserve full customSongOrder rather than letting a filtered subset wipe non-visible songs' positions.
        var base = customSongOrder
        let baseSet = Set(base)
        for song in songs.reversed() where !baseSet.contains(song.id) {
            base.append(song.id)
        }
        var next = base.filter { $0 != id }
        next.insert(id, at: 0)
        saveCustomSongOrder(next)
    }

    private func saveHiddenSongs(_ ids: Set<String>) throws {
        guard let file = hiddenSongsFile else { throw AppFailure(message: "无法访问本地曲库。") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ids.sorted()).write(to: file, options: .atomic)
    }

    private func managedSongFolder(_ song: LibrarySong) -> URL? {
        guard let library = songLibraries[song.id], let resolvedUserLibraryRoot,
              library.resolvedRoot.path == resolvedUserLibraryRoot.path else { return nil }
        return library.managedFolder(for: song)
    }

    func canTrashLibrarySong(_ song: LibrarySong) -> Bool {
        song.cloudRef == nil && managedSongFolder(song) != nil
    }

    func watchFolderSongCount(folderID: UUID) -> Int {
        let fid = folderID.uuidString
        let groupID = "watch:\(fid)"
        return songs.filter { $0.linkedFolderID == fid || $0.sourceGroupId == groupID }.count
    }

    func associatedTakeCount(forSongIDs ids: Set<String>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let songRoots = songManagedDirectoryPrefixes(forSongIDs: ids)
        return takes.filter { take in
            guard take.parentTakeID == nil else { return false }
            if let sid = take.librarySongID, ids.contains(sid) { return true }
            let paths = [take.accompanimentPath, take.originalMixPath, take.mediaPath, take.lyricsPath].compactMap { $0 }
            return paths.contains { raw in
                let std = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
                return songRoots.contains { std.hasPrefix($0) }
            }
        }.count
    }

    private func songManagedDirectoryPrefixes(forSongIDs ids: Set<String>) -> [String] {
        var prefixes: [String] = []
        let dataRoot = StorageLocations.dataRoot.resolvingSymlinksInPath().standardizedFileURL
        for id in ids {
            let idHash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            let keyHash = SHA256.hash(data: Data("song:\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
            if let root = userLibraryRoot?.resolvingSymlinksInPath().standardizedFileURL {
                prefixes.append(root.appendingPathComponent("Songs/\(id)", isDirectory: true).path + "/")
                prefixes.append(root.appendingPathComponent("ExtractedAccompaniments/\(idHash)", isDirectory: true).path + "/")
                prefixes.append(root.appendingPathComponent("ManualLyrics/\(keyHash)", isDirectory: true).path + "/")
            }
            prefixes.append(dataRoot.appendingPathComponent("CustomLyrics/\(keyHash)", isDirectory: true).path + "/")
        }
        return prefixes
    }

    /// Copies any backing/original/MV/lyrics files still referenced by existing takes out of directories
    /// that are about to be deleted, into `Takes/.preserved/<songID>/`, and updates those takes' metadata.
    @discardableResult
    private func preserveTakeMediaBeforeSongRemoval(forSongIDs ids: Set<String>) -> Bool {
        ExternalTakeImporter.preserveTakeMedia(
            in: takesDirectory,
            dataRoot: StorageLocations.dataRoot,
            libRoot: userLibraryRoot,
            forSongIDs: ids
        )
    }

    /// Removes derived stems, custom/manual lyrics, pitch guides, and syllable guides belonging to a removed song.
    private func cleanupDerivedSongArtifacts(forSongID id: String) {
        let fm = FileManager.default
        let idHash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let idHash12 = String(idHash.prefix(12))
        let keyHash = SHA256.hash(data: Data("song:\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
        let dataRoot = StorageLocations.dataRoot
        if let root = userLibraryRoot {
            try? fm.removeItem(at: root.appendingPathComponent("ExtractedAccompaniments/\(idHash)", isDirectory: true))
            try? fm.removeItem(at: root.appendingPathComponent("ManualLyrics/\(keyHash)", isDirectory: true))
        }
        try? fm.removeItem(at: dataRoot.appendingPathComponent("CustomLyrics/\(keyHash)", isDirectory: true))
        let pitchDir = dataRoot.appendingPathComponent("PitchGuides", isDirectory: true)
        for suffix in ["_vocal.json", "_orig.json"] {
            try? fm.removeItem(at: pitchDir.appendingPathComponent("\(idHash12)\(suffix)"))
        }
        let syllableDir = dataRoot.appendingPathComponent("SyllableGuides", isDirectory: true)
        for base in [keyHash, idHash] {
            for suffix in ["_vocal.json", "_orig.json"] {
                try? fm.removeItem(at: syllableDir.appendingPathComponent("\(base)\(suffix)"))
            }
        }
    }

    /// Deletes any `Takes/.preserved/<songID>` directory that is no longer referenced by any remaining Take (runs off main thread).
    private func cleanupUnreferencedPreservedTakeMedia() {
        let dir = takesDirectory
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let preservedRoot = dir.appendingPathComponent(".preserved", isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(at: preservedRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
            let remaining = Take.loadAll(in: dir)
            var referencedPaths = Set<String>()
            for t in remaining {
                for raw in [t.accompanimentPath, t.originalMixPath, t.mediaPath, t.lyricsPath].compactMap({ $0 }) {
                    referencedPaths.insert(URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path)
                }
            }
            for sub in entries {
                let prefix = sub.resolvingSymlinksInPath().standardizedFileURL.path + "/"
                let stillUsed = referencedPaths.contains { $0.hasPrefix(prefix) }
                if !stillUsed {
                    try? fm.removeItem(at: sub)
                }
            }
        }
    }

    func removeLibrarySong(_ id: String, moveFiles: Bool) {
        removeLibrarySongs([id], explicitMoveFiles: moveFiles, recordBaiduIgnore: true)
    }

    @discardableResult
    private func removeLibrarySongs(
        _ ids: [String],
        explicitMoveFiles: Bool? = nil,
        recordBaiduIgnore: Bool = true
    ) -> Int {
        guard !busy, !loadingMedia, !ids.isEmpty else { return 0 }
        // If user deletes a song currently undergoing background separation, cancel separation cleanly first!
        if let sepId = separatingSongID, ids.contains(sepId) {
            cancelAccompanimentExtraction()
            clearProgressiveBackingState()
        }
        let targetSongs = ids.compactMap { id -> LibrarySong? in
            return songs.first(where: { $0.id == id })
        }
        guard !targetSongs.isEmpty else { return 0 }

        let targetIDSet = Set(targetSongs.map(\.id))
        if let dlID = cloudDownloadSongID, targetIDSet.contains(dlID) {
            cancelCloudDownload()
        }

        // Preserve any backing/original/MV/lyrics files still needed by existing Takes BEFORE deleting song files.
        let takesUpdated = preserveTakeMediaBeforeSongRemoval(forSongIDs: targetIDSet)

        var hiddenNext = hiddenSongIDs
        var hiddenChanged = false
        var baiduIgnoresByGroup: [String: [Int64]] = [:]
        var removedCount = 0
        var trashedLocalCount = 0
        var cloudRemovedCount = 0
        var linkedRemovedCount = 0
        var hiddenAddedCount = 0
        var firstError: Error?

        for song in targetSongs {
            let id = song.id
            do {
                if let cloud = song.cloudRef {
                    // Baidu cloud song (whether cloud-only or locally cached): NEVER move to system Trash, NEVER touch cloud file!
                    if let userLibraryRoot {
                        let cacheDir = userLibraryRoot.appendingPathComponent("Songs/\(id)", isDirectory: true)
                        try? FileManager.default.removeItem(at: cacheDir)
                        LibraryImporter.removeSongEntry(id: id, root: userLibraryRoot)
                    }
                    cleanupDerivedSongArtifacts(forSongID: id)
                    if hiddenNext.remove(id) != nil { hiddenChanged = true }
                    if recordBaiduIgnore, cloud.provider == "baidu_netdisk", let gid = song.sourceGroupId, !gid.isEmpty {
                        baiduIgnoresByGroup[gid, default: []].append(cloud.fsId)
                    }
                    cloudRemovedCount += 1
                    removedCount += 1
                } else if song.isLinkedReference == true || song.accompaniment.hasPrefix("/") {
                    // Zero-copy linked song: remove only KTake catalog entry and KTake's cache/derived files; never touch user's original!
                    if let userLibraryRoot {
                        let cacheDir = userLibraryRoot.appendingPathComponent("Songs/\(id)", isDirectory: true)
                        try? FileManager.default.removeItem(at: cacheDir)
                        LibraryImporter.removeSongEntry(id: id, root: userLibraryRoot)
                    }
                    cleanupDerivedSongArtifacts(forSongID: id)
                    if hiddenNext.remove(id) != nil { hiddenChanged = true }
                    linkedRemovedCount += 1
                    removedCount += 1
                } else if explicitMoveFiles ?? canTrashLibrarySong(song) {
                    guard let folder = managedSongFolder(song) else {
                        throw AppFailure(message: "曲目文件已变动。请刷新曲库后重试。")
                    }
                    _ = try moveToTrash(folder)
                    if let userLibraryRoot {
                        LibraryImporter.removeSongEntry(id: id, root: userLibraryRoot)
                    }
                    cleanupDerivedSongArtifacts(forSongID: id)
                    if hiddenNext.remove(id) != nil { hiddenChanged = true }
                    trashedLocalCount += 1
                    removedCount += 1
                } else {
                    if hiddenNext.insert(id).inserted { hiddenChanged = true }
                    hiddenAddedCount += 1
                    removedCount += 1
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }

        if hiddenChanged {
            try? saveHiddenSongs(hiddenNext)
        }
        if !baiduIgnoresByGroup.isEmpty {
            baiduNetdiskStore.ignoreTracks(baiduIgnoresByGroup)
        }
        singingQueue.removeAll { targetIDSet.contains($0) }
        if let sel = selectedSongID, targetIDSet.contains(sel) {
            selectedSongID = nil
            rebuildSong(videoURL: nil, accompanimentURL: nil)
            clearLyrics()
        }
        refreshLibrary()
        if takesUpdated {
            refreshTakes()
        }

        if let firstError {
            errorMessage = "部分曲目无法移出：\(firstError.localizedDescription)"
        } else if removedCount == 1 {
            if cloudRemovedCount == 1 {
                status = "已从 KTake 曲库移出云端条目（保留百度网盘原文件，同步时不再重复拉入）。"
            } else if linkedRemovedCount == 1 {
                status = "已从 KTake 曲库移出（保留硬盘原文件）。"
            } else if trashedLocalCount == 1 {
                status = "已将曲目副本移到废纸篓。"
            } else if hiddenAddedCount == 1 {
                status = "已隐藏曲目，可从曲库菜单恢复。"
            }
        } else if removedCount > 1 {
            status = "已批量移出 \(removedCount) 首曲目。"
        }
        return removedCount
    }

    func toggleFavoriteSong(_ id: String) {
        if favoriteSongIDs.contains(id) {
            favoriteSongIDs.remove(id)
        } else {
            favoriteSongIDs.insert(id)
        }
        QAEnvironment.defaults.set(Array(favoriteSongIDs), forKey: "ktake.favoriteSongs")
    }

    func enqueueSong(_ id: String, playNext: Bool = false) {
        guard songs.contains(where: { $0.id == id }) else { return }
        singingQueue.removeAll { $0 == id }
        if playNext {
            singingQueue.insert(id, at: 0)
        } else {
            singingQueue.append(id)
        }
        let title = songs.first(where: { $0.id == id })?.title ?? "歌曲"
        showToast(playNext ? "已将「\(title)」置顶为下一首" : "已加入待唱队列：「\(title)」", kind: .success, seconds: 2.2)
    }

    func removeFromQueue(at index: Int) {
        guard singingQueue.indices.contains(index) else { return }
        singingQueue.remove(at: index)
    }

    func clearQueue() {
        singingQueue.removeAll()
    }

    func playNextInQueue() {
        guard !busy, !loadingMedia else { return }
        while !singingQueue.isEmpty {
            let nextID = singingQueue.removeFirst()
            if songs.contains(where: { $0.id == nextID }) {
                selectSong(nextID)
                return
            }
        }
    }

    func enterAcapellaMode() {
        guard !busy, !loadingMedia, !isLiveCapturingStage else { return }
        if isPlaying { togglePlayback() }
        selectedSongID = nil
        rebuildSong(videoURL: nil, accompanimentURL: nil)
        clearLyrics()
        status = "已进入自由清唱模式 · 可直接点击录唱"
        showToast("已切换至自由清唱模式（未加载伴奏）", kind: .info, seconds: 2.5)
    }

    func swapLibrarySongTitleArtist(_ songID: String) {
        guard !busy, !loadingMedia, let root = userLibraryRoot else { return }
        do {
            let updated = try LibraryImporter.swapTitleAndArtist(songID: songID, root: root)
            refreshLibrary()
            showToast("已对调为「\(updated.artist) — \(updated.title)」", kind: .success, seconds: 2.5)
        } catch {
            showToast(error.localizedDescription, kind: .error, seconds: 3.0)
        }
    }

    func updateLibrarySongMetadata(songID: String, title: String, artist: String, album: String?, artworkData: Data?) {
        guard !busy, !loadingMedia, let root = userLibraryRoot else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            showToast("歌名不能为空", kind: .error, seconds: 2.5)
            return
        }
        if let updated = LibraryImporter.applyScrapedMetadata(
            songID: songID,
            title: cleanTitle,
            artist: cleanArtist.isEmpty ? "未知歌手" : cleanArtist,
            album: album?.trimmingCharacters(in: .whitespacesAndNewlines),
            artworkData: artworkData,
            root: root
        ) {
            refreshLibrary()
            showToast("已更新曲目信息：\(updated.displayName)", kind: .success, seconds: 2.5)
        } else {
            showToast("无法更新该曲目信息（内置曲目只读）", kind: .info, seconds: 2.8)
        }
    }

    func deleteExtractedAccompaniments(for songID: String) {
        guard !busy, !loadingMedia, separatingSongID != songID else { return }
        guard let map = extractedAccompaniments[songID], !map.isEmpty else { return }
        // Preserve any recorded Takes referencing these extracted backing/reference stems before deletion.
        let takesUpdated = preserveTakeMediaBeforeSongRemoval(forSongIDs: [songID])
        if isProgressiveBufferActive(for: songID) {
            clearProgressiveBackingState()
        }
        let fm = FileManager.default
        var removedCount = 0
        for (ver, url) in map where ver != .mvTrack {
            if (try? fm.removeItem(at: url)) != nil { removedCount += 1 }
            AccompanimentExtractor.removeAllReferenceVocals(for: url)
        }
        guard removedCount > 0 else {
            showToast("自带伴奏，无需删除", kind: .info, seconds: 2.2)
            return
        }
        if selectedSongID == songID, let song = songs.first(where: { $0.id == songID }) {
            let fallback: LibraryAudioVersion = map[.mvTrack] != nil ? .mvTrack : .original
            setLibraryAudioVersion(for: song, version: fallback)
        }
        refreshLibrary()
        if takesUpdated { refreshTakes() }
        showToast("已删除 \(removedCount) 条已提取伴奏轨，原曲音频不受影响", kind: .success, seconds: 2.8)
    }

    func batchRemoveLibrarySongs(_ ids: [String]) {
        let removed = removeLibrarySongs(ids, explicitMoveFiles: nil, recordBaiduIgnore: true)
        if removed > 0 {
            showToast("已批量移出 \(removed) 首曲目", kind: .success, seconds: 2.8)
        }
    }

    func unbindWatchFolder(_ folder: WatchedFolder, removeSongs: Bool) {
        watchFolderStore.removeFolder(id: folder.id)
        if removeSongs {
            let fid = folder.id.uuidString
            let groupID = "watch:\(fid)"
            let matchingIDs = songs.filter { $0.linkedFolderID == fid || $0.sourceGroupId == groupID }.map(\.id)
            let removed = removeLibrarySongs(matchingIDs, explicitMoveFiles: nil, recordBaiduIgnore: false)
            showToast("已取消监控「\(folder.name)」并移出 \(removed) 首曲目（原文件未删除）", kind: .info, seconds: 3.5)
        } else {
            showToast("已取消监控「\(folder.name)」（保留曲库中的曲目）", kind: .info, seconds: 3.0)
        }
    }

    @Published private(set) var batchExtractQueue: [String] = []
    private var batchExtractVersion: LibraryAudioVersion = .fastRoformer

    func enqueueBatchExtraction(songIDs: [String], version: LibraryAudioVersion = .fastRoformer) {
        guard !busy, !loadingMedia else { return }
        let eligible = songIDs.filter { id in
            guard let song = songs.first(where: { $0.id == id }),
                  !song.isCloudOnly,
                  song.isPreSeparatedAccompaniment != true,
                  extractedAccompaniments[id]?[.mvTrack] == nil,
                  extractedAccompaniments[id]?[version] == nil else { return false }
            return true
        }
        guard !eligible.isEmpty else {
            showToast("所选曲目均已有伴奏或暂未下载本地音频", kind: .info, seconds: 2.8)
            return
        }
        batchExtractVersion = version
        batchExtractQueue = eligible
        showToast("已加入批量提取队列（共 \(eligible.count) 首）", kind: .info, seconds: 2.8)
        startNextBatchExtractionIfNeeded()
    }

    func cancelBatchExtractionQueue() {
        batchExtractQueue.removeAll()
        if separatingSongID != nil { cancelAccompanimentExtraction() }
    }

    private func startNextBatchExtractionIfNeeded() {
        guard separatingSongID == nil, !batchExtractQueue.isEmpty else { return }
        let nextID = batchExtractQueue.removeFirst()
        guard let song = songs.first(where: { $0.id == nextID }) else {
            startNextBatchExtractionIfNeeded()
            return
        }
        extractAccompaniment(for: song, version: batchExtractVersion)
        // Monitor completion to advance queue
        Task { [weak self] in
            guard let self else { return }
            while self.separatingSongID == nextID {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if !self.batchExtractQueue.isEmpty {
                try? await Task.sleep(nanoseconds: 200_000_000)
                self.startNextBatchExtractionIfNeeded()
            }
        }
    }

    func artworkURL(for song: LibrarySong) -> URL? {
        if let cached = cachedArtworkURLs[song.id] { return cached }
        guard let rel = song.artwork, let library = songLibraries[song.id],
              let url = try? library.url(rel) else { return nil }
        cachedArtworkURLs[song.id] = url
        return url
    }

    func applyScrapedCandidate(_ candidate: ScrapedTrackCandidate, to song: LibrarySong, fillMissingOnly: Bool = false) async {
        guard let root = userLibraryRoot else { return }
        let artData: Data? = (song.artwork == nil || !fillMissingOnly)
            ? (candidate.artworkURL != nil ? await MusicMetadataScraper.shared.downloadArtwork(from: candidate.artworkURL!) : nil)
            : nil
        let newTitle: String? = fillMissingOnly ? nil : candidate.title
        let newArtist: String? = (!fillMissingOnly || AudioMetadataReader.isPlaceholderArtist(song.artist)) ? candidate.artist : nil
        let newAlbum: String? = (!fillMissingOnly || (song.album ?? "").isEmpty) ? candidate.album : nil

        if let updated = LibraryImporter.applyScrapedMetadata(
            songID: song.id,
            title: newTitle,
            artist: newArtist,
            album: newAlbum,
            artworkData: artData,
            root: root
        ) {
            refreshLibrary()
            if !fillMissingOnly {
                showToast("✦ 已更新为「\(updated.artist) — \(updated.title)」", kind: .success, seconds: 2.8)
            }
            // Synergy: if missing lyrics, use syncedLyrics directly from candidate (e.g. LRCLIB) before falling back to an extra search
            if updated.lyrics == nil {
                var matchedLrc = false
                if let directLrc = candidate.syncedLyrics, !directLrc.isEmpty {
                    let att = LyricAttachment(lrc: directLrc, sourceURL: "https://lrclib.net/api/search")
                    matchedLrc = LibraryImporter.attachMissingLyrics(att, to: updated.id, root: root) != nil
                }
                if !matchedLrc {
                    let qTitle = LyricMatcher.queryTitle(updated.title)
                    let qArtist = LyricMatcher.searchArtist(updated.artist)
                    let dur = updated.duration ?? candidate.durationSec
                    matchedLrc = await Task.detached(priority: .utility) {
                        let records = (try? await LyricSearchClient.shared.search(title: qTitle, artist: qArtist)) ?? []
                        guard let rec = LyricMatcher.best(records, title: qTitle, artist: qArtist, duration: dur),
                              let lrc = rec.timedLRC else { return false }
                        let att = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(rec.id)")
                        return LibraryImporter.attachMissingLyrics(att, to: updated.id, root: root) != nil
                    }.value
                }
                if matchedLrc {
                    refreshLibrary()
                    if selectedSongID == updated.id && lyrics.lines.isEmpty,
                       let rel = songs.first(where: { $0.id == updated.id })?.lyrics,
                       let lib = songLibraries[updated.id],
                       let lrcURL = try? lib.url(rel) {
                        loadLyrics(lrcURL)
                    }
                }
            }
        }
    }

    func cancelBatchScrape() {
        batchScrapeTask?.cancel()
        batchScrapeTask = nil
        batchScrapeStatus = nil
    }

    func batchScrapeIncompleteSongs(targetSongs: [LibrarySong]? = nil, userInitiated: Bool = true) {
        guard let root = userLibraryRoot else { return }
        if batchScrapeTask != nil {
            if userInitiated { showToast("正在后台批量刮削补全，请稍候…", kind: .info, seconds: 2.0) }
            return
        }
        let targets = (targetSongs ?? songs).filter { song in
            let needsArtist = AudioMetadataReader.isPlaceholderArtist(song.artist)
            let needsAlbum = (song.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let needsArt = song.artwork == nil
            let needsLrc = song.lyrics == nil
            return needsArtist || needsAlbum || needsArt || needsLrc
        }
        guard !targets.isEmpty else {
            if userInitiated { showToast("当前曲库元数据与歌词均已完整。", kind: .info, seconds: 2.5) }
            return
        }

        batchScrapeTask = Task { [weak self] in
            guard let self else { return }
            let total = targets.count
            var updatedCount = 0
            for (idx, song) in targets.enumerated() {
                if Task.isCancelled { break }
                self.batchScrapeStatus = "刮削 \(idx + 1)/\(total)（已补 \(updatedCount)）"
                var currentSong = song
                var touched = false

                // Step 0: Offline local artwork first (embedded tag or sibling cover.jpg, 0 network)
                if currentSong.artwork == nil,
                   let audioURL = self.songLibraries[song.id].flatMap({ try? $0.url(song.accompaniment) }),
                   let localArt = await Task.detached(priority: .utility, operation: { AudioMetadataReader.extractLocalArtwork(at: audioURL) }).value,
                   let u = LibraryImporter.applyScrapedMetadata(songID: song.id, artworkData: localArt, root: root) {
                    currentSong = u
                    touched = true
                }

                // Step 1: Online multi-source scrape (LRCLIB primary -> MusicBrainz secondary -> Apple iTunes low-freq backup)
                // Only hit online metadata APIs when artist, album, or lyrics are still missing (avoid hammering APIs purely for covers).
                let stillNeedsArtist = AudioMetadataReader.isPlaceholderArtist(currentSong.artist)
                let stillNeedsAlbum = (currentSong.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let stillNeedsLrc = currentSong.lyrics == nil
                let stillNeedsArt = currentSong.artwork == nil
                if (stillNeedsArtist || stillNeedsAlbum || stillNeedsLrc) && !Task.isCancelled {
                    if let match = await MusicMetadataScraper.shared.autoScrape(
                        title: currentSong.title,
                        artist: currentSong.artist,
                        durationSec: currentSong.duration,
                        allowITunesFallback: stillNeedsArtist || stillNeedsAlbum
                    ) {
                        let artData = stillNeedsArt ? (match.artworkURL != nil ? await MusicMetadataScraper.shared.downloadArtwork(from: match.artworkURL!) : nil) : nil
                        let shouldApplyMeta = (stillNeedsArtist && !match.artist.isEmpty)
                            || (stillNeedsAlbum && !match.album.isEmpty)
                            || artData != nil
                        if shouldApplyMeta,
                           let u = LibraryImporter.applyScrapedMetadata(
                            songID: currentSong.id,
                            title: nil,
                            artist: stillNeedsArtist ? match.artist : nil,
                            album: stillNeedsAlbum ? match.album : nil,
                            artworkData: artData,
                            root: root
                        ) {
                            currentSong = u
                            touched = true
                        }
                        if currentSong.lyrics == nil, let directLrc = match.syncedLyrics, !directLrc.isEmpty {
                            let att = LyricAttachment(lrc: directLrc, sourceURL: "https://lrclib.net/api/search")
                            if let u = LibraryImporter.attachMissingLyrics(att, to: currentSong.id, root: root) {
                                currentSong = u
                                touched = true
                            }
                        }
                    }
                }

                // Step 2: LRCLIB fallback for missing lyrics using calibrated metadata (when matched via MusicBrainz/iTunes)
                if currentSong.lyrics == nil && !Task.isCancelled {
                    let qTitle = LyricMatcher.queryTitle(currentSong.title)
                    let qArtist = LyricMatcher.searchArtist(currentSong.artist)
                    let dur = currentSong.duration ?? 0
                    let gotLrc = await Task.detached(priority: .utility) {
                        let records = (try? await LyricSearchClient.shared.search(title: qTitle, artist: qArtist)) ?? []
                        guard let rec = LyricMatcher.best(records, title: qTitle, artist: qArtist, duration: dur),
                              let lrc = rec.timedLRC else { return false }
                        let att = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(rec.id)")
                        return LibraryImporter.attachMissingLyrics(att, to: currentSong.id, root: root) != nil
                    }.value
                    if gotLrc { touched = true }
                }

                if touched {
                    updatedCount += 1
                    if updatedCount == 1 || updatedCount % 5 == 0 {
                        self.refreshLibraryAsync()
                    }
                    if self.selectedSongID == currentSong.id && self.lyrics.lines.isEmpty,
                       let rel = currentSong.lyrics,
                       let lib = self.songLibraries[currentSong.id],
                       let lrcURL = try? lib.url(rel) {
                        self.loadLyrics(lrcURL)
                    }
                }
            }
            if updatedCount > 0 {
                self.refreshLibraryAsync()
            }
            let cancelled = Task.isCancelled
            self.batchScrapeTask = nil
            self.batchScrapeStatus = nil
            if userInitiated && !cancelled {
                self.showToast(
                    updatedCount > 0 ? "✦ 智能刮削完成：已补全 \(updatedCount) / \(total) 首曲目信息/封面/歌词" : "智能刮削完成，暂未发现可安全补全的曲目",
                    kind: updatedCount > 0 ? .success : .info,
                    seconds: 3.5
                )
            }
        }
    }

    func cancelBatchLyricsFetch() {
        batchLyricsTask?.cancel()
        batchLyricsTask = nil
        batchLyricsStatus = nil
    }

    func batchAutoFetchMissingLyrics(targetSongs: [LibrarySong]? = nil, userInitiated: Bool = false) {
        guard let root = userLibraryRoot else { return }
        if batchLyricsTask != nil {
            if userInitiated { showToast("正在后台批量补齐歌词，请稍候…", kind: .info, seconds: 2.0) }
            return
        }
        let candidates = (targetSongs ?? songs).filter { song in
            guard song.lyrics == nil else { return false }
            let cleanTitle = LyricMatcher.queryTitle(song.title)
            guard cleanTitle.count >= 2 else { return false }
            let lower = cleanTitle.lowercased()
            let skipPrefixes = ["未命名", "系统捕获", "视频录屏", "导入视频", "screenrecord", "vid_", "pxl_", "img_"]
            return !skipPrefixes.contains { lower.hasPrefix($0) }
        }
        guard !candidates.isEmpty else {
            if userInitiated { showToast("当前曲库所有曲目均已有歌词。", kind: .info, seconds: 2.5) }
            return
        }

        batchLyricsTask = Task { [weak self] in
            guard let self else { return }
            let total = candidates.count
            var matched = 0
            for (idx, song) in candidates.enumerated() {
                if Task.isCancelled { break }
                self.batchLyricsStatus = "补齐歌词 \(idx + 1)/\(total)（已匹配 \(matched)）"
                let qTitle = LyricMatcher.queryTitle(song.title)
                let qArtist = LyricMatcher.searchArtist(song.artist)
                let duration = song.duration ?? 0
                let attached: Bool = await Task.detached(priority: .utility) {
                    let records = (try? await LyricSearchClient.shared.search(title: qTitle, artist: qArtist)) ?? []
                    guard let record = LyricMatcher.best(records, title: qTitle, artist: qArtist, duration: duration),
                          let lrc = record.timedLRC else { return false }
                    let attachment = LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(record.id)")
                    return LibraryImporter.attachMissingLyrics(attachment, to: song.id, root: root) != nil
                }.value
                if attached {
                    matched += 1
                    if matched == 1 || matched % 5 == 0 {
                        self.refreshLibraryAsync()
                    }
                }
            }
            if matched > 0 {
                self.refreshLibraryAsync()
            }
            let cancelled = Task.isCancelled
            self.batchLyricsTask = nil
            self.batchLyricsStatus = nil
            if userInitiated && !cancelled {
                self.showToast(
                    matched > 0 ? "歌词补齐完成：成功匹配 \(matched) / \(total) 首" : "歌词补齐完成，暂未找到更多精准匹配",
                    kind: matched > 0 ? .success : .info,
                    seconds: 3.5
                )
            }
        }
    }

    func restoreHiddenSongs() {
        guard !busy, !loadingMedia, !hiddenSongIDs.isEmpty else { return }
        do {
            try saveHiddenSongs([])
            refreshLibrary()
            status = "已恢复隐藏的曲目。"
        } catch { errorMessage = "无法恢复曲目：\(error.localizedDescription)" }
    }

    func hiddenSongsMetadata() -> [LibrarySong] {
        guard !hiddenSongIDs.isEmpty else { return [] }
        return cachedHiddenSongs
    }

    func unhideSong(_ id: String) {
        guard !busy, !loadingMedia, hiddenSongIDs.contains(id) else { return }
        do {
            try saveHiddenSongs(hiddenSongIDs.subtracting([id]))
            refreshLibrary()
            showToast("已恢复曲目", kind: .success, seconds: 2.2)
        } catch { errorMessage = "无法恢复曲目：\(error.localizedDescription)" }
    }

    struct StorageBreakdown: Equatable {
        var localSongsBytes: Int64 = 0
        var baiduCacheBytes: Int64 = 0
        var extractedStemsBytes: Int64 = 0
        var takesBytes: Int64 = 0
        var autoMixAndGuidesBytes: Int64 = 0
        var totalBytes: Int64 { localSongsBytes + baiduCacheBytes + extractedStemsBytes + takesBytes + autoMixAndGuidesBytes }
    }

    func computeStorageBreakdown() async -> StorageBreakdown {
        let dataRoot = StorageLocations.dataRoot
        let takesDir = takesDirectory
        let sepDir = dataRoot.appendingPathComponent("Separation", isDirectory: true)
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            func dirSize(_ url: URL) -> Int64 {
                guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
                var sum: Int64 = 0
                for case let f as URL in e {
                    let vals = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    if vals?.isRegularFile == true { sum += Int64(vals?.fileSize ?? 0) }
                }
                return sum
            }
            var b = StorageBreakdown()
            let songsDir = dataRoot.appendingPathComponent("SongLibrary/Songs", isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: songsDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                for item in items {
                    let sz = dirSize(item)
                    if item.lastPathComponent.hasPrefix("baidu-") { b.baiduCacheBytes += sz }
                    else { b.localSongsBytes += sz }
                }
            }
            b.extractedStemsBytes = dirSize(sepDir)
            if let tItems = try? fm.contentsOfDirectory(at: takesDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                for f in tItems {
                    let sz = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if f.lastPathComponent.hasPrefix(".automix-") {
                        b.autoMixAndGuidesBytes += sz
                    } else {
                        b.takesBytes += sz
                    }
                }
            }
            b.autoMixAndGuidesBytes += dirSize(dataRoot.appendingPathComponent("PitchGuides", isDirectory: true))
            b.autoMixAndGuidesBytes += dirSize(dataRoot.appendingPathComponent("SyllableGuides", isDirectory: true))
            return b
        }.value
    }

    func evictBaiduLocalCache() {
        guard !busy, !loadingMedia, let root = userLibraryRoot else { return }
        if let sid = selectedSongID, songs.first(where: { $0.id == sid })?.cloudRef?.provider == "baidu_netdisk" {
            selectedSongID = nil
            rebuildSong(videoURL: nil, accompanimentURL: nil)
            clearLyrics()
        }
        Task { [weak self] in
            let res = await Task.detached(priority: .utility) {
                LibraryImporter.evictBaiduLocalCache(root: root)
            }.value
            guard let self else { return }
            self.refreshLibraryAsync()
            if res.evictedCount > 0 {
                let mb = String(format: "%.1f MB", Double(res.freedBytes) / 1_048_576.0)
                self.showToast("已释放 \(res.evictedCount) 首百度网盘本地缓存（共 \(mb)），云端列表已保留", kind: .success, seconds: 3.5)
            } else {
                self.showToast("当前没有可释放的百度网盘本地缓存", kind: .info, seconds: 2.5)
            }
        }
    }

    func clearAutoMixAndGuideCaches() {
        guard !busy else { return }
        let takesDir = takesDirectory
        let dataRoot = StorageLocations.dataRoot
        Task { [weak self] in
            let freed: Int64 = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                var sum: Int64 = 0
                if let items = try? fm.contentsOfDirectory(at: takesDir, includingPropertiesForKeys: [.fileSizeKey]) {
                    for f in items where f.lastPathComponent.hasPrefix(".automix-") {
                        sum += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                        try? fm.removeItem(at: f)
                    }
                }
                for folderName in ["PitchGuides", "SyllableGuides"] {
                    let dir = dataRoot.appendingPathComponent(folderName, isDirectory: true)
                    if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                        for f in items {
                            sum += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                            try? fm.removeItem(at: f)
                        }
                    }
                }
                return sum
            }.value
            guard let self else { return }
            let mb = String(format: "%.1f MB", Double(freed) / 1_048_576.0)
            self.showToast(freed > 0 ? "已清理自动混音与音高引导缓存（共释放 \(mb)）" : "缓存目录已经很干净", kind: .success, seconds: 3.0)
        }
    }

    func revealLibrarySong(_ song: LibrarySong) {
        let url = extractedAccompaniments[song.id]?[libraryAudioVersion(for: song.id)] ?? availableLibraryAudio(for: song)
        guard let url else {
            errorMessage = "找不到曲目的本地音频文件。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func availableLibraryAudio(for song: LibrarySong) -> URL? {
        guard let library = songLibraries[song.id] else { return nil }
        return LibraryImporter.audioFileURL(for: song, in: library).map { AudioContainerSniffer.openableURL(for: $0) }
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
        if song.isCloudOnly {
            downloadAndOpenCloudSong(song)
            return
        }
        invalidateCloudAutoOpen()
        if isStreamingMV && streamingMVSongID != id {
            clearStreamingMV()
        }
        // Switching to a different song cancels unfinished live extraction on the previous song so GPU/RAM
        // aren't wasted (any take recorded earlier already owns an independent .take-live-<id>.wav snapshot).
        if isLiveStreamingBacking, let liveId = liveStreamingSongID, liveId != id {
            cancelAccompanimentExtraction()
            clearProgressiveBackingState()
        }
        cancelAudioVersionSwitch()
        let version = audioVersion ?? preferredAudioVersion(for: id)
        let saved = practice.songs["song:\(id)"]
        let effectiveVersion: LibraryAudioVersion
        let initialBlend: Float
        if audioVersion == nil, version == .original, let backingVer = preferredExtractedVersion(for: id) {
            effectiveVersion = backingVer
            initialBlend = saved?.vocalBlend ?? 1.0
        } else if version != .original {
            effectiveVersion = version
            initialBlend = (audioVersion != nil) ? 0.0 : (saved?.vocalBlend ?? 0.0)
        } else {
            effectiveVersion = .original
            initialBlend = 1.0
        }
        stageVocalBlend = max(0, min(1, initialBlend))
        if let audio = extractedAccompaniments[id]?[effectiveVersion] ?? availableLibraryAudio(for: song) {
            openLibrarySong(song, in: library, audio: audio)
            return
        }
        errorMessage = "找不到曲目的伴奏文件。"
    }

    // MARK: - Baidu Netdisk Cloud Folder Sync & On-Demand Caching

    private func invalidateCloudAutoOpen() {
        cloudDownloadAutoOpenSongID = nil
    }

    func cancelCloudDownload() {
        cloudDownloadTask?.cancel()
        cloudDownloadTask = nil
        cloudDownloadSongID = nil
        cloudDownloadAutoOpenSongID = nil
        cloudDownloadProgress = 0
    }

    func downloadAndOpenCloudSong(_ song: LibrarySong) {
        guard let ref = song.cloudRef, ref.provider == "baidu_netdisk", let root = userLibraryRoot else {
            errorMessage = "缺少云端曲目引用信息。"
            return
        }
        guard !busy, !loadingMedia else { return }
        if cloudDownloadSongID == song.id {
            cloudDownloadAutoOpenSongID = song.id
            return
        }
        cloudDownloadTask?.cancel()
        cloudDownloadSongID = song.id
        cloudDownloadAutoOpenSongID = song.id
        cloudDownloadProgress = 0.02
        status = "☁️ 正在从百度网盘按需缓存「\(song.title)」…"
        showToast("☁️ 正在按需缓存「\(song.title)」，下载完立即开唱…", kind: .info, seconds: 3.5)

        cloudDownloadTask = Task { [weak self] in
            guard let self else { return }
            let ext = (ref.fileName as NSString).pathExtension.lowercased()
            let tmpFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("ktake-bd-\(UUID().uuidString).\(ext.isEmpty ? "mp3" : ext)")
            defer {
                try? FileManager.default.removeItem(at: tmpFile)
                if self.cloudDownloadSongID == song.id {
                    self.cloudDownloadSongID = nil
                    self.cloudDownloadProgress = 0
                    self.cloudDownloadTask = nil
                }
                if self.cloudDownloadAutoOpenSongID == song.id {
                    self.cloudDownloadAutoOpenSongID = nil
                }
            }
            do {
                let token = try await self.baiduNetdiskStore.validAccessToken()
                try await BaiduNetdiskClient.shared.downloadFile(
                    fsId: ref.fsId,
                    accessToken: token,
                    to: tmpFile,
                    expectedSize: ref.fileSize,
                    onProgress: { [weak self] p in
                        Task { @MainActor in
                            guard let self, self.cloudDownloadSongID == song.id else { return }
                            self.cloudDownloadProgress = p
                        }
                    }
                )
                try Task.checkCancellation()
                var lrcText: String? = nil
                if song.lyrics == nil, let lrcFs = ref.lrcFsId {
                    lrcText = await BaiduNetdiskClient.shared.downloadText(fsId: lrcFs, accessToken: token)
                }
                let updated = try await LibraryImporter.materializeCloudSong(
                    songID: song.id,
                    downloadedFile: tmpFile,
                    isVideo: ref.isVideo == true,
                    lrcText: lrcText,
                    root: root
                )
                self.refreshLibrary()
                let shouldAutoOpen = (self.cloudDownloadAutoOpenSongID == song.id)
                    && !self.isStageActivelyBusy
                    && !self.loadingMedia
                if shouldAutoOpen,
                   let lib = self.songLibraries[updated.id],
                   let audio = self.availableLibraryAudio(for: updated) {
                    self.cloudDownloadAutoOpenSongID = nil
                    self.openLibrarySong(updated, in: lib, audio: audio)
                    self.status = "☁️ 「\(updated.title)」已缓存至本机，随时离线开唱。"
                    self.showToast("☁️ 「\(updated.title)」缓存完成，已加载到舞台！", kind: .success, seconds: 3.0)
                } else {
                    let msg = self.isStageActivelyBusy
                        ? "☁️ 「\(updated.title)」已缓存至曲库，当前播放/录唱不受影响"
                        : "☁️ 「\(updated.title)」已缓存至曲库，切歌时可直接播放"
                    self.showToast(msg, kind: .success, seconds: 3.0)
                }
                self.batchScrapeIncompleteSongs(targetSongs: [updated], userInitiated: false)
            } catch is CancellationError {
                self.status = "已取消百度网盘下载。"
            } catch {
                self.errorMessage = "百度网盘下载失败：\(error.localizedDescription)"
                self.showToast("下载失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
            }
        }
    }

    func syncBaiduBoundFolder(_ folder: BaiduBoundFolder, silent: Bool = false) {
        guard let root = userLibraryRoot else { return }
        guard !baiduNetdiskStore.isSyncing else { return }
        baiduNetdiskStore.setSyncing(true)
        Task { [weak self] in
            guard let self else { return }
            defer { self.baiduNetdiskStore.setSyncing(false) }
            do {
                let token = try await self.baiduNetdiskStore.validAccessToken()
                let candidates = try await BaiduNetdiskClient.shared.listAllMediaCandidates(
                    in: folder.path,
                    recursive: folder.includeSubfolders,
                    accessToken: token
                )
                let ignored = Set(self.baiduNetdiskStore.boundFolders.first(where: { $0.id == folder.id })?.ignoredFsIds ?? folder.ignoredFsIds)
                let visibleCandidates = ignored.isEmpty ? candidates : candidates.filter { !ignored.contains($0.fsId) }
                let res = try LibraryImporter.registerBaiduCloudSongs(visibleCandidates, boundFolder: folder, root: root)
                self.baiduNetdiskStore.recordSync(folderID: folder.id, count: res.totalInFolder)
                self.refreshLibrary()
                if !res.added.isEmpty {
                    if let first = res.added.first { self.didImportAccompaniment.send(first.id) }
                    self.showToast("☁️ 百度网盘「\(folder.displayName)」入库 \(res.added.count) 首新曲目（共 \(res.totalInFolder) 首）", kind: .success, seconds: 4.5)
                    self.batchScrapeIncompleteSongs(targetSongs: res.added, userInitiated: false)
                } else if !silent {
                    self.showToast("☁️ 百度网盘「\(folder.displayName)」已是最新（共 \(res.totalInFolder) 首）", kind: .info, seconds: 3.0)
                }
            } catch {
                if !silent {
                    self.errorMessage = error.localizedDescription
                    self.showToast("百度网盘同步失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
                }
            }
        }
    }

    func syncAllBaiduBoundFolders(silent: Bool = true) {
        guard let root = userLibraryRoot, baiduNetdiskStore.isSignedIn, !baiduNetdiskStore.boundFolders.isEmpty else { return }
        guard !baiduNetdiskStore.isSyncing else { return }
        let folders = baiduNetdiskStore.boundFolders
        baiduNetdiskStore.setSyncing(true)
        Task { [weak self] in
            guard let self else { return }
            defer { self.baiduNetdiskStore.setSyncing(false) }
            var totalAdded: [LibrarySong] = []
            do {
                let token = try await self.baiduNetdiskStore.validAccessToken()
                for folder in folders {
                    let candidates = try await BaiduNetdiskClient.shared.listAllMediaCandidates(
                        in: folder.path,
                        recursive: folder.includeSubfolders,
                        accessToken: token
                    )
                    let ignored = Set(self.baiduNetdiskStore.boundFolders.first(where: { $0.id == folder.id })?.ignoredFsIds ?? folder.ignoredFsIds)
                    let visibleCandidates = ignored.isEmpty ? candidates : candidates.filter { !ignored.contains($0.fsId) }
                    let res = try LibraryImporter.registerBaiduCloudSongs(visibleCandidates, boundFolder: folder, root: root)
                    self.baiduNetdiskStore.recordSync(folderID: folder.id, count: res.totalInFolder)
                    totalAdded.append(contentsOf: res.added)
                }
                self.refreshLibrary()
                if !totalAdded.isEmpty {
                    self.showToast("☁️ 百度网盘增量同步入库 \(totalAdded.count) 首新曲目", kind: .success, seconds: 4.0)
                    self.batchScrapeIncompleteSongs(targetSongs: totalAdded, userInitiated: false)
                } else if !silent {
                    self.showToast("☁️ 全部百度网盘目录均已是最新", kind: .info, seconds: 3.0)
                }
            } catch {
                if !silent {
                    self.showToast("百度网盘同步失败：\(error.localizedDescription)", kind: .error, seconds: 4.5)
                }
            }
        }
    }

    func restoreIgnoredBaiduTracks(for folder: BaiduBoundFolder) {
        let count = baiduNetdiskStore.restoreIgnoredTracks(folderID: folder.id)
        guard count > 0, let refreshed = baiduNetdiskStore.boundFolders.first(where: { $0.id == folder.id }) else { return }
        showToast("已恢复 \(count) 首忽略曲目，正在重新同步…", kind: .info, seconds: 2.5)
        syncBaiduBoundFolder(refreshed, silent: false)
    }

    func unbindBaiduFolder(_ folder: BaiduBoundFolder) {
        let targetGroupID = "baidu:\(folder.id)"
        let folderSongs = songs.filter { $0.sourceGroupId == targetGroupID }
        let folderSongIDs = Set(folderSongs.map(\.id))
        if let dlID = cloudDownloadSongID, folderSongIDs.contains(dlID) {
            cancelCloudDownload()
        }
        if let sepID = separatingSongID, folderSongIDs.contains(sepID) {
            cancelAccompanimentExtraction()
        }
        let removingSelected = selectedSongID.map { folderSongIDs.contains($0) } ?? false
        let takesUpdated = preserveTakeMediaBeforeSongRemoval(forSongIDs: folderSongIDs)
        baiduNetdiskStore.removeBoundFolder(id: folder.id)
        if let root = userLibraryRoot {
            LibraryImporter.removeCloudFolderSongs(groupId: targetGroupID, root: root)
            for id in folderSongIDs {
                cleanupDerivedSongArtifacts(forSongID: id)
            }
            singingQueue.removeAll { folderSongIDs.contains($0) }
            if removingSelected {
                selectedSongID = nil
                rebuildSong(videoURL: nil, accompanimentURL: nil)
                clearLyrics()
            }
            refreshLibrary()
            if takesUpdated { refreshTakes() }
        }
        showToast("已取消绑定百度网盘文件夹「\(folder.displayName)」（云端原文件不受影响）", kind: .info, seconds: 3.0)
    }

    private func openLibrarySong(_ song: LibrarySong, in library: SongLibrary, audio: URL, importedFrom file: URL? = nil) {
        let rawVideo = song.video.flatMap { try? library.url($0) } ?? (file == nil ? nil : mediaURL)
        let compatVideo = song.mvCompatVideo.flatMap { try? library.url($0) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let video = compatVideo ?? rawVideo
        let manualLyric = savedSearchLyricsURL(key: "song:\(song.id)")
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let lyric = manualLyric ?? song.lyrics.flatMap { try? library.url($0) }
        let previousKey = file.flatMap { practiceKey(songID: nil, videoURL: nil, accompanimentURL: $0) }
        changePracticeSong(to: song.id, videoURL: video, accompanimentURL: audio, defaultLyrics: lyric,
                           keepUnassignedLyrics: file != nil && accompanimentURL == nil, fallbackPracticeKey: previousKey)
        if let rawVideo, (song.mvProbeDone != true || (!KtvMvService.nativeAVFoundationExtensions.contains(rawVideo.pathExtension.lowercased()) && compatVideo == nil)) {
            prepareMvIfNeeded(for: song, rawVideoURL: rawVideo)
        }
    }

    private func prepareMvIfNeeded(for song: LibrarySong, rawVideoURL: URL) {
        guard let root = userLibraryRoot else { return }
        let songID = song.id
        let hasExistingMvTrack = extractedAccompaniments[songID]?[.mvTrack] != nil
        let isNonNative = !KtvMvService.nativeAVFoundationExtensions.contains(rawVideoURL.pathExtension.lowercased())
        let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        Task { [weak self] in
            guard let self else { return }
            do {
                let prep = try await KtvMvService.prepareKtvMv(
                    fileURL: rawVideoURL,
                    songFolder: folder,
                    hasExistingAccompaniment: !isNonNative && !song.accompaniment.isEmpty,
                    hasExistingMvTrack: hasExistingMvTrack,
                    onStatus: { [weak self] msg in
                        Task { @MainActor in self?.showToast("🎬 \(msg)", kind: .info, seconds: 2.5) }
                    }
                )
                guard prep.probed else { return }
                var compatRel: String? = nil
                if let compat = prep.mvCompatURL {
                    compatRel = "Songs/\(songID)/\(compat.lastPathComponent)"
                }
                var origRel: String? = nil
                if let orig = prep.extractedOrigURL, (isNonNative || song.isLinkedReference == true) {
                    origRel = "Songs/\(songID)/\(orig.lastPathComponent)"
                }
                _ = try? LibraryImporter.updateSongMvPrepared(
                    songID: songID,
                    mvCompatRel: compatRel,
                    accompanimentRel: origRel,
                    mvAudioMeta: prep.mvAudioMeta,
                    mvProbeDone: true,
                    root: root
                )
                await MainActor.run {
                    self.refreshLibrary()
                    if let updated = self.songs.first(where: { $0.id == songID }), self.selectedSongID == songID {
                        if prep.extractedBackingURL != nil {
                            let kindHint = prep.mvAudioMeta?.kind == "lr_split" ? "左右声道原伴唱" : "内置双音轨（原唱 + 伴奏）"
                            self.showToast("💿 已自动识别「\(updated.title)」MV \(kindHint)，无需 AI 提取，拖动原伴唱滑块即可秒切！", kind: .success, seconds: 5.0)
                            if !self.busy {
                                self.setLibraryAudioVersion(for: updated, version: .mvTrack)
                            }
                        } else if prep.mvCompatURL != nil, !self.busy, let lib = self.songLibraries[songID],
                                  let audioURL = self.availableLibraryAudio(for: updated) {
                            self.openLibrarySong(updated, in: lib, audio: audioURL)
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    if isNonNative {
                        self.showToast("MV 转换失败：\(error.localizedDescription)", kind: .error, seconds: 4.5)
                    }
                }
            }
        }
    }

    func swapMvTracks(for song: LibrarySong) {
        guard !busy, !loadingMedia, let root = userLibraryRoot,
              let library = songLibraries[song.id],
              let curOrigURL = try? library.url(song.accompaniment),
              let curBackURL = extractedAccompaniments[song.id]?[.mvTrack] else { return }
        let fm = FileManager.default
        let songFolder = root.appendingPathComponent("Songs/\(song.id)", isDirectory: true)
        do {
            try fm.createDirectory(at: songFolder, withIntermediateDirectories: true)
            let origExt = curOrigURL.pathExtension.isEmpty ? "m4a" : curOrigURL.pathExtension
            let backExt = curBackURL.pathExtension.isEmpty ? "m4a" : curBackURL.pathExtension
            let tmpOrig = songFolder.appendingPathComponent(".swap-orig-\(UUID().uuidString).\(origExt)")
            let tmpBack = songFolder.appendingPathComponent(".swap-back-\(UUID().uuidString).\(backExt)")
            try fm.copyItem(at: curOrigURL, to: tmpOrig)
            try fm.copyItem(at: curBackURL, to: tmpBack)

            let newOrigRel = "Songs/\(song.id)/MV-Swapped-Orig-\(UUID().uuidString.prefix(6)).\(backExt)"
            let newOrigURL = root.appendingPathComponent(newOrigRel)
            try fm.moveItem(at: tmpBack, to: newOrigURL)

            guard let newBackURL = extractedDestination(for: song, version: .mvTrack, fileExtension: origExt) else { return }
            for staleExt in ["m4a", "flac", "wav"] {
                if let u = extractedDestination(for: song, version: .mvTrack, fileExtension: staleExt),
                   fm.fileExists(atPath: u.path) {
                    try? fm.removeItem(at: u)
                }
            }
            try fm.createDirectory(at: newBackURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: tmpOrig, to: newBackURL)

            var nextMeta = song.mvAudioMeta ?? KtvMvAudioMeta(kind: "multitrack", swapped: false)
            nextMeta.swapped.toggle()
            if let o = nextMeta.originalStreamIdx, let b = nextMeta.backingStreamIdx {
                nextMeta.originalStreamIdx = b
                nextMeta.backingStreamIdx = o
            }
            if let o = nextMeta.originalChannel, let b = nextMeta.backingChannel {
                nextMeta.originalChannel = b
                nextMeta.backingChannel = o
            }
            _ = try LibraryImporter.updateSongMvPrepared(
                songID: song.id,
                accompanimentRel: newOrigRel,
                mvAudioMeta: nextMeta,
                mvProbeDone: true,
                root: root
            )
            refreshLibrary()
            if let updated = songs.first(where: { $0.id == song.id }) {
                setLibraryAudioVersion(for: updated, version: .mvTrack)
            }
            showToast("⇄ 已互换 MV 原唱与伴奏音轨", kind: .success, seconds: 3.0)
        } catch {
            showToast("互换音轨失败：\(error.localizedDescription)", kind: .error, seconds: 4.0)
        }
    }

    func splitMvLRChannels(for song: LibrarySong) {
        guard !busy, !loadingMedia, let root = userLibraryRoot,
              let library = songLibraries[song.id] else { return }
        let sourceURL = (song.video.flatMap { try? library.url($0) }) ?? (try? library.url(song.accompaniment))
        guard let sourceURL, FileManager.default.fileExists(atPath: sourceURL.path) else {
            showToast("找不到可拆分的音频或 MV 文件", kind: .error, seconds: 3.0)
            return
        }
        let songID = song.id
        let songFolder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        guard let backBase = extractedDestination(for: song, version: .mvTrack, fileExtension: "m4a")?.deletingPathExtension() else { return }
        showToast("◧ 正在拆分左右声道原唱与伴奏…", kind: .info, seconds: 3.0)
        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await KtvMvService.splitMediaLRChannels(
                    fileURL: sourceURL,
                    songFolder: songFolder,
                    backingDestinationBase: backBase
                )
                let origRel = "Songs/\(songID)/\(res.origURL.lastPathComponent)"
                _ = try LibraryImporter.updateSongMvPrepared(
                    songID: songID,
                    accompanimentRel: origRel,
                    mvAudioMeta: res.meta,
                    mvProbeDone: true,
                    root: root
                )
                await MainActor.run {
                    self.refreshLibrary()
                    if let updated = self.songs.first(where: { $0.id == songID }) {
                        self.setLibraryAudioVersion(for: updated, version: .mvTrack)
                    }
                    self.showToast("◧ 已按左右声道拆出原唱与伴奏（若反序可点「互换 MV 原唱 / 伴奏」）", kind: .success, seconds: 4.5)
                }
            } catch {
                await MainActor.run {
                    self.showToast("左右声道拆分失败：\(error.localizedDescription)", kind: .error, seconds: 4.5)
                }
            }
        }
    }

    private func extractedDestination(for song: LibrarySong, version: LibraryAudioVersion, fileExtension: String = "wav") -> URL? {
        guard let userLibraryRoot else { return nil }
        let ext = ["m4a", "flac", "wav"].contains(fileExtension.lowercased()) ? fileExtension.lowercased() : "wav"
        let stems: (managed: String, separate: String)
        switch version {
        case .original: return nil
        case .mvTrack: stems = ("KTake MV Track", "mv-track")
        case .hqKaraoke: stems = ("KTake HQ Karaoke", "hq-karaoke")
        case .hqInst: stems = ("KTake HQ Instrumental", "hq-instrumental")
        case .fastRoformer: stems = ("KTake Fast Instrumental", "fast-instrumental")
        case .mvsepKaraoke: stems = ("KTake MVSEP Karaoke", "mvsep-karaoke")
        case .mvsepInst: stems = ("KTake MVSEP Instrumental", "mvsep-instrumental")
        }
        if let folder = managedSongFolder(song) {
            return folder.appendingPathComponent("\(stems.managed).\(ext)")
        }
        // Bundled songs live in the signed app and use separate writable storage.
        let key = SHA256.hash(data: Data(song.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return userLibraryRoot.appendingPathComponent("ExtractedAccompaniments", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
            .appendingPathComponent("\(stems.separate).\(ext)")
    }

    private func existingExtractedURL(for song: LibrarySong, version: LibraryAudioVersion) -> URL? {
        for ext in ["m4a", "flac", "wav"] {
            guard let candidate = extractedDestination(for: song, version: version, fileExtension: ext),
                  let info = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) > 44 else { continue }
            return candidate
        }
        return nil
    }

    private func pruneUnreferencedFastStem(for songID: String) {
        guard let fastURL = extractedAccompaniments[songID]?[.fastRoformer] else { return }
        let stdFast = fastURL.resolvingSymlinksInPath().standardizedFileURL.path
        let allTakes = Take.loadAll(in: takesDirectory)
        let inUse = allTakes.contains { take in
            guard let p = take.accompanimentPath else { return false }
            return Take.recordedMediaURL(p).resolvingSymlinksInPath().standardizedFileURL.path == stdFast
        }
        guard !inUse else { return }
        try? FileManager.default.removeItem(at: fastURL)
        AccompanimentExtractor.removeAllReferenceVocals(for: fastURL)
        extractedAccompaniments[songID]?.removeValue(forKey: .fastRoformer)
    }

    private func preferredAudioVersion(for id: String) -> LibraryAudioVersion {
        let saved = practice.songs["song:\(id)"]
        let versions = extractedAccompaniments[id]
        if let version = saved?.audioVersion {
            if version == .original || versions?[version] != nil { return version }
        } else if saved?.usesExtractedAccompaniment == false { return .original }
        return LibraryAudioVersion.extracted.first { versions?[$0] != nil } ?? .original
    }

    private func isProgressiveBufferActive(for id: String) -> Bool {
        guard liveStreamingSongID == id,
              let buf = activeProgressiveBuffer,
              livePitchTap?.isUsingProgressiveBuffer(buf) == true else { return false }
        return true
    }

    private func clearProgressiveBackingState() {
        activeProgressiveBuffer?.muteOriginalFallbackWhenUnready = false
        activeProgressiveBuffer?.cancel()
        livePitchTap?.setProgressiveBacking(nil)
        activeProgressiveBuffer = nil
        isLiveStreamingBacking = false
        liveStreamingSongID = nil
        liveStreamingVersion = nil
        liveStreamingPreferOriginal = false
        isLiveBackingBuffering = false
        isLiveBackingGateOpen = false
        liveBackingBufferedFraction = nil
    }

    private nonisolated static func sweepOrphanedTempFiles(takesDir: URL) {
        let fm = FileManager.default
        let now = Date()
        for dir in [takesDir, fm.temporaryDirectory] {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            ) else { continue }
            for url in items {
                let name = url.lastPathComponent
                let isOrphan = name.hasPrefix(".tmp-") || name.hasPrefix(".ktake-rw-") || name.hasSuffix(".live.part")
                guard isOrphan else { continue }
                if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   now.timeIntervalSince(mtime) < 15.0 {
                    continue
                }
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Scans `takesDir` for orphaned `.seg-<sessionUUID>-<index>.wav` files left behind by a crash/force-quit,
    /// composites valid vocal audio (>= 0.5s) into a recovered Take, and deletes stale segment files.
    private nonisolated static func recoverOrphanedRecordingSegments(takesDir: URL) -> [Take] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: takesDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: []
        ) else { return [] }
        let now = Date()
        var grouped: [String: [URL]] = [:]
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix(".seg-"), name.hasSuffix(".wav") else { continue }
            if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(mtime) < 8.0 {
                continue
            }
            // Format: .seg-<sessionID>-<idx>.wav
            let stem = String(name.dropFirst(5).dropLast(4))
            guard let dash = stem.lastIndex(of: "-") else {
                try? fm.removeItem(at: url)
                continue
            }
            let sessId = String(stem[..<dash])
            grouped[sessId, default: []].append(url)
        }
        var recovered: [Take] = []
        for (_, urls) in grouped {
            let sorted = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
            var segments: [RecordedSegmentFile] = []
            var cursor: Double = 0
            for url in sorted {
                if let file = try? AVAudioFile(forReading: url) {
                    let sr = max(8_000, file.processingFormat.sampleRate)
                    let dur = Double(file.length) / sr
                    if dur >= 0.15 {
                        segments.append(RecordedSegmentFile(url: url, startSongSec: cursor, durationSec: dur, sampleRate: sr))
                        cursor += dur
                    }
                }
            }
            if !segments.isEmpty {
                let takeId = UUID()
                let formatter = DateFormatter()
                formatter.dateFormat = "MMdd-HHmm"
                let stamp = formatter.string(from: Date())
                var take = Take(
                    id: takeId,
                    createdAt: Date(),
                    filename: "\(takeId.uuidString).wav",
                    songName: "中断录唱恢复 \(stamp)",
                    mediaPath: nil,
                    videoStartSeconds: 0,
                    duration: cursor,
                    sampleRate: segments[0].sampleRate,
                    interrupted: true,
                    issue: "上次录唱意外中断，已自动恢复"
                )
                let destURL = take.url(in: takesDir)
                if let composed = try? RecordingSegmentCompositor.composite(segments: segments, to: destURL),
                   composed.durationSec >= 0.5 {
                    take.duration = composed.durationSec
                    take.captureSongSeconds = composed.captureSongSec
                    if (try? take.save(in: takesDir)) != nil {
                        recovered.append(take)
                    } else {
                        try? fm.removeItem(at: destURL)
                    }
                } else {
                    try? fm.removeItem(at: destURL)
                }
            }
            for url in sorted {
                try? fm.removeItem(at: url)
            }
        }
        return recovered
    }

    func libraryAudioVersion(for id: String) -> LibraryAudioVersion {
        if selectedSongID == id {
            if isProgressiveBufferActive(for: id) {
                return liveStreamingPreferOriginal ? .original : (liveStreamingVersion ?? .fastRoformer)
            }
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
        if libraryAudioVersion(for: song.id) == version {
            if version != .original && stageVocalBlend > 0.01 {
                stageVocalBlend = 0.0
                livePitchTap?.setVocalBlend(0.0)
                if !busy { savePracticeSettings() }
            }
            return
        }

        if isProgressiveBufferActive(for: song.id), let buf = activeProgressiveBuffer {
            let liveVersion = liveStreamingVersion ?? .fastRoformer
            if version == .original {
                buf.vocalBlend = 1.0
                liveStreamingPreferOriginal = true
                stageVocalBlend = 1.0
                savePracticeSettings()
                return
            } else if version == liveVersion {
                buf.vocalBlend = 0.0
                liveStreamingPreferOriginal = false
                stageVocalBlend = 0.0
                savePracticeSettings()
                return
            } else {
                // Switching to a different extracted version (e.g. hqKaraoke/hqInst): detach progressive buffer.
                clearProgressiveBackingState()
            }
        }

        if version == .original {
            stageVocalBlend = 1.0
        } else if stageVocalBlend >= 0.99 {
            stageVocalBlend = 0.0
        }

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
                guard let audio = target else {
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
        if extractedAccompaniments[song.id]?[.mvTrack] != nil {
            showToast("自带伴奏，无需提取", kind: .info, seconds: 2.2)
            return
        }
        if let mvsepModel = version.mvsepModel {
            extractWithMvsep(for: song, version: version, mvsepModel: mvsepModel)
            return
        }
        // All 3 local models run adaptive-prebuffer progressive streaming ("边播边提取"):
        // fast devices start instantly at Chunk 1, while slower devices pre-buffer just enough
        // contiguous chunks so playback rolls smoothly without mid-song stalls.
        startLiveVocalRemoval(for: song, version: version)
    }

    private func incrementMvsepTodayUsage() {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: Date())
        let prevDate = QAEnvironment.defaults.string(forKey: Self.mvsepUsageDateKey)
        let next = (prevDate == today ? max(0, QAEnvironment.defaults.integer(forKey: Self.mvsepUsageCountKey)) : 0) + 1
        QAEnvironment.defaults.set(today, forKey: Self.mvsepUsageDateKey)
        QAEnvironment.defaults.set(next, forKey: Self.mvsepUsageCountKey)
        mvsepTodayCount = next
    }

    func checkMvsepAccountStatus() {
        let token = mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            mvsepAccountStatus = "请先填写 MVSEP API Token"
            return
        }
        let region = mvsepRegion
        mvsepCheckingAccount = true
        mvsepAccountStatus = "正在查询 MVSEP 账号额度…"
        Task { [weak self] in
            let res = await MvsepCloudExtractor.fetchAccountStatus(apiToken: token, region: region)
            await MainActor.run {
                self?.mvsepCheckingAccount = false
                self?.mvsepAccountStatus = res.summary
            }
        }
    }

    private func extractWithMvsep(for song: LibrarySong, version: LibraryAudioVersion, mvsepModel: MvsepCloudModel) {
        guard !busy, !loadingMedia, separatingSongID == nil,
              extractedAccompaniments[song.id]?[version] == nil,
              let library = songLibraries[song.id] else { return }
        let token = mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            showSettings = true
            showToast("请先在「设置 → MVSEP 云端伴奏分离」填入免费 API Token", kind: .info, seconds: 5.0)
            return
        }
        guard let source = availableLibraryAudio(for: song) else {
            errorMessage = "找不到曲目的原音频。"
            return
        }
        let stemProfile = AccompanimentExtractor.StemEncodingProfile.choose(for: source, durationSec: song.duration)
        guard let destination = extractedDestination(for: song, version: version, fileExtension: stemProfile.fileExtension) else { return }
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
                self.liveBackingBufferedFraction = nil
                self.separatingModel = nil
                self.separatingLabel = nil
                self.separatingSongID = nil
                self.separationGeneration = nil
                self.separationTask = nil
            }
            do {
                try await MvsepCloudExtractor.extract(
                    source: source,
                    destination: destination,
                    model: mvsepModel,
                    apiToken: token,
                    region: self.mvsepRegion,
                    progress: { [weak self] progress in
                        guard let self, self.separationGeneration == generation,
                              self.separationTask?.isCancelled == false else { return }
                        self.accompanimentProgress = progress
                        if let done = progress.completed, let tot = progress.total, tot > 0 {
                            self.liveBackingBufferedFraction = min(1.0, max(0.02, Double(done) / Double(tot)))
                        }
                    },
                    status: { [weak self] message in
                        Task { @MainActor in
                            guard let self, self.separationGeneration == generation,
                                  self.separationTask?.isCancelled == false else { return }
                            self.status = message
                        }
                    }
                )
                guard !Task.isCancelled, self.songs.contains(where: { $0.id == song.id }) else {
                    try? FileManager.default.removeItem(at: destination)
                    try? FileManager.default.removeItem(at: AccompanimentExtractor.referenceVocalURL(for: destination))
                    return
                }
                let mvsepDest = self.existingExtractedURL(for: song, version: version) ?? destination
                self.extractedAccompaniments[song.id, default: [:]][version] = mvsepDest
                self.lastBackingVersions[song.id] = version
                self.incrementMvsepTodayUsage()
                self.status = "「\(song.title)」的\(version.label)已就绪。"
                var switched = false
                if !Task.isCancelled, self.selectedSongID == song.id {
                    self.loadPitchGuideForCurrentSong()
                    if !self.isStageActivelyBusy, self.pendingAudioVersion == nil,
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

    // MARK: - Strict Clipboard Link Routing (Direct Media OR Explicit Domain-Matched JS Plugin)

    func checkClipboardForMediaLink() {
        guard !busy, !loadingMedia, !isLiveCapturingStage else { return }
        guard let clip = NSPasteboard.general.string(forType: .string),
              let url = MediaLinkResolverService.extractFirstHTTPURL(from: clip) else { return }
        let urlStr = url.absoluteString
        guard urlStr != lastSeenClipboardURL else { return }

        // 1. Direct media file links are handled natively and NEVER invoke plugins.
        let isDirect = MediaLinkResolverService.classifyDirectExtension(url).isDirect
        // 2. Non-direct URLs ONLY match an installed, enabled JS/Web plugin whose explicit `domains` match the host.
        let matchedPlugin: MediaSourceConfig? = isDirect ? nil : mediaSourceStore.matchingWebPlugin(for: url)
        guard isDirect || matchedPlugin != nil else { return }

        lastSeenClipboardURL = urlStr
        let prompt = ClipboardLinkPrompt(url: urlStr, plugin: matchedPlugin)
        clipboardLinkPrompt = prompt
        clipboardPromptTask?.cancel()
        clipboardPromptTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard !Task.isCancelled, let self, self.clipboardLinkPrompt == prompt else { return }
            self.clipboardLinkPrompt = nil
        }
    }

    func dismissClipboardLinkPrompt() {
        clipboardPromptTask?.cancel()
        clipboardLinkPrompt = nil
    }

    func importClipboardPromptLink() {
        guard let prompt = clipboardLinkPrompt else { return }
        dismissClipboardLinkPrompt()
        if let plugin = prompt.plugin {
            openWebPlugin(plugin, initialQuery: prompt.url)
            return
        }
        showToast("⛓ 正在导入直链媒体…", kind: .info, seconds: 6.0)
        Task {
            do {
                try await importFromMediaLink(
                    rawInput: prompt.url,
                    titleOverride: nil,
                    artistOverride: nil,
                    autoLiveVocalRemoval: true,
                    onStatus: { [weak self] msg in
                        Task { @MainActor in self?.status = msg }
                    }
                )
            } catch {
                errorMessage = error.localizedDescription
                showToast("直链导入失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
            }
        }
    }

    // MARK: - Unified Config Bundle Import

    func handleIncomingDeepLink(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "ktake" {
            let host = url.host?.lowercased() ?? ""
            if host == "import-config" || host == "import-source" {
                prepareConfigImport(from: url)
            }
            return
        }
        if url.isFileURL && url.pathExtension.lowercased() == "json" {
            prepareConfigImport(from: url)
        }
    }

    private static let nonPluginExtensions: Set<String> = [
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "aif", "aiff", "alac", "caf",
        "mp4", "mov", "m4v", "mkv", "webm", "avi",
        "lrc", "txt", "srt", "vtt",
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "bmp", "svg",
        "pdf", "tar", "gz", "dmg", "band"
    ]

    private static let scriptPluginExtensions: Set<String> = [
        "py", "sh", "command", "js", "mjs", "cjs", "rb", "pl"
    ]

    static func isCandidatePluginFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        let ext = url.pathExtension.lowercased()
        if ext == "json" || ext == "zip" || ext == "ktake-plugin" { return true }
        if nonPluginExtensions.contains(ext) { return false }
        if scriptPluginExtensions.contains(ext) { return true }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    @discardableResult
    func handleDroppedPluginFile(_ url: URL) -> Bool {
        guard Self.isCandidatePluginFile(url) else { return false }
        let ext = url.pathExtension.lowercased()
        if ext == "zip" || ext == "ktake-plugin" {
            preparePluginArchiveImport(from: url)
            return true
        }
        if ext == "json" {
            prepareConfigImport(from: url)
            return true
        }
        prepareDroppedPluginBinary(from: url)
        return true
    }

    func preparePluginArchiveImport(from url: URL) {
        showToast("正在校验通用插件压缩包…", kind: .info, seconds: 2.0)
        Task {
            do {
                let bundle = try await Task.detached(priority: .userInitiated) {
                    try PluginArchiveInstaller.inspectArchive(at: url)
                }.value
                pendingConfigBundle = bundle
            } catch {
                errorMessage = "无法读取插件压缩包：\(error.localizedDescription)"
                showToast("无法读取插件压缩包：\(error.localizedDescription)", kind: .error, seconds: 4.5)
            }
        }
    }

    func prepareDroppedPluginBinary(from url: URL) {
        let path = url.path
        let rawName = url.deletingPathExtension().lastPathComponent
        let fallbackName = rawName.isEmpty ? url.lastPathComponent : rawName
        showToast("正在识别拖入的插件文件…", kind: .info, seconds: 2.0)
        Task {
            let probeCfg = MediaSourceConfig(
                name: fallbackName,
                kind: .localCLI,
                baseURL: path
            )
            var detectedName = fallbackName
            var healthOK = false
            var supportsWebUI = false
            if let msg = try? await MediaSourceClient.shared.testConnection(probeCfg) {
                healthOK = true
                supportsWebUI = msg.contains("[WebUI]")
                let cleanMsg = msg.replacingOccurrences(of: " [WebUI]", with: "")
                // Extract plugin display name from "连接成功（<name> <ver>）"
                if let openRange = cleanMsg.range(of: "（"), let closeRange = cleanMsg.range(of: "）", options: .backwards),
                   openRange.upperBound < closeRange.lowerBound {
                    let inner = String(cleanMsg[openRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let parts = inner.split(separator: " ")
                    if parts.count >= 2 {
                        let candidate = parts.dropLast().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidate.isEmpty { detectedName = candidate }
                    } else if !inner.isEmpty {
                        detectedName = inner
                    }
                }
            }
            let lowerName = url.lastPathComponent.lowercased()
            let looksLikeResolverOnly = !healthOK && lowerName.contains("resolve")
            if looksLikeResolverOnly {
                let resolver = MediaResolverPlugin(
                    name: detectedName,
                    kind: .localCLI,
                    enabled: true,
                    domains: [],
                    cliPath: path
                )
                pendingConfigBundle = ImportedSourceConfigBundle(
                    name: detectedName,
                    sources: [],
                    resolvers: [resolver]
                )
            } else {
                let source = MediaSourceConfig(
                    name: detectedName,
                    kind: supportsWebUI ? .localWeb : .localCLI,
                    baseURL: path,
                    enabled: true
                )
                pendingConfigBundle = ImportedSourceConfigBundle(
                    name: detectedName,
                    sources: [source],
                    resolvers: []
                )
            }
        }
    }

    func prepareConfigImport(from url: URL) {
        Task {
            do {
                let bundle = try await SourceConfigBundleParser.load(from: url)
                pendingConfigBundle = bundle
            } catch {
                errorMessage = "无法读取配置文件：\(error.localizedDescription)"
                showToast("无法读取配置文件：\(error.localizedDescription)", kind: .error, seconds: 4.5)
            }
        }
    }

    var pluginsDataDirectory: URL {
        pluginsInstallRoot.appendingPathComponent("_data", isDirectory: true)
    }

    func openWebPlugin(_ config: MediaSourceConfig, initialQuery: String? = nil) {
        activeWebPluginInitialQuery = initialQuery
        activeWebPlugin = config
    }

    private var pluginsInstallRoot: URL {
        if let root = userLibraryRoot?.deletingLastPathComponent() {
            return root.appendingPathComponent("Plugins", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("KTV Pro/Plugins", isDirectory: true)
    }

    func confirmPendingConfigBundle() {
        guard let rawBundle = pendingConfigBundle else { return }
        pendingConfigBundle = nil
        if rawBundle.archiveSourceURL != nil {
            let installRoot = pluginsInstallRoot
            showToast("正在解压并安装插件包「\(rawBundle.name)」…", kind: .info, seconds: 4.0)
            Task { [weak self] in
                do {
                    let installed = try await Task.detached(priority: .userInitiated) {
                        try PluginArchiveInstaller.installArchive(rawBundle, pluginsRoot: installRoot)
                    }.value
                    guard let self else { return }
                    self.applyInstalledConfigBundle(installed, wasArchive: true)
                } catch {
                    guard let self else { return }
                    self.errorMessage = "安装插件压缩包失败：\(error.localizedDescription)"
                    self.showToast("安装插件压缩包失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
                }
            }
            return
        }
        applyInstalledConfigBundle(rawBundle, wasArchive: false)
    }

    private func applyInstalledConfigBundle(_ bundle: ImportedSourceConfigBundle, wasArchive: Bool) {
        for src in bundle.sources {
            if let existing = mediaSourceStore.sources.first(where: {
                $0.kind == src.kind && $0.baseURL.caseInsensitiveCompare(src.baseURL) == .orderedSame
            }) {
                var updated = src
                updated.id = existing.id
                mediaSourceStore.save(updated)
            } else {
                mediaSourceStore.save(src)
            }
        }
        for r in bundle.resolvers where r.kind != .none {
            if let existing = linkResolverStore.plugins.first(where: {
                $0.kind == r.kind && $0.endpointSummary == r.endpointSummary && $0.normalizedDomains == r.normalizedDomains
            }) {
                var updated = r
                updated.id = existing.id
                linkResolverStore.save(updated)
            } else {
                linkResolverStore.save(r)
            }
        }
        showToast(
            wasArchive
                ? "✅ 已安装插件包「\(bundle.name)」"
                : "✅ 已导入插件配置「\(bundle.name)」",
            kind: .success,
            seconds: 4.0
        )
    }

    func setLivePreferOriginal(_ preferOrig: Bool) {
        setStageVocalBlend(preferOrig ? 1.0 : 0.0, persist: true)
    }

    /// Unified continuous vocal guide control (`0.0` = pure accompaniment, `1.0` = full original)
    /// across live screen capture, live chunk-ahead vocal removal, and offline extracted tracks.
    func setStageVocalBlend(_ value: Float, persist: Bool = false) {
        let clamped = max(0, min(1, value))
        if isLiveCapturingStage && systemCapture.liveMonitorActive {
            systemCapture.liveVocalBlend = clamped
            return
        }
        guard let song = librarySong else {
            stageVocalBlend = clamped
            return
        }
        if isLiveStreamingBacking && liveStreamingSongID == song.id {
            activeProgressiveBuffer?.vocalBlend = clamped
            liveStreamingPreferOriginal = clamped >= 0.99
            stageVocalBlend = clamped
            if persist && !busy { savePracticeSettings() }
            return
        }
        if isProgressiveBufferActive(for: song.id), let buf = activeProgressiveBuffer {
            buf.vocalBlend = clamped
            liveStreamingPreferOriginal = clamped >= 0.99
            stageVocalBlend = clamped
            if persist && !busy { savePracticeSettings() }
            return
        }
        let hasExtracted = !extractedVersions(for: song.id).isEmpty
        if !hasExtracted {
            stageVocalBlend = 1.0
            return
        }
        let current = libraryAudioVersion(for: song.id)
        if current == .original {
            // Song has an extracted backing track on disk, but AVPlayer is still on raw original.
            if clamped < 0.99, let targetBacking = preferredExtractedVersion(for: song.id) {
                if !busy {
                    stageVocalBlend = clamped
                    setLibraryAudioVersion(for: song, version: targetBacking)
                } else if (isRecording || isRecordArmed), punchRange == nil,
                          let backingURL = extractedAccompaniments[song.id]?[targetBacking] {
                    // Mid-recording zero-reload path: blend extracted backing WAV in-place via LivePitchAudioTap!
                    stageVocalBlend = clamped
                    livePitchTap?.setVocalBlend(clamped)
                    if var take = activeTake, take.librarySongID == song.id {
                        take.accompanimentPath = backingURL.path
                        if take.originalMixPath == nil, let orig = availableLibraryAudio(for: song) {
                            take.originalMixPath = orig.path
                        }
                        activeTake = take
                    }
                    attachInverseBackingOverlayForRecording(backingURL: backingURL, tap: livePitchTap, generation: loadingGeneration)
                }
            } else {
                stageVocalBlend = clamped
                livePitchTap?.setVocalBlend(clamped)
                if persist && !busy { savePracticeSettings() }
            }
            return
        }
        stageVocalBlend = clamped
        livePitchTap?.setVocalBlend(clamped)
        if persist && !busy { savePracticeSettings() }
    }

    /// Loads an extracted instrumental WAV as an `.inverseCrossfade` overlay onto `livePitchTap`
    /// so recordings that started while `AVPlayer` was on `.original` can seamlessly switch to pure
    /// accompaniment without reloading `AVPlayerItem` or interrupting microphone capture.
    private func attachInverseBackingOverlayForRecording(backingURL: URL, tap: LivePitchTapController?, generation: UUID) {
        guard let tap else { return }
        let key = "\(backingURL.path)|invxfade"
        if loadedOverlayKey == key, let cached = loadedOverlayBuffer {
            tap.setVocalOverlay(cached, initialBlend: stageVocalBlend)
            return
        }
        vocalOverlayTask?.cancel()
        vocalOverlayTask = Task { [weak self] in
            let buf = await Task.detached(priority: .userInitiated) {
                try? MacVocalOverlayBuffer.load(url: backingURL, mode: .inverseCrossfade)
            }.value
            guard let buf, !Task.isCancelled, let self,
                  self.loadingGeneration == generation, self.livePitchTap === tap else { return }
            self.loadedOverlayKey = key
            self.loadedOverlayBuffer = buf
            tap.setVocalOverlay(buf, initialBlend: self.stageVocalBlend)
        }
    }

    /// Resolves the companion `.vocals.wav` (additive) or fallback original file (crossfade) for an extracted backing URL.
    private func vocalOverlaySource(for song: LibrarySong, backingURL: URL) -> (url: URL, mode: MacVocalOverlayBuffer.Mode)? {
        let vocURL = AccompanimentExtractor.referenceVocalURL(for: backingURL)
        if FileManager.default.isReadableFile(atPath: vocURL.path) {
            return (vocURL, .additive)
        }
        if let orig = availableLibraryAudio(for: song), orig != backingURL,
           FileManager.default.isReadableFile(atPath: orig.path) {
            return (orig, .crossfade)
        }
        return nil
    }

    private func attachVocalOverlayIfNeeded(for backingURL: URL?, tap: LivePitchTapController?, generation: UUID, awaitImmediate: Bool = false) async {
        vocalOverlayTask?.cancel()
        vocalOverlayTask = nil
        guard let backingURL, let tap, let song = librarySong,
              extractedAccompaniments[song.id]?.values.contains(backingURL) == true,
              let src = vocalOverlaySource(for: song, backingURL: backingURL) else {
            tap?.setVocalOverlay(nil, initialBlend: 0)
            return
        }
        let key = "\(src.url.path)|\(src.mode == .additive ? "add" : "xfade")"
        if loadedOverlayKey == key, let cached = loadedOverlayBuffer {
            tap.setVocalOverlay(cached, initialBlend: stageVocalBlend)
            return
        }
        let loadTask = Task.detached(priority: .userInitiated) {
            try? MacVocalOverlayBuffer.load(url: src.url, mode: src.mode)
        }
        if awaitImmediate {
            if let buf = await loadTask.value, !Task.isCancelled, loadingGeneration == generation, livePitchTap === tap {
                loadedOverlayKey = key
                loadedOverlayBuffer = buf
                tap.setVocalOverlay(buf, initialBlend: stageVocalBlend)
            }
            return
        }
        vocalOverlayTask = Task { [weak self] in
            guard let buf = await loadTask.value, !Task.isCancelled else { return }
            guard let self, self.loadingGeneration == generation, self.livePitchTap === tap else { return }
            self.loadedOverlayKey = key
            self.loadedOverlayBuffer = buf
            tap.setVocalOverlay(buf, initialBlend: self.stageVocalBlend)
        }
    }

    /// Attaches `buffer` to `livePitchTap` and starts playback immediately once the `.original`
    /// `AVPlayerItem` is ready, even when `selectSong` / `setLibraryAudioVersion` triggered an
    /// asynchronous `rebuildSong` (e.g. sidebar extraction or FLAC-to-CAF preparation).
    private func startProgressivePlaybackIfReady(for songID: String, buffer: MacProgressiveBackingBuffer, statusOnStart: String? = nil) -> Bool {
        guard selectedSongID == songID,
              mediaReady, !loadingMedia, pendingAudioVersion == nil,
              !busy, !takeReviewActive, !isFinalizing else { return false }
        if let tap = livePitchTap, !tap.isUsingProgressiveBuffer(buffer) {
            buffer.vocalBlend = stageVocalBlend
            tap.setProgressiveBacking(buffer)
            tap.notifySeek(seconds: position)
        }
        guard !isPlaying else {
            syncStreamingMVClock()
            return false
        }
        if duration > 0.2 && position >= duration - 0.15 {
            performSeek(to: 0) { [weak self] ok in
                guard let self, ok, self.selectedSongID == songID, !self.busy, !self.isPlaying else { return }
                self.player.play()
                self.isPlaying = true
                self.syncStreamingMVClock()
                if let statusOnStart { self.status = statusOnStart }
            }
            return true
        }
        player.play()
        isPlaying = true
        syncStreamingMVClock()
        if let statusOnStart { status = statusOnStart }
        return true
    }

    /// Route A Chunk-Ahead Live Vocal Removal for macOS:
    /// Auto-selects the highest-quality local model capable of smooth real-time streaming on this Mac
    /// (`.hqKaraoke` on fast Apple Silicon / GPU Macs; `.fastRoformer` Medium/Tiny on slower Macs).
    func recommendedAutoLiveVersion() -> LibraryAudioVersion {
        AccompanimentExtractor.recommendedAutoLiveModel() == .hqKaraoke ? .hqKaraoke : .fastRoformer
    }

    func startAutoLiveVocalRemoval(for song: LibrarySong) {
        if extractedAccompaniments[song.id]?[.mvTrack] != nil {
            showToast("自带伴奏，无需提取", kind: .info, seconds: 2.2)
            return
        }
        if separatingSongID == song.id {
            setStageVocalBlend(0, persist: false)
            return
        }
        startLiveVocalRemoval(for: song, version: recommendedAutoLiveVersion())
    }

    /// Attaches a progressive backing buffer directly into `LivePitchAudioTap`, starts playback
    /// immediately once chunk 0 finishes (30 ms click-free crossfade, seek preemption, MV & ±6 st
    /// pitch shift intact), and permanently saves the full-song WAV + vocals stem at 100%.
    func startLiveVocalRemoval(for song: LibrarySong, version: LibraryAudioVersion = .fastRoformer) {
        if extractedAccompaniments[song.id]?[.mvTrack] != nil {
            showToast("自带伴奏，无需提取", kind: .info, seconds: 2.2)
            return
        }
        let recordingNow = isRecording || isRecordArmed
        guard let model = version.extractionModel, model.isSupported,
              canAdjustStageVocalBlend, separatingSongID == nil,
              (!recordingNow || selectedSongID == song.id),
              let library = songLibraries[song.id],
              let userLibraryRoot else { return }
        guard let source = availableLibraryAudio(for: song) else {
            errorMessage = "找不到曲目的原音频。"
            return
        }
        let stemProfile = AccompanimentExtractor.StemEncodingProfile.choose(for: source, durationSec: song.duration)
        guard let destination = extractedDestination(for: song, version: version, fileExtension: stemProfile.fileExtension) else { return }
        let engineDirectory = userLibraryRoot.deletingLastPathComponent().appendingPathComponent("Separation", isDirectory: true)
        let location: AccompanimentExtractor.ModelLocation
        do {
            location = try AccompanimentExtractor.modelLocation(for: model, engineDirectory: engineDirectory,
                                                               modelDirectory: StorageLocations.modelRoot)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let switchedSongOrTrack: Bool
        if recordingNow {
            // Already recording on this song's `.original` AVPlayerItem: attach progressive buffer in-place
            // onto `livePitchTap` with zero player reload or capture interruption!
            switchedSongOrTrack = false
        } else if selectedSongID != song.id {
            selectSong(song.id, audioVersion: .original)
            switchedSongOrTrack = true
        } else if libraryAudioVersion(for: song.id) != .original {
            setLibraryAudioVersion(for: song, version: .original)
            switchedSongOrTrack = true
        } else {
            switchedSongOrTrack = false
        }

        let liveTime = player.currentTime().seconds
        let rawPos = (!switchedSongOrTrack && selectedSongID == song.id)
            ? max(0, liveTime.isFinite ? liveTime : (position.isFinite ? position : 0))
            : 0
        let atEnd = (!switchedSongOrTrack && selectedSongID == song.id && duration > 0.2 && rawPos >= duration - 0.15)
        let startSec = atEnd ? 0 : rawPos
        let generation = UUID()
        separationGeneration = generation
        separatingModel = model
        separatingLabel = "⚡ \(version.label)"
        separatingSongID = song.id
        isLiveStreamingBacking = true
        liveStreamingSongID = song.id
        liveStreamingVersion = version
        liveStreamingPreferOriginal = false
        isLiveBackingGateOpen = false
        stageVocalBlend = 0.0
        activeProgressiveBuffer = nil
        status = "⚡ 正在用「\(version.label)」准备边播边提「\(song.title)」…"

        let companionVersion: LibraryAudioVersion? = (version == .hqKaraoke) ? .hqInst : (version == .hqInst ? .hqKaraoke : nil)
        let companionDestination = companionVersion.flatMap { extractedDestination(for: song, version: $0, fileExtension: stemProfile.fileExtension) }
        separationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.accompanimentProgress = nil
                self.separatingModel = nil
                self.separatingLabel = nil
                self.separatingSongID = nil
                self.separationGeneration = nil
                self.separationTask = nil
                self.isLiveStreamingBacking = false
                self.isLiveBackingBuffering = false
                self.isLiveBackingGateOpen = false
                self.liveBackingBufferedFraction = nil
            }
            do {
                try await AccompanimentExtractor.extractProgressive(
                    source: source,
                    destination: destination,
                    companionDestination: companionDestination,
                    model: model,
                    weights: location.installed ?? location.destination,
                    initialStartSec: startSec,
                    // Desktop macOS runs progressive background completion at full speed (still prioritizing
                    // playhead & instant seek preemption) so the progress bar never crawls/stalls on pause
                    // or forward seek and permanent WAV saving finishes in seconds.
                    enableBackpressure: false,
                    onSourcePrepared: { [weak self] buffer in
                        guard let self, self.separationGeneration == generation else { return }
                        buffer.vocalBlend = self.stageVocalBlend
                        self.activeProgressiveBuffer = buffer
                        let liveGuideQueue = DispatchQueue(label: "studio.ktake.mac.livePitchGuide", qos: .utility)
                        let guideBuilder = PitchGuideExtractor.LivePitchGuideBuilder(
                            durationSec: Double(buffer.totalFrames) / Double(max(1, buffer.sampleRate)),
                            sampleRate: buffer.sampleRate,
                            fallbackTrack: self.singingScore.guideTrack
                        )
                        buffer.onVocalChunkCommitted = { [weak self] startFrame, vocL, vocR, count in
                            let vL = Array(vocL.prefix(count))
                            let vR = Array(vocR.prefix(count))
                            liveGuideQueue.async {
                                guard let updatedGuide = guideBuilder.ingestVocalChunk(
                                    startFrame: startFrame,
                                    vocL: vL,
                                    vocR: vR,
                                    count: count
                                ) else { return }
                                Task { @MainActor [weak self] in
                                    guard let self, self.selectedSongID == song.id else { return }
                                    self.scoreEngine.updateLiveGuide(updatedGuide)
                                    self.singingScore = self.scoreEngine.snapshot
                                }
                            }
                        }
                        if self.selectedSongID == song.id, self.pendingAudioVersion == nil, let tap = self.livePitchTap {
                            let curNow = self.player.currentTime().seconds
                            let syncSec = (curNow.isFinite && curNow >= 0) ? curNow : startSec
                            if self.isRecording || self.isRecordArmed {
                                // Mid-recording: keep dry passthrough until Chunk 0 lands so singing isn't silenced.
                                buffer.setBackpressureEnabled(false)
                                buffer.muteOriginalFallbackWhenUnready = false
                            }
                            tap.setProgressiveBacking(buffer)
                            tap.notifySeek(seconds: syncSec)
                        }
                        // Instant dry-passthrough playback while Chunk 0 computes (non-recording mode only);
                        // once Chunk 0 finishes, LivePitchAudioTap executes a 30ms click-free orig -> inst crossfade.
                        _ = self.startProgressivePlaybackIfReady(
                            for: song.id,
                            buffer: buffer,
                            statusOnStart: "⚡ 干声零等待起播，正在无缝切入「\(version.label)」伴奏…"
                        )
                    },
                    onFirstChunkReady: { [weak self] buffer in
                        guard let self, self.separationGeneration == generation else { return }
                        self.isLiveBackingGateOpen = true
                        if self.selectedSongID == song.id {
                            if self.isRecording || self.isRecordArmed {
                                buffer.setBackpressureEnabled(false)
                                buffer.muteOriginalFallbackWhenUnready = true
                                self.showToast("⚡ 「\(version.label)」已无缝切入！后台高速补全剩余伴奏…", kind: .success, seconds: 4.0)
                                return
                            }
                            let started = self.startProgressivePlaybackIfReady(for: song.id, buffer: buffer)
                            if started {
                                self.showToast("⚡ 「\(version.label)」已开播！后台高速补全剩余伴奏…", kind: .success, seconds: 4.0)
                            } else {
                                self.syncStreamingMVClock()
                                self.showToast("⚡ 「\(version.label)」已无缝切入！后台高速补全剩余伴奏…", kind: .success, seconds: 4.0)
                            }
                        }
                    },
                    progress: { [weak self] progress in
                        guard let self, self.separationGeneration == generation,
                              self.separationTask?.isCancelled == false else { return }
                        self.accompanimentProgress = progress
                        if let done = progress.completed, let tot = progress.total, tot > 0 {
                            self.liveBackingBufferedFraction = min(1.0, max(0.02, Double(done) / Double(tot)))
                        }
                    },
                    status: { [weak self] message in
                        Task { @MainActor in
                            guard let self, self.separationGeneration == generation,
                                  self.separationTask?.isCancelled == false else { return }
                            self.status = message
                        }
                    }
                )

                guard !Task.isCancelled, self.songs.contains(where: { $0.id == song.id }) else {
                    try? FileManager.default.removeItem(at: destination)
                    try? FileManager.default.removeItem(at: AccompanimentExtractor.referenceVocalURL(for: destination))
                    if let compDest = companionDestination {
                        try? FileManager.default.removeItem(at: compDest)
                        try? FileManager.default.removeItem(at: AccompanimentExtractor.referenceVocalURL(for: compDest))
                    }
                    return
                }
                let finalDest = self.existingExtractedURL(for: song, version: version) ?? destination
                self.extractedAccompaniments[song.id, default: [:]][version] = finalDest
                if let compVer = companionVersion,
                   let compResolved = self.existingExtractedURL(for: song, version: compVer) {
                    self.extractedAccompaniments[song.id, default: [:]][compVer] = compResolved
                }
                if version == .hqKaraoke || version == .hqInst || companionVersion == .hqKaraoke || companionVersion == .hqInst {
                    self.pruneUnreferencedFastStem(for: song.id)
                }
                self.lastBackingVersions[song.id] = version
                // If user started recording while progressive extraction was finishing, upgrade the active take's
                // persisted accompaniment path to the freshly saved instrumental stem.
                if var take = self.activeTake,
                   take.librarySongID == song.id,
                   !self.liveStreamingPreferOriginal,
                   take.accompanimentPath != finalDest.path {
                    take.accompanimentPath = finalDest.path
                    if take.originalMixPath == nil { take.originalMixPath = source.path }
                    self.activeTake = take
                    try? take.save(in: self.takesDirectory)
                }
                // Backfill any early-stop takes recorded during this live session to the permanent full-song stem!
                if let pendingIDs = self.pendingLiveBackfillTakeIDs.removeValue(forKey: song.id), !pendingIDs.isEmpty {
                    var loaded = Take.loadAll(in: self.takesDirectory)
                    var changed = false
                    for tid in pendingIDs {
                        if let idx = loaded.firstIndex(where: { $0.id == tid }) {
                            let oldSnapPath = loaded[idx].accompanimentPath
                            loaded[idx].accompanimentPath = finalDest.path
                            if loaded[idx].originalMixPath == nil { loaded[idx].originalMixPath = source.path }
                            try? loaded[idx].save(in: self.takesDirectory)
                            changed = true
                            // Only remove snapshot files if Take Review isn't actively open on this take
                            if !self.takeReviewActive, let old = oldSnapPath {
                                let oldURL = URL(fileURLWithPath: old)
                                if oldURL.lastPathComponent.hasPrefix(".take-live-") {
                                    try? FileManager.default.removeItem(at: oldURL)
                                    try? FileManager.default.removeItem(at: AccompanimentExtractor.referenceVocalURL(for: oldURL))
                                }
                            }
                        }
                    }
                    if changed { self.takes = loaded }
                }
                self.status = "⚡ 「\(song.title)」实时伴奏已全部完成并永久保存。"
                if !Task.isCancelled, self.selectedSongID == song.id {
                    self.loadPitchGuideForCurrentSong()
                    if !self.isPlaying && !self.busy {
                        let preservedBlend = self.stageVocalBlend
                        self.clearProgressiveBackingState()
                        self.stageVocalBlend = preservedBlend
                        self.setLibraryAudioVersion(for: song, version: version)
                    } else {
                        // Keep the completed progressive buffer attached for zero-glitch playback and instant 原唱/伴唱 crossfade.
                        self.liveStreamingSongID = song.id
                        self.liveStreamingVersion = version
                        self.savePracticeSettings()
                    }
                } else {
                    self.clearProgressiveBackingState()
                }
                self.showToast("⚡ 「\(song.title)」全曲实时伴奏已算完并永久保存！", kind: .success, seconds: 4.5)
            } catch is CancellationError {
                self.clearProgressiveBackingState()
                self.status = "已取消实时消音。"
                self.showToast("已取消「\(song.title)」实时消音", kind: .info, seconds: 3.0)
            } catch {
                self.clearProgressiveBackingState()
                self.status = "实时消音失败。"
                self.errorMessage = error.localizedDescription
                self.showToast("实时消音失败：\(error.localizedDescription)", kind: .error, seconds: 5.0)
            }
        }
    }

    func cancelAccompanimentExtraction() { separationTask?.cancel() }

    func downloadedSongAdded(_ song: LibrarySong) {
        if !busy, !loadingMedia {
            refreshLibrary()
        }
        guard !isStageActivelyBusy, !loadingMedia else {
            status = "已加入曲库「\(song.title)」，当前播放/录唱不受影响。"
            showToast("已加入曲库「\(song.title)」，当前播放/录唱不受影响", kind: .success, seconds: 3.5)
            return
        }
        selectSong(song.id)
    }

    func mediaSourceSongAdded(_ song: LibrarySong) {
        guard !busy, !loadingMedia else { status = "已加入曲库，录音结束后刷新曲库即可选择。"; return }
        do {
            if hiddenSongIDs.contains(song.id) { try saveHiddenSongs(hiddenSongIDs.subtracting([song.id])) }
            refreshLibrary()
            status = "已加入曲库：\(song.displayName)"
            showToast("已加入曲库：\(song.displayName)", kind: .success, seconds: 3.5)
        } catch { errorMessage = "无法显示已加入的曲目：\(error.localizedDescription)" }
    }

    /// Imports an audio (+ optional MV video) file captured via ScreenCaptureKit into the user library,
    /// performs best-effort LRCLIB synced lyrics lookup, selects it, and optionally starts ⚡ live vocal removal.
    func importCapturedSystemMedia(
        audioURL: URL,
        videoURL: URL?,
        title: String,
        artist: String,
        durationSec: Double,
        autoLiveVocalRemoval: Bool
    ) async throws {
        guard let root = userLibraryRoot else {
            throw AppFailure(message: "曲库目录尚未就绪。")
        }

        // Best-effort quick LRCLIB lookup (2.5s cap) when user provided a meaningful song title
        var attachment: LyricAttachment? = nil
        if artist != "外部捕获" || !title.contains("捕获") {
            let lyricTask = Task { () -> LyricAttachment? in
                let cleanArtist = artist == "外部捕获" ? "" : LyricMatcher.searchArtist(artist)
                let results = (try? await LyricSearchClient.shared.search(title: title, artist: cleanArtist)) ?? []
                if let best = LyricMatcher.best(results, title: title, artist: cleanArtist, duration: durationSec),
                   let lrc = best.timedLRC {
                    return LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(best.id)")
                }
                if let first = results.first(where: { $0.timedLRC != nil }), let lrc = first.timedLRC {
                    return LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(first.id)")
                }
                return nil
            }
            attachment = await withTaskGroup(of: LyricAttachment?.self) { group in
                group.addTask { await lyricTask.value }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }

        var imported = try LibraryImporter.add(
            file: audioURL,
            title: title,
            artist: artist,
            sourceURL: audioURL,
            root: root,
            attachment: attachment,
            lyricStatus: attachment == nil ? "未找到匹配的同步歌词" : "已自动匹配同步歌词",
            markAsAccompaniment: false
        )
        if let videoURL {
            imported = (try? LibraryImporter.attachVideo(videoURL, to: imported.id, root: root).song) ?? imported
        }

        if hiddenSongIDs.contains(imported.id) {
            try? saveHiddenSongs(hiddenSongIDs.subtracting([imported.id]))
        }
        refreshLibrary()
        if isStageActivelyBusy {
            showToast("🎙 已捕获并入库「\(imported.title)」，当前播放/录唱不受影响", kind: .success, seconds: 4.0)
            return
        }
        selectSong(imported.id, audioVersion: .original)
        showToast(
            autoLiveVocalRemoval
                ? "🎙 已捕获「\(imported.title)」，正在启动 ⚡ 实时消音…"
                : "🎙 已捕获并入库「\(imported.title)」",
            kind: .success,
            seconds: 4.0
        )
        if autoLiveVocalRemoval && separatingSongID == nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, !self.isStageActivelyBusy,
                      let liveSong = self.songs.first(where: { $0.id == imported.id }) else { return }
                self.startAutoLiveVocalRemoval(for: liveSong)
            }
        }
    }

    /// Imports audio (+ optional borderless Stage MV) from a direct media URL or user-configured
    /// external resolver (local CLI / HTTP `/v1/resolve-url`).
    /// Uses RFC 9110 Range download + instant loopback MV streaming + Route A ⚡ live vocal removal.
    func importFromMediaLink(
        rawInput: String,
        titleOverride: String?,
        artistOverride: String?,
        autoLiveVocalRemoval: Bool,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws {
        guard let root = userLibraryRoot else {
            throw AppFailure(message: "曲库目录尚未就绪。")
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        var keepStagingForBackgroundMV = false
        defer {
            if !keepStagingForBackgroundMV {
                try? FileManager.default.removeItem(at: staging)
            }
        }

        let resolved = try await MediaLinkResolverService.resolve(
            rawInput: rawInput,
            plugins: linkResolverStore.plugins,
            stagingDir: staging,
            onStatus: onStatus
        )

        let finalTitle = titleOverride ?? resolved.title
        let finalArtist = artistOverride ?? resolved.artist

        // 1. Obtain primary audio file & start instant streaming video proxy IN PARALLEL when separate video URL exists
        var localAudioURL: URL
        var immediateVideoURL: URL? = nil
        var activeStreamProxy: StreamingVideoProxy? = nil
        var activeStreamURL: URL? = nil

        // Thread-safe per-import video attachment coordinator: prevents fast MV downloads from
        // ever falling back to the previous song's `streamingMVSongID` (which overwrote another
        // song's MV.mp4) or silently dropping the MV when download finishes before `LibraryImporter.add`.
        final class PendingVideoAttach: @unchecked Sendable {
            private let lock = NSLock()
            private var songID: String?
            private var completedFile: URL?
            private var attached = false

            func setCompletedFile(_ url: URL) -> String? {
                lock.lock()
                defer { lock.unlock() }
                if attached { return nil }
                completedFile = url
                if let sid = songID {
                    attached = true
                    return sid
                }
                return nil
            }

            func setSongID(_ sid: String) -> URL? {
                lock.lock()
                defer { lock.unlock() }
                songID = sid
                if !attached, let file = completedFile {
                    attached = true
                    return file
                }
                return nil
            }
        }
        let pendingVideoAttach = PendingVideoAttach()

        let deferredVideoURL: URL? = (resolved.videoPath == nil && (resolved.audioPath != nil || resolved.audioURL != nil))
            ? resolved.videoURL
            : nil

        if let bgVideoURL = deferredVideoURL {
            keepStagingForBackgroundMV = true
            let mvCacheURL = staging.appendingPathComponent("mv.mp4")
            let proxy = StreamingVideoProxy(
                remoteURL: bgVideoURL,
                headers: resolved.headers,
                cacheFileURL: mvCacheURL,
                onComplete: { [weak self] cachedFile in
                    guard let cachedFile, let sid = pendingVideoAttach.setCompletedFile(cachedFile) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, let root = self.userLibraryRoot else { return }
                        _ = try? LibraryImporter.attachVideo(cachedFile, to: sid, root: root)
                        self.refreshLibrary()
                    }
                }
            )
            if let localURL = try? await proxy.start() {
                activeStreamProxy = proxy
                activeStreamURL = localURL
            }
        }

        if let p = resolved.audioPath {
            localAudioURL = URL(fileURLWithPath: p)
            if let vp = resolved.videoPath { immediateVideoURL = URL(fileURLWithPath: vp) }
        } else if let aURL = resolved.audioURL {
            onStatus("正在下载音轨并预缓冲 1080p MV…")
            let ext = aURL.pathExtension.isEmpty ? "m4a" : aURL.pathExtension.lowercased()
            let dst = staging.appendingPathComponent("audio.\(ext)")
            localAudioURL = try await MediaLinkResolverService.downloadFile(from: aURL, headers: resolved.headers, to: dst)
            if let vp = resolved.videoPath { immediateVideoURL = URL(fileURLWithPath: vp) }
        } else if let vp = resolved.videoPath {
            let vid = URL(fileURLWithPath: vp)
            onStatus("正在提取视频音轨…")
            let m4a = staging.appendingPathComponent("audio.m4a")
            try await MediaLinkResolverService.extractM4AAudio(from: vid, to: m4a)
            localAudioURL = m4a
            immediateVideoURL = vid
        } else if let vURL = resolved.videoURL {
            onStatus("正在下载视频并提取音轨…")
            let ext = vURL.pathExtension.isEmpty ? "mp4" : vURL.pathExtension.lowercased()
            let vid = staging.appendingPathComponent("video.\(ext)")
            _ = try await MediaLinkResolverService.downloadFile(from: vURL, headers: resolved.headers, to: vid)
            onStatus("正在提取视频音轨…")
            let m4a = staging.appendingPathComponent("audio.m4a")
            try await MediaLinkResolverService.extractM4AAudio(from: vid, to: m4a)
            localAudioURL = m4a
            immediateVideoURL = vid
        } else {
            activeStreamProxy?.stop()
            throw AppFailure(message: "未获取到可用的音视频文件。")
        }

        // 2. Resolve lyrics (inline / lrcURL / LRCLIB fallback)
        var attachment: LyricAttachment? = nil
        if let lrc = resolved.lrcText?.trimmingCharacters(in: .whitespacesAndNewlines), !lrc.isEmpty {
            attachment = LyricAttachment(lrc: lrc, sourceURL: "external-resolver")
        } else if let lrcURL = resolved.lrcURL,
                  let (data, _) = try? await URLSession.shared.data(from: lrcURL),
                  let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty {
            attachment = LyricAttachment(lrc: text, sourceURL: lrcURL.absoluteString)
        } else {
            onStatus("正在匹配同步歌词…")
            let cleanArtist = LyricMatcher.searchArtist(finalArtist)
            let lyricTask = Task { () -> LyricAttachment? in
                let results = (try? await LyricSearchClient.shared.search(title: finalTitle, artist: cleanArtist)) ?? []
                if let best = LyricMatcher.best(results, title: finalTitle, artist: cleanArtist, duration: resolved.durationSec),
                   let lrc = best.timedLRC {
                    return LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(best.id)")
                }
                if let first = results.first(where: { $0.timedLRC != nil }), let lrc = first.timedLRC {
                    return LyricAttachment(lrc: lrc, sourceURL: "https://lrclib.net/api/get/\(first.id)")
                }
                return nil
            }
            attachment = await withTaskGroup(of: LyricAttachment?.self) { group in
                group.addTask { await lyricTask.value }
                group.addTask { try? await Task.sleep(nanoseconds: 2_500_000_000); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }

        onStatus("正在写入本地曲库…")
        var imported = try LibraryImporter.add(
            file: localAudioURL,
            title: finalTitle,
            artist: finalArtist.isEmpty ? "外部链接" : finalArtist,
            sourceURL: localAudioURL,
            root: root,
            attachment: attachment,
            lyricStatus: attachment == nil ? "未找到匹配的同步歌词" : "已自动匹配同步歌词",
            markAsAccompaniment: false
        )
        if let vid = immediateVideoURL {
            imported = (try? LibraryImporter.attachVideo(vid, to: imported.id, root: root).song) ?? imported
        }

        if let completedMV = pendingVideoAttach.setSongID(imported.id), imported.video == nil {
            imported = (try? LibraryImporter.attachVideo(completedMV, to: imported.id, root: root).song) ?? imported
        }
        if hiddenSongIDs.contains(imported.id) {
            try? saveHiddenSongs(hiddenSongIDs.subtracting([imported.id]))
        }
        refreshLibrary()
        if isStageActivelyBusy {
            if let proxy = activeStreamProxy {
                proxy.stop()
                keepStagingForBackgroundMV = false
            }
            if imported.video == nil, let bgVideoURL = deferredVideoURL {
                let songID = imported.id
                let headers = resolved.headers
                Task.detached(priority: .utility) { [weak self] in
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ktake-bg-mv-\(UUID().uuidString).mp4")
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    if (try? await MediaLinkResolverService.downloadFile(from: bgVideoURL, headers: headers, to: tmp)) != nil {
                        _ = try? LibraryImporter.attachVideo(tmp, to: songID, root: root)
                        await MainActor.run { self?.refreshLibrary() }
                    }
                }
            }
            showToast("🎬 已加入曲库「\(imported.title)」，当前播放/录唱不受影响", kind: .success, seconds: 4.0)
            return
        }
        selectSong(imported.id, audioVersion: .original)

        // Attach instant streaming MV right away (0 wait for full 54 MB download!)
        if let proxy = activeStreamProxy, let streamURL = activeStreamURL, imported.video == nil {
            onStatus("正在连接 MV 秒播视频流…")
            await proxy.waitUntilStreamReady(timeoutSec: 2.5)
            if !isStageActivelyBusy && selectedSongID == imported.id {
                await attachStreamingMV(proxy: proxy, streamURL: streamURL, songID: imported.id, stagingDir: staging)
                showToast("🎬 「\(imported.title)」音画已就绪，正在秒开 ⚡ 实时消音！", kind: .success, seconds: 4.0)
            } else {
                proxy.stop()
                keepStagingForBackgroundMV = false
                showToast("🎬 已加入曲库「\(imported.title)」，当前播放/录唱不受影响", kind: .success, seconds: 4.0)
            }
        } else {
            if let proxy = activeStreamProxy {
                proxy.stop()
                keepStagingForBackgroundMV = false
            }
            showToast("🎬 已导入「\(imported.title)」", kind: .success, seconds: 4.0)
        }

        if autoLiveVocalRemoval && separatingSongID == nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, !self.isStageActivelyBusy,
                      self.selectedSongID == imported.id,
                      let liveSong = self.songs.first(where: { $0.id == imported.id }) else { return }
                self.startAutoLiveVocalRemoval(for: liveSong)
            }
        }
    }

    private func attachStreamingMV(proxy: StreamingVideoProxy, streamURL: URL, songID: String, stagingDir: URL) async {
        clearStreamingMV()
        streamingMVProxy = proxy
        streamingMVSongID = songID
        streamingMVStagingDir = stagingDir
        let item = AVPlayerItem(url: streamURL)
        streamingMVPlayer.replaceCurrentItem(with: item)
        streamingMVPlayer.isMuted = true
        isStreamingMV = true
        // Wait briefly (usually < 80 ms from local loopback cache) so frame 0 is decoded before audio starts.
        let deadline = Date().addingTimeInterval(1.5)
        while item.status == .unknown && Date() < deadline && streamingMVSongID == songID {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        syncStreamingMVClock()
    }

    func clearStreamingMV() {
        streamingMVPlayer.pause()
        streamingMVPlayer.replaceCurrentItem(with: nil)
        isStreamingMV = false
        streamingMVSongID = nil
        streamingMVProxy?.stop()
        streamingMVProxy = nil
        if let dir = streamingMVStagingDir {
            try? FileManager.default.removeItem(at: dir)
            streamingMVStagingDir = nil
        }
    }

    private func syncStreamingMVClock() {
        guard isStreamingMV, streamingMVSongID == selectedSongID else { return }
        let mainPlaying = player.rate > 0
        if mainPlaying && streamingMVPlayer.rate == 0 {
            streamingMVPlayer.play()
        } else if !mainPlaying && streamingMVPlayer.rate > 0 {
            streamingMVPlayer.pause()
        }
        let target = player.currentTime().seconds
        let mvTime = streamingMVPlayer.currentTime().seconds
        if target.isFinite && (!mvTime.isFinite || abs(mvTime - target) > 0.08) {
            streamingMVPlayer.seek(
                to: CMTime(seconds: max(0, target), preferredTimescale: Self.playbackTimescale),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        }
    }

    func setPitch(_ value: Int) {
        guard !busy, !loadingMedia, mediaReady, accompanimentURL != nil,
              PitchRenderer.range.contains(value), value != semitones else { return }
        if let tap = livePitchTap {
            // Instant 0 ms real-time key switch via Signalsmith Stretch MTAudioProcessingTap!
            tap.setSemitones(value)
            semitones = value
            let trackTag = selectedSongID.map { id -> String in
                let ver = libraryAudioVersion(for: id)
                return ver == .original ? L("原唱音频") : L(ver.label)
            } ?? L("原唱音频")
            status = "\(L("歌曲已就绪。")) \(trackTag) · \(pitchLabel)"
            savePracticeSettings()
            return
        }
        rebuildSong(videoURL: mediaURL, accompanimentURL: accompanimentURL, targetSemitones: value, preservePlayback: true)
    }

    private func practiceKey(songID: String?, videoURL: URL?, accompanimentURL: URL?) -> String? {
        if let songID { return "song:\(songID)" }
        return (accompanimentURL ?? videoURL).map { "file:\($0.resolvingSymlinksInPath().standardizedFileURL.path)" }
    }

    private func savePracticeSettings(asynchronous: Bool = false) {
        guard !loadingMedia, mediaReady, !busy, let file = practiceSettingsURL,
              let key = practiceKey(songID: selectedSongID, videoURL: mediaURL, accompanimentURL: accompanimentURL) else { return }
        // Returning to a completed song should leave it ready to sing again.
        let resume = position.isFinite && position < duration - 0.15 ? max(0, position) : 0
        let version = selectedSongID.flatMap { id in
            extractedAccompaniments[id].map { _ in libraryAudioVersion(for: id) }
        }
        let value = SongPracticeSettings(semitones: semitones, lyricDelay: lyricDelay,
                                         position: resume, lyricsPath: lyricsURL?.path,
                                         audioVersion: version, vocalBlend: stageVocalBlend)
        lastPracticeWrite = Date()
        guard practice.songs[key] != value || practice.lastSongID != selectedSongID else { return }
        var updated = practice
        updated.songs[key] = value
        updated.lastSongID = selectedSongID
        practice = updated
        if asynchronous {
            let snapshot = updated
            Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: file, options: .atomic)
                }
            }
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        } catch { status = "无法保存这首歌的练唱设置。" }
    }

    private func changePracticeSong(to id: String?, videoURL: URL?, accompanimentURL: URL?,
                                    defaultLyrics: URL? = nil, keepUnassignedLyrics: Bool = false, fallbackPracticeKey: String? = nil) {
        guard !busy else { return }
        invalidateCloudAutoOpen()
        savePracticeSettings()
        clearPracticeLoop()
        if isStreamingMV && (id != streamingMVSongID || videoURL != nil) {
            clearStreamingMV()
        }
        if separatingSongID == nil && liveStreamingSongID != nil && id != liveStreamingSongID {
            clearProgressiveBackingState()
        }
        let saved = practiceKey(songID: id, videoURL: videoURL, accompanimentURL: accompanimentURL).flatMap { practice.songs[$0] }
            ?? fallbackPracticeKey.flatMap { practice.songs[$0] }
        let previous = (selectedSongID, rawLyrics, lyricsURL, lyricDelay)
        selectedSongID = id
        let pitch = saved?.semitones ?? 0
        rebuildSong(videoURL: videoURL, accompanimentURL: accompanimentURL,
                    targetSemitones: PitchRenderer.range.contains(pitch) ? pitch : 0,
                    restorePosition: saved?.position, onFailure: { [weak self] in
            guard let self else { return }
            self.selectedSongID = previous.0
            self.setRawLyrics(previous.1)
            self.lyricsURL = previous.2
            self.lyricDelay = previous.3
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
        let pending = takes.filter { $0.score == nil && $0.duration >= 0.5 && $0.parentTakeID == nil && $0.isFinishedMix != true }
        guard !pending.isEmpty else { return }
        let takesDir = takesDirectory
        let guidesDir = pitchGuidesDirectory
        Task.detached(priority: .utility) { [weak self] in
            var updates: [UUID: (Int, String, [TakeLineScore])] = [:]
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
                let lrcDoc: Lyrics? = take.lyricsPath
                    .map { Take.recordedMediaURL($0) }
                    .flatMap { try? Lyrics.readText(from: $0) }
                    .flatMap { try? Lyrics.parse($0) }
                let captureSec = take.captureSongSeconds ?? take.videoStartSeconds
                if let res = SingingScoreEngine.evaluateOffline(
                    vocalURL: vocalURL,
                    captureSongSec: captureSec,
                    pitchSemitones: take.pitchSemitones ?? 0,
                    guide: guide,
                    lyrics: lrcDoc,
                    lyricDelaySec: take.recordedLyricDelay ?? 0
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
                        if !res.2.isEmpty { self.takes[idx].lineScores = res.2 }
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

    func loadPitchGuideForTake(_ take: Take) -> PitchGuideTrack? {
        let key = take.librarySongID ?? take.accompanimentPath ?? take.mediaPath
        guard let key else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let vocalCache = pitchGuidesDirectory.appendingPathComponent("\(digest)_vocal.json")
        let origCache = pitchGuidesDirectory.appendingPathComponent("\(digest)_orig.json")
        if let data = (try? Data(contentsOf: vocalCache)) ?? (try? Data(contentsOf: origCache)) {
            return try? JSONDecoder().decode(PitchGuideTrack.self, from: data)
        }
        return nil
    }

    func saveTakeScore(takeID: UUID, score: Int, grade: String, lineScores: [TakeLineScore]?) {
        guard let idx = takes.firstIndex(where: { $0.id == takeID }) else { return }
        takes[idx].score = score
        takes[idx].grade = grade
        if let lineScores, !lineScores.isEmpty {
            takes[idx].lineScores = lineScores
        }
        try? takes[idx].save(in: takesDirectory)
    }

    func refreshDevices() {
        guard !busy else { return }
        devices = AudioDevice.all()
        if !inputs.contains(where: { $0.id == inputID }) { inputID = AudioDevice.defaultID(input: true); inputChannel = .single(0) }
        if !outputs.contains(where: { $0.id == outputID }) { outputID = AudioDevice.defaultID(input: false) }
        routeVideo()
        if inputs.isEmpty { status = "未检测到音频输入。连接声卡或麦克风后点击刷新。" }
    }

    func deviceSelectionChanged(input: Bool) {
        guard !busy else { return }
        stopTakePlayback()
        if input { inputChannel = .single(0) }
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

    func inputChannelSelectionChanged() {
        guard microphoneEnabled, !busy, !isRecording, !isTestingMic,
              let input = inputDevice, let output = outputDevice else { return }
        let wasMonitoring = monitoring
        let selectedChannel = inputChannel
        let lowLat = lowLatencyMonitor
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.audio.startAsync(
                    input: input,
                    output: output,
                    channel: selectedChannel,
                    lowLatency: lowLat,
                    preferredBufferFrames: self.proModeEnabled ? self.proHardwareBufferFrames : 0,
                    preferredSampleRate: self.proModeEnabled ? self.proHardwareSampleRate : 0,
                    auInserts: self.proModeEnabled ? self.proAUHost.activeAudioUnits() : []
                )
                self.monitoring = wasMonitoring
                self.updateEffects()
                self.status = "已切换至 \(selectedChannel.label)。"
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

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
                try await audio.startAsync(
                    input: input,
                    output: output,
                    channel: inputChannel,
                    lowLatency: lowLatencyMonitor,
                    preferredBufferFrames: proModeEnabled ? proHardwareBufferFrames : 0,
                    preferredSampleRate: proModeEnabled ? proHardwareSampleRate : 0,
                    auInserts: proModeEnabled ? proAUHost.activeAudioUnits() : []
                )
                microphoneEnabled = true
                monitoring = false
                updateEffects()
                status = "麦克风已就绪。戴上耳机后可开启监听。"
            } catch is CancellationError {
                return
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func disableMicrophone() {
        guard !busy else { return }
        stopTakePlayback()
        monitoring = false
        audio.stop()
        microphoneEnabled = false
        meterStore.reset()
        status = L("麦克风已关闭。")
    }

    static let vocalPresets = ["自然人声", "温暖抒情", "清晰无混响", "舞台回声", "KTV 包厢", "原声干声"]

    static func presetVocalSettings(for value: String, gain: Float = 0.8, enabled: Bool = true) -> VocalSettings {
        switch value {
        case "温暖抒情":
            return VocalSettings(brightness: 0, compression: 0.45, reverb: 26, gain: gain, enabled: enabled,
                                 advanced: VocalTuning(warmth: 1.5, room: .hall))
        case "清晰无混响", "清晰干声":
            return VocalSettings(brightness: 3, compression: 0.25, reverb: 0, gain: gain, enabled: enabled,
                                 advanced: VocalTuning(lowCut: 95, warmth: -1, air: 1))
        case "舞台回声":
            return VocalSettings(brightness: 2, compression: 0.4, reverb: 20, gain: gain, enabled: enabled,
                                 advanced: VocalTuning(lowCut: 95, warmth: -1, air: 1, room: .hall, echo: 14, echoTimeMS: 260, echoFeedback: 30))
        case "KTV 包厢":
            return VocalSettings(brightness: 1.5, compression: 0.38, reverb: 28, gain: gain, enabled: enabled,
                                 advanced: VocalTuning(lowCut: 85, warmth: 1.5, air: 0.5, gateThreshold: -62, attackMS: 6, releaseMS: 130, room: .room, echo: 10, echoTimeMS: 210, echoFeedback: 24))
        case "原声干声":
            return VocalSettings(brightness: 0, compression: 0, reverb: 0, gain: gain, enabled: enabled,
                                 advanced: VocalTuning(lowCut: 40, warmth: 0, air: 0, gateThreshold: -70, attackMS: 5, releaseMS: 120, room: .room, echo: 0, echoTimeMS: 150, echoFeedback: 22))
        default:
            return VocalSettings(brightness: 2, compression: 0.35, reverb: 18, gain: gain, enabled: enabled,
                                 advanced: VocalTuning())
        }
    }

    static func matchedPresetName(for settings: VocalSettings) -> String? {
        let cur = settings.bounded
        for name in vocalPresets {
            let ref = presetVocalSettings(for: name, gain: cur.gain, enabled: cur.enabled).bounded
            if abs(cur.brightness - ref.brightness) < 0.05 &&
               abs(cur.compression - ref.compression) < 0.005 &&
               abs(cur.reverb - ref.reverb) < 0.5 &&
               abs(cur.tuning.lowCut - ref.tuning.lowCut) < 1 &&
               abs(cur.tuning.warmth - ref.tuning.warmth) < 0.05 &&
               abs(cur.tuning.air - ref.tuning.air) < 0.05 &&
               abs(cur.tuning.gateThreshold - ref.tuning.gateThreshold) < 0.5 &&
               abs(cur.tuning.attackMS - ref.tuning.attackMS) < 0.5 &&
               abs(cur.tuning.releaseMS - ref.tuning.releaseMS) < 1 &&
               cur.tuning.room == ref.tuning.room &&
               abs(cur.tuning.echo - ref.tuning.echo) < 0.5 &&
               abs(cur.tuning.echoTimeMS - ref.tuning.echoTimeMS) < 1 &&
               abs(cur.tuning.echoFeedback - ref.tuning.echoFeedback) < 0.5 {
                return name
            }
        }
        return nil
    }

    func selectPreset(_ value: String) {
        let normalized = (value == "清晰干声") ? "清晰无混响" : value
        preset = normalized
        let s = Self.presetVocalSettings(for: normalized, gain: monitorGain, enabled: monitorEffectsEnabled)
        brightness = s.brightness
        compression = s.compression
        reverb = s.reverb
        vocalTuning = s.tuning
    }

    func updateEffects() {
        audio.update(monitoring: monitoring && playingTakeID == nil, settings: monitorEffects)
        audio.updateProRack(enabled: proModeEnabled, settings: proRackSettings, effectsActive: monitorEffectsEnabled)
        if proAUHost.onChainChanged == nil {
            proAUHost.onChainChanged = { [weak self] in
                self?.applyProHardwareAudioSettings()
            }
        }
    }

    func applyProPreset(_ preset: ProRackSettings.PresetEntry) {
        proRackSettings = preset.settings
        status = "已切换专业机架预设：\(preset.name)"
    }

    func applyUserProPreset(_ preset: ProUserPreset) {
        proRackSettings = preset.settings
        if let auPlugins = preset.auPlugins {
            Task { @MainActor in
                let res = await self.proAUHost.restoreSlots(auPlugins)
                if !res.missing.isEmpty {
                    self.status = "已载入预设「\(preset.name)」（跳过未安装 AU：\(res.missing.joined(separator: "、"))）"
                } else if res.restored > 0 {
                    self.status = "已载入预设「\(preset.name)」并恢复 \(res.restored) 个 AU 插件及参数"
                } else {
                    self.status = "已载入自定义预设：\(preset.name)"
                }
            }
        } else {
            status = "已载入自定义预设：\(preset.name)"
        }
    }

    func applyProHardwareAudioSettings() {
        guard microphoneEnabled, !isRecording, !isTestingMic,
              let input = inputDevice, let output = outputDevice else { return }
        let wasMonitoring = monitoring
        let selectedChannel = inputChannel
        let lowLat = lowLatencyMonitor
        let bufFrames = proModeEnabled ? proHardwareBufferFrames : 0
        let sampleRate = proModeEnabled ? proHardwareSampleRate : 0
        let inserts = proModeEnabled ? proAUHost.activeAudioUnits() : []
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.audio.startAsync(
                    input: input,
                    output: output,
                    channel: selectedChannel,
                    lowLatency: lowLat,
                    preferredBufferFrames: bufFrames,
                    preferredSampleRate: sampleRate,
                    auInserts: inserts
                )
                self.monitoring = wasMonitoring
                self.updateEffects()
                self.objectWillChange.send()
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func scheduleProRackSettingsSave() {
        proRackSaveTask?.cancel()
        let snapshot = proRackSettings
        proRackSaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                QAEnvironment.defaults.set(data, forKey: "ktake.proRackSettings")
            }
        }
    }

    private func lowLatencyMonitorChanged() {
        persistMonitorPreferences()
        guard microphoneEnabled, !isRecording, !isTestingMic,
              let input = inputDevice, let output = outputDevice else { return }
        let wasMonitoring = monitoring
        let selectedChannel = inputChannel
        let lowLat = lowLatencyMonitor
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.audio.startAsync(
                    input: input,
                    output: output,
                    channel: selectedChannel,
                    lowLatency: lowLat,
                    preferredBufferFrames: self.proModeEnabled ? self.proHardwareBufferFrames : 0,
                    preferredSampleRate: self.proModeEnabled ? self.proHardwareSampleRate : 0,
                    auInserts: self.proModeEnabled ? self.proAUHost.activeAudioUnits() : []
                )
                self.monitoring = wasMonitoring
                self.updateEffects()
                self.objectWillChange.send()
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func persistMonitorPreferences(immediate: Bool = false) {
        let preferences = MonitorPreferences(
            preset: preset,
            effects: monitorEffects,
            lowLatencyMonitor: lowLatencyMonitor,
            monitorEffectsEnabled: monitorEffectsEnabled
        )
        monitorPrefsSaveTask?.cancel()
        if immediate {
            if let data = try? JSONEncoder().encode(preferences) {
                monitorDefaults.set(data, forKey: MonitorPreferences.key)
            }
            return
        }
        let defaults = monitorDefaults
        monitorPrefsSaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(preferences) {
                defaults.set(data, forKey: MonitorPreferences.key)
            }
        }
    }

    private func monitorParametersChanged() {
        updateEffects()
        persistMonitorPreferences()
    }

    private var monitorEffects: VocalSettings {
        VocalSettings(brightness: brightness, compression: compression, reverb: reverb,
                      gain: monitorGain, enabled: monitorEffectsEnabled, advanced: vocalTuning).bounded
    }

    var vocalSettings: VocalSettings {
        // Inherit the user's explicit vocal FX enable/bypass choice (e.g. OFF for external soundcard/rack passthrough),
        // while staying decoupled from whether headphone ear-monitoring is turned on.
        return monitorEffects
    }

    private static var allowedVideoContentTypes: [UTType] {
        var types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie]
        for ext in KtvMvService.allSupportedVideoExtensions.sorted() {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }

    func importVideo() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.allowedVideoContentTypes
        panel.allowsMultipleSelection = false
        panel.message = "选择本地 MV（支持 MP4、MOV、MKV、MPG、VOB、DAT、TS、FLV、AVI、WMV 等）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadVideo(url)
    }

    func loadVideo(_ url: URL) {
        guard !busy else { return }
        if accompanimentURL != nil { rebuildSong(videoURL: url, accompanimentURL: accompanimentURL, preservePlayback: true) }
        else { changePracticeSong(to: nil, videoURL: url, accompanimentURL: nil, keepUnassignedLyrics: !hasSong) }
    }

    func addWatchedFolder(_ url: URL) {
        guard let added = watchFolderStore.addFolder(url) else {
            showToast("所选路径不是有效文件夹。", kind: .error, seconds: 3.5)
            return
        }
        showToast("📂 已绑定自动监控文件夹「\(added.name)」，正在扫描…", kind: .info, seconds: 3.0)
        triggerWatchFolderScan(onlyFolderID: added.id, silent: false)
    }

    func triggerWatchFolderScan(onlyFolderID: UUID? = nil, silent: Bool = true, forceRescan: Bool = false) {
        guard !busy, let root = userLibraryRoot else { return }
        guard onlyFolderID != nil || watchFolderStore.enabledFolderCount > 0 else { return }
        if silent && onlyFolderID == nil && !forceRescan {
            let now = Date()
            if now.timeIntervalSince(lastSilentWatchScanAt) < 20 { return }
            lastSilentWatchScanAt = now
        }
        Task { [weak self] in
            guard let self else { return }
            let result = await self.watchFolderStore.scanEnabledFolders(
                userLibraryRoot: root,
                onlyFolderID: onlyFolderID,
                forceRescan: forceRescan
            )
            if result.prunedMissingCount > 0 && result.importedSongs.isEmpty {
                self.refreshLibraryAsync()
            }
            if !result.importedSongs.isEmpty {
                let importedIDs = Set(result.importedSongs.map(\.id))
                if !self.hiddenSongIDs.isDisjoint(with: importedIDs) {
                    try? self.saveHiddenSongs(self.hiddenSongIDs.subtracting(importedIDs))
                }
                self.refreshLibraryAsync()
                if let first = result.importedSongs.first {
                    self.didImportAccompaniment.send(first.id)
                }
                var msg = "📂 自动入库 \(result.importedSongs.count) 首新曲目"
                if result.skippedEncryptedCount > 0 {
                    msg += "（跳过 \(result.skippedEncryptedCount) 个加密文件）"
                }
                self.showToast(msg, kind: .success, seconds: 4.5)
                // Silent, non-blocking background auto-scrape (artist/cover/lyrics) while user can already sing immediately
                self.batchScrapeIncompleteSongs(targetSongs: result.importedSongs, userInitiated: false)
            } else if !silent, let summary = self.watchFolderStore.lastSummary {
                self.showToast(summary, kind: .info, seconds: 3.5)
            }
        }
    }

    func importAccompaniment() {
        guard !busy, !loadingMedia else { return }
        let chosen: [URL]
        if let qaURLs = QAEnvironment.dequeueOpenURLs() {
            chosen = qaURLs
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.audio] + Self.allowedVideoContentTypes
            panel.allowsMultipleSelection = true
            panel.message = "选择本地音频或 MV 视频（支持 MP3、FLAC、WAV、MP4、MOV、MKV、MPG、VOB、FLV 等）"
            guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
            chosen = panel.urls
        }
        if chosen.count == 1 {
            loadAccompaniment(chosen[0])
        } else {
            importLocalMediaFiles(chosen)
        }
    }

    func importLocalMediaFiles(_ urls: [URL]) {
        guard !busy, !loadingMedia, !urls.isEmpty else { return }
        guard let userLibraryRoot else {
            if let first = urls.first { loadAccompaniment(first) }
            return
        }
        loadingMedia = true
        status = "正在批量导入 \(urls.count) 个本地媒体文件…"
        loadTask?.cancel()
        let generation = UUID()
        loadingGeneration = generation
        loadTask = Task { [weak self] in
            var imported: [LibrarySong] = []
            var skippedEncrypted = 0
            var failed = 0
            for url in urls {
                if Task.isCancelled { break }
                if LibraryImporter.encryptedPlatformExtensions.contains(url.pathExtension.lowercased()) {
                    skippedEncrypted += 1
                    continue
                }
                do {
                    let song = try await LibraryImporter.addLocalMedia(url, root: userLibraryRoot, includeAdjacentLyrics: true)
                    imported.append(song)
                } catch {
                    failed += 1
                }
            }
            guard let self, !Task.isCancelled, self.loadingGeneration == generation else { return }
            self.loadingMedia = false
            if !imported.isEmpty {
                let ids = Set(imported.map(\.id))
                if !self.hiddenSongIDs.isDisjoint(with: ids) {
                    try? self.saveHiddenSongs(self.hiddenSongIDs.subtracting(ids))
                }
                self.refreshLibrary()
                if !self.isStageActivelyBusy,
                   let first = imported.first,
                   let lib = self.songLibraries[first.id],
                   let audio = try? lib.url(first.accompaniment) {
                    self.openLibrarySong(first, in: lib, audio: audio, importedFrom: urls.first)
                    self.didImportAccompaniment.send(first.id)
                }
                var msg = "已导入 \(imported.count) 首曲目到曲库"
                if skippedEncrypted > 0 { msg += "（跳过 \(skippedEncrypted) 个加密文件）" }
                else if failed > 0 { msg += "（\(failed) 个失败）" }
                if self.isStageActivelyBusy { msg += "，当前播放/录唱不受影响" }
                self.status = msg
                self.showToast(msg, kind: .success, seconds: 4.0)
                self.batchScrapeIncompleteSongs(targetSongs: imported, userInitiated: false)
            } else if skippedEncrypted > 0 {
                let msg = "所选文件为平台加密格式，请改用「舞台实时捕获开唱」。"
                self.status = msg
                self.showToast(msg, kind: .info, seconds: 5.0)
            } else {
                self.status = "未能导入所选文件。"
                self.showToast("未能导入所选媒体文件，请检查格式是否受支持。", kind: .error, seconds: 4.0)
            }
        }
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
                let song = try await LibraryImporter.addLocalMedia(
                    url, root: userLibraryRoot, includeAdjacentLyrics: true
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
                if self.isStageActivelyBusy {
                    self.status = "「\(song.title)」已加入曲库，当前播放/录唱不受影响。"
                    self.showToast("已加入曲库「\(song.title)」，当前播放/录唱不受影响", kind: .success, seconds: 3.5)
                } else if self.selectedSongID == song.id, self.accompanimentURL == audio {
                    self.status = "「\(song.title)」已在曲库中。"
                } else {
                    self.openLibrarySong(song, in: library, audio: audio, importedFrom: url)
                }
                self.didImportAccompaniment.send(song.id)
                self.batchScrapeIncompleteSongs(targetSongs: [song], userInitiated: false)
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
        let url: URL
        if let qaURL = QAEnvironment.dequeueOpenURL() {
            url = qaURL
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "lrc") ?? .text]
            panel.message = "选择带时间戳的 LRC 歌词"
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            url = picked
        }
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
        status = "已导入 \(parsed.lines.count) 行同步歌词。"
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
        setRawLyrics(parsed)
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
            return rawLyrics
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
            setRawLyrics(parsed)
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
            setRawLyrics(.empty)
            lyricsURL = nil
            savePracticeSettings()
            status = "已切回原版（无内置歌词）"
        }
    }

    func loadDroppedFile(_ url: URL) {
        loadDroppedFiles([url])
    }

    /// Handles drag-and-drop of one or multiple audio files, video files, `.lrc` lyrics, and folders onto KTake.
    /// Automatically pairs matching `.lrc` and `.mp4` MV files within the dropped set (and matches standalone
    /// `.lrc` drops against the current song or existing library entries).
    func loadDroppedFiles(_ urls: [URL]) {
        guard !busy, !loadingMedia, !urls.isEmpty else { return }
        let plan = LibraryImporter.planDroppedMediaBatch(urls)

        // 1. Bind any dropped folders as watched folders (does not block loose media files dropped alongside)
        for dir in plan.directories {
            addWatchedFolder(dir)
        }

        // 2. If only 1 single `.lrc` file (or plain text) was dropped and no audio/video, attach to current stage song
        if plan.items.isEmpty && plan.directories.isEmpty {
            if plan.unmatchedLyrics.count == 1 {
                loadLyrics(plan.unmatchedLyrics[0])
                return
            }
            if plan.unmatchedLyrics.count > 1, let root = userLibraryRoot {
                attachDroppedLyricsToExistingLibrary(plan.unmatchedLyrics, root: root)
                return
            }
            if !plan.encryptedFiles.isEmpty {
                let msg = "拖入的文件为平台加密格式（不支持直接解码），请在原软件播放并使用「舞台实时捕获」。"
                status = msg
                showToast(msg, kind: .info, seconds: 5.0)
                return
            }
            if let first = plan.unsupportedFiles.first {
                let type = try? first.resourceValues(forKeys: [.contentTypeKey]).contentType
                if type?.conforms(to: .plainText) == true {
                    loadLyrics(first)
                } else {
                    showToast("不支持的文件格式：\(first.lastPathComponent)", kind: .error, seconds: 3.5)
                }
            }
            return
        }

        guard !plan.items.isEmpty else { return }
        guard let userLibraryRoot else {
            if let first = plan.items.first {
                loadAccompaniment(first.primaryURL)
            }
            return
        }

        loadingMedia = true
        let totalItems = plan.items.count
        status = totalItems == 1
            ? "正在导入「\(plan.items[0].primaryURL.lastPathComponent)」…"
            : "正在批量识别并入库 \(totalItems) 首曲目…"
        loadTask?.cancel()
        let generation = UUID()
        loadingGeneration = generation
        loadTask = Task { [weak self] in
            var imported: [LibrarySong] = []
            var pairedLyricsCount = 0
            var pairedVideoCount = 0
            var failed = 0

            for (idx, item) in plan.items.enumerated() {
                if Task.isCancelled { break }
                if totalItems > 1 {
                    await MainActor.run {
                        guard let self, self.loadingGeneration == generation else { return }
                        self.status = "正在导入 \(idx + 1)/\(totalItems)：\(item.primaryURL.lastPathComponent)…"
                    }
                }
                do {
                    let song = try await LibraryImporter.addLocalMedia(
                        item.primaryURL,
                        root: userLibraryRoot,
                        includeAdjacentLyrics: true,
                        explicitLyricsURL: item.matchedLyricsURL,
                        pairedVideoURL: item.pairedVideoURL
                    )
                    imported.append(song)
                    if item.matchedLyricsURL != nil { pairedLyricsCount += 1 }
                    if item.pairedVideoURL != nil { pairedVideoCount += 1 }
                } catch {
                    failed += 1
                }
            }

            // Also try attaching any leftover unmatched `.lrc` files to existing library songs
            var attachedExtraLyrics = 0
            if !plan.unmatchedLyrics.isEmpty {
                attachedExtraLyrics = Self.matchAndAttachLyricsToCatalog(plan.unmatchedLyrics, root: userLibraryRoot)
            }

            guard let self, !Task.isCancelled, self.loadingGeneration == generation else { return }
            self.loadingMedia = false

            if !imported.isEmpty {
                let ids = Set(imported.map(\.id))
                if !self.hiddenSongIDs.isDisjoint(with: ids) {
                    try? self.saveHiddenSongs(self.hiddenSongIDs.subtracting(ids))
                }
                self.refreshLibrary()
                if !self.isStageActivelyBusy,
                   let first = imported.first,
                   let lib = self.songLibraries[first.id],
                   let audio = try? lib.url(first.accompaniment) {
                    self.openLibrarySong(first, in: lib, audio: audio, importedFrom: plan.items.first?.primaryURL)
                    self.didImportAccompaniment.send(first.id)
                }

                var details: [String] = []
                let totalLrc = pairedLyricsCount + attachedExtraLyrics
                if totalLrc > 0 { details.append("自动匹配 \(totalLrc) 份歌词") }
                if pairedVideoCount > 0 { details.append("合并 \(pairedVideoCount) 个 MV") }
                if !plan.encryptedFiles.isEmpty { details.append("跳过 \(plan.encryptedFiles.count) 个加密文件") }
                if failed > 0 { details.append("\(failed) 个失败") }
                let detailSuffix = details.isEmpty ? "" : "（\(details.joined(separator: "、"))）"
                let busySuffix = self.isStageActivelyBusy ? "，当前播放/录唱不受影响" : ""
                let msg = "已入库 \(imported.count) 首曲目\(detailSuffix)\(busySuffix)"
                self.status = msg
                self.showToast(msg, kind: .success, seconds: 4.5)
                self.batchScrapeIncompleteSongs(targetSongs: imported, userInitiated: false)
            } else if !plan.encryptedFiles.isEmpty {
                let msg = "所选文件为平台加密格式，请改用「舞台实时捕获开唱」。"
                self.status = msg
                self.showToast(msg, kind: .info, seconds: 5.0)
            } else {
                self.status = "未能导入拖入的文件。"
                self.showToast("未能导入拖入的媒体文件，请检查格式是否受支持。", kind: .error, seconds: 4.0)
            }
        }
    }

    private func attachDroppedLyricsToExistingLibrary(_ lyricURLs: [URL], root: URL) {
        let matchedCount = Self.matchAndAttachLyricsToCatalog(lyricURLs, root: root)
        if matchedCount > 0 {
            refreshLibrary()
            if let sid = selectedSongID, let updated = songs.first(where: { $0.id == sid }),
               let lrcRel = updated.lyrics, let lib = songLibraries[sid],
               let lrcURL = try? lib.url(lrcRel), lyrics.lines.isEmpty {
                loadLyrics(lrcURL)
            }
            let msg = "已为曲库中 \(matchedCount) 首歌曲自动匹配歌词"
            status = msg
            showToast(msg, kind: .success, seconds: 4.0)
        } else if let first = lyricURLs.first, hasSong {
            loadLyrics(first)
        } else {
            showToast("未在曲库中找到与拖入歌词匹配的歌曲。", kind: .info, seconds: 3.5)
        }
    }

    private nonisolated static func matchAndAttachLyricsToCatalog(_ lyricURLs: [URL], root: URL) -> Int {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path),
              let lib = try? SongLibrary(root: root) else { return 0 }
        let songs = lib.songs
        var matched = 0
        for url in lyricURLs {
            guard let data = try? Data(contentsOf: url),
                  let text = AudioMetadataReader.decodeSidecarText(data),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            let normStem = LyricMatcher.normalized(stem)
            let parsed = AudioMetadataReader.parseFilenameIdentity(stem)
            let tags = AudioMetadataReader.extractLRCHeaderTags(text)
            let targetTitle = LyricMatcher.normalized(tags.title?.isEmpty == false ? tags.title! : parsed.title)
            let targetArtist = LyricMatcher.normalized(
                (tags.artist.map { !AudioMetadataReader.isPlaceholderArtist($0) ? $0 : "" } ?? "")
                    .isEmpty ? (AudioMetadataReader.isPlaceholderArtist(parsed.artist) ? "" : parsed.artist) : (tags.artist ?? "")
            )
            let hit = songs.first { song in
                let sTitle = LyricMatcher.normalized(song.title)
                let sArtist = AudioMetadataReader.isPlaceholderArtist(song.artist) ? "" : LyricMatcher.normalized(song.artist)
                let sFull = LyricMatcher.normalized("\(song.artist) \(song.title)")
                if !normStem.isEmpty && (normStem == sTitle || normStem == sFull) { return true }
                if !targetTitle.isEmpty && targetTitle == sTitle {
                    if targetArtist.isEmpty || sArtist.isEmpty { return true }
                    return sArtist == targetArtist || sArtist.contains(targetArtist) || targetArtist.contains(sArtist)
                }
                return false
            }
            if let hit {
                let att = LyricAttachment(lrc: text, sourceURL: url.absoluteString)
                if (try? LibraryImporter.saveLyrics(songID: hit.id, attachment: att, status: "已自动匹配拖入歌词", root: root)) != nil {
                    matched += 1
                }
            }
        }
        return matched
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
        setRawLyrics(.empty); lyricsURL = nil; lyricDelay = 0; activeCustomLyricsId = nil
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
                mediaURL = song.videoURL
                let item = AVPlayerItem(asset: song.asset)
                let tap = await LivePitchAudioTap.attach(to: item, asset: song.asset, initialSemitones: desiredPitch)
                guard !Task.isCancelled, generation == loadingGeneration else { return }
                livePitchTap = tap
                if let liveID = liveStreamingSongID, liveID == selectedSongID,
                   let buf = activeProgressiveBuffer,
                   libraryAudioVersion(for: liveID) == .original {
                    buf.vocalBlend = stageVocalBlend
                    tap?.setProgressiveBacking(buf)
                    tap?.notifySeek(seconds: restoredPosition)
                } else {
                    await attachVocalOverlayIfNeeded(for: accompanimentURL, tap: tap, generation: generation, awaitImmediate: false)
                }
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
                                    let readySource: String = {
                                        if self.accompanimentURL != nil {
                                            let tag = self.selectedSongID.map { id -> String in
                                                let ver = self.libraryAudioVersion(for: id)
                                                return ver == .original ? L("原唱音频") : L(ver.label)
                                            } ?? L("原唱音频")
                                            return "\(tag) · \(self.pitchLabel)"
                                        }
                                        return L("正在使用 MV 原音轨。")
                                    }()
                                    self.status = hasAudio ? "\(L("歌曲已就绪。")) \(readySource)" : L("MV 没有音轨，请导入独立伴奏。")
                                    if completed {
                                        self.savePracticeSettings()
                                        self.configureLoopObserver()
                                        onReady?()
                                        if self.isLiveStreamingBacking,
                                           let liveID = self.liveStreamingSongID,
                                           liveID == self.selectedSongID,
                                           let buf = self.activeProgressiveBuffer {
                                            _ = self.startProgressivePlaybackIfReady(for: liveID, buffer: buf)
                                        }
                                    } else { onFailure?() }
                                    if completed && resumePlaying && !self.isPlaying { self.player.play(); self.isPlaying = true }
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
            guard !isFinalizing, !isRecordingLiveCapture else { return }
            if isRecordArmed || writer != nil || player.rate > 0 {
                clearRecordingArm()
                sealLiveSegmentIfNeeded()
                player.pause()
                isPlaying = false
                syncStreamingMVClock()
                isRecordingPaused = true
            } else {
                isRecordingPaused = false
                armRecording(at: position, continuingSession: true)
            }
            return
        }
        guard mediaReady, !busy, !loadingMedia else { return }
        invalidateCloudAutoOpen()
        stopTakePlayback()
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            syncStreamingMVClock()
            savePracticeSettings()
        } else {
            if loopEnabled, let range = practiceRange, !range.contains(position) {
                performSeek(to: range.start)
            } else if position >= duration - 0.15 { seek(to: 0) }
            player.play()
            isPlaying = true
            syncStreamingMVClock()
        }
    }

    func beginStageScrub() {
        guard isRecording && punchRange == nil && !isFinalizing && !isRecordingLiveCapture else { return }
        clearRecordingArm()
        sealLiveSegmentIfNeeded()
        player.pause()
        isPlaying = false
        syncStreamingMVClock()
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
        if liveStreamingSongID == selectedSongID {
            activeProgressiveBuffer?.notifySeek(frame: Int(max(0, target) * 44_100.0))
        }
        livePitchTap?.notifySeek(seconds: target)
        if isStreamingMV && streamingMVSongID == selectedSongID {
            streamingMVPlayer.seek(
                to: CMTime(seconds: max(0, target), preferredTimescale: Self.playbackTimescale),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        }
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
        invalidateCloudAutoOpen()
        let sameSongSeparating = separatingSongID != nil && separatingSongID == selectedSongID
        guard microphoneEnabled, audio.isRunning, !captureBusy, !isRecordArmed, !isPlayAlongActive,
              (!sameSongSeparating || isLiveBackingReadyForRecording) else { return }
        activeProgressiveBuffer?.setBackpressureEnabled(false)
        activeProgressiveBuffer?.muteOriginalFallbackWhenUnready = true
        if systemCapture.isCapturing {
            beginLiveCaptureRecording()
            return
        }
        if loadingMedia || pendingAudioVersion != nil || (hasSong && !mediaReady) { errorMessage = "请等待歌曲加载完成。"; return }
        let livePosition = player.currentTime().seconds
        var start = punchRange?.start ?? (mediaReady ? min(duration, max(0, player.rate > 0 && livePosition.isFinite ? livePosition : position)) : 0)
        if mediaReady, punchRange == nil, start >= max(0.5, duration - 0.5) {
            start = 0
            position = 0
            seek(to: 0)
        } else if mediaReady, start >= duration - 0.1 {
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
        if recordLeadIn == .immediate && punch == nil {
            beginRecording(at: start, continuingPlayback: false, continuingSession: continuingSession)
            return
        }
        let id = UUID()
        let usePreRollBacking = mediaReady && start >= 0.35
        let maxLead: Double = punch != nil ? 2.5 : (recordLeadIn == .five ? 5 : 3)
        let lead = min(maxLead, start)
        let preHandle: Double = (punch != nil && usePreRollBacking && lead >= 0.70)
            ? min(Self.punchCaptureHandleSec, lead - 0.15)
            : 0.0
        let captureStart = max(0, start - preHandle)
        recordArm = (id, start, captureStart, usePreRollBacking, continuingSession)
        isRecordArmed = true
        if usePreRollBacking {
            recordCountdown = max(1, Int(ceil(lead)))
            status = "准备进唱…"
            performSeek(to: start - lead) { [weak self] finished in
                guard let self, self.recordArm?.id == id else { return }
                guard finished else { self.cancelRecordPreparation(); return }
                self.recordBoundary = self.player.addBoundaryTimeObserver(
                    forTimes: [NSValue(time: CMTime(seconds: captureStart, preferredTimescale: 48_000))], queue: .main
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
        let startAt = arm.captureStart
        let showCountdownUntilPunch = (punch != nil && arm.captureStart < arm.start - 0.05)
        clearRecordingArm()
        if showCountdownUntilPunch {
            recordCountdown = 1
        }
        beginRecording(at: startAt, continuingPlayback: continuingPlayback, continuingSession: arm.continuingSession)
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
                let effectiveAccompanimentURL: URL? = {
                    if let sid = selectedSongID {
                        if isProgressiveBufferActive(for: sid), !liveStreamingPreferOriginal {
                            let ver = liveStreamingVersion ?? .fastRoformer
                            if let saved = extractedAccompaniments[sid]?[ver] { return saved }
                        }
                        // If user switched 原唱 -> 伴唱 during isRecordArmed countdown via inverse overlay, persist extracted backing
                        if stageVocalBlend < 0.99,
                           libraryAudioVersion(for: sid) == .original,
                           let targetBacking = preferredExtractedVersion(for: sid),
                           let saved = extractedAccompaniments[sid]?[targetBacking] {
                            return saved
                        }
                    }
                    // Avoid persisting ephemeral /tmp/ktake_audio_alias/ paths for external/watched-folder MP4s
                    if let acc = accompanimentURL, acc.path.contains("/ktake_audio_alias/"),
                       let sid = selectedSongID, let song = songs.first(where: { $0.id == sid }),
                       let lib = songLibraries[sid], let realURL = try? lib.url(song.accompaniment) {
                        return realURL
                    }
                    return accompanimentURL
                }()
                let rawOriginalMixURL = punch?.take.originalMixPath.map { URL(fileURLWithPath: $0) }
                    ?? originalMix(for: effectiveAccompanimentURL, songID: selectedSongID)
                let persistedOriginalMixPath: String? = {
                    guard let orig = rawOriginalMixURL else { return nil }
                    if orig.path.contains("/ktake_audio_alias/"),
                       let sid = selectedSongID, let song = songs.first(where: { $0.id == sid }),
                       let lib = songLibraries[sid], let realURL = try? lib.url(song.accompaniment) {
                        return realURL.path
                    }
                    return orig.path
                }()
                let created = Take(id: id, createdAt: Date(), filename: name,
                                   songName: punch?.take.songName ?? (hasSong ? songTitle : "自由录音"),
                                   mediaPath: mediaURL?.path, videoStartSeconds: start,
                                   duration: 0, sampleRate: format.sampleRate, interrupted: true, issue: "录音未正常完成",
                                   accompanimentPath: effectiveAccompanimentURL?.path, lyricsPath: lyricsURL?.path,
                                   pitchSemitones: semitones, librarySongID: punch?.take.librarySongID ?? selectedSongID,
                                   backingVolume: videoVolume, hasBacking: installedSong?.hasAudio == true && mediaReady,
                                   parentTakeID: punch?.take.id, punchRange: punch?.sourceRange,
                                   punchLyricSnippet: punch?.lyricSnippet,
                                   recordedLyricDelay: lyricDelay, recordedEffects: vocalSettings,
                                   recordedProMode: proModeEnabled, recordedProRack: proRackSettings,
                                   originalMixPath: persistedOriginalMixPath)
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
                accumulatedRecordingSeconds = 0
                recordingSeconds = 0
            }
            activeSegmentRecordStarted = Date()
            self.writer = writer
            audio.bridge.writer = writer
            isRecording = true
            isRecordingPaused = false
            if mediaReady {
                let anchor = CMClockGetTime(CMClockGetHostTimeClock())
                let live = player.currentTime().seconds
                let tapLatency = livePitchTap?.currentLatencySeconds ?? 0
                let ioLatency = audio.captureLatencyCompensationSeconds
                let totalLatency = min(0.85, max(0, tapLatency + ioLatency))
                player.automaticallyWaitsToMinimizeStalling = false
                if let range = punchRange {
                    let stopAt = min(duration, range.end + Self.punchCaptureHandleSec)
                    player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: stopAt, preferredTimescale: 48_000)
                }
                if continuingPlayback {
                    let anchorSong = live.isFinite ? live : start
                    recordingAnchor = (anchor, anchorSong, totalLatency)
                    liveSegmentStartSongSec = anchorSong
                } else {
                    // Schedule slightly in the future so AVPlayer prerolls cleanly instead of starting late behind a past hostTime.
                    let scheduledHost = CMTimeAdd(anchor, CMTime(seconds: 0.12, preferredTimescale: 48_000))
                    recordingAnchor = (scheduledHost, start, totalLatency)
                    liveSegmentStartSongSec = start
                    player.setRate(1, time: CMTime(seconds: start, preferredTimescale: 48_000), atHostTime: scheduledHost)
                }
                isPlaying = true
            } else {
                recordingAnchor = nil
                liveSegmentStartSongSec = acapellaCursorSec
            }
            refreshLiveRecordedRanges()
            if punch == nil {
                status = "正在录唱"
            } else if recordCountdown != nil {
                status = "准备进唱…"
            } else {
                status = "正在补录，到 B 点自动结束。"
            }
        } catch {
            player.pause()
            isPlaying = false
            errorMessage = "无法开始录音：\(error.localizedDescription)"
        }
    }

    private func pauseRecordingClock() {
        if let segStart = activeSegmentRecordStarted {
            accumulatedRecordingSeconds += max(0, Date().timeIntervalSince(segStart))
            activeSegmentRecordStarted = nil
        }
        recordingSeconds = accumulatedRecordingSeconds
    }

    private func sealLiveSegmentIfNeeded() {
        pauseRecordingClock()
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
        // Advance acapella cursor synchronously using wall-clock elapsed duration so immediate pause/resume never overlaps segment 1
        if !mediaReady {
            let approxElapsed = max(0, accumulatedRecordingSeconds - acapellaCursorSec)
            if approxElapsed > 0.05 {
                acapellaCursorSec = max(acapellaCursorSec, fallbackStart + approxElapsed)
            }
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
                // Preserve negative pre-roll/latency offset (e.g. -0.15s at song 0:00) so vocal aligns sample-accurately with backing.
                if delta.isFinite { startSong = anchor.song + delta - anchor.latencySec }
            }
            if dur >= 0.08 {
                let seg = RecordedSegmentFile(url: segURL, startSongSec: startSong, durationSec: dur, sampleRate: rate)
                self.sealedSegments.append(seg)
                self.acapellaCursorSec = max(self.acapellaCursorSec, seg.endSongSec)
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

    private func beginLiveCaptureRecording() {
        guard microphoneEnabled, audio.isRunning, let format = audio.captureFormat else {
            errorMessage = "麦克风未就绪，请重新启用后再录制。"
            return
        }
        stopPracticeLoop()
        stopTakePlayback()
        player.pause()
        isPlaying = false
        do {
            try StorageLocations.requireDataDirectory(for: takesDirectory)
            try FileManager.default.createDirectory(at: takesDirectory, withIntermediateDirectories: true)
            let id = UUID()
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let name = "Take-\(stamp.string(from: Date()))-\(id.uuidString.prefix(6)).wav"
            let title = systemCapture.activeSongTitle.isEmpty ? "实时捕获录唱" : systemCapture.activeSongTitle
            let created = Take(
                id: id,
                createdAt: Date(),
                filename: name,
                songName: title,
                mediaPath: nil,
                videoStartSeconds: 0,
                duration: 0,
                sampleRate: format.sampleRate,
                interrupted: true,
                issue: "录音未正常完成",
                accompanimentPath: nil,
                lyricsPath: nil,
                pitchSemitones: systemCapture.livePitchSemitones,
                librarySongID: nil,
                backingVolume: systemCapture.liveMonitorVolume,
                hasBacking: true,
                parentTakeID: nil,
                punchRange: nil,
                recordedLyricDelay: 0,
                recordedEffects: vocalSettings,
                recordedProMode: proModeEnabled,
                recordedProRack: proRackSettings,
                originalMixPath: nil
            )
            try created.save(in: takesDirectory)
            let targetURL = created.url(in: takesDirectory)
            let writer = try RecordingWriter(url: targetURL, format: format)
            try systemCapture.beginTakeBackingRecording(in: takesDirectory, takeID: id)
            activeTake = created
            recordStarted = Date()
            accumulatedRecordingSeconds = 0
            activeSegmentRecordStarted = Date()
            recordingSeconds = 0
            self.writer = writer
            audio.bridge.writer = writer
            isRecording = true
            isRecordingLiveCapture = true
            isRecordingPaused = false
            status = "正在同步录唱实时伴奏：「\(title)」"
            showToast("🎙 已开始录唱，将自动同步保存当前实时伴奏轨", kind: .info, seconds: 3.0)
        } catch {
            systemCapture.cancelTakeBackingRecording()
            errorMessage = "无法开始实时录唱：\(error.localizedDescription)"
        }
    }

    func startLiveCaptureClipRecording(includeVideo: Bool) {
        do {
            try systemCapture.startArchiveClipRecording(includeVideo: includeVideo)
            showToast(
                includeVideo && systemCapture.hasLiveVideo
                    ? "🎬 已开始录制音视频片段，随时点「存片段」归档入库"
                    : "🎙 已开始录制纯音频片段，随时点「存片段」归档入库",
                kind: .info,
                seconds: 3.5
            )
        } catch {
            errorMessage = "无法开始片段录制：\(error.localizedDescription)"
        }
    }

    func saveLiveCaptureClipToLibrary() {
        Task {
            do {
                let title = systemCapture.activeSongTitle
                let artist = systemCapture.activeArtist
                let output = try await systemCapture.finishArchiveClipRecording()
                defer { systemCapture.cleanupStaging(for: output) }
                guard let root = userLibraryRoot else { return }
                let stamp = DateFormatter()
                stamp.dateFormat = "HHmmss"
                let baseTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalTitle = baseTitle.isEmpty ? "捕获片段 \(stamp.string(from: Date()))" : baseTitle
                let finalArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "外部捕获" : artist
                var song = try LibraryImporter.add(
                    file: output.audioURL,
                    title: finalTitle,
                    artist: finalArtist,
                    sourceURL: nil,
                    root: root,
                    attachment: nil,
                    markAsAccompaniment: false
                )
                if let vid = output.videoURL {
                    song = (try? LibraryImporter.attachVideo(vid, to: song.id, root: root).song) ?? song
                }
                refreshLibrary()
                showToast(
                    output.videoURL != nil
                        ? "✅ 已将音视频片段「\(song.title)」保存到曲库（实时捕获继续运行）"
                        : "✅ 已将音频片段「\(song.title)」保存到曲库（实时捕获继续运行）",
                    kind: .success,
                    seconds: 4.0
                )
            } catch {
                errorMessage = "保存片段失败：\(error.localizedDescription)"
            }
        }
    }

    func stopLiveCaptureAndArchive() {
        Task {
            if isRecordingLiveCapture {
                await withCheckedContinuation { cont in
                    stopRecording { cont.resume() }
                }
            }
            do {
                let title = systemCapture.activeSongTitle
                let artist = systemCapture.activeArtist
                let output = try await systemCapture.stopAndFinalize()
                defer { systemCapture.cleanupStaging(for: output) }
                try await importCapturedSystemMedia(
                    audioURL: output.audioURL,
                    videoURL: output.videoURL,
                    title: title,
                    artist: artist,
                    durationSec: output.durationSec,
                    autoLiveVocalRemoval: false
                )
            } catch {
                errorMessage = "归档实时捕获失败：\(error.localizedDescription)"
            }
        }
    }

    func stopLiveCaptureAndDiscard() {
        guard !isExitingLiveCapture, !isFinalizing else { return }
        isExitingLiveCapture = true
        Task { @MainActor in
            defer { self.isExitingLiveCapture = false }
            if self.isRecordingLiveCapture {
                await withCheckedContinuation { cont in
                    self.stopRecording { cont.resume() }
                }
            }
            await self.systemCapture.cancelAndDiscard()
            self.status = "已退出舞台实时捕获。"
        }
    }

    func requestStopRecording() {
        if isRecordArmed && !isRecording {
            cancelRecordPreparation()
            return
        }
        guard isRecording else { return }
        if isRecordingLiveCapture {
            stopRecording()
            return
        }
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
        syncStreamingMVClock()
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
        syncStreamingMVClock()
        isRecording = false
        if isRecordingLiveCapture {
            isRecordingLiveCapture = false
            systemCapture.cancelTakeBackingRecording()
        }
        isRecordingPaused = false
        accumulatedRecordingSeconds = 0
        activeSegmentRecordStarted = nil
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
        activeProgressiveBuffer?.muteOriginalFallbackWhenUnready = false
        recordingSessionID = nil
        status = "已取消本次录唱。"
    }

    func restartRecordingSession() {
        let wasLiveCapture = isLiveCapturingStage || systemCapture.isCapturing
        discardRecordingSession()
        if !wasLiveCapture && mediaReady {
            position = 0
            seek(to: 0)
        }
        startRecording()
    }

    func stopRecording(interrupted: Bool = false, reason: String? = nil, completion: (() -> Void)? = nil) {
        showFinishRecordConfirm = false
        clearRecordingArm()
        guard isRecording, let takeTemplate = activeTake else { completion?(); return }

        if isRecordingLiveCapture, let directWriter = writer {
            isRecording = false
            isRecordingLiveCapture = false
            isRecordingPaused = false
            isFinalizing = true
            audio.bridge.writer = nil
            self.writer = nil
            activeTake = nil
            var take = takeTemplate
            directWriter.finish { [weak self] result in
                guard let self else { completion?(); return }
                Task { @MainActor in
                    let backing = await self.systemCapture.finishTakeBackingRecording()
                    let dur = Double(result.frames) / max(1.0, take.sampleRate)
                    let destURL = take.url(in: self.takesDirectory)
                    let metaURL = destURL.deletingPathExtension().appendingPathExtension("json")
                    if dur < 0.3 {
                        try? FileManager.default.removeItem(at: destURL)
                        try? FileManager.default.removeItem(at: metaURL)
                        if let b = backing {
                            try? FileManager.default.removeItem(at: b.instURL)
                            try? FileManager.default.removeItem(at: b.origURL)
                            if let v = b.videoURL { try? FileManager.default.removeItem(at: v) }
                        }
                        self.isFinalizing = false
                        self.status = "录音时间过短，未保存。"
                        completion?()
                        return
                    }
                    take.duration = dur
                    take.videoStartSeconds = 0
                    if let firstVocal = result.firstHostTime, let firstBacking = backing?.firstHostTime {
                        let hostDelta = CMTimeSubtract(
                            CMClockMakeHostTimeFromSystemUnits(firstVocal),
                            CMClockMakeHostTimeFromSystemUnits(firstBacking)
                        ).seconds
                        let lat = self.audio.captureLatencyCompensationSeconds + (backing?.stretchLatencySec ?? 0)
                        let aligned = hostDelta - lat
                        take.captureSongSeconds = (aligned.isFinite && abs(aligned) <= 1.5) ? aligned : 0
                    } else {
                        take.captureSongSeconds = 0
                    }
                    take.accompanimentPath = backing?.instURL.path
                    take.originalMixPath = backing?.origURL.path
                    take.mediaPath = backing?.videoURL?.path
                    if take.lyricsPath == nil, let lrcPath = self.lyricsURL?.path {
                        take.lyricsPath = lrcPath
                    }
                    take.hasBacking = (backing != nil)
                    take.interrupted = interrupted || result.issue != nil
                    take.issue = result.issue ?? (interrupted ? (reason ?? "录音已提前结束。") : nil)
                    do {
                        try take.save(in: self.takesDirectory)
                    } catch {
                        self.errorMessage = "音频已保存，但录音信息保存失败：\(error.localizedDescription)"
                    }
                    self.takes = Take.loadAll(in: self.takesDirectory)
                    self.isFinalizing = false
                    let hasVid = backing?.videoURL != nil
                    self.status = hasVid
                        ? "实时录唱「\(take.songName)」已保存（含伴奏与画面），可在左侧「我的录音」回听、修音与导出。"
                        : "实时录唱「\(take.songName)」已保存，可在左侧「我的录音」回听、修音与导出。"
                    self.showToast(
                        hasVid ? "🎙 实时录唱已保存至「我的录音」（含同步伴奏与画面）" : "🎙 实时录唱已保存至「我的录音」（含同步伴奏轨）",
                        kind: .success,
                        seconds: 4.5
                    )
                    completion?()
                }
            }
            return
        }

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
                    if delta.isFinite { take.captureSongSeconds = anchor.song + delta - anchor.latencySec }
                }
                take.interrupted = interrupted || result.issue != nil || result.frames == 0
                take.issue = result.issue ?? (result.frames == 0 ? "没有收到麦克风音频，请检查设备和输入通道。" : interrupted ? reason ?? "音频设备发生变化，录音已提前结束。" : nil)
                let draftURL = take.url(in: self.takesDirectory)
                let metaURL = draftURL.deletingPathExtension().appendingPathExtension("json")
                // Remove provisional JSON written at start — only persist once user confirms!
                try? FileManager.default.removeItem(at: metaURL)
                self.isFinalizing = false
                if result.frames == 0 || take.duration < 0.25 {
                    try? FileManager.default.removeItem(at: draftURL)
                    if let issue = take.issue { self.errorMessage = issue }
                    else { self.status = "重录时长过短，请重新录制选中片段。" }
                    if let start = self.punchRange?.start { self.performSeek(to: start) }
                    completion?()
                    return
                }
                if let activePunch = self.punch, let activeSongRange = self.punchRange {
                    self.pendingPunchCapture = PendingPunchCapture(
                        parentTake: activePunch.take,
                        draftTake: take,
                        draftURL: draftURL,
                        sourceRange: activePunch.sourceRange,
                        songRange: activeSongRange,
                        lyricSnippet: activePunch.lyricSnippet
                    )
                    self.status = "重录完成（\(String(format: "%.1f", take.duration))s），试听后可确认保存或重录。"
                } else {
                    do { try take.save(in: self.takesDirectory) } catch { self.errorMessage = "音频已保存，但录音信息保存失败：\(error.localizedDescription)" }
                    self.takes = Take.loadAll(in: self.takesDirectory)
                    self.restorePunchWorkspace()
                }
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
        syncStreamingMVClock()
        activeTake = nil
        activeProgressiveBuffer?.muteOriginalFallbackWhenUnready = false
        let earlyStopLiveBuf: MacProgressiveBackingBuffer? = (isLiveStreamingBacking && liveStreamingSongID == takeTemplate.librarySongID && !liveStreamingPreferOriginal) ? activeProgressiveBuffer : nil
        let earlyStopSongID = takeTemplate.librarySongID
        // Pre-register backfill take ID on MainActor BEFORE spawning detached compositing so
        // live separation finishing during compositing never misses this take!
        if earlyStopLiveBuf != nil, let sid = earlyStopSongID {
            pendingLiveBackfillTakeIDs[sid, default: []].append(takeTemplate.id)
        }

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
            let liveLineSummaries = self.scoreEngine.lineScoreSummaries(lyrics: self.lyrics, lyricDelaySec: self.lyricDelay)
            let lyricsCopy = self.lyrics
            let lyricDelayCopy = self.lyricDelay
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
                        var finalLines: [TakeLineScore]? = liveLineSummaries.isEmpty ? nil : liveLineSummaries
                        if finalScore == nil,
                           let offline = SingingScoreEngine.evaluateOffline(
                               vocalURL: destURL,
                               captureSongSec: composed.captureSongSec,
                               pitchSemitones: take.pitchSemitones ?? 0,
                               guide: activeGuide,
                               lyrics: lyricsCopy,
                               lyricDelaySec: lyricDelayCopy
                           ) {
                            finalScore = offline.score
                            finalGrade = offline.grade
                            if !offline.lineScores.isEmpty { finalLines = offline.lineScores }
                        }
                        take.score = finalScore
                        take.grade = finalGrade
                        take.lineScores = finalLines
                        var backfilledTakeID: UUID? = nil
                        // If user stopped recording early while live accompaniment is still extracting,
                        // write a fast snapshot WAV (< 30ms) covering the recorded range so Take Review /
                        // AutoMix / Export immediately get pure accompaniment & reference vocals!
                        if let liveBuf = earlyStopLiveBuf,
                           let snap = liveBuf.snapshotStems(upToSec: max(composed.captureSongSec + composed.durationSec + 2.5, 4.0)) {
                            let snapInst = takesDir.appendingPathComponent(".take-live-\(take.id.uuidString).wav")
                            let snapVoc = AccompanimentExtractor.referenceVocalURL(for: snapInst)
                            if (try? AccompanimentExtractor.writeStereoWav(left: snap.instL, right: snap.instR, to: snapInst)) != nil {
                                _ = try? AccompanimentExtractor.writeStereoWav(left: snap.vocL, right: snap.vocR, to: snapVoc)
                                if take.originalMixPath == nil { take.originalMixPath = take.accompanimentPath }
                                take.accompanimentPath = snapInst.path
                                backfilledTakeID = take.id
                            }
                        }
                        try take.save(in: takesDir)
                        let allTakes = Take.loadAll(in: takesDir)
                        let wasInterrupted = take.interrupted
                        let finalIssue = take.issue
                        let savedScore = finalScore
                        let savedGrade = finalGrade
                        await MainActor.run {
                            if let tid = backfilledTakeID, let sid = earlyStopSongID {
                                if let finalDest = self.extractedAccompaniments[sid]?[self.liveStreamingVersion ?? .fastRoformer],
                                   FileManager.default.fileExists(atPath: finalDest.path) {
                                    // Live separation finished while we were compositing — upgrade immediately!
                                    var upgraded = Take.loadAll(in: takesDir)
                                    if let idx = upgraded.firstIndex(where: { $0.id == tid }) {
                                        let oldSnap = upgraded[idx].accompanimentPath
                                        upgraded[idx].accompanimentPath = finalDest.path
                                        try? upgraded[idx].save(in: takesDir)
                                        if let old = oldSnap, URL(fileURLWithPath: old).lastPathComponent.hasPrefix(".take-live-") {
                                            try? FileManager.default.removeItem(atPath: old)
                                            try? FileManager.default.removeItem(at: AccompanimentExtractor.referenceVocalURL(for: URL(fileURLWithPath: old)))
                                        }
                                        self.takes = upgraded
                                    } else {
                                        self.takes = allTakes
                                    }
                                    self.pendingLiveBackfillTakeIDs[sid]?.removeAll { $0 == tid }
                                } else {
                                    if self.pendingLiveBackfillTakeIDs[sid]?.contains(tid) != true {
                                        self.pendingLiveBackfillTakeIDs[sid, default: []].append(tid)
                                    }
                                    self.takes = allTakes
                                }
                            } else {
                                if let sid = earlyStopSongID {
                                    self.pendingLiveBackfillTakeIDs[sid]?.removeAll { $0 == takeTemplate.id }
                                }
                                self.takes = allTakes
                            }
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
        guard !busy, !isLiveCapturingStage else { return }
        if playingTakeID == take.id { stopTakePlayback(); return }
        guard let output = outputDevice else { errorMessage = "没有可用的音频输出设备。"; return }
        stopTakePlayback()
        player.pause(); isPlaying = false
        let settings = take.quickPlaybackEffects(fallback: vocalSettings)
        takePlaybackRestoresMonitoring = monitoring
        monitoring = false
        do {
            playingTakeID = take.id
            if take.isFinishedMix == true {
                try takePlayer.play(url: take.url(in: takesDirectory), outputUID: output.uid) { [weak self] error in
                    self?.stopTakePlayback()
                    if let error { self?.errorMessage = error.localizedDescription }
                }
                status = "正在回听外部成品。"
            } else {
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
            }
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

    func muxExternalVideoWithSong(
        videoURL: URL,
        song: LibrarySong,
        targetMode: ExternalMvTargetMode,
        shortStrategy: ExternalMvShortVideoStrategy,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> LibrarySong {
        guard let root = userLibraryRoot else {
            throw AppFailure(message: "曲库目录尚未初始化。")
        }
        guard let audioURL = availableLibraryAudio(for: song) else {
            throw AppFailure(message: "找不到「\(song.title)」的原音频文件，请先确保歌曲已缓存到本地。")
        }
        let library = songLibraries[song.id]
        let selectedActiveLrc: URL? = (selectedSongID == song.id)
            ? self.lyricsURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            : nil
        let practiceLrc: URL? = practice.songs["song:\(song.id)"]?.lyricsPath
            .flatMap { path -> URL? in
                guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
                return URL(fileURLWithPath: path)
            }
        let manualLrc = savedSearchLyricsURL(key: "song:\(song.id)")
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let songLrc = song.lyrics.flatMap { try? library?.url($0) }
        let lyricsURL = selectedActiveLrc ?? practiceLrc ?? manualLrc ?? songLrc

        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-mux-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        let muxed = try await Task.detached(priority: .userInitiated) {
            try await ExternalMvMuxService.mux(
                videoURL: videoURL,
                audioURL: audioURL,
                outputURL: tempOut,
                shortStrategy: shortStrategy,
                onProgress: onProgress
            )
        }.value

        let resultSong: LibrarySong
        if targetMode == .replaceInPlace {
            resultSong = try await Task.detached(priority: .userInitiated) {
                try ExternalMvMuxService.attachMuxedMVInPlace(muxedFile: muxed.outputURL, to: song.id, root: root).song
            }.value
        } else {
            resultSong = try await Task.detached(priority: .userInitiated) {
                try ExternalMvMuxService.saveMuxedMVAsNewSong(
                    muxedFile: muxed.outputURL,
                    sourceSong: song,
                    sourceLyricsURL: lyricsURL,
                    durationSec: muxed.durationSec,
                    root: root
                ).song
            }.value
        }

        refreshLibrary()
        if targetMode == .replaceInPlace, selectedSongID == song.id {
            selectSong(song.id)
        }
        let actionLabel = targetMode == .saveAsNewSong ? "已另存为新 MV 曲目" : (song.video != nil ? "已替换 MV 画面" : "已增加 MV 画面")
        status = "\(actionLabel)：「\(resultSong.title)」。"
        showToast("\(actionLabel)「\(resultSong.title)」", kind: .success, seconds: 3.5)
        return resultSong
    }

    func importExternalTake(
        from sourceURL: URL,
        associatedSong song: LibrarySong?,
        mode: ExternalTakeImportMode,
        note: String?
    ) async throws -> Take {
        let takesDir = takesDirectory
        var songName = "清唱"
        var librarySongID: String? = nil
        var accompanimentPath: String? = nil
        var originalMixPath: String? = nil
        var mediaPath: String? = nil
        var lyricsPath: String? = nil

        if let song {
            songName = song.displayName
            librarySongID = song.id
            let library = songLibraries[song.id]
            let origAudio = availableLibraryAudio(for: song)
            if mode == .dryVocal {
                originalMixPath = origAudio?.path
                if let bestVer = preferredExtractedVersion(for: song.id),
                   let extURL = extractedAccompaniments[song.id]?[bestVer],
                   FileManager.default.isReadableFile(atPath: extURL.path) {
                    accompanimentPath = extURL.path
                } else {
                    accompanimentPath = origAudio?.path
                }
            }
            // Bind MV video (for both dryVocal and finishedMix) or audio path fallback (for dryVocal)
            let mvURL: URL? = {
                if let compat = song.mvCompatVideo,
                   let u = try? library?.url(compat),
                   FileManager.default.isReadableFile(atPath: u.path) {
                    return u
                }
                if let vid = song.video,
                   let u = try? library?.url(vid),
                   FileManager.default.isReadableFile(atPath: u.path) {
                    return u
                }
                return nil
            }()
            mediaPath = mvURL?.path ?? (mode == .dryVocal ? origAudio?.path : nil)
            // Resolve lyrics (manual override > song lyrics)
            let manualLrc = savedSearchLyricsURL(key: "song:\(song.id)")
            let songLrc = song.lyrics.flatMap { try? library?.url($0) }
            lyricsPath = (manualLrc ?? songLrc)?.path
        }

        let descriptor = ExternalTakeImporter.ImportDescriptor(
            sourceURL: sourceURL,
            takesDirectory: takesDir,
            mode: mode,
            songName: songName,
            librarySongID: librarySongID,
            accompanimentPath: accompanimentPath,
            originalMixPath: originalMixPath,
            mediaPath: mediaPath,
            lyricsPath: lyricsPath,
            note: note
        )
        let created = try await Task.detached(priority: .userInitiated) {
            try ExternalTakeImporter.importTake(descriptor)
        }.value

        takes = Take.loadAll(in: takesDir)
        let modeLabel = mode == .finishedMix ? "已混音成品" : "纯人声干声"
        status = "已导入外部录音「\(created.songName)」（\(modeLabel)）。"
        showToast("已导入「\(created.songName)」至我的录音", kind: .success, seconds: 3.5)
        return created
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
        guard !busy, !loadingMedia, !isLiveCapturingStage, take.duration > 0, takes.contains(where: { $0.id == take.id }) else { return nil }
        let isFinished = take.isFinishedMix == true
        var settings = isFinished ? VocalSettings(enabled: false) : (take.reviewEffects?.bounded ?? take.recordedEffects?.bounded ?? vocalSettings)
        if !isFinished && take.reviewEffects == nil && take.recordedEffects == nil {
            settings.reverb = take.quickPlaybackEffects(fallback: settings).reverb
            settings.enabled = settings.reverb > 0
        }
        stopTakePlayback()
        player.pause()
        isPlaying = false
        savePracticeSettings()
        takeReviewRestoresMonitoring = monitoring
        takeReviewActive = true
        activeProgressiveBuffer?.setPausedForReview(true)
        monitoring = false
        let versions = isFinished ? [] : takes.compactMap { child -> TakePatch? in
            guard child.parentTakeID == take.id, child.duration > 0, let range = child.punchRange, range.isValid else { return nil }
            return TakePatch(take: child, url: child.url(in: takesDirectory), range: range)
        }
        let savedOriginal = isFinished ? nil : take.originalMixPath.map { Take.recordedMediaURL($0) }
            .flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }
        let backing = isFinished ? nil : (take.accompanimentPath ?? take.mediaPath).map { Take.recordedMediaURL($0) }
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
        if !isFinished, let song = resolvedSong {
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
        if !isFinished, let backing, take.hasBacking != false {
            let stdBacking = backing.resolvingSymlinksInPath().standardizedFileURL.path
            if !seenPaths.contains(stdBacking), FileManager.default.isReadableFile(atPath: backing.path) {
                addOption(id: "recorded", label: "录制时音轨", url: backing, isOriginal: false)
            }
        }
        let initialBackingID: String?
        if !isFinished, let backing {
            let stdBacking = backing.resolvingSymlinksInPath().standardizedFileURL.path
            initialBackingID = backingOptions.first {
                $0.url.resolvingSymlinksInPath().standardizedFileURL.path == stdBacking
            }?.id ?? backingOptions.first?.id
        } else {
            initialBackingID = isFinished ? nil : backingOptions.first?.id
        }
        let original = isFinished ? nil : (savedOriginal
            ?? backingOptions.first(where: { $0.isOriginal })?.url
            ?? originalMix(for: backing, songID: resolvedSong?.id ?? take.librarySongID))
        let isolated = isFinished ? nil : (backing.flatMap(readableReferenceVocal(for:))
            ?? backingOptions.compactMap(\.referenceVocalURL).first)
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "mpg", "mpeg"]
        func readableVideo(_ url: URL?) -> URL? {
            guard let url, videoExts.contains(url.pathExtension.lowercased()),
                  FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return url
        }
        let mediaVideo = readableVideo(take.mediaPath.map { Take.recordedMediaURL($0) })
        let songVideoURL = resolvedSong.flatMap { song -> URL? in
            if let compat = song.mvCompatVideo,
               let compatURL = try? songLibraries[song.id]?.url(compat),
               FileManager.default.isReadableFile(atPath: compatURL.path) {
                return compatURL
            }
            return song.video.flatMap { try? songLibraries[song.id]?.url($0) }
        }
        let songVideo = readableVideo(songVideoURL)
        let reviewVideoURL = mediaVideo ?? songVideo
        let reviewVideoLabel: String
        if let v = reviewVideoURL {
            reviewVideoLabel = v.lastPathComponent.hasPrefix(".livecap-vid-") ? "录屏画面" : "MV 画面"
        } else {
            reviewVideoLabel = ""
        }
        return TakeReviewRequest(take: take, vocalURL: take.url(in: takesDirectory), outputUID: outputDevice?.uid,
                                 versions: versions, microphoneReady: microphoneEnabled && audio.isRunning,
                                 reviewEffects: settings,
                                 initialProMode: isFinished ? false : (take.reviewProMode ?? take.recordedProMode ?? proModeEnabled),
                                 initialProRack: take.reviewProRack ?? take.recordedProRack ?? proRackSettings,
                                 recordedProMode: take.recordedProMode,
                                 recordedProRack: take.recordedProRack,
                                 originalMixURL: original, referenceVocalURL: isolated,
                                 backingOptions: backingOptions, initialBackingID: initialBackingID,
                                 songArtist: resolvedSong?.artist ?? "",
                                 videoURL: reviewVideoURL, videoLabel: reviewVideoLabel)
    }

    func endTakeReview() {
        guard takeReviewActive else { return }
        takeReviewActive = false
        activeProgressiveBuffer?.setPausedForReview(false)
        monitoring = takeReviewRestoresMonitoring && microphoneEnabled
        takeReviewRestoresMonitoring = false
    }

    func stagePunch(_ original: Take, range: PracticeRange, lyricSnippet: String? = nil) {
        setPlayAlongActive(false)
        if systemCapture.isCapturing {
            isLiveCapturingStage = false
            Task { await self.systemCapture.cancelAndDiscard() }
        }
        let clampedRange = PracticeRange(
            start: max(0, range.start),
            end: min(original.duration, range.end)
        )
        guard !busy, !loadingMedia, original.parentTakeID == nil,
              takes.contains(where: { $0.id == original.id }),
              clampedRange.isValid, range.end <= original.duration + 0.08 else {
            errorMessage = "请先从原录音选择至少 0.25 秒的片段。"
            return
        }
        let range = clampedRange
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
                        position: position, pitch: semitones, lyrics: rawLyrics, lyricsURL: lyricsURL,
                        lyricDelay: lyricDelay, volume: videoVolume)
        clearPracticeLoop()
        let cleanSnippet = lyricSnippet?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSnippet = (cleanSnippet?.isEmpty == false) ? cleanSnippet : nil
        punch = (original, range, finalSnippet, { [weak self] in
            guard let self else { return }
            self.selectedSongID = previous.songID
            self.videoVolume = previous.volume
            self.rebuildSong(videoURL: previous.video, accompanimentURL: previous.backing,
                             targetSemitones: previous.pitch, restorePosition: previous.position)
            self.setRawLyrics(previous.lyrics)
            self.lyricsURL = previous.lyricsURL
            self.lyricDelay = previous.lyricDelay
        })
        punchRange = songRange
        punchLyricSnippet = finalSnippet
        selectedSongID = original.librarySongID
        // Always start punch-in on pure backing (0% original vocals) so singer isn't blasted by leftover 100% original blend.
        stageVocalBlend = 0.0
        if let volume = original.backingVolume, volume.isFinite { videoVolume = min(1, max(0, volume)) }
        setRawLyrics(.empty)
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
            self.status = "重录就绪：\(bounds.label) · 点击开始重录自动预播进唱，到终点自动结束。"
            if !self.microphoneEnabled || !self.audio.isRunning {
                self.enableMicrophone()
            }
        }, onFailure: { [weak self] in self?.restorePunchWorkspace() })
    }

    func stopPendingPunchAudition() {
        let wasAuditioning = punchAuditionPlayer != nil || pendingPunchAuditionMode != nil
        punchAuditionPlayer?.stopAndClear()
        punchAuditionPlayer = nil
        pendingPunchAuditionMode = nil
        if wasAuditioning || punchAuditionRestoresMonitoring {
            monitoring = punchAuditionRestoresMonitoring
            punchAuditionRestoresMonitoring = false
        }
    }

    private func ensurePunchAuditionCache(for pending: PendingPunchCapture) async throws -> (draftID: UUID, origMono: [Float], draftMono: [Float], backingPCM: LiveTakeReviewPlayer.StereoPCM?, parentOffsetMS: Int) {
        if let cached = punchAuditionCache, cached.draftID == pending.draftTake.id {
            return cached
        }
        let parent = pending.parentTake
        let parentURL = parent.url(in: takesDirectory)
        let draftURL = pending.draftURL
        let backingPath = parent.accompanimentPath ?? parent.mediaPath
        let backingURL = backingPath.map { Take.recordedMediaURL($0) }
        let pitchSemis = parent.pitchSemitones ?? 0
        let takesDir = takesDirectory
        let parentID = parent.id
        let draftID = pending.draftTake.id

        let loaded = try await Task.detached(priority: .userInitiated) {
            let rawStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: parentURL)
            let origMono = (0..<rawStereo.frameCount).map { (rawStereo.left[$0] + rawStereo.right[$0]) * 0.5 }
            let draftStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: draftURL)
            let draftMono = (0..<draftStereo.frameCount).map { (draftStereo.left[$0] + draftStereo.right[$0]) * 0.5 }
            var backingPCM: LiveTakeReviewPlayer.StereoPCM? = nil
            if let backingURL, FileManager.default.isReadableFile(atPath: backingURL.path) {
                let playURL = pitchSemis != 0 ? (try await PitchRenderer.prepare(source: backingURL, semitones: pitchSemis)) : backingURL
                backingPCM = try LiveTakeReviewPlayer.decodeStereo48k(url: playURL)
            }
            // Inherit parent take's saved review alignment offset if an AutoMix meta file exists.
            var parentOffsetMS = 0
            let metaURL = URL(fileURLWithPath: AutomaticTakeMix.cacheBaseURL(in: takesDir, takeID: parentID).path + ".json")
            if let data = try? Data(contentsOf: metaURL),
               let meta = try? JSONDecoder().decode(AutomaticTakeMix.PersistedMeta.self, from: data) {
                parentOffsetMS = meta.offsetMS
            }
            return (draftID: draftID, origMono: origMono, draftMono: draftMono, backingPCM: backingPCM, parentOffsetMS: parentOffsetMS)
        }.value
        punchAuditionCache = loaded
        return loaded
    }

    private func composePendingPunchMono(
        pending: PendingPunchCapture,
        origMono: [Float],
        draftMono: [Float]
    ) -> [Float] {
        let parent = pending.parentTake
        let captureOrigin = parent.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? parent.videoStartSeconds
        let draftStart = pending.draftTake.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? pending.draftTake.videoStartSeconds
        return TakePatchCompositor.compose(
            original: origMono,
            patches: [TakePatchCompositor.PatchInput(
                samples: draftMono,
                startSec: pending.sourceRange.start,
                endSec: pending.sourceRange.end,
                relativeStartSec: draftStart - captureOrigin,
                offsetSec: Double(pending.offsetMS) / 1000.0,
                gainLinear: TakePatchCompositor.gainLinear(fromDB: pending.gainDB)
            )],
            sampleRate: LiveTakeReviewPlayer.sampleRate
        )
    }

    func updatePendingPunchTuning(offsetMS: Int? = nil, gainDB: Float? = nil) {
        guard var pending = pendingPunchCapture else { return }
        if let offsetMS {
            pending.offsetMS = min(1000, max(-1000, offsetMS))
        }
        if let gainDB, gainDB.isFinite {
            pending.gainDB = min(12, max(-12, gainDB))
        }
        pendingPunchCapture = pending
        if pendingPunchAuditionMode == "new",
           let cached = punchAuditionCache, cached.draftID == pending.draftTake.id,
           let player = punchAuditionPlayer {
            let updatedMono = composePendingPunchMono(pending: pending, origMono: cached.origMono, draftMono: cached.draftMono)
            player.updateDryVocal(updatedMono)
        }
    }

    func autoAlignPendingPunch() {
        guard let pending = pendingPunchCapture else { return }
        pendingPunchHint = "正在分析与原录音的节奏对齐…"
        Task { [weak self] in
            guard let self else { return }
            do {
                let cached = try await self.ensurePunchAuditionCache(for: pending)
                guard self.pendingPunchCapture?.draftTake.id == pending.draftTake.id else { return }
                let parent = pending.parentTake
                let captureOrigin = parent.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? parent.videoStartSeconds
                let draftStart = pending.draftTake.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? pending.draftTake.videoStartSeconds
                let range = pending.sourceRange
                let orig = cached.origMono
                let draft = cached.draftMono
                let relStart = draftStart - captureOrigin
                let estimated = await Task.detached(priority: .userInitiated) {
                    TakePatchCompositor.estimateAutoOffsetMS(
                        original: orig,
                        patch: draft,
                        range: range,
                        relativeStartSec: relStart,
                        sampleRate: LiveTakeReviewPlayer.sampleRate
                    )
                }.value
                guard self.pendingPunchCapture?.draftTake.id == pending.draftTake.id else { return }
                if let ms = estimated {
                    self.updatePendingPunchTuning(offsetMS: ms)
                    self.pendingPunchHint = ms == 0
                        ? "已自动检测：当前节拍已贴合（0 ms）"
                        : String(format: "已自动对齐：%@%d ms（可继续手动微调）", ms > 0 ? "+" : "", ms)
                } else {
                    self.pendingPunchHint = "原片段人声较弱或唱法差异较大，请直接点击按钮手动微调对齐。"
                }
            } catch {
                self.pendingPunchHint = "自动对齐失败：\(error.localizedDescription)"
            }
        }
    }

    func auditionPendingPunch(useNew: Bool) {
        guard let pending = pendingPunchCapture else { return }
        let modeKey = useNew ? "new" : "original"
        if pendingPunchAuditionMode == modeKey {
            stopPendingPunchAudition()
            return
        }
        stopPendingPunchAudition()
        stopTakePlayback()
        player.pause(); isPlaying = false
        punchAuditionRestoresMonitoring = monitoring
        monitoring = false
        pendingPunchAuditionMode = modeKey

        let parent = pending.parentTake
        let sourceRange = pending.sourceRange
        let captureOrigin = parent.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? parent.videoStartSeconds
        let effects = parent.recordedEffects?.bounded ?? vocalSettings.bounded
        let backVol = parent.backingVolume ?? 0.68
        let outUID = outputDevice?.uid

        Task { [weak self] in
            guard let self else { return }
            do {
                let cached = try await self.ensurePunchAuditionCache(for: pending)
                guard self.pendingPunchAuditionMode == modeKey,
                      let latestPending = self.pendingPunchCapture,
                      latestPending.draftTake.id == pending.draftTake.id else { return }
                let mono = useNew
                    ? self.composePendingPunchMono(pending: latestPending, origMono: cached.origMono, draftMono: cached.draftMono)
                    : cached.origMono
                let player = LiveTakeReviewPlayer(outputUID: outUID)
                player.setSources(dryVocal48k: mono, backing48k: cached.backingPCM, autoVocal48k: nil)
                player.updateParams(LiveTakeReviewPlayer.Params(
                    includesBacking: cached.backingPCM != nil,
                    vocalGain: 1.0,
                    backingGain: backVol,
                    captureSongSec: captureOrigin,
                    offsetMS: cached.parentOffsetMS,
                    effects: effects,
                    listeningToAutomatic: false
                ))
                player.onPlaybackFinished = { [weak self] _ in
                    Task { @MainActor in self?.stopPendingPunchAudition() }
                }
                self.punchAuditionPlayer = player
                let pre = max(0, sourceRange.start - 0.6)
                let post = min(Double(mono.count) / Double(LiveTakeReviewPlayer.sampleRate), sourceRange.end + 0.6)
                player.setAuditionEnd(seconds: post)
                try player.play(from: pre)
            } catch {
                self.stopPendingPunchAudition()
                self.errorMessage = "试听重录片段失败：\(error.localizedDescription)"
            }
        }
    }

    func confirmPendingPunch(reopenReview: Bool = true) {
        stopPendingPunchAudition()
        guard let pending = pendingPunchCapture else { return }
        pendingPunchCapture = nil
        pendingPunchHint = ""
        punchAuditionCache = nil
        do {
            var savedDraft = pending.draftTake
            savedDraft.punchOffsetMS = pending.offsetMS == 0 ? nil : min(1000, max(-1000, pending.offsetMS))
            savedDraft.punchGainDB = abs(pending.gainDB) < 0.05 ? nil : min(12, max(-12, pending.gainDB))
            try savedDraft.save(in: takesDirectory)
            takes = Take.loadAll(in: takesDirectory)
            // Automatically append the newly saved patch to the parent take's adopted multi-patch list!
            if let parent = takes.first(where: { $0.id == pending.parentTake.id }) {
                var ids = parent.effectiveAdoptedPunchIDs.filter { id in
                    takes.contains(where: { $0.id == id && $0.parentTakeID == parent.id })
                }
                if !ids.contains(savedDraft.id) {
                    ids.append(savedDraft.id)
                }
                try adoptPunches(parentID: parent.id, versionIDs: ids)
            }
            savePracticeSettings()
            restorePunchWorkspace()
            status = "已保存重录片段并关联覆盖原录音，可随时多选组合或继续微调。"
            showToast("✓ 重录片段已保存并覆盖原录音对应位置", kind: .success, seconds: 3.5)
            if reopenReview {
                reopenReviewTakeID = pending.parentTake.id
            }
        } catch {
            errorMessage = "保存重录片段失败：\(error.localizedDescription)"
        }
    }

    func retryPendingPunch() {
        stopPendingPunchAudition()
        guard let pending = pendingPunchCapture else { return }
        pendingPunchCapture = nil
        pendingPunchHint = ""
        punchAuditionCache = nil
        try? FileManager.default.removeItem(at: pending.draftURL)
        let metaURL = pending.draftURL.deletingPathExtension().appendingPathExtension("json")
        try? FileManager.default.removeItem(at: metaURL)
        if let start = punchRange?.start { performSeek(to: start) }
        status = "已丢弃刚才的重录，点击开始重录可再次录制 \(pending.songRange.label)。"
    }

    func discardPendingPunch() {
        stopPendingPunchAudition()
        guard let pending = pendingPunchCapture else { return }
        pendingPunchCapture = nil
        pendingPunchHint = ""
        punchAuditionCache = nil
        try? FileManager.default.removeItem(at: pending.draftURL)
        let metaURL = pending.draftURL.deletingPathExtension().appendingPathExtension("json")
        try? FileManager.default.removeItem(at: metaURL)
        restorePunchWorkspace()
        status = "已放弃本次重录。"
    }

    func cancelPunch() {
        guard !isRecording, !isFinalizing, punch != nil else { return }
        stopPendingPunchAudition()
        pendingPunchHint = ""
        punchAuditionCache = nil
        if let pending = pendingPunchCapture {
            pendingPunchCapture = nil
            try? FileManager.default.removeItem(at: pending.draftURL)
        }
        cancelRecordPreparation()
        restorePunchWorkspace()
        status = "已取消重录。"
    }

    private func restorePunchWorkspace() {
        guard let restore = punch?.restore else { return }
        punch = nil
        punchRange = nil
        punchLyricSnippet = nil
        restore()
    }

    func saveTakeReviewSettings(takeID: UUID, vocal: Float, backing: Float, offsetMS: Int, withBacking: Bool, effects: VocalSettings, proMode: Bool? = nil, proRack: ProRackSettings? = nil) {
        guard var take = takes.first(where: { $0.id == takeID }) else { return }
        take.reviewVocalVolume = vocal.isFinite ? min(3, max(0, vocal)) : 1
        take.reviewBackingVolume = backing.isFinite ? min(1.2, max(0, backing)) : 0.65
        take.reviewOffsetMS = offsetMS
        take.reviewWithBacking = withBacking
        take.reviewEffects = effects.bounded
        if let proMode { take.reviewProMode = proMode }
        if let proRack { take.reviewProRack = proRack }
        do {
            try take.save(in: takesDirectory)
            if let idx = takes.firstIndex(where: { $0.id == takeID }) {
                takes[idx] = take
            }
        } catch {}
    }

    func saveTakeNote(_ id: UUID, _ note: String, title: String? = nil) {
        guard !busy, let take = takes.first(where: { $0.id == id }) else { return }
        var updated = take
        let value = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        updated.note = value.isEmpty ? nil : value
        if let newTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !newTitle.isEmpty {
            updated.songName = String(newTitle.prefix(120))
        }
        do { try updated.save(in: takesDirectory); refreshTakes() }
        catch { errorMessage = "无法保存录音信息：\(error.localizedDescription)" }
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

    func updatePatchTuning(patchID: UUID, offsetMS: Int, gainDB: Float) throws {
        guard var patch = takes.first(where: { $0.id == patchID && $0.parentTakeID != nil }) else {
            throw AppFailure(message: "找不到该重录片段。")
        }
        let clampedOffset = min(1000, max(-1000, offsetMS))
        let clampedGain = gainDB.isFinite ? min(12, max(-12, gainDB)) : 0
        patch.punchOffsetMS = clampedOffset == 0 ? nil : clampedOffset
        patch.punchGainDB = abs(clampedGain) < 0.05 ? nil : clampedGain
        try patch.save(in: takesDirectory)
        refreshTakes()
    }

    func adoptPunch(parentID: UUID, versionID: UUID?) throws {
        try adoptPunches(parentID: parentID, versionIDs: versionID.map { [$0] } ?? [])
    }

    func adoptPunches(parentID: UUID, versionIDs: [UUID]) throws {
        guard let original = takes.first(where: { $0.id == parentID }), original.parentTakeID == nil else {
            throw AppFailure(message: "找不到原录音。")
        }
        var validIDs: [UUID] = []
        for id in versionIDs {
            guard takes.contains(where: { $0.id == id && $0.parentTakeID == parentID }) else {
                throw AppFailure(message: "找不到这条补录。")
            }
            if !validIDs.contains(id) { validIDs.append(id) }
        }
        var updated = original
        updated.adoptedPunchIDs = validIDs.isEmpty ? nil : validIDs
        updated.adoptedPunchID = validIDs.last
        try updated.save(in: takesDirectory)
        takes = Take.loadAll(in: takesDirectory)
    }

    func deletePunch(parentID: UUID, patchID: UUID) throws {
        guard let child = takes.first(where: { $0.id == patchID && $0.parentTakeID == parentID }) else { return }
        let wavURL = child.url(in: takesDirectory)
        let metaURL = wavURL.deletingPathExtension().appendingPathExtension("json")
        _ = try? moveToTrash(wavURL)
        try? FileManager.default.removeItem(at: metaURL)
        AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: patchID)
        AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: parentID)
        takes = Take.loadAll(in: takesDirectory)
        if let parent = takes.first(where: { $0.id == parentID }) {
            let remaining = parent.effectiveAdoptedPunchIDs.filter { $0 != patchID }
            try? adoptPunches(parentID: parentID, versionIDs: remaining)
        }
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
        let destination: URL
        if let qaURL = QAEnvironment.dequeueSaveURL() {
            destination = qaURL
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.wav]
            panel.nameFieldStringValue = take.filename
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            destination = picked
        }
        let sourceURL = take.url(in: takesDirectory)
        let destName = destination.lastPathComponent
        status = "正在导出 \(destName)…"
        Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(destName).\(UUID().uuidString).tmp")
                    try? fm.removeItem(at: temp)
                    try fm.copyItem(at: sourceURL, to: temp)
                    if fm.fileExists(atPath: destination.path) {
                        _ = try fm.replaceItemAt(destination, withItemAt: temp)
                    } else {
                        try fm.moveItem(at: temp, to: destination)
                    }
                }.value
                await MainActor.run { [weak self] in
                    self?.status = "已导出 \(destName)。"
                    self?.showToast("已导出 \(destName)", kind: .success, seconds: 2.5)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage = "导出失败：\(error.localizedDescription)"
                }
            }
        }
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

    private func detachDeletedChildPunches(_ deletedTakes: [Take]) {
        let deletedChildIDsByParent = Dictionary(grouping: deletedTakes.compactMap { t -> (UUID, UUID)? in
            guard let pid = t.parentTakeID else { return nil }
            return (pid, t.id)
        }, by: \.0).mapValues { Set($0.map(\.1)) }
        for (parentID, removedChildren) in deletedChildIDsByParent {
            guard var parent = takes.first(where: { $0.id == parentID }) else { continue }
            let before = parent.effectiveAdoptedPunchIDs
            let remaining = before.filter { !removedChildren.contains($0) }
            if remaining != before {
                parent.adoptedPunchIDs = remaining.isEmpty ? nil : remaining
                parent.adoptedPunchID = remaining.last
                try? parent.save(in: takesDirectory)
                AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: parent.id)
            }
        }
    }

    func removeTake(_ id: UUID) {
        guard !busy, let take = takes.first(where: { $0.id == id }) else { return }
        let childTakes = takes.filter { $0.parentTakeID == id }
        let allToDelete = [take] + childTakes
        let deleteIDs = Set(allToDelete.map(\.id))
        if let playing = playingTakeID, deleteIDs.contains(playing) { stopTakePlayback() }
        do {
            for item in allToDelete {
                try item.trash(in: takesDirectory, using: moveToTrash)
                AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: item.id)
            }
            detachDeletedChildPunches([take])
            cleanupUnreferencedPreservedTakeMedia()
            status = "已将录音移到废纸篓。"
        } catch { errorMessage = "无法移除录音：\(error.localizedDescription)" }
        refreshTakes()
    }

    func removeTakes(_ ids: Set<UUID>) {
        guard !busy, !ids.isEmpty else { return }
        let directTargets = takes.filter { ids.contains($0.id) }
        guard !directTargets.isEmpty else { return }
        // Cascade-include all child punch-in takes of any deleted master take so no orphan files block .preserved cleanup
        let childTargets = takes.filter { child in
            guard let pid = child.parentTakeID else { return false }
            return ids.contains(pid) && !ids.contains(child.id)
        }
        let targets = directTargets + childTargets
        let allIDs = Set(targets.map(\.id))
        if let playing = playingTakeID, allIDs.contains(playing) { stopTakePlayback() }
        var removedCount = 0
        var removedTakes: [Take] = []
        var firstError: Error?
        for take in targets {
            do {
                try take.trash(in: takesDirectory, using: moveToTrash)
                AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: take.id)
                if ids.contains(take.id) { removedCount += 1 }
                removedTakes.append(take)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        detachDeletedChildPunches(removedTakes)
        cleanupUnreferencedPreservedTakeMedia()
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
        if microphoneEnabled {
            meterStore.update(to: audio.bridge.meter)
            if proModeEnabled && proRackSettings.backingDuckEnabled && monitorEffectsEnabled {
                let duck = audio.proBackingDuckGain()
                let effectiveVol = max(0, min(1, videoVolume * duck))
                if abs(player.volume - effectiveVol) > 0.005 {
                    player.volume = effectiveVol
                }
            } else if abs(player.volume - videoVolume) > 0.005 {
                player.volume = videoVolume
            }
        }
        if isTestingMic {
            let remaining = max(0, Int(ceil(5 - (ProcessInfo.processInfo.systemUptime - micTestStarted))))
            if micTestRemaining != remaining { micTestRemaining = remaining }
            if remaining == 0 || micTestWriter?.issue != nil || !audio.isRunning { stopMicTest() }
        }
        if isRecording {
            if let segStart = activeSegmentRecordStarted, !isRecordingPaused && !isRecordArmed {
                recordingSeconds = accumulatedRecordingSeconds + max(0, Date().timeIntervalSince(segStart))
            } else {
                recordingSeconds = accumulatedRecordingSeconds
            }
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
        meterStore.reset()
        status = L("音频设备发生变化，请刷新设备并重新启用麦克风。")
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
        activeLocalWebPlugin?.close()
        activeLocalWebPlugin = nil
        clearStreamingMV()
        cancelRecordPreparation()
        stopPracticeLoop()
        savePracticeSettings()
        persistMonitorPreferences(immediate: true)
        songOrderSaveTask?.cancel()
        let pendingLoad = loadTask
        pendingLoad?.cancel()
        player.pause()
        stopTakePlayback()
        timer?.invalidate()
        if isTestingMic { stopMicTest() }
        let finish: () -> Void = { [weak self] in
            Task { @MainActor in
                await pendingLoad?.value
                if let self, self.systemCapture.isCapturing {
                    await self.systemCapture.cancelAndDiscard()
                }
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
