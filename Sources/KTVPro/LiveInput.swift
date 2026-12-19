import AVFoundation
import AudioToolbox
import CoreAudio
import os

/// An input-only HAL unit keeps capture on its own hardware clock. The
/// AVAudioEngine used for monitoring can then select an unrelated output.
final class LiveInput: @unchecked Sendable {
    let device: AudioDevice
    let format: AVAudioFormat
    private let unit: AudioUnit
    private let rawBuffer: AVAudioPCMBuffer?
    private let buffer: AVAudioPCMBuffer
    private let selectedCount: Int
    private let mixGain: Float
    private let bridge: CaptureBridge
    let monitor: LiveMonitorBuffer

    init(device: AudioDevice, channelIndices: [Int], bridge: CaptureBridge, lowLatency: Bool = false) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AppFailure(message: "无法初始化麦克风音频单元。")
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), device: device)
        guard let unit = instance else { throw AppFailure(message: "无法初始化麦克风音频单元。") }
        var configured = false
        defer { if !configured { AudioComponentInstanceDispose(unit) } }

        var enable: UInt32 = 1
        var disable: UInt32 = 0
        let ioSize = UInt32(MemoryLayout<UInt32>.size)
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input, 1, &enable, ioSize), device: device)
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output, 0, &disable, ioSize), device: device)
        var id = device.id
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)), device: device)

        var hardware = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input, 1, &hardware, &formatSize), device: device)
        let indices = channelIndices.isEmpty ? [0] : channelIndices
        let maxIdx = indices.max() ?? 0
        guard hardware.mChannelsPerFrame > maxIdx, hardware.mSampleRate.isFinite, hardware.mSampleRate > 0,
              let monoFormat = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate, channels: 1) else {
            throw AppFailure(message: "「\(device.name)」没有可用的麦克风输入格式。")
        }

        let captureFormat: AVAudioFormat
        if indices.count == 1 {
            captureFormat = monoFormat
        } else if indices.count == 2,
                  let stereo = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate, channels: 2) {
            captureFormat = stereo
        } else if let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(indices.count)) {
            captureFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: hardware.mSampleRate,
                interleaved: false,
                channelLayout: layout
            )
        } else {
            throw AppFailure(message: "「\(device.name)」不支持 \(indices.count) 通道合并输入。")
        }

        var clientFormat = captureFormat.streamDescription.pointee
        try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output, 1, &clientFormat, formatSize), device: device)
        var mapping = indices.map { Int32($0) }
        try mapping.withUnsafeMutableBufferPointer { buf in
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap,
                kAudioUnitScope_Output, 1, buf.baseAddress, UInt32(buf.count * MemoryLayout<Int32>.size)), device: device)
        }

        var maximumFrames: UInt32 = 0
        var maximumSize = ioSize
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global, 0, &maximumFrames, &maximumSize), device: device)
        let cap = max(8192, maximumFrames)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: cap) else {
            throw AppFailure(message: "无法准备麦克风缓冲区。")
        }
        let rawBuffer: AVAudioPCMBuffer?
        if indices.count > 1 {
            guard let rb = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: cap) else {
                throw AppFailure(message: "无法准备多通道麦克风缓冲区。")
            }
            rawBuffer = rb
        } else {
            rawBuffer = nil
        }
        self.device = device
        self.format = monoFormat
        self.unit = unit
        self.rawBuffer = rawBuffer
        self.buffer = buffer
        self.selectedCount = indices.count
        self.mixGain = 1.0 / sqrt(Float(max(1, indices.count)))
        self.bridge = bridge
        self.monitor = LiveMonitorBuffer(sampleRate: monoFormat.sampleRate, lowLatency: lowLatency)
        configured = true
    }

    func start() throws {
        var callback = AURenderCallbackStruct(inputProc: { context, flags, timestamp, _, frames, _ in
            Unmanaged<LiveInput>.fromOpaque(context).takeUnretainedValue().receive(flags, timestamp, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), device: device)
        try Self.check(AudioUnitInitialize(unit), device: device)
        try Self.check(AudioOutputUnitStart(unit), device: device)
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    func stop() { AudioOutputUnitStop(unit) }

    @inline(__always)
    private static func softClip(_ x: Float) -> Float {
        let ax = abs(x)
        if ax <= 0.92 { return x }
        let excess = ax - 0.92
        let knee: Float = 0.08
        let y = 0.92 + knee * (excess / (excess + knee))
        return x < 0 ? -y : y
    }

    private func receive(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         _ timestamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard frames > 0 else { return noErr }
        guard frames <= buffer.frameCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        buffer.frameLength = frames
        guard let samples = buffer.floatChannelData?[0] else { return kAudioUnitErr_InvalidParameter }
        let frameCount = Int(frames)

        if let rawBuffer {
            rawBuffer.frameLength = frames
            let status = AudioUnitRender(unit, flags, timestamp, 1, frames, rawBuffer.mutableAudioBufferList)
            guard status == noErr, let channels = rawBuffer.floatChannelData else { return status }
            if flags.pointee.contains(.unitRenderAction_OutputIsSilence) {
                samples.update(repeating: 0, count: frameCount)
                bridge.receiveRealtimeSilence(frameCount: frameCount)
            } else {
                let chCount = min(selectedCount, Int(rawBuffer.format.channelCount))
                let gain = mixGain
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<chCount { sum += channels[c][i] }
                    samples[i] = Self.softClip(sum * gain)
                }
                bridge.receiveRealtimeVisual(samples: samples, frameCount: frameCount)
            }
        } else {
            let status = AudioUnitRender(unit, flags, timestamp, 1, frames, buffer.mutableAudioBufferList)
            guard status == noErr else { return status }
            if flags.pointee.contains(.unitRenderAction_OutputIsSilence) {
                samples.update(repeating: 0, count: frameCount)
                bridge.receiveRealtimeSilence(frameCount: frameCount)
            } else {
                bridge.receiveRealtimeVisual(samples: samples, frameCount: frameCount)
            }
        }
        let time = timestamp.pointee
        bridge.receive(buffer, hostTime: time.mFlags.contains(.hostTimeValid) ? time.mHostTime : nil)
        monitor.write(samples, count: frameCount)
        return noErr
    }

    private static func check(_ status: OSStatus, device: AudioDevice) throws {
        guard status == noErr else { throw AppFailure(message: "无法启用「\(device.name)」的输入（\(status)）。") }
    }
}

/// Bounded handoff for the wet monitor only. The dry recording goes directly
/// from the input callback to CaptureBridge with the input device's timestamp.
final class LiveMonitorBuffer: @unchecked Sendable {
    private struct Cursor {
        var read = 0.0
        var written = 0
        var primed = false
    }

    private let cursor = OSAllocatedUnfairLock(initialState: Cursor())
    private let samples: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let target: Int

    init(sampleRate: Double, lowLatency: Bool = false) {
        target = lowLatency
            ? max(128, Int(sampleRate * 0.005))
            : max(512, Int(sampleRate * 0.018))
        capacity = max(32768, target * 8)
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
    }

    deinit { samples.deallocate() }

    func write(_ source: UnsafePointer<Float>, count: Int) {
        let countToCopy = min(count, capacity)
        let source = source.advanced(by: count - countToCopy)
        cursor.withLockIfAvailableUnchecked { cursor in
            let offset = cursor.written % capacity
            let first = min(countToCopy, capacity - offset)
            samples.advanced(by: offset).update(from: source, count: first)
            samples.update(from: source.advanced(by: first), count: countToCopy - first)
            cursor.written += countToCopy
        }
    }

    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        cursor.withLockIfAvailableUnchecked { cursor in
            let target = min(max(target, count * 2), capacity / 2)
            let available = Double(cursor.written) - cursor.read
            if !cursor.primed || available >= Double(capacity) {
                guard cursor.written >= target else { return false }
                cursor.read = Double(cursor.written - target)
                cursor.primed = true
            }
            // The two devices can have different clocks even at equal nominal
            // rates. Steer buffer depth with a small change in read rate.
            let error = (Double(cursor.written) - cursor.read - Double(target)) / Double(target)
            let step = 1 + max(-0.004, min(0.004, error * 0.006))
            guard cursor.read + Double(count - 1) * step + 1 < Double(cursor.written) else {
                cursor.primed = false
                return false
            }
            for index in 0..<count {
                let frame = Int(cursor.read)
                let fraction = Float(cursor.read - Double(frame))
                let lower = samples[frame % capacity]
                let upper = samples[(frame + 1) % capacity]
                destination[index] = lower + (upper - lower) * fraction
                cursor.read += step
            }
            return true
        } ?? false
    }
}
