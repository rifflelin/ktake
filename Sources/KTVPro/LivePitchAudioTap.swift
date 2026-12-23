@preconcurrency import AVFoundation
import MediaToolbox
import os

/// Real-time-safe stereo Int16 PCM overlay for continuous 0%–100% guide vocal blending
/// inside `LivePitchTapController` (zero disk I/O or heap allocation on the audio thread).
final class MacVocalOverlayBuffer: @unchecked Sendable {
    enum Mode: Sendable {
        /// Overlay holds the isolated `.vocals.wav` stem (`out = clamp(inst + blend * voc)`).
        case additive
        /// Overlay holds the full original audio (`out = inst * (1 - blend) + orig * blend`).
        case crossfade
        /// Base track is raw original and overlay holds extracted instrumental (`out = orig * blend + inst * (1 - blend)`).
        case inverseCrossfade
    }

    let sampleRate: Double
    let totalFrames: Int
    let mode: Mode
    private let interleavedPCM: [Int16]

    init(sampleRate: Double, interleavedPCM: [Int16], mode: Mode) {
        self.sampleRate = max(8_000, sampleRate)
        self.interleavedPCM = interleavedPCM
        self.totalFrames = interleavedPCM.count / 2
        self.mode = mode
    }

    /// Decodes any audio file (16/24/32-bit WAV, M4A, MP3, FLAC, mono/stereo) into compact interleaved Int16 PCM off the main thread.
    static func load(url: URL, mode: Mode) throws -> MacVocalOverlayBuffer {
        let file = try AVAudioFile(forReading: url)
        let sr = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44_100
        let chCount = Int(file.processingFormat.channelCount)
        let estimated = Int(max(0, file.length))
        var pcm: [Int16] = []
        pcm.reserveCapacity(estimated * 2)

        let chunkFrames: AVAudioFrameCount = 16_384
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else {
            throw NSError(domain: "MacVocalOverlayBuffer", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法初始化伴唱叠加缓冲区"])
        }
        while file.framePosition < file.length {
            if Task.isCancelled { throw CancellationError() }
            let remaining = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), file.length - file.framePosition))
            if remaining == 0 { break }
            srcBuf.frameLength = remaining
            try file.read(into: srcBuf, frameCount: remaining)
            let n = Int(srcBuf.frameLength)
            if n <= 0 { break }
            guard let ptrL = srcBuf.floatChannelData?[0] else { break }
            let ptrR = chCount >= 2 ? (srcBuf.floatChannelData?[1] ?? ptrL) : ptrL
            for i in 0..<n {
                let rawL = ptrL[i]
                let rawR = ptrR[i]
                let fl = rawL.isFinite ? max(-1.0, min(1.0, rawL)) : 0
                let fr = rawR.isFinite ? max(-1.0, min(1.0, rawR)) : 0
                pcm.append(Int16((fl * 32767.0).rounded()))
                pcm.append(Int16((fr * 32767.0).rounded()))
            }
        }
        return MacVocalOverlayBuffer(sampleRate: sr, interleavedPCM: pcm, mode: mode)
    }

    @inline(__always)
    private func sampleAt(index i: Int, startSec: Double, startFrame: Int, sameRate: Bool, stepRatio: Double) -> (Float, Float) {
        let invScale: Float = 1.0 / 32768.0
        if sameRate {
            let f = startFrame + i
            guard f >= 0 && f < totalFrames else { return (0, 0) }
            let p = f * 2
            return (Float(interleavedPCM[p]) * invScale, Float(interleavedPCM[p + 1]) * invScale)
        }
        let pos = startSec * sampleRate + Double(i) * stepRatio
        guard pos >= 0 && pos < Double(totalFrames) else { return (0, 0) }
        let i0 = Int(pos)
        let i1 = min(totalFrames - 1, i0 + 1)
        let frac = Float(pos - Double(i0))
        let p0 = i0 * 2
        let p1 = i1 * 2
        let l0 = Float(interleavedPCM[p0]) * invScale
        let r0 = Float(interleavedPCM[p0 + 1]) * invScale
        let l1 = Float(interleavedPCM[p1]) * invScale
        let r1 = Float(interleavedPCM[p1 + 1]) * invScale
        return (l0 + (l1 - l0) * frac, r0 + (r1 - r0) * frac)
    }

    func blendInto(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        isInterleaved: Bool,
        frameCount: Int,
        startSec: Double,
        outputSampleRate: Double,
        targetBlend: Float,
        currentMix: inout Float
    ) {
        guard totalFrames > 0, frameCount > 0, outputSampleRate > 0, startSec.isFinite else { return }
        let clampedBlend = max(0, min(1, targetBlend))
        let clampedTarget = (mode == .inverseCrossfade) ? (1.0 - clampedBlend) : clampedBlend
        var m = currentMix
        if clampedTarget <= 0.0001 && m <= 0.0001 {
            currentMix = 0
            return
        }
        let startFrame = max(0, Int((startSec * sampleRate).rounded()))
        guard startFrame < totalFrames else { return }

        let fadeStep: Float = 1.0 / max(1.0, Float(0.025 * outputSampleRate))
        let sameRate = abs(outputSampleRate - sampleRate) < 1.0
        let stepRatio = sampleRate / outputSampleRate
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !abl.isEmpty else { return }

        if isInterleaved {
            guard let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(1, Int(abl[0].mNumberChannels))
            for i in 0..<frameCount {
                if m < clampedTarget { m = min(clampedTarget, m + fadeStep) }
                else if m > clampedTarget { m = max(clampedTarget, m - fadeStep) }
                let (ol, or) = sampleAt(index: i, startSec: startSec, startFrame: startFrame, sameRate: sameRate, stepRatio: stepRatio)
                let base = i * ch
                switch mode {
                case .additive:
                    if ch >= 2 {
                        ptr[base] = max(-1.0, min(1.0, ptr[base] + ol * m))
                        ptr[base + 1] = max(-1.0, min(1.0, ptr[base + 1] + or * m))
                    } else {
                        ptr[base] = max(-1.0, min(1.0, ptr[base] + 0.5 * (ol + or) * m))
                    }
                case .crossfade, .inverseCrossfade:
                    let inv = 1.0 - m
                    if ch >= 2 {
                        ptr[base] = ptr[base] * inv + ol * m
                        ptr[base + 1] = ptr[base + 1] * inv + or * m
                    } else {
                        ptr[base] = ptr[base] * inv + 0.5 * (ol + or) * m
                    }
                }
            }
        } else {
            guard let p0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let p1 = abl.count >= 2 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
            for i in 0..<frameCount {
                if m < clampedTarget { m = min(clampedTarget, m + fadeStep) }
                else if m > clampedTarget { m = max(clampedTarget, m - fadeStep) }
                let (ol, or) = sampleAt(index: i, startSec: startSec, startFrame: startFrame, sameRate: sameRate, stepRatio: stepRatio)
                if let p1 {
                    switch mode {
                    case .additive:
                        p0[i] = max(-1.0, min(1.0, p0[i] + ol * m))
                        p1[i] = max(-1.0, min(1.0, p1[i] + or * m))
                    case .crossfade, .inverseCrossfade:
                        let inv = 1.0 - m
                        p0[i] = p0[i] * inv + ol * m
                        p1[i] = p1[i] * inv + or * m
                    }
                } else {
                    let monoO = 0.5 * (ol + or)
                    switch mode {
                    case .additive:
                        p0[i] = max(-1.0, min(1.0, p0[i] + monoO * m))
                    case .crossfade, .inverseCrossfade:
                        p0[i] = p0[i] * (1.0 - m) + monoO * m
                    }
                }
            }
        }
        currentMix = m
    }
}

/// Real-time 0 ms polyphonic pitch-shifting, progressive live-backing, & continuous vocal-overlay tap attached directly to `AVPlayerItem.audioMix`.
/// Uses Signalsmith Stretch (Accelerate vDSP) with zero-copy bypass when `semitones == 0`,
/// and supports click-free 25–30 ms `inst <-> orig` / `+ vocalBlend * vocals` blending.
final class LivePitchTapController: @unchecked Sendable {
    private struct TapState {
        var semitones: Int = 0
        var progressive: MacProgressiveBackingBuffer? = nil
        var vocalOverlay: MacVocalOverlayBuffer? = nil
        var vocalBlend: Float = 0
        var fallbackActive: Bool = false
        var fallbackCursorSec: Double = 0
        var activeStretchLatencySec: Double = 0
        var preparedStretchLatencySec: Double = 0
    }
    private let state: OSAllocatedUnfairLock<TapState>
    private var stretchHandle: KTakeStretchHandle?
    private var channelCount: Int = 2
    private var processingSampleRate: Double = 44_100
    private var isInterleaved: Bool = false
    private var progressiveBlendMix: Float = 0
    private var overlayBlendMix: Float = 0

    init(initialSemitones: Int) {
        self.state = OSAllocatedUnfairLock(initialState: TapState(semitones: min(6, max(-6, initialSemitones))))
    }

    deinit {
        if let handle = stretchHandle {
            ktake_stretch_destroy(handle)
            stretchHandle = nil
        }
    }

    func setSemitones(_ value: Int) {
        let clamped = min(6, max(-6, value))
        state.withLock { st in
            st.semitones = clamped
            st.activeStretchLatencySec = clamped == 0 ? 0 : st.preparedStretchLatencySec
        }
    }

    /// Algorithmic latency introduced inside the MTAudioProcessingTap (invisible to AVPlayer.currentTime()).
    var currentLatencySeconds: Double {
        state.withLock { $0.activeStretchLatencySec }
    }

    func setProgressiveBacking(_ buffer: MacProgressiveBackingBuffer?) {
        state.withLock { st in
            st.progressive = buffer
            if buffer == nil {
                st.fallbackActive = false
            }
        }
    }

    func setVocalOverlay(_ overlay: MacVocalOverlayBuffer?, initialBlend: Float? = nil) {
        state.withLock { st in
            st.vocalOverlay = overlay
            if let b = initialBlend {
                st.vocalBlend = max(0, min(1, b))
            }
        }
    }

    func setVocalBlend(_ value: Float) {
        let clamped = max(0, min(1, value))
        state.withLock { st in
            st.vocalBlend = clamped
            st.progressive?.vocalBlend = clamped
        }
    }

    func hasVocalOverlay() -> Bool {
        state.withLock { $0.vocalOverlay != nil }
    }

    func isUsingProgressiveBuffer(_ buffer: MacProgressiveBackingBuffer) -> Bool {
        state.withLock { $0.progressive === buffer }
    }

    func notifySeek(seconds: Double) {
        state.withLock { st in
            st.fallbackCursorSec = max(0, seconds)
        }
    }

    var isBufferingLiveBacking: Bool {
        state.withLock { $0.progressive != nil && $0.fallbackActive }
    }

    fileprivate func prepare(format: AudioStreamBasicDescription) {
        if let old = stretchHandle {
            ktake_stretch_destroy(old)
            stretchHandle = nil
        }
        let sr = format.mSampleRate > 0 ? format.mSampleRate : 44_100
        let ch = max(1, min(2, Int(format.mChannelsPerFrame)))
        processingSampleRate = sr
        channelCount = ch
        isInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        progressiveBlendMix = 0
        overlayBlendMix = state.withLock { $0.vocalBlend }
        let handle = ktake_stretch_create(Int32(ch), Float(sr), 0, 1)
        let current = state.withLock { $0.semitones }
        ktake_stretch_set_semitones(handle, Float(current))
        let latSamples = Double(max(0, ktake_stretch_total_latency(handle)))
        let latSec = latSamples / max(8_000, sr)
        state.withLock { st in
            st.preparedStretchLatencySec = latSec
            st.activeStretchLatencySec = st.semitones == 0 ? 0 : latSec
        }
        stretchHandle = handle
    }

    fileprivate func unprepare() {
        if let old = stretchHandle {
            ktake_stretch_destroy(old)
            stretchHandle = nil
        }
    }

    fileprivate func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: CMItemCount, timeRange: CMTimeRange) {
        guard frameCount > 0 else { return }
        let (semitones, progBuf, overlayBuf, vocalBlend, fallbackSec) = state.withLock {
            ($0.semitones, $0.progressive, $0.vocalOverlay, $0.vocalBlend, $0.fallbackCursorSec)
        }

        let startSec: Double = {
            if timeRange.start.isValid && timeRange.start.isNumeric {
                let s = CMTimeGetSeconds(timeRange.start)
                return s.isFinite ? max(0, s) : fallbackSec
            }
            return fallbackSec
        }()

        if let progBuf {
            let isFallback = progBuf.blendInto(
                bufferList: bufferList,
                isInterleaved: isInterleaved,
                frameCount: Int(frameCount),
                startSec: startSec,
                outputSampleRate: processingSampleRate,
                blendMix: &progressiveBlendMix
            )
            let nextSec = startSec + Double(frameCount) / max(1.0, processingSampleRate)
            state.withLock { st in
                st.fallbackActive = isFallback
                st.fallbackCursorSec = nextSec
            }
        } else {
            progressiveBlendMix = 0
            if let overlayBuf {
                overlayBuf.blendInto(
                    bufferList: bufferList,
                    isInterleaved: isInterleaved,
                    frameCount: Int(frameCount),
                    startSec: startSec,
                    outputSampleRate: processingSampleRate,
                    targetBlend: vocalBlend,
                    currentMix: &overlayBlendMix
                )
            } else {
                overlayBlendMix = 0
            }
            let nextSec = startSec + Double(frameCount) / max(1.0, processingSampleRate)
            state.withLock { st in
                st.fallbackCursorSec = nextSec
            }
        }

        guard let handle = stretchHandle else { return }
        ktake_stretch_set_semitones(handle, Float(semitones))
        guard semitones != 0 else {
            // Fast path: keep internal state clean without copying
            let abl = UnsafeMutableAudioBufferListPointer(bufferList)
            if isInterleaved, let ptr = abl.first?.mData?.assumingMemoryBound(to: Float.self) {
                let ch = max(1, Int(abl[0].mNumberChannels))
                ktake_stretch_process_interleaved(handle, ptr, ptr, Int32(frameCount), Int32(ch))
            } else if !isInterleaved, let p0 = abl.first?.mData?.assumingMemoryBound(to: Float.self) {
                let p1 = abl.count >= 2 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
                ktake_stretch_process_planar(handle, p0, p1, p0, p1, Int32(frameCount))
            }
            return
        }

        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !abl.isEmpty else { return }
        if isInterleaved {
            guard let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(1, Int(abl[0].mNumberChannels))
            ktake_stretch_process_interleaved(handle, ptr, ptr, Int32(frameCount), Int32(ch))
        } else {
            guard let p0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let p1 = abl.count >= 2 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
            ktake_stretch_process_planar(handle, p0, p1, p0, p1, Int32(frameCount))
        }
    }
}

enum LivePitchAudioTap {
    /// Attaches a real-time Signalsmith Stretch & progressive live-backing tap to the first audio track of `item`.
    static func attach(to item: AVPlayerItem, asset: AVAsset, initialSemitones: Int) async -> LivePitchTapController? {
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else {
            return nil
        }
        let controller = LivePitchTapController(initialSemitones: initialSemitones)
        let unmanaged = Unmanaged.passRetained(controller)

        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: unmanaged.toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let ptr = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<LivePitchTapController>.fromOpaque(ptr).release()
            },
            prepare: { tap, _, processingFormat in
                let ptr = MTAudioProcessingTapGetStorage(tap)
                let ctrl = Unmanaged<LivePitchTapController>.fromOpaque(ptr).takeUnretainedValue()
                ctrl.prepare(format: processingFormat.pointee)
            },
            unprepare: { tap in
                let ptr = MTAudioProcessingTapGetStorage(tap)
                let ctrl = Unmanaged<LivePitchTapController>.fromOpaque(ptr).takeUnretainedValue()
                ctrl.unprepare()
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                var frames: CMItemCount = 0
                var timeRange = CMTimeRange.zero
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, &timeRange, &frames
                )
                guard status == noErr else { return }
                numberFramesOut.pointee = frames
                let ptr = MTAudioProcessingTapGetStorage(tap)
                let ctrl = Unmanaged<LivePitchTapController>.fromOpaque(ptr).takeUnretainedValue()
                ctrl.process(bufferList: bufferListInOut, frameCount: frames, timeRange: timeRange)
            }
        )

        var tapOut: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects,
            &tapOut
        )
        guard status == noErr, let tap = tapOut?.takeRetainedValue() else {
            unmanaged.release()
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: audioTrack)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
        return controller
    }
}
