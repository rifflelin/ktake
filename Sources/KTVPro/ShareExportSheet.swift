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
    let prepareAudio: @Sendable () async throws -> (mixWAV: URL, vocalWAV: URL, cleanup: @Sendable () -> Void)
}

@MainActor
private final class ShareExportSheetModel: ObservableObject {
    private static let coverByDefaultsKey = "ktake.share.coverBy"

    let source: ShareExportSource
    @Published var options: ShareExportOptions
    @Published var coverBy: String {
        didSet {
            UserDefaults.standard.set(coverBy, forKey: Self.coverByDefaultsKey)
            options.subtitle = Self.formatSubtitle(artist: source.songArtist, coverBy: coverBy)
        }
    }
    @Published var clipOnly: Bool
    @Published var previewTime: Double = 0
    @Published private(set) var previewImage: NSImage?
    @Published private(set) var isExporting = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText = ""
    @Published private(set) var exportedURL: URL?
    @Published private(set) var errorText: String?

    private var exportTask: Task<Void, Never>?

    init(source: ShareExportSource) {
        self.source = source
        let fullDur = max(0.5, source.duration)
        let hasInitialRange = source.initialRange != nil
        let start = source.initialRange?.start ?? 0
        let end = min(fullDur, source.initialRange?.end ?? fullDur)
        let savedCoverBy = UserDefaults.standard.string(forKey: Self.coverByDefaultsKey) ?? ""
        let subtitle = Self.formatSubtitle(artist: source.songArtist, coverBy: savedCoverBy)

        var opts = ShareExportOptions()
        opts.format = .videoMP4
        opts.visualStyle = .flowerMascot
        opts.aspectRatio = .portrait9x16
        opts.startTime = start
        opts.endTime = max(start + 0.5, end)
        opts.songTitle = source.take.songName
        opts.subtitle = subtitle
        opts.showLyrics = !source.lyrics.lines.isEmpty
        opts.showWatermark = true
        opts.songTimelineOffset = source.songTimelineOffset
        opts.lyricDelay = source.lyricDelay

        self.options = opts
        self.coverBy = savedCoverBy
        self.clipOnly = hasInitialRange
        self.previewTime = min(max(0, (opts.endTime - opts.startTime) * 0.35), max(0, opts.endTime - opts.startTime))
        refreshPreview()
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

    func applyPreset(seconds: Double, centered: Bool) {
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
        previewTime = min(previewTime, clipDuration)
        refreshPreview()
    }

    func applyABRange() {
        guard let range = source.initialRange else { return }
        clipOnly = true
        options.startTime = max(0, min(source.duration - 0.5, range.start))
        options.endTime = min(source.duration, max(options.startTime + 0.5, range.end))
        previewTime = min(previewTime, clipDuration)
        refreshPreview()
    }

    func refreshPreview() {
        var opts = options
        opts.startTime = effectiveStart
        opts.endTime = effectiveEnd
        opts.showWatermark = true
        // Render preview at the EXACT full export resolution so fonts, strokes, glow,
        // lyrics truncation, and FlowerSinger proportions match the exported MP4 1:1.
        let renderSize = opts.aspectRatio.pixelSize

        // Synthetic lively vocal frame so preview demonstrates mouth/orb reactivity accurately
        let t = previewTime
        var sampleBands = Array(repeating: Float(0), count: 20)
        for i in 0..<20 {
            let norm = Float(i) / 19.0
            sampleBands[i] = max(0.08, min(0.95, 0.32 + 0.45 * sin(norm * .pi + Float(t) * 2.1) * cos(Float(i) * 0.4)))
        }
        let sampleMetrics = ShareVocalFrame(
            energy: 0.62,
            brightness: 0.56,
            voiceActive: true,
            voiceLevel: 0.68,
            vowelA: 0.65,
            vowelO: 0.15,
            vowelE: 0.20,
            bands: sampleBands
        )
        previewImage = ShareFrameRenderer.renderPreviewImage(
            size: renderSize,
            options: opts,
            lyrics: source.lyrics,
            photoImage: source.photoImage,
            photoPlacement: source.photoPlacement,
            previewClipTime: min(previewTime, clipDuration),
            metrics: sampleMetrics
        )
    }

    func startExport() {
        guard !isExporting else { return }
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
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        var runOptions = options
        runOptions.startTime = effectiveStart
        runOptions.endTime = effectiveEnd
        runOptions.showWatermark = true

        isExporting = true
        exportedURL = nil
        errorText = nil
        progress = 0.02
        statusText = "正在准备音轨…"

        let src = source
        exportTask = Task {
            do {
                let prepared = try await src.prepareAudio()
                defer { prepared.cleanup() }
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
                            guard let self, self.isExporting else { return }
                            self.progress = p
                            self.statusText = text
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                isExporting = false
                progress = 1
                exportedURL = destination
                statusText = "已导出：\(destination.lastPathComponent)"
            } catch {
                guard !Task.isCancelled else { return }
                isExporting = false
                errorText = "导出失败：\(error.localizedDescription)"
                statusText = ""
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        statusText = "已取消导出"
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
                    Text("导出分享（短视频 / 音频 / 片段）").font(.title2.bold())
                    Text("\(model.source.take.songName) · \(model.source.audioLabel)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).disabled(model.isExporting)
            }

            HStack(alignment: .top, spacing: 18) {
                // Left: Live Preview
                if model.options.format.isVideo {
                    previewColumn
                }

                // Right: Controls
                VStack(alignment: .leading, spacing: 14) {
                    // Format
                    VStack(alignment: .leading, spacing: 6) {
                        Text("导出格式").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Picker("导出格式", selection: $model.options.format) {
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
                            Text("导出范围").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Text("时长 \(preciseTimeLabel(model.clipDuration))").font(.caption).monospacedDigit().foregroundStyle(StudioTheme.accent)
                        }
                        Picker("范围", selection: $model.clipOnly) {
                            Text("完整录音").tag(false)
                            Text("精彩片段").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        .disabled(model.isExporting)
                        .onChange(of: model.clipOnly) { _, _ in model.refreshPreview() }

                        if model.clipOnly {
                            HStack(spacing: 6) {
                                if model.source.initialRange != nil {
                                    Button("使用 A–B") { model.applyABRange() }.controlSize(.small)
                                }
                                Button("前 30 秒") { model.applyPreset(seconds: 30, centered: false) }.controlSize(.small)
                                Button("高潮 30 秒") { model.applyPreset(seconds: 30, centered: true) }.controlSize(.small)
                                Button("60 秒") { model.applyPreset(seconds: 60, centered: true) }.controlSize(.small)
                            }
                            .disabled(model.isExporting)

                            let canTrim = model.source.duration > 0.6
                            let endUpper = max(0.6, model.source.duration)

                            HStack {
                                Text("起点").font(.caption).frame(width: 32, alignment: .leading)
                                Slider(value: Binding(
                                    get: { model.options.startTime },
                                    set: { val in
                                        model.options.startTime = min(val, max(0, model.options.endTime - 0.5))
                                        model.refreshPreview()
                                    }
                                ), in: 0...max(0.5, model.source.duration - 0.5))
                                Text(preciseTimeLabel(model.options.startTime)).font(.caption).monospacedDigit().frame(width: 48, alignment: .trailing)
                            }.disabled(model.isExporting || !canTrim)

                            HStack {
                                Text("终点").font(.caption).frame(width: 32, alignment: .leading)
                                Slider(value: Binding(
                                    get: { model.options.endTime },
                                    set: { val in
                                        model.options.endTime = max(val, min(model.source.duration, model.options.startTime + 0.5))
                                        model.refreshPreview()
                                    }
                                ), in: 0.5...endUpper)
                                Text(preciseTimeLabel(model.options.endTime)).font(.caption).monospacedDigit().frame(width: 48, alignment: .trailing)
                            }.disabled(model.isExporting || !canTrim)
                        }
                    }

                    // Visual Style & Aspect Ratio (for video)
                    if model.options.format.isVideo {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("视觉效果").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                ForEach(ShareVisualStyle.allCases) { style in
                                    let active = model.options.visualStyle == style
                                    Button {
                                        model.options.visualStyle = style
                                        model.refreshPreview()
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
                            Text("画面比例").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Picker("画面比例", selection: $model.options.aspectRatio) {
                                ForEach(ShareAspectRatio.allCases) { ratio in
                                    Text(ratio.label).tag(ratio)
                                }
                            }
                            .pickerStyle(.segmented).labelsHidden()
                            .disabled(model.isExporting)
                            .onChange(of: model.options.aspectRatio) { _, _ in model.refreshPreview() }
                        }

                        HStack(spacing: 14) {
                            Toggle("显示同步歌词", isOn: $model.options.showLyrics)
                                .toggleStyle(.checkbox)
                                .disabled(model.source.lyrics.lines.isEmpty || model.isExporting)
                                .onChange(of: model.options.showLyrics) { _, _ in model.refreshPreview() }
                        }.font(.callout)
                    }

                    // Song title & cover artist overlay edit
                    HStack {
                        Text("封面标题").font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                        TextField("歌曲名称", text: $model.options.songTitle)
                            .textFieldStyle(.roundedBorder)
                            .disabled(model.isExporting)
                            .onChange(of: model.options.songTitle) { _, _ in model.refreshPreview() }
                    }
                    HStack {
                        Text("翻唱人").font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                        TextField("选填，留空则不显示", text: $model.coverBy)
                            .textFieldStyle(.roundedBorder)
                            .disabled(model.isExporting)
                            .onChange(of: model.coverBy) { _, _ in model.refreshPreview() }
                    }
                }
                .frame(minWidth: 330)
            }

            Divider()

            // Status / Progress / Actions
            if model.isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: model.progress)
                    HStack {
                        Text(model.statusText).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("取消导出") { model.cancelExport() }
                    }
                }
            } else {
                HStack(spacing: 10) {
                    if let err = model.errorText {
                        Text(err).font(.caption).foregroundStyle(StudioTheme.live).lineLimit(2)
                    } else if !model.statusText.isEmpty {
                        Text(model.statusText).font(.caption).foregroundStyle(StudioTheme.accent).lineLimit(1)
                    } else {
                        Text(model.options.format.isVideo
                             ? "自动分析录制人声驱动对嘴型与舞台光效，支持直接分享。"
                             : "将所选片段快速导出为可分享的音频文件。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let url = model.exportedURL {
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        Button("系统分享…") {
                            model.shareExportedFile(from: nil)
                        }
                    }
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(model.options.format.isVideo ? "导出短视频…" : "导出音频…") {
                        model.startExport()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: model.options.format.isVideo ? 680 : 480)
        .studioSheet()
        .interactiveDismissDisabled(model.isExporting)
    }

    private var previewColumn: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(StudioTheme.canvas)
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(StudioTheme.separator) }
                if let img = model.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(6)
                }
            }
            .frame(width: 240, height: 340)

            HStack(spacing: 6) {
                Text("预览帧").font(.caption2).foregroundStyle(.secondary)
                Slider(value: $model.previewTime, in: 0...max(0.5, model.clipDuration))
                    .onChange(of: model.previewTime) { _, _ in model.refreshPreview() }
                Text(preciseTimeLabel(model.effectiveStart + model.previewTime))
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            }
            .frame(width: 240)
            .disabled(model.isExporting)
        }
    }
}
