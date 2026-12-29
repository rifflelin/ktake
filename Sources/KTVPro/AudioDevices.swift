import Foundation
import CoreAudio

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let inputChannels: Int
    let outputChannels: Int

    /// Best-effort check whether this output device is a built-in speaker (prone to acoustic feedback when ear-monitoring).
    var isLikelyBuiltInSpeaker: Bool {
        guard outputChannels > 0 else { return false }
        let lower = name.lowercased()
        let headphoneHints = ["headphone", "airpods", "earpods", "earbud", "headset", "beats", "耳机", "听筒", "bluetooth", "蓝牙", "usb", "interface", "scarlett", "apollo", "focusrite", "audient", "motu"]
        if headphoneHints.contains(where: { lower.contains($0) }) { return false }
        let speakerHints = ["speaker", "扬声器", "macbook", "imac", "mac mini", "mac studio", "display audio", "hdmi"]
        if speakerHints.contains(where: { lower.contains($0) }) { return true }
        let transport = Self.uint32Property(id, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal)
        if transport == kAudioDeviceTransportTypeBuiltIn {
            let src = Self.uint32Property(id, selector: kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput)
            // 'ispk' = 0x6973706B (Internal Speaker)
            if src == 0x6973706B { return true }
        }
        return false
    }

    static func all() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, baseAddress)
        }
        guard status == noErr else { return [] }
        return ids.map { id in
            AudioDevice(id: id, name: string(id, kAudioObjectPropertyName), uid: string(id, kAudioDevicePropertyDeviceUID),
                        inputChannels: channels(id, scope: kAudioDevicePropertyScopeInput),
                        outputChannels: channels(id, scope: kAudioDevicePropertyScopeOutput))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultID(input: Bool) -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr, rate.isFinite, rate > 0 else {
            return 48_000
        }
        return rate
    }

    @discardableResult
    static func setNominalSampleRate(_ id: AudioDeviceID, rate: Double) -> Bool {
        guard id != 0, rate.isFinite, rate >= 44_100 else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var val = rate
        let size = UInt32(MemoryLayout<Double>.size)
        return AudioObjectSetPropertyData(id, &address, 0, nil, size, &val) == noErr
    }

    private static func uint32Property(_ id: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func firstStreamLatencyFrames(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return 0 }
        var streamIDs = [AudioStreamID](repeating: 0, count: count)
        let status = streamIDs.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(id, &address, 0, nil, &size, base)
        }
        guard status == noErr, let first = streamIDs.first else { return 0 }
        return uint32Property(first, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
    }

    /// Total hardware + stream + safety offset + IO buffer latency for a device in seconds.
    static func latencySeconds(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Double {
        let sr = nominalSampleRate(id)
        let devLat = uint32Property(id, selector: kAudioDevicePropertyLatency, scope: scope)
        let streamLat = firstStreamLatencyFrames(id, scope: scope)
        let safety = uint32Property(id, selector: kAudioDevicePropertySafetyOffset, scope: scope)
        let buffer = uint32Property(id, selector: kAudioDevicePropertyBufferFrameSize, scope: scope)
        let totalFrames = Double(devLat) + Double(streamLat) + Double(safety) + Double(buffer)
        return max(0, totalFrames / max(8_000, sr))
    }

    /// Safety offset + IO buffer latency only (excludes driver-reported device/stream latency already compensated in HAL input timestamps).
    static func safetyAndBufferSeconds(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Double {
        let sr = nominalSampleRate(id)
        let safety = uint32Property(id, selector: kAudioDevicePropertySafetyOffset, scope: scope)
        let buffer = uint32Property(id, selector: kAudioDevicePropertyBufferFrameSize, scope: scope)
        return max(0, (Double(safety) + Double(buffer)) / max(8_000, sr))
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let value = UnsafeMutablePointer<Unmanaged<CFString>?>.allocate(capacity: 1)
        value.initialize(to: nil)
        defer { value.deinitialize(count: 1); value.deallocate() }
        var size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, value) == noErr,
              let result = value.pointee else { return "未知设备" }
        return result.takeRetainedValue() as String
    }

    private static func channels(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, memory) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
