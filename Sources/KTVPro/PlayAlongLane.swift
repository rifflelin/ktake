import AVFoundation
import SwiftUI

struct PlayAlongLane: View {
    static let earlyWindow = 0.15
    let chart: PlayAlongChart
    let player: AVPlayer
    let position: Double
    let playing: Bool
    let semitones: Int
    let keyIsDown: Bool
    let heldChord: PlayAlongChart.Chord?
    let lastHoldDuration: Double?
    let guitarPhrases: PlayAlongChart.GuitarPhrases?
    let error: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let lookAhead = 5.0

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1.0 / 20 : 1.0 / 60, paused: !playing)) { _ in
            let clock = player.currentTime().seconds
            let time = playing && clock.isFinite ? clock : position
            let cue = guidance(at: time)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Text(cue.title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(cue.highlight ? StudioTheme.accent : StudioTheme.lyricGlow)
                    Spacer(minLength: 6)
                    if let detail = cue.detail {
                        Text(detail)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    if playing, let lastHoldDuration {
                        Text("上次按住 \(lastHoldDuration, specifier: "%.1f") 秒")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(height: 24)
                .accessibilityElement(children: .combine)

                Canvas { context, size in
                    drawTrack(in: context, size: size, time: time, highlight: cue.highlight)
                }
                .frame(height: 120)
                .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(StudioTheme.separator) }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)

                if let error {
                    Text(error).foregroundStyle(StudioTheme.amber)
                } else {
                    Label(guitarPhrases != nil ? "和弦块到线时点按一次空格，节奏会弹到换和弦或句尾。"
                                               : "音符头到线时按下空格，尾巴到线时松开。", systemImage: "space")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11))
        }
    }

    private func guidance(at time: Double) -> (title: String, detail: String?, highlight: Bool) {
        if !playing { return ("跟着音符弹", nil, false) }
        if let guitarPhrases {
            if let cue = chart.playableChord(at: time, earlyWindow: Self.earlyWindow), cue != heldChord,
               time - cue.start <= 0.26, time < chart.guitarPhraseEnd(for: cue) {
                return ("点按空格", cue.name(transposing: semitones), true)
            }
            if let heldChord, time < chart.guitarPhraseEnd(for: heldChord) {
                let style = guitarPhrases.sweeps(at: heldChord.start) ? "扫弦" : "分解"
                let title = time < heldChord.start ? "准备弹奏" : "正在弹奏"
                return (title, heldChord.name(transposing: semitones) + " · " + style, true)
            }
            return ("看下一个和弦", nil, false)
        }
        if let heldChord {
            let name = heldChord.name(transposing: semitones)
            let remaining = heldChord.end - max(time, heldChord.start)
            if remaining <= 0.12 { return ("松开空格", name, true) }
            return ("按住空格", String(format: "%@ · %.1f 秒", name, remaining), true)
        }
        if keyIsDown { return ("松开空格，准备再按", nil, true) }
        let (current, next) = chart.cues(at: time)
        if let next, next.root != nil, next.start - time <= Self.earlyWindow {
            return ("按下空格", next.name(transposing: semitones), true)
        }
        if let current, current.root != nil, time - current.start <= 0.26 {
            return ("按下空格", current.name(transposing: semitones), true)
        }
        return ("看下一颗音符", nil, false)
    }

    private func drawTrack(in context: GraphicsContext, size: CGSize, time: Double, highlight: Bool) {
        let judge = min(102, size.width * 0.22)
        let pixelsPerSecond = (size.width - judge) / lookAhead
        guard pixelsPerSecond > 0 else { return }
        let start = time - judge / pixelsPerSecond
        let end = time + lookAhead
        let center = size.height * 0.54
        let rail = CGRect(x: 0, y: center - 25, width: size.width, height: 50)
        func x(_ seconds: Double) -> CGFloat { judge + (seconds - time) * pixelsPerSecond }

        context.fill(Path(rail), with: .color(StudioTheme.inset))
        for beat in chart.beats where (start...end).contains(beat) {
            let x = x(beat)
            context.fill(Path(CGRect(x: x, y: 33, width: 1, height: 66)), with: .color(.white.opacity(0.10)))
        }
        for beat in chart.downbeats where (start...end).contains(beat) {
            let x = x(beat)
            context.fill(Path(CGRect(x: x, y: 25, width: 1, height: 82)), with: .color(StudioTheme.accent.opacity(0.23)))
        }

        for chord in chart.visibleChords(from: start, through: end) {
            let head = x(chord.start)
            let tail = x(chord.end)
            let selected = chord == heldChord
            let rect = CGRect(x: head, y: center - 19, width: max(1, tail - head - 1), height: 38)
            let shape = Path(roundedRect: rect, cornerRadius: 6)
            context.fill(shape, with: .color(StudioTheme.accent.opacity(selected ? 1 : 0.34)))
            context.stroke(shape, with: .color(StudioTheme.accent.opacity(selected ? 1 : 0.56)), lineWidth: 1)
            let headStripe = CGRect(x: head + 2, y: center - 14, width: min(3, rect.width * 0.22), height: 28)
            context.fill(Path(roundedRect: headStripe, cornerRadius: 1.5),
                         with: .color(selected ? StudioTheme.canvas.opacity(0.52) : StudioTheme.accent))
            let labelStart = max(head, 0)
            let name = chord.name(transposing: semitones)
            let foreground = selected ? StudioTheme.canvas : StudioTheme.lyricGlow
            let label = context.resolve(Text(name)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(foreground))
            if tail - labelStart >= label.measure(in: CGSize(width: 300, height: 38)).width + 16 {
                context.draw(label, at: CGPoint(x: labelStart + 10, y: center), anchor: .leading)
            }
        }

        context.fill(Path(CGRect(x: 0, y: 17, width: judge, height: size.height - 24)),
                     with: .color(StudioTheme.canvas.opacity(0.58)))
        let line = CGRect(x: judge - 1, y: 26, width: 2, height: 78)
        context.fill(Path(line), with: .color(StudioTheme.accent.opacity(highlight ? 1 : 0.72)))
        if highlight {
            let glow = CGRect(x: judge - 4, y: 26, width: 8, height: 78)
            context.fill(Path(glow), with: .color(StudioTheme.accent.opacity(0.20)))
        }
        context.draw(Text(L("判定线")).font(.system(size: 10, weight: .semibold)).foregroundStyle(StudioTheme.accent),
                     at: CGPoint(x: judge, y: 16))
    }
}
