import CryptoKit
import Foundation

struct PlayAlongChart: Decodable {
    enum Quality: String, Decodable {
        case major = "maj", minor = "min", dominant7 = "7", major7 = "maj7", minor7 = "min7"
        case suspended4 = "sus4", suspended7 = "sus4(b7)", halfDiminished7 = "hdim7"
        case dominant9 = "9", major9 = "maj9"

        var suffix: String {
            switch self {
            case .major: ""
            case .minor: "m"
            case .minor7: "m7"
            case .suspended7: "7sus4"
            case .halfDiminished7: "m7♭5"
            default: rawValue
            }
        }

        var intervals: [Int] {
            switch self {
            case .major: [0, 4, 7]
            case .minor: [0, 3, 7]
            case .dominant7: [0, 4, 7, 10]
            case .major7: [0, 4, 7, 11]
            case .minor7: [0, 3, 7, 10]
            case .suspended4: [0, 5, 7]
            case .suspended7: [0, 5, 7, 10]
            case .halfDiminished7: [0, 3, 6, 10]
            case .dominant9: [0, 4, 7, 10, 14]
            case .major9: [0, 4, 7, 11, 14]
            }
        }
    }

    struct Chord: Decodable, Equatable {
        let start: Double
        let end: Double
        let root: Int?
        let minor: Bool
        let quality: Quality?
        let bass: Int?
        let guitar: GuitarPhrases.Performance?

        var harmony: Quality { quality ?? (minor ? .minor : .major) }

        func pitchClass(transposing semitones: Int) -> Int? {
            root.map { Self.transpose($0, by: semitones) }
        }

        func bassClass(transposing semitones: Int) -> Int? {
            bass.map { Self.transpose($0, by: semitones) }
        }

        func name(transposing semitones: Int) -> String {
            guard let pitch = pitchClass(transposing: semitones) else { return "休止" }
            let names = ["C", "D♭", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
            let inversion = bassClass(transposing: semitones).flatMap { $0 == pitch ? nil : "/" + names[$0] }
            return names[pitch] + harmony.suffix + (inversion ?? "")
        }

        private static func transpose(_ pitch: Int, by semitones: Int) -> Int {
            ((pitch + semitones) % 12 + 12) % 12
        }
    }

    struct GuitarPhrases: Decodable {
        struct Section: Decodable {
            let start: Double
            let end: Double
        }

        enum Stroke: String, Decodable {
            case bass, middle, treble, inner, pinch, down, up
        }

        struct Attack: Decodable, Equatable {
            let time: Double
            let stroke: Stroke
            let velocity: UInt8?
        }

        struct Performance: Decodable, Equatable {
            let end: Double
            let notes: [UInt8]
            let strokes: [Attack]

            func isValid(for chord: Chord) -> Bool {
                guard let root = chord.root, end <= chord.end, end > chord.start,
                      notes.count == 4, Int(notes[0]) % 12 == (chord.bass ?? root),
                      strokes.first?.time == chord.start else { return false }
                let tones = Set(chord.harmony.intervals.map { (root + $0) % 12 })
                return notes.allSatisfy { (40...73).contains($0) } &&
                    notes.dropFirst().allSatisfy { tones.contains(Int($0) % 12) } &&
                    zip(notes, notes.dropFirst()).allSatisfy { $0 < $1 } &&
                    strokes.allSatisfy { $0.time.isFinite && $0.time >= chord.start && $0.time < end &&
                        ($0.velocity.map { (1...127).contains($0) } ?? false) } &&
                    zip(strokes, strokes.dropFirst()).allSatisfy { $0.time < $1.time }
            }
        }

        struct Phrase {
            let start: Double
            let end: Double
            let sweeps: Bool
            let strokes: [Attack]
        }

        let previewStart: Double
        let choruses: [Section]
        let phraseEnds: [Double]

        func sweeps(at time: Double) -> Bool {
            choruses.contains { $0.start <= time && time < $0.end }
        }

        func end(of chord: Chord, beatLength: Double) -> Double {
            let boundary = phraseEnds.first { $0 > chord.start } ?? chord.end
            // A lyric timestamp can fall well inside one still-active chord.
            // Allow a short breath while keeping the rhythm through that chord.
            let breath = min(beatLength / 4, 0.24)
            return min(chord.end, max(boundary, chord.end - breath))
        }
    }

    let version: Int
    let audioSHA256: String
    let duration: Double
    let previewStart: Double
    let beats: [Double]
    let downbeats: [Double]
    let chords: [Chord]
    let guitarPhrases: GuitarPhrases?

    static func load(from url: URL, matching audio: URL) throws -> Self {
        try load(from: url, fingerprint: fingerprint(of: audio))
    }

    static func load(from url: URL, fingerprint: String) throws -> Self {
        let chart = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard chart.version == 1, chart.duration.isFinite, chart.duration > 0,
              chart.previewStart >= 0, chart.previewStart < chart.duration,
              chart.beats.count >= 4, chart.validTimes(chart.beats), chart.validTimes(chart.downbeats),
              Set(chart.downbeats).isSubset(of: Set(chart.beats)),
              chart.chords.contains(where: { $0.root != nil }),
              chart.chords.allSatisfy({ chord in
                  chord.start >= 0 && chord.end > chord.start && chord.end <= chart.duration &&
                  (chord.root.map { (0..<12).contains($0) } ?? true) &&
                  (chord.bass.map { (0..<12).contains($0) } ?? true) &&
                  (chord.guitar?.isValid(for: chord) ?? true)
              }), zip(chart.chords, chart.chords.dropFirst()).allSatisfy({ $0.end <= $1.start }),
              chart.hasValidGuitarPhrases else {
            throw AppFailure(message: "弹唱谱格式无效。")
        }

        guard fingerprint == chart.audioSHA256 else {
            throw AppFailure(message: "这份弹唱谱对应另一版音频。")
        }
        return chart
    }

    static func fingerprint(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private var hasValidGuitarPhrases: Bool {
        guard let guitarPhrases else { return true }
        let choruses = guitarPhrases.choruses
        return guitarPhrases.previewStart >= 0 && guitarPhrases.previewStart < duration &&
            validTimes(guitarPhrases.phraseEnds) &&
            choruses.allSatisfy { $0.start >= 0 && $0.start < $0.end && $0.end <= duration } &&
            zip(choruses, choruses.dropFirst()).allSatisfy { $0.end <= $1.start }
    }

    func guitarPhrase(for chord: Chord, pressedAt time: Double) -> GuitarPhrases.Phrase? {
        guard let guitarPhrases, chord.root != nil else { return nil }
        let start = max(chord.start, time)
        let sweeps = guitarPhrases.sweeps(at: chord.start)
        if let performance = chord.guitar, let opening = performance.strokes.first {
            guard start < performance.end else { return nil }
            let attack = GuitarPhrases.Attack(time: start, stroke: opening.stroke, velocity: opening.velocity)
            let onGrid = performance.strokes.dropFirst().drop(while: { $0.time < start + 0.09 })
            return GuitarPhrases.Phrase(start: start, end: performance.end, sweeps: sweeps, strokes: [attack] + onGrid)
        }
        let beatLength = guitarBeatLength(at: chord.start)
        let end = guitarPhrases.end(of: chord, beatLength: beatLength)
        guard start < end else { return nil }

        let pattern: [(Double, GuitarPhrases.Stroke)] = sweeps
            ? [(0, .down), (1, .down), (1.5, .up)]
            : [(0, .bass), (0.5, .middle), (1, .treble), (1.5, .inner)]
        // Leave time for the last sweep to sound before the chord is damped.
        let lastAttack = max(start, end - 0.06)
        var strokes = stride(from: start, to: end, by: 2 * beatLength).flatMap { cycle in
            pattern.compactMap { offset, stroke -> GuitarPhrases.Attack? in
                let attack = cycle + offset * beatLength
                return attack <= lastAttack ? GuitarPhrases.Attack(time: attack, stroke: stroke, velocity: nil) : nil
            }
        }
        // Fill the tail of a long chord when the next regular stroke would
        // fall past the cutoff. The extra stroke stays inside the same cue.
        if end - start >= 2 * beatLength, let last = strokes.last,
           end - last.time > 0.75 * beatLength {
            strokes.append(GuitarPhrases.Attack(time: last.time + beatLength / 2,
                                               stroke: sweeps ? .up : .inner, velocity: nil))
        }
        return GuitarPhrases.Phrase(start: start, end: end, sweeps: sweeps, strokes: strokes)
    }

    func guitarPhraseEnd(for chord: Chord) -> Double {
        chord.guitar?.end ?? guitarPhrases?.end(of: chord, beatLength: guitarBeatLength(at: chord.start)) ?? chord.end
    }

    private func guitarBeatLength(at time: Double) -> Double {
        let index = Self.lastIndex(in: beats, at: time, time: \.self)
        let nearby = beats[max(0, index - 2)...min(beats.count - 1, index + 3)]
        let intervals = zip(nearby, nearby.dropFirst()).map { $1 - $0 }
            .filter { (0.55...1.20).contains($0) }.sorted()
        return intervals.isEmpty ? 60.0 / 70.0 : intervals[intervals.count / 2]
    }

    func cues(at position: Double) -> (current: Chord?, next: Chord?) {
        let index = Self.lastIndex(in: chords, at: position, time: \.start)
        let current = index >= 0 && position < chords[index].end ? chords[index] : nil
        return (current, index + 1 < chords.count ? chords[index + 1] : nil)
    }

    func playableChord(at position: Double, earlyWindow: Double) -> Chord? {
        let (current, next) = cues(at: position)
        if let next, next.root != nil, next.start <= position + earlyWindow { return next }
        return current?.root == nil ? nil : current
    }

    func visibleChords(from start: Double, through end: Double) -> [Chord] {
        let first = max(0, Self.lastIndex(in: chords, at: start, time: \.start))
        return chords[first...].prefix(while: { $0.start <= end }).filter { $0.root != nil && $0.end > start }
    }

    func beat(at position: Double) -> (start: Double, progress: Double, downbeat: Bool)? {
        let index = Self.lastIndex(in: beats, at: position, time: \.self)
        guard index >= 0 else { return nil }
        let start = beats[index]
        let stop = index + 1 < beats.count ? beats[index + 1] : duration
        let bar = Self.lastIndex(in: downbeats, at: start, time: \.self)
        return (start, min(1, max(0, (position - start) / max(0.01, stop - start))),
                bar >= 0 && downbeats[bar] == start)
    }

    private func validTimes(_ times: [Double]) -> Bool {
        times.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= duration } &&
        zip(times, times.dropFirst()).allSatisfy { $0 < $1 }
    }

    private static func lastIndex<Value>(in values: [Value], at target: Double, time: KeyPath<Value, Double>) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle][keyPath: time] <= target { low = middle + 1 }
            else { high = middle }
        }
        return low - 1
    }
}
