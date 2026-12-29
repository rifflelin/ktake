import CoreFoundation
import Foundation

struct LyricWord: Equatable {
    let time: Double
    let text: String
}

struct LyricLine: Identifiable, Equatable {
    var id: Int
    let time: Double
    let text: String
    var words: [LyricWord] = []
    var secondaryText: String? = nil
    var romaji: String? = nil
}

struct InterludeCue: Equatable {
    let nextLineText: String
    let remaining: Double
    let total: Double
    var progress: Double { total > 0 ? min(1, max(0, 1 - remaining / total)) : 0 }
}

enum LyricScriptMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case original = "original"
    case simplified = "simplified"
    case traditional = "traditional"

    static let defaultsKey = "ktake.lyricScriptMode"

    var id: String { rawValue }

    var next: LyricScriptMode {
        switch self {
        case .original: return .simplified
        case .simplified: return .traditional
        case .traditional: return .original
        }
    }

    var pillLabel: String {
        switch self {
        case .original: return "简/繁"
        case .simplified: return "简体"
        case .traditional: return "繁體"
        }
    }

    var settingsLabel: String {
        switch self {
        case .original: return "原文"
        case .simplified: return "简体"
        case .traditional: return "繁体"
        }
    }

    var helpText: String {
        switch self {
        case .original: return "切换中文歌词繁简（当前：原文）"
        case .simplified: return "切换中文歌词繁简（当前：简体）"
        case .traditional: return "切换中文歌词繁简（当前：繁体）"
        }
    }

    static func loadSaved(from defaults: UserDefaults = QAEnvironment.defaults) -> LyricScriptMode {
        guard let raw = defaults.string(forKey: defaultsKey),
              let mode = LyricScriptMode(rawValue: raw) else {
            return .original
        }
        return mode
    }

    func save(to defaults: UserDefaults = QAEnvironment.defaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

enum ChineseLyricScriptConverter {
    private static let s2tTransform = StringTransform("Simplified-Traditional")
    private static let s2tFallback = StringTransform("Hans-Hant")
    private static let t2sTransform = StringTransform("Traditional-Simplified")
    private static let t2sFallback = StringTransform("Hant-Hans")

    /// Targeted post-ICU phrase corrections for common Chinese lyric one-to-many words.
    /// Each pair keeps identical character count so verbatim word-level timestamps never drift.
    private static let s2tPostOverrides: [(String, String)] = [
        ("松開", "鬆開"), ("輕松", "輕鬆"), ("放松", "放鬆"), ("鬆手", "鬆手"), ("松手", "鬆手"),
        ("鐘情", "鍾情"), ("鐘愛", "鍾愛"),
        ("回蕩", "迴盪"), ("回響", "迴響"), ("輪回", "輪迴"),
        ("划過", "劃過"), ("划破", "劃破"), ("划開", "劃開"), ("划傷", "劃傷"), ("刻划", "刻劃"), ("計畫", "計畫"), ("計劃", "計畫"),
        ("奇跡", "奇蹟"), ("古跡", "古蹟"), ("足跡", "足跡"), ("痕跡", "痕跡"), ("蹤跡", "蹤跡"),
        ("發絲", "髮絲"), ("白發", "白髮"), ("黑發", "黑髮"), ("長發", "長髮"), ("秀發", "秀髮"),
        ("短發", "短髮"), ("捲發", "捲髮"), ("卷發", "捲髮"), ("金發", "金髮"), ("發梢", "髮梢"),
        ("干枯", "乾枯"), ("干涸", "乾涸"), ("風干", "風乾"), ("擦干", "擦乾"), ("淚干", "淚乾"),
        ("哭干", "哭乾"), ("干杯", "乾杯"), ("干脆", "乾脆"), ("餅干", "餅乾"), ("晾干", "晾乾"),
        ("心里", "心裡"), ("眼里", "眼裡"), ("夢里", "夢裡"), ("風里", "風裡"), ("雨里", "雨裡"),
        ("懷里", "懷裡"), ("夜里", "夜裡"), ("手里", "手裡"), ("這里", "這裡"), ("那里", "那裡"),
        ("哪里", "哪裡"), ("屋里", "屋裡"), ("城里", "城裡"), ("霧里", "霧裡"), ("水里", "水裡"),
        ("海里", "海裡"), ("雲里", "雲裡"), ("暗里", "暗裡"), ("里頭", "裡頭"), ("里面", "裡面"),
        ("回复", "回覆"), ("反復", "反覆"), ("余音", "餘音"),
        ("台風", "颱風"), ("只言片語", "隻言片語"),
        ("卷起", "捲起"), ("席卷", "席捲"), ("手表", "手錶"), ("鐘表", "鐘錶"),
        ("太後", "太后"), ("皇後", "皇后"), ("王後", "王后"), ("天後", "天后"), ("後宮", "後宮")
    ]

    private static let t2sPostOverrides: [(String, String)] = [
        ("迴盪", "回荡"), ("迴響", "回响"), ("輪迴", "轮回"),
        ("奇蹟", "奇迹"), ("古蹟", "古迹"), ("痕跡", "痕迹"), ("足跡", "足迹"), ("蹤跡", "踪迹"),
        ("計畫", "计划"), ("回覆", "回复"), ("反覆", "反复"),
        ("裡", "里"), ("裏", "里"), ("臺", "台"), ("著", "着")
    ]

    private static let t2sKeepZhuoWords: [(String, String)] = [
        ("著名", "著名"), ("著作", "著作"), ("显著", "显著"), ("原著", "原著"),
        ("名著", "名著"), ("土著", "土著"), ("执著", "执着"), ("编著", "编著"),
        ("著称", "著称"), ("著述", "著述"), ("论著", "论著"), ("译著", "译著")
    ]

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0x4E00...0x9FFF).contains(s.value)
                || (0x3400...0x4DBF).contains(s.value)
                || (0xF900...0xFAFF).contains(s.value)
        }
    }

    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    static func isConvertibleChineseSecondary(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return containsCJK(text) && !containsKana(text)
    }

    static func convert(_ text: String, to mode: LyricScriptMode) -> String {
        guard mode != .original, !text.isEmpty, containsCJK(text) else { return text }
        switch mode {
        case .original:
            return text
        case .traditional:
            var out = text.applyingTransform(s2tTransform, reverse: false)
                ?? text.applyingTransform(s2tFallback, reverse: false)
                ?? text
            for (from, to) in s2tPostOverrides where from != to && out.contains(from) {
                out = out.replacingOccurrences(of: from, with: to)
            }
            return out
        case .simplified:
            var out = text.applyingTransform(t2sTransform, reverse: false)
                ?? text.applyingTransform(t2sFallback, reverse: false)
                ?? text
            // Protect legitimate "著" words (e.g. 著名/著作) before mapping residual 著 -> 着
            var placeholders: [(String, String)] = []
            if out.contains("著") {
                for (idx, pair) in t2sKeepZhuoWords.enumerated() where out.contains(pair.0) {
                    let token = "\u{E000}\(idx)\u{E001}"
                    out = out.replacingOccurrences(of: pair.0, with: token)
                    placeholders.append((token, pair.1))
                }
            }
            for (from, to) in t2sPostOverrides where from != to && out.contains(from) {
                out = out.replacingOccurrences(of: from, with: to)
            }
            for (token, restored) in placeholders {
                out = out.replacingOccurrences(of: token, with: restored)
            }
            return out
        }
    }

    static func convertWords(_ words: [LyricWord], to mode: LyricScriptMode) -> [LyricWord] {
        guard mode != .original, !words.isEmpty else { return words }
        let joined = words.map(\.text).joined()
        let convertedJoined = convert(joined, to: mode)
        if convertedJoined.count == joined.count {
            var result: [LyricWord] = []
            result.reserveCapacity(words.count)
            var cursor = convertedJoined.startIndex
            for word in words {
                let len = word.text.count
                let next = convertedJoined.index(cursor, offsetBy: len)
                result.append(LyricWord(time: word.time, text: String(convertedJoined[cursor..<next])))
                cursor = next
            }
            return result
        }
        return words.map { LyricWord(time: $0.time, text: convert($0.text, to: mode)) }
    }
}

struct Lyrics {
    let lines: [LyricLine]
    let isJapanese: Bool
    let hasAnnotations: Bool
    let hasChineseLyrics: Bool
    static let empty = Lyrics(lines: [], isJapanese: false)

    init(lines: [LyricLine], isJapanese: Bool? = nil) {
        self.lines = lines
        let ja = isJapanese ?? JapaneseRomajiHelper.isJapaneseSong(lines.map(\.text))
        self.isJapanese = ja
        self.hasAnnotations = ja || lines.contains { !($0.secondaryText ?? "").isEmpty || !($0.romaji ?? "").isEmpty }
        if ja {
            self.hasChineseLyrics = lines.contains { ChineseLyricScriptConverter.isConvertibleChineseSecondary($0.secondaryText) }
        } else {
            self.hasChineseLyrics = lines.contains {
                ChineseLyricScriptConverter.containsCJK($0.text)
                    || ChineseLyricScriptConverter.isConvertibleChineseSecondary($0.secondaryText)
            }
        }
    }

    func converted(to mode: LyricScriptMode) -> Lyrics {
        guard mode != .original, !lines.isEmpty, hasChineseLyrics else { return self }
        let transformed: [LyricLine] = lines.map { line in
            let newSecondary: String? = ChineseLyricScriptConverter.isConvertibleChineseSecondary(line.secondaryText)
                ? ChineseLyricScriptConverter.convert(line.secondaryText!, to: mode)
                : line.secondaryText
            if isJapanese {
                return LyricLine(
                    id: line.id,
                    time: line.time,
                    text: line.text,
                    words: line.words,
                    secondaryText: newSecondary,
                    romaji: line.romaji
                )
            }
            let newWords = ChineseLyricScriptConverter.convertWords(line.words, to: mode)
            let newText: String
            if !newWords.isEmpty && line.words.map(\.text).joined().trimmingCharacters(in: .whitespaces) == line.text {
                newText = newWords.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            } else {
                newText = ChineseLyricScriptConverter.convert(line.text, to: mode)
            }
            return LyricLine(
                id: line.id,
                time: line.time,
                text: newText,
                words: newWords,
                secondaryText: newSecondary,
                romaji: line.romaji
            )
        }
        return Lyrics(lines: transformed, isJapanese: isJapanese)
    }

    static func readText(from url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let encodingGB18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let unicodeBOM = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
        if unicodeBOM, let text = String(data: data, encoding: .utf16) {
            return text
        }
        // Detect BOM-less UTF-16LE / UTF-16BE (e.g. Windows Notepad UTF-16 LRC without BOM: "[00:" -> 5B 00 30 00 ...)
        if data.count >= 4, data.count % 2 == 0 {
            let sampleCount = min(data.count, 64)
            var evenZeros = 0
            var oddZeros = 0
            for i in stride(from: 0, to: sampleCount, by: 2) {
                if data[i] == 0 { evenZeros += 1 }
                if data[i + 1] == 0 { oddZeros += 1 }
            }
            let pairs = sampleCount / 2
            if oddZeros >= max(2, pairs / 3) && oddZeros > evenZeros * 3,
               let text = String(data: data, encoding: .utf16LittleEndian) {
                return text
            }
            if evenZeros >= max(2, pairs / 3) && evenZeros > oddZeros * 3,
               let text = String(data: data, encoding: .utf16BigEndian) {
                return text
            }
        }
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: String.Encoding(rawValue: encodingGB18030)) else {
            throw AppFailure(message: "无法读取歌词编码，请保存为 UTF-8 的 LRC 文件。")
        }
        return text
    }

    static func parse(_ source: String) throws -> Lyrics {
        let stamp = try NSRegularExpression(pattern: #"\[(\d{1,6}):([0-5]?\d)(?:[\.:](\d{1,3}))?\]"#)
        let offsetTag = try NSRegularExpression(pattern: #"(?i)\[offset:\s*([+-]?\d+)\s*\]"#)
        let wordStamp = try NSRegularExpression(pattern: #"<(\d{1,6}):([0-5]?\d)(?:[\.:](\d{1,3}))?>"#)
        let source = source.replacingOccurrences(of: "\u{feff}", with: "")
        let wholeRange = NSRange(source.startIndex..., in: source)
        var offset = 0.0
        if let match = offsetTag.firstMatch(in: source, range: wholeRange), let range = Range(match.range(at: 1), in: source) {
            offset = (Double(source[range]) ?? 0) / 1000
        }
        func parseStampTime(_ match: NSTextCheckingResult, in text: String) -> Double? {
            func number(_ group: Int) -> String {
                Range(match.range(at: group), in: text).map { String(text[$0]) } ?? ""
            }
            guard let minutes = Double(number(1)), let seconds = Double(number(2)) else { return nil }
            let fraction = number(3)
            let decimal = fraction.isEmpty ? 0 : (Double(fraction) ?? 0) / pow(10, Double(fraction.count))
            return minutes * 60 + seconds + decimal + offset
        }

        let normalizedSource = source.contains("\\n")
            ? source.replacingOccurrences(of: #"\\r\\n|\\n(?=\s*\[)"#, with: "\n", options: .regularExpression)
            : source
        var entries: [(time: Double, text: String, words: [LyricWord], order: Int)] = []
        for raw in normalizedSource.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let range = NSRange(line.startIndex..., in: line)
            let matches = stamp.matches(in: line, range: range)
            guard !matches.isEmpty else { continue }

            // Distinguish inline bracketed verbatim timestamps (e.g. Kugou/QQ/Netease `[00:01.00]是[00:01.30]怎[00:01.80]`),
            // squashed single-line multi-line LRC (`[00:01.00]第一句[00:05.00]第二句...`),
            // and repeated leading chorus timestamps (`[00:04][00:07]再唱`).
            let hasInlineTextBetweenTags: Bool = {
                guard matches.count >= 2 else { return false }
                for i in 0..<(matches.count - 1) {
                    guard let aEnd = Range(matches[i].range, in: line)?.upperBound,
                          let bStart = Range(matches[i + 1].range, in: line)?.lowerBound else { continue }
                    if !line[aEnd..<bStart].trimmingCharacters(in: .whitespaces).isEmpty {
                        return true
                    }
                }
                return false
            }()

            if hasInlineTextBetweenTags {
                var segs: [(time: Double, raw: String, trimmed: String)] = []
                for i in matches.indices {
                    guard let t = parseStampTime(matches[i], in: line),
                          let start = Range(matches[i].range, in: line)?.upperBound else { continue }
                    let end = (i + 1 < matches.count)
                        ? (Range(matches[i + 1].range, in: line)?.lowerBound ?? line.endIndex)
                        : line.endIndex
                    let seg = String(line[start..<end])
                    segs.append((t, seg, seg.trimmingCharacters(in: .whitespaces)))
                }
                let nonEmpty = segs.filter { !$0.trimmed.isEmpty }
                let totalDuration = segs.count >= 2 ? (segs.last!.time - segs.first!.time) : 0
                let combinedLen = nonEmpty.reduce(0) { $0 + $1.trimmed.count }
                let avgSegLen = nonEmpty.isEmpty ? 0.0 : Double(combinedLen) / Double(nonEmpty.count)
                let longSegCount = nonEmpty.filter { $0.trimmed.count >= 8 }.count
                var maxGap = 0.0
                var largeGapCount = 0
                if nonEmpty.count >= 2 {
                    for i in 0..<(nonEmpty.count - 1) {
                        let gap = nonEmpty[i + 1].time - nonEmpty[i].time
                        if gap > maxGap { maxGap = gap }
                        if gap >= 2.0 { largeGapCount += 1 }
                    }
                }
                let isSquashedMultiLine = nonEmpty.count >= 2 && (
                    totalDuration > 20.0 ||
                    combinedLen > 80 ||
                    (avgSegLen >= 5.0 && (maxGap >= 1.5 || nonEmpty.count >= 3)) ||
                    longSegCount >= 2 ||
                    (largeGapCount >= 2 && avgSegLen >= 3.0)
                )

                if isSquashedMultiLine {
                    var pendingTimes: [Double] = []
                    for seg in segs {
                        if seg.trimmed.isEmpty {
                            pendingTimes.append(seg.time)
                        } else {
                            let times = pendingTimes.isEmpty ? [seg.time] : (pendingTimes + [seg.time])
                            pendingTimes.removeAll()
                            let cleanText = wordStamp.stringByReplacingMatches(in: seg.trimmed, range: NSRange(seg.trimmed.startIndex..., in: seg.trimmed), withTemplate: "")
                            let parsedWords = times.count == 1 ? parseWords(seg.trimmed, regex: wordStamp, offset: offset) : []
                            for t in times {
                                entries.append((t, cleanText, parsedWords, entries.count))
                            }
                        }
                    }
                    for t in pendingTimes {
                        entries.append((t, "", [], entries.count))
                    }
                    continue
                }

                guard let lineTime = segs.first?.time else { continue }
                var words: [LyricWord] = []
                var combined = ""
                for seg in segs where !seg.raw.isEmpty {
                    words.append(LyricWord(time: seg.time, text: seg.raw))
                    combined += seg.raw
                }
                let cleanText = combined.trimmingCharacters(in: .whitespaces)
                entries.append((lineTime, cleanText, words, entries.count))
                continue
            }

            guard let last = matches.last, let end = Range(last.range, in: line)?.upperBound else { continue }
            let rawText = String(line[end...]).trimmingCharacters(in: .whitespaces)
            let cleanText = wordStamp.stringByReplacingMatches(in: rawText, range: NSRange(rawText.startIndex..., in: rawText), withTemplate: "")
            let parsedWords = matches.count == 1 ? parseWords(rawText, regex: wordStamp, offset: offset) : []
            for match in matches {
                guard let lineTime = parseStampTime(match, in: line) else { continue }
                entries.append((lineTime, cleanText, parsedWords, entries.count))
            }
        }
        guard !entries.isEmpty else { throw AppFailure(message: "没有找到带时间戳的歌词。请导入 LRC 文件，例如 [00:12.50]这一句歌词。") }
        entries.sort { $0.time == $1.time ? $0.order < $1.order : $0.time < $1.time }
        var lines: [LyricLine] = []
        for entry in entries {
            if let last = lines.last, abs(last.time - entry.time) < 0.005 {
                if last.text.isEmpty && !entry.text.isEmpty {
                    lines[lines.count - 1] = LyricLine(
                        id: last.id,
                        time: last.time,
                        text: entry.text,
                        words: entry.words,
                        secondaryText: last.secondaryText
                    )
                } else if !entry.text.isEmpty && last.text != entry.text && last.secondaryText != entry.text {
                    let mergedSub = last.secondaryText.map { "\($0) · \(entry.text)" } ?? entry.text
                    lines[lines.count - 1] = LyricLine(
                        id: last.id,
                        time: last.time,
                        text: last.text,
                        words: last.words,
                        secondaryText: mergedSub
                    )
                }
            } else {
                lines.append(LyricLine(id: lines.count, time: entry.time, text: entry.text, words: entry.words))
            }
        }
        // Split inline dual-line lyrics (e.g. "原文 / 注音", "原文｜译文", "原文 (jyutping)") into top + bottom stacked lines
        for i in lines.indices {
            guard lines[i].secondaryText == nil, !lines[i].text.isEmpty else { continue }
            if let split = LyricBilingualSplitter.split(lines[i].text) {
                let keepWords = lines[i].words.map(\.text).joined() == split.primary ? lines[i].words : []
                lines[i] = LyricLine(
                    id: lines[i].id,
                    time: lines[i].time,
                    text: split.primary,
                    words: keepWords,
                    secondaryText: split.secondary
                )
            }
        }
        // Detect Japanese song and precompute Romaji per line once at parse time
        let songIsJapanese = JapaneseRomajiHelper.isJapaneseSong(lines.map(\.text))
        if songIsJapanese {
            for i in lines.indices {
                guard !lines[i].text.isEmpty else { continue }
                if let roma = JapaneseRomajiHelper.romaji(for: lines[i].text, existingSecondary: lines[i].secondaryText) {
                    lines[i].romaji = roma
                }
            }
        }
        return Lyrics(lines: lines, isJapanese: songIsJapanese)
    }

    private static func parseWords(_ rawText: String, regex: NSRegularExpression, offset: Double) -> [LyricWord] {
        let matches = regex.matches(in: rawText, range: NSRange(rawText.startIndex..., in: rawText))
        guard !matches.isEmpty else { return [] }
        var result: [LyricWord] = []
        for i in matches.indices {
            let match = matches[i]
            func number(_ group: Int) -> String {
                Range(match.range(at: group), in: rawText).map { String(rawText[$0]) } ?? ""
            }
            guard let minutes = Double(number(1)), let seconds = Double(number(2)),
                  let tagRange = Range(match.range, in: rawText) else { continue }
            let fraction = number(3)
            let decimal = fraction.isEmpty ? 0 : (Double(fraction) ?? 0) / pow(10, Double(fraction.count))
            let wordTime = minutes * 60 + seconds + decimal + offset
            let textEnd = i + 1 < matches.count ? (Range(matches[i + 1].range, in: rawText)?.lowerBound ?? rawText.endIndex) : rawText.endIndex
            let segment = String(rawText[tagRange.upperBound..<textEnd])
            if !segment.isEmpty {
                result.append(LyricWord(time: wordTime, text: segment))
            }
        }
        return result
    }

    /// Last line at or before the playback time, including when seeking backwards.
    func index(at seconds: Double) -> Int? {
        guard seconds.isFinite, !lines.isEmpty else { return nil }
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].time <= seconds { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    /// Smooth 0...1 singing progress for a line, using word timestamps when present.
    func lineProgress(at seconds: Double, lineIndex: Int, songDuration: Double) -> Double {
        guard seconds.isFinite, lines.indices.contains(lineIndex) else { return 0 }
        let line = lines[lineIndex]
        guard !line.text.isEmpty else { return 0 }
        let nextTime = lineIndex + 1 < lines.count ? lines[lineIndex + 1].time : max(line.time + 4.0, songDuration)
        if !line.words.isEmpty {
            let totalChars = max(1, line.words.reduce(0) { $0 + $1.text.count })
            if seconds < line.words[0].time { return 0 }
            var completedChars = 0
            for i in line.words.indices {
                let word = line.words[i]
                let wordEnd: Double
                if i + 1 < line.words.count {
                    wordEnd = max(word.time + 0.05, line.words[i + 1].time)
                } else {
                    let cap = min(nextTime, word.time + max(0.35, Double(word.text.count) * 0.45))
                    wordEnd = max(word.time + 0.12, cap)
                }
                if seconds < wordEnd {
                    let local = min(1, max(0, (seconds - word.time) / (wordEnd - word.time)))
                    return min(1, (Double(completedChars) + local * Double(word.text.count)) / Double(totalChars))
                }
                completedChars += word.text.count
            }
            return 1
        }
        let rawSpan = max(0.35, nextTime - line.time)
        let estimatedCap = max(2.8, min(9.5, Double(max(line.text.count, 4)) * 0.42))
        let span = rawSpan > estimatedCap + 2.5 ? estimatedCap : max(0.35, rawSpan * 0.94)
        return min(1, max(0, (seconds - line.time) / span))
    }

    /// Returns a countdown cue during intros, explicit interludes, or long silent gaps before the next vocal line.
    func interludeCue(at seconds: Double, currentIndex: Int?) -> InterludeCue? {
        guard seconds.isFinite, !lines.isEmpty else { return nil }
        if let idx = currentIndex, !lines.indices.contains(idx) { return nil }
        let searchStart = currentIndex.map { $0 + 1 } ?? 0
        guard searchStart < lines.count,
              let nextIndex = lines[searchStart...].firstIndex(where: { !$0.text.isEmpty }) else { return nil }
        let next = lines[nextIndex]
        let remaining = next.time - seconds
        guard remaining > 0.04 else { return nil }
        if currentIndex == nil {
            guard next.time >= 1.5 else { return nil }
            return InterludeCue(nextLineText: next.text, remaining: remaining, total: max(1.5, next.time))
        }
        let current = lines[currentIndex!]
        if current.text.isEmpty {
            let total = next.time - current.time
            guard total >= 1.5 else { return nil }
            return InterludeCue(nextLineText: next.text, remaining: remaining, total: total)
        }
        let gap = next.time - current.time
        let estimatedCap = max(2.8, min(9.5, Double(max(current.text.count, 4)) * 0.42))
        if gap >= estimatedCap + 3.0, seconds >= current.time + estimatedCap, remaining <= 5.0 {
            let window = min(5.0, gap - estimatedCap)
            return InterludeCue(nextLineText: next.text, remaining: remaining, total: max(1.0, window))
        }
        return nil
    }
}

// MARK: - Inline Bilingual / Phonetic Line Splitter (Stacked 2-Line Lyrics)

enum LyricBilingualSplitter {
    private static let creditPrefixes: [String] = [
        "作词", "作曲", "编曲", "词曲", "演唱", "歌手", "原唱", "翻唱",
        "制作", "监制", "混音", "母带", "录音", "和声", "吉他", "贝斯", "钢琴", "出品", "发行",
        "词：", "曲：", "词:", "曲:", "詞：", "曲：", "作詞", "編曲", "製作", "監製",
        "lyrics", "composer", "arranger", "written by", "produced by", "mixed by", "vocal"
    ]

    private static let speakerTags: Set<String> = [
        "男", "女", "合", "合唱", "和声", "伴唱", "独白", "念白", "间奏", "前奏", "尾奏", "rap", "chorus", "verse"
    ]

    private static func isCreditLine(_ s: String) -> Bool {
        let low = s.lowercased().trimmingCharacters(in: .whitespaces)
        if low.contains("http://") || low.contains("https://") { return true }
        for p in creditPrefixes {
            if low.hasPrefix(p) { return true }
        }
        return false
    }

    private static func hasCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    private static func hasKana(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    private static func hasHangul(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
    }

    private static func hasLatin(_ s: String) -> Bool {
        s.unicodeScalars.contains { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }
    }

    private static func isDigitsOrPunct(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { !CharacterSet.letters.contains($0) }
    }

    private static func cjkCount(_ s: String) -> Int {
        s.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }.count
    }

    /// Splits a single lyric line that combines main lyrics + phonetic/translation with inline delimiters
    /// (e.g. `拦路雨偏似雪花 / laan4 lou6 jyu5...`, `原文｜译文`, `原文【注音】`, `原文 (jyutping)`).
    static func split(_ raw: String) -> (primary: String, secondary: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 5, !isCreditLine(s) else { return nil }

        // 1. Explicit dual-line separators: " // ", "｜", " | ", " / ", " ／ ", "　/　"
        let explicitSeps = [" // ", "｜", " | ", " / ", " ／ ", "\u{3000}/\u{3000}"]
        for sep in explicitSeps {
            if let range = s.range(of: sep) {
                let left = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let right = String(s[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if isValidExplicitPair(left, right) {
                    return (left, right)
                }
            }
        }

        // 2. Compact single slash "/" or "／" (without surrounding spaces)
        for ch in ["/", "／"] {
            let parts = s.components(separatedBy: ch)
            if parts.count == 2 {
                let left = parts[0].trimmingCharacters(in: .whitespaces)
                let right = parts[1].trimmingCharacters(in: .whitespaces)
                if isValidCompactSlashPair(left, right) {
                    return (left, right)
                }
            }
        }

        // 3. Trailing fullwidth bracket annotation `原文【注音/译文】`
        if s.hasSuffix("】"), let openIdx = s.lastIndex(of: "【") {
            let left = String(s[..<openIdx]).trimmingCharacters(in: .whitespaces)
            let inner = String(s[s.index(after: openIdx)..<s.index(before: s.endIndex)]).trimmingCharacters(in: .whitespaces)
            if left.count >= 2 && inner.count >= 3 && !speakerTags.contains(inner.lowercased()) && !isDigitsOrPunct(inner) {
                return (left, inner)
            }
        }

        // 4. Trailing cross-script parenthesized phonetic/translation `拦路雨偏似雪花 (laan4 lou6...)` or `Hello world (你好世界)`
        let parenPairs: [(Character, Character)] = [("(", ")"), ("（", "）")]
        for (openCh, closeCh) in parenPairs {
            if s.hasSuffix(String(closeCh)), let openIdx = s.lastIndex(of: openCh) {
                let left = String(s[..<openIdx]).trimmingCharacters(in: .whitespaces)
                let inner = String(s[s.index(after: openIdx)..<s.index(before: s.endIndex)]).trimmingCharacters(in: .whitespaces)
                guard left.count >= 2, inner.count >= 4, !speakerTags.contains(inner.lowercased()), !isDigitsOrPunct(inner) else { continue }
                let leftHasAsian = hasCJK(left) || hasKana(left) || hasHangul(left)
                let innerHasAsian = hasCJK(inner) || hasKana(inner) || hasHangul(inner)
                let leftHasLat = hasLatin(left)
                let innerHasLat = hasLatin(inner)
                // Cross-script: e.g. CJK/Kana/Hangul + Latin phonetic (len >= 6), or Latin + CJK translation (len >= 4)
                if (leftHasAsian && !leftHasLat && innerHasLat && !innerHasAsian && inner.count >= 6)
                    || (leftHasLat && !leftHasAsian && innerHasAsian && !innerHasLat && inner.count >= 4) {
                    return (left, inner)
                }
            }
        }

        return nil
    }

    private static func isValidExplicitPair(_ left: String, _ right: String) -> Bool {
        guard left.count >= 2, right.count >= 2 else { return false }
        guard !isDigitsOrPunct(left), !isDigitsOrPunct(right) else { return false }
        let lowLeft = left.lowercased()
        if speakerTags.contains(lowLeft) || speakerTags.contains(right.lowercased()) { return false }
        if lowLeft == "词" || lowLeft == "曲" || lowLeft == "词曲" || lowLeft == "作词" || lowLeft == "作曲" { return false }
        let bothAsciiOnly = !hasCJK(left) && !hasKana(left) && !hasHangul(left)
            && !hasCJK(right) && !hasKana(right) && !hasHangul(right)
        if bothAsciiOnly {
            // Avoid splitting short English phrases like "Yes / No" unless it looks like a full phrase pair
            return (left.contains(" ") || right.contains(" ")) && (left.count + right.count >= 12)
        }
        return true
    }

    private static func isValidCompactSlashPair(_ left: String, _ right: String) -> Bool {
        guard left.count >= 3, right.count >= 3 else { return false }
        guard !isDigitsOrPunct(left), !isDigitsOrPunct(right) else { return false }
        let lowLeft = left.lowercased()
        if speakerTags.contains(lowLeft) || speakerTags.contains(right.lowercased()) { return false }
        let leftCJK = hasCJK(left), rightCJK = hasCJK(right)
        let leftKanaOrHangul = hasKana(left) || hasHangul(left)
        let rightKanaOrHangul = hasKana(right) || hasHangul(right)
        let leftLat = hasLatin(left), rightLat = hasLatin(right)

        // Different scripts: e.g. CJK/Kana/Hangul + Latin phonetic, Kana/Hangul + CJK translation, Latin + CJK
        if (leftCJK || leftKanaOrHangul) && !leftLat && rightLat && !rightCJK && !rightKanaOrHangul { return true }
        if leftLat && !leftCJK && !leftKanaOrHangul && (rightCJK || rightKanaOrHangul) { return true }
        if leftKanaOrHangul && rightCJK && !rightKanaOrHangul { return true }

        // Parallel CJK-CJK (e.g. Cantonese original / Mandarin homophone phonetic like "拦路雨偏似雪花/兰路雨偏似雪花")
        let lc = cjkCount(left), rc = cjkCount(right)
        if lc >= 4 && rc >= 4 {
            let ratio = Double(min(lc, rc)) / Double(max(lc, rc))
            if ratio >= 0.55 { return true }
        }
        return false
    }
}

// MARK: - Japanese Automatic Romaji Generator (Apple Morphological Analyzer + Hepburn)

enum JapaneseRomajiHelper {
    private static func isKanaScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x309F).contains(scalar.value) || (0x30A0...0x30FF).contains(scalar.value)
    }

    private static func isKanjiScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) || scalar.value == 0x3005
    }

    static func hasJapaneseKana(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isKanaScalar)
    }

    static func isJapaneseSong(_ texts: [String]) -> Bool {
        let nonEmpty = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let kanaLines = nonEmpty.filter { hasJapaneseKana($0) }.count
        return kanaLines >= 2 || Double(kanaLines) / Double(nonEmpty.count) >= 0.2
    }

    /// Returns true if `secondary` already appears to be pure Latin romaji (so we don't duplicate auto-romaji).
    static func isLikelyLatinRomaji(_ text: String?) -> Bool {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        let hasNonLatinScript = raw.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
                || (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
        }
        if hasNonLatinScript { return false }
        return raw.unicodeScalars.contains { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }
    }

    private static let glueSuffixes: Set<String> = [
        "た", "て", "った", "って", "っ", "ッ", "ん", "ン",
        "んで", "んだ", "いで", "いだ",
        "てる", "でる", "てた", "でた", "ている", "でいる", "てい", "でい",
        "ば", "ら", "れ", "れる", "られ", "られる", "ない", "なく", "なかっ", "ぬ",
        "ます", "まし", "ません", "ました",
        "ちゃう", "じゃう", "ちゃっ", "じゃっ", "たい", "たく", "そう", "さ", "み",
        "く", "かっ", "かった", "くて", "すぎ", "すぎる"
    ]

    private static let standaloneParticles: Set<String> = [
        "の", "に", "を", "は", "が", "も", "で", "と", "へ", "や", "か", "よ", "ね"
    ]

    private static let guVerbIStems: Set<String> = [
        "紡い", "繋い", "泳い", "急い", "注い", "脱い", "研い", "騒い",
        "稼い", "仰い", "防い", "凌い", "塞い", "嗅い", "剥い", "揺らい", "傾い", "和らい"
    ]

    /// Fallback readings for rare/literary J-Pop Kanji when CFStringTokenizer leaves a character untranscribed.
    private static let fallbackKanjiReadings: [Character: String] = [
        "儚": "はかな", "煌": "きら", "辿": "たど", "繋": "つな", "眩": "まぶ", "褪": "あ",
        "滲": "にじ", "零": "こぼ", "囁": "ささや", "佇": "たたず", "罵": "ば", "刹": "せつ",
        "絆": "きずな", "紡": "つむ", "綴": "つづ", "掠": "かす", "掴": "つか", "覗": "のぞ",
        "呟": "つぶや", "歪": "ゆが", "軋": "きし", "疼": "うず", "綻": "ほころ", "慄": "おのの",
        "縋": "すが", "彷": "さまよ", "徨": "さまよ", "翳": "かげ", "凪": "なぎ", "凛": "りん",
        "遥": "はる", "燦": "さん", "脆": "もろ", "艶": "つや", "濡": "ぬ", "溢": "あふ",
        "揺": "ゆ", "癒": "いや", "躊": "ちゅう", "躇": "ちょ", "曖": "あい", "昧": "まい",
        "憂": "うれ", "鬱": "うつ", "醒": "さ", "蒼": "あお", "碧": "あお", "紅": "くれない",
        "茜": "あかね", "琥": "こ", "珀": "はく", "霞": "かすみ", "靄": "もや", "栞": "しおり"
    ]

    private static let attachPunctChars: Set<Character> = [
        "?", "!", ".", ",", ";", ":", ")", "）", "」", "』", "】"
    ]

    private static func latinToHiragana(_ latin: String) -> String {
        let prepped = latin
            .replacingOccurrences(of: "~tsu", with: "っ", options: .caseInsensitive)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "n'", with: "ん", options: .caseInsensitive)
            .replacingOccurrences(of: "'", with: "")
        let mutable = NSMutableString(string: prepped)
        CFStringTransform(mutable, nil, kCFStringTransformLatinHiragana, false)
        return (mutable as String)
            .replacingOccurrences(of: "\u{2019}", with: "")
            .replacingOccurrences(of: "'", with: "")
    }

    private static func transcribeSingleKanji(_ ch: Character, locale: CFLocale) -> String {
        if let mapped = fallbackKanjiReadings[ch] { return mapped }
        let s = String(ch) as CFString
        let tok = CFStringTokenizerCreate(kCFAllocatorDefault, s, CFRangeMake(0, CFStringGetLength(s)), kCFStringTokenizerUnitWord, locale)
        if CFStringTokenizerAdvanceToNextToken(tok) != [],
           let latin = CFStringTokenizerCopyCurrentTokenAttribute(tok, kCFStringTokenizerAttributeLatinTranscription) as? String,
           !latin.isEmpty {
            let hira = latinToHiragana(latin)
            if !hira.unicodeScalars.contains(where: isKanjiScalar) { return hira }
        }
        return String(ch)
    }

    private static func resolveRemainingKanji(_ text: String, lastKanjiKana: String, locale: CFLocale) -> String {
        guard text.unicodeScalars.contains(where: isKanjiScalar) else { return text }
        var out = ""
        var prevKana = lastKanjiKana
        for ch in text {
            if ch == "々" {
                out += prevKana.isEmpty ? "々" : prevKana
            } else if ch.unicodeScalars.contains(where: isKanjiScalar) {
                let r = transcribeSingleKanji(ch, locale: locale)
                out += r
                if !r.unicodeScalars.contains(where: isKanjiScalar) { prevKana = r }
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// Generates clean, singable Hepburn Romaji for a Japanese lyric line.
    /// Returns nil for pure English/non-Japanese lines or when `existingSecondary` already contains Latin romaji.
    static func romaji(for text: String, existingSecondary: String? = nil) -> String? {
        if isLikelyLatinRomaji(existingSecondary) { return nil }
        let trimmed = text.replacingOccurrences(of: "\u{3000}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hasJa = trimmed.unicodeScalars.contains { isKanaScalar($0) || isKanjiScalar($0) }
        guard hasJa else { return nil }

        let cfStr = trimmed as CFString
        let totalLen = CFStringGetLength(cfStr)
        guard totalLen > 0 else { return nil }

        let locale = Locale(identifier: "ja_JP") as CFLocale
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfStr,
            CFRangeMake(0, totalLen),
            kCFStringTokenizerUnitWord,
            locale
        )

        enum ChunkKind { case japanese, particle(String), literal }
        struct TokenChunk {
            var kind: ChunkKind
            var text: String
            var raw: String = ""
        }

        var chunks: [TokenChunk] = []
        var lastEnd = 0
        var seenJaBefore = false
        var hadGap = false
        var lastKanjiKana = ""

        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if range.location > lastEnd,
               let gap = CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, CFRangeMake(lastEnd, range.location - lastEnd)) as String? {
                hadGap = true
                let g = gap.trimmingCharacters(in: .whitespaces)
                if !g.isEmpty {
                    chunks.append(TokenChunk(kind: .literal, text: g))
                }
            }
            let tok = (CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, range) as String?) ?? ""
            lastEnd = range.location + range.length
            guard !tok.isEmpty else { continue }

            let tokHasKanji = tok.unicodeScalars.contains(where: isKanjiScalar)
            let tokHasKana = tok.unicodeScalars.contains(where: isKanaScalar)

            if !tokHasKanji && !tokHasKana {
                // Keep English/ASCII words (e.g. "Baby", "Tonight") verbatim
                chunks.append(TokenChunk(kind: .literal, text: tok))
                hadGap = false
                continue
            }

            // Particle pronunciation overrides when tokenized as standalone particle
            if seenJaBefore && tok == "は" {
                chunks.append(TokenChunk(kind: .particle("wa"), text: "は"))
                hadGap = false
                continue
            }
            if seenJaBefore && tok == "へ" {
                chunks.append(TokenChunk(kind: .particle("e"), text: "へ"))
                hadGap = false
                continue
            }
            if tok == "を" {
                chunks.append(TokenChunk(kind: .particle("o"), text: "を"))
                hadGap = false
                continue
            }

            let kanaTok: String
            if tokHasKanji {
                if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                   !latin.isEmpty {
                    let hira = latinToHiragana(latin)
                    kanaTok = resolveRemainingKanji(hira, lastKanjiKana: lastKanjiKana, locale: locale)
                } else {
                    kanaTok = resolveRemainingKanji(tok, lastKanjiKana: lastKanjiKana, locale: locale)
                }
                if !kanaTok.unicodeScalars.contains(where: isKanjiScalar) {
                    lastKanjiKana = kanaTok
                }
            } else {
                kanaTok = tok
            }

            seenJaBefore = true
            // Glue sokuon tails or short pure-kana conjugation suffixes directly to the preceding Japanese chunk,
            // never gluing Kanji content words (e.g. 見[み]) onto particles (e.g. も) or across explicit whitespace.
            if !hadGap, var prev = chunks.last, case .japanese = prev.kind {
                let canGlueSuffix = !tokHasKanji && !standaloneParticles.contains(prev.raw)
                let shouldGlue = prev.text.hasSuffix("っ") || prev.text.hasSuffix("ッ") ||
                    (canGlueSuffix && glueSuffixes.contains(kanaTok)) ||
                    (canGlueSuffix && (kanaTok == "だ" || kanaTok == "で") && (
                        prev.text.hasSuffix("ん") || prev.text.hasSuffix("ン") || guVerbIStems.contains(prev.raw)
                    ))
                if shouldGlue {
                    prev.text += kanaTok
                    prev.raw += tok
                    chunks[chunks.count - 1] = prev
                } else {
                    chunks.append(TokenChunk(kind: .japanese, text: kanaTok, raw: tok))
                }
            } else {
                chunks.append(TokenChunk(kind: .japanese, text: kanaTok, raw: tok))
            }
            hadGap = false
        }

        if lastEnd < totalLen,
           let tail = CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, CFRangeMake(lastEnd, totalLen - lastEnd)) as String? {
            let t = tail.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty {
                chunks.append(TokenChunk(kind: .literal, text: t))
            }
        }

        var parts: [String] = []
        for chunk in chunks {
            switch chunk.kind {
            case .particle(let p):
                parts.append(p)
            case .japanese:
                let r = kanaToHepburnRomaji(chunk.text)
                if !r.isEmpty { parts.append(r) }
            case .literal:
                let mapped = chunk.text
                    .replacingOccurrences(of: "、", with: ",")
                    .replacingOccurrences(of: "，", with: ",")
                    .replacingOccurrences(of: "！", with: "!")
                    .replacingOccurrences(of: "？", with: "?")
                    .replacingOccurrences(of: "。", with: "")
                    .replacingOccurrences(of: "・", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !mapped.isEmpty {
                    // Attach light/closing punctuation without leading space
                    if !parts.isEmpty && mapped.allSatisfy({ attachPunctChars.contains($0) }) {
                        parts[parts.count - 1] += mapped
                    } else {
                        parts.append(mapped)
                    }
                }
            }
        }

        let joined = parts.joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,?!.])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !joined.isEmpty, joined != trimmed else { return nil }
        return joined
    }

    private static let digraphs: [String: String] = [
        "きゃ": "kya", "きゅ": "kyu", "きょ": "kyo",
        "しゃ": "sha", "しゅ": "shu", "しょ": "sho", "しぇ": "she",
        "ちゃ": "cha", "ちゅ": "chu", "ちょ": "cho", "ちぇ": "che",
        "にゃ": "nya", "にゅ": "nyu", "にょ": "nyo",
        "ひゃ": "hya", "ひゅ": "hyu", "ひょ": "hyo",
        "みゃ": "mya", "みゅ": "myu", "みょ": "myo",
        "りゃ": "rya", "りゅ": "ryu", "りょ": "ryo",
        "ぎゃ": "gya", "ぎゅ": "gyu", "ぎょ": "gyo",
        "じゃ": "ja",  "じゅ": "ju",  "じょ": "jo",  "じぇ": "je",
        "ぢゃ": "ja",  "ぢゅ": "ju",  "ぢょ": "jo",
        "びゃ": "bya", "びゅ": "byu", "びょ": "byo",
        "ぴゃ": "pya", "ぴゅ": "pyu", "ぴょ": "pyo",
        "ふぁ": "fa",  "ふぃ": "fi",  "ふぇ": "fe",  "ふぉ": "fo",
        "てぃ": "ti",  "でぃ": "di",  "とぅ": "tu",  "どぅ": "du",
        "うぃ": "wi",  "うぇ": "we",  "うぉ": "wo",
        "ゔぁ": "va",  "ゔぃ": "vi",  "ゔぇ": "ve",  "ゔぉ": "vo",
        "つぁ": "tsa", "つぃ": "tsi", "つぇ": "tse", "つぉ": "tso"
    ]

    private static let monographs: [Character: String] = [
        "あ": "a",  "い": "i",   "う": "u",   "え": "e",  "お": "o",
        "か": "ka", "き": "ki",  "く": "ku",  "け": "ke", "こ": "ko",
        "さ": "sa", "し": "shi", "す": "su",  "せ": "se", "そ": "so",
        "た": "ta", "ち": "chi", "つ": "tsu", "て": "te", "と": "to",
        "な": "na", "に": "ni",  "ぬ": "nu",  "ね": "ne", "の": "no",
        "は": "ha", "ひ": "hi",  "ふ": "fu",  "へ": "he", "ほ": "ho",
        "ま": "ma", "み": "mi",  "む": "mu",  "め": "me", "も": "mo",
        "や": "ya",              "ゆ": "yu",              "よ": "yo",
        "ら": "ra", "り": "ri",  "る": "ru",  "れ": "re", "ろ": "ro",
        "わ": "wa", "ゐ": "i",                "ゑ": "e",  "を": "o",
        "ん": "n",
        "が": "ga", "ぎ": "gi",  "ぐ": "gu",  "げ": "ge", "ご": "go",
        "ざ": "za", "じ": "ji",  "ず": "zu",  "ぜ": "ze", "ぞ": "zo",
        "だ": "da", "ぢ": "ji",  "づ": "zu",  "で": "de", "ど": "do",
        "ば": "ba", "び": "bi",  "ぶ": "bu",  "べ": "be", "ぼ": "bo",
        "ぱ": "pa", "ぴ": "pi",  "ぷ": "pu",  "ぺ": "pe", "ぽ": "po",
        "ゔ": "vu",
        "ぁ": "a",  "ぃ": "i",   "ぅ": "u",   "ぇ": "e",  "ぉ": "o",
        "ゃ": "ya", "ゅ": "yu",  "ょ": "yo",  "ゎ": "wa"
    ]

    /// Converts Hiragana/Katakana string into singable Hepburn Romaji.
    static func kanaToHepburnRomaji(_ input: String) -> String {
        // Normalize Katakana (U+30A1..U+30F6) to Hiragana (U+3041..U+3096)
        var chars: [Character] = []
        chars.reserveCapacity(input.count)
        for ch in input {
            if let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
               (0x30A1...0x30F6).contains(s.value),
               let hira = Unicode.Scalar(s.value - 0x60) {
                chars.append(Character(hira))
            } else {
                chars.append(ch)
            }
        }

        var out = ""
        var i = 0
        var geminate = false
        let n = chars.count

        func appendRomaji(_ syl: String) {
            if geminate, let first = syl.first {
                if syl.hasPrefix("ch") {
                    out += "t"
                } else if !"aeiou".contains(first) {
                    out.append(first)
                }
                geminate = false
            }
            out += syl
        }

        while i < n {
            let ch = chars[i]
            if ch == "っ" {
                geminate = true
                i += 1
                continue
            }
            if ch == "ー" {
                if let last = out.last, "aeiou".contains(last) {
                    out.append(last)
                }
                i += 1
                continue
            }
            if i + 1 < n {
                let pair = String([ch, chars[i + 1]])
                if let syl = digraphs[pair] {
                    appendRomaji(syl)
                    i += 2
                    continue
                }
            }
            if ch == "ん" {
                geminate = false
                var needsApostrophe = false
                if i + 1 < n {
                    let next = chars[i + 1]
                    if let nextSyl = monographs[next], let nf = nextSyl.first, ("aeiouy".contains(nf)) {
                        needsApostrophe = true
                    }
                }
                out += needsApostrophe ? "n'" : "n"
                i += 1
                continue
            }
            if let syl = monographs[ch] {
                appendRomaji(syl)
            } else {
                geminate = false
                switch ch {
                case "ā", "Ā": out += "aa"
                case "ī", "Ī": out += "ii"
                case "ū", "Ū": out += "uu"
                case "ē", "Ē": out += "ee"
                case "ō", "Ō": out += "oo"
                default: out.append(ch)
                }
            }
            i += 1
        }
        return out
    }
}
