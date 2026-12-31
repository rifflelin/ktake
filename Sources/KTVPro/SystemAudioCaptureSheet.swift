import AppKit
import AVFoundation
import SwiftUI

struct SystemAudioCaptureSheet: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var capture: SystemAudioCaptureService
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTargetID: String = ""
    @State private var songTitle: String = ""
    @State private var songArtist: String = ""
    @State private var captureVideoToStage: Bool = true
    @State private var enableLiveVocalRemoval: Bool = true
    @State private var autoMuteSource: Bool = true
    @State private var starting: Bool = false
    @State private var localError: String?

    private var selectedTarget: CapturableMediaTarget? {
        capture.targets.first(where: { $0.id == selectedTargetID }) ?? capture.targets.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if capture.appBundleReplacedOnDisk {
                        bundleReplacedBanner
                    } else if capture.permissionDenied {
                        permissionBanner
                    }

                    targetSection
                    metadataSection
                    optionsSection

                    if let err = localError ?? capture.errorText {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(StudioTheme.live)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(StudioTheme.live)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.live.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }
            Divider()
            footerActions
        }
        .frame(width: 610, height: 560)
        .background(StudioTheme.chrome)
        .task {
            await capture.refreshTargets()
            if let first = capture.targets.first {
                selectedTargetID = first.id
                if !first.suggestedSongTitle.isEmpty {
                    applySuggestedTitle(first.suggestedSongTitle)
                }
            }
        }
        .onChange(of: selectedTargetID) { _, _ in
            if let suggested = selectedTarget?.suggestedSongTitle, !suggested.isEmpty {
                applySuggestedTitle(suggested)
            } else {
                songTitle = ""
                songArtist = ""
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(StudioTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("舞台实时捕获开唱"))
                    .font(.system(size: 15, weight: .bold))
                Text(L("选中浏览器或音乐/视频窗口后，画面直投主舞台中央，实时 AI 消音伴唱并可直接录歌"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("关闭")) { dismiss() }
                .disabled(starting)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private var bundleReplacedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(StudioTheme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("检测到 KTake 已更新，请重启应用"))
                    .font(.system(size: 13, weight: .semibold))
                Text(L("应用已更新，请重启 KTake 后继续使用，无需重新开启录屏权限。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(L("立即重启 KTake")) {
                capture.relaunchCurrentAppBundle()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(StudioTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.accent.opacity(0.35)))
    }

    private var permissionBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 20))
                .foregroundStyle(StudioTheme.amber)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("需要「屏幕与系统音频录制」权限"))
                    .font(.system(size: 13, weight: .semibold))
                Text(L("授权后请重启 KTake。若系统设置开关已打开仍提示无权限，请先选中 KTake 点左下角「−」移除旧条目，再重新添加并重启。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            VStack(spacing: 6) {
                Button(L("打开系统设置")) {
                    capture.requestScreenCapturePermission()
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(u)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(StudioTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.amber.opacity(0.35)))
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("1. 选择要捕获的浏览器标签窗口或音乐软件"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    Task {
                        await capture.refreshTargets()
                        if capture.targets.first(where: { $0.id == selectedTargetID }) == nil,
                           let first = capture.targets.first {
                            selectedTargetID = first.id
                        }
                    }
                } label: {
                    Label(capture.loadingTargets ? "刷新中…" : "刷新窗口列表", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .disabled(capture.loadingTargets || starting)
            }

            Picker(L("目标窗口"), selection: $selectedTargetID) {
                ForEach(capture.targets) { t in
                    let sub: String = {
                        if !t.windowTitle.isEmpty { return " — \(t.windowTitle)" }
                        if !t.hasVideoWindow { return "（\(L("仅音频"))）" }
                        return ""
                    }()
                    Text("\(t.displayName)\(sub)").tag(t.id)
                }
            }
            .labelsHidden()
            .disabled(starting || capture.targets.isEmpty)

            if let target = selectedTarget, !target.windowTitle.isEmpty {
                Text(L("当前窗口：\(target.windowTitle)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("2. 曲目命名（用于实时录唱归档及可选入库）"))
                .font(.system(size: 12.5, weight: .semibold))
            HStack(spacing: 10) {
                TextField(L("歌曲名（默认自动提取浏览器标题）"), text: $songTitle)
                    .textFieldStyle(.roundedBorder)
                    .disabled(starting)
                TextField(L("歌手（可选）"), text: $songArtist)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .disabled(starting)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("3. 舞台实时开唱设置"))
                .font(.system(size: 12.5, weight: .semibold))

            Toggle(L("将目标窗口画面投射到舞台中央"), isOn: $captureVideoToStage)
                .disabled(starting)

            Toggle(L("开启 ⚡ 极速消人声伴唱（支持原唱/伴唱调节与升降调）"), isOn: $enableLiveVocalRemoval)
                .disabled(starting)

            if enableLiveVocalRemoval {
                Text(L("实时消除画面中的人声并自动对齐音画，打开即唱。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(L("自动静音目标软件原声（防止重音）"), isOn: $autoMuteSource)
                    .disabled(starting || !enableLiveVocalRemoval)
                Text(L("仅静音你选中的播放窗口，不影响其他软件提示音。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            Text(L("开启后仅实时捕获与消人声，点击底部「开始录音」再同步录制"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L("取消")) { dismiss() }
                .disabled(starting)
            Button {
                startStageCapture()
            } label: {
                HStack(spacing: 6) {
                    if starting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "play.tv.fill")
                    }
                    Text(starting ? "正在启动舞台捕获…" : "进入舞台实时开唱")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(starting || selectedTarget == nil)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func applySuggestedTitle(_ suggested: String) {
        for sep in [" - ", " — ", " – "] {
            if let range = suggested.range(of: sep) {
                let left = String(suggested[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(suggested[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    songArtist = left
                    songTitle = right
                    return
                }
            }
        }
        songTitle = suggested
        songArtist = ""
    }

    private func startStageCapture() {
        guard let target = selectedTarget else { return }
        localError = nil
        starting = true
        Task {
            do {
                if model.isPlaying { model.togglePlayback() }
                model.stopTakePlayback()
                try await capture.startCapture(
                    target: target,
                    songTitle: songTitle,
                    songArtist: songArtist,
                    recordVideo: captureVideoToStage && target.hasVideoWindow,
                    enableLiveVocalRemoval: enableLiveVocalRemoval,
                    autoMuteExternalSource: autoMuteSource,
                    autoStartArchiveRecording: false
                )
                starting = false
                model.status = "实时捕获已启动（未开始录制）：正在实时消人声「\(capture.activeSongTitle)」，点击下方「开始录音」同步录制声音与画面。"
                model.showToast(
                    capture.sourceAutoMuted
                        ? "🎬 已进入实时捕获（已静音原软件），点击底部「开始录音」同步录制声音与画面"
                        : "🎬 已进入实时捕获，点击底部「开始录音」同步录制声音与画面",
                    kind: .success,
                    seconds: 4.5
                )
                dismiss()
            } catch {
                starting = false
                localError = error.localizedDescription
            }
        }
    }
}

/// Hardware-accelerated 60 fps `AVSampleBufferDisplayLayer` host for live captured window video,
/// bypassing SwiftUI per-frame view diffing and supporting direct click & scroll pass-through to the target window.
private struct LiveCaptureVideoSurfaceView: NSViewRepresentable {
    let capture: SystemAudioCaptureService
    let videoWidth: Int
    let videoHeight: Int
    let interactive: Bool

    func makeNSView(context: Context) -> LiveCaptureVideoNSView {
        let view = LiveCaptureVideoNSView()
        view.configure(capture: capture, videoWidth: videoWidth, videoHeight: videoHeight, interactive: interactive)
        return view
    }

    func updateNSView(_ nsView: LiveCaptureVideoNSView, context: Context) {
        nsView.configure(capture: capture, videoWidth: videoWidth, videoHeight: videoHeight, interactive: interactive)
    }

    static func dismantleNSView(_ nsView: LiveCaptureVideoNSView, coordinator: ()) {
        nsView.stopDisplayLoop()
    }
}

private final class LiveCaptureVideoNSView: NSView {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private weak var capture: SystemAudioCaptureService?
    private var videoWidth: Int = 1920
    private var videoHeight: Int = 1080
    private var interactive: Bool = false
    private var displayTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(capture: SystemAudioCaptureService, videoWidth: Int, videoHeight: Int, interactive: Bool) {
        self.capture = capture
        self.videoWidth = max(1, videoWidth)
        self.videoHeight = max(1, videoHeight)
        self.interactive = interactive
        window?.invalidateCursorRects(for: self)
        startDisplayLoopIfNeeded()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        displayLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startDisplayLoopIfNeeded()
        } else {
            stopDisplayLoop()
        }
    }

    private func startDisplayLoopIfNeeded() {
        guard displayTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard let capture = self.capture,
                      let sample = capture.popNextDisplaySampleBuffer() else { return }
                if self.displayLayer.status == .failed {
                    self.displayLayer.flush()
                }
                self.displayLayer.enqueue(sample)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    func stopDisplayLoop() {
        displayTimer?.invalidate()
        displayTimer = nil
        displayLayer.flushAndRemoveImage()
    }

    private func renderedVideoRect() -> CGRect {
        let bw = bounds.width
        let bh = bounds.height
        guard bw > 1, bh > 1, videoWidth > 0, videoHeight > 0 else { return bounds }
        let videoAspect = CGFloat(videoWidth) / CGFloat(videoHeight)
        let viewAspect = bw / bh
        if viewAspect > videoAspect {
            let h = bh
            let w = h * videoAspect
            return CGRect(x: (bw - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = bw
            let h = w / videoAspect
            return CGRect(x: 0, y: (bh - h) * 0.5, width: w, height: h)
        }
    }

    private func normalizedPoint(for event: NSEvent) -> (CGFloat, CGFloat, CGPoint)? {
        let pt = convert(event.locationInWindow, from: nil)
        let rect = renderedVideoRect()
        guard rect.width > 1, rect.height > 1, rect.contains(pt) else { return nil }
        let u = (pt.x - rect.minX) / rect.width
        let v = 1.0 - (pt.y - rect.minY) / rect.height
        return (u, v, pt)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if interactive {
            addCursorRect(renderedVideoRect(), cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard interactive, let (u, v, pt) = normalizedPoint(for: event), let capture else {
            super.mouseDown(with: event)
            return
        }
        showClickRipple(at: pt)
        let clicks = event.clickCount
        MainActor.assumeIsolated {
            _ = capture.forwardClick(normalizedX: u, normalizedY: v, clickCount: clicks, rightClick: false)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard interactive, let (u, v, pt) = normalizedPoint(for: event), let capture else {
            super.rightMouseDown(with: event)
            return
        }
        showClickRipple(at: pt)
        MainActor.assumeIsolated {
            _ = capture.forwardClick(normalizedX: u, normalizedY: v, clickCount: 1, rightClick: true)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactive, let (u, v, _) = normalizedPoint(for: event), let capture else {
            super.scrollWheel(with: event)
            return
        }
        MainActor.assumeIsolated {
            capture.forwardScroll(
                normalizedX: u,
                normalizedY: v,
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas
            )
        }
    }

    private func showClickRipple(at point: CGPoint) {
        let ripple = CAShapeLayer()
        let r: CGFloat = 14
        ripple.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
        ripple.position = point
        ripple.fillColor = NSColor(red: 1.0, green: 0.65, blue: 0.76, alpha: 0.25).cgColor
        ripple.strokeColor = NSColor(red: 1.0, green: 0.65, blue: 0.76, alpha: 0.9).cgColor
        ripple.lineWidth = 2.0
        layer?.addSublayer(ripple)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.5
        scale.toValue = 1.5
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.28
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { ripple.removeFromSuperlayer() }
        ripple.add(group, forKey: "clickRipple")
        CATransaction.commit()
    }
}

/// Dedicated non-overlapping top status & action bar rendered ABOVE the stage video during live capture
/// (zero pixels overlapping the captured browser/music-app window).
struct LiveCaptureTopBar: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var capture: SystemAudioCaptureService
    @ObservedObject var overlayStore: VideoOverlayStore
    let pickPhoto: () -> Void
    let hasPhoto: Bool
    var onSearchLyrics: (() -> Void)? = nil
    var onEnterFullscreen: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    let isTakeRecording = model.isRecording && model.isRecordingLiveCapture
                    Circle()
                        .fill(isTakeRecording ? StudioTheme.live : Color(red: 0.34, green: 0.87, blue: 0.62))
                        .frame(width: 7, height: 7)
                    Text(isTakeRecording ? (capture.hasLiveVideo ? "同步录制声音与画面" : "同步录制声音") : "实时捕获中")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(isTakeRecording ? StudioTheme.live : .white)
                    if isTakeRecording {
                        CaptureRecordingClockText(clockStore: model.clockStore)
                    }

                    // Compact input meter
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12)).frame(width: 40, height: 4)
                        Capsule()
                            .fill(LinearGradient(colors: [StudioTheme.accent, StudioTheme.amber], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(3, 40 * CGFloat(capture.inputLevel)), height: 4)
                    }

                    if capture.liveMonitorActive {
                        Text(capture.activeEngineBackendLabel.isEmpty
                             ? L("⚡ 极速消人声 · 准备中")
                             : capture.activeEngineBackendLabel)
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(StudioTheme.accent)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(StudioTheme.accent.opacity(0.16), in: Capsule())
                            .fixedSize()
                    }
                    if capture.sourceAutoMuted {
                        Text(capture.singleAppMuted ? "单软件已静音" : "原软件已静音")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.15), in: Capsule())
                    } else if capture.liveMonitorActive {
                        Text(L("若听见双声请调低原软件音量"))
                            .font(.system(size: 10))
                            .foregroundStyle(StudioTheme.amber)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 7) {
                    // Compact video character overlay switcher (无挂件 / 花小梨 / 照片)
                    HStack(spacing: 2) {
                        ForEach(VideoCharacterOverlayKind.allCases) { kind in
                            let selected = overlayStore.layout.kind == kind
                            Button {
                                overlayStore.setKind(kind)
                                if kind == .photoMouth && !hasPhoto {
                                    pickPhoto()
                                }
                            } label: {
                                Label(L(kind.stageLabel), systemImage: kind.icon)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(selected ? StudioTheme.lyricGlow : .secondary)
                                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                                    .background(selected ? StudioTheme.accent.opacity(0.22) : .clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help(kind == .none ? L("从视频画面上去掉挂件") : "在捕获画面上叠加「\(L(kind.label))」（可自由拖动与缩放）")
                        }
                    }
                    .padding(2)
                    .background(Color.white.opacity(0.06), in: Capsule())
                    .overlay { Capsule().strokeBorder(StudioTheme.separator) }

                    if capture.canInteractWithTargetWindow {
                        Button {
                            capture.activateTargetWindow()
                        } label: {
                            Label(L("切到原窗口"), systemImage: "macwindow.on.rectangle")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(StudioTheme.inset, in: Capsule())
                                .overlay(Capsule().strokeBorder(StudioTheme.separator))
                        }
                        .buttonStyle(.plain)
                        .help(L("将目标浏览器/音乐软件窗口置顶到前台进行操作"))
                    }

                    // Archive captured accompaniment clip to library without stopping live capture
                    Button {
                        if capture.isRecordingArchiveClip {
                            model.saveLiveCaptureClipToLibrary()
                        } else {
                            model.startLiveCaptureClipRecording(includeVideo: capture.hasLiveVideo)
                        }
                    } label: {
                        Label(
                            capture.isRecordingArchiveClip
                                ? "存片段入库 (\(formatClock(capture.archiveClipSeconds)))"
                                : "录伴奏入库",
                            systemImage: capture.isRecordingArchiveClip ? "square.and.arrow.down.fill" : "record.circle"
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(capture.isRecordingArchiveClip ? StudioTheme.canvas : StudioTheme.amber)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(capture.isRecordingArchiveClip ? StudioTheme.amber : StudioTheme.amber.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(StudioTheme.amber.opacity(0.5)))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isFinalizing)
                    .help(capture.isRecordingArchiveClip ? "结束片段录制并保存到曲库（不影响实时捕获）" : "录制当前捕获的伴奏/画面片段并保存到曲库")

                    if let onSearchLyrics {
                        Button {
                            onSearchLyrics()
                        } label: {
                            Label(L("搜歌词"), systemImage: "text.magnifyingglass")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(StudioTheme.inset, in: Capsule())
                                .overlay(Capsule().strokeBorder(StudioTheme.separator))
                        }
                        .buttonStyle(.plain)
                        .help(L("在实时捕获舞台中搜索并同步显示歌词"))
                    }

                    if let onEnterFullscreen {
                        Button {
                            onEnterFullscreen()
                        } label: {
                            Label(L("全屏"), systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(StudioTheme.accent.opacity(0.24), in: Capsule())
                                .overlay(Capsule().strokeBorder(StudioTheme.accent.opacity(0.55)))
                        }
                        .buttonStyle(.plain)
                        .help(L("进入全屏演唱模式（支持画中画挂件、悬浮歌词与自动隐藏播控栏，按 Esc 退出）"))
                    }

                    Button {
                        model.stopLiveCaptureAndDiscard()
                    } label: {
                        Label(L("退出捕获"), systemImage: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(StudioTheme.inset, in: Capsule())
                            .overlay(Capsule().strokeBorder(StudioTheme.separator))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isFinalizing)
                    .help(L("退出实时捕获"))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(StudioTheme.library)

            if let hint = capture.interactionHint {
                HStack(spacing: 8) {
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.amber)
                    Text(hint)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(StudioTheme.amber.opacity(0.12))
            }

            StudioTheme.separator.frame(height: 1)
        }
    }

    private func formatClock(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Renders the live captured browser/window video 100% unobstructed in the center of KTake's main stage
/// with 60 fps hardware display and click/scroll pass-through (all controls live in KTake's native bars).
struct LiveCaptureStageSurface: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var capture: SystemAudioCaptureService

    var body: some View {
        ZStack {
            Color.black

            if capture.hasLiveVideo {
                LiveCaptureVideoSurfaceView(
                    capture: capture,
                    videoWidth: capture.liveVideoWidth,
                    videoHeight: capture.liveVideoHeight,
                    interactive: capture.canInteractWithTargetWindow
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !capture.hasLiveVideo || !capture.hasReceivedFirstVideoFrame {
                VStack(spacing: 14) {
                    Image(systemName: capture.hasLiveVideo ? "tv.and.mediabox" : "waveform.circle.fill")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(StudioTheme.accent.opacity(0.85))
                    Text(capture.activeSongTitle.isEmpty ? "正在等待目标窗口画面与音频…" : capture.activeSongTitle)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(capture.hasLiveVideo
                         ? "正在接收目标窗口高清画面并同步 ⚡ 实时消音缓冲…"
                         : "纯音频实时捕获模式 · 正在实时分离人声与伴奏")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(24)
                .allowsHitTesting(false)
            }
        }
    }
}

private struct CaptureRecordingClockText: View {
    @ObservedObject var clockStore: PlaybackClockStore

    var body: some View {
        Text(timeLabel(clockStore.recordingSeconds))
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .monospacedDigit()
    }
}
