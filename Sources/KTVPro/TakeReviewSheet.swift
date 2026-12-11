import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

@MainActor
private final class TakeReviewModel: ObservableObject {
    enum Mode: String, CaseIterable { case dry = "只听人声", mix = "带伴奏" }

    let request: TakeReviewRequest
    private let livePlayer: LiveTakeReviewPlayer
    private var positionTimer: Timer?
    @Published private(set) var duration: Double
    @Published private(set) var position = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var isPreparing = false
    @Published private(set) var isExporting = false
    @Published private(set) var hasMix = false
    @Published private(set) var canAlign = false
    @Published private(set) var notice = ""
    @Published private(set) var exportNotice = ""
    @Published private(set) var isPreparingEffects = false
    @Published private(set) var effectsNotice = ""
    @Published private(set) var automaticResult: AutomaticTakeMix?
    @Published private(set) var automaticPhase: AutomaticTakeMix.Phase?
    @Published private(set) var automaticNotice = ""
    @Published private(set) var listeningToAutomatic = false
    @Published private(set) var pitchDiscrepancies: [VocalPitchCorrection.Discrepancy] = []
    @Published var applyAutomaticPitch = true
    @Published var automaticVocalTrim: Float = 0
    @Published var mode: Mode = .dry { didSet { syncLiveParams() } }
    @Published var vocal: Float = 1 { didSet { syncLiveParams() } }
    @Published var backing: Float { didSet { syncLiveParams() } }
    @Published var effects: VocalSettings {
        didSet {
            effectsNotice = ""
            syncLiveParams()
        }
    }
    @Published var offsetMS = 0 {
        didSet {
            if offsetMS != oldValue {
                syncLiveParams()
            }
        }
    }
    @Published var selectedPatchID: UUID? {
        didSet {
            if let patch = selectedPatch {
                markA = patch.range.start
                markB = patch.range.end
            }
        }
    }
    @Published var selectedBackingID: String?
    @Published private(set) var adoptedPatchID: UUID?
    @Published private(set) var markA: Double?
    @Published private(set) var markB: Double?
    var selectedPatch: TakePatch? { request.versions.first { $0.id == selectedPatchID } }
    var activeBackingOption: TakeBackingOption? {
        guard let id = selectedBackingID else { return request.backingOptions.first }
        return request.backingOptions.first { $0.id == id } ?? request.backingOptions.first
    }
    var activeBackingURL: URL? { activeBackingOption?.url ?? request.backingURL }
    var activeOriginalMixURL: URL? {
        request.backingOptions.first(where: { $0.isOriginal })?.url ?? request.originalMixURL
    }
    var activeReferenceVocalURL: URL? {
        activeBackingOption?.referenceVocalURL ?? request.referenceVocalURL
    }
    var markedRange: PracticeRange? {
        guard let markA, let markB else { return nil }
        let range = PracticeRange(start: markA, end: markB)
        return range.isValid ? range : nil
    }
    private var auditionRange: PracticeRange?
    private var mix: TakeMix?
    private var preparedBackingSourceURL: URL?
    private var preparedBackingURL: URL?
    private var backingPCMCache: [URL: LiveTakeReviewPlayer.StereoPCM] = [:]
    private var cachedDryVocal48k: [Float]?
    private var cachedVocalPatchID: UUID?
    private var exportTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var automaticGeneration = UUID()
    private var initialized = false

    private var captureSongSec: Double {
        let songStart = request.take.videoStartSeconds.isFinite ? max(0, request.take.videoStartSeconds) : 0
        return request.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? songStart
    }

    init(request: TakeReviewRequest) {
        self.request = request
        self.livePlayer = LiveTakeReviewPlayer(outputUID: request.outputUID)
        duration = request.take.duration
        let adopted = request.versions.first { $0.id == request.take.adoptedPunchID }
        adoptedPatchID = adopted?.id
        selectedPatchID = adopted?.id
        selectedBackingID = request.initialBackingID ?? request.backingOptions.first?.id
        markA = adopted?.range.start
        markB = adopted?.range.end
        let volume = request.take.backingVolume ?? 0.65
        backing = volume.isFinite ? min(1, max(0, volume)) : 0.65
        effects = request.reviewEffects.bounded
        livePlayer.onPlaybackFinished = { [weak self] reachedAuditionEnd in
            Task { @MainActor in
                guard let self else { return }
                self.stopPositionTimer()
                self.isPlaying = false
                if reachedAuditionEnd, let audition = self.auditionRange {
                    self.position = min(self.duration, audition.end)
                    self.clearAudition()
                } else {
                    self.position = self.duration
                }
            }
        }
    }

    private func syncLiveParams() {
        livePlayer.updateParams(
            LiveTakeReviewPlayer.Params(
                includesBacking: mode == .mix && hasMix,
                vocalGain: vocal,
                backingGain: backing,
                captureSongSec: captureSongSec,
                offsetMS: offsetMS,
                effects: effects,
                listeningToAutomatic: listeningToAutomatic && automaticResult != nil
            )
        )
    }

    func prepare() async {
        let initial = !initialized
        if initial { initialized = true }
        resetAutomatic()
        let resumePos = position
        let wasPlaying = isPlaying
        let source = activeBackingURL
        let backingExists = source.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        isPreparing = true
        defer { if !Task.isCancelled { isPreparing = false } }
        do {
            var backingURL: URL? = nil
            if let source, backingExists {
                if let preparedBackingURL, preparedBackingSourceURL == source {
                    backingURL = preparedBackingURL
                } else if let semitones = request.take.pitchSemitones, semitones != 0 {
                    backingURL = try await PitchRenderer.prepare(source: source, semitones: semitones)
                } else {
                    backingURL = source
                }
                try Task.checkCancellation()
                preparedBackingSourceURL = source
                preparedBackingURL = backingURL
            }
            let plan = try await TakeMix.build(
                for: request,
                backingURL: backingURL,
                originalMixURL: activeOriginalMixURL,
                referenceVocalURL: activeReferenceVocalURL,
                rawBackingURL: backingExists ? source : nil,
                vocalDelayMS: 0,
                patch: selectedPatch
            )
            try Task.checkCancellation()

            // Fast-path: reuse cached vocal & backing 48kHz PCM so switching backing tracks is near-instant!
            let existingVocal: [Float]? = (cachedVocalPatchID == selectedPatchID) ? cachedDryVocal48k : nil
            let existingBacking: LiveTakeReviewPlayer.StereoPCM? = backingURL.flatMap { backingPCMCache[$0] }
            let reqVocalURL = request.vocalURL
            let hasPatch = selectedPatch != nil

            let decoded: ([Float], LiveTakeReviewPlayer.StereoPCM?) = try await Task.detached(priority: .userInitiated) {
                let vocalMono: [Float]
                if let existingVocal {
                    vocalMono = existingVocal
                } else if !hasPatch {
                    // Direct decode without writing a temporary vocal WAV to disk!
                    let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: reqVocalURL)
                    vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                } else {
                    let files = FileManager.default
                    let tmpDir = files.temporaryDirectory.appendingPathComponent("KTake-live-review-\(UUID().uuidString)", isDirectory: true)
                    try files.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                    defer { try? files.removeItem(at: tmpDir) }
                    let stemURL = tmpDir.appendingPathComponent("vocal.wav")
                    try plan.writeVocalStem(to: stemURL)
                    let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: stemURL)
                    vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                }
                let backingPCM: LiveTakeReviewPlayer.StereoPCM?
                if let existingBacking {
                    backingPCM = existingBacking
                } else {
                    backingPCM = try backingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) }
                }
                return (vocalMono, backingPCM)
            }.value
            try Task.checkCancellation()

            cachedDryVocal48k = decoded.0
            cachedVocalPatchID = selectedPatchID
            if let backingURL, let bPCM = decoded.1 {
                backingPCMCache[backingURL] = bPCM
            }

            mix = plan
            hasMix = backingURL != nil
            canAlign = backingURL != nil
            duration = max(0.05, Double(decoded.0.count) / Double(LiveTakeReviewPlayer.sampleRate))
            if initial { mode = hasMix ? .mix : .dry }
            livePlayer.setSources(dryVocal48k: decoded.0, backing48k: decoded.1, autoVocal48k: nil)
            syncLiveParams()
            movePlayhead(to: min(duration, max(0, resumePos)))
            if wasPlaying, position < (auditionRange?.end ?? duration) - 0.04 {
                startLivePlayback()
            }
            if source == nil {
                notice = "这条录音没有伴奏 · 人声效果调节实时生效。"
            } else if !backingExists {
                notice = "找不到这次录音使用的伴奏 · 人声效果调节实时生效。"
            } else {
                notice = request.take.captureSongSeconds == nil
                    ? "旧录音按播放位置估算对齐 · 音效与对齐调节实时生效。"
                    : "已按录制时钟对齐 · 音效与对齐调节实时生效。"
            }
        } catch {
            guard !Task.isCancelled else { return }
            mix = nil
            hasMix = false
            canAlign = false
            mode = .dry
            auditionRange = nil
            if let dryStereo = try? LiveTakeReviewPlayer.decodeStereo48k(url: request.vocalURL) {
                let mono = (0..<dryStereo.frameCount).map { (dryStereo.left[$0] + dryStereo.right[$0]) * 0.5 }
                duration = max(0.05, Double(mono.count) / Double(LiveTakeReviewPlayer.sampleRate))
                livePlayer.setSources(dryVocal48k: mono, backing48k: nil, autoVocal48k: nil)
                syncLiveParams()
            }
            notice = "伴奏回听不可用：\(error.localizedDescription)"
        }
    }

    private func startPositionTimer() {
        stopPositionTimer()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.livePlayer.isPlaying {
                    self.position = min(self.duration, max(0, self.livePlayer.positionSec))
                } else {
                    self.stopPositionTimer()
                    self.isPlaying = false
                }
            }
        }
    }

    private func stopPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = nil
    }

    private func startLivePlayback() {
        syncLiveParams()
        do {
            try livePlayer.play(from: position)
            isPlaying = true
            startPositionTimer()
        } catch {
            isPlaying = false
            notice = "无法播放这条录音：\(error.localizedDescription)"
        }
    }

    func renderAutomatic() {
        guard hasMix, !isPreparing, !isExporting, automaticTask == nil else { return }
        let generation = UUID()
        let applyPitch = applyAutomaticPitch
        let vocalTrim = automaticVocalTrim
        let backingURL = preparedBackingURL ?? activeBackingURL
        let origURL = activeOriginalMixURL
        let refURL = activeReferenceVocalURL
        let rawBacking = activeBackingURL
        let delayMS = offsetMS
        let patch = selectedPatch
        let req = request
        automaticGeneration = generation
        automaticNotice = ""
        automaticPhase = .analysis
        automaticTask = Task { [weak self] in
            let report: @Sendable (AutomaticTakeMix.Phase) -> Void = { [weak self] phase in
                Task { @MainActor [weak self] in
                    guard let self, self.automaticGeneration == generation, self.automaticTask != nil else { return }
                    self.automaticPhase = phase
                }
            }
            do {
                let alignedMix = try await TakeMix.build(
                    for: req,
                    backingURL: backingURL,
                    originalMixURL: origURL,
                    referenceVocalURL: refURL,
                    rawBackingURL: rawBacking,
                    vocalDelayMS: delayMS,
                    patch: patch
                )
                let result = try await AutomaticTakeMix.prepare(from: alignedMix, applyPitch: applyPitch, vocalTrimDB: vocalTrim, progress: report)
                guard let self, !Task.isCancelled, self.automaticGeneration == generation else { return }
                self.automaticTask = nil
                self.automaticPhase = nil
                self.automaticResult = result
                self.pitchDiscrepancies = result.pitch.discrepancies
                self.livePlayer.setAutoVocal(result.correctedVocal)
                self.refreshAutomaticNotice(result: result)
                self.mode = .mix
                self.selectAutomatic(true)
            } catch {
                guard let self, !Task.isCancelled, self.automaticGeneration == generation else { return }
                self.automaticTask = nil
                self.automaticPhase = nil
                self.automaticNotice = "自动混音失败：\(error.localizedDescription)"
            }
        }
    }

    func cancelAutomatic() {
        automaticGeneration = UUID()
        automaticTask?.cancel()
        automaticTask = nil
        automaticPhase = nil
    }

    func resetAutomatic() {
        listeningToAutomatic = false
        livePlayer.setAutoVocal(nil)
        syncLiveParams()
        cancelAutomatic()
        automaticResult = nil
        pitchDiscrepancies = []
        automaticNotice = ""
    }

    private func refreshAutomaticNotice(result: AutomaticTakeMix) {
        let activeCount = pitchDiscrepancies.filter(\.enabled).count
        let refText = result.usedSavedReference ? "已参考分离人声" : (result.pitch.comparedReference ? "已对照原唱" : "已完成本机处理")
        if activeCount > 0 {
            automaticNotice = "\(refText) · 生效修音 \(activeCount) 处（可实时单独取消）"
        } else if !pitchDiscrepancies.isEmpty {
            automaticNotice = "\(refText) · 已保留原音高（可点按恢复单处修音）"
        } else {
            automaticNotice = "\(refText) · 保留原音高"
        }
    }

    func auditionDiscrepancy(_ item: VocalPitchCorrection.Discrepancy) {
        let target = max(0, item.start - 0.15)
        seek(to: target)
        if !isPlaying {
            startLivePlayback()
        }
    }

    func toggleDiscrepancy(id: Int) {
        guard let result = automaticResult,
              let idx = pitchDiscrepancies.firstIndex(where: { $0.id == id }),
              pitchDiscrepancies[idx].canToggle else { return }
        pitchDiscrepancies[idx].enabled.toggle()
        applyLivePitchMask(result: result)
    }

    func setAllDiscrepancies(enabled: Bool) {
        guard let result = automaticResult else { return }
        var changed = false
        for i in pitchDiscrepancies.indices where pitchDiscrepancies[i].canToggle {
            let target = enabled ? pitchDiscrepancies[i].corrected : false
            if pitchDiscrepancies[i].enabled != target {
                pitchDiscrepancies[i].enabled = target
                changed = true
            }
        }
        guard changed else { return }
        applyLivePitchMask(result: result)
    }

    private func applyLivePitchMask(result: AutomaticTakeMix) {
        let enabledIDs = Set(pitchDiscrepancies.filter(\.enabled).map(\.id))
        let updatedVocal = result.rebuildVocal(enabledIDs: enabledIDs)
        // Atomic live buffer swap: takes effect immediately without pausing playback!
        livePlayer.setAutoVocal(updatedVocal)
        refreshAutomaticNotice(result: result)
        if !listeningToAutomatic {
            selectAutomatic(true)
        }
    }

    func selectAutomatic(_ selected: Bool) {
        guard selected != listeningToAutomatic else { return }
        if selected && automaticResult == nil { return }
        // Seamless 0ms crossfade without pausing playback!
        listeningToAutomatic = selected
        syncLiveParams()
    }

    private var levels: TakeMixLevels { TakeMixLevels(vocal: vocal, backing: backing, includesBacking: mode == .mix && hasMix) }

    func seek(to time: Double) {
        clearAudition()
        movePlayhead(to: time)
    }

    private func movePlayhead(to seconds: Double) {
        let clamped = min(duration, max(0, seconds))
        position = clamped
        livePlayer.seek(to: clamped)
    }

    func setMarkA() {
        markA = min(max(0, duration - 0.25), position)
        if let markA, let markB, markB < markA + 0.25 { self.markB = nil }
    }

    func setMarkB() {
        guard let markA, position >= markA + 0.25 else {
            exportNotice = "B 点至少要比 A 点晚 0.25 秒。"
            return
        }
        markB = position
        exportNotice = ""
    }

    func audition() {
        guard let markedRange else { return }
        auditionRange = markedRange
        livePlayer.setAuditionEnd(seconds: markedRange.end)
        movePlayhead(to: markedRange.start)
        startLivePlayback()
    }

    private func clearAudition() {
        auditionRange = nil
        livePlayer.setAuditionEnd(seconds: nil)
    }

    func rememberVersion(using adopt: (UUID?) throws -> Void) {
        do {
            try adopt(selectedPatchID)
            adoptedPatchID = selectedPatchID
            exportNotice = selectedPatchID == nil ? "已恢复默认回听原版。" : "已采用补录，原始 WAV 保留。"
        } catch { exportNotice = error.localizedDescription }
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            if position >= duration - 0.05 { seek(to: 0) }
            startLivePlayback()
        }
    }

    private func pause() {
        stopPositionTimer()
        livePlayer.pause()
        isPlaying = false
    }

    func export() {
        guard hasMix, !isPreparing, !isExporting else { return }
        let automatic = listeningToAutomatic ? automaticResult : nil
        pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        let version = selectedPatchID == nil ? "" : "补录"
        let processing = automatic == nil ? "" : "自动"
        panel.nameFieldStringValue = request.vocalURL.deletingPathExtension().lastPathComponent + " - \(version)\(processing)混音.wav"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let resolved = destination.resolvingSymlinksInPath().standardizedFileURL.path
        let takeRoot = request.vocalURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let protectedSources = [request.backingURL, activeBackingURL, preparedBackingURL, activeOriginalMixURL, activeReferenceVocalURL]
            .compactMap { $0?.resolvingSymlinksInPath().standardizedFileURL.path }
        guard !resolved.hasPrefix(takeRoot + "/"), !protectedSources.contains(resolved) else {
            exportNotice = "请选择录音文件夹以外的位置，避免覆盖原始音频。"
            return
        }
        isExporting = true
        exportNotice = ""
        syncLiveParams()
        let snap = livePlayer.snapshotForExport()
        let fallbackVocalURL = automatic?.vocalURL ?? request.vocalURL
        let fallbackBackingURL = preparedBackingURL ?? activeBackingURL
        exportTask = Task {
            defer { isExporting = false }
            do {
                let finalSnap: LiveTakeReviewPlayer.ExportSnapshot
                if !snap.dryVocal.isEmpty || !(snap.autoVocal?.isEmpty ?? true) {
                    finalSnap = snap
                } else {
                    let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: fallbackVocalURL)
                    let vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                    let backingPCM = try snap.params.includesBacking ? fallbackBackingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) } : nil
                    finalSnap = LiveTakeReviewPlayer.ExportSnapshot(dryVocal: vocalMono, backing: backingPCM, autoVocal: nil, params: snap.params)
                }
                try await Task.detached(priority: .userInitiated) {
                    try LiveTakeReviewPlayer.renderOfflineWAV(snapshot: finalSnap, toMixWAV: destination)
                }.value
                exportNotice = "已导出：\(destination.lastPathComponent)"
            } catch {
                if !Task.isCancelled { exportNotice = "导出失败：\(error.localizedDescription)" }
            }
        }
    }

    func makeShareSource(photoImage: CGImage?, photoPlacement: PhotoMouthPlacement) -> ShareExportSource {
        pause()
        let parsedLyrics: Lyrics
        if let url = request.lyricsURL,
           let text = try? Lyrics.readText(from: url),
           let parsed = try? Lyrics.parse(text) {
            parsedLyrics = parsed
        } else {
            parsedLyrics = .empty
        }
        let timelineOffset = max(0, captureSongSec)
        let initialRange = markedRange

        let activeAuto = listeningToAutomatic ? automaticResult : nil
        let fxSettings = effects
        syncLiveParams()
        let liveSnapshot = livePlayer.snapshotForExport()
        let fallbackVocalURL = activeAuto?.vocalURL ?? request.vocalURL
        let fallbackBackingURL = preparedBackingURL ?? activeBackingURL
        let audioLabel: String
        if activeAuto != nil {
            if mode == .mix && hasMix {
                audioLabel = fxSettings.enabled ? "自动修音 + 混音效果" : "自动修音 + 伴奏"
            } else {
                audioLabel = fxSettings.enabled ? "自动修音 + 效果" : "自动修音纯人声"
            }
        } else if mode == .mix && hasMix {
            audioLabel = fxSettings.enabled ? "混音 + 人声效果" : "人声 + 伴奏"
        } else {
            audioLabel = fxSettings.enabled ? "人声 + 效果" : "纯人声"
        }

        return ShareExportSource(
            take: request.take,
            songArtist: request.songArtist,
            duration: duration,
            songTimelineOffset: timelineOffset,
            lyricDelay: request.take.recordedLyricDelay ?? 0,
            lyrics: parsedLyrics,
            initialRange: initialRange,
            audioLabel: audioLabel,
            photoImage: photoImage,
            photoPlacement: photoPlacement,
            prepareAudio: {
                let files = FileManager.default
                let tempDir = files.temporaryDirectory.appendingPathComponent("KTake-share-src-\(UUID().uuidString)", isDirectory: true)
                try files.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let cleanup: @Sendable () -> Void = { try? FileManager.default.removeItem(at: tempDir) }
                do {
                    let vocalOut = tempDir.appendingPathComponent("vocal.wav")
                    let mixOut = tempDir.appendingPathComponent("mix.wav")
                    let finalSnap: LiveTakeReviewPlayer.ExportSnapshot
                    if !liveSnapshot.dryVocal.isEmpty || !(liveSnapshot.autoVocal?.isEmpty ?? true) {
                        finalSnap = liveSnapshot
                    } else {
                        let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: fallbackVocalURL)
                        let vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                        let backingPCM = try liveSnapshot.params.includesBacking ? fallbackBackingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) } : nil
                        finalSnap = LiveTakeReviewPlayer.ExportSnapshot(dryVocal: vocalMono, backing: backingPCM, autoVocal: nil, params: liveSnapshot.params)
                    }
                    try LiveTakeReviewPlayer.renderOfflineWAV(snapshot: finalSnap, toMixWAV: mixOut, toVocalWAV: vocalOut)
                    return (mixWAV: mixOut, vocalWAV: vocalOut, cleanup: cleanup)
                } catch {
                    cleanup()
                    throw error
                }
            }
        )
    }

    func close() {
        exportTask?.cancel()
        cancelAutomatic()
        pause()
        livePlayer.stopAndClear()
        backingPCMCache.removeAll()
        cachedDryVocal48k = nil
        automaticResult = nil
    }
}

struct TakeReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: TakeReviewModel
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var shareSource: ShareExportSource?
    @State private var pendingAutoShare: Bool
    @State private var pitchChipsHeight: CGFloat = 34
    private let photoMouth: PhotoMouthStore
    private let cuePunch: (PracticeRange) -> Void
    private let adopt: (UUID?) throws -> Void
    private let changeBacking: (TakeBackingOption, URL?) throws -> Void

    init(request: TakeReviewRequest, photoMouth: PhotoMouthStore, autoOpenShare: Bool = false,
         cuePunch: @escaping (PracticeRange) -> Void, adopt: @escaping (UUID?) throws -> Void,
         changeBacking: @escaping (TakeBackingOption, URL?) throws -> Void = { _, _ in }) {
        _model = StateObject(wrappedValue: TakeReviewModel(request: request))
        _pendingAutoShare = State(initialValue: autoOpenShare)
        self.photoMouth = photoMouth
        self.cuePunch = cuePunch
        self.adopt = adopt
        self.changeBacking = changeBacking
    }

    private struct BuildKey: Equatable { let version: UUID?; let backingID: String? }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("回听与混音").font(.title2.bold())
                Text(model.request.take.songName).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            TakeScoreResultCard(take: model.request.take)
            Picker("回听模式", selection: $model.mode) {
                Text(TakeReviewModel.Mode.dry.rawValue).tag(TakeReviewModel.Mode.dry)
                Text(TakeReviewModel.Mode.mix.rawValue).tag(TakeReviewModel.Mode.mix)
            }.pickerStyle(.segmented).labelsHidden().disabled(!model.hasMix || model.isPreparing)
            if model.request.backingOptions.count > 1 {
                HStack(spacing: 10) {
                    Text("伴奏底轨").font(.callout).foregroundStyle(.secondary)
                    Picker("伴奏底轨", selection: Binding(
                        get: { model.selectedBackingID ?? model.request.backingOptions.first?.id ?? "" },
                        set: { newID in
                            guard newID != model.selectedBackingID,
                                  let opt = model.request.backingOptions.first(where: { $0.id == newID }) else { return }
                            model.selectedBackingID = newID
                            try? changeBacking(opt, model.activeOriginalMixURL)
                        }
                    )) {
                        ForEach(model.request.backingOptions) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(model.isPreparing || model.isExporting)
                }
            }
            HStack(spacing: 12) {
                Button { model.toggle() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 26, height: 21)
                }.accessibilityLabel(model.isPlaying ? "暂停回听" : "播放录音").disabled(model.isPreparing || model.isExporting)
                Text(preciseTimeLabel(seeking ? seekPosition : model.position))
                    .monospacedDigit()
                    .frame(minWidth: 48, alignment: .trailing)
                Slider(value: Binding(get: { seeking ? seekPosition : model.position }, set: {
                    if seeking { seekPosition = $0 } else { model.seek(to: $0) }
                }),
                       in: 0...max(model.duration, 0.001), onEditingChanged: { active in
                    if active { seekPosition = model.position; seeking = true }
                    else { model.seek(to: seekPosition); seeking = false }
                }).accessibilityLabel("回听进度").disabled(model.isPreparing || model.isExporting)
                Text(preciseTimeLabel(model.duration))
                    .monospacedDigit()
                    .frame(minWidth: 48, alignment: .leading)
            }.font(.callout)
            if model.request.take.parentTakeID == nil, model.request.backingURL != nil {
                patchControls
            }
            Divider()
            automaticControls
            VStack(spacing: 12) {
                gainSlider("人声音量", value: $model.vocal).disabled(model.isExporting)
                gainSlider("伴奏音量", value: $model.backing)
                    .disabled(!model.hasMix || model.mode == .dry || model.isExporting)
            }
            effectsControls
            HStack(spacing: 8) {
                Text("人声对齐").font(.callout)
                Spacer()
                Button("−200") { model.offsetMS -= 200 }.controlSize(.small)
                Button("−50") { model.offsetMS -= 50 }.controlSize(.small)
                Text(String(format: "%+d ms", model.offsetMS)).monospacedDigit()
                    .frame(minWidth: 66, alignment: .center)
                    .accessibilityLabel("人声偏移 \(model.offsetMS) 毫秒")
                Stepper("微调人声对齐", value: $model.offsetMS, step: 15).labelsHidden()
                Button("+50") { model.offsetMS += 50 }.controlSize(.small)
                Button("+200") { model.offsetMS += 200 }.controlSize(.small)
                Button("归零") { model.offsetMS = 0 }.disabled(model.offsetMS == 0).controlSize(.small)
            }.disabled(!model.canAlign || model.isExporting)
                .help("正值让人声变晚，负值让人声提前；伴奏不动仅移动人声，无上下限。")
            if model.isPreparing { ProgressView("正在准备伴奏…").controlSize(.small) }
            else { Text(model.notice).font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Text(model.exportNotice.isEmpty ? "支持导出短视频/音频/片段分享，或导出立体声 WAV。" : model.exportNotice)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.isExporting)
                Button(exportTitle) { model.export() }
                    .disabled(!model.hasMix || model.isPreparing || model.isExporting)
                Button {
                    openShareSheet()
                } label: {
                    Label("导出短视频/分享…", systemImage: "film.stack")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isPreparing || model.isExporting)
            }
        }
        .padding(22)
        .frame(width: 580)
        .studioSheet()
        .task(id: BuildKey(version: model.selectedPatchID, backingID: model.selectedBackingID)) {
            await model.prepare()
            if pendingAutoShare && !model.isPreparing {
                pendingAutoShare = false
                openShareSheet()
            }
        }
        .sheet(item: $shareSource) { source in
            ShareExportSheet(source: source)
        }
        .onDisappear { model.close() }
        .interactiveDismissDisabled(model.isExporting)
    }

    private func openShareSheet() {
        let cgPhoto = photoMouth.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        shareSource = model.makeShareSource(photoImage: cgPhoto, photoPlacement: photoMouth.placement)
    }

    private var exportTitle: String {
        if model.isExporting { return "正在导出…" }
        return model.listeningToAutomatic ? "导出自动混音 WAV…" : "导出混音 WAV…"
    }

    private var automaticControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let phase = model.automaticPhase {
                    ProgressView().controlSize(.small)
                    Text(phase.rawValue).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消处理") { model.cancelAutomatic() }
                } else if model.automaticResult != nil {
                    Picker("混音试听版本", selection: Binding(get: { model.listeningToAutomatic }, set: { model.selectAutomatic($0) })) {
                        Text("原始回听").tag(false)
                        Text("自动混音").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Text(model.automaticNotice).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("重新处理") { model.resetAutomatic() }.controlSize(.small)
                } else {
                    Button(model.applyAutomaticPitch ? "自动修音与混音" : "自动混音") { model.renderAutomatic() }
                        .disabled(!model.hasMix)
                        .help("使用所选录音和对齐后的伴奏，在本机处理。")
                    Toggle("修音", isOn: $model.applyAutomaticPitch).toggleStyle(.checkbox)
                        .help("根据原唱音符和前后旋律连续平滑修音，支持实时单独取消任意一处。")
                        .disabled(!model.hasMix)
                    if !model.automaticNotice.isEmpty {
                        Text(model.automaticNotice).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(model.isPreparing || model.isExporting)
            if model.automaticResult != nil, !model.pitchDiscrepancies.isEmpty {
                let enabledCount = model.pitchDiscrepancies.filter(\.enabled).count
                let toggleableCount = model.pitchDiscrepancies.filter(\.canToggle).count
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("修音点位 \(enabledCount)/\(model.pitchDiscrepancies.count)（点时间试听 · 点右侧实时取消/恢复）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if toggleableCount > 0 {
                            Button(enabledCount > 0 ? "全部取消" : "恢复默认") {
                                model.setAllDiscrepancies(enabled: enabledCount == 0)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        }
                    }
                    ScrollView(.vertical, showsIndicators: true) {
                        PitchChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                            ForEach(model.pitchDiscrepancies) { item in
                                HStack(spacing: 0) {
                                    Button {
                                        model.auditionDiscrepancy(item)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "play.fill").font(.system(size: 8))
                                            Text("\(preciseTimeLabel(item.start)) \(item.notesLabel)")
                                                .font(.caption.monospacedDigit())
                                        }
                                        .padding(.leading, 8)
                                        .padding(.trailing, 6)
                                        .padding(.vertical, 4)
                                    }
                                    .buttonStyle(.plain)
                                    .help("跳转并试听此处")

                                    if item.canToggle {
                                        Divider().frame(height: 14)
                                        Button {
                                            model.toggleDiscrepancy(id: item.id)
                                        } label: {
                                            Text(item.enabled ? "已修 ✕" : (item.corrected ? "已取消" : "待修 ＋"))
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(item.enabled ? Color.accentColor : .secondary)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 4)
                                        }
                                        .buttonStyle(.plain)
                                        .help(item.enabled ? "点击实时取消此处的修音" : "点击实时启用此处的修音")
                                    } else {
                                        Divider().frame(height: 14)
                                        Text("待确认")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                    }
                                }
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(item.enabled ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(item.enabled ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.25), lineWidth: 0.8)
                                )
                            }
                        }
                        .padding(.trailing, 8)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(key: PitchChipsHeightKey.self, value: geo.size.height)
                            }
                        )
                    }
                    .frame(height: min(136, max(34, pitchChipsHeight)))
                    .onPreferenceChange(PitchChipsHeightKey.self) { h in
                        if h > 0, abs(h - pitchChipsHeight) > 0.5 {
                            pitchChipsHeight = h
                        }
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(Color.primary.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(Color.secondary.opacity(0.18), lineWidth: 0.8)
                    )
                }
                .disabled(model.isPreparing || model.isExporting)
            }
            if model.automaticPhase == nil, model.automaticResult == nil {
                HStack {
                    Text("自动混音人声")
                    Slider(value: $model.automaticVocalTrim, in: -6...6, step: 0.5)
                        .accessibilityLabel("自动混音人声增益微调")
                    Text(String(format: "%+.1f dB", model.automaticVocalTrim)).monospacedDigit()
                }
                .font(.caption)
                .disabled(!model.hasMix || model.isPreparing || model.isExporting)
                .help("相对于自动平衡，调高或调低人声与它的混响。")
            }
        }
    }

    private var patchControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !model.request.versions.isEmpty {
                HStack {
                    Picker("回听版本", selection: $model.selectedPatchID) {
                        Text("A · 原版").tag(UUID?.none)
                        ForEach(Array(model.request.versions.enumerated()), id: \.element.id) { index, patch in
                            Text("B\(index + 1) · 补录 \(patch.range.label)").tag(Optional(patch.id))
                        }
                    }
                    Button(model.selectedPatchID == nil ? "默认听原版" : "采用此补录") { model.rememberVersion(using: adopt) }
                        .disabled(model.selectedPatchID == model.adoptedPatchID ||
                                  (model.selectedPatchID != nil && (!model.hasMix || model.isPreparing)))
                }
            }
            HStack(spacing: 8) {
                Button(model.markA.map { "A \(preciseTimeLabel($0))" } ?? "设 A") { model.setMarkA() }
                Button(model.markB.map { "B \(preciseTimeLabel($0))" } ?? "设 B") { model.setMarkB() }.disabled(model.markA == nil)
                Button("试听 A–B") { model.audition() }.disabled(model.markedRange == nil)
                Spacer()
                Button("准备补录…") {
                    guard let range = model.markedRange else { return }
                    cuePunch(range)
                    dismiss()
                }
                .disabled(!model.request.microphoneReady || !model.hasMix || model.markedRange == nil)
                .help(model.request.microphoneReady ? "用原伴奏和录制调性补录 A 到 B" : "先在工作台启用麦克风")
            }
        }.font(.callout).disabled(model.isPreparing || model.isExporting)
    }

    private func gainSlider(_ title: String, value: Binding<Float>) -> some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: 0...1).accessibilityLabel(title)
            Text("\(Int((value.wrappedValue * 100).rounded()))%").monospacedDigit().frame(width: 45, alignment: .trailing)
        }.font(.callout)
    }

    private var effectsControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("人声效果", isOn: $model.effects.enabled).toggleStyle(.switch).controlSize(.small)
                    .help("关闭后回听干声，方便对比。")
                Spacer()
                Button(model.request.take.recordedEffects == nil ? "恢复初始设置" : "恢复录制设置") {
                    model.effects = model.request.reviewEffects.bounded
                }.disabled(model.effects == model.request.reviewEffects.bounded)
            }
            VStack(spacing: 8) {
                effectSlider("明亮度", value: $model.effects.brightness, range: -4...6, step: 0.5,
                             label: String(format: "%+.1f dB", model.effects.brightness))
                effectSlider("压缩", value: $model.effects.compression, range: 0...1, step: 0.01,
                             label: "\(Int((model.effects.compression * 100).rounded()))%")
                effectSlider("混响", value: $model.effects.reverb, range: 0...45, step: 1,
                             label: "\(Int(model.effects.reverb.rounded()))%")
                VocalTuningControls(tuning: $model.effects.tuning)
            }.disabled(!model.effects.enabled)
            HStack(spacing: 6) {
                if model.isPreparingEffects { ProgressView().controlSize(.small) }
                Text(model.isPreparingEffects ? "正在更新人声效果…" : model.effectsNotice.isEmpty
                     ? "原始录音保留干声；开启的效果会应用于回听与混音导出。" : model.effectsNotice)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(minHeight: 16)
        }.font(.callout).disabled(model.isPreparing || model.isExporting)
    }

    private func effectSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, step: Float, label: String) -> some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
            Text(label).monospacedDigit().frame(width: 65, alignment: .trailing)
        }
    }
}

private struct PitchChipsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Multi-row wrapping layout for pitch correction chips inside a vertically scrollable box.
private struct PitchChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 520
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: max(maxWidth.isFinite ? maxWidth : usedWidth, usedWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && (x - bounds.minX) + size.width > maxWidth {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
