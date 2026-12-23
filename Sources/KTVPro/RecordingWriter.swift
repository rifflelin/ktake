@preconcurrency import AVFoundation
import os

/// A bounded, preallocated handoff. The audio tap never waits for the disk queue.
/// A full pool is reported as an interrupted take instead of silently losing audio.
final class RecordingWriter: @unchecked Sendable {
    struct Result {
        let frames: AVAudioFramePosition
        let issue: String?
        let firstHostTime: UInt64?
    }
    private struct State {
        var free: [AVAudioPCMBuffer]
        var accepting = true
        var issue: String?
        var frames: AVAudioFramePosition = 0
        var firstHostTime: UInt64?
    }
    private let state: OSAllocatedUnfairLock<State>
    private let queue = DispatchQueue(label: "studio.ktvpro.recording", qos: .userInitiated)
    private var file: AVAudioFile?
    let format: AVAudioFormat

    init(url: URL, format: AVAudioFormat, capacity: AVAudioFrameCount = 8192, poolSize: Int = 32) throws {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount == 1 else {
            throw AppFailure(message: "录音格式必须是单声道浮点音频。")
        }
        self.format = format
        var buffers: [AVAudioPCMBuffer] = []
        for _ in 0..<poolSize {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw AppFailure(message: "无法准备录音缓冲区。")
            }
            buffers.append(buffer)
        }
        state = OSAllocatedUnfairLock(initialState: State(free: buffers))
        // 24-bit PCM WAV on disk; float32 in the processing graph.
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    var issue: String? { state.withLock { $0.issue } }

    func append(_ input: AVAudioPCMBuffer, at time: AVAudioTime) {
        append(input, hostTime: time.isHostTimeValid ? time.hostTime : nil)
    }

    func append(_ input: AVAudioPCMBuffer, hostTime: UInt64?) {
        // Tap buffers belong to the engine and must be copied before returning.
        guard let destination = state.withLock({ state -> AVAudioPCMBuffer? in
            guard state.accepting else { return nil }
            guard let buffer = state.free.popLast(), input.frameLength <= buffer.frameCapacity else {
                state.issue = "磁盘写入跟不上录音，或设备缓冲区发生变化。录音已停止，请检查保存空间和音频设备。"
                state.accepting = false
                return nil
            }
            return buffer
        }) else { return }
        destination.frameLength = input.frameLength
        guard let source = input.floatChannelData?[0], let target = destination.floatChannelData?[0] else {
            state.withLock { $0.free.append(destination); $0.accepting = false; $0.issue = "无法读取麦克风音频。" }
            return
        }
        target.update(from: source, count: Int(input.frameLength))
        // Enqueue while holding the state lock so finish cannot overtake an accepted buffer.
        state.withLock { state in
            guard state.accepting else { state.free.append(destination); return }
            queue.async { [self] in
                do {
                    try file?.write(from: destination)
                    self.state.withLock {
                        if $0.frames == 0 { $0.firstHostTime = hostTime }
                        $0.frames += AVAudioFramePosition(destination.frameLength)
                    }
                } catch {
                    self.state.withLock { $0.issue = "保存录音失败：\(error.localizedDescription)"; $0.accepting = false }
                }
                self.state.withLock { $0.free.append(destination) }
            }
        }
    }

    func finish(_ completion: @escaping (Result) -> Void) {
        state.withLock { state in
            state.accepting = false
            queue.async { [self] in
                file = nil // Flush and close the WAV before publishing it to the UI.
                let result = self.state.withLock { Result(frames: $0.frames, issue: $0.issue, firstHostTime: $0.firstHostTime) }
                DispatchQueue.main.async { completion(result) }
            }
        }
    }
}

struct RecordedTimelineRange: Identifiable, Equatable {
    let startSec: Double
    let endSec: Double
    var id: String { String(format: "%.2f-%.2f", startSec, endSec) }
}

struct RecordedSegmentFile: Sendable {
    let url: URL
    let startSongSec: Double
    let durationSec: Double
    let sampleRate: Double

    var endSongSec: Double { startSongSec + durationSec }
}

enum RecordingSegmentCompositor {
    static func mergedCoverageRanges(sealed: [RecordedSegmentFile], liveStartSec: Double?, liveEndSec: Double?) -> [RecordedTimelineRange] {
        var raw: [(Double, Double)] = sealed.compactMap { seg in
            seg.durationSec >= 0.05 ? (seg.startSongSec, seg.endSongSec) : nil
        }
        if let s = liveStartSec, let e = liveEndSec, e > s + 0.02 {
            raw.append((s, e))
        }
        guard !raw.isEmpty else { return [] }
        raw.sort { $0.0 < $1.0 }
        var merged: [RecordedTimelineRange] = []
        var curS = raw[0].0
        var curE = raw[0].1
        for (s, e) in raw.dropFirst() {
            if s <= curE + 0.08 {
                curE = max(curE, e)
            } else {
                merged.append(RecordedTimelineRange(startSec: curS, endSec: curE))
                curS = s
                curE = e
            }
        }
        merged.append(RecordedTimelineRange(startSec: curS, endSec: curE))
        return merged
    }

    /// Composites chronologically ordered mono WAV segments onto one 24-bit mono WAV aligned to `earliestStart`.
    /// Later segments overwrite earlier segments with a smooth 15ms raised-cosine crossfade at punch boundaries;
    /// skipped gaps remain clean silence.
    static func composite(
        segments: [RecordedSegmentFile],
        to destinationURL: URL,
        crossfadeMs: Double = 15.0
    ) throws -> (captureSongSec: Double, durationSec: Double, sampleRate: Double)? {
        let valid = segments.filter { $0.durationSec >= 0.05 && FileManager.default.fileExists(atPath: $0.url.path) }
        guard !valid.isEmpty else { return nil }

        // Fast path: single segment -> move directly without re-encoding
        if valid.count == 1 {
            let only = valid[0]
            if only.url.standardizedFileURL != destinationURL.standardizedFileURL {
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try? FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.moveItem(at: only.url, to: destinationURL)
            }
            return (only.startSongSec, only.durationSec, only.sampleRate)
        }

        let sampleRate = valid[0].sampleRate
        let earliest = valid.map(\.startSongSec).min() ?? 0
        let latest = valid.map(\.endSongSec).max() ?? earliest
        let totalFrames = max(1, Int(ceil((latest - earliest) * sampleRate)))
        var mix = [Float](repeating: 0, count: totalFrames)
        let maxFade = max(1, Int((crossfadeMs / 1000.0) * sampleRate))

        for seg in valid {
            let audioFile = try AVAudioFile(forReading: seg.url)
            let frameCount = Int(audioFile.length)
            guard frameCount > 0,
                  let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: audioFile.processingFormat.sampleRate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
                continue
            }
            try audioFile.read(into: buffer)
            guard let ptr = buffer.floatChannelData?[0] else { continue }
            let n = Int(buffer.frameLength)
            let offset = max(0, Int(((seg.startSongSec - earliest) * sampleRate).rounded()))
            let count = min(n, totalFrames - offset)
            if count <= 0 { continue }
            let fLen = min(maxFade, count / 4)
            for i in 0..<count {
                let s = ptr[i]
                let dst = offset + i
                if fLen > 0 && i < fLen {
                    let w = 0.5 - 0.5 * cos(Float.pi * Float(i) / Float(fLen))
                    mix[dst] = mix[dst] * (1.0 - w) + s * w
                } else if fLen > 0 && i >= count - fLen {
                    let rem = count - 1 - i
                    let w = 0.5 - 0.5 * cos(Float.pi * Float(rem) / Float(fLen))
                    mix[dst] = mix[dst] * (1.0 - w) + s * w
                } else {
                    mix[dst] = s
                }
            }
        }

        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw AppFailure(message: "无法创建合成输出音频格式。")
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        let outFile = try AVAudioFile(forWriting: destinationURL, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)

        let chunkSize = 32_768
        var cursor = 0
        while cursor < totalFrames {
            let n = min(chunkSize, totalFrames - cursor)
            guard let chunk = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(n)),
                  let dst = chunk.floatChannelData?[0] else { break }
            chunk.frameLength = AVAudioFrameCount(n)
            mix.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!.advanced(by: cursor), count: n)
            }
            try outFile.write(from: chunk)
            cursor += n
        }

        return (earliest, Double(totalFrames) / sampleRate, sampleRate)
    }
}
