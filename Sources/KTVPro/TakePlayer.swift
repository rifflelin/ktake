import AVFoundation

/// Playback uses the chosen output without opening a microphone.
@MainActor
final class TakePlayer: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var reverbEngine: AVAudioEngine?
    private var reverbFile: AVAudioFile?
    private var configurationObserver: NSObjectProtocol?
    private var playbackID: UUID?
    private var completion: ((Error?) -> Void)?

    func play(url: URL, outputUID: String?, completion: @escaping (Error?) -> Void) throws {
        stop()
        let player = try AVAudioPlayer(contentsOf: url)
        player.currentDevice = outputUID
        player.delegate = self
        player.volume = 0.85
        guard player.prepareToPlay(), player.play() else { throw AppFailure(message: "无法回放此录音，请确认输出设备可用。") }
        self.player = player
        self.completion = completion
    }

    func play(url: URL, output: AudioDevice, effects settings: VocalSettings, reverbOnly: Bool = false,
              completion: @escaping (Error?) -> Void) throws {
        stop()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard file.length > 0 else {
            throw AppFailure(message: "录音文件没有可播放的音频。")
        }
        // Compute safe automatic pre-gain for quiet dry takes (matching LiveTakeReviewPlayer)
        var preGain: Float = 1.0
        if let probePCM = try? LiveTakeReviewPlayer.decodeStereo48k(url: url), probePCM.frameCount > 0 {
            let mono = (0..<probePCM.frameCount).map { (probePCM.left[$0] + probePCM.right[$0]) * 0.5 }
            preGain = LiveTakeReviewPlayer.computeSafeVocalPreGain(mono)
        }
        if !settings.enabled && preGain <= 1.05 {
            try play(url: url, outputUID: output.uid, completion: completion)
            return
        }
        let engine = AVAudioEngine()
        try AudioEngine.selectDevice(output, node: engine.outputNode)
        let source = AVAudioPlayerNode()
        let effects: VocalEffects?
        if !settings.enabled {
            try Self.checkFormat(format)
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            effects = nil
        } else if reverbOnly {
            try Self.connectReverb(in: engine, source: source, format: format, amount: settings.reverb)
            effects = nil
        } else {
            try Self.checkFormat(format)
            engine.attach(source)
            let chain = VocalEffects()
            chain.update(settings)
            chain.connect(in: engine, from: source, to: engine.mainMixerNode, format: format)
            effects = chain
        }
        engine.mainMixerNode.outputVolume = min(4.0, 0.85 * (settings.enabled ? settings.gain : 1.0) * preGain)

        // Continue rendering briefly after the file ends so the reverb can decay.
        let tuning = (!settings.enabled || reverbOnly) ? VocalTuning() : settings.tuning
        let reverbTail = (settings.enabled && settings.reverb > 0) ? tuning.room.tailDuration : 0
        let echoTail = (settings.enabled && tuning.echo > 0) ? 4 * Double(tuning.echoTimeMS) / 1000 : 0
        let tailFrames = AVAudioFrameCount(max(1, format.sampleRate * max(0.02, reverbTail + echoTail)))
        guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: tailFrames) else {
            throw AppFailure(message: "录音文件没有可播放的音频。")
        }
        tail.frameLength = tailFrames
        for buffer in UnsafeMutableAudioBufferListPointer(tail.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        let id = UUID()
        source.scheduleFile(file, at: nil)
        source.scheduleBuffer(tail, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.finishReverb(id: id, error: nil) }
        }
        engine.prepare()
        try engine.start()
        effects?.applyReverbAfterStart()
        playbackID = id
        reverbEngine = engine
        reverbFile = file
        self.completion = completion
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                       object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.finishReverb(id: id, error: AppFailure(message: "输出设备发生变化，回听已停止。"))
            }
        }
        source.play()
    }

    static func connectReverb(in engine: AVAudioEngine, source: AVAudioPlayerNode,
                              format: AVAudioFormat, amount: Float) throws {
        try checkFormat(format)
        let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2)!
        let effect = AVAudioUnitReverb()
        effect.loadFactoryPreset(.plate)
        effect.wetDryMix = amount
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: stereo)
    }

    private static func checkFormat(_ format: AVAudioFormat) throws {
        guard (1...2).contains(format.channelCount), format.sampleRate.isFinite, format.sampleRate > 0,
              AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) != nil else {
            throw AppFailure(message: "此录音的音频格式无法使用人声效果。")
        }
    }

    private func finishReverb(id: UUID, error: Error?) {
        guard playbackID == id else { return }
        let onFinish = completion
        stop()
        onFinish?(error)
    }

    func stop() {
        playbackID = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        reverbEngine?.stop()
        reverbEngine = nil
        reverbFile = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        completion = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.completion?(flag ? nil : AppFailure(message: "录音回放提前结束。"))
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.completion?(error ?? AppFailure(message: "录音文件无法解码。"))
        }
    }
}
