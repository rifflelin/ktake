@preconcurrency import AVFoundation
import MediaToolbox
import os

/// Real-time 0 ms polyphonic pitch-shifting tap attached directly to `AVPlayerItem.audioMix`.
/// Uses Signalsmith Stretch (Accelerate vDSP) with zero-copy bypass when `semitones == 0`.
final class LivePitchTapController: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)
    private var stretchHandle: KTakeStretchHandle?
    private var channelCount: Int = 2
    private var isInterleaved: Bool = false

    init(initialSemitones: Int) {
        lock.withLock { $0 = min(6, max(-6, initialSemitones)) }
    }

    deinit {
        if let handle = stretchHandle {
            ktake_stretch_destroy(handle)
            stretchHandle = nil
        }
    }

    func setSemitones(_ value: Int) {
        let clamped = min(6, max(-6, value))
        lock.withLock { $0 = clamped }
        if let handle = stretchHandle {
            ktake_stretch_set_semitones(handle, Float(clamped))
        }
    }

    fileprivate func prepare(format: AudioStreamBasicDescription) {
        if let old = stretchHandle {
            ktake_stretch_destroy(old)
            stretchHandle = nil
        }
        let sr = format.mSampleRate > 0 ? Float(format.mSampleRate) : 44_100
        let ch = max(1, min(2, Int(format.mChannelsPerFrame)))
        channelCount = ch
        isInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let handle = ktake_stretch_create(Int32(ch), sr, 0, 1)
        let current = lock.withLock { $0 }
        ktake_stretch_set_semitones(handle, Float(current))
        stretchHandle = handle
    }

    fileprivate func unprepare() {
        if let old = stretchHandle {
            ktake_stretch_destroy(old)
            stretchHandle = nil
        }
    }

    fileprivate func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: CMItemCount) {
        guard let handle = stretchHandle, frameCount > 0 else { return }
        let semitones = lock.withLock { $0 }
        ktake_stretch_set_semitones(handle, Float(semitones))
        guard semitones != 0 else {
            // Fast path: keep internal state clean without copying
            let abl = UnsafeMutableAudioBufferListPointer(bufferList)
            if !isInterleaved, let p0 = abl.first?.mData?.assumingMemoryBound(to: Float.self) {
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
    /// Attaches a real-time Signalsmith Stretch audio tap to the first audio track of `item`.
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
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, nil, &frames
                )
                guard status == noErr else { return }
                numberFramesOut.pointee = frames
                let ptr = MTAudioProcessingTapGetStorage(tap)
                let ctrl = Unmanaged<LivePitchTapController>.fromOpaque(ptr).takeUnretainedValue()
                ctrl.process(bufferList: bufferListInOut, frameCount: frames)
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
