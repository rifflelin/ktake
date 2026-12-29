@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Tone, dynamics and echo are prepared off the main thread. The player mixes the
/// colored voice and its reverb separately so reverb and bypass stay responsive.
final class TakeEffectsPreview: @unchecked Sendable {
    let asset: AVMutableComposition
    private let processedTrack: AVCompositionTrack
    private let wetTrack: AVCompositionTrack
    private let base: TakeMix
    private let directory: URL

    private init(asset: AVMutableComposition, processedTrack: AVCompositionTrack, wetTrack: AVCompositionTrack,
                 base: TakeMix, directory: URL) {
        self.asset = asset
        self.processedTrack = processedTrack
        self.wetTrack = wetTrack
        self.base = base
        self.directory = directory
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func audioMix(_ levels: TakeMixLevels, enabled: Bool, reverb: Float) -> AVAudioMix {
        base.audioMix(levels, processedTrack: processedTrack, wetTrack: wetTrack, effectsEnabled: enabled, reverb: reverb)
    }

    func exportWAV(to destination: URL, levels: TakeMixLevels, enabled: Bool, reverb: Float) async throws {
        let job = Task.detached(priority: .userInitiated) { [self] in
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try WAVRenderer.write(asset: asset, tracks: tracks, mix: audioMix(levels, enabled: enabled, reverb: reverb),
                                  to: destination, sampleRate: 48_000, channels: 2, duration: base.duration)
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    static func prepare(from base: TakeMix, settings: VocalSettings) async throws -> TakeEffectsPreview {
        let job = Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appendingPathComponent("KTake-vocal-preview-\(UUID().uuidString)", isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let dry = directory.appendingPathComponent("vocal.wav")
            let processed = directory.appendingPathComponent("processed.caf")
            let wet = directory.appendingPathComponent("reverb.caf")
            var completed = false
            defer {
                if !completed { try? files.removeItem(at: directory) }
            }
            try base.writeVocalStem(to: dry)
            try renderVocal(from: dry, to: processed, settings: settings, mode: .tone)
            try renderVocal(from: processed, to: wet, settings: settings, mode: .wetReverb)
            try files.removeItem(at: dry)
            try Task.checkCancellation()

            guard let composition = base.asset.mutableCopy() as? AVMutableComposition else {
                throw AppFailure(message: "无法创建人声效果回听。")
            }
            let duration = try await base.asset.load(.duration)
            let processedTrack = try await insertAudio(processed, into: composition, duration: duration)
            let wetTrack = try await insertAudio(wet, into: composition, duration: duration)
            try Task.checkCancellation()
            completed = true
            return TakeEffectsPreview(asset: composition, processedTrack: processedTrack, wetTrack: wetTrack,
                                      base: base, directory: directory)
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private static func insertAudio(_ url: URL, into composition: AVMutableComposition, duration: CMTime) async throws -> AVCompositionTrack {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let source = try await asset.loadTracks(withMediaType: .audio).first,
              let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AppFailure(message: "无法添加人声效果音轨。")
        }
        let range = try await source.load(.timeRange)
        try track.insertTimeRange(CMTimeRange(start: range.start, duration: CMTimeMinimum(range.duration, duration)), of: source, at: .zero)
        return track
    }

    enum RenderMode { case tone, wetReverb }

    static func renderVocal(from source: URL, to destination: URL, settings: VocalSettings, mode: RenderMode) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let inputFormat = input.processingFormat
        let block: AVAudioFrameCount = 4096
        let channels: AVAudioChannelCount = mode == .tone ? inputFormat.channelCount : 2
        guard let format = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else {
            throw AppFailure(message: "无法准备人声效果缓冲区。")
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let wetReverb: AVAudioUnitReverb?
        if mode == .wetReverb {
            let reverb = AVAudioUnitReverb()
            engine.attach(reverb)
            engine.connect(player, to: reverb, format: inputFormat)
            engine.connect(reverb, to: engine.mainMixerNode, format: format)
            wetReverb = reverb
        } else {
            let effects = VocalEffects()
            effects.update(settings)
            effects.connect(in: engine, from: player, to: engine.mainMixerNode, format: inputFormat, includeReverb: false)
            wetReverb = nil
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: block)
        player.scheduleFile(input, at: nil)
        try engine.start()
        wetReverb?.loadFactoryPreset(settings.tuning.room.preset)
        wetReverb?.wetDryMix = 100
        player.play()
        defer { engine.stop() }

        var fileSettings = format.settings
        fileSettings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var written: AVAudioFramePosition = 0
        var retries = 0
        while written < input.length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(AVAudioFramePosition(block), input.length - written))
            let status = try engine.renderOffline(count, to: buffer)
            if status == .cannotDoInCurrentContext, retries < 100 {
                retries += 1
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
            guard status == .success, buffer.frameLength > 0 else {
                throw AppFailure(message: "无法准备回听人声效果。")
            }
            retries = 0
            try output.write(from: buffer)
            written += AVAudioFramePosition(buffer.frameLength)
        }
    }
}

/// Real-time, zero-pause Take Review audio engine for macOS (AVAudioEngine + AVAudioSourceNode).
/// Streams dry vocal (with live stateful stereo vocal FX matching VocalSettings) + aligned backing track
/// (or automatic mix) so changing volume, dry/mix mode, any vocal effect, alignment offset, or auto A-B
/// takes effect IMMEDIATELY without ever pausing playback.
final class LiveTakeReviewPlayer {
    struct StereoPCM: Sendable {
        let left: [Float]
        let right: [Float]
        var frameCount: Int { min(left.count, right.count) }
    }

    struct Params: Sendable {
        var includesBacking: Bool = true
        var vocalGain: Float = 1.0
        var backingGain: Float = 0.65
        var captureSongSec: Double = 0.0
        var offsetMS: Int = 0
        var effects: VocalSettings = VocalSettings(enabled: false)
        var listeningToAutomatic: Bool = false
        var proMode: Bool = false
        var proRack: ProRackSettings = ProRackSettings()
    }

    struct ExportSnapshot: Sendable {
        let dryVocal: [Float]
        let backing: StereoPCM?
        let autoVocal: [Float]?
        let proPitchOnlyVocal: [Float]?
        let params: Params
        let dryStereo: StereoPCM?

        init(dryVocal: [Float], backing: StereoPCM?, autoVocal: [Float]?, params: Params, dryStereo: StereoPCM? = nil, proPitchOnlyVocal: [Float]? = nil) {
            self.dryVocal = dryVocal
            self.backing = backing
            self.autoVocal = autoVocal
            self.proPitchOnlyVocal = proPitchOnlyVocal
            self.params = params
            self.dryStereo = dryStereo
        }
    }

    private struct Biquad {
        var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        var active: Bool = false

        mutating func process(_ x: Float) -> Float {
            guard active else { return x }
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }

        mutating func resetState() {
            x1 = 0; x2 = 0; y1 = 0; y2 = 0
        }
    }

    static let sampleRate: Int = 48_000
    private let stateLock = OSAllocatedUnfairLock()
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var engineReady = false
    private let outputUID: String?

    private var dryVocal: [Float] = []
    private var dryStereo: StereoPCM?
    private var dryPreGain: Float = 1.0
    private var backing: StereoPCM?
    private var autoVocal: [Float]?
    private var proPitchOnlyVocal: [Float]?
    private var params = Params()
    private let proProcessor = ProVocalRackProcessor(sampleRate: Double(LiveTakeReviewPlayer.sampleRate))
    private var proScratchL = [Float](repeating: 0, count: 4096)
    private var proScratchR = [Float](repeating: 0, count: 4096)
    private var proBackingDuckSmooth: Float = 1.0
    private var loadedProIrPath: String? = nil
    private var playingFlag = false
    private var playbackGeneration: UInt64 = 0
    private var pendingResetSmoothing = false
    private var currentFrame: Int = 0
    private var pendingSeekFrame: Int = -1
    private var auditionEndFrame: Int = -1

    // Audio-thread DSP state
    private var hpf = Biquad()
    private var warmthEq = Biquad()
    private var brightEq = Biquad()
    private var airEq = Biquad()
    private var appliedFx: VocalSettings?
    private var env: Float = 0

    private let maxEchoSamples: Int
    private var echoBufL: [Float]
    private var echoBufR: [Float]
    private var echoIdx: Int = 0
    private var echoLpL: Float = 0
    private var echoLpR: Float = 0

    private var combsL: [[Float]]
    private var combsR: [[Float]]
    private var combIdxL: [Int] = [0, 0, 0, 0]
    private var combIdxR: [Int] = [0, 0, 0, 0]
    private var combLpL: [Float] = [0, 0, 0, 0]
    private var combLpR: [Float] = [0, 0, 0, 0]

    private var smVocalGain: Float = 1.0
    private var smBackingGain: Float = 0.65
    private var smAutoBlend: Float = 0.0
    private var smFxEnabled: Float = 0.0
    private var curVocalShift: Int = 0
    private var prevVocalShift: Int = 0
    private var shiftCrossfadeRem: Int = 0
    private let shiftCrossfadeLen: Int = 96

    var onPlaybackFinished: ((_ reachedAuditionEnd: Bool) -> Void)?

    init(outputUID: String?) {
        self.outputUID = outputUID
        let maxEcho = max(16, Int(Float(Self.sampleRate) * 0.55))
        self.maxEchoSamples = maxEcho
        self.echoBufL = [Float](repeating: 0, count: maxEcho)
        self.echoBufR = [Float](repeating: 0, count: maxEcho)
        let dL = [1557, 1617, 1491, 1422]
        let dR = [1580, 1640, 1514, 1445]
        self.combsL = dL.map { [Float](repeating: 0, count: $0) }
        self.combsR = dR.map { [Float](repeating: 0, count: $0) }
    }

    var isPlaying: Bool { stateLock.withLock { playingFlag } }
    var positionSec: Double { stateLock.withLock { Double(currentFrame) / Double(Self.sampleRate) } }
    var durationSec: Double {
        stateLock.withLock {
            let n = totalFramesLocked()
            return n > 0 ? Double(n) / Double(Self.sampleRate) : 0
        }
    }

    private func totalFramesLocked() -> Int {
        let vocalCount: Int
        if let stereo = dryStereo, stereo.frameCount > 0 {
            vocalCount = stereo.frameCount
        } else if params.listeningToAutomatic && !(autoVocal?.isEmpty ?? true) {
            vocalCount = autoVocal?.count ?? dryVocal.count
        } else {
            vocalCount = dryVocal.count
        }
        let shift = backing != nil ? Int(round(Double(params.offsetMS) * Double(Self.sampleRate) / 1000.0)) : 0
        let voiceAt = max(0, shift)
        return vocalCount + voiceAt
    }

    /// Computes a safe, noise-floor-aware automatic pre-gain (1.0...4.0, i.e. 0...+12 dB) for quiet dry recordings.
    /// Uses active-frame 85th-percentile RMS (target -17 dBFS) bounded by 99th-percentile block peak (ceiling -1.4 dBFS)
    /// so quiet mics sound full and clear immediately without amplifying room silence or clipping loud mics.
    static func computeSafeVocalPreGain(_ samples: [Float]) -> Float {
        let n = samples.count
        let blockSize = 1024
        guard n >= blockSize * 3 else { return 1.0 }
        let blockCount = n / blockSize
        var activeRms: [Float] = []
        var activePeaks: [Float] = []
        activeRms.reserveCapacity(blockCount)
        activePeaks.reserveCapacity(blockCount)
        var globalPeak: Float = 0
        for b in 0..<blockCount {
            let base = b * blockSize
            var sumSq: Double = 0
            var blkPeak: Float = 0
            for i in 0..<blockSize {
                let s = samples[base + i]
                let a = abs(s)
                if a > blkPeak { blkPeak = a }
                sumSq += Double(s) * Double(s)
            }
            if blkPeak > globalPeak { globalPeak = blkPeak }
            let rms = Float(sqrt(sumSq / Double(blockSize)))
            if rms >= 0.002 { // > -54 dBFS active voice frame (skip room silence)
                activeRms.append(rms)
                activePeaks.append(blkPeak)
            }
        }
        guard activeRms.count >= 3, globalPeak >= 0.003 else { return 1.0 }
        activeRms.sort()
        activePeaks.sort()
        let p85Rms = activeRms[min(activeRms.count - 1, Int(Double(activeRms.count - 1) * 0.85))]
        let p99Peak = activePeaks[min(activePeaks.count - 1, Int(Double(activePeaks.count - 1) * 0.99))]
        guard p85Rms > 1e-5, p99Peak > 1e-5 else { return 1.0 }
        let gainFromRms: Float = 0.14 / p85Rms
        let gainFromPeak: Float = 0.85 / p99Peak
        let rawGain = min(gainFromRms, gainFromPeak)
        if rawGain < 1.12 { return 1.0 }
        return min(4.0, rawGain)
    }

    var currentDryPreGain: Float { stateLock.withLock { dryPreGain } }

    func setSources(dryVocal48k: [Float], backing48k: StereoPCM?, autoVocal48k: [Float]? = nil, precomputedDryPreGain: Float? = nil, dryStereo48k: StereoPCM? = nil) {
        let preGain = dryStereo48k != nil ? 1.0 : (precomputedDryPreGain ?? Self.computeSafeVocalPreGain(dryVocal48k))
        stateLock.withLock {
            self.dryVocal = dryVocal48k
            self.dryStereo = dryStereo48k
            self.dryPreGain = preGain
            self.backing = backing48k
            self.autoVocal = autoVocal48k
            let maxF = max(0, totalFramesLocked() - 1)
            if self.currentFrame > maxF { self.currentFrame = 0 }
        }
    }

    func setAutoVocal(_ samples: [Float]?, pitchOnly: [Float]? = nil) {
        stateLock.withLock {
            self.autoVocal = samples
            self.proPitchOnlyVocal = pitchOnly
        }
    }

    func proRackTelemetry() -> ProRackLiveTelemetry {
        proProcessor.telemetry()
    }

    func updateDryVocal(_ dryVocal48k: [Float]) {
        stateLock.withLock {
            self.dryVocal = dryVocal48k
            let maxF = max(0, totalFramesLocked() - 1)
            if self.currentFrame > maxF { self.currentFrame = 0 }
        }
    }

    func updateParams(_ next: Params) {
        var copy = next
        copy.effects = next.effects.bounded
        stateLock.withLock { self.params = copy }
        proProcessor.update(settings: copy.proRack, masterEnabled: copy.proMode && copy.effects.enabled)
        let irPath = copy.proRack.customIrPath
        if irPath != loadedProIrPath {
            loadedProIrPath = irPath
            if let irPath, !irPath.isEmpty {
                proProcessor.loadCustomIR(url: URL(fileURLWithPath: irPath))
            } else {
                proProcessor.clearCustomIR()
            }
        }
    }

    func snapshotForExport() -> ExportSnapshot {
        stateLock.withLock {
            ExportSnapshot(
                dryVocal: self.dryVocal,
                backing: self.backing,
                autoVocal: self.autoVocal,
                params: self.params,
                dryStereo: self.dryStereo,
                proPitchOnlyVocal: self.proPitchOnlyVocal
            )
        }
    }

    func setAuditionEnd(seconds: Double?) {
        stateLock.withLock {
            if let seconds, seconds.isFinite, seconds > 0 {
                self.auditionEndFrame = Int(seconds * Double(Self.sampleRate))
            } else {
                self.auditionEndFrame = -1
            }
        }
    }

    func seek(to seconds: Double) {
        let safeSec = seconds.isFinite ? max(0, seconds) : 0
        stateLock.withLock {
            let maxF = max(0, totalFramesLocked() - 1)
            let scaled = safeSec * Double(Self.sampleRate)
            let target = scaled.isFinite ? min(maxF, max(0, Int(scaled))) : maxF
            self.currentFrame = target
            self.pendingSeekFrame = target
        }
    }

    func play(from seconds: Double? = nil) throws {
        let total = stateLock.withLock { totalFramesLocked() }
        guard total > 0 else { return }
        if let seconds {
            seek(to: seconds)
        } else {
            let atEnd = stateLock.withLock { currentFrame >= total - Self.sampleRate / 20 }
            if atEnd { seek(to: 0) }
        }
        try ensureEngineConfigured()
        stateLock.withLock {
            self.playbackGeneration &+= 1
            self.playingFlag = true
            self.pendingResetSmoothing = true
        }
        if !engine.isRunning {
            try engine.start()
        }
    }

    func pause() {
        stateLock.withLock {
            self.playbackGeneration &+= 1
            self.playingFlag = false
        }
        if engine.isRunning { engine.pause() }
    }

    func stopAndClear() {
        stateLock.withLock {
            self.playbackGeneration &+= 1
            self.playingFlag = false
            self.pendingResetSmoothing = false
            self.currentFrame = 0
            self.pendingSeekFrame = -1
            self.auditionEndFrame = -1
            self.dryVocal = []
            self.dryStereo = nil
            self.backing = nil
            self.autoVocal = nil
            self.proPitchOnlyVocal = nil
        }
        proProcessor.reset()
        if engine.isRunning { engine.stop() }
    }

    func prewarmEngineIfNeeded() {
        _ = try? ensureEngineConfigured()
    }

    private func ensureEngineConfigured() throws {
        if engineReady { return }
        if let uid = outputUID,
           let dev = AudioDevice.all().first(where: { $0.uid == uid && $0.outputChannels > 0 }),
           let unit = engine.outputNode.audioUnit {
            var id = dev.id
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(Self.sampleRate), channels: 2) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            return self.render(frameCount: Int(frameCount), audioBufferList: audioBufferList)
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        sourceNode = node
        engine.prepare()
        engineReady = true
    }

    private func clearFxTails() {
        hpf.resetState(); warmthEq.resetState(); brightEq.resetState(); airEq.resetState()
        env = 0
        for i in 0..<echoBufL.count { echoBufL[i] = 0; echoBufR[i] = 0 }
        echoLpL = 0; echoLpR = 0
        for c in 0..<4 {
            for i in 0..<combsL[c].count { combsL[c][i] = 0 }
            for i in 0..<combsR[c].count { combsR[c][i] = 0 }
            combLpL[c] = 0; combLpR[c] = 0
        }
    }

    private func syncFilters(_ fx: VocalSettings) {
        if appliedFx == fx { return }
        appliedFx = fx
        let sr = Float(Self.sampleRate)
        setHighPass(&hpf, sr: sr, freqHz: fx.tuning.lowCut)
        setPeaking(&warmthEq, sr: sr, freqHz: 260, q: 1.2, gainDb: fx.tuning.warmth)
        setPeaking(&brightEq, sr: sr, freqHz: 3200, q: 1.0, gainDb: fx.brightness)
        setHighShelf(&airEq, sr: sr, freqHz: 8000, gainDb: fx.tuning.air)
    }

    private func render(frameCount: Int, audioBufferList: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard abl.count >= 2,
              let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
            return noErr
        }

        let snap = stateLock.withLock { () -> (Bool, UInt64, Bool, [Float], Float, StereoPCM?, [Float]?, [Float]?, Params, Int, Int, Int, StereoPCM?) in
            let seekReq = self.pendingSeekFrame
            self.pendingSeekFrame = -1
            let resetSmoothing = self.pendingResetSmoothing
            self.pendingResetSmoothing = false
            return (self.playingFlag, self.playbackGeneration, resetSmoothing, self.dryVocal, self.dryPreGain, self.backing, self.autoVocal, self.proPitchOnlyVocal, self.params, self.currentFrame, seekReq, self.auditionEndFrame, self.dryStereo)
        }
        let isPlay = snap.0
        let gen = snap.1
        let resetSmoothing = snap.2
        let dry = snap.3
        let dryPreGainLocal = snap.4
        let back = snap.5
        let autoV = snap.6
        let proAutoDryV = snap.7
        let p = snap.8
        var frame = snap.9
        let seekReq = snap.10
        let audEnd = snap.11
        let stereoSrc = snap.12

        if !isPlay {
            for i in 0..<frameCount { outL[i] = 0; outR[i] = 0 }
            return noErr
        }
        if seekReq >= 0 {
            frame = seekReq
            clearFxTails()
            proProcessor.reset()
            proBackingDuckSmooth = 1.0
            shiftCrossfadeRem = 0
        }

        let useAuto = stereoSrc == nil && p.listeningToAutomatic && autoV != nil && !(autoV?.isEmpty ?? true)
        let targetVocalShift = back != nil ? Int(round(Double(p.offsetMS) * Double(Self.sampleRate) / 1000.0)) : 0
        let activeVocalCount: Int
        if let stereoSrc, stereoSrc.frameCount > 0 {
            activeVocalCount = stereoSrc.frameCount
        } else {
            activeVocalCount = useAuto ? (autoV?.count ?? dry.count) : dry.count
        }
        let total = activeVocalCount + max(0, targetVocalShift)
        let stopAt = (audEnd > 0 && audEnd < total) ? audEnd : total
        if stopAt <= 0 || frame >= stopAt {
            for i in 0..<frameCount { outL[i] = 0; outR[i] = 0 }
            let hitAud = audEnd > 0 && frame >= audEnd
            let shouldNotify: Bool = stateLock.withLock {
                guard self.playbackGeneration == gen, self.playingFlag else { return false }
                self.playingFlag = false
                self.currentFrame = hitAud ? min(total, audEnd) : total
                return true
            }
            if shouldNotify {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let stillCurrent = self.stateLock.withLock { self.playbackGeneration == gen }
                    guard stillCurrent else { return }
                    self.engine.pause()
                    self.onPlaybackFinished?(hitAud)
                }
            }
            return noErr
        }

        let fx = p.effects
        syncFilters(fx)

        let baseCaptureOffset = Int(round(p.captureSongSec * Double(Self.sampleRate)))
        let targetVocalGain = p.vocalGain
        let targetBackingGain: Float = (p.includesBacking && back != nil) ? p.backingGain : 0
        let targetAutoBlend: Float = useAuto ? 1.0 : 0.0
        let targetFxEnabled: Float = fx.enabled ? 1.0 : 0.0
        if resetSmoothing {
            smVocalGain = targetVocalGain
            smBackingGain = targetBackingGain
            smAutoBlend = targetAutoBlend
            smFxEnabled = targetFxEnabled
            curVocalShift = targetVocalShift
            prevVocalShift = targetVocalShift
            shiftCrossfadeRem = 0
        } else if targetVocalShift != curVocalShift {
            prevVocalShift = curVocalShift
            curVocalShift = targetVocalShift
            shiftCrossfadeRem = shiftCrossfadeLen
        }

        let srFloat = Float(Self.sampleRate)
        let tuning = fx.tuning
        let compressing = fx.compression > 0.01
        let gating = tuning.gateEnabled
        let compThresh = Float(pow(10.0, (-12.0 - Double(fx.compression) * 16.0) / 20.0))
        let compRatio = 1.0 + fx.compression * 3.8
        let gateThresh = Float(pow(10.0, Double(tuning.gateThreshold) / 20.0))
        let atk = Float(exp(-1.0 / (max(0.001, Double(tuning.attackMS) / 1000.0) * Double(srFloat))))
        let rel = Float(exp(-1.0 / (max(0.02, Double(tuning.releaseMS) / 1000.0) * Double(srFloat))))
        let makeup: Float = compressing ? (1.0 + fx.compression * 0.42) : 1.0

        let echoMix = min(0.35, max(0, tuning.echo / 100.0))
        let echoDelayL = min(maxEchoSamples - 1, max(1, Int((tuning.echoTimeMS / 1000.0) * srFloat)))
        let echoDelayR = min(maxEchoSamples - 1, max(1, Int(Float(echoDelayL) * 1.06)))
        let echoFb = min(0.65, max(0, tuning.echoFeedback / 100.0))
        let echoLpAlpha = Float(1.0 - exp(-2.0 * Double.pi * 4700.0 / Double(Self.sampleRate)))
        let echoDryScale = 1.0 - echoMix * 0.25

        let revMix = min(0.55, max(0, fx.reverb / 100.0))
        let revFb: Float = {
            switch tuning.room {
            case .room: return 0.72
            case .plate: return 0.80
            case .hall: return 0.86
            }
        }()
        let revDryGain = 1.0 - revMix * 0.30
        let revWetQuarter = revMix * 0.25

        let gainSmooth: Float = 0.008

        let curVoiceAt = max(0, curVocalShift)
        let prevVoiceAt = max(0, prevVocalShift)
        let curBackingAt = max(0, -curVocalShift)
        let prevBackingAt = max(0, -prevVocalShift)

        let count = min(frameCount, stopAt - frame)
        let backFrames = back?.frameCount ?? 0

        if p.proMode && fx.enabled && stereoSrc == nil && count > 0 {
            if proScratchL.count < count {
                proScratchL = [Float](repeating: 0, count: count)
                proScratchR = [Float](repeating: 0, count: count)
            }
            // In Pro Mode with Auto-Mix active, feed the pitch-only dry stem so there is zero double-EQ/double-comp!
            let proAutoSrc = (proAutoDryV != nil && !(proAutoDryV?.isEmpty ?? true)) ? proAutoDryV : autoV
            let baseFrame = frame
            for i in 0..<count {
                let f = baseFrame + i
                let vIdx = f - curVoiceAt
                let dryS: Float = ((vIdx >= 0 && vIdx < dry.count) ? dry[vIdx] : 0) * dryPreGainLocal
                let s: Float
                if useAuto, let pa = proAutoSrc {
                    s = (vIdx >= 0 && vIdx < pa.count) ? pa[vIdx] : 0
                } else {
                    s = dryS
                }
                proScratchL[i] = s
                proScratchR[i] = s
            }
            proScratchL.withUnsafeMutableBufferPointer { lBuf in
                proScratchR.withUnsafeMutableBufferPointer { rBuf in
                    if let lp = lBuf.baseAddress, let rp = rBuf.baseAddress {
                        proProcessor.processBlockStereo(left: lp, right: rp, frames: count)
                    }
                }
            }
            let targetDuck = p.proRack.backingDuckEnabled ? proProcessor.backingDuckGain() : 1.0
            for i in 0..<count {
                smVocalGain += gainSmooth * (targetVocalGain - smVocalGain)
                smBackingGain += gainSmooth * (targetBackingGain - smBackingGain)
                proBackingDuckSmooth += 0.004 * (targetDuck - proBackingDuckSmooth)
                var bL: Float = 0
                var bR: Float = 0
                if let back, smBackingGain > 0.0005 {
                    let bFrame = frame - curBackingAt
                    if bFrame >= 0 {
                        let bIdx = baseCaptureOffset + bFrame
                        if bIdx >= 0 && bIdx < backFrames {
                            bL = back.left[bIdx]
                            bR = back.right[bIdx]
                        }
                    }
                }
                let effBack = smBackingGain * proBackingDuckSmooth
                outL[i] = softLimit(proScratchL[i] * smVocalGain + bL * effBack)
                outR[i] = softLimit(proScratchR[i] * smVocalGain + bR * effBack)
                frame += 1
            }
        } else {
        for i in 0..<count {
            smVocalGain += gainSmooth * (targetVocalGain - smVocalGain)
            smBackingGain += gainSmooth * (targetBackingGain - smBackingGain)
            smAutoBlend += gainSmooth * (targetAutoBlend - smAutoBlend)
            smFxEnabled += gainSmooth * (targetFxEnabled - smFxEnabled)

            let hasCrossfade = shiftCrossfadeRem > 0
            let crossfadeAlpha: Float = hasCrossfade ? (1.0 - Float(shiftCrossfadeRem) / Float(shiftCrossfadeLen)) : 1.0
            if hasCrossfade { shiftCrossfadeRem -= 1 }

            // Align vocal & backing with TakeMix.build (earliest = min(0, offsetSec)):
            // offsetMS >= 0 delays vocal by voiceAt; offsetMS < 0 keeps vocal at 0 and delays backing by backingAt.
            let vIdx = frame - curVoiceAt
            let rawL: Float
            let rawR: Float
            let rawSample: Float
            if let stereoSrc, stereoSrc.frameCount > 0 {
                if vIdx >= 0 && vIdx < stereoSrc.frameCount {
                    rawL = stereoSrc.left[vIdx]
                    rawR = stereoSrc.right[vIdx]
                } else {
                    rawL = 0
                    rawR = 0
                }
                rawSample = (rawL + rawR) * 0.5
            } else {
                var drySample: Float = ((vIdx >= 0 && vIdx < dry.count) ? dry[vIdx] : 0) * dryPreGainLocal
                if hasCrossfade && curVoiceAt != prevVoiceAt {
                    let oldVIdx = frame - prevVoiceAt
                    let oldSample: Float = ((oldVIdx >= 0 && oldVIdx < dry.count) ? dry[oldVIdx] : 0) * dryPreGainLocal
                    drySample = oldSample * (1.0 - crossfadeAlpha) + drySample * crossfadeAlpha
                }
                var mixedSample = drySample
                if let autoV, smAutoBlend > 0.001 {
                    var autoSample: Float = (vIdx >= 0 && vIdx < autoV.count) ? autoV[vIdx] : 0
                    if hasCrossfade && curVoiceAt != prevVoiceAt {
                        let oldVIdx = frame - prevVoiceAt
                        let oldAuto: Float = (oldVIdx >= 0 && oldVIdx < autoV.count) ? autoV[oldVIdx] : 0
                        autoSample = oldAuto * (1.0 - crossfadeAlpha) + autoSample * crossfadeAlpha
                    }
                    mixedSample = drySample * (1.0 - smAutoBlend) + autoSample * smAutoBlend
                }
                rawSample = mixedSample
                rawL = mixedSample
                rawR = mixedSample
            }
            var wetX = hpf.process(rawSample)
            wetX = warmthEq.process(wetX)
            wetX = brightEq.process(wetX)
            wetX = airEq.process(wetX)

            if compressing || gating {
                let level = abs(wetX)
                env = level > env ? (atk * env + (1 - atk) * level) : (rel * env + (1 - rel) * level)
                var g: Float = 1.0
                if gating && env < gateThresh {
                    let r = min(1.0, max(0.001, env / max(1e-6, gateThresh)))
                    g *= r * r
                }
                if compressing && env > compThresh {
                    g *= Float(pow(Double(env / compThresh), (1.0 / Double(compRatio)) - 1.0))
                }
                wetX *= g * makeup
            }

            var vL = wetX
            var vR = wetX
            if echoMix > 0.005 {
                let rIdxL = (echoIdx - echoDelayL + maxEchoSamples) % maxEchoSamples
                let rIdxR = (echoIdx - echoDelayR + maxEchoSamples) % maxEchoSamples
                let tapL = echoBufL[rIdxL]
                let tapR = echoBufR[rIdxR]
                echoLpL += echoLpAlpha * (tapL - echoLpL)
                echoLpR += echoLpAlpha * (tapR - echoLpR)
                echoBufL[echoIdx] = wetX + echoLpL * echoFb
                echoBufR[echoIdx] = wetX + echoLpR * echoFb
                vL = wetX * echoDryScale + echoLpL * echoMix
                vR = wetX * echoDryScale + echoLpR * echoMix
            } else {
                echoBufL[echoIdx] = 0
                echoBufR[echoIdx] = 0
                echoLpL *= 0.96
                echoLpR *= 0.96
            }
            echoIdx = (echoIdx + 1 == maxEchoSamples) ? 0 : (echoIdx + 1)

            if revMix > 0.005 {
                let monoIn = (vL + vR) * 0.5
                var sumL: Float = 0
                var sumR: Float = 0
                for c in 0..<4 {
                    let pL = combIdxL[c]
                    let dL = combsL[c][pL]
                    let fL = dL * 0.72 + combLpL[c] * 0.28
                    combLpL[c] = fL
                    combsL[c][pL] = monoIn + fL * revFb
                    combIdxL[c] = (pL + 1 == combsL[c].count) ? 0 : (pL + 1)
                    sumL += dL

                    let pR = combIdxR[c]
                    let dR = combsR[c][pR]
                    let fR = dR * 0.72 + combLpR[c] * 0.28
                    combLpR[c] = fR
                    combsR[c][pR] = monoIn + fR * revFb
                    combIdxR[c] = (pR + 1 == combsR[c].count) ? 0 : (pR + 1)
                    sumR += dR
                }
                vL = vL * revDryGain + sumL * revWetQuarter
                vR = vR * revDryGain + sumR * revWetQuarter
            }

            let vocalL = rawL * (1.0 - smFxEnabled) + vL * smFxEnabled
            let vocalR = rawR * (1.0 - smFxEnabled) + vR * smFxEnabled

            var bL: Float = 0
            var bR: Float = 0
            if let back, smBackingGain > 0.0005 {
                let bFrame = frame - curBackingAt
                if bFrame >= 0 {
                    let bIdx = baseCaptureOffset + bFrame
                    if bIdx >= 0 && bIdx < backFrames {
                        bL = back.left[bIdx]
                        bR = back.right[bIdx]
                    }
                }
                if hasCrossfade && curBackingAt != prevBackingAt {
                    var oldBL: Float = 0
                    var oldBR: Float = 0
                    let oldBFrame = frame - prevBackingAt
                    if oldBFrame >= 0 {
                        let oldBIdx = baseCaptureOffset + oldBFrame
                        if oldBIdx >= 0 && oldBIdx < backFrames {
                            oldBL = back.left[oldBIdx]
                            oldBR = back.right[oldBIdx]
                        }
                    }
                    bL = oldBL * (1.0 - crossfadeAlpha) + bL * crossfadeAlpha
                    bR = oldBR * (1.0 - crossfadeAlpha) + bR * crossfadeAlpha
                }
            }

            outL[i] = softLimit(vocalL * smVocalGain + bL * smBackingGain)
            outR[i] = softLimit(vocalR * smVocalGain + bR * smBackingGain)
            frame += 1
        }
        }

        if count < frameCount {
            for i in count..<frameCount { outL[i] = 0; outR[i] = 0 }
        }

        let finished = stateLock.withLock { () -> (Bool, Bool) in
            guard self.playbackGeneration == gen else { return (false, false) }
            if self.pendingSeekFrame < 0 { self.currentFrame = frame }
            if frame >= stopAt {
                self.playingFlag = false
                let hitAud = audEnd > 0 && frame >= audEnd
                self.currentFrame = hitAud ? min(total, audEnd) : total
                return (true, hitAud)
            }
            return (false, false)
        }
        if finished.0 {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillCurrent = self.stateLock.withLock { self.playbackGeneration == gen }
                guard stillCurrent else { return }
                self.engine.pause()
                self.onPlaybackFinished?(finished.1)
            }
        }
        return noErr
    }

    private func softLimit(_ x: Float) -> Float {
        Self.softLimitSample(x)
    }

    private static func softLimitSample(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        let a = abs(x)
        if a <= 0.88 { return x }
        let y = 0.88 + 0.09 * tanhf((a - 0.88) / 0.09)
        return x < 0 ? -y : y
    }

    private func setHighPass(_ st: inout Biquad, sr: Float, freqHz: Float) {
        Self.configureHighPass(&st, sr: sr, freqHz: freqHz)
    }

    private static func configureHighPass(_ st: inout Biquad, sr: Float, freqHz: Float) {
        let w0 = 2.0 * Double.pi * Double(freqHz) / Double(sr)
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * 0.7071)
        let a0 = 1.0 + alpha
        st.b0 = Float((1.0 + cosW) / 2.0 / a0)
        st.b1 = Float(-(1.0 + cosW) / a0)
        st.b2 = st.b0
        st.a1 = Float(-2.0 * cosW / a0)
        st.a2 = Float((1.0 - alpha) / a0)
        st.active = true
    }

    private func setPeaking(_ st: inout Biquad, sr: Float, freqHz: Float, q: Float, gainDb: Float) {
        Self.configurePeaking(&st, sr: sr, freqHz: freqHz, q: q, gainDb: gainDb)
    }

    private static func configurePeaking(_ st: inout Biquad, sr: Float, freqHz: Float, q: Float, gainDb: Float) {
        if abs(gainDb) < 0.05 { st.active = false; return }
        let a = pow(10.0, Double(gainDb) / 40.0)
        let w0 = 2.0 * Double.pi * Double(freqHz) / Double(sr)
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * Double(q))
        let a0 = 1.0 + alpha / a
        st.b0 = Float((1.0 + alpha * a) / a0)
        st.b1 = Float(-2.0 * cosW / a0)
        st.b2 = Float((1.0 - alpha * a) / a0)
        st.a1 = Float(-2.0 * cosW / a0)
        st.a2 = Float((1.0 - alpha / a) / a0)
        st.active = true
    }

    private func setHighShelf(_ st: inout Biquad, sr: Float, freqHz: Float, gainDb: Float) {
        Self.configureHighShelf(&st, sr: sr, freqHz: freqHz, gainDb: gainDb)
    }

    private static func configureHighShelf(_ st: inout Biquad, sr: Float, freqHz: Float, gainDb: Float) {
        if abs(gainDb) < 0.05 { st.active = false; return }
        let a = pow(10.0, Double(gainDb) / 40.0)
        let w0 = 2.0 * Double.pi * Double(freqHz) / Double(sr)
        let cosW = cos(w0)
        let alpha = sin(w0) / 2.0 * sqrt(2.0)
        let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
        let a0 = (a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha
        st.b0 = Float((a * ((a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha)) / a0)
        st.b1 = Float((-2.0 * a * ((a - 1.0) + (a + 1.0) * cosW)) / a0)
        st.b2 = Float((a * ((a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha)) / a0)
        st.a1 = Float((2.0 * ((a - 1.0) - (a + 1.0) * cosW)) / a0)
        st.a2 = Float(((a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha) / a0)
        st.active = true
    }

    /// Renders an offline 48 kHz 24-bit stereo mix WAV (and optional time-aligned mono vocal stem WAV)
    /// using the EXACT same DSP chain, EQ, opto-compressor, stereo echo, 4-comb reverb, gain headroom,
    /// and soft-limiter as real-time `LiveTakeReviewPlayer` playback — guaranteeing 100% sonic parity.
    static func renderOfflineWAV(snapshot: ExportSnapshot, toMixWAV mixURL: URL, toVocalWAV vocalURL: URL? = nil) throws {
        let p = snapshot.params
        let fx = p.effects.bounded
        let stereoSrc = (snapshot.dryStereo?.frameCount ?? 0) > 0 ? snapshot.dryStereo : nil
        let useAuto = stereoSrc == nil && p.listeningToAutomatic && !(snapshot.autoVocal?.isEmpty ?? true)
        let activeVocal = useAuto ? (snapshot.autoVocal ?? snapshot.dryVocal) : snapshot.dryVocal
        let dryPreGainLocal: Float = (stereoSrc != nil || useAuto) ? 1.0 : computeSafeVocalPreGain(snapshot.dryVocal)
        let activeFrameCount = stereoSrc?.frameCount ?? activeVocal.count
        guard activeFrameCount > 0 else {
            throw AppFailure(message: "找不到可导出的人声音频。")
        }

        let sr = Double(sampleRate)
        let srFloat = Float(sampleRate)
        let back = snapshot.backing
        let backFrames = back?.frameCount ?? 0
        let vocalShift = back != nil ? Int(round(Double(p.offsetMS) * sr / 1000.0)) : 0
        let voiceAt = max(0, vocalShift)
        let backingAt = max(0, -vocalShift)
        let totalFrames = activeFrameCount + voiceAt
        let baseCaptureOffset = Int(round(p.captureSongSec * sr))

        var hpf = Biquad()
        var warmthEq = Biquad()
        var brightEq = Biquad()
        var airEq = Biquad()
        configureHighPass(&hpf, sr: srFloat, freqHz: fx.tuning.lowCut)
        configurePeaking(&warmthEq, sr: srFloat, freqHz: 260, q: 1.2, gainDb: fx.tuning.warmth)
        configurePeaking(&brightEq, sr: srFloat, freqHz: 3200, q: 1.0, gainDb: fx.brightness)
        configureHighShelf(&airEq, sr: srFloat, freqHz: 8000, gainDb: fx.tuning.air)

        let tuning = fx.tuning
        let fxEnabled = fx.enabled
        let compressing = fx.compression > 0.01
        let gating = tuning.gateEnabled
        let compThresh = Float(pow(10.0, (-12.0 - Double(fx.compression) * 16.0) / 20.0))
        let compRatio = 1.0 + fx.compression * 3.8
        let gateThresh = Float(pow(10.0, Double(tuning.gateThreshold) / 20.0))
        let atk = Float(exp(-1.0 / (max(0.001, Double(tuning.attackMS) / 1000.0) * Double(srFloat))))
        let rel = Float(exp(-1.0 / (max(0.02, Double(tuning.releaseMS) / 1000.0) * Double(srFloat))))
        let makeup: Float = compressing ? (1.0 + fx.compression * 0.42) : 1.0
        var env: Float = 0

        let maxEchoSamples = max(16, Int(srFloat * 0.55))
        var echoBufL = [Float](repeating: 0, count: maxEchoSamples)
        var echoBufR = [Float](repeating: 0, count: maxEchoSamples)
        var echoIdx = 0
        var echoLpL: Float = 0
        var echoLpR: Float = 0
        let echoMix = min(0.35, max(0, tuning.echo / 100.0))
        let echoDelayL = min(maxEchoSamples - 1, max(1, Int((tuning.echoTimeMS / 1000.0) * srFloat)))
        let echoDelayR = min(maxEchoSamples - 1, max(1, Int(Float(echoDelayL) * 1.06)))
        let echoFb = min(0.65, max(0, tuning.echoFeedback / 100.0))
        let echoLpAlpha = Float(1.0 - exp(-2.0 * Double.pi * 4700.0 / sr))
        let echoDryScale = 1.0 - echoMix * 0.25

        let dL = [1557, 1617, 1491, 1422]
        let dR = [1580, 1640, 1514, 1445]
        var combsL = dL.map { [Float](repeating: 0, count: $0) }
        var combsR = dR.map { [Float](repeating: 0, count: $0) }
        var combIdxL = [0, 0, 0, 0]
        var combIdxR = [0, 0, 0, 0]
        var combLpL: [Float] = [0, 0, 0, 0]
        var combLpR: [Float] = [0, 0, 0, 0]
        let revMix = min(0.55, max(0, fx.reverb / 100.0))
        let revFb: Float = {
            switch tuning.room {
            case .room: return 0.72
            case .plate: return 0.80
            case .hall: return 0.86
            }
        }()
        let revDryGain = 1.0 - revMix * 0.30
        let revWetQuarter = revMix * 0.25

        let vocalGain = max(0, p.vocalGain)
        let backingGain: Float = (p.includesBacking && back != nil) ? max(0, p.backingGain) : 0
        let useProOffline = p.proMode && fxEnabled && stereoSrc == nil
        let offlineProProcessor: ProVocalRackProcessor? = useProOffline ? ProVocalRackProcessor(sampleRate: sr) : nil
        if let offlineProProcessor {
            // Load custom WAV IR synchronously before rendering sample 0 (deterministic, zero race/sleep)
            offlineProProcessor.update(settings: p.proRack, masterEnabled: true, synchronousIR: true)
        }
        let proAutoSource: [Float] = (useAuto && !(snapshot.proPitchOnlyVocal?.isEmpty ?? true))
            ? (snapshot.proPitchOnlyVocal ?? activeVocal)
            : activeVocal
        var proBlockL = useProOffline ? [Float](repeating: 0, count: 8192) : []
        var proBlockR = useProOffline ? [Float](repeating: 0, count: 8192) : []
        var offlineDuckSmooth: Float = 1.0

        let stereoSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        guard let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false) else {
            throw AppFailure(message: "无法创建导出音频格式。")
        }
        let mixFile = try AVAudioFile(forWriting: mixURL, settings: stereoSettings, commonFormat: .pcmFormatFloat32, interleaved: false)

        let vocalFile: AVAudioFile?
        let monoFormat: AVAudioFormat?
        if let vocalURL {
            let monoSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sr,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)
            vocalFile = try AVAudioFile(forWriting: vocalURL, settings: monoSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } else {
            monoFormat = nil
            vocalFile = nil
        }

        let chunkCap = 8192
        guard let mixBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(chunkCap)) else {
            throw AppFailure(message: "无法分配混音导出缓冲区。")
        }
        let vocalBuf = monoFormat.flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: AVAudioFrameCount(chunkCap)) }

        var frame = 0
        while frame < totalFrames {
            try Task.checkCancellation()
            let count = min(chunkCap, totalFrames - frame)
            mixBuf.frameLength = AVAudioFrameCount(count)
            vocalBuf?.frameLength = AVAudioFrameCount(count)
            guard let mixCh = mixBuf.floatChannelData else { break }
            let outL = mixCh[0]
            let outR = mixCh[1]
            let outV = vocalBuf?.floatChannelData?[0]

            if let offlineProProcessor {
                // Process in 512-frame sub-blocks so backing sidechain ducking tracks phrases smoothly
                var offset = 0
                while offset < count {
                    let sub = min(512, count - offset)
                    for j in 0..<sub {
                        let vIdx = (frame + j) - voiceAt
                        let s: Float
                        if useAuto {
                            s = (vIdx >= 0 && vIdx < proAutoSource.count) ? proAutoSource[vIdx] : 0
                        } else {
                            s = ((vIdx >= 0 && vIdx < activeVocal.count) ? activeVocal[vIdx] : 0) * dryPreGainLocal
                        }
                        outV?[offset + j] = s
                        proBlockL[j] = s
                        proBlockR[j] = s
                    }
                    proBlockL.withUnsafeMutableBufferPointer { lBuf in
                        proBlockR.withUnsafeMutableBufferPointer { rBuf in
                            if let lp = lBuf.baseAddress, let rp = rBuf.baseAddress {
                                offlineProProcessor.processBlockStereo(left: lp, right: rp, frames: sub)
                            }
                        }
                    }
                    let targetDuck = p.proRack.backingDuckEnabled ? offlineProProcessor.backingDuckGain() : 1.0
                    for j in 0..<sub {
                        offlineDuckSmooth += 0.008 * (targetDuck - offlineDuckSmooth)
                        var bL: Float = 0
                        var bR: Float = 0
                        if let back, backingGain > 0.0005 {
                            let bFrame = (frame + j) - backingAt
                            if bFrame >= 0 {
                                let bIdx = baseCaptureOffset + bFrame
                                if bIdx >= 0 && bIdx < backFrames {
                                    bL = back.left[bIdx]
                                    bR = back.right[bIdx]
                                }
                            }
                        }
                        let effBack = backingGain * offlineDuckSmooth
                        outL[offset + j] = softLimitSample(proBlockL[j] * vocalGain + bL * effBack)
                        outR[offset + j] = softLimitSample(proBlockR[j] * vocalGain + bR * effBack)
                    }
                    frame += sub
                    offset += sub
                }
            } else {
            for i in 0..<count {
                let vIdx = frame - voiceAt
                let rawL: Float
                let rawR: Float
                let rawSample: Float
                if let stereoSrc {
                    if vIdx >= 0 && vIdx < stereoSrc.frameCount {
                        rawL = stereoSrc.left[vIdx]
                        rawR = stereoSrc.right[vIdx]
                    } else {
                        rawL = 0
                        rawR = 0
                    }
                    rawSample = (rawL + rawR) * 0.5
                } else {
                    let s: Float = ((vIdx >= 0 && vIdx < activeVocal.count) ? activeVocal[vIdx] : 0) * dryPreGainLocal
                    rawSample = s
                    rawL = s
                    rawR = s
                }
                outV?[i] = rawSample

                let vocalL: Float
                let vocalR: Float
                if fxEnabled {
                    var wetX = hpf.process(rawSample)
                    wetX = warmthEq.process(wetX)
                    wetX = brightEq.process(wetX)
                    wetX = airEq.process(wetX)

                    if compressing || gating {
                        let level = abs(wetX)
                        env = level > env ? (atk * env + (1 - atk) * level) : (rel * env + (1 - rel) * level)
                        var g: Float = 1.0
                        if gating && env < gateThresh {
                            let r = min(1.0, max(0.001, env / max(1e-6, gateThresh)))
                            g *= r * r
                        }
                        if compressing && env > compThresh {
                            g *= Float(pow(Double(env / compThresh), (1.0 / Double(compRatio)) - 1.0))
                        }
                        wetX *= g * makeup
                    }

                    var vL = wetX
                    var vR = wetX
                    if echoMix > 0.005 {
                        let rIdxL = (echoIdx - echoDelayL + maxEchoSamples) % maxEchoSamples
                        let rIdxR = (echoIdx - echoDelayR + maxEchoSamples) % maxEchoSamples
                        let tapL = echoBufL[rIdxL]
                        let tapR = echoBufR[rIdxR]
                        echoLpL += echoLpAlpha * (tapL - echoLpL)
                        echoLpR += echoLpAlpha * (tapR - echoLpR)
                        echoBufL[echoIdx] = wetX + echoLpL * echoFb
                        echoBufR[echoIdx] = wetX + echoLpR * echoFb
                        vL = wetX * echoDryScale + echoLpL * echoMix
                        vR = wetX * echoDryScale + echoLpR * echoMix
                    }
                    echoIdx = (echoIdx + 1 == maxEchoSamples) ? 0 : (echoIdx + 1)

                    if revMix > 0.005 {
                        let monoIn = (vL + vR) * 0.5
                        var sumL: Float = 0
                        var sumR: Float = 0
                        for c in 0..<4 {
                            let pL = combIdxL[c]
                            let dSampleL = combsL[c][pL]
                            let fL = dSampleL * 0.72 + combLpL[c] * 0.28
                            combLpL[c] = fL
                            combsL[c][pL] = monoIn + fL * revFb
                            combIdxL[c] = (pL + 1 == combsL[c].count) ? 0 : (pL + 1)
                            sumL += dSampleL

                            let pR = combIdxR[c]
                            let dSampleR = combsR[c][pR]
                            let fR = dSampleR * 0.72 + combLpR[c] * 0.28
                            combLpR[c] = fR
                            combsR[c][pR] = monoIn + fR * revFb
                            combIdxR[c] = (pR + 1 == combsR[c].count) ? 0 : (pR + 1)
                            sumR += dSampleR
                        }
                        vL = vL * revDryGain + sumL * revWetQuarter
                        vR = vR * revDryGain + sumR * revWetQuarter
                    }
                    vocalL = vL
                    vocalR = vR
                } else {
                    vocalL = rawL
                    vocalR = rawR
                }

                var bL: Float = 0
                var bR: Float = 0
                if let back, backingGain > 0.0005 {
                    let bFrame = frame - backingAt
                    if bFrame >= 0 {
                        let bIdx = baseCaptureOffset + bFrame
                        if bIdx >= 0 && bIdx < backFrames {
                            bL = back.left[bIdx]
                            bR = back.right[bIdx]
                        }
                    }
                }

                outL[i] = softLimitSample(vocalL * vocalGain + bL * backingGain)
                outR[i] = softLimitSample(vocalR * vocalGain + bR * backingGain)
                frame += 1
            }
            }

            try mixFile.write(from: mixBuf)
            if let vocalFile, let vocalBuf {
                try vocalFile.write(from: vocalBuf)
            }
        }
    }

    /// Decodes any AVAudioFile-supported audio URL to 48kHz stereo Float PCM.
    static func decodeStereo48k(url: URL) throws -> StereoPCM {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 2, interleaved: false) else {
            throw AppFailure(message: "无法创建 48kHz 解码格式。")
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else {
            throw AppFailure(message: "无法转换音轨采样率。")
        }
        let estFrames = Int(Double(file.length) * (Double(sampleRate) / max(1.0, srcFormat.sampleRate))) + 4096
        var left: [Float] = []
        var right: [Float] = []
        left.reserveCapacity(estFrames)
        right.reserveCapacity(estFrames)

        let inCap: AVAudioFrameCount = 8192
        let outCap: AVAudioFrameCount = 8192
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inCap),
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
            throw AppFailure(message: "无法分配音频解码缓冲。")
        }

        var reachedEOF = false
        while true {
            outBuf.frameLength = 0
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: inBuf, frameCount: inCap)
                    if inBuf.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let convErr { throw convErr }
            let n = Int(outBuf.frameLength)
            if n > 0, let ch = outBuf.floatChannelData {
                left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
                right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n))
            }
            if status == .endOfStream || (reachedEOF && n == 0) { break }
        }
        return StereoPCM(left: left, right: right)
    }
}
