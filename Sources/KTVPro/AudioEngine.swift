import Accelerate
import AVFoundation
import AudioToolbox
import CoreAudio
import os

struct AudioMeter {
    var peakDB: Float = -60
    var rmsDB: Float = -60
    var clipUntil: TimeInterval = 0
}

struct StageAudioMetrics: Sendable {
    var peakDB: Float = -60
    var rmsDB: Float = -60
    var clipUntil: TimeInterval = 0
    /// Normalized perceptual vocal energy in 0...1.
    var energy: Float = 0
    /// Normalized vocal spectral brightness in 0...1.
    var brightness: Float = 0.35
    /// Soft vowel viseme weights (summing to 1): open "啊" (A), round "噢/呜" (O), wide "咿/诶" (E).
    var vowelA: Float = 0.34
    var vowelO: Float = 0.33
    var vowelE: Float = 0.33
    /// Adaptive voice-activity gate for lip-sync (false during silence/room noise).
    var voiceActive: Bool = false
    /// Active lip-sync openness in 0...1 above the adaptive room noise floor.
    var voiceLevel: Float = 0
    /// Number of envelope samples written so far (monotonic counter).
    var ribbonTick: UInt64 = 0
    /// Realtime detected vocal pitch in MIDI note units (nil when unvoiced/silent).
    var pitchMidi: Float? = nil
}

struct MicTestLevel {
    var peakDB: Float = -60
    var nearClipping = false
}

/// Zero-lookahead soft-knee compressor & noise gate attached via PostRender on AVAudioUnitEQ.
/// Preserves full vocal dynamics in Low-Latency Mode while removing Apple DynamicsProcessor's ~6ms lookahead.
private final class ZeroLookaheadDynamics: @unchecked Sendable {
    private struct State {
        var compressing = false
        var gating = false
        var compThresh: Float = 0.12
        var compExp: Float = 0
        var gateThresh: Float = 0.0003
        var atk: Float = 0.99
        var rel: Float = 0.999
        var makeup: Float = 1.0
        var env: Float = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func update(_ settings: VocalSettings, sampleRate: Double) {
        let fx = settings.bounded
        let active = fx.enabled
        let tuning = fx.tuning
        let sr = max(8_000.0, sampleRate)
        let comp = active ? fx.compression : 0
        let isComp = active && comp > 0.01
        let isGate = active && tuning.gateEnabled
        let cThresh = Float(pow(10.0, (-12.0 - Double(comp) * 16.0) / 20.0))
        let cRatio = 1.0 + comp * 3.8
        let cExp = (1.0 / cRatio) - 1.0
        let gThresh = Float(pow(10.0, Double(tuning.gateThreshold) / 20.0))
        let a = Float(exp(-1.0 / (max(0.001, Double(tuning.attackMS) / 1000.0) * sr)))
        let r = Float(exp(-1.0 / (max(0.02, Double(tuning.releaseMS) / 1000.0) * sr)))
        let m = isComp ? (1.0 + comp * 0.40) : 1.0

        state.withLock { st in
            st.compressing = isComp
            st.gating = isGate
            st.compThresh = cThresh
            st.compExp = cExp
            st.gateThresh = gThresh
            st.atk = a
            st.rel = r
            st.makeup = m
        }
    }

    func processInPlace(ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let snap = state.withLock { $0 }
        guard snap.compressing || snap.gating else { return }
        var curEnv = snap.env
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard !buffers.isEmpty else { return }

        if buffers.count == 1, let raw = buffers[0].mData {
            let ptr = raw.assumingMemoryBound(to: Float.self)
            let n = min(frameCount, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            for i in 0..<n {
                let x = ptr[i]
                let amp = abs(x)
                curEnv = amp > curEnv ? (snap.atk * curEnv + (1.0 - snap.atk) * amp) : (snap.rel * curEnv + (1.0 - snap.rel) * amp)
                var g: Float = 1.0
                if snap.gating && curEnv < snap.gateThresh {
                    let ratio = max(0.001, min(1.0, curEnv / max(1e-6, snap.gateThresh)))
                    g *= ratio * ratio
                }
                if snap.compressing && curEnv > snap.compThresh {
                    g *= powf(curEnv / snap.compThresh, snap.compExp)
                }
                ptr[i] = x * g * snap.makeup
            }
        } else if buffers.count >= 2, let rawL = buffers[0].mData, let rawR = buffers[1].mData {
            let ptrL = rawL.assumingMemoryBound(to: Float.self)
            let ptrR = rawR.assumingMemoryBound(to: Float.self)
            let n = min(frameCount, min(Int(buffers[0].mDataByteSize), Int(buffers[1].mDataByteSize)) / MemoryLayout<Float>.size)
            for i in 0..<n {
                let amp = max(abs(ptrL[i]), abs(ptrR[i]))
                curEnv = amp > curEnv ? (snap.atk * curEnv + (1.0 - snap.atk) * amp) : (snap.rel * curEnv + (1.0 - snap.rel) * amp)
                var g: Float = 1.0
                if snap.gating && curEnv < snap.gateThresh {
                    let ratio = max(0.001, min(1.0, curEnv / max(1e-6, snap.gateThresh)))
                    g *= ratio * ratio
                }
                if snap.compressing && curEnv > snap.compThresh {
                    g *= powf(curEnv / snap.compThresh, snap.compExp)
                }
                let totalGain = g * snap.makeup
                ptrL[i] *= totalGain
                ptrR[i] *= totalGain
            }
        }
        state.withLock { $0.env = curEnv }
    }
}

private let macZeroLookaheadDynamicsCallback: AURenderCallback = { inRefCon, ioActionFlags, _, inBusNumber, inNumberFrames, ioData in
    guard ioActionFlags.pointee.contains(.unitRenderAction_PostRender),
          !ioActionFlags.pointee.contains(.unitRenderAction_OutputIsSilence),
          inBusNumber == 0,
          inNumberFrames > 0,
          let ioData else { return noErr }
    let dyn = Unmanaged<ZeroLookaheadDynamics>.fromOpaque(inRefCon).takeUnretainedValue()
    dyn.processInPlace(ioData: ioData, frameCount: Int(inNumberFrames))
    return noErr
}

private let macProRackRenderCallback: AURenderCallback = { inRefCon, ioActionFlags, _, inBusNumber, inNumberFrames, ioData in
    guard ioActionFlags.pointee.contains(.unitRenderAction_PostRender),
          !ioActionFlags.pointee.contains(.unitRenderAction_OutputIsSilence),
          inBusNumber == 0,
          inNumberFrames > 0,
          let ioData else { return noErr }
    let rack = Unmanaged<ProVocalRackProcessor>.fromOpaque(inRefCon).takeUnretainedValue()
    rack.processInPlace(ioData: ioData, frameCount: Int(inNumberFrames))
    return noErr
}

/// One instance belongs to one audio graph, either live or offline.
final class VocalEffects {
    let eq = AVAudioUnitEQ(numberOfBands: 4)
    let dynamics = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    let reverb = AVAudioUnitReverb()
    var nodes: [AVAudioNode] { [eq, dynamics, reverb] }
    private let echo = AVAudioUnitDelay()
    private let proAnchor = AVAudioUnitEQ(numberOfBands: 0)
    private var currentSettings: VocalSettings?
    private var zeroLookaheadDynamics: ZeroLookaheadDynamics?
    private var zeroLookaheadUnit: AudioUnit?
    private(set) var proRack: ProVocalRackProcessor?
    private var proRackUnit: AudioUnit?
    private var attachedAUInserts: [AVAudioUnit] = []
    private var proModeEnabled = false
    private var fxSampleRate: Double = 48_000

    deinit {
        detachRenderNotify()
    }

    func detachRenderNotify(from engine: AVAudioEngine? = nil) {
        if let unit = zeroLookaheadUnit, let dyn = zeroLookaheadDynamics {
            AudioUnitRemoveRenderNotify(unit, macZeroLookaheadDynamicsCallback, Unmanaged.passUnretained(dyn).toOpaque())
        }
        if let unit = proRackUnit, let rack = proRack {
            AudioUnitRemoveRenderNotify(unit, macProRackRenderCallback, Unmanaged.passUnretained(rack).toOpaque())
        }
        if let engine {
            for au in attachedAUInserts {
                engine.detach(au)
            }
        }
        attachedAUInserts.removeAll()
        zeroLookaheadUnit = nil
        zeroLookaheadDynamics = nil
        proRackUnit = nil
        proRack = nil
    }

    init() {
        eq.bands[0].filterType = .highPass
        eq.bands[0].frequency = 80
        eq.bands[0].bandwidth = 0.5
        eq.bands[0].bypass = false
        eq.bands[1].filterType = .parametric
        eq.bands[1].frequency = 3200
        eq.bands[1].bandwidth = 1.5
        eq.bands[1].bypass = false
        eq.bands[2].filterType = .parametric
        eq.bands[2].frequency = 260
        eq.bands[2].bandwidth = 1.2
        eq.bands[3].filterType = .highShelf
        eq.bands[3].frequency = 8000
        echo.lowPassCutoff = 4700
        update(VocalSettings())
    }

    func update(brightness: Float, compression: Float, space: Float) {
        update(VocalSettings(brightness: brightness, compression: compression, reverb: space))
    }

    func update(_ settings: VocalSettings) {
        let settings = settings.bounded
        let active = settings.enabled && !proModeEnabled
        let tuning = settings.tuning
        if currentSettings?.tuning.room != tuning.room {
            reverb.loadFactoryPreset(tuning.room.preset)
        }
        eq.bypass = !active
        eq.bands[0].frequency = tuning.lowCut
        eq.bands[0].bypass = !active
        eq.bands[1].gain = active ? settings.brightness : 0
        eq.bands[1].bypass = !active
        eq.bands[2].gain = active ? tuning.warmth : 0
        eq.bands[2].bypass = !active || tuning.warmth == 0
        eq.bands[3].gain = active ? tuning.air : 0
        eq.bands[3].bypass = !active || tuning.air == 0
        if tuning.echoTimeMS != currentSettings?.tuning.echoTimeMS { echo.delayTime = Double(tuning.echoTimeMS) / 1000 }
        echo.feedback = tuning.echoFeedback
        echo.wetDryMix = active ? tuning.echo : 0
        echo.bypass = !active || tuning.echo == 0
        reverb.wetDryMix = active ? settings.reverb : 0
        reverb.bypass = !active || settings.reverb <= 0
        let unit = dynamics.audioUnit
        let compression = active ? settings.compression : 0
        let compressing = active && compression > 0.01
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, compressing ? -12 - compression * 16 : 0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, 12 - compression * 10, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, (active && tuning.gateEnabled) ? 3 : 1, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionThreshold, kAudioUnitScope_Global, 0, tuning.gateThreshold, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, tuning.attackMS / 1000, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, tuning.releaseMS / 1000, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 0, 0)
        dynamics.bypass = !active || (!compressing && !tuning.gateEnabled)
        var dynSettings = settings
        if proModeEnabled { dynSettings.enabled = false }
        zeroLookaheadDynamics?.update(dynSettings, sampleRate: fxSampleRate)
        currentSettings = settings
    }

    func updateProRack(enabled: Bool, settings: ProRackSettings, effectsActive: Bool) {
        let shouldRunPro = enabled && effectsActive
        let modeChanged = (proModeEnabled != shouldRunPro)
        proModeEnabled = shouldRunPro
        proRack?.update(settings: settings, masterEnabled: shouldRunPro)
        if modeChanged, let cur = currentSettings {
            update(cur)
        }
    }

    func applyReverbAfterStart() {
        guard let currentSettings else { return }
        // AVAudioEngine can initialize the reverb again when its render format is set.
        let active = currentSettings.enabled && !proModeEnabled
        reverb.loadFactoryPreset(currentSettings.tuning.room.preset)
        reverb.wetDryMix = active ? currentSettings.reverb : 0
        reverb.bypass = !active || currentSettings.reverb <= 0
    }

    func connect(in engine: AVAudioEngine, from source: AVAudioNode, to destination: AVAudioNode,
                 format: AVAudioFormat, includeReverb: Bool = true, zeroLookaheadDynamics useZeroLookahead: Bool = false,
                 enableProRackSlot: Bool = false, auInserts: [AVAudioUnit] = []) {
        detachRenderNotify(from: engine)
        fxSampleRate = format.sampleRate > 0 ? format.sampleRate : 48_000
        engine.attach(eq)
        engine.attach(echo)
        engine.connect(source, to: eq, format: format)
        if useZeroLookahead {
            let dyn = ZeroLookaheadDynamics()
            if let currentSettings { dyn.update(currentSettings, sampleRate: fxSampleRate) }
            let unit = eq.audioUnit
            if AudioUnitAddRenderNotify(unit, macZeroLookaheadDynamicsCallback, Unmanaged.passUnretained(dyn).toOpaque()) == noErr {
                self.zeroLookaheadDynamics = dyn
                self.zeroLookaheadUnit = unit
            }
            engine.connect(eq, to: echo, format: format)
        } else {
            engine.attach(dynamics)
            engine.connect(eq, to: dynamics, format: format)
            engine.connect(dynamics, to: echo, format: format)
        }
        if includeReverb {
            engine.attach(reverb)
            engine.connect(echo, to: reverb, format: format)
            let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2)!
            var tailNode: AVAudioNode = reverb
            if enableProRackSlot {
                engine.attach(proAnchor)
                engine.connect(tailNode, to: proAnchor, format: stereo)
                let rack = ProVocalRackProcessor(sampleRate: fxSampleRate)
                let pUnit = proAnchor.audioUnit
                if AudioUnitAddRenderNotify(pUnit, macProRackRenderCallback, Unmanaged.passUnretained(rack).toOpaque()) == noErr {
                    self.proRack = rack
                    self.proRackUnit = pUnit
                }
                tailNode = proAnchor
            }
            for au in auInserts {
                // Single-slot fault isolation: verify stereo bus compatibility before attaching so one
                // broken or incompatible third-party AU is cleanly bypassed without crashing the engine.
                let auUnit = au.auAudioUnit
                guard au.numberOfInputs > 0, au.numberOfOutputs > 0,
                      auUnit.inputBusses.count > 0, auUnit.outputBusses.count > 0 else {
                    auUnit.shouldBypassEffect = true
                    continue
                }
                do {
                    try auUnit.inputBusses[0].setFormat(stereo)
                    try auUnit.outputBusses[0].setFormat(stereo)
                    engine.attach(au)
                    engine.connect(tailNode, to: au, format: stereo)
                    attachedAUInserts.append(au)
                    tailNode = au
                } catch {
                    auUnit.shouldBypassEffect = true
                    if au.engine === engine {
                        engine.disconnectNodeInput(au)
                        engine.disconnectNodeOutput(au)
                        engine.detach(au)
                    }
                }
            }
            engine.connect(tailNode, to: destination, format: stereo)
        } else {
            engine.connect(echo, to: destination, format: format)
        }
    }
}

extension VocalRoom {
    var preset: AVAudioUnitReverbPreset {
        switch self {
        case .room: .mediumRoom
        case .plate: .plate
        case .hall: .largeHall
        }
    }
}

/// Zero-allocation 1024-point real FFT formant-band classifier separating open (A), round (O/U), and wide (E/I) vowels.
private final class VowelAnalyzer {
    private static let fftSize = 1024
    private static let log2n: vDSP_Length = 10
    private static let halfSize = 512

    private let fftSetup: FFTSetup?
    private var ring = Array(repeating: Float(0), count: fftSize)
    private var ringWrite = 0
    private var filled = 0
    private var framesSinceFFT = 0
    private var window = Array(repeating: Float(0), count: fftSize)
    private var windowed = Array(repeating: Float(0), count: fftSize)
    private var real = Array(repeating: Float(0), count: halfSize)
    private var imag = Array(repeating: Float(0), count: halfSize)
    private var power = Array(repeating: Float(0), count: halfSize)

    init() {
        fftSetup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2))
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
    }

    deinit {
        if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
    }

    func reset() {
        for i in 0..<Self.fftSize { ring[i] = 0 }
        ringWrite = 0
        filled = 0
        framesSinceFFT = 0
    }

    /// Pushes new samples into the 1024-sample (~21ms) rolling window and returns stable window RMS plus
    /// FFT formant vowel weights at ~60Hz hop cadence (eliminates 5ms pitch-cycle ripple & twitching).
    func pushAndAnalyze(samples: UnsafePointer<Float>, count: Int, sampleRate: Float,
                        forceAnalyze: Bool = false) -> (windowRMS: Float, vowels: (a: Float, o: Float, e: Float)?) {
        if count >= Self.fftSize {
            let start = count - Self.fftSize
            for i in 0..<Self.fftSize { ring[i] = samples[start + i] }
            ringWrite = 0
            filled = Self.fftSize
        } else {
            for i in 0..<count {
                ring[ringWrite] = samples[i]
                ringWrite += 1
                if ringWrite == Self.fftSize { ringWrite = 0 }
            }
            filled = min(Self.fftSize, filled + count)
        }
        framesSinceFFT += count

        // Compute RMS over the full ~21ms rolling window so low vocal fundamentals never cause frame-to-frame ripple.
        let rmsCount = max(1, filled)
        var energySum: Float = 0
        for i in 0..<rmsCount {
            let s = ring[i]
            energySum += s * s
        }
        let windowRMS = sqrt(energySum / Float(rmsCount))

        let hopFrames = max(512, Int((sampleRate * 0.016).rounded()))
        guard filled >= Self.fftSize,
              (forceAnalyze || framesSinceFFT >= hopFrames),
              windowRMS > 0.012,
              sampleRate > 0,
              let fftSetup else {
            return (windowRMS, nil)
        }
        framesSinceFFT = 0

        let tail = Self.fftSize - ringWrite
        for i in 0..<tail { windowed[i] = ring[ringWrite + i] * window[i] }
        for i in 0..<ringWrite { windowed[tail + i] = ring[i] * window[tail + i] }

        for k in 0..<Self.halfSize {
            real[k] = windowed[2 * k]
            imag[k] = windowed[2 * k + 1]
        }
        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(Self.halfSize))
            }
        }

        let binHz = sampleRate / Float(Self.fftSize)
        func bandDB(_ lowHz: Float, _ highHz: Float) -> Float {
            let lo = max(1, Int((lowHz / binHz).rounded(.down)))
            let hi = min(Self.halfSize - 1, Int((highHz / binHz).rounded(.up)))
            guard lo <= hi else { return -90 }
            var sum: Float = 0
            var peak: Float = 0
            for k in lo...hi {
                let p = power[k]
                sum += p
                if p > peak { peak = p }
            }
            let mean = sum / Float(hi - lo + 1)
            let envelope = mean * 0.35 + peak * 0.65
            return 10 * log10(max(envelope, 1e-12))
        }

        // Formant regions:
        // O/U ("噢/呜"): concentrated in 180–740 Hz with steep roll-off above 800 Hz.
        // A   ("啊")   : open vocal tract surges in 820–1650 Hz (F1+F2 resonance).
        // E/I ("咿/诶"): low F1 + deep valley in 820–1650 Hz + strong F2/F3 rebound in 1850–4200 Hz.
        let dbO = bandDB(180, 740)
        let dbA = bandDB(820, 1650)
        let dbE = bandDB(1850, 4200)
        let dbSib = bandDB(4200, 7800)

        // Compensate glottal tilt AND detect the signature "咿/诶" F2 rebound above the A-band valley
        // (immune to close-mic bass proximity boost in dbO, while ignoring noise-floor flatness in pure "呜").
        let ePeak = max(dbE, dbSib - 1.5)
        let flooredA = max(dbA, dbO - 26.0)
        let eRebound = max(0, (ePeak - flooredA) + 4.5)

        let scoreO = dbO
        let scoreA = dbA + 10.0
        let scoreE = ePeak + 18.5 + eRebound * 1.1

        let temperature: Float = 3.3
        let maxScore = max(scoreO, max(scoreA, scoreE))
        let eA = exp((scoreA - maxScore) / temperature)
        let eO = exp((scoreO - maxScore) / temperature)
        let eE = exp((scoreE - maxScore) / temperature)
        let total = max(1e-6, eA + eO + eE)
        return (windowRMS, (a: eA / total, o: eO / total, e: eE / total))
    }
}

private let stageRenderNotify: AURenderCallback = { inRefCon, ioActionFlags, _, inBusNumber, inNumberFrames, ioData in
    guard ioActionFlags.pointee.contains(.unitRenderAction_PostRender),
          inBusNumber == 0,
          inNumberFrames > 0 else { return noErr }
    let bridge = Unmanaged<CaptureBridge>.fromOpaque(inRefCon).takeUnretainedValue()
    if ioActionFlags.pointee.contains(.unitRenderAction_OutputIsSilence) {
        bridge.receiveRealtimeSilence(frameCount: Int(inNumberFrames))
        return noErr
    }
    guard let ioData else { return noErr }
    let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
    guard let first = bufferList.first,
          let raw = first.mData,
          Int(first.mDataByteSize) >= Int(inNumberFrames) * MemoryLayout<Float>.size else { return noErr }
    bridge.receiveRealtimeVisual(samples: raw.assumingMemoryBound(to: Float.self), frameCount: Int(inNumberFrames))
    return noErr
}

final class CaptureBridge: @unchecked Sendable {
    static let ribbonLength = 64

    private struct State {
        var meter = AudioMeter()
        var writer: RecordingWriter?
        var testLevel: MicTestLevel?
        var energy: Float = 0
        var brightness: Float = 0.35
        var vowelA: Float = 0.34
        var vowelO: Float = 0.33
        var vowelE: Float = 0.33
        var noiseFloorDB: Float = -46
        var voiceActive = false
        var voiceHangoverFrames = 0
        var voiceLevel: Float = 0
        var realtimeVisualActive = false
        var realtimeSampleRate: Float = 48_000
        var ribbon = Array(repeating: Float(0), count: CaptureBridge.ribbonLength)
        var ribbonIndex = 0
        var ribbonTick: UInt64 = 0
        var accumulatedFrames = 0
        var accumulatedEnergy: Float = 0
        var pitchMidi: Float? = nil
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let vowelLock = OSAllocatedUnfairLock(initialState: VowelAnalyzer())
    private let pitchLock = OSAllocatedUnfairLock(initialState: LivePitchEstimator())
    var meter: AudioMeter { state.withLock { $0.meter } }
    var stageMetrics: StageAudioMetrics {
        state.withLock {
            StageAudioMetrics(peakDB: $0.meter.peakDB, rmsDB: $0.meter.rmsDB, clipUntil: $0.meter.clipUntil,
                              energy: $0.energy, brightness: $0.brightness,
                              vowelA: $0.vowelA, vowelO: $0.vowelO, vowelE: $0.vowelE,
                              voiceActive: $0.voiceActive, voiceLevel: $0.voiceLevel,
                              ribbonTick: $0.ribbonTick, pitchMidi: $0.pitchMidi)
        }
    }
    var writer: RecordingWriter? {
        get { state.withLock { $0.writer } }
        set { state.withLock { $0.writer = newValue } }
    }

    /// Copies the rolling vocal energy history into a caller-owned buffer without audio-thread allocations.
    func copyStageSignal(into destination: inout [Float]) -> StageAudioMetrics {
        if destination.count != Self.ribbonLength {
            destination = Array(repeating: 0, count: Self.ribbonLength)
        }
        return state.withLockUnchecked { state in
            let count = Self.ribbonLength
            let head = state.ribbonIndex
            for i in 0..<count {
                destination[i] = state.ribbon[(head + i) % count]
            }
            return StageAudioMetrics(peakDB: state.meter.peakDB, rmsDB: state.meter.rmsDB,
                                     clipUntil: state.meter.clipUntil, energy: state.energy,
                                     brightness: state.brightness,
                                     vowelA: state.vowelA, vowelO: state.vowelO, vowelE: state.vowelE,
                                     voiceActive: state.voiceActive, voiceLevel: state.voiceLevel,
                                     ribbonTick: state.ribbonTick, pitchMidi: state.pitchMidi)
        }
    }

    func configureRealtimeVisual(sampleRate: Float) {
        state.withLock { state in
            state.realtimeSampleRate = sampleRate > 0 ? sampleRate : 48_000
            state.realtimeVisualActive = true
        }
    }

    func installRealtimeVisualProbe(on node: AVAudioUnit, sampleRate: Double) -> AudioUnit? {
        let unit = node.audioUnit
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        guard AudioUnitAddRenderNotify(unit, stageRenderNotify, refCon) == noErr else { return nil }
        configureRealtimeVisual(sampleRate: Float(sampleRate))
        return unit
    }

    func removeRealtimeVisualProbe(from unit: AudioUnit) {
        AudioUnitRemoveRenderNotify(unit, stageRenderNotify, Unmanaged.passUnretained(self).toOpaque())
    }

    func resetStageSignal() {
        vowelLock.withLockUnchecked { $0.reset() }
        pitchLock.withLockUnchecked { $0.reset() }
        state.withLock { state in
            state.meter = AudioMeter()
            state.energy = 0
            state.brightness = 0.35
            state.pitchMidi = nil
            state.vowelA = 0.34
            state.vowelO = 0.33
            state.vowelE = 0.33
            state.noiseFloorDB = -46
            state.voiceActive = false
            state.voiceHangoverFrames = 0
            state.voiceLevel = 0
            state.pitchMidi = nil
            state.realtimeVisualActive = false
            for i in 0..<state.ribbon.count { state.ribbon[i] = 0 }
            state.ribbonIndex = 0
            state.accumulatedFrames = 0
            state.accumulatedEnergy = 0
        }
    }

    func beginMicTest(_ writer: RecordingWriter) {
        state.withLock { $0.writer = writer; $0.testLevel = MicTestLevel() }
    }

    func endMicTest() -> MicTestLevel {
        state.withLock {
            let result = $0.testLevel ?? MicTestLevel()
            $0.writer = nil
            $0.testLevel = nil
            return result
        }
    }

    /// Hardware IO render-rate visual telemetry (~5-10ms latency instead of AVAudioNode tap's ~100ms chunks).
    func receiveRealtimeVisual(samples: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let sampleRate = state.withLock { $0.realtimeSampleRate }
        updateVisualMetrics(samples: samples, frameCount: frameCount, sampleRate: sampleRate, fromTap: false)
    }

    func receiveRealtimeSilence(frameCount: Int) {
        let sampleRate = state.withLock { $0.realtimeSampleRate }
        let stepFrames = max(512, Int((sampleRate * 0.020).rounded()))
        state.withLock { state in
            state.meter.peakDB = -60
            state.meter.rmsDB = -60
            state.energy = 0
            state.voiceActive = false
            state.voiceHangoverFrames = 0
            state.voiceLevel = 0
            state.pitchMidi = nil
            state.brightness = state.brightness * 0.92 + 0.35 * 0.08
            state.accumulatedFrames += frameCount
            if state.accumulatedFrames >= stepFrames {
                state.ribbon[state.ribbonIndex] = state.accumulatedEnergy
                state.ribbonIndex = (state.ribbonIndex + 1) % Self.ribbonLength
                state.ribbonTick &+= 1
                state.accumulatedFrames = 0
                state.accumulatedEnergy = 0
            }
        }
    }

    private func updateVisualMetrics(samples: UnsafePointer<Float>, frameCount: Int, sampleRate: Float, fromTap: Bool) {
        var peak: Float = 0
        var energy: Float = 0
        var diffEnergy: Float = 0
        var previous = samples[0]
        for i in 0..<frameCount {
            let sample = samples[i]
            peak = max(peak, abs(sample))
            energy += sample * sample
            let delta = sample - previous
            diffEnergy += delta * delta
            previous = sample
        }
        let chunkRMS = sqrt(energy / Float(frameCount))
        let measuredPeak = peak
        let peakDB = max(-60, 20 * log10(max(measuredPeak, 0.000001)))
        let analysis = vowelLock.withLockUnchecked {
            $0.pushAndAnalyze(samples: samples, count: frameCount, sampleRate: sampleRate, forceAnalyze: fromTap)
        }
        let detectedMidi = pitchLock.withLockUnchecked {
            $0.push(samples: samples, count: frameCount, sampleRate: sampleRate, forceAnalyze: fromTap)
        }
        // Use the ~21ms rolling window RMS for steady, ripple-free level & lip-sync gating.
        let stableRMS = fromTap ? chunkRMS : analysis.windowRMS
        let rmsDB = max(-60, 20 * log10(max(stableRMS, 0.000001)))
        let normalizedEnergy = min(1, max(0, (rmsDB + 52) / 46))
        let measuredBrightness: Float?
        if stableRMS > 0.004, energy > 1e-10 {
            let ratio = sqrt(diffEnergy / energy)
            let freqApprox = max(120, min(3200, (ratio / (2 * .pi)) * sampleRate))
            let lowLog = log2(Float(120))
            let highLog = log2(Float(2800))
            measuredBrightness = min(1, max(0, (log2(freqApprox) - lowLog) / (highLog - lowLog)))
        } else {
            measuredBrightness = nil
        }
        let stepFrames = max(512, Int((sampleRate * 0.020).rounded()))
        let hangoverLimit = max(512, Int((sampleRate * 0.055).rounded()))
        let dtSeconds = Float(frameCount) / max(8000, sampleRate)
        state.withLock { state in
            state.meter.peakDB = peakDB
            state.meter.rmsDB = rmsDB
            if measuredPeak >= 0.99 { state.meter.clipUntil = ProcessInfo.processInfo.systemUptime + 1.5 }
            state.energy = normalizedEnergy

            // Adaptive room noise floor + hysteresis gate so ambient mic noise never moves the mouth.
            if rmsDB < state.noiseFloorDB {
                let fall = min(1, dtSeconds * 3.5)
                state.noiseFloorDB += (rmsDB - state.noiseFloorDB) * fall
            } else if !state.voiceActive && rmsDB < state.noiseFloorDB + 5.5 && rmsDB < -28 {
                let rise = min(1, dtSeconds * 0.45)
                state.noiseFloorDB += (rmsDB - state.noiseFloorDB) * rise
            }
            state.noiseFloorDB = min(-28, max(-54, state.noiseFloorDB))

            let openThreshold = max(-34.0, state.noiseFloorDB + 8.0)
            let closeThreshold = max(-38.0, state.noiseFloorDB + 4.5)
            if state.voiceActive {
                if rmsDB >= closeThreshold {
                    state.voiceHangoverFrames = hangoverLimit
                } else {
                    state.voiceHangoverFrames -= frameCount
                    if state.voiceHangoverFrames <= 0 {
                        state.voiceActive = false
                        state.voiceHangoverFrames = 0
                    }
                }
            } else if rmsDB >= openThreshold {
                state.voiceActive = true
                state.voiceHangoverFrames = hangoverLimit
            }

            if state.voiceActive {
                let floor = closeThreshold
                let span = max(14.0, -7.0 - floor)
                let linear = min(1, max(0, (rmsDB - floor) / span))
                state.voiceLevel = pow(linear, 0.88)
                state.pitchMidi = detectedMidi
            } else {
                state.voiceLevel = 0
                state.pitchMidi = nil
            }

            if let measuredBrightness {
                state.brightness = state.brightness * 0.65 + measuredBrightness * 0.35
            } else {
                state.brightness = state.brightness * 0.92 + 0.35 * 0.08
            }
            if state.voiceActive, let vowels = analysis.vowels {
                // Smooth 60Hz hop EMA: reaches ~85% in ~50ms with zero frame-to-frame twitching.
                state.vowelA = state.vowelA * 0.62 + vowels.a * 0.38
                state.vowelO = state.vowelO * 0.62 + vowels.o * 0.38
                state.vowelE = state.vowelE * 0.62 + vowels.e * 0.38
            }
            state.accumulatedFrames += frameCount
            state.accumulatedEnergy = max(state.accumulatedEnergy, normalizedEnergy)
            if state.accumulatedFrames >= stepFrames {
                state.ribbon[state.ribbonIndex] = state.accumulatedEnergy
                state.ribbonIndex = (state.ribbonIndex + 1) % Self.ribbonLength
                state.ribbonTick &+= 1
                state.accumulatedFrames = 0
                state.accumulatedEnergy = 0
            }
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        receive(buffer, hostTime: time.isHostTimeValid ? time.hostTime : nil)
    }

    func receive(_ buffer: AVAudioPCMBuffer, hostTime: UInt64?) {
        guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return }
        let frameCount = Int(buffer.frameLength)
        let realtimeActive = state.withLock { $0.realtimeVisualActive }
        if !realtimeActive {
            let sampleRate = Float(buffer.format.sampleRate > 0 ? buffer.format.sampleRate : 48_000)
            updateVisualMetrics(samples: samples, frameCount: frameCount, sampleRate: sampleRate, fromTap: true)
        }
        var peak: Float = 0
        for i in 0..<frameCount { peak = max(peak, abs(samples[i])) }
        let measuredPeak = peak
        let peakDB = max(-60, 20 * log10(max(measuredPeak, 0.000001)))
        let writer = state.withLock { state -> RecordingWriter? in
            if measuredPeak >= 0.99 { state.meter.clipUntil = ProcessInfo.processInfo.systemUptime + 1.5 }
            if var level = state.testLevel {
                level.peakDB = max(level.peakDB, peakDB)
                level.nearClipping = level.nearClipping || measuredPeak >= 0.99
                state.testLevel = level
            }
            return state.writer
        }
        writer?.append(buffer, hostTime: hostTime)
    }
}

/// Selects either a single hardware input channel, a stereo pair (e.g. `Input 1+2`),
/// or all active input channels summed with equal-power gain & soft-clip protection.
enum InputChannelSelection: Hashable, Sendable {
    case single(Int)
    case stereoPair(Int)
    case all

    func resolvedIndices(channelCount: Int) -> [Int] {
        guard channelCount > 0 else { return [0] }
        switch self {
        case .single(let ch):
            return [max(0, min(channelCount - 1, ch))]
        case .stereoPair(let start):
            let lo = max(0, min(channelCount - 1, start))
            let hi = min(channelCount - 1, lo + 1)
            return lo == hi ? [lo] : [lo, hi]
        case .all:
            return Array(0..<channelCount)
        }
    }

    var label: String {
        switch self {
        case .single(let ch): "Input \(ch + 1)"
        case .stereoPair(let start): "Input \(start + 1)+\(start + 2)（立体声）"
        case .all: "全部输入合并"
        }
    }

    static func options(for channelCount: Int) -> [InputChannelSelection] {
        guard channelCount > 1 else { return [.single(0)] }
        var out: [InputChannelSelection] = []
        for c in 0..<channelCount { out.append(.single(c)) }
        var pair = 0
        while pair + 1 < channelCount {
            out.append(.stereoPair(pair))
            pair += 2
        }
        if channelCount >= 3 {
            out.append(.all)
        }
        return out
    }
}

@MainActor
final class AudioEngine {
    private enum Route { case sameDevice, systemDefault, separate }

    private(set) var engine: AVAudioEngine?
    private(set) var captureFormat: AVAudioFormat?
    let bridge = CaptureBridge()
    private var captureMixer: AVAudioMixerNode?
    private var liveInput: LiveInput?
    private var inputListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var renderNotifyUnit: AudioUnit?
    private var monitorMixer: AVAudioMixerNode?
    private var effects: VocalEffects?
    private var configurationObserver: NSObjectProtocol?
    private var routeID: UUID?
    private var savedBufferFrames: [AudioDeviceID: UInt32] = [:]
    var configurationChanged: (() -> Void)?
    private(set) var lowLatencyMonitor = false
    private(set) var deviceDescription = "麦克风未启用"
    private(set) var bufferDescription = ""
    private(set) var latencySummary = ""
    /// Estimated timing lag (in seconds) between acoustic presentation of playback and the hostTime stamped on recorded mic buffers.
    private(set) var captureLatencyCompensationSeconds: Double = 0
    var isRunning: Bool { engine?.isRunning == true }

    private var startGeneration: UInt64 = 0

    private final class StartedGraphResult: @unchecked Sendable {
        let engine: AVAudioEngine
        let captureFormat: AVAudioFormat
        let captureMixer: AVAudioMixerNode?
        let liveInput: LiveInput?
        let renderNotifyUnit: AudioUnit?
        let monitorMixer: AVAudioMixerNode
        let effects: VocalEffects
        let route: Route
        let input: AudioDevice
        let output: AudioDevice
        let channelIndices: [Int]
        let savedBufferFrames: [AudioDeviceID: UInt32]
        let deviceDescription: String
        let bufferDescription: String
        let latencySummary: String
        let captureLatencyCompensationSeconds: Double

        init(
            engine: AVAudioEngine,
            captureFormat: AVAudioFormat,
            captureMixer: AVAudioMixerNode?,
            liveInput: LiveInput?,
            renderNotifyUnit: AudioUnit?,
            monitorMixer: AVAudioMixerNode,
            effects: VocalEffects,
            route: Route,
            input: AudioDevice,
            output: AudioDevice,
            channelIndices: [Int],
            savedBufferFrames: [AudioDeviceID: UInt32],
            deviceDescription: String,
            bufferDescription: String,
            latencySummary: String,
            captureLatencyCompensationSeconds: Double
        ) {
            self.engine = engine
            self.captureFormat = captureFormat
            self.captureMixer = captureMixer
            self.liveInput = liveInput
            self.renderNotifyUnit = renderNotifyUnit
            self.monitorMixer = monitorMixer
            self.effects = effects
            self.route = route
            self.input = input
            self.output = output
            self.channelIndices = channelIndices
            self.savedBufferFrames = savedBufferFrames
            self.deviceDescription = deviceDescription
            self.bufferDescription = bufferDescription
            self.latencySummary = latencySummary
            self.captureLatencyCompensationSeconds = captureLatencyCompensationSeconds
        }

        func teardown(bridge: CaptureBridge) {
            liveInput?.stop()
            engine.stop()
            effects.detachRenderNotify(from: engine)
            if let unit = renderNotifyUnit { bridge.removeRealtimeVisualProbe(from: unit) }
            captureMixer?.removeTap(onBus: 0)
            for (deviceID, originalFrames) in savedBufferFrames {
                _ = AudioEngine.setBufferFrames(deviceID, frames: originalFrames)
            }
        }
    }

    /// Runs CoreAudio HAL device selection, low-latency buffer sizing, and `AVAudioEngine.start()` off `@MainActor`
    /// so enabling the microphone or switching Bluetooth/USB interfaces never blocks the UI thread.
    func startAsync(
        input: AudioDevice,
        output: AudioDevice,
        channel: InputChannelSelection,
        lowLatency: Bool = false,
        preferredBufferFrames: Int = 0,
        preferredSampleRate: Int = 0,
        auInserts: [AVAudioUnit] = []
    ) async throws {
        stop()
        startGeneration &+= 1
        let gen = startGeneration
        let indices = channel.resolvedIndices(channelCount: input.inputChannels)
        guard !indices.isEmpty, indices.allSatisfy({ $0 >= 0 && $0 < input.inputChannels }) else {
            throw AppFailure(message: "请选择有效的麦克风输入通道。")
        }
        self.lowLatencyMonitor = lowLatency
        let bridgeRef = self.bridge
        let insertsRef = auInserts
        let result = try await Task.detached(priority: .userInitiated) {
            try Self.buildStartedGraphOffMain(
                input: input,
                output: output,
                channelIndices: indices,
                lowLatency: lowLatency,
                preferredBufferFrames: preferredBufferFrames,
                preferredSampleRate: preferredSampleRate,
                auInserts: insertsRef,
                bridge: bridgeRef
            )
        }.value

        guard startGeneration == gen else {
            result.teardown(bridge: bridge)
            throw CancellationError()
        }
        installStartedGraph(result)
    }

    private nonisolated static func buildStartedGraphOffMain(
        input: AudioDevice,
        output: AudioDevice,
        channelIndices: [Int],
        lowLatency: Bool,
        preferredBufferFrames: Int,
        preferredSampleRate: Int,
        auInserts: [AVAudioUnit],
        bridge: CaptureBridge
    ) throws -> StartedGraphResult {
        var savedFrames: [AudioDeviceID: UInt32] = [:]
        if preferredSampleRate >= 44_100 {
            for id in Set([input.id, output.id]) where id != 0 {
                _ = AudioDevice.setNominalSampleRate(id, rate: Double(preferredSampleRate))
            }
        }
        let targetBuf: UInt32? = preferredBufferFrames >= 32
            ? UInt32(preferredBufferFrames)
            : (lowLatency ? 64 : nil)
        if let wantedFrames = targetBuf {
            for id in Set([input.id, output.id]) where id != 0 {
                guard let current = Self.bufferFrames(id) else { continue }
                var target = wantedFrames
                if let range = Self.bufferFrameRange(id) {
                    let lo = UInt32(max(16.0, range.mMinimum.rounded(.up)))
                    let hi = UInt32(max(Double(lo), range.mMaximum.rounded(.down)))
                    target = min(max(wantedFrames, lo), hi)
                }
                guard target != current else { continue }
                if Self.setBufferFrames(id, frames: target) {
                    savedFrames[id] = current
                }
            }
        }
        func restoreFrames() {
            for (deviceID, originalFrames) in savedFrames {
                _ = Self.setBufferFrames(deviceID, frames: originalFrames)
            }
        }
        func attempt(route: Route) throws -> StartedGraphResult {
            let engine = AVAudioEngine()
            let inputNode = route == .separate ? nil : engine.inputNode
            let outputNode = engine.outputNode
            switch route {
            case .sameDevice:
                if let inputNode { try Self.selectDevice(input, node: inputNode) }
                if inputNode?.audioUnit != outputNode.audioUnit { try Self.selectDevice(output, node: outputNode) }
            case .separate:
                try Self.selectDevice(output, node: outputNode)
            case .systemDefault:
                break
            }
            let outputFormat = outputNode.outputFormat(forBus: 0)
            guard outputFormat.channelCount > 0, outputFormat.sampleRate.isFinite, outputFormat.sampleRate > 0 else {
                throw AppFailure(message: "「\(output.name)」没有可用的输出格式，请重新连接或选择设备。")
            }
            let mono: AVAudioFormat
            let source: AVAudioNode
            let capture: AVAudioMixerNode?
            let visualProbe: AVAudioUnitEQ?
            let liveInput: LiveInput?
            if let inputNode {
                let hardware = inputNode.inputFormat(forBus: 0)
                let maxIdx = channelIndices.max() ?? 0
                let captureChannels = AVAudioChannelCount(channelIndices.count)
                guard hardware.channelCount > maxIdx,
                      let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1),
                      let captureFmt = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: captureChannels),
                      let ioUnit = inputNode.audioUnit else {
                    throw AppFailure(message: "「\(input.name)」没有可用的麦克风输入格式。")
                }
                mono = format
                let mixer = AVAudioMixerNode()
                let probe = AVAudioUnitEQ(numberOfBands: 0)
                engine.attach(mixer)
                engine.attach(probe)
                engine.connect(inputNode, to: mixer, format: captureFmt)
                var mapping = channelIndices.map { Int32($0) }
                let mapStatus = mapping.withUnsafeMutableBufferPointer { buf in
                    AudioUnitSetProperty(ioUnit, kAudioOutputUnitProperty_ChannelMap,
                        kAudioUnitScope_Output, 1, buf.baseAddress, UInt32(buf.count * MemoryLayout<Int32>.size))
                }
                guard mapStatus == noErr else {
                    throw AppFailure(message: "无法选择「\(input.name)」的麦克风输入通道（\(mapStatus)）。")
                }
                engine.connect(mixer, to: probe, format: mono)
                source = probe
                capture = mixer
                visualProbe = probe
                liveInput = nil
            } else {
                let hardware = try LiveInput(device: input, channelIndices: channelIndices, bridge: bridge, lowLatency: lowLatency)
                mono = hardware.format
                let monitorBuffer = hardware.monitor
                let player = AVAudioSourceNode(format: mono) { silence, _, frames, data in
                    guard frames > 0, let raw = data.pointee.mBuffers.mData else { return noErr }
                    let samples = raw.assumingMemoryBound(to: Float.self)
                    let count = Int(frames)
                    let hasAudio = monitorBuffer.read(into: samples, count: count)
                    if !hasAudio { samples.update(repeating: 0, count: count) }
                    silence.pointee = ObjCBool(!hasAudio)
                    return noErr
                }
                engine.attach(player)
                source = player
                capture = nil
                visualProbe = nil
                liveInput = hardware
            }
            let monitor = AVAudioMixerNode()
            let effects = VocalEffects()
            engine.attach(monitor)
            effects.connect(
                in: engine,
                from: source,
                to: monitor,
                format: mono,
                zeroLookaheadDynamics: lowLatency,
                enableProRackSlot: true,
                auInserts: auInserts
            )
            let stereo = AVAudioFormat(standardFormatWithSampleRate: mono.sampleRate, channels: 2)!
            engine.connect(monitor, to: engine.mainMixerNode, format: stereo)
            monitor.outputVolume = 0
            engine.mainMixerNode.outputVolume = 0.85

            capture?.installTap(onBus: 0, bufferSize: 512, format: mono) { buffer, time in
                bridge.receive(buffer, time: time)
            }
            let installedNotifyUnit = visualProbe.flatMap { bridge.installRealtimeVisualProbe(on: $0, sampleRate: mono.sampleRate) }
            engine.prepare()
            do {
                try engine.start()
                if let liveInput {
                    bridge.configureRealtimeVisual(sampleRate: Float(mono.sampleRate))
                    try liveInput.start()
                }
            } catch {
                liveInput?.stop()
                engine.stop()
                if let unit = installedNotifyUnit { bridge.removeRealtimeVisualProbe(from: unit) }
                capture?.removeTap(onBus: 0)
                bridge.resetStageSignal()
                throw error
            }
            effects.applyReverbAfterStart()
            let devDesc = "\(Int(mono.sampleRate)) Hz · 单声道 · 24-bit WAV"
            let inFrames = Self.bufferFrames(input.id)
            let outFrames = Self.bufferFrames(output.id) ?? inFrames
            let estFrames = Double((inFrames ?? 256) + (outFrames ?? 256))
            let separateMs = route == .separate ? (lowLatency ? 5.0 : 18.0) : 0.0
            let fxLookaheadMs = lowLatency ? 0.0 : 6.0
            let estMs = max(2.0, estFrames / max(8_000, mono.sampleRate) * 1000.0 + separateMs + fxLookaheadMs)
            let coreInLat = AudioDevice.latencySeconds(input.id, scope: kAudioDevicePropertyScopeInput)
            let coreOutLat = AudioDevice.latencySeconds(output.id, scope: kAudioDevicePropertyScopeOutput)
            let nodeOutLat = max(0, engine.outputNode.presentationLatency)
            let latComp: Double
            if route == .separate {
                let inResidual = AudioDevice.safetyAndBufferSeconds(input.id, scope: kAudioDevicePropertyScopeInput)
                latComp = min(0.65, max(0, inResidual + max(coreOutLat, nodeOutLat)))
            } else {
                let nodeInLat = max(0, engine.inputNode.presentationLatency)
                latComp = min(0.65, max(0, max(coreInLat, nodeInLat) + max(coreOutLat, nodeOutLat)))
            }
            let latSummary = lowLatency
                ? String(format: "低延迟效果 · 约 %.0f ms", estMs)
                : String(format: "标准监听 · 约 %.0f ms", estMs)
            let bufDesc = inFrames.map { "设备缓冲 \($0) 帧 · \(latSummary)" } ?? latSummary
            return StartedGraphResult(
                engine: engine,
                captureFormat: mono,
                captureMixer: capture,
                liveInput: liveInput,
                renderNotifyUnit: installedNotifyUnit,
                monitorMixer: monitor,
                effects: effects,
                route: route,
                input: input,
                output: output,
                channelIndices: channelIndices,
                savedBufferFrames: savedFrames,
                deviceDescription: devDesc,
                bufferDescription: bufDesc,
                latencySummary: latSummary,
                captureLatencyCompensationSeconds: latComp
            )
        }

        if channelIndices.count <= 2 {
            if input.id == output.id {
                if let ok = try? attempt(route: .sameDevice) { return ok }
            } else if input.id == AudioDevice.defaultID(input: true), output.id == AudioDevice.defaultID(input: false) {
                if let ok = try? attempt(route: .systemDefault) { return ok }
            }
        }
        do {
            return try attempt(route: .separate)
        } catch {
            restoreFrames()
            throw error
        }
    }

    private func installStartedGraph(_ res: StartedGraphResult) {
        self.engine = res.engine
        self.captureFormat = res.captureFormat
        self.captureMixer = res.captureMixer
        self.liveInput = res.liveInput
        self.renderNotifyUnit = res.renderNotifyUnit
        self.monitorMixer = res.monitorMixer
        self.effects = res.effects
        self.savedBufferFrames = res.savedBufferFrames
        self.deviceDescription = res.deviceDescription
        self.bufferDescription = res.bufferDescription
        self.latencySummary = res.latencySummary
        self.captureLatencyCompensationSeconds = res.captureLatencyCompensationSeconds
        let routeID = UUID()
        self.routeID = routeID
        let route = res.route
        let input = res.input
        let output = res.output
        let channelIndices = res.channelIndices
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: res.engine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.routeID == routeID, let engine = self.engine else { return }
                if engine.isRunning {
                    let correctOutput = route == .systemDefault
                        ? AudioDevice.defaultID(input: false) == output.id
                        : engine.outputNode.auAudioUnit.deviceID == output.id
                    let correctInput: Bool
                    if route == .separate {
                        correctInput = true
                    } else {
                        let inputNode = engine.inputNode
                        let selected = route == .systemDefault ? AudioDevice.defaultID(input: true) : inputNode.auAudioUnit.deviceID
                        let activeFormat = inputNode.inputFormat(forBus: 0)
                        let maxChannelIdx = channelIndices.max() ?? 0
                        correctInput = selected == input.id && activeFormat.channelCount > maxChannelIdx
                            && activeFormat.sampleRate == self.captureFormat?.sampleRate
                    }
                    if correctOutput && correctInput { return }
                }
                self.configurationChanged?()
            }
        }
        if let liveInput = res.liveInput { observeInput(liveInput, routeID: routeID) }
    }

    func start(input: AudioDevice, output: AudioDevice, channel: InputChannelSelection, lowLatency: Bool = false) throws {
        stop()
        let indices = channel.resolvedIndices(channelCount: input.inputChannels)
        guard !indices.isEmpty, indices.allSatisfy({ $0 >= 0 && $0 < input.inputChannels }) else {
            throw AppFailure(message: "请选择有效的麦克风输入通道。")
        }
        self.lowLatencyMonitor = lowLatency
        if lowLatency {
            applyLowLatencyBufferFrames(for: [input.id, output.id], preferredFrames: 64)
        }
        // For >2 discrete channels (e.g. "全部输入合并" on a 4+ channel interface), route via
        // LiveInput which performs explicit equal-power discrete channel downmix + soft clipping.
        if indices.count <= 2 {
            if input.id == output.id {
                // Prefer a single hardware clock for low-latency monitoring on one interface.
                if (try? startGraph(input: input, output: output, channelIndices: indices, route: .sameDevice)) != nil { return }
            } else if input.id == AudioDevice.defaultID(input: true), output.id == AudioDevice.defaultID(input: false) {
                // macOS already provides a shared route for the current default pair.
                if (try? startGraph(input: input, output: output, channelIndices: indices, route: .systemDefault)) != nil { return }
            }
        }
        do {
            try startGraph(input: input, output: output, channelIndices: indices, route: .separate)
        } catch {
            restoreSavedBufferFrames()
            throw error
        }
    }

    private func startGraph(input: AudioDevice, output: AudioDevice, channelIndices: [Int], route: Route) throws {
        let engine = AVAudioEngine()
        let inputNode = route == .separate ? nil : engine.inputNode
        let outputNode = engine.outputNode
        switch route {
        case .sameDevice:
            if let inputNode { try Self.selectDevice(input, node: inputNode) }
            if inputNode?.audioUnit != outputNode.audioUnit { try Self.selectDevice(output, node: outputNode) }
        case .separate:
            try Self.selectDevice(output, node: outputNode)
        case .systemDefault:
            break
        }
        let outputFormat = outputNode.outputFormat(forBus: 0)
        guard outputFormat.channelCount > 0, outputFormat.sampleRate.isFinite, outputFormat.sampleRate > 0 else {
            throw AppFailure(message: "「\(output.name)」没有可用的输出格式，请重新连接或选择设备。")
        }

        let bridge = self.bridge
        let mono: AVAudioFormat
        let source: AVAudioNode
        let capture: AVAudioMixerNode?
        let visualProbe: AVAudioUnitEQ?
        let liveInput: LiveInput?
        if let inputNode {
            let hardware = inputNode.inputFormat(forBus: 0)
            let maxIdx = channelIndices.max() ?? 0
            let captureChannels = AVAudioChannelCount(channelIndices.count)
            guard hardware.channelCount > maxIdx,
                  let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1),
                  let captureFmt = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: captureChannels),
                  let ioUnit = inputNode.audioUnit else {
                throw AppFailure(message: "「\(input.name)」没有可用的麦克风输入格式。")
            }
            mono = format
            let mixer = AVAudioMixerNode()
            let probe = AVAudioUnitEQ(numberOfBands: 0)
            engine.attach(mixer)
            engine.attach(probe)
            engine.connect(inputNode, to: mixer, format: captureFmt)
            var mapping = channelIndices.map { Int32($0) }
            let mapStatus = mapping.withUnsafeMutableBufferPointer { buf in
                AudioUnitSetProperty(ioUnit, kAudioOutputUnitProperty_ChannelMap,
                    kAudioUnitScope_Output, 1, buf.baseAddress, UInt32(buf.count * MemoryLayout<Int32>.size))
            }
            guard mapStatus == noErr else {
                throw AppFailure(message: "无法选择「\(input.name)」的麦克风输入通道（\(mapStatus)）。")
            }
            // Mixer natively downmixes stereo pairs (Input 1+2 etc.) to mono with equal-power gain.
            engine.connect(mixer, to: probe, format: mono)
            source = probe
            capture = mixer
            visualProbe = probe
            liveInput = nil
        } else {
            let hardware = try LiveInput(device: input, channelIndices: channelIndices, bridge: bridge, lowLatency: lowLatencyMonitor)
            mono = hardware.format
            let monitorBuffer = hardware.monitor
            let player = AVAudioSourceNode(format: mono) { silence, _, frames, data in
                guard frames > 0, let raw = data.pointee.mBuffers.mData else { return noErr }
                let samples = raw.assumingMemoryBound(to: Float.self)
                let count = Int(frames)
                let hasAudio = monitorBuffer.read(into: samples, count: count)
                if !hasAudio { samples.update(repeating: 0, count: count) }
                silence.pointee = ObjCBool(!hasAudio)
                return noErr
            }
            engine.attach(player)
            source = player
            capture = nil
            visualProbe = nil
            liveInput = hardware
        }
        let monitor = AVAudioMixerNode()
        let effects = VocalEffects()
        engine.attach(monitor)
        // Always keep full vocal FX chain; in Low-Latency Mode replace Apple's DynamicsProcessor
        // (~6ms lookahead) with zero-lookahead PostRender dynamics.
        effects.connect(
            in: engine,
            from: source,
            to: monitor,
            format: mono,
            zeroLookaheadDynamics: lowLatencyMonitor,
            enableProRackSlot: true
        )
        // Apple's plate reverb outputs stereo, including when its input is mono.
        let stereo = AVAudioFormat(standardFormatWithSampleRate: mono.sampleRate, channels: 2)!
        // Gate after all effects: turning monitoring off also silences the reverb tail.
        engine.connect(monitor, to: engine.mainMixerNode, format: stereo)
        monitor.outputVolume = 0
        engine.mainMixerNode.outputVolume = 0.85

        capture?.installTap(onBus: 0, bufferSize: 512, format: mono) { buffer, time in
            bridge.receive(buffer, time: time)
        }
        let installedNotifyUnit = visualProbe.flatMap { bridge.installRealtimeVisualProbe(on: $0, sampleRate: mono.sampleRate) }
        engine.prepare()
        do {
            try engine.start()
            if let liveInput {
                bridge.configureRealtimeVisual(sampleRate: Float(mono.sampleRate))
                try liveInput.start()
            }
        } catch {
            liveInput?.stop()
            engine.stop()
            if let unit = installedNotifyUnit { bridge.removeRealtimeVisualProbe(from: unit) }
            capture?.removeTap(onBus: 0)
            bridge.resetStageSignal()
            throw error
        }
        effects.applyReverbAfterStart()
        self.engine = engine
        self.captureFormat = mono
        self.captureMixer = capture
        self.liveInput = liveInput
        self.renderNotifyUnit = installedNotifyUnit
        self.monitorMixer = monitor
        self.effects = effects
        deviceDescription = "\(Int(mono.sampleRate)) Hz · 单声道 · 24-bit WAV"
        let inFrames = Self.bufferFrames(input.id)
        let outFrames = Self.bufferFrames(output.id) ?? inFrames
        let estFrames = Double((inFrames ?? 256) + (outFrames ?? 256))
        let separateMs = route == .separate ? (lowLatencyMonitor ? 5.0 : 18.0) : 0.0
        let fxLookaheadMs = lowLatencyMonitor ? 0.0 : 6.0
        let estMs = max(2.0, estFrames / max(8_000, mono.sampleRate) * 1000.0 + separateMs + fxLookaheadMs)
        let coreInLat = AudioDevice.latencySeconds(input.id, scope: kAudioDevicePropertyScopeInput)
        let coreOutLat = AudioDevice.latencySeconds(output.id, scope: kAudioDevicePropertyScopeOutput)
        let nodeOutLat = max(0, engine.outputNode.presentationLatency)
        if route == .separate {
            let inResidual = AudioDevice.safetyAndBufferSeconds(input.id, scope: kAudioDevicePropertyScopeInput)
            captureLatencyCompensationSeconds = min(0.65, max(0, inResidual + max(coreOutLat, nodeOutLat)))
        } else {
            let nodeInLat = max(0, engine.inputNode.presentationLatency)
            captureLatencyCompensationSeconds = min(0.65, max(0, max(coreInLat, nodeInLat) + max(coreOutLat, nodeOutLat)))
        }
        latencySummary = lowLatencyMonitor
            ? String(format: "低延迟效果 · 约 %.0f ms", estMs)
            : String(format: "标准监听 · 约 %.0f ms", estMs)
        bufferDescription = inFrames.map { "设备缓冲 \($0) 帧 · \(latencySummary)" } ?? latencySummary
        let routeID = UUID()
        self.routeID = routeID
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.routeID == routeID, let engine = self.engine else { return }
                // Selecting a device can enqueue a notification even when the
                // new graph has already started on the intended hardware.
                if engine.isRunning {
                    let correctOutput = route == .systemDefault
                        ? AudioDevice.defaultID(input: false) == output.id
                        : engine.outputNode.auAudioUnit.deviceID == output.id
                    let correctInput: Bool
                    if route == .separate {
                        correctInput = true  // The hardware input has its own observers.
                    } else {
                        let inputNode = engine.inputNode
                        let selected = route == .systemDefault ? AudioDevice.defaultID(input: true) : inputNode.auAudioUnit.deviceID
                        let activeFormat = inputNode.inputFormat(forBus: 0)
                        let maxChannelIdx = channelIndices.max() ?? 0
                        correctInput = selected == input.id && activeFormat.channelCount > maxChannelIdx
                            && activeFormat.sampleRate == self.captureFormat?.sampleRate
                    }
                    if correctOutput && correctInput { return }
                }
                self.configurationChanged?()
            }
        }
        if let liveInput { observeInput(liveInput, routeID: routeID) }
    }

    nonisolated static func selectDevice(_ device: AudioDevice, node: AVAudioIONode) throws {
        guard let unit = node.audioUnit else { throw AppFailure(message: "无法初始化音频设备。") }
        guard node.auAudioUnit.deviceID != device.id else { return }
        var deviceID = device.id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw AppFailure(message: "Core Audio 无法选用「\(device.name)」（\(status)）。请在 macOS「系统设置 → 声音」中确认设备可用，再回 KTake 刷新设备。") }
    }

    func update(monitoring: Bool, settings: VocalSettings) {
        effects?.update(settings)
        monitorMixer?.outputVolume = monitoring ? settings.gain : 0
    }

    func updateProRack(enabled: Bool, settings: ProRackSettings, effectsActive: Bool) {
        effects?.updateProRack(enabled: enabled, settings: settings, effectsActive: effectsActive)
    }

    func proRackTelemetry() -> ProRackLiveTelemetry {
        effects?.proRack?.telemetry() ?? ProRackLiveTelemetry()
    }

    func proBackingDuckGain() -> Float {
        effects?.proRack?.backingDuckGain() ?? 1.0
    }

    func stop() {
        startGeneration &+= 1
        routeID = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        if let liveInput {
            for (var address, listener) in inputListeners {
                AudioObjectRemovePropertyListenerBlock(liveInput.device.id, &address, .main, listener)
            }
            inputListeners.removeAll()
            liveInput.stop()
            self.liveInput = nil
        }
        engine?.stop()
        effects?.detachRenderNotify(from: engine)
        if let unit = renderNotifyUnit {
            bridge.removeRealtimeVisualProbe(from: unit)
            renderNotifyUnit = nil
        }
        captureMixer?.removeTap(onBus: 0)
        captureMixer = nil
        bridge.writer = nil
        bridge.resetStageSignal()
        engine = nil
        captureFormat = nil
        monitorMixer = nil
        effects = nil
        latencySummary = ""
        captureLatencyCompensationSeconds = 0
        restoreSavedBufferFrames()
    }

    private func applyLowLatencyBufferFrames(for deviceIDs: [AudioDeviceID], preferredFrames: UInt32) {
        for id in Set(deviceIDs) where id != 0 {
            guard let current = Self.bufferFrames(id) else { continue }
            var target = preferredFrames
            if let range = Self.bufferFrameRange(id) {
                let lo = UInt32(max(16.0, range.mMinimum.rounded(.up)))
                let hi = UInt32(max(Double(lo), range.mMaximum.rounded(.down)))
                target = min(max(preferredFrames, lo), hi)
            }
            guard target < current else { continue }
            if savedBufferFrames[id] == nil {
                savedBufferFrames[id] = current
            }
            _ = Self.setBufferFrames(id, frames: target)
        }
    }

    private func restoreSavedBufferFrames() {
        guard !savedBufferFrames.isEmpty else { return }
        for (id, frames) in savedBufferFrames {
            _ = Self.setBufferFrames(id, frames: frames)
        }
        savedBufferFrames.removeAll()
    }

    private func observeInput(_ input: LiveInput, routeID: UUID) {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.routeID == routeID else { return }
                self.configurationChanged?()
            }
        }
        for selector in [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(input.device.id, &address, .main, listener) == noErr {
                inputListeners.append((address, listener))
            }
        }
    }

    private nonisolated static func bufferFrames(_ id: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &frames) == noErr ? frames : nil
    }

    private nonisolated static func bufferFrameRange(_ id: AudioDeviceID) -> AudioValueRange? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &range) == noErr ? range : nil
    }

    @discardableResult
    private nonisolated static func setBufferFrames(_ id: AudioDeviceID, frames: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = frames
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(id, &address, 0, nil, size, &value) == noErr
    }
}
