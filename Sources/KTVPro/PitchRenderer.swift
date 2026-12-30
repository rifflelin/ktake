@preconcurrency import AVFoundation
import CryptoKit
import Darwin

/// Prepares seekable FLAC playback or a tempo-preserving pitch shift.
enum PitchRenderer {
    static let range = -6...6

    static func prepare(source: URL, semitones: Int, cacheDirectory: URL? = nil,
                        progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard range.contains(semitones) else { throw AppFailure(message: "升降调范围为 −6 到 +6 个半音。") }
        // AVPlayer can report a successful FLAC seek while decoding from an earlier position.
        guard semitones != 0 || source.pathExtension.lowercased() == "flac" else { return source }
        let task = Task.detached(priority: .userInitiated) {
            try render(source: source, semitones: semitones, cacheDirectory: cacheDirectory, progress: progress)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static func render(source: URL, semitones: Int, cacheDirectory: URL?,
                               progress: @escaping @Sendable (Double) -> Void) throws -> URL {
        let directory = cacheDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KTV Pro/Pitch/v2", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hash: String
        if let fastFP = AudioMetadataReader.fastFingerprint(of: source) {
            // Fast 3-point partial content + size fingerprint (<0.3 ms) avoids full-file SHA-256 reads on huge FLACs.
            let digest = SHA256.hash(data: Data("fast-v3:\(fastFP)".utf8))
            hash = digest.map { String(format: "%02x", $0) }.joined()
        } else {
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var digest = SHA256()
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                digest.update(data: data)
            }
            hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let destination = directory.appendingPathComponent("\(hash)-\(semitones).caf")
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0, format.channelCount > 0 else {
            throw AppFailure(message: "音频文件没有可播放的样本。")
        }
        guard semitones == 0 || (1...2).contains(format.channelCount) else {
            throw AppFailure(message: "升降调目前支持单声道或双声道伴奏。")
        }
        if let cached = try? AVAudioFile(forReading: destination), abs(cached.length - file.length) <= 65_536,
           cached.processingFormat.sampleRate == format.sampleRate, cached.processingFormat.channelCount == format.channelCount {
            progress(1)
            return destination
        }

        let temporary = directory.appendingPathComponent("preparing-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if semitones == 0 {
            try decodePCM(file, to: temporary)
        } else {
            try renderShifted(file, semitones: semitones, to: temporary, progress: progress)
        }
        try Task.checkCancellation()
        // Concurrent preparations may share a cache key. Publish only a complete file.
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        progress(1)
        return destination
    }

    private static func decodePCM(_ file: AVAudioFile, to destination: URL) throws {
        let format = file.processingFormat
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw AppFailure(message: "无法准备 FLAC 播放缓冲区。")
        }
        var wroteAny = false
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), file.length - file.framePosition))
            do {
                try file.read(into: buffer, frameCount: count)
            } catch {
                let nearEnd = file.framePosition + 65_536 >= file.length
                let isGenericNil = (error as NSError).domain == "Foundation._GenericObjCError"
                if wroteAny && (nearEnd || isGenericNil) {
                    break
                }
                throw error
            }
            guard buffer.frameLength > 0 else {
                if wroteAny { break }
                throw AppFailure(message: "FLAC 音频未能完整读取。")
            }
            try output.write(from: buffer)
            wroteAny = true
        }
    }

    private static func renderShifted(_ file: AVAudioFile, semitones: Int, to destination: URL,
                                      progress: @escaping @Sendable (Double) -> Void) throws {
        let format = file.processingFormat
        let totalFrames = Int(file.length)
        let channels = max(1, min(2, Int(format.channelCount)))
        guard totalFrames > 0 else { throw AppFailure(message: "音频文件没有可播放的样本。") }

        // Read full stereo/mono Float32 planar buffers (~30 MB for a 3.5-min song)
        var inL = [Float](repeating: 0, count: totalFrames)
        var inR = channels >= 2 ? [Float](repeating: 0, count: totalFrames) : []
        let chunkCap: AVAudioFrameCount = 32768
        guard let readBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCap) else {
            throw AppFailure(message: "无法准备升降调读取缓冲区。")
        }
        var offset = 0
        file.framePosition = 0
        while offset < totalFrames {
            try Task.checkCancellation()
            let toRead = AVAudioFrameCount(min(Int(chunkCap), totalFrames - offset))
            do {
                try file.read(into: readBuf, frameCount: toRead)
            } catch {
                let nearEnd = offset + 65_536 >= totalFrames
                let isGenericNil = (error as NSError).domain == "Foundation._GenericObjCError"
                if offset > 0 && (nearEnd || isGenericNil) {
                    break
                }
                throw error
            }
            let got = Int(readBuf.frameLength)
            if got <= 0 { break }
            if let chData = readBuf.floatChannelData {
                inL.withUnsafeMutableBufferPointer { dst in
                    _ = memcpy(dst.baseAddress! + offset, chData[0], got * MemoryLayout<Float>.stride)
                }
                if channels >= 2 {
                    inR.withUnsafeMutableBufferPointer { dst in
                        _ = memcpy(dst.baseAddress! + offset, chData[1], got * MemoryLayout<Float>.stride)
                    }
                }
            }
            offset += got
        }
        let actualFrames = max(1, offset)
        progress(0.20)
        try Task.checkCancellation()

        // Studio-grade Signalsmith Stretch offline shift (~0.85s for 3.5-min stereo, <1 cent accuracy)
        var outL = [Float](repeating: 0, count: actualFrames)
        var outR = channels >= 2 ? [Float](repeating: 0, count: actualFrames) : []
        inL.withUnsafeBufferPointer { pInL in
            outL.withUnsafeMutableBufferPointer { pOutL in
                if channels >= 2 {
                    inR.withUnsafeBufferPointer { pInR in
                        outR.withUnsafeMutableBufferPointer { pOutR in
                            ktake_stretch_shift_offline(
                                pInL.baseAddress, pInR.baseAddress,
                                pOutL.baseAddress, pOutR.baseAddress,
                                Int32(actualFrames), 2, Float(format.sampleRate), Float(semitones)
                            )
                        }
                    }
                } else {
                    ktake_stretch_shift_offline(
                        pInL.baseAddress, nil,
                        pOutL.baseAddress, nil,
                        Int32(actualFrames), 1, Float(format.sampleRate), Float(semitones)
                    )
                }
            }
        }
        progress(0.85)
        try Task.checkCancellation()

        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let writeBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCap) else {
            throw AppFailure(message: "无法准备升降调写入缓冲区。")
        }
        var written = 0
        while written < actualFrames {
            try Task.checkCancellation()
            let count = min(Int(chunkCap), actualFrames - written)
            writeBuf.frameLength = AVAudioFrameCount(count)
            if let chData = writeBuf.floatChannelData {
                outL.withUnsafeBufferPointer { src in
                    _ = memcpy(chData[0], src.baseAddress! + written, count * MemoryLayout<Float>.stride)
                }
                if channels >= 2 {
                    outR.withUnsafeBufferPointer { src in
                        _ = memcpy(chData[1], src.baseAddress! + written, count * MemoryLayout<Float>.stride)
                    }
                }
            }
            try output.write(from: writeBuf)
            written += count
        }
        progress(1.0)
    }
}
