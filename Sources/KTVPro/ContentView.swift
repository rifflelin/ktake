import SwiftUI
import AVKit
import AppKit
import UniformTypeIdentifiers

private var accent: Color { StudioTheme.accent }

struct ContentView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject private var i18n = AppLocalization.shared
    @ObservedObject private var themeStore = AppThemeStore.shared
    @ObservedObject private var updateChecker = AppUpdateChecker.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropping = false
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var lyricSearch: LyricSearchContext?
    @State private var takeReview: TakeReviewRequest?
    @State private var takeReviewAutoShare = false
    @State private var lyricNavigator = false
    @State private var lyricistMode = false
    @State private var mediaSourceBrowser = false
    @State private var mediaSourceInitialQuery: String? = nil
    @State private var addSongHubSheet = false
    @State private var baiduNetdiskSheet = false
    @State private var pluginManagerSheet = false
    @State private var systemCaptureSheet = false
    @State private var requestedPunch: (Take, PracticeRange, String?)?
    @State private var focusStage = false
    @State private var videoFullscreen = false
    @State private var showFullscreenHUD = true
    @State private var fullscreenHudHideTask: Task<Void, Never>? = nil
    @State private var enteredNativeWindowFullscreen = false
    @AppStorage("librarySidebarCollapsed", store: QAEnvironment.defaults) private var sidebarCollapsed = false
    @AppStorage("librarySidebarWidth", store: QAEnvironment.defaults) private var storedSidebarWidth = 288.0
    @State private var draggingSidebarWidth: Double? = nil
    @State private var dragStartSidebarWidth: Double? = nil
    @State private var hoveringSidebarDivider = false
    @AppStorage("autoFocusStageOnRecord", store: QAEnvironment.defaults) private var autoFocusStageOnRecord = false
    @AppStorage("stageVisualMode", store: QAEnvironment.defaults) private var visualModeRaw = StageVisualMode.flowerMascot.rawValue
    @State private var autoFocusedDuringTake = false
    @State private var editingPhotoMouth = false
    @State private var photoEditorStartInCrop = false
    @StateObject private var photoMouth = PhotoMouthStore()
    @StateObject private var videoOverlay = VideoOverlayStore()

    private var visualMode: StageVisualMode {
        StageVisualMode(rawValue: visualModeRaw) ?? .flowerMascot
    }

    private var effectiveSidebarWidth: CGFloat {
        let raw = draggingSidebarWidth ?? storedSidebarWidth
        return CGFloat(min(520.0, max(220.0, raw.isFinite ? raw : 288.0)))
    }

    private func toggleSidebarCollapsed() {
        let next = !sidebarCollapsed
        if reduceMotion {
            sidebarCollapsed = next
        } else {
            withAnimation(StudioTheme.stageSpring) { sidebarCollapsed = next }
        }
    }

    private var isStageSpaceShortcutEnabled: Bool {
        !model.isPlayAlongActive
            && takeReview == nil
            && model.pendingPunchCapture == nil
            && lyricSearch == nil
            && !lyricNavigator
            && !lyricistMode
            && !editingPhotoMouth
            && !model.showSettings
            && !addSongHubSheet
            && !pluginManagerSheet
            && !baiduNetdiskSheet
            && !mediaSourceBrowser
            && !systemCaptureSheet
            && model.activeWebPlugin == nil
    }

    var body: some View {
        applySecondarySheets(
            to: applyPrimarySheets(
                to: applyWorkspaceChrome(to: mainScaffold)
            )
        )
    }

    private var canEnterVideoFullscreen: Bool {
        model.showsVideo || model.isLiveCapturingStage
    }

    private func revealFullscreenHUDTemporarily() {
        fullscreenHudHideTask?.cancel()
        if !showFullscreenHUD {
            withAnimation(.easeOut(duration: 0.18)) { showFullscreenHUD = true }
        }
        fullscreenHudHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.6))
            guard !Task.isCancelled, videoFullscreen, !seeking else { return }
            withAnimation(.easeInOut(duration: 0.25)) { showFullscreenHUD = false }
        }
    }

    private func enterVideoFullscreen() {
        guard canEnterVideoFullscreen else { return }
        withAnimation(.easeInOut(duration: 0.22)) {
            videoFullscreen = true
            showFullscreenHUD = true
        }
        revealFullscreenHUDTemporarily()
        if let win = NSApp.keyWindow, !win.styleMask.contains(.fullScreen) {
            enteredNativeWindowFullscreen = true
            win.toggleFullScreen(nil)
        }
    }

    private func exitVideoFullscreen() {
        fullscreenHudHideTask?.cancel()
        fullscreenHudHideTask = nil
        withAnimation(.easeInOut(duration: 0.20)) {
            videoFullscreen = false
            showFullscreenHUD = true
        }
        if enteredNativeWindowFullscreen {
            enteredNativeWindowFullscreen = false
            if let win = NSApp.keyWindow, win.styleMask.contains(.fullScreen) {
                win.toggleFullScreen(nil)
            }
        }
    }

    @ViewBuilder
    private var mainScaffold: some View {
        Group {
            if videoFullscreen && canEnterVideoFullscreen {
                fullscreenVideoCinemaStage
            } else {
        VStack(spacing: 0) {
            header
            StudioTheme.separator.frame(height: 1)
            HStack(spacing: 0) {
                if !focusStage && !sidebarCollapsed {
                    LibrarySidebar(model: model, accent: accent, reviewTake: {
                        takeReviewAutoShare = false
                        takeReview = model.beginTakeReview($0)
                    }, shareTake: {
                        takeReviewAutoShare = true
                        takeReview = model.beginTakeReview($0)
                    }, openMediaSources: { initialQuery in
                        if model.isPlaying { model.togglePlayback() }
                        model.stopTakePlayback()
                        let enabled = model.mediaSourceStore.enabledSources
                        if enabled.count == 1, let only = enabled.first, only.kind.isWebPlugin {
                            model.openWebPlugin(only, initialQuery: initialQuery)
                        } else {
                            mediaSourceInitialQuery = initialQuery
                            mediaSourceBrowser = true
                        }
                    }, openAddSongHub: {
                        if model.isPlaying { model.togglePlayback() }
                        model.stopTakePlayback()
                        addSongHubSheet = true
                    }, onCollapse: {
                        toggleSidebarCollapsed()
                    })
                    .frame(width: effectiveSidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))

                    // Draggable sidebar width resizer (double-click to reset default 288pt)
                    ZStack {
                        Color.clear
                        Rectangle()
                            .fill(hoveringSidebarDivider || draggingSidebarWidth != nil ? accent.opacity(0.8) : StudioTheme.separator)
                            .frame(width: hoveringSidebarDivider || draggingSidebarWidth != nil ? 2 : 1)
                    }
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside && !hoveringSidebarDivider {
                            hoveringSidebarDivider = true
                            NSCursor.resizeLeftRight.push()
                        } else if !inside && hoveringSidebarDivider {
                            hoveringSidebarDivider = false
                            NSCursor.pop()
                        }
                    }
                    .onDisappear {
                        if hoveringSidebarDivider {
                            hoveringSidebarDivider = false
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                if dragStartSidebarWidth == nil {
                                    dragStartSidebarWidth = Double(effectiveSidebarWidth)
                                }
                                let base = dragStartSidebarWidth ?? 288.0
                                draggingSidebarWidth = min(520.0, max(220.0, base + Double(value.translation.width)))
                            }
                            .onEnded { value in
                                let base = dragStartSidebarWidth ?? Double(effectiveSidebarWidth)
                                let finalWidth = min(520.0, max(220.0, base + Double(value.translation.width)))
                                storedSidebarWidth = finalWidth
                                draggingSidebarWidth = nil
                                dragStartSidebarWidth = nil
                            }
                    )
                    .onTapGesture(count: 2) {
                        storedSidebarWidth = 288.0
                        draggingSidebarWidth = nil
                    }
                    .help(L("左右拖动调整曲库/录音侧边栏宽度，双击恢复默认宽度"))
                }
                VStack(spacing: 0) {
                    if model.isLiveCapturingStage {
                        LiveCaptureTopBar(
                            model: model,
                            capture: model.systemCapture,
                            overlayStore: videoOverlay,
                            pickPhoto: pickStagePhoto,
                            hasPhoto: photoMouth.image != nil,
                            onSearchLyrics: openLyricSearch,
                            onEnterFullscreen: enterVideoFullscreen
                        )
                            .transition(.opacity)
                    }
                    PlayAlongControls(model: model, standardStage: videoWorkspace, searchLyrics: openLyricSearch)
                    transport
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                if !focusStage {
                    StudioTheme.separator.frame(width: 1)
                    inspector
                        .frame(width: 294)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : StudioTheme.stageSpring, value: focusStage)
            StudioTheme.separator.frame(height: 1)
            footer
        }
            }
        }
        .background(videoFullscreen && canEnterVideoFullscreen ? Color.black : StudioTheme.chrome)
        .onChange(of: canEnterVideoFullscreen) { allowed in
            if !allowed && videoFullscreen {
                exitVideoFullscreen()
            }
        }
        .background {
            StageSpacePlayMonitor(
                isEnabled: isStageSpaceShortcutEnabled,
                onSpace: {
                    if model.isLiveCapturingStage && model.systemCapture.canInteractWithTargetWindow {
                        model.systemCapture.toggleTargetPlayPause()
                    } else if model.canToggleStagePlayback {
                        model.togglePlayback()
                    }
                },
                onEscape: {
                    if videoFullscreen {
                        exitVideoFullscreen()
                        return true
                    }
                    if focusStage {
                        toggleFocusStage(false)
                        return true
                    }
                    return false
                }
            )
            .frame(width: 0, height: 0)
        }
    }

    // MARK: - Desktop Cinema Fullscreen Stage (MV + Screen Capture)

    private var fullscreenVideoCinemaStage: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Full-bleed video surface (Screen Capture or MV)
            if model.isLiveCapturingStage {
                LiveCaptureStageSurface(model: model, capture: model.systemCapture)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MovieSurface(player: model.isStreamingMV ? model.streamingMVPlayer : model.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // 2. Draggable & scalable 花小梨 / 照片 overlay
            if videoOverlay.layout.kind != .none {
                DraggableVideoCharacterOverlay(
                    model: model,
                    overlayStore: videoOverlay,
                    photoMouth: photoMouth,
                    focusStage: true,
                    openPhotoEditor: { photoEditorStartInCrop = false; editingPhotoMouth = true },
                    pickPhoto: pickStagePhoto
                )
            }

            // 3. Floating synced karaoke lyrics at bottom-center (non-blocking)
            if !model.lyrics.lines.isEmpty && !model.hideLyricsOverMV {
                VStack {
                    Spacer()
                    StageLyricDisplay(
                        model: model,
                        compact: true,
                        focusStage: true,
                        upperFocus: false,
                        forceDarkSurface: true,
                        searchLyrics: openLyricSearch,
                        openLyricist: { lyricistMode = true }
                    )
                    .frame(height: 150)
                    .frame(maxWidth: 920)
                    .padding(.horizontal, 28)
                    .background(
                        LinearGradient(
                            stops: [
                                .init(color: Color.black.opacity(0.0), location: 0.0),
                                .init(color: Color.black.opacity(0.58), location: 0.35),
                                .init(color: Color.black.opacity(0.74), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .padding(.bottom, showFullscreenHUD ? 110 : 20)
                    .allowsHitTesting(false)
                }
                .animation(.easeInOut(duration: 0.22), value: showFullscreenHUD)
            }

            // 4. Translucent auto-hiding Cinema HUD (Top Bar + Bottom Transport Bar)
            if showFullscreenHUD {
                VStack(spacing: 0) {
                    // Top bar
                    HStack(spacing: 10) {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(model.isRecording ? StudioTheme.live : accent)
                                .frame(width: 8, height: 8)
                            Text(model.isLiveCapturingStage
                                 ? (model.systemCapture.activeSongTitle.isEmpty ? "屏幕捕获全屏" : model.systemCapture.activeSongTitle)
                                 : model.songTitle)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if model.isRecording {
                                RecordingClockText(clockStore: model.clockStore)
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundStyle(StudioTheme.live)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(StudioTheme.live.opacity(0.18), in: Capsule())
                            }
                        }

                        Spacer(minLength: 12)

                        // Quick overlay switcher (花小梨 / 照片 / 无)
                        HStack(spacing: 2) {
                            ForEach(VideoCharacterOverlayKind.allCases) { kind in
                                let selected = videoOverlay.layout.kind == kind
                                Button {
                                    videoOverlay.setKind(kind)
                                    if kind == .photoMouth && photoMouth.image == nil { pickStagePhoto() }
                                    revealFullscreenHUDTemporarily()
                                } label: {
                                    Label(L(kind.stageLabel), systemImage: kind.icon)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(selected ? StudioTheme.lyricGlow : .white.opacity(0.84))
                                        .padding(.horizontal, 9).padding(.vertical, 4.5)
                                        .background(selected ? accent.opacity(0.32) : .clear, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .overlay { Capsule().strokeBorder(Color.white.opacity(0.18)).allowsHitTesting(false) }

                        if !model.lyrics.lines.isEmpty && model.lyrics.hasChineseLyrics {
                            let scriptActive = model.lyricScriptMode != .original
                            Button {
                                model.cycleLyricScriptMode()
                                revealFullscreenHUDTemporarily()
                            } label: {
                                Text(L(model.lyricScriptMode.pillLabel))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(scriptActive ? StudioTheme.accent : .white.opacity(0.72))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(scriptActive ? StudioTheme.accent.opacity(0.24) : Color.black.opacity(0.65), in: Capsule())
                                    .overlay { Capsule().strokeBorder(scriptActive ? StudioTheme.accent.opacity(0.55) : Color.white.opacity(0.18)).allowsHitTesting(false) }
                            }
                            .buttonStyle(.plain)
                            .help(L(model.lyricScriptMode.helpText))
                        }

                        if !model.lyrics.lines.isEmpty && model.lyrics.hasAnnotations {
                            Button {
                                model.showJapaneseRomaji.toggle()
                                revealFullscreenHUDTemporarily()
                            } label: {
                                Text(L("歌词注音"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(model.showJapaneseRomaji ? StudioTheme.accent : .white.opacity(0.72))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(model.showJapaneseRomaji ? StudioTheme.accent.opacity(0.24) : Color.black.opacity(0.65), in: Capsule())
                                    .overlay { Capsule().strokeBorder(model.showJapaneseRomaji ? StudioTheme.accent.opacity(0.55) : Color.white.opacity(0.18)).allowsHitTesting(false) }
                            }
                            .buttonStyle(.plain)
                        }

                        if !model.lyrics.lines.isEmpty {
                            Button {
                                model.hideLyricsOverMV.toggle()
                                revealFullscreenHUDTemporarily()
                            } label: {
                                Label(model.hideLyricsOverMV ? "显示歌词" : "藏歌词", systemImage: model.hideLyricsOverMV ? "text.bubble" : "eye.slash")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Color.black.opacity(0.65), in: Capsule())
                                    .overlay { Capsule().strokeBorder(Color.white.opacity(0.18)).allowsHitTesting(false) }
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            exitVideoFullscreen()
                        } label: {
                            Label(L("退出全屏"), systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Color.white.opacity(0.18), in: Capsule())
                                .overlay { Capsule().strokeBorder(Color.white.opacity(0.30)).allowsHitTesting(false) }
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                    .padding(.bottom, 16)
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0.76), Color.black.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    Spacer()

                    // Bottom floating translucent transport dock
                    VStack(spacing: 10) {
                        if !model.isLiveCapturingStage && model.duration > 0.1 {
                            FullscreenTransportTimeline(
                                model: model,
                                clockStore: model.clockStore,
                                seeking: $seeking,
                                seekPosition: $seekPosition,
                                onFinishScrub: { revealFullscreenHUDTemporarily() }
                            )
                        }

                        HStack(spacing: 14) {
                            // Play / Pause
                            Button {
                                if model.isLiveCapturingStage && model.systemCapture.canInteractWithTargetWindow {
                                    model.systemCapture.toggleTargetPlayPause()
                                } else {
                                    model.togglePlayback()
                                }
                                revealFullscreenHUDTemporarily()
                            } label: {
                                let showingPause = model.isRecording ? !model.isRecordingPaused : model.isPlaying
                                Image(systemName: model.isLiveCapturingStage ? "playpause.fill" : (showingPause ? "pause.fill" : "play.fill"))
                                    .font(.system(size: 17, weight: .bold))
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(StudioActionStyle(cornerRadius: 20))
                            .disabled(model.isLiveCapturingStage ? !model.systemCapture.canInteractWithTargetWindow : !model.canToggleStagePlayback)

                            // Vocal / Backing blend control
                            if model.isLiveCapturingStage {
                                unifiedVocalBlendSlider(
                                    value: Binding(
                                        get: { Double(model.systemCapture.liveVocalBlend) },
                                        set: { model.systemCapture.liveVocalBlend = Float($0) }
                                    ),
                                    backingLabel: "⚡ 伴奏",
                                    isLiveAccent: true,
                                    disabled: false,
                                    helpText: "连续调节原唱导唱比例",
                                    onTapBacking: { model.systemCapture.liveVocalBlend = 0 },
                                    onTapOriginal: { model.systemCapture.liveVocalBlend = 1 },
                                    onCommit: { revealFullscreenHUDTemporarily() }
                                )
                            } else if let song = model.librarySong {
                                trackControlGroup(song)
                            }

                            Spacer(minLength: 8)

                            // Record / Stop button
                            Button {
                                if model.isRecording { model.requestStopRecording() }
                                else if model.isRecordArmed { model.cancelRecordPreparation() }
                                else { model.startRecording() }
                                revealFullscreenHUDTemporarily()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: model.isRecording ? "stop.fill" : "record.circle")
                                    Text(L(model.isFinalizing ? "保存中…" : model.isRecording ? "结束录音" : model.isRecordArmed ? "取消准备" : "开始录音"))
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                                .padding(.horizontal, 14)
                                .frame(height: 38)
                            }
                            .buttonStyle(StudioActionStyle(emphasis: model.isRecording ? .recording : model.isRecordArmed ? .quiet : .primary))
                            .disabled(!model.canPressRecord)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 960)
                    .background(Color(red: 0.07, green: 0.05, blue: 0.12).opacity(0.84), in: RoundedRectangle(cornerRadius: 18))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.16), lineWidth: 1).allowsHitTesting(false) }
                    .shadow(color: .black.opacity(0.55), radius: 18, y: 6)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 22)
                }
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active = phase {
                revealFullscreenHUDTemporarily()
            }
        }
        .onTapGesture {
            if showFullscreenHUD {
                fullscreenHudHideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) { showFullscreenHUD = false }
            } else {
                revealFullscreenHUDTemporarily()
            }
        }
        .overlay { countdownOverlay }
    }

    @ViewBuilder
    private func applyWorkspaceChrome<V: View>(to content: V) -> some View {
        content
        .overlay(alignment: .top) {
            if let toast = model.toastNotice {
                let tint: Color = switch toast.kind {
                case .success: Color(red: 0.34, green: 0.87, blue: 0.62)
                case .info: StudioTheme.amber
                case .error: StudioTheme.live
                }
                let icon: String = switch toast.kind {
                case .success: "checkmark.circle.fill"
                case .info: "info.circle.fill"
                case .error: "exclamationmark.triangle.fill"
                }
                HStack(spacing: 9) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(toast.text)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Button { model.dismissToast() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(StudioTheme.chrome.opacity(0.96), in: Capsule())
                .overlay { Capsule().strokeBorder(tint.opacity(0.55), lineWidth: 1.2).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                .padding(.top, 58)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : StudioTheme.quick, value: model.toastNotice?.id)
        .overlay(alignment: .topTrailing) {
            if let prompt = model.clipboardLinkPrompt {
                HStack(spacing: 9) {
                    Image(systemName: prompt.plugin != nil ? "puzzlepiece.extension.fill" : "link.badge.plus")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(StudioTheme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(prompt.plugin.map { "插件「\($0.name)」可解析" } ?? L("检测到直链媒体"))
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                        Text(prompt.url)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 210, alignment: .leading)
                    }
                    Button(prompt.plugin != nil ? L("用插件打开") : L("一键导入开唱")) { model.importClipboardPromptLink() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button { model.dismissClipboardLinkPrompt() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(StudioTheme.chrome.opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(StudioTheme.accent.opacity(0.55), lineWidth: 1.2) }
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                .padding(.top, 58)
                .padding(.trailing, 18)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : StudioTheme.quick, value: model.clipboardLinkPrompt)
        .overlay(alignment: .topTrailing) {
            if let upd = updateChecker.bannerUpdate,
               model.toastNotice == nil,
               model.clipboardLinkPrompt == nil {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(StudioTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(L("发现新版本")) v\(upd.version)")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.primary)
                        if !upd.summary.isEmpty {
                            Text(upd.summary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(maxWidth: 260, alignment: .leading)
                        }
                    }
                    if let asset = upd.asset {
                        switch updateChecker.downloadState {
                        case .downloading(let prog, _, _):
                            Text("\(L("下载中")) \(Int(prog * 100))%")
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(StudioTheme.accent)
                            Button(L("取消")) {
                                updateChecker.cancelDownload()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        case .verifying:
                            Text(L("校验中…"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.accent)
                        case .completed(let fileURL):
                            Button(L("打开安装包")) {
                                NSWorkspace.shared.open(fileURL)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(.green)
                        default:
                            let sz = AppUpdateChecker.formatByteSize(asset.size)
                            Button(sz.isEmpty ? L("立即更新") : "\(L("立即更新")) (\(sz))") {
                                updateChecker.downloadAndOpenUpdate(upd)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(StudioTheme.accent)
                        }
                    } else {
                        Button(L("前往下载 ↗")) {
                            updateChecker.openDownloadPage(upd)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(StudioTheme.accent)
                    }
                    Button(L("忽略此版本")) {
                        updateChecker.dismissBanner(ignoreVersion: true)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    Button {
                        updateChecker.dismissBanner(ignoreVersion: false)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("关闭"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(StudioTheme.chrome.opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(StudioTheme.accent.opacity(0.55), lineWidth: 1.2) }
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                .padding(.top, 58)
                .padding(.trailing, 18)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : StudioTheme.quick, value: updateChecker.bannerUpdate)
        .task {
            updateChecker.scheduleAutoCheckIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkClipboardForMediaLink()
            model.triggerWatchFolderScan(silent: true)
        }
        .alert(
            "确认导入外部配置",
            isPresented: Binding(
                get: { model.pendingConfigBundle != nil && !pluginManagerSheet && !model.showSettings },
                set: { if !$0 { model.pendingConfigBundle = nil } }
            ),
            presenting: model.pendingConfigBundle
        ) { _ in
            Button(L("取消"), role: .cancel) { model.pendingConfigBundle = nil }
            Button(L("确认导入")) { model.confirmPendingConfigBundle() }
        } message: { bundle in
            Text(L("即将导入由你选择的外部配置「\(bundle.name)」：\n\n\(bundle.summaryText)\n\n请确认配置来源可靠。"))
        }
        .preferredColorScheme(themeStore.colorScheme)
        .tint(accent)
        .frame(minWidth: 1060, minHeight: 740)
        .overlay {
            if isDropping {
                ZStack {
                    Color.black.opacity(0.42)
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(StudioTheme.action, lineWidth: 2.5)
                        .padding(10)
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(StudioTheme.accent)
                        Text(L("松手批量识别并入库"))
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.white)
                        Text(L("支持拖入多个音频、视频、匹配 .lrc 歌词文件、照片或文件夹"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .background(StudioTheme.chrome.opacity(0.95), in: RoundedRectangle(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(StudioTheme.accent.opacity(0.55), lineWidth: 1.2) }
                    .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : StudioTheme.quick, value: isDropping)
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropping) { providers in
            guard !model.busy, !model.loadingMedia, !providers.isEmpty else { return false }
            Task {
                let urls = await Self.extractDroppedURLs(from: providers)
                guard !urls.isEmpty else { return }
                await MainActor.run { handleDroppedFiles(urls) }
            }
            return true
        }
        .onKeyPress(.escape) {
            guard focusStage else { return .ignored }
            toggleFocusStage(false)
            return .handled
        }
        .onChange(of: model.isRecording) { _, recording in
            if recording {
                if autoFocusStageOnRecord && !focusStage {
                    autoFocusedDuringTake = true
                    toggleFocusStage(true)
                }
            } else if autoFocusedDuringTake {
                autoFocusedDuringTake = false
                toggleFocusStage(false)
            }
        }
    }

    @ViewBuilder
    private func applyPrimarySheets<V: View>(to content: V) -> some View {
        content
        .sheet(item: $lyricSearch) { context in
            LyricSearchSheet(context: context) { record in
                try model.importSearchedLyrics(record, for: context)
            }
        }
        .sheet(item: $takeReview, onDismiss: {
            takeReviewAutoShare = false
            model.endTakeReview()
            if let (take, range, snippet) = requestedPunch {
                requestedPunch = nil
                model.stagePunch(take, range: range, lyricSnippet: snippet)
            }
        }) { request in
            TakeReviewSheet(request: request, photoMouth: photoMouth, autoOpenShare: takeReviewAutoShare,
                            cuePunch: { range, snippet in
                                let latestTake = model.takes.first(where: { $0.id == request.id }) ?? request.take
                                requestedPunch = (latestTake, range, snippet)
                            },
                            adopt: { try model.adoptPunches(parentID: request.id, versionIDs: $0) },
                            deletePunch: { try model.deletePunch(parentID: request.id, patchID: $0) },
                            tunePatch: { id, ms, db in try model.updatePatchTuning(patchID: id, offsetMS: ms, gainDB: db) },
                            changeBacking: { opt, origURL in try model.updateTakeBacking(takeID: request.id, option: opt, originalMixURL: origURL) },
                            saveReviewSettings: { v, b, off, withB, fx, proOn, proCfg in
                                model.saveTakeReviewSettings(takeID: request.id, vocal: v, backing: b, offsetMS: off, withBacking: withB, effects: fx, proMode: proOn, proRack: proCfg)
                            },
                            loadPitchGuide: { model.loadPitchGuideForTake(request.take) },
                            saveScore: { sc, gr, lines in
                                model.saveTakeScore(takeID: request.id, score: sc, grade: gr, lineScores: lines)
                            })
        }
        .sheet(item: $model.pendingPunchCapture) { capture in
            PunchConfirmSheet(model: model, capture: capture)
                .studioSheet()
                .interactiveDismissDisabled(true)
        }
        .onChange(of: model.reopenReviewTakeID) { _, takeID in
            guard let takeID else { return }
            model.reopenReviewTakeID = nil
            Task { @MainActor in
                // Wait for restorePunchWorkspace() -> rebuildSong() to finish before reopening TakeReviewSheet.
                let deadline = Date().addingTimeInterval(5.0)
                while (model.loadingMedia || model.busy) && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if let target = model.takes.first(where: { $0.id == takeID }) {
                    takeReview = model.beginTakeReview(target)
                }
            }
        }
        .sheet(isPresented: $lyricNavigator) {
            lyricNavigationSheet
        }
        .sheet(isPresented: $lyricistMode) {
            LyricistStudioSheet(model: model)
        }
        .sheet(isPresented: $mediaSourceBrowser, onDismiss: { mediaSourceInitialQuery = nil }) {
            MediaSourceBrowserSheet(
                store: model.mediaSourceStore,
                libraryRoot: SongLibrary.userRoot,
                initialQuery: mediaSourceInitialQuery,
                onOpenWebPlugin: { cfg, q in
                    mediaSourceBrowser = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        model.openWebPlugin(cfg, initialQuery: q)
                    }
                }
            ) { [weak model] song in
                model?.mediaSourceSongAdded(song)
            }
            .studioSheet()
        }
        .sheet(item: $model.activeWebPlugin, onDismiss: { model.activeWebPluginInitialQuery = nil }) { cfg in
            LocalWebPluginSheet(
                model: model,
                config: cfg,
                initialQuery: model.activeWebPluginInitialQuery
            )
        }
    }

    @ViewBuilder
    private func applySecondarySheets<V: View>(to content: V) -> some View {
        content
        .alert(L("结束本次录唱？"), isPresented: $model.showFinishRecordConfirm) {
            Button(L("结束并合成")) { model.confirmFinishRecording() }
            Button(L("继续录唱"), role: .cancel) { model.resumeAfterCancelFinish() }
            Button(L("放弃本次录音"), role: .destructive) { model.discardRecordingSession() }
        } message: {
            Text(L("结束录唱后将保存作品并进入「我的录音」。"))
        }
        .sheet(isPresented: $editingPhotoMouth) {
            PhotoMouthEditorSheet(model: model, store: photoMouth, startInCrop: photoEditorStartInCrop)
        }
        .sheet(isPresented: $model.showSettings) {
            StorageSettingsView(model: model, onClose: { model.showSettings = false })
                .studioSheet()
        }
        .sheet(isPresented: $model.showProRackSheet) {
            ProRackStudioView(model: model, auHost: model.proAUHost)
                .studioSheet()
        }
        .sheet(isPresented: $model.showKeyboardShortcuts) {
            KeyboardShortcutsSheet(onClose: { model.showKeyboardShortcuts = false })
                .studioSheet()
        }
        .onChange(of: model.requestOpenAddSongHub) { _, req in
            guard req else { return }
            model.requestOpenAddSongHub = false
            addSongHubSheet = true
        }
        .onChange(of: model.requestToggleFocusStage) { _, req in
            guard req else { return }
            model.requestToggleFocusStage = false
            withAnimation(.easeInOut(duration: 0.22)) { focusStage.toggle() }
        }
        .onChange(of: model.requestOpenSystemCapture) { _, req in
            guard req else { return }
            model.requestOpenSystemCapture = false
            if !model.isLiveCapturingStage { systemCaptureSheet = true }
        }
        .sheet(isPresented: $addSongHubSheet) {
            AddSongHubSheet(
                model: model,
                watchStore: model.watchFolderStore,
                onImportLocalFiles: { model.importAccompaniment() },
                onOpenBaiduNetdisk: { baiduNetdiskSheet = true },
                onOpenMediaSources: {
                    let enabled = model.mediaSourceStore.enabledSources
                    if enabled.count == 1, let only = enabled.first, only.kind.isWebPlugin {
                        model.openWebPlugin(only, initialQuery: nil)
                    } else {
                        mediaSourceInitialQuery = nil
                        mediaSourceBrowser = true
                    }
                },
                onOpenSystemCapture: {
                    if !model.isLiveCapturingStage {
                        systemCaptureSheet = true
                    } else {
                        model.showToast("当前正在进行舞台实时捕获，请先点击「退出捕获」再重新选择窗口", kind: .info, seconds: 3.5)
                    }
                },
                onOpenPluginManager: { pluginManagerSheet = true }
            )
        }
        .sheet(isPresented: $baiduNetdiskSheet) {
            BaiduNetdiskSheet(model: model, store: model.baiduNetdiskStore)
                .studioSheet()
        }
        .sheet(isPresented: $pluginManagerSheet) {
            PluginManagerSheet(
                model: model,
                sourceStore: model.mediaSourceStore,
                onOpenMediaSources: {
                    let enabled = model.mediaSourceStore.enabledSources
                    if enabled.count == 1, let only = enabled.first, only.kind.isWebPlugin {
                        model.openWebPlugin(only, initialQuery: nil)
                    } else {
                        mediaSourceInitialQuery = nil
                        mediaSourceBrowser = true
                    }
                }
            )
            .studioSheet()
        }
        .sheet(isPresented: $systemCaptureSheet) {
            SystemAudioCaptureSheet(model: model, capture: model.systemCapture)
                .studioSheet()
        }
        .alert(L("需要处理"), isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            if model.permissionDenied {
                Button(L("打开麦克风设置")) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }
            }
            Button(L("知道了"), role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private func openLyricSearch() { lyricSearch = model.lyricSearchContext() }

    private func toggleFocusStage(_ enabled: Bool) {
        if !enabled { autoFocusedDuringTake = false }
        if reduceMotion { focusStage = enabled }
        else { withAnimation(StudioTheme.stageSpring) { focusStage = enabled } }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if focusStage {
                Button {
                    toggleFocusStage(false)
                } label: {
                    Label(L("退出舞台"), systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioTheme.lyricGlow)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(accent.opacity(0.20), in: Capsule())
                        .overlay { Capsule().strokeBorder(accent.opacity(0.45), lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .help(L("退出专注舞台模式（⌘\\ 或 Esc）"))
            } else {
                Button {
                    toggleSidebarCollapsed()
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(sidebarCollapsed ? .secondary : accent)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(sidebarCollapsed ? StudioTheme.inset : accent.opacity(0.14))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(sidebarCollapsed ? StudioTheme.separator : accent.opacity(0.35), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .keyboardShortcut("b", modifiers: .command)
                .help(sidebarCollapsed ? "展开曲库/录音侧边栏 (⌘B)" : "收起曲库/录音侧边栏 (⌘B)")
                .accessibilityLabel(sidebarCollapsed ? "展开曲库侧边栏" : "收起曲库侧边栏")
            }
            // Global ⌘\ focus-stage shortcut that remains mounted across Normal, MV, Live Capture, and PlayAlong modes.
            Button("") { toggleFocusStage(!focusStage) }
                .keyboardShortcut("\\", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            if let icon = StudioTheme.appIcon {
                Image(nsImage: icon).resizable().interpolation(.high)
                    .frame(width: 39, height: 39).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("KTake").font(.system(size: 24, weight: .bold, design: .rounded))
                Text(L("录唱工作台")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.isRecording {
                let isPausedState = model.isRecordingPaused && !model.isRecordArmed
                let isArmedState = model.isRecordArmed
                HStack(spacing: 7) {
                    Image(systemName: isPausedState ? "pause.circle.fill" : "circle.fill")
                        .font(.system(size: isPausedState ? 11 : 8))
                        .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && !isPausedState && !isArmedState)
                        .accessibilityHidden(true)
                    let badgeText = isArmedState ? L("准备进唱") : (isPausedState ? L("已暂停") : L("录制"))
                    RecordingClockText(clockStore: model.clockStore, prefix: "\(badgeText)  ")
                }.font(.system(size: 12, weight: .medium))
                    .foregroundStyle((isPausedState || isArmedState) ? StudioTheme.amber : StudioTheme.live)
                    .transition(.opacity)
            } else {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            }
            Menu {
                Button {
                    model.importLyrics()
                } label: {
                    Label(L("导入本地 LRC 歌词…"), systemImage: "doc.text")
                }
                .disabled(model.busy || model.loadingMedia)
                .keyboardShortcut("l", modifiers: .command)

                Button(action: openLyricSearch) {
                    Label(L("在线搜索歌词"), systemImage: "magnifyingglass")
                }
                .disabled(!model.canSearchLyrics)

                Button {
                    if model.isPlaying { model.togglePlayback() }
                    model.stopTakePlayback()
                    lyricistMode = true
                } label: {
                    Label(L("进入填词模式…"), systemImage: "pencil.and.outline")
                }
                .disabled(!model.hasSong || model.busy || model.loadingMedia)

                if !model.customLyricsVersions.isEmpty {
                    Divider()
                    Button {
                        model.switchToOriginalLyrics()
                    } label: {
                        HStack {
                            Text(L("原版歌词"))
                            if model.activeCustomLyricsId == nil { Image(systemName: "checkmark") }
                        }
                    }
                    ForEach(model.customLyricsVersions) { v in
                        Button {
                            model.applyCustomLyricsVersion(v)
                        } label: {
                            HStack {
                                Text(v.name)
                                if model.activeCustomLyricsId == v.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
                if model.lyricsURL != nil {
                    Divider()
                    Button(L("移除当前歌词"), systemImage: "trash", role: .destructive) {
                        model.clearLyrics()
                    }
                    .disabled(model.busy || model.loadingMedia)
                }
            } label: {
                Label(
                    model.activeCustomLyricsId != nil
                        ? (model.customLyricsVersions.first(where: { $0.id == model.activeCustomLyricsId })?.name ?? L("歌词"))
                        : L("歌词"),
                    systemImage: "text.alignleft"
                )
                .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.busy || model.loadingMedia || model.isLiveCapturingStage)
            .help(L("导入本地歌词、在线搜歌词、填词或切换自定义歌词版本"))
            Button {
                if model.isLiveCapturingStage {
                    model.stopLiveCaptureAndDiscard()
                } else {
                    if model.isPlaying { model.togglePlayback() }
                    model.stopTakePlayback()
                    systemCaptureSheet = true
                }
            } label: {
                Label(
                    L(model.isLiveCapturingStage ? "停止捕获" : "实时捕获"),
                    systemImage: model.isLiveCapturingStage ? "stop.circle.fill" : "dot.radiowaves.left.and.right"
                )
                .foregroundStyle(model.isLiveCapturingStage ? StudioTheme.live : .primary)
                .padding(.vertical, 4)
            }.disabled(model.busy || model.loadingMedia)
                .help(L("屏幕捕获"))
            Button { model.showSettings = true } label: {
                Label(L("设置"), systemImage: "gearshape").padding(.vertical, 4)
            }.help(L("设置"))
            Button {
                if model.isPlaying { model.togglePlayback() }
                model.stopTakePlayback()
                addSongHubSheet = true
            } label: {
                HStack(spacing: 5) {
                    Label(L("添加歌曲"), systemImage: "plus.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                    if model.watchFolderStore.isScanning {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    }
                }
                .padding(.horizontal, 12).frame(height: 31)
            }.buttonStyle(StudioActionStyle())
                .disabled(model.busy || model.loadingMedia).keyboardShortcut("o", modifiers: .command)
                .help(L("添加本地音视频、绑定自动监控文件夹、连接百度网盘/NAS 或打开媒体直链（⌘O）"))
        }
        .padding(.horizontal, 22).padding(.vertical, 13)
        .animation(reduceMotion ? nil : StudioTheme.quick, value: model.isRecording)
    }

    private var mediaSources: some View {
        HStack(spacing: 18) {
            sourceLabel("伴奏", url: model.accompanimentURL, empty: "未导入", clear: model.clearAccompaniment)
            sourceLabel("MV", url: model.mediaURL, empty: "可选", clear: model.clearVideo)
            sourceLabel("歌词", url: model.lyricsURL, empty: "LRC · 可选", clear: model.clearLyrics)
            if !model.customLyricsVersions.isEmpty {
                Menu {
                    Button {
                        model.switchToOriginalLyrics()
                    } label: {
                        HStack {
                            Text(L("原版歌词"))
                            if model.activeCustomLyricsId == nil { Image(systemName: "checkmark") }
                        }
                    }
                    Divider()
                    ForEach(model.customLyricsVersions) { v in
                        Button {
                            model.applyCustomLyricsVersion(v)
                        } label: {
                            HStack {
                                Text(v.name)
                                if model.activeCustomLyricsId == v.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Divider()
                    Button {
                        if model.isPlaying { model.togglePlayback() }
                        model.stopTakePlayback()
                        lyricistMode = true
                    } label: {
                        Label(L("打开填词模式…"), systemImage: "pencil.and.outline")
                    }
                } label: {
                    let activeName = model.customLyricsVersions.first(where: { $0.id == model.activeCustomLyricsId })?.name ?? "原版歌词"
                    HStack(spacing: 4) {
                        Image(systemName: "pencil.and.outline")
                            .font(.system(size: 9))
                        Text(activeName)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8))
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(model.activeCustomLyricsId != nil ? accent : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (model.activeCustomLyricsId != nil ? accent.opacity(0.14) : Color.white.opacity(0.06)),
                        in: Capsule()
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.busy || model.loadingMedia)
            }
        }.padding(.horizontal, 22).padding(.vertical, 12).background(StudioTheme.library)
    }

    private func sourceLabel(_ title: String, url: URL?, empty: String, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 7) {
            Text(title).foregroundStyle(.tertiary)
            Text(url?.lastPathComponent ?? empty).foregroundStyle(url == nil ? .tertiary : .secondary)
                .lineLimit(1).truncationMode(.middle).help(url?.path ?? empty)
            Spacer(minLength: 0)
            if url != nil {
                Button(action: clear) { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).disabled(model.busy || model.loadingMedia).help(L("移除\(title)"))
            }
        }.font(.system(size: 10)).frame(maxWidth: .infinity)
    }

    private func pickStagePhoto() {
        if photoMouth.choosePhoto() {
            if model.showsVideo || model.isLiveCapturingStage {
                videoOverlay.setKind(.photoMouth)
            } else {
                visualModeRaw = StageVisualMode.photoMouth.rawValue
            }
            photoEditorStartInCrop = true
            editingPhotoMouth = true
        }
    }

    private static func extractDroppedURLs(from providers: [NSItemProvider]) async -> [URL] {
        var results: [URL] = []
        for provider in providers {
            if let url = await loadDroppedURL(from: provider) {
                results.append(url)
            }
        }
        return results
    }

    private static func loadDroppedURL(from provider: NSItemProvider) async -> URL? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let fromItem: URL? = await withCheckedContinuation { cont in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
                        cont.resume(returning: url)
                    } else if let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) {
                        cont.resume(returning: url)
                    } else if let str = item as? String, let url = URL(string: str), url.isFileURL {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
            if let fromItem { return fromItem }
        }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                cont.resume(returning: url)
            }
        }
    }

    private func handleDroppedFiles(_ urls: [URL]) {
        var remaining: [URL] = []
        for url in urls {
            if model.handleDroppedPluginFile(url) { continue }
            remaining.append(url)
        }
        guard !remaining.isEmpty else { return }

        var imageURL: URL? = nil
        var nonImage: [URL] = []
        for url in remaining {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                nonImage.append(url)
                continue
            }
            let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
            if type?.conforms(to: .image) == true {
                if imageURL == nil { imageURL = url }
            } else {
                nonImage.append(url)
            }
        }

        if let photoURL = imageURL, nonImage.isEmpty {
            if photoMouth.importPhoto(from: photoURL) {
                if model.showsVideo || model.isLiveCapturingStage {
                    videoOverlay.setKind(.photoMouth)
                } else {
                    visualModeRaw = StageVisualMode.photoMouth.rawValue
                }
                photoEditorStartInCrop = true
                editingPhotoMouth = true
            }
            return
        }
        if let photoURL = imageURL {
            _ = photoMouth.importPhoto(from: photoURL)
        }
        if !nonImage.isEmpty {
            model.loadDroppedFiles(nonImage)
        }
    }

    private var videoWorkspace: some View {
        ZStack {
            StageAmbientBackdrop(model: model, showsVideo: model.showsVideo || model.isLiveCapturingStage, focusStage: focusStage)
            if model.isLiveCapturingStage {
                LiveCaptureStageSurface(model: model, capture: model.systemCapture)
            } else if model.showsVideo || (!model.loadingMedia && (model.mediaReady || !model.lyrics.lines.isEmpty)) {
                GeometryReader { stage in
                    VStack(spacing: 0) {
                        if model.showsVideo {
                            ZStack {
                                MovieSurface(player: model.isStreamingMV ? model.streamingMVPlayer : model.player)
                                if videoOverlay.layout.kind != .none {
                                    DraggableVideoCharacterOverlay(
                                        model: model,
                                        overlayStore: videoOverlay,
                                        photoMouth: photoMouth,
                                        focusStage: focusStage,
                                        openPhotoEditor: { photoEditorStartInCrop = false; editingPhotoMouth = true },
                                        pickPhoto: pickStagePhoto
                                    )
                                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                                }
                            }
                            .frame(maxHeight: .infinity)
                        } else if visualMode == .flowerMascot {
                            let hasLyrics = !model.lyrics.lines.isEmpty
                            FlowerSingerView(model: model, mini: false, focusStage: focusStage)
                                .frame(height: hasLyrics
                                       ? min(focusStage ? 290 : 224, max(164, stage.size.height * (focusStage ? 0.41 : 0.39)))
                                       : min(focusStage ? 340 : 270, max(190, stage.size.height * 0.54)))
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .padding(.bottom, hasLyrics ? 10 : 0)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        } else if visualMode == .photoMouth {
                            let hasLyrics = !model.lyrics.lines.isEmpty
                            PhotoMouthSingerView(model: model, store: photoMouth, mini: false, focusStage: focusStage,
                                                 openEditor: { photoEditorStartInCrop = false; editingPhotoMouth = true },
                                                 pickPhoto: pickStagePhoto)
                                .frame(height: hasLyrics
                                       ? min(focusStage ? 296 : 230, max(168, stage.size.height * (focusStage ? 0.42 : 0.40)))
                                       : min(focusStage ? 360 : 280, max(196, stage.size.height * 0.56)))
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .padding(.bottom, hasLyrics ? 10 : 0)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                        if (!model.lyrics.lines.isEmpty && !(model.showsVideo && model.hideLyricsOverMV)) || !model.showsVideo {
                            let compactLyrics = model.showsVideo || visualMode.hasCharacter
                            let upperFocusLyrics = !model.showsVideo && visualMode.hasCharacter
                            let mvScale = CGFloat(model.lyricFontScale)
                            let mvHasAnnotations = model.showJapaneseRomaji && model.lyrics.hasAnnotations
                            let mvMinHeight: CGFloat = mvHasAnnotations ? 112 : 82
                            let mvMaxHeight: CGFloat = min(mvHasAnnotations ? 182 : 134, max(mvMinHeight, stage.size.height * (mvHasAnnotations ? 0.33 : 0.27)))
                            let mvLyricHeight = min(mvMaxHeight, max(mvMinHeight, (mvHasAnnotations ? 136 : 94) * mvScale))
                            StageLyricDisplay(model: model, compact: compactLyrics, focusStage: focusStage,
                                              upperFocus: upperFocusLyrics, twoLineMV: model.showsVideo,
                                              searchLyrics: openLyricSearch,
                                              openLyricist: { lyricistMode = true })
                                .padding(.top, model.showsVideo ? 6 : 0)
                                .frame(height: model.showsVideo ? mvLyricHeight : nil)
                                .background {
                                    if model.showsVideo {
                                        LinearGradient(
                                            stops: [
                                                .init(color: StudioTheme.canvas.opacity(0.15), location: 0),
                                                .init(color: StudioTheme.canvas.opacity(0.76), location: 0.22),
                                                .init(color: StudioTheme.canvas.opacity(0.92), location: 1)
                                            ],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    }
                                }
                        }
                        if model.mediaReady && (model.isRecording || model.microphoneEnabled || model.isTestingMic || model.hasSingingScore) {
                            DesktopPitchGuideStripView(model: model)
                                .padding(.bottom, 6)
                                .transition(.opacity)
                        }
                        if model.microphoneEnabled || model.isTestingMic {
                            VocalEnergyRibbon(model: model, compact: model.showsVideo, focusStage: focusStage)
                                .padding(.bottom, 6)
                                .transition(.opacity)
                        }
                    }
                    .padding(.top, model.showsVideo ? 0 : 48)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 16) {
                    if model.loadingMedia {
                        if model.preparingPitch {
                            ProgressView(value: model.pitchProgress).frame(width: 180)
                            Text(L("正在准备升降调… \(Int(model.pitchProgress * 100))% ")).foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.large)
                            Text(L("正在准备歌曲…")).foregroundStyle(.secondary)
                        }
                    } else {
                        if visualMode == .flowerMascot {
                            FlowerSingerView(model: model, mini: false, focusStage: focusStage)
                                .frame(width: focusStage ? 320 : 250, height: focusStage ? 280 : 220)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        } else if visualMode == .photoMouth {
                            PhotoMouthSingerView(model: model, store: photoMouth, mini: false, focusStage: focusStage,
                                                 openEditor: { photoEditorStartInCrop = false; editingPhotoMouth = true },
                                                 pickPhoto: pickStagePhoto)
                                .frame(maxWidth: focusStage ? 460 : 380)
                                .frame(height: focusStage ? 290 : 230)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        } else {
                            ZStack {
                                Circle()
                                    .fill(StudioTheme.accent.opacity(0.08))
                                    .frame(width: 96, height: 96)
                                Image(systemName: "music.note")
                                    .font(.system(size: 46, weight: .ultraLight))
                                    .foregroundStyle(StudioTheme.action)
                            }
                        }
                        VStack(spacing: 8) {
                            Text(L("导入伴奏，开始录唱")).font(.system(size: 24, weight: .medium, design: .rounded))
                            Text(L("搭配 MV 画面，或使用 LRC 同步歌词")).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 10) {
                            Button {
                                addSongHubSheet = true
                            } label: {
                                Label(L("添加歌曲"), systemImage: "plus.circle.fill")
                                    .font(.callout.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                model.enterAcapellaMode()
                            } label: {
                                Label(L("自由清唱"), systemImage: "mic.fill")
                                    .font(.callout.weight(.medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 4)
                        Text(L("拖入音频、MV、LRC 或照片文件 · 按 ⌘/ 查看全部快捷键")).font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }
                .overlay(alignment: .bottom) {
                    if model.microphoneEnabled || model.isTestingMic {
                        VocalEnergyRibbon(model: model, compact: false, focusStage: focusStage)
                            .padding(.bottom, 10)
                    }
                }
            }
            if model.isLiveCapturingStage && videoOverlay.layout.kind != .none {
                DraggableVideoCharacterOverlay(
                    model: model,
                    overlayStore: videoOverlay,
                    photoMouth: photoMouth,
                    focusStage: focusStage,
                    openPhotoEditor: { photoEditorStartInCrop = false; editingPhotoMouth = true },
                    pickPhoto: pickStagePhoto
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
            if !model.isLiveCapturingStage {
                VStack {
                    HStack(spacing: 8) {
                        Label(L(model.showsVideo ? "MV" : visualMode == .flowerMascot ? "花小梨" : visualMode == .photoMouth ? "照片" : "流光"),
                              systemImage: model.showsVideo ? "film" : visualMode.hasCharacter ? visualMode.icon : "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(model.showsVideo ? .white : accent)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(model.showsVideo ? .black.opacity(0.6) : accent.opacity(0.11), in: Capsule())
                        if model.showsVideo && !model.lyrics.lines.isEmpty {
                            Button {
                                model.hideLyricsOverMV.toggle()
                            } label: {
                                Label(model.hideLyricsOverMV ? "显示歌词" : "看 MV 字幕",
                                      systemImage: model.hideLyricsOverMV ? "text.bubble" : "eye.slash")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .background(.black.opacity(0.55), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help(model.hideLyricsOverMV ? "恢复显示 KTake 同步扫光歌词" : "隐藏 KTake 歌词，直接看 MV 自带字幕")
                        }
                        if model.microphoneEnabled {
                            VocalZoneBadge(meterStore: model.meterStore, isRecording: model.isRecording)
                                .transition(.opacity)
                        }
                        Spacer(minLength: 4)
                        if !model.lyrics.lines.isEmpty && model.lyrics.hasChineseLyrics {
                            let scriptActive = model.lyricScriptMode != .original
                            Button {
                                model.cycleLyricScriptMode()
                            } label: {
                                Text(L(model.lyricScriptMode.pillLabel))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(scriptActive ? StudioTheme.accent : (model.showsVideo ? .white.opacity(0.80) : .secondary))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(
                                        scriptActive
                                            ? StudioTheme.accent.opacity(model.showsVideo ? 0.28 : 0.16)
                                            : (model.showsVideo ? Color.black.opacity(0.58) : Color.white.opacity(0.06)),
                                        in: Capsule()
                                    )
                                    .overlay {
                                        Capsule().strokeBorder(
                                            scriptActive ? StudioTheme.accent.opacity(0.50) : Color.white.opacity(model.showsVideo ? 0.18 : 0.12),
                                            lineWidth: 0.8
                                        )
                                        .allowsHitTesting(false)
                                    }
                            }
                            .buttonStyle(.plain)
                            .help(L(model.lyricScriptMode.helpText))
                        }
                        if !model.lyrics.lines.isEmpty && model.lyrics.hasAnnotations {
                            Button {
                                model.showJapaneseRomaji.toggle()
                            } label: {
                                Text(L("歌词注音"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(model.showJapaneseRomaji ? StudioTheme.accent : (model.showsVideo ? .white.opacity(0.80) : .secondary))
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(
                                        model.showJapaneseRomaji
                                            ? StudioTheme.accent.opacity(model.showsVideo ? 0.28 : 0.16)
                                            : (model.showsVideo ? Color.black.opacity(0.58) : Color.white.opacity(0.06)),
                                        in: Capsule()
                                    )
                                    .overlay {
                                        Capsule().strokeBorder(
                                            model.showJapaneseRomaji ? StudioTheme.accent.opacity(0.50) : Color.white.opacity(model.showsVideo ? 0.18 : 0.12),
                                            lineWidth: 0.8
                                        )
                                        .allowsHitTesting(false)
                                    }
                            }
                            .buttonStyle(.plain)
                            .help(L(model.showJapaneseRomaji ? "隐藏歌词注音" : "显示歌词注音"))
                        }
                        if !model.lyrics.lines.isEmpty {
                            HStack(spacing: 4) {
                                Text(String(format: "%+.2fs", model.lyricDelay))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(model.showsVideo ? .white.opacity(0.90) : .secondary)
                                    .monospacedDigit()
                                Stepper("歌词时间调整", value: $model.lyricDelay, in: -10...10, step: 0.25)
                                    .labelsHidden().controlSize(.mini).fixedSize()
                                    .disabled(model.busy)
                            }
                            .padding(.horizontal, model.showsVideo ? 8 : 0)
                            .padding(.vertical, model.showsVideo ? 3 : 0)
                            .background(model.showsVideo ? Color.black.opacity(0.62) : .clear, in: Capsule())
                            .overlay {
                                if model.showsVideo {
                                    Capsule().strokeBorder(Color.white.opacity(0.18)).allowsHitTesting(false)
                                }
                            }
                            .help(L("歌词偏移微调：正值让歌词晚出现，负值让歌词早出现"))
                        }
                        stageModeControls
                    }
                    Spacer()
                }.padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : StudioTheme.quick, value: model.microphoneEnabled)
        .animation(reduceMotion ? nil : StudioTheme.stageSpring, value: visualModeRaw)
        .overlay { countdownOverlay }
    }

    private var stageModeControls: some View {
        let overVideo = model.showsVideo
        return HStack(spacing: 6) {
            if overVideo {
                HStack(spacing: 2) {
                    ForEach(VideoCharacterOverlayKind.allCases) { kind in
                        let selected = videoOverlay.layout.kind == kind
                        Button {
                            videoOverlay.setKind(kind)
                            if kind == .photoMouth && photoMouth.image == nil {
                                pickStagePhoto()
                            }
                        } label: {
                            Label(L(kind.stageLabel), systemImage: kind.icon)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(selected ? StudioTheme.lyricGlow : .white.opacity(0.84))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(selected ? accent.opacity(0.30) : .clear, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(kind == .none ? "从 MV 画面上去掉挂件" : "在 MV 画面上叠加「\(kind.label)」（可自由拖动位置与缩放）")
                    }
                }
                .padding(2)
                .background(.black.opacity(0.62), in: Capsule())
                .overlay { Capsule().strokeBorder(.white.opacity(0.18)).allowsHitTesting(false) }
            } else {
                HStack(spacing: 2) {
                    ForEach(StageVisualMode.allCases) { mode in
                        let selected = visualMode == mode
                        Button {
                            visualModeRaw = mode.rawValue
                        } label: {
                            Label(L(mode.shortLabel), systemImage: mode.icon)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(selected ? StudioTheme.lyricGlow : .secondary)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(selected ? accent.opacity(0.22) : .clear, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(L(mode.label))
                    }
                }
                .padding(2)
                .background(Color.white.opacity(0.06), in: Capsule())
                .overlay { Capsule().strokeBorder(StudioTheme.separator).allowsHitTesting(false) }
            }

            if overVideo {
                Button {
                    enterVideoFullscreen()
                } label: {
                    Label(L("全屏"), systemImage: "viewfinder")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(accent.opacity(0.32), in: Capsule())
                        .overlay { Capsule().strokeBorder(accent.opacity(0.6)).allowsHitTesting(false) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(L("进入全屏演唱模式（支持画中画挂件、悬浮歌词与自动隐藏播控栏，按 Esc 退出）"))
            }

            Button {
                toggleFocusStage(!focusStage)
            } label: {
                Label(L(focusStage ? "退出舞台" : "舞台模式"),
                      systemImage: focusStage ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(focusStage ? StudioTheme.lyricGlow : (overVideo ? .white.opacity(0.88) : .secondary))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(
                        focusStage ? (overVideo ? Color.black.opacity(0.72) : accent.opacity(0.20))
                                   : (overVideo ? Color.black.opacity(0.62) : Color.white.opacity(0.07)),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(focusStage ? accent.opacity(0.55) : (overVideo ? Color.white.opacity(0.18) : StudioTheme.separator))
                    }
            }
            .buttonStyle(.plain)
            .help(focusStage ? "退出专注舞台模式（⌘\\ 或 Esc）" : "收起侧栏进入专注舞台模式（⌘\\）")

            Menu {
                Toggle(L("开始录音时自动进入舞台模式"), isOn: $autoFocusStageOnRecord)
                Divider()
                Button(L("上传舞台照片…"), systemImage: "photo.badge.plus", action: pickStagePhoto)
                if photoMouth.image != nil {
                    Button(L("裁剪照片与调整嘴型…"), systemImage: "crop") {
                        photoEditorStartInCrop = false
                        if model.showsVideo {
                            videoOverlay.setKind(.photoMouth)
                        } else {
                            visualModeRaw = StageVisualMode.photoMouth.rawValue
                        }
                        editingPhotoMouth = true
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(autoFocusStageOnRecord ? accent : (overVideo ? .white.opacity(0.88) : .secondary))
                    .frame(width: 24, height: 22)
                    .background(
                        overVideo ? Color.black.opacity(0.62) : (autoFocusStageOnRecord ? accent.opacity(0.14) : Color.white.opacity(0.06)),
                        in: Circle()
                    )
                    .overlay { Circle().strokeBorder(overVideo ? Color.white.opacity(0.18) : StudioTheme.separator) }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L("舞台视觉选项"))
        }
    }

    private var countdownOverlay: some View {
        ZStack {
            if let count = model.recordCountdown, count > 0 {
                ZStack {
                    Circle()
                        .fill(StudioTheme.canvas.opacity(0.90))
                        .frame(width: 96, height: 96)
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [StudioTheme.amber.opacity(0.9), StudioTheme.accent],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 2
                                )
                                .allowsHitTesting(false)
                        }
                        .shadow(color: .black.opacity(0.45), radius: 18)
                    Text("\(count)")
                        .font(.system(size: 50, weight: .black, design: .rounded)).monospacedDigit()
                        .foregroundStyle(StudioTheme.accent)
                        .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                }
                .accessibilityLabel("\(count) 秒后开始录音")
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.recordCountdown)
    }

    private var transport: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.isLiveCapturingStage ? (model.systemCapture.activeSongTitle.isEmpty ? "舞台实时捕获" : model.systemCapture.activeSongTitle) : model.songTitle)
                        .font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(model.isLiveCapturingStage ? "舞台实时捕获 · \(model.systemCapture.liveMonitorActive ? "⚡ 实时 AI 消音" : "音频直通")" : model.audioSourceLabel)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if !model.isLiveCapturingStage {
                    Button { model.seek(to: 0) } label: { Image(systemName: "backward.end.fill").frame(width: 25, height: 30) }
                        .buttonStyle(.plain).disabled(!model.mediaReady || model.busy)
                        .accessibilityLabel(L("回到开头"))
                        .help(L("回到开头"))
                }
                Button {
                    if model.isLiveCapturingStage && model.systemCapture.canInteractWithTargetWindow {
                        model.systemCapture.toggleTargetPlayPause()
                    } else {
                        model.togglePlayback()
                    }
                } label: {
                    let showingPause = model.isRecording
                        ? !model.isRecordingPaused
                        : model.isPlaying
                    Image(systemName: model.isLiveCapturingStage ? "playpause.fill" : (showingPause ? "pause.fill" : "play.fill"))
                        .font(.system(size: 18))
                        .frame(width: 43, height: 43)
                }.buttonStyle(StudioActionStyle(cornerRadius: 22))
                    .accessibilityLabel((model.isRecording ? !model.isRecordingPaused : model.isPlaying) ? "暂停" : "播放")
                    .disabled(model.isLiveCapturingStage ? !model.systemCapture.canInteractWithTargetWindow : !model.canToggleStagePlayback)
                    .help(model.isLiveCapturingStage ? "向目标窗口发送播放/暂停（空格）" : "播放 / 暂停")
                Button {
                    if model.isTestingMic { model.stopMicTest() } else { model.startMicTest() }
                } label: {
                    Label(
                        model.isTestingMic ? "试音 \(model.micTestRemaining)s" : L("试音"),
                        systemImage: model.isTestingMic ? "stop.circle.fill" : "mic.badge.plus"
                    )
                    .monospacedDigit()
                }
                .fixedSize()
                .disabled(!model.isTestingMic && (!model.microphoneEnabled || model.busy || model.loadingMedia))
                .help(L(model.microphoneEnabled ? "试音" : "启用麦克风"))
                if focusStage, let result = model.micTestResult, result.frames > 0, !model.isTestingMic {
                    Button {
                        model.toggleMicTestPlayback()
                    } label: {
                        Label(model.playingMicTest ? "停止回听" : "回听试音",
                              systemImage: model.playingMicTest ? "stop.fill" : "play.fill")
                    }
                    .fixedSize()
                    .disabled(model.busy)
                }
                Button {
                    if model.isRecording { model.requestStopRecording() }
                    else if model.isRecordArmed { model.cancelRecordPreparation() }
                    else { model.startRecording() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: model.isRecording ? "stop.fill" : "record.circle")
                        Text(L(model.isFinalizing ? "保存中…" : model.isRecording ? "结束录音" :
                             model.isRecordArmed ? "取消准备" : model.punchRange != nil ? "开始补录" : "开始录音"))
                    }.font(.system(size: 13, weight: .semibold)).frame(width: 118, height: 43)
                }.buttonStyle(StudioActionStyle(emphasis: model.isRecording ? .recording :
                                                        model.isRecordArmed ? .quiet : .primary))
                    .disabled(!model.canPressRecord)
                    .keyboardShortcut("r", modifiers: .command)
            }
            if model.isRecording && model.punchRange == nil {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.isRecordingPaused || model.isRecordArmed ? StudioTheme.amber : StudioTheme.live)
                        .frame(width: 7, height: 7)
                    Text(model.isRecordArmed ? "准备进唱…" : (model.isRecordingPaused ? "已暂停" : "正在录唱"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                    Spacer()
                    Button(L("重新录唱")) { model.restartRecordingSession() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioTheme.accent)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(StudioTheme.accent.opacity(0.14), in: Capsule())
                        .help(L("放弃当前录制，立即回到开头重新开始录唱"))
                    Button(L("放弃")) { model.discardRecordingSession() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .help(L("放弃本次录唱并停止"))
                }
            }
            if !model.isLiveCapturingStage {
                StageTransportTimeline(
                    model: model,
                    clockStore: model.clockStore,
                    seeking: $seeking,
                    seekPosition: $seekPosition
                )
            }
            practiceControls
        }.padding(22)
            .overlay(alignment: .top) { StudioTheme.separator.frame(height: 1).allowsHitTesting(false) }
    }

    private var practiceControls: some View {
        HStack(spacing: 8) {
            if let punch = model.punchRange {
                Label(L("补录 \(punch.label)"), systemImage: "mic").foregroundStyle(accent).lineLimit(1)
                Button(L("取消补录")) { model.cancelPunch() }.disabled(model.isRecording || model.isFinalizing)
            } else if !model.isLiveCapturingStage && model.hasSong {
                Button(model.loopA.map { "A \(preciseTimeLabel($0))" } ?? L("设 A")) { model.setLoopA() }
                    .disabled(model.busy || !model.mediaReady).help(L("把当前进度设为循环起点"))
                Button(model.loopB.map { "B \(preciseTimeLabel($0))" } ?? L("设 B")) { model.setLoopB() }
                    .disabled(model.busy || !model.mediaReady || model.loopA == nil).help(L("把当前进度设为循环终点并启用循环"))
                Button { model.togglePracticeLoop() } label: { Image(systemName: "repeat") }
                    .foregroundStyle(model.loopEnabled ? accent : .secondary)
                    .accessibilityLabel(model.loopEnabled ? "关闭 A/B 循环" : "开启 A/B 循环")
                    .disabled(model.busy || model.practiceRange == nil)
                if model.loopA != nil {
                    Button { model.clearPracticeLoop() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("清除循环点").disabled(model.busy)
                }
            }
            Spacer(minLength: 4)
            if model.isLiveCapturingStage && model.systemCapture.liveMonitorActive {
                unifiedVocalBlendSlider(
                    value: Binding(
                        get: { Double(model.systemCapture.liveVocalBlend) },
                        set: { model.systemCapture.liveVocalBlend = Float($0) }
                    ),
                    backingLabel: "⚡ 伴奏",
                    isLiveAccent: true,
                    disabled: false,
                    helpText: "连续调节原唱导唱比例（0% 纯伴奏 ~ 100% 原唱）；点击两侧文字可一键切换",
                    onTapBacking: { model.systemCapture.liveVocalBlend = 0 },
                    onTapOriginal: { model.systemCapture.liveVocalBlend = 1 },
                    onCommit: {}
                )
            } else if !model.isLiveCapturingStage, let song = model.librarySong {
                trackControlGroup(song)
            }
            if !model.isLiveCapturingStage {
                Menu {
                    Picker(L("录前准备"), selection: $model.recordLeadIn) {
                        ForEach(RecordLeadIn.allCases) { Text(L($0.rawValue)).tag($0) }
                    }
                } label: { Label(L(model.recordLeadIn.rawValue), systemImage: "timer") }
                    .disabled(model.isRecordArmed || model.isRecording || model.isFinalizing)
                    .fixedSize().help(L("选择直接录制、倒数或提前听伴奏"))
            }
        }.font(.system(size: 11)).controlSize(.small)
    }

    private func unifiedVocalBlendSlider(
        value: Binding<Double>,
        backingLabel: String,
        isLiveAccent: Bool,
        disabled: Bool,
        helpText: String,
        onTapBacking: @escaping () -> Void,
        onTapOriginal: @escaping () -> Void,
        onCommit: @escaping () -> Void
    ) -> some View {
        let blend = max(0.0, min(1.0, value.wrappedValue))
        let pct = Int((blend * 100.0).rounded())
        let backingActive = blend <= 0.05
        let origActive = blend >= 0.95
        let backingColor = isLiveAccent ? Color(red: 0.34, green: 0.87, blue: 0.62) : StudioTheme.lyricGlow

        return HStack(spacing: 5) {
            Button(action: onTapBacking) {
                Text(L(backingLabel))
                    .font(.system(size: 10.5, weight: backingActive ? .bold : .medium))
                    .foregroundStyle(backingActive ? backingColor : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(backingActive ? (isLiveAccent ? backingColor.opacity(0.18) : accent.opacity(0.22)) : .clear, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help(L("一键切至 0% 纯伴奏"))

            Slider(value: value, in: 0...1, onEditingChanged: { editing in
                if !editing { onCommit() }
            })
            .controlSize(.mini)
            .frame(width: 76)
            .disabled(disabled)
            .help(helpText)

            Button(action: onTapOriginal) {
                Text(L("原唱"))
                    .font(.system(size: 10.5, weight: origActive ? .bold : .medium))
                    .foregroundStyle(origActive ? StudioTheme.lyricGlow : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2.5)
                    .background(origActive ? accent.opacity(0.22) : .clear, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help(L("一键切至 100% 原唱"))

            Text("\(pct)%")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(origActive ? StudioTheme.lyricGlow : (backingActive ? backingColor : .secondary))
                .monospacedDigit()
                .frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay { Capsule().strokeBorder(StudioTheme.separator).allowsHitTesting(false) }
    }

    private func trackControlGroup(_ song: LibrarySong) -> some View {
        let extracted = model.extractedAccompaniments[song.id] ?? [:]
        let extractedList = model.extractedVersions(for: song.id)
        let current = model.libraryAudioVersion(for: song.id)
        let isBacking = current != .original
        let isExtractingThis = model.separatingSongID == song.id
        let pending = model.pendingAudioVersion
        let builtInModes: [(LibraryAudioVersion, String)] = [
            (.hqKaraoke, L("⚡ 高品质 · 保留和声（推荐）")),
            (.hqInst, L("⚡ 高品质 · 纯伴奏")),
            (.fastRoformer, L("⚡ 极速消人声（秒开即唱）"))
        ]
        let cloudModes: [(LibraryAudioVersion, String)] = [
            (.mvsepKaraoke, L("云端提取 · 保留和声")),
            (.mvsepInst, L("云端提取 · 纯伴奏"))
        ]
        let unextractedModes = builtInModes.filter { extracted[$0.0] == nil }
        let unextractedCloudModes = cloudModes.filter { extracted[$0.0] == nil }
        let isLiveThis = model.isLiveStreamingBacking && model.liveStreamingSongID == song.id
        let preferredBacking = isBacking ? current : model.preferredExtractedVersion(for: song.id)
        let hasBackingCapability = isLiveThis || preferredBacking != nil
        let extractPercentText: String = {
            guard isExtractingThis else { return "" }
            if isLiveThis {
                let pct = model.accompanimentProgress?.fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
                if model.stageVocalBlend >= 0.99 { return "\(L("原唱·抢算中"))\(pct)" }
                return model.isLiveBackingBuffering ? "\(L("暂播原唱·抢算中"))\(pct)" : "\(L("实时伴奏"))\(pct)"
            }
            if let f = model.accompanimentProgress?.fraction {
                return "\(L("提取中")) \(Int((f * 100).rounded()))%"
            }
            return L("提取中…")
        }()

        return HStack(spacing: 6) {
            // 统一原唱导唱比例滑块（0% 纯伴奏 ~ 100% 原唱）
            if hasBackingCapability {
                let sliderDisabled = !model.canAdjustStageVocalBlend
                unifiedVocalBlendSlider(
                    value: Binding(
                        get: { Double(model.stageVocalBlend) },
                        set: { model.setStageVocalBlend(Float($0), persist: false) }
                    ),
                    backingLabel: isLiveThis ? "⚡ 伴奏" : "伴奏",
                    isLiveAccent: isLiveThis,
                    disabled: sliderDisabled,
                    helpText: L("调节原唱与伴奏比例，点击两侧文字可一键切换"),
                    onTapBacking: { model.setStageVocalBlend(0, persist: !model.busy) },
                    onTapOriginal: { model.setStageVocalBlend(1, persist: !model.busy) },
                    onCommit: { model.setStageVocalBlend(model.stageVocalBlend, persist: !model.busy) }
                )
            } else if song.isPreSeparatedAccompaniment == true {
                Label(L("原生伴奏"), systemImage: "music.note")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.14), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.32)).allowsHitTesting(false) }
                    .help(L("此曲本身已是纯伴奏，可直接录唱，无需再执行 AI 消人声"))
            } else {
                let liveStartDisabled = !model.canAdjustStageVocalBlend || (model.separatingSongID != nil && model.separatingSongID != song.id)
                HStack(spacing: 5) {
                    Button {
                        model.startAutoLiveVocalRemoval(for: song)
                    } label: {
                        Text(L("⚡ 伴奏"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                    }
                    .buttonStyle(.plain)
                    .disabled(liveStartDisabled)
                    .help(L("一键智能开启实时伴奏"))

                    Slider(
                        value: Binding(
                            get: { 1.0 },
                            set: { next in
                                if next < 0.94 && !liveStartDisabled {
                                    model.startAutoLiveVocalRemoval(for: song)
                                }
                            }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)
                    .frame(width: 68)
                    .disabled(liveStartDisabled)
                    .help(L("向左拖动开启实时伴奏"))

                    Text(L("原唱"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(StudioTheme.lyricGlow)
                        .padding(.horizontal, 6).padding(.vertical, 2.5)
                        .background(accent.opacity(0.22), in: Capsule())

                    Text("100%")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(StudioTheme.lyricGlow)
                        .monospacedDigit()
                        .frame(width: 30, alignment: .trailing)
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.white.opacity(0.06), in: Capsule())
                .overlay { Capsule().strokeBorder(StudioTheme.separator).allowsHitTesting(false) }
            }

            // 选择伴奏音轨 选单（MV 自带伴奏锁定不显示 AI 提取，仅保留互换原唱/伴奏）
            if extracted[.mvTrack] != nil && !isExtractingThis {
                Menu {
                    Section(L("自带伴奏，无需提取")) {
                        Button(L("互换 MV 原唱 / 伴奏"), systemImage: "arrow.left.arrow.right") {
                            model.swapMvTracks(for: song)
                        }
                        .disabled(model.busy || model.loadingMedia)
                    }
                } label: {
                    Label(L("MV 自带伴奏"), systemImage: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isBacking ? accent : .primary)
                }
                .fixedSize()
                .disabled(model.busy || model.loadingMedia)
                .help(L("自带伴奏，无需提取"))
            } else {
                Menu {
                    if isExtractingThis {
                        Button(L("取消提取伴奏"), systemImage: "xmark.circle", role: .destructive) {
                            model.cancelAccompanimentExtraction()
                        }
                    } else {
                        if !extractedList.isEmpty {
                            Section(L("已提取伴奏音轨")) {
                                ForEach(extractedList, id: \.self) { option in
                                    Button(
                                        option.label,
                                        systemImage: current == option ? "checkmark" : (pending == option ? "clock" : "waveform")
                                    ) {
                                        model.setLibraryAudioVersion(for: song, version: option)
                                    }
                                    .disabled(model.busy || model.loadingMedia)
                                }
                            }
                        }
                        if !unextractedModes.isEmpty {
                            Section(extractedList.isEmpty ? L("离线伴奏提取（边听边提）") : L("提取其他伴奏")) {
                                ForEach(unextractedModes, id: \.0) { option, title in
                                    Button(title, systemImage: option == .fastRoformer ? "bolt.fill" : "sparkles") {
                                        model.extractAccompaniment(for: song, version: option)
                                    }
                                    .disabled(model.busy || model.loadingMedia || model.separatingSongID != nil)
                                }
                            }
                        }
                        if !unextractedCloudModes.isEmpty {
                            Section(L("云端伴奏提取（可选）")) {
                                ForEach(unextractedCloudModes, id: \.0) { option, title in
                                    Button(title, systemImage: "icloud.and.arrow.up") {
                                        model.extractAccompaniment(for: song, version: option)
                                    }
                                    .disabled(model.busy || model.loadingMedia || model.separatingSongID != nil)
                                }
                            }
                        }
                    }
                } label: {
                    let labelText: String = {
                        if isExtractingThis { return extractPercentText }
                        if pending != nil { return L("切换音轨中…") }
                        if let active = preferredBacking { return "\(L("伴奏音轨："))\(L(active.label))" }
                        return L("选择伴奏音轨")
                    }()
                    let iconName = isLiveThis ? "bolt.fill" : (isExtractingThis ? "hourglass" : (preferredBacking != nil ? "waveform" : "sparkles"))
                    let labelColor: Color = {
                        if isLiveThis {
                            return model.isLiveBackingBuffering ? StudioTheme.amber : Color(red: 0.34, green: 0.87, blue: 0.62)
                        }
                        return (isExtractingThis || preferredBacking == nil) ? StudioTheme.amber : (isBacking ? accent : .primary)
                    }()
                    Label(labelText, systemImage: iconName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(labelColor)
                        .monospacedDigit()
                }
                .fixedSize()
                .disabled(model.busy || model.loadingMedia)
                .help(preferredBacking.map { "\(L("选择或提取伴奏音轨（当前选中："))\(L($0.label))）" } ?? L("选择离线伴奏音轨或切换提取模式"))
            }
        }
    }

    private var lyricNavigationSheet: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(L("歌词定位")).font(.title2.bold())
            ScrollViewReader { proxy in
                List(model.lyrics.lines.filter { !$0.text.isEmpty }) { line in
                    Button {
                        model.seekToLyric(line)
                        lyricNavigator = false
                    } label: {
                        HStack(spacing: 15) {
                            Text(preciseTimeLabel(max(0, line.time + model.lyricDelay)))
                                .monospacedDigit().foregroundStyle(.secondary)
                            Text(line.text)
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).id(line.id)
                }
                .scrollContentBackground(.hidden)
                .background(StudioTheme.library, in: RoundedRectangle(cornerRadius: 8))
                .onAppear {
                    if let index = model.currentLyricIndex, model.lyrics.lines.indices.contains(index) {
                        proxy.scrollTo(model.lyrics.lines[index].id, anchor: .center)
                    }
                }
            }
            HStack { Spacer(); Button(L("关闭")) { lyricNavigator = false }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 550, height: 450).studioSheet()
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        sectionLabel(L("音频设备"))
                        Spacer()
                        Button { model.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.plain).disabled(model.busy).help(L("刷新"))
                    }
                    devicePicker(title: L("输入"), selection: $model.inputID, devices: model.inputs)
                        .onChange(of: model.inputID) { _, _ in model.deviceSelectionChanged(input: true) }
                    if let input = model.inputDevice, input.inputChannels > 1 {
                        Picker(L("通道"), selection: $model.inputChannel) {
                            ForEach(InputChannelSelection.options(for: input.inputChannels), id: \.self) { opt in
                                Text(L(opt.label)).tag(opt)
                            }
                        }
                        .font(.system(size: 11))
                        .disabled(model.busy || model.isRecording || model.isTestingMic)
                        .onChange(of: model.inputChannel) { _, _ in model.inputChannelSelectionChanged() }
                    }
                    devicePicker(title: L("输出"), selection: $model.outputID, devices: model.outputs)
                        .onChange(of: model.outputID) { _, _ in model.deviceSelectionChanged(input: false) }
                    Button {
                        if model.microphoneEnabled { model.disableMicrophone() } else { model.enableMicrophone() }
                    } label: {
                        HStack(spacing: 8) {
                            if model.enablingMicrophone { ProgressView().controlSize(.mini) }
                            else { Image(systemName: model.microphoneEnabled ? "mic.fill" : "mic") }
                            Text(L(model.enablingMicrophone ? "正在准备…" : model.microphoneEnabled ? "关闭麦克风" : "启用麦克风"))
                        }.font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity).frame(height: 34)
                    }.buttonStyle(StudioActionStyle())
                        .disabled(model.busy || model.inputs.isEmpty || model.outputs.isEmpty)
                }
                Divider()
                pitchControls
                Divider()
                MicLevelInspectorSection(model: model, meterStore: model.meterStore, accent: accent)
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    Toggle(isOn: $model.monitoring) {
                        Text(L("实时耳返监听")).font(.system(size: 13, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.mini)
                        .disabled(!model.microphoneEnabled || model.playingTakeID != nil || model.playingMicTest)
                    Toggle(isOn: $model.lowLatencyMonitor) {
                        HStack(spacing: 6) {
                            Text(L("低延迟监听模式")).font(.system(size: 12, weight: .medium))
                            if !model.audio.latencySummary.isEmpty {
                                Text(model.audio.latencySummary)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(model.lowLatencyMonitor ? accent : StudioTheme.amber)
                            }
                        }
                    }.toggleStyle(.switch).controlSize(.mini)
                        .disabled(model.isRecording || model.isTestingMic)
                    Toggle(isOn: $model.monitorEffectsEnabled) {
                        Text(L("人声音效")).font(.system(size: 12, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.mini)
                    Text(L(!model.monitorEffectsEnabled
                         ? "已关闭人声音效，返听直通输入的原始干声（不叠加声卡或机架效果）。"
                         : (model.lowLatencyMonitor
                            ? "大幅降低耳机返听延迟，保留完整人声效果；建议使用有线耳机。"
                            : "请使用有线耳机，并关闭声卡的直通监听。")))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // Simple Mode vs Pro Mode switcher (separates beginner 3-slider UI from Studio One-class Pro Rack!)
                    Picker("", selection: $model.proModeEnabled) {
                        Text(L("简单模式")).tag(false)
                        Text(L("专业模式")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)

                    effectSlider(L("人声音量"), value: $model.monitorGain, range: 0...1.5, label: "\(Int(model.monitorGain * 100))%")
                    if !model.proModeEnabled {
                        VStack(alignment: .leading, spacing: 14) {
                            Picker(L("音效预设"), selection: Binding(get: { model.preset }, set: { model.selectPreset($0) })) {
                                ForEach(SessionModel.vocalPresets, id: \.self) { Text(L($0)).tag($0) }
                            }.font(.system(size: 11)).id("vocal-preset-\(i18n.language.rawValue)")
                            effectSlider(L("明亮度"), value: $model.brightness, range: -4...6, label: String(format: "%+.0f dB", model.brightness))
                            effectSlider(L("压缩"), value: $model.compression, range: 0...1, label: "\(Int(model.compression * 100))%")
                            effectSlider(L("混响"), value: $model.reverb, range: 0...45, label: "\(Int(model.reverb))%")
                            VocalTuningControls(tuning: $model.vocalTuning)
                        }
                        .disabled(!model.monitorEffectsEnabled)
                        .opacity(model.monitorEffectsEnabled ? 1 : 0.48)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Menu {
                                if !ProUserPresetStore.shared.presets.isEmpty {
                                    Section("我的自定义预设") {
                                        ForEach(ProUserPresetStore.shared.presets) { up in
                                            Button {
                                                model.applyUserProPreset(up)
                                            } label: {
                                                if let badge = up.pluginSummary {
                                                    Text("★ \(up.name)（\(badge)）")
                                                } else {
                                                    Text("★ \(up.name)")
                                                }
                                            }
                                        }
                                    }
                                    Divider()
                                }
                                ForEach(ProRackSettings.studioPresets) { p in
                                    Button("\(p.name) — \(p.subtitle)") { model.applyProPreset(p) }
                                }
                            } label: {
                                HStack {
                                    let activePresetName = ProUserPresetStore.shared.preset(forID: model.proRackSettings.presetId)?.name
                                        ?? ProRackSettings.studioPresets.first(where: { $0.id == model.proRackSettings.presetId })?.name
                                        ?? "自定义"
                                    Text("机架预设：\(activePresetName)")
                                        .font(.system(size: 11, weight: .medium))
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                            }
                            .menuStyle(.borderlessButton)

                            HStack(spacing: 6) {
                                Toggle("实时修音", isOn: $model.proRackSettings.autoTuneEnabled)
                                    .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
                                if model.proRackSettings.autoTuneEnabled {
                                    Text(model.proRackSettings.autoTuneScaleBadge)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button(model.proRackSettings.bypassAll ? "已旁路" : "A/B") {
                                    model.proRackSettings.bypassAll.toggle()
                                }
                                .buttonStyle(.bordered).controlSize(.mini)
                                .tint(model.proRackSettings.bypassAll ? .orange : .secondary)
                            }

                            HStack(spacing: 8) {
                                Toggle("AI 降噪", isOn: $model.proRackSettings.denoiseEnabled)
                                    .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
                                Spacer()
                                Toggle("伴奏闪避", isOn: $model.proRackSettings.backingDuckEnabled)
                                    .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
                            }

                            Button {
                                model.showProRackSheet = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "slider.horizontal.below.square.and.square.filled")
                                    Text("打开专业调音台 / AU 机架")
                                        .font(.system(size: 12, weight: .semibold))
                                    if !model.proAUHost.slots.isEmpty {
                                        Text("+\(model.proAUHost.slots.count) AU")
                                            .font(.system(size: 9, design: .monospaced))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Capsule().fill(Color.white.opacity(0.22)))
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor.opacity(0.08)))
                        .disabled(!model.monitorEffectsEnabled)
                        .opacity(model.monitorEffectsEnabled ? 1 : 0.48)
                    }
                    Text(L("效果只用于监听与回听默认参数，录音保存原始人声。"))
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Divider()
                if model.isLiveCapturingStage && model.systemCapture.liveMonitorActive {
                    let liveVol = Binding<Float>(
                        get: { model.systemCapture.liveMonitorVolume },
                        set: { model.systemCapture.liveMonitorVolume = $0 }
                    )
                    effectSlider("伴奏音量", value: liveVol, range: 0...1, label: "\(Int(model.systemCapture.liveMonitorVolume * 100))%")
                } else if !model.isLiveCapturingStage && !model.isPlayAlongActive {
                    effectSlider(model.accompanimentURL != nil ? "伴奏音量" : "MV 音量", value: $model.videoVolume, range: 0...1, label: "\(Int(model.videoVolume * 100))%")
                }
            }.padding(22)
        }.background(StudioTheme.inspector)
    }

    private var pitchControls: some View {
        let isLivePitch = model.isLiveCapturingStage && model.systemCapture.liveMonitorActive
        let currentSt = isLivePitch ? model.systemCapture.livePitchSemitones : model.semitones
        let labelText = isLivePitch
            ? (currentSt == 0 ? L("原调") : (AppLocalization.shared.language == .en ? String(format: "%+d st", currentSt) : (currentSt > 0 ? "+\(currentSt) 半音" : "\(currentSt) 半音")))
            : model.pitchLabel
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel(L("伴奏升降调"))
                Spacer()
                Text(L("速度不变")).font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            HStack(spacing: 10) {
                Button {
                    if isLivePitch { model.systemCapture.livePitchSemitones -= 1 }
                    else { model.setPitch(model.semitones - 1) }
                } label: { Image(systemName: "minus").frame(width: 22, height: 22) }
                    .disabled(currentSt <= PitchRenderer.range.lowerBound)
                    .accessibilityLabel(L("降低一个半音")).help(L("降低一个半音"))
                Text(labelText).font(.system(size: 15, weight: .medium, design: .monospaced))
                    .frame(maxWidth: .infinity).foregroundStyle(accent)
                Button {
                    if isLivePitch { model.systemCapture.livePitchSemitones += 1 }
                    else { model.setPitch(model.semitones + 1) }
                } label: { Image(systemName: "plus").frame(width: 22, height: 22) }
                    .disabled(currentSt >= PitchRenderer.range.upperBound)
                    .accessibilityLabel(L("升高一个半音")).help(L("升高一个半音"))
                Button(L("原调")) {
                    if isLivePitch { model.systemCapture.livePitchSemitones = 0 }
                    else { model.setPitch(0) }
                }.disabled(currentSt == 0)
            }.disabled(
                isLivePitch
                    ? (model.isRecording || model.isFinalizing)
                    : (model.isLiveCapturingStage || model.busy || model.loadingMedia || !model.mediaReady || model.accompanimentURL == nil)
            )
            Text(L(isLivePitch ? "实时捕获变调即刻生效，范围 ±6 半音。" : (model.preparingPitch ? "正在准备伴奏，完成后恢复原播放位置。" : "每格一个半音，范围 ±6，实时即时生效。")))
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Circle().fill(model.isRecording ? StudioTheme.live : model.microphoneEnabled ? accent : Color.gray)
                .frame(width: 5, height: 5)
            if focusStage, let progress = model.accompanimentProgress, let name = model.separatingLabel ?? model.separatingModel?.rawValue {
                extractionStatus(progress, name: name)
            } else {
                Text(L(model.status)).lineLimit(1)
            }
            Spacer()
            if model.microphoneEnabled {
                Text(model.audio.deviceDescription + "  ·  " + model.audio.bufferDescription)
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            }
        }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 22).frame(height: 34)
    }

    private func extractionStatus(_ progress: AccompanimentExtractor.Progress, name: String) -> some View {
        let message = switch progress.phase {
        case .downloadingModel: "\(name) · 正在下载模型…"
        case .preparingModel: "\(name) · 正在准备模型…"
        case .loadingModel: "\(name) · 正在加载模型…"
        case .separating: "\(name) · 正在分离人声"
        case .saving: "正在合成并保存伴奏…"
        }
        return HStack(spacing: 8) {
            Text(message).lineLimit(1)
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .controlSize(.small).frame(width: 100)
                    .accessibilityLabel("伴奏提取进度")
                Text("\(Int(fraction * 100))%").monospacedDigit()
                if progress.phase == .separating {
                    if let seconds = progress.remainingSeconds, seconds.isFinite, seconds > 0 {
                        Text(L("预计剩余 \(timeLabel(ceil(seconds)))")).monospacedDigit()
                    } else {
                        Text(L("正在估算剩余时间…"))
                    }
                }
            } else {
                ProgressView().controlSize(.mini)
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .semibold))
    }

    private func devicePicker(title: String, selection: Binding<UInt32>, devices: [AudioDevice]) -> some View {
        Picker(title, selection: selection) {
            if devices.isEmpty { Text(L("没有可用设备")).tag(UInt32(0)) }
            ForEach(devices) { device in Text(device.name).tag(device.id) }
        }.font(.system(size: 11)).disabled(model.busy)
    }

    private func effectSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, label: String) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Text(label).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range).controlSize(.mini)
        }
    }
}

private struct MovieSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}

private struct StageSpacePlayMonitor: NSViewRepresentable {
    let isEnabled: Bool
    let onSpace: () -> Void
    var onEscape: (() -> Bool)? = nil

    final class ListenerView: NSView {
        var isEnabled = false
        var onSpace: (() -> Void)?
        var onEscape: (() -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let win = self.window, win.isKeyWindow, win.attachedSheet == nil else {
                        return event
                    }
                    if event.keyCode == 53,
                       event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                        if self.onEscape?() == true { return nil }
                        return event
                    }
                    guard self.isEnabled,
                          event.keyCode == 49,
                          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                        return event
                    }
                    if let fr = win.firstResponder,
                       (fr is NSTextView || fr is NSTextField || NSStringFromClass(type(of: fr)).contains("Text")) {
                        return event
                    }
                    self.onSpace?()
                    return nil
                }
            } else if window == nil, let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        deinit {
            if let m = monitor { NSEvent.removeMonitor(m) }
        }
    }

    func makeNSView(context: Context) -> ListenerView {
        let v = ListenerView()
        v.isEnabled = isEnabled
        v.onSpace = onSpace
        v.onEscape = onEscape
        return v
    }

    func updateNSView(_ nsView: ListenerView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onSpace = onSpace
        nsView.onEscape = onEscape
    }
}

/// Isolated mic level section that subscribes directly to `MicMeterStore` so 30–60 Hz meter updates
/// never invalidate the outer `ContentView` hierarchy or 975-song sidebar.
private struct MicLevelInspectorSection: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var meterStore: MicMeterStore
    let accent: Color

    var body: some View {
        let meter = meterStore.meter
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("麦克风电平")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(model.microphoneEnabled ? String(format: "%.0f dBFS", meter.peakDB) : "— dBFS")
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            LevelMeter(db: model.microphoneEnabled ? meter.peakDB : -60,
                       clipping: meter.clipUntil > ProcessInfo.processInfo.systemUptime)
            HStack {
                Text("−60")
                Spacer()
                Text("−18")
                Spacer()
                Text("0")
            }.font(.system(size: 9, design: .monospaced)).foregroundStyle(.tertiary)
            if meter.clipUntil > ProcessInfo.processInfo.systemUptime {
                Text(L("输入过载，请调低声卡增益")).font(.system(size: 10)).foregroundStyle(StudioTheme.live)
            }
            if model.isTestingMic || model.isFinishingMicTest {
                Label(model.isTestingMic ? "\(L("试音中 · 还剩")) \(model.micTestRemaining)s" : L("正在准备试音回放…"),
                      systemImage: "waveform")
                    .font(.caption).foregroundStyle(accent)
            } else if let result = model.micTestResult {
                Text(result.summary).font(.caption)
                    .foregroundStyle(result.level.nearClipping || result.frames == 0 ? StudioTheme.amber : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L(model.playingMicTest ? "停止试音回听" : "回听试音"), systemImage: model.playingMicTest ? "stop.fill" : "play.fill") {
                    model.toggleMicTestPlayback()
                }.disabled(model.busy || result.frames == 0)
            }
        }
    }
}

private struct LevelMeter: View {
    let db: Float
    let clipping: Bool
    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(0..<28) { index in
                    let threshold = -60 + Float(index) / 27 * 60
                    RoundedRectangle(cornerRadius: 1)
                        .fill(db > threshold ? (index > 25 ? StudioTheme.live : index > 21 ? StudioTheme.amber : accent) : StudioTheme.inset)
                }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }.frame(height: 14).accessibilityLabel("输入电平 \(Int(db)) dBFS\(clipping ? "，过载" : "")")
    }
}

private struct KeyboardShortcutsSheet: View {
    let onClose: () -> Void
    private let rows: [(key: String, title: String)] = [
        ("Space", "舞台播放 / 暂停伴奏"),
        ("⌘ R", "开始 / 停止录唱"),
        ("⌘ O", "添加歌曲（本地 / 网盘 / 私有曲库）"),
        ("⌘ L", "导入 LRC 同步歌词"),
        ("⌘ B", "收起 / 展开曲库侧边栏"),
        ("⌘ \\", "切换舞台专注模式"),
        ("⌘ ⇧ F", "在 Finder 中打开录音文件夹"),
        ("⌘ /", "打开此快捷键一览"),
        ("Esc", "关闭弹窗或退出当前专注模式")
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L("快捷键一览"), systemImage: "keyboard")
                    .font(.title3.bold())
                Spacer()
                Button(L("完成"), action: onClose).keyboardShortcut(.cancelAction)
            }
            Divider()
            VStack(spacing: 8) {
                ForEach(rows, id: \.key) { row in
                    HStack {
                        Text(row.title).font(.callout)
                        Spacer()
                        Text(row.key)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioTheme.separator, lineWidth: 1))
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

/// Isolated recording clock leaf view so 12–25 Hz timer ticks never re-evaluate `ContentView`.
private struct RecordingClockText: View {
    @ObservedObject var clockStore: PlaybackClockStore
    var prefix: String = ""

    var body: some View {
        Text("\(prefix)\(timeLabel(clockStore.recordingSeconds))").monospacedDigit()
    }
}

/// Isolated fullscreen transport timeline leaf view observing `PlaybackClockStore`.
private struct FullscreenTransportTimeline: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var clockStore: PlaybackClockStore
    @Binding var seeking: Bool
    @Binding var seekPosition: Double
    let onFinishScrub: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(timeLabel(seeking ? seekPosition : clockStore.position))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.86))
                .monospacedDigit()
            Slider(
                value: Binding(
                    get: { seeking ? seekPosition : clockStore.position },
                    set: {
                        if seeking { seekPosition = $0 } else { model.seek(to: $0) }
                    }
                ),
                in: 0...max(model.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        seekPosition = clockStore.position
                        seeking = true
                        model.beginStageScrub()
                    } else {
                        seeking = false
                        model.finishStageScrub(at: seekPosition)
                        onFinishScrub()
                    }
                }
            )
            .controlSize(.mini)
            .disabled(!model.canSeekOnStage)
            Text(timeLabel(model.duration.rounded()))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.62))
                .monospacedDigit()
        }
    }
}

/// Isolated main-stage transport timeline leaf view observing `PlaybackClockStore`.
private struct StageTransportTimeline: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var clockStore: PlaybackClockStore
    @Binding var seeking: Bool
    @Binding var seekPosition: Double

    var body: some View {
        VStack(spacing: 4) {
            if model.isRecording && model.punchRange == nil && !clockStore.recordedRanges.isEmpty && model.duration > 0.1 {
                let maxDur = max(model.duration, 1)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.08)).frame(height: 3.5)
                        ForEach(clockStore.recordedRanges) { range in
                            let s = min(1, max(0, range.startSec / maxDur))
                            let e = min(1, max(s, range.endSec / maxDur))
                            Capsule()
                                .fill(StudioTheme.live)
                                .frame(width: max(3, geo.size.width * (e - s)), height: 3.5)
                                .offset(x: geo.size.width * s)
                        }
                    }
                }
                .frame(height: 4)
                .padding(.horizontal, 44)
            }
            HStack(spacing: 12) {
                Text(timeLabel(seeking ? seekPosition : clockStore.position)).monospacedDigit()
                ZStack(alignment: .leading) {
                    if let bufFrac = model.liveBackingBufferedFraction,
                       (model.separatingSongID == model.selectedSongID || (model.isLiveStreamingBacking && model.liveStreamingSongID == model.selectedSongID)),
                       bufFrac > 0.01, bufFrac < 0.995 {
                        GeometryReader { geo in
                            Capsule()
                                .fill(StudioTheme.accent.opacity(0.28))
                                .frame(width: max(4, geo.size.width * CGFloat(min(1, max(0, bufFrac)))), height: 3.5)
                                .frame(maxHeight: .infinity, alignment: .center)
                        }
                        .frame(height: 16)
                        .allowsHitTesting(false)
                    }
                    Slider(value: Binding(get: { seeking ? seekPosition : clockStore.position }, set: {
                        if seeking { seekPosition = $0 } else { model.seek(to: $0) }
                    }),
                           in: 0...max(model.duration, 1), onEditingChanged: { editing in
                        if editing {
                            seekPosition = clockStore.position
                            seeking = true
                            model.beginStageScrub()
                        } else {
                            seeking = false
                            model.finishStageScrub(at: seekPosition)
                        }
                    }).controlSize(.mini).disabled(!model.canSeekOnStage)
                }
                .frame(height: 18)
                Text(timeLabel(model.duration.rounded())).monospacedDigit().foregroundStyle(.tertiary)
            }.font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
    }
}
