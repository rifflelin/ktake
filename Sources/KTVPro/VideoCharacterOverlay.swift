import SwiftUI
import AppKit

/// Character overlay option displayed on top of MV / Screen Capture video & exported video frames.
enum VideoCharacterOverlayKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case none = "none"
    case flowerMascot = "flowerMascot"
    case photoMouth = "photoMouth"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "不叠加"
        case .flowerMascot: "花小梨"
        case .photoMouth: "照片"
        }
    }

    var stageLabel: String {
        switch self {
        case .none: "无挂件"
        case .flowerMascot: "花小梨"
        case .photoMouth: "照片"
        }
    }

    var icon: String {
        switch self {
        case .none: "eye.slash"
        case .flowerMascot: "camera.macro"
        case .photoMouth: "photo.on.rectangle.angled"
        }
    }
}

/// Resolution-independent normalized placement for the video character overlay (shared by live stage & MP4 export).
struct VideoCharacterOverlayLayout: Codable, Equatable, Sendable {
    static let defaultCenterX: Double = 0.86
    static let defaultCenterY: Double = 0.78
    static let defaultScale: Double = 1.0
    static let minScale: Double = 0.45
    static let maxScale: Double = 2.40
    static let baseFractionOfMinDim: CGFloat = 0.24

    var kind: VideoCharacterOverlayKind = .flowerMascot
    /// Normalized center X in [0.06, 0.94] relative to video stage / export canvas width.
    var centerX: Double = VideoCharacterOverlayLayout.defaultCenterX
    /// Normalized center Y in [0.08, 0.92] relative to video stage / export canvas height.
    var centerY: Double = VideoCharacterOverlayLayout.defaultCenterY
    /// Uniform scale multiplier relative to default mini size (1.0 = 24% of min(width, height)).
    var scale: Double = VideoCharacterOverlayLayout.defaultScale

    var clamped: VideoCharacterOverlayLayout {
        VideoCharacterOverlayLayout(
            kind: kind,
            centerX: min(0.94, max(0.06, centerX.isFinite ? centerX : Self.defaultCenterX)),
            centerY: min(0.92, max(0.08, centerY.isFinite ? centerY : Self.defaultCenterY)),
            scale: min(Self.maxScale, max(Self.minScale, scale.isFinite ? scale : Self.defaultScale))
        )
    }

    /// Computes the exact resolution-independent square frame inside any container size (stage, preview, or full export canvas),
    /// clamping the center by the overlay half-extent so the character is never sliced off-frame at any scale or aspect ratio.
    func overlayRect(in container: CGSize) -> CGRect {
        let c = clamped
        let w = max(1, container.width)
        let h = max(1, container.height)
        let minDim = min(w, h)
        let rawDim = minDim * Self.baseFractionOfMinDim * CGFloat(c.scale)
        let dim = min(minDim * 0.82, max(12, rawDim))
        let half = dim * 0.5
        let cx = min(max(half, w * CGFloat(c.centerX)), max(half, w - half))
        let cy = min(max(half, h * CGFloat(c.centerY)), max(half, h - half))
        return CGRect(x: cx - half, y: cy - half, width: dim, height: dim)
    }

    /// Clamps a normalized center to the visible half-extent bounds inside `container`
    /// so dragging away from edges never hits a "sticky wall" dead-zone at high scales.
    func clampedCenter(cx: Double, cy: Double, in container: CGSize) -> (x: Double, y: Double) {
        let rect = overlayRect(in: container)
        let w = max(1, Double(container.width))
        let h = max(1, Double(container.height))
        let halfW = Double(rect.width * 0.5) / w
        let halfH = Double(rect.height * 0.5) / h
        let minX = min(0.5, max(0.06, halfW))
        let maxX = max(0.5, min(0.94, 1.0 - halfW))
        let minY = min(0.5, max(0.08, halfH))
        let maxY = max(0.5, min(0.92, 1.0 - halfH))
        return (
            x: min(maxX, max(minX, cx.isFinite ? cx : Self.defaultCenterX)),
            y: min(maxY, max(minY, cy.isFinite ? cy : Self.defaultCenterY))
        )
    }

    private static let defaultsKey = "ktake.videoCharacterOverlayLayout.v1"

    static func loadSaved() -> VideoCharacterOverlayLayout {
        let defaults = QAEnvironment.defaults
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(VideoCharacterOverlayLayout.self, from: data) {
            return decoded.clamped
        }
        // Migrate cleanly from legacy stageVisualMode on first run
        let legacy = defaults.string(forKey: "stageVisualMode") ?? StageVisualMode.flowerMascot.rawValue
        let kind: VideoCharacterOverlayKind
        switch legacy {
        case StageVisualMode.photoMouth.rawValue: kind = .photoMouth
        case StageVisualMode.ambient.rawValue: kind = .none
        default: kind = .flowerMascot
        }
        return VideoCharacterOverlayLayout(kind: kind)
    }

    static func save(_ layout: VideoCharacterOverlayLayout) {
        if let data = try? JSONEncoder().encode(layout.clamped) {
            QAEnvironment.defaults.set(data, forKey: defaultsKey)
        }
    }
}

@MainActor
final class VideoOverlayStore: ObservableObject {
    @Published var layout: VideoCharacterOverlayLayout {
        didSet {
            let clean = layout.clamped
            if clean != layout {
                layout = clean
                return
            }
            VideoCharacterOverlayLayout.save(clean)
        }
    }

    init() {
        self.layout = VideoCharacterOverlayLayout.loadSaved()
    }

    func setKind(_ kind: VideoCharacterOverlayKind) {
        layout.kind = kind
    }

    func hide() {
        layout.kind = .none
    }

    func resetTransform() {
        var next = layout
        next.centerX = VideoCharacterOverlayLayout.defaultCenterX
        next.centerY = VideoCharacterOverlayLayout.defaultCenterY
        next.scale = VideoCharacterOverlayLayout.defaultScale
        layout = next
    }
}

/// Interactive floating 花小梨 / 照片 overlay for MV & Screen Capture video stages.
/// Only the character frame itself captures pointer events; clicks outside pass straight through to the underlying video/window.
struct DraggableVideoCharacterOverlay: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var overlayStore: VideoOverlayStore
    @ObservedObject var photoMouth: PhotoMouthStore
    let focusStage: Bool
    let openPhotoEditor: () -> Void
    let pickPhoto: () -> Void

    @State private var hovered = false
    @State private var dragStart: (x: Double, y: Double)? = nil
    @State private var resizeStartScale: Double? = nil
    @State private var pinchStartScale: Double? = nil

    private var isInteracting: Bool {
        dragStart != nil || resizeStartScale != nil || pinchStartScale != nil
    }

    var body: some View {
        let layout = overlayStore.layout.clamped
        if layout.kind != .none {
            GeometryReader { geo in
                let rect = layout.overlayRect(in: geo.size)
                let pad: CGFloat = 14
                let hitW = max(132, rect.width + pad * 2)
                let hitH = max(84, rect.height + pad * 2)
                characterBox(layout: layout, rect: rect, containerSize: geo.size, pad: pad)
                    .frame(width: hitW, height: hitH)
                    .position(x: rect.midX, y: rect.midY)
            }
            .coordinateSpace(name: "videoOverlayCanvas")
            .onChange(of: overlayStore.layout.kind) { _, _ in
                hovered = false
                dragStart = nil
                resizeStartScale = nil
                pinchStartScale = nil
            }
        }
    }

    @ViewBuilder
    private func characterBox(layout: VideoCharacterOverlayLayout, rect: CGRect, containerSize: CGSize, pad: CGFloat) -> some View {
        let showChrome = hovered || isInteracting
        ZStack {
            Group {
                if layout.kind == .flowerMascot {
                    FlowerSingerView(model: model, mini: true, focusStage: focusStage)
                        .frame(width: rect.width, height: rect.height)
                        .background(.ultraThinMaterial.opacity(0.32), in: Circle())
                        .overlay { Circle().strokeBorder(StudioTheme.separator) }
                        .allowsHitTesting(false)
                } else if layout.kind == .photoMouth {
                    if photoMouth.image != nil {
                        PhotoMouthSingerView(
                            model: model,
                            store: photoMouth,
                            mini: true,
                            focusStage: focusStage,
                            openEditor: openPhotoEditor,
                            pickPhoto: pickPhoto
                        )
                        .frame(width: rect.width, height: rect.height)
                        .allowsHitTesting(false)
                    } else {
                        Button(action: pickPhoto) {
                            VStack(spacing: 6) {
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: max(18, rect.width * 0.22), weight: .light))
                                    .foregroundStyle(StudioTheme.accent)
                                Text(L("点击选照片"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                            .frame(width: rect.width, height: rect.height)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(StudioTheme.accent.opacity(0.6), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if showChrome {
                RoundedRectangle(cornerRadius: layout.kind == .flowerMascot ? rect.width * 0.5 : 16, style: .continuous)
                    .strokeBorder(StudioTheme.accent.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    .frame(width: rect.width, height: rect.height)
                    .allowsHitTesting(false)

                // Top-left quick action & top-right remove button — strictly INSIDE padded hover bounds
                VStack {
                    HStack {
                        if layout.kind == .photoMouth {
                            Button(action: photoMouth.image != nil ? openPhotoEditor : pickPhoto) {
                                Image(systemName: photoMouth.image != nil ? "crop" : "photo.badge.plus")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(.black.opacity(0.82), in: Circle())
                                    .overlay { Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
                            }
                            .buttonStyle(.plain)
                            .help(photoMouth.image != nil ? "调整照片裁剪与嘴型" : "选择舞台照片")
                        } else {
                            Button { overlayStore.resetTransform() } label: {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(.black.opacity(0.82), in: Circle())
                                    .overlay { Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
                            }
                            .buttonStyle(.plain)
                            .help(L("重置默认位置与大小（也可双击重置）"))
                        }
                        Spacer()
                        Button { overlayStore.hide() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(StudioTheme.live.opacity(0.94), in: Circle())
                                .overlay { Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1) }
                        }
                        .buttonStyle(.plain)
                        .help(L("从画面上去掉（可随时在顶部栏重新开启）"))
                    }
                    Spacer()
                }
                .padding(4)

                // Bottom row: bottom-left mouse-friendly scale controls (− 100% +) & bottom-right resize knob (zero overlap at all scales)
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Button {
                                let stepped = ((layout.scale - 0.10) * 20).rounded() / 20
                                overlayStore.layout.scale = max(VideoCharacterOverlayLayout.minScale, stepped)
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.plain)
                            .help(L("缩小挂件"))
                            Text("\(Int((layout.scale * 100).rounded()))%")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .monospacedDigit()
                            Button {
                                let stepped = ((layout.scale + 0.10) * 20).rounded() / 20
                                overlayStore.layout.scale = min(VideoCharacterOverlayLayout.maxScale, stepped)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 16, height: 16)
                            }
                            .buttonStyle(.plain)
                            .help(L("放大挂件"))
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.78), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.8) }

                        Spacer(minLength: 4)

                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(StudioTheme.accent.opacity(0.95), in: Circle())
                            .overlay { Circle().strokeBorder(.white.opacity(0.45), lineWidth: 1) }
                            .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named("videoOverlayCanvas"))
                                    .onChanged { value in
                                        if resizeStartScale == nil {
                                            resizeStartScale = layout.scale
                                        }
                                        let base = resizeStartScale ?? layout.scale
                                        let delta = (value.translation.width + value.translation.height) * 0.5
                                        let ref = max(80, min(containerSize.width, containerSize.height) * 0.24)
                                        let next = base + Double(delta / ref)
                                        overlayStore.layout.scale = min(VideoCharacterOverlayLayout.maxScale,
                                                                        max(VideoCharacterOverlayLayout.minScale, next))
                                    }
                                    .onEnded { _ in
                                        resizeStartScale = nil
                                    }
                            )
                            .help(L("拖动缩放大小（也可点左下角 − / + 或双指捏合）"))
                    }
                }
                .padding(4)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            overlayStore.resetTransform()
        }
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named("videoOverlayCanvas"))
                .onChanged { value in
                    if dragStart == nil {
                        dragStart = layout.clampedCenter(cx: layout.centerX, cy: layout.centerY, in: containerSize)
                    }
                    guard let start = dragStart, containerSize.width > 1, containerSize.height > 1 else { return }
                    let nx = start.x + Double(value.translation.width / containerSize.width)
                    let ny = start.y + Double(value.translation.height / containerSize.height)
                    let clampedPt = layout.clampedCenter(cx: nx, cy: ny, in: containerSize)
                    overlayStore.layout.centerX = clampedPt.x
                    overlayStore.layout.centerY = clampedPt.y
                }
                .onEnded { _ in
                    dragStart = nil
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { mag in
                    if pinchStartScale == nil {
                        pinchStartScale = layout.scale
                    }
                    let base = pinchStartScale ?? layout.scale
                    overlayStore.layout.scale = min(VideoCharacterOverlayLayout.maxScale,
                                                    max(VideoCharacterOverlayLayout.minScale, base * Double(mag)))
                }
                .onEnded { _ in
                    pinchStartScale = nil
                }
        )
        .help(L("拖动自由移动位置 · 拖拽右下角或双指捏合缩放 · 双击重置 · 点击 × 去掉"))
    }
}

/// Interactive overlay manipulation chrome rendered directly on top of ShareExportSheet's live video preview.
struct SharePreviewVideoOverlayControl: View {
    let previewRect: CGRect
    @Binding var layout: VideoCharacterOverlayLayout
    let disabled: Bool
    let onChanged: () -> Void

    @State private var hovered = false
    @State private var dragStart: (x: Double, y: Double)? = nil
    @State private var resizeStartScale: Double? = nil

    var body: some View {
        let clamped = layout.clamped
        if clamped.kind != .none, previewRect.width > 10, previewRect.height > 10 {
            let box = clamped.overlayRect(in: previewRect.size)
            let absCenterX = previewRect.minX + box.midX
            let absCenterY = previewRect.minY + box.midY
            let active = hovered || dragStart != nil || resizeStartScale != nil

            let pad: CGFloat = 10
            let visualW = max(14, box.width)
            let visualH = max(14, box.height)
            let hitW = max(48, visualW + pad * 2)
            let hitH = max(48, visualH + pad * 2)

            ZStack {
                RoundedRectangle(cornerRadius: clamped.kind == .flowerMascot ? visualW * 0.5 : 8, style: .continuous)
                    .strokeBorder(
                        StudioTheme.accent.opacity(active ? 0.95 : 0.48),
                        style: StrokeStyle(lineWidth: active ? 1.6 : 1.0, dash: [4, 3])
                    )
                    .frame(width: visualW, height: visualH)
                    .allowsHitTesting(false)

                if active && !disabled {
                    // Top-right remove button — strictly INSIDE padded hover bounds
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                layout.kind = .none
                                onChanged()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 18, height: 18)
                                    .background(StudioTheme.live.opacity(0.95), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help(L("从导出画面去掉"))
                        }
                        Spacer()
                    }
                    .padding(2)

                    // Bottom-right resize knob — strictly INSIDE padded hover bounds
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(StudioTheme.accent.opacity(0.95), in: Circle())
                                .highPriorityGesture(
                                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                        .onChanged { val in
                                            guard !disabled else { return }
                                            if resizeStartScale == nil { resizeStartScale = clamped.scale }
                                            let base = resizeStartScale ?? clamped.scale
                                            let delta = (val.translation.width + val.translation.height) * 0.5
                                            let ref = max(36, min(previewRect.width, previewRect.height) * 0.24)
                                            layout.scale = min(VideoCharacterOverlayLayout.maxScale,
                                                               max(VideoCharacterOverlayLayout.minScale, base + Double(delta / ref)))
                                            onChanged()
                                        }
                                        .onEnded { _ in resizeStartScale = nil }
                                )
                                .help(L("拖拽缩放挂件大小"))
                        }
                    }
                    .padding(2)
                }
            }
            .frame(width: hitW, height: hitH)
            .contentShape(Rectangle())
            .position(x: absCenterX, y: absCenterY)
            .onHover { hovered = $0 }
            .onChange(of: layout.kind) { _, _ in
                hovered = false
                dragStart = nil
                resizeStartScale = nil
            }
            .onChange(of: disabled) { _, isDisabled in
                if isDisabled {
                    hovered = false
                    dragStart = nil
                    resizeStartScale = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { val in
                        guard !disabled else { return }
                        if dragStart == nil {
                            dragStart = clamped.clampedCenter(cx: clamped.centerX, cy: clamped.centerY, in: previewRect.size)
                        }
                        guard let start = dragStart else { return }
                        let nx = start.x + Double(val.translation.width / previewRect.width)
                        let ny = start.y + Double(val.translation.height / previewRect.height)
                        let clampedPt = clamped.clampedCenter(cx: nx, cy: ny, in: previewRect.size)
                        layout.centerX = clampedPt.x
                        layout.centerY = clampedPt.y
                        onChanged()
                    }
                    .onEnded { _ in dragStart = nil }
            )
        }
    }
}
