import AVFoundation
import CoreMedia
import Foundation

struct KtvMvAudioMeta: Codable, Equatable, Sendable {
    var kind: String                 // "multitrack" | "lr_split"
    var originalStreamIdx: Int? = nil
    var backingStreamIdx: Int? = nil
    var originalChannel: String? = nil // "L" | "R"
    var backingChannel: String? = nil  // "R" | "L"
    var trackCount: Int? = nil
    var confidence: String? = nil
    var correlation: Double? = nil
    var vocalRatioDb: Double? = nil
    var swapped: Bool = false
}

enum KtvMvService {
    static let allSupportedVideoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv",
        "mpg", "mpeg", "vob", "dat", "ts", "m2ts",
        "avi", "flv", "wmv", "rmvb", "asf", "3gp", "ogv"
    ]

    static let nativeAVFoundationExtensions: Set<String> = [
        "mp4", "m4v", "mov", "3gp"
    ]

    static let pureSwiftRemuxExtensions: Set<String> = [
        "mkv", "webm", "flv"
    ]

    private static let ktvLRHintExts: Set<String> = [
        "mpg", "mpeg", "vob", "dat", "mkv", "avi", "ts", "m2ts", "flv", "wmv", "rmvb"
    ]

    private static let losslessAudioCodecs: Set<String> = [
        "flac", "alac", "wavpack", "tta", "ape",
        "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_f32le"
    ]

    struct StreamInfo: Equatable, Sendable {
        let kind: String      // "video" | "audio"
        let index: Int
        let streamSpec: String
        let codec: String
        let width: Int
        let height: Int
        let pixFmt: String
        let sampleRate: Int
        let channels: Int
        let language: String
        let title: String
    }

    struct ProbeResult: Equatable, Sendable {
        let durationSec: Double
        let videoStreams: [StreamInfo]
        let audioStreams: [StreamInfo]
    }

    struct MultiTrackClassification: Equatable, Sendable {
        let isMultiTrack: Bool
        let originalIdx: Int
        let backingIdx: Int
        let confidence: String // "metadata" | "energy" | "heuristic" | "none"
    }

    struct LRSplitAnalysis: Equatable, Sendable {
        let isLRSplit: Bool
        let originalChannel: String // "L" | "R"
        let backingChannel: String  // "R" | "L"
        let correlation: Double
        let vocalRatioDb: Double
    }

    struct PreparedResult: Sendable {
        let probed: Bool
        let durationSec: Double
        let mvCompatURL: URL?
        let extractedOrigURL: URL?
        let extractedBackingURL: URL?
        let mvAudioMeta: KtvMvAudioMeta?
    }

    // MARK: - FFmpeg Binary Discovery

    static func resolveFFmpegPath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/ffmpeg").path)
            candidates.append(resURL.appendingPathComponent("ffmpeg").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ])
        for p in candidates where fm.isExecutableFile(atPath: p) {
            return p
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let p = URL(fileURLWithPath: String(dir)).appendingPathComponent("ffmpeg").path
                if fm.isExecutableFile(atPath: p) { return p }
            }
        }
        return nil
    }

    private struct ProcessCapture {
        let code: Int32
        let stdout: Data
        let stderr: String
    }

    private static func runProcessCapture(
        executable: String,
        arguments: [String],
        timeoutSec: Double = 180,
        maxStdoutBytes: Int = 4 * 1024 * 1024
    ) -> ProcessCapture {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        var stdoutData = Data()
        var stderrData = Data()
        let outLock = NSLock()
        let errLock = NSLock()
        let group = DispatchGroup()

        do {
            try proc.run()
        } catch {
            return ProcessCapture(code: -1, stdout: Data(), stderr: error.localizedDescription)
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let fh = outPipe.fileHandleForReading
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                outLock.lock()
                if stdoutData.count < maxStdoutBytes {
                    let take = min(chunk.count, maxStdoutBytes - stdoutData.count)
                    stdoutData.append(chunk.prefix(take))
                }
                outLock.unlock()
            }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let fh = errPipe.fileHandleForReading
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                errLock.lock()
                if stderrData.count < 262_144 {
                    let take = min(chunk.count, 262_144 - stderrData.count)
                    stderrData.append(chunk.prefix(take))
                }
                errLock.unlock()
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSec)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.03)
        }
        if proc.isRunning {
            proc.terminate()
            Thread.sleep(forTimeInterval: 0.1)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        proc.waitUntilExit()
        _ = group.wait(timeout: .now() + 2.0)

        let errStr = String(data: stderrData, encoding: .utf8) ?? ""
        return ProcessCapture(code: proc.terminationStatus, stdout: stdoutData, stderr: errStr)
    }

    // MARK: - FFmpeg Probe Parser & KTV Audio Analysis (aligned with Windows ktv-mv.cjs)

    static func parseFFmpegProbeStderr(_ text: String) -> ProbeResult {
        var durationSec: Double = 0
        if let durRegex = try? NSRegularExpression(pattern: #"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)"#, options: .caseInsensitive),
           let m = durRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text),
           let r2 = Range(m.range(at: 2), in: text),
           let r3 = Range(m.range(at: 3), in: text) {
            let hh = Double(text[r1]) ?? 0
            let mm = Double(text[r2]) ?? 0
            let ss = Double(text[r3]) ?? 0
            durationSec = hh * 3600.0 + mm * 60.0 + ss
        }

        let streamRe = try! NSRegularExpression(
            pattern: #"^\s*Stream #(\d+:\d+)(?:\[[^\]]*\])?(?:\(([^)]+)\))?:\s*(Video|Audio|Subtitle):\s*(.+)$"#,
            options: .caseInsensitive
        )
        let dimRe = try! NSRegularExpression(pattern: #"\b(\d{2,5})x(\d{2,5})\b"#)
        let pixRe = try! NSRegularExpression(pattern: #",\s*(yuv[0-9a-z_]+|rgb[0-9a-z_]+|bgr[0-9a-z_]+|nv12|p010[a-z]*)"#, options: .caseInsensitive)
        let srRe = try! NSRegularExpression(pattern: #"(\d{4,6})\s*Hz"#, options: .caseInsensitive)
        let kvRe = try! NSRegularExpression(pattern: #"^\s{4,}([a-zA-Z0-9_.-]+)\s*:\s*(.*)$"#)

        var videoStreams: [StreamInfo] = []
        var audioStreams: [StreamInfo] = []
        var curKind: String? = nil
        var curIdx: Int = -1
        var inMetadata = false

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
            let fullRange = NSRange(rawLine.startIndex..., in: rawLine)
            if let m = streamRe.firstMatch(in: rawLine, range: fullRange) {
                let spec = Range(m.range(at: 1), in: rawLine).map { String(rawLine[$0]) } ?? ""
                let lang = Range(m.range(at: 2), in: rawLine).map { String(rawLine[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
                let kind = (Range(m.range(at: 3), in: rawLine).map { String(rawLine[$0]) } ?? "").lowercased()
                let rest = Range(m.range(at: 4), in: rawLine).map { String(rawLine[$0]) } ?? ""
                let codec = rest.trimmingCharacters(in: .whitespaces)
                    .prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
                    .lowercased()
                inMetadata = false

                if kind == "video" {
                    if rest.lowercased().contains("attached pic") {
                        curKind = nil; curIdx = -1; continue
                    }
                    let restRange = NSRange(rest.startIndex..., in: rest)
                    var w = 0, h = 0
                    if let dm = dimRe.firstMatch(in: rest, range: restRange),
                       let rw = Range(dm.range(at: 1), in: rest),
                       let rh = Range(dm.range(at: 2), in: rest) {
                        w = Int(rest[rw]) ?? 0
                        h = Int(rest[rh]) ?? 0
                    }
                    var pix = ""
                    if let pm = pixRe.firstMatch(in: rest, range: restRange),
                       let rp = Range(pm.range(at: 1), in: rest) {
                        pix = String(rest[rp]).lowercased()
                    }
                    videoStreams.append(StreamInfo(
                        kind: "video", index: videoStreams.count, streamSpec: spec,
                        codec: codec, width: w, height: h, pixFmt: pix,
                        sampleRate: 0, channels: 0, language: lang, title: ""
                    ))
                    curKind = "video"; curIdx = videoStreams.count - 1
                } else if kind == "audio" {
                    let restRange = NSRange(rest.startIndex..., in: rest)
                    var sr = 44_100
                    if let sm = srRe.firstMatch(in: rest, range: restRange),
                       let rs = Range(sm.range(at: 1), in: rest) {
                        sr = Int(rest[rs]) ?? 44_100
                    }
                    let parts = rest.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    var ch = 2
                    for p in parts {
                        if p.hasPrefix("mono") || p.hasPrefix("1 channels") { ch = 1; break }
                        if p.hasPrefix("5.1") { ch = 6; break }
                        if p.hasPrefix("7.1") { ch = 8; break }
                        if p.hasPrefix("quad") { ch = 4; break }
                        if p.hasPrefix("stereo") || p.hasPrefix("dual") { ch = 2; break }
                    }
                    audioStreams.append(StreamInfo(
                        kind: "audio", index: audioStreams.count, streamSpec: spec,
                        codec: codec, width: 0, height: 0, pixFmt: "",
                        sampleRate: sr, channels: ch, language: lang, title: ""
                    ))
                    curKind = "audio"; curIdx = audioStreams.count - 1
                } else {
                    curKind = nil; curIdx = -1
                }
                continue
            }

            if let ck = curKind, curIdx >= 0 {
                if rawLine.trimmingCharacters(in: .whitespaces).lowercased() == "metadata:" {
                    inMetadata = true
                    continue
                }
                if inMetadata {
                    if let km = kvRe.firstMatch(in: rawLine, range: fullRange),
                       let rk = Range(km.range(at: 1), in: rawLine),
                       let rv = Range(km.range(at: 2), in: rawLine) {
                        let key = String(rawLine[rk]).lowercased()
                        let val = String(rawLine[rv]).trimmingCharacters(in: .whitespaces)
                        if (key == "title" || key == "handler_name"), !val.isEmpty {
                            if ck == "audio", audioStreams[curIdx].title.isEmpty {
                                let s = audioStreams[curIdx]
                                audioStreams[curIdx] = StreamInfo(
                                    kind: s.kind, index: s.index, streamSpec: s.streamSpec,
                                    codec: s.codec, width: s.width, height: s.height, pixFmt: s.pixFmt,
                                    sampleRate: s.sampleRate, channels: s.channels, language: s.language, title: val
                                )
                            } else if ck == "video", videoStreams[curIdx].title.isEmpty {
                                let s = videoStreams[curIdx]
                                videoStreams[curIdx] = StreamInfo(
                                    kind: s.kind, index: s.index, streamSpec: s.streamSpec,
                                    codec: s.codec, width: s.width, height: s.height, pixFmt: s.pixFmt,
                                    sampleRate: s.sampleRate, channels: s.channels, language: s.language, title: val
                                )
                            }
                        }
                        continue
                    }
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("Stream #") || trimmed.hasPrefix("Chapter #") || trimmed.hasPrefix("Output #") || trimmed.hasPrefix("At least one output") {
                        curKind = nil; curIdx = -1; inMetadata = false
                    }
                }
            }
        }
        return ProbeResult(durationSec: durationSec, videoStreams: videoStreams, audioStreams: audioStreams)
    }

    static func probeWithFFmpeg(ffmpegPath: String, fileURL: URL) -> ProbeResult? {
        let res = runProcessCapture(
            executable: ffmpegPath,
            arguments: ["-hide_banner", "-i", fileURL.path],
            timeoutSec: 12,
            maxStdoutBytes: 1024
        )
        let parsed = parseFFmpegProbeStderr(res.stderr)
        guard !parsed.videoStreams.isEmpty || !parsed.audioStreams.isEmpty else { return nil }
        return parsed
    }

    static func classifyKtvAudioStreams(_ audioStreams: [StreamInfo]) -> MultiTrackClassification {
        guard audioStreams.count >= 2 else {
            return MultiTrackClassification(isMultiTrack: false, originalIdx: 0, backingIdx: -1, confidence: "none")
        }
        let vocalRe = try! NSRegularExpression(
            pattern: #"(原唱|原声|人声|主唱|带人声|vocal|vocals|orig|original|lead|guide|sing|with\s*vocal)"#,
            options: .caseInsensitive
        )
        let backingRe = try! NSRegularExpression(
            pattern: #"(伴奏|伴唱|纯音乐|卡拉|消音|无声人声|无人声|karaoke|inst|instrumental|accompaniment|music\s*only|no\s*vocal|bgm|minus|off\s*vocal)"#,
            options: .caseInsensitive
        )
        let scored = audioStreams.enumerated().map { idx, s -> (idx: Int, isVocal: Bool, isBacking: Bool) in
            let label = "\(s.title) \(s.language)".trimmingCharacters(in: .whitespaces)
            let rng = NSRange(label.startIndex..., in: label)
            let isV = vocalRe.firstMatch(in: label, range: rng) != nil
            let isB = backingRe.firstMatch(in: label, range: rng) != nil
            return (idx, isV, isB)
        }
        let vocalHit = scored.first { $0.isVocal && !$0.isBacking }
        let backingHit = scored.first { $0.isBacking && !$0.isVocal }
        if let v = vocalHit, let b = backingHit, v.idx != b.idx {
            return MultiTrackClassification(isMultiTrack: true, originalIdx: v.idx, backingIdx: b.idx, confidence: "metadata")
        }
        if let v = vocalHit {
            let other = scored.first { $0.idx != v.idx }?.idx ?? 1
            return MultiTrackClassification(isMultiTrack: true, originalIdx: v.idx, backingIdx: other, confidence: "metadata")
        }
        if let b = backingHit {
            let other = scored.first { $0.idx != b.idx }?.idx ?? 0
            return MultiTrackClassification(isMultiTrack: true, originalIdx: other, backingIdx: b.idx, confidence: "metadata")
        }
        return MultiTrackClassification(isMultiTrack: true, originalIdx: 0, backingIdx: 1, confidence: "heuristic")
    }

    static func measureVocalBandRms(_ samples: [Float], sampleRate: Double = 22_050) -> (fullRms: Double, vocalRms: Double) {
        let n = samples.count
        guard n >= 512 else { return (0, 0) }
        let hpAlpha = exp(-2.0 * .pi * 300.0 / sampleRate)
        let lpAlpha = 1.0 - exp(-2.0 * .pi * 3400.0 / sampleRate)
        var prevX = 0.0, hpY = 0.0, lpY = 0.0
        var fullSq = 0.0, vocSq = 0.0
        for i in 0..<n {
            let x = Double(samples[i])
            fullSq += x * x
            hpY = hpAlpha * (hpY + x - prevX)
            prevX = x
            lpY += lpAlpha * (hpY - lpY)
            vocSq += lpY * lpY
        }
        return (sqrt(fullSq / Double(n)), sqrt(vocSq / Double(n)))
    }

    static func analyzeStereoForLRKtv(left: [Float], right: [Float], sampleRate: Double = 22_050) -> LRSplitAnalysis {
        let frames = min(left.count, right.count)
        guard Double(frames) >= sampleRate * 2.0 else {
            return LRSplitAnalysis(isLRSplit: false, originalChannel: "R", backingChannel: "L", correlation: 1, vocalRatioDb: 0)
        }
        let mL = measureVocalBandRms(left, sampleRate: sampleRate)
        let mR = measureVocalBandRms(right, sampleRate: sampleRate)
        if mL.fullRms < 0.012 || mR.fullRms < 0.012 {
            return LRSplitAnalysis(isLRSplit: false, originalChannel: "R", backingChannel: "L", correlation: 1, vocalRatioDb: 0)
        }

        let hpAlpha = exp(-2.0 * .pi * 300.0 / sampleRate)
        let lpAlpha = 1.0 - exp(-2.0 * .pi * 3400.0 / sampleRate)
        var pXL = 0.0, hpL = 0.0, lpL = 0.0
        var pXR = 0.0, hpR = 0.0, lpR = 0.0
        var dot = 0.0, sqL = 0.0, sqR = 0.0
        for i in 0..<frames {
            let xL = Double(left[i])
            let xR = Double(right[i])
            hpL = hpAlpha * (hpL + xL - pXL); pXL = xL; lpL += lpAlpha * (hpL - lpL)
            hpR = hpAlpha * (hpR + xR - pXR); pXR = xR; lpR += lpAlpha * (hpR - lpR)
            dot += lpL * lpR
            sqL += lpL * lpL
            sqR += lpR * lpR
        }
        let corr = dot / max(1e-12, sqrt(sqL * sqR))
        let vocalRatioDb = 20.0 * log10(max(1e-6, mL.vocalRms) / max(1e-6, mR.vocalRms))
        let absDb = abs(vocalRatioDb)

        let isLRSplit = (corr < 0.28 && absDb >= 1.5) || (absDb >= 2.8 && corr < 0.62)
        let originalCh = vocalRatioDb >= 0 ? "L" : "R"
        let backingCh = originalCh == "L" ? "R" : "L"
        return LRSplitAnalysis(
            isLRSplit: isLRSplit,
            originalChannel: originalCh,
            backingChannel: backingCh,
            correlation: (corr * 1000).rounded() / 1000,
            vocalRatioDb: (vocalRatioDb * 100).rounded() / 100
        )
    }

    private static func decodeMidSampleFFmpeg(
        ffmpegPath: String,
        fileURL: URL,
        audioIdx: Int,
        durationSec: Double,
        channels: Int
    ) -> (left: [Float], right: [Float])? {
        let seekSec: Int = durationSec > 45 ? Int((durationSec * 0.35).rounded()) : (durationSec > 16 ? Int((durationSec * 0.25).rounded()) : 0)
        let sampleDur = min(12, max(4, Int(floor((durationSec > 0 ? durationSec : 20) - Double(seekSec)))))
        var args = ["-hide_banner", "-loglevel", "error"]
        if seekSec > 0 { args += ["-ss", "\(seekSec)"] }
        args += [
            "-i", fileURL.path,
            "-map", "0:a:\(audioIdx)",
            "-t", "\(sampleDur)",
            "-ac", "\(channels)",
            "-ar", "22050",
            "-f", "s16le",
            "pipe:1"
        ]
        let res = runProcessCapture(
            executable: ffmpegPath,
            arguments: args,
            timeoutSec: 12,
            maxStdoutBytes: 22_050 * 2 * channels * 14
        )
        guard res.code == 0, res.stdout.count >= 4096 else { return nil }
        let sampleCount = res.stdout.count / 2
        let scale: Float = 1.0 / 32_768.0
        if channels == 1 {
            var mono = [Float](repeating: 0, count: sampleCount)
            res.stdout.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    mono[i] = Float(Int16(littleEndian: ptr[i])) * scale
                }
            }
            return (mono, mono)
        } else {
            let frames = sampleCount / 2
            var l = [Float](repeating: 0, count: frames)
            var r = [Float](repeating: 0, count: frames)
            res.stdout.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: Int16.self)
                for i in 0..<frames {
                    l[i] = Float(Int16(littleEndian: ptr[i * 2])) * scale
                    r[i] = Float(Int16(littleEndian: ptr[i * 2 + 1])) * scale
                }
            }
            return (l, r)
        }
    }

    private static func refineMultiTrackFFmpeg(
        ffmpegPath: String,
        fileURL: URL,
        probe: ProbeResult,
        base: MultiTrackClassification
    ) -> MultiTrackClassification {
        guard base.isMultiTrack, base.confidence != "metadata" else { return base }
        guard let s0 = decodeMidSampleFFmpeg(ffmpegPath: ffmpegPath, fileURL: fileURL, audioIdx: 0, durationSec: probe.durationSec, channels: 1),
              let s1 = decodeMidSampleFFmpeg(ffmpegPath: ffmpegPath, fileURL: fileURL, audioIdx: 1, durationSec: probe.durationSec, channels: 1) else {
            return base
        }
        let e0 = measureVocalBandRms(s0.left, sampleRate: 22_050)
        let e1 = measureVocalBandRms(s1.left, sampleRate: 22_050)
        guard e0.vocalRms >= 0.005, e1.vocalRms >= 0.005 else { return base }
        let score0 = e0.vocalRms * (0.65 + 0.35 * (e0.vocalRms / max(1e-6, e0.fullRms)))
        let score1 = e1.vocalRms * (0.65 + 0.35 * (e1.vocalRms / max(1e-6, e1.fullRms)))
        let ratioDb = 20.0 * log10(max(1e-6, score0) / max(1e-6, score1))
        if ratioDb < -1.0 {
            return MultiTrackClassification(isMultiTrack: true, originalIdx: 1, backingIdx: 0, confidence: "energy")
        }
        if ratioDb > 1.0 {
            return MultiTrackClassification(isMultiTrack: true, originalIdx: 0, backingIdx: 1, confidence: "energy")
        }
        return base
    }

    private static func extractAudioTrackFFmpeg(
        ffmpegPath: String,
        fileURL: URL,
        streamIdx: Int,
        outBaseURL: URL,
        panFilter: String? = nil,
        lossless: Bool = false
    ) throws -> URL {
        let ext = lossless ? "flac" : "m4a"
        let target = outBaseURL.pathExtension.lowercased() == ext
            ? outBaseURL
            : outBaseURL.appendingPathExtension(ext)
        let tmp = target.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var args = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-i", fileURL.path,
            "-vn", "-sn", "-dn",
            "-map", "0:a:\(streamIdx)"
        ]
        if let panFilter { args += ["-af", panFilter] }
        if lossless {
            args += ["-c:a", "flac", "-compression_level", "5", "-ar", "44100", "-ac", "2"]
        } else {
            args += ["-c:a", "aac", "-b:a", "256k", "-ar", "44100", "-ac", "2", "-movflags", "+faststart"]
        }
        args.append(tmp.path)

        let res = runProcessCapture(executable: ffmpegPath, arguments: args, timeoutSec: 180, maxStdoutBytes: 4096)
        guard res.code == 0, FileManager.default.fileExists(atPath: tmp.path) else {
            throw AppFailure(message: "FFmpeg 提取 MV 音轨失败：\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: target)
        }
        return target
    }

    private static func buildCompatMp4FFmpeg(
        ffmpegPath: String,
        fileURL: URL,
        outMp4: URL,
        remuxFirst: Bool,
        audioStreamIdx: Int
    ) throws -> URL {
        let fm = FileManager.default
        let tmpOut = outMp4.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: tmpOut) }

        func tryEncode(_ videoArgs: [String]) -> ProcessCapture {
            try? fm.removeItem(at: tmpOut)
            var args = [
                "-y", "-hide_banner", "-loglevel", "error",
                "-i", fileURL.path,
                "-map", "0:v:0"
            ]
            if audioStreamIdx >= 0 {
                args += ["-map", "0:a:\(audioStreamIdx)?"]
            } else {
                args.append("-an")
            }
            args += videoArgs
            if audioStreamIdx >= 0 {
                args += ["-c:a", "aac", "-b:a", "192k", "-ac", "2", "-ar", "44100"]
            }
            args += ["-movflags", "+faststart", tmpOut.path]
            return runProcessCapture(executable: ffmpegPath, arguments: args, timeoutSec: 300, maxStdoutBytes: 4096)
        }

        var lastRes = ProcessCapture(code: -1, stdout: Data(), stderr: "")
        if remuxFirst {
            lastRes = tryEncode(["-c:v", "copy"])
            if lastRes.code == 0, fm.fileExists(atPath: tmpOut.path) {
                if fm.fileExists(atPath: outMp4.path) { _ = try fm.replaceItemAt(outMp4, withItemAt: tmpOut) }
                else { try fm.moveItem(at: tmpOut, to: outMp4) }
                return outMp4
            }
        }
        let encoderCandidates: [[String]] = [
            ["-c:v", "h264_videotoolbox", "-b:v", "5500k", "-pix_fmt", "yuv420p"],
            ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p"]
        ]
        for enc in encoderCandidates {
            lastRes = tryEncode(enc)
            if lastRes.code == 0, fm.fileExists(atPath: tmpOut.path) {
                if fm.fileExists(atPath: outMp4.path) { _ = try fm.replaceItemAt(outMp4, withItemAt: tmpOut) }
                else { try fm.moveItem(at: tmpOut, to: outMp4) }
                return outMp4
            }
        }
        throw AppFailure(message: "无法生成兼容 MV 画面：\(lastRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))")
    }

    // MARK: - Native AVFoundation Multi-Track & L/R Helpers (Zero-FFmpeg Fallback)

    private static func decodeAVAssetTrackToStereoPCM(
        asset: AVURLAsset,
        track: AVAssetTrack,
        sampleRate: Double = 44_100.0,
        timeRange: CMTimeRange? = nil
    ) throws -> (left: [Float], right: [Float]) {
        let reader = try AVAssetReader(asset: asset)
        if let tr = timeRange { reader.timeRange = tr }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AppFailure(message: "无法读取视频音轨。")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? AppFailure(message: "读取视频音轨失败。")
        }
        var left: [Float] = []
        var right: [Float] = []
        while reader.status == .reading, let sbuf = output.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(sbuf)
            guard n > 0 else { continue }
            var blockBuf: CMBlockBuffer?
            var listSize = 0
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sbuf, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
            )
            let rawList = UnsafeMutableRawPointer.allocate(byteCount: max(listSize, MemoryLayout<AudioBufferList>.size), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawList.deallocate() }
            let ablPtr = rawList.assumingMemoryBound(to: AudioBufferList.self)
            let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sbuf, bufferListSizeNeededOut: nil, bufferListOut: ablPtr, bufferListSize: listSize,
                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuf
            )
            guard st == noErr else { continue }
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard !buffers.isEmpty, let p0 = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let c0 = min(n, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            left.append(contentsOf: UnsafeBufferPointer(start: p0, count: c0))
            if buffers.count >= 2, let p1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let c1 = min(c0, Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size)
                right.append(contentsOf: UnsafeBufferPointer(start: p1, count: c1))
            } else {
                right.append(contentsOf: UnsafeBufferPointer(start: p0, count: c0))
            }
        }
        return (left, right)
    }

    // MARK: - Unified Entry Points (Import / Open / Manual L-R Split)

    /// Prepares any video file into an AVFoundation-playable MP4 (if needed) and extracts KTV multi-track / L-R tracks.
    static func prepareKtvMv(
        fileURL: URL,
        songFolder: URL,
        hasExistingAccompaniment: Bool = false,
        hasExistingMvTrack: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> PreparedResult {
        let fm = FileManager.default
        try fm.createDirectory(at: songFolder, withIntermediateDirectories: true)
        let ext = fileURL.pathExtension.lowercased()
        let isNativeContainer = nativeAVFoundationExtensions.contains(ext)

        // Path 1: FFmpeg full-power pipeline (all 18 formats + VideoToolbox hardware transcode + KTV tracks)
        if let ffmpeg = resolveFFmpegPath(), let probe = probeWithFFmpeg(ffmpegPath: ffmpeg, fileURL: fileURL) {
            var mvCompatURL: URL? = nil
            var extractedOrigURL: URL? = nil
            var extractedBackingURL: URL? = nil
            var mvAudioMeta: KtvMvAudioMeta? = nil

            // 1. Multi-track KTV MV
            if probe.audioStreams.count >= 2 && !hasExistingMvTrack {
                onStatus?("正在识别 MV 内置多音轨（原唱 / 伴奏）…")
                let baseCls = classifyKtvAudioStreams(probe.audioStreams)
                let cls = refineMultiTrackFFmpeg(ffmpegPath: ffmpeg, fileURL: fileURL, probe: probe, base: baseCls)
                let origStream = probe.audioStreams[min(cls.originalIdx, probe.audioStreams.count - 1)]
                let backStream = probe.audioStreams[min(cls.backingIdx, probe.audioStreams.count - 1)]
                let origLossless = losslessAudioCodecs.contains(origStream.codec)
                let backLossless = losslessAudioCodecs.contains(backStream.codec)

                onStatus?("正在无损拆出 MV 内置原唱与伴奏音轨…")
                if !hasExistingAccompaniment {
                    extractedOrigURL = try extractAudioTrackFFmpeg(
                        ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: cls.originalIdx,
                        outBaseURL: songFolder.appendingPathComponent("MV Original"), lossless: origLossless
                    )
                }
                extractedBackingURL = try extractAudioTrackFFmpeg(
                    ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: cls.backingIdx,
                    outBaseURL: songFolder.appendingPathComponent("KTake MV Track"), lossless: backLossless
                )
                mvAudioMeta = KtvMvAudioMeta(
                    kind: "multitrack",
                    originalStreamIdx: cls.originalIdx,
                    backingStreamIdx: cls.backingIdx,
                    trackCount: probe.audioStreams.count,
                    confidence: cls.confidence,
                    swapped: false
                )
            }
            // 2. Single-track stereo KTV MV -> conservative L/R auto-detect
            else if probe.audioStreams.count == 1 && probe.audioStreams[0].channels == 2 && !hasExistingMvTrack {
                let name = fileURL.lastPathComponent
                let lrHintRe = try? NSRegularExpression(pattern: #"(ktv|双声道|左伴右唱|右伴左唱|原伴唱|karaoke)"#, options: .caseInsensitive)
                let nameHint = lrHintRe?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                if ktvLRHintExts.contains(ext) || nameHint,
                   let sample = decodeMidSampleFFmpeg(ffmpegPath: ffmpeg, fileURL: fileURL, audioIdx: 0, durationSec: probe.durationSec, channels: 2) {
                    let lr = analyzeStereoForLRKtv(left: sample.left, right: sample.right, sampleRate: 22_050)
                    if lr.isLRSplit {
                        onStatus?("检测到左右声道分离 KTV MV，正在自动拆出原唱与伴奏…")
                        let origPan = lr.originalChannel == "L" ? "pan=stereo|c0=c0|c1=c0" : "pan=stereo|c0=c1|c1=c1"
                        let backPan = lr.backingChannel == "L" ? "pan=stereo|c0=c0|c1=c0" : "pan=stereo|c0=c1|c1=c1"
                        let lossless = losslessAudioCodecs.contains(probe.audioStreams[0].codec)
                        if !hasExistingAccompaniment {
                            extractedOrigURL = try extractAudioTrackFFmpeg(
                                ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: 0,
                                outBaseURL: songFolder.appendingPathComponent("MV Original"), panFilter: origPan, lossless: lossless
                            )
                        }
                        extractedBackingURL = try extractAudioTrackFFmpeg(
                            ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: 0,
                            outBaseURL: songFolder.appendingPathComponent("KTake MV Track"), panFilter: backPan, lossless: lossless
                        )
                        mvAudioMeta = KtvMvAudioMeta(
                            kind: "lr_split",
                            originalChannel: lr.originalChannel,
                            backingChannel: lr.backingChannel,
                            correlation: lr.correlation,
                            vocalRatioDb: lr.vocalRatioDb,
                            swapped: false
                        )
                    }
                }
            }

            // 3. Video compat remux/transcode for AVFoundation when container or codec is non-native
            if let v0 = probe.videoStreams.first {
                let nativeCodec = (v0.codec == "h264" || v0.codec == "hevc") && (v0.pixFmt.isEmpty || v0.pixFmt == "yuv420p" || v0.pixFmt == "nv12")
                let a0 = probe.audioStreams.first
                let nativeAudio = a0 == nil || ["aac", "mp3", "alac", "pcm_s16le", "pcm_s24le", "pcm_f32le", "flac"].contains(a0!.codec)
                if !(isNativeContainer && nativeCodec && nativeAudio) {
                    let remuxFirst = (v0.codec == "h264" || v0.codec == "hevc") && (v0.pixFmt.isEmpty || v0.pixFmt == "yuv420p" || v0.pixFmt == "nv12")
                    onStatus?(remuxFirst ? "正在无损封装 MV 画面以便流畅播放…" : "正在硬件转码 \(ext.uppercased()) MV 画面（仅首次缓存）…")
                    let audioIdx = mvAudioMeta?.originalStreamIdx ?? (probe.audioStreams.isEmpty ? -1 : 0)
                    mvCompatURL = try buildCompatMp4FFmpeg(
                        ffmpegPath: ffmpeg,
                        fileURL: fileURL,
                        outMp4: songFolder.appendingPathComponent("MV-Compat.mp4"),
                        remuxFirst: remuxFirst,
                        audioStreamIdx: audioIdx
                    )
                    if !hasExistingAccompaniment && extractedOrigURL == nil && probe.audioStreams.count == 1 {
                        let lossless = losslessAudioCodecs.contains(probe.audioStreams[0].codec)
                        extractedOrigURL = try? extractAudioTrackFFmpeg(
                            ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: 0,
                            outBaseURL: songFolder.appendingPathComponent("MV Original"), lossless: lossless
                        )
                    }
                }
            }

            return PreparedResult(
                probed: true,
                durationSec: probe.durationSec,
                mvCompatURL: mvCompatURL,
                extractedOrigURL: extractedOrigURL,
                extractedBackingURL: extractedBackingURL,
                mvAudioMeta: mvAudioMeta
            )
        }

        // Path 2: Pure-Swift fallback (no FFmpeg installed on user's Mac)
        var workingVideoURL = fileURL
        var mvCompatURL: URL? = nil
        if !isNativeContainer {
            if pureSwiftRemuxExtensions.contains(ext) {
                onStatus?("正在无损封装 \(ext.uppercased()) 视频画面…")
                let remuxed = songFolder.appendingPathComponent("MV-Compat.mp4")
                try await PureSwiftContainerRemuxer.remuxToMP4(sourceURL: fileURL, destinationURL: remuxed)
                workingVideoURL = remuxed
                mvCompatURL = remuxed
            } else {
                throw AppFailure(message: "当前系统未检测到 FFmpeg，暂无法直接解码 \(ext.uppercased()) 格式。安装 FFmpeg（brew install ffmpeg）或转换为 MP4 后即可播放。")
            }
        }

        let asset = AVURLAsset(url: workingVideoURL)
        let durSec = CMTimeGetSeconds((try? await asset.load(.duration)) ?? .zero)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else {
            return PreparedResult(probed: true, durationSec: durSec.isFinite ? durSec : 0, mvCompatURL: mvCompatURL, extractedOrigURL: nil, extractedBackingURL: nil, mvAudioMeta: nil)
        }

        var extractedOrigURL: URL? = nil
        var extractedBackingURL: URL? = nil
        var mvAudioMeta: KtvMvAudioMeta? = nil
        let stemProfile = AccompanimentExtractor.StemEncodingProfile.choose(for: workingVideoURL, durationSec: durSec.isFinite ? durSec : nil)

        if audioTracks.count >= 2 && !hasExistingMvTrack {
            onStatus?("正在识别 MV 内置多音轨（原唱 / 伴奏）…")
            var streams: [StreamInfo] = []
            for (idx, tr) in audioTracks.enumerated() {
                let lang = (try? await tr.load(.languageCode)) ?? ""
                let metaItems = (try? await tr.load(.commonMetadata)) ?? []
                let titleItem = metaItems.first(where: { $0.commonKey == .commonKeyTitle })
                let title = (try? await titleItem?.load(.stringValue)) ?? ""
                streams.append(StreamInfo(
                    kind: "audio", index: idx, streamSpec: "0:\(idx)", codec: "aac",
                    width: 0, height: 0, pixFmt: "", sampleRate: 44_100, channels: 2,
                    language: lang, title: title
                ))
            }
            var cls = classifyKtvAudioStreams(streams)
            if cls.confidence != "metadata", durSec.isFinite && durSec > 8 {
                let seekSec = durSec > 45 ? durSec * 0.35 : (durSec > 16 ? durSec * 0.25 : 0)
                let range = CMTimeRange(
                    start: CMTime(seconds: seekSec, preferredTimescale: 600),
                    duration: CMTime(seconds: min(12.0, max(4.0, durSec - seekSec)), preferredTimescale: 600)
                )
                if let p0 = try? decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[0], sampleRate: 22_050, timeRange: range),
                   let p1 = try? decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[1], sampleRate: 22_050, timeRange: range) {
                    let mono0 = zip(p0.left, p0.right).map { ($0 + $1) * 0.5 }
                    let mono1 = zip(p1.left, p1.right).map { ($0 + $1) * 0.5 }
                    let e0 = measureVocalBandRms(mono0, sampleRate: 22_050)
                    let e1 = measureVocalBandRms(mono1, sampleRate: 22_050)
                    if e0.vocalRms >= 0.005 && e1.vocalRms >= 0.005 {
                        let s0 = e0.vocalRms * (0.65 + 0.35 * (e0.vocalRms / max(1e-6, e0.fullRms)))
                        let s1 = e1.vocalRms * (0.65 + 0.35 * (e1.vocalRms / max(1e-6, e1.fullRms)))
                        let db = 20.0 * log10(max(1e-6, s0) / max(1e-6, s1))
                        if db < -1.0 { cls = MultiTrackClassification(isMultiTrack: true, originalIdx: 1, backingIdx: 0, confidence: "energy") }
                        else if db > 1.0 { cls = MultiTrackClassification(isMultiTrack: true, originalIdx: 0, backingIdx: 1, confidence: "energy") }
                    }
                }
            }
            onStatus?("正在拆出 MV 内置原唱与伴奏音轨…")
            if !hasExistingAccompaniment {
                let pcmO = try decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[cls.originalIdx])
                extractedOrigURL = try AccompanimentExtractor.writeAdaptiveStem(
                    left: pcmO.left, right: pcmO.right,
                    to: songFolder.appendingPathComponent("MV Original.\(stemProfile.fileExtension)"),
                    profile: stemProfile, isVocal: false
                )
            }
            let pcmB = try decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[cls.backingIdx])
            extractedBackingURL = try AccompanimentExtractor.writeAdaptiveStem(
                left: pcmB.left, right: pcmB.right,
                to: songFolder.appendingPathComponent("KTake MV Track.\(stemProfile.fileExtension)"),
                profile: stemProfile, isVocal: false
            )
            mvAudioMeta = KtvMvAudioMeta(
                kind: "multitrack",
                originalStreamIdx: cls.originalIdx,
                backingStreamIdx: cls.backingIdx,
                trackCount: audioTracks.count,
                confidence: cls.confidence,
                swapped: false
            )
        } else if audioTracks.count == 1 && !hasExistingMvTrack {
            let name = fileURL.lastPathComponent
            let lrHintRe = try? NSRegularExpression(pattern: #"(ktv|双声道|左伴右唱|右伴左唱|原伴唱|karaoke)"#, options: .caseInsensitive)
            let nameHint = lrHintRe?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
            if (ktvLRHintExts.contains(ext) || nameHint), durSec.isFinite && durSec > 6 {
                let seekSec = durSec > 45 ? durSec * 0.35 : (durSec > 16 ? durSec * 0.25 : 0)
                let range = CMTimeRange(
                    start: CMTime(seconds: seekSec, preferredTimescale: 600),
                    duration: CMTime(seconds: min(12.0, max(4.0, durSec - seekSec)), preferredTimescale: 600)
                )
                if let sample = try? decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[0], sampleRate: 22_050, timeRange: range) {
                    let lr = analyzeStereoForLRKtv(left: sample.left, right: sample.right, sampleRate: 22_050)
                    if lr.isLRSplit {
                        onStatus?("检测到左右声道分离 KTV MV，正在自动拆出原唱与伴奏…")
                        let full = try decodeAVAssetTrackToStereoPCM(asset: asset, track: audioTracks[0])
                        let origMono = lr.originalChannel == "L" ? full.left : full.right
                        let backMono = lr.backingChannel == "L" ? full.left : full.right
                        if !hasExistingAccompaniment {
                            extractedOrigURL = try AccompanimentExtractor.writeAdaptiveStem(
                                left: origMono, right: origMono,
                                to: songFolder.appendingPathComponent("MV Original.\(stemProfile.fileExtension)"),
                                profile: stemProfile, isVocal: false
                            )
                        }
                        extractedBackingURL = try AccompanimentExtractor.writeAdaptiveStem(
                            left: backMono, right: backMono,
                            to: songFolder.appendingPathComponent("KTake MV Track.\(stemProfile.fileExtension)"),
                            profile: stemProfile, isVocal: false
                        )
                        mvAudioMeta = KtvMvAudioMeta(
                            kind: "lr_split",
                            originalChannel: lr.originalChannel,
                            backingChannel: lr.backingChannel,
                            correlation: lr.correlation,
                            vocalRatioDb: lr.vocalRatioDb,
                            swapped: false
                        )
                    }
                }
            }
        }

        return PreparedResult(
            probed: true,
            durationSec: durSec.isFinite ? durSec : 0,
            mvCompatURL: mvCompatURL,
            extractedOrigURL: extractedOrigURL,
            extractedBackingURL: extractedBackingURL,
            mvAudioMeta: mvAudioMeta
        )
    }

    /// Manually splits any stereo audio or MV file into Left/Right dual-mono Original & Backing stems.
    static func splitMediaLRChannels(
        fileURL: URL,
        songFolder: URL,
        backingDestinationBase: URL,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> (origURL: URL, backingURL: URL, meta: KtvMvAudioMeta) {
        try FileManager.default.createDirectory(at: songFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backingDestinationBase.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let ffmpeg = resolveFFmpegPath(), let probe = probeWithFFmpeg(ffmpegPath: ffmpeg, fileURL: fileURL),
           let s0 = probe.audioStreams.first, s0.channels >= 2 {
            onStatus?("正在分析左右声道原唱 / 伴奏分布…")
            let lr: LRSplitAnalysis
            if let sample = decodeMidSampleFFmpeg(ffmpegPath: ffmpeg, fileURL: fileURL, audioIdx: 0, durationSec: probe.durationSec, channels: 2) {
                lr = analyzeStereoForLRKtv(left: sample.left, right: sample.right, sampleRate: 22_050)
            } else {
                lr = LRSplitAnalysis(isLRSplit: true, originalChannel: "R", backingChannel: "L", correlation: 0, vocalRatioDb: 0)
            }
            onStatus?("正在将左右声道拆分为独立原唱与伴奏音轨…")
            let origPan = lr.originalChannel == "L" ? "pan=stereo|c0=c0|c1=c0" : "pan=stereo|c0=c1|c1=c1"
            let backPan = lr.backingChannel == "L" ? "pan=stereo|c0=c0|c1=c0" : "pan=stereo|c0=c1|c1=c1"
            let lossless = losslessAudioCodecs.contains(s0.codec)
            let origURL = try extractAudioTrackFFmpeg(
                ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: 0,
                outBaseURL: songFolder.appendingPathComponent("MV Original-\(UUID().uuidString.prefix(8))"),
                panFilter: origPan, lossless: lossless
            )
            let backingURL = try extractAudioTrackFFmpeg(
                ffmpegPath: ffmpeg, fileURL: fileURL, streamIdx: 0,
                outBaseURL: backingDestinationBase,
                panFilter: backPan, lossless: lossless
            )
            let meta = KtvMvAudioMeta(
                kind: "lr_split",
                originalChannel: lr.originalChannel,
                backingChannel: lr.backingChannel,
                correlation: lr.correlation,
                vocalRatioDb: lr.vocalRatioDb,
                swapped: false
            )
            return (origURL, backingURL, meta)
        }

        // Pure-native AVAudioFile / AVAssetReader fallback
        onStatus?("正在分析左右声道原唱 / 伴奏分布…")
        let fullL: [Float]
        let fullR: [Float]
        let sr: Double
        if let af = try? AVAudioFile(forReading: fileURL), af.processingFormat.channelCount >= 2 {
            sr = af.processingFormat.sampleRate
            let total = Int(af.length)
            guard let buf = AVAudioPCMBuffer(pcmFormat: af.processingFormat, frameCapacity: AVAudioFrameCount(max(1, total))) else {
                throw AppFailure(message: "无法读取立体声音频缓冲。")
            }
            try af.read(into: buf)
            let n = Int(buf.frameLength)
            guard n > 0, let ch = buf.floatChannelData else {
                throw AppFailure(message: "音频文件为空。")
            }
            fullL = Array(UnsafeBufferPointer(start: ch[0], count: n))
            fullR = Array(UnsafeBufferPointer(start: ch[1], count: n))
        } else {
            let asset = AVURLAsset(url: fileURL)
            guard let track = ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).first else {
                throw AppFailure(message: "找不到可拆分的立体声音轨。")
            }
            let decoded = try decodeAVAssetTrackToStereoPCM(asset: asset, track: track, sampleRate: 44_100.0)
            fullL = decoded.left
            fullR = decoded.right
            sr = 44_100.0
        }
        let n = min(fullL.count, fullR.count)
        guard n > 1024 else { throw AppFailure(message: "音频时长过短，无法拆分左右声道。") }
        let startIdx = min(n / 3, max(0, n - Int(sr * 12)))
        let endIdx = min(n, startIdx + Int(sr * 12))
        let lr = analyzeStereoForLRKtv(
            left: Array(fullL[startIdx..<endIdx]),
            right: Array(fullR[startIdx..<endIdx]),
            sampleRate: sr
        )
        onStatus?("正在将左右声道拆分为独立原唱与伴奏音轨…")
        let origMono = lr.originalChannel == "L" ? fullL : fullR
        let backMono = lr.backingChannel == "L" ? fullL : fullR
        let profile = AccompanimentExtractor.StemEncodingProfile.choose(for: fileURL, durationSec: Double(n) / sr)
        let origURL = try AccompanimentExtractor.writeAdaptiveStem(
            left: origMono, right: origMono,
            to: songFolder.appendingPathComponent("MV Original-\(UUID().uuidString.prefix(8)).\(profile.fileExtension)"),
            profile: profile, isVocal: false
        )
        let backingURL = try AccompanimentExtractor.writeAdaptiveStem(
            left: backMono, right: backMono,
            to: backingDestinationBase.appendingPathExtension(profile.fileExtension),
            profile: profile, isVocal: false
        )
        let meta = KtvMvAudioMeta(
            kind: "lr_split",
            originalChannel: lr.originalChannel,
            backingChannel: lr.backingChannel,
            correlation: lr.correlation,
            vocalRatioDb: lr.vocalRatioDb,
            swapped: false
        )
        return (origURL, backingURL, meta)
    }
}

// MARK: - Pure-Swift Lossless MKV / WebM / FLV -> MP4 Remuxer (Zero-FFmpeg, Apple CoreMedia Native)

enum PureSwiftContainerRemuxer {
    static func remuxToMP4(sourceURL: URL, destinationURL: URL) async throws {
        let ext = sourceURL.pathExtension.lowercased()
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = destinationURL.deletingLastPathComponent().appendingPathComponent(".remux-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: tmp) }

        if ext == "flv" {
            try await remuxFLV(sourceURL: sourceURL, outURL: tmp)
        } else {
            try await remuxMatroska(sourceURL: sourceURL, outURL: tmp)
        }
        guard fm.fileExists(atPath: tmp.path),
              ((try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? 0) > 1024 else {
            throw AppFailure(message: "视频封装失败：文件中不包含 Apple 原生可硬解的 H.264/HEVC 视频轨。")
        }
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: destinationURL)
        }
    }

    // MARK: Matroska / MKV Parser & Lossless Passthrough Writer

    private struct MKVTrack {
        var number: UInt64 = 0
        var type: UInt64 = 0 // 1 = video, 2 = audio
        var codecID: String = ""
        var codecPrivate: Data = Data()
        var width: Int32 = 0
        var height: Int32 = 0
        var sampleRate: Double = 44_100
        var channels: UInt32 = 2
        var bitDepth: UInt32 = 16
        var language: String = ""
        var name: String = ""
    }

    private struct ByteCursor {
        let data: Data
        var pos: Int = 0
        var remaining: Int { data.count - pos }

        mutating func readByte() -> UInt8? {
            guard pos < data.count else { return nil }
            defer { pos += 1 }
            return data[data.startIndex + pos]
        }

        mutating func readBytes(_ count: Int) -> Data? {
            guard count >= 0, pos + count <= data.count else { return nil }
            let start = data.startIndex + pos
            pos += count
            return data.subdata(in: start..<(start + count))
        }

        mutating func readEBMLID() -> UInt32? {
            guard let b0 = readByte() else { return nil }
            var mask: UInt8 = 0x80
            var len = 1
            while len <= 4 && (b0 & mask) == 0 {
                mask >>= 1
                len += 1
            }
            guard len <= 4, pos + (len - 1) <= data.count else { return nil }
            var val = UInt32(b0)
            for _ in 1..<len {
                guard let b = readByte() else { return nil }
                val = (val << 8) | UInt32(b)
            }
            return val
        }

        mutating func readVINT() -> (value: UInt64, unknown: Bool)? {
            guard let b0 = readByte() else { return nil }
            var mask: UInt8 = 0x80
            var len = 1
            while len <= 8 && (b0 & mask) == 0 {
                mask >>= 1
                len += 1
            }
            guard len <= 8, pos + (len - 1) <= data.count else { return nil }
            let dataMask: UInt8 = mask &- 1
            var val = UInt64(b0 & dataMask)
            var allOnes = (b0 & dataMask) == dataMask
            for _ in 1..<len {
                guard let b = readByte() else { return nil }
                val = (val << 8) | UInt64(b)
                if b != 0xFF { allOnes = false }
            }
            return (val, allOnes)
        }

        mutating func readUIntBE(_ count: Int) -> UInt64 {
            var v: UInt64 = 0
            for _ in 0..<count {
                guard let b = readByte() else { break }
                v = (v << 8) | UInt64(b)
            }
            return v
        }

        mutating func readFloatBE(_ count: Int) -> Double {
            if count == 4 {
                let u = UInt32(readUIntBE(4))
                return Double(Float(bitPattern: u))
            } else if count == 8 {
                let u = readUIntBE(8)
                return Double(bitPattern: u)
            }
            pos = min(data.count, pos + count)
            return 0
        }
    }

    private static func makeVideoFormatDesc(track: MKVTrack) -> CMVideoFormatDescription? {
        let codecType: CMVideoCodecType
        let atomKey: String
        if track.codecID == "V_MPEG4/ISO/AVC" {
            codecType = kCMVideoCodecType_H264
            atomKey = "avcC"
        } else if track.codecID == "V_MPEGH/ISO/HEVC" {
            codecType = kCMVideoCodecType_HEVC
            atomKey = "hvcC"
        } else {
            return nil
        }
        guard !track.codecPrivate.isEmpty else { return nil }
        let ext: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: [atomKey: track.codecPrivate]
        ]
        var desc: CMVideoFormatDescription?
        let st = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: max(16, track.width),
            height: max(16, track.height),
            extensions: ext as CFDictionary,
            formatDescriptionOut: &desc
        )
        return st == noErr ? desc : nil
    }

    private static func buildESDSBox(audioSpecificConfig asc: Data) -> Data {
        func lenBytes(_ n: Int) -> [UInt8] { [UInt8(n & 0x7F)] }
        let decSpecific = Data([0x05]) + Data(lenBytes(asc.count)) + asc
        var decConfig = Data([0x04]) + Data(lenBytes(13 + decSpecific.count))
        decConfig.append(contentsOf: [0x40, 0x15, 0x00, 0x00, 0x00, 0x00, 0x03, 0xE8, 0x00, 0x00, 0x03, 0xE8, 0x00])
        decConfig.append(decSpecific)
        let slConfig = Data([0x06, 0x01, 0x02])
        var esDesc = Data([0x03]) + Data(lenBytes(3 + decConfig.count + slConfig.count))
        esDesc.append(contentsOf: [0x00, 0x01, 0x00])
        esDesc.append(decConfig)
        esDesc.append(slConfig)
        // CoreAudio magicCookie for kAudioFormatMPEG4AAC expects raw ES_Descriptor (tag 0x03), without 4-byte MP4 box header.
        return esDesc
    }

    private static func makeAudioFormatDesc(track: MKVTrack) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = track.sampleRate > 0 ? track.sampleRate : 44_100
        asbd.mChannelsPerFrame = max(1, track.channels)
        var cookie: Data? = nil

        if track.codecID.hasPrefix("A_AAC") {
            asbd.mFormatID = kAudioFormatMPEG4AAC
            asbd.mFramesPerPacket = 1024
            if !track.codecPrivate.isEmpty {
                cookie = buildESDSBox(audioSpecificConfig: track.codecPrivate)
            } else {
                // Synthesize basic AAC-LC AudioSpecificConfig from sampleRate + channels
                let srTable = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
                let srIdx = srTable.firstIndex(of: Int(asbd.mSampleRate.rounded())) ?? 4
                let b0 = UInt8((2 << 3) | ((srIdx >> 1) & 0x07))
                let b1 = UInt8(((srIdx & 1) << 7) | (Int(asbd.mChannelsPerFrame) << 3))
                cookie = buildESDSBox(audioSpecificConfig: Data([b0, b1]))
            }
        } else if track.codecID == "A_MPEG/L3" {
            asbd.mFormatID = kAudioFormatMPEGLayer3
            asbd.mFramesPerPacket = 1152
        } else if track.codecID == "A_AC3" {
            asbd.mFormatID = kAudioFormatAC3
            asbd.mFramesPerPacket = 1536
        } else if track.codecID == "A_EAC3" {
            asbd.mFormatID = kAudioFormatEnhancedAC3
            asbd.mFramesPerPacket = 1536
        } else {
            return nil
        }

        var desc: CMAudioFormatDescription?
        let st: OSStatus
        if let cookie {
            st = cookie.withUnsafeBytes { raw in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: cookie.count,
                    magicCookie: raw.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            }
        } else {
            st = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        return st == noErr ? desc : nil
    }

    private static func makeSampleBuffer(
        payload: Data,
        formatDesc: CMFormatDescription,
        ptsSec: Double,
        dtsSec: Double? = nil,
        durationSec: Double = 0,
        isSync: Bool = true
    ) -> CMSampleBuffer? {
        guard !payload.isEmpty else { return nil }
        var blockBuf: CMBlockBuffer?
        let count = payload.count
        var st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard st == kCMBlockBufferNoErr, let bb = blockBuf else { return nil }
        st = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: count
            )
        }
        guard st == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: durationSec > 0 ? CMTime(seconds: durationSec, preferredTimescale: 90_000) : .invalid,
            presentationTimeStamp: CMTime(seconds: max(0, ptsSec), preferredTimescale: 90_000),
            decodeTimeStamp: dtsSec.map { CMTime(seconds: max(0, $0), preferredTimescale: 90_000) } ?? .invalid
        )
        var size = count
        var sampleBuf: CMSampleBuffer?
        st = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuf
        )
        guard st == noErr, let sb = sampleBuf else { return nil }
        if !isSync, let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }

    private static func remuxMatroska(sourceURL: URL, outURL: URL) async throws {
        let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        var cur = ByteCursor(data: data)

        var timestampScaleNs: UInt64 = 1_000_000
        var tracks: [MKVTrack] = []
        var segmentStart = 0
        var segmentEnd = data.count

        // Pass 1: Locate Segment -> Info & Tracks
        while cur.remaining > 2 {
            guard let id = cur.readEBMLID(), let sz = cur.readVINT() else { break }
            let endPos = sz.unknown ? data.count : min(data.count, cur.pos + Int(sz.value))
            if id == 0x18538067 { // Segment
                segmentStart = cur.pos
                segmentEnd = endPos
                break
            } else {
                cur.pos = endPos
            }
        }
        guard segmentStart > 0 else {
            throw AppFailure(message: "无法解析 MKV / WebM 文件头。")
        }

        cur.pos = segmentStart
        var firstClusterPos: Int? = nil
        while cur.pos < segmentEnd {
            let elemStart = cur.pos
            guard let id = cur.readEBMLID(), let sz = cur.readVINT() else { break }
            let elemEnd = sz.unknown ? segmentEnd : min(segmentEnd, cur.pos + Int(sz.value))
            if id == 0x1549A966 { // Info
                while cur.pos < elemEnd {
                    guard let cid = cur.readEBMLID(), let csz = cur.readVINT() else { break }
                    let cend = min(elemEnd, cur.pos + Int(csz.value))
                    if cid == 0x2AD7B1 { timestampScaleNs = cur.readUIntBE(Int(csz.value)) }
                    cur.pos = cend
                }
            } else if id == 0x1654AE6B { // Tracks
                while cur.pos < elemEnd {
                    guard let tid = cur.readEBMLID(), let tsz = cur.readVINT() else { break }
                    let tend = min(elemEnd, cur.pos + Int(tsz.value))
                    if tid == 0xAE { // TrackEntry
                        var tr = MKVTrack()
                        while cur.pos < tend {
                            guard let fid = cur.readEBMLID(), let fsz = cur.readVINT() else { break }
                            let fend = min(tend, cur.pos + Int(fsz.value))
                            let len = Int(fsz.value)
                            switch fid {
                            case 0xD7: tr.number = cur.readUIntBE(len)
                            case 0x83: tr.type = cur.readUIntBE(len)
                            case 0x86:
                                if let d = cur.readBytes(len) { tr.codecID = String(data: d, encoding: .utf8) ?? "" }
                            case 0x63A2:
                                if let d = cur.readBytes(len) { tr.codecPrivate = d }
                            case 0x22B59C:
                                if let d = cur.readBytes(len) { tr.language = String(data: d, encoding: .utf8) ?? "" }
                            case 0x536E:
                                if let d = cur.readBytes(len) { tr.name = String(data: d, encoding: .utf8) ?? "" }
                            case 0xE0: // Video
                                while cur.pos < fend {
                                    guard let vid = cur.readEBMLID(), let vsz = cur.readVINT() else { break }
                                    let vend = min(fend, cur.pos + Int(vsz.value))
                                    if vid == 0xB0 { tr.width = Int32(cur.readUIntBE(Int(vsz.value))) }
                                    else if vid == 0xBA { tr.height = Int32(cur.readUIntBE(Int(vsz.value))) }
                                    cur.pos = vend
                                }
                            case 0xE1: // Audio
                                while cur.pos < fend {
                                    guard let aid = cur.readEBMLID(), let asz = cur.readVINT() else { break }
                                    let aend = min(fend, cur.pos + Int(asz.value))
                                    if aid == 0xB5 { tr.sampleRate = cur.readFloatBE(Int(asz.value)) }
                                    else if aid == 0x9F { tr.channels = UInt32(cur.readUIntBE(Int(asz.value))) }
                                    else if aid == 0x6264 { tr.bitDepth = UInt32(cur.readUIntBE(Int(asz.value))) }
                                    cur.pos = aend
                                }
                            default: break
                            }
                            cur.pos = fend
                        }
                        if tr.number > 0 { tracks.append(tr) }
                    }
                    cur.pos = tend
                }
            } else if id == 0x1F43B675 { // First Cluster
                firstClusterPos = elemStart
                if !tracks.isEmpty { break }
            }
            cur.pos = elemEnd
        }

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        var trackWriters: [UInt64: (input: AVAssetWriterInput, desc: CMFormatDescription, isVideo: Bool, framesPerPacket: Double, sampleRate: Double)] = [:]
        var hasVideo = false

        for tr in tracks {
            if tr.type == 1 && !hasVideo, let vDesc = makeVideoFormatDesc(track: tr) {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vDesc)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    trackWriters[tr.number] = (input, vDesc, true, 0, 0)
                    hasVideo = true
                }
            } else if tr.type == 2, let aDesc = makeAudioFormatDesc(track: tr) {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aDesc)
                input.expectsMediaDataInRealTime = false
                if !tr.language.isEmpty { input.extendedLanguageTag = tr.language }
                if !tr.name.isEmpty {
                    let metaItem = AVMutableMetadataItem()
                    metaItem.keySpace = .common
                    metaItem.key = AVMetadataKey.commonKeyTitle as NSString
                    metaItem.value = tr.name as NSString
                    input.metadata = [metaItem]
                }
                if writer.canAdd(input) {
                    writer.add(input)
                    let fpp: Double = tr.codecID == "A_MPEG/L3" ? 1152 : (tr.codecID == "A_AC3" || tr.codecID == "A_EAC3" ? 1536 : 1024)
                    trackWriters[tr.number] = (input, aDesc, false, fpp, tr.sampleRate > 0 ? tr.sampleRate : 44_100)
                }
            }
        }
        guard hasVideo else {
            throw AppFailure(message: "该 MKV/WebM 视频轨不是 H.264/HEVC，暂无法无损封装（可安装 FFmpeg 解锁全编码转码）。")
        }

        // Pass 2: Index all track packets as lightweight ranges into mmap'd Data (zero copy, exact B-frame DTS & monotonic audio PTS)
        struct RawPacket {
            let offset: Int
            let length: Int
            let absTs: Double
            let isKey: Bool
        }
        let scaleSec = Double(timestampScaleNs) / 1_000_000_000.0
        var packetsByTrack: [UInt64: [RawPacket]] = [:]
        var globalMinTs: Double = .greatestFiniteMagnitude

        func collectBlock(blockStart: Int, blockLength: Int, clusterTs: UInt64, isSimpleBlock: Bool) {
            guard blockStart >= 0, blockStart + blockLength <= data.count else { return }
            let slice = data.subdata(in: (data.startIndex + blockStart)..<(data.startIndex + blockStart + blockLength))
            var bc = ByteCursor(data: slice)
            guard let tn = bc.readVINT(), let tw = trackWriters[tn.value],
                  let tHi = bc.readByte(), let tLo = bc.readByte(),
                  let flags = bc.readByte() else { return }
            let relTs = Int16(bitPattern: (UInt16(tHi) << 8) | UInt16(tLo))
            let absTs = Double(Int64(clusterTs) + Int64(relTs)) * scaleSec
            if absTs < globalMinTs { globalMinTs = absTs }
            let isKey = isSimpleBlock ? ((flags & 0x80) != 0) : true
            let lacing = (flags >> 1) & 0x03

            var ranges: [(Int, Int)] = []
            if lacing == 0 {
                let len = bc.remaining
                if len > 0 { ranges.append((blockStart + bc.pos, len)) }
            } else {
                guard let countByte = bc.readByte() else { return }
                let numFrames = Int(countByte) + 1
                var sizes: [Int] = []
                if lacing == 1 {
                    for _ in 0..<(numFrames - 1) {
                        var s = 0
                        while let b = bc.readByte() { s += Int(b); if b < 255 { break } }
                        sizes.append(s)
                    }
                    sizes.append(max(0, bc.remaining - sizes.reduce(0, +)))
                } else if lacing == 2 {
                    sizes = Array(repeating: bc.remaining / max(1, numFrames), count: numFrames)
                } else if lacing == 3, let first = bc.readVINT() {
                    var curS = Int(first.value); sizes.append(curS)
                    for _ in 1..<(numFrames - 1) {
                        guard let b0 = bc.readByte() else { break }
                        var mask: UInt8 = 0x80; var len = 1
                        while len <= 8 && (b0 & mask) == 0 { mask >>= 1; len += 1 }
                        var raw = Int64(b0 & (mask &- 1))
                        for _ in 1..<len { guard let b = bc.readByte() else { break }; raw = (raw << 8) | Int64(b) }
                        curS += Int(raw - ((Int64(1) << (7 * len - 1)) - 1))
                        sizes.append(max(0, curS))
                    }
                    sizes.append(max(0, bc.remaining - sizes.reduce(0, +)))
                }
                for sz in sizes {
                    if sz > 0, bc.pos + sz <= slice.count {
                        ranges.append((blockStart + bc.pos, sz))
                        bc.pos += sz
                    }
                }
            }

            let frameDur = tw.isVideo ? 0.0 : (tw.framesPerPacket / max(8000.0, tw.sampleRate))
            var list = packetsByTrack[tn.value] ?? []
            for (i, r) in ranges.enumerated() {
                list.append(RawPacket(offset: r.0, length: r.1, absTs: absTs + Double(i) * frameDur, isKey: i == 0 ? isKey : false))
            }
            packetsByTrack[tn.value] = list
        }

        cur.pos = firstClusterPos ?? segmentStart
        while cur.pos < segmentEnd {
            let startPos = cur.pos
            guard let id = cur.readEBMLID(), let sz = cur.readVINT() else { break }
            let elemEnd = sz.unknown ? segmentEnd : min(segmentEnd, cur.pos + Int(sz.value))
            if id == 0x1F43B675 {
                var clusterTs: UInt64 = 0
                while cur.pos < elemEnd {
                    let cStart = cur.pos
                    guard let cid = cur.readEBMLID(), let csz = cur.readVINT() else { break }
                    let cend = csz.unknown ? elemEnd : min(elemEnd, cur.pos + Int(csz.value))
                    if cid == 0xE7 {
                        clusterTs = cur.readUIntBE(Int(csz.value))
                    } else if cid == 0xA3 {
                        collectBlock(blockStart: cur.pos, blockLength: cend - cur.pos, clusterTs: clusterTs, isSimpleBlock: true)
                    } else if cid == 0xA0 {
                        while cur.pos < cend {
                            let bStart = cur.pos
                            guard let bid = cur.readEBMLID(), let bsz = cur.readVINT() else { break }
                            let bend = min(cend, cur.pos + Int(bsz.value))
                            if bid == 0xA1 {
                                collectBlock(blockStart: cur.pos, blockLength: bend - cur.pos, clusterTs: clusterTs, isSimpleBlock: false)
                            }
                            cur.pos = max(bend, bStart + 1)
                        }
                    }
                    cur.pos = max(cend, cStart + 1)
                }
            }
            cur.pos = max(elemEnd, startPos + 1)
        }

        if !globalMinTs.isFinite { globalMinTs = 0 }

        var videoReorderShift = 0.0
        var videoDtsByTrack: [UInt64: [Double]] = [:]
        for (tn, tw) in trackWriters where tw.isVideo {
            guard let pkts = packetsByTrack[tn], !pkts.isEmpty else { continue }
            let rawPts = pkts.map { max(0.0, $0.absTs - globalMinTs) }
            let hasOutOfOrder = zip(rawPts, rawPts.dropFirst()).contains { $1 < $0 - 0.0005 }
            if hasOutOfOrder {
                let sortedPts = rawPts.sorted()
                var maxLag = 0.0
                for i in 0..<rawPts.count {
                    maxLag = max(maxLag, sortedPts[i] - rawPts[i])
                }
                videoReorderShift = max(videoReorderShift, maxLag)
                var dts = sortedPts
                for i in 1..<dts.count where dts[i] <= dts[i - 1] {
                    dts[i] = dts[i - 1] + 0.001
                }
                videoDtsByTrack[tn] = dts
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? AppFailure(message: "无法启动 MP4 写入器。")
        }
        let sessionStart = videoReorderShift > 0
            ? CMTime(seconds: videoReorderShift, preferredTimescale: 90_000)
            : .zero
        writer.startSession(atSourceTime: sessionStart)

        let feedQueue = DispatchQueue(label: "com.ktake.mac.mkv.remux", qos: .userInitiated)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for (tn, tw) in trackWriters {
                let pkts = packetsByTrack[tn] ?? []
                let dtsList = videoDtsByTrack[tn]
                let frameDur = tw.isVideo ? 0.0 : (tw.framesPerPacket / max(8000.0, tw.sampleRate))
                var idx = 0
                var lastAudioPts = -1.0
                var finished = false
                group.enter()
                tw.input.requestMediaDataWhenReady(on: feedQueue) {
                    while !finished && tw.input.isReadyForMoreMediaData {
                        if writer.status != .writing || idx >= pkts.count {
                            finished = true
                            tw.input.markAsFinished()
                            group.leave()
                            return
                        }
                        let pkt = pkts[idx]
                        let dtsOpt: Double? = dtsList?[idx]
                        var pts = max(0.0, pkt.absTs - globalMinTs) + videoReorderShift
                        if let d = dtsOpt, pts < d { pts = d }
                        if !tw.isVideo {
                            if lastAudioPts >= 0 && pts <= lastAudioPts + 0.0005 {
                                pts = lastAudioPts + max(0.001, frameDur)
                            }
                            lastAudioPts = pts
                        }
                        let payload = data.subdata(in: (data.startIndex + pkt.offset)..<(data.startIndex + pkt.offset + pkt.length))
                        idx += 1
                        if let sb = makeSampleBuffer(
                            payload: payload, formatDesc: tw.desc, ptsSec: pts,
                            dtsSec: dtsOpt, durationSec: frameDur, isSync: tw.isVideo ? pkt.isKey : true
                        ) {
                            tw.input.append(sb)
                        }
                    }
                }
            }
            group.notify(queue: feedQueue) {
                cont.resume()
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? AppFailure(message: "MKV 无损封装 MP4 失败。")
        }
    }

    // MARK: FLV Parser & Lossless Passthrough Writer (H.264 + AAC/MP3)

    private static func remuxFLV(sourceURL: URL, outURL: URL) async throws {
        let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard data.count > 13,
              data[0] == 0x46, data[1] == 0x4C, data[2] == 0x56 else {
            throw AppFailure(message: "无效的 FLV 文件头。")
        }
        let headerLen = Int(UInt32(data[5]) << 24 | UInt32(data[6]) << 16 | UInt32(data[7]) << 8 | UInt32(data[8]))
        var pos = headerLen + 4 // skip PreviousTagSize0

        var avcC: Data? = nil
        var aacASC: Data? = nil
        var audioFormatCode: UInt8 = 0
        var audioSampleRate: Double = 44_100
        var audioChannels: UInt32 = 2
        struct FlvPacket { let isVideo: Bool; let ptsSec: Double; let dtsSec: Double; let isKey: Bool; let payload: Data }
        var packets: [FlvPacket] = []

        while pos + 11 <= data.count {
            let tagType = data[pos]
            let dataSize = (Int(data[pos + 1]) << 16) | (Int(data[pos + 2]) << 8) | Int(data[pos + 3])
            let tsLow = (UInt32(data[pos + 4]) << 16) | (UInt32(data[pos + 5]) << 8) | UInt32(data[pos + 6])
            let tsExt = UInt32(data[pos + 7]) << 24
            let dtsMs = tsExt | tsLow
            let bodyStart = pos + 11
            let bodyEnd = bodyStart + dataSize
            guard bodyEnd <= data.count else { break }

            if tagType == 9 && dataSize >= 5 { // Video
                let b0 = data[bodyStart]
                let frameType = (b0 >> 4) & 0x0F
                let codecId = b0 & 0x0F
                if codecId == 7 { // AVC
                    let pktType = data[bodyStart + 1]
                    var cts = (Int32(data[bodyStart + 2]) << 16) | (Int32(data[bodyStart + 3]) << 8) | Int32(data[bodyStart + 4])
                    if (cts & 0x800000) != 0 { cts |= Int32(bitPattern: 0xFF000000) }
                    let payload = data.subdata(in: (bodyStart + 5)..<bodyEnd)
                    if pktType == 0 {
                        avcC = payload
                    } else if pktType == 1 && !payload.isEmpty {
                        let dtsSec = Double(dtsMs) / 1000.0
                        let ptsSec = Double(Int64(dtsMs) + Int64(cts)) / 1000.0
                        packets.append(FlvPacket(isVideo: true, ptsSec: ptsSec, dtsSec: dtsSec, isKey: frameType == 1, payload: payload))
                    }
                }
            } else if tagType == 8 && dataSize >= 2 { // Audio
                let b0 = data[bodyStart]
                let fmt = (b0 >> 4) & 0x0F
                let srIdx = (b0 >> 2) & 0x03
                let srList = [5512.0, 11025.0, 22050.0, 44100.0]
                audioSampleRate = srList[Int(srIdx)]
                audioChannels = ((b0 & 0x01) == 1) ? 2 : 1
                audioFormatCode = fmt
                if fmt == 10 { // AAC
                    let pktType = data[bodyStart + 1]
                    let payload = data.subdata(in: (bodyStart + 2)..<bodyEnd)
                    if pktType == 0 {
                        aacASC = payload
                    } else if pktType == 1 && !payload.isEmpty {
                        let t = Double(dtsMs) / 1000.0
                        packets.append(FlvPacket(isVideo: false, ptsSec: t, dtsSec: t, isKey: true, payload: payload))
                    }
                } else if fmt == 2 { // MP3
                    let payload = data.subdata(in: (bodyStart + 1)..<bodyEnd)
                    if !payload.isEmpty {
                        let t = Double(dtsMs) / 1000.0
                        packets.append(FlvPacket(isVideo: false, ptsSec: t, dtsSec: t, isKey: true, payload: payload))
                    }
                }
            }
            pos = bodyEnd + 4
        }

        guard let avcC, !avcC.isEmpty else {
            throw AppFailure(message: "该 FLV 视频轨不是 H.264，暂无法无损封装。")
        }
        var vTrack = MKVTrack()
        vTrack.codecID = "V_MPEG4/ISO/AVC"
        vTrack.codecPrivate = avcC
        vTrack.width = 1920; vTrack.height = 1080
        guard let vDesc = makeVideoFormatDesc(track: vTrack) else {
            throw AppFailure(message: "无法创建 FLV 视频格式描述。")
        }

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vDesc)
        vInput.expectsMediaDataInRealTime = false
        writer.add(vInput)

        var aInput: AVAssetWriterInput? = nil
        var aDesc: CMAudioFormatDescription? = nil
        if audioFormatCode == 10 || audioFormatCode == 2 {
            var aTrack = MKVTrack()
            aTrack.codecID = audioFormatCode == 10 ? "A_AAC" : "A_MPEG/L3"
            aTrack.codecPrivate = aacASC ?? Data()
            aTrack.sampleRate = audioSampleRate
            aTrack.channels = audioChannels
            if let ad = makeAudioFormatDesc(track: aTrack) {
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: ad)
                ai.expectsMediaDataInRealTime = false
                if writer.canAdd(ai) {
                    writer.add(ai)
                    aInput = ai
                    aDesc = ad
                }
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? AppFailure(message: "无法启动 FLV 转 MP4 写入器。")
        }
        writer.startSession(atSourceTime: .zero)

        let baseTs = packets.map(\.dtsSec).min() ?? 0
        for p in packets where writer.status == .writing {
            if p.isVideo {
                guard let sb = makeSampleBuffer(
                    payload: p.payload, formatDesc: vDesc,
                    ptsSec: max(0, p.ptsSec - baseTs), dtsSec: max(0, p.dtsSec - baseTs), isSync: p.isKey
                ) else { continue }
                var waits = 0
                while !vInput.isReadyForMoreMediaData && writer.status == .writing && waits < 120 {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    waits += 1
                }
                if writer.status == .writing && vInput.isReadyForMoreMediaData { vInput.append(sb) }
            } else if let aInput, let aDesc {
                guard let sb = makeSampleBuffer(
                    payload: p.payload, formatDesc: aDesc,
                    ptsSec: max(0, p.ptsSec - baseTs), isSync: true
                ) else { continue }
                var waits = 0
                while !aInput.isReadyForMoreMediaData && writer.status == .writing && waits < 120 {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    waits += 1
                }
                if writer.status == .writing && aInput.isReadyForMoreMediaData { aInput.append(sb) }
            }
        }

        vInput.markAsFinished()
        aInput?.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? AppFailure(message: "FLV 无损封装 MP4 失败。")
        }
    }
}
