import AppKit
import SwiftUI

struct OpenMediaLinkSheet: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var resolverStore: MediaLinkResolverStore
    var onOpenPluginManager: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var rawURL: String = ""
    @State private var titleOverride: String = ""
    @State private var artistOverride: String = ""
    @State private var autoLiveVocalRemoval: Bool = true
    @State private var running: Bool = false
    @State private var statusMessage: String = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    urlSection
                    optionsSection
                    resolverConfigSection

                    if !statusMessage.isEmpty {
                        HStack(spacing: 8) {
                            if running { ProgressView().controlSize(.small) }
                            Text(statusMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let err = errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(StudioTheme.live)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(StudioTheme.live)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.live.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }
            Divider()
            footer
        }
        .frame(width: 600, height: 520)
        .background(StudioTheme.chrome)
        .onAppear {
            if rawURL.isEmpty,
               let clip = NSPasteboard.general.string(forType: .string),
               MediaLinkResolverService.extractFirstHTTPURL(from: clip) != nil {
                rawURL = clip.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(StudioTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("打开媒体链接（无边框原生 MV 舞台）"))
                    .font(.system(size: 15, weight: .bold))
                Text(L("支持直接打开 .mp4 / .mp3 / .flac 等媒体直链，或对接你自配的外部解析插件，完整支持进度条、实时消音与录唱"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("关闭")) { dismiss() }.disabled(running)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private var urlSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("1. 粘贴媒体链接"))
                .font(.system(size: 12.5, weight: .semibold))
            TextField("https://example.com/music/demo.mp4", text: $rawURL)
                .textFieldStyle(.roundedBorder)
                .disabled(running)
            HStack(spacing: 10) {
                TextField(L("自定义歌名（可选，留空自动识别）"), text: $titleOverride)
                    .textFieldStyle(.roundedBorder)
                    .disabled(running)
                TextField(L("歌手（可选）"), text: $artistOverride)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .disabled(running)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L("导入后立即开启 ⚡ 实时消音（音频优先秒开，MV 画面后台无缝挂载）"), isOn: $autoLiveVocalRemoval)
                .disabled(running)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var matchedRouteSummary: (text: String, highlighted: Bool) {
        guard let url = MediaLinkResolverService.extractFirstHTTPURL(from: rawURL) else {
            let n = resolverStore.enabledPlugins.count
            return (n > 0 ? "已启用 \(n) 个解析插件（按域名自动路由）" : "仅直链模式（未启用外部解析插件）", n > 0)
        }
        if MediaLinkResolverService.classifyDirectExtension(url).isDirect {
            return ("⚡ 媒体直链直开（无需插件）", true)
        }
        if let p = resolverStore.matchingPlugin(for: url) {
            return ("🧩 将由插件「\(p.name)」解析", true)
        }
        return ("未命中解析插件（需直链或在插件管理中添加）", false)
    }

    private var resolverConfigSection: some View {
        let route = matchedRouteSummary
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("2. 解析插件路由"))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(route.text)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(route.highlighted ? StudioTheme.accent : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .lineLimit(1)
                Spacer()
                Button(L("导入配置…")) { pickConfigJSON() }
                    .font(.caption)
                    .disabled(running)
                if let onOpenPluginManager {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            onOpenPluginManager()
                        }
                    } label: {
                        Label(L("插件管理"), systemImage: "puzzlepiece.extension")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(running)
                }
            }

            if resolverStore.enabledPlugins.isEmpty {
                Text(L("默认直接下载合法音视频直链（.mp4 / .mov / .mp3 / .m4a / .flac / .wav）；如需按域名路由第三方解析插件，请点击右上角「插件管理」。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HorizontalWheelDragStrip(height: 24) {
                    HStack(spacing: 6) {
                        ForEach(resolverStore.enabledPlugins) { p in
                            Text("\(p.name) · \(p.domainsSummary)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(StudioTheme.canvas.opacity(0.65), in: Capsule())
                        }
                    }
                }
                .frame(height: 24)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private var footer: some View {
        HStack {
            Text(L("音频导入后即刻进入主舞台，原生无边框播放与全功能时间轴"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(L("取消")) { dismiss() }.disabled(running)
            Button {
                startImport()
            } label: {
                HStack(spacing: 6) {
                    if running { ProgressView().controlSize(.small) }
                    Text(running ? "正在解析与导入…" : "导入并开唱")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(running || rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func pickCLIExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "选择本地外部解析插件"
        if panel.runModal() == .OK, let url = panel.url {
            resolverStore.config.cliPath = url.path
        }
    }

    private func pickConfigJSON() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "导入 KTake 外部源 / 解析器配置文件（.json）"
        if panel.runModal() == .OK, let url = panel.url {
            model.prepareConfigImport(from: url)
            dismiss()
        }
    }

    private func startImport() {
        errorMessage = nil
        running = true
        statusMessage = "正在解析链接…"
        let input = rawURL
        let title = titleOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artistOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let autoLive = autoLiveVocalRemoval
        Task {
            do {
                try await model.importFromMediaLink(
                    rawInput: input,
                    titleOverride: title.isEmpty ? nil : title,
                    artistOverride: artist.isEmpty ? nil : artist,
                    autoLiveVocalRemoval: autoLive,
                    onStatus: { msg in
                        Task { @MainActor in statusMessage = msg }
                    }
                )
                running = false
                dismiss()
            } catch {
                running = false
                statusMessage = ""
                errorMessage = error.localizedDescription
            }
        }
    }
}
