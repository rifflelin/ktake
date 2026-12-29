import Accelerate
import AVFoundation
import CoreML
import Foundation
import os

/// Adaptive real-time pre-buffer planner for zero-stutter progressive vocal removal across all hardware tiers.
/// - Fast devices (`chunkSec <= stepSec * 0.78`): opens playback immediately at Chunk 1 (instant start).
/// - Slower devices (`effRtf > 0.95` after warmup): computes the exact minimum contiguous pre-buffer
///   `B = ceil(R - (R - 1) / (RTF * 1.15))` so remaining chunks finish before playhead reaches song end.
struct AdaptivePrebufferPlanner: Sendable {
    private(set) var startChunkIdx: Int
    let totalChunks: Int
    let stepSec: Double
    let headroom: Double
    let fastThreshold: Double

    private(set) var chunksMeasured: Int = 0
    private(set) var emaChunkSec: Double = 0
    private(set) var requiredChunks: Int = 1
    private(set) var gateOpened: Bool = false

    init(
        startChunkIdx: Int,
        totalChunks: Int,
        stepSec: Double,
        headroom: Double = 1.15,
        fastThreshold: Double = 0.78
    ) {
        self.startChunkIdx = max(0, min(max(0, totalChunks - 1), startChunkIdx))
        self.totalChunks = max(1, totalChunks)
        self.stepSec = max(0.5, stepSec)
        self.headroom = headroom
        self.fastThreshold = fastThreshold
    }

    var forwardChunks: Int {
        max(1, totalChunks - startChunkIdx)
    }

    mutating func updateStartChunkIdx(_ newStart: Int) {
        self.startChunkIdx = max(0, min(max(0, totalChunks - 1), newStart))
    }

    struct Decision: Sendable {
        let shouldOpenGate: Bool
        let requiredChunks: Int
        let contiguousReady: Int
        let etaSec: Int
    }

    mutating func recordChunk(
        durationSec: Double,
        contiguousReady: Int,
        aheadSec: Double = .infinity,
        allForwardReady: Bool = false
    ) -> Decision {
        let safeDt = durationSec.isFinite ? durationSec : stepSec
        let dt = max(0.01, min(60.0, safeDt))
        chunksMeasured += 1
        let forward = forwardChunks

        if gateOpened {
            return Decision(shouldOpenGate: false, requiredChunks: requiredChunks, contiguousReady: contiguousReady, etaSec: 0)
        }

        // Fast-path: Chunk 1 is already comfortably faster than real-time -> instant start if playhead has enough headroom!
        if chunksMeasured == 1 {
            emaChunkSec = dt
            let minSafeAhead = min(stepSec * 0.95, dt * headroom + 0.15)
            let aheadEnough = allForwardReady || aheadSec >= minSafeAhead
            if dt <= stepSec * fastThreshold || forward <= 1 {
                requiredChunks = 1
                if contiguousReady >= 1 && aheadEnough {
                    gateOpened = true
                    return Decision(shouldOpenGate: true, requiredChunks: 1, contiguousReady: contiguousReady, etaSec: 0)
                }
                if contiguousReady >= 1 && !aheadEnough {
                    requiredChunks = min(forward, contiguousReady + 1)
                    return Decision(shouldOpenGate: false, requiredChunks: requiredChunks, contiguousReady: contiguousReady, etaSec: max(1, Int(ceil(dt))))
                }
            }
            // Chunk 1 may include one-time GPU/ANE/JIT shader warmup; sample Chunk 2 before locking steady-state buffer.
            let provisionalRtf = (dt / stepSec) * headroom
            let est = provisionalRtf <= 0.95 ? 2 : min(forward, max(2, Int(ceil(Double(forward) - Double(forward - 1) / provisionalRtf))))
            requiredChunks = min(forward, max(2, est))
            let rem = max(1, requiredChunks - contiguousReady)
            return Decision(shouldOpenGate: false, requiredChunks: requiredChunks, contiguousReady: contiguousReady, etaSec: max(1, Int(ceil(Double(rem) * dt))))
        }

        // Steady-state EMA (skip Chunk 1 shader-compile spike when initializing Chunk 2)
        if chunksMeasured == 2 {
            emaChunkSec = dt
        } else {
            emaChunkSec = 0.45 * dt + 0.55 * emaChunkSec
        }

        let effRtf = (emaChunkSec / stepSec) * headroom
        if effRtf <= 0.95 {
            requiredChunks = 1
        } else {
            let needed = Int(ceil(Double(forward) - Double(forward - 1) / effRtf))
            requiredChunks = min(forward, max(2, needed))
        }

        let steadyMinAhead = min(stepSec * 0.95, max(dt, emaChunkSec) * headroom + 0.15)
        let steadyAheadEnough = allForwardReady || aheadSec >= steadyMinAhead
        if (contiguousReady >= requiredChunks || contiguousReady >= forward) && steadyAheadEnough {
            gateOpened = true
            return Decision(shouldOpenGate: true, requiredChunks: requiredChunks, contiguousReady: contiguousReady, etaSec: 0)
        }
        let targetReq = max(requiredChunks, contiguousReady + 1)
        let rem = max(1, targetReq - contiguousReady)
        let eta = max(1, Int(ceil(Double(rem) * emaChunkSec)))
        return Decision(shouldOpenGate: false, requiredChunks: targetReq, contiguousReady: contiguousReady, etaSec: eta)
    }
}

/// Thread-safe incremental stereo 44.1 kHz Float32 decoder that unlocks Chunk 0 inference as soon as
/// the first window (~1.47s) is decoded instead of blocking on full-song decoding.
final class StreamingStereo44kDecoder: @unchecked Sendable {
    let sampleRate: Int = 44_100
    let estimatedFrames: Int

    private let cond = NSCondition()
    private var left: [Float]
    private var right: [Float]
    private var finished: Bool = false
    private var cancelled: Bool = false
    private var failure: Error?
    private let file: AVAudioFile

    init(url: URL) throws {
        let f = try AVAudioFile(forReading: url)
        let srcFormat = f.processingFormat
        let est = max(1, Int((Double(f.length) * Double(44_100) / max(1.0, srcFormat.sampleRate)).rounded()))
        self.file = f
        self.estimatedFrames = est
        self.left = []
        self.right = []
        self.left.reserveCapacity(est + 4096)
        self.right.reserveCapacity(est + 4096)
    }

    func startBackgroundDecode() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runDecodeLoop()
        }
    }

    func cancel() {
        cond.lock()
        cancelled = true
        finished = true
        cond.broadcast()
        cond.unlock()
    }

    var actualDecodedFrames: Int {
        cond.lock()
        let n = min(left.count, right.count)
        cond.unlock()
        return n
    }

    /// Blocks until at least `targetFrames` have been decoded (or EOF / error / cancellation).
    func waitUntilDecoded(frames targetFrames: Int) throws -> Int {
        cond.lock()
        defer { cond.unlock() }
        while !finished && !cancelled && failure == nil && left.count < targetFrames {
            if Task.isCancelled {
                cancelled = true
                throw CancellationError()
            }
            cond.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        if let err = failure { throw err }
        if cancelled || Task.isCancelled { throw CancellationError() }
        return min(left.count, right.count)
    }

    /// Waits for `[start ..< start + requestedCount]` to decode and copies available samples into `outL`/`outR`.
    /// Returns the number of valid decoded frames copied (remaining tail up to `requestedCount` is zeroed).
    func readWindow(start: Int, count requestedCount: Int, intoL outL: inout [Float], intoR outR: inout [Float]) throws -> Int {
        guard start >= 0, requestedCount > 0, outL.count >= requestedCount, outR.count >= requestedCount else {
            return 0
        }
        let needed = start + requestedCount
        _ = try waitUntilDecoded(frames: needed)

        cond.lock()
        defer { cond.unlock() }
        if let err = failure { throw err }
        if cancelled || Task.isCancelled { throw CancellationError() }

        let total = min(left.count, right.count)
        let valid = max(0, min(requestedCount, total - start))
        vDSP_vclr(&outL, 1, vDSP_Length(requestedCount))
        vDSP_vclr(&outR, 1, vDSP_Length(requestedCount))
        if valid > 0 {
            let bytes = valid * MemoryLayout<Float>.stride
            left.withUnsafeBufferPointer { srcL in
                outL.withUnsafeMutableBufferPointer { dstL in
                    _ = memcpy(dstL.baseAddress!, srcL.baseAddress! + start, bytes)
                }
            }
            right.withUnsafeBufferPointer { srcR in
                outR.withUnsafeMutableBufferPointer { dstR in
                    _ = memcpy(dstR.baseAddress!, srcR.baseAddress! + start, bytes)
                }
            }
        }
        return valid
    }

    /// Waits for decoding to finish completely and returns the exact decoded frame count.
    func waitForCompletion() throws -> Int {
        cond.lock()
        defer { cond.unlock() }
        while !finished && !cancelled && failure == nil {
            if Task.isCancelled {
                cancelled = true
                throw CancellationError()
            }
            cond.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        if let err = failure { throw err }
        if cancelled || Task.isCancelled { throw CancellationError() }
        return min(left.count, right.count)
    }

    private func runDecodeLoop() {
        do {
            let srcFormat = file.processingFormat
            guard let dstFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate),
                channels: 2,
                interleaved: false
            ) else {
                throw AppFailure(message: "无法创建 44.1 kHz 立体声解码格式。")
            }

            if srcFormat.sampleRate == dstFormat.sampleRate && srcFormat.channelCount == 2 && !srcFormat.isInterleaved && srcFormat.commonFormat == .pcmFormatFloat32 {
                let bufSize: AVAudioFrameCount = 16_384
                guard let buf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: bufSize) else {
                    throw AppFailure(message: "无法分配音频解码缓冲区。")
                }
                while file.framePosition < file.length {
                    cond.lock()
                    let isCancelled = cancelled
                    cond.unlock()
                    if isCancelled { return }

                    buf.frameLength = 0
                    do {
                        try file.read(into: buf)
                    } catch {
                        let nearEnd = file.framePosition + 65_536 >= file.length
                        let isGenericNil = (error as NSError).domain == "Foundation._GenericObjCError"
                        cond.lock()
                        let hasData = !left.isEmpty
                        cond.unlock()
                        if hasData && (nearEnd || isGenericNil) {
                            break
                        }
                        throw error
                    }
                    let count = Int(buf.frameLength)
                    if count == 0 { break }
                    if let ch = buf.floatChannelData {
                        cond.lock()
                        left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                        right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
                        cond.broadcast()
                        cond.unlock()
                    }
                }
            } else {
                guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
                    throw AppFailure(message: "无法创建音频重采样转换器。")
                }
                let inCap: AVAudioFrameCount = 8_192
                let outCap: AVAudioFrameCount = 16_384
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inCap),
                      let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else {
                    throw AppFailure(message: "无法分配重采样缓冲区。")
                }

                var reachedEOF = false
                while true {
                    cond.lock()
                    let isCancelled = cancelled
                    cond.unlock()
                    if isCancelled { return }

                    outBuf.frameLength = 0
                    var convErr: NSError?
                    let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                        if reachedEOF {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        do {
                            inBuf.frameLength = 0
                            try self.file.read(into: inBuf)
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
                    let count = Int(outBuf.frameLength)
                    if count > 0, let ch = outBuf.floatChannelData {
                        cond.lock()
                        left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                        right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
                        cond.broadcast()
                        cond.unlock()
                    }
                    if status == .endOfStream || (reachedEOF && count == 0) { break }
                }
            }

            cond.lock()
            finished = true
            cond.broadcast()
            cond.unlock()
        } catch {
            cond.lock()
            failure = error
            finished = true
            cond.broadcast()
            cond.unlock()
        }
    }
}

/// Thread-safe real-time progressive backing buffer for macOS Route A Live Vocal Removal.
/// Feeds directly into `LivePitchAudioTap` (`MTAudioProcessingTap`) at the exact `AVPlayer` timestamp
/// so video sync, seeking, AB looping, and real-time ±6 semitone Signalsmith Stretch all remain intact.
final class MacProgressiveBackingBuffer: @unchecked Sendable {
    struct ChunkPick: Sendable {
        let index: Int
        let generation: UInt64
    }

    let sampleRate: Int = 44_100
    let totalFrames: Int
    let chunkStarts: [Int]
    let chunkGenLen: Int
    let chunkOverlap: Int
    let chunkStep: Int

    private var instL: [Float]
    private var instR: [Float]
    private var vocL: [Float]
    private var vocR: [Float]
    private let fadeIn: [Float]
    private let fadeOut: [Float]

    private struct MetaState {
        var chunkReady: [Bool]
        var completedChunks: Int = 0
        var activeFrames: Int
        var focusFrame: Int = 0
        var seekGeneration: UInt64 = 1
        var vocalBlend: Float = 0.0
        var playbackGateOpen: Bool = false
        var muteOriginalFallbackWhenUnready: Bool = false
        var pausedForReview: Bool = false
        var backpressureEnabled: Bool = false
        var isThrottled: Bool = false
        var isCancelled: Bool = false
        var leadAheadHighSec: Double = 40.0
        var leadAheadLowSec: Double = 28.0
    }
    private let meta: OSAllocatedUnfairLock<MetaState>
    private let stemSnapshotLock = NSLock()
    private let demandCond = NSCondition()
    var onVocalChunkCommitted: ((_ startFrame: Int, _ vocL: [Float], _ vocR: [Float], _ count: Int) -> Void)?

    init(
        totalFrames: Int,
        chunkStarts: [Int],
        chunkGenLen: Int,
        chunkOverlap: Int,
        chunkStep: Int,
        fadeIn: [Float],
        fadeOut: [Float],
        initialFocusSec: Double = 0,
        enableBackpressure: Bool = false
    ) {
        self.totalFrames = max(0, totalFrames)
        self.chunkStarts = chunkStarts
        self.chunkGenLen = chunkGenLen
        self.chunkOverlap = chunkOverlap
        self.chunkStep = max(1, chunkStep)
        self.instL = [Float](repeating: 0, count: self.totalFrames)
        self.instR = [Float](repeating: 0, count: self.totalFrames)
        self.vocL = [Float](repeating: 0, count: self.totalFrames)
        self.vocR = [Float](repeating: 0, count: self.totalFrames)
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        let clampedFocus = min(max(0, Int(initialFocusSec * 44_100.0)), max(0, self.totalFrames - 1))
        self.meta = OSAllocatedUnfairLock(initialState: MetaState(
            chunkReady: [Bool](repeating: false, count: chunkStarts.count),
            completedChunks: 0,
            activeFrames: self.totalFrames,
            focusFrame: clampedFocus,
            seekGeneration: 1,
            vocalBlend: 0.0,
            playbackGateOpen: false,
            backpressureEnabled: enableBackpressure
        ))
    }

    func setPausedForReview(_ paused: Bool) {
        let changed = meta.withLock { st -> Bool in
            let diff = st.pausedForReview != paused
            st.pausedForReview = paused
            return diff
        }
        if changed && !paused { signalDemand() }
    }

    var isPlaybackGateOpen: Bool {
        get { meta.withLock { $0.playbackGateOpen } }
        set { meta.withLock { $0.playbackGateOpen = newValue } }
    }

    var muteOriginalFallbackWhenUnready: Bool {
        get { meta.withLock { $0.muteOriginalFallbackWhenUnready } }
        set { meta.withLock { $0.muteOriginalFallbackWhenUnready = newValue } }
    }

    var currentSeekGeneration: UInt64 {
        meta.withLock { $0.seekGeneration }
    }

    var isBackpressureThrottled: Bool {
        meta.withLock { $0.isThrottled }
    }

    func setBackpressureEnabled(_ enabled: Bool) {
        meta.withLock { st in
            st.backpressureEnabled = enabled
            if !enabled { st.isThrottled = false }
        }
        signalDemand()
    }

    var isCancelled: Bool {
        meta.withLock { $0.isCancelled }
    }

    func cancel() {
        meta.withLock { st in
            st.isCancelled = true
            st.isThrottled = false
        }
        signalDemand()
    }

    private func signalDemand() {
        demandCond.lock()
        demandCond.broadcast()
        demandCond.unlock()
    }

    func finalizeActualFrameCount(_ actualFrames: Int) {
        let clamped = max(0, min(totalFrames, actualFrames))
        meta.withLock { st in
            st.activeFrames = clamped
            for idx in 0..<chunkStarts.count where chunkStarts[idx] >= clamped && !st.chunkReady[idx] {
                st.chunkReady[idx] = true
                st.completedChunks += 1
            }
        }
        signalDemand()
    }

    func startChunkIndex(for sec: Double) -> Int {
        guard !chunkStarts.isEmpty else { return 0 }
        let frame = min(max(0, Int(sec * Double(sampleRate))), max(0, totalFrames - 1))
        return min(chunkStarts.count - 1, max(0, frame / chunkStep))
    }

    func currentFocusChunkIndex() -> Int {
        guard !chunkStarts.isEmpty else { return 0 }
        return meta.withLock { st in
            min(chunkStarts.count - 1, max(0, st.focusFrame / chunkStep))
        }
    }

    func isChunkReady(_ index: Int) -> Bool {
        guard index >= 0 && index < chunkStarts.count else { return false }
        return meta.withLock { $0.chunkReady[index] }
    }

    func contiguousReadyCount(from startIdx: Int) -> Int {
        guard !chunkStarts.isEmpty else { return 0 }
        let s = min(chunkStarts.count - 1, max(0, startIdx))
        return meta.withLock { st in
            var count = 0
            for idx in s..<chunkStarts.count {
                if st.chunkReady[idx] { count += 1 } else { break }
            }
            return count
        }
    }

    /// Continuous guide vocal blend: `0.0` = pure accompaniment, `1.0` = full original.
    var vocalBlend: Float {
        get { meta.withLock { $0.vocalBlend } }
        set {
            let clamped = max(0, min(1, newValue))
            meta.withLock { $0.vocalBlend = clamped }
        }
    }

    var preferOriginal: Bool {
        get { meta.withLock { $0.vocalBlend >= 0.99 } }
        set { meta.withLock { $0.vocalBlend = newValue ? 1.0 : 0.0 } }
    }

    var completedCount: Int { meta.withLock { $0.completedChunks } }
    var totalChunkCount: Int { chunkStarts.count }

    /// Explicit user seek: bumps atomic `seekGeneration`, moves focus, and wakes the worker immediately.
    func notifySeek(frame: Int) {
        let clamped = min(max(0, frame), max(0, totalFrames - 1))
        meta.withLock { st in
            st.focusFrame = clamped
            st.seekGeneration &+= 1
            st.isThrottled = false
        }
        signalDemand()
    }

    func notifyPlaybackFrame(_ frame: Int) {
        let clamped = min(max(0, frame), max(0, totalFrames - 1))
        let shouldWake = meta.withLock { st -> Bool in
            st.focusFrame = clamped
            if !st.isThrottled { return false }
            let aheadSec = contiguousAheadSecondsLocked(st)
            if aheadSec < st.leadAheadLowSec {
                st.isThrottled = false
                return true
            }
            return false
        }
        if shouldWake { signalDemand() }
    }

    private func contiguousAheadSecondsLocked(_ st: MetaState) -> Double {
        let n = chunkStarts.count
        guard n > 0 else { return 0 }
        let curIdx = min(n - 1, max(0, st.focusFrame / chunkStep))
        var coveredEnd = st.focusFrame
        if curIdx > 0 && st.chunkReady[curIdx - 1] {
            coveredEnd = max(coveredEnd, min(st.activeFrames, chunkStarts[curIdx - 1] + chunkGenLen))
        }
        for idx in curIdx..<n {
            if st.chunkReady[idx] {
                coveredEnd = max(coveredEnd, min(st.activeFrames, chunkStarts[idx] + chunkGenLen))
            } else {
                break
            }
        }
        return Double(max(0, coveredEnd - st.focusFrame)) / Double(sampleRate)
    }

    func contiguousAheadSeconds() -> Double {
        meta.withLock { contiguousAheadSecondsLocked($0) }
    }

    func isForwardReadyToEnd() -> Bool {
        let n = chunkStarts.count
        guard n > 0 else { return true }
        return meta.withLock { st in
            let curIdx = min(n - 1, max(0, st.focusFrame / chunkStep))
            for idx in curIdx..<n where !st.chunkReady[idx] {
                return false
            }
            return true
        }
    }

    func pickNextChunkIndex() -> Int? {
        pickNextChunkNow()?.index
    }

    private func pickNextChunkNow() -> ChunkPick? {
        guard !chunkStarts.isEmpty else { return nil }
        return meta.withLock { st -> ChunkPick? in
            if st.isCancelled { return nil }
            let n = chunkStarts.count
            let curIdx = min(n - 1, max(0, st.focusFrame / chunkStep))
            for idx in curIdx..<n where !st.chunkReady[idx] {
                return ChunkPick(index: idx, generation: st.seekGeneration)
            }
            for idx in 0..<curIdx where !st.chunkReady[idx] {
                return ChunkPick(index: idx, generation: st.seekGeneration)
            }
            return nil
        }
    }

    /// Picks the next chunk with lead-ahead backpressure support. When normal playback has already
    /// separated >= 40s ahead of `focusFrame`, sleeps cleanly on `demandCond` until playhead advances
    /// (< 28s ahead), user seeks, recording/export disables backpressure, or cancellation occurs.
    func pickNextChunkOrWait(maxWaitSec: Double = 0.25) -> ChunkPick? {
        guard !chunkStarts.isEmpty else { return nil }
        while true {
            if Task.isCancelled { return nil }
            enum Action {
                case pick(ChunkPick)
                case done
                case sleep
            }
            let action: Action = meta.withLock { st in
                if st.isCancelled { return .done }
                let n = chunkStarts.count
                let curIdx = min(n - 1, max(0, st.focusFrame / chunkStep))

                var nextForward: Int? = nil
                for idx in curIdx..<n where !st.chunkReady[idx] {
                    nextForward = idx
                    break
                }
                var nextWrap: Int? = nil
                if nextForward == nil {
                    for idx in 0..<curIdx where !st.chunkReady[idx] {
                        nextWrap = idx
                        break
                    }
                }
                if nextForward == nil && nextWrap == nil {
                    st.isThrottled = false
                    return .done
                }

                if st.pausedForReview {
                    return .sleep
                }

                if st.backpressureEnabled && st.playbackGateOpen {
                    let aheadSec = contiguousAheadSecondsLocked(st)
                    let threshold = st.isThrottled ? st.leadAheadLowSec : st.leadAheadHighSec
                    if nextForward != nil && aheadSec >= threshold {
                        st.isThrottled = true
                        return .sleep
                    }
                }
                st.isThrottled = false
                let target = nextForward ?? nextWrap!
                return .pick(ChunkPick(index: target, generation: st.seekGeneration))
            }

            switch action {
            case .pick(let p):
                return p
            case .done:
                return nil
            case .sleep:
                demandCond.lock()
                demandCond.wait(until: Date(timeIntervalSinceNow: maxWaitSec))
                demandCond.unlock()
            }
        }
    }

    func commitChunk(
        idx: Int,
        chunkInstL: [Float],
        chunkInstR: [Float],
        chunkVocL: [Float],
        chunkVocR: [Float],
        writeCount: Int
    ) {
        guard idx >= 0 && idx < chunkStarts.count else { return }
        let start = chunkStarts[idx]
        let count = min(writeCount, min(chunkGenLen, min(chunkInstL.count, min(chunkInstR.count, min(chunkVocL.count, min(chunkVocR.count, totalFrames - start))))))
        guard count > 0 else { return }

        let lastIdx = chunkStarts.count - 1
        let rightRampStart = chunkGenLen - chunkOverlap
        let (leftReady, rightReady) = meta.withLock { st in
            (idx > 0 && st.chunkReady[idx - 1], idx < lastIdx && st.chunkReady[idx + 1])
        }

        let leftLen = (idx > 0) ? min(chunkOverlap, count) : 0
        stemSnapshotLock.lock()
        if leftLen > 0 {
            if leftReady {
                for i in 0..<leftLen {
                    let fi = fadeIn[i], fo = fadeOut[i]
                    let dst = start + i
                    instL[dst] = min(1, max(-1, instL[dst] * fo + chunkInstL[i] * fi))
                    instR[dst] = min(1, max(-1, instR[dst] * fo + chunkInstR[i] * fi))
                    vocL[dst] = min(1, max(-1, vocL[dst] * fo + chunkVocL[i] * fi))
                    vocR[dst] = min(1, max(-1, vocR[dst] * fo + chunkVocR[i] * fi))
                }
            } else {
                for i in 0..<leftLen {
                    let dst = start + i
                    instL[dst] = min(1, max(-1, chunkInstL[i]))
                    instR[dst] = min(1, max(-1, chunkInstR[i]))
                    vocL[dst] = min(1, max(-1, chunkVocL[i]))
                    vocR[dst] = min(1, max(-1, chunkVocR[i]))
                }
            }
        }

        let midStart = leftLen
        let midEnd = (idx < lastIdx) ? min(rightRampStart, count) : count
        if midEnd > midStart {
            for i in midStart..<midEnd {
                let dst = start + i
                instL[dst] = min(1, max(-1, chunkInstL[i]))
                instR[dst] = min(1, max(-1, chunkInstR[i]))
                vocL[dst] = min(1, max(-1, chunkVocL[i]))
                vocR[dst] = min(1, max(-1, chunkVocR[i]))
            }
        }

        if idx < lastIdx && count > rightRampStart {
            if rightReady {
                for i in rightRampStart..<count {
                    let j = i - rightRampStart
                    let fi = fadeIn[j], fo = fadeOut[j]
                    let dst = start + i
                    instL[dst] = min(1, max(-1, chunkInstL[i] * fo + instL[dst] * fi))
                    instR[dst] = min(1, max(-1, chunkInstR[i] * fo + instR[dst] * fi))
                    vocL[dst] = min(1, max(-1, chunkVocL[i] * fo + vocL[dst] * fi))
                    vocR[dst] = min(1, max(-1, chunkVocR[i] * fo + vocR[dst] * fi))
                }
            } else {
                for i in rightRampStart..<count {
                    let dst = start + i
                    instL[dst] = min(1, max(-1, chunkInstL[i]))
                    instR[dst] = min(1, max(-1, chunkInstR[i]))
                    vocL[dst] = min(1, max(-1, chunkVocL[i]))
                    vocR[dst] = min(1, max(-1, chunkVocR[i]))
                }
            }
        }
        stemSnapshotLock.unlock()

        meta.withLock { st in
            if !st.chunkReady[idx] {
                st.chunkReady[idx] = true
                st.completedChunks += 1
            }
        }
        if let cb = onVocalChunkCommitted {
            cb(start, chunkVocL, chunkVocR, count)
        }
    }

    /// Blends live accompaniment into `AVPlayer`'s `MTAudioProcessingTap` source buffer in-place
    /// with a click-free 30 ms `orig <-> inst` crossfade. Returns `true` when temporarily falling back
    /// to original audio while waiting for the playhead's chunk to finish computing.
    func blendInto(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        isInterleaved: Bool,
        frameCount: Int,
        startSec: Double,
        outputSampleRate: Double,
        blendMix: inout Float
    ) -> Bool {
        guard totalFrames > 0, frameCount > 0, outputSampleRate > 0, startSec.isFinite, startSec >= 0 else { return false }
        let sr = Double(sampleRate)
        let scaledStart = startSec * sr
        guard scaledStart.isFinite, scaledStart < Double(totalFrames) else { return false }
        let startFrame = max(0, Int(scaledStart.rounded()))
        guard startFrame < totalFrames else { return false }

        let endSec = startSec + Double(frameCount - 1) / outputSampleRate
        let scaledEnd = min(Double(totalFrames - 1), max(scaledStart, endSec * sr))
        let endFrame = min(totalFrames - 1, max(startFrame, Int(scaledEnd.rounded())))

        let (blend, ready, shouldWake, muteFallback) = meta.withLock { st -> (Float, Bool, Bool, Bool) in
            let n = chunkStarts.count
            let idx0 = n > 0 ? min(n - 1, max(0, startFrame / chunkStep)) : 0
            let idx1 = n > 0 ? min(n - 1, max(0, endFrame / chunkStep)) : 0
            let r0 = n > 0 && (st.chunkReady[idx0] || (idx0 > 0 && st.chunkReady[idx0 - 1] && startFrame < chunkStarts[idx0 - 1] + chunkGenLen))
            let r1 = n > 0 && ((idx1 == idx0) ? r0 : (st.chunkReady[idx1] || (idx1 > 0 && st.chunkReady[idx1 - 1] && endFrame < chunkStarts[idx1 - 1] + chunkGenLen)))
            // Anchor focus strictly at the live playhead (`startFrame`). `pickNextChunkNow` already
            // scans forward for the first uncomputed chunk from `curIdx..<n`; adding a fixed +1.5s
            // lead-ahead leaps OVER Chunk 1 whenever `chunkStep` (1.103s) < 1.5s, flashing original vocals!
            st.focusFrame = startFrame
            var wake = false
            if st.isThrottled && contiguousAheadSecondsLocked(st) < st.leadAheadLowSec {
                st.isThrottled = false
                wake = true
            }
            let b = st.vocalBlend
            let mf = st.muteOriginalFallbackWhenUnready
            if b >= 0.995 { return (1.0, false, wake, mf) }
            if !st.playbackGateOpen { return (b, false, wake, mf) }
            guard n > 0 else { return (b, false, wake, mf) }
            return (b, r0 && r1, wake, mf)
        }
        if shouldWake { signalDemand() }

        if !ready && muteFallback && blend < 0.99 {
            // Active recording: mute uncomputed chunk instead of leaking raw original singer vocals into mic!
            let abl = UnsafeMutableAudioBufferListPointer(bufferList)
            for buf in abl {
                if let ptr = buf.mData, buf.mDataByteSize > 0 {
                    memset(ptr, 0, Int(buf.mDataByteSize))
                }
            }
            blendMix = 0.0
            return true
        }

        // `m` is instrumental share: 1.0 = pure inst, 0.0 = pure orig.
        let targetMix: Float = ready ? (1.0 - blend) : 0.0
        let fadeStep: Float = 1.0 / max(1.0, Float(0.030 * outputSampleRate))
        var m = blendMix

        if targetMix <= 0.0001 && m <= 0.0001 {
            blendMix = 0.0
            return blend < 0.99 && !ready
        }

        let sameRate = abs(outputSampleRate - sr) < 1.0
        let stepRatio = sr / outputSampleRate
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !abl.isEmpty else { return false }

        if isInterleaved {
            guard let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return false }
            let ch = max(1, Int(abl[0].mNumberChannels))
            for i in 0..<frameCount {
                if m < targetMix { m = min(targetMix, m + fadeStep) }
                else if m > targetMix { m = max(targetMix, m - fadeStep) }
                let (il, ir) = sampleAt(index: i, startSec: startSec, startFrame: startFrame, sameRate: sameRate, stepRatio: stepRatio)
                let inv = 1.0 - m
                let base = i * ch
                ptr[base] = ptr[base] * inv + il * m
                if ch >= 2 {
                    ptr[base + 1] = ptr[base + 1] * inv + ir * m
                }
            }
        } else {
            guard let p0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return false }
            let p1 = abl.count >= 2 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
            for i in 0..<frameCount {
                if m < targetMix { m = min(targetMix, m + fadeStep) }
                else if m > targetMix { m = max(targetMix, m - fadeStep) }
                let (il, ir) = sampleAt(index: i, startSec: startSec, startFrame: startFrame, sameRate: sameRate, stepRatio: stepRatio)
                let inv = 1.0 - m
                if let p1 {
                    p0[i] = p0[i] * inv + il * m
                    p1[i] = p1[i] * inv + ir * m
                } else {
                    let monoInst = 0.5 * (il + ir)
                    p0[i] = p0[i] * inv + monoInst * m
                }
            }
        }
        blendMix = m
        return blend < 0.99 && !ready
    }

    @inline(__always)
    private func sampleAt(index i: Int, startSec: Double, startFrame: Int, sameRate: Bool, stepRatio: Double) -> (Float, Float) {
        if sameRate {
            let f = startFrame + i
            if f >= 0 && f < totalFrames {
                return (instL[f], instR[f])
            }
            return (0, 0)
        }
        let pos = startSec * Double(sampleRate) + Double(i) * stepRatio
        let i0 = Int(floor(pos))
        if i0 < 0 || i0 >= totalFrames { return (0, 0) }
        let i1 = min(totalFrames - 1, i0 + 1)
        let frac = Float(pos - Double(i0))
        let il = instL[i0] + (instL[i1] - instL[i0]) * frac
        let ir = instR[i0] + (instR[i1] - instR[i0]) * frac
        return (il, ir)
    }

    func snapshotStems(upToSec: Double) -> (instL: [Float], instR: [Float], vocL: [Float], vocR: [Float])? {
        let (active, hasAny) = meta.withLock { ($0.activeFrames, $0.completedChunks > 0) }
        guard hasAny, active > 0 else { return nil }
        let want = min(active, max(sampleRate, Int(ceil(max(1.0, upToSec) * Double(sampleRate)))))
        guard want > 0 else { return nil }
        stemSnapshotLock.lock()
        defer { stemSnapshotLock.unlock() }
        return (
            Array(instL.prefix(want)),
            Array(instR.prefix(want)),
            Array(vocL.prefix(want)),
            Array(vocR.prefix(want))
        )
    }

    func finalStems() -> (instL: [Float], instR: [Float], vocL: [Float], vocR: [Float]) {
        let active = meta.withLock { $0.activeFrames }
        stemSnapshotLock.lock()
        defer { stemSnapshotLock.unlock() }
        if active < totalFrames {
            return (
                Array(instL.prefix(active)),
                Array(instR.prefix(active)),
                Array(vocL.prefix(active)),
                Array(vocR.prefix(active))
            )
        }
        return (instL, instR, vocL, vocR)
    }
}

enum AccompanimentExtractor {
    struct Progress: Sendable, Equatable {
        enum Phase: Sendable, Equatable {
            case downloadingModel, preparingModel, loadingModel, separating, saving
        }

        let phase: Phase
        let completed: Int?
        let total: Int?
        let remainingSeconds: Double?

        var fraction: Double? {
            guard let completed, let total, total > 0 else { return nil }
            return Double(completed) / Double(total)
        }
    }

    struct ModelLocation: Sendable {
        let destination: URL
        let installed: URL?
    }

    enum Model: String, CaseIterable {
        case hqKaraoke = "高品质带和声"
        case hqInst = "高品质不带和声"
        case fastRoformer = "极速消人声"

        var isSupported: Bool { true }
        var isBundled: Bool { true }

        var resourceName: String {
            switch self {
            case .hqKaraoke, .hqInst: "HQMusetric"
            case .fastRoformer: "KTakeRoFormerTiny"
            }
        }

        var primaryIsVocals: Bool {
            switch self {
            case .hqKaraoke: true      // Musetric Duality-Kara2-Student (Apache-2.0, dual outputs: vocals + backing -> karaoke = mix - vocals + backing)
            case .hqInst: false        // Musetric Duality-Kara2-Student (Apache-2.0, dual outputs -> pure inst = mix - vocals)
            case .fastRoformer: true   // KTakeRoFormer Medium/Tiny (vocals_mask -> mix - vocals = pure instrumental)
            }
        }

        var downloadSize: String {
            switch self {
            case .hqKaraoke: "已内置（约 222 MB · 双轨共用）"
            case .hqInst: "已内置（约 222 MB · 双轨共用）"
            case .fastRoformer: "已内置（智能加速）"
            }
        }
    }

    private static let sampleRate = 44_100
    // 2048/441 Unified Dual-Track Musetric Mel-Band RoFormer (150 frames ≈ 1.490s zero-wait window, Apache-2.0)
    private static let nFft = 2048
    private static let hopLength = 441
    private static let dimF = 1025
    private static let dimT = 150
    private static let chunkSamples = (dimT - 1) * hopLength // 65,709 samples (~1.490s)
    private static let overlapSamples = chunkSamples / 4     // 25% raised-cosine overlap-add (~0.372s)

    // 4096/2048/512 Dual-FFT KTakeRoFormerTinyL v3-2K 1.5s (encrypted CoreML W8A16, 128 frames ≈ 1.474s)
    private static let fastHop = 512
    private static let fastFrames = 128
    private static let fastChunkSamples = (fastFrames - 1) * fastHop // 65,024 samples (~1.474s)
    private static let fastModelFft = 4096
    private static let fastMaskFft = 2048
    private static let fastModelBins = fastModelFft / 2 + 1  // 2049
    private static let fastMaskBins = fastMaskFft / 2 + 1    // 1025
    private static let fastProgOverlapSamples = 16_384       // 32 frames (25% overlap, ~0.372s) raised-cosine
    private static let fastOfflineStepSamples = 32_768       // 64 frames (50% overlap, ~0.743s step)
    private static let fastOfflineMarginSamples = 4_096      // 8 frames (~0.093s) edge-trim margin

    enum FastModelTier: String, Sendable {
        case medium
        case tiny
    }

    private static let fastModelCacheCond = NSCondition()
    nonisolated(unsafe) private static var cachedFastModelPath: String?
    nonisolated(unsafe) private static var cachedFastModel: (model: MLModel, label: String, tier: FastModelTier, runMs: Double)?
    nonisolated(unsafe) private static var cachedTinyModel: (model: MLModel, label: String, runMs: Double)?
    nonisolated(unsafe) private static var cachedHQModel: (path: String, model: MLModel, runMs: Double)?
    nonisolated(unsafe) private static var fastModelLoadInFlight = false
    nonisolated(unsafe) private static var mediumDisabledForProcess = false
    private static let mediumMinRamBytes: UInt64 = 6_000_000_000
    private static let mediumMaxOfflineChunkMs: Double = 260.0
    private static let mediumMaxLiveChunkMs: Double = 160.0
    private static let hqRealtimeMinRamBytes: UInt64 = 8_000_000_000
    private static let hqRealtimeMaxFirstSwitchMs: Double = 700.0 // Strict cold load+infer <= 700ms (or resident GPU runMs <= 260ms)
    private static let hqRealtimeMaxResidentRunMs: Double = 260.0
    private static let hqProbeDefaultsKey = "ktake.hw.hqKaraokeRealtimeProbeV3"
    nonisolated(unsafe) private static var hqRealtimeDisabledForProcess = false

    private static func currentHardwareSignature() -> String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let ramGB = ProcessInfo.processInfo.physicalMemory / 1_000_000_000
        let cores = ProcessInfo.processInfo.processorCount
        return "\(arch)-\(ramGB)GB-\(cores)C"
    }

    private static func cachedHqKaraokeProbe() -> (ms: Double, resident: Bool)? {
        guard let dict = QAEnvironment.defaults.dictionary(forKey: hqProbeDefaultsKey),
              let sig = dict["sig"] as? String, sig == currentHardwareSignature(),
              let ms = dict["ms"] as? Double, ms.isFinite, ms > 0 else {
            return nil
        }
        let resident = (dict["resident"] as? Bool) ?? false
        return (ms, resident)
    }

    static func recordHqKaraokeMeasuredChunkMs(_ ms: Double, resident: Bool = false) {
        guard ms.isFinite, ms > 0 else { return }
        if !resident && ms > hqRealtimeMaxFirstSwitchMs * 1.15 {
            hqRealtimeDisabledForProcess = true
        }
        QAEnvironment.defaults.set(
            ["sig": currentHardwareSignature(), "ms": ms, "resident": resident],
            forKey: hqProbeDefaultsKey
        )
    }

    /// Speed-first conservative auto selector: auto-picks `.hqKaraoke` (Musetric 1.49s unified dual-track,
    /// caching `.hqInst` in the same pass) when RAM >= 8 GB and verified resident GPU runMs <= 260 ms
    /// (0 ms click-to-switch load) or cold `loadMs + chunkMs <= 700 ms`; otherwise uses resident `.fastRoformer`.
    static func recommendedAutoLiveModel() -> Model {
        guard !hqRealtimeDisabledForProcess,
              ProcessInfo.processInfo.physicalMemory >= hqRealtimeMinRamBytes,
              bundledCoreMLURL(for: .hqKaraoke) != nil else {
            return .fastRoformer
        }
        if let probe = cachedHqKaraokeProbe() {
            let budget = probe.resident ? hqRealtimeMaxResidentRunMs : hqRealtimeMaxFirstSwitchMs
            return probe.ms <= budget ? .hqKaraoke : .fastRoformer
        }
        return .fastRoformer
    }

    private static func loadHQCoreML(from weights: URL) throws -> MLModel {
        fastModelCacheCond.lock()
        let hit = (cachedHQModel?.path == weights.path) ? cachedHQModel?.model : nil
        fastModelCacheCond.unlock()
        if let hit {
            return hit
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let loaded = try MLModel(contentsOf: weights, configuration: cfg)
        return loaded
    }

    private static func probeHqKaraokeCapabilityOnceIfNeeded() {
        guard !hqRealtimeDisabledForProcess,
              ProcessInfo.processInfo.physicalMemory >= hqRealtimeMinRamBytes,
              let hqURL = bundledCoreMLURL(for: .hqKaraoke) else { return }
        if let prev = cachedHqKaraokeProbe(), !prev.resident && prev.ms > hqRealtimeMaxFirstSwitchMs {
            // Previously probed device could not run Musetric in real-time; skip re-warming on launch.
            return
        }
        fastModelCacheCond.lock()
        let alreadyHot = (cachedHQModel?.path == hqURL.path)
        fastModelCacheCond.unlock()
        if alreadyHot { return }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let tLoad0 = CFAbsoluteTimeGetCurrent()
        guard let hqModel = try? MLModel(contentsOf: hqURL, configuration: cfg) else {
            hqRealtimeDisabledForProcess = true
            return
        }
        let loadMs = (CFAbsoluteTimeGetCurrent() - tLoad0) * 1000.0
        let probe = warmupAndProbeCoreML(hqModel)
        if probe.finite, probe.runMs.isFinite, probe.runMs > 0 {
            let keepResident = probe.runMs <= hqRealtimeMaxResidentRunMs
            if keepResident {
                fastModelCacheCond.lock()
                cachedHQModel = (hqURL.path, hqModel, probe.runMs)
                fastModelCacheCond.unlock()
                recordHqKaraokeMeasuredChunkMs(probe.runMs, resident: true)
                fputs(String(format: "[KTake] HQMusetric V3 probe: load=%.0fms infer=%.0fms (resident=true, auto=hqKaraoke)\n",
                             loadMs, probe.runMs), stderr)
            } else {
                let totalMs = loadMs + probe.runMs
                recordHqKaraokeMeasuredChunkMs(totalMs, resident: false)
                fputs(String(format: "[KTake] HQMusetric V3 probe: load=%.0fms + infer=%.0fms = %.0fms (resident=false, auto=%@)\n",
                             loadMs, probe.runMs, totalMs, totalMs <= hqRealtimeMaxFirstSwitchMs ? "hqKaraoke" : "fastRoformer"), stderr)
            }
        } else {
            hqRealtimeDisabledForProcess = true
            recordHqKaraokeMeasuredChunkMs(99_999.0, resident: false)
        }
    }

    static func bundledCoreMLURL(for model: Model) -> URL? {
        if model == .fastRoformer {
            return bundledFastRoformerMediumURL() ?? bundledFastRoformerTinyURL()
        }
        if let url = Bundle.main.url(forResource: model.resourceName, withExtension: "mlmodelc") {
            return url
        }
        // Fallback for local CLI / dev runs outside an .app bundle
        let devCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/\(model.resourceName).mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: devCandidate.path) {
            return devCandidate
        }
        return nil
    }

    static func bundledFastRoformerMediumURL() -> URL? {
        if let url = Bundle.main.url(forResource: "KTakeRoFormerMedium", withExtension: "ktm") {
            return url
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let devKtm = cwd.appendingPathComponent("Resources/KTakeRoFormerMedium.ktm")
        if FileManager.default.fileExists(atPath: devKtm.path) {
            return devKtm
        }
        return nil
    }

    static func bundledFastRoformerTinyURL() -> URL? {
        if let url = Bundle.main.url(forResource: "KTakeRoFormerTiny", withExtension: "ktm") {
            return url
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let devKtm = cwd.appendingPathComponent("Resources/KTakeRoFormerTiny.ktm")
        if FileManager.default.fileExists(atPath: devKtm.path) {
            return devKtm
        }
        return nil
    }

    static func modelLocation(for model: Model, engineDirectory: URL, modelDirectory: URL?) throws -> ModelLocation {
        guard let bundled = bundledCoreMLURL(for: model) else {
            let ext = model == .fastRoformer ? "ktm" : "mlmodelc"
            throw AppFailure(message: "安装包缺少内置伴奏模型（\(model.resourceName).\(ext)）。")
        }
        return ModelLocation(destination: bundled, installed: bundled)
    }

    static func downloadModel(_ model: Model, to destination: URL, engineDirectory: URL,
                              status: @escaping @Sendable (String) -> Void) async throws {
        // All 3 CoreML models are bundled offline and require no download.
    }

    struct StemEncodingProfile: Equatable, Sendable {
        enum Tier: String, Sendable {
            case lossless
            case highLossy
            case standardLossy
        }
        let tier: Tier
        let fileExtension: String // "flac" | "m4a" | "wav"
        let backingBitrateBps: Int
        let vocalBitrateBps: Int

        static let lossless = StemEncodingProfile(tier: .lossless, fileExtension: "flac", backingBitrateBps: 0, vocalBitrateBps: 0)
        static let highLossy = StemEncodingProfile(tier: .highLossy, fileExtension: "m4a", backingBitrateBps: 256_000, vocalBitrateBps: 160_000)
        static let standardLossy = StemEncodingProfile(tier: .standardLossy, fileExtension: "m4a", backingBitrateBps: 192_000, vocalBitrateBps: 128_000)
        static let wavFallback = StemEncodingProfile(tier: .lossless, fileExtension: "wav", backingBitrateBps: 0, vocalBitrateBps: 0)

        private static let losslessExts: Set<String> = ["flac", "wav", "aif", "aiff", "alac", "caf"]
        private static let videoExts: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]

        static func choose(for sourceURL: URL?, durationSec: Double? = nil, sizeBytesOverride: Int64? = nil) -> StemEncodingProfile {
            let ext = sourceURL?.pathExtension.lowercased() ?? ""
            if losslessExts.contains(ext) { return .lossless }
            if videoExts.contains(ext) { return .highLossy }
            let sizeBytes: Int64
            if let override = sizeBytesOverride, override > 0 {
                sizeBytes = override
            } else if let url = sourceURL,
                      let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
                      let sz = vals.fileSize, sz > 0 {
                sizeBytes = Int64(sz)
            } else {
                sizeBytes = 0
            }
            var resolvedDuration = durationSec ?? 0
            if !(resolvedDuration.isFinite && resolvedDuration >= 1.0),
               let url = sourceURL,
               let af = try? AVAudioFile(forReading: url),
               af.processingFormat.sampleRate > 0 {
                resolvedDuration = Double(af.length) / af.processingFormat.sampleRate
            }
            if sizeBytes > 0, resolvedDuration.isFinite, resolvedDuration >= 1.0 {
                let kbps = (Double(sizeBytes) * 8.0) / (resolvedDuration * 1000.0)
                if kbps >= 500.0 { return .lossless }
                if kbps >= 224.0 { return .highLossy }
                return .standardLossy
            }
            return .highLossy
        }
    }

    static func referenceVocalURL(for accompaniment: URL) -> URL {
        let base = accompaniment.deletingPathExtension()
        let ext = accompaniment.pathExtension.lowercased()
        let preferred = ["m4a", "flac", "wav"].contains(ext) ? ext : "wav"
        let fm = FileManager.default
        let primary = base.appendingPathExtension("vocals").appendingPathExtension(preferred)
        if fm.fileExists(atPath: primary.path) { return primary }
        for alt in ["m4a", "flac", "wav"] where alt != preferred {
            let cand = base.appendingPathExtension("vocals").appendingPathExtension(alt)
            if fm.fileExists(atPath: cand.path) { return cand }
        }
        return primary
    }

    static func removeAllReferenceVocals(for accompaniment: URL) {
        let base = accompaniment.deletingPathExtension()
        let fm = FileManager.default
        for ext in ["m4a", "flac", "wav"] {
            let cand = base.appendingPathExtension("vocals").appendingPathExtension(ext)
            try? fm.removeItem(at: cand)
        }
    }

    static func convertAudioToStereo44kWav(source: URL, destination: URL) throws {
        let (left, right) = try decodeStereo44k(url: source)
        guard !left.isEmpty else {
            throw AppFailure(message: "MVSEP 下载的音轨为空。")
        }
        try writeStereoWav(left: left, right: right, to: destination)
    }

    static func convertAudioToAdaptiveStem(source: URL, destination: URL, profile: StemEncodingProfile, isVocal: Bool) throws -> URL {
        let (left, right) = try decodeStereo44k(url: source)
        guard !left.isEmpty else {
            throw AppFailure(message: "MVSEP 下载的音轨为空。")
        }
        return try writeAdaptiveStem(left: left, right: right, to: destination, profile: profile, isVocal: isVocal)
    }

    static func extract(source: URL, destination: URL, companionDestination: URL? = nil, engineDirectory: URL, model: Model, weights: URL,
                        progress: @escaping @MainActor @Sendable (Progress) -> Void = { _ in },
                        status: @escaping @Sendable (String) -> Void) async throws {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            await progress(.init(phase: .preparingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在解码「\(source.deletingPathExtension().lastPathComponent)」…")

            let (mixL, mixR) = try decodeStereo44k(url: source)
            let nFrames = mixL.count
            guard nFrames > 0 else {
                throw AppFailure(message: "输入音频为空，无法提取伴奏。")
            }

            try Task.checkCancellation()
            await progress(.init(phase: .loadingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在加载「\(model.rawValue)」本地 AI 模型…")

            let instL: [Float]
            let instR: [Float]
            let vocL: [Float]
            let vocR: [Float]
            var companionStems: ([Float], [Float], [Float], [Float])? = nil

            if model == .fastRoformer {
                (instL, instR, vocL, vocR) = try await runFastRoformer(
                    mixL: mixL,
                    mixR: mixR,
                    weights: weights,
                    progress: progress,
                    status: status
                )
            } else {
                let res = try await runRoformer2048(
                    mixL: mixL,
                    mixR: mixR,
                    model: model,
                    weights: weights,
                    progress: progress,
                    status: status
                )
                (instL, instR, vocL, vocR) = (res.instL, res.instR, res.vocL, res.vocR)
                companionStems = res.companion
            }

            try Task.checkCancellation()
            await progress(.init(phase: .saving, completed: 1, total: 1, remainingSeconds: 0))
            status("正在写入伴奏与参考人声…")

            let profile = StemEncodingProfile.choose(for: source, durationSec: Double(nFrames) / Double(sampleRate))
            let hasComp = companionDestination != nil && companionStems != nil
            let writePrimaryVocals = !(hasComp && model == .hqInst)
            try writeStemPairAtomically(instL: instL, instR: instR, vocL: writePrimaryVocals ? vocL : nil, vocR: writePrimaryVocals ? vocR : nil, to: destination, profile: profile)
            if let compDest = companionDestination, let (cInstL, cInstR, cVocL, cVocR) = companionStems {
                let writeCompVocals = (model == .hqInst) // companion is hqKaraoke -> keep single shared vocals there
                try? writeStemPairAtomically(instL: cInstL, instR: cInstR, vocL: writeCompVocals ? cVocL : nil, vocR: writeCompVocals ? cVocR : nil, to: compDest, profile: profile)
            }
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func writeStemPairAtomically(
        instL: [Float],
        instR: [Float],
        vocL: [Float]?,
        vocR: [Float]?,
        to destination: URL,
        profile: StemEncodingProfile = .wavFallback
    ) throws {
        let files = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetExt = destination.pathExtension.lowercased()
        let effectiveExt = ["m4a", "flac", "wav"].contains(targetExt) ? targetExt : profile.fileExtension
        let effectiveProfile = effectiveExt == profile.fileExtension
            ? profile
            : (effectiveExt == "flac" ? .lossless : (effectiveExt == "m4a" ? .highLossy : .wavFallback))
        let tmpInst = dir.appendingPathComponent(".tmp-\(UUID().uuidString).\(effectiveExt)")
        let tmpVoc = dir.appendingPathComponent(".tmp-\(UUID().uuidString).voc.\(effectiveExt)")
        defer {
            try? files.removeItem(at: tmpInst)
            try? files.removeItem(at: tmpVoc)
        }
        let actualTmpInst = try writeAdaptiveStem(left: instL, right: instR, to: tmpInst, profile: effectiveProfile, isVocal: false)
        let finalDest = actualTmpInst.pathExtension.lowercased() == destination.pathExtension.lowercased()
            ? destination
            : destination.deletingPathExtension().appendingPathExtension(actualTmpInst.pathExtension)
        if files.fileExists(atPath: finalDest.path) {
            _ = try files.replaceItemAt(finalDest, withItemAt: actualTmpInst)
        } else {
            try files.moveItem(at: actualTmpInst, to: finalDest)
        }
        // Clean up any stale sibling extensions of the same stem (e.g. old .wav when replaced by .m4a/.flac)
        for staleExt in ["wav", "flac", "m4a"] where staleExt != finalDest.pathExtension.lowercased() {
            let staleURL = finalDest.deletingPathExtension().appendingPathExtension(staleExt)
            if files.fileExists(atPath: staleURL.path) {
                try? files.removeItem(at: staleURL)
            }
        }

        if let vocL, let vocR, !vocL.isEmpty {
            let actualTmpVoc = try writeAdaptiveStem(left: vocL, right: vocR, to: tmpVoc, profile: effectiveProfile, isVocal: true)
            let finalVoc = finalDest.deletingPathExtension().appendingPathExtension("vocals").appendingPathExtension(actualTmpVoc.pathExtension)
            if files.fileExists(atPath: finalVoc.path) {
                _ = try files.replaceItemAt(finalVoc, withItemAt: actualTmpVoc)
            } else {
                try files.moveItem(at: actualTmpVoc, to: finalVoc)
            }
            for staleExt in ["wav", "flac", "m4a"] where staleExt != finalVoc.pathExtension.lowercased() {
                let staleVoc = finalDest.deletingPathExtension().appendingPathExtension("vocals").appendingPathExtension(staleExt)
                if files.fileExists(atPath: staleVoc.path) {
                    try? files.removeItem(at: staleVoc)
                }
            }
        } else {
            removeAllReferenceVocals(for: finalDest)
        }
    }

    /// Route A Chunk-Ahead Live Vocal Removal for macOS:
    /// Decodes immediately, exposes a `MacProgressiveBackingBuffer` for live `LivePitchAudioTap` blending
    /// before CoreML GPU warm-up, computes chunks prioritized around the live playhead (supporting instant
    /// seek preemption), and writes permanent atomic `.wav` + `.vocals.wav` stems at 100% (plus companion
    /// HQ track in the exact same single pass when using unified Musetric dual-track).
    static func extractProgressive(
        source: URL,
        destination: URL,
        companionDestination: URL? = nil,
        model: Model = .fastRoformer,
        weights: URL,
        initialStartSec: Double = 0,
        enableBackpressure: Bool = false,
        onSourcePrepared: @escaping @MainActor @Sendable (MacProgressiveBackingBuffer) -> Void,
        onFirstChunkReady: @escaping @MainActor @Sendable (MacProgressiveBackingBuffer) -> Void,
        progress: @escaping @MainActor @Sendable (Progress) -> Void = { _ in },
        status: @escaping @Sendable (String) -> Void
    ) async throws {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            await progress(.init(phase: .preparingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在流式解码「\(source.deletingPathExtension().lastPathComponent)」准备实时消音…")

            // Overlap fast-model decryption & Metal load (~0.36s, zero ANE compile) with streaming audio decode!
            let preloadedFast: Task<MLModel, Error>? = (model == .fastRoformer)
                ? Task.detached(priority: .userInitiated) {
                    try loadFastRoformerCoreML(from: weights)
                }
                : nil

            let mixStream: StreamingStereo44kDecoder
            do {
                mixStream = try StreamingStereo44kDecoder(url: source)
            } catch {
                preloadedFast?.cancel()
                throw error
            }
            defer { mixStream.cancel() }
            mixStream.startBackgroundDecode()

            // Guard against excessive RAM allocation on ultra-long recordings (e.g. > 30 min concerts)
            // and insufficient disk space before writing stereo WAV outputs.
            let estDurationSec = Double(mixStream.estimatedFrames) / 44_100.0
            if estDurationSec > 1_800.0 {
                preloadedFast?.cancel()
                throw AppFailure(message: "曲目超过 30 分钟，实时模式内存占用过高，请先剪裁或使用离线提取。")
            }
            let estWavBytes = Int64(max(1, mixStream.estimatedFrames)) * 4 * 2 + 64 * 1024 * 1024
            if let vals = try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let avail = vals.volumeAvailableCapacityForImportantUsage,
               avail > 0 && avail < max(200 * 1024 * 1024, estWavBytes) {
                preloadedFast?.cancel()
                throw AppFailure(message: "磁盘可用空间不足，请清理空间后再提取伴奏。")
            }

            // Pre-size progressive buffer from container frame estimate (+ 2048 headroom for resampler rounding)
            // so `onSourcePrepared` fires in < 20ms for immediate dry passthrough without waiting for full decode!
            let nFrames = max(1, mixStream.estimatedFrames + 2048)

            let buffer: MacProgressiveBackingBuffer
            var altBuffer: MacProgressiveBackingBuffer? = nil
            if model == .fastRoformer {
                let chunkLen = fastChunkSamples
                let overlap = fastProgOverlapSamples
                let step = chunkLen - overlap
                var starts: [Int] = []
                var pos = 0
                while pos < nFrames {
                    starts.append(pos)
                    if pos + chunkLen >= nFrames { break }
                    pos += step
                }
                var fadeIn = [Float](repeating: 1.0, count: overlap)
                var fadeOut = [Float](repeating: 0.0, count: overlap)
                for p in 0..<overlap {
                    let w = Float(0.5 - 0.5 * cos(Double.pi * Double(p) / Double(overlap)))
                    fadeIn[p] = w
                    fadeOut[p] = 1.0 - w
                }
                buffer = MacProgressiveBackingBuffer(
                    totalFrames: nFrames,
                    chunkStarts: starts,
                    chunkGenLen: chunkLen,
                    chunkOverlap: overlap,
                    chunkStep: step,
                    fadeIn: fadeIn,
                    fadeOut: fadeOut,
                    initialFocusSec: initialStartSec,
                    enableBackpressure: enableBackpressure
                )
            } else {
                let chunkLen = chunkSamples
                let overlap = overlapSamples
                let step = chunkLen - overlap
                var starts: [Int] = []
                var pos = 0
                while pos < nFrames {
                    starts.append(pos)
                    if pos + chunkLen >= nFrames { break }
                    pos += step
                }
                var fadeIn = [Float](repeating: 1.0, count: overlap)
                var fadeOut = [Float](repeating: 0.0, count: overlap)
                for p in 0..<overlap {
                    let w = Float(0.5 - 0.5 * cos(Double.pi * Double(p) / Double(overlap)))
                    fadeIn[p] = w
                    fadeOut[p] = 1.0 - w
                }
                buffer = MacProgressiveBackingBuffer(
                    totalFrames: nFrames,
                    chunkStarts: starts,
                    chunkGenLen: chunkLen,
                    chunkOverlap: overlap,
                    chunkStep: step,
                    fadeIn: fadeIn,
                    fadeOut: fadeOut,
                    initialFocusSec: initialStartSec,
                    enableBackpressure: enableBackpressure
                )
                if companionDestination != nil {
                    altBuffer = MacProgressiveBackingBuffer(
                        totalFrames: nFrames,
                        chunkStarts: starts,
                        chunkGenLen: chunkLen,
                        chunkOverlap: overlap,
                        chunkStep: step,
                        fadeIn: fadeIn,
                        fadeOut: fadeOut,
                        initialFocusSec: initialStartSec,
                        enableBackpressure: false
                    )
                }
            }
            defer {
                buffer.cancel()
                altBuffer?.cancel()
            }

            await onSourcePrepared(buffer)

            try Task.checkCancellation()
            await progress(.init(phase: .loadingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在准备「\(model.rawValue)」…")

            var wroteCompanion = false
            if model == .fastRoformer {
                let readyModel = try await preloadedFast?.value
                try await runFastRoformerProgressive(
                    mixStream: mixStream,
                    model: model,
                    weights: weights,
                    preloadedModel: readyModel,
                    buffer: buffer,
                    initialStartSec: initialStartSec,
                    onFirstChunkReady: onFirstChunkReady,
                    progress: progress,
                    status: status
                )
            } else {
                wroteCompanion = try await runRoformer2048Progressive(
                    mixStream: mixStream,
                    model: model,
                    weights: weights,
                    buffer: buffer,
                    altBuffer: altBuffer,
                    initialStartSec: initialStartSec,
                    onFirstChunkReady: onFirstChunkReady,
                    progress: progress,
                    status: status
                )
            }

            let actualFrames = try mixStream.waitForCompletion()
            try Task.checkCancellation()
            guard !buffer.isCancelled else { throw CancellationError() }
            guard actualFrames > 0 else {
                throw AppFailure(message: "输入音频为空，无法实时消音。")
            }
            buffer.finalizeActualFrameCount(actualFrames)
            altBuffer?.finalizeActualFrameCount(actualFrames)

            try Task.checkCancellation()
            await progress(.init(phase: .saving, completed: 1, total: 1, remainingSeconds: 0))
            status("全曲已算完，正在永久保存伴奏与参考人声…")

            let profile = StemEncodingProfile.choose(for: source, durationSec: Double(actualFrames) / Double(sampleRate))
            let hasComp = wroteCompanion && companionDestination != nil && altBuffer != nil
            let writePrimaryVocals = !(hasComp && model == .hqInst)
            let (instL, instR, vocL, vocR) = buffer.finalStems()
            try writeStemPairAtomically(instL: instL, instR: instR, vocL: writePrimaryVocals ? vocL : nil, vocR: writePrimaryVocals ? vocR : nil, to: destination, profile: profile)
            if wroteCompanion, let compDest = companionDestination, let altBuf = altBuffer {
                let writeCompVocals = (model == .hqInst)
                let (cInstL, cInstR, cVocL, cVocR) = altBuf.finalStems()
                try? writeStemPairAtomically(instL: cInstL, instR: cInstR, vocL: writeCompVocals ? cVocL : nil, vocR: writeCompVocals ? cVocR : nil, to: compDest, profile: profile)
            }
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Runs a shader-compilation warmup pass followed by a timed 1-chunk steady-state probe,
    /// verifying that all output elements are finite (zero NaN/Inf) and measuring real chunk latency.
    @discardableResult
    private static func warmupAndProbeCoreML(_ mlModel: MLModel) -> (finite: Bool, runMs: Double) {
        guard let (inputName, desc) = mlModel.modelDescription.inputDescriptionsByName.first else {
            return (false, .infinity)
        }
        let outputNames = Array(mlModel.modelDescription.outputDescriptionsByName.keys)
        guard !outputNames.isEmpty else {
            return (false, .infinity)
        }
        let rawShape = desc.multiArrayConstraint?.shape ?? []
        let shape: [NSNumber] = rawShape.isEmpty
            ? [1, NSNumber(value: fastFrames), NSNumber(value: fastModelBins * 4)]
            : rawShape.map { $0.intValue > 0 ? $0 : NSNumber(value: 1) }
        guard let inArray = try? MLMultiArray(shape: shape, dataType: .float32) else {
            return (false, .infinity)
        }
        let count = inArray.count
        let ptr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
        // Pass 1: zero-input shader compile warmup + silent-bin NaN check across ALL outputs
        ptr.initialize(repeating: 0, count: count)
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: inArray]),
              let warmOut = try? mlModel.prediction(from: provider),
              outputNames.allSatisfy({ isCoreMLOutputFinite(warmOut.featureValue(for: $0)?.multiArrayValue) }) else {
            return (false, .infinity)
        }
        // Pass 2: low-level synthetic STFT input for steady-state timing + numerical sanity check
        for i in stride(from: 0, to: min(count, 65_536), by: 16) {
            ptr[i] = 0.05
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let probeOut = try? mlModel.prediction(from: provider),
              outputNames.allSatisfy({ isCoreMLOutputFinite(probeOut.featureValue(for: $0)?.multiArrayValue) }) else {
            return (false, .infinity)
        }
        let runMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return (true, runMs)
    }

    private static func isCoreMLOutputFinite(_ arr: MLMultiArray?) -> Bool {
        guard let arr else { return false }
        let n = arr.count
        guard n > 0 else { return false }
        if arr.dataType == .float32 {
            let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
            let step = max(1, n / 4096)
            var i = 0
            while i < n {
                if !p[i].isFinite { return false }
                i += step
            }
            return p[n - 1].isFinite
        } else if arr.dataType == .float16 {
            let p = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
            let step = max(1, n / 4096)
            var i = 0
            while i < n {
                if (p[i] & 0x7C00) == 0x7C00 { return false } // FP16 NaN or Inf
                i += step
            }
            return (p[n - 1] & 0x7C00) != 0x7C00
        }
        return true
    }

    static func markMediumDisabledForProcess(reason: String) {
        fastModelCacheCond.lock()
        mediumDisabledForProcess = true
        if cachedFastModel?.tier == .medium {
            cachedFastModel = nil
            cachedFastModelPath = nil
        }
        fastModelCacheCond.unlock()
        fputs("[KTake] FastMode auto-switched to Tiny fallback: \(reason)\n", stderr)
    }

    private static func loadSingleTierValidated(
        url: URL,
        tier: FastModelTier
    ) throws -> (model: MLModel, label: String, tier: FastModelTier, runMs: Double) {
        let expectedId = (tier == .medium) ? RosewoodModelVault.mediumModelId : RosewoodModelVault.tinyModelId
        if url.pathExtension.lowercased() == "ktm" {
            // Try Metal GPU first; if GPU fails or produces NaN/Inf, seamlessly fall back to fast CPU!
            if let gpuRes = try? RosewoodModelVault.loadCoreML(from: url, expectedModelId: expectedId, allowGPU: true) {
                let probe = warmupAndProbeCoreML(gpuRes.model)
                if probe.finite {
                    return (gpuRes.model, gpuRes.computeLabel, tier, probe.runMs)
                }
                fputs("[KTake] \(tier.rawValue) \(gpuRes.computeLabel) probe non-finite, retrying CPU fallback\n", stderr)
            }
            let cpuRes = try RosewoodModelVault.loadCoreML(from: url, expectedModelId: expectedId, allowGPU: false)
            let cpuProbe = warmupAndProbeCoreML(cpuRes.model)
            guard cpuProbe.finite else {
                throw AppFailure(message: "极速消人声模型数值校验未通过。")
            }
            return (cpuRes.model, cpuRes.computeLabel, tier, cpuProbe.runMs)
        } else {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndGPU
            let model = try MLModel(contentsOf: url, configuration: cfg)
            let probe = warmupAndProbeCoreML(model)
            return (model, "Metal GPU", tier, probe.runMs)
        }
    }

    /// Silently probes hardware (RAM + GPU/CPU timed 1-chunk benchmark) shortly after app launch
    /// and prewarms the best-fit encrypted model (Medium on capable Macs, automatic Tiny CPU/GPU
    /// fallback on older hardware) so the first click on「极速消人声」or「屏幕捕获实时消音」
    /// starts with ~0 ms cold-start compilation wait and zero manual settings.
    static func prewarmFastModelInBackground(delaySec: Double = 0.6) {
        guard bundledFastRoformerMediumURL() != nil || bundledFastRoformerTinyURL() != nil else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delaySec)) {
            _ = try? loadFastRoformerAuto(forLiveCapture: false)
            // After fast-tier is hot, run the one-time cached HQKaraoke realtime capability probe
            // (skipped on subsequent launches once UserDefaults has this Mac's hardware verdict).
            probeHqKaraokeCapabilityOnceIfNeeded()
        }
    }

    /// Auto-selects and returns the optimal ready fast-mode model (`Medium` when hardware passes RAM,
    /// finite-output, and realtime latency budgets; `Tiny` automatically otherwise).
    static func loadFastRoformerAuto(
        forLiveCapture: Bool = false,
        forceTiny: Bool = false
    ) throws -> (model: MLModel, label: String, tier: FastModelTier, runMs: Double) {
        fastModelCacheCond.lock()
        while fastModelLoadInFlight {
            fastModelCacheCond.wait()
        }
        if forceTiny, let hit = cachedTinyModel {
            fastModelCacheCond.unlock()
            return (hit.model, hit.label, .tiny, hit.runMs)
        }
        if !forceTiny, let hit = cachedFastModel {
            let liveOk = !forLiveCapture || hit.tier == .tiny || hit.runMs <= mediumMaxLiveChunkMs
            if liveOk && (hit.tier == .tiny || !mediumDisabledForProcess) {
                fastModelCacheCond.unlock()
                return hit
            }
            // Live capture needs tighter latency than Medium achieved on this machine: use cached Tiny if ready
            if forLiveCapture, let tinyHit = cachedTinyModel {
                fastModelCacheCond.unlock()
                return (tinyHit.model, tinyHit.label, .tiny, tinyHit.runMs)
            }
        }
        fastModelLoadInFlight = true
        let mediumAllowed = !forceTiny
            && !mediumDisabledForProcess
            && ProcessInfo.processInfo.physicalMemory >= mediumMinRamBytes
        fastModelCacheCond.unlock()

        do {
            var chosen: (model: MLModel, label: String, tier: FastModelTier, runMs: Double)?
            if mediumAllowed, let medURL = bundledFastRoformerMediumURL() {
                if let res = try? loadSingleTierValidated(url: medURL, tier: .medium) {
                    let maxAllowed = forLiveCapture ? mediumMaxLiveChunkMs : mediumMaxOfflineChunkMs
                    if res.runMs <= maxAllowed {
                        chosen = res
                        fputs(String(format: "[KTake] FastMode auto-selected Medium (%@, %.1fms/chunk)\n", res.label, res.runMs), stderr)
                    } else {
                        // Still cache Medium for offline if it met the offline budget while live capture uses Tiny
                        if !forLiveCapture {
                            fastModelCacheCond.lock()
                            mediumDisabledForProcess = true
                            fastModelCacheCond.unlock()
                            fputs(String(format: "[KTake] FastMode Medium %.1fms > %.0fms budget; falling back to Tiny\n", res.runMs, maxAllowed), stderr)
                        } else if res.runMs <= mediumMaxOfflineChunkMs {
                            fastModelCacheCond.lock()
                            cachedFastModel = res
                            cachedFastModelPath = medURL.path
                            fastModelCacheCond.unlock()
                            fputs(String(format: "[KTake] LiveCapture using Tiny (Medium %.1fms > %.0fms live budget)\n", res.runMs, mediumMaxLiveChunkMs), stderr)
                        }
                    }
                } else {
                    fastModelCacheCond.lock()
                    mediumDisabledForProcess = true
                    fastModelCacheCond.unlock()
                    fputs("[KTake] FastMode Medium probe failed; falling back to Tiny\n", stderr)
                }
            }

            if chosen == nil {
                guard let tinyURL = bundledFastRoformerTinyURL() else {
                    throw AppFailure(message: "安装包缺少内置极速消人声模型。")
                }
                let tinyRes = try loadSingleTierValidated(url: tinyURL, tier: .tiny)
                chosen = tinyRes
                fputs(String(format: "[KTake] FastMode active Tiny (%@, %.1fms/chunk)\n", tinyRes.label, tinyRes.runMs), stderr)
            }

            let finalRes = chosen!
            fastModelCacheCond.lock()
            if finalRes.tier == .tiny {
                cachedTinyModel = (finalRes.model, finalRes.label, finalRes.runMs)
                if !forLiveCapture || cachedFastModel == nil {
                    cachedFastModel = finalRes
                    cachedFastModelPath = bundledFastRoformerTinyURL()?.path
                }
            } else {
                cachedFastModel = finalRes
                cachedFastModelPath = bundledFastRoformerMediumURL()?.path
            }
            fastModelLoadInFlight = false
            fastModelCacheCond.broadcast()
            fastModelCacheCond.unlock()
            return finalRes
        } catch {
            fastModelCacheCond.lock()
            fastModelLoadInFlight = false
            fastModelCacheCond.broadcast()
            fastModelCacheCond.unlock()
            throw error
        }
    }

    static func loadFastRoformerCoreMLWithLabel(from weights: URL) throws -> (model: MLModel, label: String) {
        if weights.pathExtension.lowercased() == "ktm" {
            let res = try loadFastRoformerAuto(forLiveCapture: false)
            return (res.model, res.label)
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let model = try MLModel(contentsOf: weights, configuration: cfg)
        _ = warmupAndProbeCoreML(model)
        return (model, "Metal GPU")
    }

    private static func loadFastRoformerCoreML(from weights: URL) throws -> MLModel {
        try loadFastRoformerCoreMLWithLabel(from: weights).model
    }

    private static func runFastRoformerProgressive(
        mixStream: StreamingStereo44kDecoder,
        model: Model,
        weights: URL,
        preloadedModel: MLModel? = nil,
        buffer: MacProgressiveBackingBuffer,
        initialStartSec: Double,
        onFirstChunkReady: @escaping @MainActor @Sendable (MacProgressiveBackingBuffer) -> Void,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws {
        let mlModel = try preloadedModel ?? loadFastRoformerCoreML(from: weights)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
        let outputName = mlModel.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
        let inCols = fastModelBins * 4
        let outCols = fastMaskBins * 4
        let inElemCount = fastFrames * inCols
        let outElemCount = fastFrames * outCols

        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: fastFrames), NSNumber(value: inCols)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 3 && inStrides[2] == 1 && inStrides[1] == inCols)

        let chunkLen = fastChunkSamples
        let stft = DualFftRoformerStft(modelFft: fastModelFft, maskFft: fastMaskFft, hop: fastHop)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var stftIn = [Float](repeating: 0, count: inElemCount)
        var maskOut = [Float](repeating: 0, count: outElemCount)
        var vocChunkL = [Float](repeating: 0, count: chunkLen)
        var vocChunkR = [Float](repeating: 0, count: chunkLen)
        var instChunkL = [Float](repeating: 0, count: chunkLen)
        var instChunkR = [Float](repeating: 0, count: chunkLen)

        let totalChunks = max(1, buffer.totalChunkCount)
        var activeStartIdx = buffer.startChunkIndex(for: initialStartSec)
        var activeGen = buffer.currentSeekGeneration
        let stepSec = Double(buffer.chunkStep) / Double(buffer.sampleRate)
        var planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
        let startTime = CFAbsoluteTimeGetCurrent()
        status("⚡ 正在启动「\(model.rawValue)」流式边播边提…")

        while let pick = buffer.pickNextChunkOrWait() {
            try Task.checkCancellation()
            let idx = pick.index
            if !planner.gateOpened && pick.generation != activeGen {
                activeGen = pick.generation
                activeStartIdx = buffer.currentFocusChunkIndex()
                planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
            }
            let chunkT0 = CFAbsoluteTimeGetCurrent()
            let start = buffer.chunkStarts[idx]
            let copyCount = try mixStream.readWindow(start: start, count: chunkLen, intoL: &partL, intoR: &partR)
            if copyCount <= 0 {
                // Tail chunk beyond actual decoded EOF (container estimate slightly overshot)
                buffer.finalizeActualFrameCount(mixStream.actualDecodedFrames)
                continue
            }

            stft.forwardModelInto(left: partL, right: partR, numFrames: fastFrames, out: &stftIn)

            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                stftIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, inElemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2]
                        for t in 0..<fastFrames {
                            let srcRow = t * inCols
                            let dstRow = t * s1
                            if s2 == 1 {
                                memcpy(dstPtr + dstRow, srcBase + srcRow, inCols * MemoryLayout<Float>.stride)
                            } else {
                                for c in 0..<inCols { dstPtr[dstRow + c * s2] = srcBase[srcRow + c] }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: outputName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 实时消音未返回有效输出张量。")
                }
                let outStrides = outArray.strides.map { $0.intValue }
                let outContiguous = (outStrides.count == 3 && outStrides[2] == 1 && outStrides[1] == outCols)
                maskOut.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    if outArray.dataType == .float32 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                        if outContiguous {
                            memcpy(dstBase, srcPtr, outElemCount * MemoryLayout<Float>.stride)
                        } else {
                            let s1 = outStrides[1], s2 = outStrides[2]
                            for t in 0..<fastFrames {
                                let dstRow = t * outCols
                                let srcRow = t * s1
                                if s2 == 1 {
                                    memcpy(dstBase + dstRow, srcPtr + srcRow, outCols * MemoryLayout<Float>.stride)
                                } else {
                                    for c in 0..<outCols { dstBase[dstRow + c] = srcPtr[srcRow + c * s2] }
                                }
                            }
                        }
                    } else if outArray.dataType == .float16 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                        let s1 = outStrides[1], s2 = outStrides[2]
                        for t in 0..<fastFrames {
                            let dstRow = t * outCols
                            let srcRow = t * s1
                            for c in 0..<outCols { dstBase[dstRow + c] = float16ToFloat(srcPtr[srcRow + c * s2]) }
                        }
                    }
                }
            }

            stft.applyMaskAndInverse(
                left: partL,
                right: partR,
                mask: maskOut,
                numFrames: fastFrames,
                outLength: chunkLen,
                outL: &vocChunkL,
                outR: &vocChunkR
            )

            for i in 0..<copyCount {
                instChunkL[i] = partL[i] - vocChunkL[i]
                instChunkR[i] = partR[i] - vocChunkR[i]
            }

            buffer.commitChunk(
                idx: idx,
                chunkInstL: instChunkL,
                chunkInstR: instChunkR,
                chunkVocL: vocChunkL,
                chunkVocR: vocChunkR,
                writeCount: copyCount
            )
            let chunkDt = CFAbsoluteTimeGetCurrent() - chunkT0
            // If user seeked mid-chunk before gate opened, re-anchor planner to the latest seek position
            if !planner.gateOpened && buffer.currentSeekGeneration != activeGen {
                activeGen = buffer.currentSeekGeneration
                activeStartIdx = buffer.currentFocusChunkIndex()
                planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
            }
            // If dry-passthrough playback already advanced past `activeStartIdx` before gate opened
            // (so `pickNextChunkOrWait` skipped directly to the live playhead chunk), re-anchor
            // `activeStartIdx` so we don't stall at 0/1 until wrap-around at song end.
            if !planner.gateOpened && !buffer.isChunkReady(activeStartIdx) {
                let curFocus = buffer.currentFocusChunkIndex()
                activeStartIdx = buffer.isChunkReady(curFocus) ? curFocus : idx
                planner.updateStartChunkIdx(activeStartIdx)
            }
            let contiguous = buffer.contiguousReadyCount(from: activeStartIdx)
            let decision = planner.recordChunk(
                durationSec: chunkDt,
                contiguousReady: contiguous,
                aheadSec: buffer.contiguousAheadSeconds(),
                allForwardReady: buffer.isForwardReadyToEnd()
            )
            if decision.shouldOpenGate {
                buffer.isPlaybackGateOpen = true
                await onFirstChunkReady(buffer)
                status("⚡ 「\(model.rawValue)」实时伴奏已无缝切入，后台按需流式抢算…")
            } else if !planner.gateOpened {
                status("正在准备伴奏（约 \(decision.etaSec) 秒后切换）…")
            }
            let completed = buffer.completedCount
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }
        if buffer.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        if !planner.gateOpened && buffer.completedCount > 0 {
            buffer.isPlaybackGateOpen = true
            await onFirstChunkReady(buffer)
        }
    }

    private static func copySpecOutput(_ outArray: MLMultiArray, dimF: Int, dimT: Int, elemCount: Int, into dest: inout [Float]) {
        let outStrides = outArray.strides.map { $0.intValue }
        let outContiguous = (outStrides.count == 4 && outStrides[3] == 1 && outStrides[2] == dimT && outStrides[1] == dimF * dimT)
        dest.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            if outArray.dataType == .float32 {
                let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                if outContiguous {
                    memcpy(dstBase, srcPtr, elemCount * MemoryLayout<Float>.stride)
                } else {
                    let s1 = outStrides[1], s2 = outStrides[2], s3 = outStrides[3]
                    for c in 0..<4 {
                        let dstC = c * dimF * dimT
                        let srcC = c * s1
                        for f in 0..<dimF {
                            let dstRow = dstC + f * dimT
                            let srcRow = srcC + f * s2
                            if s3 == 1 {
                                memcpy(dstBase + dstRow, srcPtr + srcRow, dimT * MemoryLayout<Float>.stride)
                            } else {
                                for t in 0..<dimT { dstBase[dstRow + t] = srcPtr[srcRow + t * s3] }
                            }
                        }
                    }
                }
            } else if outArray.dataType == .float16 {
                let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                let s1 = outStrides[1], s2 = outStrides[2], s3 = outStrides[3]
                for c in 0..<4 {
                    let dstC = c * dimF * dimT
                    let srcC = c * s1
                    for f in 0..<dimF {
                        let dstRow = dstC + f * dimT
                        let srcRow = srcC + f * s2
                        for t in 0..<dimT { dstBase[dstRow + t] = float16ToFloat(srcPtr[srcRow + t * s3]) }
                    }
                }
            }
        }
    }

    private static func runRoformer2048Progressive(
        mixStream: StreamingStereo44kDecoder,
        model: Model,
        weights: URL,
        buffer: MacProgressiveBackingBuffer,
        altBuffer: MacProgressiveBackingBuffer?,
        initialStartSec: Double,
        onFirstChunkReady: @escaping @MainActor @Sendable (MacProgressiveBackingBuffer) -> Void,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> Bool {
        let mlModel = try loadHQCoreML(from: weights)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "spec_in"
        let outDescs = mlModel.modelDescription.outputDescriptionsByName
        let isDualTrack = (outDescs["vocals_spec"] != nil && outDescs["backing_spec"] != nil)
        let primaryOutName = isDualTrack ? "vocals_spec" : (outDescs.keys.first ?? "spec_out")
        let elemCount = 4 * dimF * dimT
        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: 4), NSNumber(value: dimF), NSNumber(value: dimT)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 4 && inStrides[3] == 1 && inStrides[2] == dimT && inStrides[1] == dimF * dimT)

        let chunkLen = chunkSamples
        let stft = CoreMLRoformerStft(nFft: nFft, hopLength: hopLength, dimF: dimF)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var specIn = [Float](repeating: 0, count: elemCount)
        var specOut = [Float](repeating: 0, count: elemCount)
        var specOutBak = isDualTrack ? [Float](repeating: 0, count: elemCount) : []
        var chunkOutL = [Float](repeating: 0, count: chunkLen)
        var chunkOutR = [Float](repeating: 0, count: chunkLen)
        var bakOutL = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var bakOutR = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var instChunkL = [Float](repeating: 0, count: chunkLen)
        var instChunkR = [Float](repeating: 0, count: chunkLen)
        var vocChunkL = [Float](repeating: 0, count: chunkLen)
        var vocChunkR = [Float](repeating: 0, count: chunkLen)
        var altInstChunkL = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var altInstChunkR = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var altVocChunkL = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var altVocChunkR = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []

        let totalChunks = max(1, buffer.totalChunkCount)
        var activeStartIdx = buffer.startChunkIndex(for: initialStartSec)
        var activeGen = buffer.currentSeekGeneration
        let stepSec = Double(buffer.chunkStep) / Double(buffer.sampleRate)
        var planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
        let startTime = CFAbsoluteTimeGetCurrent()
        let keepBacking = (model == .hqKaraoke)
        let primaryIsVocals = model.primaryIsVocals
        status("⚡ 正在启动「\(model.rawValue)」流式边播边提…")

        while let pick = buffer.pickNextChunkOrWait() {
            try Task.checkCancellation()
            let idx = pick.index
            if !planner.gateOpened && pick.generation != activeGen {
                activeGen = pick.generation
                activeStartIdx = buffer.currentFocusChunkIndex()
                planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
            }
            let chunkT0 = CFAbsoluteTimeGetCurrent()
            let start = buffer.chunkStarts[idx]
            let copyCount = try mixStream.readWindow(start: start, count: chunkLen, intoL: &partL, intoR: &partR)
            if copyCount <= 0 {
                buffer.finalizeActualFrameCount(mixStream.actualDecodedFrames)
                altBuffer?.finalizeActualFrameCount(mixStream.actualDecodedFrames)
                continue
            }

            stft.forwardInto(left: partL, right: partR, numFrames: dimT, out: &specIn)

            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                specIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, elemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2], s3 = inStrides[3]
                        for c in 0..<4 {
                            let srcC = c * dimF * dimT
                            let dstC = c * s1
                            for f in 0..<dimF {
                                let srcRow = srcC + f * dimT
                                let dstRow = dstC + f * s2
                                if s3 == 1 {
                                    memcpy(dstPtr + dstRow, srcBase + srcRow, dimT * MemoryLayout<Float>.stride)
                                } else {
                                    for t in 0..<dimT { dstPtr[dstRow + t * s3] = srcBase[srcRow + t] }
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: primaryOutName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 实时消音未返回有效输出张量。")
                }
                copySpecOutput(outArray, dimF: dimF, dimT: dimT, elemCount: elemCount, into: &specOut)
                if isDualTrack {
                    guard let bakArray = result.featureValue(for: "backing_spec")?.multiArrayValue else {
                        throw AppFailure(message: "CoreML 双轨模型未返回和声输出张量。")
                    }
                    copySpecOutput(bakArray, dimF: dimF, dimT: dimT, elemCount: elemCount, into: &specOutBak)
                }
            }

            stft.inverseInto(spec: specOut, numFrames: dimT, outLength: chunkLen, outL: &chunkOutL, outR: &chunkOutR)

            if isDualTrack {
                stft.inverseInto(spec: specOutBak, numFrames: dimT, outLength: chunkLen, outL: &bakOutL, outR: &bakOutR)
                for i in 0..<copyCount {
                    let vocAllL = chunkOutL[i], vocAllR = chunkOutR[i]
                    let bakL = bakOutL[i], bakR = bakOutR[i]
                    let pureL = partL[i] - vocAllL
                    let pureR = partR[i] - vocAllR
                    let karaL = pureL + bakL
                    let karaR = pureR + bakR
                    let leadL = vocAllL - bakL
                    let leadR = vocAllR - bakR
                    if keepBacking {
                        instChunkL[i] = karaL; instChunkR[i] = karaR
                        vocChunkL[i] = leadL; vocChunkR[i] = leadR
                        altInstChunkL[i] = pureL; altInstChunkR[i] = pureR
                        altVocChunkL[i] = vocAllL; altVocChunkR[i] = vocAllR
                    } else {
                        instChunkL[i] = pureL; instChunkR[i] = pureR
                        vocChunkL[i] = vocAllL; vocChunkR[i] = vocAllR
                        altInstChunkL[i] = karaL; altInstChunkR[i] = karaR
                        altVocChunkL[i] = leadL; altVocChunkR[i] = leadR
                    }
                }
            } else if primaryIsVocals {
                for i in 0..<copyCount {
                    vocChunkL[i] = chunkOutL[i]
                    vocChunkR[i] = chunkOutR[i]
                    instChunkL[i] = partL[i] - chunkOutL[i]
                    instChunkR[i] = partR[i] - chunkOutR[i]
                }
            } else {
                for i in 0..<copyCount {
                    instChunkL[i] = chunkOutL[i]
                    instChunkR[i] = chunkOutR[i]
                    vocChunkL[i] = partL[i] - chunkOutL[i]
                    vocChunkR[i] = partR[i] - chunkOutR[i]
                }
            }

            buffer.commitChunk(
                idx: idx,
                chunkInstL: instChunkL,
                chunkInstR: instChunkR,
                chunkVocL: vocChunkL,
                chunkVocR: vocChunkR,
                writeCount: copyCount
            )
            if isDualTrack, let altBuffer {
                altBuffer.commitChunk(
                    idx: idx,
                    chunkInstL: altInstChunkL,
                    chunkInstR: altInstChunkR,
                    chunkVocL: altVocChunkL,
                    chunkVocR: altVocChunkR,
                    writeCount: copyCount
                )
            }
            let chunkDt = CFAbsoluteTimeGetCurrent() - chunkT0
            if !planner.gateOpened && buffer.currentSeekGeneration != activeGen {
                activeGen = buffer.currentSeekGeneration
                activeStartIdx = buffer.currentFocusChunkIndex()
                planner = AdaptivePrebufferPlanner(startChunkIdx: activeStartIdx, totalChunks: totalChunks, stepSec: stepSec)
            }
            if !planner.gateOpened && !buffer.isChunkReady(activeStartIdx) {
                let curFocus = buffer.currentFocusChunkIndex()
                activeStartIdx = buffer.isChunkReady(curFocus) ? curFocus : idx
                planner.updateStartChunkIdx(activeStartIdx)
            }
            let contiguous = buffer.contiguousReadyCount(from: activeStartIdx)
            let decision = planner.recordChunk(
                durationSec: chunkDt,
                contiguousReady: contiguous,
                aheadSec: buffer.contiguousAheadSeconds(),
                allForwardReady: buffer.isForwardReadyToEnd()
            )
            if decision.shouldOpenGate {
                buffer.isPlaybackGateOpen = true
                await onFirstChunkReady(buffer)
                status("⚡ 「\(model.rawValue)」实时伴奏已无缝切入，后台按需流式抢算…")
            } else if !planner.gateOpened {
                status("正在准备伴奏（约 \(decision.etaSec) 秒后开唱）…")
            }
            let completed = buffer.completedCount
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }
        if buffer.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
        if !planner.gateOpened && buffer.completedCount > 0 {
            buffer.isPlaybackGateOpen = true
            await onFirstChunkReady(buffer)
        }
        return isDualTrack && altBuffer != nil
    }

    @inline(__always)
    private static func float16ToFloat(_ h: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: h))
        #else
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F)
        let frac = UInt32(h & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e: Int32 = 127 - 14
            while (f & 0x0400) == 0 { f <<= 1; e -= 1 }
            return Float(bitPattern: sign | (UInt32(e) << 23) | ((f & 0x03FF) << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F800000 | (frac << 13))
        }
        return Float(bitPattern: sign | (UInt32(exp + 112) << 23) | (frac << 13))
        #endif
    }

    private static func runRoformer2048(
        mixL: [Float],
        mixR: [Float],
        model: Model,
        weights: URL,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> (instL: [Float], instR: [Float], vocL: [Float], vocR: [Float], companion: ([Float], [Float], [Float], [Float])?) {
        let nFrames = mixL.count
        let mlModel = try loadHQCoreML(from: weights)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "spec_in"
        let outDescs = mlModel.modelDescription.outputDescriptionsByName
        let isDualTrack = (outDescs["vocals_spec"] != nil && outDescs["backing_spec"] != nil)
        let primaryOutName = isDualTrack ? "vocals_spec" : (outDescs.keys.first ?? "spec_out")
        let elemCount = 4 * dimF * dimT
        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: 4), NSNumber(value: dimF), NSNumber(value: dimT)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 4 && inStrides[3] == 1 && inStrides[2] == dimT && inStrides[1] == dimF * dimT)

        let chunkLen = chunkSamples
        let overlap = overlapSamples
        let step = chunkLen - overlap
        var starts: [Int] = []
        var pos = 0
        while pos < nFrames {
            starts.append(pos)
            if pos + chunkLen >= nFrames { break }
            pos += step
        }

        var fadeIn = [Float](repeating: 1.0, count: overlap)
        var fadeOut = [Float](repeating: 1.0, count: overlap)
        for p in 0..<overlap {
            let w = Float(0.5 - 0.5 * cos(Double.pi * Double(p) / Double(overlap)))
            fadeIn[p] = w
            fadeOut[p] = 1.0 - w
        }

        var primaryL = [Float](repeating: 0, count: nFrames)
        var primaryR = [Float](repeating: 0, count: nFrames)
        var secondaryL = isDualTrack ? [Float](repeating: 0, count: nFrames) : []
        var secondaryR = isDualTrack ? [Float](repeating: 0, count: nFrames) : []

        let stft = CoreMLRoformerStft(nFft: nFft, hopLength: hopLength, dimF: dimF)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var specIn = [Float](repeating: 0, count: elemCount)
        var specOut = [Float](repeating: 0, count: elemCount)
        var specOutBak = isDualTrack ? [Float](repeating: 0, count: elemCount) : []
        var chunkOutL = [Float](repeating: 0, count: chunkLen)
        var chunkOutR = [Float](repeating: 0, count: chunkLen)
        var bakOutL = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []
        var bakOutR = isDualTrack ? [Float](repeating: 0, count: chunkLen) : []

        let totalChunks = starts.count
        let rightRampStart = chunkLen - overlap
        let startTime = CFAbsoluteTimeGetCurrent()
        status("正在使用「\(model.rawValue)」进行本地 AI 分离…")

        for (idx, start) in starts.enumerated() {
            try Task.checkCancellation()

            vDSP_vclr(&partL, 1, vDSP_Length(chunkLen))
            vDSP_vclr(&partR, 1, vDSP_Length(chunkLen))
            let copyCount = min(chunkLen, nFrames - start)
            if copyCount > 0 {
                let byteCount = copyCount * MemoryLayout<Float>.stride
                mixL.withUnsafeBufferPointer { srcPtr in
                    partL.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
                mixR.withUnsafeBufferPointer { srcPtr in
                    partR.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
            }

            stft.forwardInto(left: partL, right: partR, numFrames: dimT, out: &specIn)
            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                specIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, elemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2], s3 = inStrides[3]
                        for c in 0..<4 {
                            let srcC = c * dimF * dimT
                            let dstC = c * s1
                            for f in 0..<dimF {
                                let srcRow = srcC + f * dimT
                                let dstRow = dstC + f * s2
                                if s3 == 1 {
                                    memcpy(dstPtr + dstRow, srcBase + srcRow, dimT * MemoryLayout<Float>.stride)
                                } else {
                                    for t in 0..<dimT {
                                        dstPtr[dstRow + t * s3] = srcBase[srcRow + t]
                                    }
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: primaryOutName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 推理未返回有效输出张量。")
                }
                copySpecOutput(outArray, dimF: dimF, dimT: dimT, elemCount: elemCount, into: &specOut)
                if isDualTrack {
                    guard let bakArray = result.featureValue(for: "backing_spec")?.multiArrayValue else {
                        throw AppFailure(message: "CoreML 双轨模型未返回和声输出张量。")
                    }
                    copySpecOutput(bakArray, dimF: dimF, dimT: dimT, elemCount: elemCount, into: &specOutBak)
                }
            }
            stft.inverseInto(spec: specOut, numFrames: dimT, outLength: chunkLen, outL: &chunkOutL, outR: &chunkOutR)
            if isDualTrack {
                stft.inverseInto(spec: specOutBak, numFrames: dimT, outLength: chunkLen, outL: &bakOutL, outR: &bakOutR)
            }

            let isFirst = (idx == 0)
            let isLast = (idx == totalChunks - 1)
            let writeEnd = min(chunkLen, nFrames - start)
            for i in 0..<writeEnd {
                let w: Float
                if !isFirst && i < overlap {
                    w = fadeIn[i]
                } else if !isLast && i >= rightRampStart {
                    w = fadeOut[i - rightRampStart]
                } else {
                    w = 1.0
                }
                primaryL[start + i] += chunkOutL[i] * w
                primaryR[start + i] += chunkOutR[i] * w
                if isDualTrack {
                    secondaryL[start + i] += bakOutL[i] * w
                    secondaryR[start + i] += bakOutR[i] * w
                }
            }

            let completed = idx + 1
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }

        var instL = [Float](repeating: 0, count: nFrames)
        var instR = [Float](repeating: 0, count: nFrames)
        var vocL = [Float](repeating: 0, count: nFrames)
        var vocR = [Float](repeating: 0, count: nFrames)
        if isDualTrack {
            var altInstL = [Float](repeating: 0, count: nFrames)
            var altInstR = [Float](repeating: 0, count: nFrames)
            var altVocL = [Float](repeating: 0, count: nFrames)
            var altVocR = [Float](repeating: 0, count: nFrames)
            let keepBacking = (model == .hqKaraoke)
            for i in 0..<nFrames {
                let vocAllL = primaryL[i], vocAllR = primaryR[i]
                let bakL = secondaryL[i], bakR = secondaryR[i]
                let pureL = min(1, max(-1, mixL[i] - vocAllL))
                let pureR = min(1, max(-1, mixR[i] - vocAllR))
                let karaL = min(1, max(-1, mixL[i] - vocAllL + bakL))
                let karaR = min(1, max(-1, mixR[i] - vocAllR + bakR))
                let leadL = min(1, max(-1, vocAllL - bakL))
                let leadR = min(1, max(-1, vocAllR - bakR))
                let vAllClampedL = min(1, max(-1, vocAllL))
                let vAllClampedR = min(1, max(-1, vocAllR))
                if keepBacking {
                    instL[i] = karaL; instR[i] = karaR
                    vocL[i] = leadL; vocR[i] = leadR
                    altInstL[i] = pureL; altInstR[i] = pureR
                    altVocL[i] = vAllClampedL; altVocR[i] = vAllClampedR
                } else {
                    instL[i] = pureL; instR[i] = pureR
                    vocL[i] = vAllClampedL; vocR[i] = vAllClampedR
                    altInstL[i] = karaL; altInstR[i] = karaR
                    altVocL[i] = leadL; altVocR[i] = leadR
                }
            }
            return (instL, instR, vocL, vocR, (altInstL, altInstR, altVocL, altVocR))
        } else if model.primaryIsVocals {
            for i in 0..<nFrames {
                let vl = primaryL[i], vr = primaryR[i]
                instL[i] = min(1, max(-1, mixL[i] - vl))
                instR[i] = min(1, max(-1, mixR[i] - vr))
                vocL[i] = min(1, max(-1, vl))
                vocR[i] = min(1, max(-1, vr))
            }
        } else {
            for i in 0..<nFrames {
                let il = primaryL[i], ir = primaryR[i]
                instL[i] = min(1, max(-1, il))
                instR[i] = min(1, max(-1, ir))
                vocL[i] = min(1, max(-1, mixL[i] - il))
                vocR[i] = min(1, max(-1, mixR[i] - ir))
            }
        }
        return (instL, instR, vocL, vocR, nil)
    }

    /// 4D KTakeRoFormerTinyL v3-2K 1.5s (`极速提取`, 4096/2048 dual FFT, 128 frames ≈ 1.474s, ~16.6ms/chunk on Apple Silicon GPU).
    private static func runFastRoformer(
        mixL: [Float],
        mixR: [Float],
        weights: URL,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> ([Float], [Float], [Float], [Float]) {
        let nFrames = mixL.count
        let mlModel = try loadFastRoformerCoreML(from: weights)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
        let outputName = mlModel.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
        let inCols = fastModelBins * 4  // 8196
        let outCols = fastMaskBins * 4  // 4100
        let inElemCount = fastFrames * inCols
        let outElemCount = fastFrames * outCols

        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: fastFrames), NSNumber(value: inCols)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 3 && inStrides[2] == 1 && inStrides[1] == inCols)

        let chunkLen = fastChunkSamples
        let step = fastOfflineStepSamples
        let margin = fastOfflineMarginSamples
        let effLen = chunkLen - 2 * margin
        let ovLen = max(1, effLen - step)
        let fadeLen = margin + ovLen
        var starts: [Int] = []
        var pos = 0
        while pos < nFrames {
            starts.append(pos)
            if pos + chunkLen >= nFrames { break }
            pos += step
        }

        // Edge-trimmed raised-cosine window (suppresses non-causal chunk edges cleanly)
        var wChunk = [Float](repeating: 0.0, count: chunkLen)
        for i in 0..<effLen {
            let w: Float
            if i < ovLen {
                w = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(max(1, ovLen - 1))))
            } else if i >= effLen - ovLen {
                let k = i - (effLen - ovLen)
                w = Float(0.5 + 0.5 * cos(Double.pi * Double(k) / Double(max(1, ovLen - 1))))
            } else {
                w = 1.0
            }
            wChunk[margin + i] = w
        }

        let stft = DualFftRoformerStft(modelFft: fastModelFft, maskFft: fastMaskFft, hop: fastHop)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var stftIn = [Float](repeating: 0, count: inElemCount)
        var maskOut = [Float](repeating: 0, count: outElemCount)
        var vocChunkL = [Float](repeating: 0, count: chunkLen)
        var vocChunkR = [Float](repeating: 0, count: chunkLen)

        var vocAccL = [Float](repeating: 0, count: nFrames)
        var vocAccR = [Float](repeating: 0, count: nFrames)
        var weightAcc = [Float](repeating: 0, count: nFrames)

        let totalChunks = starts.count
        let startTime = CFAbsoluteTimeGetCurrent()
        status("正在提取伴奏…")

        for (idx, start) in starts.enumerated() {
            try Task.checkCancellation()

            vDSP_vclr(&partL, 1, vDSP_Length(chunkLen))
            vDSP_vclr(&partR, 1, vDSP_Length(chunkLen))
            let copyCount = min(chunkLen, nFrames - start)
            if copyCount > 0 {
                let byteCount = copyCount * MemoryLayout<Float>.stride
                mixL.withUnsafeBufferPointer { srcPtr in
                    partL.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
                mixR.withUnsafeBufferPointer { srcPtr in
                    partR.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
            }

            stft.forwardModelInto(left: partL, right: partR, numFrames: fastFrames, out: &stftIn)

            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                stftIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, inElemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2]
                        for t in 0..<fastFrames {
                            let srcRow = t * inCols
                            let dstRow = t * s1
                            if s2 == 1 {
                                memcpy(dstPtr + dstRow, srcBase + srcRow, inCols * MemoryLayout<Float>.stride)
                            } else {
                                for c in 0..<inCols {
                                    dstPtr[dstRow + c * s2] = srcBase[srcRow + c]
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: outputName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 极速推理未返回有效输出张量。")
                }
                let outStrides = outArray.strides.map { $0.intValue }
                let outContiguous = (outStrides.count == 3 && outStrides[2] == 1 && outStrides[1] == outCols)
                maskOut.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    if outArray.dataType == .float32 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                        if outContiguous {
                            memcpy(dstBase, srcPtr, outElemCount * MemoryLayout<Float>.stride)
                        } else {
                            let s1 = outStrides[1], s2 = outStrides[2]
                            for t in 0..<fastFrames {
                                let dstRow = t * outCols
                                let srcRow = t * s1
                                if s2 == 1 {
                                    memcpy(dstBase + dstRow, srcPtr + srcRow, outCols * MemoryLayout<Float>.stride)
                                } else {
                                    for c in 0..<outCols {
                                        dstBase[dstRow + c] = srcPtr[srcRow + c * s2]
                                    }
                                }
                            }
                        }
                    } else if outArray.dataType == .float16 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                        let s1 = outStrides[1], s2 = outStrides[2]
                        for t in 0..<fastFrames {
                            let dstRow = t * outCols
                            let srcRow = t * s1
                            for c in 0..<outCols {
                                dstBase[dstRow + c] = float16ToFloat(srcPtr[srcRow + c * s2])
                            }
                        }
                    }
                }
            }

            stft.applyMaskAndInverse(
                left: partL,
                right: partR,
                mask: maskOut,
                numFrames: fastFrames,
                outLength: chunkLen,
                outL: &vocChunkL,
                outR: &vocChunkR
            )

            let isFirst = (idx == 0)
            let isLast = (idx == totalChunks - 1)
            for i in 0..<copyCount {
                let w: Float
                if isFirst && i < fadeLen {
                    w = 1.0
                } else if isLast && i >= fadeLen {
                    w = 1.0
                } else {
                    w = wChunk[i]
                }
                vocAccL[start + i] += vocChunkL[i] * w
                vocAccR[start + i] += vocChunkR[i] * w
                weightAcc[start + i] += w
            }

            let completed = idx + 1
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }

        var instL = [Float](repeating: 0, count: nFrames)
        var instR = [Float](repeating: 0, count: nFrames)
        var vocL = [Float](repeating: 0, count: nFrames)
        var vocR = [Float](repeating: 0, count: nFrames)
        for i in 0..<nFrames {
            let invW = 1.0 / max(1e-8, weightAcc[i])
            let vl = vocAccL[i] * invW
            let vr = vocAccR[i] * invW
            instL[i] = min(1, max(-1, mixL[i] - vl))
            instR[i] = min(1, max(-1, mixR[i] - vr))
            vocL[i] = min(1, max(-1, vl))
            vocR[i] = min(1, max(-1, vr))
        }
        return (instL, instR, vocL, vocR)
    }

    private static func decodeStereo44k(url: URL) throws -> ([Float], [Float]) {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 2,
            interleaved: false
        ) else {
            throw AppFailure(message: "无法创建 44.1 kHz 立体声解码格式。")
        }

        var outL: [Float] = []
        var outR: [Float] = []
        let estFrames = Int(Double(file.length) * Double(sampleRate) / max(1, srcFormat.sampleRate)) + 4096
        outL.reserveCapacity(estFrames)
        outR.reserveCapacity(estFrames)

        if srcFormat.sampleRate == dstFormat.sampleRate && srcFormat.channelCount == 2 && !srcFormat.isInterleaved && srcFormat.commonFormat == .pcmFormatFloat32 {
            let bufSize: AVAudioFrameCount = 32768
            guard let buf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: bufSize) else {
                throw AppFailure(message: "无法分配音频解码缓冲区。")
            }
            while file.framePosition < file.length {
                buf.frameLength = 0
                do {
                    try file.read(into: buf)
                } catch {
                    let nearEnd = file.framePosition + 65_536 >= file.length
                    let isGenericNil = (error as NSError).domain == "Foundation._GenericObjCError"
                    if !outL.isEmpty && (nearEnd || isGenericNil) {
                        break
                    }
                    throw error
                }
                let count = Int(buf.frameLength)
                if count == 0 { break }
                if let ch = buf.floatChannelData {
                    outL.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                    outR.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
                }
            }
            return (outL, outR)
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw AppFailure(message: "无法创建音频重采样转换器。")
        }
        let inCap: AVAudioFrameCount = 16384
        let outCap: AVAudioFrameCount = 32768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inCap),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else {
            throw AppFailure(message: "无法分配重采样缓冲区。")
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
                    inBuf.frameLength = 0
                    try file.read(into: inBuf)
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
            let count = Int(outBuf.frameLength)
            if count > 0, let ch = outBuf.floatChannelData {
                outL.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                outR.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
            }
            if status == .endOfStream || (reachedEOF && count == 0) { break }
        }
        return (outL, outR)
    }

    @discardableResult
    static func writeAdaptiveStem(
        left: [Float],
        right: [Float],
        to url: URL,
        profile: StemEncodingProfile,
        isVocal: Bool
    ) throws -> URL {
        let ext = profile.fileExtension.lowercased()
        if ext == "wav" {
            try writeStereoWav(left: left, right: right, to: url)
            return url
        }
        let settings: [String: Any]
        if ext == "flac" {
            settings = [
                AVFormatIDKey: kAudioFormatFLAC,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16
            ]
        } else {
            let bitrate = isVocal ? profile.vocalBitrateBps : profile.backingBitrateBps
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Double(sampleRate),
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: max(96_000, bitrate)
            ]
        }
        do {
            try writeStereoAudio(left: left, right: right, to: url, settings: settings)
            let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if sz >= 512 {
                return url
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
        }
        // Safe fallback to uncompressed 16-bit WAV if CoreAudio rejects format on an unusual host
        let wavURL = url.deletingPathExtension().appendingPathExtension("wav")
        try writeStereoWav(left: left, right: right, to: wavURL)
        return wavURL
    }

    static func writeStereoWav(left: [Float], right: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        try writeStereoAudio(left: left, right: right, to: url, settings: settings)
    }

    private static func writeStereoAudio(left: [Float], right: [Float], to url: URL, settings: [String: Any]) throws {
        let count = min(left.count, right.count)
        let outFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkCap = 65536
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 2, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunkCap)) else {
            throw AppFailure(message: "无法分配 WAV 写入缓冲区。")
        }
        var offset = 0
        while offset < count {
            let n = min(chunkCap, count - offset)
            buf.frameLength = AVAudioFrameCount(n)
            if let ch = buf.floatChannelData {
                left.withUnsafeBufferPointer { lPtr in
                    _ = memcpy(ch[0], lPtr.baseAddress! + offset, n * MemoryLayout<Float>.stride)
                }
                right.withUnsafeBufferPointer { rPtr in
                    _ = memcpy(ch[1], rPtr.baseAddress! + offset, n * MemoryLayout<Float>.stride)
                }
            }
            try outFile.write(from: buf)
            offset += n
        }
    }
}

/// Hardware-accelerated dual-FFT (4096 analysis + 2048 masked synthesis) STFT/iSTFT for Mini-BS-RoFormer V2.5.
private final class DualFftRoformerStft {
    let modelFft: Int
    let maskFft: Int
    let hop: Int
    private let modelHalf: Int
    private let maskHalf: Int
    private let modelBins: Int
    private let maskBins: Int

    private let winModel: [Float]
    private let winMask: [Float]
    private let winMaskScaled: [Float]
    private let winMaskSq: [Float]

    private let dftModelFwd: vDSP_DFT_Setup?
    private let dftMaskFwd: vDSP_DFT_Setup?
    private let dftMaskInv: vDSP_DFT_Setup?

    private var mInRe: [Float]
    private var mInIm: [Float]
    private var mOutRe: [Float]
    private var mOutIm: [Float]

    private var kInRe: [Float]
    private var kInIm: [Float]
    private var kOutRe: [Float]
    private var kOutIm: [Float]

    private var accL: [Float] = []
    private var accR: [Float] = []
    private var env: [Float] = []
    private var cachedEnvFrames = -1
    private var cachedEnvOutLength = -1

    init(modelFft: Int = 4096, maskFft: Int = 2048, hop: Int = 512) {
        self.modelFft = modelFft
        self.maskFft = maskFft
        self.hop = hop
        self.modelHalf = modelFft / 2
        self.maskHalf = maskFft / 2
        self.modelBins = modelHalf + 1
        self.maskBins = maskHalf + 1

        self.winModel = (0..<modelFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(modelFft))) }
        let wm = (0..<maskFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(maskFft))) }
        self.winMask = wm
        var invK = 1.0 / Float(maskFft)
        var wmScaled = [Float](repeating: 0, count: maskFft)
        vDSP_vsmul(wm, 1, &invK, &wmScaled, 1, vDSP_Length(maskFft))
        self.winMaskScaled = wmScaled
        var wmSq = [Float](repeating: 0, count: maskFft)
        vDSP_vsq(wm, 1, &wmSq, 1, vDSP_Length(maskFft))
        self.winMaskSq = wmSq

        self.mInRe = [Float](repeating: 0, count: modelFft)
        self.mInIm = [Float](repeating: 0, count: modelFft)
        self.mOutRe = [Float](repeating: 0, count: modelFft)
        self.mOutIm = [Float](repeating: 0, count: modelFft)

        self.kInRe = [Float](repeating: 0, count: maskFft)
        self.kInIm = [Float](repeating: 0, count: maskFft)
        self.kOutRe = [Float](repeating: 0, count: maskFft)
        self.kOutIm = [Float](repeating: 0, count: maskFft)

        self.dftModelFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(modelFft), .FORWARD)
        self.dftMaskFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(maskFft), .FORWARD)
        self.dftMaskInv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(maskFft), .INVERSE)
    }

    deinit {
        if let d = dftModelFwd { vDSP_DFT_DestroySetup(d) }
        if let d = dftMaskFwd { vDSP_DFT_DestroySetup(d) }
        if let d = dftMaskInv { vDSP_DFT_DestroySetup(d) }
    }

    func forwardModelInto(left: [Float], right: [Float], numFrames: Int, out: inout [Float]) {
        guard let fwd = dftModelFwd, !left.isEmpty, right.count >= left.count else { return }
        let rowStride = modelBins * 4
        let srcCount = left.count
        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let chOff = ch * 2
            for t in 0..<numFrames {
                let start = t * hop - modelHalf
                if start >= 0 && start + modelFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, winModel, 1, &mInRe, 1, vDSP_Length(modelFft))
                    }
                } else {
                    for i in 0..<modelFft {
                        mInRe[i] = src[reflectIndex(start + i, len: srcCount)] * winModel[i]
                    }
                }
                vDSP_vclr(&mInIm, 1, vDSP_Length(modelFft))
                vDSP_DFT_Execute(fwd, mInRe, mInIm, &mOutRe, &mOutIm)
                let base = t * rowStride + chOff
                for f in 0..<modelBins {
                    let idx = base + f * 4
                    out[idx] = mOutRe[f]
                    out[idx + 1] = mOutIm[f]
                }
            }
        }
    }

    func applyMaskAndInverse(
        left: [Float],
        right: [Float],
        mask: [Float],
        numFrames: Int,
        outLength: Int,
        outL: inout [Float],
        outR: inout [Float]
    ) {
        guard let fwd = dftMaskFwd, let inv = dftMaskInv, !left.isEmpty, right.count >= left.count else { return }
        let rowStride = maskBins * 4
        let srcCount = left.count
        let paddedLen = outLength + maskFft

        if accL.count != paddedLen {
            accL = [Float](repeating: 0, count: paddedLen)
            accR = [Float](repeating: 0, count: paddedLen)
        } else {
            vDSP_vclr(&accL, 1, vDSP_Length(paddedLen))
            vDSP_vclr(&accR, 1, vDSP_Length(paddedLen))
        }

        if cachedEnvFrames != numFrames || cachedEnvOutLength != outLength || env.count != paddedLen {
            if env.count != paddedLen {
                env = [Float](repeating: 0, count: paddedLen)
            } else {
                vDSP_vclr(&env, 1, vDSP_Length(paddedLen))
            }
            for t in 0..<numFrames {
                let pos = t * hop
                let count = min(maskFft, paddedLen - pos)
                if count > 0 {
                    env.withUnsafeMutableBufferPointer { dst in
                        vDSP_vadd(dst.baseAddress! + pos, 1, winMaskSq, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                    }
                }
            }
            cachedEnvFrames = numFrames
            cachedEnvOutLength = outLength
        }

        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let chOff = ch * 2
            for t in 0..<numFrames {
                let start = t * hop - maskHalf
                if start >= 0 && start + maskFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, winMask, 1, &kInRe, 1, vDSP_Length(maskFft))
                    }
                } else {
                    for i in 0..<maskFft {
                        kInRe[i] = src[reflectIndex(start + i, len: srcCount)] * winMask[i]
                    }
                }
                vDSP_vclr(&kInIm, 1, vDSP_Length(maskFft))
                vDSP_DFT_Execute(fwd, kInRe, kInIm, &kOutRe, &kOutIm)

                let base = t * rowStride + chOff
                for f in 0..<maskBins {
                    let idx = base + f * 4
                    let sr = kOutRe[f]
                    let si = kOutIm[f]
                    let mr = mask[idx]
                    let mi = mask[idx + 1]
                    let yr = sr * mr - si * mi
                    let yi = sr * mi + si * mr
                    kInRe[f] = yr
                    kInIm[f] = yi
                    if f > 0 && f < maskHalf {
                        kInRe[maskFft - f] = yr
                        kInIm[maskFft - f] = -yi
                    }
                }
                vDSP_DFT_Execute(inv, kInRe, kInIm, &kOutRe, &kOutIm)
                vDSP_vmul(kOutRe, 1, winMaskScaled, 1, &kInRe, 1, vDSP_Length(maskFft))

                let pos = t * hop
                let count = min(maskFft, paddedLen - pos)
                if count > 0 {
                    if ch == 0 {
                        accL.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, kInRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    } else {
                        accR.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, kInRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    }
                }
            }
        }

        if outL.count != outLength { outL = [Float](repeating: 0, count: outLength) }
        if outR.count != outLength { outR = [Float](repeating: 0, count: outLength) }
        for i in 0..<outLength {
            let w = env[maskHalf + i]
            if w > 1e-6 {
                outL[i] = accL[maskHalf + i] / w
                outR[i] = accR[maskHalf + i] / w
            } else {
                outL[i] = 0
                outR[i] = 0
            }
        }
    }

    @inline(__always)
    private func reflectIndex(_ idx: Int, len: Int) -> Int {
        if len <= 1 { return 0 }
        var i = idx
        while i < 0 || i >= len {
            if i < 0 { i = -i }
            if i >= len { i = 2 * len - 2 - i }
        }
        return i
    }
}


private final class CoreMLRoformerStft {
    let nFft: Int
    let hopLength: Int
    let dimF: Int
    private let half: Int
    private let window: [Float]
    private let windowScaled: [Float]
    private let winSq: [Float]
    private let dftFwd: vDSP_DFT_Setup?
    private let dftInv: vDSP_DFT_Setup?

    private var inRe: [Float]
    private var inIm: [Float]
    private var outRe: [Float]
    private var outIm: [Float]

    private var istftAccL: [Float] = []
    private var istftAccR: [Float] = []
    private var istftEnv: [Float] = []
    private var cachedEnvFrames = -1
    private var cachedEnvOutLength = -1

    init(nFft: Int, hopLength: Int, dimF: Int) {
        self.nFft = nFft
        self.hopLength = hopLength
        self.dimF = dimF
        self.half = nFft / 2
        let win = (0..<nFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(nFft))) }
        self.window = win
        var invN = 1.0 / Float(nFft)
        var scaled = [Float](repeating: 0, count: nFft)
        vDSP_vsmul(win, 1, &invN, &scaled, 1, vDSP_Length(nFft))
        self.windowScaled = scaled
        var sq = [Float](repeating: 0, count: nFft)
        vDSP_vsq(win, 1, &sq, 1, vDSP_Length(nFft))
        self.winSq = sq

        self.inRe = [Float](repeating: 0, count: nFft)
        self.inIm = [Float](repeating: 0, count: nFft)
        self.outRe = [Float](repeating: 0, count: nFft)
        self.outIm = [Float](repeating: 0, count: nFft)

        self.dftFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFft), .FORWARD)
        self.dftInv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFft), .INVERSE)
    }

    deinit {
        if let dftFwd { vDSP_DFT_DestroySetup(dftFwd) }
        if let dftInv { vDSP_DFT_DestroySetup(dftInv) }
    }

    func forwardInto(left: [Float], right: [Float], numFrames: Int, out: inout [Float]) {
        guard let fwd = dftFwd else { return }
        let strideC = dimF * numFrames
        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let srcCount = src.count
            let baseRe = (ch * 2) * strideC
            let baseIm = (ch * 2 + 1) * strideC
            for t in 0..<numFrames {
                let start = t * hopLength - half
                if start >= 0 && start + nFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, window, 1, &inRe, 1, vDSP_Length(nFft))
                    }
                } else {
                    for i in 0..<nFft {
                        let idx = reflectIndex(start + i, len: srcCount)
                        inRe[i] = src[idx] * window[i]
                    }
                }
                vDSP_vclr(&inIm, 1, vDSP_Length(nFft))
                vDSP_DFT_Execute(fwd, inRe, inIm, &outRe, &outIm)
                for f in 0..<dimF {
                    out[baseRe + f * numFrames + t] = outRe[f]
                    out[baseIm + f * numFrames + t] = outIm[f]
                }
            }
        }
    }

    func inverseInto(spec: [Float], numFrames: Int, outLength: Int, outL: inout [Float], outR: inout [Float]) {
        guard let inv = dftInv else { return }
        let strideC = dimF * numFrames
        let paddedLen = outLength + nFft

        if istftAccL.count != paddedLen {
            istftAccL = [Float](repeating: 0, count: paddedLen)
            istftAccR = [Float](repeating: 0, count: paddedLen)
        } else {
            vDSP_vclr(&istftAccL, 1, vDSP_Length(paddedLen))
            vDSP_vclr(&istftAccR, 1, vDSP_Length(paddedLen))
        }

        if cachedEnvFrames != numFrames || cachedEnvOutLength != outLength || istftEnv.count != paddedLen {
            if istftEnv.count != paddedLen {
                istftEnv = [Float](repeating: 0, count: paddedLen)
            } else {
                vDSP_vclr(&istftEnv, 1, vDSP_Length(paddedLen))
            }
            for t in 0..<numFrames {
                let pos = t * hopLength
                let count = min(nFft, paddedLen - pos)
                if count > 0 {
                    istftEnv.withUnsafeMutableBufferPointer { dst in
                        vDSP_vadd(dst.baseAddress! + pos, 1, winSq, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                    }
                }
            }
            cachedEnvFrames = numFrames
            cachedEnvOutLength = outLength
        }

        for ch in 0..<2 {
            let baseRe = (ch * 2) * strideC
            let baseIm = (ch * 2 + 1) * strideC
            for t in 0..<numFrames {
                vDSP_vclr(&inRe, 1, vDSP_Length(nFft))
                vDSP_vclr(&inIm, 1, vDSP_Length(nFft))
                for f in 0..<dimF {
                    let re = spec[baseRe + f * numFrames + t]
                    let im = spec[baseIm + f * numFrames + t]
                    inRe[f] = re
                    inIm[f] = im
                    if f > 0 && f < half {
                        inRe[nFft - f] = re
                        inIm[nFft - f] = -im
                    }
                }
                vDSP_DFT_Execute(inv, inRe, inIm, &outRe, &outIm)
                vDSP_vmul(outRe, 1, windowScaled, 1, &inRe, 1, vDSP_Length(nFft))
                let pos = t * hopLength
                let count = min(nFft, paddedLen - pos)
                if count > 0 {
                    if ch == 0 {
                        istftAccL.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, inRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    } else {
                        istftAccR.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, inRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    }
                }
            }
        }

        if outL.count != outLength { outL = [Float](repeating: 0, count: outLength) }
        if outR.count != outLength { outR = [Float](repeating: 0, count: outLength) }
        for i in 0..<outLength {
            let w = istftEnv[half + i]
            if w > 1e-6 {
                outL[i] = istftAccL[half + i] / w
                outR[i] = istftAccR[half + i] / w
            } else {
                outL[i] = 0
                outR[i] = 0
            }
        }
    }

    @inline(__always)
    private func reflectIndex(_ idx: Int, len: Int) -> Int {
        if len <= 1 { return 0 }
        var i = idx
        while i < 0 || i >= len {
            if i < 0 { i = -i }
            if i >= len { i = 2 * len - 2 - i }
        }
        return i
    }
}

/// Reusable single-window CoreML KTakeRoFormerTinyL v3-2K separator (`KTakeRoFormerTiny.ktm`) for live streaming audio capture.
/// Automatically decrypts 3-layer KTM3 vault in an ephemeral 0700 dir (unlinked immediately after load) and selects
/// the best available hardware compute unit (`.cpuAndGPU` -> `.cpuAndNeuralEngine` -> `.cpuOnly`).
final class FastRoformerLiveChunkProcessor: @unchecked Sendable {
    static let sampleRate: Int = 44_100
    static let hop: Int = 512
    static let frames: Int = 128
    static let windowSamples: Int = (frames - 1) * hop // 65,024 samples (~1.474s @ 44.1 kHz)

    private static let modelFft = 4096
    private static let maskFft = 2048
    private static let inCols = 2049 * 4
    private static let outCols = 1025 * 4

    private(set) var activeComputeLabel: String
    private var activeTier: AccompanimentExtractor.FastModelTier
    private var mlModel: MLModel
    private var inputName: String
    private var outputName: String
    private var consecutiveSlowWindows: Int = 0
    private let inArray: MLMultiArray
    private let inStrides: [Int]
    private let inContiguous: Bool
    private let stft: DualFftRoformerStft
    private var padL: [Float]
    private var padR: [Float]
    private var stftIn: [Float]
    private var maskOut: [Float]
    private var vocL: [Float]
    private var vocR: [Float]
    private var instLBuf: [Float]
    private var instRBuf: [Float]

    init(weights: URL) throws {
        let model: MLModel
        let label: String
        let tier: AccompanimentExtractor.FastModelTier
        if weights.pathExtension.lowercased() == "ktm" {
            let loaded = try AccompanimentExtractor.loadFastRoformerAuto(forLiveCapture: true)
            model = loaded.model
            label = loaded.label
            tier = loaded.tier
        } else {
            var loadedModel: MLModel?
            var loadedLabel = "CPU"
            let candidates: [(MLComputeUnits, String)] = [
                (.cpuAndGPU, "Metal GPU"),
                (.cpuAndNeuralEngine, "Neural Engine"),
                (.cpuOnly, "CPU")
            ]
            var lastError: Error?
            for (units, name) in candidates {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = units
                do {
                    loadedModel = try MLModel(contentsOf: weights, configuration: cfg)
                    loadedLabel = name
                    break
                } catch {
                    lastError = error
                }
            }
            guard let unwrapped = loadedModel else {
                throw lastError ?? AppFailure(message: "无法启动实时消人声功能。")
            }
            model = unwrapped
            label = loadedLabel
            tier = .tiny
        }
        self.mlModel = model
        self.activeComputeLabel = label
        self.activeTier = tier
        self.inputName = model.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
        self.outputName = model.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
        let arr = try MLMultiArray(
            shape: [1, NSNumber(value: Self.frames), NSNumber(value: Self.inCols)],
            dataType: .float32
        )
        self.inArray = arr
        let strides = arr.strides.map { $0.intValue }
        self.inStrides = strides
        self.inContiguous = (strides.count == 3 && strides[2] == 1 && strides[1] == Self.inCols)
        self.stft = DualFftRoformerStft(modelFft: Self.modelFft, maskFft: Self.maskFft, hop: Self.hop)
        self.padL = [Float](repeating: 0, count: Self.windowSamples)
        self.padR = [Float](repeating: 0, count: Self.windowSamples)
        self.stftIn = [Float](repeating: 0, count: Self.frames * Self.inCols)
        self.maskOut = [Float](repeating: 0, count: Self.frames * Self.outCols)
        self.vocL = [Float](repeating: 0, count: Self.windowSamples)
        self.vocR = [Float](repeating: 0, count: Self.windowSamples)
        self.instLBuf = [Float](repeating: 0, count: Self.windowSamples)
        self.instRBuf = [Float](repeating: 0, count: Self.windowSamples)
    }

    /// Runs vocal removal on a stereo window (padded/truncated to `windowSamples`) and returns `(instL, instR)`.
    func separateWindow(left: [Float], right: [Float]) throws -> (instL: [Float], instR: [Float]) {
        let n = Self.windowSamples
        let copyN = min(n, min(left.count, right.count))
        let offset = n - copyN // Right-align latest audio so the fresh tail is at the end of the window
        padL.withUnsafeMutableBufferPointer { dst in
            if offset > 0 { memset(dst.baseAddress!, 0, offset * MemoryLayout<Float>.stride) }
            if copyN > 0 {
                left.withUnsafeBufferPointer { src in
                    _ = memcpy(dst.baseAddress! + offset, src.baseAddress!, copyN * MemoryLayout<Float>.stride)
                }
            }
        }
        padR.withUnsafeMutableBufferPointer { dst in
            if offset > 0 { memset(dst.baseAddress!, 0, offset * MemoryLayout<Float>.stride) }
            if copyN > 0 {
                right.withUnsafeBufferPointer { src in
                    _ = memcpy(dst.baseAddress! + offset, src.baseAddress!, copyN * MemoryLayout<Float>.stride)
                }
            }
        }

        stft.forwardModelInto(left: padL, right: padR, numFrames: Self.frames, out: &stftIn)

        let inElemCount = Self.frames * Self.inCols
        let outElemCount = Self.frames * Self.outCols
        try autoreleasepool {
            let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
            stftIn.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress else { return }
                if inContiguous {
                    memcpy(dstPtr, srcBase, inElemCount * MemoryLayout<Float>.stride)
                } else {
                    let s1 = inStrides[1], s2 = inStrides[2]
                    for t in 0..<Self.frames {
                        let srcRow = t * Self.inCols
                        let dstRow = t * s1
                        if s2 == 1 {
                            memcpy(dstPtr + dstRow, srcBase + srcRow, Self.inCols * MemoryLayout<Float>.stride)
                        } else {
                            for c in 0..<Self.inCols { dstPtr[dstRow + c * s2] = srcBase[srcRow + c] }
                        }
                    }
                }
            }

            let inferT0 = CFAbsoluteTimeGetCurrent()
            let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
            var result: MLFeatureProvider
            do {
                result = try mlModel.prediction(from: provider)
            } catch {
                if activeTier == .medium, let fallback = try? AccompanimentExtractor.loadFastRoformerAuto(forLiveCapture: true, forceTiny: true) {
                    AccompanimentExtractor.markMediumDisabledForProcess(reason: "live prediction error: \(error.localizedDescription)")
                    self.mlModel = fallback.model
                    self.activeComputeLabel = fallback.label
                    self.activeTier = .tiny
                    self.inputName = fallback.model.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
                    self.outputName = fallback.model.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
                    let fbProvider = try MLDictionaryFeatureProvider(dictionary: [self.inputName: inArray])
                    result = try self.mlModel.prediction(from: fbProvider)
                } else {
                    throw error
                }
            }
            let inferMs = (CFAbsoluteTimeGetCurrent() - inferT0) * 1000.0
            if activeTier == .medium {
                if inferMs > 300.0 {
                    consecutiveSlowWindows += 1
                    if consecutiveSlowWindows >= 3,
                       let fallback = try? AccompanimentExtractor.loadFastRoformerAuto(forLiveCapture: true, forceTiny: true) {
                        self.mlModel = fallback.model
                        self.activeComputeLabel = fallback.label
                        self.activeTier = .tiny
                        self.inputName = fallback.model.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
                        self.outputName = fallback.model.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
                        fputs(String(format: "[KTake] LiveCapture hot-switched to Tiny after slow windows (%.1fms)\n", inferMs), stderr)
                    }
                } else {
                    consecutiveSlowWindows = 0
                }
            }
            guard let outArray = result.featureValue(for: outputName)?.multiArrayValue else {
                throw AppFailure(message: "实时消人声处理失败，请重试。")
            }
            let outStrides = outArray.strides.map { $0.intValue }
            let outContiguous = (outStrides.count == 3 && outStrides[2] == 1 && outStrides[1] == Self.outCols)
            maskOut.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                if outArray.dataType == .float32 {
                    let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                    if outContiguous {
                        memcpy(dstBase, srcPtr, outElemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = outStrides[1], s2 = outStrides[2]
                        for t in 0..<Self.frames {
                            let dstRow = t * Self.outCols
                            let srcRow = t * s1
                            if s2 == 1 {
                                memcpy(dstBase + dstRow, srcPtr + srcRow, Self.outCols * MemoryLayout<Float>.stride)
                            } else {
                                for c in 0..<Self.outCols { dstBase[dstRow + c] = srcPtr[srcRow + c * s2] }
                            }
                        }
                    }
                } else if outArray.dataType == .float16 {
                    let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                    let s1 = outStrides[1], s2 = outStrides[2]
                    for t in 0..<Self.frames {
                        let dstRow = t * Self.outCols
                        let srcRow = t * s1
                        for c in 0..<Self.outCols { dstBase[dstRow + c] = Self.halfToFloat(srcPtr[srcRow + c * s2]) }
                    }
                }
            }
        }

        stft.applyMaskAndInverse(
            left: padL, right: padR, mask: maskOut,
            numFrames: Self.frames, outLength: n,
            outL: &vocL, outR: &vocR
        )

        vDSP_vsub(vocL, 1, padL, 1, &instLBuf, 1, vDSP_Length(n))
        vDSP_vsub(vocR, 1, padR, 1, &instRBuf, 1, vDSP_Length(n))
        return (instLBuf, instRBuf)
    }

    private static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F)
        let frac = UInt32(h & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e: Int32 = -14
            while (f & 0x0400) == 0 { f <<= 1; e -= 1 }
            f &= 0x03FF
            let bits = sign | UInt32(e + 127) << 23 | (f << 13)
            return Float(bitPattern: bits)
        } else if exp == 31 {
            let bits = sign | 0x7F80_0000 | (frac << 13)
            return Float(bitPattern: bits)
        }
        let bits = sign | UInt32(exp - 15 + 127) << 23 | (frac << 13)
        return Float(bitPattern: bits)
    }
}
