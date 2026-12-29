import AVFoundation
import Accelerate
import Foundation
import os

// MARK: - Cross-Platform Pro Vocal Rack Settings (1:1 Schema with Windows .ktpreset)

enum ProModuleID: Int32, CaseIterable, Codable, Identifiable {
    case gateDenoise = 0
    case autoTune    = 1
    case eq          = 2
    case deEsser     = 3
    case dualComp    = 4
    case saturation  = 5
    case delay       = 6
    case reverb      = 7

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .gateDenoise: return "降噪 / 门限"
        case .autoTune:    return "实时修音"
        case .eq:          return "6段均衡"
        case .deEsser:     return "去齿音"
        case .dualComp:    return "双级压缩"
        case .saturation:  return "饱和激励"
        case .delay:       return "乒乓延迟"
        case .reverb:      return "棚级混响"
        }
    }

    var shortBadge: String {
        switch self {
        case .gateDenoise: return "GATE"
        case .autoTune:    return "TUNE"
        case .eq:          return "EQ6"
        case .deEsser:     return "D-ESS"
        case .dualComp:    return "COMP"
        case .saturation:  return "SAT"
        case .delay:       return "DLY"
        case .reverb:      return "REV"
        }
    }
}

enum ProEqFilterType: Int32, CaseIterable, Codable, Identifiable {
    case hpf12     = 0
    case hpf24     = 1
    case lowShelf  = 2
    case bell      = 3
    case highShelf = 4
    case lpf12     = 5

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .hpf12:     return "低切 12dB"
        case .hpf24:     return "低切 24dB"
        case .lowShelf:  return "低频搁架"
        case .bell:      return "钟形 Bell"
        case .highShelf: return "高频搁架"
        case .lpf12:     return "高切 12dB"
        }
    }
}

enum ProScaleType: Int32, CaseIterable, Codable, Identifiable {
    case chromatic  = 0
    case major      = 1
    case minor      = 2
    case pentaMajor = 3
    case pentaMinor = 4

    var id: Int32 { rawValue }

    var label: String {
        switch self {
        case .chromatic:  return "半音阶 (全音)"
        case .major:      return "自然大调"
        case .minor:      return "自然小调"
        case .pentaMajor: return "大调五声"
        case .pentaMinor: return "小调五声"
        }
    }
}

struct ProEqBand: Codable, Equatable, Identifiable {
    var id: Int
    var enabled: Bool = true
    var type: ProEqFilterType = .bell
    var freqHz: Float = 1000
    var gainDb: Float = 0
    var q: Float = 1.0
    var dynamicEnabled: Bool = false
    var dynamicThreshDb: Float = -24
    var dynamicRangeDb: Float = -3.0

    func toC() -> KTakeEqBandC {
        KTakeEqBandC(
            enabled: enabled ? 1 : 0,
            type: type.rawValue,
            freqHz: freqHz,
            gainDb: gainDb,
            q: q,
            dynamicEnabled: dynamicEnabled ? 1 : 0,
            dynamicThreshDb: dynamicThreshDb,
            dynamicRangeDb: dynamicRangeDb
        )
    }

    /// Evaluates filter magnitude response in dB at `freq` Hz for interactive Pro-Q3 style Bode plot.
    func magnitudeDb(at freq: Double, sampleRate: Double = 48_000) -> Double {
        guard enabled else { return 0 }
        let f0 = max(15.0, min(sampleRate * 0.45, Double(freqHz)))
        let w0 = 2.0 * Double.pi * f0 / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let qVal = max(0.25, Double(q))
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        var stages = 1

        switch type {
        case .hpf12, .hpf24:
            let alpha = sw / (2.0 * (type == .hpf24 ? 0.7071 : qVal))
            a0 = 1.0 + alpha
            b0 = ((1.0 + cw) * 0.5) / a0
            b1 = (-(1.0 + cw)) / a0
            b2 = b0
            a1 = (-2.0 * cw) / a0
            a2 = (1.0 - alpha) / a0
            stages = type == .hpf24 ? 2 : 1
        case .lpf12:
            let alpha = sw / (2.0 * qVal)
            a0 = 1.0 + alpha
            b0 = ((1.0 - cw) * 0.5) / a0
            b1 = (1.0 - cw) / a0
            b2 = b0
            a1 = (-2.0 * cw) / a0
            a2 = (1.0 - alpha) / a0
        case .bell:
            if abs(gainDb) < 0.04 { return 0 }
            let A = pow(10.0, Double(gainDb) / 40.0)
            let alpha = sw / (2.0 * qVal)
            a0 = 1.0 + alpha / A
            b0 = (1.0 + alpha * A) / a0
            b1 = (-2.0 * cw) / a0
            b2 = (1.0 - alpha * A) / a0
            a1 = (-2.0 * cw) / a0
            a2 = (1.0 - alpha / A) / a0
        case .lowShelf:
            if abs(gainDb) < 0.04 { return 0 }
            let A = pow(10.0, Double(gainDb) / 40.0)
            let alpha = sw * 0.5 * sqrt(max(0.2, (A + 1.0 / A) * (1.0 / 0.85 - 1.0) + 2.0))
            let ts = 2.0 * sqrt(A) * alpha
            a0 = (A + 1.0) + (A - 1.0) * cw + ts
            b0 = (A * ((A + 1.0) - (A - 1.0) * cw + ts)) / a0
            b1 = (2.0 * A * ((A - 1.0) - (A + 1.0) * cw)) / a0
            b2 = (A * ((A + 1.0) - (A - 1.0) * cw - ts)) / a0
            a1 = (-2.0 * ((A - 1.0) + (A + 1.0) * cw)) / a0
            a2 = ((A + 1.0) + (A - 1.0) * cw - ts) / a0
        case .highShelf:
            if abs(gainDb) < 0.04 { return 0 }
            let A = pow(10.0, Double(gainDb) / 40.0)
            let alpha = sw * 0.5 * sqrt(max(0.2, (A + 1.0 / A) * (1.0 / 0.85 - 1.0) + 2.0))
            let ts = 2.0 * sqrt(A) * alpha
            a0 = (A + 1.0) - (A - 1.0) * cw + ts
            b0 = (A * ((A + 1.0) + (A - 1.0) * cw + ts)) / a0
            b1 = (-2.0 * A * ((A - 1.0) + (A + 1.0) * cw)) / a0
            b2 = (A * ((A + 1.0) + (A - 1.0) * cw - ts)) / a0
            a1 = (2.0 * ((A - 1.0) - (A + 1.0) * cw)) / a0
            a2 = ((A + 1.0) - (A - 1.0) * cw - ts) / a0
        }

        let w = 2.0 * Double.pi * freq / sampleRate
        let cos1 = cos(w), sin1 = sin(w)
        let cos2 = cos(2.0 * w), sin2 = sin(2.0 * w)
        let numR = b0 + b1 * cos1 + b2 * cos2
        let numI = -(b1 * sin1 + b2 * sin2)
        let denR = 1.0 + a1 * cos1 + a2 * cos2
        let denI = -(a1 * sin1 + a2 * sin2)
        let mag2 = (numR * numR + numI * numI) / max(1e-18, denR * denR + denI * denI)
        return 10.0 * log10(max(1e-12, mag2)) * Double(stages)
    }
}

struct ProRackSettings: Codable, Equatable {
    var presetId: String = "studio_pop"
    var bypassAll: Bool = false
    var moduleOrder: [ProModuleID] = ProModuleID.allCases

    // Input / Utility
    var inputGainDb: Float = 0.0
    var phaseInvert: Bool = false
    var pan: Float = 0.0
    var outputGainDb: Float = 0.0

    // 0: Gate + Spectral AI Denoise
    var denoiseEnabled: Bool = false
    var denoiseAmount: Float = 0.35
    var gateEnabled: Bool = true
    var gateThresholdDb: Float = -52.0
    var gateRangeDb: Float = -36.0
    var gateAttackMs: Float = 2.0
    var gateReleaseMs: Float = 110.0

    // 1: Low-Latency Live Auto-Tune
    var autoTuneEnabled: Bool = false
    var keyRoot: Int32 = 0 // 0=C .. 11=B
    var scaleType: ProScaleType = .chromatic
    var retuneSpeedMs: Float = 35.0
    var humanize: Float = 0.35
    var formantPreserve: Float = 0.70
    var detuneCents: Float = 0.0
    var autoTuneMix: Float = 1.0

    var autoTuneScaleBadge: String {
        let root = Self.keyNames[Int(max(0, min(11, keyRoot)))]
        switch scaleType {
        case .chromatic:  return "半音阶"
        case .major:      return "\(root) 大调"
        case .minor:      return "\(root) 小调"
        case .pentaMajor: return "\(root) 大五声"
        case .pentaMinor: return "\(root) 小五声"
        }
    }

    // 2: 6-Band Parametric & Dynamic EQ
    var eqEnabled: Bool = true
    var eqBands: [ProEqBand] = [
        ProEqBand(id: 0, enabled: true, type: .hpf24, freqHz: 85, gainDb: 0, q: 0.707, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0),
        ProEqBand(id: 1, enabled: true, type: .bell, freqHz: 220, gainDb: -1.0, q: 1.3, dynamicEnabled: true, dynamicThreshDb: -22, dynamicRangeDb: -2.5),
        ProEqBand(id: 2, enabled: true, type: .bell, freqHz: 480, gainDb: -1.5, q: 1.8, dynamicEnabled: true, dynamicThreshDb: -24, dynamicRangeDb: -2.5),
        ProEqBand(id: 3, enabled: true, type: .bell, freqHz: 2800, gainDb: 2.2, q: 1.1, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0),
        ProEqBand(id: 4, enabled: true, type: .bell, freqHz: 5600, gainDb: 0.5, q: 2.0, dynamicEnabled: false, dynamicThreshDb: -20, dynamicRangeDb: -3.0),
        ProEqBand(id: 5, enabled: true, type: .highShelf, freqHz: 10500, gainDb: 2.5, q: 0.707, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0)
    ]

    // 3: Precision De-Esser
    var deEsserEnabled: Bool = true
    var deEsserFreqHz: Float = 6800
    var deEsserThresholdDb: Float = -24
    var deEsserRangeDb: Float = 9
    var deEsserQ: Float = 1.6
    var deEsserWideband: Bool = false

    // 4: Dual-Stage Compressor (1176 FET + LA-2A Opto)
    var compEnabled: Bool = true
    var fetEnabled: Bool = true
    var fetThresholdDb: Float = -18
    var fetRatio: Float = 4.0
    var fetAttackMs: Float = 1.5
    var fetReleaseMs: Float = 65
    var fetScHpfHz: Float = 110
    var fetMakeupDb: Float = 1.5

    var optoEnabled: Bool = true
    var optoThresholdDb: Float = -20
    var optoRatio: Float = 2.5
    var optoKneeDb: Float = 6.0
    var optoAttackMs: Float = 16
    var optoReleaseMs: Float = 240
    var optoMakeupDb: Float = 2.0
    var compMix: Float = 1.0

    // 5: Analog Saturation & Air Exciter
    var satEnabled: Bool = true
    var satMode: Int32 = 0 // 0=Tube, 1=Tape, 2=Console
    var satDrive: Float = 0.18
    var satTone: Float = 0.10
    var exciterAir: Float = 0.20
    var satMix: Float = 1.0

    // 6: BPM-Synced Stereo Ping-Pong Delay
    var delayEnabled: Bool = false
    var delaySyncBpm: Bool = false
    var bpm: Float = 120
    var delayDivision: Int32 = 1 // 0=1/4, 1=1/8, 2=1/8D, 3=1/16, 4=1/2
    var delayTimeMs: Float = 240
    var delayFeedback: Float = 0.30
    var delayPingPong: Float = 0.65
    var delayHpfHz: Float = 280
    var delayLpfHz: Float = 4200
    var delayMix: Float = 0.16
    var delayDucking: Float = 0.40

    // 7: Studio FDN Reverb + Custom IR
    var reverbEnabled: Bool = true
    var reverbType: Int32 = 1 // 0=Room, 1=Plate, 2=Hall, 3=Cathedral, 4=CustomIR
    var customIrPath: String? = nil
    var reverbPreDelayMs: Float = 22
    var reverbDecaySec: Float = 2.1
    var reverbDamping: Float = 0.32
    var reverbSize: Float = 1.0
    var reverbHpfHz: Float = 260
    var reverbLpfHz: Float = 6800
    var reverbWidth: Float = 1.0
    var reverbMix: Float = 0.22
    var reverbDucking: Float = 0.35

    // Master Limiter & Backing Sidechain Ducking
    var limiterEnabled: Bool = true
    var limiterCeilingDb: Float = -1.0
    var limiterDriveDb: Float = 0.0
    var limiterReleaseMs: Float = 60

    var backingDuckEnabled: Bool = false
    var backingDuckDepthDb: Float = 3.5
    var backingDuckThreshDb: Float = -26
    var backingDuckReleaseMs: Float = 220

    func isModuleEnabled(_ mod: ProModuleID) -> Bool {
        switch mod {
        case .gateDenoise: return gateEnabled || denoiseEnabled
        case .autoTune:    return autoTuneEnabled
        case .eq:          return eqEnabled
        case .deEsser:     return deEsserEnabled
        case .dualComp:    return compEnabled && (fetEnabled || optoEnabled)
        case .saturation:  return satEnabled
        case .delay:       return delayEnabled
        case .reverb:      return reverbEnabled
        }
    }

    mutating func toggleModule(_ mod: ProModuleID) {
        switch mod {
        case .gateDenoise:
            let next = !(gateEnabled || denoiseEnabled)
            gateEnabled = next
            if !next { denoiseEnabled = false }
        case .autoTune:   autoTuneEnabled.toggle()
        case .eq:         eqEnabled.toggle()
        case .deEsser:    deEsserEnabled.toggle()
        case .dualComp:   compEnabled.toggle()
        case .saturation: satEnabled.toggle()
        case .delay:      delayEnabled.toggle()
        case .reverb:     reverbEnabled.toggle()
        }
    }

    func toC(masterEnabled: Bool) -> KTakeProRackConfigC {
        var c = KTakeProRackConfigC()
        ktake_pro_rack_default_config(&c)
        c.enabled = masterEnabled ? 1 : 0
        c.bypassAll = bypassAll ? 1 : 0
        let order = moduleOrder.count == 8 ? moduleOrder : ProModuleID.allCases
        c.moduleOrder = (
            order[0].rawValue, order[1].rawValue, order[2].rawValue, order[3].rawValue,
            order[4].rawValue, order[5].rawValue, order[6].rawValue, order[7].rawValue
        )
        c.inputGainDb = inputGainDb
        c.phaseInvert = phaseInvert ? 1 : 0
        c.pan = pan
        c.outputGainDb = outputGainDb

        c.denoiseEnabled = denoiseEnabled ? 1 : 0
        c.denoiseAmount = denoiseAmount
        c.gateEnabled = gateEnabled ? 1 : 0
        c.gateThresholdDb = gateThresholdDb
        c.gateRangeDb = gateRangeDb
        c.gateAttackMs = gateAttackMs
        c.gateReleaseMs = gateReleaseMs

        c.autoTuneEnabled = autoTuneEnabled ? 1 : 0
        c.keyRoot = keyRoot
        c.scaleType = scaleType.rawValue
        c.retuneSpeedMs = retuneSpeedMs
        c.humanize = humanize
        c.formantPreserve = formantPreserve
        c.detuneCents = detuneCents
        c.autoTuneMix = autoTuneMix

        c.eqEnabled = eqEnabled ? 1 : 0
        let bands = eqBands.count == 6 ? eqBands : ProRackSettings().eqBands
        c.eqBands = (
            bands[0].toC(), bands[1].toC(), bands[2].toC(),
            bands[3].toC(), bands[4].toC(), bands[5].toC()
        )

        c.deEsserEnabled = deEsserEnabled ? 1 : 0
        c.deEsserFreqHz = deEsserFreqHz
        c.deEsserThresholdDb = deEsserThresholdDb
        c.deEsserRangeDb = deEsserRangeDb
        c.deEsserQ = deEsserQ
        c.deEsserWideband = deEsserWideband ? 1 : 0

        c.compEnabled = compEnabled ? 1 : 0
        c.fetEnabled = fetEnabled ? 1 : 0
        c.fetThresholdDb = fetThresholdDb
        c.fetRatio = fetRatio
        c.fetAttackMs = fetAttackMs
        c.fetReleaseMs = fetReleaseMs
        c.fetScHpfHz = fetScHpfHz
        c.fetMakeupDb = fetMakeupDb

        c.optoEnabled = optoEnabled ? 1 : 0
        c.optoThresholdDb = optoThresholdDb
        c.optoRatio = optoRatio
        c.optoKneeDb = optoKneeDb
        c.optoAttackMs = optoAttackMs
        c.optoReleaseMs = optoReleaseMs
        c.optoMakeupDb = optoMakeupDb
        c.compMix = compMix

        c.satEnabled = satEnabled ? 1 : 0
        c.satMode = satMode
        c.satDrive = satDrive
        c.satTone = satTone
        c.exciterAir = exciterAir
        c.satMix = satMix

        c.delayEnabled = delayEnabled ? 1 : 0
        c.delaySyncBpm = delaySyncBpm ? 1 : 0
        c.bpm = bpm
        c.delayDivision = delayDivision
        c.delayTimeMs = delayTimeMs
        c.delayFeedback = delayFeedback
        c.delayPingPong = delayPingPong
        c.delayHpfHz = delayHpfHz
        c.delayLpfHz = delayLpfHz
        c.delayMix = delayMix
        c.delayDucking = delayDucking

        c.reverbEnabled = reverbEnabled ? 1 : 0
        c.reverbType = reverbType
        c.reverbPreDelayMs = reverbPreDelayMs
        c.reverbDecaySec = reverbDecaySec
        c.reverbDamping = reverbDamping
        c.reverbSize = reverbSize
        c.reverbHpfHz = reverbHpfHz
        c.reverbLpfHz = reverbLpfHz
        c.reverbWidth = reverbWidth
        c.reverbMix = reverbMix
        c.reverbDucking = reverbDucking

        c.limiterEnabled = limiterEnabled ? 1 : 0
        c.limiterCeilingDb = limiterCeilingDb
        c.limiterDriveDb = limiterDriveDb
        c.limiterReleaseMs = limiterReleaseMs

        c.backingDuckEnabled = backingDuckEnabled ? 1 : 0
        c.backingDuckDepthDb = backingDuckDepthDb
        c.backingDuckThreshDb = backingDuckThreshDb
        c.backingDuckReleaseMs = backingDuckReleaseMs
        return c
    }

    static let keyNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    struct PresetEntry: Identifiable {
        let id: String
        let name: String
        let subtitle: String
        let settings: ProRackSettings
    }

    /// Builds a complete Pro Mode vocal rack preset directly from AutomaticTakeMix's analyzed
    /// vocal spectrum, dynamics, tempo, and optional detected musical key/scale (excluding external AU/VST3 plugins).
    static func fromAutoMix(
        adaptiveEQ: AutomaticMixDSP.AdaptiveEQProfile,
        compressorDB: Float,
        strength: Float,
        beatSeconds: Float? = nil,
        scaleRoot: Int? = nil,
        scaleMinor: Bool? = nil
    ) -> ProRackSettings {
        var s = ProRackSettings()
        s.presetId = "auto_mix_mapped"
        s.bypassAll = false

        // 1. Gate & subtle denoise matched to Auto-Mix noise expander
        s.denoiseEnabled = false
        s.gateEnabled = true
        s.gateThresholdDb = max(-62, min(-42, compressorDB - 26))
        s.gateRangeDb = -16
        s.gateAttackMs = 2.0
        s.gateReleaseMs = 120.0

        // 2. Pre-fill detected musical key/scale (keep Live Auto-Tune off by default so Auto-Mix pitch-corrected stem isn't double-tuned)
        s.autoTuneEnabled = false
        if let root = scaleRoot, root >= 0 && root < 12 {
            s.keyRoot = Int32(root)
        }
        if let minor = scaleMinor {
            s.scaleType = minor ? .minor : .major
        }

        // 3. Exact 1:1 map of Auto-Mix's voice-adaptive 5-band EQ + pitch-adaptive HPF into 6-band Parametric/Dynamic EQ
        s.eqEnabled = true
        s.eqBands = [
            ProEqBand(id: 0, enabled: true, type: .hpf24, freqHz: max(50, min(140, adaptiveEQ.hpfHz)), gainDb: 0, q: 0.707, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0),
            ProEqBand(id: 1, enabled: true, type: .bell, freqHz: 260, gainDb: max(-6, min(4, adaptiveEQ.mudDB)), q: 1.35, dynamicEnabled: adaptiveEQ.mudDB < -1.0, dynamicThreshDb: -22, dynamicRangeDb: -2.0),
            ProEqBand(id: 2, enabled: true, type: .bell, freqHz: 520, gainDb: max(-5, min(5, adaptiveEQ.bodyDB)), q: 1.5, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0),
            ProEqBand(id: 3, enabled: true, type: .bell, freqHz: 3200, gainDb: max(-4, min(6, adaptiveEQ.presenceDB)), q: 1.15, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0),
            ProEqBand(id: 4, enabled: true, type: .bell, freqHz: 6000, gainDb: max(-6, min(3, adaptiveEQ.harshDB)), q: 2.1, dynamicEnabled: adaptiveEQ.harshDB < -0.5, dynamicThreshDb: -21, dynamicRangeDb: -2.5),
            ProEqBand(id: 5, enabled: true, type: .highShelf, freqHz: 11500, gainDb: max(-2, min(4.5, adaptiveEQ.airDB)), q: 0.707, dynamicEnabled: false, dynamicThreshDb: -24, dynamicRangeDb: 0)
        ]

        // 4. Split-band De-Esser mirrored from LR4 @ 4.8-6.4 kHz
        let clampedStr = max(0, min(1, strength))
        s.deEsserEnabled = true
        s.deEsserFreqHz = 5800
        s.deEsserThresholdDb = max(-32, min(-18, compressorDB - 4))
        s.deEsserRangeDb = 6.0 + clampedStr * 4.5
        s.deEsserQ = 1.6
        s.deEsserWideband = false

        // 5. Dual-Stage 1176 FET + LA-2A Opto Compressor mapped from compressorDB & strength
        s.compEnabled = true
        s.fetEnabled = true
        s.fetThresholdDb = max(-32, min(-10, compressorDB + 2))
        s.fetRatio = 3.2 + clampedStr * 2.6
        s.fetAttackMs = 1.5
        s.fetReleaseMs = 65
        s.fetScHpfHz = max(80, min(150, adaptiveEQ.hpfHz + 20))
        s.fetMakeupDb = 1.0 + clampedStr * 1.4

        s.optoEnabled = true
        s.optoThresholdDb = max(-34, min(-12, compressorDB - 2))
        s.optoRatio = 2.0 + clampedStr * 1.3
        s.optoKneeDb = 6.0
        s.optoAttackMs = 16
        s.optoReleaseMs = 240
        s.optoMakeupDb = 1.2 + clampedStr * 1.5
        s.compMix = 1.0

        // 6. Subtle Tube Saturation + Air Exciter matching Auto-Mix harmonic warmth
        s.satEnabled = true
        s.satMode = 0
        s.satDrive = 0.14 + clampedStr * 0.08
        s.satTone = 0.08
        s.exciterAir = max(0.08, min(0.32, adaptiveEQ.airDB / 10.0))
        s.satMix = 1.0

        // 7. Tempo-synced Stereo Ping-Pong Ducking Delay
        let detectedBpm: Float = {
            if let beat = beatSeconds, beat > 0.25 && beat < 1.5 {
                return max(60, min(190, 60.0 / beat))
            }
            return 116.0
        }()
        s.bpm = detectedBpm
        s.delayEnabled = true
        s.delaySyncBpm = true
        s.delayDivision = 1 // 1/8 note
        s.delayTimeMs = max(120, min(480, (60_000.0 / detectedBpm) * 0.5))
        s.delayFeedback = 0.22
        s.delayPingPong = 0.60
        s.delayHpfHz = 340
        s.delayLpfHz = 4100
        s.delayMix = 0.08 + clampedStr * 0.07
        s.delayDucking = 0.43

        // 8. Studio Plate Reverb with Vocal Ducking (decay scaled by song tempo)
        s.reverbEnabled = true
        s.reverbType = 1 // Vintage Plate
        s.reverbPreDelayMs = detectedBpm < 95 ? 28 : 20
        s.reverbDecaySec = detectedBpm < 95 ? 2.4 : (detectedBpm > 130 ? 1.55 : 1.95)
        s.reverbDamping = 0.34
        s.reverbSize = 1.0
        s.reverbHpfHz = 260
        s.reverbLpfHz = 6800
        s.reverbWidth = 1.0
        s.reverbMix = 0.15 + clampedStr * 0.09
        s.reverbDucking = 0.40

        // 9. Master True-Peak Limiter & Backing Sidechain Pocket Ducking
        s.limiterEnabled = true
        s.limiterCeilingDb = -1.0
        s.limiterDriveDb = 0.0
        s.limiterReleaseMs = 60.0

        s.backingDuckEnabled = true
        s.backingDuckDepthDb = 3.0
        s.backingDuckThreshDb = -26.0
        s.backingDuckReleaseMs = 180.0
        return s
    }

    static let studioPresets: [PresetEntry] = {
        var pop = ProRackSettings()
        pop.presetId = "studio_pop"

        var ballad = ProRackSettings()
        ballad.presetId = "warm_ballad"
        ballad.eqBands[0].freqHz = 75
        ballad.eqBands[1].gainDb = 1.8; ballad.eqBands[1].dynamicEnabled = false
        ballad.eqBands[2].gainDb = -1.2
        ballad.eqBands[3].gainDb = 1.2
        ballad.eqBands[5].gainDb = 1.8
        ballad.fetRatio = 3.0; ballad.optoThresholdDb = -22; ballad.optoRatio = 2.8
        ballad.satMode = 0; ballad.satDrive = 0.28; ballad.exciterAir = 0.14
        ballad.reverbType = 2; ballad.reverbPreDelayMs = 32; ballad.reverbDecaySec = 2.8; ballad.reverbMix = 0.28; ballad.reverbDucking = 0.42
        ballad.delayEnabled = true; ballad.delayTimeMs = 310; ballad.delayMix = 0.12

        var jpop = ProRackSettings()
        jpop.presetId = "jpop_crystal"
        jpop.eqBands[0].freqHz = 100
        jpop.eqBands[1].gainDb = -2.0
        jpop.eqBands[3].freqHz = 3400; jpop.eqBands[3].gainDb = 3.2
        jpop.eqBands[5].freqHz = 9500; jpop.eqBands[5].gainDb = 4.0
        jpop.deEsserThresholdDb = -26; jpop.deEsserRangeDb = 11
        jpop.satMode = 2; jpop.satDrive = 0.14; jpop.exciterAir = 0.36
        jpop.reverbType = 1; jpop.reverbPreDelayMs = 18; jpop.reverbDecaySec = 1.8; jpop.reverbMix = 0.22

        var western = ProRackSettings()
        western.presetId = "western_thick"
        western.eqBands[0].freqHz = 70
        western.eqBands[1].freqHz = 180; western.eqBands[1].gainDb = 2.4; western.eqBands[1].dynamicEnabled = true
        western.eqBands[3].freqHz = 2500; western.eqBands[3].gainDb = 2.5
        western.fetThresholdDb = -22; western.fetRatio = 6.0; western.fetMakeupDb = 3.0
        western.optoThresholdDb = -22; western.optoRatio = 3.5; western.optoMakeupDb = 3.0
        western.satMode = 1; western.satDrive = 0.34; western.exciterAir = 0.22
        western.reverbType = 1; western.reverbDecaySec = 2.2; western.reverbMix = 0.24

        var rap = ProRackSettings()
        rap.presetId = "rap_punch"
        rap.eqBands[0].freqHz = 95
        rap.eqBands[2].gainDb = -2.5
        rap.eqBands[3].freqHz = 3200; rap.eqBands[3].gainDb = 3.5
        rap.fetThresholdDb = -21; rap.fetRatio = 8.0; rap.fetAttackMs = 0.8; rap.fetReleaseMs = 40; rap.fetMakeupDb = 3.5
        rap.optoRatio = 3.0; rap.optoMakeupDb = 2.0
        rap.satMode = 2; rap.satDrive = 0.25; rap.exciterAir = 0.24
        rap.delayEnabled = true; rap.delayTimeMs = 135; rap.delayFeedback = 0.20; rap.delayMix = 0.14
        rap.reverbType = 0; rap.reverbDecaySec = 0.9; rap.reverbMix = 0.10

        var autotune = ProRackSettings()
        autotune.presetId = "live_autotune"
        autotune.autoTuneEnabled = true; autotune.retuneSpeedMs = 8; autotune.humanize = 0.08
        autotune.eqBands[3].gainDb = 2.8; autotune.eqBands[5].gainDb = 3.2
        autotune.delayEnabled = true; autotune.delaySyncBpm = true; autotune.delayDivision = 1; autotune.delayPingPong = 0.85; autotune.delayMix = 0.22
        autotune.reverbType = 2; autotune.reverbDecaySec = 2.6; autotune.reverbMix = 0.26

        var broadcast = ProRackSettings()
        broadcast.presetId = "broadcast_voice"
        broadcast.denoiseEnabled = true; broadcast.denoiseAmount = 0.55
        broadcast.gateEnabled = true; broadcast.gateThresholdDb = -46
        broadcast.eqBands[0].freqHz = 80
        broadcast.eqBands[1].freqHz = 160; broadcast.eqBands[1].gainDb = 2.5; broadcast.eqBands[1].dynamicEnabled = false
        broadcast.eqBands[3].freqHz = 3000; broadcast.eqBands[3].gainDb = 2.0
        broadcast.fetThresholdDb = -20; broadcast.fetRatio = 4.5; broadcast.optoRatio = 3.0
        broadcast.reverbEnabled = false; broadcast.delayEnabled = false
        broadcast.backingDuckEnabled = true; broadcast.backingDuckDepthDb = 5.5; broadcast.backingDuckThreshDb = -30

        var acoustic = ProRackSettings()
        acoustic.presetId = "acoustic_clean"
        acoustic.eqBands[1].gainDb = 0.5; acoustic.eqBands[2].gainDb = -0.8; acoustic.eqBands[3].gainDb = 1.4; acoustic.eqBands[5].gainDb = 1.6
        acoustic.fetEnabled = false
        acoustic.optoThresholdDb = -18; acoustic.optoRatio = 2.0; acoustic.optoMakeupDb = 1.2
        acoustic.satDrive = 0.10; acoustic.exciterAir = 0.12
        acoustic.reverbType = 0; acoustic.reverbPreDelayMs = 15; acoustic.reverbDecaySec = 1.35; acoustic.reverbMix = 0.16

        return [
            PresetEntry(id: "studio_pop", name: "流行清亮", subtitle: "棚级标准 · 动态低中切 + 双压 + 板式", settings: pop),
            PresetEntry(id: "warm_ballad", name: "抒情暖声", subtitle: "电子管温暖 + 大厅堂闪避混响", settings: ballad),
            PresetEntry(id: "jpop_crystal", name: "日系通透", subtitle: "强空气感 + 精准去齿音 + 清晰高频", settings: jpop),
            PresetEntry(id: "western_thick", name: "欧美厚重", subtitle: "胸声质感 + 1176/LA-2A 双级重压", settings: western),
            PresetEntry(id: "rap_punch", name: "说唱贴耳", subtitle: "极快抓峰 + 紧凑房间 + 短回声", settings: rap),
            PresetEntry(id: "live_autotune", name: "实时电音", subtitle: "8ms 硬修音 + BPM 乒乓延迟", settings: autotune),
            PresetEntry(id: "broadcast_voice", name: "播音主持", subtitle: "AI 实时降噪 + 伴奏自动闪避", settings: broadcast),
            PresetEntry(id: "acoustic_clean", name: "弹唱清透", subtitle: "自然光电压缩 + 轻盈小房间", settings: acoustic)
        ]
    }()
}

/// Windows VST3 slot snapshot preserved cleanly inside cross-platform .ktpreset files.
struct Vst3SlotPresetConfig: Codable, Equatable, Sendable {
    var slot: Int
    var name: String
    var vendor: String?
    var path: String
    var cid: String
    var bypassed: Bool
    var stateBase64: String?
}

/// Cross-platform .ktpreset JSON schema shared identically between KTake macOS and Windows.
/// Remembers both the built-in Pro Vocal Rack chain AND third-party plugin inserts + full parameter states.
struct KTakeProPresetFile: Codable {
    var schemaVersion: Int = 1
    var name: String
    var createdAt: String
    var platform: String = "KTake-Desktop"
    var settings: ProRackSettings
    var auPlugins: [AUInsertSlotConfig]? = nil
    var vst3Plugins: [Vst3SlotPresetConfig]? = nil
}

/// Persistent user-saved Pro Mode preset shared across Live Stage monitoring and Take Review editing.
struct ProUserPreset: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var createdAt: String
    var settings: ProRackSettings
    var auPlugins: [AUInsertSlotConfig]? = nil
    var vst3Plugins: [Vst3SlotPresetConfig]? = nil

    var pluginSummary: String? {
        let auCount = auPlugins?.count ?? 0
        let vstCount = vst3Plugins?.count ?? 0
        if auCount > 0 && vstCount > 0 { return "含 \(auCount) AU + \(vstCount) VST3" }
        if auCount > 0 { return "含 \(auCount) 个 AU 插件" }
        if vstCount > 0 { return "含 \(vstCount) 个 VST3 插件" }
        return nil
    }
}

@MainActor
final class ProUserPresetStore: ObservableObject {
    static let shared = ProUserPresetStore()
    private let defaultsKey = "KTake.proUserPresets.v1"

    @Published private(set) var presets: [ProUserPreset] = []

    init() {
        reload()
    }

    func reload() {
        guard let data = QAEnvironment.defaults.data(forKey: defaultsKey),
              let list = try? JSONDecoder().decode([ProUserPreset].self, from: data) else {
            presets = []
            return
        }
        presets = list
    }

    @discardableResult
    func save(name: String, settings: ProRackSettings, auPlugins: [AUInsertSlotConfig]? = nil, vst3Plugins: [Vst3SlotPresetConfig]? = nil) -> ProUserPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "自定义预设 \(presets.count + 1)" : String(trimmed.prefix(48))
        let now = ISO8601DateFormatter().string(from: Date())
        let presetID = "user_\(UUID().uuidString.prefix(8))"
        var storedSettings = settings
        storedSettings.presetId = presetID
        let entry = ProUserPreset(
            id: presetID,
            name: finalName,
            createdAt: now,
            settings: storedSettings,
            auPlugins: auPlugins,
            vst3Plugins: vst3Plugins
        )
        presets.removeAll { $0.name == finalName }
        presets.insert(entry, at: 0)
        persist()
        return entry
    }

    func delete(id: String) {
        presets.removeAll { $0.id == id }
        persist()
    }

    func preset(forID id: String) -> ProUserPreset? {
        presets.first { $0.id == id }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(presets) {
            QAEnvironment.defaults.set(data, forKey: defaultsKey)
        }
    }
}

struct ProRackLiveTelemetry: Equatable {
    var inputPeakDb: Float = -90
    var inputRmsDb: Float = -90
    var outputPeakDb: Float = -90
    var outputRmsDb: Float = -90
    var momentaryLufs: Float = -70
    var gateGrDb: Float = 0
    var deEsserGrDb: Float = 0
    var fetGrDb: Float = 0
    var optoGrDb: Float = 0
    var limiterGrDb: Float = 0
    var backingDuckGrDb: Float = 0
    var detectedPitchMidi: Float = 0
    var targetPitchMidi: Float = 0
    var pitchCorrectionCents: Float = 0
    var pitchVoiced: Bool = false
    var hasCustomIr: Bool = false
    var spectrumDb: [Float] = Array(repeating: -90, count: 64)

    init() {}

    init(c: KTakeProRackTelemetryC) {
        inputPeakDb = c.inputPeakDb
        inputRmsDb = c.inputRmsDb
        outputPeakDb = c.outputPeakDb
        outputRmsDb = c.outputRmsDb
        momentaryLufs = c.momentaryLufs
        gateGrDb = c.gateGrDb
        deEsserGrDb = c.deEsserGrDb
        fetGrDb = c.fetGrDb
        optoGrDb = c.optoGrDb
        limiterGrDb = c.limiterGrDb
        backingDuckGrDb = c.backingDuckGrDb
        detectedPitchMidi = c.detectedPitchMidi
        targetPitchMidi = c.targetPitchMidi
        pitchCorrectionCents = c.pitchCorrectionCents
        pitchVoiced = c.pitchVoiced != 0
        hasCustomIr = c.hasCustomIr != 0
        var bins = [Float](repeating: -90, count: 64)
        withUnsafeBytes(of: c.spectrumDb) { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<min(64, floats.count) { bins[i] = floats[i] }
        }
        spectrumDb = bins
    }
}

// MARK: - 5-Second Smart Voice Matcher

enum ProVoiceAnalyzer {
    /// Generates a tailored ProRackSettings profile from collected 64-bin live spectrum snapshots & RMS samples.
    static func recommendSettings(from samples: [ProRackLiveTelemetry], base: ProRackSettings) -> (settings: ProRackSettings, summary: String) {
        let active = samples.filter { $0.inputRmsDb > -48 }
        guard !active.isEmpty else {
            return (base, "未检测到足够人声信号，已保留当前棚级参数。")
        }
        var avgBins = [Float](repeating: -90, count: 64)
        for i in 0..<64 {
            let sum = active.reduce(Float(0)) { $0 + $1.spectrumDb[i] }
            avgBins[i] = sum / Float(active.count)
        }
        // Approximate frequency regions across 64 log-spaced bins (30 Hz .. 18 kHz):
        // Low-mid mud (180..450 Hz): bins 18..27
        // Presence (2..4.5 kHz): bins 42..50
        // Sibilance (5.5..9.5 kHz): bins 51..58
        func bandMean(_ r: ClosedRange<Int>) -> Float {
            let s = r.reduce(Float(0)) { $0 + avgBins[$1] }
            return s / Float(r.count)
        }
        let lowMid = bandMean(18...27)
        let presence = bandMean(42...50)
        let sibilance = bandMean(51...58)
        let avgRms = active.reduce(Float(0)) { $0 + $1.inputRmsDb } / Float(active.count)
        let maxPeak = active.map(\.inputPeakDb).max() ?? -12
        let crest = max(4, min(24, maxPeak - avgRms))

        var out = base
        out.presetId = "smart_matched"
        var notes: [String] = []

        // Mud control
        let mudExcess = lowMid - presence
        if mudExcess > 6 {
            out.eqBands[1].gainDb = -2.2
            out.eqBands[2].gainDb = -2.5
            out.eqBands[2].dynamicEnabled = true
            notes.append("削减低中频闷糊")
        } else if mudExcess < -2 {
            out.eqBands[1].gainDb = 1.6
            out.eqBands[2].gainDb = -0.5
            notes.append("补充胸声厚度")
        }

        // Presence / air balance
        if presence < lowMid - 4 {
            out.eqBands[3].gainDb = 3.0
            out.eqBands[5].gainDb = 3.2
            out.exciterAir = 0.28
            notes.append("提升清亮空气感")
        } else {
            out.eqBands[3].gainDb = 1.4
            out.eqBands[5].gainDb = 1.8
        }

        // Sibilance adaptation
        if sibilance > presence - 3 {
            out.deEsserEnabled = true
            out.deEsserThresholdDb = -27
            out.deEsserRangeDb = 11
            notes.append("增强齿音控制")
        } else {
            out.deEsserThresholdDb = -22
            out.deEsserRangeDb = 7
        }

        // Dynamic range adaptation
        if crest > 15 {
            out.fetEnabled = true
            out.fetThresholdDb = max(-28, avgRms + 2)
            out.fetRatio = 5.0
            out.optoThresholdDb = max(-30, avgRms - 2)
            notes.append("强化双级稳压")
        } else {
            out.fetThresholdDb = max(-24, avgRms + 4)
            out.fetRatio = 3.2
            out.optoThresholdDb = max(-26, avgRms)
        }

        // Input level trim
        if avgRms < -26 {
            out.inputGainDb = min(12, (-18 - avgRms) * 0.6)
            notes.append(String(format: "增益补偿 +%.1f dB", out.inputGainDb))
        }

        let summary = notes.isEmpty ? "声线均衡，已微调至标准棚级状态。" : "智能匹配完成：" + notes.joined(separator: " · ")
        return (out, summary)
    }
}

// MARK: - Real-Time Safe Wrapper Around Shared C++ KTakeProRackHandle

final class ProVocalRackProcessor: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var handle: KTakeProRackHandle?
    private var sampleRate: Float
    private var lastLoadedIrPath: String?

    init(sampleRate: Double = 48_000) {
        let sr = Float(max(8_000, sampleRate))
        self.sampleRate = sr
        self.handle = ktake_pro_rack_create(sr)
    }

    deinit {
        if let h = handle {
            ktake_pro_rack_destroy(h)
        }
    }

    func update(settings: ProRackSettings, masterEnabled: Bool, synchronousIR: Bool = false) {
        var c = settings.toC(masterEnabled: masterEnabled)
        let irPath = settings.customIrPath
        lock.withLock {
            if let h = handle {
                ktake_pro_rack_set_config(h, &c)
            }
        }
        if irPath != lastLoadedIrPath {
            lastLoadedIrPath = irPath
            if let path = irPath, !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                if synchronousIR {
                    loadCustomIRSync(url: url)
                } else {
                    loadCustomIR(url: url)
                }
            } else {
                clearCustomIR()
            }
        }
    }

    func loadCustomIRSync(url: URL) {
        guard let file = try? AVAudioFile(forReading: url) else { return }
        let fmt = file.processingFormat
        let maxFrames = AVAudioFrameCount(min(Double(file.length), fmt.sampleRate * 3.0))
        guard maxFrames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxFrames) else { return }
        do {
            try file.read(into: buf, frameCount: maxFrames)
        } catch { return }
        guard let chData = buf.floatChannelData else { return }
        let left = chData[0]
        let right = fmt.channelCount >= 2 ? chData[1] : chData[0]
        let frames = Int32(buf.frameLength)
        let rate = Float(fmt.sampleRate)
        lock.withLock {
            if let h = handle {
                ktake_pro_rack_load_ir(h, left, right, frames, rate)
            }
        }
    }

    func loadCustomIR(url: URL) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.loadCustomIRSync(url: url)
        }
    }

    func clearCustomIR() {
        lock.withLock {
            if let h = handle { ktake_pro_rack_clear_ir(h) }
        }
    }

    func reset() {
        lock.withLock {
            if let h = handle { ktake_pro_rack_reset(h) }
        }
    }

    /// Real-time audio thread processing on an AudioBufferList (mono or stereo non-interleaved Float32).
    func processInPlace(ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0, let h = handle else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard !buffers.isEmpty else { return }
        if buffers.count >= 2, let rawL = buffers[0].mData, let rawR = buffers[1].mData {
            let ptrL = rawL.assumingMemoryBound(to: Float.self)
            let ptrR = rawR.assumingMemoryBound(to: Float.self)
            let n = min(frameCount, min(Int(buffers[0].mDataByteSize), Int(buffers[1].mDataByteSize)) / MemoryLayout<Float>.size)
            if n > 0 {
                ktake_pro_rack_process_planar(h, ptrL, ptrR, ptrL, ptrR, Int32(n))
            }
        } else if let raw = buffers[0].mData {
            let ptr = raw.assumingMemoryBound(to: Float.self)
            let n = min(frameCount, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            if n > 0 {
                ktake_pro_rack_process_planar(h, ptr, nil, ptr, nil, Int32(n))
            }
        }
    }

    /// Real-time or offline stereo planar Float32 in-place processing (no allocations).
    func processBlockStereo(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0, let h = handle else { return }
        ktake_pro_rack_process_planar(h, left, right, left, right, Int32(frames))
    }

    func telemetry() -> ProRackLiveTelemetry {
        guard let h = handle else { return ProRackLiveTelemetry() }
        var c = KTakeProRackTelemetryC()
        ktake_pro_rack_get_telemetry(h, &c)
        return ProRackLiveTelemetry(c: c)
    }

    func backingDuckGain() -> Float {
        guard let h = handle else { return 1.0 }
        return ktake_pro_rack_backing_duck_gain(h)
    }

    /// Offline stereo render using the exact same C++ Pro DSP Rack (for Take Review & Share Export parity).
    static func processOfflineStereo(mono: [Float], sampleRate: Double, settings: ProRackSettings) -> (left: [Float], right: [Float]) {
        guard !mono.isEmpty else { return ([], []) }
        let h = ktake_pro_rack_create(Float(max(8_000, sampleRate)))
        defer { ktake_pro_rack_destroy(h) }
        var c = settings.toC(masterEnabled: true)
        ktake_pro_rack_set_config(h, &c)
        if let path = settings.customIrPath, !path.isEmpty,
           let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) {
            let fmt = file.processingFormat
            let maxFrames = AVAudioFrameCount(min(Double(file.length), fmt.sampleRate * 3.0))
            if maxFrames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxFrames),
               (try? file.read(into: buf, frameCount: maxFrames)) != nil,
               let ch = buf.floatChannelData {
                ktake_pro_rack_load_ir(h, ch[0], fmt.channelCount >= 2 ? ch[1] : ch[0], Int32(buf.frameLength), Float(fmt.sampleRate))
            }
        }
        var outL = [Float](repeating: 0, count: mono.count)
        var outR = [Float](repeating: 0, count: mono.count)
        let chunk = 1024
        var idx = 0
        mono.withUnsafeBufferPointer { inPtr in
            outL.withUnsafeMutableBufferPointer { lPtr in
                outR.withUnsafeMutableBufferPointer { rPtr in
                    while idx < mono.count {
                        let n = min(chunk, mono.count - idx)
                        ktake_pro_rack_process_planar(
                            h,
                            inPtr.baseAddress! + idx,
                            inPtr.baseAddress! + idx,
                            lPtr.baseAddress! + idx,
                            rPtr.baseAddress! + idx,
                            Int32(n)
                        )
                        idx += n
                    }
                }
            }
        }
        return (outL, outR)
    }
}
