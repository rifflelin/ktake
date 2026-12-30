import AVFoundation
import AppKit
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom Lyrics Version Storage (Non-Destructive Multi-Version)

enum LyricistSourceMode: String, Codable, CaseIterable {
    case original = "original"
    case syllables = "syllables"

    var label: String {
        switch self {
        case .original: return "编辑原词"
        case .syllables: return "音节点位填词"
        }
    }
}

struct CustomLyricsVersion: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var sourceMode: LyricistSourceMode = .original
    var lrcFileName: String
    var createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    var updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
}

enum CustomLyricsStore {
    private struct IndexFile: Codable {
        var versions: [CustomLyricsVersion]
    }

    static func songFolder(for songKey: String) -> URL {
        let hash = SHA256.hash(data: Data(songKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = StorageLocations.dataRoot
            .appendingPathComponent("CustomLyrics", isDirectory: true)
            .appendingPathComponent(hash, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func loadVersions(songKey: String) -> [CustomLyricsVersion] {
        let indexURL = songFolder(for: songKey).appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(IndexFile.self, from: data) else {
            return []
        }
        return decoded.versions.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    static func lrcURL(songKey: String, version: CustomLyricsVersion) -> URL {
        songFolder(for: songKey).appendingPathComponent(version.lrcFileName)
    }

    static func readLrcText(songKey: String, version: CustomLyricsVersion) -> String? {
        try? Lyrics.readText(from: lrcURL(songKey: songKey, version: version))
    }

    @discardableResult
    static func saveVersion(
        songKey: String,
        existingId: String?,
        name: String,
        sourceMode: LyricistSourceMode,
        lrcText: String
    ) throws -> CustomLyricsVersion {
        let dir = songFolder(for: songKey)
        var list = loadVersions(songKey: songKey)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "自填词 \(list.count + 1)" : name.trimmingCharacters(in: .whitespacesAndNewlines)

        let version: CustomLyricsVersion
        if let eid = existingId, let idx = list.firstIndex(where: { $0.id == eid }) {
            var updated = list[idx]
            updated.name = cleanName
            updated.sourceMode = sourceMode
            updated.updatedAtMs = nowMs
            list[idx] = updated
            version = updated
        } else {
            let newId = UUID().uuidString
            let created = CustomLyricsVersion(
                id: newId,
                name: cleanName,
                sourceMode: sourceMode,
                lrcFileName: "\(newId).lrc",
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
            list.insert(created, at: 0)
            version = created
        }

        let fileURL = dir.appendingPathComponent(version.lrcFileName)
        try lrcText.write(to: fileURL, atomically: true, encoding: .utf8)
        try writeIndex(list, in: dir)
        return version
    }

    static func renameVersion(songKey: String, versionId: String, newName: String) throws -> [CustomLyricsVersion] {
        let dir = songFolder(for: songKey)
        var list = loadVersions(songKey: songKey)
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = list.firstIndex(where: { $0.id == versionId }) else { return list }
        list[idx].name = trimmed
        list[idx].updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        try writeIndex(list, in: dir)
        return list.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    static func deleteVersion(songKey: String, versionId: String) throws -> [CustomLyricsVersion] {
        let dir = songFolder(for: songKey)
        var list = loadVersions(songKey: songKey)
        if let idx = list.firstIndex(where: { $0.id == versionId }) {
            let removed = list.remove(at: idx)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(removed.lrcFileName))
        }
        try writeIndex(list, in: dir)
        return list.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private static func writeIndex(_ versions: [CustomLyricsVersion], in dir: URL) throws {
        let data = try JSONEncoder().encode(IndexFile(versions: versions))
        try data.write(to: dir.appendingPathComponent("index.json"), options: .atomic)
    }
}

// MARK: - Language-Agnostic Acoustic Syllable Analyzer

struct SyllableLineAnalysis: Codable, Equatable {
    var startSec: Double
    var endSec: Double
    var syllableTimes: [Double]
    var syllableCount: Int { syllableTimes.count }
}

struct SyllableGuideCache: Codable, Equatable {
    var isIsolatedVocal: Bool
    var lineSignature: String
    var lines: [SyllableLineAnalysis]
}

enum VocalSyllableAnalyzer {
    private static func cacheURL(songKey: String, isIsolated: Bool) -> URL {
        let hash = SHA256.hash(data: Data(songKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = StorageLocations.dataRoot.appendingPathComponent("SyllableGuides", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(hash)_\(isIsolated ? "vocal" : "orig").json")
    }

    private static func signature(for ranges: [(Double, Double)]) -> String {
        guard !ranges.isEmpty else { return "auto" }
        return ranges.map { String(format: "%.2f-%.2f", $0.0, $0.1) }.joined(separator: ",")
    }

    /// Extracts syllable nuclei per phrase (or auto-segments phrases when no LRC exists) from vocals or original mix.
    static func analyzeOrLoad(
        songKey: String,
        audioURL: URL,
        isIsolatedVocal: Bool,
        existingLines: [LyricLine],
        songDurationSec: Double
    ) async -> [SyllableLineAnalysis] {
        let ranges: [(Double, Double)] = existingLines.enumerated().map { idx, line in
            let nextStart = idx + 1 < existingLines.count ? existingLines[idx + 1].time : max(line.time + 4.5, songDurationSec)
            let span = max(0.5, min(nextStart - line.time, 14.0))
            return (max(0, line.time), line.time + span)
        }
        let sig = signature(for: ranges)
        let cURL = cacheURL(songKey: songKey, isIsolated: isIsolatedVocal)
        if let data = try? Data(contentsOf: cURL),
           let cached = try? JSONDecoder().decode(SyllableGuideCache.self, from: data),
           cached.isIsolatedVocal == isIsolatedVocal,
           cached.lineSignature == sig,
           !cached.lines.isEmpty {
            return cached.lines
        }

        let targetRate = 16_000
        guard let mono = decodeMono16k(url: audioURL, isIsolatedVocal: isIsolatedVocal), !mono.isEmpty else {
            // Fallback heuristic if audio cannot be decoded
            return ranges.map { s, e in
                let est = max(1, min(16, Int(((e - s) * 2.2).rounded())))
                let step = (e - s) / Double(max(1, est))
                return SyllableLineAnalysis(startSec: s, endSec: e, syllableTimes: (0..<est).map { s + (Double($0) + 0.5) * step })
            }
        }

        let totalDur = Double(mono.count) / Double(targetRate)
        let hopSec = 0.010 // 10ms resolution
        let hop = 160
        let win = 400 // 25ms window
        let frameCount = max(0, (mono.count - win) / hop)
        guard frameCount > 10 else { return [] }

        var rawEnv = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let base = i * hop
            var sum: Float = 0
            for j in 0..<win {
                let v = mono[base + j]
                sum += v * v
            }
            rawEnv[i] = sqrt(sum / Float(win))
        }

        // Smooth envelope (~50ms triangular kernel) to eliminate pitch ripple while keeping syllable nuclei sharp
        var env = [Float](repeating: 0, count: frameCount)
        let weights: [Float] = [0.10, 0.20, 0.40, 0.20, 0.10]
        for i in 0..<frameCount {
            var acc: Float = 0
            for k in -2...2 {
                let idx = min(frameCount - 1, max(0, i + k))
                acc += rawEnv[idx] * weights[k + 2]
            }
            env[i] = acc
        }

        // Compute global vocal activity baseline (85th percentile)
        let sortedEnv = env.sorted()
        let p85 = sortedEnv[min(sortedEnv.count - 1, Int(Double(sortedEnv.count) * 0.85))]
        let globalFloor = max(0.008, p85 * (isIsolatedVocal ? 0.12 : 0.22))

        let result: [SyllableLineAnalysis]
        if !ranges.isEmpty {
            result = ranges.map { s, e in
                let peaks = detectSyllables(in: env, startSec: s, endSec: min(totalDur, e), hopSec: hopSec, floor: globalFloor, isIsolated: isIsolatedVocal)
                return SyllableLineAnalysis(startSec: s, endSec: min(totalDur, e), syllableTimes: peaks)
            }
        } else {
            // Auto-segment phrases from vocal activity pauses
            let autoRanges = autoSegmentPhrases(env: env, hopSec: hopSec, floor: globalFloor)
            result = autoRanges.map { s, e in
                let peaks = detectSyllables(in: env, startSec: s, endSec: e, hopSec: hopSec, floor: globalFloor, isIsolated: isIsolatedVocal)
                return SyllableLineAnalysis(startSec: s, endSec: e, syllableTimes: peaks)
            }
        }

        if !result.isEmpty,
           let encoded = try? JSONEncoder().encode(SyllableGuideCache(isIsolatedVocal: isIsolatedVocal, lineSignature: sig, lines: result)) {
            try? encoded.write(to: cURL, options: .atomic)
        }
        return result
    }

    private static func detectSyllables(
        in env: [Float],
        startSec: Double,
        endSec: Double,
        hopSec: Double,
        floor: Float,
        isIsolated: Bool
    ) -> [Double] {
        let sIdx = max(1, Int((startSec / hopSec).rounded()))
        let eIdx = min(env.count - 2, Int((endSec / hopSec).rounded()))
        guard eIdx > sIdx + 4 else { return [] }

        var localMax: Float = 0
        for i in sIdx...eIdx { if env[i] > localMax { localMax = env[i] } }
        let threshold = max(floor, localMax * (isIsolated ? 0.16 : 0.26))
        let minProminence = max(floor * 0.32, localMax * (isIsolated ? 0.10 : 0.13))
        let minGapFrames = 13 // 130ms minimum between distinct sung syllables

        // Collect candidate local peaks with prominence
        var candidates: [(idx: Int, val: Float, prom: Float)] = []
        for i in (sIdx + 1)..<eIdx {
            let v = env[i]
            guard v >= threshold, v >= env[i - 1], v >= env[i + 1] else { continue }
            let leftLo = max(sIdx, i - 14)
            let rightHi = min(eIdx, i + 14)
            var minL = v
            for k in leftLo..<i { if env[k] < minL { minL = env[k] } }
            var minR = v
            for k in (i + 1)...rightHi { if env[k] < minR { minR = env[k] } }
            let prom = v - max(minL, minR)
            if prom >= minProminence || (v > threshold * 1.45 && (v - min(minL, minR)) >= minProminence * 1.15) {
                candidates.append((i, v, prom))
            }
        }

        // Greedy non-maximum suppression by peak amplitude so strongest vowel nuclei win
        let byStrength = candidates.sorted { $0.val > $1.val }
        var picked: [Int] = []
        for c in byStrength {
            if picked.allSatisfy({ abs($0 - c.idx) >= minGapFrames }) {
                picked.append(c.idx)
            }
        }
        picked.sort()

        // Cap unrealistic noise bursts on very long instrumental gaps
        let maxReasonable = max(1, min(26, Int(((endSec - startSec) * 5.5).rounded())))
        if picked.count > maxReasonable {
            let top = picked.sorted { env[$0] > env[$1] }.prefix(maxReasonable).sorted()
            return top.map { Double($0) * hopSec }
        }
        return picked.map { Double($0) * hopSec }
    }

    private static func autoSegmentPhrases(env: [Float], hopSec: Double, floor: Float) -> [(Double, Double)] {
        let minSilenceFrames = 52 // 0.52s pause separates phrases
        let minPhraseFrames = 45  // 0.45s minimum phrase
        let maxPhraseFrames = 650 // 6.5s max before splitting at deepest valley

        var raw: [(Int, Int)] = []
        var activeStart: Int? = nil
        var silenceRun = 0
        for i in env.indices {
            if env[i] >= floor {
                if activeStart == nil { activeStart = i }
                silenceRun = 0
            } else if let s = activeStart {
                silenceRun += 1
                if silenceRun >= minSilenceFrames {
                    let e = i - silenceRun
                    if e - s >= minPhraseFrames { raw.append((s, e)) }
                    activeStart = nil
                    silenceRun = 0
                }
            }
        }
        if let s = activeStart, env.count - s >= minPhraseFrames {
            raw.append((s, env.count - 1))
        }

        var split: [(Double, Double)] = []
        for (s, e) in raw {
            var cur = s
            while e - cur > maxPhraseFrames {
                let searchLo = cur + Int(Double(maxPhraseFrames) * 0.55)
                let searchHi = min(e - minPhraseFrames, cur + maxPhraseFrames)
                var bestIdx = searchHi
                var bestVal = Float.greatestFiniteMagnitude
                if searchLo < searchHi {
                    for k in searchLo...searchHi {
                        if env[k] < bestVal { bestVal = env[k]; bestIdx = k }
                    }
                }
                split.append((Double(cur) * hopSec, Double(bestIdx) * hopSec))
                cur = bestIdx
            }
            if e - cur >= minPhraseFrames {
                split.append((Double(cur) * hopSec, Double(e) * hopSec))
            }
        }
        return split
    }

    private static func decodeMono16k(url: URL, isIsolatedVocal: Bool) -> [Float]? {
        let targetRate: Double = 16_000
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var samples: [Float] = []
        var scratchFloats: [Float] = []
        while reader.status == .reading, let sb = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var lengthAtOffset = 0
            var totalLength = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                              totalLengthOut: &totalLength, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
                  totalLength >= MemoryLayout<Float>.size else { continue }
            let count = totalLength / MemoryLayout<Float>.size
            if let ptr, lengthAtOffset == totalLength {
                let fptr = UnsafeRawPointer(ptr).bindMemory(to: Float.self, capacity: count)
                samples.append(contentsOf: UnsafeBufferPointer(start: fptr, count: count))
            } else {
                if scratchFloats.count < count {
                    scratchFloats = [Float](repeating: 0, count: count)
                }
                let byteCount = count * MemoryLayout<Float>.size
                let status = scratchFloats.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: raw.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { continue }
                samples.append(contentsOf: scratchFloats.prefix(count))
            }
        }
        guard !samples.isEmpty else { return nil }

        if !isIsolatedVocal {
            // Vocal vowel formant bandpass (~260Hz HPF + ~3000Hz LPF) to reject kick drum & cymbals
            var hpX: Float = 0, hpY: Float = 0, lpY: Float = 0
            let hpA: Float = 0.903 // ~260Hz @ 16kHz
            let lpA: Float = 0.54  // ~3000Hz @ 16kHz
            for i in samples.indices {
                let x = samples[i]
                let hp = hpA * (hpY + x - hpX)
                hpX = x
                hpY = hp
                lpY = lpY + lpA * (hp - lpY)
                samples[i] = lpY
            }
        }
        return samples
    }
}

// MARK: - Lyricist Text / Syllable Count / Rhyme Helpers

enum LyricistTextHelper {
    private static let englishSyllableOverrides: [String: Int] = [
        "are": 1, "our": 1, "hour": 2, "fire": 2, "higher": 2, "tired": 2, "quiet": 2,
        "every": 2, "everything": 3, "everyone": 3, "everybody": 4, "different": 3,
        "beautiful": 3, "business": 2, "evening": 2, "family": 3, "favorite": 3,
        "forever": 3, "together": 3, "remember": 3, "memory": 3, "memories": 3,
        "tonight": 2, "tomorrow": 3, "today": 2, "believe": 2, "because": 2,
        "before": 2, "behind": 2, "between": 2, "alone": 2, "alive": 2, "away": 2,
        "again": 2, "about": 2, "around": 2, "always": 2, "almost": 2, "already": 3,
        "someone": 2, "somebody": 3, "something": 2, "sometimes": 2, "somewhere": 2,
        "nobody": 3, "nothing": 2, "nowhere": 2, "without": 2, "within": 2,
        "people": 2, "little": 2, "middle": 2, "simple": 2, "single": 2, "angel": 2,
        "baby": 2, "crazy": 2, "lonely": 2, "only": 2, "ready": 2, "sorry": 2,
        "happy": 2, "story": 2, "glory": 2, "heavy": 2, "pretty": 2, "party": 2,
        "radio": 3, "video": 3, "stereo": 3, "million": 2, "billion": 2, "ocean": 2,
        "heaven": 2, "seven": 2, "eleven": 3, "broken": 2, "open": 2, "spoken": 2,
        "feeling": 2, "falling": 2, "calling": 2, "waiting": 2, "dreaming": 2,
        "smiling": 2, "crying": 2, "flying": 2, "trying": 2, "dying": 2, "lying": 2,
        "being": 2, "seeing": 2, "going": 2, "doing": 2, "saying": 2, "playing": 2,
        "world": 1, "girl": 1, "heart": 1, "love": 1, "loved": 1, "loves": 1,
        "come": 1, "some": 1, "done": 1, "gone": 1, "one": 1, "once": 1, "there": 1,
        "where": 1, "here": 1, "were": 1, "their": 1, "your": 1, "youre": 1,
        "eyes": 1, "time": 1, "life": 1, "night": 1, "light": 1, "smile": 1, "while": 1,
        "change": 1, "dance": 1, "chance": 1, "voice": 1, "choice": 1, "breathe": 1,
        "please": 1, "dream": 1, "tears": 1, "years": 1, "fears": 1, "stars": 1,
        "through": 1, "though": 1, "thought": 1, "brought": 1, "caught": 1,
        "would": 1, "could": 1, "should": 1, "friend": 1, "friends": 1, "hands": 1
    ]

    private static let smallKana: Set<UInt32> = [
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, // ぁぃぅぇぉ
        0x3063, 0x3083, 0x3085, 0x3087, 0x308E, // っゃゅょゎ
        0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, // ァィゥェォ
        0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30EE, // ッャュョヮ
        0x30FC                                   // ー (prolonged sound mark)
    ]

    static func hasJapaneseKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x309F).contains($0.value) || (0x30A0...0x30FF).contains($0.value) }
    }

    static func isKanjiScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || v == 0x3005
    }

    /// Detects if a song's lyric lines are predominantly Japanese (at least 2 lines or >= 20% contain Kana).
    static func isJapaneseSong(_ texts: [String]) -> Bool {
        let nonEmpty = texts.filter { !stripNonSungAnnotations($0).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let kanaCount = nonEmpty.filter { hasJapaneseKana($0) }.count
        return kanaCount >= 2 || Double(kanaCount) / Double(nonEmpty.count) >= 0.2
    }

    /// Converts Kanji tokens inside Japanese lyrics into exact Hiragana readings using macOS's built-in
    /// Japanese morphological analyzer (`CFStringTokenizer`), while preserving pure Kana and English words untouched.
    /// Example: `"夢ならば"` -> `"ゆめならば"` (5 syllables: yu-me-na-ra-ba).
    static func japaneseKanjiToKana(_ text: String, assumeJapanese: Bool = false) -> String {
        guard (assumeJapanese || hasJapaneseKana(text)),
              text.unicodeScalars.contains(where: isKanjiScalar) else {
            return text
        }
        let cfStr = text as CFString
        let totalLen = CFStringGetLength(cfStr)
        guard totalLen > 0 else { return text }
        let locale = Locale(identifier: "ja_JP") as CFLocale
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfStr,
            CFRangeMake(0, totalLen),
            kCFStringTokenizerUnitWord,
            locale
        )
        var out = ""
        var lastEnd = 0
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if range.location > lastEnd,
               let gap = CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, CFRangeMake(lastEnd, range.location - lastEnd)) as String? {
                out += gap
            }
            let tok = (CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, range) as String?) ?? ""
            if tok.unicodeScalars.contains(where: isKanjiScalar),
               let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               !latin.isEmpty {
                let prepped = latin
                    .replacingOccurrences(of: "~tsu", with: "っ", options: .caseInsensitive)
                    .replacingOccurrences(of: "\u{2019}", with: "'")
                    .replacingOccurrences(of: "n'", with: "ん", options: .caseInsensitive)
                    .replacingOccurrences(of: "'", with: "")
                let mutable = NSMutableString(string: prepped)
                CFStringTransform(mutable, nil, kCFStringTransformLatinHiragana, false)
                let kana = (mutable as String)
                    .replacingOccurrences(of: "\u{2019}", with: "")
                    .replacingOccurrences(of: "'", with: "")
                out += kana
            } else {
                out += tok
            }
            lastEnd = range.location + range.length
        }
        if lastEnd < totalLen,
           let tail = CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, CFRangeMake(lastEnd, totalLen - lastEnd)) as String? {
            out += tail
        }
        return out
    }

    /// Returns Hiragana reading hint for Japanese lines containing Kanji (nil for non-Japanese or already-pure-kana lines).
    static func japaneseKanaHint(_ text: String, assumeJapanese: Bool = false) -> String? {
        let stripped = stripNonSungAnnotations(text)
        guard (assumeJapanese || hasJapaneseKana(stripped)),
              stripped.unicodeScalars.contains(where: isKanjiScalar) else { return nil }
        let converted = japaneseKanjiToKana(stripped, assumeJapanese: assumeJapanese)
        return converted != stripped ? converted : nil
    }

    /// Collapses bilingual same-timestamp LRC pairs (e.g. `[00:01.547]夢ならば` + `[00:01.547]如果只是一场梦`)
    /// into a single sung original line so Lyricist Mode doesn't duplicate lines or truncate playback durations.
    static func collapseBilingualLines(_ raw: [(timeSec: Double, text: String)]) -> [(timeSec: Double, text: String)] {
        guard raw.count > 1 else { return raw }
        func scoreSungOriginal(_ text: String) -> Int {
            let s = stripNonSungAnnotations(text)
            if s.isEmpty { return -10 }
            let hasKana = hasJapaneseKana(s)
            let hasHangul = s.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
            let hasLatin = s.unicodeScalars.contains { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }
            if hasKana || hasHangul { return 30 }
            if hasLatin { return 20 }
            return 10
        }
        var result: [(timeSec: Double, text: String)] = []
        var i = 0
        while i < raw.count {
            var j = i + 1
            while j < raw.count && abs(raw[j].timeSec - raw[i].timeSec) <= 0.05 {
                j += 1
            }
            if j == i + 1 {
                result.append(raw[i])
            } else {
                let group = raw[i..<j]
                var best = raw[i]
                var bestScore = scoreSungOriginal(best.text)
                for cand in group.dropFirst() {
                    let sc = scoreSungOriginal(cand.text)
                    if sc > bestScore {
                        best = cand
                        bestScore = sc
                    }
                }
                result.append(best)
            }
            i = j
        }
        return result
    }

    /// Removes non-sung metadata/annotation brackets like `(合)`, `（男）`, `[00:12.34]` before counting original lyric syllables.
    static func stripNonSungAnnotations(_ text: String) -> String {
        var s = text
        let patterns = [
            #"\[[^\]]*\]"#,
            #"<[^>]*>"#,
            #"（\s*(?:男|女|合|合唱|和声|伴唱|独白|念白|间奏|前奏|尾奏|rap|RAP)\s*）"#,
            #"\(\s*(?:男|女|合|合唱|和声|伴唱|独白|念白|间奏|前奏|尾奏|rap|RAP|x\d+)\s*\)"#
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: "", options: .regularExpression)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func countEnglishWordSyllables(_ rawWord: String) -> Int {
        let cleaned = rawWord.lowercased().filter { $0.isLetter }
        guard !cleaned.isEmpty else { return rawWord.isEmpty ? 0 : 1 }
        if let exact = englishSyllableOverrides[cleaned] { return exact }
        if cleaned.count <= 3 { return 1 }

        let vowels = Set("aeiouy")
        var clusters = 0
        var prevVowel = false
        for ch in cleaned {
            let isV = vowels.contains(ch)
            if isV && !prevVowel { clusters += 1 }
            prevVowel = isV
        }
        // Adjust silent trailing -e (keep -le like "lit-tle", "peo-ple")
        if cleaned.hasSuffix("e") && !cleaned.hasSuffix("le") && !cleaned.hasSuffix("ye") && clusters > 1 {
            clusters -= 1
        }
        // Adjust silent -ed unless preceded by t or d ("want-ed", "need-ed")
        if cleaned.hasSuffix("ed") && cleaned.count > 4 {
            let stem = cleaned.dropLast(2)
            if let last = stem.last, last != "t" && last != "d" && clusters > 1 {
                clusters -= 1
            }
        }
        // Adjust silent -es unless sibilant ("wash-es", "kiss-es", "chang-es")
        if cleaned.hasSuffix("es") && cleaned.count > 4 && !cleaned.hasSuffix("ies") {
            let stem = cleaned.dropLast(2)
            let sibilant = stem.hasSuffix("s") || stem.hasSuffix("x") || stem.hasSuffix("z")
                || stem.hasSuffix("ch") || stem.hasSuffix("sh") || stem.hasSuffix("g") || stem.hasSuffix("c")
            if !sibilant && clusters > 1 { clusters -= 1 }
        }
        // Hiatus vowel pairs that form 2 syllables ("ra-di-o", "cre-ate", "po-et", "qui-et")
        for hiatus in ["ia", "io", "iu", "eo", "ua", "uo", "oe", "ya"] {
            if cleaned.contains(hiatus) && !cleaned.hasSuffix("tion") && !cleaned.hasSuffix("sion") && !cleaned.hasSuffix("cious") && !cleaned.hasSuffix("tious") {
                clusters += 1
                break
            }
        }
        return max(1, clusters)
    }

    /// Counts sung syllable units across any language (Chinese CJK = 1/char; Japanese converts Kanji -> Kana first then merges small yoon/sokuon/chouon; Hangul = 1/block; Latin = English syllable rules; ignores `_` & punctuation).
    static func countSungUnits(_ text: String, stripAnnotations: Bool = false, assumeJapanese: Bool = false) -> Int {
        let stripped = stripAnnotations ? stripNonSungAnnotations(text) : text
        let source = japaneseKanjiToKana(stripped, assumeJapanese: assumeJapanese)
        var total = 0
        var latinWord = ""

        func flushLatin() {
            guard !latinWord.isEmpty else { return }
            total += countEnglishWordSyllables(latinWord)
            latinWord = ""
        }

        for scalar in source.unicodeScalars {
            let v = scalar.value
            if scalar == "_" || CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar) {
                flushLatin()
                continue
            }
            if smallKana.contains(v) {
                flushLatin()
                continue // merges into preceding kana mora
            }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) ||
               (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                flushLatin()
                total += 1
            } else if CharacterSet.letters.contains(scalar) || scalar == "'" || CharacterSet.decimalDigits.contains(scalar) {
                latinWord.unicodeScalars.append(scalar)
            } else {
                flushLatin()
            }
        }
        flushLatin()
        return total
    }

    /// Extracts display tokens for visual slot preview (converts Japanese Kanji to Kana when Japanese text is entered, and merges small kana so tokens match syllable count 1:1).
    static func displayTokens(_ text: String, assumeJapanese: Bool = false) -> [String] {
        let source = japaneseKanjiToKana(text, assumeJapanese: assumeJapanese)
        var tokens: [String] = []
        var latinWord = ""

        func flushLatin() {
            guard !latinWord.isEmpty else { return }
            let syl = countEnglishWordSyllables(latinWord)
            tokens.append(latinWord)
            if syl > 1 {
                for _ in 1..<syl { tokens.append("·") }
            }
            latinWord = ""
        }

        for scalar in source.unicodeScalars {
            let v = scalar.value
            if scalar == "_" || CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar) {
                flushLatin()
                continue
            }
            if smallKana.contains(v) {
                flushLatin()
                if !tokens.isEmpty {
                    tokens[tokens.count - 1].unicodeScalars.append(scalar)
                }
                continue
            }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) ||
               (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                flushLatin()
                tokens.append(String(scalar))
            } else if CharacterSet.letters.contains(scalar) || scalar == "'" || CharacterSet.decimalDigits.contains(scalar) {
                latinWord.unicodeScalars.append(scalar)
            } else {
                flushLatin()
            }
        }
        flushLatin()
        return tokens
    }

    /// Extracts Mandarin pinyin final (韵母) for the last CJK character, or last vowel tail for Latin words.
    static func rhymeHint(for text: String) -> String? {
        let cleaned = text.unicodeScalars.filter {
            $0 != "_" && !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
        }
        guard let last = cleaned.last else { return nil }
        let v = last.value
        if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
            let mutable = NSMutableString(string: String(last))
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            let py = (mutable as String).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !py.isEmpty else { return nil }
            let vowels = Set("aeiouüv")
            if let idx = py.firstIndex(where: { vowels.contains($0) }) {
                return String(py[idx...])
            }
            return py
        }
        let s = String(String.UnicodeScalarView(cleaned)).lowercased()
        let parts = s.split(whereSeparator: { !$0.isLetter })
        guard let word = parts.last, !word.isEmpty else { return nil }
        return String(word.suffix(min(3, word.count)))
    }

    static func formatLrcTimestamp(_ sec: Double) -> String {
        let clamped = sec.isFinite ? max(0, sec) : 0
        let cs = Int((clamped * 100).rounded())
        let mins = cs / 6000
        let rem = Double(cs % 6000) / 100.0
        return String(format: "[%02d:%05.2f]", mins, rem)
    }

    static func serializeLrc(lines: [LyricistLineItem]) -> String {
        lines
            .sorted { $0.timeSec < $1.timeSec }
            .map { line in
                let text = line.editedText.trimmingCharacters(in: .whitespacesAndNewlines)
                return "\(formatLrcTimestamp(line.timeSec))\(text)"
            }
            .joined(separator: "\n") + "\n"
    }
}

struct LyricistLineItem: Identifiable, Equatable {
    var id = UUID()
    var timeSec: Double
    var endSec: Double
    var originalText: String
    var editedText: String
    var syllableCount: Int
    var syllableTimes: [Double] = []
}

// MARK: - Single-Line Audio Previewer (Original / Backing / Loop / 0.75x Slow)

@MainActor
final class LyricistAudioPreviewer: ObservableObject {
    enum TrackKind: Equatable {
        case original
        case backing
    }

    @Published var playingLineId: UUID? = nil
    @Published var activeTrack: TrackKind = .original
    @Published var isPlaying = false
    @Published var loopCurrentLine = true
    @Published var slowRate = false

    private var player: AVPlayer?
    private var currentURL: URL?
    private var stopTimer: Timer?
    private var endObserver: NSObjectProtocol?
    private var segmentStart: Double = 0
    private var segmentEnd: Double = 0
    @Published private(set) var continuous = false
    private var playGeneration: UUID?

    deinit {
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func playLine(
        lineId: UUID,
        startSec: Double,
        endSec: Double,
        url: URL,
        track: TrackKind,
        continuous: Bool = false
    ) {
        // Clicking the active track's stop button stops playback cleanly even when continuous play is running.
        if isPlaying && playingLineId == lineId && activeTrack == track && (self.continuous == continuous || !continuous) {
            stop()
            return
        }
        stopTimer?.invalidate()
        stopTimer = nil

        if currentURL != url || player == nil {
            if let obs = endObserver {
                NotificationCenter.default.removeObserver(obs)
                endObserver = nil
            }
            player?.pause()
            let item = AVPlayerItem(url: url)
            item.audioTimePitchAlgorithm = .timeDomain
            let nextPlayer = AVPlayer(playerItem: item)
            player = nextPlayer
            currentURL = url
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlaying else { return }
                    if !self.continuous && self.loopCurrentLine {
                        self.startPlaybackFromSegmentStart()
                    } else {
                        self.stop()
                    }
                }
            }
        }

        self.playingLineId = lineId
        self.activeTrack = track
        self.segmentStart = max(0, startSec)
        self.segmentEnd = max(startSec + 0.4, endSec)
        self.continuous = continuous
        self.playGeneration = UUID()

        startPlaybackFromSegmentStart()
    }

    func updateRateIfPlaying() {
        guard isPlaying, let p = player else { return }
        p.rate = slowRate ? 0.75 : 1.0
    }

    func stop() {
        playGeneration = nil
        stopTimer?.invalidate()
        stopTimer = nil
        player?.pause()
        isPlaying = false
        continuous = false
        playingLineId = nil
    }

    private func startPlaybackFromSegmentStart() {
        guard let p = player, let gen = playGeneration else { return }
        // Invalidate watcher BEFORE async seek so slow seeks (>40ms) never self-cancel.
        stopTimer?.invalidate()
        stopTimer = nil
        let targetRate: Float = slowRate ? 0.75 : 1.0
        let cmStart = CMTime(seconds: segmentStart, preferredTimescale: 600)
        p.seek(to: cmStart, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, finished, self.playGeneration == gen, let p = self.player else { return }
                p.rate = targetRate
                self.isPlaying = true
                self.armWatcher()
            }
        }
    }

    private func armWatcher() {
        stopTimer?.invalidate()
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player, self.isPlaying else { return }
                let now = p.currentTime().seconds
                guard now.isFinite else { return }
                let itemDur = p.currentItem?.duration.seconds ?? .nan
                let hitEOF = (itemDur.isFinite && itemDur > 0 && now >= itemDur - 0.04)
                    || (p.rate == 0 && p.timeControlStatus == .paused)
                if hitEOF {
                    if !self.continuous && self.loopCurrentLine {
                        self.startPlaybackFromSegmentStart()
                    } else {
                        self.stop()
                    }
                    return
                }
                if !self.continuous && now >= self.segmentEnd {
                    if self.loopCurrentLine {
                        self.startPlaybackFromSegmentStart()
                    } else {
                        self.stop()
                    }
                }
            }
        }
    }
}

// MARK: - macOS Lyricist Studio Sheet

struct LyricistStudioSheet: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var previewer = LyricistAudioPreviewer()
    @State private var versions: [CustomLyricsVersion] = []
    @State private var selectedVersionId: String? = nil // nil = editing a new unsaved draft
    @State private var draftName: String = ""
    @State private var sourceMode: LyricistSourceMode = .original
    @State private var lines: [LyricistLineItem] = []
    @State private var selectedLineId: UUID? = nil
    @State private var isAnalyzingSyllables = false
    @State private var syllableAnalysisTask: Task<Void, Never>? = nil
    @State private var draftVersionGeneration = UUID()
    @State private var syllableSourceNote: String = ""
    @State private var showReferenceOriginal = true
    @State private var showSaveAsAlert = false
    @State private var saveAsName = ""
    @State private var savedSnapshotSignature: String = ""
    @State private var showUnsavedConfirm = false
    @State private var pendingDiscardAction: (() -> Void)? = nil
    @State private var statusBanner: String? = nil

    private var currentDraftSignature: String {
        draftName + "\u{1F}" + lines.map { "\($0.timeSec)|\($0.editedText)" }.joined(separator: "\n")
    }

    private var hasUnsavedChanges: Bool {
        !savedSnapshotSignature.isEmpty && currentDraftSignature != savedSnapshotSignature
    }

    private func guardUnsaved(_ action: @escaping () -> Void) {
        if hasUnsavedChanges {
            pendingDiscardAction = action
            showUnsavedConfirm = true
        } else {
            action()
        }
    }
    @FocusState private var focusedLineId: UUID?

    private var songKey: String { model.currentLyricistSongKey }
    private var originalAudioURL: URL? { model.lyricistOriginalAudioURL }
    private var backingAudioURL: URL? { model.lyricistBackingAudioURL }
    private var isolatedVocalURL: URL? { model.lyricistIsolatedVocalURL }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            Divider()
            toolbarRow
            Divider()
            mainEditorBody
            Divider()
            bottomBar
        }
        .frame(minWidth: 920, minHeight: 660)
        .background(StudioTheme.chrome)
        .preferredColorScheme(AppThemeStore.shared.colorScheme)
        .tint(StudioTheme.accent)
        .onAppear {
            loadInitialState()
            savedSnapshotSignature = currentDraftSignature
        }
        .alert(L("放弃未保存的填词修改？"), isPresented: $showUnsavedConfirm) {
            Button(L("保存并继续")) {
                saveDraft(asNew: false, customName: draftName)
                savedSnapshotSignature = currentDraftSignature
                let act = pendingDiscardAction
                pendingDiscardAction = nil
                act?()
            }
            Button(L("不保存"), role: .destructive) {
                let act = pendingDiscardAction
                pendingDiscardAction = nil
                act?()
            }
            Button(L("取消"), role: .cancel) { pendingDiscardAction = nil }
        } message: {
            Text(L("当前填词稿有尚未保存的更改。"))
        }
        .onDisappear {
            syllableAnalysisTask?.cancel()
            syllableAnalysisTask = nil
            previewer.stop()
        }
        .alert(L("另存为自填词版本"), isPresented: $showSaveAsAlert) {
            TextField(L("版本名称（如：毕业版、粤语填词）"), text: $saveAsName)
            Button(L("保存")) {
                saveDraft(asNew: true, customName: saveAsName)
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("不会覆盖原版歌词，可随时在原版歌词与多份自填词之间自由切换。"))
        }
    }

    // MARK: - Header (Version Switcher + Save)

    private var topHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "pencil.and.outline")
                        .foregroundStyle(StudioTheme.accent)
                    Text(L("填词模式"))
                        .font(.system(size: 16, weight: .bold))
                    Text("· \(model.songTitle)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(L("编辑永不覆盖原歌词，支持保存多份自填词并直接用于演唱和短视频导出"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            // Version switcher menu
            Menu {
                Button {
                    previewer.stop()
                    syllableAnalysisTask?.cancel()
                    draftVersionGeneration = UUID()
                    selectedVersionId = nil
                    draftName = "自填词 \(versions.count + 1)"
                    sourceMode = .original
                    loadFromOriginalLyrics()
                } label: {
                    Label(L("新建自填词（基于原歌词）"), systemImage: "plus.circle")
                }
                Button {
                    previewer.stop()
                    syllableAnalysisTask?.cancel()
                    draftVersionGeneration = UUID()
                    selectedVersionId = nil
                    draftName = "音节填词 \(versions.count + 1)"
                    sourceMode = .syllables
                    loadFromOriginalLyrics(clearToSyllableSlots: true)
                    triggerSyllableAnalysis(autoSwitchToSyllables: true, clearMatchingOriginals: true)
                } label: {
                    Label(L("新建自填词（按原唱音节点位）"), systemImage: "waveform.badge.plus")
                }

                if !versions.isEmpty {
                    Divider()
                    ForEach(versions) { v in
                        Button {
                            openSavedVersion(v)
                        } label: {
                            HStack {
                                Text(v.name)
                                if selectedVersionId == v.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                    Text(selectedVersionId == nil ? "新草稿：\(draftName)" : draftName)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10))
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(StudioTheme.library, in: RoundedRectangle(cornerRadius: 8))
            }
            .menuStyle(.borderlessButton)

            if let vid = selectedVersionId {
                Button(role: .destructive) {
                    deleteVersion(vid)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help(L("删除当前自填词版本"))
            }

            Button(L("关闭")) {
                guardUnsaved {
                    previewer.stop()
                    dismiss()
                }
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Mode & Playback Helper Toolbar

    private var toolbarRow: some View {
        HStack(spacing: 12) {
            Picker(L("填词方式"), selection: Binding(
                get: { sourceMode },
                set: { next in
                    guard next != sourceMode else { return }
                    sourceMode = next
                    applySourceModeTransition(to: next)
                }
            )) {
                ForEach(LyricistSourceMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 196)

            Button {
                triggerSyllableAnalysis(autoSwitchToSyllables: true, clearMatchingOriginals: true)
            } label: {
                if isAnalyzingSyllables {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text(L("分析中…"))
                    }
                } else {
                    Label(L("分析原唱"), systemImage: "waveform.path.ecg")
                }
            }
            .fixedSize()
            .disabled(isAnalyzingSyllables || (isolatedVocalURL == nil && originalAudioURL == nil))
            .help(L("从原唱声学包络自动识别每句音节数（支持任意语种）"))

            Divider().frame(height: 18)

            // Playback controls for currently selected line
            let isSelectedPlayingOrig = previewer.isPlaying && previewer.playingLineId == selectedLine?.id && previewer.activeTrack == .original
            let isSelectedPlayingBack = previewer.isPlaying && previewer.playingLineId == selectedLine?.id && previewer.activeTrack == .backing
            Button {
                playSelectedLine(track: .original, continuous: false)
            } label: {
                Label(L("听原唱"), systemImage: isSelectedPlayingOrig ? "stop.fill" : "play.fill")
            }
            .fixedSize()
            .disabled(selectedLine == nil || originalAudioURL == nil)

            Button {
                playSelectedLine(track: .backing, continuous: false)
            } label: {
                Label(L("听伴奏"), systemImage: isSelectedPlayingBack ? "stop.fill" : "music.note")
            }
            .fixedSize()
            .disabled(selectedLine == nil || backingAudioURL == nil)
            .help(backingAudioURL == nil ? L("尚未提取伴奏，可先在曲库中一键分离 AI 伴奏") : L("仅播放本句伴奏方便哼唱试词"))

            Toggle(isOn: $previewer.loopCurrentLine) {
                Label(L("循环本句"), systemImage: "repeat")
            }
            .toggleStyle(.button)
            .fixedSize()

            Toggle(isOn: Binding(
                get: { previewer.slowRate },
                set: { previewer.slowRate = $0; previewer.updateRateIfPlaying() }
            )) {
                Text(L("0.75×"))
            }
            .toggleStyle(.button)
            .fixedSize()
            .help(L("放慢 0.75 倍速听清快嘴/外语连读，保持原音高不变调"))

            if previewer.isPlaying {
                Button {
                    previewer.stop()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .foregroundStyle(StudioTheme.live)
                }
                .buttonStyle(.plain)
                .help(L("停止播放"))
            }

            Spacer()

            Toggle(L("显示原词对照"), isOn: $showReferenceOriginal)
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5))

            Button {
                insertNewLineAfterSelected()
            } label: {
                Label(L("插一句"), systemImage: "plus")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(StudioTheme.library)
    }

    // MARK: - Main Editor List

    private var mainEditorBody: some View {
        VStack(spacing: 0) {
            if !syllableSourceNote.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(StudioTheme.accent)
                    Text(syllableSourceNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if sourceMode == .syllables {
                        Button(L("全部清空为空槽填词")) {
                            for i in lines.indices { lines[i].editedText = "" }
                        }
                        .font(.system(size: 11))
                        Button(L("全部填入原词")) {
                            for i in lines.indices where !lines[i].originalText.isEmpty {
                                lines[i].editedText = lines[i].originalText
                            }
                        }
                        .font(.system(size: 11))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 7)
                .background(StudioTheme.accent.opacity(0.08))
            }

            if lines.isEmpty {
                VStack(spacing: 14) {
                    Spacer()
                    Image(systemName: "text.badge.plus")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text(L("当前歌曲还没有歌词行"))
                        .font(.headline)
                    Text(L("你可以点击「分析原唱音节点位」自动按原唱断句并生成“_”音节槽，或直接手动插入句子。"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button {
                            sourceMode = .syllables
                            Task { await runSyllableAnalysis() }
                        } label: {
                            Label(L("由原唱生成音节点位"), systemImage: "waveform.path.ecg")
                        }
                        .buttonStyle(StudioActionStyle())
                        .disabled(isolatedVocalURL == nil && originalAudioURL == nil)

                        Button(L("手动添加第一句")) {
                            insertNewLineAfterSelected()
                        }
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach($lines) { $line in
                            lineEditorCard($line)
                        }
                    }
                    .padding(18)
                }
            }
        }
    }

    private func lineEditorCard(_ lineBinding: Binding<LyricistLineItem>) -> some View {
        let line = lineBinding.wrappedValue
        let isSelected = selectedLineId == line.id
        let isThisPlaying = previewer.isPlaying && previewer.playingLineId == line.id
        let filledUnits = LyricistTextHelper.countSungUnits(line.editedText)
        let targetUnits = line.syllableCount > 0 ? line.syllableCount : LyricistTextHelper.countSungUnits(line.originalText)
        let rhyme = LyricistTextHelper.rhymeHint(for: line.editedText)
        let origRhyme = LyricistTextHelper.rhymeHint(for: line.originalText)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // Timestamp & micro-adjust
                HStack(spacing: 4) {
                    Text(LyricistTextHelper.formatLrcTimestamp(line.timeSec))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isThisPlaying ? StudioTheme.accent : .secondary)
                    Button("−") { adjustLineTime(line.id, delta: -0.2) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .bold))
                        .help(L("时间戳提前 0.2 秒"))
                    Button("+") { adjustLineTime(line.id, delta: 0.2) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .bold))
                        .help(L("时间戳延后 0.2 秒"))
                }

                // Inline single-line original & backing play buttons
                Button {
                    selectedLineId = line.id
                    playLine(line, track: .original, continuous: false)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isThisPlaying && previewer.activeTrack == .original ? "stop.fill" : "play.fill")
                            .font(.system(size: 9))
                        Text(L("原唱"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isThisPlaying && previewer.activeTrack == .original ? StudioTheme.accent : Color.white.opacity(0.08)),
                        in: Capsule()
                    )
                    .foregroundStyle(isThisPlaying && previewer.activeTrack == .original ? StudioTheme.canvas : .primary)
                }
                .buttonStyle(.plain)
                .disabled(originalAudioURL == nil)

                Button {
                    selectedLineId = line.id
                    playLine(line, track: .backing, continuous: false)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isThisPlaying && previewer.activeTrack == .backing ? "stop.fill" : "music.note")
                            .font(.system(size: 9))
                        Text(L("伴奏"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isThisPlaying && previewer.activeTrack == .backing ? StudioTheme.amber : Color.white.opacity(0.08)),
                        in: Capsule()
                    )
                    .foregroundStyle(
                        isThisPlaying && previewer.activeTrack == .backing
                            ? StudioTheme.canvas
                            : (backingAudioURL == nil ? Color.white.opacity(0.35) : Color.primary)
                    )
                }
                .buttonStyle(.plain)
                .disabled(backingAudioURL == nil)

                Button {
                    selectedLineId = line.id
                    playLine(line, track: .original, continuous: true)
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(originalAudioURL == nil)
                .help(L("从本句开始连续播放检查衔接"))

                Spacer()

                // Syllable/character count comparison badge (always permissive!)
                if targetUnits > 0 {
                    let diff = filledUnits - targetUnits
                    let badgeColor: Color = filledUnits == 0
                        ? .secondary
                        : (diff == 0 ? .green : (abs(diff) <= 1 ? StudioTheme.amber : StudioTheme.accent))
                    Text(L("\(filledUnits) / \(targetUnits) 音节"))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.14), in: Capsule())
                } else if filledUnits > 0 {
                    Text(L("\(filledUnits) 字"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                // Rhyme badge
                if let rhyme {
                    let matchesOrig = (origRhyme != nil && rhyme == origRhyme)
                    Text(L("韵: \(rhyme)"))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(matchesOrig ? StudioTheme.amber : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .help(origRhyme.map { "原句尾韵：\($0)" } ?? "句尾韵脚提示")
                }

                // Reset single line to original or clear to slots
                if !line.originalText.isEmpty && line.editedText != line.originalText {
                    Button {
                        lineBinding.editedText.wrappedValue = line.originalText
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L("恢复本句原词"))
                }

                Button {
                    deleteLine(line.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(L("删除本句"))
            }

            // Original lyric reference line (with Hiragana reading hint for Japanese Kanji lines)
            if showReferenceOriginal && !line.originalText.isEmpty {
                let songIsJa = LyricistTextHelper.isJapaneseSong(lines.map(\.originalText))
                let kanaHint = LyricistTextHelper.japaneseKanaHint(line.originalText, assumeJapanese: songIsJa)
                Text(kanaHint != nil ? "原词：\(line.originalText)（\(kanaHint!)）" : "原词：\(line.originalText)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            // Interactive "_" syllable slot visualizer (shown in syllable mode or whenever syllable guide is present)
            if line.syllableCount > 0 && (sourceMode == .syllables || isSelected) {
                syllableSlotBar(targetCount: line.syllableCount, text: line.editedText)
            }

            // Editable lyric input field
            let slotHint = line.syllableCount > 0
                ? "\(String(repeating: "_ ", count: min(line.syllableCount, 18)).trimmingCharacters(in: .whitespaces))（参考 \(line.syllableCount) 音节，可多填或少填）"
                : "输入自填歌词…"
            TextField(slotHint, text: lineBinding.editedText)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(StudioTheme.canvas.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isSelected ? StudioTheme.accent.opacity(0.75) : Color.white.opacity(0.10), lineWidth: 1)
                )
                .focused($focusedLineId, equals: line.id)
                .onSubmit { focusNextLine(after: line.id) }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? StudioTheme.library : StudioTheme.library.opacity(0.62))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(isThisPlaying ? StudioTheme.accent : (isSelected ? StudioTheme.accent.opacity(0.45) : Color.white.opacity(0.06)), lineWidth: isThisPlaying ? 1.5 : 1)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedLineId = line.id
            focusedLineId = line.id
        }
    }

    /// Shows N crisp "_" slots that live-fill as the user types (also displays extra overflow gently).
    private func syllableSlotBar(targetCount: Int, text: String) -> some View {
        let tokens = LyricistTextHelper.displayTokens(text)
        let totalSlots = max(targetCount, tokens.count)
        return HorizontalWheelDragStrip(height: 24) {
            HStack(spacing: 4) {
                ForEach(0..<totalSlots, id: \.self) { idx in
                    let isOverflow = idx >= targetCount
                    let token = idx < tokens.count ? tokens[idx] : "_"
                    let isFilled = idx < tokens.count
                    Text(token)
                        .font(.system(size: 12, weight: isFilled ? .bold : .regular, design: .monospaced))
                        .foregroundStyle(
                            isOverflow ? StudioTheme.amber : (isFilled ? StudioTheme.ink : .secondary)
                        )
                        .frame(minWidth: 20, minHeight: 22)
                        .padding(.horizontal, token.count > 1 ? 4 : 0)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(
                                    isOverflow
                                        ? StudioTheme.amber.opacity(0.18)
                                        : (isFilled ? StudioTheme.accent.opacity(0.24) : StudioTheme.inset)
                                )
                        )
                }
            }
        }
        .frame(height: 24)
    }

    // MARK: - Bottom Action Bar

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if let banner = statusBanner {
                Text(banner)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StudioTheme.accent)
            } else {
                Text(L("共 \(lines.count) 句 · 名称："))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField(L("自填词版本名称"), text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
            }

            Spacer()

            Button(L("复制全文")) {
                let plain = lines.map(\.editedText).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(plain, forType: .string)
                flashStatus("已复制填词纯文本到剪贴板")
            }
            .disabled(lines.isEmpty)

            Button(L("导出 .lrc")) {
                exportLrcFile()
            }
            .disabled(lines.isEmpty)

            Button(L("另存为新版本")) {
                saveAsName = "自填词 \(versions.count + 1)"
                showSaveAsAlert = true
            }
            .disabled(lines.isEmpty)

            Button {
                saveDraft(asNew: false, customName: draftName, applyAndClose: true)
            } label: {
                Label(L("保存并应用到演唱台"), systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(StudioActionStyle())
            .disabled(lines.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers & Actions

    private var selectedLine: LyricistLineItem? {
        lines.first { $0.id == selectedLineId } ?? lines.first
    }

    private func loadInitialState() {
        versions = CustomLyricsStore.loadVersions(songKey: songKey)
        if let activeId = model.activeCustomLyricsId,
           let active = versions.first(where: { $0.id == activeId }) {
            openSavedVersion(active)
        } else if let first = versions.first {
            openSavedVersion(first)
        } else {
            draftName = "自填词 1"
            selectedVersionId = nil
            loadFromOriginalLyrics()
        }
    }

    private func triggerSyllableAnalysis(autoSwitchToSyllables: Bool, clearMatchingOriginals: Bool) {
        syllableAnalysisTask?.cancel()
        let gen = draftVersionGeneration
        syllableAnalysisTask = Task {
            await runSyllableAnalysis(
                autoSwitchToSyllables: autoSwitchToSyllables,
                clearMatchingOriginals: clearMatchingOriginals,
                expectedGeneration: gen
            )
        }
    }

    private func openSavedVersion(_ version: CustomLyricsVersion) {
        previewer.stop()
        syllableAnalysisTask?.cancel()
        syllableAnalysisTask = nil
        draftVersionGeneration = UUID()
        selectedVersionId = version.id
        draftName = version.name
        sourceMode = version.sourceMode
        let origLines = LyricistTextHelper.collapseBilingualLines(
            model.originalLyricsForLyricist.lines.map { ($0.time, $0.text) }
        )
        let savedText = CustomLyricsStore.readLrcText(songKey: songKey, version: version) ?? ""
        let parsed = (try? Lyrics.parse(savedText)) ?? .empty
        let dur = max(10, model.duration)
        lines = parsed.lines.enumerated().map { idx, item in
            let nextTime = idx + 1 < parsed.lines.count ? parsed.lines[idx + 1].time : max(item.time + 4.5, dur)
            let origMatch = origLines.min(by: { abs($0.timeSec - item.time) < abs($1.timeSec - item.time) })
            let origText = (origMatch != nil && abs(origMatch!.timeSec - item.time) < 1.5) ? origMatch!.text : ""
            return LyricistLineItem(
                timeSec: item.time,
                endSec: min(nextTime, item.time + 14.0),
                originalText: origText,
                editedText: item.text,
                syllableCount: 0
            )
        }
        selectedLineId = lines.first?.id
        if sourceMode == .syllables {
            // Preserve saved editedText verbatim (never wipe lines the user intentionally kept as original lyrics).
            triggerSyllableAnalysis(autoSwitchToSyllables: false, clearMatchingOriginals: false)
        }
    }

    private func loadFromOriginalLyrics(clearToSyllableSlots: Bool = false) {
        previewer.stop()
        let orig = LyricistTextHelper.collapseBilingualLines(
            model.originalLyricsForLyricist.lines.map { ($0.time, $0.text) }
        )
        let dur = max(10, model.duration)
        lines = orig.enumerated().map { idx, item in
            let nextTime = idx + 1 < orig.count ? orig[idx + 1].timeSec : max(item.timeSec + 4.5, dur)
            return LyricistLineItem(
                timeSec: item.timeSec,
                endSec: min(nextTime, item.timeSec + 14.0),
                originalText: item.text,
                editedText: clearToSyllableSlots ? "" : item.text,
                syllableCount: 0
            )
        }
        selectedLineId = lines.first?.id
    }

    private func applySourceModeTransition(to mode: LyricistSourceMode) {
        if mode == .syllables {
            for i in lines.indices {
                if !lines[i].originalText.isEmpty && lines[i].editedText == lines[i].originalText {
                    lines[i].editedText = ""
                }
            }
            if lines.allSatisfy({ $0.syllableCount == 0 }) {
                triggerSyllableAnalysis(autoSwitchToSyllables: false, clearMatchingOriginals: true)
            }
        } else {
            for i in lines.indices {
                if lines[i].editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !lines[i].originalText.isEmpty {
                    lines[i].editedText = lines[i].originalText
                }
            }
        }
    }

    private func runSyllableAnalysis(
        autoSwitchToSyllables: Bool = true,
        clearMatchingOriginals: Bool = true,
        expectedGeneration: UUID? = nil
    ) async {
        let gen = expectedGeneration ?? draftVersionGeneration
        // Scheme B: When original lyrics exist, derive exact cross-language syllable slots directly from the original lyrics
        // (zero acoustic error from vibrato, legato, or accompaniment bleed!). Fall back to acoustic segmentation only for lyrics-free songs.
        let hasOriginalLyrics = lines.contains { !LyricistTextHelper.stripNonSungAnnotations($0.originalText).isEmpty }
        if hasOriginalLyrics {
            let songIsJa = LyricistTextHelper.isJapaneseSong(lines.map(\.originalText))
            for i in lines.indices {
                let count = LyricistTextHelper.countSungUnits(lines[i].originalText, stripAnnotations: true, assumeJapanese: songIsJa)
                lines[i].syllableCount = count
                if count > 0 {
                    let span = max(0.4, lines[i].endSec - lines[i].timeSec)
                    let step = span / Double(count)
                    lines[i].syllableTimes = (0..<count).map { lines[i].timeSec + (Double($0) + 0.5) * step }
                } else {
                    lines[i].syllableTimes = []
                }
            }
            if autoSwitchToSyllables {
                sourceMode = .syllables
            }
            if clearMatchingOriginals {
                for i in lines.indices {
                    if !lines[i].originalText.isEmpty && lines[i].editedText == lines[i].originalText {
                        lines[i].editedText = ""
                    }
                }
            }
            let totalSyllables = lines.reduce(0) { $0 + $1.syllableCount }
            syllableSourceNote = "已按原版歌词精准拆解 \(lines.count) 句、共 \(totalSyllables) 个“_”音节槽（中/英/日/韩通用，可自由多填或少填）"
            return
        }

        // Fallback for pure audio with no LRC: auto-segment phrases and estimate syllables acoustically
        let audioTarget = isolatedVocalURL ?? originalAudioURL
        guard let url = audioTarget else {
            flashStatus("找不到原唱或干声音频，无法分析音节")
            return
        }
        let isIsolated = isolatedVocalURL != nil
        isAnalyzingSyllables = true
        defer { if draftVersionGeneration == gen { isAnalyzingSyllables = false } }
        let baseLines = lines.map { LyricLine(id: 0, time: $0.timeSec, text: $0.originalText) }
        let analyzed = await Task.detached(priority: .userInitiated) {
            await VocalSyllableAnalyzer.analyzeOrLoad(
                songKey: songKey,
                audioURL: url,
                isIsolatedVocal: isIsolated,
                existingLines: baseLines,
                songDurationSec: max(10, model.duration)
            )
        }.value

        guard !Task.isCancelled, draftVersionGeneration == gen else { return }
        guard !analyzed.isEmpty else {
            flashStatus("未检测到足够清晰的人声片段，可手动添加句子")
            return
        }

        if lines.isEmpty {
            lines = analyzed.map { item in
                LyricistLineItem(
                    timeSec: item.startSec,
                    endSec: item.endSec,
                    originalText: "",
                    editedText: "",
                    syllableCount: item.syllableCount,
                    syllableTimes: item.syllableTimes
                )
            }
            selectedLineId = lines.first?.id
        } else {
            for i in lines.indices where i < analyzed.count {
                lines[i].syllableCount = analyzed[i].syllableCount
                lines[i].syllableTimes = analyzed[i].syllableTimes
            }
        }
        if autoSwitchToSyllables {
            sourceMode = .syllables
        }
        let totalSyllables = lines.reduce(0) { $0 + $1.syllableCount }
        syllableSourceNote = "当前歌曲无原版歌词，已由原唱声学自动断句生成 \(lines.count) 句、共 \(totalSyllables) 个“_”音节槽（可自由多填或少填）"
    }

    private func playSelectedLine(track: LyricistAudioPreviewer.TrackKind, continuous: Bool) {
        guard let line = selectedLine else { return }
        playLine(line, track: track, continuous: continuous)
    }

    private func playLine(_ line: LyricistLineItem, track: LyricistAudioPreviewer.TrackKind, continuous: Bool) {
        let url = track == .backing ? backingAudioURL : originalAudioURL
        guard let url else {
            flashStatus(track == .backing ? "该歌曲尚未分离伴奏" : "原唱音频不可用")
            return
        }
        if model.isPlaying { model.togglePlayback() }
        previewer.playLine(
            lineId: line.id,
            startSec: max(0, line.timeSec - 0.08),
            endSec: max(line.timeSec + 0.6, line.endSec),
            url: url,
            track: track,
            continuous: continuous
        )
    }

    private func adjustLineTime(_ id: UUID, delta: Double) {
        guard let idx = lines.firstIndex(where: { $0.id == id }) else { return }
        lines[idx].timeSec = max(0, lines[idx].timeSec + delta)
        if lines[idx].endSec <= lines[idx].timeSec + 0.5 {
            lines[idx].endSec = lines[idx].timeSec + 3.0
        }
    }

    private func insertNewLineAfterSelected() {
        let insertIdx: Int
        let startSec: Double
        let endSec: Double
        if let sel = selectedLineId, let idx = lines.firstIndex(where: { $0.id == sel }) {
            insertIdx = idx + 1
            if idx + 1 < lines.count {
                let nextT = lines[idx + 1].timeSec
                let gap = nextT - lines[idx].timeSec
                if gap >= 0.04 {
                    // Place strictly between lines[idx] and lines[idx + 1] so LRC serialization never produces duplicate timestamps.
                    startSec = lines[idx].timeSec + gap * 0.5
                    lines[idx].endSec = startSec
                    endSec = nextT
                } else {
                    startSec = lines[idx].timeSec + 0.02
                    endSec = max(startSec + 0.4, nextT + 0.4)
                }
            } else {
                startSec = max(lines[idx].timeSec + 0.5, lines[idx].endSec)
                endSec = startSec + 3.5
            }
        } else {
            insertIdx = lines.count
            startSec = (lines.last?.endSec ?? 0)
            endSec = startSec + 3.5
        }
        let item = LyricistLineItem(
            timeSec: startSec,
            endSec: endSec,
            originalText: "",
            editedText: "",
            syllableCount: 0
        )
        lines.insert(item, at: insertIdx)
        selectedLineId = item.id
        focusedLineId = item.id
    }

    private func deleteLine(_ id: UUID) {
        if previewer.playingLineId == id {
            previewer.stop()
        }
        lines.removeAll { $0.id == id }
        if selectedLineId == id { selectedLineId = lines.first?.id }
    }

    private func focusNextLine(after id: UUID) {
        guard let idx = lines.firstIndex(where: { $0.id == id }), idx + 1 < lines.count else { return }
        let next = lines[idx + 1].id
        selectedLineId = next
        focusedLineId = next
    }

    private func saveDraft(asNew: Bool, customName: String, applyAndClose: Bool = false) {
        let lrcText = LyricistTextHelper.serializeLrc(lines: lines)
        do {
            let saved = try CustomLyricsStore.saveVersion(
                songKey: songKey,
                existingId: asNew ? nil : selectedVersionId,
                name: customName,
                sourceMode: sourceMode,
                lrcText: lrcText
            )
            versions = CustomLyricsStore.loadVersions(songKey: songKey)
            selectedVersionId = saved.id
            draftName = saved.name
            savedSnapshotSignature = currentDraftSignature
            model.applyCustomLyricsVersion(saved, songKey: songKey)
            flashStatus("已保存「\(saved.name)」（原版歌词完好保留）")
            if applyAndClose {
                previewer.stop()
                dismiss()
            }
        } catch {
            flashStatus("保存失败：\(error.localizedDescription)")
        }
    }

    private func deleteVersion(_ versionId: String) {
        previewer.stop()
        syllableAnalysisTask?.cancel()
        syllableAnalysisTask = nil
        draftVersionGeneration = UUID()
        do {
            versions = try CustomLyricsStore.deleteVersion(songKey: songKey, versionId: versionId)
            if model.activeCustomLyricsId == versionId {
                model.switchToOriginalLyrics()
            }
            if let next = versions.first {
                openSavedVersion(next)
            } else {
                selectedVersionId = nil
                draftName = "自填词 1"
                loadFromOriginalLyrics()
            }
            flashStatus("已删除该自填词版本")
        } catch {
            flashStatus("删除失败：\(error.localizedDescription)")
        }
    }

    private func exportLrcFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "lrc") ?? .plainText]
        panel.nameFieldStringValue = "\(model.songTitle)-\(draftName.isEmpty ? "自填词" : draftName).lrc"
        if panel.runModal() == .OK, let dest = panel.url {
            let lrcText = LyricistTextHelper.serializeLrc(lines: lines)
            do {
                try lrcText.write(to: dest, atomically: true, encoding: .utf8)
                flashStatus("已导出 LRC 文件")
            } catch {
                flashStatus("导出失败：\(error.localizedDescription)")
            }
        }
    }

    private func flashStatus(_ msg: String) {
        statusBanner = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if statusBanner == msg { statusBanner = nil }
        }
    }
}
