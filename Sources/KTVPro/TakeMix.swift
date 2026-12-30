@preconcurrency import AVFoundation
import Foundation

struct TakePatch: Identifiable, Equatable {
    var take: Take
    let url: URL
    let range: PracticeRange
    var id: UUID { take.id }
    var lyricSnippet: String { take.punchLyricSnippet ?? "" }
    var offsetMS: Int { take.effectivePunchOffsetMS }
    var gainDB: Float { take.effectivePunchGainDB }

    static func == (lhs: TakePatch, rhs: TakePatch) -> Bool {
        lhs.take.id == rhs.take.id
            && lhs.range == rhs.range
            && lhs.url == rhs.url
            && lhs.offsetMS == rhs.offsetMS
            && abs(lhs.gainDB - rhs.gainDB) < 0.01
    }
}

/// Pure chronological multi-patch vocal compositor with smooth C¹ raised-cosine crossfades.
enum TakePatchCompositor {
    struct PatchInput {
        let samples: [Float]
        let startSec: Double
        let endSec: Double
        let relativeStartSec: Double
        var offsetSec: Double = 0
        var gainLinear: Float = 1.0
    }

    static func gainLinear(fromDB db: Float) -> Float {
        let clamped = db.isFinite ? min(12, max(-12, db)) : 0
        return abs(clamped) < 0.01 ? 1.0 : powf(10.0, clamped / 20.0)
    }

    static func compose(original: [Float], patches: [PatchInput], sampleRate: Int = 48_000) -> [Float] {
        guard !original.isEmpty, !patches.isEmpty, sampleRate > 0 else { return original }
        var output = original
        let total = output.count
        let sr = Double(sampleRate)
        let origDur = Double(total) / sr

        for patch in patches {
            guard !patch.samples.isEmpty else { continue }
            let patchDur = Double(patch.samples.count) / sr
            let effectiveRelStart = patch.relativeStartSec + patch.offsetSec
            let start = max(0, max(patch.startSec, effectiveRelStart))
            let end = min(origDur, min(patch.endSec, effectiveRelStart + patchDur))
            guard end - start >= 0.02 else { continue }

            let dstStart = max(0, min(total, Int((start * sr).rounded())))
            let dstEnd = max(dstStart, min(total, Int((end * sr).rounded())))
            let srcStart = max(0, Int(((start - effectiveRelStart) * sr).rounded()))
            let count = min(dstEnd - dstStart, patch.samples.count - srcStart)
            guard count > 0 else { continue }

            let gain = patch.gainLinear.isFinite ? max(0, min(4.0, patch.gainLinear)) : 1.0
            let maxFade = max(1, Int((0.015 * sr).rounded()))
            let fade = min(maxFade, count / 4)
            let invFade = fade > 0 ? Float(1.0 / Double(fade)) : 1.0

            for i in 0..<count {
                let p = patch.samples[srcStart + i] * gain
                let dst = dstStart + i
                if fade > 0 && i < fade {
                    let w = 0.5 - 0.5 * cosf(.pi * Float(i) * invFade)
                    output[dst] = output[dst] * (1.0 - w) + p * w
                } else if fade > 0 && i >= count - fade {
                    let rem = count - 1 - i
                    let w = 0.5 - 0.5 * cosf(.pi * Float(rem) * invFade)
                    output[dst] = output[dst] * (1.0 - w) + p * w
                } else {
                    output[dst] = p
                }
            }
        }
        return output
    }

    /// Estimates the timing offset (in ms, positive = make patch later, negative = make patch earlier)
    /// that best aligns `patch` to `original` inside `range` via 200 Hz RMS vocal-envelope correlation.
    static func estimateAutoOffsetMS(
        original: [Float],
        patch: [Float],
        range: PracticeRange,
        relativeStartSec: Double,
        sampleRate: Int = 48_000,
        maxSearchMS: Int = 400
    ) -> Int? {
        guard !original.isEmpty, !patch.isEmpty, sampleRate > 0, range.isValid else { return nil }
        let hopMS = 5
        let hop = max(1, (sampleRate * hopMS) / 1000)
        let origStartFrame = max(0, Int((range.start * Double(sampleRate)).rounded()))
        let origEndFrame = min(original.count, Int((range.end * Double(sampleRate)).rounded()))
        let spanFrames = origEndFrame - origStartFrame
        let envCount = spanFrames / hop
        guard envCount >= 20 else { return nil }

        var origEnv = [Double](repeating: 0, count: envCount)
        var origEnergy = 0.0
        for k in 0..<envCount {
            let base = origStartFrame + k * hop
            var sumSq = 0.0
            for j in 0..<hop {
                let x = Double(original[base + j])
                sumSq += x * x
            }
            let rms = sqrt(sumSq / Double(hop))
            origEnv[k] = rms
            origEnergy += rms * rms
        }
        guard origEnergy > 1e-6 else { return nil }

        // Precompute patch RMS envelope across full patch WAV at 5 ms resolution.
        let patchEnvCount = patch.count / hop
        guard patchEnvCount >= 12 else { return nil }
        var patchEnv = [Double](repeating: 0, count: patchEnvCount)
        for k in 0..<patchEnvCount {
            let base = k * hop
            var sumSq = 0.0
            for j in 0..<hop {
                let x = Double(patch[base + j])
                sumSq += x * x
            }
            patchEnv[k] = sqrt(sumSq / Double(hop))
        }

        let relBaseBins = (range.start - relativeStartSec) / (Double(hopMS) / 1000.0)
        let maxBins = max(1, maxSearchMS / hopMS)
        var bestCorr = -1.0
        var bestOffsetMS = 0

        for shiftBins in (-maxBins)...maxBins {
            // offsetMS = shiftBins * hopMS -> srcTime = t - relativeStartSec - offsetSec
            let startBin = Int((relBaseBins - Double(shiftBins)).rounded())
            var sumO = 0.0, sumP = 0.0, n = 0
            for k in 0..<envCount {
                let pb = startBin + k
                if pb >= 0 && pb < patchEnvCount {
                    sumO += origEnv[k]
                    sumP += patchEnv[pb]
                    n += 1
                }
            }
            guard n >= max(16, envCount / 2) else { continue }
            let meanO = sumO / Double(n)
            let meanP = sumP / Double(n)
            var dot = 0.0, varO = 0.0, varP = 0.0
            for k in 0..<envCount {
                let pb = startBin + k
                if pb >= 0 && pb < patchEnvCount {
                    let a = origEnv[k] - meanO
                    let b = patchEnv[pb] - meanP
                    dot += a * b
                    varO += a * a
                    varP += b * b
                }
            }
            let denom = sqrt(varO * varP)
            guard denom > 1e-9 else { continue }
            let corr = dot / denom
            if corr > bestCorr {
                bestCorr = corr
                bestOffsetMS = shiftBins * hopMS
            }
        }
        guard bestCorr >= 0.35 else { return nil }
        return bestOffsetMS
    }
}

private final class TakeMixTempOwner: @unchecked Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}

struct TakeBackingOption: Identifiable, Equatable {
    let id: String
    let label: String
    let url: URL
    let isOriginal: Bool
    let referenceVocalURL: URL?
}

struct TakeReviewRequest: Identifiable {
    let take: Take
    let vocalURL: URL
    let outputUID: String?
    var versions: [TakePatch] = []
    var microphoneReady = false
    var reviewEffects = VocalSettings(enabled: false)
    var initialProMode = false
    var initialProRack = ProRackSettings()
    var recordedProMode: Bool? = nil
    var recordedProRack: ProRackSettings? = nil
    var originalMixURL: URL?
    var referenceVocalURL: URL?
    var backingOptions: [TakeBackingOption] = []
    var initialBackingID: String? = nil
    var songArtist: String = ""
    var videoURL: URL? = nil
    var videoLabel: String = ""
    var id: UUID { take.id }
    var backingURL: URL? {
        guard take.hasBacking != false else { return nil }
        let fm = FileManager.default
        let candidates = [take.accompanimentPath, take.mediaPath].compactMap { $0 }
        for path in candidates {
            let url = Take.recordedMediaURL(path)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return candidates.first.map { Take.recordedMediaURL($0) }
    }
    var lyricsURL: URL? {
        guard let path = take.lyricsPath else { return nil }
        let url = Take.recordedMediaURL(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

struct TakeMixLevels {
    var vocal: Float = 1
    var backing: Float = 0.65
    var includesBacking = true
}

/// The composition is built once and is never mutated after publication.
struct TakeMix: @unchecked Sendable {
    let asset: AVMutableComposition
    let duration: Double
    let vocalStart: Double
    private let vocalTrack: AVCompositionTrack
    private let backingTrack: AVCompositionTrack?
    private let replacement: Replacement?
    private let reference: ReferenceWindow?
    private let tempOwner: TakeMixTempOwner?

    private struct Replacement {
        let track: AVCompositionTrack
        let start: Double
        let end: Double
    }

    private struct ReferenceWindow {
        let original: URL?
        let isolated: URL?
        let instrumental: URL
        let sourceOffset: CMTime
        let mixStart: CMTime
        let length: CMTime
        let semitones: Int
    }

    static func build(for request: TakeReviewRequest, backingURL: URL?, originalMixURL: URL? = nil,
                      referenceVocalURL: URL? = nil, rawBackingURL: URL? = nil,
                      vocalDelayMS: Int, patch: TakePatch? = nil, patches: [TakePatch] = [],
                      vocalURLOverride: URL? = nil) async throws -> TakeMix {
        let effectivePatches: [TakePatch] = {
            if !patches.isEmpty { return patches.sorted { $0.take.createdAt < $1.take.createdAt } }
            if let patch { return [patch] }
            return []
        }()

        let songStart = request.take.videoStartSeconds.isFinite ? max(0, request.take.videoStartSeconds) : 0
        let captureStart = request.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? songStart

        // When multiple patches are enabled (or single patch via `patches`), composite chronologically into one clean mono stem
        var tempOwner: TakeMixTempOwner? = nil
        var activeVocalURL = vocalURLOverride ?? request.vocalURL
        let singleLegacyPatch: TakePatch? = nil

        if vocalURLOverride == nil && !effectivePatches.isEmpty {
            let validPatches = effectivePatches.filter { $0.take.parentTakeID == request.take.id && $0.range.isValid }
            if !validPatches.isEmpty {
                let rawStereo = try LiveTakeReviewPlayer.decodeStereo48k(url: request.vocalURL)
                let origMono = (0..<rawStereo.frameCount).map { (rawStereo.left[$0] + rawStereo.right[$0]) * 0.5 }
                var inputs: [TakePatchCompositor.PatchInput] = []
                for p in validPatches {
                    guard FileManager.default.isReadableFile(atPath: p.url.path),
                          let pStereo = try? LiveTakeReviewPlayer.decodeStereo48k(url: p.url) else { continue }
                    let pMono = (0..<pStereo.frameCount).map { (pStereo.left[$0] + pStereo.right[$0]) * 0.5 }
                    let pStart = p.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? p.take.videoStartSeconds
                    inputs.append(TakePatchCompositor.PatchInput(
                        samples: pMono,
                        startSec: p.range.start,
                        endSec: p.range.end,
                        relativeStartSec: pStart - captureStart,
                        offsetSec: Double(p.offsetMS) / 1000.0,
                        gainLinear: TakePatchCompositor.gainLinear(fromDB: p.gainDB)
                    ))
                }
                if !inputs.isEmpty {
                    let composited = TakePatchCompositor.compose(original: origMono, patches: inputs, sampleRate: LiveTakeReviewPlayer.sampleRate)
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KTake-multi-patch-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let outURL = dir.appendingPathComponent("vocal-patched.caf")
                    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(LiveTakeReviewPlayer.sampleRate), channels: 1, interleaved: false)!
                    let file = try AVAudioFile(forWriting: outURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                    let block = 4096
                    if let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(block)),
                       let ch = buf.floatChannelData?[0] {
                        try composited.withUnsafeBufferPointer { ptr in
                            for first in stride(from: 0, to: composited.count, by: block) {
                                let count = min(block, composited.count - first)
                                buf.frameLength = AVAudioFrameCount(count)
                                ch.update(from: ptr.baseAddress! + first, count: count)
                                try file.write(from: buf)
                            }
                        }
                    }
                    tempOwner = TakeMixTempOwner(dir)
                    activeVocalURL = outURL
                }
            }
        }

        let dry = AVURLAsset(url: activeVocalURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let dryTrack = try await dry.loadTracks(withMediaType: .audio).first else {
            throw AppFailure(message: "找不到可用的录音音轨。")
        }
        let dryRange = try await dryTrack.load(.timeRange)
        let voiceRelativeStart = backingURL == nil ? 0 : Double(vocalDelayMS) / 1000
        let backingRelativeStart = songStart - captureStart
        // Never play accompaniment from before the actual recording's song start.
        let earliest = min(0, voiceRelativeStart)
        let backingTrim = max(0, earliest - backingRelativeStart)
        let voiceAt = voiceRelativeStart - earliest
        let backingAt = max(earliest, backingRelativeStart) - earliest
        let backingSourceStart = songStart + backingTrim
        let drySeconds = dryRange.duration.seconds
        guard drySeconds.isFinite, drySeconds > 0 else {
            throw AppFailure(message: "录音时长无效。")
        }
        let composition = AVMutableComposition()
        guard let vocalDestination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AppFailure(message: "无法创建回听音轨。")
        }
        try vocalDestination.insertTimeRange(dryRange, of: dryTrack, at: time(voiceAt))
        let backingDestination: AVMutableCompositionTrack?
        var reference: ReferenceWindow?
        if let backingURL, request.take.isFinishedMix != true {
            let backing = AVURLAsset(url: backingURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let sourceTrack = try await backing.loadTracks(withMediaType: .audio).first else {
                throw AppFailure(message: "这条录音没有可用的伴奏音轨。")
            }
            let sourceRange = try await sourceTrack.load(.timeRange)
            let backingSeconds = min(sourceRange.duration.seconds - backingSourceStart, voiceAt + drySeconds - backingAt)
            if backingSeconds.isFinite, backingSeconds > 0,
               let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let offset = time(backingSourceStart)
                let duration = CMTimeMinimum(time(backingSeconds), CMTimeSubtract(sourceRange.duration, offset))
                try track.insertTimeRange(CMTimeRange(start: CMTimeAdd(sourceRange.start, offset), duration: duration),
                                          of: sourceTrack, at: time(backingAt))
                backingDestination = track
                let refOriginal = originalMixURL ?? request.originalMixURL
                let refIsolated = referenceVocalURL ?? request.referenceVocalURL
                if let instrumental = rawBackingURL ?? request.backingURL, refOriginal != nil || refIsolated != nil {
                    reference = ReferenceWindow(original: refOriginal, isolated: refIsolated,
                                                instrumental: instrumental, sourceOffset: offset,
                                                mixStart: time(backingAt), length: duration, semitones: request.take.pitchSemitones ?? 0)
                }
            } else if request.take.importedExternal == true {
                backingDestination = nil
            } else {
                throw AppFailure(message: "录音与当时的伴奏没有重叠片段。")
            }
        } else { backingDestination = nil }
        var replacement: Replacement?
        if vocalURLOverride == nil, let patch = singleLegacyPatch {
            let file = AVURLAsset(url: patch.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard patch.take.parentTakeID == request.take.id, patch.range.isValid,
                  let patchTrack = try await file.loadTracks(withMediaType: .audio).first,
                  let destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw AppFailure(message: "找不到可用的补录音轨。")
            }
            let range = try await patchTrack.load(.timeRange)
            let patchStart = patch.take.captureSongSeconds.flatMap { $0.isFinite ? $0 : nil } ?? patch.take.videoStartSeconds
            let relative = patchStart - captureStart
            let start = max(patch.range.start, relative)
            let end = min(patch.range.end, drySeconds, relative + range.duration.seconds)
            guard relative.isFinite, end.isFinite, end - start >= 0.05 else {
                throw AppFailure(message: "这条补录没有覆盖所选片段。")
            }
            let skip = time(start - relative)
            let length = CMTimeMinimum(time(end - start), CMTimeSubtract(range.duration, skip))
            try destination.insertTimeRange(CMTimeRange(start: CMTimeAdd(range.start, skip), duration: length),
                                            of: patchTrack, at: time(voiceAt + start))
            replacement = Replacement(track: destination, start: voiceAt + start, end: voiceAt + start + length.seconds)
        }
        return TakeMix(asset: composition, duration: voiceAt + drySeconds, vocalStart: voiceAt,
                       vocalTrack: vocalDestination, backingTrack: backingDestination, replacement: replacement,
                       reference: reference, tempOwner: tempOwner)
    }

    func audioMix(_ levels: TakeMixLevels, processedTrack: AVCompositionTrack? = nil, wetTrack: AVCompositionTrack? = nil,
                  effectsEnabled: Bool = false, reverb: Float = 0,
                  voiceOnly: Bool = false) -> AVAudioMix {
        let vocal = min(1, max(0, levels.vocal))
        let backing = backingTrack != nil && levels.includesBacking && !voiceOnly ? min(1, max(0, levels.backing)) : 0
        let headroom = max(1, vocal + backing)
        let processed = effectsEnabled && processedTrack != nil
        let wet = effectsEnabled && wetTrack != nil ? min(1, max(0, reverb / 100)) : 0
        let voiceParameters = AVMutableAudioMixInputParameters(track: vocalTrack)
        let vocalGain = processed ? 0 : vocal / headroom * (1 - wet)
        voiceParameters.setVolume(vocalGain, at: .zero)
        var parameters: [AVAudioMixInputParameters] = [voiceParameters]
        if let backingTrack, !voiceOnly {
            let input = AVMutableAudioMixInputParameters(track: backingTrack)
            input.setVolume(backing / headroom, at: .zero)
            parameters.append(input)
        }
        if let wetTrack {
            let input = AVMutableAudioMixInputParameters(track: wetTrack)
            input.setVolume(vocal / headroom * wet, at: .zero)
            parameters.append(input)
        }
        if let processedTrack {
            let input = AVMutableAudioMixInputParameters(track: processedTrack)
            input.setVolume(processed ? vocal / headroom * (1 - wet) : 0, at: .zero)
            parameters.append(input)
        }
        if let replacement {
            // Crossfade at the cut while keeping the original audible outside the captured coverage.
            let fade = min(0.012, (replacement.end - replacement.start) / 4)
            let entering = CMTimeRange(start: Self.time(replacement.start), duration: Self.time(fade))
            let leaving = CMTimeRange(start: Self.time(replacement.end - fade), duration: Self.time(fade))
            let patchParameters = AVMutableAudioMixInputParameters(track: replacement.track)
            patchParameters.setVolume(0, at: .zero)
            voiceParameters.setVolumeRamp(fromStartVolume: vocalGain, toEndVolume: 0, timeRange: entering)
            voiceParameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: vocalGain, timeRange: leaving)
            patchParameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: vocalGain, timeRange: entering)
            patchParameters.setVolumeRamp(fromStartVolume: vocalGain, toEndVolume: 0, timeRange: leaving)
            parameters.append(patchParameters)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        return mix
    }

    func exportWAV(to destination: URL, levels: TakeMixLevels) async throws {
        let job = Task.detached(priority: .userInitiated) { try writeWAV(to: destination, levels: levels) }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private func writeWAV(to destination: URL, levels: TakeMixLevels) throws {
        let tracks = vocalTracks + (backingTrack.map { [$0] } ?? [])
        try WAVRenderer.write(asset: asset, tracks: tracks, mix: audioMix(levels),
                              to: destination, sampleRate: 48_000, channels: 2, duration: duration)
    }

    private var vocalTracks: [AVCompositionTrack] { [vocalTrack] + (replacement.map { [$0.track] } ?? []) }

    func writeVocalStem(to destination: URL) throws {
        try WAVRenderer.write(asset: asset, tracks: vocalTracks, mix: audioMix(TakeMixLevels(), voiceOnly: true),
                              to: destination, sampleRate: 48_000, channels: 1, duration: duration)
    }

    func writeBackingStem(to destination: URL) throws {
        guard let backingTrack else { throw AppFailure(message: "自动混音需要这次录音使用的伴奏。") }
        try WAVRenderer.write(asset: asset, tracks: [backingTrack], to: destination,
                              sampleRate: 48_000, channels: 2, duration: duration)
    }

    func writeReferenceStems(vocalSource: URL, instrumental: URL, sampleRate: Int32, isolated: Bool) async throws -> Int? {
        guard let reference, let sourceURL = isolated ? reference.isolated : reference.original,
              sourceURL.resolvingSymlinksInPath() != reference.instrumental.resolvingSymlinksInPath() else { return nil }
        let originalAsset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let instrumentalAsset = AVURLAsset(url: reference.instrumental)
        guard let source = try await originalAsset.loadTracks(withMediaType: .audio).first,
              let backing = try await instrumentalAsset.loadTracks(withMediaType: .audio).first else { return nil }
        let originalRange = try await source.load(.timeRange)
        let instrumentalRange = try await backing.load(.timeRange)
        guard abs(originalRange.duration.seconds - instrumentalRange.duration.seconds) < 0.12 else { return nil }

        for (track, range, destination) in [(source, originalRange, vocalSource), (backing, instrumentalRange, instrumental)] {
            try Task.checkCancellation()
            let length = CMTimeMinimum(reference.length, CMTimeSubtract(range.duration, reference.sourceOffset))
            guard length.seconds > 0 else { return nil }
            let composition = AVMutableComposition()
            guard let stem = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
            let start = CMTimeAdd(range.start, reference.sourceOffset)
            try stem.insertTimeRange(CMTimeRange(start: start, duration: length), of: track, at: reference.mixStart)
            try WAVRenderer.write(asset: composition, tracks: [stem], to: destination,
                                  sampleRate: sampleRate, channels: 2, duration: duration)
        }
        return reference.semitones
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }
}
