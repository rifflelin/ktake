@preconcurrency import Accelerate
@preconcurrency import AVFoundation
import AppKit
import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation

enum ShareExportFormat: String, CaseIterable, Identifiable, Sendable {
    case videoMP4 = "mp4"
    case audioM4A = "m4a"
    case audioWAV = "wav"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .videoMP4: "短视频 MP4"
        case .audioM4A: "分享音频 M4A"
        case .audioWAV: "无损音频 WAV"
        }
    }

    var fileExtension: String { rawValue }
    var isVideo: Bool { self == .videoMP4 }
}

enum ShareVisualStyle: String, CaseIterable, Identifiable, Sendable {
    case originalVideo = "originalVideo"
    case stageLights = "stageLights"
    case flowerMascot = "flowerMascot"
    case photoMouth = "photoMouth"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .originalVideo: "原视频画面"
        case .stageLights: "舞台光 + 歌词"
        case .flowerMascot: "花小梨对嘴型"
        case .photoMouth: "照片开口"
        }
    }

    var icon: String {
        switch self {
        case .originalVideo: "film"
        case .stageLights: "sparkles"
        case .flowerMascot: "camera.macro"
        case .photoMouth: "photo.on.rectangle.angled"
        }
    }
}

enum ShareAspectRatio: String, CaseIterable, Identifiable, Sendable {
    case portrait9x16 = "9:16"
    case square1x1 = "1:1"
    case landscape16x9 = "16:9"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .portrait9x16: "9:16 竖屏"
        case .square1x1: "1:1 方形"
        case .landscape16x9: "16:9 横屏"
        }
    }

    var pixelSize: CGSize {
        switch self {
        case .portrait9x16: CGSize(width: 720, height: 1280)
        case .square1x1: CGSize(width: 1080, height: 1080)
        case .landscape16x9: CGSize(width: 1280, height: 720)
        }
    }

    func pixelSize(highResolution: Bool) -> CGSize {
        guard highResolution else { return pixelSize }
        switch self {
        case .portrait9x16: return CGSize(width: 1080, height: 1920)
        case .square1x1: return CGSize(width: 1080, height: 1080)
        case .landscape16x9: return CGSize(width: 1920, height: 1080)
        }
    }
}

struct ShareExportOptions: Sendable {
    var format: ShareExportFormat = .videoMP4
    var visualStyle: ShareVisualStyle = .flowerMascot
    var aspectRatio: ShareAspectRatio = .portrait9x16
    var highResolution: Bool = false
    var startTime: Double = 0
    var endTime: Double = 30
    var songTitle: String = "KTake 作品"
    var subtitle: String = ""
    var showTitle: Bool = true
    var showLyrics: Bool = true
    var showPhonetics: Bool = true
    var showWatermark: Bool = true
    var includeOutro: Bool = true
    var songTimelineOffset: Double = 0
    var lyricDelay: Double = 0
    var sourceVideoURL: URL? = nil
    var videoOverlay: VideoCharacterOverlayLayout = VideoCharacterOverlayLayout(kind: .none)
}

struct ShareVocalFrame: Sendable {
    var energy: Float = 0
    var brightness: Float = 0.35
    var voiceActive: Bool = false
    var voiceLevel: Float = 0
    var vowelA: Float = 0.34
    var vowelO: Float = 0.33
    var vowelE: Float = 0.33
    var bands: [Float] = Array(repeating: 0, count: 20)
}

/// Offline 1024-point FFT formant & energy analyzer for frame-accurate lip-sync during video export.
enum OfflineVocalAnalyzer {
    private static let fftSize = 1024
    private static let log2n: vDSP_Length = 10
    private static let halfSize = 512

    static func analyze(wavURL: URL, startTime: Double, duration: Double, fps: Int = 30) throws -> [ShareVocalFrame] {
        let totalFrames = max(1, Int((duration * Double(fps)).rounded()))
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            return Array(repeating: ShareVocalFrame(), count: totalFrames)
        }
        let file = try AVAudioFile(forReading: wavURL, commonFormat: .pcmFormatFloat32, interleaved: false)
        let sampleRate = Float(file.processingFormat.sampleRate)
        let channels = Int(file.processingFormat.channelCount)
        let startSample = max(0, AVAudioFramePosition((startTime * Double(sampleRate)).rounded()))
        let neededSamples = max(1, AVAudioFramePosition((duration * Double(sampleRate)).rounded()))
        let available = max(0, file.length - startSample)
        let readCount = Int(min(neededSamples, available))
        var mono = Array(repeating: Float(0), count: max(fftSize, Int(neededSamples)))
        if readCount > 0 {
            file.framePosition = startSample
            let chunk: AVAudioFrameCount = 8192
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
                return Array(repeating: ShareVocalFrame(), count: totalFrames)
            }
            var offset = 0
            while offset < readCount {
                let toRead = AVAudioFrameCount(min(Int(chunk), readCount - offset))
                try file.read(into: buffer, frameCount: toRead)
                let got = Int(buffer.frameLength)
                if got == 0 { break }
                if let ptrs = buffer.floatChannelData {
                    if channels == 1 {
                        let ch = ptrs[0]
                        for i in 0..<got { mono[offset + i] = ch[i] }
                    } else {
                        let scale = 1.0 / Float(channels)
                        for i in 0..<got {
                            var s: Float = 0
                            for c in 0..<channels { s += ptrs[c][i] }
                            mono[offset + i] = s * scale
                        }
                    }
                }
                offset += got
            }
        }
        return analyzeSamples(mono, sampleRate: sampleRate, duration: duration, fps: fps)
    }

    static func analyzeSamples(_ mono: [Float], sampleRate: Float, duration: Double, fps: Int = 30) -> [ShareVocalFrame] {
        let safeFps = max(1, fps)
        let safeRate = max(8_000, sampleRate.isFinite ? sampleRate : 48_000)
        let safeDur = duration.isFinite ? max(0.01, duration) : 0.01
        let totalFrames = max(1, Int((safeDur * Double(safeFps)).rounded()))
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return Array(repeating: ShareVocalFrame(), count: totalFrames)
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let paddedMono: [Float] = mono.count >= fftSize ? mono : (mono + Array(repeating: Float(0), count: fftSize - mono.count))
        let mono = paddedMono
        let sampleRate = safeRate
        let fps = safeFps

        var window = Array(repeating: Float(0), count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        var windowed = Array(repeating: Float(0), count: fftSize)
        var real = Array(repeating: Float(0), count: halfSize)
        var imag = Array(repeating: Float(0), count: halfSize)
        var power = Array(repeating: Float(0), count: halfSize)

        let binHz = sampleRate / Float(fftSize)
        func bandDB(_ lowHz: Float, _ highHz: Float) -> Float {
            let lo = max(1, Int((lowHz / binHz).rounded(.down)))
            let hi = min(halfSize - 1, Int((highHz / binHz).rounded(.up)))
            guard lo <= hi else { return -90 }
            var sum: Float = 0
            var peak: Float = 0
            for k in lo...hi {
                let p = power[k]
                sum += p
                if p > peak { peak = p }
            }
            let mean = sum / Float(hi - lo + 1)
            let envelope = mean * 0.35 + peak * 0.65
            return 10 * log10(max(envelope, 1e-12))
        }

        // Estimate adaptive quiet floor across the clip so room noise never opens the mouth.
        var rmsList: [Float] = []
        rmsList.reserveCapacity(totalFrames)
        let samplesPerFrame = Double(sampleRate) / Double(fps)
        for frame in 0..<totalFrames {
            let center = Int((Double(frame) + 0.5) * samplesPerFrame)
            let start = max(0, min(mono.count - fftSize, center - fftSize / 2))
            var sumSq: Float = 0
            for i in 0..<fftSize {
                let s = mono[start + i]
                sumSq += s * s
            }
            rmsList.append(sqrt(sumSq / Float(fftSize)))
        }
        let sortedRMS = rmsList.sorted()
        let noiseFloor = max(0.0025, min(0.035, sortedRMS[Int(Double(sortedRMS.count) * 0.15)]))
        let activePeak = max(noiseFloor * 6.0, sortedRMS[Int(Double(sortedRMS.count) * 0.92)])
        let openThreshold = max(0.008, noiseFloor * 2.4)
        let closeThreshold = openThreshold * 0.68

        var voiceActive = false
        var frames: [ShareVocalFrame] = []
        frames.reserveCapacity(totalFrames)

        // Precompute 20 log-spaced frequency bands from 80Hz to 7500Hz.
        let bandCount = 20
        let minFreq: Float = 80
        let maxFreq: Float = 7500
        let bandEdges: [Float] = (0...bandCount).map { i in
            minFreq * pow(maxFreq / minFreq, Float(i) / Float(bandCount))
        }

        for frame in 0..<totalFrames {
            let rms = rmsList[frame]
            let center = Int((Double(frame) + 0.5) * samplesPerFrame)
            let start = max(0, min(mono.count - fftSize, center - fftSize / 2))
            for i in 0..<fftSize {
                windowed[i] = mono[start + i] * window[i]
            }
            for k in 0..<halfSize {
                real[k] = windowed[2 * k]
                imag[k] = windowed[2 * k + 1]
            }
            real.withUnsafeMutableBufferPointer { rBuf in
                imag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(halfSize))
                }
            }

            if voiceActive {
                if rms < closeThreshold { voiceActive = false }
            } else if rms > openThreshold {
                voiceActive = true
            }

            let normLevel = voiceActive
                ? min(1, max(0, pow((rms - closeThreshold) / max(0.01, activePeak - closeThreshold), 0.72)))
                : 0
            let db = 20 * log10(max(rms, 1e-6))
            let energy = min(1, max(0, (db + 52) / 44))

            var vA: Float = 0.34, vO: Float = 0.33, vE: Float = 0.33
            var brightness: Float = 0.35
            if rms > 0.008 {
                let dbO = bandDB(180, 740)
                let dbA = bandDB(820, 1650)
                let dbE = bandDB(1850, 4200)
                let dbSib = bandDB(4200, 7800)
                let ePeak = max(dbE, dbSib - 1.5)
                let flooredA = max(dbA, dbO - 26.0)
                let eRebound = max(0, (ePeak - flooredA) + 4.5)
                let scoreO = dbO
                let scoreA = dbA + 10.0
                let scoreE = ePeak + 18.5 + eRebound * 1.1
                let maxS = max(scoreO, max(scoreA, scoreE))
                let temp: Float = 4.2
                let wO = exp((scoreO - maxS) / temp)
                let wA = exp((scoreA - maxS) / temp)
                let wE = exp((scoreE - maxS) / temp)
                let sumW = max(1e-6, wO + wA + wE)
                vA = wA / sumW
                vO = wO / sumW
                vE = wE / sumW
                brightness = min(1, max(0, (dbE - dbO + 24) / 36))
            }

            var bands = Array(repeating: Float(0), count: bandCount)
            for b in 0..<bandCount {
                let bdb = bandDB(bandEdges[b], bandEdges[b + 1])
                bands[b] = min(1, max(0, (bdb + 64) / 56))
            }

            frames.append(ShareVocalFrame(
                energy: energy,
                brightness: brightness,
                voiceActive: voiceActive,
                voiceLevel: normLevel,
                vowelA: vA,
                vowelO: vO,
                vowelE: vE,
                bands: bands
            ))
        }
        return frames
    }
}

/// Thread-safe cache of 128×128 pre-baked 3-stop radial glow sprites (eliminates per-pixel CPU `drawRadialGradient`).
private enum MacRadialOrbSpriteCache {
    private static let lock = NSLock()
    private static var sprites: [UInt64: CGImage] = [:]
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    private static func quantize(_ color: CGColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat, key: UInt32) {
        let comps = color.components ?? [1, 1, 1, 1]
        let r: CGFloat = comps.count >= 3 ? comps[0] : (comps.first ?? 1)
        let g: CGFloat = comps.count >= 3 ? comps[1] : r
        let b: CGFloat = comps.count >= 3 ? comps[2] : r
        let a: CGFloat = color.alpha
        let ri = UInt32(max(0, min(255, Int((r * 255).rounded()))))
        let gi = UInt32(max(0, min(255, Int((g * 255).rounded()))))
        let bi = UInt32(max(0, min(255, Int((b * 255).rounded()))))
        // Quantize to 4-bit per channel for high cache hit rate when brightness animates smoothly
        let k = ((ri >> 4) << 8) | ((gi >> 4) << 4) | (bi >> 4)
        return (r, g, b, a, k)
    }

    static func sprite(inner: CGColor, mid: CGColor) -> (image: CGImage, alpha: CGFloat)? {
        let qIn = quantize(inner)
        let qMid = quantize(mid)
        guard qIn.a > 0.002 else { return nil }
        let midRatio = min(1.0, max(0.0, qMid.a / max(0.001, qIn.a)))
        let ratioBucket = UInt64(max(0, min(15, Int((midRatio * 15).rounded()))))
        let key = (UInt64(qIn.key) << 20) | (UInt64(qMid.key) << 8) | ratioBucket

        lock.lock()
        if let hit = sprites[key] {
            lock.unlock()
            return (hit, qIn.a)
        }
        lock.unlock()

        let dim = 128
        guard let ctx = CGContext(
            data: nil,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        let c0 = CGColor(colorSpace: colorSpace, components: [qIn.r, qIn.g, qIn.b, 1.0]) ?? inner
        let c1 = CGColor(colorSpace: colorSpace, components: [qMid.r, qMid.g, qMid.b, CGFloat(ratioBucket) / 15.0]) ?? mid
        let c2 = CGColor(colorSpace: colorSpace, components: [qMid.r, qMid.g, qMid.b, 0.0]) ?? CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        let center = CGPoint(x: CGFloat(dim) * 0.5, y: CGFloat(dim) * 0.5)
        if let grad = CGGradient(colorsSpace: colorSpace, colors: [c0, c1, c2] as CFArray, locations: [0, 0.5, 1]) {
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: CGFloat(dim) * 0.5, options: [])
        }
        guard let img = ctx.makeImage() else { return nil }
        lock.lock()
        if sprites.count > 96 { sprites.removeAll(keepingCapacity: true) }
        sprites[key] = img
        lock.unlock()
        return (img, qIn.a)
    }
}

/// Pure CoreGraphics frame renderer for shareable short videos and live preview thumbnails.
final class ShareFrameRenderer {
    fileprivate struct NoteParticle {
        var active = false
        var age: Double = 0
        var lifetime: Double = 1.5
        var startX: Double = 0
        var startY: Double = 0
        var driftX: Double = 0
        var rise: Double = 0.4
        var phase: Double = 0
        var symbol: String = "♪"
        var tintIndex: Int = 0
    }

    private let size: CGSize
    private let options: ShareExportOptions
    private let lyrics: Lyrics
    private let photoImage: CGImage?
    private let photoPlacement: PhotoMouthPlacement
    private let staticBackdrop: CGImage?

    // Per-instance font, CTLine, and pre-rendered glowing karaoke line caches
    private var fontCache: [Int: CTFont] = [:]
    private struct LineCacheKey: Hashable {
        let text: String
        let sizeTenths: Int
        let bold: Bool
        let rgba: UInt32
        let maxWidthInt: Int
    }
    private struct CachedCTLine {
        let line: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }
    private struct CachedGlowLine {
        let image: CGImage
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let pad: CGFloat
    }
    private var lineCache: [LineCacheKey: CachedCTLine] = [:]
    private var glowLineCache: [String: CachedGlowLine] = [:]

    struct StateSnapshot: @unchecked Sendable {
        fileprivate let smoothedEnergy: Double
        fileprivate let smoothedBrightness: Double
        fileprivate let mouthOpen: Double
        fileprivate let vowelA: Double
        fileprivate let vowelO: Double
        fileprivate let vowelE: Double
        fileprivate let petalBloom: Double
        fileprivate let headBounce: Double
        fileprivate let headTilt: Double
        fileprivate let happyEyes: Double
        fileprivate let blinkAmount: Double
        fileprivate let phase: Double
        fileprivate let notes: [NoteParticle]
        fileprivate let smoothedBands: [Double]
    }

    func snapshotState() -> StateSnapshot {
        StateSnapshot(
            smoothedEnergy: smoothedEnergy,
            smoothedBrightness: smoothedBrightness,
            mouthOpen: mouthOpen,
            vowelA: vowelA,
            vowelO: vowelO,
            vowelE: vowelE,
            petalBloom: petalBloom,
            headBounce: headBounce,
            headTilt: headTilt,
            happyEyes: happyEyes,
            blinkAmount: blinkAmount,
            phase: phase,
            notes: notes,
            smoothedBands: smoothedBands
        )
    }

    func applyState(_ s: StateSnapshot) {
        smoothedEnergy = s.smoothedEnergy
        smoothedBrightness = s.smoothedBrightness
        mouthOpen = s.mouthOpen
        vowelA = s.vowelA
        vowelO = s.vowelO
        vowelE = s.vowelE
        petalBloom = s.petalBloom
        headBounce = s.headBounce
        headTilt = s.headTilt
        happyEyes = s.happyEyes
        blinkAmount = s.blinkAmount
        phase = s.phase
        notes = s.notes
        smoothedBands = s.smoothedBands
    }

    func advanceState(dt: Double, metrics: ShareVocalFrame) -> StateSnapshot {
        stepState(dt: dt, metrics: metrics)
        return snapshotState()
    }

    // Smoothed animation states across frames
    private var smoothedEnergy: Double = 0
    private var smoothedBrightness: Double = 0.35
    private var mouthOpen: Double = 0
    private var vowelA: Double = 0.34
    private var vowelO: Double = 0.33
    private var vowelE: Double = 0.33
    private var petalBloom: Double = 0
    private var headBounce: Double = 0
    private var headTilt: Double = 0
    private var happyEyes: Double = 0
    private var blinkAmount: Double = 0
    private var nextBlinkIn: Double = 2.4
    private var blinkProgress: Double = -1
    private var phase: Double = 0
    private var noteCooldown: Double = 0
    private var seed: UInt64 = 424242
    private var notes = Array(repeating: NoteParticle(), count: 6)
    private var smoothedBands = Array(repeating: Double(0), count: 20)

    private static let petals: [(angle: Double, length: CGFloat, width: CGFloat, skew: CGFloat, phase: Double)] = [
        (-102, 0.90, 0.39, -0.05, 0.0), (-54, 0.96, 0.37, 0.06, 0.7),
        (-16, 0.84, 0.35, 0.04, 1.4), (16, 0.76, 0.34, -0.03, 2.1),
        (48, 0.80, 0.37, 0.05, 2.8), (82, 0.68, 0.36, -0.04, 3.5),
        (114, 0.82, 0.36, 0.04, 4.2), (142, 0.78, 0.35, -0.05, 4.9),
        (176, 0.80, 0.37, 0.03, 5.6), (-142, 0.85, 0.35, -0.04, 6.1)
    ]

    init(size: CGSize, options: ShareExportOptions, lyrics: Lyrics,
         photoImage: CGImage?, photoPlacement: PhotoMouthPlacement,
         staticBackdrop: CGImage? = nil) {
        self.size = size
        self.options = options
        self.lyrics = lyrics
        self.photoImage = photoImage
        self.photoPlacement = photoPlacement.clamped
        self.staticBackdrop = staticBackdrop
    }

    static func bakeStaticBackdrop(size: CGSize, options: ShareExportOptions, lyrics: Lyrics) -> CGImage? {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs, bitmapInfo: bitmapInfo) else { return nil }
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        let bgColors = [
            CGColor(red: 0.065, green: 0.043, blue: 0.095, alpha: 1),
            CGColor(red: 0.098, green: 0.056, blue: 0.135, alpha: 1),
            CGColor(red: 0.055, green: 0.036, blue: 0.078, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0, 0.5, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
        }
        let temp = ShareFrameRenderer(size: size, options: options, lyrics: lyrics, photoImage: nil, photoPlacement: PhotoMouthPlacement())
        temp.drawStaticHeaderAndWatermark(ctx: ctx)
        return ctx.makeImage()
    }

    static func prebakePhoto(_ photo: CGImage?, size: CGSize, options: ShareExportOptions, lyrics: Lyrics) -> CGImage? {
        guard let img = photo else { return nil }
        let isLandscape = size.width > size.height * 1.15
        let hasLyrics = options.showLyrics && !lyrics.lines.isEmpty
        let boxSize: CGSize
        if options.visualStyle == .originalVideo && options.videoOverlay.kind == .photoMouth {
            boxSize = options.videoOverlay.overlayRect(in: size).size
        } else if isLandscape && hasLyrics {
            boxSize = CGSize(width: size.width * 0.42, height: size.height * 0.64)
        } else {
            boxSize = CGSize(width: size.width * 0.78, height: size.height * (hasLyrics ? 0.42 : 0.58))
        }
        let scale = min(boxSize.width / max(1, CGFloat(img.width)), boxSize.height / max(1, CGFloat(img.height)))
        let tw = max(1, Int((CGFloat(img.width) * scale).rounded()))
        let th = max(1, Int((CGFloat(img.height) * scale).rounded()))
        guard img.width > tw + 32 || img.height > th + 32 else { return img }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4,
                                  space: cs, bitmapInfo: bitmapInfo) else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage() ?? img
    }

    func reset() {
        smoothedEnergy = 0
        smoothedBrightness = 0.35
        mouthOpen = 0
        vowelA = 0.34; vowelO = 0.33; vowelE = 0.33
        petalBloom = 0; headBounce = 0; headTilt = 0; happyEyes = 0
        blinkAmount = 0; nextBlinkIn = 2.4; blinkProgress = -1
        phase = 0; noteCooldown = 0; seed = 424242
        notes = Array(repeating: NoteParticle(), count: 6)
        smoothedBands = Array(repeating: 0, count: 20)
    }

    func drawFrame(into ctx: CGContext, clipTime: Double, dt: Double, metrics: ShareVocalFrame, totalClipDuration: Double,
                   videoFrame: CGImage? = nil) {
        stepState(dt: dt, metrics: metrics)
        drawCurrentState(into: ctx, clipTime: clipTime, totalClipDuration: totalClipDuration, videoFrame: videoFrame)
    }

    func drawCurrentState(into ctx: CGContext, clipTime: Double, totalClipDuration: Double, videoFrame: CGImage? = nil) {
        // Flip CGContext so y=0 is top-left (matching SwiftUI / Canvas coordinates)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        if options.visualStyle == .originalVideo, let vf = videoFrame {
            drawOriginalVideoBackground(ctx: ctx, frame: vf)
        } else {
            drawAmbientBackground(ctx: ctx)
        }

        let isLandscape = size.width > size.height * 1.15
        let hasLyrics = options.showLyrics && !lyrics.lines.isEmpty
        let songTime = options.songTimelineOffset + options.startTime + clipTime - options.lyricDelay

        switch options.visualStyle {
        case .originalVideo:
            if videoFrame == nil {
                drawSpectrumVisualizer(ctx: ctx, hasLyrics: hasLyrics)
            }
            if hasLyrics {
                drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                centerY: size.height * 0.80, maxWidth: size.width * 0.88)
            }
            drawVideoCharacterOverlayIfNeeded(ctx: ctx)
        case .stageLights:
            drawSpectrumVisualizer(ctx: ctx, hasLyrics: hasLyrics)
            if hasLyrics {
                drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                centerY: size.height * 0.50, maxWidth: size.width * 0.84)
            }
        case .flowerMascot:
            if isLandscape && hasLyrics {
                let charCenter = CGPoint(x: size.width * 0.30, y: size.height * 0.54)
                let unit = min(size.width * 0.42, size.height * 0.72) * 0.33
                drawFlowerMascot(ctx: ctx, center: charCenter, unit: unit)
                drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                centerX: size.width * 0.69, centerY: size.height * 0.52, maxWidth: size.width * 0.48)
            } else {
                let charY = hasLyrics ? size.height * 0.38 : size.height * 0.51
                let unit = min(size.width, size.height) * (hasLyrics ? 0.25 : 0.31)
                drawFlowerMascot(ctx: ctx, center: CGPoint(x: size.width * 0.5, y: charY), unit: unit)
                if hasLyrics {
                    drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                    centerY: size.height * 0.73, maxWidth: size.width * 0.86)
                }
            }
        case .photoMouth:
            if isLandscape && hasLyrics {
                let box = CGRect(x: size.width * 0.06, y: size.height * 0.19, width: size.width * 0.42, height: size.height * 0.64)
                drawPhotoMouth(ctx: ctx, in: box)
                drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                centerX: size.width * 0.72, centerY: size.height * 0.52, maxWidth: size.width * 0.46)
            } else {
                let boxH = hasLyrics ? size.height * 0.42 : size.height * 0.58
                let boxW = size.width * 0.78
                let box = CGRect(x: (size.width - boxW) * 0.5, y: hasLyrics ? size.height * 0.16 : size.height * 0.21,
                                 width: boxW, height: boxH)
                drawPhotoMouth(ctx: ctx, in: box)
                if hasLyrics {
                    drawLyricsBlock(ctx: ctx, songTime: songTime, songDuration: options.songTimelineOffset + options.endTime + 10,
                                    centerY: size.height * 0.74, maxWidth: size.width * 0.86)
                }
            }
        }

        drawHeaderAndProgress(ctx: ctx, progress: totalClipDuration > 0 ? min(1, max(0, clipTime / totalClipDuration)) : 0)
        ctx.restoreGState()
    }

    private func drawVideoCharacterOverlayIfNeeded(ctx: CGContext) {
        let overlay = options.videoOverlay.clamped
        guard overlay.kind != .none else { return }
        let box = overlay.overlayRect(in: size)
        switch overlay.kind {
        case .none:
            break
        case .flowerMascot:
            let circlePath = CGPath(ellipseIn: box, transform: nil)
            ctx.saveGState()
            ctx.addPath(circlePath)
            ctx.setFillColor(CGColor(red: 0.08, green: 0.06, blue: 0.12, alpha: 0.48))
            ctx.fillPath()
            ctx.addPath(circlePath)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
            ctx.setLineWidth(max(1.2, box.width * 0.012))
            ctx.strokePath()
            ctx.restoreGState()
            drawFlowerMascot(ctx: ctx, center: CGPoint(x: box.midX, y: box.midY), unit: box.width * 0.36)
        case .photoMouth:
            guard photoImage != nil else { return }
            drawPhotoMouth(ctx: ctx, in: box)
        }
    }

    private func drawOriginalVideoBackground(ctx: CGContext, frame: CGImage) {
        let fw = max(1, CGFloat(frame.width))
        let fh = max(1, CGFloat(frame.height))
        // Undo top-left y-flip temporarily when calling CGContext.draw(_:in:) so the image is upright
        ctx.saveGState()
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high

        // 1. Darkened aspect-fill backdrop so non-matching aspect ratios look cinematic (no harsh black bars)
        let fillScale = max(size.width / fw, size.height / fh)
        let fillW = fw * fillScale
        let fillH = fh * fillScale
        let fillRect = CGRect(x: (size.width - fillW) * 0.5, y: (size.height - fillH) * 0.5, width: fillW, height: fillH)
        ctx.draw(frame, in: fillRect)
        ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.08, alpha: 0.72))
        ctx.fill(CGRect(origin: .zero, size: size))

        // 2. Crisp aspect-fit foreground preserving full MV / screen-capture content without cropping lyrics
        let fitScale = min(size.width / fw, size.height / fh)
        let fitW = fw * fitScale
        let fitH = fh * fitScale
        let fitRect = CGRect(x: (size.width - fitW) * 0.5, y: (size.height - fitH) * 0.5, width: fitW, height: fitH)
        ctx.draw(frame, in: fitRect)
        ctx.restoreGState()

        // Subtle top/bottom vignette for header & lyrics legibility
        let cs = CGColorSpaceCreateDeviceRGB()
        if options.showTitle {
            let topGradColors = [CGColor(red: 0, green: 0, blue: 0, alpha: 0.52), CGColor(red: 0, green: 0, blue: 0, alpha: 0)] as CFArray
            if let topGrad = CGGradient(colorsSpace: cs, colors: topGradColors, locations: [0, 1]) {
                ctx.drawLinearGradient(topGrad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height * 0.16), options: [])
            }
        }
        let botGradColors = [CGColor(red: 0, green: 0, blue: 0, alpha: 0), CGColor(red: 0, green: 0, blue: 0, alpha: 0.58)] as CFArray
        if let botGrad = CGGradient(colorsSpace: cs, colors: botGradColors, locations: [0, 1]) {
            ctx.drawLinearGradient(botGrad, start: CGPoint(x: 0, y: size.height * 0.78), end: CGPoint(x: 0, y: size.height), options: [])
        }
    }

    static func extractPreviewVideoFrame(from url: URL, at seconds: Double) -> CGImage? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.35, preferredTimescale: 600)
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        let t = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        return try? gen.copyCGImage(at: t, actualTime: nil)
    }

    static func renderPreviewImage(size: CGSize, options: ShareExportOptions, lyrics: Lyrics,
                                   photoImage: CGImage?, photoPlacement: PhotoMouthPlacement,
                                   previewClipTime: Double, metrics: ShareVocalFrame,
                                   videoFrame: CGImage? = nil) -> NSImage? {
        let w = max(64, Int(size.width.rounded()))
        let h = max(64, Int(size.height.rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let renderer = ShareFrameRenderer(size: CGSize(width: w, height: h), options: options, lyrics: lyrics,
                                          photoImage: photoImage, photoPlacement: photoPlacement)
        // Warm up physics slightly so preview shows expressive open pose when singing
        for _ in 0..<8 {
            renderer.stepState(dt: 1.0 / 30.0, metrics: metrics)
        }
        renderer.drawFrame(into: ctx, clipTime: previewClipTime, dt: 1.0 / 30.0, metrics: metrics,
                           totalClipDuration: max(0.5, options.endTime - options.startTime),
                           videoFrame: videoFrame)
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: size)
    }

    private func nextRandom() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double((seed >> 33) & 0xFFFF) / Double(0xFFFF)
    }

    private func stepState(dt: Double, metrics: ShareVocalFrame) {
        let targetEnergy = Double(metrics.energy)
        let targetBright = Double(metrics.brightness)
        let targetOpen = metrics.voiceActive ? Double(metrics.voiceLevel) : 0

        smoothedEnergy += (targetEnergy - smoothedEnergy) * (1 - exp(-(targetEnergy >= smoothedEnergy ? 16.0 : 5.5) * dt))
        smoothedBrightness += (targetBright - smoothedBrightness) * (1 - exp(-5.0 * dt))
        mouthOpen += (targetOpen - mouthOpen) * (1 - exp(-(targetOpen >= mouthOpen ? 26.0 : 15.0) * dt))
        if targetOpen == 0 && mouthOpen < 0.015 { mouthOpen = 0 }

        let vAlpha = 1 - exp(-16.0 * dt)
        vowelA += (Double(metrics.vowelA) - vowelA) * vAlpha
        vowelO += (Double(metrics.vowelO) - vowelO) * vAlpha
        vowelE += (Double(metrics.vowelE) - vowelE) * vAlpha
        let vSum = max(0.001, vowelA + vowelO + vowelE)
        vowelA /= vSum; vowelO /= vSum; vowelE /= vSum

        petalBloom += (mouthOpen - petalBloom) * (1 - exp(-9.0 * dt))
        let joy = mouthOpen > 0.60 ? min(1.0, (mouthOpen - 0.54) / 0.35) : 0
        happyEyes += (joy - happyEyes) * (1 - exp(-7.0 * dt))

        phase += dt * (1.8 + smoothedEnergy * 1.45 + mouthOpen * 0.9)
        headBounce += (sin(phase * 1.1) * 0.015 - mouthOpen * 0.048 - headBounce) * (1 - exp(-14.0 * dt))
        let sway = sin(phase * 0.82) * 0.045 + sin(phase * 1.9) * mouthOpen * 0.032
        headTilt += (sway - headTilt) * (1 - exp(-8.0 * dt))

        if blinkProgress >= 0 {
            blinkProgress += dt / 0.16
            if blinkProgress >= 1 {
                blinkProgress = -1; blinkAmount = 0
                nextBlinkIn = 2.6 + nextRandom() * 2.4
            } else {
                blinkAmount = sin(blinkProgress * .pi)
            }
        } else {
            nextBlinkIn -= dt
            if nextBlinkIn <= 0 { blinkProgress = 0 }
        }

        noteCooldown = max(0, noteCooldown - dt)
        if mouthOpen > 0.36 && noteCooldown <= 0 {
            if let idx = notes.firstIndex(where: { !$0.active }) {
                let side: Double = nextRandom() > 0.5 ? 1 : -1
                notes[idx] = NoteParticle(
                    active: true, age: 0, lifetime: 1.35 + nextRandom() * 0.55,
                    startX: side * (0.40 + nextRandom() * 0.18), startY: -0.18 - nextRandom() * 0.22,
                    driftX: side * (0.18 + nextRandom() * 0.16), rise: 0.38 + nextRandom() * 0.20,
                    phase: nextRandom() * .pi * 2,
                    symbol: nextRandom() > 0.45 ? "♪" : "♫", tintIndex: Int(nextRandom() * 3)
                )
            }
            noteCooldown = max(0.32, 0.92 - mouthOpen * 0.55)
        }
        for i in notes.indices where notes[i].active {
            notes[i].age += dt
            if notes[i].age >= notes[i].lifetime { notes[i].active = false }
        }

        for i in 0..<min(smoothedBands.count, metrics.bands.count) {
            let target = Double(metrics.bands[i])
            let rate = target >= smoothedBands[i] ? 22.0 : 8.5
            smoothedBands[i] += (target - smoothedBands[i]) * (1 - exp(-rate * dt))
        }
    }

    private func drawAmbientBackground(ctx: CGContext) {
        if let bg = staticBackdrop {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .none
            ctx.draw(bg, in: CGRect(origin: .zero, size: size))
            ctx.restoreGState()
        } else {
            let cs = CGColorSpaceCreateDeviceRGB()
            let bgColors = [
                CGColor(red: 0.065, green: 0.043, blue: 0.095, alpha: 1),
                CGColor(red: 0.098, green: 0.056, blue: 0.135, alpha: 1),
                CGColor(red: 0.055, green: 0.036, blue: 0.078, alpha: 1)
            ] as CFArray
            if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0, 0.5, 1]) {
                ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
        }

        let t = phase * 0.55
        let energy = smoothedEnergy
        let bright = smoothedBrightness
        let minDim = min(size.width, size.height)

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        // Orb 1: Deep studio violet
        drawRadialOrb(ctx: ctx,
                      center: CGPoint(x: size.width * (0.48 + 0.14 * sin(t * 0.55)),
                                      y: size.height * (0.16 + 0.08 * cos(t * 0.41))),
                      radius: max(size.width, size.height) * (0.58 + energy * 0.14),
                      inner: CGColor(red: 0.48, green: 0.27, blue: 0.79, alpha: 0.28 + energy * 0.18),
                      mid: CGColor(red: 0.48, green: 0.27, blue: 0.79, alpha: 0.09 + energy * 0.06))

        // Orb 2: Warm vocal rose/amber bloom
        drawRadialOrb(ctx: ctx,
                      center: CGPoint(x: size.width * (0.52 + 0.18 * cos(t * 0.68 + 0.9)),
                                      y: size.height * (0.48 + 0.11 * sin(t * 0.53))),
                      radius: minDim * (0.48 + energy * 0.36),
                      inner: CGColor(red: 1.0, green: 0.48 + bright * 0.30, blue: 0.68 - bright * 0.22, alpha: 0.14 + energy * 0.28),
                      mid: CGColor(red: 1.0, green: 0.48, blue: 0.67, alpha: 0.05 + energy * 0.10))

        // Orb 3: Lavender / amber lower glow
        drawRadialOrb(ctx: ctx,
                      center: CGPoint(x: size.width * (0.28 + 0.14 * sin(t * 0.47 + 2.3)),
                                      y: size.height * (0.80 + 0.07 * cos(t * 0.62))),
                      radius: minDim * (0.46 + energy * 0.22),
                      inner: CGColor(red: 0.74, green: 0.58, blue: 1.0, alpha: 0.12 + energy * 0.16),
                      mid: CGColor(red: 1.0, green: 0.77, blue: 0.42, alpha: 0.04 + energy * 0.06))

        // Harmonic light ribbons
        let baseY = size.height * 0.54
        let steps = 48
        for index in 0..<2 {
            let offset = Double(index) * 1.65
            let amplitude = 12.0 + energy * (index == 0 ? 44.0 : 28.0)
            let freq = index == 0 ? 2.1 : 3.2
            let path = CGMutablePath()
            for step in 0...steps {
                let u = Double(step) / Double(steps)
                let env = sin(u * .pi)
                let x = u * size.width
                let y = baseY + (index == 0 ? -24 : 26)
                    + sin(u * .pi * freq + t * (1.35 + Double(index) * 0.45) + offset) * amplitude * env
                    + cos(u * .pi * (freq * 1.7) - t * 0.9) * (amplitude * 0.28) * env
                if step == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            let alpha = (index == 0 ? 0.15 : 0.10) + energy * (index == 0 ? 0.22 : 0.14)
            ctx.addPath(path)
            ctx.setStrokeColor(index == 0
                               ? CGColor(red: 1.0, green: 0.65, blue: 0.76, alpha: alpha)
                               : CGColor(red: 0.74, green: 0.58, blue: 1.0, alpha: alpha))
            ctx.setLineWidth(index == 0 ? 2.4 : 1.6)
            ctx.setLineCap(.round)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawRadialOrb(ctx: CGContext, center: CGPoint, radius: CGFloat, inner: CGColor, mid: CGColor) {
        guard radius > 1 else { return }
        if let sprite = MacRadialOrbSpriteCache.sprite(inner: inner, mid: mid) {
            ctx.saveGState()
            ctx.setAlpha(sprite.alpha)
            ctx.interpolationQuality = .low
            ctx.draw(sprite.image, in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            ctx.restoreGState()
            return
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let clear = CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let grad = CGGradient(colorsSpace: cs, colors: [inner, mid, clear] as CFArray, locations: [0, 0.5, 1]) {
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: radius, options: [])
        }
    }

    private func drawSpectrumVisualizer(ctx: CGContext, hasLyrics: Bool) {
        let barCount = smoothedBands.count
        let totalWidth = size.width * 0.72
        let startX = (size.width - totalWidth) * 0.5
        let gap: CGFloat = max(4, totalWidth / CGFloat(barCount) * 0.28)
        let barW = (totalWidth - gap * CGFloat(barCount - 1)) / CGFloat(barCount)
        let maxBarH = size.height * (hasLyrics ? 0.13 : 0.24)
        let baselineY = hasLyrics ? size.height * 0.84 : size.height * 0.56

        ctx.saveGState()
        for i in 0..<barCount {
            // Symmetric mirror for lush visual balance
            let mirrorIdx = abs(i - barCount / 2) * 2
            let val = smoothedBands[min(barCount - 1, mirrorIdx)]
            let h = max(barW, CGFloat(0.08 + val * 0.92) * maxBarH)
            let x = startX + CGFloat(i) * (barW + gap)
            let rect = CGRect(x: x, y: baselineY - h * 0.5, width: barW, height: h)
            let path = CGPath(roundedRect: rect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)
            let t = CGFloat(i) / CGFloat(max(1, barCount - 1))
            let r = 1.0 - t * 0.26
            let g = 0.74 - t * 0.16
            let b = 0.52 + t * 0.48
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.42 + val * 0.52))
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    private func drawFlowerMascot(ctx: CGContext, center: CGPoint, unit: CGFloat) {
        let cs = CGColorSpaceCreateDeviceRGB()
        let inkColor = CGColor(red: 0.08, green: 0.06, blue: 0.08, alpha: 1)
        let petalFill = CGColor(red: 0.95, green: 0.39, blue: 0.45, alpha: 1)
        let petalDeep = CGColor(red: 0.87, green: 0.29, blue: 0.38, alpha: 1)
        let bodyYellow = CGColor(red: 0.99, green: 0.92, blue: 0.50, alpha: 1)
        let bodyShade = CGColor(red: 0.95, green: 0.85, blue: 0.40, alpha: 1)
        let faceCream = CGColor(red: 0.995, green: 0.968, blue: 0.905, alpha: 1)
        let leafGreen = CGColor(red: 0.28, green: 0.54, blue: 0.24, alpha: 1)
        let cheekBlush = CGColor(red: 0.93, green: 0.54, blue: 0.52, alpha: CGFloat(0.62 + mouthOpen * 0.32))
        let inkWidth = max(1.8, unit * 0.048)

        // Warm soft studio spotlight halo behind the flower (matches FlowerSingerView.swift)
        let haloR = unit * (1.72 + CGFloat(petalBloom) * 0.24)
        let haloAlpha = CGFloat(0.18 + smoothedEnergy * 0.16)
        drawRadialOrb(ctx: ctx, center: center, radius: haloR,
                      inner: CGColor(red: 1.0, green: 0.83, blue: 0.72, alpha: haloAlpha),
                      mid: CGColor(red: 1.0, green: 0.65, blue: 0.76, alpha: haloAlpha * 0.42))

        // Subtle pulse ring when singing loudly (matches FlowerSingerView.swift)
        if mouthOpen > 0.18 {
            let ringR = unit * (1.28 + CGFloat(mouthOpen) * 0.28)
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.65, blue: 0.76, alpha: CGFloat(0.08 + mouthOpen * 0.18)))
            ctx.setLineWidth(1.4)
            ctx.strokeEllipse(in: CGRect(x: center.x - ringR, y: center.y - ringR * 0.94, width: ringR * 2, height: ringR * 1.88))
            ctx.restoreGState()
        }

        // Floating music notes
        drawFloatingNotes(ctx: ctx, center: center, unit: unit)

        // 1. Butter-yellow dome body with vertical gradient and open-bottom hand-inked outline
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y + unit * 0.52)
        ctx.scaleBy(x: 1 + CGFloat(mouthOpen) * 0.032, y: 1 - CGFloat(mouthOpen) * 0.024)
        let w = unit * 0.92, h = unit * 0.80
        let body = CGMutablePath()
        body.move(to: CGPoint(x: -w * 0.96, y: h * 0.80))
        body.addCurve(to: CGPoint(x: -w * 0.42, y: -h * 0.62), control1: CGPoint(x: -w * 1.02, y: h * 0.16), control2: CGPoint(x: -w * 0.72, y: -h * 0.34))
        body.addCurve(to: CGPoint(x: w * 0.64, y: -h * 0.42), control1: CGPoint(x: -w * 0.06, y: -h * 0.92), control2: CGPoint(x: w * 0.46, y: -h * 0.80))
        body.addCurve(to: CGPoint(x: w * 0.98, y: h * 0.78), control1: CGPoint(x: w * 0.88, y: -h * 0.02), control2: CGPoint(x: w * 1.06, y: h * 0.36))
        body.addQuadCurve(to: CGPoint(x: -w * 0.96, y: h * 0.80), control: CGPoint(x: 0, y: h * 0.92))
        body.closeSubpath()

        ctx.saveGState()
        ctx.addPath(body)
        ctx.clip()
        if let bodyGrad = CGGradient(colorsSpace: cs, colors: [bodyYellow, bodyShade] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(bodyGrad, start: CGPoint(x: 0, y: -h * 0.6), end: CGPoint(x: 0, y: h * 0.85),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.restoreGState()

        // Open-bottom outer side curves matching original artwork
        let bodyOutline = CGMutablePath()
        bodyOutline.move(to: CGPoint(x: -w * 0.93, y: h * 0.80))
        bodyOutline.addCurve(to: CGPoint(x: -w * 0.42, y: -h * 0.62), control1: CGPoint(x: -w * 1.00, y: h * 0.16), control2: CGPoint(x: -w * 0.72, y: -h * 0.34))
        bodyOutline.addCurve(to: CGPoint(x: w * 0.64, y: -h * 0.42), control1: CGPoint(x: -w * 0.06, y: -h * 0.92), control2: CGPoint(x: w * 0.46, y: -h * 0.80))
        bodyOutline.addCurve(to: CGPoint(x: w * 0.95, y: h * 0.72), control1: CGPoint(x: w * 0.88, y: -h * 0.02), control2: CGPoint(x: w * 1.03, y: h * 0.36))
        ctx.addPath(bodyOutline)
        ctx.setStrokeColor(inkColor)
        ctx.setLineWidth(inkWidth * 1.05)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()

        // 2. Head + 10 coral petals + cream face + green calyx headband + eyes & 7 lashes + nose/cheeks + 3-viseme mouth
        let headY = center.y - unit * 0.08 + CGFloat(headBounce) * unit
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: headY)
        ctx.rotate(by: -0.095 + headTilt)

        // Petals with authentic coral gradient and hand-drawn inner crease lines
        let bloomScale = 1.0 + CGFloat(petalBloom) * 0.085
        for p in Self.petals {
            let flutter = sin(phase * 1.65 + p.phase) * (0.026 + mouthOpen * 0.055)
            let len = unit * p.length * bloomScale
            let wid = unit * p.width * (1.0 + CGFloat(petalBloom) * 0.03)
            let skew = p.skew * wid
            ctx.saveGState()
            ctx.rotate(by: p.angle * .pi / 180.0 + flutter)
            ctx.translateBy(x: unit * 0.46, y: 0)
            let petal = CGMutablePath()
            petal.move(to: CGPoint(x: -unit * 0.06, y: 0))
            petal.addCurve(to: CGPoint(x: len, y: skew), control1: CGPoint(x: len * 0.24, y: -wid * 0.92), control2: CGPoint(x: len * 0.98, y: -wid * 0.72 + skew))
            petal.addCurve(to: CGPoint(x: -unit * 0.06, y: 0), control1: CGPoint(x: len * 0.98, y: wid * 0.72 + skew), control2: CGPoint(x: len * 0.24, y: wid * 0.92))
            petal.closeSubpath()

            ctx.saveGState()
            ctx.addPath(petal)
            ctx.clip()
            if let petalGrad = CGGradient(colorsSpace: cs, colors: [petalDeep, petalFill, petalFill] as CFArray, locations: [0, 0.45, 1]) {
                ctx.drawLinearGradient(petalGrad, start: .zero, end: CGPoint(x: len, y: 0),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            ctx.restoreGState()

            ctx.addPath(petal)
            ctx.setStrokeColor(inkColor)
            ctx.setLineWidth(inkWidth * 0.95)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()

            // Signature thin hand-drawn inner crease lines near each petal base
            let creases = CGMutablePath()
            creases.move(to: CGPoint(x: len * 0.06, y: -wid * 0.09))
            creases.addQuadCurve(to: CGPoint(x: len * 0.38, y: -wid * 0.16), control: CGPoint(x: len * 0.22, y: -wid * 0.15))
            creases.move(to: CGPoint(x: len * 0.05, y: wid * 0.08))
            creases.addQuadCurve(to: CGPoint(x: len * 0.30, y: wid * 0.14), control: CGPoint(x: len * 0.18, y: wid * 0.12))
            ctx.addPath(creases)
            ctx.setStrokeColor(inkColor.copy(alpha: 0.62) ?? inkColor)
            ctx.setLineWidth(max(1.0, inkWidth * 0.34))
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Expressive vowel face squash/stretch
        let fx = 1.0 + CGFloat((vowelE * 0.032 - vowelO * 0.030) * mouthOpen)
        let fy = 1.0 + CGFloat((vowelA * 0.036 - vowelE * 0.020) * mouthOpen)
        ctx.scaleBy(x: fx, y: fy)

        let rx = unit * 0.64, ry = unit * 0.56
        let faceOval = CGPath(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2), transform: nil)
        ctx.addPath(faceOval)
        ctx.setFillColor(faceCream)
        ctx.fillPath()

        // Green top calyx / headband clipped to face oval (stroke inner curved edge only)
        ctx.saveGState()
        ctx.addPath(faceOval)
        ctx.clip()
        let band = CGMutablePath()
        band.move(to: CGPoint(x: -rx * 0.96, y: -ry * 0.34))
        band.addQuadCurve(to: CGPoint(x: rx * 0.96, y: -ry * 0.34), control: CGPoint(x: 0, y: -ry * 0.96))
        band.addLine(to: CGPoint(x: rx * 1.05, y: -ry * 1.12))
        band.addLine(to: CGPoint(x: -rx * 1.05, y: -ry * 1.12))
        band.closeSubpath()
        ctx.addPath(band)
        ctx.setFillColor(leafGreen)
        ctx.fillPath()

        let bandEdge = CGMutablePath()
        bandEdge.move(to: CGPoint(x: -rx * 0.96, y: -ry * 0.34))
        bandEdge.addQuadCurve(to: CGPoint(x: rx * 0.96, y: -ry * 0.34), control: CGPoint(x: 0, y: -ry * 0.96))
        ctx.addPath(bandEdge)
        ctx.setStrokeColor(inkColor)
        ctx.setLineWidth(inkWidth * 0.82)
        ctx.setLineCap(.round)
        ctx.strokePath()
        ctx.restoreGState()

        ctx.addPath(faceOval)
        ctx.setStrokeColor(inkColor)
        ctx.setLineWidth(inkWidth * 1.08)
        ctx.setLineCap(.round)
        ctx.strokePath()

        // Eyes & signature 7 vertical eyelashes per eye (matches FlowerSingerView.swift)
        let eyeR = unit * 0.145
        let eyeY = -ry * 0.05
        for (idx, eyeX) in [-rx * 0.50, rx * 0.50].enumerated() {
            let isLeft = idx == 0
            if happyEyes > 0.65 {
                let arc = CGMutablePath()
                arc.move(to: CGPoint(x: eyeX - eyeR * 0.92, y: eyeY + eyeR * 0.16))
                arc.addQuadCurve(to: CGPoint(x: eyeX + eyeR * 0.92, y: eyeY + eyeR * 0.16), control: CGPoint(x: eyeX, y: eyeY - eyeR * 0.88))
                ctx.addPath(arc)
                ctx.setStrokeColor(inkColor)
                ctx.setLineWidth(inkWidth * 0.95)
                ctx.setLineCap(.round)
                ctx.strokePath()
                drawVerticalLashes(ctx: ctx, center: CGPoint(x: eyeX, y: eyeY - eyeR * 0.14),
                                   eyeR: eyeR, openScaleY: 0.45, inkWidth: inkWidth, isLeft: isLeft, lengthFactor: 0.72)
            } else {
                let openness = max(0.08, 1.0 - blinkAmount * 0.92)
                let eyeRect = CGRect(x: eyeX - eyeR, y: eyeY - eyeR * openness, width: eyeR * 2, height: eyeR * 2 * openness)
                let eyePath = CGPath(ellipseIn: eyeRect, transform: nil)
                ctx.addPath(eyePath)
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillPath()
                if openness > 0.22 {
                    let pr = eyeR * 0.64
                    let px = eyeX + (isLeft ? 0.04 : -0.04) * eyeR
                    let py = eyeY - CGFloat(mouthOpen) * eyeR * 0.10
                    ctx.saveGState()
                    ctx.addPath(eyePath); ctx.clip()
                    ctx.setFillColor(inkColor)
                    ctx.fillEllipse(in: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2))
                    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
                    let hr = pr * 0.24
                    ctx.fillEllipse(in: CGRect(x: px - pr * 0.34 - hr, y: py - pr * 0.34 - hr, width: hr * 2, height: hr * 2))
                    ctx.restoreGState()
                }
                ctx.addPath(eyePath)
                ctx.setStrokeColor(inkColor)
                ctx.setLineWidth(inkWidth * 0.74)
                ctx.setLineCap(.round)
                ctx.strokePath()
                let lashFactor = max(0.35, 1.0 - CGFloat(blinkAmount) * 0.55)
                drawVerticalLashes(ctx: ctx, center: CGPoint(x: eyeX, y: eyeY),
                                   eyeR: eyeR, openScaleY: openness, inkWidth: inkWidth, isLeft: isLeft, lengthFactor: lashFactor)
            }
        }

        // Nose dots & cheek blush dashes
        let dotR = max(1.1, unit * 0.017)
        ctx.setFillColor(inkColor.copy(alpha: 0.85) ?? inkColor)
        for nx in [-rx * 0.11, rx * 0.11] {
            ctx.fillEllipse(in: CGRect(x: nx - dotR, y: ry * 0.08 - dotR, width: dotR * 2, height: dotR * 2))
        }
        ctx.setStrokeColor(cheekBlush)
        ctx.setLineWidth(max(1.4, inkWidth * 0.52))
        ctx.setLineCap(.round)
        for side in [-1.0, 1.0] {
            for i in -1...1 {
                let cx = CGFloat(side) * rx * 0.74 + CGFloat(i) * unit * 0.048
                let cy = ry * 0.19 + CGFloat(i) * CGFloat(side) * unit * 0.012
                ctx.move(to: CGPoint(x: cx - unit * 0.016, y: cy + unit * 0.024))
                ctx.addLine(to: CGPoint(x: cx + unit * 0.016, y: cy - unit * 0.024))
            }
        }
        ctx.strokePath()

        // Formant lip-sync mouth
        drawCartoonMouth(ctx: ctx, center: CGPoint(x: 0, y: ry * 0.38), rx: rx, ry: ry, inkWidth: inkWidth)

        ctx.restoreGState()
    }

    private func drawVerticalLashes(ctx: CGContext, center: CGPoint, eyeR: CGFloat, openScaleY: CGFloat,
                                    inkWidth: CGFloat, isLeft: Bool, lengthFactor: CGFloat) {
        let count = 7
        let lashes = CGMutablePath()
        for i in 0..<count {
            let t = CGFloat(i) / CGFloat(count - 1)
            let angle = -.pi * 0.86 + t * (.pi * 0.72)
            let startX = center.x + cos(angle) * eyeR * 0.98
            let startY = center.y + sin(angle) * eyeR * openScaleY * 0.98
            let heightCurve = 0.78 + 0.34 * sin(t * .pi)
            let lashLen = eyeR * 0.92 * heightCurve * lengthFactor
            let tilt = (t - 0.5) * eyeR * 0.32 + (isLeft ? -0.04 : 0.04) * eyeR
            lashes.move(to: CGPoint(x: startX, y: startY))
            lashes.addLine(to: CGPoint(x: startX + tilt, y: startY - lashLen))
        }
        ctx.addPath(lashes)
        ctx.setStrokeColor(CGColor(red: 0.08, green: 0.06, blue: 0.08, alpha: 1))
        ctx.setLineWidth(max(1.0, inkWidth * 0.34))
        ctx.setLineCap(.round)
        ctx.strokePath()
    }

    private func drawCartoonMouth(ctx: CGContext, center: CGPoint, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat) {
        let inkColor = CGColor(red: 0.08, green: 0.06, blue: 0.08, alpha: 1)
        let mouthInterior = CGColor(red: 0.36, green: 0.09, blue: 0.16, alpha: 1)
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)

        if mouthOpen < 0.045 {
            let smile = CGMutablePath()
            smile.move(to: CGPoint(x: -rx * 0.56, y: ry * 0.01))
            smile.addQuadCurve(to: CGPoint(x: rx * 0.58, y: -ry * 0.08), control: CGPoint(x: rx * 0.04, y: ry * 0.17))
            ctx.addPath(smile)
            ctx.setStrokeColor(inkColor)
            ctx.setLineWidth(inkWidth * 0.72)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        let o = CGFloat(mouthOpen)
        let a = CGFloat(vowelA), r = CGFloat(vowelO), e = CGFloat(vowelE)
        let half = rx * (a * (0.33 + 0.15 * o) + r * (0.12 + 0.09 * o) + e * (0.45 + 0.13 * o))
        let arch = ry * (a * (0.01 + 0.02 * o) + r * (0.09 + 0.15 * o) + e * (-0.06 - 0.03 * o))
        let drop = ry * (a * (0.15 + 0.45 * o) + r * (0.11 + 0.24 * o) + e * (0.09 + 0.16 * o))
        let topCtrl = half * (a * 0.58 + r * 0.78 + e * 0.56)
        let botCtrl = half * (a * 0.84 + r * 0.78 + e * 0.90)
        let corner = -ry * (e * 0.06 * o - r * 0.02 * o) - ry * 0.03 * o
        let top = corner - arch
        let bottom = corner + drop
        let height = max(3, bottom - top)

        let mouth = CGMutablePath()
        mouth.move(to: CGPoint(x: -half, y: corner))
        mouth.addCurve(to: CGPoint(x: half, y: corner - ry * 0.015 * (1 - r)),
                       control1: CGPoint(x: -topCtrl, y: top), control2: CGPoint(x: topCtrl, y: top))
        mouth.addCurve(to: CGPoint(x: -half, y: corner),
                       control1: CGPoint(x: botCtrl, y: bottom), control2: CGPoint(x: -botCtrl, y: bottom))
        mouth.closeSubpath()

        ctx.addPath(mouth)
        ctx.setFillColor(mouthInterior)
        ctx.fillPath()

        ctx.saveGState()
        ctx.addPath(mouth)
        ctx.clip()
        let tongue = a + e * 0.58 + r * 0.22
        if tongue > 0.12 {
            let tw = half * (1.28 - r * 0.30)
            let th = height * (0.64 - r * 0.22)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.46, blue: 0.54, alpha: tongue))
            ctx.fillEllipse(in: CGRect(x: -tw * 0.5, y: bottom - th * 0.56, width: tw, height: th))
        }
        let teeth = (e + a * 0.72) * min(1, o * 2.2) * max(0, 1 - r * 1.45)
        if teeth > 0.12 {
            let th = height * (0.20 + e * 0.12)
            let tw = half * (1.52 + e * 0.18)
            let teethRect = CGRect(x: -tw * 0.5, y: top - th * 0.18, width: tw, height: th)
            ctx.addPath(CGPath(roundedRect: teethRect, cornerWidth: th * 0.35, cornerHeight: th * 0.35, transform: nil))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92 * teeth))
            ctx.fillPath()
        }
        ctx.restoreGState()

        ctx.addPath(mouth)
        ctx.setStrokeColor(inkColor)
        ctx.setLineWidth(inkWidth * (0.74 + r * 0.08))
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func ctFont(size: CGFloat, bold: Bool) -> CTFont {
        let key = (Int((size * 10).rounded()) << 1) | (bold ? 1 : 0)
        if let hit = fontCache[key] { return hit }
        let base = CTFontCreateWithName("PingFangSC-Regular" as CFString, size, nil)
        let font: CTFont
        if bold, let boldFont = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) {
            font = boldFont
        } else {
            font = base
        }
        fontCache[key] = font
        return font
    }

    private func makeCTLine(text: String, font: CTFont, color: CGColor, maxWidth: CGFloat? = nil) -> (CTLine, CGFloat, CGFloat, CGFloat) {
        let comps = color.components ?? [1, 1, 1, 1]
        let r = UInt32(max(0, min(255, Int(((comps.count >= 3 ? comps[0] : 1) * 255).rounded()))))
        let g = UInt32(max(0, min(255, Int(((comps.count >= 3 ? comps[1] : 1) * 255).rounded()))))
        let b = UInt32(max(0, min(255, Int(((comps.count >= 3 ? comps[2] : 1) * 255).rounded()))))
        let a = UInt32(max(0, min(255, Int((color.alpha * 255).rounded()))))
        let rgba = (r << 24) | (g << 16) | (b << 8) | a
        let sizeTenths = Int((CTFontGetSize(font) * 10).rounded())
        let isBold = CTFontGetSymbolicTraits(font).contains(.boldTrait)
        let key = LineCacheKey(text: text, sizeTenths: sizeTenths, bold: isBold, rgba: rgba, maxWidthInt: Int((maxWidth ?? -1).rounded()))
        if let hit = lineCache[key] {
            return (hit.line, hit.width, hit.ascent, hit.descent)
        }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        var line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        var width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        if let maxWidth, width > maxWidth {
            let ellipsisAttrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
            let ellipsis = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "…" as CFString, ellipsisAttrs as CFDictionary)!)
            if let truncated = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, ellipsis) {
                line = truncated
                width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            }
        }
        if lineCache.count > 192 { lineCache.removeAll(keepingCapacity: true) }
        lineCache[key] = CachedCTLine(line: line, width: width, ascent: ascent, descent: descent)
        return (line, width, ascent, descent)
    }

    private func drawCTLine(ctx: CGContext, line: CTLine, width: CGFloat, ascent: CGFloat, descent: CGFloat, center: CGPoint) {
        let baselineY = center.y + (ascent - descent) * 0.5
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: center.x - width * 0.5, y: baselineY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func drawFloatingNotes(ctx: CGContext, center: CGPoint, unit: CGFloat) {
        let tints: [(CGFloat, CGFloat, CGFloat)] = [
            (1.0, 0.83, 0.72),
            (1.0, 0.65, 0.76),
            (0.99, 0.78, 0.42)
        ]
        for note in notes where note.active {
            let p = note.age / note.lifetime
            let alpha = sin(min(1, max(0, p)) * .pi) * 0.88
            let sway = sin(p * .pi * 2.2 + note.phase) * 0.10
            let x = center.x + CGFloat(note.startX + note.driftX * p + sway) * unit * 1.65
            let y = center.y + CGFloat(note.startY - note.rise * p) * unit * 1.65
            let fontSize = max(12, unit * CGFloat(0.20 + p * 0.08))
            let rgb = tints[note.tintIndex % tints.count]
            let color = CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha)
            drawText(ctx: ctx, text: note.symbol, at: CGPoint(x: x, y: y), fontSize: fontSize, bold: true, color: color)
        }
    }

    private func drawPhotoMouth(ctx: CGContext, in box: CGRect) {
        guard let img = photoImage else {
            let card = CGPath(roundedRect: box, cornerWidth: 24, cornerHeight: 24, transform: nil)
            ctx.addPath(card)
            ctx.setFillColor(CGColor(red: 0.14, green: 0.09, blue: 0.18, alpha: 0.88))
            ctx.fillPath()
            ctx.addPath(card)
            ctx.setStrokeColor(CGColor(red: 1, green: 0.65, blue: 0.76, alpha: 0.35))
            ctx.setLineWidth(2)
            ctx.strokePath()
            drawText(ctx: ctx, text: "请先在主舞台「照片」中上传照片",
                     at: CGPoint(x: box.midX, y: box.midY),
                     fontSize: min(box.width, box.height) * 0.06, bold: false,
                     color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.75))
            return
        }

        let imgSize = CGSize(width: img.width, height: img.height)
        let fit = aspectFitRect(imageSize: imgSize, in: box.size)
        let frame = CGRect(x: box.minX + fit.minX, y: box.minY + fit.minY, width: fit.width, height: fit.height)
        let corner = min(28, min(frame.width, frame.height) * 0.07)

        drawRadialOrb(ctx: ctx, center: CGPoint(x: frame.midX, y: frame.midY),
                      radius: max(frame.width, frame.height) * 0.68,
                      inner: CGColor(red: 1.0, green: 0.65, blue: 0.76, alpha: 0.16 + smoothedEnergy * 0.14),
                      mid: CGColor(red: 0.48, green: 0.27, blue: 0.79, alpha: 0.06))

        let clipPath = CGPath(roundedRect: frame, cornerWidth: corner, cornerHeight: corner, transform: nil)
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()
        ctx.saveGState()
        ctx.translateBy(x: frame.minX, y: frame.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: frame.size))
        ctx.restoreGState()

        if photoPlacement.effectiveMouthStyle != .none {
            let mx = frame.minX + frame.width * CGFloat(photoPlacement.x)
            let my = frame.minY + frame.height * CGFloat(photoPlacement.y)
            let mouthUnit = min(frame.width, frame.height) * CGFloat(photoPlacement.scale)
            ctx.saveGState()
            ctx.translateBy(x: mx, y: my)
            ctx.rotate(by: CGFloat(photoPlacement.rotationDegrees) * .pi / 180.0)
            drawStyledPhotoMouth(ctx: ctx, style: photoPlacement.effectiveMouthStyle,
                                 rx: mouthUnit * 0.82, ry: mouthUnit * 0.72,
                                 inkWidth: max(1.8, mouthUnit * 0.072))
            ctx.restoreGState()
        }
        ctx.restoreGState()

        ctx.addPath(clipPath)
        ctx.setStrokeColor(CGColor(red: 1, green: 0.85, blue: 0.90, alpha: 0.24 + smoothedEnergy * 0.18))
        ctx.setLineWidth(2.2)
        ctx.strokePath()
    }

    private func drawStyledPhotoMouth(ctx: CGContext, style: PhotoMouthStyle, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat) {
        let ink = CGColor(red: 0.08, green: 0.06, blue: 0.08, alpha: 1)
        let o = CGFloat(min(1.0, max(0.0, mouthOpen)))
        let e = CGFloat(vowelE), r = CGFloat(vowelO)
        switch style {
        case .none:
            return
        case .classic:
            // Authentic opaque cartoon lips matching Stage / PhotoMouthEditorSheet (covers real photo mouth cleanly).
            let w = rx * (0.90 + e * 0.14 - r * 0.18)
            let lipThick = max(2.2, ry * (0.24 + (1.0 - o) * 0.08))
            let lipColor = CGColor(red: 0.95, green: 0.44, blue: 0.56, alpha: 1)
            let upperLipColor = CGColor(red: 0.90, green: 0.36, blue: 0.49, alpha: 1)
            let cavityColor = CGColor(red: 0.44, green: 0.08, blue: 0.14, alpha: 1)
            let tongueColor = CGColor(red: 0.95, green: 0.48, blue: 0.58, alpha: 1)
            if o < 0.045 {
                let closed = CGMutablePath()
                closed.move(to: CGPoint(x: -w, y: 0))
                closed.addQuadCurve(to: CGPoint(x: 0, y: -lipThick * 0.95), control: CGPoint(x: -w * 0.46, y: -lipThick * 1.15))
                closed.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w * 0.46, y: -lipThick * 1.15))
                closed.addQuadCurve(to: CGPoint(x: -w, y: 0), control: CGPoint(x: 0, y: lipThick * 1.45))
                closed.closeSubpath()
                ctx.addPath(closed)
                ctx.setFillColor(lipColor)
                ctx.fillPath()
                ctx.addPath(closed)
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(inkWidth * 0.78)
                ctx.setLineJoin(.round)
                ctx.strokePath()
                // Smile seam line
                ctx.move(to: CGPoint(x: -w * 0.86, y: 0))
                ctx.addQuadCurve(to: CGPoint(x: w * 0.86, y: 0), control: CGPoint(x: 0, y: lipThick * 0.34))
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(inkWidth * 0.62)
                ctx.setLineCap(.round)
                ctx.strokePath()
            } else {
                let topY = -ry * (0.22 + o * 0.24)
                let botY = ry * (0.24 + o * 0.76)
                let outer = CGMutablePath()
                outer.move(to: CGPoint(x: -w, y: topY + ry * 0.10))
                outer.addQuadCurve(to: CGPoint(x: w, y: topY + ry * 0.10), control: CGPoint(x: 0, y: topY - lipThick * 0.85))
                outer.addQuadCurve(to: CGPoint(x: -w, y: topY + ry * 0.10), control: CGPoint(x: 0, y: botY + lipThick * 0.95))
                outer.closeSubpath()
                ctx.addPath(outer)
                ctx.setFillColor(lipColor)
                ctx.fillPath()

                let inner = CGMutablePath()
                let iw = w * 0.78
                inner.move(to: CGPoint(x: -iw, y: topY + ry * 0.12))
                inner.addQuadCurve(to: CGPoint(x: iw, y: topY + ry * 0.12), control: CGPoint(x: 0, y: topY - ry * 0.04))
                inner.addQuadCurve(to: CGPoint(x: -iw, y: topY + ry * 0.12), control: CGPoint(x: 0, y: botY - lipThick * 0.10))
                inner.closeSubpath()
                ctx.saveGState()
                ctx.addPath(inner)
                ctx.setFillColor(cavityColor)
                ctx.fillPath()
                ctx.addPath(inner)
                ctx.clip()
                // Upper teeth band
                let teethH = ry * (0.20 + o * 0.10)
                ctx.setFillColor(CGColor(red: 1, green: 0.99, blue: 0.98, alpha: 1))
                ctx.fill(CGRect(x: -iw, y: topY - ry * 0.04, width: iw * 2, height: teethH))
                // Pink tongue
                let tW = iw * 1.12, tH = ry * (0.42 + o * 0.26)
                ctx.setFillColor(tongueColor)
                ctx.fillEllipse(in: CGRect(x: -tW * 0.5, y: botY - tH * 0.65, width: tW, height: tH))
                ctx.restoreGState()

                // Upper lip highlight tint & crisp outer contour
                let upper = CGMutablePath()
                upper.move(to: CGPoint(x: -w, y: topY + ry * 0.10))
                upper.addQuadCurve(to: CGPoint(x: w, y: topY + ry * 0.10), control: CGPoint(x: 0, y: topY - lipThick * 0.85))
                upper.addQuadCurve(to: CGPoint(x: -w, y: topY + ry * 0.10), control: CGPoint(x: 0, y: topY + ry * 0.04))
                upper.closeSubpath()
                ctx.addPath(upper)
                ctx.setFillColor(upperLipColor)
                ctx.fillPath()

                ctx.addPath(outer)
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(inkWidth * 0.80)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }
        case .chick:
            let w = rx * (0.66 + e * 0.12 - r * 0.10)
            let upperPeakY = -ry * (0.44 + o * 0.34)
            let lowerTipY = ry * (0.36 + o * 0.54)
            let seamY = -ry * (0.04 + o * 0.08)
            if o > 0.045 {
                let inner = CGMutablePath()
                inner.move(to: CGPoint(x: -w * 0.88, y: seamY))
                inner.addQuadCurve(to: CGPoint(x: w * 0.88, y: seamY), control: CGPoint(x: 0, y: seamY - ry * o * 0.24))
                inner.addQuadCurve(to: CGPoint(x: 0, y: lowerTipY * 0.86), control: CGPoint(x: w * 0.52, y: lowerTipY * 0.52))
                inner.addQuadCurve(to: CGPoint(x: -w * 0.88, y: seamY), control: CGPoint(x: -w * 0.52, y: lowerTipY * 0.52))
                inner.closeSubpath()
                ctx.addPath(inner)
                ctx.setFillColor(CGColor(red: 0.56, green: 0.12, blue: 0.18, alpha: 1))
                ctx.fillPath()
                let tW = w * 0.72, tH = ry * (0.28 + o * 0.26)
                ctx.setFillColor(CGColor(red: 0.96, green: 0.49, blue: 0.57, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.5, y: lowerTipY * 0.44 - tH * 0.4, width: tW, height: tH))
            }
            let lower = CGMutablePath()
            lower.move(to: CGPoint(x: -w * 0.82, y: seamY + ry * o * 0.08))
            lower.addQuadCurve(to: CGPoint(x: 0, y: lowerTipY), control: CGPoint(x: -w * 0.48, y: lowerTipY * 0.78))
            lower.addQuadCurve(to: CGPoint(x: w * 0.82, y: seamY + ry * o * 0.08), control: CGPoint(x: w * 0.48, y: lowerTipY * 0.78))
            lower.addQuadCurve(to: CGPoint(x: -w * 0.82, y: seamY + ry * o * 0.08), control: CGPoint(x: 0, y: seamY + ry * (0.14 + o * 0.34)))
            lower.closeSubpath()
            ctx.addPath(lower); ctx.setFillColor(CGColor(red: 0.96, green: 0.62, blue: 0.06, alpha: 1)); ctx.fillPath()
            ctx.addPath(lower); ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.78); ctx.setLineJoin(.round); ctx.strokePath()

            let upper = CGMutablePath()
            upper.move(to: CGPoint(x: -w, y: seamY))
            upper.addQuadCurve(to: CGPoint(x: 0, y: upperPeakY), control: CGPoint(x: -w * 0.48, y: upperPeakY * 0.62))
            upper.addQuadCurve(to: CGPoint(x: w, y: seamY), control: CGPoint(x: w * 0.48, y: upperPeakY * 0.62))
            upper.addQuadCurve(to: CGPoint(x: -w, y: seamY), control: CGPoint(x: 0, y: seamY + ry * (0.16 - o * 0.24)))
            upper.closeSubpath()
            ctx.addPath(upper); ctx.setFillColor(CGColor(red: 1.0, green: 0.80, blue: 0.18, alpha: 1)); ctx.fillPath()
            ctx.addPath(upper); ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.84); ctx.setLineJoin(.round); ctx.strokePath()
        case .cat:
            let cocoaInk = CGColor(red: 0.27, green: 0.16, blue: 0.21, alpha: 1)
            let w = rx * (0.86 + e * 0.08 - r * 0.12)
            let noseY = -ry * 0.34, mouthTopY = -ry * 0.04, mouthBotY = ry * (0.20 + o * 0.72)
            ctx.setFillColor(CGColor(red: 1.0, green: 0.58, blue: 0.73, alpha: 0.46))
            for s in [CGFloat(-1), CGFloat(1)] {
                ctx.fillEllipse(in: CGRect(x: s * w * 0.84 - w * 0.23, y: mouthTopY - ry * 0.16, width: w * 0.46, height: ry * 0.32))
            }
            if o > 0.045 {
                let cavW = w * (0.52 - r * 0.10)
                let cav = CGMutablePath()
                cav.move(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.02))
                cav.addLine(to: CGPoint(x: cavW, y: mouthTopY + ry * 0.02))
                cav.addCurve(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.02),
                             control1: CGPoint(x: cavW * 0.92, y: mouthBotY + ry * 0.08),
                             control2: CGPoint(x: -cavW * 0.92, y: mouthBotY + ry * 0.08))
                cav.closeSubpath()
                ctx.addPath(cav); ctx.setFillColor(CGColor(red: 0.56, green: 0.14, blue: 0.27, alpha: 1)); ctx.fillPath()
                ctx.saveGState(); ctx.addPath(cav); ctx.clip()
                let tW = cavW * 1.32, tH = max(ry * 0.36, (mouthBotY - mouthTopY) * 0.66), tTop = mouthBotY - tH * 0.54
                ctx.setFillColor(CGColor(red: 1.0, green: 0.54, blue: 0.68, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.52, y: tTop, width: tW * 0.62, height: tH))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.10, y: tTop, width: tW * 0.62, height: tH))
                ctx.setFillColor(CGColor(red: 1.0, green: 0.82, blue: 0.88, alpha: 0.68))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.22, y: tTop + tH * 0.14, width: tW * 0.30, height: tH * 0.20))
                if o > 0.16 {
                    let fx = cavW * 0.44, fy = mouthTopY + ry * 0.12, fw = w * 0.085, fh = ry * (0.10 + o * 0.05)
                    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
                    ctx.move(to: CGPoint(x: fx - fw, y: fy))
                    ctx.addQuadCurve(to: CGPoint(x: fx + fw, y: fy), control: CGPoint(x: fx, y: fy + fh * 1.75))
                    ctx.closePath(); ctx.fillPath()
                }
                ctx.restoreGState()
                ctx.setStrokeColor(cocoaInk); ctx.setLineWidth(inkWidth * 0.62); ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.06))
                ctx.addCurve(to: CGPoint(x: cavW, y: mouthTopY + ry * 0.06),
                             control1: CGPoint(x: -cavW * 0.86, y: mouthBotY + ry * 0.07),
                             control2: CGPoint(x: cavW * 0.86, y: mouthBotY + ry * 0.07))
                ctx.strokePath()
            }
            let puffW = w * 0.54, puffH = ry * 0.48
            for s in [CGFloat(-1), CGFloat(1)] {
                let px = s * w * 0.31, py = mouthTopY - ry * 0.08
                ctx.setFillColor(CGColor(red: 1.0, green: 0.978, blue: 0.962, alpha: 0.98))
                ctx.fillEllipse(in: CGRect(x: px - puffW * 0.52, y: py - puffH * 0.52, width: puffW * 1.04, height: puffH * 1.04))
                ctx.setFillColor(CGColor(red: 1.0, green: 0.89, blue: 0.86, alpha: 0.50))
                ctx.fillEllipse(in: CGRect(x: px - puffW * 0.38, y: py + puffH * 0.06, width: puffW * 0.76, height: puffH * 0.36))
            }
            ctx.setFillColor(CGColor(red: 1.0, green: 0.978, blue: 0.962, alpha: 0.98))
            ctx.fillEllipse(in: CGRect(x: -w * 0.34, y: noseY - ry * 0.14, width: w * 0.68, height: ry * 0.44))
            ctx.setStrokeColor(cocoaInk); ctx.setLineWidth(inkWidth * 0.68); ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: -w * 0.68, y: mouthTopY - ry * 0.04))
            ctx.addCurve(to: CGPoint(x: 0, y: mouthTopY - ry * 0.07),
                         control1: CGPoint(x: -w * 0.56, y: mouthTopY + ry * 0.26),
                         control2: CGPoint(x: -w * 0.12, y: mouthTopY + ry * 0.25))
            ctx.addCurve(to: CGPoint(x: w * 0.68, y: mouthTopY - ry * 0.04),
                         control1: CGPoint(x: w * 0.12, y: mouthTopY + ry * 0.25),
                         control2: CGPoint(x: w * 0.56, y: mouthTopY + ry * 0.26))
            ctx.strokePath()
            ctx.setLineWidth(inkWidth * 0.54)
            ctx.move(to: CGPoint(x: 0, y: noseY + ry * 0.12)); ctx.addLine(to: CGPoint(x: 0, y: mouthTopY - ry * 0.07)); ctx.strokePath()
            ctx.setFillColor(CGColor(red: 0.42, green: 0.24, blue: 0.30, alpha: 0.38))
            for s in [CGFloat(-1), CGFloat(1)] {
                ctx.fillEllipse(in: CGRect(x: s * w * 0.42 - ry * 0.025, y: mouthTopY - ry * 0.11, width: ry * 0.05, height: ry * 0.05))
                ctx.fillEllipse(in: CGRect(x: s * w * 0.54 - ry * 0.022, y: mouthTopY - ry * 0.05, width: ry * 0.044, height: ry * 0.044))
            }
            ctx.setStrokeColor(CGColor(red: 0.32, green: 0.20, blue: 0.25, alpha: 0.58))
            ctx.setLineWidth(max(1.0, inkWidth * 0.30))
            for s in [CGFloat(-1), CGFloat(1)] {
                for idx in 0..<2 {
                    let yOff = mouthTopY - ry * (0.14 - CGFloat(idx) * 0.16)
                    ctx.move(to: CGPoint(x: s * w * 0.80, y: yOff))
                    ctx.addQuadCurve(to: CGPoint(x: s * w * 1.18, y: yOff + CGFloat(idx == 0 ? -0.10 : 0.06) * ry),
                                     control: CGPoint(x: s * w * 1.00, y: yOff - ry * 0.05))
                }
            }
            ctx.strokePath()
            let nw = rx * 0.21, nh = ry * 0.16
            let nose = CGMutablePath()
            nose.move(to: CGPoint(x: -nw, y: noseY - nh * 0.18))
            nose.addCurve(to: CGPoint(x: nw, y: noseY - nh * 0.18), control1: CGPoint(x: -nw * 0.65, y: noseY - nh * 0.84), control2: CGPoint(x: nw * 0.65, y: noseY - nh * 0.84))
            nose.addCurve(to: CGPoint(x: 0, y: noseY + nh * 0.72), control1: CGPoint(x: nw * 1.02, y: noseY + nh * 0.30), control2: CGPoint(x: nw * 0.38, y: noseY + nh * 0.72))
            nose.addCurve(to: CGPoint(x: -nw, y: noseY - nh * 0.18), control1: CGPoint(x: -nw * 0.38, y: noseY + nh * 0.72), control2: CGPoint(x: -nw * 1.02, y: noseY + nh * 0.30))
            nose.closeSubpath()
            ctx.addPath(nose); ctx.setFillColor(CGColor(red: 1.0, green: 0.56, blue: 0.73, alpha: 1)); ctx.fillPath()
            ctx.addPath(nose); ctx.setStrokeColor(cocoaInk); ctx.setLineWidth(inkWidth * 0.44); ctx.strokePath()
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.86))
            ctx.fillEllipse(in: CGRect(x: -nw * 0.50, y: noseY - nh * 0.42, width: nw * 0.42, height: nh * 0.32))
        case .dog:
            let w = rx * (0.94 + e * 0.10 - r * 0.12)
            let noseY = -ry * 0.44, lipY = -ry * 0.02, jawY = ry * (0.20 + o * 0.66)
            if o > 0.045 {
                let cav = CGMutablePath()
                cav.move(to: CGPoint(x: -w * 0.76, y: lipY))
                cav.addQuadCurve(to: CGPoint(x: 0, y: lipY - ry * 0.04), control: CGPoint(x: -w * 0.38, y: lipY + ry * 0.18))
                cav.addQuadCurve(to: CGPoint(x: w * 0.76, y: lipY), control: CGPoint(x: w * 0.38, y: lipY + ry * 0.18))
                cav.addCurve(to: CGPoint(x: -w * 0.76, y: lipY), control1: CGPoint(x: w * 0.66, y: jawY), control2: CGPoint(x: -w * 0.66, y: jawY))
                cav.closeSubpath()
                ctx.addPath(cav); ctx.setFillColor(CGColor(red: 0.28, green: 0.07, blue: 0.12, alpha: 1)); ctx.fillPath()
                ctx.addPath(cav); ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.78); ctx.strokePath()
                let tW = w * 0.56, tTop = lipY + ry * 0.14, tBot = jawY + ry * (0.26 + o * 0.32)
                let tongue = CGMutablePath()
                tongue.move(to: CGPoint(x: -tW * 0.5, y: tTop))
                tongue.addLine(to: CGPoint(x: -tW * 0.48, y: tBot - tW * 0.45))
                tongue.addCurve(to: CGPoint(x: tW * 0.48, y: tBot - tW * 0.45),
                                control1: CGPoint(x: -tW * 0.48, y: tBot + ry * 0.08),
                                control2: CGPoint(x: tW * 0.48, y: tBot + ry * 0.08))
                tongue.addLine(to: CGPoint(x: tW * 0.5, y: tTop)); tongue.closeSubpath()
                ctx.addPath(tongue); ctx.setFillColor(CGColor(red: 1.0, green: 0.43, blue: 0.56, alpha: 1)); ctx.fillPath()
                ctx.addPath(tongue); ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.64); ctx.strokePath()
            }
            ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.92); ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: -w * 0.88, y: lipY - ry * 0.08))
            ctx.addQuadCurve(to: CGPoint(x: 0, y: lipY - ry * 0.06), control: CGPoint(x: -w * 0.46, y: lipY + ry * 0.30))
            ctx.addQuadCurve(to: CGPoint(x: w * 0.88, y: lipY - ry * 0.08), control: CGPoint(x: w * 0.46, y: lipY + ry * 0.30))
            ctx.strokePath()
            ctx.setLineWidth(inkWidth * 0.72)
            ctx.move(to: CGPoint(x: 0, y: noseY + ry * 0.20)); ctx.addLine(to: CGPoint(x: 0, y: lipY - ry * 0.06)); ctx.strokePath()
            let nw = rx * 0.38, nh = ry * 0.28
            let noseP = CGPath(roundedRect: CGRect(x: -nw, y: noseY - nh * 0.55, width: nw * 2, height: nh * 1.1),
                               cornerWidth: nh * 0.52, cornerHeight: nh * 0.52, transform: nil)
            ctx.addPath(noseP); ctx.setFillColor(CGColor(red: 0.13, green: 0.10, blue: 0.12, alpha: 1)); ctx.fillPath()
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.65))
            ctx.fillEllipse(in: CGRect(x: -nw * 0.52, y: noseY - nh * 0.38, width: nw * 0.58, height: nh * 0.30))
        case .duck:
            let cocoaInk = CGColor(red: 0.32, green: 0.16, blue: 0.06, alpha: 1)
            let cs = CGColorSpaceCreateDeviceRGB()
            let w = rx * (0.94 + e * 0.08 - r * 0.14)
            let upperTop = -ry * (0.44 + o * 0.10), seamY = ry * (0.04 - o * 0.06), lowerBot = ry * (0.42 + o * 0.54)
            ctx.setFillColor(CGColor(red: 1.0, green: 0.54, blue: 0.66, alpha: 0.44))
            for s in [CGFloat(-1), CGFloat(1)] {
                ctx.fillEllipse(in: CGRect(x: s * w * 0.96 - w * 0.20, y: seamY - ry * 0.16, width: w * 0.40, height: ry * 0.30))
            }
            let lowerW = w * 0.76
            let lower = CGMutablePath()
            lower.move(to: CGPoint(x: -lowerW, y: seamY - ry * 0.04))
            lower.addCurve(to: CGPoint(x: 0, y: lowerBot), control1: CGPoint(x: -lowerW * 1.04, y: lowerBot * 0.72), control2: CGPoint(x: -lowerW * 0.48, y: lowerBot))
            lower.addCurve(to: CGPoint(x: lowerW, y: seamY - ry * 0.04), control1: CGPoint(x: lowerW * 0.48, y: lowerBot), control2: CGPoint(x: lowerW * 1.04, y: lowerBot * 0.72))
            lower.closeSubpath()
            ctx.saveGState(); ctx.addPath(lower); ctx.clip()
            if let lGrad = CGGradient(colorsSpace: cs, colors: [CGColor(red: 1.0, green: 0.70, blue: 0.18, alpha: 1), CGColor(red: 0.96, green: 0.54, blue: 0.08, alpha: 1)] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(lGrad, start: CGPoint(x: 0, y: seamY), end: CGPoint(x: 0, y: lowerBot), options: [])
            }
            ctx.restoreGState()
            ctx.addPath(lower); ctx.setStrokeColor(cocoaInk); ctx.setLineWidth(inkWidth * 0.68); ctx.setLineJoin(.round); ctx.strokePath()
            if o > 0.045 {
                let inW = lowerW * 0.80, inBot = lowerBot - ry * 0.14
                let inner = CGMutablePath()
                inner.move(to: CGPoint(x: -inW, y: seamY)); inner.addLine(to: CGPoint(x: inW, y: seamY))
                inner.addCurve(to: CGPoint(x: 0, y: inBot), control1: CGPoint(x: inW * 0.94, y: inBot * 0.76), control2: CGPoint(x: inW * 0.44, y: inBot))
                inner.addCurve(to: CGPoint(x: -inW, y: seamY), control1: CGPoint(x: -inW * 0.44, y: inBot), control2: CGPoint(x: -inW * 0.94, y: inBot * 0.76))
                inner.closeSubpath()
                ctx.addPath(inner); ctx.setFillColor(CGColor(red: 0.68, green: 0.16, blue: 0.25, alpha: 1)); ctx.fillPath()
                ctx.saveGState(); ctx.addPath(inner); ctx.clip()
                let tW = inW * 1.24, tH = max(ry * 0.28, (inBot - seamY) * 0.58), tTop = inBot - tH * 0.62
                ctx.setFillColor(CGColor(red: 1.0, green: 0.54, blue: 0.60, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.50, y: tTop, width: tW * 0.62, height: tH))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.12, y: tTop, width: tW * 0.62, height: tH))
                ctx.setFillColor(CGColor(red: 1.0, green: 0.82, blue: 0.84, alpha: 0.58))
                ctx.fillEllipse(in: CGRect(x: -tW * 0.18, y: tTop + tH * 0.16, width: tW * 0.28, height: tH * 0.20))
                ctx.restoreGState()
            }
            let cheekY = seamY - ry * 0.08, midBotY = seamY + ry * (0.14 - o * 0.08), sideDipY = seamY + ry * (0.12 - o * 0.04)
            let upper = CGMutablePath()
            upper.move(to: CGPoint(x: 0, y: upperTop))
            upper.addCurve(to: CGPoint(x: w, y: cheekY), control1: CGPoint(x: w * 0.48, y: upperTop), control2: CGPoint(x: w * 1.04, y: upperTop * 0.62))
            upper.addCurve(to: CGPoint(x: w * 0.44, y: sideDipY), control1: CGPoint(x: w * 0.98, y: sideDipY + ry * 0.04), control2: CGPoint(x: w * 0.68, y: sideDipY + ry * 0.04))
            upper.addCurve(to: CGPoint(x: 0, y: midBotY), control1: CGPoint(x: w * 0.26, y: sideDipY - ry * 0.02), control2: CGPoint(x: w * 0.14, y: midBotY))
            upper.addCurve(to: CGPoint(x: -w * 0.44, y: sideDipY), control1: CGPoint(x: -w * 0.14, y: midBotY), control2: CGPoint(x: -w * 0.26, y: sideDipY - ry * 0.02))
            upper.addCurve(to: CGPoint(x: -w, y: cheekY), control1: CGPoint(x: -w * 0.68, y: sideDipY + ry * 0.04), control2: CGPoint(x: -w * 0.98, y: sideDipY + ry * 0.04))
            upper.addCurve(to: CGPoint(x: 0, y: upperTop), control1: CGPoint(x: -w * 1.04, y: upperTop * 0.62), control2: CGPoint(x: -w * 0.48, y: upperTop))
            upper.closeSubpath()
            ctx.saveGState(); ctx.addPath(upper); ctx.clip()
            if let uGrad = CGGradient(colorsSpace: cs, colors: [CGColor(red: 1.0, green: 0.86, blue: 0.34, alpha: 1), CGColor(red: 1.0, green: 0.70, blue: 0.16, alpha: 1), CGColor(red: 0.98, green: 0.56, blue: 0.10, alpha: 1)] as CFArray, locations: [0, 0.55, 1]) {
                ctx.drawLinearGradient(uGrad, start: CGPoint(x: 0, y: upperTop), end: CGPoint(x: 0, y: midBotY + ry * 0.05), options: [])
            }
            ctx.restoreGState()
            ctx.addPath(upper); ctx.setStrokeColor(cocoaInk); ctx.setLineWidth(inkWidth * 0.72); ctx.setLineCap(.round); ctx.setLineJoin(.round); ctx.strokePath()
            ctx.setFillColor(CGColor(red: 0.66, green: 0.28, blue: 0.04, alpha: 0.55))
            for s in [CGFloat(-1), CGFloat(1)] {
                ctx.saveGState(); ctx.translateBy(x: s * w * 0.16, y: upperTop * 0.38); ctx.rotate(by: s * -0.25)
                ctx.fillEllipse(in: CGRect(x: -w * 0.032, y: -ry * 0.042, width: w * 0.064, height: ry * 0.084))
                ctx.restoreGState()
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.66))
            ctx.saveGState(); ctx.translateBy(x: -w * 0.42, y: upperTop * 0.42); ctx.rotate(by: -0.34)
            ctx.fillEllipse(in: CGRect(x: -w * 0.16, y: -ry * 0.065, width: w * 0.32, height: ry * 0.13))
            ctx.restoreGState()
            ctx.fillEllipse(in: CGRect(x: -w * 0.14, y: upperTop * 0.74, width: w * 0.09, height: ry * 0.085))
            if o < 0.35 {
                ctx.setFillColor(CGColor(red: 1.0, green: 0.95, blue: 0.75, alpha: 0.45 * (1 - o / 0.35)))
                ctx.fillEllipse(in: CGRect(x: -w * 0.20, y: lowerBot - ry * 0.22, width: w * 0.40, height: ry * 0.09))
            }
        case .mutant:
            let baseR = min(rx, ry) * (0.64 + o * 0.54)
            let petals = 5
            let skinDark = CGColor(red: 0.26, green: 0.08, blue: 0.14, alpha: 1)
            let fleshCrimson = CGColor(red: 0.64, green: 0.09, blue: 0.17, alpha: 1)
            let abyss = CGColor(red: 0.08, green: 0.01, blue: 0.04, alpha: 1)
            let fangIvory = CGColor(red: 0.95, green: 0.92, blue: 0.84, alpha: 1)
            if o < 0.045 {
                let rRect = CGRect(x: -baseR * 0.88, y: -baseR * 0.88, width: baseR * 1.76, height: baseR * 1.76)
                ctx.setFillColor(skinDark); ctx.fillEllipse(in: rRect)
                ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.82); ctx.setLineCap(.round)
                for i in 0..<petals {
                    let ang = CGFloat(i) * (.pi * 2.0 / CGFloat(petals)) - .pi * 0.5
                    ctx.move(to: .zero); ctx.addLine(to: CGPoint(x: cos(ang) * baseR * 0.82, y: sin(ang) * baseR * 0.82))
                }
                ctx.strokePath()
                ctx.setFillColor(fleshCrimson)
                ctx.fillEllipse(in: CGRect(x: -baseR * 0.16, y: -baseR * 0.16, width: baseR * 0.32, height: baseR * 0.32))
                return
            }
            let petalReach = baseR * (1.02 + o * 0.42)
            let petalSpread = (.pi / CGFloat(petals)) * (0.86 + o * 0.10)
            for i in 0..<petals {
                let ang = CGFloat(i) * (.pi * 2.0 / CGFloat(petals)) - .pi * 0.5
                let leftA = ang - petalSpread, rightA = ang + petalSpread
                let tip = CGPoint(x: cos(ang) * petalReach, y: sin(ang) * petalReach)
                let pL = CGPoint(x: cos(leftA) * baseR * 0.62, y: sin(leftA) * baseR * 0.62)
                let pR = CGPoint(x: cos(rightA) * baseR * 0.62, y: sin(rightA) * baseR * 0.62)
                let outer = CGMutablePath()
                outer.move(to: .zero); outer.addLine(to: pL)
                outer.addQuadCurve(to: tip, control: CGPoint(x: cos(ang - petalSpread * 0.62) * petalReach * 0.86, y: sin(ang - petalSpread * 0.62) * petalReach * 0.86))
                outer.addQuadCurve(to: pR, control: CGPoint(x: cos(ang + petalSpread * 0.62) * petalReach * 0.86, y: sin(ang + petalSpread * 0.62) * petalReach * 0.86))
                outer.closeSubpath()
                ctx.addPath(outer); ctx.setFillColor(skinDark); ctx.fillPath()
                ctx.addPath(outer); ctx.setStrokeColor(ink); ctx.setLineWidth(inkWidth * 0.72); ctx.strokePath()

                let inner = CGMutablePath()
                let inTip = CGPoint(x: cos(ang) * petalReach * 0.82, y: sin(ang) * petalReach * 0.82)
                inner.move(to: .zero)
                inner.addLine(to: CGPoint(x: cos(leftA) * baseR * 0.50, y: sin(leftA) * baseR * 0.50))
                inner.addQuadCurve(to: inTip, control: CGPoint(x: cos(ang - petalSpread * 0.46) * petalReach * 0.68, y: sin(ang - petalSpread * 0.46) * petalReach * 0.68))
                inner.addQuadCurve(to: CGPoint(x: cos(rightA) * baseR * 0.50, y: sin(rightA) * baseR * 0.50), control: CGPoint(x: cos(ang + petalSpread * 0.46) * petalReach * 0.68, y: sin(ang + petalSpread * 0.46) * petalReach * 0.68))
                inner.closeSubpath()
                ctx.addPath(inner); ctx.setFillColor(fleshCrimson); ctx.fillPath()

                for fIdx in [-1, 0, 1] {
                    let fa = ang + CGFloat(fIdx) * petalSpread * 0.36
                    let baseDist = petalReach * (fIdx == 0 ? 0.68 : 0.54)
                    let fangLen = baseR * (fIdx == 0 ? 0.30 : 0.24) * (0.75 + o * 0.35)
                    let perp = fa + .pi * 0.5, hw = baseR * 0.085
                    let bx = cos(fa) * baseDist, by = sin(fa) * baseDist
                    ctx.move(to: CGPoint(x: bx + cos(perp) * hw, y: by + sin(perp) * hw))
                    ctx.addLine(to: CGPoint(x: bx - cos(fa) * fangLen, y: by - sin(fa) * fangLen))
                    ctx.addLine(to: CGPoint(x: bx - cos(perp) * hw, y: by - sin(perp) * hw))
                    ctx.closePath(); ctx.setFillColor(fangIvory); ctx.fillPath()
                }
            }
            let coreR = baseR * (0.44 + o * 0.14)
            ctx.setFillColor(abyss); ctx.fillEllipse(in: CGRect(x: -coreR, y: -coreR, width: coreR * 2, height: coreR * 2))
            if o > 0.24 {
                let tendrilLen = coreR * (0.55 + o * 0.95)
                let sway = (e - r) * coreR * 0.45
                ctx.setStrokeColor(CGColor(red: 0.96, green: 0.20, blue: 0.34, alpha: 1))
                ctx.setLineWidth(max(2.0, coreR * 0.26)); ctx.setLineCap(.round)
                ctx.move(to: .zero)
                ctx.addQuadCurve(to: CGPoint(x: sway, y: tendrilLen), control: CGPoint(x: -sway * 0.6, y: tendrilLen * 0.55))
                ctx.strokePath()
            }
        }
    }

    private func drawLyricsBlock(ctx: CGContext, songTime: Double, songDuration: Double,
                                 centerX: CGFloat? = nil, centerY: CGFloat, maxWidth: CGFloat) {
        let cx = centerX ?? size.width * 0.5
        let baseScale = min(size.width, size.height)
        let activeFontSize = max(24, min(42, baseScale * 0.048))
        let sideFontSize = activeFontSize * 0.66
        let lineSpacing = activeFontSize * 1.65

        let currentIdx = lyrics.index(at: songTime)
        let activeLine = currentIdx.map { lyrics.lines[$0] } ?? lyrics.lines.first
        let prevText = currentIdx.flatMap { $0 > 0 ? lyrics.lines[$0 - 1].text : nil } ?? ""
        let currText = activeLine?.text ?? ""
        let nextText = currentIdx.map { $0 + 1 < lyrics.lines.count ? lyrics.lines[$0 + 1].text : "" }
            ?? (lyrics.lines.count > 1 ? lyrics.lines[1].text : "")
        let progress = currentIdx.map { lyrics.lineProgress(at: songTime, lineIndex: $0, songDuration: songDuration) } ?? 0

        let phoneticLines: [(text: String, isRomaji: Bool)] = {
            guard options.showPhonetics, let line = activeLine, !line.text.isEmpty else { return [] }
            var list: [(String, Bool)] = []
            if let r = line.romaji, !r.isEmpty { list.append((r, true)) }
            if let s = line.secondaryText, !s.isEmpty { list.append((s, false)) }
            return list
        }()

        let phoneticFontSize = activeFontSize * 0.88
        let phoneticStep = phoneticFontSize * 1.24
        let blockShiftUp: CGFloat = phoneticLines.isEmpty ? 0 : CGFloat(phoneticLines.count) * phoneticStep * 0.42
        let rawActiveY = centerY - blockShiftUp
        let rawNextY = rawActiveY + CGFloat(phoneticLines.count) * phoneticStep + lineSpacing * 0.92
        // Keep the next lyric line safely above the bottom progress bar (at 0.935 * height)
        let maxNextY = size.height * 0.905 - sideFontSize * 0.6
        let overflowY = max(0, rawNextY - maxNextY)
        let activeY = rawActiveY - overflowY
        let prevY = activeY - lineSpacing
        let nextY = rawNextY - overflowY

        if !prevText.isEmpty {
            drawWrappedText(ctx: ctx, text: prevText, center: CGPoint(x: cx, y: prevY),
                            maxWidth: maxWidth, fontSize: sideFontSize, bold: false,
                            color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.36))
        }
        if !currText.isEmpty {
            drawKaraokeLine(ctx: ctx, text: currText, center: CGPoint(x: cx, y: activeY),
                            maxWidth: maxWidth, fontSize: activeFontSize, progress: progress)
            for (idx, p) in phoneticLines.enumerated() {
                let py = activeY + CGFloat(idx + 1) * phoneticStep
                let color = p.isRomaji
                    ? CGColor(red: 0.74, green: 0.60, blue: 1.0, alpha: 0.95)
                    : CGColor(red: 1, green: 1, blue: 1, alpha: 0.86)
                drawWrappedText(ctx: ctx, text: p.text, center: CGPoint(x: cx, y: py),
                                maxWidth: maxWidth, fontSize: phoneticFontSize, bold: false,
                                color: color)
            }
        }
        if !nextText.isEmpty {
            drawWrappedText(ctx: ctx, text: nextText, center: CGPoint(x: cx, y: nextY),
                            maxWidth: maxWidth, fontSize: sideFontSize, bold: false,
                            color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.46))
        }
    }

    private func drawKaraokeLine(ctx: CGContext, text: String, center: CGPoint, maxWidth: CGFloat, fontSize: CGFloat, progress: Double) {
        let font = ctFont(size: fontSize, bold: true)
        let baseColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.42)
        let (baseLine, width, ascent, descent) = makeCTLine(text: text, font: font, color: baseColor, maxWidth: maxWidth)
        drawCTLine(ctx: ctx, line: baseLine, width: width, ascent: ascent, descent: descent, center: center)

        let sweepWidth = width * CGFloat(min(1, max(0, progress)))
        if sweepWidth > 1 {
            let glowKey = "\(text)|\(Int((fontSize * 10).rounded()))|\(Int(maxWidth.rounded()))"
            let cachedGlow: CachedGlowLine?
            if let hit = glowLineCache[glowKey] {
                cachedGlow = hit
            } else {
                let glowColor = CGColor(red: 1.0, green: 0.90, blue: 0.80, alpha: 1.0)
                let (glowLine, gW, gAsc, gDesc) = makeCTLine(text: text, font: font, color: glowColor, maxWidth: maxWidth)
                let pad: CGFloat = 18
                let imgW = max(1, Int(ceil(gW + pad * 2)))
                let imgH = max(1, Int(ceil(gAsc + gDesc + pad * 2)))
                let cs = CGColorSpaceCreateDeviceRGB()
                let bi = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                if let gCtx = CGContext(data: nil, width: imgW, height: imgH, bitsPerComponent: 8, bytesPerRow: imgW * 4, space: cs, bitmapInfo: bi) {
                    gCtx.translateBy(x: 0, y: CGFloat(imgH))
                    gCtx.scaleBy(x: 1, y: -1)
                    gCtx.setShadow(offset: .zero, blur: 10, color: CGColor(red: 1.0, green: 0.65, blue: 0.76, alpha: 0.68))
                    drawCTLine(ctx: gCtx, line: glowLine, width: gW, ascent: gAsc, descent: gDesc,
                               center: CGPoint(x: CGFloat(imgW) * 0.5, y: CGFloat(imgH) * 0.5))
                    if let cg = gCtx.makeImage() {
                        let entry = CachedGlowLine(image: cg, width: gW, ascent: gAsc, descent: gDesc, pad: pad)
                        if glowLineCache.count > 48 { glowLineCache.removeAll(keepingCapacity: true) }
                        glowLineCache[glowKey] = entry
                        cachedGlow = entry
                    } else {
                        cachedGlow = nil
                    }
                } else {
                    cachedGlow = nil
                }
            }

            if let g = cachedGlow {
                let imgW = CGFloat(g.image.width)
                let imgH = CGFloat(g.image.height)
                let clipRect = CGRect(x: center.x - g.width * 0.5 - g.pad,
                                      y: center.y - imgH * 0.5,
                                      width: sweepWidth + g.pad + 4,
                                      height: imgH)
                let drawRect = CGRect(x: center.x - imgW * 0.5, y: center.y - imgH * 0.5, width: imgW, height: imgH)
                ctx.saveGState()
                ctx.clip(to: clipRect)
                ctx.translateBy(x: 0, y: drawRect.minY + drawRect.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.interpolationQuality = .none
                ctx.draw(g.image, in: drawRect)
                ctx.restoreGState()
            }
        }
    }

    private func drawWrappedText(ctx: CGContext, text: String, center: CGPoint, maxWidth: CGFloat, fontSize: CGFloat, bold: Bool, color: CGColor) {
        let font = ctFont(size: fontSize, bold: bold)
        let (line, width, ascent, descent) = makeCTLine(text: text, font: font, color: color, maxWidth: maxWidth)
        drawCTLine(ctx: ctx, line: line, width: width, ascent: ascent, descent: descent, center: center)
    }

    private func drawText(ctx: CGContext, text: String, at point: CGPoint, fontSize: CGFloat, bold: Bool, color: CGColor) {
        let font = ctFont(size: fontSize, bold: bold)
        let (line, width, ascent, descent) = makeCTLine(text: text, font: font, color: color, maxWidth: nil)
        drawCTLine(ctx: ctx, line: line, width: width, ascent: ascent, descent: descent, center: point)
    }

    private func drawStaticHeaderAndWatermark(ctx: CGContext) {
        let padX = size.width * 0.06
        let topY = size.height * 0.065
        let titleFontSize = max(18, min(30, min(size.width, size.height) * 0.034))
        let subFontSize = titleFontSize * 0.65

        if options.showTitle {
            drawWrappedText(ctx: ctx, text: options.songTitle,
                            center: CGPoint(x: size.width * 0.5, y: topY),
                            maxWidth: size.width - padX * 2,
                            fontSize: titleFontSize, bold: true,
                            color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
            if !options.subtitle.isEmpty {
                drawWrappedText(ctx: ctx, text: options.subtitle,
                                center: CGPoint(x: size.width * 0.5, y: topY + titleFontSize * 1.15),
                                maxWidth: size.width - padX * 2,
                                fontSize: subFontSize, bold: false,
                                color: CGColor(red: 1, green: 0.83, blue: 0.72, alpha: 0.72))
            }
        }
        if options.showWatermark {
            drawText(ctx: ctx, text: "♪ KTake",
                     at: CGPoint(x: size.width * 0.5, y: size.height * 0.965),
                     fontSize: max(12, titleFontSize * 0.52), bold: false,
                     color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.45))
        }
    }

    private func drawHeaderAndProgress(ctx: CGContext, progress: Double) {
        // When rendering `.originalVideo`, the live video frame replaces `staticBackdrop`,
        // so always draw the title header (if enabled) and watermark on top of the video frame.
        if staticBackdrop == nil || options.visualStyle == .originalVideo {
            drawStaticHeaderAndWatermark(ctx: ctx)
        }
    }

    /// Draws the brief, restrained KTake icon + GitHub URL outro end-card over the current frame.
    func drawOutroOverlay(into ctx: CGContext, progress: Double) {
        let p = min(1.0, max(0.0, progress))
        let bgIn = min(1.0, p / 0.24)
        let bgAlpha = 1.0 - pow(1.0 - bgIn, 3.0)

        let fadeIn = min(1.0, max(0.0, (p - 0.08) / 0.26))
        let fadeInEase = 1.0 - pow(1.0 - fadeIn, 3.0)
        let fadeOut = min(1.0, max(0.0, (1.0 - p) / 0.22))
        let contentAlpha = fadeInEase * fadeOut
        let slideY = CGFloat((1.0 - fadeInEase) * 10.0)

        ctx.saveGState()
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        // Smooth dissolve into deep nocturnal studio canvas
        ctx.setFillColor(CGColor(red: 0.043, green: 0.031, blue: 0.086, alpha: CGFloat(bgAlpha)))
        ctx.fill(CGRect(origin: .zero, size: size))

        if contentAlpha > 0.005 {
            let minDim = min(size.width, size.height)
            let iconSize = max(72.0, min(124.0, minDim * 0.135))
            let titleSize = iconSize * 0.29
            let urlSize = iconSize * 0.175
            let gap1 = iconSize * 0.24
            let gap2 = iconSize * 0.13
            let blockHeight = iconSize + gap1 + titleSize + gap2 + urlSize

            let cx = size.width * 0.5
            let topY = (size.height - blockHeight) * 0.5 + slideY
            let iconRect = CGRect(x: cx - iconSize * 0.5, y: topY, width: iconSize, height: iconSize)
            let iconCenter = CGPoint(x: iconRect.midX, y: iconRect.midY)

            // Subtle warm rose-violet ambient glow behind icon
            let cs = CGColorSpaceCreateDeviceRGB()
            let glowColors = [
                CGColor(red: 0.93, green: 0.24, blue: 0.38, alpha: CGFloat(0.18 * contentAlpha)),
                CGColor(red: 0.40, green: 0.17, blue: 0.85, alpha: CGFloat(0.08 * contentAlpha)),
                CGColor(red: 0.043, green: 0.031, blue: 0.086, alpha: 0)
            ] as CFArray
            if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0, 0.55, 1]) {
                ctx.drawRadialGradient(glow, startCenter: iconCenter, startRadius: 0,
                                       endCenter: iconCenter, endRadius: iconSize * 1.9, options: [])
            }

            // Crisp vector KTake macOS squircle icon
            ctx.saveGState()
            ctx.setAlpha(CGFloat(contentAlpha))
            drawBrandIcon(ctx: ctx, rect: iconRect)
            ctx.restoreGState()

            // "KTake" brand name
            let titleY = iconRect.maxY + gap1 + titleSize * 0.5
            drawText(ctx: ctx, text: "KTake",
                     at: CGPoint(x: cx, y: titleY),
                     fontSize: titleSize, bold: true,
                     color: CGColor(red: 1, green: 1, blue: 1, alpha: CGFloat(0.95 * contentAlpha)))

            // Quiet restrained GitHub repository URL
            let urlY = iconRect.maxY + gap1 + titleSize + gap2 + urlSize * 0.5
            drawText(ctx: ctx, text: ShareExporter.brandURLText,
                     at: CGPoint(x: cx, y: urlY),
                     fontSize: urlSize, bold: false,
                     color: CGColor(red: 0.90, green: 0.88, blue: 0.96, alpha: CGFloat(0.60 * contentAlpha)))
        }

        ctx.restoreGState()
    }

    private func drawBrandIcon(ctx: CGContext, rect: CGRect) {
        let s = rect.width
        let r = s * 0.25
        let tile = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let stops = [
            CGColor(red: 1.0, green: 0.796, blue: 0.325, alpha: 1),
            CGColor(red: 0.933, green: 0.235, blue: 0.376, alpha: 1),
            CGColor(red: 0.396, green: 0.169, blue: 0.851, alpha: 1)
        ] as CFArray
        ctx.saveGState()
        ctx.addPath(tile)
        ctx.clip()
        if let grad = CGGradient(colorsSpace: cs, colors: stops, locations: [0, 0.42, 1]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.minX + s * 0.081, y: rect.minY + s * 0.050),
                end: CGPoint(x: rect.minX + s * 0.910, y: rect.minY + s * 0.934),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(s * 0.1597)
        ctx.move(to: CGPoint(x: rect.minX + s * 0.3947, y: rect.minY + s * 0.2731))
        ctx.addLine(to: CGPoint(x: rect.minX + s * 0.2858, y: rect.minY + s * 0.7269))
        ctx.strokePath()

        ctx.setLineWidth(s * 0.1481)
        ctx.move(to: CGPoint(x: rect.minX + s * 0.3283, y: rect.minY + s * 0.5498))
        ctx.addLine(to: CGPoint(x: rect.minX + s * 0.6945, y: rect.minY + s * 0.2731))
        ctx.move(to: CGPoint(x: rect.minX + s * 0.4565, y: rect.minY + s * 0.4641))
        ctx.addLine(to: CGPoint(x: rect.minX + s * 0.6064, y: rect.minY + s * 0.7269))
        ctx.strokePath()
        ctx.restoreGState()

        ctx.addPath(tile)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        ctx.setLineWidth(max(1.0, s * 0.014))
        ctx.strokePath()
    }
}

/// Offline exporter producing share-ready MP4 short videos, M4A audio, or trimmed WAV clips.
enum ShareExporter {
    static let outroDurationSeconds: Double = 1.6
    static let brandURLText = KTakeBrand.githubHostPath
    static func export(
        mixWAV: URL,
        vocalStemWAV: URL,
        lyrics: Lyrics,
        photoImage: CGImage?,
        photoPlacement: PhotoMouthPlacement,
        options: ShareExportOptions,
        destination: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let clipStart = max(0, options.startTime)
        let clipDuration = max(0.5, options.endTime - clipStart)
        let job = Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let workDir = files.temporaryDirectory.appendingPathComponent("KTake-share-\(UUID().uuidString)", isDirectory: true)
            try files.createDirectory(at: workDir, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: workDir) }

            progress(0.04, "正在裁剪混音片段…")
            let trimmedAudio = workDir.appendingPathComponent("clip.wav")
            try trimWAVWithFades(source: mixWAV, startTime: clipStart, duration: clipDuration, to: trimmedAudio)
            try Task.checkCancellation()

            let tempOutput = destination.deletingLastPathComponent()
                .appendingPathComponent(".KTake-share-\(UUID().uuidString).\(options.format.fileExtension)")
            defer { try? files.removeItem(at: tempOutput) }

            switch options.format {
            case .audioWAV:
                progress(0.85, "正在保存 WAV 音频…")
                try files.copyItem(at: trimmedAudio, to: tempOutput)
            case .audioM4A:
                progress(0.25, "正在编码 M4A 音频…")
                try await encodeM4A(sourceWAV: trimmedAudio, to: tempOutput, progress: { p in
                    progress(0.25 + p * 0.70, "正在编码 M4A 音频…")
                })
            case .videoMP4:
                progress(0.10, "正在分析人声口型与频谱…")
                let fps = 30
                let frames = try OfflineVocalAnalyzer.analyze(wavURL: vocalStemWAV, startTime: clipStart, duration: clipDuration, fps: fps)
                try Task.checkCancellation()
                try await encodeMP4(
                    audioWAV: trimmedAudio,
                    vocalFrames: frames,
                    lyrics: lyrics,
                    photoImage: photoImage,
                    photoPlacement: photoPlacement,
                    options: options,
                    clipDuration: clipDuration,
                    fps: fps,
                    to: tempOutput,
                    progress: { p in
                        progress(0.15 + p * 0.80, "正在渲染短视频 \(Int((p * 100).rounded()))%…")
                    }
                )
            }

            try Task.checkCancellation()
            progress(0.97, "正在写入文件…")
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: tempOutput)
            } else {
                try files.moveItem(at: tempOutput, to: destination)
            }
            progress(1.0, "导出完成")
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    private static func trimWAVWithFades(source: URL, startTime: Double, duration: Double, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        let sampleRate = format.sampleRate
        let startFrame = max(0, min(input.length - 1, AVAudioFramePosition((startTime * sampleRate).rounded())))
        let targetFrames = max(1, min(input.length - startFrame, AVAudioFramePosition((duration * sampleRate).rounded())))
        input.framePosition = startFrame

        var outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        outSettings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: destination, settings: outSettings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk: AVAudioFrameCount = 4096
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw AppFailure(message: "无法创建音频裁剪缓冲区。")
        }
        let fadeFrames = min(targetFrames / 4, AVAudioFramePosition((0.018 * sampleRate).rounded()))
        var written: AVAudioFramePosition = 0
        while written < targetFrames {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(AVAudioFramePosition(chunk), targetFrames - written))
            try input.read(into: buffer, frameCount: count)
            let got = AVAudioFramePosition(buffer.frameLength)
            if got == 0 { break }
            if let channels = buffer.floatChannelData, fadeFrames > 0 {
                for ch in 0..<Int(format.channelCount) {
                    let data = channels[ch]
                    for i in 0..<Int(got) {
                        let global = written + AVAudioFramePosition(i)
                        if global < fadeFrames {
                            data[i] *= Float(global) / Float(fadeFrames)
                        } else if global > targetFrames - fadeFrames {
                            data[i] *= Float(max(0, targetFrames - global)) / Float(fadeFrames)
                        }
                    }
                }
            }
            try output.write(from: buffer)
            written += got
        }
    }

    /// Reads interleaved 16-bit stereo PCM chunks directly from a WAV file as CMSampleBuffers
    /// without touching AVAssetReader/AudioQueue HAL devices.
    private final class WAVSampleBufferStream {
        private let file: AVAudioFile
        private let format: AVAudioFormat
        private let chunkFrames: AVAudioFrameCount = 4096
        private let floatBuffer: AVAudioPCMBuffer
        private var formatDesc: CMAudioFormatDescription?
        private var framesRead: AVAudioFramePosition = 0
        private var silenceRemaining: AVAudioFramePosition = 0
        let totalSeconds: Double

        init(wavURL: URL, extraSilenceSeconds: Double = 0) throws {
            self.file = try AVAudioFile(forReading: wavURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            let rate = file.processingFormat.sampleRate
            self.silenceRemaining = AVAudioFramePosition(max(0, (extraSilenceSeconds * rate).rounded()))
            self.totalSeconds = max(0.05, Double(file.length + silenceRemaining) / max(1, rate))
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false),
                  let fbuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else {
                throw AppFailure(message: "无法初始化音频样本流。")
            }
            self.format = fmt
            self.floatBuffer = fbuf

            var asbd = AudioStreamBasicDescription(
                mSampleRate: rate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                        layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                        magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
            guard status == noErr, let desc else {
                throw AppFailure(message: "无法创建音频格式描述。")
            }
            self.formatDesc = desc
        }

        func nextSampleBuffer() throws -> CMSampleBuffer? {
            guard let formatDesc else { return nil }
            let got: Int
            let isSilence: Bool
            if framesRead < file.length {
                let remaining = AVAudioFrameCount(min(AVAudioFramePosition(chunkFrames), file.length - framesRead))
                try file.read(into: floatBuffer, frameCount: remaining)
                got = Int(floatBuffer.frameLength)
                guard got > 0 else { return nil }
                isSilence = false
            } else if silenceRemaining > 0 {
                got = Int(min(AVAudioFramePosition(chunkFrames), silenceRemaining))
                silenceRemaining -= AVAudioFramePosition(got)
                isSilence = true
            } else {
                return nil
            }
            let byteCount = got * 4

            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer
            ) == noErr, let block = blockBuffer else {
                throw AppFailure(message: "无法分配音频样本缓冲。")
            }

            var dataPtr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &dataPtr) == noErr,
                  let rawPtr = dataPtr else {
                throw AppFailure(message: "无法访问音频样本缓冲。")
            }
            let int16Ptr = UnsafeMutableRawPointer(rawPtr).bindMemory(to: Int16.self, capacity: got * 2)
            if isSilence {
                int16Ptr.initialize(repeating: 0, count: got * 2)
            } else if let channels = floatBuffer.floatChannelData {
                let chCount = Int(file.processingFormat.channelCount)
                let left = channels[0]
                let right = chCount > 1 ? channels[1] : channels[0]
                for i in 0..<got {
                    int16Ptr[i * 2] = Int16(max(-1, min(1, left[i])) * 32767.0)
                    int16Ptr[i * 2 + 1] = Int16(max(-1, min(1, right[i])) * 32767.0)
                }
            }

            let pts = CMTime(value: CMTimeValue(framesRead), timescale: CMTimeScale(format.sampleRate))
            let dur = CMTime(value: 1, timescale: CMTimeScale(format.sampleRate))
            var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var sampleBuffer: CMSampleBuffer?
            let status = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: formatDesc,
                sampleCount: got,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer
            )
            guard status == noErr, let sb = sampleBuffer else {
                throw AppFailure(message: "无法封装音频样本。")
            }
            framesRead += AVAudioFramePosition(got)
            return sb
        }
    }

    private static func encodeM4A(sourceWAV: URL, to destination: URL,
                                  progress: @escaping @Sendable (Double) -> Void) async throws {
        let stream = try WAVSampleBufferStream(wavURL: sourceWAV)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw writer.error ?? AppFailure(message: "无法启动 M4A 编码。")
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        while let sample = try stream.nextSampleBuffer() {
            try Task.checkCancellation()
            while !audioInput.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? AppFailure(message: "M4A 编码器异常中断。")
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(4))
            }
            guard audioInput.append(sample) else {
                throw writer.error ?? AppFailure(message: "写入 M4A 音频帧失败。")
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if pts.isFinite { progress(min(1, max(0, pts / stream.totalSeconds))) }
        }
        audioInput.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? AppFailure(message: "M4A 编码失败。")
        }
    }

    private static func encodeMP4(
        audioWAV: URL,
        vocalFrames: [ShareVocalFrame],
        lyrics: Lyrics,
        photoImage: CGImage?,
        photoPlacement: PhotoMouthPlacement,
        options: ShareExportOptions,
        clipDuration: Double,
        fps: Int,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let size = options.aspectRatio.pixelSize(highResolution: options.highResolution)
        let width = Int(size.width)
        let height = Int(size.height)

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: options.highResolution ? 7_500_000 : 4_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: adaptorAttrs)
        guard writer.canAdd(videoInput) else { throw AppFailure(message: "无法配置视频编码器。") }
        writer.add(videoInput)

        let effectiveOutroSec = options.includeOutro ? outroDurationSeconds : 0.0
        let audioStream = try WAVSampleBufferStream(wavURL: audioWAV, extraSilenceSeconds: effectiveOutroSec)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else { throw AppFailure(message: "无法配置音频编码器。") }
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw writer.error ?? AppFailure(message: "无法开始短视频合成。")
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        // 1. Pre-bake static backdrop & pre-scaled photo once for the entire video
        let staticBackdrop = ShareFrameRenderer.bakeStaticBackdrop(size: size, options: options, lyrics: lyrics)
        let preparedPhoto = ShareFrameRenderer.prebakePhoto(photoImage, size: size, options: options, lyrics: lyrics)

        // 2. Pre-step animation state machine sequentially (~1 ms for 5,400 frames)
        let clipFrames = max(1, Int((clipDuration * Double(fps)).rounded()))
        let outroFrames = options.includeOutro ? max(1, Int((outroDurationSeconds * Double(fps)).rounded())) : 0
        let totalFrames = clipFrames + outroFrames
        let dt = 1.0 / Double(fps)
        let stepRenderer = ShareFrameRenderer(size: size, options: options, lyrics: lyrics,
                                              photoImage: preparedPhoto, photoPlacement: photoPlacement,
                                              staticBackdrop: staticBackdrop)
        var snapshots: [ShareFrameRenderer.StateSnapshot] = []
        snapshots.reserveCapacity(totalFrames)
        for idx in 0..<totalFrames {
            let metrics = idx < clipFrames ? (idx < vocalFrames.count ? vocalFrames[idx] : ShareVocalFrame()) : ShareVocalFrame()
            snapshots.append(stepRenderer.advanceState(dt: dt, metrics: metrics))
        }

        guard let pool = adaptor.pixelBufferPool else {
            throw AppFailure(message: "无法获取视频帧缓冲池。")
        }

        // 3. Multi-core parallel frame renderer with bounded ring buffer feeding VideoToolbox H.264 encoder
        final class ParallelFrameRing: @unchecked Sendable {
            let capacity: Int
            private let lock = NSLock()
            private var nextToRender = 0
            private var slots: [CVPixelBuffer?]
            private var indices: [Int]
            private var cancelled = false
            private var error: Error?
            private let emptySem: DispatchSemaphore
            private let readySem = DispatchSemaphore(value: 0)
            private let group = DispatchGroup()
            private let pool: CVPixelBufferPool
            private let totalFrames: Int

            init(pool: CVPixelBufferPool, totalFrames: Int, workerCount: Int,
                 renderFrame: @escaping @Sendable (Int, CVPixelBuffer) -> Void) {
                self.capacity = workerCount * 2
                self.slots = [CVPixelBuffer?](repeating: nil, count: workerCount * 2)
                self.indices = [Int](repeating: -1, count: workerCount * 2)
                self.emptySem = DispatchSemaphore(value: workerCount * 2)
                self.pool = pool
                self.totalFrames = totalFrames

                let queue = DispatchQueue(label: "ktake.mac.video.render", qos: .userInitiated, attributes: .concurrent)
                for _ in 0..<workerCount {
                    group.enter()
                    queue.async { [self] in
                        defer { group.leave() }
                        while true {
                            emptySem.wait()
                            let myIdx: Int = lock.withLock {
                                if cancelled || nextToRender >= totalFrames { return -1 }
                                let idx = nextToRender
                                nextToRender += 1
                                return idx
                            }
                            if myIdx < 0 {
                                emptySem.signal()
                                return
                            }
                            var pixelBuffer: CVPixelBuffer?
                            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self.pool, &pixelBuffer)
                            guard status == kCVReturnSuccess, let pb = pixelBuffer else {
                                lock.withLock {
                                    if error == nil { error = AppFailure(message: "无法分配视频帧缓冲区。") }
                                    cancelled = true
                                }
                                readySem.signal()
                                return
                            }
                            autoreleasepool {
                                renderFrame(myIdx, pb)
                            }
                            let slot = myIdx % capacity
                            lock.withLock {
                                slots[slot] = pb
                                indices[slot] = myIdx
                            }
                            readySem.signal()
                        }
                    }
                }
            }

            func tryPop(expectedIndex: Int) throws -> CVPixelBuffer? {
                let (pb, err): (CVPixelBuffer?, Error?) = lock.withLock {
                    if let err = error { return (nil, err) }
                    let slot = expectedIndex % capacity
                    if indices[slot] == expectedIndex, let buf = slots[slot] {
                        slots[slot] = nil
                        indices[slot] = -1
                        return (buf, nil)
                    }
                    return (nil, nil)
                }
                if let err { throw err }
                if pb != nil { emptySem.signal() }
                return pb
            }

            func waitBrief() {
                _ = readySem.wait(timeout: .now() + .milliseconds(2))
            }

            func shutdown() {
                lock.withLock { cancelled = true }
                for _ in 0..<(capacity + 8) { emptySem.signal() }
                group.wait()
                lock.withLock { slots.removeAll() }
            }
        }

        final class RendererPool: @unchecked Sendable {
            private let lock = NSLock()
            private var pool: [ShareFrameRenderer]
            private let makeOne: () -> ShareFrameRenderer

            init(count: Int, makeOne: @escaping () -> ShareFrameRenderer) {
                self.makeOne = makeOne
                self.pool = (0..<count).map { _ in makeOne() }
            }

            func checkout() -> ShareFrameRenderer {
                lock.withLock {
                    if !pool.isEmpty { return pool.removeLast() }
                    return makeOne()
                }
            }

            func checkin(_ r: ShareFrameRenderer) {
                lock.withLock { pool.append(r) }
            }
        }

        final class UncheckedBox<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }

        let colorSpaceBox = UncheckedBox(CGColorSpaceCreateDeviceRGB())
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        // Sequential hardware-decoded video path when compositing original MV / screen-capture footage
        if options.visualStyle == .originalVideo, let srcVideoURL = options.sourceVideoURL,
           FileManager.default.isReadableFile(atPath: srcVideoURL.path) {
            let videoStartSec = max(0, options.songTimelineOffset + options.startTime)
            let srcAsset = AVURLAsset(url: srcVideoURL)
            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            var reader: AVAssetReader? = nil
            var trackOutput: AVAssetReaderTrackOutput? = nil
            var videoTransform: CGAffineTransform = .identity
            if let vTrack = srcAsset.tracks(withMediaType: .video).first,
               let r = try? AVAssetReader(asset: srcAsset) {
                videoTransform = vTrack.preferredTransform
                let rangeStart = CMTime(seconds: videoStartSec, preferredTimescale: 600)
                let rangeDur = CMTime(seconds: clipDuration + 0.5, preferredTimescale: 600)
                r.timeRange = CMTimeRange(start: rangeStart, duration: rangeDur)
                let outSettings: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                let out = AVAssetReaderTrackOutput(track: vTrack, outputSettings: outSettings)
                out.alwaysCopiesSampleData = false
                if r.canAdd(out) {
                    r.add(out)
                    if r.startReading() {
                        reader = r
                        trackOutput = out
                    }
                }
            }
            defer { reader?.cancelReading() }

            var cachedCurrentImg: CGImage? = nil
            var cachedNextImg: CGImage? = nil
            var cachedNextRelTime: Double = -1
            var readerExhausted = (trackOutput == nil)

            func decodeSample(_ sb: CMSampleBuffer) -> (Double, CGImage?) {
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { return (pts - videoStartSec, nil) }
                var ci = CIImage(cvPixelBuffer: pb)
                if !videoTransform.isIdentity {
                    // Convert AVFoundation top-left track transform into CIImage bottom-left transform
                    let extent = ci.extent
                    let norm = videoTransform.inverted()
                    // Apply orientation via standard video transform angles
                    let angle = atan2(videoTransform.b, videoTransform.a)
                    if abs(angle - .pi / 2) < 0.1 {
                        ci = ci.oriented(.right)
                    } else if abs(angle + .pi / 2) < 0.1 {
                        ci = ci.oriented(.left)
                    } else if abs(abs(angle) - .pi) < 0.1 {
                        ci = ci.oriented(.down)
                    } else {
                        _ = (extent, norm)
                    }
                }
                let cg = ciContext.createCGImage(ci, from: ci.extent)
                return (pts - videoStartSec, cg)
            }

            func frameForClipTime(_ targetRelSec: Double) -> CGImage? {
                guard let out = trackOutput else { return cachedCurrentImg }
                while !readerExhausted {
                    if let nextImg = cachedNextImg {
                        if cachedNextRelTime <= targetRelSec + 0.008 {
                            cachedCurrentImg = nextImg
                            cachedNextImg = nil
                        } else {
                            break
                        }
                    }
                    if let sb = out.copyNextSampleBuffer() {
                        let (relT, img) = decodeSample(sb)
                        if let img {
                            if cachedCurrentImg == nil || relT <= targetRelSec + 0.008 {
                                cachedCurrentImg = img
                            } else {
                                cachedNextImg = img
                                cachedNextRelTime = relT
                                break
                            }
                        }
                    } else {
                        readerExhausted = true
                        break
                    }
                }
                return cachedCurrentImg
            }

            let localRenderer = ShareFrameRenderer(size: size, options: options, lyrics: lyrics,
                                                   photoImage: preparedPhoto, photoPlacement: photoPlacement,
                                                   staticBackdrop: staticBackdrop)
            var frameIndex = 0
            var audioDone = false
            var videoDone = false

            while !videoDone || !audioDone {
                try Task.checkCancellation()
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? AppFailure(message: "短视频编码器异常中断。")
                }
                var didWork = false

                if !videoDone && videoInput.isReadyForMoreMediaData {
                    if frameIndex >= totalFrames {
                        videoInput.markAsFinished()
                        videoDone = true
                        didWork = true
                    } else {
                        var pixelBuffer: CVPixelBuffer?
                        let st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
                        guard st == kCVReturnSuccess, let pb = pixelBuffer else {
                            throw AppFailure(message: "无法分配视频帧缓冲区。")
                        }
                        autoreleasepool {
                            let clipT = frameIndex < clipFrames ? Double(frameIndex) * dt : clipDuration
                            let vFrame = frameForClipTime(clipT)
                            CVPixelBufferLockBaseAddress(pb, [])
                            if let base = CVPixelBufferGetBaseAddress(pb),
                               let ctx = CGContext(data: base, width: width, height: height,
                                                   bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                                   space: colorSpaceBox.value, bitmapInfo: bitmapInfo) {
                                localRenderer.applyState(snapshots[frameIndex])
                                if frameIndex < clipFrames {
                                    localRenderer.drawCurrentState(into: ctx, clipTime: clipT,
                                                                   totalClipDuration: clipDuration,
                                                                   videoFrame: vFrame)
                                } else {
                                    let outroProg = Double(frameIndex - clipFrames) / Double(max(1, outroFrames - 1))
                                    localRenderer.drawCurrentState(into: ctx, clipTime: clipDuration,
                                                                   totalClipDuration: clipDuration,
                                                                   videoFrame: vFrame)
                                    localRenderer.drawOutroOverlay(into: ctx, progress: outroProg)
                                }
                            }
                            CVPixelBufferUnlockBaseAddress(pb, [])
                        }
                        let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                        guard adaptor.append(pb, withPresentationTime: pts) else {
                            throw writer.error ?? AppFailure(message: "写入视频帧失败。")
                        }
                        frameIndex += 1
                        if frameIndex % 5 == 0 || frameIndex == totalFrames {
                            progress(Double(frameIndex) / Double(totalFrames))
                        }
                        if frameIndex >= totalFrames {
                            videoInput.markAsFinished()
                            videoDone = true
                        }
                        didWork = true
                    }
                }

                if !audioDone && audioInput.isReadyForMoreMediaData {
                    if let sample = try audioStream.nextSampleBuffer() {
                        guard audioInput.append(sample) else {
                            throw writer.error ?? AppFailure(message: "写入短视频音频失败。")
                        }
                    } else {
                        audioInput.markAsFinished()
                        audioDone = true
                    }
                    didWork = true
                }

                if !didWork {
                    try await Task.sleep(for: .milliseconds(2))
                }
            }

            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? AppFailure(message: "短视频合成失败。")
            }
            return
        }

        let workerCount = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount - 1))
        let snapshotsBox = UncheckedBox(snapshots)
        let rendererPool = RendererPool(count: workerCount) {
            ShareFrameRenderer(size: size, options: options, lyrics: lyrics,
                               photoImage: preparedPhoto, photoPlacement: photoPlacement,
                               staticBackdrop: staticBackdrop)
        }

        let ring = ParallelFrameRing(pool: pool, totalFrames: totalFrames, workerCount: workerCount) { myIdx, pb in
            let localRenderer = rendererPool.checkout()
            defer { rendererPool.checkin(localRenderer) }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                if let ctx = CGContext(data: base, width: width, height: height,
                                       bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                       space: colorSpaceBox.value, bitmapInfo: bitmapInfo) {
                    localRenderer.applyState(snapshotsBox.value[myIdx])
                    if myIdx < clipFrames {
                        localRenderer.drawCurrentState(into: ctx, clipTime: Double(myIdx) * dt,
                                                       totalClipDuration: clipDuration)
                    } else {
                        let outroProg = Double(myIdx - clipFrames) / Double(max(1, outroFrames - 1))
                        localRenderer.drawCurrentState(into: ctx, clipTime: clipDuration,
                                                       totalClipDuration: clipDuration)
                        localRenderer.drawOutroOverlay(into: ctx, progress: outroProg)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        defer { ring.shutdown() }

        var frameIndex = 0
        var audioDone = false
        var videoDone = false

        while !videoDone || !audioDone {
            try Task.checkCancellation()
            if writer.status == .failed || writer.status == .cancelled {
                throw writer.error ?? AppFailure(message: "短视频编码器异常中断。")
            }
            var didWork = false

            if !videoDone && videoInput.isReadyForMoreMediaData {
                if frameIndex >= totalFrames {
                    videoInput.markAsFinished()
                    videoDone = true
                    didWork = true
                } else if let pb = try ring.tryPop(expectedIndex: frameIndex) {
                    let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                    guard adaptor.append(pb, withPresentationTime: pts) else {
                        throw writer.error ?? AppFailure(message: "写入视频帧失败。")
                    }
                    frameIndex += 1
                    if frameIndex % 5 == 0 || frameIndex == totalFrames {
                        progress(Double(frameIndex) / Double(totalFrames))
                    }
                    if frameIndex >= totalFrames {
                        videoInput.markAsFinished()
                        videoDone = true
                    }
                    didWork = true
                } else {
                    ring.waitBrief()
                }
            }

            if !audioDone && audioInput.isReadyForMoreMediaData {
                if let sample = try audioStream.nextSampleBuffer() {
                    guard audioInput.append(sample) else {
                        throw writer.error ?? AppFailure(message: "写入短视频音频失败。")
                    }
                } else {
                    audioInput.markAsFinished()
                    audioDone = true
                }
                didWork = true
            }

            if !didWork {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? AppFailure(message: "短视频合成失败。")
        }
    }
}
