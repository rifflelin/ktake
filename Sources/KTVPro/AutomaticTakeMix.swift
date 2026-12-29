import Accelerate
import AVFoundation
import Foundation

/// A rendered version owns its temporary WAV for as long as playback or export needs it.
final class AutomaticTakeMix: @unchecked Sendable {
    enum Phase: String, Sendable {
        case analysis = "正在分析人声和伴奏…"
        case tuning = "正在处理人声…"
        case mixing = "正在平衡音量并渲染混音…"
    }

    struct PostChainParams: Sendable, Codable {
        let compressorDB: Float
        let strength: Float
        let stemGain: Float
        let ride: VocalRide
        let skipFrames: Int
        /// Voice-adaptive 5-band spectral EQ profile (optional for backward compatibility with older cached `.automix-*.json`).
        var adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile? = nil
        /// Detected beat interval in seconds (optional, used to map BPM-synced Pro Mode delay/reverb).
        var beatSeconds: Float? = nil
        /// Mapped Pro Mode vocal rack settings corresponding to this Auto-Mix analysis (excludes external AU/VST3 plugins).
        var recommendedProRack: ProRackSettings? = nil
    }

    struct PersistedMeta: Codable, Sendable {
        let version: Int
        let backingID: String?
        let adoptedPatchIDs: [UUID]
        let patchSignature: String?
        let offsetMS: Int
        let applyPitch: Bool
        let vocalTrimDB: Float
        let listeningToAutomatic: Bool
        let leadBalanceDB: Float?
        let usedSavedReference: Bool
        let postParams: PostChainParams
        let pitch: VocalPitchCorrection.Result
    }

    private struct IslandCacheKey: Hashable {
        let entrySplice: Int
        let exitSplice: Int
        let spanIDs: [Int]
    }

    let url: URL
    let vocalURL: URL
    let correctedVocal: [Float]
    let pitch: VocalPitchCorrection.Result
    let leadBalanceDB: Float?
    let usedSavedReference: Bool
    private let cleanedVocal16: [Int16]
    private let uncorrectedBase16: [Int16]
    private let postParams: PostChainParams
    private let stateLock = NSLock()
    private var islandProcessedCache16: [IslandCacheKey: [Int16]] = [:]
    private var latestVocal: [Float]
    private var vocalFileDirty = false

    var correctedPitch: Bool { pitch.adjustedSpans > 0 }
    /// Pro Mode vocal rack settings mapped from this Auto-Mix analysis (excludes external AU/VST3 plugins).
    var recommendedProRack: ProRackSettings {
        if let saved = postParams.recommendedProRack { return saved }
        return ProRackSettings.fromAutoMix(
            adaptiveEQ: postParams.adaptiveEQ ?? .neutral,
            compressorDB: postParams.compressorDB,
            strength: postParams.strength,
            beatSeconds: postParams.beatSeconds
        )
    }
    private static let rate = AutomaticMixDSP.rate
    private static let block: AVAudioFrameCount = 2048

    private init(
        url: URL,
        vocalURL: URL,
        correctedVocal: [Float],
        uncorrectedBase16: [Int16],
        cleanedVocal16: [Int16],
        postParams: PostChainParams,
        pitch: VocalPitchCorrection.Result,
        leadBalanceDB: Float?,
        usedSavedReference: Bool
    ) {
        self.url = url
        self.vocalURL = vocalURL
        self.correctedVocal = correctedVocal
        self.uncorrectedBase16 = uncorrectedBase16
        self.cleanedVocal16 = cleanedVocal16
        self.postParams = postParams
        self.pitch = pitch
        self.leadBalanceDB = leadBalanceDB
        self.usedSavedReference = usedSavedReference
        self.latestVocal = correctedVocal
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    private static func packToInt16(_ input: [Float]) -> [Int16] {
        let n = input.count
        guard n > 0 else { return [] }
        var out = [Int16](repeating: 0, count: n)
        input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                for i in 0..<n {
                    let v = sp[i]
                    let safeV: Float = v.isFinite ? v : 0
                    let c = safeV > 1.0 ? 1.0 : (safeV < -1.0 ? -1.0 : safeV)
                    dp[i] = Int16((c * 32767.0).rounded())
                }
            }
        }
        return out
    }

    private static func unpackFromInt16(_ input: [Int16]) -> [Float] {
        let n = input.count
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        var scale: Float = 1.0 / 32767.0
        vDSP_vflt16(input, 1, &out, 1, vDSP_Length(n))
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(n))
        return out
    }

    /// Instantaneously rebuild the live processed mono vocal for any user-selected subset of pitch corrections.
    /// Uses compact PCM16 base/cleaned buffers + per-island memoization + parallel island synthesis
    /// so cancelling or restoring notes takes < 1-10 ms with minimal RAM and zero clicks.
    func rebuildVocal(enabledIDs: Set<Int>) -> [Float] {
        guard !uncorrectedBase16.isEmpty else {
            return stateLock.withLock { latestVocal }
        }
        var output = Self.unpackFromInt16(uncorrectedBase16)
        let skip = postParams.skipFrames

        if !enabledIDs.isEmpty && !cleanedVocal16.isEmpty {
            let islands = VocalPitchCorrection.buildIslands16(
                cleaned16: cleanedVocal16,
                discrepancies: pitch.discrepancies,
                enabledIDs: enabledIDs,
                sampleRate: Self.rate
            )
            if !islands.isEmpty {
                var spansByID: [Int: VocalPitchCorrection.Discrepancy] = [:]
                spansByID.reserveCapacity(pitch.discrepancies.count)
                for d in pitch.discrepancies { spansByID[d.id] = d }

                var missingIndices: [Int] = []
                stateLock.withLock {
                    for (idx, island) in islands.enumerated() {
                        let key = IslandCacheKey(entrySplice: island.entrySplice, exitSplice: island.exitSplice, spanIDs: island.spanIDs)
                        if islandProcessedCache16[key] == nil { missingIndices.append(idx) }
                    }
                }
                if !missingIndices.isEmpty {
                    let workers = max(1, min(4, missingIndices.count))
                    let cleaned16 = cleanedVocal16
                    let compDB = postParams.compressorDB
                    let strength = postParams.strength
                    let adaptiveEQ = postParams.adaptiveEQ ?? .neutral
                    DispatchQueue.concurrentPerform(iterations: workers) { w in
                        var k = w
                        while k < missingIndices.count {
                            let island = islands[missingIndices[k]]
                            var tunedSlice = VocalPitchCorrection.synthesizeIsland16(
                                cleaned16: cleaned16,
                                island: island,
                                spansByID: spansByID,
                                sampleRate: Self.rate
                            )
                            Self.processVocalSliceInPlace(&tunedSlice, compressorDB: compDB, strength: strength, adaptiveEQ: adaptiveEQ, trimGain: 1.0)
                            let packed = Self.packToInt16(tunedSlice)
                            let key = IslandCacheKey(entrySplice: island.entrySplice, exitSplice: island.exitSplice, spanIDs: island.spanIDs)
                            self.stateLock.withLock { self.islandProcessedCache16[key] = packed }
                            k += workers
                        }
                    }
                }

                // Snapshot dry base for splicing only once (or read output directly since islands are disjoint)
                let dryRef = output
                for island in islands {
                    let key = IslandCacheKey(entrySplice: island.entrySplice, exitSplice: island.exitSplice, spanIDs: island.spanIDs)
                    guard let packed = stateLock.withLock({ islandProcessedCache16[key] }) else { continue }
                    let processedWet = Self.unpackFromInt16(packed)
                    let outEntry = max(0, island.entrySplice - skip)
                    let outExit = min(output.count, island.exitSplice - skip)
                    guard outExit > outEntry else { continue }
                    let procStartShifted = island.procStart - skip
                    VocalPitchCorrection.spliceIsland(
                        wet: processedWet,
                        procStart: procStartShifted,
                        entrySplice: outEntry,
                        exitSplice: outExit,
                        into: &output,
                        dryReference: dryRef,
                        sampleRate: Self.rate
                    )
                }
            }
        }

        Self.applyStemLoudnessInPlace(&output, stemGain: postParams.stemGain, ride: postParams.ride, skipFrames: skip)
        stateLock.withLock {
            latestVocal = output
            vocalFileDirty = true
        }
        return output
    }

    /// Rebuilds the pitch-corrected DRY vocal (without Auto-Mix's baked EQ/compression/de-esser)
    /// so Pro Mode can apply its interactive C++ Pro Rack with zero double-processing while keeping
    /// all per-note pitch corrections intact.
    func rebuildPitchOnlyVocal(enabledIDs: Set<Int>) -> [Float] {
        guard !cleanedVocal16.isEmpty else {
            return stateLock.withLock { latestVocal }
        }
        let skip = postParams.skipFrames
        var full = Self.unpackFromInt16(cleanedVocal16)
        var output = skip > 0 && skip < full.count ? Array(full[skip...]) : full
        full.removeAll(keepingCapacity: false)

        if !enabledIDs.isEmpty {
            let islands = VocalPitchCorrection.buildIslands16(
                cleaned16: cleanedVocal16,
                discrepancies: pitch.discrepancies,
                enabledIDs: enabledIDs,
                sampleRate: Self.rate
            )
            if !islands.isEmpty {
                var spansByID: [Int: VocalPitchCorrection.Discrepancy] = [:]
                spansByID.reserveCapacity(pitch.discrepancies.count)
                for d in pitch.discrepancies { spansByID[d.id] = d }

                let dryRef = output
                for island in islands {
                    let tunedSlice = VocalPitchCorrection.synthesizeIsland16(
                        cleaned16: cleanedVocal16,
                        island: island,
                        spansByID: spansByID,
                        sampleRate: Self.rate
                    )
                    let outEntry = max(0, island.entrySplice - skip)
                    let outExit = min(output.count, island.exitSplice - skip)
                    guard outExit > outEntry else { continue }
                    let procStartShifted = island.procStart - skip
                    VocalPitchCorrection.spliceIsland(
                        wet: tunedSlice,
                        procStart: procStartShifted,
                        entrySplice: outEntry,
                        exitSplice: outExit,
                        into: &output,
                        dryReference: dryRef,
                        sampleRate: Self.rate
                    )
                }
            }
        }

        Self.applyStemLoudnessInPlace(&output, stemGain: postParams.stemGain, ride: postParams.ride, skipFrames: skip)
        return output
    }

    /// Flush the latest live-edited vocal buffer to `vocalURL` before export if modified.
    func syncVocalFileIfNeeded() throws {
        let snapshot: [Float]? = stateLock.withLock {
            guard vocalFileDirty else { return nil }
            vocalFileDirty = false
            return latestVocal
        }
        guard let samples = snapshot else { return }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.rate), channels: 1, interleaved: false)!
        let tmp = vocalURL.deletingLastPathComponent().appendingPathComponent(".vocal-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = try Self.makeFloatFile(tmp, format: format)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.block),
              let ch = buffer.floatChannelData?[0] else {
            throw AppFailure(message: "无法准备导出人声缓冲区。")
        }
        try samples.withUnsafeBufferPointer { ptr in
            for first in stride(from: 0, to: samples.count, by: Int(Self.block)) {
                let count = min(Int(Self.block), samples.count - first)
                buffer.frameLength = AVAudioFrameCount(count)
                ch.update(from: ptr.baseAddress! + first, count: count)
                try file.write(from: buffer)
            }
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: vocalURL.path) {
            _ = try fm.replaceItemAt(vocalURL, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: vocalURL)
        }
    }

    private static func writeInt16File(_ samples: [Int16], to url: URL) throws {
        guard !samples.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let data = samples.withUnsafeBytes { Data($0) }
        try data.write(to: url, options: .atomic)
    }

    private static func readInt16File(from url: URL) -> [Int16] {
        guard let data = try? Data(contentsOf: url), data.count >= 2 else { return [] }
        let count = data.count / MemoryLayout<Int16>.size
        var out = [Int16](repeating: 0, count: count)
        _ = out.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst, count: count * MemoryLayout<Int16>.size)
        }
        return out
    }

    static func cacheBaseURL(in takesDir: URL, takeID: UUID) -> URL {
        takesDir.appendingPathComponent(".automix-\(takeID.uuidString)")
    }

    static func clearDiskCache(in takesDir: URL, takeID: UUID) {
        let base = cacheBaseURL(in: takesDir, takeID: takeID)
        Self.diskSaveQueue.sync {
            let fm = FileManager.default
            for ext in ["json", "voc.pcm16", "base.pcm16", "clean.pcm16"] {
                try? fm.removeItem(atPath: base.path + "." + ext)
            }
        }
    }

    private static let diskSaveQueue = DispatchQueue(label: "studio.ktake.automix.disksave", qos: .utility)

    func saveToDisk(
        in takesDir: URL,
        takeID: UUID,
        backingID: String?,
        adoptedPatchIDs: [UUID],
        patchSignature: String? = nil,
        offsetMS: Int,
        applyPitch: Bool,
        vocalTrimDB: Float,
        listeningToAutomatic: Bool,
        discrepancies: [VocalPitchCorrection.Discrepancy],
        includeBaseBuffers: Bool = true
    ) {
        let snapshotVocal = stateLock.withLock { latestVocal }
        let packedVocal = Self.packToInt16(snapshotVocal)
        let base16 = includeBaseBuffers ? uncorrectedBase16 : []
        let clean16 = includeBaseBuffers ? cleanedVocal16 : []
        var updatedPitch = pitch
        updatedPitch.discrepancies = discrepancies
        let meta = PersistedMeta(
            version: 1,
            backingID: backingID,
            adoptedPatchIDs: adoptedPatchIDs,
            patchSignature: patchSignature,
            offsetMS: offsetMS,
            applyPitch: applyPitch,
            vocalTrimDB: vocalTrimDB,
            listeningToAutomatic: listeningToAutomatic,
            leadBalanceDB: leadBalanceDB,
            usedSavedReference: usedSavedReference,
            postParams: postParams,
            pitch: updatedPitch
        )
        let basePath = Self.cacheBaseURL(in: takesDir, takeID: takeID).path
        Self.diskSaveQueue.async {
            do {
                if includeBaseBuffers {
                    try Self.writeInt16File(base16, to: URL(fileURLWithPath: basePath + ".base.pcm16"))
                    try Self.writeInt16File(clean16, to: URL(fileURLWithPath: basePath + ".clean.pcm16"))
                }
                try Self.writeInt16File(packedVocal, to: URL(fileURLWithPath: basePath + ".voc.pcm16"))
                let data = try JSONEncoder().encode(meta)
                try data.write(to: URL(fileURLWithPath: basePath + ".json"), options: .atomic)
            } catch {
                // Best-effort cache persistence; live review remains unaffected.
            }
        }
    }

    static func loadFromDisk(
        in takesDir: URL,
        takeID: UUID,
        expectedBackingID: String?,
        expectedPatchIDs: [UUID],
        expectedPatchSignature: String? = nil
    ) -> (mix: AutomaticTakeMix, meta: PersistedMeta)? {
        // Ensure any queued asynchronous cache writes have completed before reading.
        Self.diskSaveQueue.sync {}
        let basePath = cacheBaseURL(in: takesDir, takeID: takeID).path
        let metaURL = URL(fileURLWithPath: basePath + ".json")
        let vocURL = URL(fileURLWithPath: basePath + ".voc.pcm16")
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(PersistedMeta.self, from: metaData),
              meta.version == 1,
              meta.backingID == expectedBackingID,
              meta.adoptedPatchIDs == expectedPatchIDs,
              (expectedPatchSignature == nil || meta.patchSignature == expectedPatchSignature) else {
            return nil
        }
        let voc16 = readInt16File(from: vocURL)
        guard !voc16.isEmpty else { return nil }
        let vocal = unpackFromInt16(voc16)
        let base16 = readInt16File(from: URL(fileURLWithPath: basePath + ".base.pcm16"))
        let clean16 = readInt16File(from: URL(fileURLWithPath: basePath + ".clean.pcm16"))
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("KTake-auto-mix-restored-\(UUID())", isDirectory: true)
        guard (try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)) != nil else { return nil }
        let restored = AutomaticTakeMix(
            url: tempDir.appendingPathComponent("mix.wav"),
            vocalURL: tempDir.appendingPathComponent("vocal.caf"),
            correctedVocal: vocal,
            uncorrectedBase16: base16,
            cleanedVocal16: clean16,
            postParams: meta.postParams,
            pitch: meta.pitch,
            leadBalanceDB: meta.leadBalanceDB,
            usedSavedReference: meta.usedSavedReference
        )
        restored.vocalFileDirty = true
        return (restored, meta)
    }

    static func prepare(from plan: TakeMix, applyPitch: Bool = true, vocalTrimDB: Float = 0,
                        progress: @escaping @Sendable (Phase) -> Void = { _ in }) async throws -> AutomaticTakeMix {
        let job = Task.detached(priority: .userInitiated) {
            try await render(plan, applyPitch: applyPitch, vocalTrimDB: vocalTrimDB, progress: progress)
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    func exportWAV(to destination: URL) async throws {
        let job = Task.detached(priority: .userInitiated) { [self] in
            let files = FileManager.default
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(".KTake-\(UUID()).wav")
            defer { try? files.removeItem(at: temporary) }
            try Task.checkCancellation()
            if files.fileExists(atPath: url.path) {
                try files.copyItem(at: url, to: temporary)
            } else {
                // Disk-restored AutomaticTakeMix instances hold latestVocal in RAM without a pre-baked mix.wav;
                // render a valid 48 kHz 24-bit stereo WAV directly so exportWAV never fails with ENOENT.
                let samples = stateLock.withLock { latestVocal }
                guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.rate), channels: 2, interleaved: false) else {
                    throw AppFailure(message: "无法准备自动混音导出格式。")
                }
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: Double(Self.rate),
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 24,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let outFile = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: Self.block),
                      let chL = buf.floatChannelData?[0],
                      let chR = buf.floatChannelData?[1] else {
                    throw AppFailure(message: "无法准备自动混音导出缓冲区。")
                }
                try samples.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    for first in stride(from: 0, to: samples.count, by: Int(Self.block)) {
                        try Task.checkCancellation()
                        let count = min(Int(Self.block), samples.count - first)
                        buf.frameLength = AVAudioFrameCount(count)
                        chL.update(from: base + first, count: count)
                        chR.update(from: base + first, count: count)
                        try outFile.write(from: buf)
                    }
                }
            }
            try Task.checkCancellation()
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try files.moveItem(at: temporary, to: destination)
            }
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private static func render(_ plan: TakeMix, applyPitch: Bool, vocalTrimDB: Float,
                               progress: (Phase) -> Void) async throws -> AutomaticTakeMix {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("KTake-auto-mix-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var completed = false
        defer { if !completed { try? files.removeItem(at: directory) } }
        let dry = directory.appendingPathComponent("dry.wav")
        let backing = directory.appendingPathComponent("backing.wav")
        let cleaned = directory.appendingPathComponent("clean.caf")
        let tuned = directory.appendingPathComponent("tuned.caf")
        let processed = directory.appendingPathComponent("processed.caf")
        let vocalOutput = directory.appendingPathComponent("vocal.caf")
        let early = directory.appendingPathComponent("early.caf")
        let late = directory.appendingPathComponent("late.caf")
        let bus = directory.appendingPathComponent("vocal-bus.caf")
        let output = directory.appendingPathComponent("auto.wav")

        progress(.analysis)
        try plan.writeVocalStem(to: dry)
        try plan.writeBackingStem(to: backing)
        let voice = try profile(dry)
        let reference = try await prepareReference(from: plan, in: directory)
        let musicalScale = reference == nil ? AutomaticMixDSP.MusicalScale.detect(from: backing) : nil

        progress(.tuning)
        try cleanVocal(dry, to: cleaned, profile: voice)
        try files.removeItem(at: dry)
        let clampedTrimDB: Float = vocalTrimDB.isFinite ? min(12, max(-6, vocalTrimDB)) : 0
        let skipFrames = max(0, Int64((plan.vocalStart * Double(rate)).rounded()))
        let pitch: VocalPitchCorrection.Result
        let cleanedVocal16: [Int16]
        let analyzesPitch = applyPitch || reference != nil
        if analyzesPitch {
            let rendered = try VocalPitchCorrection.render(
                from: cleaned,
                to: tuned,
                noiseDB: voice.quietDB + voice.gainDB,
                reference: reference,
                applyPitch: applyPitch,
                skipFrames: Int(skipFrames),
                musicalScale: musicalScale
            )
            pitch = rendered.result
            cleanedVocal16 = pitch.discrepancies.isEmpty ? [] : packToInt16(rendered.cleaned)
        } else {
            pitch = VocalPitchCorrection.Result()
            cleanedVocal16 = []
        }
        let strength = reference?.dynamicRangeDB.map { min(1, max(0.40, 0.80 + (voice.dynamicRangeDB - $0) / 20)) } ?? 0.85
        try processVocal(analyzesPitch ? tuned : cleaned, to: processed, profile: voice,
                         referenceDynamics: reference?.dynamicRangeDB)
        if analyzesPitch { try files.removeItem(at: tuned) }
        var correctedBase = try readProcessedVocal(from: processed, skipFrames: skipFrames, trimDB: 0)
        let uncorrectedBase16: [Int16]
        if !pitch.discrepancies.isEmpty && !cleanedVocal16.isEmpty {
            if pitch.adjustedSpans == 0 {
                // Nothing was auto-adjusted, so correctedBase IS already uncorrectedBase (0 extra DSP!)
                uncorrectedBase16 = packToInt16(correctedBase)
            } else {
                var fullUncorrected = unpackFromInt16(cleanedVocal16)
                processVocalSliceInPlace(&fullUncorrected, compressorDB: voice.compressorDB, strength: strength, adaptiveEQ: voice.adaptiveEQ, trimGain: 1.0)
                let startIdx = min(fullUncorrected.count, Int(skipFrames))
                uncorrectedBase16 = packToInt16(startIdx > 0 ? Array(fullUncorrected[startIdx...]) : fullUncorrected)
            }
        } else {
            uncorrectedBase16 = []
        }
        progress(.mixing)
        let beat = try detectBeat(backing)
        try AutomaticMixDSP.renderHall(voice: processed, early: early, late: late, directory: directory)
        try renderVocalBus(voice: processed, early: early, late: late, activity: cleaned, profile: voice,
                           reference: reference,
                           delaySeconds: beat.map { $0 / 2 } ?? reference?.echo?.seconds ?? 0.30, to: bus)
        for temporary in [processed, early, late] { try files.removeItem(at: temporary) }
        let balance = try balance(voice: bus, backing: backing, activity: cleaned,
                                  activityDB: voice.activityDB + voice.gainDB,
                                  reference: reference, vocalTrimDB: clampedTrimDB)
        try files.removeItem(at: cleaned)
        try writeMaster(voice: bus, backing: backing, balance: balance, typicalVocal: amplitude(voice.typicalDB), to: output)
        try Task.checkCancellation()
        for temporary in [backing, bus] { try files.removeItem(at: temporary) }
        applyStemLoudnessInPlace(&correctedBase, stemGain: balance.stemGain, ride: balance.ride, skipFrames: Int(skipFrames))
        try writeMonoSamples(correctedBase, to: vocalOutput)
        completed = true
        let mappedProRack = ProRackSettings.fromAutoMix(
            adaptiveEQ: voice.adaptiveEQ,
            compressorDB: voice.compressorDB,
            strength: strength,
            beatSeconds: beat
        )
        let postParams = PostChainParams(
            compressorDB: voice.compressorDB,
            strength: strength,
            stemGain: balance.stemGain,
            ride: balance.ride,
            skipFrames: Int(skipFrames),
            adaptiveEQ: voice.adaptiveEQ,
            beatSeconds: beat,
            recommendedProRack: mappedProRack
        )
        return AutomaticTakeMix(
            url: output,
            vocalURL: vocalOutput,
            correctedVocal: correctedBase,
            uncorrectedBase16: uncorrectedBase16,
            cleanedVocal16: cleanedVocal16,
            postParams: postParams,
            pitch: pitch,
            leadBalanceDB: balance.leadDB,
            usedSavedReference: reference?.isIsolated == true
        )
    }

    private static func readProcessedVocal(from source: URL, skipFrames: Int64, trimDB: Float) throws -> [Float] {
        let input = try open(source)
        let buffer = try makeBuffer(input)
        let startPos = min(input.length, max(0, skipFrames))
        input.framePosition = startPos
        let remaining = Int(max(0, input.length - startPos))
        var samplesOut: [Float] = []
        samplesOut.reserveCapacity(remaining)
        let trimGain = abs(trimDB) > 0.01 ? amplitude(trimDB) : Float(1.0)
        while try read(input, into: buffer) {
            let count = Int(buffer.frameLength)
            if let ch = buffer.floatChannelData?[0] {
                if trimGain != 1.0 {
                    for i in 0..<count { ch[i] *= trimGain }
                }
                samplesOut.append(contentsOf: UnsafeBufferPointer(start: ch, count: count))
            }
        }
        return samplesOut
    }

    private static func writeMonoSamples(_ samples: [Float], to destination: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false)!
        let file = try makeFloatFile(destination, format: format)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block),
              let ch = buffer.floatChannelData?[0] else {
            throw AppFailure(message: "无法准备人声输出缓冲区。")
        }
        try samples.withUnsafeBufferPointer { ptr in
            for first in stride(from: 0, to: samples.count, by: Int(block)) {
                let count = min(Int(block), samples.count - first)
                buffer.frameLength = AVAudioFrameCount(count)
                ch.update(from: ptr.baseAddress! + first, count: count)
                try file.write(from: buffer)
            }
        }
    }

    private static func prepareReference(from plan: TakeMix, in directory: URL) async throws -> VocalPitchCorrection.Reference? {
        let original = directory.appendingPathComponent("reference-mix.wav")
        let backing = directory.appendingPathComponent("reference-instrumental.wav")
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: backing)
        }
        for isolated in [true, false] {
            do {
                guard let shift = try await plan.writeReferenceStems(vocalSource: original, instrumental: backing,
                                                                     sampleRate: VocalPitchCorrection.referenceSampleRate,
                                                                     isolated: isolated) else { continue }
                if let reference = try VocalPitchCorrection.analyzeReference(original: original, instrumental: backing,
                                                                            semitones: shift, isolated: isolated) {
                    return reference
                }
            } catch {
                try Task.checkCancellation()
            }
        }
        return nil
    }

    private struct VoiceProfile {
        let quietDB: Float
        let activityDB: Float
        let typicalDB: Float
        let compressorDB: Float
        let gainDB: Float
        let dynamicRangeDB: Float
        let adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile
    }

    private struct BlockSpectrum {
        let db: Float
        let total: Float
        let mud: Float
        let body: Float
        let pres: Float
        let harsh: Float
        let air: Float
        let pitchHz: Float
    }

    private static func quickBlockPitchHz(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        // Lightweight decimated-by-4 (12 kHz) YIN spot-check on 2048-sample blocks for pitch-adaptive HPF
        guard count >= 1024 else { return 0 }
        let n = min(512, count / 4)
        var dec = [Float](repeating: 0, count: n)
        for i in 0..<n { dec[i] = samples[i * 4] }
        let sr: Float = Float(rate) * 0.25
        let minTau = max(14, Int(sr / 620.0)) // ~620 Hz
        let maxTau = min(n / 2 - 2, Int(sr / 75.0)) // ~75 Hz
        guard maxTau > minTau + 4 else { return 0 }
        let half = n / 2
        var runningSum: Float = 0
        var bestTau = -1
        var bestVal: Float = 1.0
        for tau in 1...maxTau {
            var d: Float = 0
            for j in 0..<half {
                let diff = dec[j] - dec[j + tau]
                d += diff * diff
            }
            runningSum += d
            if tau >= minTau && runningSum > 1e-9 {
                let cmndf = d * Float(tau) / runningSum
                if cmndf < bestVal {
                    bestVal = cmndf
                    bestTau = tau
                }
                if cmndf < 0.16 && bestTau == tau {
                    // Found first clear dip
                    break
                }
            }
        }
        guard bestTau >= minTau, bestVal < 0.24 else { return 0 }
        return sr / Float(bestTau)
    }

    private static func profile(_ source: URL) throws -> VoiceProfile {
        let input = try open(source)
        let buffer = try makeBuffer(input)
        var histogram = Array(repeating: 0, count: 101)
        var peak: Float = 0
        var blocks: [BlockSpectrum] = []
        blocks.reserveCapacity(Int(input.length / Int64(block)) + 2)

        // 5-band vocal spectral analyzers for voice-adaptive EQ
        var totalHP = AutomaticMixDSP.Filter.highPass(100)
        var mudHP = AutomaticMixDSP.Filter.highPass(160), mudLP = AutomaticMixDSP.Filter.lowPass(400)
        var bodyHP = AutomaticMixDSP.Filter.highPass(400), bodyLP = AutomaticMixDSP.Filter.lowPass(850)
        var presHP = AutomaticMixDSP.Filter.highPass(2200), presLP = AutomaticMixDSP.Filter.lowPass(4800)
        var harshHP = AutomaticMixDSP.Filter.highPass(5000), harshLP = AutomaticMixDSP.Filter.lowPass(7600)
        var airHP = AutomaticMixDSP.Filter.highPass(9500)
        var blockIndex = 0

        while try read(input, into: buffer) {
            let samples = buffer.floatChannelData![0]
            let frameCount = Int(buffer.frameLength)
            let count = vDSP_Length(frameCount)
            var blockPeak: Float = 0
            vDSP_maxmgv(samples, 1, &blockPeak, count)
            peak = max(peak, blockPeak)
            let blockDB = powerDB(energy(buffer) / Float(frameCount))
            let db = Int(blockDB.rounded())
            histogram[min(100, max(0, db + 100))] += 1

            var eTotal: Float = 0, eMud: Float = 0, eBody: Float = 0, ePres: Float = 0, eHarsh: Float = 0, eAir: Float = 0
            for i in 0..<frameCount {
                let x = samples[i]
                let t = totalHP.process(x); eTotal += t * t
                let m = mudLP.process(mudHP.process(x)); eMud += m * m
                let b = bodyLP.process(bodyHP.process(x)); eBody += b * b
                let p = presLP.process(presHP.process(x)); ePres += p * p
                let h = harshLP.process(harshHP.process(x)); eHarsh += h * h
                let a = airHP.process(x); eAir += a * a
            }
            let pitchHz: Float = (blockIndex % 4 == 0 && blockDB > -46) ? quickBlockPitchHz(samples, count: frameCount) : 0
            blocks.append(BlockSpectrum(db: blockDB, total: eTotal, mud: eMud, body: eBody, pres: ePres, harsh: eHarsh, air: eAir, pitchHz: pitchHz))
            blockIndex += 1
        }
        func percentile(_ fraction: Double, above minimum: Int = -100) -> Float {
            let start = max(0, minimum + 100)
            let total = histogram[start...].reduce(0, +)
            let rank = max(1, Int((Double(total) * fraction).rounded(.up)))
            var seen = 0
            for bin in start..<histogram.count {
                seen += histogram[bin]
                if seen >= rank { return Float(bin - 100) }
            }
            return Float(minimum)
        }
        let high = percentile(0.9)
        // A short vocal over a long lead-in can be below the whole-file 90th percentile.
        let strongest = histogram.lastIndex(where: { $0 > 0 }).map { Float($0 - 100) } ?? -100
        // Silence / pure-interlude noise-floor guard: never amplify room floor (< -46 dBFS or peak < 0.005)
        guard strongest > -46 && peak >= 0.005 else { throw AppFailure(message: "录音里没有足够清楚的人声可供处理。") }
        let floor = min(-42, percentile(0.2), max(high, strongest - 8) - 24)
        let active = max(-66, floor + 8, max(high, strongest - 12) - 20)
        let middle = percentile(0.5, above: Int(active))
        let gain = min(15, max(-10, -20 - middle), -2 - 20 * log10f(max(peak, 0.00001)))
        let dynamicRange = percentile(0.9, above: Int(active)) - percentile(0.3, above: Int(active))
        let compressor = percentile(0.66, above: Int(active)) + gain

        // Compute voice-adaptive 5-band EQ & pitch-adaptive HPF from active singing blocks
        var sumTotal: Double = 0, sumMud: Double = 0, sumBody: Double = 0, sumPres: Double = 0, sumHarsh: Double = 0, sumAir: Double = 0
        var pitches: [Float] = []
        for blk in blocks where blk.db >= active {
            sumTotal += Double(blk.total)
            sumMud += Double(blk.mud)
            sumBody += Double(blk.body)
            sumPres += Double(blk.pres)
            sumHarsh += Double(blk.harsh)
            sumAir += Double(blk.air)
            if blk.pitchHz > 75 && blk.pitchHz < 620 {
                pitches.append(blk.pitchHz)
            }
        }
        let adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile
        if sumTotal > 1e-6 {
            let mudRel = Float(10.0 * log10(max(1e-9, sumMud / sumTotal)))
            let bodyRel = Float(10.0 * log10(max(1e-9, sumBody / sumTotal)))
            let presRel = Float(10.0 * log10(max(1e-9, sumPres / sumTotal)))
            let harshRel = Float(10.0 * log10(max(1e-9, sumHarsh / sumTotal)))
            let airRel = Float(10.0 * log10(max(1e-9, sumAir / sumTotal)))

            let hpfHz: Float
            if pitches.count >= 4 {
                pitches.sort()
                let lowQuartileF0 = pitches[pitches.count / 4]
                hpfHz = min(118, max(72, lowQuartileF0 * 0.62))
            } else {
                hpfHz = 85
            }
            let mudDB = min(-0.5, max(-3.5, -1.8 - (mudRel - (-7.5)) * 0.45))
            let bodyDB = min(1.8, max(-1.8, (-6.0 - bodyRel) * 0.35))
            let presenceDB = min(3.0, max(-0.8, 1.4 + (-12.0 - presRel) * 0.32))
            let harshDB = min(0.0, max(-3.0, -0.9 - (harshRel - (-18.5)) * 0.35))
            let airDB = min(2.8, max(0.8, 1.8 + (-25.0 - airRel) * 0.22))
            adaptiveEQ = AutomaticMixDSP.AdaptiveEQProfile(
                hpfHz: hpfHz,
                mudDB: mudDB,
                bodyDB: bodyDB,
                presenceDB: presenceDB,
                harshDB: harshDB,
                airDB: airDB
            )
        } else {
            adaptiveEQ = .neutral
        }

        return VoiceProfile(quietDB: floor, activityDB: active, typicalDB: middle + gain, compressorDB: compressor, gainDB: gain,
                            dynamicRangeDB: dynamicRange, adaptiveEQ: adaptiveEQ)
    }

    private static func cleanVocal(_ source: URL, to destination: URL, profile: VoiceProfile) throws {
        let input = try open(source)
        let output = try makeFloatFile(destination, format: input.processingFormat)
        let buffer = try makeBuffer(input)
        let gain = powf(10, profile.gainDB / 20)
        let eq = profile.adaptiveEQ
        var highPass = AutomaticMixDSP.Filter.highPass(eq.hpfHz)
        var mud = AutomaticMixDSP.Filter.bell(260, q: 1.05, db: eq.mudDB)
        var body = AutomaticMixDSP.Filter.bell(520, q: 0.90, db: eq.bodyDB)
        var level: Float = 0
        var gate: Float = 1
        let quiet = powf(10, (profile.quietDB + 5) / 20)
        while try read(input, into: buffer) {
            let samples = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) {
                let highPassed = highPass.process(samples[i])
                level += (abs(highPassed) > level ? 0.006 : 0.00023) * (abs(highPassed) - level)
                // Smooth -9.5 dB noise expander (0.335..1.0): suppresses room noise & bleed in pauses while preserving soft breaths.
                let openRatio = AutomaticMixDSP.smooth((level - quiet * 0.85) / max(quiet * 1.35, 0.00001))
                let target: Float = 0.335 + 0.665 * openRatio
                gate += (target > gate ? 0.0085 : 0.00018) * (target - gate)
                samples[i] = body.process(mud.process(highPassed)) * gate * gain
            }
            try output.write(from: buffer)
        }
    }

    /// Studio dual-stage vocal post-chain state shared identically by file rendering and live per-island rendering:
    /// Stage 1 Fast FET peak catcher -> Stage 2 Smooth Opto leveler -> Voice-Adaptive Tone EQ -> Warm Saturation
    /// -> True Split-Band (5.2 kHz) Dynamic De-Esser.
    private struct VocalPostChain {
        private let compressorDB: Float
        private let strength: Float
        // Stage 1: Fast FET Peak Catcher (1176-style)
        private var fastDet = AutomaticMixDSP.Envelope(attack: 0.0035, release: 0.055)
        private var fastGR = AutomaticMixDSP.Envelope(attack: 0.0025, release: 0.055, rate: 1000)
        // Stage 2: Smooth Opto Leveler (LA-2A-style)
        private var slowDet = AutomaticMixDSP.Envelope(attack: 0.024, release: 0.240)
        private var slowGR = AutomaticMixDSP.Envelope(attack: 0.020, release: 0.240, rate: 1000)
        // Adaptive Tone EQ + Saturation
        private var presence: AutomaticMixDSP.Filter
        private var harsh: AutomaticMixDSP.Filter
        private var air: AutomaticMixDSP.Filter
        private var saturation = AutomaticMixDSP.Saturation()
        // True LR4 (4th-order Linkwitz-Riley, 4.8 kHz) Split-Band Dynamic De-Esser:
        // Zero-phase-error flat sum at unity (lowBand + highBand == flat 0 dB) and steep 24 dB/oct isolation
        // so attenuating highBand by up to -7.5 dB leaves 500 Hz-3 kHz vocal body 100% untouched.
        private var splitLow1 = AutomaticMixDSP.Filter.lowPass(4800)
        private var splitLow2 = AutomaticMixDSP.Filter.lowPass(4800)
        private var splitHigh1 = AutomaticMixDSP.Filter.highPass(4800)
        private var splitHigh2 = AutomaticMixDSP.Filter.highPass(4800)
        private var essHigh = AutomaticMixDSP.Filter.highPass(5400)
        private var essLow = AutomaticMixDSP.Filter.lowPass(10500)
        private var essLevel = AutomaticMixDSP.Envelope(attack: 0.0025, release: 0.007)
        private var broadLevel = AutomaticMixDSP.Envelope(attack: 0.011, release: 0.011)
        private var deEss = AutomaticMixDSP.Envelope(attack: 0.0012, release: 0.028, rate: 1000)

        private var control = 0
        private var fastGain: Float = 1, fastStep: Float = 0
        private var slowGain: Float = 1, slowStep: Float = 0
        private var deEssGain: Float = 1, deEssStep: Float = 0

        init(compressorDB: Float, strength: Float, adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile) {
            self.compressorDB = compressorDB
            self.strength = strength
            self.presence = AutomaticMixDSP.Filter.bell(3200, q: 0.85, db: adaptiveEQ.presenceDB)
            self.harsh = AutomaticMixDSP.Filter.bell(6000, q: 1.15, db: adaptiveEQ.harshDB)
            self.air = AutomaticMixDSP.Filter.shelf(12000, db: adaptiveEQ.airDB, slope: 0.72)
        }

        mutating func processSample(_ direct: Float) -> Float {
            // Stage 1: Fast FET Peak Catcher
            let fastPower = fastDet.track(direct * direct)
            if control == 0 {
                let above1 = AutomaticTakeMix.powerDB(fastPower) - (compressorDB + 2.2)
                let knee1 = above1 > 1.5 ? above1 : powf(max(0, above1 + 1.5), 2) / 6.0
                let desired1 = min(4.5, knee1 * 0.72) * strength
                let red1 = fastGR.track(desired1)
                fastStep = (AutomaticTakeMix.amplitude(-red1) - fastGain) / 48.0
            }
            fastGain += fastStep
            let stage1 = direct * fastGain

            // Stage 2: Smooth Opto Leveler
            let slowPower = slowDet.track(stage1 * stage1)
            if control == 0 {
                let above2 = AutomaticTakeMix.powerDB(slowPower) - (compressorDB - 1.5)
                let knee2 = above2 > 2.5 ? above2 : powf(max(0, above2 + 2.5), 2) / 10.0
                let desired2 = min(5.5, knee2 * 0.56) * strength
                let red2 = slowGR.track(desired2)
                slowStep = (AutomaticTakeMix.amplitude(-red2) - slowGain) / 48.0
            }
            slowGain += slowStep
            let leveled = stage1 * slowGain

            // Adaptive Tone EQ + Warm Harmonic Saturation
            let colored = saturation.process(air.process(harsh.process(presence.process(leveled))))

            // True LR4 4.8 kHz Split-Band Dynamic De-Esser
            let lowBand = splitLow2.process(splitLow1.process(colored))
            let highBand = splitHigh2.process(splitHigh1.process(colored))
            let ess = essLow.process(essHigh.process(colored))
            let relative = sqrtf(essLevel.track(ess * ess)) / max(0.015, sqrtf(broadLevel.track(colored * colored)))
            if control == 0 {
                let reduction = deEss.track(7.5 * AutomaticMixDSP.smooth((relative - 0.36) / 0.28))
                deEssStep = (AutomaticTakeMix.amplitude(-reduction) - deEssGain) / 48.0
            }
            deEssGain += deEssStep
            control += 1
            if control == 48 { control = 0 }
            return lowBand + highBand * deEssGain
        }
    }

    /// In-place equivalent of `processVocal` + `trimGain` for instant per-island & uncorrected vocal rendering.
    private static func processVocalSliceInPlace(_ out: inout [Float], compressorDB: Float, strength: Float,
                                                 adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile, trimGain: Float) {
        let n = out.count
        guard n > 0 else { return }
        var chain = VocalPostChain(compressorDB: compressorDB, strength: strength, adaptiveEQ: adaptiveEQ)
        out.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<n {
                ptr[i] = chain.processSample(ptr[i]) * trimGain
            }
        }
    }

    private static func processVocal(_ source: URL, to destination: URL, profile: VoiceProfile, referenceDynamics: Float?) throws {
        let input = try open(source)
        let output = try makeFloatFile(destination, format: input.processingFormat)
        let buffer = try makeBuffer(input)
        let strength = referenceDynamics.map { min(1, max(0.40, 0.80 + (profile.dynamicRangeDB - $0) / 20)) } ?? 0.85
        var chain = VocalPostChain(compressorDB: profile.compressorDB, strength: strength, adaptiveEQ: profile.adaptiveEQ)
        while try read(input, into: buffer) {
            let samples = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) {
                samples[i] = chain.processSample(samples[i])
            }
            try output.write(from: buffer)
        }
    }

    private static func detectBeat(_ source: URL) throws -> Float? {
        let input = try open(source)
        let buffer = try makeBuffer(input)
        var meter = try AutomaticMixDSP.Tempo()
        // Eight minutes is enough material to estimate one beat for this render.
        while input.framePosition < 8 * 60 * Int64(rate), try read(input, into: buffer) {
            let left = buffer.floatChannelData![0], right = buffer.floatChannelData![1]
            for i in 0..<Int(buffer.frameLength) { meter.add((left[i] + right[i]) * 0.5) }
        }
        return meter.beatSeconds()
    }

    private static func renderVocalBus(voice: URL, early: URL, late: URL, activity: URL, profile: VoiceProfile,
                                       reference: VocalPitchCorrection.Reference?,
                                       delaySeconds: Float, to destination: URL) throws {
        let voice = try open(voice), early = try open(early), late = try open(late), activity = try open(activity)
        let dry = try makeBuffer(voice), reflections = try makeBuffer(early), tail = try makeBuffer(late)
        let meter = try makeBuffer(activity)
        let stereo = try makeBuffer(early)
        let output = try makeFloatFile(destination, format: early.processingFormat)
        let typical = amplitude(profile.typicalDB)
        let threshold = amplitude(profile.activityDB + profile.gainDB + 4)
        let delay = min(0.50, max(0.17, delaySeconds))
        var voicePower: Double = 0
        var effectPower = SIMD4<Double>.zero
        var send = SIMD4<Float>.zero
        // Adapt wet send targets smoothly from the reference song's measured spatial profile when available.
        var earlyDB: Float = -23.5
        var lateDB: Float = -26.5
        var echoDB: Float = -27.8
        let doubleDB: Float = -28.5
        if let ref = reference {
            if let refTail = ref.tailDB, refTail.isFinite {
                earlyDB = min(-19.5, max(-27.5, refTail - 3.5))
            }
            if let refLate = ref.lateTailDB, refLate.isFinite {
                lateDB = min(-21.5, max(-30.5, refLate - 4.0))
            }
            if let refEcho = ref.echo, refEcho.gain.isFinite {
                echoDB = min(-23.0, max(-31.0, -28.0 + min(1, max(0, refEcho.gain)) * 5.0))
            }
        }
        let targets = SIMD4(amplitude(earlyDB), amplitude(lateDB), amplitude(echoDB), amplitude(doubleDB))
        for measureOnly in [true, false] {
            voice.framePosition = 0
            early.framePosition = 0
            late.framePosition = 0
            activity.framePosition = 0
            var effects = AutomaticMixDSP.Space(delaySeconds: delay)
            while try read(voice, into: dry) {
                let frames = dry.frameLength
                try readAligned(early, into: reflections, count: frames)
                try readAligned(late, into: tail, count: frames)
                try readAligned(activity, into: meter, count: frames)
                stereo.frameLength = frames
                let isActive = energy(meter) > threshold * threshold * Float(frames)
                let samples = dry.floatChannelData![0]
                let earlyL = reflections.floatChannelData![0], earlyR = reflections.floatChannelData![1]
                let lateL = tail.floatChannelData![0], lateR = tail.floatChannelData![1]
                let left = stereo.floatChannelData![0], right = stereo.floatChannelData![1]
                for i in 0..<Int(frames) {
                    let direct = samples[i]
                    let effect = effects.process(direct, typical: typical)
                    // Vocal-ducking reverb: tucks early (-2.6 dB) and late (-5.0 dB) wet hall while singing,
                    // letting syllables stay intimate and clear while reverb blooms in phrase gaps.
                    let presence = 1 - effect.openness
                    let earlyDuck: Float = 1.0 - 0.26 * presence
                    let lateDuck: Float = 1.0 - 0.44 * presence
                    let first = SIMD2(earlyL[i], earlyR[i]) * earlyDuck
                    let second = SIMD2(lateL[i], lateR[i]) * (lateDuck * (1 + 0.175 * effect.openness))
                    if measureOnly {
                        if isActive {
                            voicePower += Double(direct * direct)
                            let l = SIMD4(first.x, second.x, effect.echo.x, effect.double.x)
                            let r = SIMD4(first.y, second.y, effect.echo.y, effect.double.y)
                            effectPower += SIMD4<Double>((l * l + r * r) * 0.5)
                        }
                    } else {
                        let base = SIMD2<Float>(repeating: direct) + first * send[0] + second * send[1]
                        let mixed = base + effect.echo * send[2] + effect.double * send[3]
                        left[i] = mixed.x
                        right[i] = mixed.y
                    }
                }
                if !measureOnly { try output.write(from: stereo) }
            }
            if measureOnly {
                for index in 0..<4 where effectPower[index] > 1e-8 {
                    send[index] = min(4, targets[index] * Float(sqrt(voicePower / effectPower[index])))
                }
            }
        }
    }

    private struct Balance {
        let voice: Float
        let backing: Float
        let stemGain: Float
        let leadDB: Float?
        let ride: VocalRide
    }

    struct VocalRide: Sendable, Codable {
        static let framesPerPoint = 2 * rate
        let gains: [Float]

        func gain(at sample: Int64) -> Float {
            guard !gains.isEmpty else { return 1 }
            let clampedSample = max(0, sample)
            let frames = Int64(Self.framesPerPoint)
            let index = min(gains.count - 1, Int(clampedSample / frames))
            let next = min(gains.count - 1, index + 1)
            let fraction = Float(clampedSample % frames) / Float(frames)
            return gains[index] + fraction * (gains[next] - gains[index])
        }
    }

    /// Transparent C¹ soft peak ceiling: leaves normal vocal peaks (<= 0.88) untouched
    /// and smoothly limits hot transients below 0.97 to prevent clipping after loudness alignment.
    private static func softLimitSample(_ x: Float) -> Float {
        let a = abs(x)
        if a <= 0.88 { return x }
        let y = 0.88 + 0.09 * tanhf((a - 0.88) / 0.09)
        return x >= 0 ? y : -y
    }

    /// Apply reference-vocal loudness alignment (overall level + smooth 2s dynamic ride + trim)
    /// uniformly in-place to the mono live/export vocal stem with peak protection.
    private static func applyStemLoudnessInPlace(_ samples: inout [Float], stemGain: Float, ride: VocalRide, skipFrames: Int) {
        let n = samples.count
        guard n > 0 else { return }
        let hasRide = !ride.gains.isEmpty
        if !hasRide && abs(stemGain - 1.0) < 0.002 {
            samples.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<n { ptr[i] = softLimitSample(ptr[i]) }
            }
            return
        }
        let blockSize = 512
        samples.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var i = 0
            while i < n {
                let end = min(n, i + blockSize)
                let count = end - i
                let g0 = stemGain * (hasRide ? ride.gain(at: Int64(i + skipFrames)) : 1.0)
                let g1 = stemGain * (hasRide ? ride.gain(at: Int64(end + skipFrames)) : 1.0)
                let step = (g1 - g0) / Float(max(1, count))
                var g = g0
                for j in i..<end {
                    ptr[j] = softLimitSample(ptr[j] * g)
                    g += step
                }
                i = end
            }
        }
    }

    private static func balance(voice: URL, backing: URL, activity: URL, activityDB: Float,
                                reference: VocalPitchCorrection.Reference?, vocalTrimDB: Float) throws -> Balance {
        let voice = try open(voice), backing = try open(backing), activity = try open(activity)
        let windows = VocalPitchCorrection.Reference.mixBlockFrames
        let vocal = try makeBuffer(voice, capacity: AVAudioFrameCount(windows))
        let music = try makeBuffer(backing, capacity: AVAudioFrameCount(windows))
        let active = try makeBuffer(activity, capacity: AVAudioFrameCount(windows))
        var ownLeft = VocalBalanceBand(sampleRate: Float(rate)), ownRight = VocalBalanceBand(sampleRate: Float(rate))
        var musicLeft = VocalBalanceBand(sampleRate: Float(rate)), musicRight = VocalBalanceBand(sampleRate: Float(rate))
        var kwVoiceL = AutomaticMixDSP.KWeightingFilter(), kwVoiceR = AutomaticMixDSP.KWeightingFilter()
        var kwMusicL = AutomaticMixDSP.KWeightingFilter(), kwMusicR = AutomaticMixDSP.KWeightingFilter()
        var comparisons: [(sample: Int64, blended: Float, original: Float?)] = []
        var vocalDifferences = Array(repeating: [Float](), count: Int(voice.length) / VocalRide.framesPerPoint + 2)
        var musicPower: Double = 0, voicePower: Double = 0
        var musicFrames = 0, voiceFrames = 0
        let threshold = amplitude(activityDB + 4)
        while try read(voice, into: vocal) {
            let frames = vocal.frameLength
            try readAligned(backing, into: music, count: frames)
            try readAligned(activity, into: active, count: frames)
            let count = Int(frames)
            let left = vocal.floatChannelData![0], right = vocal.floatChannelData![1]
            let backingL = music.floatChannelData![0], backingR = music.floatChannelData![1]
            var voiceBand: Float = 0, musicBand: Float = 0, backingEnergy: Float = 0, vocalKWEnergy: Float = 0
            for i in 0..<count {
                let a = ownLeft.filter(left[i]), b = ownRight.filter(right[i])
                voiceBand += (a * a + b * b) * 0.5
                let vl = kwVoiceL.process(left[i]), vr = kwVoiceR.process(right[i])
                vocalKWEnergy += (vl * vl + vr * vr) * 0.5
                let bl = backingL[i], br = backingR[i]
                let x = musicLeft.filter(bl), y = musicRight.filter(br)
                musicBand += (x * x + y * y) * 0.5
                let ml = kwMusicL.process(bl), mr = kwMusicR.process(br)
                backingEnergy += (ml * ml + mr * mr) * 0.5
            }
            guard energy(active) > threshold * threshold * Float(count) else { continue }
            voicePower += Double(vocalKWEnergy)
            voiceFrames += count
            guard backingEnergy > Float(count) * 0.00001 else { continue }
            musicPower += Double(backingEnergy)
            musicFrames += count
            guard musicBand > Float(count) * 0.000005, voiceBand > Float(count) * 0.000001 else { continue }
            let midpoint = voice.framePosition - Int64(count / 2)
            let measured = reference?.mixLevel(at: midpoint)
            let lead = powerDB(voiceBand / Float(count))
            if let measured {
                let point = (Int(midpoint) + VocalRide.framesPerPoint / 2) / VocalRide.framesPerPoint
                vocalDifferences[point].append(measured.vocalDB - lead)
            }
            comparisons.append((midpoint, powerDB(voiceBand / musicBand), measured?.balanceDB))
        }

        let backingRMS = Float(sqrt(musicPower / Double(max(1, musicFrames))))
        let voiceRMS = Float(sqrt(voicePower / Double(max(1, voiceFrames))))
        let backingGain = min(1.25, max(0.18, 0.133 / max(backingRMS, 0.001)))
        let differences = vocalDifferences.flatMap { $0 }.sorted()
        let ride: VocalRide
        if differences.count >= 12 {
            let center = differences[differences.count / 2]
            let points = vocalDifferences.indices.map { index -> Float in
                let lower = max(0, index - 1), upper = min(index + 1, vocalDifferences.count - 1)
                let local = vocalDifferences[lower...upper].flatMap { $0 }.sorted()
                guard local.count >= 6 else { return 1 }
                let delta = local[local.count / 2] - center
                return amplitude(min(1.4, max(-1.4, delta * 0.38)))
            }
            ride = VocalRide(gains: points)
        } else {
            ride = VocalRide(gains: [])
        }

        let withReference = comparisons.filter { $0.original != nil }
        let measured = withReference.count >= 12 ? withReference : comparisons
        let original = withReference.compactMap(\.original).sorted()
        let target: Float = withReference.count >= 12 ? min(5, max(-7, original[original.count / 2] + 0.25)) : -1
        let ratios = measured.map { $0.blended + 20 * log10f(ride.gain(at: $0.sample)) }.sorted()
        let voiceGain: Float
        if ratios.count >= 4 {
            voiceGain = min(5, max(0.16, backingGain * amplitude(target - ratios[ratios.count / 2])))
        } else {
            voiceGain = min(5, max(0.16, 0.10 / max(voiceRMS, 0.001)))
        }
        let trimmed = voiceGain * amplitude(vocalTrimDB)
        let actual = ratios.count >= 4 ? ratios[ratios.count / 2] + 20 * log10f(trimmed / backingGain) : nil
        // Loudness alignment gain for the live/export mono vocal stem relative to unity backing & .vocals.wav:
        let stemAlignDB: Float
        if withReference.count >= 4 {
            let refTarget = min(5, max(-7, original[original.count / 2] + 0.25))
            let refRatios = withReference.map { $0.blended + 20 * log10f(ride.gain(at: $0.sample)) }.sorted()
            stemAlignDB = min(9, max(-9, refTarget - refRatios[refRatios.count / 2]))
        } else if ratios.count >= 4 {
            stemAlignDB = min(9, max(-9, -1 - ratios[ratios.count / 2]))
        } else if differences.count >= 4 {
            stemAlignDB = min(9, max(-9, differences[differences.count / 2]))
        } else {
            stemAlignDB = 0
        }
        let stemGain = amplitude(stemAlignDB + vocalTrimDB)
        return Balance(voice: trimmed, backing: backingGain, stemGain: stemGain, leadDB: actual, ride: ride)
    }

    private static func writeMaster(voice: URL, backing: URL, balance: Balance, typicalVocal: Float, to destination: URL) throws {
        let voice = try open(voice), backing = try open(backing)
        let lead = try makeBuffer(voice), music = try makeBuffer(backing), outputBuffer = try makeBuffer(backing)
        var settings = backing.processingFormat.settings
        settings[AVLinearPCMBitDepthKey] = 24
        settings[AVLinearPCMIsFloatKey] = false
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let outLeft = outputBuffer.floatChannelData![0], outRight = outputBuffer.floatChannelData![1]
        var peak: Float = 0
        var outputCount = 0
        func append(_ sample: SIMD2<Float>) throws {
            outLeft[outputCount] = sample.x
            outRight[outputCount] = sample.y
            outputCount += 1
            if outputCount == Int(outputBuffer.frameCapacity) {
                outputBuffer.frameLength = AVAudioFrameCount(outputCount)
                try output.write(from: outputBuffer)
                outputCount = 0
            }
        }

        let typicalScaled = max(0.015, typicalVocal * balance.voice)
        for measureOnly in [true, false] {
            voice.framePosition = 0
            backing.framePosition = 0
            var pocket = AutomaticMixDSP.MidSidePocketDucker(maxDuckDB: 3.0)
            var meter = AutomaticMixDSP.PeakMeter()
            var limiter = AutomaticMixDSP.Limiter(peak: peak)
            var elapsed = 0
            while try read(voice, into: lead) {
                let count = lead.frameLength
                try readAligned(backing, into: music, count: count)
                let vocalL = lead.floatChannelData![0], vocalR = lead.floatChannelData![1]
                let songL = music.floatChannelData![0], songR = music.floatChannelData![1]
                var gain = balance.ride.gain(at: voice.framePosition - Int64(count))
                let step = (balance.ride.gain(at: voice.framePosition) - gain) / Float(count)
                for i in 0..<Int(count) {
                    let vocalSample = SIMD2(vocalL[i], vocalR[i]) * (balance.voice * gain)
                    let vocalMono = (vocalSample.x + vocalSample.y) * 0.5
                    let rawBacking = SIMD2(songL[i], songR[i]) * balance.backing
                    let carvedBacking = pocket.process(backing: rawBacking, vocalMono: vocalMono, typicalVocal: typicalScaled)
                    let mix = carvedBacking + vocalSample
                    gain += step
                    if measureOnly {
                        peak = max(peak, meter.peak(mix))
                    } else {
                        let sample = limiter.process(mix)
                        if elapsed >= AutomaticMixDSP.Limiter.lookahead { try append(sample) }
                        elapsed += 1
                    }
                }
            }
            if measureOnly {
                for _ in 0..<3 { peak = max(peak, meter.peak(.zero)) }
            } else {
                for _ in 0..<AutomaticMixDSP.Limiter.lookahead {
                    let sample = limiter.process(.zero)
                    if elapsed >= AutomaticMixDSP.Limiter.lookahead { try append(sample) }
                    elapsed += 1
                }
                if outputCount > 0 {
                    outputBuffer.frameLength = AVAudioFrameCount(outputCount)
                    try output.write(from: outputBuffer)
                }
            }
        }
    }

    private static func amplitude(_ db: Float) -> Float { powf(10, db / 20) }

    private static func open(_ url: URL) throws -> AVAudioFile {
        try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private static func makeFloatFile(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private static func makeBuffer(_ file: AVAudioFile, capacity: AVAudioFrameCount = block) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            throw AppFailure(message: "无法准备自动混音缓冲区。")
        }
        return buffer
    }

    private static func read(_ file: AVAudioFile, into buffer: AVAudioPCMBuffer) throws -> Bool {
        try Task.checkCancellation()
        guard file.framePosition < file.length else { return false }
        try file.read(into: buffer)
        guard buffer.frameLength > 0 else { throw AppFailure(message: "无法完整读取待处理的音轨。") }
        return true
    }

    private static func readAligned(_ file: AVAudioFile, into buffer: AVAudioPCMBuffer, count: AVAudioFrameCount) throws {
        try file.read(into: buffer, frameCount: count)
        guard buffer.frameLength == count else { throw AppFailure(message: "自动混音音轨长度不一致。") }
    }

    private static func energy(_ buffer: AVAudioPCMBuffer) -> Float {
        var sum: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var power: Float = 0
            vDSP_svesq(buffer.floatChannelData![channel], 1, &power, vDSP_Length(buffer.frameLength))
            sum += power
        }
        return sum / Float(buffer.format.channelCount)
    }

    private static func powerDB(_ power: Float) -> Float { 10 * log10f(max(0.0000000001, power)) }
}
