import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

/// Muted hardware-accelerated video canvas for TakeReviewSheet (audio is driven by `LiveTakeReviewPlayer`).
private struct ReviewVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    final class HostView: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

enum TakeReviewExportHelper {
    static func defaultExportFileName(
        baseName: String,
        isFinishedMix: Bool,
        hasPatches: Bool,
        isAutomatic: Bool,
        includesMix: Bool
    ) -> String {
        if isFinishedMix {
            return "\(baseName) - 成品.wav"
        }
        let version = hasPatches ? "重录合成" : ""
        let processing = isAutomatic ? "自动" : ""
        let kindSuffix = includesMix ? "混音" : "人声"
        return "\(baseName) - \(version)\(processing)\(kindSuffix).wav"
    }

    static func resolveExportSnapshot(
        liveSnapshot: LiveTakeReviewPlayer.ExportSnapshot,
        isFinishedMix: Bool,
        fallbackVocalURL: URL,
        fallbackBackingURL: URL?
    ) throws -> LiveTakeReviewPlayer.ExportSnapshot {
        if !liveSnapshot.dryVocal.isEmpty
            || !(liveSnapshot.autoVocal?.isEmpty ?? true)
            || (liveSnapshot.dryStereo?.frameCount ?? 0) > 0 {
            return liveSnapshot
        }
        let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: fallbackVocalURL)
        let vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
        let backingPCM = try (!isFinishedMix && liveSnapshot.params.includesBacking)
            ? fallbackBackingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) }
            : nil
        return LiveTakeReviewPlayer.ExportSnapshot(
            dryVocal: vocalMono,
            backing: backingPCM,
            autoVocal: nil,
            params: liveSnapshot.params,
            dryStereo: isFinishedMix ? vocalStereo : nil
        )
    }
}

@MainActor
private final class ReviewClockStore: ObservableObject {
    @Published var position = 0.0
}

@MainActor
private final class TakeReviewModel: ObservableObject {
    enum Mode: String, CaseIterable { case dry = "只听人声", mix = "带伴奏" }

    let request: TakeReviewRequest
    let videoPlayer: AVPlayer?
    private let livePlayer: LiveTakeReviewPlayer
    private var positionTimer: Timer?
    @Published private(set) var duration: Double
    /// Isolated 30 Hz clock store so playhead ticks only redraw the waveform scrubber & time labels,
    /// not the entire 1,500-line TakeReviewSheet.
    let clockStore = ReviewClockStore()
    var position: Double {
        get { clockStore.position }
        set {
            if abs(clockStore.position - newValue) > 1e-6 || (newValue == 0 && clockStore.position != 0) {
                clockStore.position = newValue
            }
            updateActiveLyricIndex()
        }
    }
    @Published private(set) var activeLyricIndex: Int? = nil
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
    @Published var mode: Mode = .dry { didSet { syncLiveParams(); scheduleReviewPersist() } }
    @Published var vocal: Float = 1 { didSet { syncLiveParams(); scheduleReviewPersist() } }
    @Published var backing: Float { didSet { syncLiveParams(); scheduleReviewPersist() } }
    @Published private(set) var vocalAutoBoostDB: Float = 0
    @Published var effects: VocalSettings {
        didSet {
            effectsNotice = ""
            syncLiveParams()
            scheduleReviewPersist()
        }
    }
    @Published var proMode: Bool {
        didSet {
            effectsNotice = ""
            syncLiveParams()
            scheduleReviewPersist()
        }
    }
    @Published var proRackSettings: ProRackSettings {
        didSet {
            effectsNotice = ""
            syncLiveParams()
            scheduleReviewPersist()
        }
    }
    @Published var showProRackSheet: Bool = false
    @Published var showSaveProPresetPopover: Bool = false
    @Published var saveProPresetName: String = ""

    func saveCurrentProPreset(name: String) {
        let saved = ProUserPresetStore.shared.save(name: name, settings: proRackSettings)
        proRackSettings.presetId = saved.id
        effectsNotice = "已保存预设「\(saved.name)」（实时返听与其他录音均可载入）"
    }

    func exportProPresetFile() {
        let panel = NSSavePanel()
        panel.title = "导出录音专业预设 (.ktpreset)"
        panel.nameFieldStringValue = "\(request.take.songName)-ProRack.ktpreset"
        if panel.runModal() == .OK, let url = panel.url {
            let file = KTakeProPresetFile(
                name: url.deletingPathExtension().lastPathComponent,
                createdAt: ISO8601DateFormatter().string(from: Date()),
                settings: proRackSettings
            )
            if let data = try? JSONEncoder().encode(file) {
                try? data.write(to: url, options: .atomic)
                effectsNotice = "已导出预设文件：\(url.lastPathComponent)"
            }
        }
    }

    func importProPresetFile() {
        let panel = NSOpenPanel()
        panel.title = "导入 KTake Pro 预设 (.ktpreset)"
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(KTakeProPresetFile.self, from: data) {
            proRackSettings = decoded.settings
            proMode = true
            if !effects.enabled { effects.enabled = true }
            effectsNotice = "已载入预设「\(decoded.name)」"
        }
    }
    @Published var offsetMS = 0 {
        didSet {
            if offsetMS != oldValue {
                updateEffectiveDuration()
                syncLiveParams()
                scheduleReviewPersist()
            }
        }
    }
    @Published var versions: [TakePatch]
    @Published var selectedPatchIDs: Set<UUID>
    @Published var selectedBackingID: String?
    @Published private(set) var markA: Double?
    @Published private(set) var markB: Double?
    @Published private(set) var waveformBars: [Float] = []

    nonisolated static func computeWaveformBars(_ samples: [Float], barCount: Int = 220) -> [Float] {
        guard !samples.isEmpty, barCount > 0 else { return [] }
        let n = samples.count
        let buckets = min(barCount, n)
        var peaks = [Float](repeating: 0, count: buckets)
        var maxPeak: Float = 0.0001
        for b in 0..<buckets {
            let start = (b * n) / buckets
            let end = max(start + 1, ((b + 1) * n) / buckets)
            let strideStep = max(1, (end - start) / 64)
            var p: Float = 0
            var i = start
            while i < end {
                let a = abs(samples[i])
                if a > p { p = a }
                i += strideStep
            }
            peaks[b] = p
            if p > maxPeak { maxPeak = p }
        }
        let norm: Float = maxPeak > 0.02 ? maxPeak : 0.02
        return peaks.map { min(1.0, max(0.04, pow(min(1.0, $0 / norm), 0.72))) }
    }
    @Published private(set) var restoredFromDisk = false
    @Published private(set) var lyricLines: [(index: Int, startSec: Double, endSec: Double, text: String)] = [] {
        didSet { updateActiveLyricIndex() }
    }

    var takesDirectory: URL { request.vocalURL.deletingLastPathComponent() }
    var isFinishedMix: Bool { request.take.isFinishedMix == true }
    private func updateActiveLyricIndex() {
        let next: Int?
        if lyricLines.isEmpty {
            next = nil
        } else {
            let t = clockStore.position
            var matched: Int? = nil
            for line in lyricLines {
                if t >= line.startSec - 0.05 { matched = line.index }
                else { break }
            }
            next = matched
        }
        if activeLyricIndex != next {
            activeLyricIndex = next
        }
    }
    var activePatches: [TakePatch] {
        versions
            .filter { selectedPatchIDs.contains($0.id) }
            .sorted { $0.take.createdAt < $1.take.createdAt }
    }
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
    private var rawDryVocal48k: [Float]?
    private var baseVocalDuration: Double = 0.05
    var isScrubbingTimeline = false
    private var patchPCMCache: [UUID: [Float]] = [:]
    private var pendingPatchPersistTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingPatchPersistActions: [UUID: () -> Void] = [:]

    private func updateEffectiveDuration() {
        duration = max(0.05, baseVocalDuration + max(0.0, Double(offsetMS) / 1000.0))
        if position > duration { position = duration }
    }

    private func patchSignature(for patches: [TakePatch]) -> String {
        patches.map { "\($0.id.uuidString):\($0.offsetMS):\(String(format: "%.1f", $0.gainDB))" }.joined(separator: ",")
    }
    private var exportTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var automaticGeneration = UUID()
    private var initialized = false
    private var reviewPersistTask: Task<Void, Never>?
    private var onPersistReview: ((Float, Float, Int, Bool, VocalSettings, Bool, ProRackSettings) -> Void)?
    @Published var liveScore: Int?
    @Published var liveGrade: String?
    @Published var liveLineScores: [TakeLineScore]?
    private var scoreGuideLoader: (() -> PitchGuideTrack?)?
    private var onSaveScore: ((Int, String, [TakeLineScore]?) -> Void)?

    func jumpToWeakPhrase(_ item: TakeLineScore) {
        let origin = captureSongSec
        let voiceDelay = max(0, Double(offsetMS) / 1000.0)
        let relStart = max(0, min(max(0, duration - 0.5), item.timeSec - origin + voiceDelay))
        let relEnd = min(duration, relStart + 4.5)
        markA = relStart
        markB = max(relStart + 0.5, relEnd)
        movePlayhead(to: relStart)
    }

    func configureReviewPersistence(_ handler: @escaping (Float, Float, Int, Bool, VocalSettings, Bool, ProRackSettings) -> Void) {
        onPersistReview = handler
    }

    func proRackTelemetry() -> ProRackLiveTelemetry {
        livePlayer.proRackTelemetry()
    }

    func applyAutoMixMappedProRack(openConsole: Bool = false) {
        guard let result = automaticResult else { return }
        proRackSettings = result.recommendedProRack
        proMode = true
        if !effects.enabled { effects.enabled = true }
        effectsNotice = "已将本次自动混音结果映射为专业模式参数，可在调音台继续精调。"
        if openConsole { showProRackSheet = true }
    }

    func configureScoreRecalculation(
        guideLoader: @escaping () -> PitchGuideTrack?,
        onSaveScore: @escaping (Int, String, [TakeLineScore]?) -> Void
    ) {
        self.scoreGuideLoader = guideLoader
        self.onSaveScore = onSaveScore
    }

    func recalculateScoreFromCurrentVocal() {
        guard !isFinishedMix else { return }
        let guide = scoreGuideLoader?()
        let snap = livePlayer.snapshotForExport()
        let activeSamples: [Float]
        if automaticResult != nil, let auto = snap.autoVocal, !auto.isEmpty {
            activeSamples = auto
        } else if !snap.dryVocal.isEmpty {
            activeSamples = snap.dryVocal
        } else {
            return
        }
        let captureSec = captureSongSec
        let pitchSemis = request.take.pitchSemitones ?? 0
        let lyricDelay = request.take.recordedLyricDelay ?? 0
        let scriptMode = LyricScriptMode.loadSaved()
        let lrcDoc: Lyrics? = request.lyricsURL
            .flatMap { try? Lyrics.readText(from: $0) }
            .flatMap { try? Lyrics.parse($0) }
            .map { $0.converted(to: scriptMode) }
        Task.detached(priority: .utility) { [weak self] in
            guard let res = SingingScoreEngine.evaluateOfflineFromSamples(
                samples: activeSamples,
                sampleRate: Double(LiveTakeReviewPlayer.sampleRate),
                captureSongSec: captureSec,
                pitchSemitones: pitchSemis,
                guide: guide,
                lyrics: lrcDoc,
                lyricDelaySec: lyricDelay
            ) else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.liveScore = res.score
                self.liveGrade = res.grade
                if !res.lineScores.isEmpty {
                    self.liveLineScores = res.lineScores
                }
                self.onSaveScore?(res.score, res.grade, res.lineScores.isEmpty ? nil : res.lineScores)
            }
        }
    }

    private func scheduleReviewPersist() {
        guard initialized, onPersistReview != nil else { return }
        reviewPersistTask?.cancel()
        reviewPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.flushReviewPersist()
        }
    }

    private func flushReviewPersist() {
        reviewPersistTask?.cancel()
        reviewPersistTask = nil
        guard initialized, let handler = onPersistReview else { return }
        handler(vocal, backing, offsetMS, mode == .mix, effects.bounded, proMode, proRackSettings)
    }

    var captureSongSec: Double {
        let songStart = request.take.videoStartSeconds.isFinite ? max(0, request.take.videoStartSeconds) : 0
        return request.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? songStart
    }

    init(request: TakeReviewRequest) {
        self.request = request
        self.livePlayer = LiveTakeReviewPlayer(outputUID: request.outputUID)
        if let vURL = request.videoURL, FileManager.default.isReadableFile(atPath: vURL.path) {
            let vp = AVPlayer(url: vURL)
            vp.isMuted = true
            vp.volume = 0
            vp.automaticallyWaitsToMinimizeStalling = false
            self.videoPlayer = vp
        } else {
            self.videoPlayer = nil
        }
        duration = request.take.duration
        let sortedVersions = request.versions.sorted { $0.take.createdAt < $1.take.createdAt }
        self.versions = sortedVersions
        let validIDs = Set(sortedVersions.map(\.id))
        let initialSelected = Set(request.take.effectiveAdoptedPunchIDs.filter { validIDs.contains($0) })
        self.selectedPatchIDs = initialSelected
        selectedBackingID = request.initialBackingID ?? request.backingOptions.first?.id
        markA = nil
        markB = nil
        let savedVocal = request.take.reviewVocalVolume ?? 1.0
        vocal = savedVocal.isFinite ? min(3, max(0, savedVocal)) : 1.0
        let volume = request.take.reviewBackingVolume ?? request.take.backingVolume ?? 0.65
        backing = volume.isFinite ? min(1.2, max(0, volume)) : 0.65
        offsetMS = request.take.reviewOffsetMS ?? 0
        effects = (request.take.reviewEffects ?? request.reviewEffects).bounded
        proMode = request.take.isFinishedMixTake ? false : (request.take.reviewProMode ?? request.initialProMode)
        proRackSettings = request.take.reviewProRack ?? request.initialProRack
        livePlayer.onPlaybackFinished = { [weak self] reachedAuditionEnd in
            Task { @MainActor in
                guard let self else { return }
                self.stopPositionTimer()
                self.videoPlayer?.pause()
                self.isPlaying = false
                if reachedAuditionEnd, let audition = self.auditionRange {
                    self.position = min(self.duration, audition.end)
                    self.syncVideoPosition(to: self.position, force: true)
                    self.clearAudition()
                } else {
                    self.position = self.duration
                }
            }
        }
        syncVideoPosition(to: 0, force: true)
    }

    private func videoTargetTime(for takePos: Double) -> Double {
        let backingDelay = max(0, -Double(offsetMS) / 1000.0)
        return max(0, captureSongSec + takePos - backingDelay)
    }

    private func syncVideoPosition(to takePos: Double, force: Bool) {
        guard let vp = videoPlayer else { return }
        let target = videoTargetTime(for: takePos)
        if !force {
            let cur = CMTimeGetSeconds(vp.currentTime())
            if cur.isFinite && abs(cur - target) < 0.22 { return }
        }
        vp.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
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
                listeningToAutomatic: listeningToAutomatic && automaticResult != nil,
                proMode: !isFinishedMix && proMode,
                proRack: proRackSettings
            )
        )
    }

    func prepare() async {
        let initial = !initialized
        if initial { initialized = true }
        resetAutomatic(clearDisk: false)
        let resumePos = position
        let wasPlaying = isPlaying
        let source = isFinishedMix ? nil : activeBackingURL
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
            let currentPatches = isFinishedMix ? [] : activePatches
            let plan = try await TakeMix.build(
                for: request,
                backingURL: backingURL,
                originalMixURL: activeOriginalMixURL,
                referenceVocalURL: activeReferenceVocalURL,
                rawBackingURL: backingExists ? source : nil,
                vocalDelayMS: 0,
                patches: currentPatches
            )
            try Task.checkCancellation()

            // Fast-path: cache raw 48k vocal & each patch's PCM so toggling any multi-patch checkbox is instant!
            let existingRaw = rawDryVocal48k
            let existingPatchCache = patchPCMCache
            let existingBacking: LiveTakeReviewPlayer.StereoPCM? = backingURL.flatMap { backingPCMCache[$0] }
            let reqVocalURL = request.vocalURL
            let capOrigin = captureSongSec
            let finishedMode = isFinishedMix

            let playerRef = livePlayer
            let decoded: ([Float], [Float], [UUID: [Float]], LiveTakeReviewPlayer.StereoPCM?, [Float], Float, LiveTakeReviewPlayer.StereoPCM?) = try await Task.detached(priority: .userInitiated) {
                let rawMono: [Float]
                let finishedStereo: LiveTakeReviewPlayer.StereoPCM?
                if finishedMode {
                    let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: reqVocalURL)
                    finishedStereo = vocalStereo
                    rawMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                } else if let existingRaw {
                    finishedStereo = nil
                    rawMono = existingRaw
                } else {
                    finishedStereo = nil
                    let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: reqVocalURL)
                    rawMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                }
                var updatedCache = existingPatchCache
                var inputs: [TakePatchCompositor.PatchInput] = []
                for p in currentPatches {
                    let pMono: [Float]
                    if let cached = updatedCache[p.id] {
                        pMono = cached
                    } else if FileManager.default.isReadableFile(atPath: p.url.path),
                              let pStereo = try? LiveTakeReviewPlayer.decodeStereo48k(url: p.url) {
                        let m = (0..<pStereo.frameCount).map { (pStereo.left[$0] + pStereo.right[$0]) * 0.5 }
                        updatedCache[p.id] = m
                        pMono = m
                    } else {
                        continue
                    }
                    let pStart = p.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? p.take.videoStartSeconds
                    inputs.append(TakePatchCompositor.PatchInput(
                        samples: pMono,
                        startSec: p.range.start,
                        endSec: p.range.end,
                        relativeStartSec: pStart - capOrigin,
                        offsetSec: Double(p.offsetMS) / 1000.0,
                        gainLinear: TakePatchCompositor.gainLinear(fromDB: p.gainDB)
                    ))
                }
                let vocalMono = inputs.isEmpty
                    ? rawMono
                    : TakePatchCompositor.compose(original: rawMono, patches: inputs, sampleRate: LiveTakeReviewPlayer.sampleRate)
                let backingPCM: LiveTakeReviewPlayer.StereoPCM?
                if finishedMode {
                    backingPCM = nil
                } else if let existingBacking {
                    backingPCM = existingBacking
                } else {
                    backingPCM = try backingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) }
                }
                let bars = Self.computeWaveformBars(vocalMono)
                let preGain: Float = finishedMode ? 1.0 : LiveTakeReviewPlayer.computeSafeVocalPreGain(vocalMono)
                playerRef.prewarmEngineIfNeeded()
                return (rawMono, vocalMono, updatedCache, backingPCM, bars, preGain, finishedStereo)
            }.value
            try Task.checkCancellation()

            rawDryVocal48k = decoded.0
            patchPCMCache = decoded.2
            if let backingURL, let bPCM = decoded.3 {
                backingPCMCache[backingURL] = bPCM
            }

            mix = plan
            hasMix = !isFinishedMix && backingURL != nil
            canAlign = !isFinishedMix && backingURL != nil
            baseVocalDuration = max(0.05, Double(decoded.1.count) / Double(LiveTakeReviewPlayer.sampleRate))
            updateEffectiveDuration()
            lyricLines = parsedLyricsForTake
            if initial {
                if isFinishedMix {
                    mode = .dry
                } else if let savedWithBacking = request.take.reviewWithBacking {
                    mode = (savedWithBacking && hasMix) ? .mix : .dry
                } else {
                    mode = hasMix ? .mix : .dry
                }
            }
            livePlayer.setSources(dryVocal48k: decoded.1, backing48k: decoded.3, autoVocal48k: nil, precomputedDryPreGain: decoded.5, dryStereo48k: decoded.6)
            waveformBars = decoded.4
            let preGain = decoded.5
            vocalAutoBoostDB = (!isFinishedMix && preGain > 1.05) ? Float(20.0 * log10(Double(preGain))) : 0

            // Restore persisted AutoMix / Auto-Tune state if cached for this exact backing + punch combination
            if !isFinishedMix {
                let expectedBacking = selectedBackingID
                let expectedPatches = currentPatches.map(\.id)
                let expectedPatchSig = patchSignature(for: currentPatches)
                let dir = takesDirectory
                let tid = request.take.id
                let cachedAuto = await Task.detached(priority: .userInitiated) {
                    AutomaticTakeMix.loadFromDisk(
                        in: dir,
                        takeID: tid,
                        expectedBackingID: expectedBacking,
                        expectedPatchIDs: expectedPatches,
                        expectedPatchSignature: expectedPatchSig
                    )
                }.value
                if !Task.isCancelled, let restored = cachedAuto {
                    automaticResult = restored.mix
                    pitchDiscrepancies = restored.meta.pitch.discrepancies
                    applyAutomaticPitch = restored.meta.applyPitch
                    automaticVocalTrim = restored.meta.vocalTrimDB
                    if initial && request.take.reviewOffsetMS == nil && restored.meta.offsetMS != 0 {
                        offsetMS = restored.meta.offsetMS
                    }
                    restoredFromDisk = true
                    let enabledIDs = Set(restored.meta.pitch.discrepancies.filter(\.enabled).map(\.id))
                    let pitchOnly = restored.mix.rebuildPitchOnlyVocal(enabledIDs: enabledIDs)
                    livePlayer.setAutoVocal(restored.mix.correctedVocal, pitchOnly: pitchOnly)
                    listeningToAutomatic = restored.meta.listeningToAutomatic
                    if listeningToAutomatic && hasMix && request.take.reviewWithBacking != false { mode = .mix }
                    refreshAutomaticNotice(result: restored.mix, restored: true)
                }
            }

            syncLiveParams()
            movePlayhead(to: min(duration, max(0, resumePos)))
            if wasPlaying, position < (auditionRange?.end ?? duration) - 0.04 {
                startLivePlayback()
            }
            if isFinishedMix {
                notice = "外部成品音轨 · 保留原立体声声场（不叠加原曲伴奏）。"
            } else if source == nil {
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
            let fallbackURL = request.vocalURL
            let fallbackData: ([Float], [Float], Float)? = await Task.detached(priority: .userInitiated) {
                guard let dryStereo = try? LiveTakeReviewPlayer.decodeStereo48k(url: fallbackURL) else { return nil }
                let mono = (0..<dryStereo.frameCount).map { (dryStereo.left[$0] + dryStereo.right[$0]) * 0.5 }
                let bars = Self.computeWaveformBars(mono)
                let preGain = LiveTakeReviewPlayer.computeSafeVocalPreGain(mono)
                return (mono, bars, preGain)
            }.value
            if !Task.isCancelled, let (mono, bars, preGain) = fallbackData {
                baseVocalDuration = max(0.05, Double(mono.count) / Double(LiveTakeReviewPlayer.sampleRate))
                updateEffectiveDuration()
                livePlayer.setSources(dryVocal48k: mono, backing48k: nil, autoVocal48k: nil, precomputedDryPreGain: preGain)
                waveformBars = bars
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
                    if !self.isScrubbingTimeline {
                        self.position = min(self.duration, max(0, self.livePlayer.positionSec))
                        self.syncVideoPosition(to: self.position, force: false)
                    }
                } else {
                    self.stopPositionTimer()
                    self.videoPlayer?.pause()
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
            syncVideoPosition(to: position, force: true)
            videoPlayer?.play()
            startPositionTimer()
        } catch {
            isPlaying = false
            videoPlayer?.pause()
            notice = "无法播放这条录音：\(error.localizedDescription)"
        }
    }

    func renderAutomatic() {
        guard !isFinishedMix, hasMix, !isPreparing, !isExporting, automaticTask == nil else { return }
        let generation = UUID()
        let applyPitch = applyAutomaticPitch
        let vocalTrim = automaticVocalTrim
        let backingURL = preparedBackingURL ?? activeBackingURL
        let origURL = activeOriginalMixURL
        let refURL = activeReferenceVocalURL
        let rawBacking = activeBackingURL
        let delayMS = offsetMS
        let patches = activePatches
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
                    patches: patches
                )
                let result = try await AutomaticTakeMix.prepare(from: alignedMix, applyPitch: applyPitch, vocalTrimDB: vocalTrim, progress: report)
                guard let self, !Task.isCancelled, self.automaticGeneration == generation else { return }
                self.automaticTask = nil
                self.automaticPhase = nil
                self.automaticResult = result
                self.pitchDiscrepancies = result.pitch.discrepancies
                self.restoredFromDisk = false
                let enabledIDs = Set(result.pitch.discrepancies.filter(\.enabled).map(\.id))
                let pitchOnly = result.rebuildPitchOnlyVocal(enabledIDs: enabledIDs)
                self.livePlayer.setAutoVocal(result.correctedVocal, pitchOnly: pitchOnly)
                if self.proMode {
                    self.proRackSettings = result.recommendedProRack
                    if !self.effects.enabled { self.effects.enabled = true }
                    self.effectsNotice = "已同步生成专业模式参数，打开调音台即可自由精调。"
                }
                self.refreshAutomaticNotice(result: result, restored: false)
                self.mode = .mix
                self.selectAutomatic(true, persist: false)
                self.persistAutomaticState(includeBaseBuffers: true)
                self.recalculateScoreFromCurrentVocal()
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

    func resetAutomatic(clearDisk: Bool = true) {
        if clearDisk {
            AutomaticTakeMix.clearDiskCache(in: takesDirectory, takeID: request.take.id)
        }
        listeningToAutomatic = false
        restoredFromDisk = false
        livePlayer.setAutoVocal(nil)
        syncLiveParams()
        cancelAutomatic()
        automaticResult = nil
        pitchDiscrepancies = []
        automaticNotice = ""
    }

    private func persistAutomaticState(includeBaseBuffers: Bool) {
        guard let result = automaticResult else { return }
        let current = activePatches
        result.saveToDisk(
            in: takesDirectory,
            takeID: request.take.id,
            backingID: selectedBackingID,
            adoptedPatchIDs: current.map(\.id),
            patchSignature: patchSignature(for: current),
            offsetMS: offsetMS,
            applyPitch: applyAutomaticPitch,
            vocalTrimDB: automaticVocalTrim,
            listeningToAutomatic: listeningToAutomatic,
            discrepancies: pitchDiscrepancies,
            includeBaseBuffers: includeBaseBuffers
        )
    }

    private func refreshAutomaticNotice(result: AutomaticTakeMix, restored: Bool = false) {
        let activeCount = pitchDiscrepancies.filter(\.enabled).count
        let refText = restored
            ? "已恢复上次修音"
            : (result.usedSavedReference ? "已参考分离人声" : (result.pitch.comparedReference ? "已对照原唱" : "已完成本机处理"))
        if activeCount > 0 {
            automaticNotice = "\(refText) · 生效修音 \(activeCount) 处（自动保存）"
        } else if !pitchDiscrepancies.isEmpty {
            automaticNotice = "\(refText) · 已保留原音高（可点按恢复）"
        } else {
            automaticNotice = "\(refText) · 已保留原音高"
        }
    }

    func auditionDiscrepancy(_ item: VocalPitchCorrection.Discrepancy) {
        let voiceDelay = max(0, Double(offsetMS) / 1000.0)
        let target = min(duration, max(0, item.start + voiceDelay - 0.15))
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
        let hasAnyDefaultCorrected = pitchDiscrepancies.contains { $0.canToggle && $0.corrected }
        var changed = false
        for i in pitchDiscrepancies.indices where pitchDiscrepancies[i].canToggle {
            let target = enabled ? (hasAnyDefaultCorrected ? pitchDiscrepancies[i].corrected : true) : false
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
        let pitchOnly = result.rebuildPitchOnlyVocal(enabledIDs: enabledIDs)
        // Atomic live buffer swap: takes effect immediately without pausing playback!
        livePlayer.setAutoVocal(updatedVocal, pitchOnly: pitchOnly)
        refreshAutomaticNotice(result: result, restored: false)
        if !listeningToAutomatic {
            selectAutomatic(true, persist: false)
        }
        persistAutomaticState(includeBaseBuffers: false)
    }

    func selectAutomatic(_ selected: Bool, persist: Bool = true) {
        guard selected != listeningToAutomatic else { return }
        if selected && automaticResult == nil { return }
        // Seamless 0ms crossfade without pausing playback!
        listeningToAutomatic = selected
        syncLiveParams()
        if persist { persistAutomaticState(includeBaseBuffers: false) }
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
        syncVideoPosition(to: clamped, force: true)
    }

    func setMarkA(at seconds: Double? = nil) {
        let t = min(max(0, duration - 0.25), max(0, seconds ?? position))
        markA = t
        if let b = markB, b < t + 0.25 {
            markB = nil
        }
        exportNotice = ""
    }

    func setMarkB(at seconds: Double? = nil) {
        let t = min(duration, max(0, seconds ?? position))
        if let a = markA {
            if t >= a + 0.25 {
                markB = t
            } else if a - t >= 0.25 {
                // Allow marking end before start — auto-swap into valid [start, end]
                markB = a
                markA = t
            } else {
                exportNotice = "重录区间至少需要 0.25 秒。"
                return
            }
        } else {
            // If user clicks End first, anchor start 5s earlier (or 0)
            let autoStart = max(0, t - 5.0)
            guard t - autoStart >= 0.25 else {
                exportNotice = "重录区间至少需要 0.25 秒。"
                return
            }
            markA = autoStart
            markB = t
        }
        exportNotice = ""
    }

    func clearMarks() {
        markA = nil
        markB = nil
        clearAudition()
    }

    func punchSnippet(for range: PracticeRange) -> String {
        let overlapped = lyricLines.filter { $0.endSec > range.start + 0.1 && $0.startSec < range.end - 0.1 }
        if let first = overlapped.first, let last = overlapped.last {
            let a = String(first.text.prefix(16))
            let b = String(last.text.prefix(14))
            return first.index == last.index ? a : "\(a) … \(b)"
        }
        let prefix = videoPlayer != nil ? "视频片段" : "音频片段"
        return "\(prefix) \(preciseTimeLabel(range.start)) – \(preciseTimeLabel(range.end))"
    }

    func previewScrubVideo(to seconds: Double) {
        syncVideoPosition(to: min(duration, max(0, seconds)), force: true)
    }

    func audition() {
        guard let markedRange else { return }
        auditionRange(markedRange)
    }

    func auditionRange(_ range: PracticeRange) {
        let clamped = PracticeRange(start: max(0, range.start), end: min(duration, range.end))
        guard clamped.isValid else { return }
        auditionRange = clamped
        livePlayer.setAuditionEnd(seconds: clamped.end)
        movePlayhead(to: clamped.start)
        startLivePlayback()
    }

    func togglePatch(_ id: UUID, using adopt: ([UUID]) throws -> Void) {
        if selectedPatchIDs.contains(id) {
            selectedPatchIDs.remove(id)
        } else {
            selectedPatchIDs.insert(id)
        }
        persistAdoptedPatches(using: adopt)
    }

    func clearAllPatches(using adopt: ([UUID]) throws -> Void) {
        guard !selectedPatchIDs.isEmpty else { return }
        selectedPatchIDs.removeAll()
        persistAdoptedPatches(using: adopt)
    }

    func updatePatchTuning(
        _ id: UUID,
        offsetMS: Int? = nil,
        gainDB: Float? = nil,
        using persist: @escaping (UUID, Int, Float) throws -> Void
    ) {
        guard let idx = versions.firstIndex(where: { $0.id == id }) else { return }
        let curOffset = versions[idx].offsetMS
        let curGain = versions[idx].gainDB
        let nextOffset = min(1000, max(-1000, offsetMS ?? curOffset))
        let nextGain: Float = {
            let v = gainDB ?? curGain
            return v.isFinite ? min(12, max(-12, v)) : 0
        }()
        versions[idx].take.punchOffsetMS = nextOffset == 0 ? nil : nextOffset
        versions[idx].take.punchGainDB = abs(nextGain) < 0.05 ? nil : nextGain

        let wasAdopted = selectedPatchIDs.contains(id)
        if wasAdopted {
            if automaticResult != nil {
                resetAutomatic(clearDisk: true)
                exportNotice = "补录参数已调整（实时生效）· 如需重新修音请再点一键自动混音。"
            }
            recompositeLiveDryVocal()
        }

        pendingPatchPersistTasks[id]?.cancel()
        let action: () -> Void = { [weak self] in
            do {
                try persist(id, nextOffset, nextGain)
            } catch {
                self?.exportNotice = error.localizedDescription
            }
        }
        pendingPatchPersistActions[id] = action
        pendingPatchPersistTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pendingPatchPersistTasks.removeValue(forKey: id)
            let run = self.pendingPatchPersistActions.removeValue(forKey: id)
            run?()
        }
    }

    func autoAlignPatch(
        _ id: UUID,
        using persist: @escaping (UUID, Int, Float) throws -> Void
    ) {
        guard let patch = versions.first(where: { $0.id == id }),
              let origMono = rawDryVocal48k else { return }
        let capOrigin = captureSongSec
        let patchURL = patch.url
        let range = patch.range
        let pStart = patch.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? patch.take.videoStartSeconds
        let cachedPCM = patchPCMCache[id]

        Task { [weak self] in
            guard let self else { return }
            let pMono: [Float]?
            if let cachedPCM {
                pMono = cachedPCM
            } else {
                pMono = await Task.detached(priority: .userInitiated) {
                    guard FileManager.default.isReadableFile(atPath: patchURL.path),
                          let stereo = try? LiveTakeReviewPlayer.decodeStereo48k(url: patchURL) else { return nil }
                    return (0..<stereo.frameCount).map { (stereo.left[$0] + stereo.right[$0]) * 0.5 }
                }.value
                if let pMono { self.patchPCMCache[id] = pMono }
            }
            guard let pMono else {
                self.exportNotice = "无法读取该重录片段音频。"
                return
            }
            let relStart = pStart - capOrigin
            let estimated = await Task.detached(priority: .userInitiated) {
                TakePatchCompositor.estimateAutoOffsetMS(
                    original: origMono,
                    patch: pMono,
                    range: range,
                    relativeStartSec: relStart,
                    sampleRate: LiveTakeReviewPlayer.sampleRate
                )
            }.value
            if let ms = estimated {
                self.updatePatchTuning(id, offsetMS: ms, using: persist)
                self.exportNotice = ms == 0
                    ? "已自动检测：该补录片段已贴合（0 ms）"
                    : String(format: "已自动对齐该补录片段：%@%d ms（可继续手动微调）", ms > 0 ? "+" : "", ms)
            } else {
                self.exportNotice = "原片段人声较弱或唱法差异较大，请点击按钮手动微调对齐。"
            }
        }
    }

    private func recompositeLiveDryVocal() {
        guard let rawMono = rawDryVocal48k else { return }
        let current = activePatches
        if current.isEmpty {
            livePlayer.updateDryVocal(rawMono)
            return
        }
        let capOrigin = captureSongSec
        var inputs: [TakePatchCompositor.PatchInput] = []
        for p in current {
            guard let pMono = patchPCMCache[p.id] else { continue }
            let pStart = p.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? p.take.videoStartSeconds
            inputs.append(TakePatchCompositor.PatchInput(
                samples: pMono,
                startSec: p.range.start,
                endSec: p.range.end,
                relativeStartSec: pStart - capOrigin,
                offsetSec: Double(p.offsetMS) / 1000.0,
                gainLinear: TakePatchCompositor.gainLinear(fromDB: p.gainDB)
            ))
        }
        let composited = inputs.isEmpty
            ? rawMono
            : TakePatchCompositor.compose(original: rawMono, patches: inputs, sampleRate: LiveTakeReviewPlayer.sampleRate)
        livePlayer.updateDryVocal(composited)
    }

    func auditionPatchWithContext(_ patch: TakePatch) {
        let voiceDelay = max(0, Double(offsetMS) / 1000.0)
        let start = max(0, patch.range.start + voiceDelay - 0.6)
        let end = min(duration, patch.range.end + voiceDelay + 0.6)
        auditionRange(PracticeRange(start: start, end: end))
    }

    func deletePatch(_ id: UUID, using delete: (UUID) throws -> Void) {
        pendingPatchPersistTasks.removeValue(forKey: id)?.cancel()
        pendingPatchPersistActions.removeValue(forKey: id)
        do {
            try delete(id)
            versions.removeAll { $0.id == id }
            selectedPatchIDs.remove(id)
            patchPCMCache.removeValue(forKey: id)
            exportNotice = "已删除该重录片段。"
        } catch {
            exportNotice = error.localizedDescription
        }
    }

    private func persistAdoptedPatches(using adopt: ([UUID]) throws -> Void) {
        let ordered = activePatches.map(\.id)
        do {
            try adopt(ordered)
            exportNotice = ordered.isEmpty
                ? "已取消所有覆盖，恢复回听原版。"
                : "已启用 \(ordered.count) 段重录覆盖原录音（原始 WAV 完整保留）。"
            recalculateScoreFromCurrentVocal()
        } catch {
            exportNotice = error.localizedDescription
        }
    }

    var parsedLyricsForTake: [(index: Int, startSec: Double, endSec: Double, text: String)] {
        let scriptMode = LyricScriptMode.loadSaved()
        guard let url = request.lyricsURL,
              let text = try? Lyrics.readText(from: url),
              let rawDoc = try? Lyrics.parse(text),
              !rawDoc.lines.isEmpty else { return [] }
        let doc = rawDoc.converted(to: scriptMode)
        let delay = request.take.recordedLyricDelay ?? 0
        let origin = captureSongSec
        let takeDur = max(0.5, duration)
        let nonEmpty = doc.lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var items: [(index: Int, startSec: Double, endSec: Double, text: String)] = []
        for (i, line) in nonEmpty.enumerated() {
            let s = line.time - origin + delay
            let nextS = (i + 1 < nonEmpty.count) ? (nonEmpty[i + 1].time - origin + delay) : (s + 4.5)
            let e = min(takeDur, max(s + 0.6, min(nextS, s + 8.0)))
            if e > 0.15 && s < takeDur - 0.15 {
                items.append((index: items.count, startSec: max(0, s), endSec: min(takeDur, e), text: line.text))
            }
        }
        return items
    }

    private func clearAudition() {
        auditionRange = nil
        livePlayer.setAuditionEnd(seconds: nil)
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            if position >= duration - 0.05 { seek(to: 0) }
            startLivePlayback()
        }
    }

    func stopAuditionPlayback() {
        clearAudition()
        pause()
    }

    private func pause() {
        stopPositionTimer()
        livePlayer.pause()
        videoPlayer?.pause()
        isPlaying = false
    }

    func export() {
        guard !isPreparing, !isExporting else { return }
        let automatic = listeningToAutomatic ? automaticResult : nil
        let finishedMode = isFinishedMix
        pause()
        let destination: URL
        if let qaURL = QAEnvironment.dequeueSaveURL() {
            destination = qaURL
        } else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.wav]
            panel.nameFieldStringValue = TakeReviewExportHelper.defaultExportFileName(
                baseName: request.vocalURL.deletingPathExtension().lastPathComponent,
                isFinishedMix: finishedMode,
                hasPatches: !selectedPatchIDs.isEmpty,
                isAutomatic: automatic != nil,
                includesMix: hasMix && mode == .mix
            )
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            destination = picked
        }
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
                let finalSnap = try TakeReviewExportHelper.resolveExportSnapshot(
                    liveSnapshot: snap,
                    isFinishedMix: finishedMode,
                    fallbackVocalURL: fallbackVocalURL,
                    fallbackBackingURL: fallbackBackingURL
                )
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
        let scriptMode = LyricScriptMode.loadSaved()
        let parsedLyrics: Lyrics
        if let url = request.lyricsURL,
           let text = try? Lyrics.readText(from: url),
           let parsed = try? Lyrics.parse(text) {
            parsedLyrics = parsed.converted(to: scriptMode)
        } else {
            parsedLyrics = .empty
        }
        let backingDelay = max(0, -Double(offsetMS) / 1000.0)
        let timelineOffset = captureSongSec - backingDelay
        let initialRange = markedRange

        let activeAuto = listeningToAutomatic ? automaticResult : nil
        let fxSettings = effects
        syncLiveParams()
        let liveSnapshot = livePlayer.snapshotForExport()
        let fallbackVocalURL = activeAuto?.vocalURL ?? request.vocalURL
        let fallbackBackingURL = preparedBackingURL ?? activeBackingURL
        let finishedMode = isFinishedMix
        let audioLabel: String
        if finishedMode {
            audioLabel = fxSettings.enabled ? "成品音轨 + 效果" : "成品立体声"
        } else if activeAuto != nil {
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
            sourceVideoURL: request.videoURL,
            initialVideoOverlay: VideoCharacterOverlayLayout.loadSaved(),
            prepareAudio: {
                let files = FileManager.default
                let tempDir = files.temporaryDirectory.appendingPathComponent("KTake-share-src-\(UUID().uuidString)", isDirectory: true)
                try files.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let cleanup: @Sendable () -> Void = { try? FileManager.default.removeItem(at: tempDir) }
                do {
                    let vocalOut = tempDir.appendingPathComponent("vocal.wav")
                    let mixOut = tempDir.appendingPathComponent("mix.wav")
                    let finalSnap: LiveTakeReviewPlayer.ExportSnapshot
                    if !liveSnapshot.dryVocal.isEmpty || !(liveSnapshot.autoVocal?.isEmpty ?? true) || (liveSnapshot.dryStereo?.frameCount ?? 0) > 0 {
                        finalSnap = liveSnapshot
                    } else {
                        let vocalStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: fallbackVocalURL)
                        let vocalMono = (0..<vocalStereo.frameCount).map { (vocalStereo.left[$0] + vocalStereo.right[$0]) * 0.5 }
                        let backingPCM = try (!finishedMode && liveSnapshot.params.includesBacking) ? fallbackBackingURL.map { try LiveTakeReviewPlayer.decodeStereo48k(url: $0) } : nil
                        finalSnap = LiveTakeReviewPlayer.ExportSnapshot(
                            dryVocal: vocalMono,
                            backing: backingPCM,
                            autoVocal: nil,
                            params: liveSnapshot.params,
                            dryStereo: finishedMode ? vocalStereo : nil
                        )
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
        flushReviewPersist()
        for task in pendingPatchPersistTasks.values { task.cancel() }
        pendingPatchPersistTasks.removeAll()
        let pendingActions = Array(pendingPatchPersistActions.values)
        pendingPatchPersistActions.removeAll()
        for flush in pendingActions { flush() }
        exportTask?.cancel()
        cancelAutomatic()
        pause()
        videoPlayer?.pause()
        videoPlayer?.replaceCurrentItem(with: nil)
        livePlayer.stopAndClear()
        backingPCMCache.removeAll()
        rawDryVocal48k = nil
        patchPCMCache.removeAll()
        automaticResult = nil
    }
}

struct TakeReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: TakeReviewModel
    @ObservedObject private var userPresetStore = ProUserPresetStore.shared
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var shareSource: ShareExportSource?
    @State private var pendingAutoShare: Bool
    @State private var pitchChipsHeight: CGFloat = 34
    @State private var showPunchSelector = false
    @State private var pendingDeletePatchID: UUID?
    @State private var expandedPatchID: UUID?
    @State private var leftStageTab: Int = 0 // 0 = video (when available), 1 = lyrics
    private let photoMouth: PhotoMouthStore
    private let cuePunch: (PracticeRange, String?) -> Void
    private let adopt: ([UUID]) throws -> Void
    private let deletePunch: (UUID) throws -> Void
    private let tunePatch: (UUID, Int, Float) throws -> Void
    private let changeBacking: (TakeBackingOption, URL?) throws -> Void
    private let saveReviewSettings: ((Float, Float, Int, Bool, VocalSettings, Bool, ProRackSettings) -> Void)?

    init(request: TakeReviewRequest, photoMouth: PhotoMouthStore, autoOpenShare: Bool = false,
         cuePunch: @escaping (PracticeRange, String?) -> Void,
         adopt: @escaping ([UUID]) throws -> Void,
         deletePunch: @escaping (UUID) throws -> Void = { _ in },
         tunePatch: @escaping (UUID, Int, Float) throws -> Void = { _, _, _ in },
         changeBacking: @escaping (TakeBackingOption, URL?) throws -> Void = { _, _ in },
         saveReviewSettings: ((Float, Float, Int, Bool, VocalSettings, Bool, ProRackSettings) -> Void)? = nil,
         loadPitchGuide: (() -> PitchGuideTrack?)? = nil,
         saveScore: ((Int, String, [TakeLineScore]?) -> Void)? = nil) {
        let vm = TakeReviewModel(request: request)
        if let saveReviewSettings {
            vm.configureReviewPersistence(saveReviewSettings)
        }
        if let loadPitchGuide, let saveScore {
            vm.configureScoreRecalculation(guideLoader: loadPitchGuide, onSaveScore: saveScore)
        }
        _model = StateObject(wrappedValue: vm)
        _pendingAutoShare = State(initialValue: autoOpenShare)
        self.photoMouth = photoMouth
        self.cuePunch = cuePunch
        self.adopt = adopt
        self.deletePunch = deletePunch
        self.tunePatch = tunePatch
        self.changeBacking = changeBacking
        self.saveReviewSettings = saveReviewSettings
    }

    private struct BuildKey: Equatable { let versions: [UUID]; let backingID: String? }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ---- Top Studio Header ----
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(L("回听与混音")).font(.title3.bold())
                        if model.videoPlayer != nil {
                            Label(model.request.videoLabel.isEmpty ? "同步画面" : model.request.videoLabel, systemImage: "film")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(StudioTheme.accent.opacity(0.16), in: Capsule())
                                .foregroundStyle(StudioTheme.accent)
                        }
                        if model.automaticResult != nil {
                            Label(L("已保存自动修音"), systemImage: "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                        }
                    }
                    Text(model.request.take.songName).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker(L("回听模式"), selection: $model.mode) {
                    Text(TakeReviewModel.Mode.dry.rawValue).tag(TakeReviewModel.Mode.dry)
                    Text(TakeReviewModel.Mode.mix.rawValue).tag(TakeReviewModel.Mode.mix)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(!model.hasMix || model.isPreparing)
            }
            .padding(.horizontal, 20).padding(.vertical, 13)
            Divider()

            // ---- Main Widescreen Split Pane: Left Stage (Video/Lyrics + Timeline + Direct Punch Picker) | Right Mixer ----
            HStack(spacing: 0) {
                leftStagePane
                    .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        TakeScoreResultCard(
                            take: model.request.take,
                            scoreOverride: model.liveScore,
                            gradeOverride: model.liveGrade,
                            lineScoresOverride: model.liveLineScores,
                            onJumpToPhrase: { item in
                                model.jumpToWeakPhrase(item)
                            }
                        )
                        if model.request.backingOptions.count > 1 {
                            HStack(spacing: 10) {
                                Text(L("伴奏底轨")).font(.callout).foregroundStyle(.secondary)
                                Picker(L("伴奏底轨"), selection: Binding(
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
                        automaticControls
                        Divider()
                        if model.request.take.parentTakeID == nil, model.activeBackingURL != nil {
                            patchControls
                            Divider()
                        }
                        VStack(spacing: 10) {
                            gainSlider("人声音量", value: $model.vocal, range: 0...3,
                                       badge: (!model.listeningToAutomatic && model.vocalAutoBoostDB >= 1.0)
                                           ? String(format: "智能增益 +%.0fdB", model.vocalAutoBoostDB)
                                           : nil)
                                .disabled(model.isExporting)
                            gainSlider("伴奏音量", value: $model.backing, range: 0...1.2)
                                .disabled(!model.hasMix || model.mode == .dry || model.isExporting)
                        }
                        effectsControls
                        HStack(spacing: 6) {
                            Text(L("人声对齐")).font(.callout)
                            Spacer()
                            Button("−200") { model.offsetMS -= 200 }.controlSize(.small)
                            Button("−50") { model.offsetMS -= 50 }.controlSize(.small)
                            Text(String(format: "%+d ms", model.offsetMS)).monospacedDigit()
                                .font(.caption.monospacedDigit())
                                .frame(minWidth: 58, alignment: .center)
                                .accessibilityLabel("人声偏移 \(model.offsetMS) 毫秒")
                            Stepper("微调人声对齐", value: $model.offsetMS, step: 15).labelsHidden()
                            Button("+50") { model.offsetMS += 50 }.controlSize(.small)
                            Button("+200") { model.offsetMS += 200 }.controlSize(.small)
                            Button(L("归零")) { model.offsetMS = 0 }.disabled(model.offsetMS == 0).controlSize(.small)
                        }.disabled(!model.canAlign || model.isExporting)
                            .help(L("正值让人声变晚，负值让人声提前；伴奏不动仅移动人声，无上下限。"))
                        if model.isPreparing { ProgressView("正在准备伴奏…").controlSize(.small) }
                        else if !model.notice.isEmpty { Text(model.notice).font(.caption).foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 18).padding(.vertical, 14)
                }
                .frame(width: 455)
            }

            Divider()
            HStack {
                Text(model.exportNotice.isEmpty ? "左侧可看视频或歌词直接选定重录起止点，右侧混音参数、对齐与修音结果会自动保存。" : model.exportNotice)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.isExporting)
                Button(model.hasMix && model.mode == .mix ? exportTitle : "导出人声 WAV…") { model.export() }
                    .disabled(model.isPreparing || model.isExporting)
                Button {
                    openShareSheet()
                } label: {
                    Label(L("导出短视频/分享…"), systemImage: "film.stack")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isPreparing || model.isExporting)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 1040, idealWidth: 1120, minHeight: 660, idealHeight: 740)
        .studioSheet()
        .task(id: BuildKey(versions: model.activePatches.map(\.id), backingID: model.selectedBackingID)) {
            await model.prepare()
            if pendingAutoShare && !model.isPreparing {
                pendingAutoShare = false
                openShareSheet()
            }
        }
        .sheet(isPresented: $model.showProRackSheet) {
            ProRackStudioView(
                takeTitle: model.request.take.songName,
                settings: $model.proRackSettings,
                telemetryProvider: { model.proRackTelemetry() }
            )
            .studioSheet()
        }
        .sheet(item: $shareSource) { source in
            ShareExportSheet(source: source)
        }
        .sheet(isPresented: $showPunchSelector) {
            PunchLyricSelectorSheet(
                songName: model.request.take.songName,
                duration: model.duration,
                lyricLines: model.lyricLines,
                initialRange: model.markedRange,
                isPlaying: model.isPlaying,
                onAudition: { range in model.auditionRange(range) },
                onStopAudition: { model.stopAuditionPlayback() },
                onStartPunch: { range, snippet in
                    model.stopAuditionPlayback()
                    showPunchSelector = false
                    cuePunch(range, snippet)
                    dismiss()
                }
            )
            .studioSheet()
        }
        .alert(L("删除这条重录片段？"), isPresented: Binding(
            get: { pendingDeletePatchID != nil },
            set: { if !$0 { pendingDeletePatchID = nil } }
        )) {
            Button(L("删除"), role: .destructive) {
                if let id = pendingDeletePatchID {
                    if expandedPatchID == id { expandedPatchID = nil }
                    model.deletePatch(id, using: deletePunch)
                }
                pendingDeletePatchID = nil
            }
            Button(L("取消"), role: .cancel) { pendingDeletePatchID = nil }
        } message: {
            Text(L("仅删除该重录片段文件，原始录音不受影响。"))
        }
        .onDisappear { model.close() }
        .interactiveDismissDisabled(model.isExporting)
    }

    private var leftStagePane: some View {
        let hasVideo = model.videoPlayer != nil
        let hasLyrics = !model.lyricLines.isEmpty
        let canPunch = model.request.take.parentTakeID == nil && model.activeBackingURL != nil

        return VStack(spacing: 0) {
            // 1. Main Stage Viewport: Large Video OR Scrolling Synced Lyrics OR Clean Audio Stage
            ZStack(alignment: .topTrailing) {
                if let videoPlayer = model.videoPlayer, (!hasLyrics || leftStageTab == 0) {
                    ZStack(alignment: .bottom) {
                        ReviewVideoLayerView(player: videoPlayer)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black)

                        if hasLyrics, let activeIdx = model.activeLyricIndex,
                           let line = model.lyricLines.first(where: { $0.index == activeIdx }) {
                            Text(line.text)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 6)
                                .background(Color.black.opacity(0.62), in: Capsule())
                                .padding(.bottom, 14)
                                .lineLimit(1)
                        }
                    }
                } else if hasLyrics {
                    reviewLyricsStage(canPunch: canPunch)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: model.isPlaying ? "waveform.circle.fill" : "music.note.list")
                            .font(.system(size: 52))
                            .foregroundStyle(StudioTheme.accent.opacity(0.85))
                        Text(model.request.take.songName)
                            .font(.title3.weight(.bold))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        ReviewLargeClockView(clockStore: model.clockStore, duration: model.duration, seeking: seeking, seekPosition: seekPosition)
                        Text(L("拖动下方进度条定位起点与终点，可直接试听选段或重录任意片段"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        AppThemeStore.currentTheme == .light
                            ? LinearGradient(
                                colors: [StudioTheme.canvas, StudioTheme.library],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            : LinearGradient(
                                colors: [Color(red: 0.08, green: 0.06, blue: 0.13), Color(red: 0.12, green: 0.08, blue: 0.17)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                    )
                }

                if hasVideo && hasLyrics {
                    Picker(L("左侧视图"), selection: $leftStageTab) {
                        Text(L("视频画面")).tag(0)
                        Text(L("滚动歌词")).tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 156)
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background((hasVideo && (!hasLyrics || leftStageTab == 0)) ? Color.black : StudioTheme.canvas)

            Divider()

            // 2. Precision Transport + Visual A-B Range Scrubber + Direct Punch-In Controls
            VStack(spacing: 10) {
                // Visual vocal waveform timeline bar with highlighted [markA .. markB] & punch-in overlays
                ReviewWaveformTimelineView(
                    model: model,
                    clockStore: model.clockStore,
                    hasVideo: hasVideo,
                    seeking: $seeking,
                    seekPosition: $seekPosition
                )

                // Transport buttons + Direct A/B Punch Controls
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Button { model.seek(to: max(0, model.position - 5)) } label: {
                            Text("−5s").font(.caption2.monospacedDigit())
                        }.controlSize(.small).disabled(model.isPreparing || model.isExporting)
                        Button { model.seek(to: max(0, model.position - 1)) } label: {
                            Text("−1s").font(.caption2.monospacedDigit())
                        }.controlSize(.small).disabled(model.isPreparing || model.isExporting)
                        Button { model.toggle() } label: {
                            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                .frame(width: 24, height: 18)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityLabel(model.isPlaying ? "暂停回听" : "播放录音")
                        .disabled(model.isPreparing || model.isExporting)
                        Button { model.seek(to: min(model.duration, model.position + 1)) } label: {
                            Text("+1s").font(.caption2.monospacedDigit())
                        }.controlSize(.small).disabled(model.isPreparing || model.isExporting)
                        Button { model.seek(to: min(model.duration, model.position + 5)) } label: {
                            Text("+5s").font(.caption2.monospacedDigit())
                        }.controlSize(.small).disabled(model.isPreparing || model.isExporting)
                    }

                    Spacer(minLength: 6)

                    if canPunch {
                        HStack(spacing: 6) {
                            Button {
                                model.setMarkA(at: seeking ? seekPosition : model.position)
                            } label: {
                                Text(model.markA.map { "起 \(preciseTimeLabel($0))" } ?? "设起点")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                            }
                            .controlSize(.small)
                            .disabled(model.isPreparing || model.isExporting)
                            .help(L("将当前播放/画面位置设为重录起点"))

                            Button {
                                model.setMarkB(at: seeking ? seekPosition : model.position)
                            } label: {
                                Text(model.markB.map { "止 \(preciseTimeLabel($0))" } ?? "设终点")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                            }
                            .controlSize(.small)
                            .disabled(model.isPreparing || model.isExporting)
                            .help(L("将当前播放/画面位置设为重录终点"))

                            Button {
                                model.audition()
                            } label: {
                                Label(L("试听选段"), systemImage: "play.circle")
                                    .font(.caption)
                            }
                            .controlSize(.small)
                            .disabled(model.markedRange == nil || model.isPreparing || model.isExporting)

                            if model.markA != nil || model.markB != nil {
                                Button(L("清除")) { model.clearMarks() }
                                    .controlSize(.small)
                                    .disabled(model.isPreparing || model.isExporting)
                            }

                            Button {
                                if let range = model.markedRange {
                                    let snippet = model.punchSnippet(for: range)
                                    cuePunch(range, snippet)
                                    dismiss()
                                } else {
                                    showPunchSelector = true
                                }
                            } label: {
                                Label(model.markedRange != nil ? "重录此段" : "重录片段…", systemImage: "mic.badge.plus")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(StudioTheme.live)
                            .controlSize(.small)
                            .disabled(!model.hasMix || model.isPreparing || model.isExporting)
                            .help(model.markedRange != nil ? "按当前选定的起止区间进入重录模式（未开麦克风时将自动开启）" : "先点「设起点」「设终点」框选区间，或点击此处打开区间滑窗")
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(StudioTheme.inset.opacity(0.65))
        }
    }

    private func reviewLyricsStage(canPunch: Bool) -> some View {
        let activeIdx = model.activeLyricIndex
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(model.lyricLines, id: \.index) { line in
                        let isActive = (activeIdx == line.index)
                        let inRange: Bool = {
                            guard let r = model.markedRange else { return false }
                            return line.endSec > r.start + 0.08 && line.startSec < r.end - 0.08
                        }()
                        HStack(spacing: 10) {
                            Text(preciseTimeLabel(line.startSec))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .leading)
                            Text(line.text)
                                .font(.system(size: isActive ? 16 : 14, weight: isActive ? .bold : .regular))
                                .foregroundStyle(isActive ? StudioTheme.accent : (inRange ? StudioTheme.ink : StudioTheme.ink.opacity(0.76)))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(2)
                            if canPunch {
                                HStack(spacing: 4) {
                                    Button(L("起")) {
                                        model.setMarkA(at: max(0, line.startSec - 0.12))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help(L("设此句为重录起点"))
                                    Button(L("止")) {
                                        model.setMarkB(at: min(model.duration, line.endSec + 0.25))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help(L("设此句为重录终点"))
                                }
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9)
                                .fill(
                                    inRange ? StudioTheme.amber.opacity(0.18)
                                        : (isActive ? StudioTheme.accent.opacity(0.14) : StudioTheme.inset.opacity(0.7))
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .stroke(inRange ? StudioTheme.amber.opacity(0.45) : (isActive ? StudioTheme.accent.opacity(0.35) : Color.clear), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.seek(to: line.startSec)
                        }
                        .id(line.index)
                    }
                }
                .padding(16)
            }
            .onChange(of: activeIdx) { _, next in
                guard model.isPlaying, let next else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(next, anchor: .center)
                }
            }
        }
        .background(
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.06, blue: 0.13), Color(red: 0.11, green: 0.07, blue: 0.16)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func openShareSheet() {
        let cgPhoto = photoMouth.image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        shareSource = model.makeShareSource(photoImage: cgPhoto, photoPlacement: photoMouth.placement)
    }

    private var exportTitle: String {
        if model.isExporting { return "正在导出…" }
        return model.listeningToAutomatic ? "导出自动混音 WAV…" : "导出混音 WAV…"
    }

    @ViewBuilder
    private var automaticControls: some View {
        if model.isFinishedMix {
            HStack(spacing: 6) {
                Image(systemName: "hifispeaker.2.fill")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.accent)
                Text(L("已混音成品模式：保留立体声原声场，不叠加伴奏、自动修音与 K 歌评分。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } else {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let phase = model.automaticPhase {
                    ProgressView().controlSize(.small)
                    Text(phase.rawValue).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("取消处理")) { model.cancelAutomatic() }
                } else if model.automaticResult != nil {
                    Picker(L("混音试听版本"), selection: Binding(get: { model.listeningToAutomatic }, set: { model.selectAutomatic($0) })) {
                        Text(L("原始回听")).tag(false)
                        Text(L("自动混音")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Text(model.automaticNotice).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button(L("专业参数精调")) {
                        model.applyAutoMixMappedProRack(openConsole: true)
                    }
                    .controlSize(.small)
                    .help(L("将本次自动混音的 EQ / 去齿音 / 双级压缩 / 饱和 / 延迟 / 混响 / 伴奏闪避映射到专业模式并打开调音台精调（不含外部插件）。"))
                    Button(L("清除重算")) { model.resetAutomatic() }.controlSize(.small)
                } else {
                    Button(model.applyAutomaticPitch ? "自动修音与混音" : "自动混音") { model.renderAutomatic() }
                        .disabled(!model.hasMix)
                        .help(L("使用所选录音和对齐后的伴奏，在本机处理。"))
                    Toggle(L("修音"), isOn: $model.applyAutomaticPitch).toggleStyle(.checkbox)
                        .help(L("根据原唱音符和前后旋律连续平滑修音，支持实时单独取消任意一处。"))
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
                        Text(L("修音点位 \(enabledCount)/\(model.pitchDiscrepancies.count)（点时间试听 · 点右侧实时取消/恢复）"))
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
                                    .help(L("跳转并试听此处"))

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
                                        Text(L("待确认"))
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
                    Text(L("自动混音人声"))
                    Slider(value: $model.automaticVocalTrim, in: -6...12, step: 0.5)
                        .accessibilityLabel("自动混音人声增益微调")
                    Text(String(format: "%+.1f dB", model.automaticVocalTrim)).monospacedDigit()
                }
                .font(.caption)
                .disabled(!model.hasMix || model.isPreparing || model.isExporting)
                .help(L("相对于自动平衡，调高或调低人声与它的混响。"))
            }
        }
        }
    }

    private var patchControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label(L("重录片段"), systemImage: "waveform.badge.mic")
                    .font(.callout.weight(.semibold))
                if !model.versions.isEmpty {
                    let activeCount = model.selectedPatchIDs.count
                    Text(activeCount == 0 ? "原版（\(model.versions.count) 段备选）" : "已覆盖 \(activeCount)/\(model.versions.count) 段")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(activeCount > 0 ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.16)))
                        .foregroundStyle(activeCount > 0 ? Color.accentColor : Color.secondary)
                }
                Spacer()
                if !model.selectedPatchIDs.isEmpty {
                    Button(L("恢复原版")) { model.clearAllPatches(using: adopt) }
                        .controlSize(.small)
                }
                Button {
                    showPunchSelector = true
                } label: {
                    Label(L("滑窗微调…"), systemImage: "slider.horizontal.3")
                }
                .controlSize(.small)
                .disabled(!model.hasMix)
                .help(L("打开完整滑窗微调重录区间（也可直接在左侧画面/歌词上选起止点；进入重录时若未开麦克风将自动开启）"))
            }

            if model.versions.isEmpty {
                Text(L("在左侧看着视频或歌词点「设起点」「设终点」即可直接重录任意片段，录完可自由多选覆盖。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !model.versions.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(model.versions.enumerated()), id: \.element.id) { index, patch in
                            let isOn = model.selectedPatchIDs.contains(patch.id)
                            let isExpanded = expandedPatchID == patch.id
                            let hasTuning = patch.offsetMS != 0 || abs(patch.gainDB) >= 0.1
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 7) {
                                    Button {
                                        model.togglePatch(patch.id, using: adopt)
                                    } label: {
                                        Image(systemName: isOn ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                                    }
                                    .buttonStyle(.plain)

                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Text(L("重录 #\(index + 1)"))
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(isOn ? .primary : .secondary)
                                            Text(patch.range.label)
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            if hasTuning {
                                                Text(patchTuningBadge(offsetMS: patch.offsetMS, gainDB: patch.gainDB))
                                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                                    .background(Capsule().fill(StudioTheme.amber.opacity(0.18)))
                                                    .foregroundStyle(StudioTheme.amber)
                                            }
                                        }
                                        if !patch.lyricSnippet.isEmpty {
                                            Text(patch.lyricSnippet)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            expandedPatchID = isExpanded ? nil : patch.id
                                        }
                                    } label: {
                                        Label(L("微调"), systemImage: "slider.horizontal.3")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(isExpanded || hasTuning ? StudioTheme.amber : nil)
                                    .controlSize(.mini)
                                    .help(L("微调此补录片段的对齐偏移与音量"))

                                    Button {
                                        model.auditionPatchWithContext(patch)
                                    } label: {
                                        Label(L("试听"), systemImage: "play.fill")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help(L("带前后 0.6s 上下文试听接缝与节奏"))

                                    Button(role: .destructive) {
                                        pendingDeletePatchID = patch.id
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                    .help(L("删除此重录片段"))
                                }

                                if isExpanded {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Divider().opacity(0.45)
                                        HStack(spacing: 4) {
                                            Text(L("对齐"))
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 28, alignment: .leading)
                                            Button("−100") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS - 100, using: tunePatch) }.controlSize(.mini)
                                            Button("−25") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS - 25, using: tunePatch) }.controlSize(.mini)
                                            Button("−10") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS - 10, using: tunePatch) }.controlSize(.mini)
                                            Text(String(format: "%+d ms", patch.offsetMS))
                                                .font(.caption2.monospacedDigit().weight(.semibold))
                                                .frame(minWidth: 46, alignment: .center)
                                            Button("+10") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS + 10, using: tunePatch) }.controlSize(.mini)
                                            Button("+25") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS + 25, using: tunePatch) }.controlSize(.mini)
                                            Button("+100") { model.updatePatchTuning(patch.id, offsetMS: patch.offsetMS + 100, using: tunePatch) }.controlSize(.mini)
                                        }
                                        HStack(spacing: 6) {
                                            Button {
                                                model.autoAlignPatch(patch.id, using: tunePatch)
                                            } label: {
                                                Label(L("⚡ 自动对齐"), systemImage: "wand.and.stars")
                                                    .font(.caption2)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.mini)
                                            .help(L("分析与原录音此段的节奏包络，自动贴齐偏移"))

                                            Button(L("归零")) {
                                                model.updatePatchTuning(patch.id, offsetMS: 0, using: tunePatch)
                                            }
                                            .controlSize(.mini)
                                            .disabled(patch.offsetMS == 0)

                                            Spacer()
                                            Text(L("负值提前 · 正值变晚"))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                        }
                                        HStack(spacing: 6) {
                                            Text(L("音量"))
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 28, alignment: .leading)
                                            Slider(
                                                value: Binding(
                                                    get: { Double(patch.gainDB) },
                                                    set: { model.updatePatchTuning(patch.id, gainDB: Float($0), using: tunePatch) }
                                                ),
                                                in: -12...12,
                                                step: 0.5
                                            )
                                            Text(String(format: "%+.1f dB", patch.gainDB))
                                                .font(.caption2.monospacedDigit())
                                                .frame(width: 48, alignment: .trailing)
                                            Button("0") {
                                                model.updatePatchTuning(patch.id, gainDB: 0, using: tunePatch)
                                            }
                                            .controlSize(.mini)
                                            .disabled(abs(patch.gainDB) < 0.05)
                                        }
                                        if !isOn {
                                            Text(L("提示：请先勾选左侧复选框启用此片段，才能在回听中听到微调效果。"))
                                                .font(.system(size: 10))
                                                .foregroundStyle(StudioTheme.amber)
                                        }
                                    }
                                    .padding(.top, 2)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(isOn ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isExpanded ? StudioTheme.amber.opacity(0.65) : (isOn ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.16)), lineWidth: isExpanded ? 1.1 : 0.8)
                            )
                        }
                    }
                    .padding(2)
                }
                .frame(maxHeight: expandedPatchID != nil ? 248 : 132)
                if model.selectedPatchIDs.count > 1 {
                    Text(L("已多选 \(model.selectedPatchIDs.count) 段重录覆盖原录音对应位置（重叠区间按后录覆盖先录，平滑淡变衔接）。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .disabled(model.isPreparing || model.isExporting)
    }

    private func patchTuningBadge(offsetMS: Int, gainDB: Float) -> String {
        var parts: [String] = []
        if offsetMS != 0 { parts.append(String(format: "%+dms", offsetMS)) }
        if abs(gainDB) >= 0.1 { parts.append(String(format: "%+.1fdB", gainDB)) }
        return parts.joined(separator: " · ")
    }

    private func gainSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float> = 0...1.2, badge: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).frame(width: 72, alignment: .leading)
                Slider(value: value, in: range).accessibilityLabel(title)
                Text("\(Int((value.wrappedValue * 100).rounded()))%").monospacedDigit().frame(width: 48, alignment: .trailing)
            }
            if let badge {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 9))
                    Text(L("\(badge) · 已自动提升小音量干声")).font(.system(size: 10))
                }
                .foregroundStyle(StudioTheme.accent.opacity(0.9))
                .padding(.leading, 72)
            }
        }.font(.callout)
    }

    private var effectsControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(L("人声效果"), isOn: $model.effects.enabled).toggleStyle(.switch).controlSize(.small)
                    .help(L("关闭后回听干声，方便对比。"))
                Spacer()
                if !model.isFinishedMix {
                    Picker("", selection: $model.proMode) {
                        Text(L("简单模式")).tag(false)
                        Text(L("专业模式")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 152)
                    .controlSize(.small)
                }
                if !model.proMode {
                    Button(model.request.take.recordedEffects == nil ? "恢复初始设置" : "恢复录制设置") {
                        model.effects = model.request.reviewEffects.bounded
                    }.disabled(model.effects == model.request.reviewEffects.bounded)
                } else if let recPro = model.request.recordedProRack {
                    Button(L("恢复录制返听")) {
                        model.proRackSettings = recPro
                    }
                    .controlSize(.small)
                    .disabled(model.proRackSettings == recPro)
                }
            }
            if model.proMode && !model.isFinishedMix {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(L("棚级预设")).frame(width: 64, alignment: .leading)
                        Picker(L("棚级预设"), selection: Binding(
                            get: { model.proRackSettings.presetId },
                            set: { nextID in
                                if nextID == "auto_mix_mapped", let res = model.automaticResult {
                                    model.proRackSettings = res.recommendedProRack
                                } else if let up = ProUserPresetStore.shared.preset(forID: nextID) {
                                    model.proRackSettings = up.settings
                                } else if let p = ProRackSettings.studioPresets.first(where: { $0.id == nextID }) {
                                    model.proRackSettings = p.settings
                                }
                            }
                        )) {
                            if model.automaticResult != nil {
                                Text(L("✦ 自动混音映射参数")).tag("auto_mix_mapped")
                            }
                            if !ProUserPresetStore.shared.presets.isEmpty {
                                ForEach(ProUserPresetStore.shared.presets) { up in
                                    Text("★ \(up.name)").tag(up.id)
                                }
                            }
                            ForEach(ProRackSettings.studioPresets) { preset in
                                Text("\(preset.name) · \(preset.subtitle)").tag(preset.id)
                            }
                            if ProUserPresetStore.shared.preset(forID: model.proRackSettings.presetId) == nil
                                && !ProRackSettings.studioPresets.contains(where: { $0.id == model.proRackSettings.presetId })
                                && model.proRackSettings.presetId != "auto_mix_mapped" {
                                Text(L("自定义棚级参数")).tag(model.proRackSettings.presetId)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    HStack(spacing: 10) {
                        Toggle(L("AI 降噪"), isOn: $model.proRackSettings.denoiseEnabled).toggleStyle(.checkbox).controlSize(.small)
                        Toggle(model.proRackSettings.autoTuneEnabled ? "\(L("实时修音"))(\(model.proRackSettings.autoTuneScaleBadge))" : L("实时修音"), isOn: $model.proRackSettings.autoTuneEnabled).toggleStyle(.checkbox).controlSize(.small)
                        Toggle(L("伴奏闪避"), isOn: $model.proRackSettings.backingDuckEnabled).toggleStyle(.checkbox).controlSize(.small)
                        Spacer()
                        Button(model.proRackSettings.bypassAll ? L("A/B 已旁路") : L("A/B 对比")) {
                            model.proRackSettings.bypassAll.toggle()
                        }
                        .controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        Button {
                            model.showProRackSheet = true
                        } label: {
                            Label(L("专业调音台精调"), systemImage: "slider.horizontal.below.square.and.square.filled")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button(L("存预设")) {
                            model.saveProPresetName = ""
                            model.showSaveProPresetPopover = true
                        }
                        .controlSize(.small)
                        .popover(isPresented: $model.showSaveProPresetPopover, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("保存当前录音调音为预设").font(.system(size: 12, weight: .semibold))
                                TextField("输入预设名称…", text: $model.saveProPresetName)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 220)
                                HStack {
                                    Spacer()
                                    Button("取消") { model.showSaveProPresetPopover = false }.controlSize(.small)
                                    Button("保存") {
                                        model.saveCurrentProPreset(name: model.saveProPresetName)
                                        model.showSaveProPresetPopover = false
                                    }.buttonStyle(.borderedProminent).controlSize(.small)
                                }
                            }.padding(12)
                        }
                        Button(L("导入")) { model.importProPresetFile() }.controlSize(.small)
                        Button(L("导出")) { model.exportProPresetFile() }.controlSize(.small)
                        if model.automaticResult != nil && model.proRackSettings.presetId != "auto_mix_mapped" {
                            Button(L("载入自动混音")) {
                                model.applyAutoMixMappedProRack(openConsole: false)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(StudioTheme.accent.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(StudioTheme.accent.opacity(0.26), lineWidth: 1))
                .disabled(!model.effects.enabled)
            } else {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(L("音效预设")).frame(width: 72, alignment: .leading)
                    Picker(L("音效预设"), selection: Binding(
                        get: { SessionModel.matchedPresetName(for: model.effects) ?? "自定义" },
                        set: { next in
                            guard SessionModel.vocalPresets.contains(next) else { return }
                            model.effects = SessionModel.presetVocalSettings(for: next, gain: model.effects.gain, enabled: model.effects.enabled)
                        }
                    )) {
                        ForEach(SessionModel.vocalPresets, id: \.self) { Text(L($0)).tag($0) }
                        if SessionModel.matchedPresetName(for: model.effects) == nil {
                            Text(L("自定义")).tag("自定义")
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }
                effectSlider("明亮度", value: $model.effects.brightness, range: -4...6, step: 0.5,
                             label: String(format: "%+.1f dB", model.effects.brightness))
                effectSlider("压缩", value: $model.effects.compression, range: 0...1, step: 0.01,
                             label: "\(Int((model.effects.compression * 100).rounded()))%")
                effectSlider("混响", value: $model.effects.reverb, range: 0...45, step: 1,
                             label: "\(Int(model.effects.reverb.rounded()))%")
                VocalTuningControls(tuning: $model.effects.tuning)
            }.disabled(!model.effects.enabled)
            }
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

/// 全民K歌风格歌词滑窗重录范围选择器（有歌词时按歌词句滑窗框选 + 微调，无歌词时双端时间滑窗）。
struct PunchLyricSelectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let songName: String
    let duration: Double
    let lyricLines: [(index: Int, startSec: Double, endSec: Double, text: String)]
    var initialRange: PracticeRange? = nil
    let isPlaying: Bool
    let onAudition: (PracticeRange) -> Void
    let onStopAudition: () -> Void
    let onStartPunch: (PracticeRange, String?) -> Void

    @State private var startLineIdx: Int = 0
    @State private var endLineIdx: Int = 0
    @State private var startSec: Double = 0
    @State private var endSec: Double = 10
    @State private var pickingBoundary: Int = 0 // 0 = auto/start, 1 = end

    private var hasLyrics: Bool { !lyricLines.isEmpty }

    private var selectedRange: PracticeRange {
        let s = max(0, min(duration - 0.3, startSec))
        let e = max(s + 0.3, min(duration, endSec))
        return PracticeRange(start: s, end: e)
    }

    private var lyricSnippet: String? {
        guard hasLyrics else { return nil }
        let lo = max(0, min(lyricLines.count - 1, startLineIdx))
        let hi = max(lo, min(lyricLines.count - 1, endLineIdx))
        let first = String(lyricLines[lo].text.prefix(16))
        if lo == hi { return first }
        let last = String(lyricLines[hi].text.prefix(14))
        return "\(first) … \(last)"
    }

    private func syncTimesFromLines() {
        guard hasLyrics else { return }
        let lo = max(0, min(lyricLines.count - 1, startLineIdx))
        let hi = max(lo, min(lyricLines.count - 1, endLineIdx))
        startLineIdx = lo
        endLineIdx = hi
        startSec = max(0, lyricLines[lo].startSec - 0.12)
        endSec = min(duration, lyricLines[hi].endSec + 0.25)
    }

    private func syncLinesFromSliders() {
        guard hasLyrics else { return }
        if let firstIdx = lyricLines.firstIndex(where: { $0.endSec >= startSec + 0.05 }) {
            startLineIdx = firstIdx
        } else {
            startLineIdx = lyricLines.count - 1
        }
        if let lastIdx = lyricLines.lastIndex(where: { $0.startSec <= endSec - 0.05 }) {
            endLineIdx = max(startLineIdx, lastIdx)
        } else {
            endLineIdx = startLineIdx
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            summarySection
            if hasLyrics {
                lyricWindowSection
            }
            slidersSection
            Divider()
            footerSection
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            if let initRange = initialRange, initRange.isValid {
                startSec = max(0, min(duration - 0.3, initRange.start))
                endSec = max(startSec + 0.3, min(duration, initRange.end))
                syncLinesFromSliders()
            } else if hasLyrics {
                startLineIdx = 0
                endLineIdx = min(lyricLines.count - 1, 2)
                syncTimesFromLines()
            } else {
                startSec = 0
                endSec = min(duration, max(2.0, min(15.0, duration * 0.4)))
            }
        }
        .onDisappear { onStopAudition() }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("歌词滑窗 · 选择重录范围")).font(.title3.bold())
                Text(L("\(songName) · 进唱前自动预播 2.5 秒热身，到终点自动结束"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private var summarySection: some View {
        HStack(spacing: 10) {
            Label(selectedRange.label, systemImage: "scissors")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.accentColor)
            Text(String(format: "共 %.1f 秒", selectedRange.end - selectedRange.start))
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            if hasLyrics {
                Text(L("\(endLineIdx - startLineIdx + 1) 句歌词"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if isPlaying {
                    onStopAudition()
                } else {
                    onAudition(selectedRange)
                }
            } label: {
                Label(isPlaying ? "停止试听" : "试听原录音此段", systemImage: isPlaying ? "stop.fill" : "play.fill")
            }
            .controlSize(.small)
            .disabled(!selectedRange.isValid)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    @ViewBuilder
    private var lyricWindowSection: some View {
        HStack(spacing: 10) {
            Picker(L("点击歌词行为"), selection: $pickingBoundary) {
                Text(L("点选设起点")).tag(0)
                Text(L("点选设终点")).tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 200)

            Spacer()
            HStack(spacing: 4) {
                Text(L("起点")).font(.caption).foregroundStyle(.green)
                Button("▲") {
                    if startLineIdx > 0 { startLineIdx -= 1; syncTimesFromLines() }
                }.controlSize(.mini).disabled(startLineIdx <= 0)
                Button("▼") {
                    if startLineIdx < endLineIdx { startLineIdx += 1; syncTimesFromLines() }
                }.controlSize(.mini).disabled(startLineIdx >= endLineIdx)
            }
            HStack(spacing: 4) {
                Text(L("终点")).font(.caption).foregroundStyle(.pink)
                Button("▲") {
                    if endLineIdx > startLineIdx { endLineIdx -= 1; syncTimesFromLines() }
                }.controlSize(.mini).disabled(endLineIdx <= startLineIdx)
                Button("▼") {
                    if endLineIdx + 1 < lyricLines.count { endLineIdx += 1; syncTimesFromLines() }
                }.controlSize(.mini).disabled(endLineIdx + 1 >= lyricLines.count)
            }
        }

        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(lyricLines, id: \.index) { item in
                    lyricRow(item)
                }
            }
            .padding(6)
        }
        .frame(height: 290)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2), lineWidth: 0.8))
    }

    private func lyricRow(_ item: (index: Int, startSec: Double, endSec: Double, text: String)) -> some View {
        let inWindow = item.index >= startLineIdx && item.index <= endLineIdx
        let isStart = item.index == startLineIdx
        let isEnd = item.index == endLineIdx
        let strokeColor: Color = isStart ? Color.green.opacity(0.75)
            : (isEnd ? Color.pink.opacity(0.75) : (inWindow ? Color.accentColor.opacity(0.35) : Color.clear))
        return HStack(spacing: 8) {
            Text(preciseTimeLabel(item.startSec))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(inWindow ? Color.accentColor : Color.secondary)
                .frame(width: 44, alignment: .trailing)

            if isStart {
                Text(L("起"))
                    .font(.caption2.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.green))
            } else if isEnd {
                Text(L("止"))
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.pink))
            } else if inWindow {
                Circle().fill(Color.accentColor.opacity(0.65)).frame(width: 6, height: 6).padding(.horizontal, 6)
            } else {
                Spacer().frame(width: 18)
            }

            Text(item.text)
                .font(inWindow ? .callout.weight(.semibold) : .callout)
                .foregroundStyle(inWindow ? .primary : .secondary)
                .lineLimit(2)
            Spacer()

            Button(L("起")) {
                startLineIdx = item.index
                if endLineIdx < startLineIdx { endLineIdx = startLineIdx }
                syncTimesFromLines()
            }
            .controlSize(.mini)
            .buttonStyle(.bordered)
            .tint(.green)
            Button(L("止")) {
                endLineIdx = item.index
                if startLineIdx > endLineIdx { startLineIdx = endLineIdx }
                syncTimesFromLines()
            }
            .controlSize(.mini)
            .buttonStyle(.bordered)
            .tint(.pink)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(inWindow ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(strokeColor, lineWidth: (isStart || isEnd) ? 1.4 : 0.8)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if pickingBoundary == 0 {
                startLineIdx = item.index
                if endLineIdx < startLineIdx { endLineIdx = min(lyricLines.count - 1, startLineIdx + 1) }
                pickingBoundary = 1
            } else {
                if item.index < startLineIdx {
                    startLineIdx = item.index
                } else {
                    endLineIdx = item.index
                }
            }
            syncTimesFromLines()
        }
    }

    private var slidersSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text(L("起点微调")).font(.caption).foregroundStyle(.green).frame(width: 54, alignment: .leading)
                Slider(value: Binding(
                    get: { startSec },
                    set: { val in
                        startSec = min(val, max(0, endSec - 0.35))
                        syncLinesFromSliders()
                    }
                ), in: 0...max(0.5, duration - 0.35))
                Text(preciseTimeLabel(startSec)).font(.caption.monospacedDigit()).frame(width: 48, alignment: .trailing)
            }
            HStack(spacing: 10) {
                Text(L("终点微调")).font(.caption).foregroundStyle(.pink).frame(width: 54, alignment: .leading)
                Slider(value: Binding(
                    get: { endSec },
                    set: { val in
                        endSec = max(val, min(duration, startSec + 0.35))
                        syncLinesFromSliders()
                    }
                ), in: 0.35...max(0.5, duration))
                Text(preciseTimeLabel(endSec)).font(.caption.monospacedDigit()).frame(width: 48, alignment: .trailing)
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Text(L("重录完成后可先对比试听，满意再确认保存并关联覆盖。"))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button {
                onStartPunch(selectedRange, lyricSnippet)
            } label: {
                Label(L("进入重录模式"), systemImage: "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!selectedRange.isValid)
        }
    }
}

/// 重录完成后的确认弹窗：支持试听新重录 vs 原录音此段、实时微调补录对齐/音量、确认保存覆盖、不满意再录一次、放弃。
struct PunchConfirmSheet: View {
    @ObservedObject var model: SessionModel
    let capture: SessionModel.PendingPunchCapture

    private var activeCapture: SessionModel.PendingPunchCapture {
        model.pendingPunchCapture ?? capture
    }

    var body: some View {
        let current = activeCapture
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("片段重录完成")).font(.title3.bold())
                    Text(L("\(current.parentTake.songName) · 覆盖区间 \(current.sourceRange.label)"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let snippet = current.lyricSnippet, !snippet.isEmpty {
                Text(L("歌词范围：「\(snippet)」"))
                    .font(.callout)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            }

            HStack(spacing: 10) {
                Button {
                    model.auditionPendingPunch(useNew: true)
                } label: {
                    Label(
                        model.pendingPunchAuditionMode == "new" ? "停止试听（新重录）" : "试听本次重录",
                        systemImage: model.pendingPunchAuditionMode == "new" ? "stop.fill" : "play.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    model.auditionPendingPunch(useNew: false)
                } label: {
                    Label(
                        model.pendingPunchAuditionMode == "original" ? "停止试听（原版）" : "对比原录音此段",
                        systemImage: model.pendingPunchAuditionMode == "original" ? "stop.fill" : "waveform"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            // Live Per-Patch Alignment & Volume Micro-Tuning Panel
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(L("补录微调（试听中实时生效）"), systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button {
                        model.autoAlignPendingPunch()
                    } label: {
                        Label(L("⚡ 自动对齐"), systemImage: "wand.and.stars")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L("自动分析本次补录与原录音的节奏偏移并贴齐"))
                }

                HStack(spacing: 5) {
                    Text(L("对齐偏移"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                    Button("−100") { model.updatePendingPunchTuning(offsetMS: current.offsetMS - 100) }.controlSize(.small)
                    Button("−25") { model.updatePendingPunchTuning(offsetMS: current.offsetMS - 25) }.controlSize(.small)
                    Button("−5") { model.updatePendingPunchTuning(offsetMS: current.offsetMS - 5) }.controlSize(.small)
                    Text(String(format: "%+d ms", current.offsetMS))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .frame(minWidth: 56, alignment: .center)
                    Button("+5") { model.updatePendingPunchTuning(offsetMS: current.offsetMS + 5) }.controlSize(.small)
                    Button("+25") { model.updatePendingPunchTuning(offsetMS: current.offsetMS + 25) }.controlSize(.small)
                    Button("+100") { model.updatePendingPunchTuning(offsetMS: current.offsetMS + 100) }.controlSize(.small)
                    Button(L("归零")) { model.updatePendingPunchTuning(offsetMS: 0) }
                        .controlSize(.small)
                        .disabled(current.offsetMS == 0)
                }
                .help(L("负值让补录人声提前（消除时滞），正值让补录人声变晚。"))

                HStack(spacing: 8) {
                    Text(L("补录音量"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(current.gainDB) },
                            set: { model.updatePendingPunchTuning(gainDB: Float($0)) }
                        ),
                        in: -12...12,
                        step: 0.5
                    )
                    Text(String(format: "%+.1f dB", current.gainDB))
                        .font(.caption.monospacedDigit())
                        .frame(width: 56, alignment: .trailing)
                    Button("0 dB") { model.updatePendingPunchTuning(gainDB: 0) }
                        .controlSize(.small)
                        .disabled(abs(current.gainDB) < 0.05)
                }

                if !model.pendingPunchHint.isEmpty {
                    Text(model.pendingPunchHint)
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.amber)
                }
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18), lineWidth: 0.8))

            Text(L("确认保存后，调整好的对齐与音量会自动保留；回到回听窗口后仍可随时展开该补录片段继续微调或取消覆盖。"))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Button(L("放弃本次"), role: .destructive) {
                    model.discardPendingPunch()
                }
                Spacer()
                Button(L("再录一次")) {
                    model.retryPendingPunch()
                }
                .buttonStyle(.bordered)
                Button(L("确认保存并覆盖")) {
                    model.confirmPendingPunch(reopenReview: true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 560)
        .onDisappear {
            model.stopPendingPunchAudition()
        }
    }
}

/// Isolated large clock readout for audio-only Take Review stage.
private struct ReviewLargeClockView: View {
    @ObservedObject var clockStore: ReviewClockStore
    let duration: Double
    let seeking: Bool
    let seekPosition: Double

    var body: some View {
        let shownPos = seeking ? seekPosition : clockStore.position
        Text("\(preciseTimeLabel(shownPos)) / \(preciseTimeLabel(duration))")
            .font(.system(size: 28, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(StudioTheme.ink.opacity(0.92))
    }
}

/// Isolated 30 Hz waveform scrubber + position readout so Take Review playback never re-renders the whole sheet.
private struct ReviewWaveformTimelineView: View {
    @ObservedObject var model: TakeReviewModel
    @ObservedObject var clockStore: ReviewClockStore
    let hasVideo: Bool
    @Binding var seeking: Bool
    @Binding var seekPosition: Double

    var body: some View {
        let shownPos = seeking ? seekPosition : clockStore.position
        VStack(spacing: 5) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let h = max(1, geo.size.height)
                let dur = max(model.duration, 0.001)
                let posFrac = min(1, max(0, shownPos / dur))
                let bars = model.waveformBars
                let activePatches = model.activePatches
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(StudioTheme.inset)
                    if !bars.isEmpty {
                        Canvas { ctx, size in
                            let count = bars.count
                            let step = size.width / CGFloat(count)
                            let barW = max(1.2, step * 0.62)
                            let midY = size.height * 0.5
                            let maxBarH = size.height * 0.84
                            for i in 0..<count {
                                let frac = (Double(i) + 0.5) / Double(count)
                                let sec = frac * dur
                                let amp = CGFloat(bars[i])
                                let bh = max(2.5, amp * maxBarH)
                                let x = CGFloat(i) * step + (step - barW) * 0.5
                                let rect = CGRect(x: x, y: midY - bh * 0.5, width: barW, height: bh)
                                let inPatch = activePatches.contains { sec >= $0.range.start && sec <= $0.range.end }
                                let played = frac <= posFrac
                                let color: Color
                                if inPatch {
                                    color = played ? Color(red: 0.34, green: 0.87, blue: 0.62) : Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.55)
                                } else {
                                    color = played ? StudioTheme.accent : StudioTheme.ink.opacity(0.26)
                                }
                                ctx.fill(Path(roundedRect: rect, cornerRadius: barW * 0.5), with: .color(color))
                            }
                        }
                    } else {
                        Capsule()
                            .fill(StudioTheme.ink.opacity(0.14))
                            .frame(height: 6)
                        Capsule()
                            .fill(StudioTheme.accent)
                            .frame(width: max(3, posFrac * w), height: 6)
                    }
                    if let a = model.markA {
                        let aFrac = min(1, max(0, a / dur))
                        let bFrac = min(1, max(aFrac, (model.markB ?? a) / dur))
                        RoundedRectangle(cornerRadius: 4)
                            .fill(StudioTheme.amber.opacity(0.26))
                            .overlay {
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(StudioTheme.amber.opacity(0.85), lineWidth: 1.2)
                            }
                            .frame(width: max(6, (bFrac - aFrac) * w), height: h - 2)
                            .offset(x: aFrac * w)
                    }
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(StudioTheme.ink)
                        .frame(width: 2.5, height: h)
                        .shadow(color: .black.opacity(0.65), radius: 2, y: 0)
                        .offset(x: max(0, min(w - 2.5, posFrac * w - 1.25)))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !model.isPreparing && !model.isExporting else { return }
                            let frac = min(1, max(0, value.location.x / w))
                            let target = Double(frac) * dur
                            seeking = true
                            model.isScrubbingTimeline = true
                            seekPosition = target
                            model.previewScrubVideo(to: target)
                        }
                        .onEnded { value in
                            guard !model.isPreparing && !model.isExporting else { return }
                            let frac = min(1, max(0, value.location.x / w))
                            let target = Double(frac) * dur
                            seeking = false
                            model.isScrubbingTimeline = false
                            model.seek(to: target)
                        }
                )
            }
            .frame(height: 36)

            HStack {
                Text(preciseTimeLabel(shownPos))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let range = model.markedRange {
                    Text("已选重录区间：\(preciseTimeLabel(range.start)) – \(preciseTimeLabel(range.end))（\(String(format: "%.1fs", range.end - range.start))）")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(StudioTheme.amber)
                } else if let a = model.markA {
                    Text(L("已设起点 \(preciseTimeLabel(a)) · 拖动或播放到终点后点「设终点」"))
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.amber)
                } else {
                    Text(hasVideo ? "拖动进度条看着视频定起止点，可直接试听或片段重录" : "点击歌词或拖动进度条定起止点，可直接片段重录")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(preciseTimeLabel(model.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}
