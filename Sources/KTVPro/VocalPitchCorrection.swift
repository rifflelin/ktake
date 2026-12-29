import Accelerate
import AVFoundation
import Foundation

/// Approximate the range where a lead vocal competes with the accompaniment's center.
struct VocalBalanceBand {
    private let highPass: Float
    private let lowPass: Float
    private var bass: Float = 0
    private var band: Float = 0

    init(sampleRate: Float) {
        highPass = 1 - expf(-2 * .pi * 125 / sampleRate)
        lowPass = 1 - expf(-2 * .pi * 3400 / sampleRate)
    }

    mutating func filter(_ sample: Float) -> Float {
        bass += highPass * (sample - bass)
        band += lowPass * (sample - bass - band)
        return band
    }
}

/// Offline, single-voice pitch correction powered by continuous formant-preserving Signalsmith Stretch.
/// Uses YIN (CMNDF) tracking, valley-snapped island grouping, smooth C¹ pitch envelopes,
/// and correlation-adaptive raised-cosine boundary splicing for zero-click natural vocal tuning.
enum VocalPitchCorrection {
    static let rate = 48_000
    private static let decimation = 6
    private static let hop = 768 // 16 ms @ 48 kHz (high-resolution pitch tracking)
    private static let curveHop = 256 // 5.33 ms @ 48 kHz (smooth pitch contour sampling)
    static let referenceSampleRate = Int32(rate / decimation)

    struct Reference {
        fileprivate let events: [NoteEvent]
        let leadBalanceDB: Float?
        fileprivate let mixLevels: [MixLevel?]
        let dynamicRangeDB: Float?
        let tailDB: Float?
        let lateTailDB: Float?
        let echo: Echo?
        let isIsolated: Bool

        static let mixBlockFrames = VocalPitchCorrection.rate / 5

        struct MixLevel {
            let vocalDB: Float
            let balanceDB: Float
        }

        func mixLevel(at sample: Int64) -> MixLevel? {
            let index = Int(sample / Int64(Self.mixBlockFrames))
            return mixLevels.indices.contains(index) ? mixLevels[index] : nil
        }
    }

    struct Echo {
        let seconds: Float
        let gain: Float
    }

    struct Discrepancy: Identifiable, Sendable, Equatable, Codable {
        let id: Int
        let start: Double
        var end: Double
        let startSample: Int
        var endSample: Int
        let sung: Int
        let target: Int
        let shiftSemitones: Float
        let corrected: Bool
        var enabled: Bool
        /// Optional vibrato-preserving slow-drift contour shifts (sampled per 2 analysis hops ≈ 32 ms).
        /// Backward-compatible with older cached `.automix-*.json` files.
        var contourShifts: [Float]? = nil

        var isMicroTune: Bool { sung == target }
        var canToggle: Bool { abs(shiftSemitones) >= 0.08 }

        var notesLabel: String {
            if sung != target {
                return "\(Self.name(sung)) → \(Self.name(target))"
            }
            let cents = Int((shiftSemitones * 100).rounded())
            let sign = cents >= 0 ? "+" : ""
            return "\(Self.name(sung)) (\(sign)\(cents)¢)"
        }

        private static func name(_ note: Int) -> String {
            let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
            return names[(note % 12 + 12) % 12] + String(note / 12 - 1)
        }
    }

    struct Result: Sendable, Codable {
        var adjustedSpans = 0
        var comparedReference = false
        var discrepancies: [Discrepancy] = []
    }

    struct Island: Sendable {
        let entrySplice: Int
        let exitSplice: Int
        let procStart: Int
        let procEnd: Int
        let spanIDs: [Int]
    }

    private struct Pitch {
        var hz: Float = 0
        var note: Float = 0
    }

    fileprivate struct NoteEvent {
        let frames: Range<Int>
        let center: Float
        let spread: Float
        var note: Int { Int(center.rounded()) }
        var midpoint: Float { Float(frames.lowerBound + frames.upperBound) * 0.5 }
    }

    static func analyzeReference(original: URL, instrumental: URL, semitones: Int, isolated: Bool = false) throws -> Reference? {
        let song = try AVAudioFile(forReading: original, commonFormat: .pcmFormatFloat32, interleaved: false)
        let backing = try AVAudioFile(forReading: instrumental, commonFormat: .pcmFormatFloat32, interleaved: false)
        let channels = song.processingFormat.channelCount
        guard song.length == backing.length, (-6...6).contains(semitones), (1...2).contains(channels),
              song.processingFormat.sampleRate == Double(referenceSampleRate),
              backing.processingFormat.sampleRate == Double(referenceSampleRate), backing.processingFormat.channelCount == channels,
              let buffer = AVAudioPCMBuffer(pcmFormat: song.processingFormat, frameCapacity: 4096) else { return nil }
        let total = Int(song.length)

        func read(_ input: AVAudioFile, from start: Int, count: Int) throws -> [Float] {
            input.framePosition = Int64(start)
            var samples: [Float] = []
            samples.reserveCapacity(count)
            while samples.count < count {
                try Task.checkCancellation()
                try input.read(into: buffer, frameCount: min(buffer.frameCapacity, AVAudioFrameCount(count - samples.count)))
                guard buffer.frameLength > 0, let frames = buffer.floatChannelData?[0] else {
                    throw AppFailure(message: "无法读取完整的原唱参考音频。")
                }
                let length = Int(buffer.frameLength)
                if channels == 2, let right = buffer.floatChannelData?[1] {
                    for i in 0..<length { samples.append((frames[i] + right[i]) * 0.5) }
                } else {
                    samples.append(contentsOf: UnsafeBufferPointer(start: frames, count: length))
                }
            }
            return samples
        }

        let gain: Float
        if isolated {
            gain = 1
        } else {
            let calibration = Int(referenceSampleRate) / 5
            var gains: [Float] = []
            for start in stride(from: 0, to: total - calibration + 1, by: calibration) {
                let source = try read(song, from: start, count: calibration)
                let music = try read(backing, from: start, count: calibration)
                let count = vDSP_Length(calibration)
                var sourcePower: Float = 0, musicPower: Float = 0, dot: Float = 0
                vDSP_svesq(source, 1, &sourcePower, count)
                vDSP_svesq(music, 1, &musicPower, count)
                vDSP_dotpr(source, 1, music, 1, &dot, count)
                guard musicPower / Float(calibration) > 0.00004, dot > 0.89 * sqrtf(sourcePower * musicPower) else { continue }
                let estimated = dot / musicPower
                if (0.8...1.8).contains(estimated) { gains.append(estimated) }
            }
            guard gains.count >= 2 else { return nil }
            gains.sort()
            let estimatedGain = gains[gains.count / 2]
            gain = abs(estimatedGain - 1) <= 0.035 ? 1 : estimatedGain
        }
        let step = hop / decimation // 128 samples @ 8 kHz = 16 ms
        let block = Int(referenceSampleRate) * 8
        let context = step * 4
        var notes: [Float?] = []
        var vocalLevels: [Float?] = []
        var balances: [Float] = []
        var levels: [Float] = []
        notes.reserveCapacity((total + step - 1) / step)
        for start in stride(from: 0, to: total, by: block) {
            let end = min(total, start + block)
            let before = max(0, start - context)
            let after = min(total, end + context)
            let source = try read(song, from: before, count: after - before)
            let music = try read(backing, from: before, count: after - before)
            var residual = source
            var subtract = -gain
            if !isolated {
                vDSP_vsma(music, 1, &subtract, source, 1, &residual, 1, vDSP_Length(residual.count))
            }
            var voiceMeter = VocalBalanceBand(sampleRate: Float(referenceSampleRate))
            var musicMeter = VocalBalanceBand(sampleRate: Float(referenceSampleRate))
            let voiceBand = residual.map { voiceMeter.filter($0) }
            let musicBand = music.map { musicMeter.filter($0) * gain }
            let blockFrames = (end - start + step - 1) / step
            var blockNotes = [Float?](repeating: nil, count: blockFrames)
            var blockLevels = [Float](repeating: -100, count: blockFrames)
            var blockVocalLevels = [Float?](repeating: nil, count: blockFrames)
            var blockBalances = [Float?](repeating: nil, count: blockFrames)
            let baseNoteCount = notes.count
            let threads = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount))
            let chunk = max(1, (blockFrames + threads - 1) / threads)

            residual.withUnsafeBufferPointer { resBuf in
                music.withUnsafeBufferPointer { musBuf in
                    voiceBand.withUnsafeBufferPointer { vbBuf in
                        musicBand.withUnsafeBufferPointer { mbBuf in
                            blockNotes.withUnsafeMutableBufferPointer { notesOut in
                                blockLevels.withUnsafeMutableBufferPointer { levelsOut in
                                    blockVocalLevels.withUnsafeMutableBufferPointer { vLevelsOut in
                                        blockBalances.withUnsafeMutableBufferPointer { balOut in
                                            DispatchQueue.concurrentPerform(iterations: threads) { t in
                                                let fStart = t * chunk
                                                let fEnd = min(blockFrames, fStart + chunk)
                                                guard fStart < fEnd else { return }
                                                var localScratch = Array(repeating: Float(1), count: 124)
                                                for idx in fStart..<fEnd {
                                                    let frame = start + idx * step
                                                    let center = frame - before
                                                    guard center >= 80, center + 80 <= resBuf.count else {
                                                        continue
                                                    }
                                                    var remaining: Float = 0, accompaniment: Float = 0
                                                    vDSP_svesq(resBuf.baseAddress! + center - 80, 1, &remaining, 160)
                                                    vDSP_svesq(musBuf.baseAddress! + center - 80, 1, &accompaniment, 160)
                                                    levelsOut[idx] = 10 * log10f(max(1e-10, remaining / 160))
                                                    let leakageFloor: Float = isolated ? 0 : accompaniment * 0.012
                                                    guard remaining >= max(0.00256, leakageFloor) else { continue }
                                                    let pitch = estimatePitch(resBuf, center: center, minimumLevel: 0.004, scratch: &localScratch)
                                                    guard pitch.hz > 0 else { continue }
                                                    notesOut[idx] = pitch.note + Float(semitones)
                                                    var vocalPower: Float = 0
                                                    vDSP_svesq(vbBuf.baseAddress! + center - 80, 1, &vocalPower, 160)
                                                    if vocalPower > 0.0016 {
                                                        vLevelsOut[idx] = 10 * log10f(vocalPower / (160 * gain * gain))
                                                        if (baseNoteCount + idx + 1).isMultiple(of: 3) {
                                                            var backingPower: Float = 0
                                                            vDSP_svesq(mbBuf.baseAddress! + center - 80, 1, &backingPower, 160)
                                                            if backingPower > 0.0016 {
                                                                let db = 10 * log10f(vocalPower / backingPower)
                                                                if (-18...16).contains(db) { balOut[idx] = db }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            try Task.checkCancellation()
            notes.append(contentsOf: blockNotes)
            levels.append(contentsOf: blockLevels)
            vocalLevels.append(contentsOf: blockVocalLevels)
            for b in blockBalances { if let db = b { balances.append(db) } }
        }
        let smoothedNotes = smoothPitchTrack(notes)
        let events = referenceEvents(smoothedNotes)
        guard !events.isEmpty else { return nil }
        let referenceLevels = vocalLevels.compactMap { $0 }.sorted()
        if !referenceLevels.isEmpty {
            let floor = referenceLevels[referenceLevels.count * 4 / 5] - 15
            vocalLevels = vocalLevels.map { value in value.flatMap { $0 >= floor ? $0 : nil } }
        }
        balances.sort()
        let balance = balances.count >= 20 ? balances[balances.count / 2] : nil
        let voicedLevels = events.flatMap { event -> [Float] in
            let trim = event.frames.count / 5
            let lo = min(levels.count, event.frames.lowerBound + trim)
            let hi = min(levels.count, max(lo, event.frames.upperBound - trim))
            return Array(levels[lo..<hi])
        }.sorted()
        let range = voicedLevels.count >= 30 ?
            voicedLevels[voicedLevels.count * 9 / 10] - voicedLevels[voicedLevels.count * 3 / 10] : nil
        let tail = isolated ? estimateTail(events: events, levels: levels) : nil
        let echo = isolated ? try estimateEcho(levels: levels) { start, count in
            try read(song, from: start, count: count)
        } : nil
        let mixLevels = try measureMixLevels(song: song, backing: backing, gain: gain, isolated: isolated,
                                             vocalLevels: vocalLevels)
        return Reference(events: events, leadBalanceDB: balance, mixLevels: mixLevels,
                         dynamicRangeDB: range, tailDB: tail?.early, lateTailDB: tail?.late, echo: echo, isIsolated: isolated)
    }

    private static func measureMixLevels(song: AVAudioFile, backing: AVAudioFile, gain: Float, isolated: Bool,
                                         vocalLevels: [Float?]) throws -> [Reference.MixLevel?] {
        let frames = AVAudioFrameCount(referenceSampleRate / 5)
        guard let voice = AVAudioPCMBuffer(pcmFormat: song.processingFormat, frameCapacity: frames),
              let music = AVAudioPCMBuffer(pcmFormat: backing.processingFormat, frameCapacity: frames) else {
            throw AppFailure(message: "无法准备原唱分轨的音量缓冲区。")
        }
        let channels = Int(voice.format.channelCount)
        var vocalMeter = Array(repeating: VocalBalanceBand(sampleRate: Float(referenceSampleRate)), count: channels)
        var musicMeter = vocalMeter
        let scale = isolated ? 0 : gain
        var result: [Reference.MixLevel?] = []
        song.framePosition = 0
        backing.framePosition = 0
        while song.framePosition < song.length {
            try Task.checkCancellation()
            try song.read(into: voice)
            try backing.read(into: music)
            guard voice.frameLength > 0, voice.frameLength == music.frameLength else {
                throw AppFailure(message: "原唱与伴奏分轨的音量分析窗口不一致。")
            }
            var vocalPower: Float = 0, musicPower: Float = 0
            let count = Int(voice.frameLength)
            for channel in 0..<channels {
                let vocal = voice.floatChannelData![channel]
                let backing = music.floatChannelData![channel]
                for i in 0..<count {
                    let lead = vocalMeter[channel].filter(vocal[i] - backing[i] * scale)
                    let instrumental = musicMeter[channel].filter(backing[i] * gain)
                    vocalPower += lead * lead
                    musicPower += instrumental * instrumental
                }
            }
            let first = min(vocalLevels.count, (result.count * Reference.mixBlockFrames) / hop)
            let last = min(vocalLevels.count, ((result.count + 1) * Reference.mixBlockFrames) / hop)
            let supported = vocalLevels[first..<last].compactMap { $0 }.count
            let minimum = Float(count * channels) * 0.000005
            if supported >= 4, musicPower > minimum, vocalPower > minimum {
                let vocalDB = 10 * log10f(vocalPower / Float(count * channels))
                let balanceDB = 10 * log10f(vocalPower / musicPower)
                result.append((-18...16).contains(balanceDB) ? Reference.MixLevel(vocalDB: vocalDB, balanceDB: balanceDB) : nil)
            } else {
                result.append(nil)
            }
        }
        return result
    }

    private static func estimateTail(events: [NoteEvent], levels: [Float]) -> (early: Float, late: Float)? {
        var tails: [Float] = [], lateTails: [Float] = []
        func median(_ window: Range<Int>) -> Float {
            let values = levels[window].sorted()
            return values[values.count / 2]
        }
        for (index, event) in events.enumerated() {
            let end = event.frames.upperBound
            guard event.frames.count >= 10, end + 24 <= levels.count else { continue }
            if index + 1 < events.count, events[index + 1].frames.lowerBound < end + 24 { continue }
            let lead = median(max(event.frames.lowerBound, end - 14)..<(end - 2))
            guard lead > -45 else { continue }
            let early = median((end + 2)..<(end + 10)) - lead
            let late = median((end + 12)..<(end + 24)) - lead
            if early <= -34, late <= -34 {
                tails.append(-34)
                lateTails.append(-45)
            } else if (-37 ... -8).contains(early), early - late >= 4 {
                tails.append(early)
                lateTails.append(max(-60, late))
            }
        }
        guard tails.count >= 4 else { return nil }
        tails.sort()
        lateTails.sort()
        return (tails[tails.count / 2], lateTails[lateTails.count / 2])
    }

    private static func estimateEcho(levels: [Float], read: (Int, Int) throws -> [Float]) throws -> Echo? {
        guard levels.count > 90 else { return nil }
        func median(_ window: Range<Int>) -> Float {
            let values = levels[window].sorted()
            return values[values.count / 2]
        }
        var endings: [Int] = []
        for i in 40..<(levels.count - 40) {
            let lead = median((i - 11)..<(i - 2))
            guard lead > -32, levels[i - 2] > lead - 5, levels[i] < lead - 5 else { continue }
            let early = median((i + 2)..<(i + 10))
            let late = median((i + 12)..<(i + 24))
            guard (8...28).contains(lead - early), early - late >= 4,
                  endings.last.map({ i - $0 >= 28 }) ?? true else { continue }
            endings.append(i)
        }
        guard endings.count >= 5 else { return nil }
        let selected = Array(stride(from: 0, to: endings.count, by: max(1, (endings.count + 31) / 32)))
        let sampleRate = Int(referenceSampleRate)
        let minimum = sampleRate * 60 / 1000
        let maximum = sampleRate * 600 / 1000
        let width = sampleRate * 60 / 1000
        let candidateLags = Array(stride(from: minimum, through: maximum, by: 2))
        var curves: [[Float]] = [], amplitudes: [[Float]] = []
        for index in selected {
            try Task.checkCancellation()
            let center = endings[index] * (hop / decimation) + sampleRate * 25 / 1000
            var samples = try read(center - maximum - 1, maximum + width + 1)
            for i in (1..<samples.count).reversed() { samples[i] -= 0.94 * samples[i - 1] }
            let measures = samples.withUnsafeBufferPointer { buffer -> ([Float], [Float]) in
                let base = buffer.baseAddress!
                let target = base + maximum + 1
                var targetPower: Float = 0
                vDSP_svesq(target, 1, &targetPower, vDSP_Length(width))
                var prefix = [Float](repeating: 0, count: samples.count + 1)
                for i in samples.indices { prefix[i + 1] = prefix[i] + samples[i] * samples[i] }
                var curve: [Float] = [], gains: [Float] = []
                for lag in candidateLags {
                    let start = maximum + 1 - lag
                    let power = max(1e-10, prefix[start + width] - prefix[start])
                    var dot: Float = 0
                    vDSP_dotpr(base + start, 1, target, 1, &dot, vDSP_Length(width))
                    curve.append(abs(dot) / sqrtf(max(1e-12, power * targetPower)))
                    gains.append(abs(dot) / power)
                }
                return (curve, gains)
            }
            curves.append(measures.0)
            amplitudes.append(measures.1)
        }
        let scores = candidateLags.indices.map { index -> Float in
            let values = curves.map { $0[index] }.sorted()
            return values[min(values.count - 1, Int(Float(values.count - 1) * 0.65 + 0.5))]
        }
        guard let winner = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return nil }
        let nearby = candidateLags.indices.filter { abs(candidateLags[$0] - candidateLags[winner]) >= sampleRate * 15 / 1000 }
        let rival = nearby.map { scores[$0] }.max() ?? 0
        let score = scores[winner]
        let clearPeak = score - rival >= 0.065
        let coherentCopy = score >= 0.92 && 1 - score * score <= 0.75 * (1 - rival * rival)
        guard score >= 0.34, clearPeak || coherentCopy else { return nil }
        let gains = curves.indices.compactMap { curves[$0][winner] >= 0.32 ? amplitudes[$0][winner] : nil }.sorted()
        guard gains.count >= max(3, (curves.count + 2) / 3) else { return nil }
        return Echo(seconds: Float(candidateLags[winner]) / Float(sampleRate),
                    gain: min(0.27, max(0.055, gains[gains.count / 2])))
    }

    /// Analyze full cleaned vocal in one continuous pass (eliminating all 6s chunk boundary clicks),
    /// synthesize active corrections via continuous formant-preserving Signalsmith Stretch, and write output.
    static func render(from source: URL, to destination: URL, noiseDB: Float, reference: Reference?, applyPitch: Bool,
                       skipFrames: Int = 0, musicalScale: AutomaticMixDSP.MusicalScale? = nil) throws -> (result: Result, cleaned: [Float], tuned: [Float]) {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        let total = Int(input.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let samples = buffer.floatChannelData?[0] else {
            throw AppFailure(message: "无法准备修音缓冲区。")
        }

        var original: [Float] = []
        original.reserveCapacity(total)
        input.framePosition = 0
        while original.count < total {
            try Task.checkCancellation()
            let count = min(buffer.frameCapacity, AVAudioFrameCount(total - original.count))
            try input.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { throw AppFailure(message: "无法完整读取待修音的人声。") }
            original.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        }

        let minimumLevel = powf(10, max(-58, noiseDB + 8) / 20)
        var result = try analyzeVocal(original, minimumLevel: minimumLevel, reference: reference,
                                      applyPitch: applyPitch, skipFrames: skipFrames, musicalScale: musicalScale)
        let enabledIDs = Set(result.discrepancies.filter(\.enabled).map(\.id))
        let tuned: [Float]
        if applyPitch && !enabledIDs.isEmpty {
            tuned = applyCorrections(cleaned: original, discrepancies: result.discrepancies, enabledIDs: enabledIDs)
            result.adjustedSpans = enabledIDs.count
        } else {
            tuned = original
            result.adjustedSpans = 0
        }

        try tuned.withUnsafeBufferPointer { frames in
            for first in stride(from: 0, to: tuned.count, by: Int(buffer.frameCapacity)) {
                try Task.checkCancellation()
                let count = min(Int(buffer.frameCapacity), tuned.count - first)
                buffer.frameLength = AVAudioFrameCount(count)
                samples.update(from: frames.baseAddress! + first, count: count)
                try output.write(from: buffer)
            }
        }
        return (result, original, tuned)
    }

    /// Analyze entire cleaned vocal track continuously with anti-aliased YIN + Viterbi continuity smoothing + reference/scale alignment.
    static func analyzeVocal(_ original: [Float], minimumLevel: Float, reference: Reference?,
                             applyPitch: Bool, skipFrames: Int = 0,
                             musicalScale: AutomaticMixDSP.MusicalScale? = nil) throws -> Result {
        guard original.count > hop * 8 else { return Result() }
        // Anti-aliased 48 kHz -> 8 kHz decimation (2nd-order LPF @ 3.1 kHz eliminates sibilant aliasing into YIN)
        let downCount = original.count / decimation
        var downsampled = [Float](repeating: 0, count: downCount)
        var aaLowPass = AutomaticMixDSP.Filter.lowPass(3100)
        var acc: Float = 0
        var sub = 0
        var outIdx = 0
        let invDecim: Float = 1.0 / Float(decimation)
        for i in 0..<(downCount * decimation) {
            acc += aaLowPass.process(original[i])
            sub += 1
            if sub == decimation {
                downsampled[outIdx] = acc * invDecim
                outIdx += 1
                acc = 0
                sub = 0
            }
        }

        let frameCount = (original.count + hop - 1) / hop
        var rawNotes = [Float?](repeating: nil, count: frameCount)
        let threads = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount))
        let chunk = max(1, (frameCount + threads - 1) / threads)
        downsampled.withUnsafeBufferPointer { samples in
            rawNotes.withUnsafeMutableBufferPointer { outBuf in
                guard let outBase = outBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: threads) { t in
                    let fStart = t * chunk
                    let fEnd = min(frameCount, fStart + chunk)
                    guard fStart < fEnd else { return }
                    var difference = Array(repeating: Float(1), count: 124)
                    for f in fStart..<fEnd {
                        let center = (f * hop) / decimation
                        let p = estimatePitch(samples, center: center, minimumLevel: minimumLevel, scratch: &difference)
                        if p.hz > 0 { outBase[f] = p.note }
                    }
                }
            }
        }
        try Task.checkCancellation()

        let smoothed = smoothPitchTrack(rawNotes)
        var voiced: [NoteEvent] = []
        var first = 0
        while first < smoothed.count {
            try Task.checkCancellation()
            guard let initial = smoothed[first] else { first += 1; continue }
            var values = [initial]
            var end = first + 1
            var prev = initial
            while end < smoothed.count {
                if let cur = smoothed[end], abs(cur - prev) <= 0.46, abs(cur - initial) <= 0.78 {
                    values.append(cur)
                    prev = cur
                    end += 1
                } else if smoothed[end] == nil, end + 1 < smoothed.count,
                          let next = smoothed[end + 1], abs(next - prev) <= 0.42, abs(next - initial) <= 0.75 {
                    values.append(next)
                    prev = next
                    end += 2
                } else {
                    break
                }
            }
            if end - first >= 7 { // >= 112 ms sustained note
                voiced.append(event(frames: first..<end, values: values))
            }
            first = end
        }

        let referenceNotes = reference?.events ?? []
        let guides = voiced.map { singer -> Match? in
            guard let candidate = bestMatch(singer, lag: 0, candidates: referenceNotes),
                  candidate.note == singer.note, candidate.coverage >= 0.66,
                  abs(candidate.lag) <= 8 else { return nil }
            return candidate
        }

        var result = Result()
        var pending: [Discrepancy] = []
        var nextID = 0

        for (index, singer) in voiced.enumerated() {
            try Task.checkCancellation()
            guard singer.spread <= 0.54 else { continue }
            let startSample = max(0, singer.frames.lowerBound * hop)
            let endSample = min(original.count, singer.frames.upperBound * hop)
            guard endSample - startSample >= Int(Double(rate) * 0.10) else { continue }

            let prior = guides[..<index].compactMap { $0 }.last.flatMap {
                singer.midpoint - $0.singerMidpoint <= 125 ? $0 : nil
            }
            let next = guides[(index + 1)...].compactMap { $0 }.first.flatMap {
                $0.singerMidpoint - singer.midpoint <= 125 ? $0 : nil
            }
            let lag = prior.flatMap { before in
                next.flatMap { after in
                    abs(before.lag - after.lag) <= 6 ? Int(((before.lag + after.lag) * 0.5).rounded()) : nil
                }
            }
            let match = bestMatch(singer, lag: lag ?? 0, candidates: referenceNotes)
            if match != nil { result.comparedReference = true }

            var shift: Float = 0
            var candidateShift: Float = 0
            var targetNote = singer.note
            var targetPitchCenter = Float(singer.note)
            var contourPull: Float = 0.85
            var isSuspect = false
            var autoApply = false

            if let match, match.note != singer.note {
                let distance = match.center - singer.center
                if singer.frames.count >= 7, match.coverage >= 0.62, abs(distance) >= 0.50 {
                    isSuspect = true
                    targetNote = match.note
                    targetPitchCenter = match.center
                    if abs(distance) <= 2.6 {
                        candidateShift = max(-2.2, min(2.2, distance * 0.90))
                    }
                }
                let closeInTime = abs(match.lag - Float(lag ?? 0)) <= 6
                let clearTiming = reference?.isIsolated == true && match.coverage >= 0.72 && closeInTime
                let guided = lag != nil && match.coverage >= 0.66
                let limit: Float = guided ? 2.30 : 1.60
                if isSuspect, (clearTiming || guided), match.margin >= 0.16,
                   singer.spread <= 0.46, match.spread <= 0.40, abs(distance) <= limit {
                    shift = max(-1.95, min(1.95, distance * 0.90))
                    candidateShift = shift
                    contourPull = 0.90
                    autoApply = applyPitch && abs(shift) >= 0.08
                }
            } else if let match {
                let nominalDistance = Float(singer.note) - singer.center
                let distance = 0.30 * (match.center - singer.center) + 0.70 * nominalDistance
                targetPitchCenter = singer.center + distance
                if singer.frames.count >= 8, singer.spread <= 0.42, match.coverage >= 0.64,
                   match.spread <= 0.38, abs(distance) >= 0.15, abs(nominalDistance) >= 0.13,
                   distance * nominalDistance > 0 {
                    shift = max(-0.46, min(0.46, distance * 0.74))
                    candidateShift = shift
                    contourPull = 0.74
                    autoApply = applyPitch && abs(shift) >= 0.12
                }
            } else if reference == nil, let scale = musicalScale, scale.confidence >= 0.52,
                      singer.frames.count >= 8, singer.spread <= 0.44 {
                // Reference-free musical scale snapping using backing-track Chroma key detection
                let scaleTarget = scale.nearestNote(to: singer.center)
                let distance = Float(scaleTarget) - singer.center
                if abs(distance) >= 0.16 && abs(distance) <= 1.35 {
                    targetNote = scaleTarget
                    targetPitchCenter = Float(scaleTarget)
                    isSuspect = abs(distance) >= 0.45
                    shift = max(-1.15, min(1.15, distance * 0.78))
                    candidateShift = shift
                    contourPull = 0.78
                    autoApply = applyPitch && abs(shift) >= 0.12
                }
            } else if reference == nil, singer.frames.count >= 12, singer.spread <= 0.32,
                      abs(Float(singer.note) - singer.center) >= 0.24 {
                let nominalDistance = Float(singer.note) - singer.center
                targetPitchCenter = Float(singer.note)
                shift = max(-0.48, min(0.48, nominalDistance * 0.62))
                candidateShift = shift
                contourPull = 0.62
                autoApply = applyPitch && abs(shift) >= 0.12
            }

            // Build vibrato-preserving slow-drift contour shifts for sustained notes (>= 180 ms):
            // wide Gaussian (sigma = 8 frames ≈ 128 ms) extracts pitch center while leaving 5-7 Hz vibrato 100% untouched.
            var contourShifts: [Float]? = nil
            if (isSuspect || autoApply), singer.frames.count >= 11 {
                let lo = singer.frames.lowerBound
                let hi = min(smoothed.count, singer.frames.upperBound)
                let spanFrames = hi - lo
                if spanFrames >= 11 {
                    var filled = [Float](repeating: singer.center, count: spanFrames)
                    var lastGood = singer.center
                    for k in 0..<spanFrames {
                        if let v = smoothed[lo + k] { lastGood = v }
                        filled[k] = lastGood
                    }
                    let sigma: Float = 8.0
                    let rad = 16
                    var trend = [Float](repeating: singer.center, count: spanFrames)
                    for k in 0..<spanFrames {
                        var wSum: Float = 0, vSum: Float = 0
                        for d in -rad...rad {
                            let idx = min(spanFrames - 1, max(0, k + d))
                            let w = expf(-Float(d * d) / (2.0 * sigma * sigma))
                            wSum += w
                            vSum += filled[idx] * w
                        }
                        trend[k] = vSum / max(1e-6, wSum)
                    }
                    // Downsample contour by 2 (~32 ms steps) for compact serialization
                    var compact: [Float] = []
                    compact.reserveCapacity((spanFrames + 1) / 2)
                    let maxMag = max(abs(autoApply ? shift : candidateShift) + 0.35, 0.55)
                    for k in stride(from: 0, to: spanFrames, by: 2) {
                        let rawDelta = (targetPitchCenter - trend[k]) * contourPull
                        compact.append(max(-min(2.2, maxMag), min(min(2.2, maxMag), rawDelta)))
                    }
                    contourShifts = compact
                }
            }

            // Record every auto-corrected span (so user can inspect & cancel ANY pitch edit in real time!)
            // plus any un-corrected suspect off-pitch span (for manual review/enabling).
            let shouldExpose = isSuspect || autoApply
            if shouldExpose {
                let displayStart = max(0, Double(startSample - skipFrames) / Double(rate))
                let displayEnd = max(displayStart + 0.05, Double(endSample - skipFrames) / Double(rate))
                let effectiveShift = autoApply ? shift : candidateShift
                if let last = pending.last,
                   last.sung == singer.note,
                   last.target == targetNote,
                   last.corrected == autoApply,
                   Double(startSample - last.endSample) / Double(rate) <= 0.09 {
                    pending[pending.count - 1].end = displayEnd
                    pending[pending.count - 1].endSample = endSample
                    if let cNew = contourShifts {
                        if var cOld = pending[pending.count - 1].contourShifts {
                            cOld.append(contentsOf: cNew)
                            pending[pending.count - 1].contourShifts = cOld
                        } else {
                            pending[pending.count - 1].contourShifts = cNew
                        }
                    }
                } else {
                    pending.append(Discrepancy(
                        id: nextID,
                        start: displayStart,
                        end: displayEnd,
                        startSample: startSample,
                        endSample: endSample,
                        sung: singer.note,
                        target: targetNote,
                        shiftSemitones: effectiveShift,
                        corrected: autoApply,
                        enabled: autoApply,
                        contourShifts: contourShifts
                    ))
                    nextID += 1
                }
            }
        }

        result.discrepancies = pending
        result.adjustedSpans = pending.filter(\.enabled).count
        return result
    }

    /// Build valley-snapped continuous processing islands directly from compact PCM16 cleaned audio.
    static func buildIslands16(cleaned16: [Int16], discrepancies: [Discrepancy], enabledIDs: Set<Int>, sampleRate: Int = rate) -> [Island] {
        let active = discrepancies
            .filter { enabledIDs.contains($0.id) && abs($0.shiftSemitones) >= 0.06 }
            .sorted { $0.startSample < $1.startSample }
        guard !active.isEmpty, !cleaned16.isEmpty else { return [] }

        let n = cleaned16.count
        let sr = Double(sampleRate)
        let rmsBlock = max(1, Int((sr * 0.010).rounded()))
        let rmsCount = (n + rmsBlock - 1) / rmsBlock
        var env = [Float](repeating: 0, count: rmsCount)
        var peakEnv: Float = 1e-6
        let invScale: Float = 1.0 / 32767.0
        cleaned16.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for b in 0..<rmsCount {
                let s = b * rmsBlock
                let len = min(rmsBlock, n - s)
                var sq: Float = 0
                for i in 0..<len {
                    let v = Float(base[s + i]) * invScale
                    sq += v * v
                }
                let r = sqrtf(sq / Float(max(1, len)))
                env[b] = r
                if r > peakEnv { peakEnv = r }
            }
        }
        return mergeIslands(env: env, peakEnv: peakEnv, totalSamples: n, rmsBlock: rmsBlock, active: active, sr: sr)
    }

    /// Group enabled spans into valley-snapped continuous processing islands.
    static func buildIslands(cleaned: [Float], discrepancies: [Discrepancy], enabledIDs: Set<Int>, sampleRate: Int = rate) -> [Island] {
        let active = discrepancies
            .filter { enabledIDs.contains($0.id) && abs($0.shiftSemitones) >= 0.06 }
            .sorted { $0.startSample < $1.startSample }
        guard !active.isEmpty, !cleaned.isEmpty else { return [] }

        let n = cleaned.count
        let sr = Double(sampleRate)
        let rmsBlock = max(1, Int((sr * 0.010).rounded())) // 10 ms RMS grid
        let rmsCount = (n + rmsBlock - 1) / rmsBlock
        var env = [Float](repeating: 0, count: rmsCount)
        var peakEnv: Float = 1e-6
        cleaned.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for b in 0..<rmsCount {
                let s = b * rmsBlock
                let len = min(rmsBlock, n - s)
                var sq: Float = 0
                vDSP_svesq(base + s, 1, &sq, vDSP_Length(len))
                let r = sqrtf(sq / Float(max(1, len)))
                env[b] = r
                if r > peakEnv { peakEnv = r }
            }
        }
        return mergeIslands(env: env, peakEnv: peakEnv, totalSamples: n, rmsBlock: rmsBlock, active: active, sr: sr)
    }

    private static func mergeIslands(
        env: [Float],
        peakEnv: Float,
        totalSamples n: Int,
        rmsBlock: Int,
        active: [Discrepancy],
        sr: Double
    ) -> [Island] {
        let rmsCount = env.count
        let quietThresh = max(0.002, peakEnv * 0.045)

        func findEntryValley(before sample: Int) -> Int {
            let minS = max(0, sample - Int(sr * 0.24))
            let maxS = max(0, sample - Int(sr * 0.025))
            guard maxS > minS else { return max(0, sample) }
            let loB = min(rmsCount - 1, minS / rmsBlock)
            let hiB = min(rmsCount - 1, maxS / rmsBlock)
            // Prefer the closest quiet/breath valley to avoid processing long silence
            var bestB = hiB
            var bestRms = Float.infinity
            for b in stride(from: hiB, through: loB, by: -1) {
                if env[b] <= quietThresh {
                    return min(n, b * rmsBlock + rmsBlock / 2)
                }
                if env[b] < bestRms {
                    bestRms = env[b]
                    bestB = b
                }
            }
            return min(n, max(0, bestB * rmsBlock + rmsBlock / 2))
        }

        func findExitValley(after sample: Int) -> Int {
            let minS = min(n, sample + Int(sr * 0.025))
            let maxS = min(n, sample + Int(sr * 0.34))
            guard maxS > minS else { return min(n, sample) }
            let loB = min(rmsCount - 1, minS / rmsBlock)
            let hiB = min(rmsCount - 1, maxS / rmsBlock)
            var bestB = loB
            var bestRms = Float.infinity
            for b in loB...hiB {
                if env[b] <= quietThresh {
                    return min(n, b * rmsBlock + rmsBlock / 2)
                }
                if env[b] < bestRms {
                    bestRms = env[b]
                    bestB = b
                }
            }
            return min(n, bestB * rmsBlock + rmsBlock / 2)
        }

        let mergeGap = Int(sr * 0.16)
        let padSamples = Int(sr * 0.22)
        var islands: [Island] = []
        var curEntry = findEntryValley(before: active[0].startSample)
        var curExit = findExitValley(after: active[0].endSample)
        var curIDs = [active[0].id]

        for span in active.dropFirst() {
            let nextEntry = findEntryValley(before: span.startSample)
            let nextExit = findExitValley(after: span.endSample)
            if nextEntry <= curExit + mergeGap {
                curExit = max(curExit, nextExit)
                curIDs.append(span.id)
            } else {
                islands.append(Island(
                    entrySplice: curEntry,
                    exitSplice: curExit,
                    procStart: max(0, curEntry - padSamples),
                    procEnd: min(n, curExit + padSamples),
                    spanIDs: curIDs
                ))
                curEntry = nextEntry
                curExit = nextExit
                curIDs = [span.id]
            }
        }
        islands.append(Island(
            entrySplice: curEntry,
            exitSplice: curExit,
            procStart: max(0, curEntry - padSamples),
            procEnd: min(n, curExit + padSamples),
            spanIDs: curIDs
        ))
        return islands
    }

    /// Synthesize one island directly from compact PCM16 cleaned audio (unpacking only the island slice).
    static func synthesizeIsland16(cleaned16: [Int16], island: Island, spansByID: [Int: Discrepancy], sampleRate: Int = rate) -> [Float] {
        let s = max(0, min(cleaned16.count, island.procStart))
        let e = max(s, min(cleaned16.count, island.procEnd))
        let len = e - s
        guard len > 0 else { return [] }
        var slice = [Float](repeating: 0, count: len)
        var scale: Float = 1.0 / 32767.0
        cleaned16.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            vDSP_vflt16(base + s, 1, &slice, 1, vDSP_Length(len))
        }
        vDSP_vsmul(slice, 1, &scale, &slice, 1, vDSP_Length(len))
        return synthesizeIslandSlice(slice: slice, island: island, spansByID: spansByID, sampleRate: sampleRate)
    }

    /// Synthesize one continuous, formant-preserving island `[island.procStart ..< island.procEnd)`
    /// using Signalsmith Stretch with a smooth C¹ pitch contour.
    static func synthesizeIsland(cleaned: [Float], island: Island, spansByID: [Int: Discrepancy], sampleRate: Int = rate) -> [Float] {
        let procLen = island.procEnd - island.procStart
        guard procLen > 128 else {
            return Array(cleaned[island.procStart..<island.procEnd])
        }
        let slice = Array(cleaned[island.procStart..<island.procEnd])
        return synthesizeIslandSlice(slice: slice, island: island, spansByID: spansByID, sampleRate: sampleRate)
    }

    private static func synthesizeIslandSlice(slice: [Float], island: Island, spansByID: [Int: Discrepancy], sampleRate: Int = rate) -> [Float] {
        let procLen = slice.count
        guard procLen > 128 else { return slice }
        let sr = Double(sampleRate)
        let curveLen = max(2, (procLen + curveHop - 1) / curveHop + 1)
        var curve = [Float](repeating: 0, count: curveLen)

        for id in island.spanIDs {
            guard let span = spansByID[id] else { continue }
            let localStart = max(0, span.startSample - island.procStart)
            let localEnd = min(procLen, span.endSample - island.procStart)
            let spanLen = localEnd - localStart
            guard spanLen > 64 else { continue }

            let attackSamples = max(Float(curveHop), min(Float(sr * 0.055), Float(spanLen) * 0.32))
            let releaseSamples = max(Float(curveHop), min(Float(sr * 0.065), Float(spanLen) * 0.32))

            let kStart = max(0, localStart / curveHop)
            let kEnd = min(curveLen - 1, (localEnd + curveHop - 1) / curveHop)
            for k in kStart...kEnd {
                let samplePos = Float(k * curveHop)
                guard samplePos >= Float(localStart) && samplePos <= Float(localEnd) else { continue }
                let fromStart = samplePos - Float(localStart)
                let toEnd = Float(localEnd) - samplePos
                let attU = min(1.0, max(0.0, fromStart / attackSamples))
                let relU = min(1.0, max(0.0, toEnd / releaseSamples))
                let wAtt = 0.5 - 0.5 * cosf(.pi * attU)
                let wRel = 0.5 - 0.5 * cosf(.pi * relU)
                let w = min(wAtt, wRel)
                let baseShift: Float
                if let contour = span.contourShifts, contour.count >= 2 {
                    let frac = min(1.0, max(0.0, fromStart / max(1.0, Float(spanLen))))
                    let fPos = frac * Float(contour.count - 1)
                    let i0 = min(contour.count - 1, Int(fPos))
                    let i1 = min(contour.count - 1, i0 + 1)
                    let t = fPos - Float(i0)
                    baseShift = contour[i0] + (contour[i1] - contour[i0]) * t
                } else {
                    baseShift = span.shiftSemitones
                }
                let value = baseShift * w
                if abs(value) > abs(curve[k]) {
                    curve[k] = value
                }
            }
        }

        // Unvoiced / sibilant consonant protection: smoothly bypass pitch shifting during crisp high-ZCR consonants
        // so Signalsmith Stretch never smears `s / t / k / ch / f` articulation.
        for k in 0..<curveLen where abs(curve[k]) > 0.01 {
            let s0 = max(0, k * curveHop)
            let s1 = min(procLen, s0 + curveHop)
            let len = s1 - s0
            guard len >= 16 else { continue }
            var zc = 0
            var prev = slice[s0]
            var sq: Float = prev * prev
            for i in (s0 + 1)..<s1 {
                let cur = slice[i]
                if (cur >= 0 && prev < 0) || (cur < 0 && prev >= 0) { zc += 1 }
                sq += cur * cur
                prev = cur
            }
            let zcr = Float(zc) / Float(len)
            let rms = sqrtf(sq / Float(len))
            if rms < 0.004 || zcr > 0.24 {
                let protect = zcr > 0.24 ? max(0.0, 1.0 - (zcr - 0.24) / 0.14) : 0.0
                curve[k] *= protect
            }
        }

        // Gentle 15 ms Gaussian smoothing across the curve so adjacent notes glide naturally
        let sigma = max(1.0, Float(sr * 0.014) / Float(curveHop))
        let radius = max(1, Int(ceilf(sigma * 2.5)))
        var smoothedCurve = curve
        var kernel = [Float](repeating: 0, count: radius * 2 + 1)
        var kSum: Float = 0
        for d in -radius...radius {
            let g = expf(-Float(d * d) / (2 * sigma * sigma))
            kernel[d + radius] = g
            kSum += g
        }
        for i in kernel.indices { kernel[i] /= kSum }
        for k in 0..<curveLen {
            var acc: Float = 0
            for d in -radius...radius {
                let idx = min(curveLen - 1, max(0, k + d))
                acc += curve[idx] * kernel[d + radius]
            }
            smoothedCurve[k] = acc
        }

        // Guarantee exact 0 shift outside the splice zone (so entry/exit splices always match dry pitch!)
        let entryLocalK = max(0, (island.entrySplice - island.procStart) / curveHop)
        let exitLocalK = min(curveLen - 1, (island.exitSplice - island.procStart + curveHop - 1) / curveHop)
        for k in 0..<min(curveLen, entryLocalK + 1) { smoothedCurve[k] = 0 }
        for k in max(0, exitLocalK)..<curveLen { smoothedCurve[k] = 0 }

        var wet = [Float](repeating: 0, count: procLen)
        slice.withUnsafeBufferPointer { srcBuf in
            wet.withUnsafeMutableBufferPointer { dstBuf in
                smoothedCurve.withUnsafeBufferPointer { curveBuf in
                    ktake_stretch_tune_curve_mono(
                        srcBuf.baseAddress!,
                        dstBuf.baseAddress!,
                        Int32(procLen),
                        Float(sampleRate),
                        curveBuf.baseAddress!,
                        Int32(curveLen),
                        Int32(curveHop),
                        1 // preserveFormants = true
                    )
                }
            }
        }
        return wet
    }

    /// Correlation-adaptive C¹ raised-cosine splice of `wet` (covering `procStart..<procEnd`) into `output`.
    static func spliceIsland(
        wet: [Float],
        procStart: Int,
        entrySplice: Int,
        exitSplice: Int,
        into output: inout [Float],
        dryReference: [Float],
        sampleRate: Int = rate
    ) {
        let len = exitSplice - entrySplice
        guard len > 0, entrySplice >= procStart, exitSplice <= procStart + wet.count, exitSplice <= output.count else { return }
        let fadeLen = max(1, min(Int(Double(sampleRate) * 0.042), len / 4))

        func blendRegion(start: Int, count: Int, enteringWet: Bool) {
            guard count > 0 else { return }
            var dot: Double = 0, aa: Double = 0, bb: Double = 0
            for i in 0..<count {
                let d = Double(dryReference[start + i])
                let w = Double(wet[start - procStart + i])
                dot += d * w; aa += d * d; bb += w * w
            }
            let corr = dot / sqrt(aa * bb + 1e-12)
            // Blend smoothly between linear raised-cosine (coherent) and equal-power (incoherent/out-of-phase)
            let eqMix = Float(min(1.0, max(0.0, (0.5 - corr) / 0.5)))
            for i in 0..<count {
                let u = Float(i) / Float(max(1, count - 1))
                let p = 0.5 - 0.5 * cosf(.pi * u) // C¹ smooth 0 -> 1
                let wetLinear = enteringWet ? p : (1.0 - p)
                let dryLinear = 1.0 - wetLinear
                let wetEq = sinf(.pi * 0.5 * wetLinear)
                let dryEq = cosf(.pi * 0.5 * wetLinear)
                let gWet = wetLinear * (1.0 - eqMix) + wetEq * eqMix
                let gDry = dryLinear * (1.0 - eqMix) + dryEq * eqMix
                let drySample = dryReference[start + i]
                let wetSample = wet[start - procStart + i]
                output[start + i] = drySample * gDry + wetSample * gWet
            }
        }

        blendRegion(start: entrySplice, count: fadeLen, enteringWet: true)
        let midStart = entrySplice + fadeLen
        let midEnd = exitSplice - fadeLen
        if midEnd > midStart {
            for i in midStart..<midEnd {
                output[i] = wet[i - procStart]
            }
        }
        blendRegion(start: exitSplice - fadeLen, count: fadeLen, enteringWet: false)
    }

    /// Apply a chosen subset of pitch corrections cleanly onto `cleaned` (with bounded parallel island synthesis).
    static func applyCorrections(cleaned: [Float], discrepancies: [Discrepancy], enabledIDs: Set<Int>, sampleRate: Int = rate) -> [Float] {
        var output = cleaned
        guard !enabledIDs.isEmpty else { return output }
        let islands = buildIslands(cleaned: cleaned, discrepancies: discrepancies, enabledIDs: enabledIDs, sampleRate: sampleRate)
        guard !islands.isEmpty else { return output }
        var spansByID: [Int: Discrepancy] = [:]
        spansByID.reserveCapacity(discrepancies.count)
        for d in discrepancies { spansByID[d.id] = d }

        var wetBuffers = [[Float]](repeating: [], count: islands.count)
        let workers = max(1, min(4, islands.count))
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            var idx = w
            while idx < islands.count {
                let wet = synthesizeIsland(cleaned: cleaned, island: islands[idx], spansByID: spansByID, sampleRate: sampleRate)
                lock.lock()
                wetBuffers[idx] = wet
                lock.unlock()
                idx += workers
            }
        }

        for (idx, island) in islands.enumerated() {
            spliceIsland(wet: wetBuffers[idx], procStart: island.procStart, entrySplice: island.entrySplice,
                         exitSplice: island.exitSplice, into: &output, dryReference: cleaned, sampleRate: sampleRate)
        }
        return output
    }

    /// Viterbi-like continuity & 5-frame octave-glitch rejection on raw YIN pitch track.
    private static func smoothPitchTrack(_ raw: [Float?]) -> [Float?] {
        guard raw.count >= 3 else { return raw }
        var out = raw
        // Pass 1: reject 1–2 frame octave / fifth glitches against 5-frame neighborhood median
        for i in 0..<raw.count {
            guard let cur = raw[i] else { continue }
            var neighbors: [Float] = []
            neighbors.reserveCapacity(6)
            for d in [-3, -2, -1, 1, 2, 3] {
                let idx = i + d
                if idx >= 0 && idx < raw.count, let v = raw[idx] {
                    neighbors.append(v)
                }
            }
            guard neighbors.count >= 3 else { continue }
            neighbors.sort()
            let med = neighbors[neighbors.count / 2]
            let diff = cur - med
            if abs(diff) > 1.8 {
                // Check if it's an exact octave/sub-octave jump (±12 st) or transient glitch
                if abs(abs(diff) - 12.0) <= 1.2 {
                    out[i] = cur - (diff > 0 ? 12.0 : -12.0)
                } else {
                    out[i] = med
                }
            }
        }
        // Pass 2: fill isolated 1-frame micro-dropouts inside steady voiced notes & apply 3-frame median
        var finalOut = out
        for i in 1..<(out.count - 1) {
            if out[i] == nil, let prev = out[i - 1], let next = out[i + 1], abs(prev - next) <= 0.65 {
                finalOut[i] = (prev + next) * 0.5
            } else if let cur = out[i], let prev = out[i - 1], let next = out[i + 1], abs(prev - next) <= 0.75 {
                let trio = [prev, cur, next].sorted()
                finalOut[i] = trio[1]
            }
        }
        return finalOut
    }

    private static func event(frames: Range<Int>, values: [Float]) -> NoteEvent {
        // Trim 15% from note onset & release to avoid scoop bias on note center
        let trim = values.count >= 6 ? max(1, values.count / 7) : 0
        let core = trim > 0 ? Array(values[trim..<(values.count - trim)]) : values
        let sorted = core.sorted()
        let center = sorted[sorted.count / 2]
        let spread = sorted[sorted.count * 4 / 5] - sorted[sorted.count / 5]
        return NoteEvent(frames: frames, center: center, spread: spread)
    }

    private static func referenceEvents(_ notes: [Float?]) -> [NoteEvent] {
        func stable(at position: Int) -> Float? {
            guard notes.indices.contains(position), let value = notes[position],
                  abs(value - value.rounded()) <= 0.44 else { return nil }
            return value
        }
        var events: [NoteEvent] = []
        var first = 0
        while first < notes.count {
            guard let initial = stable(at: first) else { first += 1; continue }
            var values = [initial]
            var end = first + 1
            while end < notes.count {
                if let value = stable(at: end), value.rounded() == initial.rounded() {
                    values.append(value)
                    end += 1
                } else if stable(at: end) == nil, let next = stable(at: end + 1), next.rounded() == initial.rounded() {
                    values.append(next)
                    end += 2
                } else {
                    break
                }
            }
            if values.count >= 6, Float(values.count) / Float(end - first) >= 0.76 {
                events.append(event(frames: first..<end, values: values))
            }
            first = end
        }
        return events
    }

    private struct Match {
        let note: Int
        let center: Float
        let spread: Float
        let coverage: Float
        let score: Float
        var margin: Float = 0
        let lag: Float
        let singerMidpoint: Float
    }

    private static func bestMatch(_ singer: NoteEvent, lag: Int, candidates: [NoteEvent]) -> Match? {
        let start = singer.frames.lowerBound - lag
        let end = singer.frames.upperBound - lag
        let midpoint = singer.midpoint
        var best: Match?
        var runnerUp: Float = 0
        for event in candidates {
            if event.frames.upperBound < start { continue }
            if event.frames.lowerBound >= end { break }
            let intersection = max(0, min(end, event.frames.upperBound) - max(start, event.frames.lowerBound))
            let coverage = Float(intersection) / Float(singer.frames.count)
            guard coverage >= 0.52, event.spread <= 0.44 else { continue }
            let referenceCoverage = Float(intersection) / Float(event.frames.count)
            let alignedDistance = abs(midpoint - Float(lag) - event.midpoint)
            let timeScore = max(0, 1 - alignedDistance / 18)
            let octave = Int((Double(singer.note - event.note) / 12).rounded()) * 12
            let note = event.note + octave
            let same = note == singer.note
            let score = 0.62 * coverage + 0.17 * referenceCoverage + 0.16 * timeScore + (same ? 0.05 : 0)
            if score > (best?.score ?? 0) {
                runnerUp = best?.score ?? 0
                best = Match(note: note, center: event.center + Float(octave), spread: event.spread,
                             coverage: coverage, score: score, lag: midpoint - event.midpoint, singerMidpoint: singer.midpoint)
            } else {
                runnerUp = max(runnerUp, score)
            }
        }
        guard var best else { return nil }
        best.margin = best.score - runnerUp
        return best
    }

    private static func estimatePitch(_ samples: UnsafeBufferPointer<Float>, center: Int, minimumLevel: Float,
                                      scratch: inout [Float]) -> Pitch {
        let count = 224
        let start = center - count / 2
        let maxLag = scratch.count - 1
        guard start >= 0, start + count + maxLag <= samples.count, let base = samples.baseAddress else { return Pitch() }
        let a = base + start
        var energy: Float = 0
        vDSP_svesq(a, 1, &energy, vDSP_Length(count))
        guard energy >= minimumLevel * minimumLevel * Float(count) else { return Pitch() }
        var shiftedEnergy = energy
        var cumulative: Float = 0
        for lag in 1...maxLag {
            let added = a[count + lag - 1]
            let removed = a[lag - 1]
            shiftedEnergy += added * added - removed * removed
            var dot: Float = 0
            vDSP_dotpr(a, 1, a + lag, 1, &dot, vDSP_Length(count))
            let distance = max(0, energy + shiftedEnergy - 2 * dot)
            cumulative += distance
            scratch[lag] = cumulative > 0 ? distance * Float(lag) / cumulative : 1
        }
        var lag = 10 // up to 800 Hz @ 8 kHz
        while lag < maxLag - 1, scratch[lag] >= 0.15 { lag += 1 }
        guard scratch[lag] < 0.15 else { return Pitch() }
        while lag < maxLag - 1, scratch[lag + 1] < scratch[lag] { lag += 1 }
        let left = scratch[lag - 1], mid = scratch[lag], right = scratch[lag + 1]
        let curvature = left + right - 2 * mid
        let fraction = curvature > 0.00001 ? max(-0.5, min(0.5, (left - right) / (2 * curvature))) : 0
        let hz = Float(rate / decimation) / (Float(lag) + fraction)
        guard hz >= 65 && hz <= 850 else { return Pitch() }
        return Pitch(hz: hz, note: 69 + 12 * log2f(hz / 440))
    }
}
