import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct ShareExportSource: Identifiable {
    let id = UUID()
    let take: Take
    let songArtist: String
    let duration: Double
    let songTimelineOffset: Double
    let lyricDelay: Double
    let lyrics: Lyrics
    let initialRange: PracticeRange?
    let audioLabel: String
    let photoImage: CGImage?
    let photoPlacement: PhotoMouthPlacement
    var sourceVideoURL: URL? = nil
    var initialVideoOverlay: VideoCharacterOverlayLayout = VideoCharacterOverlayLayout(kind: .none)
    let prepareAudio: @Sendable () async throws -> (mixWAV: URL, vocalWAV: URL, cleanup: @Sendable () -> Void)
}

@MainActor
private final class ShareExportSheetModel: ObservableObject {
    private static let coverByDefaultsKey = "ktake.share.coverBy"

    private struct PreparedShareAudio {
        let mixWAV: URL
        let vocalWAV: URL
        let vocalFrames: [ShareVocalFrame]
        let cleanup: @Sendable () -> Void
    }

    let source: ShareExportSource
    @Published var options: ShareExportOptions
    @Published var coverBy: String {
        didSet {
            QAEnvironment.defaults.set(coverBy, forKey: Self.coverByDefaultsKey)
            options.subtitle = Self.formatSubtitle(artist: source.songArtist, coverBy: coverBy)
        }
    }
    @Published var clipOnly: Bool
    @Published var previewTime: Double = 0
    @Published private(set) var previewImage: NSImage?
    @Published private(set) var isExporting = false
    @Published private(set) var isPreviewPlaying = false
    @Published private(set) var isPreparingPreview = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText = ""
    @Published private(set) var exportedURL: URL?
    @Published private(set) var errorText: String?

    private var exportTask: Task<Void, Never>?
    private var preparedAudioTask: Task<PreparedShareAudio, Error>?
    private var cachedAudio: PreparedShareAudio?
    private var previewAudioPlayer: AVAudioPlayer?
    private var previewTickTimer: Timer?
    private var cachedVideoFrame: CGImage?
    private var cachedVideoFrameKey: String = ""
    private var renderInFlight = false
    private var renderPending = false
    private var renderGeneration: UInt64 = 0

    init(source: ShareExportSource) {
        self.source = source
        let fullDur = max(0.5, source.duration)
        let hasInitialRange = source.initialRange != nil
        let start = source.initialRange?.start ?? 0
        let end = min(fullDur, source.initialRange?.end ?? fullDur)
        let savedCoverBy = QAEnvironment.defaults.string(forKey: Self.coverByDefaultsKey) ?? ""
        let subtitle = Self.formatSubtitle(artist: source.songArtist, coverBy: savedCoverBy)
        let defaultPhonetics = (QAEnvironment.defaults.object(forKey: SessionModel.showJapaneseRomajiKey) as? Bool) ?? true

        var opts = ShareExportOptions()
        opts.format = .videoMP4
        if source.sourceVideoURL != nil {
            opts.visualStyle = .originalVideo
            opts.aspectRatio = .landscape16x9
            var initialOverlay = source.initialVideoOverlay.clamped
            if initialOverlay.kind == .photoMouth && source.photoImage == nil {
                initialOverlay.kind = .none
            }
            opts.videoOverlay = initialOverlay
        } else {
            opts.visualStyle = .flowerMascot
            opts.aspectRatio = .portrait9x16
        }
        opts.startTime = start
        opts.endTime = max(start + 0.5, end)
        opts.songTitle = source.take.songName
        opts.subtitle = subtitle
        opts.showLyrics = !source.lyrics.lines.isEmpty
        opts.showPhonetics = defaultPhonetics && source.lyrics.hasAnnotations
        opts.showWatermark = true
        opts.includeOutro = true
        opts.songTimelineOffset = source.songTimelineOffset
        opts.lyricDelay = source.lyricDelay
        opts.sourceVideoURL = source.sourceVideoURL

        self.options = opts
        self.coverBy = savedCoverBy
        self.clipOnly = hasInitialRange
        self.previewTime = 0
        warmPreparedAudio()
        refreshPreview(fast: false)
    }

    static func formatSubtitle(artist: String, coverBy: String) -> String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = coverBy.trimmingCharacters(in: .whitespacesAndNewlines)
        if !a.isEmpty && !c.isEmpty { return "原唱：\(a) · 翻唱：\(c)" }
        if !c.isEmpty { return "翻唱：\(c)" }
        return a
    }

    var effectiveStart: Double { clipOnly ? options.startTime : 0 }
    var effectiveEnd: Double { clipOnly ? options.endTime : max(0.5, source.duration) }
    var clipDuration: Double { max(0.5, effectiveEnd - effectiveStart) }

    func clampPreviewTime() {
        previewTime = min(max(0, previewTime), clipDuration)
    }

    private func warmPreparedAudio() {
        guard preparedAudioTask == nil, cachedAudio == nil else { return }
        let src = source
        let fullDur = max(0.5, src.duration)
        preparedAudioTask = Task.detached(priority: .userInitiated) {
            let prepared = try await src.prepareAudio()
            if Task.isCancelled {
                prepared.cleanup()
                throw CancellationError()
            }
            let frames = (try? OfflineVocalAnalyzer.analyze(
                wavURL: prepared.vocalWAV,
                startTime: 0,
                duration: fullDur,
                fps: 30
            )) ?? []
            if Task.isCancelled {
                prepared.cleanup()
                throw CancellationError()
            }
            return PreparedShareAudio(
                mixWAV: prepared.mixWAV,
                vocalWAV: prepared.vocalWAV,
                vocalFrames: frames,
                cleanup: prepared.cleanup
            )
        }
    }

    private func ensurePreparedAudio() async throws -> PreparedShareAudio {
        if let cached = cachedAudio { return cached }
        warmPreparedAudio()
        guard let task = preparedAudioTask else {
            throw AppFailure(message: "无法准备预览音轨。")
        }
        let result = try await task.value
        cachedAudio = result
        return result
    }

    func applyPreset(seconds: Double, centered: Bool) {
        stopPreviewAudio()
        let total = max(0.5, source.duration)
        let len = min(total, seconds)
        clipOnly = true
        if centered && total > len {
            let start = max(0, (total - len) * 0.5)
            options.startTime = start
            options.endTime = min(total, start + len)
        } else {
            options.startTime = 0
            options.endTime = len
        }
        previewTime = 0
        refreshPreview(fast: false)
    }

    func applyABRange() {
        guard let range = source.initialRange else { return }
        stopPreviewAudio()
        clipOnly = true
        options.startTime = max(0, min(source.duration - 0.5, range.start))
        options.endTime = min(source.duration, max(options.startTime + 0.5, range.end))
        previewTime = 0
        refreshPreview(fast: false)
    }

    private func vocalMetrics(atAbsoluteTime absTime: Double) -> ShareVocalFrame {
        if let frames = cachedAudio?.vocalFrames, !frames.isEmpty {
            let idx = min(frames.count - 1, max(0, Int((absTime * 30.0).rounded())))
            return frames[idx]
        }
        var sampleBands = Array(repeating: Float(0), count: 20)
        for i in 0..<20 {
            let norm = Float(i) / 19.0
            sampleBands[i] = max(0.08, min(0.95, 0.30 + 0.42 * sin(norm * .pi + Float(absTime) * 2.1) * cos(Float(i) * 0.4)))
        }
        return ShareVocalFrame(
            energy: 0.52,
            brightness: 0.50,
            voiceActive: true,
            voiceLevel: 0.56,
            vowelA: 0.55,
            vowelO: 0.20,
            vowelE: 0.25,
            bands: sampleBands
        )
    }

    func refreshPreview(fast: Bool = false) {
        if renderInFlight {
            renderPending = true
            return
        }
        renderInFlight = true
        renderPending = false
        renderGeneration &+= 1
        let gen = renderGeneration

        var opts = options
        opts.startTime = effectiveStart
        opts.endTime = effectiveEnd
        opts.showWatermark = true
        opts.includeOutro = true
        if opts.visualStyle == .originalVideo {
            VideoCharacterOverlayLayout.save(opts.videoOverlay)
        }

        let fullSize = opts.aspectRatio.pixelSize(highResolution: opts.highResolution)
        let renderSize: CGSize
        if fast {
            let maxSide = max(fullSize.width, fullSize.height)
            let scale = min(1.0, 560.0 / max(1.0, maxSide))
            renderSize = CGSize(width: max(64, (fullSize.width * scale).rounded()),
                                height: max(64, (fullSize.height * scale).rounded()))
        } else {
            renderSize = fullSize
        }

        let clipTime = min(max(0, previewTime), clipDuration)
        let absTime = effectiveStart + clipTime
        let metrics = vocalMetrics(atAbsoluteTime: absTime)
        let lyrics = source.lyrics
        let photoImage = source.photoImage
        let photoPlacement = source.photoPlacement
        let vURL = (opts.visualStyle == .originalVideo) ? source.sourceVideoURL : nil
        let videoTime = max(0, source.songTimelineOffset + absTime)
        let videoKey = vURL.map { "\($0.path)|\(Int((videoTime * (fast ? 10 : 20)).rounded()))" } ?? ""
        let existingVideoFrame = (videoKey == cachedVideoFrameKey) ? cachedVideoFrame : nil

        Task.detached(priority: fast ? .userInteractive : .userInitiated) { [weak self] in
            var videoFrame = existingVideoFrame
            var updatedKey: String? = nil
            if let vURL, videoFrame == nil {
                videoFrame = ShareFrameRenderer.extractPreviewVideoFrame(from: vURL, at: videoTime)
                updatedKey = videoKey
            }
            let rendered = ShareFrameRenderer.renderPreviewImage(
                size: renderSize,
                options: opts,
                lyrics: lyrics,
                photoImage: photoImage,
                photoPlacement: photoPlacement,
                previewClipTime: clipTime,
                metrics: metrics,
                videoFrame: videoFrame
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.renderInFlight = false
                if let updatedKey, let vf = videoFrame {
                    self.cachedVideoFrameKey = updatedKey
                    self.cachedVideoFrame = vf
                }
                if gen == self.renderGeneration || rendered != nil {
                    self.previewImage = rendered
                }
                if self.renderPending {
                    self.renderPending = false
                    self.refreshPreview(fast: self.isPreviewPlaying)
                }
            }
        }
    }

    func seekPreview(to newClipTime: Double) {
        let clamped = min(max(0, newClipTime), clipDuration)
        previewTime = clamped
        if let player = previewAudioPlayer, isPreviewPlaying {
            let targetAbs = min(max(0, effectiveStart + clamped), max(0, player.duration - 0.05))
            player.currentTime = targetAbs
        }
        refreshPreview(fast: isPreviewPlaying)
    }

    func startExport() {
        guard !isExporting else { return }
        let destination: URL
        if let qaURL = QAEnvironment.dequeueSaveURL() {
            destination = qaURL
        } else {
            let panel = NSSavePanel()
            switch options.format {
            case .videoMP4: panel.allowedContentTypes = [.mpeg4Movie]
            case .audioM4A: panel.allowedContentTypes = [.mpeg4Audio]
            case .audioWAV: panel.allowedContentTypes = [.wav]
            }
            let clipTag = clipOnly ? "片段" : "完整"
            let styleTag = options.format.isVideo ? "-\(options.visualStyle.label)" : ""
            let safeSong = source.take.songName.replacingOccurrences(of: "/", with: "-")
            panel.nameFieldStringValue = "\(safeSong)-\(clipTag)\(styleTag).\(options.format.fileExtension)"
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            destination = picked
        }

        let requiredFreeBytes: Int64 = options.format.isVideo ? (120 * 1024 * 1024) : (40 * 1024 * 1024)
        let targetDir = destination.deletingLastPathComponent()
        if let vals = try? targetDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]),
           let avail = vals.volumeAvailableCapacityForImportantUsage ?? vals.volumeAvailableCapacity.map({ Int64($0) }),
           avail < requiredFreeBytes {
            let availMB = max(0, avail / (1024 * 1024))
            let reqMB = requiredFreeBytes / (1024 * 1024)
            errorText = "目标磁盘可用空间不足（剩余约 \(availMB) MB，导出需要至少 \(reqMB) MB），请清理空间或更换路径后重试。"
            return
        }

        var runOptions = options
        runOptions.startTime = effectiveStart
        runOptions.endTime = effectiveEnd
        runOptions.showWatermark = true
        runOptions.includeOutro = true
        runOptions.sourceVideoURL = source.sourceVideoURL
        stopPreviewAudio()

        isExporting = true
        exportedURL = nil
        errorText = nil
        progress = 0.02
        statusText = "正在准备音轨…"

        let src = source
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.exportTask = nil
                if self.isExporting {
                    self.isExporting = false
                }
            }
            do {
                let prepared = try await self.ensurePreparedAudio()
                try Task.checkCancellation()
                try await ShareExporter.export(
                    mixWAV: prepared.mixWAV,
                    vocalStemWAV: prepared.vocalWAV,
                    lyrics: src.lyrics,
                    photoImage: src.photoImage,
                    photoPlacement: src.photoPlacement,
                    options: runOptions,
                    destination: destination,
                    progress: { [weak self] p, text in
                        Task { @MainActor [weak self] in
                            guard let self, self.isExporting, !(self.exportTask?.isCancelled ?? true) else { return }
                            self.progress = p
                            self.statusText = text
                        }
                    }
                )
                guard !Task.isCancelled else {
                    self.statusText = "已取消导出"
                    return
                }
                self.isExporting = false
                self.progress = 1
                self.exportedURL = destination
                self.statusText = "已导出：\(destination.lastPathComponent)"
            } catch is CancellationError {
                self.isExporting = false
                self.statusText = "已取消导出"
            } catch {
                if Task.isCancelled {
                    self.isExporting = false
                    self.statusText = "已取消导出"
                    return
                }
                self.isExporting = false
                self.errorText = "导出失败：\(error.localizedDescription)"
                self.statusText = ""
            }
        }
    }

    func togglePreviewAudio() {
        if isPreviewPlaying {
            stopPreviewAudio()
            return
        }
        if previewTime >= clipDuration - 0.08 {
            previewTime = 0
        }
        let start = effectiveStart
        let end = effectiveEnd
        let resumeOffset = previewTime
        isPreviewPlaying = true
        isPreparingPreview = (cachedAudio == nil)
        errorText = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                let prepared = try await self.ensurePreparedAudio()
                self.isPreparingPreview = false
                guard self.isPreviewPlaying else { return }
                let player: AVAudioPlayer
                if let existing = self.previewAudioPlayer, existing.url == prepared.mixWAV {
                    player = existing
                } else {
                    player = try AVAudioPlayer(contentsOf: prepared.mixWAV)
                    player.prepareToPlay()
                    self.previewAudioPlayer = player
                }
                let playStart = min(max(0, start + resumeOffset), max(0, player.duration - 0.05))
                player.currentTime = playStart
                player.play()
                self.previewTickTimer?.invalidate()
                self.previewTickTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 25.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let p = self.previewAudioPlayer else { return }
                        if !p.isPlaying || p.currentTime >= end - 0.02 {
                            self.stopPreviewAudio()
                            if p.currentTime >= end - 0.05 {
                                self.previewTime = 0
                                self.refreshPreview(fast: false)
                            }
                            return
                        }
                        self.previewTime = max(0, min(self.clipDuration, p.currentTime - start))
                        self.refreshPreview(fast: true)
                    }
                }
            } catch {
                self.isPreparingPreview = false
                self.stopPreviewAudio()
                self.errorText = "预览加载失败：\(error.localizedDescription)"
            }
        }
    }

    func stopPreviewAudio() {
        previewTickTimer?.invalidate()
        previewTickTimer = nil
        previewAudioPlayer?.pause()
        isPreviewPlaying = false
        isPreparingPreview = false
    }

    func cancelExport() {
        stopPreviewAudio()
        guard exportTask != nil else { return }
        exportTask?.cancel()
        statusText = "正在取消导出…"
    }

    func cleanupAll() {
        cancelExport()
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil
        preparedAudioTask?.cancel()
        preparedAudioTask = nil
        cachedAudio?.cleanup()
        cachedAudio = nil
    }

    func shareExportedFile(from view: NSView?) {
        guard let url = exportedURL else { return }
        let picker = NSSharingServicePicker(items: [url])
        if let view {
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } else if let contentView = NSApp.keyWindow?.contentView {
            let rect = CGRect(x: contentView.bounds.midX - 10, y: contentView.bounds.midY - 10, width: 20, height: 20)
            picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
    }
}

struct ShareExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ShareExportSheetModel

    init(source: ShareExportSource) {
        _model = StateObject(wrappedValue: ShareExportSheetModel(source: source))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("导出分享")).font(.title2.bold())
                    Text("\(model.source.take.songName) · \(model.source.audioLabel)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).disabled(model.isExporting)
            }

            HStack(alignment: .top, spacing: 22) {
                // Left: Large Cinema Live Preview + Playback Bar
                if model.options.format.isVideo {
                    previewColumn
                }

                // Right: Controls
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        // Format
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("导出格式")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Picker(L("导出格式"), selection: $model.options.format) {
                                ForEach(ShareExportFormat.allCases) { fmt in
                                    Text(fmt.label).tag(fmt)
                                }
                            }
                            .pickerStyle(.segmented).labelsHidden()
                            .disabled(model.isExporting)
                        }

                        // Range (Full vs Clip)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(L("导出范围")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Text(L("时长 \(preciseTimeLabel(model.clipDuration))")).font(.caption).monospacedDigit().foregroundStyle(StudioTheme.accent)
                            }
                            Picker(L("范围"), selection: $model.clipOnly) {
                                Text(L("完整录音")).tag(false)
                                Text(L("精彩片段")).tag(true)
                            }
                            .pickerStyle(.segmented).labelsHidden()
                            .disabled(model.isExporting)
                            .onChange(of: model.clipOnly) { _, _ in
                                model.stopPreviewAudio()
                                model.clampPreviewTime()
                                model.refreshPreview(fast: false)
                            }

                            if model.clipOnly {
                                HStack(spacing: 6) {
                                    if model.source.initialRange != nil {
                                        Button(L("使用 A–B")) { model.applyABRange() }.controlSize(.small)
                                    }
                                    Button(L("前 30 秒")) { model.applyPreset(seconds: 30, centered: false) }.controlSize(.small)
                                    Button(L("高潮 30 秒")) { model.applyPreset(seconds: 30, centered: true) }.controlSize(.small)
                                    Button(L("60 秒")) { model.applyPreset(seconds: 60, centered: true) }.controlSize(.small)
                                }
                                .disabled(model.isExporting)

                                let canTrim = model.source.duration > 0.6
                                let endUpper = max(0.6, model.source.duration)

                                HStack {
                                    Text(L("起点")).font(.caption).frame(width: 32, alignment: .leading)
                                    Slider(value: Binding(
                                        get: { model.options.startTime },
                                        set: { val in
                                            model.stopPreviewAudio()
                                            model.options.startTime = min(val, max(0, model.options.endTime - 0.5))
                                            model.clampPreviewTime()
                                            model.refreshPreview(fast: false)
                                        }
                                    ), in: 0...max(0.5, model.source.duration - 0.5))
                                    Text(preciseTimeLabel(model.options.startTime)).font(.caption).monospacedDigit().frame(width: 48, alignment: .trailing)
                                }.disabled(model.isExporting || !canTrim)

                                HStack {
                                    Text(L("终点")).font(.caption).frame(width: 32, alignment: .leading)
                                    Slider(value: Binding(
                                        get: { model.options.endTime },
                                        set: { val in
                                            model.stopPreviewAudio()
                                            model.options.endTime = max(val, min(model.source.duration, model.options.startTime + 0.5))
                                            model.clampPreviewTime()
                                            model.refreshPreview(fast: false)
                                        }
                                    ), in: 0.5...endUpper)
                                    Text(preciseTimeLabel(model.options.endTime)).font(.caption).monospacedDigit().frame(width: 48, alignment: .trailing)
                                }.disabled(model.isExporting || !canTrim)
                            }
                        }

                        // Audio-only playback bar when exporting M4A/WAV
                        if !model.options.format.isVideo {
                            audioPlaybackBar
                        }

                        // Visual Style & Aspect Ratio (for video)
                        if model.options.format.isVideo {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L("视觉效果")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                let availableStyles = ShareVisualStyle.allCases.filter {
                                    $0 != .originalVideo || model.source.sourceVideoURL != nil
                                }
                                HStack(spacing: 8) {
                                    ForEach(availableStyles) { style in
                                        let active = model.options.visualStyle == style
                                        Button {
                                            model.options.visualStyle = style
                                            model.refreshPreview(fast: false)
                                        } label: {
                                            VStack(spacing: 5) {
                                                Image(systemName: style.icon).font(.system(size: 16))
                                                Text(style.label).font(.caption2).lineLimit(1)
                                            }
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 8)
                                            .background(active ? StudioTheme.accent.opacity(0.22) : StudioTheme.inset,
                                                        in: RoundedRectangle(cornerRadius: 8))
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 8)
                                                    .strokeBorder(active ? StudioTheme.accent : StudioTheme.separator)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .disabled(model.isExporting)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text(L("画面比例")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Picker(L("画面比例"), selection: $model.options.aspectRatio) {
                                    ForEach(ShareAspectRatio.allCases) { ratio in
                                        Text(ratio.label).tag(ratio)
                                    }
                                }
                                .pickerStyle(.segmented).labelsHidden()
                                .disabled(model.isExporting)
                                .onChange(of: model.options.aspectRatio) { _, _ in model.refreshPreview(fast: false) }
                            }

                            HStack(spacing: 10) {
                                Text(L("清晰度")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Picker(L("清晰度"), selection: $model.options.highResolution) {
                                    Text(L("标准 720p")).tag(false)
                                    Text(L("高清 1080p")).tag(true)
                                }
                                .pickerStyle(.segmented).labelsHidden()
                                .disabled(model.isExporting)
                                .onChange(of: model.options.highResolution) { _, _ in model.refreshPreview(fast: false) }
                            }

                            if model.options.visualStyle == .originalVideo {
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack {
                                        Text(L("视频画面挂件")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                        Spacer()
                                        if model.options.videoOverlay.kind != .none {
                                            Button(L("重置位置")) {
                                                model.options.videoOverlay.centerX = VideoCharacterOverlayLayout.defaultCenterX
                                                model.options.videoOverlay.centerY = VideoCharacterOverlayLayout.defaultCenterY
                                                model.options.videoOverlay.scale = VideoCharacterOverlayLayout.defaultScale
                                                model.refreshPreview(fast: false)
                                            }
                                            .font(.caption2)
                                            .buttonStyle(.plain)
                                            .foregroundStyle(StudioTheme.accent)
                                            .disabled(model.isExporting)
                                        }
                                    }
                                    HStack(spacing: 6) {
                                        ForEach(VideoCharacterOverlayKind.allCases) { kind in
                                            let active = model.options.videoOverlay.kind == kind
                                            let photoMissing = (kind == .photoMouth && model.source.photoImage == nil)
                                            Button {
                                                guard !photoMissing else { return }
                                                model.options.videoOverlay.kind = kind
                                                model.refreshPreview(fast: false)
                                            } label: {
                                                Label(L(kind.label), systemImage: kind.icon)
                                                    .font(.caption2.weight(.semibold))
                                                    .frame(maxWidth: .infinity)
                                                    .padding(.vertical, 6)
                                                    .background(active ? StudioTheme.accent.opacity(0.22) : StudioTheme.inset,
                                                                in: RoundedRectangle(cornerRadius: 7))
                                                    .overlay {
                                                        RoundedRectangle(cornerRadius: 7)
                                                            .strokeBorder(active ? StudioTheme.accent : StudioTheme.separator)
                                                    }
                                            }
                                            .buttonStyle(.plain)
                                            .opacity(photoMissing ? 0.42 : 1.0)
                                            .disabled(photoMissing || model.isExporting)
                                            .help(photoMissing ? "请先在主舞台「照片」中上传照片" : (kind == .none ? "从导出视频中去掉挂件" : "在视频上叠加「\(kind.label)」，可在左侧预览中拖动位置与缩放"))
                                        }
                                    }
                                    if model.options.videoOverlay.kind != .none {
                                        HStack(spacing: 8) {
                                            Text(L("挂件大小")).font(.caption2).foregroundStyle(.secondary)
                                            Slider(
                                                value: Binding(
                                                    get: { model.options.videoOverlay.scale },
                                                    set: { val in
                                                        model.options.videoOverlay.scale = val
                                                        model.refreshPreview(fast: false)
                                                    }
                                                ),
                                                in: VideoCharacterOverlayLayout.minScale...VideoCharacterOverlayLayout.maxScale
                                            )
                                            .controlSize(.mini)
                                            Text("\(Int((model.options.videoOverlay.scale * 100).rounded()))%")
                                                .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                                                .frame(width: 36, alignment: .trailing)
                                        }
                                        .disabled(model.isExporting)
                                    }
                                }
                            }

                            HStack(spacing: 14) {
                                Toggle(L("显示歌名与歌手"), isOn: $model.options.showTitle)
                                    .toggleStyle(.checkbox)
                                    .disabled(model.isExporting)
                                    .onChange(of: model.options.showTitle) { _, _ in model.refreshPreview(fast: false) }
                                Toggle(L("显示同步歌词"), isOn: $model.options.showLyrics)
                                    .toggleStyle(.checkbox)
                                    .disabled(model.source.lyrics.lines.isEmpty || model.isExporting)
                                    .onChange(of: model.options.showLyrics) { _, _ in model.refreshPreview(fast: false) }
                                if model.options.showLyrics && model.source.lyrics.hasAnnotations {
                                    Toggle(L("显示歌词注音"), isOn: $model.options.showPhonetics)
                                        .toggleStyle(.checkbox)
                                        .disabled(model.isExporting)
                                        .onChange(of: model.options.showPhonetics) { _, _ in model.refreshPreview(fast: false) }
                                }
                            }.font(.callout)
                        }

                        // Song title & cover artist overlay edit
                        if model.options.showTitle || !model.options.format.isVideo {
                            HStack {
                                Text(L("封面标题")).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                                TextField(L("歌曲名称"), text: $model.options.songTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(model.isExporting)
                                    .onChange(of: model.options.songTitle) { _, _ in model.refreshPreview(fast: false) }
                            }
                            HStack {
                                Text(L("翻唱人")).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                                TextField(L("选填，留空则不显示"), text: $model.coverBy)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(model.isExporting)
                                    .onChange(of: model.coverBy) { _, _ in model.refreshPreview(fast: false) }
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(minWidth: 360)
            }

            Divider()

            // Status / Progress / Actions
            if model.isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: model.progress)
                    HStack {
                        Text(model.statusText).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("取消导出")) { model.cancelExport() }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    if let err = model.errorText {
                        Text(err).font(.caption).foregroundStyle(StudioTheme.live).lineLimit(2)
                    } else if !model.statusText.isEmpty {
                        Text(model.statusText).font(.caption).foregroundStyle(StudioTheme.accent).lineLimit(1)
                    }
                    Spacer()
                    if let url = model.exportedURL {
                        Button(L("在 Finder 中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        Button(L("系统分享…")) {
                            model.shareExportedFile(from: nil)
                        }
                    }
                    Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(model.options.format.isVideo ? "导出短视频…" : "导出音频…") {
                        model.startExport()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: model.options.format.isVideo ? 880 : 500)
        .studioSheet()
        .interactiveDismissDisabled(model.isExporting)
        .onDisappear { model.cleanupAll() }
    }

    private var audioPlaybackBar: some View {
        HStack(spacing: 10) {
            Button {
                model.togglePreviewAudio()
            } label: {
                ZStack {
                    Circle()
                        .fill(model.isPreviewPlaying ? StudioTheme.accent : StudioTheme.accent.opacity(0.20))
                        .frame(width: 32, height: 32)
                    if model.isPreparingPreview {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    } else {
                        Image(systemName: model.isPreviewPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(model.isPreviewPlaying ? StudioTheme.canvas : StudioTheme.accent)
                            .offset(x: model.isPreviewPlaying ? 0 : 1)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.isExporting)
            .help(model.isPreviewPlaying ? "暂停预览" : "播放预览")

            Slider(
                value: Binding(
                    get: { model.previewTime },
                    set: { model.seekPreview(to: $0) }
                ),
                in: 0...max(0.5, model.clipDuration)
            )
            .tint(StudioTheme.accent)

            Text("\(preciseTimeLabel(model.previewTime)) / \(preciseTimeLabel(model.clipDuration))")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(StudioTheme.inset.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(StudioTheme.separator, lineWidth: 1)
        }
        .disabled(model.isExporting)
    }

    private var previewColumn: some View {
        let canManipulateOverlay = model.options.visualStyle == .originalVideo && model.options.videoOverlay.kind != .none
        return VStack(spacing: 10) {
            GeometryReader { geo in
                let pad: CGFloat = 10
                let innerSize = CGSize(width: max(1, geo.size.width - pad * 2),
                                       height: max(1, geo.size.height - pad * 2))
                let fitted = aspectFitRect(imageSize: model.options.aspectRatio.pixelSize, in: innerSize)
                    .offsetBy(dx: pad, dy: pad)
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [StudioTheme.canvas, Color.black.opacity(0.92)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        }
                        .shadow(color: Color.black.opacity(0.45), radius: 16, x: 0, y: 8)
                    if let img = model.previewImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: fitted.width, height: fitted.height)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .shadow(color: Color.black.opacity(0.55), radius: 10, x: 0, y: 4)
                            .position(x: fitted.midX, y: fitted.midY)
                            .onTapGesture {
                                if !canManipulateOverlay && !model.isExporting {
                                    model.togglePreviewAudio()
                                }
                            }
                    }
                    if canManipulateOverlay {
                        SharePreviewVideoOverlayControl(
                            previewRect: fitted,
                            layout: $model.options.videoOverlay,
                            disabled: model.isExporting,
                            onChanged: { model.refreshPreview(fast: false) }
                        )
                    }
                }
            }
            .frame(width: 390, height: 470)

            if canManipulateOverlay {
                Text(L("拖动预览中挂件调位置 · 拖右下角缩放 · 点 × 去掉"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(width: 390)
            }

            audioPlaybackBar
                .frame(width: 390)
        }
    }
}
