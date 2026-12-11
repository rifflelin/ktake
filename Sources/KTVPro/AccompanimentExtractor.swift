import Accelerate
import AVFoundation
import CoreML
import Foundation

enum AccompanimentExtractor {
    struct Progress: Sendable, Equatable {
        enum Phase: Sendable, Equatable {
            case downloadingModel, preparingModel, loadingModel, separating, saving
        }

        let phase: Phase
        let completed: Int?
        let total: Int?
        let remainingSeconds: Double?

        var fraction: Double? {
            guard let completed, let total, total > 0 else { return nil }
            return Double(completed) / Double(total)
        }
    }

    struct ModelLocation: Sendable {
        let destination: URL
        let installed: URL?
    }

    enum Model: String, CaseIterable {
        case hqKaraoke = "高品质带和声"
        case hqInst = "高品质不带和声"
        case fastRoformer = "极速提取"

        var isSupported: Bool { true }
        var isBundled: Bool { true }

        var resourceName: String {
            switch self {
            case .hqKaraoke: "HQKaraoke"
            case .hqInst: "HQInst"
            case .fastRoformer: "FastRoformer"
            }
        }

        var primaryIsVocals: Bool {
            switch self {
            case .hqKaraoke: true      // Mel-Band RoFormer Karaoke Aufr33 ViperX (lead vocals -> mix - vocals = inst + backing)
            case .hqInst: false        // BS-RoFormer Inst Resurrection (direct pure instrumental)
            case .fastRoformer: true   // Mini-BS-RoFormer V2.5 (vocals mask -> mix - vocals = pure instrumental)
            }
        }

        var downloadSize: String {
            switch self {
            case .hqKaraoke: "已内置（约 456 MB）"
            case .hqInst: "已内置（约 103 MB）"
            case .fastRoformer: "已内置（约 102 MB）"
            }
        }
    }

    private static let sampleRate = 44_100
    // 2048/441 RoFormer (HQKaraoke 08 & HQInst 06)
    private static let nFft = 2048
    private static let hopLength = 441
    private static let dimF = 1025
    private static let dimT = 512
    private static let chunkSamples = (dimT - 1) * hopLength // 225,351 samples (~5.11s)
    private static let overlapSamples = chunkSamples / 4     // 25% raised-cosine overlap-add

    // 4096/2048/512 Dual-FFT Mini-BS-RoFormer V2.5 (FastRoformer 13c)
    private static let fastChunkSamples = 44_100 * 8         // 352,800 samples (8.0s)
    private static let fastHop = 512
    private static let fastFrames = fastChunkSamples / fastHop + 1 // 690
    private static let fastModelFft = 4096
    private static let fastMaskFft = 2048
    private static let fastModelBins = fastModelFft / 2 + 1  // 2049
    private static let fastMaskBins = fastMaskFft / 2 + 1    // 1025
    private static let fastFadeSamples = fastChunkSamples / 10 // 10% linear crossfade

    static func bundledCoreMLURL(for model: Model) -> URL? {
        if let url = Bundle.main.url(forResource: model.resourceName, withExtension: "mlmodelc") {
            return url
        }
        // Fallback for local CLI / dev runs outside an .app bundle
        let devCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/\(model.resourceName).mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: devCandidate.path) {
            return devCandidate
        }
        return nil
    }

    static func modelLocation(for model: Model, engineDirectory: URL, modelDirectory: URL?) throws -> ModelLocation {
        guard let bundled = bundledCoreMLURL(for: model) else {
            throw AppFailure(message: "安装包缺少内置伴奏模型（\(model.resourceName).mlmodelc）。")
        }
        return ModelLocation(destination: bundled, installed: bundled)
    }

    static func downloadModel(_ model: Model, to destination: URL, engineDirectory: URL,
                              status: @escaping @Sendable (String) -> Void) async throws {
        // All 3 CoreML models are bundled offline and require no download.
    }

    static func referenceVocalURL(for accompaniment: URL) -> URL {
        accompaniment.deletingPathExtension().appendingPathExtension("vocals").appendingPathExtension("wav")
    }

    static func convertAudioToStereo44kWav(source: URL, destination: URL) throws {
        let (left, right) = try decodeStereo44k(url: source)
        guard !left.isEmpty else {
            throw AppFailure(message: "MVSEP 下载的音轨为空。")
        }
        try writeStereoWav(left: left, right: right, to: destination)
    }

    static func extract(source: URL, destination: URL, engineDirectory: URL, model: Model, weights: URL,
                        progress: @escaping @MainActor @Sendable (Progress) -> Void = { _ in },
                        status: @escaping @Sendable (String) -> Void) async throws {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            await progress(.init(phase: .preparingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在解码「\(source.deletingPathExtension().lastPathComponent)」…")

            let (mixL, mixR) = try decodeStereo44k(url: source)
            let nFrames = mixL.count
            guard nFrames > 0 else {
                throw AppFailure(message: "输入音频为空，无法提取伴奏。")
            }

            try Task.checkCancellation()
            await progress(.init(phase: .loadingModel, completed: nil, total: nil, remainingSeconds: nil))
            status("正在加载「\(model.rawValue)」本地 AI 模型…")

            let instL: [Float]
            let instR: [Float]
            let vocL: [Float]
            let vocR: [Float]

            if model == .fastRoformer {
                (instL, instR, vocL, vocR) = try await runFastRoformer(
                    mixL: mixL,
                    mixR: mixR,
                    weights: weights,
                    progress: progress,
                    status: status
                )
            } else {
                (instL, instR, vocL, vocR) = try await runRoformer2048(
                    mixL: mixL,
                    mixR: mixR,
                    model: model,
                    weights: weights,
                    progress: progress,
                    status: status
                )
            }

            try Task.checkCancellation()
            await progress(.init(phase: .saving, completed: 1, total: 1, remainingSeconds: 0))
            status("正在写入伴奏与参考人声…")

            let files = FileManager.default
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmpInst = destination.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString).wav")
            let vocalURL = referenceVocalURL(for: destination)
            let tmpVoc = vocalURL.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString).voc.wav")
            defer {
                try? files.removeItem(at: tmpInst)
                try? files.removeItem(at: tmpVoc)
            }
            try writeStereoWav(left: instL, right: instR, to: tmpInst)
            try writeStereoWav(left: vocL, right: vocR, to: tmpVoc)

            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: tmpInst)
            } else {
                try files.moveItem(at: tmpInst, to: destination)
            }
            if files.fileExists(atPath: vocalURL.path) {
                _ = try files.replaceItemAt(vocalURL, withItemAt: tmpVoc)
            } else {
                try files.moveItem(at: tmpVoc, to: vocalURL)
            }
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    @inline(__always)
    private static func float16ToFloat(_ h: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: h))
        #else
        let sign = UInt32(h & 0x8000) << 16
        let exp = Int((h >> 10) & 0x1F)
        let frac = UInt32(h & 0x03FF)
        if exp == 0 {
            if frac == 0 { return Float(bitPattern: sign) }
            var f = frac
            var e: Int32 = 127 - 14
            while (f & 0x0400) == 0 { f <<= 1; e -= 1 }
            return Float(bitPattern: sign | (UInt32(e) << 23) | ((f & 0x03FF) << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F800000 | (frac << 13))
        }
        return Float(bitPattern: sign | (UInt32(exp + 112) << 23) | (frac << 13))
        #endif
    }

    private static func runRoformer2048(
        mixL: [Float],
        mixR: [Float],
        model: Model,
        weights: URL,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> ([Float], [Float], [Float], [Float]) {
        let nFrames = mixL.count
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let mlModel = try MLModel(contentsOf: weights, configuration: cfg)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "spec_in"
        let outputName = mlModel.modelDescription.outputDescriptionsByName.keys.first ?? "spec_out"
        let elemCount = 4 * dimF * dimT
        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: 4), NSNumber(value: dimF), NSNumber(value: dimT)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 4 && inStrides[3] == 1 && inStrides[2] == dimT && inStrides[1] == dimF * dimT)

        let chunkLen = chunkSamples
        let overlap = overlapSamples
        let step = chunkLen - overlap
        var starts: [Int] = []
        var pos = 0
        while pos < nFrames {
            starts.append(pos)
            if pos + chunkLen >= nFrames { break }
            pos += step
        }

        var fadeIn = [Float](repeating: 1.0, count: overlap)
        var fadeOut = [Float](repeating: 1.0, count: overlap)
        for p in 0..<overlap {
            let w = Float(0.5 - 0.5 * cos(Double.pi * Double(p) / Double(overlap)))
            fadeIn[p] = w
            fadeOut[p] = 1.0 - w
        }

        var primaryL = [Float](repeating: 0, count: nFrames)
        var primaryR = [Float](repeating: 0, count: nFrames)

        let stft = CoreMLRoformerStft(nFft: nFft, hopLength: hopLength, dimF: dimF)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var specIn = [Float](repeating: 0, count: elemCount)
        var specOut = [Float](repeating: 0, count: elemCount)
        var chunkOutL = [Float](repeating: 0, count: chunkLen)
        var chunkOutR = [Float](repeating: 0, count: chunkLen)

        let totalChunks = starts.count
        let rightRampStart = chunkLen - overlap
        let startTime = CFAbsoluteTimeGetCurrent()
        status("正在使用「\(model.rawValue)」进行本地 AI 分离…")

        for (idx, start) in starts.enumerated() {
            try Task.checkCancellation()

            vDSP_vclr(&partL, 1, vDSP_Length(chunkLen))
            vDSP_vclr(&partR, 1, vDSP_Length(chunkLen))
            let copyCount = min(chunkLen, nFrames - start)
            if copyCount > 0 {
                let byteCount = copyCount * MemoryLayout<Float>.stride
                mixL.withUnsafeBufferPointer { srcPtr in
                    partL.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
                mixR.withUnsafeBufferPointer { srcPtr in
                    partR.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
            }

            stft.forwardInto(left: partL, right: partR, numFrames: dimT, out: &specIn)
            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                specIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, elemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2], s3 = inStrides[3]
                        for c in 0..<4 {
                            let srcC = c * dimF * dimT
                            let dstC = c * s1
                            for f in 0..<dimF {
                                let srcRow = srcC + f * dimT
                                let dstRow = dstC + f * s2
                                if s3 == 1 {
                                    memcpy(dstPtr + dstRow, srcBase + srcRow, dimT * MemoryLayout<Float>.stride)
                                } else {
                                    for t in 0..<dimT {
                                        dstPtr[dstRow + t * s3] = srcBase[srcRow + t]
                                    }
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: outputName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 推理未返回有效输出张量。")
                }
                let outStrides = outArray.strides.map { $0.intValue }
                let outContiguous = (outStrides.count == 4 && outStrides[3] == 1 && outStrides[2] == dimT && outStrides[1] == dimF * dimT)
                specOut.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    if outArray.dataType == .float32 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                        if outContiguous {
                            memcpy(dstBase, srcPtr, elemCount * MemoryLayout<Float>.stride)
                        } else {
                            let s1 = outStrides[1], s2 = outStrides[2], s3 = outStrides[3]
                            for c in 0..<4 {
                                let dstC = c * dimF * dimT
                                let srcC = c * s1
                                for f in 0..<dimF {
                                    let dstRow = dstC + f * dimT
                                    let srcRow = srcC + f * s2
                                    if s3 == 1 {
                                        memcpy(dstBase + dstRow, srcPtr + srcRow, dimT * MemoryLayout<Float>.stride)
                                    } else {
                                        for t in 0..<dimT {
                                            dstBase[dstRow + t] = srcPtr[srcRow + t * s3]
                                        }
                                    }
                                }
                            }
                        }
                    } else if outArray.dataType == .float16 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                        let s1 = outStrides[1], s2 = outStrides[2], s3 = outStrides[3]
                        for c in 0..<4 {
                            let dstC = c * dimF * dimT
                            let srcC = c * s1
                            for f in 0..<dimF {
                                let dstRow = dstC + f * dimT
                                let srcRow = srcC + f * s2
                                for t in 0..<dimT {
                                    dstBase[dstRow + t] = float16ToFloat(srcPtr[srcRow + t * s3])
                                }
                            }
                        }
                    }
                }
            }
            stft.inverseInto(spec: specOut, numFrames: dimT, outLength: chunkLen, outL: &chunkOutL, outR: &chunkOutR)

            let isFirst = (idx == 0)
            let isLast = (idx == totalChunks - 1)
            let writeEnd = min(chunkLen, nFrames - start)
            for i in 0..<writeEnd {
                let w: Float
                if !isFirst && i < overlap {
                    w = fadeIn[i]
                } else if !isLast && i >= rightRampStart {
                    w = fadeOut[i - rightRampStart]
                } else {
                    w = 1.0
                }
                primaryL[start + i] += chunkOutL[i] * w
                primaryR[start + i] += chunkOutR[i] * w
            }

            let completed = idx + 1
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }

        var instL = [Float](repeating: 0, count: nFrames)
        var instR = [Float](repeating: 0, count: nFrames)
        var vocL = [Float](repeating: 0, count: nFrames)
        var vocR = [Float](repeating: 0, count: nFrames)
        if model.primaryIsVocals {
            for i in 0..<nFrames {
                let vl = primaryL[i], vr = primaryR[i]
                instL[i] = min(1, max(-1, mixL[i] - vl))
                instR[i] = min(1, max(-1, mixR[i] - vr))
                vocL[i] = min(1, max(-1, vl))
                vocR[i] = min(1, max(-1, vr))
            }
        } else {
            for i in 0..<nFrames {
                let il = primaryL[i], ir = primaryR[i]
                instL[i] = min(1, max(-1, il))
                instR[i] = min(1, max(-1, ir))
                vocL[i] = min(1, max(-1, mixL[i] - il))
                vocR[i] = min(1, max(-1, mixR[i] - ir))
            }
        }
        return (instL, instR, vocL, vocR)
    }

    /// 4D NCHW Mini-BS-RoFormer V2.5 (`极速提取`, 4096/2048 dual FFT, ~8.5s on Apple Silicon ANE).
    private static func runFastRoformer(
        mixL: [Float],
        mixR: [Float],
        weights: URL,
        progress: @escaping @MainActor @Sendable (Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> ([Float], [Float], [Float], [Float]) {
        let nFrames = mixL.count
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let mlModel = try MLModel(contentsOf: weights, configuration: cfg)

        let inputName = mlModel.modelDescription.inputDescriptionsByName.keys.first ?? "stft"
        let outputName = mlModel.modelDescription.outputDescriptionsByName.keys.first ?? "vocals_mask"
        let inCols = fastModelBins * 4  // 8196
        let outCols = fastMaskBins * 4  // 4100
        let inElemCount = fastFrames * inCols
        let outElemCount = fastFrames * outCols

        let inArray = try MLMultiArray(
            shape: [1, NSNumber(value: fastFrames), NSNumber(value: inCols)],
            dataType: .float32
        )
        let inStrides = inArray.strides.map { $0.intValue }
        let inContiguous = (inStrides.count == 3 && inStrides[2] == 1 && inStrides[1] == inCols)

        let chunkLen = fastChunkSamples
        let fadeLen = fastFadeSamples
        let step = chunkLen - fadeLen
        var starts: [Int] = []
        var pos = 0
        while pos < nFrames {
            starts.append(pos)
            if pos + chunkLen >= nFrames { break }
            pos += step
        }

        var wChunk = [Float](repeating: 1.0, count: chunkLen)
        for i in 0..<fadeLen {
            let r = Float(i) / Float(max(1, fadeLen - 1))
            wChunk[i] = r
            wChunk[chunkLen - fadeLen + i] = 1.0 - r
        }

        let stft = DualFftRoformerStft(modelFft: fastModelFft, maskFft: fastMaskFft, hop: fastHop)
        var partL = [Float](repeating: 0, count: chunkLen)
        var partR = [Float](repeating: 0, count: chunkLen)
        var stftIn = [Float](repeating: 0, count: inElemCount)
        var maskOut = [Float](repeating: 0, count: outElemCount)
        var vocChunkL = [Float](repeating: 0, count: chunkLen)
        var vocChunkR = [Float](repeating: 0, count: chunkLen)

        var vocAccL = [Float](repeating: 0, count: nFrames)
        var vocAccR = [Float](repeating: 0, count: nFrames)
        var weightAcc = [Float](repeating: 0, count: nFrames)

        let totalChunks = starts.count
        let startTime = CFAbsoluteTimeGetCurrent()
        status("正在使用「极速提取」进行本地 AI 分离…")

        for (idx, start) in starts.enumerated() {
            try Task.checkCancellation()

            vDSP_vclr(&partL, 1, vDSP_Length(chunkLen))
            vDSP_vclr(&partR, 1, vDSP_Length(chunkLen))
            let copyCount = min(chunkLen, nFrames - start)
            if copyCount > 0 {
                let byteCount = copyCount * MemoryLayout<Float>.stride
                mixL.withUnsafeBufferPointer { srcPtr in
                    partL.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
                mixR.withUnsafeBufferPointer { srcPtr in
                    partR.withUnsafeMutableBufferPointer { dstPtr in
                        _ = memcpy(dstPtr.baseAddress!, srcPtr.baseAddress! + start, byteCount)
                    }
                }
            }

            stft.forwardModelInto(left: partL, right: partR, numFrames: fastFrames, out: &stftIn)

            try autoreleasepool {
                let dstPtr = inArray.dataPointer.assumingMemoryBound(to: Float.self)
                stftIn.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    if inContiguous {
                        memcpy(dstPtr, srcBase, inElemCount * MemoryLayout<Float>.stride)
                    } else {
                        let s1 = inStrides[1], s2 = inStrides[2]
                        for t in 0..<fastFrames {
                            let srcRow = t * inCols
                            let dstRow = t * s1
                            if s2 == 1 {
                                memcpy(dstPtr + dstRow, srcBase + srcRow, inCols * MemoryLayout<Float>.stride)
                            } else {
                                for c in 0..<inCols {
                                    dstPtr[dstRow + c * s2] = srcBase[srcRow + c]
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArray])
                let result = try mlModel.prediction(from: provider)
                guard let outArray = result.featureValue(for: outputName)?.multiArrayValue else {
                    throw AppFailure(message: "CoreML 极速推理未返回有效输出张量。")
                }
                let outStrides = outArray.strides.map { $0.intValue }
                let outContiguous = (outStrides.count == 3 && outStrides[2] == 1 && outStrides[1] == outCols)
                maskOut.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    if outArray.dataType == .float32 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: Float.self)
                        if outContiguous {
                            memcpy(dstBase, srcPtr, outElemCount * MemoryLayout<Float>.stride)
                        } else {
                            let s1 = outStrides[1], s2 = outStrides[2]
                            for t in 0..<fastFrames {
                                let dstRow = t * outCols
                                let srcRow = t * s1
                                if s2 == 1 {
                                    memcpy(dstBase + dstRow, srcPtr + srcRow, outCols * MemoryLayout<Float>.stride)
                                } else {
                                    for c in 0..<outCols {
                                        dstBase[dstRow + c] = srcPtr[srcRow + c * s2]
                                    }
                                }
                            }
                        }
                    } else if outArray.dataType == .float16 {
                        let srcPtr = outArray.dataPointer.assumingMemoryBound(to: UInt16.self)
                        let s1 = outStrides[1], s2 = outStrides[2]
                        for t in 0..<fastFrames {
                            let dstRow = t * outCols
                            let srcRow = t * s1
                            for c in 0..<outCols {
                                dstBase[dstRow + c] = float16ToFloat(srcPtr[srcRow + c * s2])
                            }
                        }
                    }
                }
            }

            stft.applyMaskAndInverse(
                left: partL,
                right: partR,
                mask: maskOut,
                numFrames: fastFrames,
                outLength: chunkLen,
                outL: &vocChunkL,
                outR: &vocChunkR
            )

            let isFirst = (idx == 0)
            let isLast = (idx == totalChunks - 1)
            for i in 0..<copyCount {
                let w: Float
                if isFirst && i < fadeLen {
                    w = 1.0
                } else if isLast && i >= max(0, copyCount - fadeLen) {
                    w = 1.0
                } else {
                    w = wChunk[i]
                }
                vocAccL[start + i] += vocChunkL[i] * w
                vocAccR[start + i] += vocChunkR[i] * w
                weightAcc[start + i] += w
            }

            let completed = idx + 1
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let remaining = completed > 0 ? (elapsed / Double(completed)) * Double(totalChunks - completed) : nil
            await progress(.init(phase: .separating, completed: completed, total: totalChunks, remainingSeconds: remaining))
        }

        var instL = [Float](repeating: 0, count: nFrames)
        var instR = [Float](repeating: 0, count: nFrames)
        var vocL = [Float](repeating: 0, count: nFrames)
        var vocR = [Float](repeating: 0, count: nFrames)
        for i in 0..<nFrames {
            let invW = 1.0 / max(1e-8, weightAcc[i])
            let vl = vocAccL[i] * invW
            let vr = vocAccR[i] * invW
            instL[i] = min(1, max(-1, mixL[i] - vl))
            instR[i] = min(1, max(-1, mixR[i] - vr))
            vocL[i] = min(1, max(-1, vl))
            vocR[i] = min(1, max(-1, vr))
        }
        return (instL, instR, vocL, vocR)
    }

    private static func decodeStereo44k(url: URL) throws -> ([Float], [Float]) {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 2,
            interleaved: false
        ) else {
            throw AppFailure(message: "无法创建 44.1 kHz 立体声解码格式。")
        }

        var outL: [Float] = []
        var outR: [Float] = []
        let estFrames = Int(Double(file.length) * Double(sampleRate) / max(1, srcFormat.sampleRate)) + 4096
        outL.reserveCapacity(estFrames)
        outR.reserveCapacity(estFrames)

        if srcFormat.sampleRate == dstFormat.sampleRate && srcFormat.channelCount == 2 && !srcFormat.isInterleaved && srcFormat.commonFormat == .pcmFormatFloat32 {
            let bufSize: AVAudioFrameCount = 32768
            guard let buf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: bufSize) else {
                throw AppFailure(message: "无法分配音频解码缓冲区。")
            }
            while file.framePosition < file.length {
                buf.frameLength = 0
                do {
                    try file.read(into: buf)
                } catch {
                    let nearEnd = file.framePosition + 65_536 >= file.length
                    let isGenericNil = (error as NSError).domain == "Foundation._GenericObjCError"
                    if !outL.isEmpty && (nearEnd || isGenericNil) {
                        break
                    }
                    throw error
                }
                let count = Int(buf.frameLength)
                if count == 0 { break }
                if let ch = buf.floatChannelData {
                    outL.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                    outR.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
                }
            }
            return (outL, outR)
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw AppFailure(message: "无法创建音频重采样转换器。")
        }
        let inCap: AVAudioFrameCount = 16384
        let outCap: AVAudioFrameCount = 32768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inCap),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else {
            throw AppFailure(message: "无法分配重采样缓冲区。")
        }

        var reachedEOF = false
        while true {
            outBuf.frameLength = 0
            var convErr: NSError?
            let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inBuf.frameLength = 0
                    try file.read(into: inBuf)
                    if inBuf.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let convErr { throw convErr }
            let count = Int(outBuf.frameLength)
            if count > 0, let ch = outBuf.floatChannelData {
                outL.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: count))
                outR.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: count))
            }
            if status == .endOfStream || (reachedEOF && count == 0) { break }
        }
        return (outL, outR)
    }

    private static func writeStereoWav(left: [Float], right: [Float], to url: URL) throws {
        let count = min(left.count, right.count)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let outFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkCap = 65536
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 2, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunkCap)) else {
            throw AppFailure(message: "无法分配 WAV 写入缓冲区。")
        }
        var offset = 0
        while offset < count {
            let n = min(chunkCap, count - offset)
            buf.frameLength = AVAudioFrameCount(n)
            if let ch = buf.floatChannelData {
                left.withUnsafeBufferPointer { lPtr in
                    _ = memcpy(ch[0], lPtr.baseAddress! + offset, n * MemoryLayout<Float>.stride)
                }
                right.withUnsafeBufferPointer { rPtr in
                    _ = memcpy(ch[1], rPtr.baseAddress! + offset, n * MemoryLayout<Float>.stride)
                }
            }
            try outFile.write(from: buf)
            offset += n
        }
    }
}

/// Hardware-accelerated dual-FFT (4096 analysis + 2048 masked synthesis) STFT/iSTFT for Mini-BS-RoFormer V2.5.
private final class DualFftRoformerStft {
    let modelFft: Int
    let maskFft: Int
    let hop: Int
    private let modelHalf: Int
    private let maskHalf: Int
    private let modelBins: Int
    private let maskBins: Int

    private let winModel: [Float]
    private let winMask: [Float]
    private let winMaskScaled: [Float]
    private let winMaskSq: [Float]

    private let dftModelFwd: vDSP_DFT_Setup?
    private let dftMaskFwd: vDSP_DFT_Setup?
    private let dftMaskInv: vDSP_DFT_Setup?

    private var mInRe: [Float]
    private var mInIm: [Float]
    private var mOutRe: [Float]
    private var mOutIm: [Float]

    private var kInRe: [Float]
    private var kInIm: [Float]
    private var kOutRe: [Float]
    private var kOutIm: [Float]

    private var accL: [Float] = []
    private var accR: [Float] = []
    private var env: [Float] = []
    private var cachedEnvFrames = -1
    private var cachedEnvOutLength = -1

    init(modelFft: Int = 4096, maskFft: Int = 2048, hop: Int = 512) {
        self.modelFft = modelFft
        self.maskFft = maskFft
        self.hop = hop
        self.modelHalf = modelFft / 2
        self.maskHalf = maskFft / 2
        self.modelBins = modelHalf + 1
        self.maskBins = maskHalf + 1

        self.winModel = (0..<modelFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(modelFft))) }
        let wm = (0..<maskFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(maskFft))) }
        self.winMask = wm
        var invK = 1.0 / Float(maskFft)
        var wmScaled = [Float](repeating: 0, count: maskFft)
        vDSP_vsmul(wm, 1, &invK, &wmScaled, 1, vDSP_Length(maskFft))
        self.winMaskScaled = wmScaled
        var wmSq = [Float](repeating: 0, count: maskFft)
        vDSP_vsq(wm, 1, &wmSq, 1, vDSP_Length(maskFft))
        self.winMaskSq = wmSq

        self.mInRe = [Float](repeating: 0, count: modelFft)
        self.mInIm = [Float](repeating: 0, count: modelFft)
        self.mOutRe = [Float](repeating: 0, count: modelFft)
        self.mOutIm = [Float](repeating: 0, count: modelFft)

        self.kInRe = [Float](repeating: 0, count: maskFft)
        self.kInIm = [Float](repeating: 0, count: maskFft)
        self.kOutRe = [Float](repeating: 0, count: maskFft)
        self.kOutIm = [Float](repeating: 0, count: maskFft)

        self.dftModelFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(modelFft), .FORWARD)
        self.dftMaskFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(maskFft), .FORWARD)
        self.dftMaskInv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(maskFft), .INVERSE)
    }

    deinit {
        if let d = dftModelFwd { vDSP_DFT_DestroySetup(d) }
        if let d = dftMaskFwd { vDSP_DFT_DestroySetup(d) }
        if let d = dftMaskInv { vDSP_DFT_DestroySetup(d) }
    }

    func forwardModelInto(left: [Float], right: [Float], numFrames: Int, out: inout [Float]) {
        guard let fwd = dftModelFwd else { return }
        let rowStride = modelBins * 4
        let srcCount = left.count
        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let chOff = ch * 2
            for t in 0..<numFrames {
                let start = t * hop - modelHalf
                if start >= 0 && start + modelFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, winModel, 1, &mInRe, 1, vDSP_Length(modelFft))
                    }
                } else {
                    for i in 0..<modelFft {
                        mInRe[i] = src[reflectIndex(start + i, len: srcCount)] * winModel[i]
                    }
                }
                vDSP_vclr(&mInIm, 1, vDSP_Length(modelFft))
                vDSP_DFT_Execute(fwd, mInRe, mInIm, &mOutRe, &mOutIm)
                let base = t * rowStride + chOff
                for f in 0..<modelBins {
                    let idx = base + f * 4
                    out[idx] = mOutRe[f]
                    out[idx + 1] = mOutIm[f]
                }
            }
        }
    }

    func applyMaskAndInverse(
        left: [Float],
        right: [Float],
        mask: [Float],
        numFrames: Int,
        outLength: Int,
        outL: inout [Float],
        outR: inout [Float]
    ) {
        guard let fwd = dftMaskFwd, let inv = dftMaskInv else { return }
        let rowStride = maskBins * 4
        let srcCount = left.count
        let paddedLen = outLength + maskFft

        if accL.count != paddedLen {
            accL = [Float](repeating: 0, count: paddedLen)
            accR = [Float](repeating: 0, count: paddedLen)
        } else {
            vDSP_vclr(&accL, 1, vDSP_Length(paddedLen))
            vDSP_vclr(&accR, 1, vDSP_Length(paddedLen))
        }

        if cachedEnvFrames != numFrames || cachedEnvOutLength != outLength || env.count != paddedLen {
            if env.count != paddedLen {
                env = [Float](repeating: 0, count: paddedLen)
            } else {
                vDSP_vclr(&env, 1, vDSP_Length(paddedLen))
            }
            for t in 0..<numFrames {
                let pos = t * hop
                let count = min(maskFft, paddedLen - pos)
                if count > 0 {
                    env.withUnsafeMutableBufferPointer { dst in
                        vDSP_vadd(dst.baseAddress! + pos, 1, winMaskSq, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                    }
                }
            }
            cachedEnvFrames = numFrames
            cachedEnvOutLength = outLength
        }

        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let chOff = ch * 2
            for t in 0..<numFrames {
                let start = t * hop - maskHalf
                if start >= 0 && start + maskFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, winMask, 1, &kInRe, 1, vDSP_Length(maskFft))
                    }
                } else {
                    for i in 0..<maskFft {
                        kInRe[i] = src[reflectIndex(start + i, len: srcCount)] * winMask[i]
                    }
                }
                vDSP_vclr(&kInIm, 1, vDSP_Length(maskFft))
                vDSP_DFT_Execute(fwd, kInRe, kInIm, &kOutRe, &kOutIm)

                let base = t * rowStride + chOff
                for f in 0..<maskBins {
                    let idx = base + f * 4
                    let sr = kOutRe[f]
                    let si = kOutIm[f]
                    let mr = mask[idx]
                    let mi = mask[idx + 1]
                    let yr = sr * mr - si * mi
                    let yi = sr * mi + si * mr
                    kInRe[f] = yr
                    kInIm[f] = yi
                    if f > 0 && f < maskHalf {
                        kInRe[maskFft - f] = yr
                        kInIm[maskFft - f] = -yi
                    }
                }
                vDSP_DFT_Execute(inv, kInRe, kInIm, &kOutRe, &kOutIm)
                vDSP_vmul(kOutRe, 1, winMaskScaled, 1, &kInRe, 1, vDSP_Length(maskFft))

                let pos = t * hop
                let count = min(maskFft, paddedLen - pos)
                if count > 0 {
                    if ch == 0 {
                        accL.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, kInRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    } else {
                        accR.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, kInRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    }
                }
            }
        }

        if outL.count != outLength { outL = [Float](repeating: 0, count: outLength) }
        if outR.count != outLength { outR = [Float](repeating: 0, count: outLength) }
        for i in 0..<outLength {
            let w = env[maskHalf + i]
            if w > 1e-6 {
                outL[i] = accL[maskHalf + i] / w
                outR[i] = accR[maskHalf + i] / w
            } else {
                outL[i] = 0
                outR[i] = 0
            }
        }
    }

    @inline(__always)
    private func reflectIndex(_ idx: Int, len: Int) -> Int {
        if len <= 1 { return 0 }
        var i = idx
        while i < 0 || i >= len {
            if i < 0 { i = -i }
            if i >= len { i = 2 * len - 2 - i }
        }
        return i
    }
}

private final class CoreMLRoformerStft {
    let nFft: Int
    let hopLength: Int
    let dimF: Int
    private let half: Int
    private let window: [Float]
    private let windowScaled: [Float]
    private let winSq: [Float]
    private let dftFwd: vDSP_DFT_Setup?
    private let dftInv: vDSP_DFT_Setup?

    private var inRe: [Float]
    private var inIm: [Float]
    private var outRe: [Float]
    private var outIm: [Float]

    private var istftAccL: [Float] = []
    private var istftAccR: [Float] = []
    private var istftEnv: [Float] = []
    private var cachedEnvFrames = -1
    private var cachedEnvOutLength = -1

    init(nFft: Int, hopLength: Int, dimF: Int) {
        self.nFft = nFft
        self.hopLength = hopLength
        self.dimF = dimF
        self.half = nFft / 2
        let win = (0..<nFft).map { i in Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(nFft))) }
        self.window = win
        var invN = 1.0 / Float(nFft)
        var scaled = [Float](repeating: 0, count: nFft)
        vDSP_vsmul(win, 1, &invN, &scaled, 1, vDSP_Length(nFft))
        self.windowScaled = scaled
        var sq = [Float](repeating: 0, count: nFft)
        vDSP_vsq(win, 1, &sq, 1, vDSP_Length(nFft))
        self.winSq = sq

        self.inRe = [Float](repeating: 0, count: nFft)
        self.inIm = [Float](repeating: 0, count: nFft)
        self.outRe = [Float](repeating: 0, count: nFft)
        self.outIm = [Float](repeating: 0, count: nFft)

        self.dftFwd = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFft), .FORWARD)
        self.dftInv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(nFft), .INVERSE)
    }

    deinit {
        if let dftFwd { vDSP_DFT_DestroySetup(dftFwd) }
        if let dftInv { vDSP_DFT_DestroySetup(dftInv) }
    }

    func forwardInto(left: [Float], right: [Float], numFrames: Int, out: inout [Float]) {
        guard let fwd = dftFwd else { return }
        let strideC = dimF * numFrames
        for ch in 0..<2 {
            let src = (ch == 0) ? left : right
            let srcCount = src.count
            let baseRe = (ch * 2) * strideC
            let baseIm = (ch * 2 + 1) * strideC
            for t in 0..<numFrames {
                let start = t * hopLength - half
                if start >= 0 && start + nFft <= srcCount {
                    src.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress! + start, 1, window, 1, &inRe, 1, vDSP_Length(nFft))
                    }
                } else {
                    for i in 0..<nFft {
                        let idx = reflectIndex(start + i, len: srcCount)
                        inRe[i] = src[idx] * window[i]
                    }
                }
                vDSP_vclr(&inIm, 1, vDSP_Length(nFft))
                vDSP_DFT_Execute(fwd, inRe, inIm, &outRe, &outIm)
                for f in 0..<dimF {
                    out[baseRe + f * numFrames + t] = outRe[f]
                    out[baseIm + f * numFrames + t] = outIm[f]
                }
            }
        }
    }

    func inverseInto(spec: [Float], numFrames: Int, outLength: Int, outL: inout [Float], outR: inout [Float]) {
        guard let inv = dftInv else { return }
        let strideC = dimF * numFrames
        let paddedLen = outLength + nFft

        if istftAccL.count != paddedLen {
            istftAccL = [Float](repeating: 0, count: paddedLen)
            istftAccR = [Float](repeating: 0, count: paddedLen)
        } else {
            vDSP_vclr(&istftAccL, 1, vDSP_Length(paddedLen))
            vDSP_vclr(&istftAccR, 1, vDSP_Length(paddedLen))
        }

        if cachedEnvFrames != numFrames || cachedEnvOutLength != outLength || istftEnv.count != paddedLen {
            if istftEnv.count != paddedLen {
                istftEnv = [Float](repeating: 0, count: paddedLen)
            } else {
                vDSP_vclr(&istftEnv, 1, vDSP_Length(paddedLen))
            }
            for t in 0..<numFrames {
                let pos = t * hopLength
                let count = min(nFft, paddedLen - pos)
                if count > 0 {
                    istftEnv.withUnsafeMutableBufferPointer { dst in
                        vDSP_vadd(dst.baseAddress! + pos, 1, winSq, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                    }
                }
            }
            cachedEnvFrames = numFrames
            cachedEnvOutLength = outLength
        }

        for ch in 0..<2 {
            let baseRe = (ch * 2) * strideC
            let baseIm = (ch * 2 + 1) * strideC
            for t in 0..<numFrames {
                vDSP_vclr(&inRe, 1, vDSP_Length(nFft))
                vDSP_vclr(&inIm, 1, vDSP_Length(nFft))
                for f in 0..<dimF {
                    let re = spec[baseRe + f * numFrames + t]
                    let im = spec[baseIm + f * numFrames + t]
                    inRe[f] = re
                    inIm[f] = im
                    if f > 0 && f < half {
                        inRe[nFft - f] = re
                        inIm[nFft - f] = -im
                    }
                }
                vDSP_DFT_Execute(inv, inRe, inIm, &outRe, &outIm)
                vDSP_vmul(outRe, 1, windowScaled, 1, &inRe, 1, vDSP_Length(nFft))
                let pos = t * hopLength
                let count = min(nFft, paddedLen - pos)
                if count > 0 {
                    if ch == 0 {
                        istftAccL.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, inRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    } else {
                        istftAccR.withUnsafeMutableBufferPointer { dst in
                            vDSP_vadd(dst.baseAddress! + pos, 1, inRe, 1, dst.baseAddress! + pos, 1, vDSP_Length(count))
                        }
                    }
                }
            }
        }

        if outL.count != outLength { outL = [Float](repeating: 0, count: outLength) }
        if outR.count != outLength { outR = [Float](repeating: 0, count: outLength) }
        for i in 0..<outLength {
            let w = istftEnv[half + i]
            if w > 1e-6 {
                outL[i] = istftAccL[half + i] / w
                outR[i] = istftAccR[half + i] / w
            } else {
                outL[i] = 0
                outR[i] = 0
            }
        }
    }

    @inline(__always)
    private func reflectIndex(_ idx: Int, len: Int) -> Int {
        if len <= 1 { return 0 }
        var i = idx
        while i < 0 || i >= len {
            if i < 0 { i = -i }
            if i >= len { i = 2 * len - 2 - i }
        }
        return i
    }
}
