import AppKit
import AVFoundation
import SwiftUI

struct PlayAlongControls<StandardStage: View>: View {
    @ObservedObject var model: SessionModel
    let standardStage: StandardStage
    let searchLyrics: () -> Void
    @State private var loaded: (selection: Selection, chart: PlayAlongChart)?
    @State private var chartError: String?
    @State private var analyzingChart = false
    @State private var instrument = PlayAlongInstrument.piano
    @State private var sound = PlayAlongSound()
    @State private var soundError: String?
    @State private var keyIsDown = false
    @State private var heldChord: PlayAlongChart.Chord?
    @State private var holdStartedAt: Double?
    @State private var lastHoldDuration: Double?
    @State private var chordGate: Task<Void, Never>?
    @State private var queuedGuitarStart: Task<Void, Never>?

    private struct Selection: Equatable {
        let songID: String?
        let audio: URL?
        let lyrics: URL?
    }

    private struct SoundSettings: Equatable {
        let instrument: PlayAlongInstrument
        let outputID: UInt32
    }

    private var selection: Selection {
        Selection(songID: model.selectedSongID, audio: model.accompanimentURL, lyrics: model.lyricsURL)
    }

    private var chart: PlayAlongChart? {
        guard let loaded, loaded.selection == selection else { return nil }
        return loaded.chart
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.isLiveCapturingStage, let chart, model.isPlayAlongActive {
                performance(chart)
            } else {
                standardStage
                if !model.isLiveCapturingStage, chart != nil {
                    HStack(spacing: 10) {
                        Button(L("一键弹唱"), systemImage: "pianokeys") {
                            if chart?.guitarPhrases != nil { instrument = .guitar }
                            model.setPlayAlongActive(true)
                        }
                            .buttonStyle(.borderedProminent)
                            .tint(StudioTheme.accent)
                            .foregroundStyle(StudioTheme.canvas)
                            .disabled(!model.mediaReady || model.busy || model.loadingMedia)
                        Text(L("用空格弹奏吉他或钢琴")).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .font(.system(size: 12, weight: .medium)).controlSize(.small)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(StudioTheme.inspector)
                    .overlay(alignment: .top) { StudioTheme.separator.frame(height: 1) }
                } else if analyzingChart {
                    Text(L("正在自动生成弹唱谱…")).font(.system(size: 11)).foregroundStyle(.secondary).padding(8)
                } else if let chartError {
                    Text(chartError).font(.system(size: 11)).foregroundStyle(StudioTheme.amber).padding(8)
                }
            }
        }
        .task(id: selection) {
            let selected = selection
            model.setPlayAlongActive(false)
            loaded = nil
            chartError = nil
            analyzingChart = false
            guard let audio = selected.audio else { return }
            let existing = selected.songID.flatMap(model.playAlongChartURL(for:))
            let analysis = PlayAlongAnalysis.configured()
            let cache = model.playAlongAnalysisCache
            analyzingChart = existing == nil && analysis != nil && cache != nil
            let work = Task.detached(priority: .utility) { () throws -> PlayAlongChart? in
                if let existing {
                    return try PlayAlongChart.load(from: existing, matching: audio)
                }
                guard let analysis, let cache else { return nil }
                return try analysis.chart(for: audio, lyrics: selected.lyrics, cache: cache)
            }
            defer { if !Task.isCancelled, selection == selected { analyzingChart = false } }
            do {
                let chart = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
                if let chart, !Task.isCancelled, selection == selected { loaded = (selected, chart) }
            } catch where !Task.isCancelled && selection == selected {
                chartError = "无法载入弹唱谱。\(error.localizedDescription)"
            } catch { }
        }
        .onChange(of: model.isLiveCapturingStage) { _, capturing in
            if capturing && model.isPlayAlongActive {
                releaseKey()
                sound.stop()
                model.setPlayAlongActive(false)
            }
        }
        .onChange(of: model.punchRange) { _, range in
            if range != nil && model.isPlayAlongActive {
                releaseKey()
                sound.stop()
                model.setPlayAlongActive(false)
            }
        }
        .onDisappear { model.setPlayAlongActive(false) }
    }

    private func performance(_ chart: PlayAlongChart) -> some View {
        let guitarPhrases = instrument == .guitar ? chart.guitarPhrases : nil
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(L("退出弹唱"), systemImage: "chevron.left") {
                    releaseKey()
                    model.setPlayAlongActive(false)
                }
                Picker(L("乐器"), selection: $instrument) {
                    ForEach(PlayAlongInstrument.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer(minLength: 4)
                Button(L("从示范段播放"), systemImage: "play.fill") {
                    model.seek(to: max(0, (guitarPhrases?.previewStart ?? chart.previewStart) - 2.4))
                    if !model.isPlaying { model.togglePlayback() }
                }.disabled(!model.mediaReady || model.busy || model.loadingMedia)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .font(.system(size: 12, weight: .medium)).controlSize(.small)

            ClockedPlayAlongLane(
                clockStore: model.clockStore,
                chart: chart,
                player: model.player,
                playing: model.isPlaying,
                semitones: model.semitones,
                keyIsDown: keyIsDown,
                heldChord: heldChord,
                lastHoldDuration: lastHoldDuration,
                guitarPhrases: guitarPhrases,
                error: soundError
            )
                .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 10)

            StageLyricDisplay(model: model, compact: true, focusStage: false, upperFocus: true,
                              searchLyrics: searchLyrics)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.canvas)
        .overlay(alignment: .topLeading) {
            PlayAlongSpaceKey(press: { pressKey(chart) }, release: {
                if guitarPhrases != nil { keyIsDown = false }
                else { finishKeyPress() }
            })
                .frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
        }
        .task(id: SoundSettings(instrument: instrument, outputID: model.outputID)) {
            releaseKey()
            prepareSound()
        }
        .onChange(of: model.isPlaying) { _, _ in releaseKey() }
        .onChange(of: model.mediaReady) { _, ready in if !ready { releaseKey() } }
        .onReceive(model.didSeekPlayback) { releaseKey() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in releaseKey() }
        .onDisappear {
            releaseKey()
            sound.stop()
        }
    }

    private func prepareSound() {
        do {
            try sound.prepare(instrument: instrument, output: model.outputDevice)
            soundError = nil
        } catch {
            soundError = "暂时无法播放乐器音色。请检查输出设备。"
        }
    }

    private func pressKey(_ chart: PlayAlongChart) {
        guard model.mediaReady, !model.loadingMedia, model.isPlaying, model.player.rate > 0,
              model.isPlayAlongActive, loaded?.selection == selection, !keyIsDown else { return }
        keyIsDown = true
        lastHoldDuration = nil
        let time = model.player.currentTime().seconds
        guard time.isFinite, let chord = chart.playableChord(at: time, earlyWindow: PlayAlongLane.earlyWindow),
              let pitch = chord.pitchClass(transposing: model.semitones) else { return }
        let bass = chord.bassClass(transposing: model.semitones)
        if instrument == .guitar, chart.guitarPhrases != nil {
            guard chord != heldChord, let phrase = chart.guitarPhrase(for: chord, pressedAt: time) else { return }
            prepareSound()
            guard soundError == nil else { return }
            heldChord = chord
            let notes = chord.guitar?.notes.map { UInt8(clamping: Int($0) + model.semitones) } ?? (phrase.sweeps
                ? instrument.notes(root: pitch, quality: chord.harmony, bass: bass)
                : PlayAlongInstrument.guitarPickingNotes(root: pitch, quality: chord.harmony, bass: bass))
            queuedGuitarStart?.cancel()
            queuedGuitarStart = Task {
                guard await waitForPlayhead(phrase.start), model.livePlaybackPosition() < phrase.end else { return }
                // An early tap for the next chord must let this one play to its boundary.
                chordGate?.cancel()
                sound.startGuitarPhrase()
                chordGate = Task {
                    for attack in phrase.strokes {
                        guard await waitForPlayhead(attack.time), model.livePlaybackPosition() < phrase.end else { break }
                        sound.playGuitarStroke(attack.stroke, notes: notes, velocity: attack.velocity)
                    }
                    if await waitForPlayhead(phrase.end) { sound.releaseChord(finishStrum: false) }
                }
            }
            return
        }
        prepareSound()
        guard soundError == nil else { return }
        heldChord = chord
        holdStartedAt = time
        chordGate = Task {
            guard await waitForPlayhead(chord.start), model.livePlaybackPosition() < chord.end else { return }
            sound.startChord(root: pitch, quality: chord.harmony, bass: bass)
            if await waitForPlayhead(chord.end) { sound.releaseChord() }
        }
    }

    private func waitForPlayhead(_ target: Double) async -> Bool {
        while !Task.isCancelled, model.isPlayAlongActive, model.isPlaying, model.mediaReady {
            let remaining = target - model.livePlaybackPosition()
            if remaining <= 0.001 { return true }
            // Recheck the actual media clock so buffering cannot advance the chord.
            do { try await Task.sleep(for: .seconds(min(remaining, 0.12))) }
            catch { return false }
        }
        return false
    }

    private func finishKeyPress() {
        let started = holdStartedAt
        let released = model.player.currentTime().seconds
        releaseKey(letRing: true)
        if let started, released.isFinite, released >= started { lastHoldDuration = released - started }
    }

    private func releaseKey(letRing: Bool = false) {
        queuedGuitarStart?.cancel()
        queuedGuitarStart = nil
        chordGate?.cancel()
        chordGate = nil
        keyIsDown = false
        heldChord = nil
        holdStartedAt = nil
        lastHoldDuration = nil
        if letRing { sound.releaseChord() }
        else { sound.silence() }
    }
}

private struct PlayAlongSpaceKey: NSViewRepresentable {
    let press: () -> Void
    let release: () -> Void

    func makeNSView(context: Context) -> Listener {
        let view = Listener()
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak view] event in
            guard let view, event.keyCode == 49 || event.charactersIgnoringModifiers == " " else { return event }
            if event.type == .keyUp, view.captured {
                view.captured = false
                view.release?()
                return nil
            }
            guard event.type == .keyDown, let window = view.window, window.isKeyWindow,
                  event.window == nil || event.window === window,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            if !event.isARepeat {
                view.captured = true
                view.press?()
            }
            return nil
        }
        return view
    }

    func updateNSView(_ view: Listener, context: Context) {
        view.press = press
        view.release = release
    }

    static func dismantleNSView(_ view: Listener, coordinator: Void) {
        if let monitor = view.monitor {
            NSEvent.removeMonitor(monitor)
            view.monitor = nil
        }
    }

    final class Listener: NSView {
        var monitor: Any?
        var captured = false
        var press: (() -> Void)?
        var release: (() -> Void)?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// Isolated bridge observing `PlaybackClockStore` so 10 Hz playhead ticks only re-render `PlayAlongLane`.
private struct ClockedPlayAlongLane: View {
    @ObservedObject var clockStore: PlaybackClockStore
    let chart: PlayAlongChart
    let player: AVPlayer
    let playing: Bool
    let semitones: Int
    let keyIsDown: Bool
    let heldChord: PlayAlongChart.Chord?
    let lastHoldDuration: Double?
    let guitarPhrases: PlayAlongChart.GuitarPhrases?
    let error: String?

    var body: some View {
        PlayAlongLane(
            chart: chart,
            player: player,
            position: clockStore.position,
            playing: playing,
            semitones: semitones,
            keyIsDown: keyIsDown,
            heldChord: heldChord,
            lastHoldDuration: lastHoldDuration,
            guitarPhrases: guitarPhrases,
            error: error
        )
    }
}
