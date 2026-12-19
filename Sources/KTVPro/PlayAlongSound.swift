import AVFoundation

enum PlayAlongInstrument: String, CaseIterable {
    case piano = "钢琴"
    case guitar = "吉他"

    var program: UInt8 { self == .piano ? 0 : 24 }
    var releaseSeconds: Double { self == .piano ? 0.22 : 0.14 }

    func notes(root: Int, quality: PlayAlongChart.Quality, bass: Int? = nil) -> [UInt8] {
        let bass = bass ?? root
        switch self {
        case .piano:
            return ([48 + bass] + quality.intervals.map { 60 + root + $0 }).map(UInt8.init)
        case .guitar:
            let low = 40 + (bass + 8) % 12
            let chordRoot = low + (root - bass + 12) % 12 + 12
            return ([low] + quality.intervals.map { chordRoot + $0 }).map(UInt8.init)
        }
    }

    static func guitarPickingNotes(root: Int, quality: PlayAlongChart.Quality, bass: Int?) -> [UInt8] {
        let low = 40 + ((bass ?? root) + 8) % 12
        let intervals = quality.intervals
        let color = intervals.count > 3 ? intervals[3] : intervals[2]
        // Keep the upper voices around the middle strings even when the bass is inverted.
        let upper = [0, intervals[1], color].map { 52 + (root + $0 + 8) % 12 }.sorted()
        return ([low] + upper).map(UInt8.init)
    }
}

@MainActor
final class PlayAlongSound {
    @MainActor
    private final class Voice {
        let sampler = AVAudioUnitSampler()
        let mixer = AVAudioMixerNode()
        var notes: [UInt8] = []
        var strum: Task<Void, Never>?
        var decay: Task<Void, Never>?

        func pluck(_ note: UInt8, velocity: UInt8) {
            if notes.contains(note) {
                sampler.stopNote(note, onChannel: 0)
            } else {
                notes.append(note)
            }
            sampler.startNote(note, withVelocity: velocity, onChannel: 0)
        }

        func stopStrum() {
            strum?.cancel()
            strum = nil
        }

        func reset() {
            stopStrum()
            decay?.cancel()
            decay = nil
            mixer.outputVolume = 0
            for note in notes { sampler.stopNote(note, onChannel: 0) }
            notes.removeAll()
        }
    }

    private var engine: AVAudioEngine?
    private var voices: [Voice] = []
    private var activeVoice: Voice?
    private var nextVoice = 0
    private var deviceID: UInt32?
    private var instrument: PlayAlongInstrument?

    func prepare(instrument: PlayAlongInstrument, output: AudioDevice?) throws {
        if engine?.isRunning == true, self.instrument == instrument, deviceID == output?.id { return }
        stop()
        var component = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
                                                  componentSubType: kAudioUnitSubType_Sampler,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)
        guard AudioComponentFindNext(nil, &component) != nil else {
            throw AppFailure(message: "找不到系统采样器。")
        }
        let engine = AVAudioEngine()
        if let output { try AudioEngine.selectDevice(output, node: engine.outputNode) }
        let bank = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
        // The next chord has its own mixer, so it can attack while the previous one decays.
        let voices = [Voice(), Voice()]
        for voice in voices {
            engine.attach(voice.sampler)
            engine.attach(voice.mixer)
            engine.connect(voice.sampler, to: voice.mixer, format: nil)
            engine.connect(voice.mixer, to: engine.mainMixerNode, format: nil)
            voice.mixer.outputVolume = 0
            try voice.sampler.loadSoundBankInstrument(at: bank, program: instrument.program,
                                                      bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
                                                      bankLSB: UInt8(kAUSampler_DefaultBankLSB))
        }
        engine.mainMixerNode.outputVolume = 0.65
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.voices = voices
        self.deviceID = output?.id
        self.instrument = instrument
    }

    func startChord(root: Int, quality: PlayAlongChart.Quality, bass: Int?) {
        guard let instrument, let voice = beginVoice() else { return }
        let notes = instrument.notes(root: root, quality: quality, bass: bass)
        if instrument == .piano {
            for (index, note) in notes.enumerated() {
                let strength = UInt8(index == 0 ? 85 : 80 - min(index * 2, 6))
                voice.sampler.startNote(note, withVelocity: strength, onChannel: 0)
            }
            voice.notes = notes
            return
        }
        sweep(notes, on: voice, accent: 87, velocity: 80, spacing: 15)
    }

    func startGuitarPhrase() {
        guard instrument == .guitar else { return }
        _ = beginVoice(finishStrum: false)
    }

    func playGuitarStroke(_ stroke: PlayAlongChart.GuitarPhrases.Stroke, notes: [UInt8], velocity: UInt8? = nil) {
        guard instrument == .guitar, let voice = activeVoice, notes.count >= 4 else { return }
        switch stroke {
        case .bass:
            voice.pluck(notes[0], velocity: velocity ?? 75)
        case .middle:
            voice.pluck(notes[1], velocity: velocity ?? 65)
        case .treble:
            voice.pluck(notes[3], velocity: velocity ?? 69)
        case .inner:
            voice.pluck(notes[2], velocity: velocity ?? 61)
        case .pinch:
            let accent = velocity ?? 65
            voice.pluck(notes[1], velocity: max(1, accent - min(5, accent)))
            voice.pluck(notes[3], velocity: accent)
        case .down:
            let accent = velocity ?? 91
            sweep(notes, on: voice, accent: accent, velocity: max(1, accent - min(7, accent)), spacing: 12)
        case .up:
            let accent = velocity ?? 76
            sweep(Array(notes.suffix(3).reversed()), on: voice, accent: accent,
                  velocity: max(1, accent - min(6, accent)), spacing: 9)
        }
    }

    private func beginVoice(finishStrum: Bool = true) -> Voice? {
        guard !voices.isEmpty else { return nil }
        releaseChord(finishStrum: finishStrum)
        let voice = voices[nextVoice]
        nextVoice = (nextVoice + 1) % voices.count
        voice.reset()
        voice.mixer.outputVolume = 1
        activeVoice = voice
        return voice
    }

    private func sweep(_ notes: [UInt8], on voice: Voice, accent: UInt8, velocity: UInt8, spacing: Int) {
        guard let first = notes.first else { return }
        voice.stopStrum()
        voice.pluck(first, velocity: accent)
        voice.strum = Task { [weak voice] in
            for note in notes.dropFirst() {
                do { try await Task.sleep(for: .milliseconds(spacing)) } catch { return }
                guard let voice, !Task.isCancelled else { return }
                voice.pluck(note, velocity: velocity)
            }
        }
    }

    func releaseChord(finishStrum: Bool = true) {
        guard let voice = activeVoice, let instrument else { return }
        activeVoice = nil
        if !finishStrum { voice.stopStrum() }
        let start = ProcessInfo.processInfo.systemUptime
        let duration = instrument.releaseSeconds
        voice.decay = Task<Void, Never> { @MainActor [weak voice] in
            while true {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                guard let voice, !Task.isCancelled else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let progress = min(1.0, elapsed / duration)
                let curve = progress * progress * (3.0 - 2.0 * progress)
                voice.mixer.outputVolume = Float(1.0 - curve)
                if progress >= 1 {
                    voice.decay = nil
                    voice.reset()
                    return
                }
            }
        }
    }

    func silence() {
        activeVoice = nil
        for voice in voices { voice.reset() }
    }

    func stop() {
        silence()
        engine?.stop()
        engine = nil
        voices.removeAll()
        nextVoice = 0
        deviceID = nil
        instrument = nil
    }
}
