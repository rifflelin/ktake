import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct PhotoCropRect: Codable, Equatable {
    var x: Double = 0
    var y: Double = 0
    var width: Double = 1
    var height: Double = 1

    static let full = PhotoCropRect()
    var isFull: Bool { x <= 0.001 && y <= 0.001 && width >= 0.999 && height >= 0.999 }

    var clamped: Self {
        let w = min(1.0, max(0.12, width.isFinite ? width : 1.0))
        let h = min(1.0, max(0.12, height.isFinite ? height : 1.0))
        let cx = min(1.0 - w, max(0.0, x.isFinite ? x : 0.0))
        let cy = min(1.0 - h, max(0.0, y.isFinite ? y : 0.0))
        return Self(x: cx, y: cy, width: w, height: h)
    }

    func cgCropRect(pixelWidth: Int, pixelHeight: Int) -> CGRect {
        let c = clamped
        let pw = CGFloat(pixelWidth)
        let ph = CGFloat(pixelHeight)
        let rx = (c.x * pw).rounded()
        let ry = (c.y * ph).rounded()
        let rw = max(16, min(pw - rx, (c.width * pw).rounded()))
        let rh = max(16, min(ph - ry, (c.height * ph).rounded()))
        return CGRect(x: rx, y: ry, width: rw, height: rh)
    }
}

enum PhotoMouthStyle: String, Codable, CaseIterable, Identifiable {
    case classic = "classic"
    case none = "none"
    case chick = "chick"
    case cat = "cat"
    case dog = "dog"
    case duck = "duck"
    case mutant = "mutant"

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .classic: return "经典嘴"
        case .none: return "无嘴（纯照片）"
        case .chick: return "小鸡嘴"
        case .cat: return "小猫嘴"
        case .dog: return "小狗嘴"
        case .duck: return "鸭子嘴"
        case .mutant: return "生化变异嘴"
        }
    }

    var displayName: String { L(labelKey) }

    var badge: String {
        switch self {
        case .classic: return "👄"
        case .none: return "🚫"
        case .chick: return "🐥"
        case .cat: return "🐱"
        case .dog: return "🐶"
        case .duck: return "🦆"
        case .mutant: return "☣️"
        }
    }
}

struct PhotoMouthPlacement: Codable, Equatable {
    /// Normalized mouth center inside the rendered (cropped) image rect (0...1).
    var x: Double = 0.5
    var y: Double = 0.65
    /// Normalized mouth size relative to min(imageWidth, imageHeight).
    var scale: Double = 0.24
    /// Rotation angle in degrees (-180...180).
    var rotationDegrees: Double = 0
    /// Optional non-destructive crop rectangle inside the original uploaded image.
    var crop: PhotoCropRect? = nil
    /// Optional mouth visual style (`nil` defaults to `.classic` for backward compatibility).
    var mouthStyle: PhotoMouthStyle? = nil

    var effectiveCrop: PhotoCropRect { (crop ?? .full).clamped }
    var effectiveMouthStyle: PhotoMouthStyle { mouthStyle ?? .classic }

    var clamped: Self {
        var angle = rotationDegrees.truncatingRemainder(dividingBy: 360)
        if angle > 180 { angle -= 360 }
        if angle < -180 { angle += 360 }
        return Self(
            x: min(0.96, max(0.04, x.isFinite ? x : 0.5)),
            y: min(0.96, max(0.04, y.isFinite ? y : 0.65)),
            scale: min(0.65, max(0.06, scale.isFinite ? scale : 0.24)),
            rotationDegrees: angle.isFinite ? angle : 0,
            crop: crop?.clamped,
            mouthStyle: mouthStyle
        )
    }

    /// Remaps mouth coordinates and scale from an old crop into a new crop so the mouth stays pinned to the face.
    func remapped(from oldCrop: PhotoCropRect, to newCrop: PhotoCropRect, imageSize: CGSize) -> Self {
        let oldC = oldCrop.clamped
        let newC = newCrop.clamped
        let w = max(1, Double(imageSize.width))
        let h = max(1, Double(imageSize.height))
        let origX = oldC.x + x * oldC.width
        let origY = oldC.y + y * oldC.height
        let oldMin = min(oldC.width * w, oldC.height * h)
        let newMin = max(1, min(newC.width * w, newC.height * h))
        var updated = self
        updated.x = (origX - newC.x) / max(0.01, newC.width)
        updated.y = (origY - newC.y) / max(0.01, newC.height)
        updated.scale = scale * (oldMin / newMin)
        updated.crop = newC.isFull ? nil : newC
        return updated.clamped
    }
}

/// Persists the user's uploaded photo (original + non-destructive crop) and mouth transform in KTake's data directory.
@MainActor
final class PhotoMouthStore: ObservableObject {
    /// Cropped image ready for stage display.
    @Published private(set) var image: NSImage?
    /// Full uncropped source photo for re-cropping in the editor.
    @Published private(set) var originalImage: NSImage?
    @Published var placement = PhotoMouthPlacement()

    private var directory: URL {
        StorageLocations.dataRoot.appendingPathComponent("StagePhoto", isDirectory: true)
    }
    private var originalFileURL: URL { directory.appendingPathComponent("original.png") }
    private var legacyImageFileURL: URL { directory.appendingPathComponent("photo.png") }
    private var configFileURL: URL { directory.appendingPathComponent("placement.json") }

    init() {
        load()
    }

    func load() {
        if let data = try? Data(contentsOf: configFileURL),
           let saved = try? JSONDecoder().decode(PhotoMouthPlacement.self, from: data) {
            placement = saved.clamped
        }
        let sourceURL = FileManager.default.fileExists(atPath: originalFileURL.path) ? originalFileURL : legacyImageFileURL
        if FileManager.default.fileExists(atPath: sourceURL.path),
           let loaded = NSImage(contentsOf: sourceURL) {
            originalImage = loaded
            image = Self.croppedImage(from: loaded, crop: placement.effectiveCrop) ?? loaded
        }
    }

    @discardableResult
    func choosePhoto() -> Bool {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .jpeg, .png, .heic, .tiff, .gif, .webP]
        panel.allowsMultipleSelection = false
        panel.message = "选择一张照片，裁剪并贴上会跟着唱歌的卡通嘴"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return importPhoto(from: url)
    }

    @discardableResult
    func importPhoto(from url: URL) -> Bool {
        guard let loaded = NSImage(contentsOf: url),
              let normalized = Self.bakeOrientedImage(loaded),
              let pngData = Self.pngData(from: normalized) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try pngData.write(to: originalFileURL, options: .atomic)
            originalImage = normalized
            let reset = PhotoMouthPlacement()
            placement = reset
            image = normalized
            persistPlacement(reset)
            return true
        } catch {
            return false
        }
    }

    func savePlacement(_ value: PhotoMouthPlacement) {
        let clamped = value.clamped
        placement = clamped
        if let originalImage {
            image = Self.croppedImage(from: originalImage, crop: clamped.effectiveCrop) ?? originalImage
        }
        persistPlacement(clamped)
    }

    func clearPhoto() {
        try? FileManager.default.removeItem(at: originalFileURL)
        try? FileManager.default.removeItem(at: legacyImageFileURL)
        originalImage = nil
        image = nil
    }

    static func croppedImage(from source: NSImage, crop: PhotoCropRect) -> NSImage? {
        let clamped = crop.clamped
        if clamped.isFull { return source }
        guard let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return source }
        let rect = clamped.cgCropRect(pixelWidth: cg.width, pixelHeight: cg.height)
        guard let sub = cg.cropping(to: rect) else { return source }
        return NSImage(cgImage: sub, size: NSSize(width: sub.width, height: sub.height))
    }

    private func persistPlacement(_ value: PhotoMouthPlacement) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: configFileURL, options: .atomic)
        } catch {}
    }

    /// Re-renders image upright and caps max dimension to 1600px so stage rendering stays crisp & fast.
    private static func bakeOrientedImage(_ source: NSImage) -> NSImage? {
        guard let cgImage = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0 else { return nil }
        let maxSide: CGFloat = 1600
        let scale = min(1.0, maxSide / max(width, height))
        let targetSize = NSSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        let result = NSImage(size: targetSize)
        result.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: targetSize),
                    from: NSRect(origin: .zero, size: source.size),
                    operation: .copy, fraction: 1.0)
        result.unlockFocus()
        return result
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// Computes the exact aspect-fit rectangle of an image inside a container so overlay coordinates match everywhere.
func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
    guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
        return CGRect(origin: .zero, size: container)
    }
    let scale = min(container.width / imageSize.width, container.height / imageSize.height)
    let w = imageSize.width * scale
    let h = imageSize.height * scale
    return CGRect(x: (container.width - w) * 0.5, y: (container.height - h) * 0.5, width: w, height: h)
}

enum MouthPreviewPose: String, CaseIterable, Identifiable {
    case live = "跟麦实时"
    case smile = "微笑"
    case ah = "啊"
    case oh = "噢"
    case ee = "咿"
    var id: String { rawValue }
}

/// Shared vocal mouth animation physics matching FlowerSingerView's exact feel (no @Published churn).
@MainActor
fileprivate final class StandaloneMouthState {
    var mouthOpen: Double = 0
    var vowelA: Double = 0.34
    var vowelO: Double = 0.33
    var vowelE: Double = 0.33
    var energy: Double = 0
    var clipStartle: Double = 0
    var phase: Double = 0
    var lastTime: TimeInterval?
    private var ribbon = Array(repeating: Float(0), count: CaptureBridge.ribbonLength)

    func step(at now: TimeInterval, bridge: CaptureBridge, micEnabled: Bool,
              isPlaying: Bool, pose: MouthPreviewPose, reduceMotion: Bool) {
        let dt: Double
        if let last = lastTime { dt = min(0.05, max(0.001, now - last)) }
        else { dt = 1.0 / 60.0 }
        lastTime = now

        if pose != .live {
            let target: (open: Double, a: Double, o: Double, e: Double)
            switch pose {
            case .smile: target = (0, 0.34, 0.33, 0.33)
            case .ah:    target = (0.82, 0.94, 0.03, 0.03)
            case .oh:    target = (0.78, 0.03, 0.94, 0.03)
            case .ee:    target = (0.72, 0.03, 0.03, 0.94)
            case .live:  target = (0, 0.34, 0.33, 0.33)
            }
            let alpha = 1 - exp(-20.0 * dt)
            mouthOpen += (target.open - mouthOpen) * alpha
            vowelA += (target.a - vowelA) * alpha
            vowelO += (target.o - vowelO) * alpha
            vowelE += (target.e - vowelE) * alpha
            clipStartle = 0
            energy = target.open * 0.5
            return
        }

        let metrics = micEnabled ? bridge.copyStageSignal(into: &ribbon) : StageAudioMetrics()
        let clipping = micEnabled && metrics.clipUntil > ProcessInfo.processInfo.systemUptime

        let targetOpen: Double = (micEnabled && metrics.voiceActive) ? Double(metrics.voiceLevel) : 0
        let targetEnergy: Double = (micEnabled && metrics.voiceActive) ? Double(metrics.energy) : 0

        let openRate = targetOpen >= mouthOpen ? 28.0 : 16.0
        mouthOpen += (targetOpen - mouthOpen) * (1 - exp(-openRate * dt))
        if targetOpen == 0 && mouthOpen < 0.015 { mouthOpen = 0 }

        let targetA = micEnabled ? Double(metrics.vowelA) : 0.34
        let targetO = micEnabled ? Double(metrics.vowelO) : 0.33
        let targetE = micEnabled ? Double(metrics.vowelE) : 0.33
        let vowelAlpha = 1 - exp(-18.0 * dt)
        vowelA += (targetA - vowelA) * vowelAlpha
        vowelO += (targetO - vowelO) * vowelAlpha
        vowelE += (targetE - vowelE) * vowelAlpha
        let sum = max(0.001, vowelA + vowelO + vowelE)
        vowelA /= sum
        vowelO /= sum
        vowelE /= sum

        let targetClip: Double = clipping ? 1.0 : 0.0
        clipStartle += (targetClip - clipStartle) * (1 - exp(-(clipping ? 26.0 : 5.0) * dt))
        energy += (targetEnergy - energy) * (1 - exp(-(targetEnergy >= energy ? 12.0 : 6.0) * dt))
        if !reduceMotion {
            phase += dt * (1.2 + (isPlaying ? 1.3 : 0) + mouthOpen * 1.4)
        }
    }
}

/// Standalone animated cartoon mouth with opaque upper & lower lips so it cleanly covers a photo's original mouth.
fileprivate enum CartoonMouthPainter {
    private static let inkColor = Color(red: 0.08, green: 0.06, blue: 0.08)
    private static let upperLipTop = Color(red: 0.90, green: 0.34, blue: 0.44)
    private static let upperLipBottom = Color(red: 0.83, green: 0.27, blue: 0.37)
    private static let lowerLipTop = Color(red: 0.96, green: 0.42, blue: 0.50)
    private static let lowerLipBottom = Color(red: 0.87, green: 0.30, blue: 0.40)
    private static let mouthInterior = Color(red: 0.34, green: 0.08, blue: 0.15)
    private static let tonguePink = Color(red: 0.96, green: 0.49, blue: 0.57)

    static func draw(in context: inout GraphicsContext, center: CGPoint, unit: CGFloat, rotationDegrees: Double,
                     open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double,
                     style: PhotoMouthStyle = .classic) {
        guard style != .none else { return }
        let rx = unit * 0.85
        let ry = unit * 0.74
        let inkWidth = max(1.6, unit * 0.078)

        context.drawLayer { layer in
            layer.translateBy(x: center.x, y: center.y)
            layer.rotate(by: Angle(degrees: rotationDegrees))

            switch style {
            case .none:
                return
            case .chick:
                drawChickBeak(in: &layer, rx: rx, ry: ry, inkWidth: inkWidth, open: open, vowelA: vowelA, vowelO: vowelO, vowelE: vowelE, clipStartle: clipStartle)
                return
            case .cat:
                drawCatMouth(in: &layer, rx: rx, ry: ry, inkWidth: inkWidth, open: open, vowelA: vowelA, vowelO: vowelO, vowelE: vowelE, clipStartle: clipStartle)
                return
            case .dog:
                drawDogMouth(in: &layer, rx: rx, ry: ry, inkWidth: inkWidth, open: open, vowelA: vowelA, vowelO: vowelO, vowelE: vowelE, clipStartle: clipStartle)
                return
            case .duck:
                drawDuckBill(in: &layer, rx: rx, ry: ry, inkWidth: inkWidth, open: open, vowelA: vowelA, vowelO: vowelO, vowelE: vowelE, clipStartle: clipStartle)
                return
            case .mutant:
                drawMutantMaw(in: &layer, rx: rx, ry: ry, inkWidth: inkWidth, open: open, vowelA: vowelA, vowelO: vowelO, vowelE: vowelE, clipStartle: clipStartle)
                return
            case .classic:
                break
            }

            // Closed / quiet smile with full opaque cartoon upper & lower lips covering the photo underneath.
            if open < 0.045 && clipStartle < 0.15 {
                let halfW = rx * 0.58
                let leftCorner = CGPoint(x: -halfW, y: ry * 0.01)
                let rightCorner = CGPoint(x: halfW, y: -ry * 0.04)
                let creaseControl = CGPoint(x: rx * 0.02, y: ry * 0.16)

                // Upper lip with cute Cupid's bow.
                var upperLip = Path()
                upperLip.move(to: leftCorner)
                upperLip.addCurve(
                    to: CGPoint(x: 0, y: -ry * 0.15),
                    control1: CGPoint(x: -halfW * 0.62, y: -ry * 0.28),
                    control2: CGPoint(x: -halfW * 0.18, y: -ry * 0.28)
                )
                upperLip.addCurve(
                    to: rightCorner,
                    control1: CGPoint(x: halfW * 0.18, y: -ry * 0.30),
                    control2: CGPoint(x: halfW * 0.62, y: -ry * 0.30)
                )
                upperLip.addQuadCurve(to: leftCorner, control: creaseControl)
                upperLip.closeSubpath()

                // Plump opaque lower lip.
                var lowerLip = Path()
                lowerLip.move(to: leftCorner)
                lowerLip.addQuadCurve(to: rightCorner, control: creaseControl)
                lowerLip.addCurve(
                    to: leftCorner,
                    control1: CGPoint(x: halfW * 0.68, y: ry * 0.38),
                    control2: CGPoint(x: -halfW * 0.68, y: ry * 0.40)
                )
                lowerLip.closeSubpath()

                // Combined outer contour for crisp single-pass outline.
                var outerContour = Path()
                outerContour.move(to: leftCorner)
                outerContour.addCurve(
                    to: CGPoint(x: 0, y: -ry * 0.15),
                    control1: CGPoint(x: -halfW * 0.62, y: -ry * 0.28),
                    control2: CGPoint(x: -halfW * 0.18, y: -ry * 0.28)
                )
                outerContour.addCurve(
                    to: rightCorner,
                    control1: CGPoint(x: halfW * 0.18, y: -ry * 0.30),
                    control2: CGPoint(x: halfW * 0.62, y: -ry * 0.30)
                )
                outerContour.addCurve(
                    to: leftCorner,
                    control1: CGPoint(x: halfW * 0.68, y: ry * 0.38),
                    control2: CGPoint(x: -halfW * 0.68, y: ry * 0.40)
                )
                outerContour.closeSubpath()

                let upperGrad = Gradient(colors: [upperLipTop, upperLipBottom])
                let lowerGrad = Gradient(colors: [lowerLipTop, lowerLipBottom])
                layer.fill(upperLip, with: .linearGradient(upperGrad,
                                                           startPoint: CGPoint(x: 0, y: -ry * 0.28),
                                                           endPoint: CGPoint(x: 0, y: ry * 0.10)))
                layer.fill(lowerLip, with: .linearGradient(lowerGrad,
                                                           startPoint: CGPoint(x: 0, y: ry * 0.05),
                                                           endPoint: CGPoint(x: 0, y: ry * 0.38)))

                // Soft cartoon gloss highlight on lower lip.
                var gloss = Path()
                gloss.move(to: CGPoint(x: -halfW * 0.24, y: ry * 0.22))
                gloss.addQuadCurve(to: CGPoint(x: halfW * 0.28, y: ry * 0.20),
                                   control: CGPoint(x: halfW * 0.02, y: ry * 0.27))
                layer.stroke(gloss, with: .color(.white.opacity(0.36)),
                             style: StrokeStyle(lineWidth: max(1.4, ry * 0.07), lineCap: .round))

                // Outer lip ink outline + crisp closed smile crease.
                layer.stroke(outerContour, with: .color(inkColor),
                             style: StrokeStyle(lineWidth: inkWidth * 0.80, lineCap: .round, lineJoin: .round))
                var smileCrease = Path()
                smileCrease.move(to: leftCorner)
                smileCrease.addQuadCurve(to: rightCorner, control: creaseControl)
                layer.stroke(smileCrease, with: .color(inkColor),
                             style: StrokeStyle(lineWidth: inkWidth * 0.84, lineCap: .round))
                return
            }

            let effectiveOpen = max(open, clipStartle * 0.78)
            let clipO = clipStartle * 0.92
            let rawA = vowelA * (1.0 - clipO)
            let rawO = vowelO * (1.0 - clipO) + clipO
            let rawE = vowelE * (1.0 - clipO)
            let norm = max(0.001, rawA + rawO + rawE)
            let wA = CGFloat(rawA / norm)
            let wO = CGFloat(rawO / norm)
            let wE = CGFloat(rawE / norm)
            let o = CGFloat(effectiveOpen)

            let halfWidth = rx * (
                wA * (0.34 + 0.15 * o) +
                wO * (0.13 + 0.10 * o) +
                wE * (0.45 + 0.13 * o)
            )
            let upperArch = ry * (
                wA * (0.02 + 0.03 * o) +
                wO * (0.11 + 0.16 * o) +
                wE * (-0.06 - 0.03 * o)
            )
            let lowerDrop = ry * (
                wA * (0.16 + 0.46 * o) +
                wO * (0.12 + 0.25 * o) +
                wE * (0.10 + 0.17 * o)
            )
            let topCtrlX = wA * 0.58 + wO * 0.78 + wE * 0.56
            let botCtrlX = wA * 0.84 + wO * 0.78 + wE * 0.90
            let cornerLift = ry * (wE * 0.06 * o - wO * 0.02 * o)

            // Center vertically around (0, 0) so the mouth stays visually anchored on the user's chosen point.
            let rawCornerY = -cornerLift - (lowerDrop - upperArch) * 0.36
            let topPeakY = rawCornerY - upperArch
            let bottomY = rawCornerY + lowerDrop
            let totalHeight = max(2.0, bottomY - topPeakY)

            // 1. Opaque outer cartoon lips wrapping smoothly around the inner singing opening.
            let cornerPadX = rx * (0.09 + wO * 0.07)
            let outerHalfW = halfWidth + cornerPadX
            let upperLipThick = ry * (0.18 + wO * 0.07 - wE * 0.03)
            let lowerLipThick = ry * (0.20 + wO * 0.07 - wE * 0.03)
            let outerLeft = CGPoint(x: -outerHalfW, y: rawCornerY)
            let outerRight = CGPoint(x: outerHalfW, y: rawCornerY - ry * 0.015 * (1 - wO))
            let bowDip = ry * 0.06 * (1 - wO) // Subtle Cupid's bow on A/E, smoothly rounds into plump O-ring on O.
            let outerTopY = topPeakY - upperLipThick
            let outerBottomY = bottomY + lowerLipThick

            var outerLipPath = Path()
            outerLipPath.move(to: outerLeft)
            outerLipPath.addCurve(
                to: CGPoint(x: 0, y: outerTopY + bowDip),
                control1: CGPoint(x: -outerHalfW * (0.72 + wO * 0.14), y: outerTopY - bowDip * 0.7),
                control2: CGPoint(x: -outerHalfW * (0.24 + wO * 0.18), y: outerTopY - bowDip * 0.8)
            )
            outerLipPath.addCurve(
                to: outerRight,
                control1: CGPoint(x: outerHalfW * (0.24 + wO * 0.18), y: outerTopY - bowDip * 0.8),
                control2: CGPoint(x: outerHalfW * (0.72 + wO * 0.14), y: outerTopY - bowDip * 0.7)
            )
            outerLipPath.addCurve(
                to: outerLeft,
                control1: CGPoint(x: outerHalfW * (botCtrlX + 0.04), y: outerBottomY),
                control2: CGPoint(x: -outerHalfW * (botCtrlX + 0.04), y: outerBottomY)
            )
            outerLipPath.closeSubpath()

            let lipGrad = Gradient(colors: [upperLipTop, lowerLipTop, lowerLipBottom])
            layer.fill(outerLipPath, with: .linearGradient(lipGrad,
                                                           startPoint: CGPoint(x: 0, y: outerTopY),
                                                           endPoint: CGPoint(x: 0, y: outerBottomY)))

            // Soft cartoon shine along the lower lip cushion.
            let glossY = bottomY + lowerLipThick * 0.44
            var gloss = Path()
            gloss.move(to: CGPoint(x: -halfWidth * 0.34, y: glossY))
            gloss.addQuadCurve(to: CGPoint(x: halfWidth * 0.34, y: glossY - ry * 0.01),
                               control: CGPoint(x: 0, y: glossY + lowerLipThick * 0.22))
            layer.stroke(gloss, with: .color(.white.opacity(0.32)),
                         style: StrokeStyle(lineWidth: max(1.3, lowerLipThick * 0.28), lineCap: .round))

            layer.stroke(outerLipPath, with: .color(inkColor),
                         style: StrokeStyle(lineWidth: inkWidth * 0.80, lineCap: .round, lineJoin: .round))

            // 2. Inner singing mouth opening (dark berry interior, rosy tongue, white upper teeth).
            var mouthPath = Path()
            mouthPath.move(to: CGPoint(x: -halfWidth, y: rawCornerY))
            mouthPath.addCurve(
                to: CGPoint(x: halfWidth, y: rawCornerY - ry * 0.015 * (1 - wO)),
                control1: CGPoint(x: -halfWidth * topCtrlX, y: topPeakY),
                control2: CGPoint(x: halfWidth * topCtrlX, y: topPeakY)
            )
            mouthPath.addCurve(
                to: CGPoint(x: -halfWidth, y: rawCornerY),
                control1: CGPoint(x: halfWidth * botCtrlX, y: bottomY),
                control2: CGPoint(x: -halfWidth * botCtrlX, y: bottomY)
            )
            mouthPath.closeSubpath()

            layer.fill(mouthPath, with: .color(mouthInterior))

            layer.drawLayer { inner in
                inner.clip(to: mouthPath)

                let tongueVisibility = Double(wA * 1.0 + wE * 0.58 + wO * 0.22)
                if tongueVisibility > 0.12 {
                    let tongueW = halfWidth * (1.28 - wO * 0.30)
                    let tongueH = totalHeight * (0.64 - wO * 0.22)
                    let tongueRect = CGRect(x: -tongueW * 0.5, y: bottomY - tongueH * 0.56,
                                            width: tongueW, height: tongueH)
                    inner.fill(Path(ellipseIn: tongueRect),
                               with: .color(tonguePink.opacity(min(1.0, tongueVisibility))))
                }

                let teethVisibility = Double((wE * 1.0 + wA * 0.72) * min(1.0, o * 2.2)) * Double(max(0, 1.0 - wO * 1.45))
                if teethVisibility > 0.12 {
                    let teethH = totalHeight * (0.21 + wE * 0.12)
                    let teethW = halfWidth * (1.52 + wE * 0.18)
                    let teethRect = CGRect(x: -teethW * 0.5, y: topPeakY - teethH * 0.18,
                                           width: teethW, height: teethH)
                    inner.fill(Path(roundedRect: teethRect, cornerRadius: teethH * 0.35),
                               with: .color(.white.opacity(0.94 * min(1.0, teethVisibility))))
                }
            }

            layer.stroke(mouthPath, with: .color(inkColor),
                         style: StrokeStyle(lineWidth: inkWidth * (0.68 + wO * 0.06), lineCap: .round, lineJoin: .round))
        }
    }

    // MARK: - Chick Beak (小鸡嘴)
    private static func drawChickBeak(in layer: inout GraphicsContext, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat,
                                      open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double) {
        let o = CGFloat(min(1.0, max(0.0, open + clipStartle * 0.35)))
        let w = rx * (0.66 + CGFloat(vowelE) * 0.12 - CGFloat(vowelO) * 0.10)
        let upperPeakY = -ry * (0.44 + o * 0.34)
        let lowerTipY = ry * (0.36 + o * 0.54)
        let seamY = -ry * (0.04 + o * 0.08)

        let upperGold = Color(red: 1.0, green: 0.80, blue: 0.18)
        let lowerOrange = Color(red: 0.96, green: 0.62, blue: 0.06)
        let cavity = Color(red: 0.56, green: 0.12, blue: 0.18)

        if o > 0.045 {
            var inner = Path()
            inner.move(to: CGPoint(x: -w * 0.88, y: seamY))
            inner.addQuadCurve(to: CGPoint(x: w * 0.88, y: seamY), control: CGPoint(x: 0, y: seamY - ry * o * 0.24))
            inner.addQuadCurve(to: CGPoint(x: 0, y: lowerTipY * 0.86), control: CGPoint(x: w * 0.52, y: lowerTipY * 0.52))
            inner.addQuadCurve(to: CGPoint(x: -w * 0.88, y: seamY), control: CGPoint(x: -w * 0.52, y: lowerTipY * 0.52))
            inner.closeSubpath()
            layer.fill(inner, with: .color(cavity))

            let tW = w * 0.72
            let tH = ry * (0.28 + o * 0.26)
            let tongue = Path(ellipseIn: CGRect(x: -tW * 0.5, y: lowerTipY * 0.44 - tH * 0.4, width: tW, height: tH))
            layer.fill(tongue, with: .color(tonguePink))
        }

        // Lower beak
        var lower = Path()
        lower.move(to: CGPoint(x: -w * 0.82, y: seamY + ry * o * 0.08))
        lower.addQuadCurve(to: CGPoint(x: 0, y: lowerTipY), control: CGPoint(x: -w * 0.48, y: lowerTipY * 0.78))
        lower.addQuadCurve(to: CGPoint(x: w * 0.82, y: seamY + ry * o * 0.08), control: CGPoint(x: w * 0.48, y: lowerTipY * 0.78))
        lower.addQuadCurve(to: CGPoint(x: -w * 0.82, y: seamY + ry * o * 0.08), control: CGPoint(x: 0, y: seamY + ry * (0.14 + o * 0.34)))
        lower.closeSubpath()
        layer.fill(lower, with: .color(lowerOrange))
        layer.stroke(lower, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.78, lineCap: .round, lineJoin: .round))

        // Upper beak (diamond-arched)
        var upper = Path()
        upper.move(to: CGPoint(x: -w, y: seamY))
        upper.addQuadCurve(to: CGPoint(x: 0, y: upperPeakY), control: CGPoint(x: -w * 0.48, y: upperPeakY * 0.62))
        upper.addQuadCurve(to: CGPoint(x: w, y: seamY), control: CGPoint(x: w * 0.48, y: upperPeakY * 0.62))
        upper.addQuadCurve(to: CGPoint(x: -w, y: seamY), control: CGPoint(x: 0, y: seamY + ry * (0.16 - o * 0.24)))
        upper.closeSubpath()
        layer.fill(upper, with: .color(upperGold))
        layer.stroke(upper, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.84, lineCap: .round, lineJoin: .round))

        // Glossy specular dot on upper beak
        let shine = Path(ellipseIn: CGRect(x: -w * 0.22, y: upperPeakY * 0.62, width: w * 0.32, height: ry * 0.14))
        layer.fill(shine, with: .color(.white.opacity(0.42)))
    }

    // MARK: - Cat Mouth (小猫嘴 — Kawaii Muzzle Puffs + Yaeba + Heart Tongue)
    private static func drawCatMouth(in layer: inout GraphicsContext, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat,
                                     open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double) {
        let o = CGFloat(min(1.0, max(0.0, open + clipStartle * 0.32)))
        let e = CGFloat(vowelE)
        let r = CGFloat(vowelO)
        let cocoaInk = Color(red: 0.27, green: 0.16, blue: 0.21)
        let w = rx * (0.86 + e * 0.08 - r * 0.12)
        let noseY = -ry * 0.34
        let mouthTopY = -ry * 0.04
        let mouthBotY = ry * (0.20 + o * 0.72)

        // 1. Soft rosy cheek blushes
        let blushColor = Color(red: 1.0, green: 0.58, blue: 0.73).opacity(0.46)
        for side in [-1.0, 1.0] {
            let s = CGFloat(side)
            layer.fill(
                Path(ellipseIn: CGRect(x: s * w * 0.84 - w * 0.23, y: mouthTopY - ry * 0.16, width: w * 0.46, height: ry * 0.32)),
                with: .color(blushColor)
            )
        }

        // 2. Singing mouth cavity behind fluffy muzzle puffs (keeps ω lip razor-clean)
        if o > 0.045 {
            let cavW = w * (0.52 - r * 0.10)
            var cavity = Path()
            cavity.move(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.02))
            cavity.addLine(to: CGPoint(x: cavW, y: mouthTopY + ry * 0.02))
            cavity.addCurve(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.02),
                            control1: CGPoint(x: cavW * 0.92, y: mouthBotY + ry * 0.08),
                            control2: CGPoint(x: -cavW * 0.92, y: mouthBotY + ry * 0.08))
            cavity.closeSubpath()
            layer.fill(cavity, with: .color(Color(red: 0.56, green: 0.14, blue: 0.27)))

            layer.drawLayer { inner in
                inner.clip(to: cavity)
                let tW = cavW * 1.32
                let tH = max(ry * 0.36, (mouthBotY - mouthTopY) * 0.66)
                let tTop = mouthBotY - tH * 0.54
                let tongueColor = Color(red: 1.0, green: 0.54, blue: 0.68)
                inner.fill(Path(ellipseIn: CGRect(x: -tW * 0.52, y: tTop, width: tW * 0.62, height: tH)), with: .color(tongueColor))
                inner.fill(Path(ellipseIn: CGRect(x: -tW * 0.10, y: tTop, width: tW * 0.62, height: tH)), with: .color(tongueColor))
                inner.fill(
                    Path(ellipseIn: CGRect(x: -tW * 0.22, y: tTop + tH * 0.14, width: tW * 0.30, height: tH * 0.20)),
                    with: .color(Color(red: 1.0, green: 0.82, blue: 0.88).opacity(0.68))
                )

                // Petite rounded baby kitty fang (cute yaeba)
                if o > 0.16 {
                    let fx = cavW * 0.44
                    let fy = mouthTopY + ry * 0.12
                    let fw = w * 0.085
                    let fh = ry * (0.10 + o * 0.05)
                    var fang = Path()
                    fang.move(to: CGPoint(x: fx - fw, y: fy))
                    fang.addQuadCurve(to: CGPoint(x: fx + fw, y: fy), control: CGPoint(x: fx, y: fy + fh * 1.75))
                    fang.closeSubpath()
                    inner.fill(fang, with: .color(.white.opacity(0.96)))
                }
            }

            var lowerArc = Path()
            lowerArc.move(to: CGPoint(x: -cavW, y: mouthTopY + ry * 0.06))
            lowerArc.addCurve(to: CGPoint(x: cavW, y: mouthTopY + ry * 0.06),
                              control1: CGPoint(x: -cavW * 0.86, y: mouthBotY + ry * 0.07),
                              control2: CGPoint(x: cavW * 0.86, y: mouthBotY + ry * 0.07))
            layer.stroke(lowerArc, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.62, lineCap: .round))
        }

        // 3. Plump milky-cream cat muzzle cushions (omega puffs) covering photo mouth
        let puffFill = Color(red: 1.0, green: 0.978, blue: 0.962).opacity(0.98)
        let puffShade = Color(red: 1.0, green: 0.89, blue: 0.86).opacity(0.50)
        let puffW = w * 0.54
        let puffH = ry * 0.48
        for side in [-1.0, 1.0] {
            let s = CGFloat(side)
            let px = s * w * 0.31
            let py = mouthTopY - ry * 0.08
            layer.fill(Path(ellipseIn: CGRect(x: px - puffW * 0.52, y: py - puffH * 0.52, width: puffW * 1.04, height: puffH * 1.04)), with: .color(puffFill))
            layer.fill(Path(ellipseIn: CGRect(x: px - puffW * 0.38, y: py + puffH * 0.06, width: puffW * 0.76, height: puffH * 0.36)), with: .color(puffShade))
        }
        layer.fill(Path(ellipseIn: CGRect(x: -w * 0.34, y: noseY - ry * 0.14, width: w * 0.68, height: ry * 0.44)), with: .color(puffFill))

        // 4. Dainty bouncy :3 / ω cat smile line + short philtrum
        var wLip = Path()
        wLip.move(to: CGPoint(x: -w * 0.68, y: mouthTopY - ry * 0.04))
        wLip.addCurve(to: CGPoint(x: 0, y: mouthTopY - ry * 0.07),
                      control1: CGPoint(x: -w * 0.56, y: mouthTopY + ry * 0.26),
                      control2: CGPoint(x: -w * 0.12, y: mouthTopY + ry * 0.25))
        wLip.addCurve(to: CGPoint(x: w * 0.68, y: mouthTopY - ry * 0.04),
                      control1: CGPoint(x: w * 0.12, y: mouthTopY + ry * 0.25),
                      control2: CGPoint(x: w * 0.56, y: mouthTopY + ry * 0.26))
        layer.stroke(wLip, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.68, lineCap: .round, lineJoin: .round))

        var stem = Path()
        stem.move(to: CGPoint(x: 0, y: noseY + ry * 0.12))
        stem.addLine(to: CGPoint(x: 0, y: mouthTopY - ry * 0.07))
        layer.stroke(stem, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.54, lineCap: .round))

        // 5. Cute whisker dimple dots + short delicate playful whiskers
        let dotColor = Color(red: 0.42, green: 0.24, blue: 0.30).opacity(0.38)
        for side in [-1.0, 1.0] {
            let s = CGFloat(side)
            layer.fill(Path(ellipseIn: CGRect(x: s * w * 0.42 - ry * 0.025, y: mouthTopY - ry * 0.11, width: ry * 0.05, height: ry * 0.05)), with: .color(dotColor))
            layer.fill(Path(ellipseIn: CGRect(x: s * w * 0.54 - ry * 0.022, y: mouthTopY - ry * 0.05, width: ry * 0.044, height: ry * 0.044)), with: .color(dotColor))
            for idx in 0..<2 {
                let yOff = mouthTopY - ry * (0.14 - CGFloat(idx) * 0.16)
                var wh = Path()
                wh.move(to: CGPoint(x: s * w * 0.80, y: yOff))
                wh.addQuadCurve(to: CGPoint(x: s * w * 1.18, y: yOff + CGFloat(idx == 0 ? -0.10 : 0.06) * ry),
                                control: CGPoint(x: s * w * 1.00, y: yOff - ry * 0.05))
                layer.stroke(wh, with: .color(Color(red: 0.32, green: 0.20, blue: 0.25).opacity(0.58)),
                             style: StrokeStyle(lineWidth: max(1.0, inkWidth * 0.30), lineCap: .round))
            }
        }

        // 6. Plump glossy jelly-bean pink nose + crisp white sparkle
        let nw = rx * 0.21
        let nh = ry * 0.16
        var nose = Path()
        nose.move(to: CGPoint(x: -nw, y: noseY - nh * 0.18))
        nose.addCurve(to: CGPoint(x: nw, y: noseY - nh * 0.18),
                      control1: CGPoint(x: -nw * 0.65, y: noseY - nh * 0.84),
                      control2: CGPoint(x: nw * 0.65, y: noseY - nh * 0.84))
        nose.addCurve(to: CGPoint(x: 0, y: noseY + nh * 0.72),
                      control1: CGPoint(x: nw * 1.02, y: noseY + nh * 0.30),
                      control2: CGPoint(x: nw * 0.38, y: noseY + nh * 0.72))
        nose.addCurve(to: CGPoint(x: -nw, y: noseY - nh * 0.18),
                      control1: CGPoint(x: -nw * 0.38, y: noseY + nh * 0.72),
                      control2: CGPoint(x: -nw * 1.02, y: noseY + nh * 0.30))
        nose.closeSubpath()
        layer.fill(nose, with: .color(Color(red: 1.0, green: 0.56, blue: 0.73)))
        layer.stroke(nose, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.44, lineJoin: .round))
        layer.fill(Path(ellipseIn: CGRect(x: -nw * 0.50, y: noseY - nh * 0.42, width: nw * 0.42, height: nh * 0.32)), with: .color(.white.opacity(0.86)))
    }

    // MARK: - Dog Mouth (小狗嘴)
    private static func drawDogMouth(in layer: inout GraphicsContext, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat,
                                     open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double) {
        let o = CGFloat(min(1.0, max(0.0, open + clipStartle * 0.30)))
        let w = rx * (0.94 + CGFloat(vowelE) * 0.10 - CGFloat(vowelO) * 0.12)
        let noseY = -ry * 0.44
        let lipY = -ry * 0.02
        let jawY = ry * (0.20 + o * 0.66)

        if o > 0.045 {
            var cavity = Path()
            cavity.move(to: CGPoint(x: -w * 0.76, y: lipY))
            cavity.addQuadCurve(to: CGPoint(x: 0, y: lipY - ry * 0.04), control: CGPoint(x: -w * 0.38, y: lipY + ry * 0.18))
            cavity.addQuadCurve(to: CGPoint(x: w * 0.76, y: lipY), control: CGPoint(x: w * 0.38, y: lipY + ry * 0.18))
            cavity.addCurve(to: CGPoint(x: -w * 0.76, y: lipY),
                            control1: CGPoint(x: w * 0.66, y: jawY),
                            control2: CGPoint(x: -w * 0.66, y: jawY))
            cavity.closeSubpath()
            layer.fill(cavity, with: .color(Color(red: 0.28, green: 0.07, blue: 0.12)))
            layer.stroke(cavity, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.78, lineCap: .round, lineJoin: .round))

            // Canine teeth
            for side in [-1.0, 1.0] {
                let s = CGFloat(side)
                var tooth = Path()
                let tx = s * w * 0.44
                tooth.move(to: CGPoint(x: tx - w * 0.08, y: lipY + ry * 0.06))
                tooth.addLine(to: CGPoint(x: tx, y: lipY + ry * (0.20 + o * 0.10)))
                tooth.addLine(to: CGPoint(x: tx + w * 0.08, y: lipY + ry * 0.06))
                tooth.closeSubpath()
                layer.fill(tooth, with: .color(.white))
            }

            // Floppy bouncing dog tongue hanging past jaw
            let tongueW = w * 0.56
            let tongueTop = lipY + ry * 0.14
            let tongueBot = jawY + ry * (0.26 + o * 0.32)
            var tongue = Path()
            tongue.move(to: CGPoint(x: -tongueW * 0.5, y: tongueTop))
            tongue.addLine(to: CGPoint(x: -tongueW * 0.48, y: tongueBot - tongueW * 0.45))
            tongue.addCurve(to: CGPoint(x: tongueW * 0.48, y: tongueBot - tongueW * 0.45),
                            control1: CGPoint(x: -tongueW * 0.48, y: tongueBot + ry * 0.08),
                            control2: CGPoint(x: tongueW * 0.48, y: tongueBot + ry * 0.08))
            tongue.addLine(to: CGPoint(x: tongueW * 0.5, y: tongueTop))
            tongue.closeSubpath()
            layer.fill(tongue, with: .color(Color(red: 1.0, green: 0.43, blue: 0.56)))
            layer.stroke(tongue, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.64, lineCap: .round, lineJoin: .round))

            // Tongue center crease
            var crease = Path()
            crease.move(to: CGPoint(x: 0, y: tongueTop + ry * 0.06))
            crease.addLine(to: CGPoint(x: 0, y: tongueBot - ry * 0.16))
            layer.stroke(crease, with: .color(Color(red: 0.78, green: 0.22, blue: 0.36).opacity(0.65)),
                         style: StrokeStyle(lineWidth: max(1.2, inkWidth * 0.42), lineCap: .round))
        }

        // Broad friendly dog muzzle lip
        var lip = Path()
        lip.move(to: CGPoint(x: -w * 0.88, y: lipY - ry * 0.08))
        lip.addQuadCurve(to: CGPoint(x: 0, y: lipY - ry * 0.06), control: CGPoint(x: -w * 0.46, y: lipY + ry * 0.30))
        lip.addQuadCurve(to: CGPoint(x: w * 0.88, y: lipY - ry * 0.08), control: CGPoint(x: w * 0.46, y: lipY + ry * 0.30))
        layer.stroke(lip, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.92, lineCap: .round, lineJoin: .round))

        var stem = Path()
        stem.move(to: CGPoint(x: 0, y: noseY + ry * 0.20))
        stem.addLine(to: CGPoint(x: 0, y: lipY - ry * 0.06))
        layer.stroke(stem, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.72, lineCap: .round))

        // Glossy wet black dog nose
        let nw = rx * 0.38
        let nh = ry * 0.28
        let noseRect = CGRect(x: -nw, y: noseY - nh * 0.55, width: nw * 2, height: nh * 1.1)
        let nosePath = Path(roundedRect: noseRect, cornerRadius: nh * 0.52)
        layer.fill(nosePath, with: .color(Color(red: 0.13, green: 0.10, blue: 0.12)))
        layer.stroke(nosePath, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.50))
        let shine = Path(ellipseIn: CGRect(x: -nw * 0.52, y: noseY - nh * 0.38, width: nw * 0.58, height: nh * 0.30))
        layer.fill(shine, with: .color(.white.opacity(0.65)))
    }

    // MARK: - Duck Bill (鸭子嘴 — Plump Mochi-Pillow Duckling Pout)
    private static func drawDuckBill(in layer: inout GraphicsContext, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat,
                                     open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double) {
        let o = CGFloat(min(1.0, max(0.0, open + clipStartle * 0.32)))
        let e = CGFloat(vowelE)
        let r = CGFloat(vowelO)
        let cocoaInk = Color(red: 0.32, green: 0.16, blue: 0.06)
        let w = rx * (0.94 + e * 0.08 - r * 0.14)
        let upperTop = -ry * (0.44 + o * 0.10)
        let seamY = ry * (0.04 - o * 0.06)
        let lowerBot = ry * (0.42 + o * 0.54)

        // 1. Soft rosy peach blushes beside plump bill cheeks
        let blushColor = Color(red: 1.0, green: 0.54, blue: 0.66).opacity(0.44)
        for side in [-1.0, 1.0] {
            let s = CGFloat(side)
            layer.fill(
                Path(ellipseIn: CGRect(x: s * w * 0.96 - w * 0.20, y: seamY - ry * 0.16, width: w * 0.40, height: ry * 0.30)),
                with: .color(blushColor)
            )
        }

        // 2. Plump rounded honey-apricot lower bill pillow
        let lowerW = w * 0.76
        var lower = Path()
        lower.move(to: CGPoint(x: -lowerW, y: seamY - ry * 0.04))
        lower.addCurve(to: CGPoint(x: 0, y: lowerBot),
                       control1: CGPoint(x: -lowerW * 1.04, y: lowerBot * 0.72),
                       control2: CGPoint(x: -lowerW * 0.48, y: lowerBot))
        lower.addCurve(to: CGPoint(x: lowerW, y: seamY - ry * 0.04),
                       control1: CGPoint(x: lowerW * 0.48, y: lowerBot),
                       control2: CGPoint(x: lowerW * 1.04, y: lowerBot * 0.72))
        lower.closeSubpath()
        let lowerGrad = Gradient(colors: [Color(red: 1.0, green: 0.70, blue: 0.18), Color(red: 0.96, green: 0.54, blue: 0.08)])
        layer.fill(lower, with: .linearGradient(lowerGrad, startPoint: CGPoint(x: 0, y: seamY), endPoint: CGPoint(x: 0, y: lowerBot)))
        layer.stroke(lower, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.68, lineCap: .round, lineJoin: .round))

        // 3. Cheerful open singing mouth + heart-coral tongue
        if o > 0.045 {
            let inW = lowerW * 0.80
            let inBot = lowerBot - ry * 0.14
            var inner = Path()
            inner.move(to: CGPoint(x: -inW, y: seamY))
            inner.addLine(to: CGPoint(x: inW, y: seamY))
            inner.addCurve(to: CGPoint(x: 0, y: inBot),
                           control1: CGPoint(x: inW * 0.94, y: inBot * 0.76),
                           control2: CGPoint(x: inW * 0.44, y: inBot))
            inner.addCurve(to: CGPoint(x: -inW, y: seamY),
                           control1: CGPoint(x: -inW * 0.44, y: inBot),
                           control2: CGPoint(x: -inW * 0.94, y: inBot * 0.76))
            inner.closeSubpath()
            layer.fill(inner, with: .color(Color(red: 0.68, green: 0.16, blue: 0.25)))

            layer.drawLayer { mouth in
                mouth.clip(to: inner)
                let tW = inW * 1.24
                let tH = max(ry * 0.28, (inBot - seamY) * 0.58)
                let tTop = inBot - tH * 0.62
                let tCol = Color(red: 1.0, green: 0.54, blue: 0.60)
                mouth.fill(Path(ellipseIn: CGRect(x: -tW * 0.50, y: tTop, width: tW * 0.62, height: tH)), with: .color(tCol))
                mouth.fill(Path(ellipseIn: CGRect(x: -tW * 0.12, y: tTop, width: tW * 0.62, height: tH)), with: .color(tCol))
                mouth.fill(
                    Path(ellipseIn: CGRect(x: -tW * 0.18, y: tTop + tH * 0.16, width: tW * 0.28, height: tH * 0.20)),
                    with: .color(Color(red: 1.0, green: 0.82, blue: 0.84).opacity(0.58))
                )
            }
        }

        // 4. Plump mochi-pillow sunny duckling upper bill (rounded puffy cheeks, zero sharp corners)
        let cheekY = seamY - ry * 0.08
        let midBotY = seamY + ry * (0.14 - o * 0.08)
        let sideDipY = seamY + ry * (0.12 - o * 0.04)
        var upper = Path()
        upper.move(to: CGPoint(x: 0, y: upperTop))
        upper.addCurve(to: CGPoint(x: w, y: cheekY),
                       control1: CGPoint(x: w * 0.48, y: upperTop),
                       control2: CGPoint(x: w * 1.04, y: upperTop * 0.62))
        upper.addCurve(to: CGPoint(x: w * 0.44, y: sideDipY),
                       control1: CGPoint(x: w * 0.98, y: sideDipY + ry * 0.04),
                       control2: CGPoint(x: w * 0.68, y: sideDipY + ry * 0.04))
        upper.addCurve(to: CGPoint(x: 0, y: midBotY),
                       control1: CGPoint(x: w * 0.26, y: sideDipY - ry * 0.02),
                       control2: CGPoint(x: w * 0.14, y: midBotY))
        upper.addCurve(to: CGPoint(x: -w * 0.44, y: sideDipY),
                       control1: CGPoint(x: -w * 0.14, y: midBotY),
                       control2: CGPoint(x: -w * 0.26, y: sideDipY - ry * 0.02))
        upper.addCurve(to: CGPoint(x: -w, y: cheekY),
                       control1: CGPoint(x: -w * 0.68, y: sideDipY + ry * 0.04),
                       control2: CGPoint(x: -w * 0.98, y: sideDipY + ry * 0.04))
        upper.addCurve(to: CGPoint(x: 0, y: upperTop),
                       control1: CGPoint(x: -w * 1.04, y: upperTop * 0.62),
                       control2: CGPoint(x: -w * 0.48, y: upperTop))
        upper.closeSubpath()

        let upperGrad = Gradient(stops: [
            .init(color: Color(red: 1.0, green: 0.86, blue: 0.34), location: 0),
            .init(color: Color(red: 1.0, green: 0.70, blue: 0.16), location: 0.55),
            .init(color: Color(red: 0.98, green: 0.56, blue: 0.10), location: 1.0)
        ])
        layer.fill(upper, with: .linearGradient(upperGrad, startPoint: CGPoint(x: 0, y: upperTop), endPoint: CGPoint(x: 0, y: midBotY + ry * 0.05)))
        layer.stroke(upper, with: .color(cocoaInk), style: StrokeStyle(lineWidth: inkWidth * 0.72, lineCap: .round, lineJoin: .round))

        // 5. Tiny tilted nostrils + juicy glossy highlights
        let nostrilColor = Color(red: 0.66, green: 0.28, blue: 0.04).opacity(0.55)
        for side in [-1.0, 1.0] {
            let s = CGFloat(side)
            layer.drawLayer { sub in
                sub.translateBy(x: s * w * 0.16, y: upperTop * 0.38)
                sub.rotate(by: Angle(radians: Double(s) * -0.25))
                sub.fill(Path(ellipseIn: CGRect(x: -w * 0.032, y: -ry * 0.042, width: w * 0.064, height: ry * 0.084)), with: .color(nostrilColor))
            }
        }
        layer.drawLayer { sub in
            sub.translateBy(x: -w * 0.42, y: upperTop * 0.42)
            sub.rotate(by: Angle(radians: -0.34))
            sub.fill(Path(ellipseIn: CGRect(x: -w * 0.16, y: -ry * 0.065, width: w * 0.32, height: ry * 0.13)), with: .color(.white.opacity(0.66)))
        }
        layer.fill(Path(ellipseIn: CGRect(x: -w * 0.14, y: upperTop * 0.74, width: w * 0.09, height: ry * 0.085)), with: .color(.white.opacity(0.66)))
        if o < 0.35 {
            layer.fill(
                Path(ellipseIn: CGRect(x: -w * 0.20, y: lowerBot - ry * 0.22, width: w * 0.40, height: ry * 0.09)),
                with: .color(Color(red: 1.0, green: 0.95, blue: 0.75).opacity(0.45 * Double(1 - o / 0.35)))
            )
        }
    }

    // MARK: - Resident Evil Mutant Maw (生化变异嘴)
    private static func drawMutantMaw(in layer: inout GraphicsContext, rx: CGFloat, ry: CGFloat, inkWidth: CGFloat,
                                      open: Double, vowelA: Double, vowelO: Double, vowelE: Double, clipStartle: Double) {
        let o = CGFloat(min(1.0, max(0.0, open + clipStartle * 0.40)))
        let baseR = min(rx, ry) * (0.64 + o * 0.54)
        let petals = 5
        let skinDark = Color(red: 0.26, green: 0.08, blue: 0.14)
        let fleshCrimson = Color(red: 0.64, green: 0.09, blue: 0.17)
        let abyss = Color(red: 0.08, green: 0.01, blue: 0.04)
        let fangIvory = Color(red: 0.95, green: 0.92, blue: 0.84)

        // Closed / scarred biohazard radial seam when silent
        if o < 0.045 {
            let scarRect = CGRect(x: -baseR * 0.88, y: -baseR * 0.88, width: baseR * 1.76, height: baseR * 1.76)
            layer.fill(Path(ellipseIn: scarRect), with: .color(skinDark.opacity(0.92)))
            layer.stroke(Path(ellipseIn: scarRect), with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.72))

            for i in 0..<petals {
                let ang = CGFloat(i) * (.pi * 2.0 / CGFloat(petals)) - .pi * 0.5
                var seam = Path()
                seam.move(to: .zero)
                seam.addLine(to: CGPoint(x: cos(ang) * baseR * 0.82, y: sin(ang) * baseR * 0.82))
                layer.stroke(seam, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.82, lineCap: .round))
            }
            let core = Path(ellipseIn: CGRect(x: -baseR * 0.16, y: -baseR * 0.16, width: baseR * 0.32, height: baseR * 0.32))
            layer.fill(core, with: .color(fleshCrimson))
            return
        }

        // Open blooming 5-petal split mandible petals
        let petalReach = baseR * (1.02 + o * 0.42)
        let petalSpread = (.pi / CGFloat(petals)) * (0.86 + o * 0.10)
        for i in 0..<petals {
            let ang = CGFloat(i) * (.pi * 2.0 / CGFloat(petals)) - .pi * 0.5
            let leftA = ang - petalSpread
            let rightA = ang + petalSpread
            let tip = CGPoint(x: cos(ang) * petalReach, y: sin(ang) * petalReach)
            let pL = CGPoint(x: cos(leftA) * baseR * 0.62, y: sin(leftA) * baseR * 0.62)
            let pR = CGPoint(x: cos(rightA) * baseR * 0.62, y: sin(rightA) * baseR * 0.62)
            let cL = CGPoint(x: cos(ang - petalSpread * 0.62) * petalReach * 0.86, y: sin(ang - petalSpread * 0.62) * petalReach * 0.86)
            let cR = CGPoint(x: cos(ang + petalSpread * 0.62) * petalReach * 0.86, y: sin(ang + petalSpread * 0.62) * petalReach * 0.86)

            var outerPetal = Path()
            outerPetal.move(to: .zero)
            outerPetal.addLine(to: pL)
            outerPetal.addQuadCurve(to: tip, control: cL)
            outerPetal.addQuadCurve(to: pR, control: cR)
            outerPetal.closeSubpath()
            layer.fill(outerPetal, with: .color(skinDark))
            layer.stroke(outerPetal, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.72, lineJoin: .round))

            // Raw crimson inner fleshy petal lining
            var innerPetal = Path()
            let inTip = CGPoint(x: cos(ang) * petalReach * 0.82, y: sin(ang) * petalReach * 0.82)
            let inL = CGPoint(x: cos(leftA) * baseR * 0.50, y: sin(leftA) * baseR * 0.50)
            let inR = CGPoint(x: cos(rightA) * baseR * 0.50, y: sin(rightA) * baseR * 0.50)
            innerPetal.move(to: .zero)
            innerPetal.addLine(to: inL)
            innerPetal.addQuadCurve(to: inTip, control: CGPoint(x: cos(ang - petalSpread * 0.46) * petalReach * 0.68, y: sin(ang - petalSpread * 0.46) * petalReach * 0.68))
            innerPetal.addQuadCurve(to: inR, control: CGPoint(x: cos(ang + petalSpread * 0.46) * petalReach * 0.68, y: sin(ang + petalSpread * 0.46) * petalReach * 0.68))
            innerPetal.closeSubpath()
            layer.fill(innerPetal, with: .color(fleshCrimson))

            // Jagged inward-curving fangs on each petal
            for fIdx in [-1, 0, 1] {
                let fa = ang + CGFloat(fIdx) * petalSpread * 0.36
                let baseDist = petalReach * (fIdx == 0 ? 0.68 : 0.54)
                let fangLen = baseR * (fIdx == 0 ? 0.30 : 0.24) * (0.75 + o * 0.35)
                let perp = fa + .pi * 0.5
                let halfW = baseR * 0.085
                let bx = cos(fa) * baseDist
                let by = sin(fa) * baseDist
                var fang = Path()
                fang.move(to: CGPoint(x: bx + cos(perp) * halfW, y: by + sin(perp) * halfW))
                fang.addLine(to: CGPoint(x: bx - cos(fa) * fangLen, y: by - sin(fa) * fangLen))
                fang.addLine(to: CGPoint(x: bx - cos(perp) * halfW, y: by - sin(perp) * halfW))
                fang.closeSubpath()
                layer.fill(fang, with: .color(fangIvory))
                layer.stroke(fang, with: .color(inkColor), style: StrokeStyle(lineWidth: max(0.9, inkWidth * 0.30), lineJoin: .round))
            }
        }

        // Deep glowing abyss throat in center
        let coreR = baseR * (0.44 + o * 0.14)
        let throat = Path(ellipseIn: CGRect(x: -coreR, y: -coreR, width: coreR * 2, height: coreR * 2))
        layer.fill(throat, with: .color(abyss))
        layer.stroke(throat, with: .color(Color(red: 0.85, green: 0.15, blue: 0.26).opacity(0.65)),
                     style: StrokeStyle(lineWidth: max(1.2, inkWidth * 0.45)))

        // Inner ring of tiny needle teeth + pulsing forked crimson tongue when loud
        let innerTeeth = 8
        for k in 0..<innerTeeth {
            let a = CGFloat(k) * (.pi * 2.0 / CGFloat(innerTeeth)) + 0.2
            let p = a + .pi * 0.5
            let hw = coreR * 0.14
            var tooth = Path()
            tooth.move(to: CGPoint(x: cos(a) * coreR + cos(p) * hw, y: sin(a) * coreR + sin(p) * hw))
            tooth.addLine(to: CGPoint(x: cos(a) * coreR * 0.62, y: sin(a) * coreR * 0.62))
            tooth.addLine(to: CGPoint(x: cos(a) * coreR - cos(p) * hw, y: sin(a) * coreR - sin(p) * hw))
            tooth.closeSubpath()
            layer.fill(tooth, with: .color(fangIvory.opacity(0.92)))
        }

        if o > 0.24 {
            let tendrilLen = coreR * (0.55 + o * 0.95)
            let sway = CGFloat(vowelE - vowelO) * coreR * 0.45
            var tendril = Path()
            tendril.move(to: CGPoint(x: 0, y: 0))
            tendril.addQuadCurve(to: CGPoint(x: sway, y: tendrilLen),
                                 control: CGPoint(x: -sway * 0.6, y: tendrilLen * 0.55))
            layer.stroke(tendril, with: .color(Color(red: 0.96, green: 0.20, blue: 0.34)),
                         style: StrokeStyle(lineWidth: max(2.0, coreR * 0.26), lineCap: .round))
        }
    }
}

/// Live singing photo view: displays the user's photo with the animated cartoon mouth overlaid at the chosen position.
struct PhotoMouthSingerView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var store: PhotoMouthStore
    @ObservedObject private var i18n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let mini: Bool
    let focusStage: Bool
    let openEditor: () -> Void
    let pickPhoto: () -> Void
    @State private var mouthState = StandaloneMouthState()
    @State private var hovered = false

    private var shouldAnimate: Bool {
        !reduceMotion || model.microphoneEnabled
    }

    var body: some View {
        if let image = store.image {
            GeometryReader { geo in
                let pad: CGFloat = mini ? 4 : 12
                let available = CGSize(width: max(1, geo.size.width - pad * 2),
                                       height: max(1, geo.size.height - pad * 2))
                let fitted = aspectFitRect(imageSize: image.size, in: available)
                let frameRect = fitted.offsetBy(dx: pad, dy: pad)
                let radius: CGFloat = mini ? 14 : 20

                ZStack {
                    // Ambient stage card glow behind the photo.
                    if !mini {
                        RoundedRectangle(cornerRadius: radius + 4, style: .continuous)
                            .fill(StudioTheme.accent.opacity(0.14))
                            .blur(radius: 22)
                            .frame(width: frameRect.width * 0.92, height: frameRect.height * 0.92)
                            .position(x: frameRect.midX, y: frameRect.midY)
                            .allowsHitTesting(false)
                    }

                    // Photo surface + animated cartoon mouth tightly coupled in exact image coordinates.
                    ZStack {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: frameRect.width, height: frameRect.height)

                        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !shouldAnimate || !(model.isPlaying || model.isRecording || model.microphoneEnabled || model.isTestingMic))) { timeline in
                            Canvas { context, size in
                                let now = timeline.date.timeIntervalSinceReferenceDate
                                mouthState.step(at: now, bridge: model.audio.bridge,
                                                micEnabled: model.microphoneEnabled,
                                                isPlaying: model.isPlaying,
                                                pose: .live,
                                                reduceMotion: reduceMotion)
                                let p = store.placement
                                let mouthCenter = CGPoint(x: size.width * p.x, y: size.height * p.y)
                                let mouthUnit = min(size.width, size.height) * p.scale
                                CartoonMouthPainter.draw(
                                    in: &context,
                                    center: mouthCenter,
                                    unit: mouthUnit,
                                    rotationDegrees: p.rotationDegrees,
                                    open: mouthState.mouthOpen,
                                    vowelA: mouthState.vowelA,
                                    vowelO: mouthState.vowelO,
                                    vowelE: mouthState.vowelE,
                                    clipStartle: mouthState.clipStartle,
                                    style: p.effectiveMouthStyle
                                )
                            }
                        }
                        .frame(width: frameRect.width, height: frameRect.height)
                        .allowsHitTesting(false)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.white.opacity(mini ? 0.18 : 0.14), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.45), radius: mini ? 8 : 18, x: 0, y: mini ? 4 : 8)
                    .position(x: frameRect.midX, y: frameRect.midY)
                    .overlay {
                        if !mini {
                            photoControlsOverlay(frameRect: frameRect)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
            }
            .overlay(alignment: .bottom) {
                if !mini && !model.microphoneEnabled && store.placement.effectiveMouthStyle != .none {
                    Text(L("启用麦克风后，照片上的嘴会跟着歌声开口"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.ultraThinMaterial.opacity(0.45), in: Capsule())
                        .overlay { Capsule().strokeBorder(StudioTheme.separator) }
                        .padding(.bottom, 2)
                        .allowsHitTesting(false)
                }
            }
        } else if !mini {
            emptyPhotoCard
        }
    }

    private func photoControlsOverlay(frameRect: CGRect) -> some View {
        HStack(spacing: 6) {
            Button(action: openEditor) {
                Label(L("裁剪") + " / " + L("嘴型"), systemImage: "crop")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(0.64), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.white.opacity(0.18)) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help(L("调整照片与嘴型"))

            Button(action: pickPhoto) {
                Label(L("换照片"), systemImage: "photo")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(0.64), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.white.opacity(0.18)) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help(L("选择照片"))
        }
        .position(x: frameRect.midX, y: frameRect.maxY - 22)
        .opacity(hovered ? 1 : 0.0)
        .animation(reduceMotion ? nil : StudioTheme.quick, value: hovered)
    }

    private var emptyPhotoCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(StudioTheme.accent.opacity(0.10))
                    .frame(width: 58, height: 58)
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(StudioTheme.action)
            }
            VStack(spacing: 4) {
                Text(L("上传照片，给它长一张会唱歌的嘴"))
                    .font(.system(size: focusStage ? 18 : 15, weight: .semibold, design: .rounded))
                Text(L("支持 PNG / JPG / HEIC，上传后可自由拖动、缩放和旋转嘴型位置"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(action: pickPhoto) {
                Label(L("选择照片…"), systemImage: "photo.on.rectangle.angled")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 14).frame(height: 32)
            }
            .buttonStyle(StudioActionStyle(emphasis: .primary))
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(StudioTheme.separator, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
        .padding(.horizontal, 24)
    }
}

/// Interactive editor sheet supporting both non-destructive photo cropping and drag/scale/rotate mouth placement.
struct PhotoMouthEditorSheet: View {
    private enum EditorTab: String, CaseIterable, Identifiable {
        case crop = "裁剪照片"
        case mouth = "调整嘴型"
        var id: String { rawValue }
    }

    private enum CropAspect: String, CaseIterable, Identifiable {
        case free = "自由"
        case square = "1:1"
        case landscape43 = "4:3"
        case portrait34 = "3:4"
        var id: String { rawValue }
        var ratio: CGFloat? {
            switch self {
            case .free: nil
            case .square: 1.0
            case .landscape43: 4.0 / 3.0
            case .portrait34: 3.0 / 4.0
            }
        }
    }

    private enum CropCorner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: SessionModel
    @ObservedObject var store: PhotoMouthStore
    @ObservedObject private var i18n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab: EditorTab = .mouth
    @State private var cropAspect: CropAspect = .free
    @State private var draft: PhotoMouthPlacement
    @State private var draftCrop: PhotoCropRect
    @State private var croppedPreview: NSImage?
    @State private var previewPose: MouthPreviewPose
    @State private var dragStart: PhotoMouthPlacement?
    @State private var scaleStart: (scale: Double, distance: CGFloat)?
    @State private var cropDragStart: PhotoCropRect?
    @State private var cropMouthDragStart: PhotoMouthPlacement?
    @State private var mouthState = StandaloneMouthState()
    @State private var mouthStyleDragGuard = HorizontalStripDragGuard()

    init(model: SessionModel, store: PhotoMouthStore, startInCrop: Bool = false) {
        self.model = model
        self.store = store
        _tab = State(initialValue: startInCrop ? .crop : .mouth)
        _draft = State(initialValue: store.placement)
        _draftCrop = State(initialValue: store.placement.effectiveCrop)
        _croppedPreview = State(initialValue: store.image)
        _previewPose = State(initialValue: model.microphoneEnabled ? .live : .ah)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L(tab == .crop ? "裁剪照片" : "调整嘴型")).font(.title2.bold())
                    Text(tab == .crop
                         ? L("拖动四个角调整裁剪范围，拖动框内平移画面")
                         : (draft.effectiveMouthStyle == .none
                            ? L("已移除嘴型，当前以纯照片模式展示。")
                            : L("拖动嘴部移动位置，拖右下角圆点缩放，拖上方圆点旋转")))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker(L("编辑"), selection: $tab) {
                    ForEach(EditorTab.allCases) { item in Text(L(item.rawValue)).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)
                Button {
                    if store.choosePhoto() {
                        draft = PhotoMouthPlacement()
                        draftCrop = .full
                        cropAspect = .free
                        rebuildCroppedPreview()
                    }
                } label: {
                    Label(L("换照片"), systemImage: "photo")
                }
            }

            Group {
                if tab == .crop {
                    cropCanvas
                } else {
                    mouthCanvas
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioTheme.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(StudioTheme.separator)
            }

            if tab == .crop {
                cropControls
            } else {
                mouthControls
            }

            Divider()

            HStack {
                if tab == .crop {
                    Button(L("还原整图")) {
                        applyCropChange(.full)
                        cropAspect = .free
                    }
                    .disabled(draftCrop.isFull)
                } else {
                    Button(L("重置嘴型")) {
                        var reset = PhotoMouthPlacement()
                        reset.crop = draftCrop.isFull ? nil : draftCrop
                        draft = reset
                    }
                }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                if tab == .crop {
                    Button(L("下一步：调嘴型")) {
                        rebuildCroppedPreview()
                        tab = .mouth
                    }
                }
                Button(L("保存")) {
                    var finalPlacement = draft
                    finalPlacement.crop = draftCrop.isFull ? nil : draftCrop.clamped
                    store.savePlacement(finalPlacement)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 700)
        .studioSheet()
        .onChange(of: tab) { _, newTab in
            if newTab == .mouth { rebuildCroppedPreview() }
        }
        .onAppear {
            rebuildCroppedPreview()
        }
    }

    private var cropControls: some View {
        HStack(spacing: 12) {
            Text(L("裁剪比例")).font(.callout).frame(width: 64, alignment: .leading)
            Picker(L("裁剪比例"), selection: $cropAspect) {
                ForEach(CropAspect.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: cropAspect) { _, aspect in
                guard let targetRatio = aspect.ratio, let orig = store.originalImage else { return }
                snapCrop(toAspect: targetRatio, imageSize: orig.size)
            }
            Spacer()
            if let orig = store.originalImage {
                let cw = Int((orig.size.width * draftCrop.width).rounded())
                let ch = Int((orig.size.height * draftCrop.height).rounded())
                Text("\(cw) × \(ch)")
                    .font(.system(size: 11, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 36)
    }

    private var mouthControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(L("嘴型样式")).font(.callout).frame(width: 64, alignment: .leading)
                HorizontalWheelDragStrip(height: 30, dragGuard: mouthStyleDragGuard) {
                    HStack(spacing: 6) {
                        ForEach(PhotoMouthStyle.allCases) { style in
                            let selected = draft.effectiveMouthStyle == style
                            Button {
                                guard !mouthStyleDragGuard.wasRecentlyDragged else { return }
                                draft.mouthStyle = style == .classic ? nil : style
                            } label: {
                                HStack(spacing: 4) {
                                    Text(style.badge).font(.system(size: 12))
                                    Text(style.displayName)
                                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                }
                                .foregroundStyle(selected ? StudioTheme.canvas : .primary)
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(
                                    selected ? StudioTheme.accent : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(selected ? StudioTheme.accent : StudioTheme.separator, lineWidth: 1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 30)
            }

            if draft.effectiveMouthStyle == .none {
                HStack(spacing: 8) {
                    Image(systemName: "photo.fill")
                        .foregroundStyle(StudioTheme.accent)
                    Text(L("已移除嘴型，当前以纯照片模式展示。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 12) {
                    Text(L("口型预览")).font(.callout).frame(width: 64, alignment: .leading)
                    Picker(L("口型预览"), selection: $previewPose) {
                        ForEach(MouthPreviewPose.allCases) { pose in
                            Text(L(pose.rawValue)).tag(pose)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                HStack(spacing: 12) {
                    Text(L("大小")).font(.callout).frame(width: 64, alignment: .leading)
                    Slider(value: $draft.scale, in: 0.06...0.65)
                    Text("\(Int((draft.scale * 100).rounded()))%")
                        .font(.system(size: 11, design: .monospaced)).monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }

                HStack(spacing: 12) {
                    Text(L("旋转")).font(.callout).frame(width: 64, alignment: .leading)
                    Slider(value: $draft.rotationDegrees, in: -180...180)
                    Text(String(format: "%+.0f°", draft.rotationDegrees))
                        .font(.system(size: 11, design: .monospaced)).monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                    Button(L("归零")) { draft.rotationDegrees = 0 }
                        .disabled(abs(draft.rotationDegrees) < 0.5)
                }
            }
        }
    }

    private func applyCropChange(_ newCrop: PhotoCropRect, fromStartCrop: PhotoCropRect? = nil, startDraft: PhotoMouthPlacement? = nil) {
        let clamped = newCrop.clamped
        if let orig = store.originalImage {
            let baseCrop = fromStartCrop ?? draftCrop
            let baseDraft = startDraft ?? draft
            draft = baseDraft.remapped(from: baseCrop, to: clamped, imageSize: orig.size)
        } else {
            draft.crop = clamped.isFull ? nil : clamped
        }
        draftCrop = clamped
    }

    private func snapCrop(toAspect targetRatio: CGFloat, imageSize: CGSize) {
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let imgAspect = imageSize.width / imageSize.height
        // Normalized width / height ratio needed to achieve pixel aspect ratio `targetRatio`.
        let normRatio = Double(targetRatio / imgAspect)
        let centerX = draftCrop.x + draftCrop.width * 0.5
        let centerY = draftCrop.y + draftCrop.height * 0.5
        var newW = draftCrop.width
        var newH = newW / normRatio
        if newH > 1.0 {
            newH = 1.0
            newW = newH * normRatio
        }
        if newW > 1.0 {
            newW = 1.0
            newH = newW / normRatio
        }
        newW = max(0.15, min(1.0, newW))
        newH = max(0.15, min(1.0, newH))
        let nx = min(1.0 - newW, max(0.0, centerX - newW * 0.5))
        let ny = min(1.0 - newH, max(0.0, centerY - newH * 0.5))
        applyCropChange(PhotoCropRect(x: nx, y: ny, width: newW, height: newH))
    }

    private func rebuildCroppedPreview() {
        guard let orig = store.originalImage else { croppedPreview = store.image; return }
        croppedPreview = PhotoMouthStore.croppedImage(from: orig, crop: draftCrop) ?? orig
    }

    private var cropCanvas: some View {
        GeometryReader { geo in
            if let orig = store.originalImage {
                let pad: CGFloat = 20
                let available = CGSize(width: max(1, geo.size.width - pad * 2),
                                       height: max(1, geo.size.height - pad * 2))
                let fitted = aspectFitRect(imageSize: orig.size, in: available)
                let imageRect = fitted.offsetBy(dx: pad, dy: pad)
                let cropBox = CGRect(
                    x: imageRect.minX + imageRect.width * draftCrop.x,
                    y: imageRect.minY + imageRect.height * draftCrop.y,
                    width: imageRect.width * draftCrop.width,
                    height: imageRect.height * draftCrop.height
                )

                ZStack {
                    Image(nsImage: orig)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: imageRect.width, height: imageRect.height)
                        .position(x: imageRect.midX, y: imageRect.midY)

                    // Dark translucent vignette outside the crop box.
                    Path { path in
                        path.addRect(imageRect)
                        path.addRect(cropBox)
                    }
                    .fill(Color.black.opacity(0.60), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)

                    // Subtle ghost indicator of where the mouth sits inside the crop box (hidden in pure-photo mode).
                    if draft.effectiveMouthStyle != .none {
                        let ghostCenter = CGPoint(
                            x: cropBox.minX + cropBox.width * draft.x,
                            y: cropBox.minY + cropBox.height * draft.y
                        )
                        let ghostUnit = min(cropBox.width, cropBox.height) * draft.scale
                        Canvas { context, _ in
                            CartoonMouthPainter.draw(
                                in: &context,
                                center: ghostCenter,
                                unit: ghostUnit,
                                rotationDegrees: draft.rotationDegrees,
                                open: 0,
                                vowelA: 0.34, vowelO: 0.33, vowelE: 0.33,
                                clipStartle: 0,
                                style: draft.effectiveMouthStyle
                            )
                        }
                        .opacity(0.55)
                        .allowsHitTesting(false)
                    }

                    // Rule-of-thirds guide lines + crisp border + pan gesture inside crop box.
                    ZStack {
                        Path { path in
                            let w = cropBox.width, h = cropBox.height
                            path.move(to: CGPoint(x: w / 3, y: 0)); path.addLine(to: CGPoint(x: w / 3, y: h))
                            path.move(to: CGPoint(x: w * 2 / 3, y: 0)); path.addLine(to: CGPoint(x: w * 2 / 3, y: h))
                            path.move(to: CGPoint(x: 0, y: h / 3)); path.addLine(to: CGPoint(x: w, y: h / 3))
                            path.move(to: CGPoint(x: 0, y: h * 2 / 3)); path.addLine(to: CGPoint(x: w, y: h * 2 / 3))
                        }
                        .stroke(Color.white.opacity(0.28), lineWidth: 0.8)

                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.92), lineWidth: 1.8)
                    }
                    .frame(width: cropBox.width, height: cropBox.height)
                    .contentShape(Rectangle())
                    .position(x: cropBox.midX, y: cropBox.midY)
                    .gesture(
                        DragGesture(coordinateSpace: .named("photoCropCanvas"))
                            .onChanged { value in
                                if cropDragStart == nil {
                                    cropDragStart = draftCrop
                                    cropMouthDragStart = draft
                                }
                                let start = cropDragStart ?? draftCrop
                                let dx = value.translation.width / max(1, imageRect.width)
                                let dy = value.translation.height / max(1, imageRect.height)
                                let nx = min(1.0 - start.width, max(0.0, start.x + dx))
                                let ny = min(1.0 - start.height, max(0.0, start.y + dy))
                                applyCropChange(
                                    PhotoCropRect(x: nx, y: ny, width: start.width, height: start.height),
                                    fromStartCrop: start,
                                    startDraft: cropMouthDragStart
                                )
                            }
                            .onEnded { _ in
                                cropDragStart = nil
                                cropMouthDragStart = nil
                            }
                    )

                    // 4 draggable corner handles for resizing the crop rectangle.
                    ForEach(CropCorner.allCases, id: \.self) { corner in
                        let pos = cornerPoint(corner, in: cropBox)
                        Circle()
                            .fill(StudioTheme.accent)
                            .frame(width: 18, height: 18)
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                            .position(pos)
                            .gesture(
                                DragGesture(coordinateSpace: .named("photoCropCanvas"))
                                    .onChanged { value in
                                        if cropDragStart == nil {
                                            cropDragStart = draftCrop
                                            cropMouthDragStart = draft
                                        }
                                        let start = cropDragStart ?? draftCrop
                                        let resized = resizeCrop(from: start, corner: corner,
                                                                 translation: value.translation,
                                                                 imageRect: imageRect,
                                                                 imageSize: orig.size)
                                        applyCropChange(resized, fromStartCrop: start, startDraft: cropMouthDragStart)
                                    }
                                    .onEnded { _ in
                                        cropDragStart = nil
                                        cropMouthDragStart = nil
                                    }
                            )
                    }
                }
                .coordinateSpace(name: "photoCropCanvas")
            } else {
                emptyEditorPlaceholder
            }
        }
    }

    private func cornerPoint(_ corner: CropCorner, in rect: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    private func resizeCrop(from start: PhotoCropRect, corner: CropCorner, translation: CGSize,
                            imageRect: CGRect, imageSize: CGSize) -> PhotoCropRect {
        let minSize = 0.14
        let dx = Double(translation.width / max(1, imageRect.width))
        let dy = Double(translation.height / max(1, imageRect.height))
        let startRight = start.x + start.width
        let startBottom = start.y + start.height

        var left = start.x
        var right = startRight
        var top = start.y
        var bottom = startBottom

        switch corner {
        case .topLeft:
            left = min(startRight - minSize, max(0, start.x + dx))
            top = min(startBottom - minSize, max(0, start.y + dy))
        case .topRight:
            right = max(start.x + minSize, min(1, startRight + dx))
            top = min(startBottom - minSize, max(0, start.y + dy))
        case .bottomLeft:
            left = min(startRight - minSize, max(0, start.x + dx))
            bottom = max(start.y + minSize, min(1, startBottom + dy))
        case .bottomRight:
            right = max(start.x + minSize, min(1, startRight + dx))
            bottom = max(start.y + minSize, min(1, startBottom + dy))
        }

        var w = right - left
        var h = bottom - top

        if let targetRatio = cropAspect.ratio, imageSize.width > 0, imageSize.height > 0 {
            let normRatio = Double(targetRatio / (imageSize.width / imageSize.height))
            // Keep opposite corner anchored while enforcing aspect ratio.
            let maxW: Double
            let maxH: Double
            switch corner {
            case .topLeft:     maxW = startRight; maxH = startBottom
            case .topRight:    maxW = 1 - start.x; maxH = startBottom
            case .bottomLeft:  maxW = startRight; maxH = 1 - start.y
            case .bottomRight: maxW = 1 - start.x; maxH = 1 - start.y
            }
            h = w / normRatio
            if h > maxH {
                h = maxH
                w = h * normRatio
            }
            if w > maxW {
                w = maxW
                h = w / normRatio
            }
            let minW = min(maxW, max(minSize, minSize * normRatio))
            let minH = minW / normRatio
            if w < minW || h < minH {
                w = minW
                h = minH
            }
            switch corner {
            case .topLeft:     left = startRight - w; top = startBottom - h
            case .topRight:    top = startBottom - h
            case .bottomLeft:  left = startRight - w
            case .bottomRight: break
            }
        }

        return PhotoCropRect(x: left, y: top, width: w, height: h).clamped
    }

    private var mouthCanvas: some View {
        GeometryReader { geo in
            if let image = croppedPreview ?? store.image {
                let pad: CGFloat = 18
                let available = CGSize(width: max(1, geo.size.width - pad * 2),
                                       height: max(1, geo.size.height - pad * 2))
                let fitted = aspectFitRect(imageSize: image.size, in: available)
                let imageRect = fitted.offsetBy(dx: pad, dy: pad)
                let mouthCenter = CGPoint(
                    x: imageRect.minX + imageRect.width * draft.x,
                    y: imageRect.minY + imageRect.height * draft.y
                )
                let mouthUnit = min(imageRect.width, imageRect.height) * draft.scale
                let boxHalfW = max(24, mouthUnit * 0.58)
                let boxHalfH = max(20, mouthUnit * 0.48)
                let rad = draft.rotationDegrees * .pi / 180.0
                let cosA = CGFloat(cos(rad))
                let sinA = CGFloat(sin(rad))

                let rotateOffset = CGPoint(x: 0, y: -(boxHalfH + 26))
                let rotateHandlePos = CGPoint(
                    x: mouthCenter.x + rotateOffset.x * cosA - rotateOffset.y * sinA,
                    y: mouthCenter.y + rotateOffset.x * sinA + rotateOffset.y * cosA
                )
                let scaleOffset = CGPoint(x: boxHalfW, y: boxHalfH)
                let scaleHandlePos = CGPoint(
                    x: mouthCenter.x + scaleOffset.x * cosA - scaleOffset.y * sinA,
                    y: mouthCenter.y + scaleOffset.x * sinA + scaleOffset.y * cosA
                )

                ZStack {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: imageRect.width, height: imageRect.height)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .position(x: imageRect.midX, y: imageRect.midY)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("photoEditorCanvas"))
                                .onChanged { value in
                                    let nx = (value.location.x - imageRect.minX) / max(1, imageRect.width)
                                    let ny = (value.location.y - imageRect.minY) / max(1, imageRect.height)
                                    draft.x = min(0.96, max(0.04, nx))
                                    draft.y = min(0.96, max(0.04, ny))
                                }
                        )

                    if draft.effectiveMouthStyle != .none {
                        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion && previewPose == .live && !model.microphoneEnabled)) { timeline in
                            Canvas { context, _ in
                                let now = timeline.date.timeIntervalSinceReferenceDate
                                mouthState.step(at: now, bridge: model.audio.bridge,
                                                micEnabled: model.microphoneEnabled,
                                                isPlaying: model.isPlaying,
                                                pose: previewPose,
                                                reduceMotion: reduceMotion)
                                CartoonMouthPainter.draw(
                                    in: &context,
                                    center: mouthCenter,
                                    unit: mouthUnit,
                                    rotationDegrees: draft.rotationDegrees,
                                    open: mouthState.mouthOpen,
                                    vowelA: mouthState.vowelA,
                                    vowelO: mouthState.vowelO,
                                    vowelE: mouthState.vowelE,
                                    clipStartle: mouthState.clipStartle,
                                    style: draft.effectiveMouthStyle
                                )
                            }
                        }
                        .allowsHitTesting(false)

                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(StudioTheme.accent.opacity(0.85),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                .frame(width: boxHalfW * 2, height: boxHalfH * 2)
                            Path { path in
                                path.move(to: CGPoint(x: 0, y: -boxHalfH))
                                path.addLine(to: CGPoint(x: 0, y: -(boxHalfH + 22)))
                            }
                            .stroke(StudioTheme.accent.opacity(0.75), lineWidth: 1.5)
                            .frame(width: 2, height: 2)
                        }
                        .frame(width: boxHalfW * 2, height: boxHalfH * 2)
                        .contentShape(Rectangle())
                        .rotationEffect(.degrees(draft.rotationDegrees))
                        .position(mouthCenter)
                        .gesture(
                            DragGesture(coordinateSpace: .named("photoEditorCanvas"))
                                .onChanged { value in
                                    let start = dragStart ?? draft
                                    if dragStart == nil { dragStart = draft }
                                    let nx = start.x + value.translation.width / max(1, imageRect.width)
                                    let ny = start.y + value.translation.height / max(1, imageRect.height)
                                    draft.x = min(0.96, max(0.04, nx))
                                    draft.y = min(0.96, max(0.04, ny))
                                }
                                .onEnded { _ in dragStart = nil }
                        )

                        handleKnob(systemImage: "arrow.triangle.2.circlepath", fill: StudioTheme.lavender)
                            .position(rotateHandlePos)
                            .gesture(
                                DragGesture(coordinateSpace: .named("photoEditorCanvas"))
                                    .onChanged { value in
                                        let dx = value.location.x - mouthCenter.x
                                        let dy = value.location.y - mouthCenter.y
                                        var deg = atan2(dy, dx) * 180.0 / .pi + 90.0
                                        if deg > 180 { deg -= 360 }
                                        if deg < -180 { deg += 360 }
                                        draft.rotationDegrees = abs(deg) < 3.0 ? 0 : deg
                                    }
                            )
                            .help(L("拖动旋转嘴型"))

                        handleKnob(systemImage: "arrow.up.left.and.arrow.down.right", fill: StudioTheme.accent)
                            .position(scaleHandlePos)
                            .gesture(
                                DragGesture(coordinateSpace: .named("photoEditorCanvas"))
                                    .onChanged { value in
                                        let dist = max(12, hypot(value.location.x - mouthCenter.x, value.location.y - mouthCenter.y))
                                        if scaleStart == nil {
                                            scaleStart = (draft.scale, max(18, hypot(boxHalfW, boxHalfH)))
                                        }
                                        if let start = scaleStart {
                                            let ratio = Double(dist / start.distance)
                                            draft.scale = min(0.65, max(0.06, start.scale * ratio))
                                        }
                                    }
                                    .onEnded { _ in scaleStart = nil }
                            )
                            .help(L("拖动缩放嘴型大小"))
                    }
                }
                .coordinateSpace(name: "photoEditorCanvas")
            } else {
                emptyEditorPlaceholder
            }
        }
    }

    private var emptyEditorPlaceholder: some View {
        VStack(spacing: 12) {
            Text(L("还没有选择照片")).foregroundStyle(.secondary)
            Button(L("选择照片…")) {
                if store.choosePhoto() {
                    draft = PhotoMouthPlacement()
                    draftCrop = .full
                    rebuildCroppedPreview()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleKnob(systemImage: String, fill: Color) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(StudioTheme.canvas)
            .frame(width: 24, height: 24)
            .background(fill, in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.5) }
            .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 2)
    }
}
