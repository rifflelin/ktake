import AVFoundation
import Foundation
import SwiftUI

struct PitchGuideNote: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let startSec: Double
    let endSec: Double
    let midi: Float
}

struct PitchGuideTrack: Codable, Equatable, Sendable {
    let notes: [PitchGuideNote]
    let minMidi: Float
    let maxMidi: Float
    let isIsolatedVocal: Bool
}

struct PitchTrailPoint: Equatable, Sendable {
    let timeSec: Double
    let midi: Float
    let isHit: Bool
}

struct LineScoreFeedback: Equatable, Identifiable, Sendable {
    let id: UUID
    let lineIndex: Int
    let score: Int
    let grade: String
    let timestamp: TimeInterval
}

struct SingingScoreSnapshot: Equatable, Sendable {
    var isAnalyzingGuide: Bool = false
    var guideTrack: PitchGuideTrack? = nil
    var liveUserMidi: Float? = nil
    var trail: [PitchTrailPoint] = []
    var noteHitRatios: [Int: Float] = [:]
    var averageScore: Int = 0
    var totalScore: Int = 0
    var scoredLineCount: Int = 0
    var grade: String = ""
    var latestLineFeedback: LineScoreFeedback? = nil

    static func gradeFor(score: Int) -> String {
        switch score {
        case 95...: return "SSS"
        case 90..<95: return "SS"
        case 85..<90: return "S"
        case 75..<85: return "A"
        case 65..<75: return "B"
        default: return "C"
        }
    }

    static func commentFor(grade: String) -> String {
        switch grade {
        case "SSS": return "天籁之音！音准稳如原唱"
        case "SS": return "发挥超棒！音准与节奏俱佳"
        case "S": return "表现亮眼，情绪与音准在线"
        case "A": return "完成不错，副歌段落可以再放开些"
        case "B": return "渐入佳境，多练两遍会更稳"
        default: return "勇敢开唱，跟着音准条再来一遍"
        }
    }

    static func medalColors(for grade: String) -> [Color] {
        switch grade {
        case "SSS", "SS": return [Color(red: 1.0, green: 0.84, blue: 0.32), Color(red: 1.0, green: 0.34, blue: 0.48)]
        case "S": return [StudioTheme.amber, Color(red: 0.96, green: 0.42, blue: 0.36)]
        case "A": return [StudioTheme.accent, StudioTheme.violet]
        default: return [Color(red: 0.45, green: 0.65, blue: 1.0), StudioTheme.violet]
        }
    }
}

/// Zero-allocation realtime monophonic pitch estimator (normalized autocorrelation with parabolic refinement)
/// running inside CaptureBridge's audio telemetry path.
final class LivePitchEstimator: @unchecked Sendable {
    private let ringSize = 2048
    private var ring: [Float]
    private var scratch: [Float]
    private var writePos = 0
    private var filled = 0
    private var sinceLastHop = 0
    private var recentMidi: [Float] = []
    private var lastMidi: Float? = nil

    init() {
        ring = [Float](repeating: 0, count: 2048)
        scratch = [Float](repeating: 0, count: 2048)
        recentMidi.reserveCapacity(4)
    }

    func reset() {
        for i in 0..<ringSize { ring[i] = 0 }
        writePos = 0
        filled = 0
        sinceLastHop = 0
        recentMidi.removeAll(keepingCapacity: true)
        lastMidi = nil
    }

    func push(samples: UnsafePointer<Float>, count: Int, sampleRate: Float, forceAnalyze: Bool) -> Float? {
        guard count > 0, sampleRate >= 8000 else { return lastMidi }
        let take = min(count, ringSize)
        let startIdx = count - take
        for i in 0..<take {
            ring[writePos] = samples[startIdx + i]
            writePos = (writePos + 1) % ringSize
        }
        filled = min(ringSize, filled + take)
        sinceLastHop += count

        let hopSamples = max(512, Int((sampleRate * 0.032).rounded()))
        guard filled >= 1024, (forceAnalyze || sinceLastHop >= hopSamples) else {
            return lastMidi
        }
        sinceLastHop = 0

        let winSize = min(filled, sampleRate >= 40_000 ? 1536 : 1024)
        let start = (writePos - winSize + ringSize) % ringSize
        for i in 0..<winSize {
            scratch[i] = ring[(start + i) % ringSize]
        }

        if let midi = Self.estimateMidi(samples: scratch, count: winSize, sampleRate: Double(sampleRate)) {
            recentMidi.append(midi)
            if recentMidi.count > 3 { recentMidi.removeFirst() }
            if recentMidi.count == 3 {
                let a = recentMidi[0], b = recentMidi[1], c = recentMidi[2]
                lastMidi = max(min(a, b), min(max(a, b), c))
            } else {
                lastMidi = midi
            }
        } else {
            recentMidi.removeAll(keepingCapacity: true)
            lastMidi = nil
        }
        return lastMidi
    }

    static func estimateMidi(samples: [Float], offset: Int = 0, count: Int, sampleRate: Double) -> Float? {
        guard offset >= 0, offset + count <= samples.count, count >= 512, sampleRate >= 8000 else { return nil }
        var mean: Double = 0
        for i in 0..<count { mean += Double(samples[offset + i]) }
        mean /= Double(count)

        var energy: Double = 0
        for i in 0..<count {
            let v = Double(samples[offset + i]) - mean
            energy += v * v
        }
        let rms = sqrt(energy / Double(count))
        guard rms > 0.008 else { return nil }

        // Vocal F0 range: ~75 Hz to ~920 Hz
        let minLag = max(12, Int(floor(sampleRate / 920.0)))
        let maxLag = min(count / 2 - 2, Int(ceil(sampleRate / 75.0)))
        guard maxLag > minLag + 2 else { return nil }

        let stride = sampleRate >= 40_000 ? 2 : 1
        var bestLag = -1
        var bestCorr: Double = 0

        func normalizedCorr(_ lag: Int) -> Double {
            let n = count - lag
            var num: Double = 0
            var e1: Double = 0
            var e2: Double = 0
            var i = 0
            while i < n {
                let a = Double(samples[offset + i]) - mean
                let b = Double(samples[offset + i + lag]) - mean
                num += a * b
                e1 += a * a
                e2 += b * b
                i += stride
            }
            let denom = sqrt(e1 * e2)
            return denom > 1e-12 ? num / denom : 0
        }

        // First-peak YIN-style selection above threshold to prevent octave-down errors
        var prevC = normalizedCorr(minLag)
        var curC = normalizedCorr(minLag + 1)
        var firstStrongLag = -1
        var firstStrongCorr: Double = 0

        for lag in (minLag + 1)..<maxLag {
            let nextC = normalizedCorr(lag + 1)
            if curC > prevC && curC >= nextC {
                if curC > bestCorr {
                    bestCorr = curC
                    bestLag = lag
                }
                if firstStrongLag < 0 && curC >= 0.72 {
                    firstStrongLag = lag
                    firstStrongCorr = curC
                }
            }
            prevC = curC
            curC = nextC
        }

        let chosenLag: Int
        let chosenCorr: Double
        if firstStrongLag > 0 && firstStrongCorr >= bestCorr * 0.88 {
            chosenLag = firstStrongLag
            chosenCorr = firstStrongCorr
        } else {
            chosenLag = bestLag
            chosenCorr = bestCorr
        }
        guard chosenLag > minLag && chosenLag < maxLag && chosenCorr >= 0.52 else { return nil }

        // Parabolic interpolation around chosen lag
        let cPrev = normalizedCorr(chosenLag - 1)
        let cMid = chosenCorr
        let cNext = normalizedCorr(chosenLag + 1)
        let denom = cPrev - 2 * cMid + cNext
        let delta = abs(denom) > 1e-9 ? max(-0.5, min(0.5, 0.5 * (cPrev - cNext) / denom)) : 0
        let refinedLag = Double(chosenLag) + delta
        let freq = sampleRate / refinedLag
        guard freq >= 75 && freq <= 950 else { return nil }
        let midi = Float(69.0 + 12.0 * log2(freq / 440.0))
        return (midi >= 36 && midi <= 88) ? midi : nil
    }
}

/// Extracts discrete melodic pitch-guide bars from a song's isolated vocal stem (preferred)
/// or center-channel vocal-bandpass estimate (fallback), with on-disk JSON caching.
enum PitchGuideExtractor {
    static func decodeMono16k(url: URL, isIsolatedVocal: Bool) -> [Float]? {
        let targetRate: Double = 16_000
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var mono: [Float] = []
        mono.reserveCapacity(Int(targetRate * 210))
        var scratchFloats: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                              totalLengthOut: &totalLength, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                  totalLength >= MemoryLayout<Float>.size else { continue }
            let count = totalLength / MemoryLayout<Float>.size
            if let ptr = dataPointer, lengthAtOffset == totalLength {
                ptr.withMemoryRebound(to: Float.self, capacity: count) { floats in
                    mono.append(contentsOf: UnsafeBufferPointer(start: floats, count: count))
                }
            } else {
                if scratchFloats.count < count {
                    scratchFloats = [Float](repeating: 0, count: count)
                }
                let byteCount = count * MemoryLayout<Float>.size
                let status = scratchFloats.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: raw.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { continue }
                mono.append(contentsOf: scratchFloats.prefix(count))
            }
        }
        guard !mono.isEmpty else { return nil }

        if !isIsolatedVocal {
            // Simple vocal-focused 140Hz HPF + 1.5kHz LPF to isolate lead melody
            var hpPrevX: Float = 0
            var hpPrevY: Float = 0
            let hpAlpha: Float = 0.946
            var lpPrevY: Float = 0
            let lpAlpha: Float = 0.38
            for i in 0..<mono.count {
                let mid = mono[i]
                let hp = hpAlpha * (hpPrevY + mid - hpPrevX)
                hpPrevX = mid
                hpPrevY = hp
                let lp = lpPrevY + lpAlpha * (hp - lpPrevY)
                lpPrevY = lp
                mono[i] = lp
            }
        }
        return mono
    }

    static func extractOrLoad(
        audioURL: URL,
        cacheURL: URL,
        isIsolatedVocal: Bool
    ) -> PitchGuideTrack? {
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode(PitchGuideTrack.self, from: data),
           cached.isIsolatedVocal == isIsolatedVocal,
           !cached.notes.isEmpty {
            return cached
        }

        let targetRate = 16_000
        guard let mono = decodeMono16k(url: audioURL, isIsolatedVocal: isIsolatedVocal),
              !mono.isEmpty else { return nil }

        let hopSec = 0.036
        let hop = max(1, Int((Double(targetRate) * hopSec).rounded()))
        let winSize = 1024
        let totalFrames = max(0, (mono.count - winSize) / hop)
        guard totalFrames > 0 else { return nil }

        var rawPitches = [Float?](repeating: nil, count: totalFrames)
        for i in 0..<totalFrames {
            if let m = LivePitchEstimator.estimateMidi(samples: mono, offset: i * hop, count: winSize, sampleRate: Double(targetRate)),
               m >= 40 && m <= 84 {
                rawPitches[i] = m
            }
        }

        // 3-frame median filter to eliminate isolated octave spikes
        var smooth = [Float?](repeating: nil, count: totalFrames)
        for i in 0..<totalFrames {
            guard let cur = rawPitches[i] else { continue }
            var window: [Float] = [cur]
            if i > 0, let prev = rawPitches[i - 1] { window.append(prev) }
            if i + 1 < totalFrames, let next = rawPitches[i + 1] { window.append(next) }
            if window.count >= 2 {
                window.sort()
                smooth[i] = window[window.count / 2]
            } else {
                smooth[i] = cur
            }
        }

        var notes: [PitchGuideNote] = []
        var runValues: [Float] = []
        var runStart = 0
        var gapFrames = 0

        func flushRun(endFrame: Int) {
            let durationSec = Double(endFrame - runStart) * hopSec
            if runValues.count >= 4 && durationSec >= 0.14 {
                let sorted = runValues.sorted()
                let medMidi = sorted[sorted.count / 2]
                let startSec = Double(runStart) * hopSec
                let endSec = Double(endFrame) * hopSec
                if endSec - startSec > 2.2 {
                    let midSec = (startSec + endSec) * 0.5
                    notes.append(PitchGuideNote(id: notes.count, startSec: startSec, endSec: midSec - 0.03, midi: medMidi))
                    notes.append(PitchGuideNote(id: notes.count, startSec: midSec + 0.03, endSec: endSec, midi: medMidi))
                } else {
                    notes.append(PitchGuideNote(id: notes.count, startSec: startSec, endSec: endSec, midi: medMidi))
                }
            }
            runValues.removeAll(keepingCapacity: true)
            gapFrames = 0
        }

        for i in 0..<totalFrames {
            if let m = smooth[i] {
                if runValues.isEmpty {
                    runStart = i
                    runValues.append(m)
                    gapFrames = 0
                } else {
                    let anchor = runValues[runValues.count / 2]
                    if abs(m - anchor) <= 0.85 && gapFrames <= 1 {
                        runValues.append(m)
                        gapFrames = 0
                    } else {
                        flushRun(endFrame: i - gapFrames)
                        runStart = i
                        runValues.append(m)
                        gapFrames = 0
                    }
                }
            } else if !runValues.isEmpty {
                gapFrames += 1
                if gapFrames > 1 {
                    flushRun(endFrame: i - gapFrames + 1)
                }
            }
        }
        if !runValues.isEmpty {
            flushRun(endFrame: totalFrames - gapFrames)
        }

        guard !notes.isEmpty else { return nil }
        let sortedMidis = notes.map(\.midi).sorted()
        let lowPct = sortedMidis[max(0, Int(Double(sortedMidis.count) * 0.05))]
        let highPct = sortedMidis[min(sortedMidis.count - 1, Int(Double(sortedMidis.count) * 0.95))]
        let center = (lowPct + highPct) * 0.5
        let halfSpan = max(7.5, (highPct - lowPct) * 0.5 + 3.0)
        let track = PitchGuideTrack(
            notes: notes,
            minMidi: center - halfSpan,
            maxMidi: center + halfSpan,
            isIsolatedVocal: isIsolatedVocal
        )

        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(track) {
            try? encoded.write(to: cacheURL, options: .atomic)
        }
        return track
    }

    /// Incremental real-time isolated-vocal pitch-guide builder fed chunk-by-chunk during
    /// live progressive accompaniment separation (~0.8 ms/chunk on 16 kHz mono).
    final class LivePitchGuideBuilder: @unchecked Sendable {
        private let sampleRate: Int
        private let hopSec: Double = 0.036
        private let totalFrames: Int
        private let fallbackTrack: PitchGuideTrack?
        private var rawPitches: [Float?]
        private var coveredFrames: [Bool]
        private var chunksIngested: Int = 0
        private var lastEmitTime: CFAbsoluteTime = 0

        init(durationSec: Double, sampleRate: Int = 44_100, fallbackTrack: PitchGuideTrack? = nil) {
            self.sampleRate = max(8_000, sampleRate)
            self.totalFrames = max(1, Int(ceil(max(0.5, durationSec) / 0.036)))
            self.fallbackTrack = fallbackTrack
            self.rawPitches = [Float?](repeating: nil, count: self.totalFrames)
            self.coveredFrames = [Bool](repeating: false, count: self.totalFrames)
        }

        func ingestVocalChunk(startFrame: Int, vocL: [Float], vocR: [Float], count: Int, forceEmit: Bool = false) -> PitchGuideTrack? {
            let n = min(count, min(vocL.count, vocR.count))
            guard n > 512 else { return nil }
            let targetRate = 16_000
            let ratio = Double(sampleRate) / Double(targetRate)
            let outLen = max(1, Int(Double(n) / ratio))
            var mono16k = [Float](repeating: 0, count: outLen)
            vocL.withUnsafeBufferPointer { lBuf in
                vocR.withUnsafeBufferPointer { rBuf in
                    guard let lPtr = lBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
                    for i in 0..<outLen {
                        let idx = min(n - 1, Int(Double(i) * ratio))
                        mono16k[i] = 0.5 * (lPtr[idx] + rPtr[idx])
                    }
                }
            }

            let hop = max(1, Int((Double(targetRate) * hopSec).rounded()))
            let winSize = 1024
            let localFrames = max(0, (outLen - winSize) / hop)
            guard localFrames > 0 else { return nil }

            let chunkStartSec = Double(startFrame) / Double(sampleRate)
            let globalStart = max(0, Int((chunkStartSec / hopSec).rounded()))
            for li in 0..<localFrames {
                let gi = globalStart + li
                guard gi < totalFrames else { break }
                coveredFrames[gi] = true
                if let m = LivePitchEstimator.estimateMidi(samples: mono16k, offset: li * hop, count: winSize, sampleRate: Double(targetRate)),
                   m >= 40 && m <= 84 {
                    rawPitches[gi] = m
                } else {
                    rawPitches[gi] = nil
                }
            }

            chunksIngested += 1
            let now = CFAbsoluteTimeGetCurrent()
            if !forceEmit && chunksIngested > 3 && (now - lastEmitTime) < 0.25 {
                return nil
            }
            lastEmitTime = now
            return buildTrack()
        }

        func buildTrack() -> PitchGuideTrack? {
            var smooth = [Float?](repeating: nil, count: totalFrames)
            for i in 0..<totalFrames {
                guard let cur = rawPitches[i] else { continue }
                var window: [Float] = [cur]
                if i > 0, let prev = rawPitches[i - 1] { window.append(prev) }
                if i + 1 < totalFrames, let next = rawPitches[i + 1] { window.append(next) }
                if window.count >= 2 {
                    window.sort()
                    smooth[i] = window[window.count / 2]
                } else {
                    smooth[i] = cur
                }
            }

            var notes: [PitchGuideNote] = []
            var runValues: [Float] = []
            var runStart = 0
            var gapFrames = 0

            func flushRun(endFrame: Int) {
                let durationSec = Double(endFrame - runStart) * hopSec
                if runValues.count >= 4 && durationSec >= 0.14 {
                    let sorted = runValues.sorted()
                    let medMidi = sorted[sorted.count / 2]
                    let startSec = Double(runStart) * hopSec
                    let endSec = Double(endFrame) * hopSec
                    if endSec - startSec > 2.2 {
                        let midSec = (startSec + endSec) * 0.5
                        notes.append(PitchGuideNote(id: notes.count, startSec: startSec, endSec: midSec - 0.03, midi: medMidi))
                        notes.append(PitchGuideNote(id: notes.count, startSec: midSec + 0.03, endSec: endSec, midi: medMidi))
                    } else {
                        notes.append(PitchGuideNote(id: notes.count, startSec: startSec, endSec: endSec, midi: medMidi))
                    }
                }
                runValues.removeAll(keepingCapacity: true)
                gapFrames = 0
            }

            for i in 0..<totalFrames {
                if let m = smooth[i] {
                    if runValues.isEmpty {
                        runStart = i
                        runValues.append(m)
                        gapFrames = 0
                    } else {
                        let anchor = runValues[runValues.count / 2]
                        if abs(m - anchor) <= 0.85 && gapFrames <= 1 {
                            runValues.append(m)
                            gapFrames = 0
                        } else {
                            flushRun(endFrame: i - gapFrames)
                            runStart = i
                            runValues.append(m)
                            gapFrames = 0
                        }
                    }
                } else if !runValues.isEmpty {
                    gapFrames += 1
                    if gapFrames > 1 {
                        flushRun(endFrame: i - gapFrames + 1)
                    }
                }
            }
            if !runValues.isEmpty {
                flushRun(endFrame: totalFrames - gapFrames)
            }

            if let fb = fallbackTrack, !fb.notes.isEmpty {
                for fn in fb.notes {
                    let midFrame = max(0, min(totalFrames - 1, Int(((fn.startSec + fn.endSec) * 0.5) / hopSec)))
                    if !coveredFrames[midFrame] {
                        notes.append(fn)
                    }
                }
                notes.sort { $0.startSec < $1.startSec }
                for idx in notes.indices {
                    notes[idx] = PitchGuideNote(id: idx, startSec: notes[idx].startSec, endSec: notes[idx].endSec, midi: notes[idx].midi)
                }
            }

            guard !notes.isEmpty else { return nil }
            let sortedMidis = notes.map(\.midi).sorted()
            let lowPct = sortedMidis[max(0, Int(Double(sortedMidis.count) * 0.05))]
            let highPct = sortedMidis[min(sortedMidis.count - 1, Int(Double(sortedMidis.count) * 0.95))]
            let center = (lowPct + highPct) * 0.5
            let halfSpan = max(7.5, (highPct - lowPct) * 0.5 + 3.0)
            return PitchGuideTrack(
                notes: notes,
                minMidi: center - halfSpan,
                maxMidi: center + halfSpan,
                isIsolatedVocal: true
            )
        }
    }
}

/// Stateful realtime singing accuracy & phrase scoring engine (matches iOS/Android).
@MainActor
final class SingingScoreEngine {
    private(set) var snapshot = SingingScoreSnapshot()

    private struct NoteAccumulator {
        var totalFrames: Int = 0
        var hitScoreSum: Double = 0
        var hitFrames: Int = 0
    }

    private var noteStats: [Int: NoteAccumulator] = [:]
    private var lineScores: [Int: Int] = [:]
    private var lastSongSec: Double = 0
    private var lastLineIndex: Int = -1

    func setAnalyzing(_ analyzing: Bool) {
        snapshot.isAnalyzingGuide = analyzing
    }

    func loadGuide(_ track: PitchGuideTrack?) {
        snapshot.isAnalyzingGuide = false
        snapshot.guideTrack = track
        resetScores()
    }

    /// Hot-swaps an incrementally updated live pitch guide without wiping the user's current scores.
    func updateLiveGuide(_ track: PitchGuideTrack) {
        snapshot.isAnalyzingGuide = false
        snapshot.guideTrack = track
    }

    func resetScores() {
        noteStats.removeAll()
        lineScores.removeAll()
        lastSongSec = 0
        lastLineIndex = -1
        snapshot.liveUserMidi = nil
        snapshot.trail.removeAll()
        snapshot.noteHitRatios.removeAll()
        snapshot.averageScore = 0
        snapshot.totalScore = 0
        snapshot.scoredLineCount = 0
        snapshot.grade = ""
        snapshot.latestLineFeedback = nil
    }

    func resetFrom(timeSec: Double, lyrics: Lyrics, lyricDelaySec: Double) {
        guard let track = snapshot.guideTrack else { return }
        for note in track.notes where note.endSec >= timeSec - 0.1 {
            noteStats.removeValue(forKey: note.id)
            snapshot.noteHitRatios.removeValue(forKey: note.id)
        }
        snapshot.trail.removeAll { $0.timeSec >= timeSec - 0.1 }
        let lineIdx = currentPhraseIndex(at: timeSec, lyrics: lyrics, lyricDelaySec: lyricDelaySec)
        for key in lineScores.keys where key >= lineIdx {
            lineScores.removeValue(forKey: key)
        }
        recomputeTotals()
        lastSongSec = timeSec
        lastLineIndex = lineIdx
    }

    func step(
        songSec: Double,
        sungMidi: Float?,
        isSingingActive: Bool,
        pitchSemitones: Int,
        lyrics: Lyrics,
        lyricDelaySec: Double
    ) -> SingingScoreSnapshot {
        snapshot.liveUserMidi = sungMidi
        guard let track = snapshot.guideTrack, !track.notes.isEmpty else {
            return snapshot
        }

        if !snapshot.trail.isEmpty {
            let cutoff = songSec - 4.5
            snapshot.trail.removeAll { $0.timeSec < cutoff || $0.timeSec > songSec + 0.5 }
        }

        guard isSingingActive else {
            lastSongSec = songSec
            return snapshot
        }

        let activeNote = track.notes.first { note in
            songSec >= note.startSec - 0.16 && songSec <= note.endSec + 0.22
        }

        var isHit = false
        if let midi = sungMidi {
            if let note = activeNote {
                let target = note.midi + Float(pitchSemitones)
                let frameScore = Self.frameAccuracyScore(sungMidi: midi, targetMidi: target)
                isHit = frameScore >= 78.0
                var acc = noteStats[note.id] ?? NoteAccumulator()
                acc.totalFrames += 1
                acc.hitScoreSum += frameScore
                if isHit { acc.hitFrames += 1 }
                noteStats[note.id] = acc

                let expectedFrames = max(3.0, (note.endSec - note.startSec) * 28.0)
                let fill = min(1.0, Float(acc.hitFrames) / Float(expectedFrames * 0.55))
                snapshot.noteHitRatios[note.id] = max(snapshot.noteHitRatios[note.id] ?? 0, fill)
            }
            if let last = snapshot.trail.last, abs(songSec - last.timeSec) < 0.025 {
                // avoid overly dense trail points
            } else {
                snapshot.trail.append(PitchTrailPoint(timeSec: songSec, midi: midi, isHit: isHit))
            }
        } else if let note = activeNote {
            var acc = noteStats[note.id] ?? NoteAccumulator()
            acc.totalFrames += 1
            noteStats[note.id] = acc
        }

        let curLine = currentPhraseIndex(at: songSec, lyrics: lyrics, lyricDelaySec: lyricDelaySec)
        if lastLineIndex >= 0 && curLine > lastLineIndex && songSec >= lastSongSec {
            finalizePhrase(lineIndex: lastLineIndex, lyrics: lyrics, lyricDelaySec: lyricDelaySec, track: track)
        }
        lastLineIndex = curLine
        lastSongSec = songSec

        if let fb = snapshot.latestLineFeedback, Date().timeIntervalSince1970 - fb.timestamp > 1.9 {
            snapshot.latestLineFeedback = nil
        }

        return snapshot
    }

    nonisolated static func frameAccuracyScore(sungMidi: Float, targetMidi: Float) -> Double {
        let rawDiff = Double(abs(sungMidi - targetMidi))
        let diff = min(rawDiff, abs(rawDiff - 12.0))
        if diff <= 0.75 { return 100.0 }
        if diff <= 1.50 { return 100.0 - (diff - 0.75) / 0.75 * 18.0 }
        if diff <= 2.40 { return 82.0 - (diff - 1.50) / 0.90 * 24.0 }
        return max(25.0, 58.0 - (diff - 2.40) * 10.0)
    }

    private func currentPhraseIndex(at songSec: Double, lyrics: Lyrics, lyricDelaySec: Double) -> Int {
        if !lyrics.lines.isEmpty {
            return lyrics.index(at: songSec - lyricDelaySec) ?? -1
        }
        return max(0, Int(floor(songSec / 4.5)))
    }

    private func phraseRange(lineIndex: Int, lyrics: Lyrics, lyricDelaySec: Double) -> (Double, Double) {
        if !lyrics.lines.isEmpty, lineIndex >= 0, lineIndex < lyrics.lines.count {
            let start = max(0, lyrics.lines[lineIndex].time + lyricDelaySec - 0.15)
            let end: Double
            if lineIndex + 1 < lyrics.lines.count {
                end = lyrics.lines[lineIndex + 1].time + lyricDelaySec + 0.1
            } else {
                end = start + 6.0
            }
            return (start, end)
        }
        let start = Double(max(0, lineIndex)) * 4.5
        return (start, start + 4.5)
    }

    private func finalizePhrase(
        lineIndex: Int,
        lyrics: Lyrics,
        lyricDelaySec: Double,
        track: PitchGuideTrack,
        minCoverageRatio: Double = 0.10
    ) {
        let (start, end) = phraseRange(lineIndex: lineIndex, lyrics: lyrics, lyricDelaySec: lyricDelaySec)
        let notesInPhrase = track.notes.filter { $0.endSec >= start && $0.startSec <= end }
        guard !notesInPhrase.isEmpty else { return }

        var weightedSum = 0.0
        var activeWeight = 0.0
        var totalExpectedWeight = 0.0

        for note in notesInPhrase {
            let w = max(0.15, note.endSec - note.startSec)
            totalExpectedWeight += w
            if let acc = noteStats[note.id], acc.hitScoreSum > 0, acc.totalFrames > 0 {
                let sangFrames = max(1, acc.hitFrames)
                let pitchAvg = acc.hitScoreSum / Double(max(1, acc.totalFrames))
                let coverageBoost = min(1.0, Double(sangFrames) / max(1.0, Double(acc.totalFrames) * 0.50))
                let noteScore = min(100.0, pitchAvg * 0.72 + coverageBoost * 100.0 * 0.28)
                weightedSum += noteScore * w
                activeWeight += w
            }
        }

        guard activeWeight > 0, activeWeight >= totalExpectedWeight * minCoverageRatio else { return }
        let rawLineScore = Int((weightedSum / max(activeWeight, totalExpectedWeight * 0.58)).rounded())
        let finalScore = min(100, max(50, rawLineScore))
        lineScores[lineIndex] = finalScore
        recomputeTotals()
        snapshot.latestLineFeedback = LineScoreFeedback(
            id: UUID(),
            lineIndex: lineIndex,
            score: finalScore,
            grade: SingingScoreSnapshot.gradeFor(score: finalScore),
            timestamp: Date().timeIntervalSince1970
        )
    }

    @discardableResult
    func finalizePending(lyrics: Lyrics, lyricDelaySec: Double) -> SingingScoreSnapshot {
        if let track = snapshot.guideTrack {
            if lastLineIndex >= 0 && lineScores[lastLineIndex] == nil {
                finalizePhrase(
                    lineIndex: lastLineIndex,
                    lyrics: lyrics,
                    lyricDelaySec: lyricDelaySec,
                    track: track,
                    minCoverageRatio: 0.04
                )
            }
            if lineScores.isEmpty {
                var weightedSum = 0.0
                var activeWeight = 0.0
                for note in track.notes {
                    if let acc = noteStats[note.id], acc.hitScoreSum > 0, acc.totalFrames > 0 {
                        let w = max(0.15, note.endSec - note.startSec)
                        let pitchAvg = acc.hitScoreSum / Double(max(1, acc.totalFrames))
                        let coverage = min(1.0, Double(max(1, acc.hitFrames)) / max(1.0, Double(acc.totalFrames) * 0.50))
                        let noteScore = min(100.0, pitchAvg * 0.72 + coverage * 100.0 * 0.28)
                        weightedSum += noteScore * w
                        activeWeight += w
                    }
                }
                if activeWeight > 0 {
                    let score = min(100, max(52, Int((weightedSum / activeWeight).rounded())))
                    lineScores[max(0, lastLineIndex)] = score
                    recomputeTotals()
                }
            }
        }
        return snapshot
    }

    func lineScoreSummaries(lyrics: Lyrics, lyricDelaySec: Double) -> [TakeLineScore] {
        guard !lineScores.isEmpty else { return [] }
        return lineScores.keys.sorted().compactMap { idx in
            guard let sc = lineScores[idx] else { return nil }
            let timeSec: Double
            let text: String
            if !lyrics.lines.isEmpty, idx >= 0, idx < lyrics.lines.count {
                timeSec = max(0, lyrics.lines[idx].time + lyricDelaySec)
                text = lyrics.lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                timeSec = Double(max(0, idx)) * 4.5
                text = "第 \(idx + 1) 段"
            }
            return TakeLineScore(
                lineIndex: idx,
                timeSec: timeSec,
                text: text.isEmpty ? "第 \(idx + 1) 句" : text,
                score: sc,
                grade: SingingScoreSnapshot.gradeFor(score: sc)
            )
        }
    }

    nonisolated static func evaluateOffline(
        vocalURL: URL,
        captureSongSec: Double,
        pitchSemitones: Int,
        guide: PitchGuideTrack?,
        lyrics: Lyrics? = nil,
        lyricDelaySec: Double = 0
    ) -> (score: Int, grade: String, lineScores: [TakeLineScore])? {
        let rate = 16_000
        guard let mono = PitchGuideExtractor.decodeMono16k(url: vocalURL, isIsolatedVocal: true),
              mono.count >= 1024 else { return nil }
        return evaluateOfflineFromMono(
            mono16k: mono,
            captureSongSec: captureSongSec,
            pitchSemitones: pitchSemitones,
            guide: guide,
            lyrics: lyrics,
            lyricDelaySec: lyricDelaySec
        )
    }

    nonisolated static func evaluateOfflineFromSamples(
        samples: [Float],
        sampleRate: Double,
        captureSongSec: Double,
        pitchSemitones: Int,
        guide: PitchGuideTrack?,
        lyrics: Lyrics? = nil,
        lyricDelaySec: Double = 0
    ) -> (score: Int, grade: String, lineScores: [TakeLineScore])? {
        guard samples.count >= 1024, sampleRate >= 8000 else { return nil }
        let ratio = sampleRate / 16_000.0
        let outLen = Int(Double(samples.count) / ratio)
        guard outLen >= 1024 else { return nil }
        var mono = [Float](repeating: 0, count: outLen)
        for i in 0..<outLen {
            let idx = min(samples.count - 1, Int(Double(i) * ratio))
            mono[i] = samples[idx]
        }
        return evaluateOfflineFromMono(
            mono16k: mono,
            captureSongSec: captureSongSec,
            pitchSemitones: pitchSemitones,
            guide: guide,
            lyrics: lyrics,
            lyricDelaySec: lyricDelaySec
        )
    }

    nonisolated private static func evaluateOfflineFromMono(
        mono16k mono: [Float],
        captureSongSec: Double,
        pitchSemitones: Int,
        guide: PitchGuideTrack?,
        lyrics: Lyrics? = nil,
        lyricDelaySec: Double = 0
    ) -> (score: Int, grade: String, lineScores: [TakeLineScore])? {
        let rate = 16_000
        let hopSec = 0.036
        let hop = max(1, Int((Double(rate) * hopSec).rounded()))
        let winSize = 1024
        let frames = max(0, (mono.count - winSize) / hop)
        guard frames > 0 else { return nil }

        var voicedMidis: [(songSec: Double, midi: Float)] = []
        voicedMidis.reserveCapacity(frames)
        for i in 0..<frames {
            if let mf = LivePitchEstimator.estimateMidi(samples: mono, offset: i * hop, count: winSize, sampleRate: Double(rate)),
               mf >= 36 && mf <= 88 {
                voicedMidis.append((captureSongSec + Double(i) * hopSec, mf))
            }
        }
        guard voicedMidis.count >= 4 else { return nil }

        if let track = guide, !track.notes.isEmpty {
            var scoreSum = 0.0
            var matched = 0
            var perLineSums: [Int: (sum: Double, count: Int)] = [:]
            let lrcLines = lyrics?.lines ?? []
            for (t, midi) in voicedMidis {
                if let note = track.notes.first(where: { t >= $0.startSec - 0.22 && t <= $0.endSec + 0.26 }) {
                    let s = frameAccuracyScore(sungMidi: midi, targetMidi: note.midi + Float(pitchSemitones))
                    scoreSum += s
                    matched += 1
                    let li: Int
                    if !lrcLines.isEmpty, let found = lyrics?.index(at: t - lyricDelaySec) {
                        li = found
                    } else {
                        li = max(0, Int(floor(t / 4.5)))
                    }
                    var cur = perLineSums[li] ?? (0, 0)
                    cur.sum += s
                    cur.count += 1
                    perLineSums[li] = cur
                }
            }
            if matched >= 3 {
                let avg = Int((scoreSum / Double(matched)).rounded())
                let finalScore = min(100, max(52, avg))
                let summaries: [TakeLineScore] = perLineSums.keys.sorted().compactMap { idx in
                    guard let entry = perLineSums[idx], entry.count >= 2 else { return nil }
                    let sc = min(100, max(50, Int((entry.sum / Double(entry.count)).rounded())))
                    let tSec = (!lrcLines.isEmpty && idx >= 0 && idx < lrcLines.count) ? max(0, lrcLines[idx].time + lyricDelaySec) : Double(idx) * 4.5
                    let txt = (!lrcLines.isEmpty && idx >= 0 && idx < lrcLines.count) ? lrcLines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines) : "第 \(idx + 1) 段"
                    return TakeLineScore(lineIndex: idx, timeSec: tSec, text: txt.isEmpty ? "第 \(idx + 1) 句" : txt, score: sc, grade: SingingScoreSnapshot.gradeFor(score: sc))
                }
                return (finalScore, SingingScoreSnapshot.gradeFor(score: finalScore), summaries)
            }
        }

        // Pure acapella / unaligned fallback: evaluate pitch steadiness & vocal completeness
        var stablePairs = 0
        var totalPairs = 0
        for i in 1..<voicedMidis.count {
            if voicedMidis[i].songSec - voicedMidis[i - 1].songSec <= 0.12 {
                totalPairs += 1
                if abs(voicedMidis[i].midi - voicedMidis[i - 1].midi) <= 1.2 {
                    stablePairs += 1
                }
            }
        }
        let stability = totalPairs > 0 ? Double(stablePairs) / Double(totalPairs) : 0.72
        let finalScore = min(94, max(66, Int((64.0 + stability * 28.0).rounded())))
        return (finalScore, SingingScoreSnapshot.gradeFor(score: finalScore), [])
    }

    private func recomputeTotals() {
        let count = lineScores.count
        snapshot.scoredLineCount = count
        if count == 0 {
            snapshot.totalScore = 0
            snapshot.averageScore = 0
            snapshot.grade = ""
        } else {
            let sum = lineScores.values.reduce(0, +)
            let avg = Int((Double(sum) / Double(count)).rounded())
            snapshot.totalScore = sum
            snapshot.averageScore = avg
            snapshot.grade = SingingScoreSnapshot.gradeFor(score: avg)
        }
    }
}

// MARK: - Desktop SwiftUI Views

struct DesktopPitchGuideStripView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject private var themeStore = AppThemeStore.shared

    private let pastWindow: Double = 1.15
    private let futureWindow: Double = 3.15

    var body: some View {
        let isLight = themeStore.theme == .light
        let shouldAnimate = model.isPlaying || model.isRecording || model.isTestingMic
        let isActive = model.isRecording || model.microphoneEnabled || model.isTestingMic

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { _ in
            let songSec = model.livePlaybackPosition()
            let snapshot = model.singingScore
            let pitchSemitones = model.semitones

            ZStack(alignment: .trailing) {
                Canvas { context, size in
                    drawStrip(context: &context, size: size, songSec: songSec,
                              snapshot: snapshot, pitchSemitones: pitchSemitones, isActive: isActive, isLight: isLight)
                }
                overlayBadges(snapshot: snapshot)
            }
            .frame(height: 54)
            .frame(maxWidth: .infinity)
            .background(isLight ? Color.black.opacity(0.06) : Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.08), lineWidth: 1).allowsHitTesting(false))
            .padding(.horizontal, 20)
        }
    }

    private func drawStrip(
        context: inout GraphicsContext,
        size: CGSize,
        songSec: Double,
        snapshot: SingingScoreSnapshot,
        pitchSemitones: Int,
        isActive: Bool,
        isLight: Bool
    ) {
        let w = size.width
        let h = size.height
        let totalWin = pastWindow + futureWindow
        let playheadX = w * CGFloat(pastWindow / totalWin)
        let topPad: CGFloat = 7
        let usableH = max(12, h - topPad * 2)

        for i in 1...3 {
            let y = topPad + usableH * CGFloat(i) / 4.0
            var line = Path()
            line.move(to: CGPoint(x: 0, y: y))
            line.addLine(to: CGPoint(x: w, y: y))
            context.stroke(line, with: .color(isLight ? .black.opacity(0.07) : .white.opacity(0.06)), lineWidth: 0.7)
        }

        var playhead = Path()
        playhead.move(to: CGPoint(x: playheadX, y: 2))
        playhead.addLine(to: CGPoint(x: playheadX, y: h - 2))
        context.stroke(playhead, with: .color(StudioTheme.accent.opacity(0.48)), lineWidth: 1.3)

        guard let track = snapshot.guideTrack else { return }
        let minMidi = track.minMidi + Float(pitchSemitones)
        let maxMidi = track.maxMidi + Float(pitchSemitones)
        let span = max(8.0, maxMidi - minMidi)

        func yForMidi(_ midi: Float) -> CGFloat {
            let norm = CGFloat((midi - minMidi) / span)
            let clamped = min(1.0, max(0.0, norm))
            return topPad + usableH * (1.0 - clamped)
        }
        func xForTime(_ t: Double) -> CGFloat {
            playheadX + CGFloat((t - songSec) / totalWin) * w
        }

        let minVisible = songSec - pastWindow - 0.5
        let maxVisible = songSec + futureWindow + 0.5
        let barH: CGFloat = 6.5

        for note in track.notes {
            if note.endSec < minVisible { continue }
            if note.startSec > maxVisible { break }
            let x0 = xForTime(note.startSec)
            let x1 = xForTime(note.endSec)
            let barW = max(8, x1 - x0)
            let y = yForMidi(note.midi + Float(pitchSemitones)) - barH * 0.5
            let rect = CGRect(x: x0, y: y, width: barW, height: barH)
            let pill = Path(roundedRect: rect, cornerRadius: barH * 0.5)
            context.fill(pill, with: .color(isLight ? Color.black.opacity(0.16) : Color.white.opacity(0.24)))

            if let hitRatio = snapshot.noteHitRatios[note.id], hitRatio > 0.02 {
                let fillW = barW * CGFloat(min(1.0, hitRatio))
                let hitRect = CGRect(x: x0, y: y, width: max(barH, fillW), height: barH)
                let hitPill = Path(roundedRect: hitRect, cornerRadius: barH * 0.5)
                let grad = Gradient(colors: [StudioTheme.accent, StudioTheme.amber])
                context.fill(
                    hitPill,
                    with: .linearGradient(grad, startPoint: CGPoint(x: x0, y: y), endPoint: CGPoint(x: x0 + barW, y: y))
                )
            }
        }

        for pt in snapshot.trail {
            let x = xForTime(pt.timeSec)
            guard x >= -4 && x <= playheadX + 4 else { continue }
            let y = yForMidi(pt.midi)
            let r: CGFloat = pt.isHit ? 2.8 : 2.0
            let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            context.fill(dot, with: .color(pt.isHit ? StudioTheme.amber : (isLight ? Color.black.opacity(0.45) : Color.white.opacity(0.62))))
        }

        if isActive, let liveMidi = snapshot.liveUserMidi {
            let y = yForMidi(liveMidi)
            let glow = Path(ellipseIn: CGRect(x: playheadX - 8, y: y - 8, width: 16, height: 16))
            context.fill(glow, with: .color(StudioTheme.accent.opacity(0.32)))
            let core = Path(ellipseIn: CGRect(x: playheadX - 4.2, y: y - 4.2, width: 8.4, height: 8.4))
            context.fill(core, with: .color(isLight ? StudioTheme.accent : .white))
        }
    }

    @ViewBuilder
    private func overlayBadges(snapshot: SingingScoreSnapshot) -> some View {
        let isLight = themeStore.theme == .light
        let isEn = AppLocalization.shared.language == .en
        HStack {
            if snapshot.scoredLineCount > 0 {
                let colors = SingingScoreSnapshot.medalColors(for: snapshot.grade)
                HStack(spacing: 5) {
                    Text(snapshot.grade)
                        .font(.system(size: 11, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: Capsule()
                        )
                    Text(isEn ? "\(snapshot.averageScore) pts" : "\(snapshot.averageScore)分")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isLight ? StudioTheme.ink : .white)
                    Text(isEn ? "· \(snapshot.scoredLineCount) lines" : "· \(snapshot.scoredLineCount)句")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(StudioTheme.inset.opacity(0.92), in: Capsule())
                .overlay(Capsule().stroke(isLight ? StudioTheme.separator : Color.white.opacity(0.12), lineWidth: 1).allowsHitTesting(false))
                .padding(.leading, 14)
            }
            Spacer()
            if snapshot.isAnalyzingGuide {
                Text(L("正在提取音准线…"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(isLight ? StudioTheme.inset.opacity(0.92) : Color.black.opacity(0.40), in: Capsule())
                    .padding(.trailing, 14)
            } else if let fb = snapshot.latestLineFeedback {
                HStack(spacing: 4) {
                    Text(fb.grade)
                        .font(.system(size: 12, weight: .black, design: .rounded))
                        .foregroundStyle(fb.score >= 90 ? StudioTheme.amber : StudioTheme.accent)
                    Text("\(fb.score)")
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isLight ? StudioTheme.ink : .white)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(StudioTheme.inset.opacity(0.92), in: Capsule())
                .overlay(Capsule().stroke(StudioTheme.accent.opacity(0.55), lineWidth: 1).allowsHitTesting(false))
                .padding(.trailing, 14)
            }
        }
    }
}

struct TakeRowScoreBadge: View {
    let score: Int
    let grade: String

    var body: some View {
        let colors = SingingScoreSnapshot.medalColors(for: grade)
        HStack(spacing: 4) {
            Text(grade)
                .font(.system(size: grade.count >= 3 ? 9 : 10, weight: .black, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: Capsule()
                )
            Text(L("\(score)分"))
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(colors.first ?? StudioTheme.accent)
        }
        .padding(.leading, 3)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().stroke((colors.first ?? StudioTheme.accent).opacity(0.32), lineWidth: 0.8))
        .fixedSize()
    }
}

struct TakeScoreResultCard: View {
    let take: Take
    var scoreOverride: Int? = nil
    var gradeOverride: String? = nil
    var lineScoresOverride: [TakeLineScore]? = nil
    var onJumpToPhrase: ((TakeLineScore) -> Void)? = nil

    var body: some View {
        let effectiveScore = scoreOverride ?? take.score
        let effectiveGrade = gradeOverride ?? take.grade
        let allLines = lineScoresOverride ?? take.lineScores ?? []
        let weakest = Array(allLines.sorted { $0.score < $1.score }.prefix(4))
        if let score = effectiveScore, let grade = effectiveGrade {
            let colors = SingingScoreSnapshot.medalColors(for: grade)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 52, height: 52)
                        Text(grade)
                            .font(.system(size: grade.count >= 3 ? 16 : 20, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(score)")
                                .font(.system(size: 26, weight: .black, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                            Text(L("分 · 演唱评分"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(StudioTheme.amber)
                        }
                        Text(SingingScoreSnapshot.commentFor(grade: grade))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if !weakest.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(L("薄弱乐句（点击跳转标段补录）"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(weakest) { item in
                            Button {
                                onJumpToPhrase?(item)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(L("\(item.score)分"))
                                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(item.score < 75 ? StudioTheme.live : StudioTheme.amber)
                                        .frame(width: 34, alignment: .leading)
                                    Text(item.text)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white.opacity(0.9))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(L("补录"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(StudioTheme.accent)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
            .background(
                LinearGradient(
                    colors: [(colors.last ?? StudioTheme.accent).opacity(0.20), StudioTheme.inset],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke((colors.first ?? StudioTheme.accent).opacity(0.42), lineWidth: 1)
            )
        }
    }
}
