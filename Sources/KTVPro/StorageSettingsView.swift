import AppKit
import SwiftUI

struct StorageSettingsView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject private var i18n = AppLocalization.shared
    @ObservedObject private var themeStore = AppThemeStore.shared
    @ObservedObject private var updateChecker = AppUpdateChecker.shared
    var onClose: (() -> Void)? = nil
    @State private var migration = StorageLocations.pendingDataMigration
    @State private var error: String?
    @State private var showMediaSourceBrowser = false
    @State private var showPluginManager = false
    @State private var storageBreakdown: SessionModel.StorageBreakdown? = nil
    @State private var loadingStorage = false

    private let lyricPresets: [(label: String, scale: Double)] = [
        ("小 85%", 0.85),
        ("标准 100%", 1.00),
        ("大 120%", 1.20),
        ("特大 140%", 1.40)
    ]

    var body: some View {
        VStack(spacing: 0) {
            if let onClose {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(StudioTheme.accent)
                    Text(L("设置"))
                        .font(.system(size: 16, weight: .bold))
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty {
                        Text("v\(version)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(StudioTheme.inset, in: Capsule())
                    }
                    Spacer()
                    Button(L("完成")) { onClose() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
                Divider()
            }

            Form {
                Section(L("语言")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text(L("界面语言"))
                                .font(.callout)
                            Spacer()
                            Picker(L("界面语言"), selection: $i18n.language) {
                                ForEach(AppLanguage.allCases) { lang in
                                    Text(lang.nativeLabel).tag(lang)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 260)
                        }
                        Text(L("切换后立即生效，无需重启应用。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section(L("界面风格")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text(L("主题外观"))
                                .font(.callout)
                            Spacer()
                            Picker(L("界面风格"), selection: $themeStore.theme) {
                                ForEach(AppTheme.allCases) { theme in
                                    Text(L(theme.labelKey)).tag(theme)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 260)
                        }
                        Text(L("支持经典、暗黑与洁白三套视觉主题，切换后立即生效。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section(L("舞台歌词字号")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L("歌词缩放比例"))
                                .font(.callout)
                            Spacer()
                            Text("\(Int((model.lyricFontScale * 100).rounded()))%")
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(StudioTheme.accent)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(StudioTheme.accent.opacity(0.14), in: Capsule())
                        }
                        HStack(spacing: 10) {
                            Text("A").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            Slider(value: $model.lyricFontScale, in: 0.75...1.50, step: 0.05)
                                .accessibilityLabel(L("舞台歌词字号"))
                            Text("A").font(.system(size: 17, weight: .bold)).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            ForEach(lyricPresets, id: \.scale) { preset in
                                let active = abs(model.lyricFontScale - preset.scale) < 0.025
                                Button(L(preset.label)) {
                                    model.lyricFontScale = preset.scale
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? StudioTheme.primaryButtonInk : .primary)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(
                                    active ? StudioTheme.accent : StudioTheme.inset,
                                    in: Capsule()
                                )
                            }
                            Spacer()
                        }
                        VStack(spacing: 4) {
                            Text(L("风吹过霓虹灯下的舞台"))
                                .font(.system(size: 20 * CGFloat(model.lyricFontScale), weight: .semibold, design: .rounded))
                                .foregroundStyle(StudioTheme.lyricGlow)
                                .lineLimit(1)
                            Text(L("下一句歌词将按当前字号同步显示"))
                                .font(.system(size: 14 * CGFloat(model.lyricFontScale), weight: .regular, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12).padding(.horizontal, 12)
                        .background(StudioTheme.canvas.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.separator)
                        }
                        Text(L("即时生效于主舞台和专注舞台模式，不占用舞台操作区空间。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Divider().padding(.vertical, 2)
                        Toggle(L("自动显示歌词注音"), isOn: $model.showJapaneseRomaji)
                            .toggleStyle(.switch)
                            .font(.callout)
                        HStack(spacing: 12) {
                            Text(L("中文歌词繁简"))
                                .font(.callout)
                            Spacer()
                            Picker(L("中文歌词繁简"), selection: $model.lyricScriptMode) {
                                ForEach(LyricScriptMode.allCases) { mode in
                                    Text(L(mode.settingsLabel)).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 196)
                        }
                    }
                }

                Section(L("KTake 数据")) {
                    location(StorageLocations.dataRoot.path)
                    Text(L("存放曲库、伴奏、歌词和录音。换目录时，下次启动会复制现有数据。"))
                        .foregroundStyle(.secondary)
                    if let migration {
                        Text(L("下次启动将迁移到 ") + migration.destination.path)
                        Button(L("取消迁移")) {
                            StorageLocations.cancelDataMigration()
                            self.migration = nil
                        }
                    }
                    Button(L("选择文件夹…")) {
                        chooseDirectory(title: L("选择文件夹…"), initial: StorageLocations.dataRoot) { folder in
                            try StorageLocations.scheduleDataMigration(to: folder)
                            migration = StorageLocations.pendingDataMigration
                        }
                    }
                }

                Section(L("存储空间与缓存管理")) {
                    if let s = storageBreakdown {
                        VStack(alignment: .leading, spacing: 6) {
                            storageRow("本地曲库与封面", bytes: s.localSongsBytes)
                            storageRow("AI 伴奏分离轨", bytes: s.extractedStemsBytes)
                            storageRow("百度网盘本地缓存", bytes: s.baiduCacheBytes)
                            storageRow("我的录音作品", bytes: s.takesBytes)
                            storageRow("自动混音与音高引导缓存", bytes: s.autoMixAndGuidesBytes)
                            Divider()
                            storageRow("合计占用", bytes: s.totalBytes, bold: true)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("正在统计存储占用…")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 8) {
                        Button(L("释放百度网盘缓存")) {
                            model.evictBaiduLocalCache()
                            refreshStorageBreakdown()
                        }
                        .disabled(model.busy || model.loadingMedia || (storageBreakdown?.baiduCacheBytes ?? 0) == 0)
                        Button(L("清理自动混音与引导缓存")) {
                            model.clearAutoMixAndGuideCaches()
                            refreshStorageBreakdown()
                        }
                        .disabled(model.busy || (storageBreakdown?.autoMixAndGuidesBytes ?? 0) == 0)
                        Spacer()
                        Button(L("刷新")) { refreshStorageBreakdown() }
                            .disabled(loadingStorage)
                    }
                }

                Section(L("插件管理")) {
                    let srcCount = model.mediaSourceStore.enabledSources.count
                    Text(L(srcCount == 0
                         ? "暂未安装扩展插件，可导入插件包或连接私有曲库。"
                         : "当前已启用 \(srcCount) 个插件。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button(L("插件管理")) {
                            showPluginManager = true
                        }
                        .buttonStyle(.borderedProminent)
                        Button(L("在线曲库来源")) {
                            showMediaSourceBrowser = true
                        }
                    }
                }

                Section(L("云端伴奏提取（MVSEP · 可选）")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L("MVSEP 密钥"))
                                .font(.callout)
                            Spacer()
                            Link(L("获取密钥 ↗"), destination: MvsepCloudExtractor.tokenPageURL(for: model.mvsepRegion))
                                .font(.caption)
                            Text("·").foregroundStyle(.tertiary)
                            Link(L("额度说明 ↗"), destination: MvsepCloudExtractor.tariffsPageURL(for: model.mvsepRegion))
                                .font(.caption)
                        }
                        HStack(spacing: 12) {
                            Text(L("服务节点"))
                                .font(.callout)
                            Spacer()
                            Picker(L("服务节点"), selection: $model.mvsepRegion) {
                                ForEach(MvsepServerRegion.allCases) { region in
                                    Text(L(region.labelKey)).tag(region)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 260)
                        }
                        Text(L(MvsepCloudExtractor.quotaNotice))
                            .font(.caption)
                            .foregroundStyle(StudioTheme.amber)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        HStack(spacing: 8) {
                            TextField(L("粘贴 MVSEP 密钥（自动保存）"), text: $model.mvsepApiToken)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                            Button(L(model.mvsepCheckingAccount ? "查询中…" : "验证密钥")) {
                                model.checkMvsepAccountStatus()
                            }
                            .disabled(model.mvsepCheckingAccount || model.mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        HStack {
                            Text(L("今日已使用云端提取：") + "\(model.mvsepTodayCount)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        if let accStatus = model.mvsepAccountStatus, !accStatus.isEmpty {
                            Text(accStatus)
                                .font(.caption)
                                .foregroundStyle(StudioTheme.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(StudioTheme.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                Section(L("关于 KTake · 作者与版权")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(KTakeBrand.appName)
                                .font(.callout.bold())
                            Spacer()
                            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty {
                                Text("v\(version)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(StudioTheme.accent)
                            }
                        }
                        Text(L(KTakeBrand.authorLine))
                            .font(.callout)
                            .foregroundStyle(.primary)
                        Text(L(KTakeBrand.copyrightNotice))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(L("保留所有权利 · 仅限个人非商业学习与使用，未经作者书面授权严禁商用及任何形式的二次分发。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(L(KTakeBrand.officialChannelNotice))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                if let u = URL(string: KTakeBrand.githubURLString) {
                                    NSWorkspace.shared.open(u)
                                }
                            } label: {
                                Label(L("GitHub 主页 ↗"), systemImage: "chevron.left.forwardslash.chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(StudioTheme.accent)

                            Button {
                                if let u = URL(string: KTakeBrand.bilibiliURLString) {
                                    NSWorkspace.shared.open(u)
                                }
                            } label: {
                                Label(L("Bilibili · 木木花梨 ↗"), systemImage: "play.tv")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(Color(red: 1.0, green: 0.45, blue: 0.65))

                            Button {
                                updateChecker.checkManually()
                            } label: {
                                Label(updateChecker.state == .checking ? L("检查中…") : L("检查更新"), systemImage: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .disabled(updateChecker.state == .checking)
                            Spacer()
                        }
                        switch updateChecker.state {
                        case .idle:
                            EmptyView()
                        case .checking:
                            Text(L("正在检查最新版本…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case .upToDate(let cur):
                            Text("\(L("当前已是最新版本")) (v\(cur))")
                                .font(.caption)
                                .foregroundStyle(.green)
                        case .available(let upd):
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text("\(L("发现新版本")) v\(upd.version)")
                                        .font(.caption.bold())
                                        .foregroundStyle(StudioTheme.accent)
                                    if let asset = upd.asset {
                                        switch updateChecker.downloadState {
                                        case .downloading(let prog, _, _):
                                            Text("\(L("下载中")) \(Int(prog * 100))%")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            Button(L("取消")) {
                                                updateChecker.cancelDownload()
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        case .verifying:
                                            Text(L("校验完整性…"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        case .completed(let fileURL):
                                            Button(L("打开安装包")) {
                                                NSWorkspace.shared.open(fileURL)
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                            .tint(.green)
                                        default:
                                            let sz = AppUpdateChecker.formatByteSize(asset.size)
                                            Button(sz.isEmpty ? L("立即下载更新") : "\(L("立即下载更新")) (\(sz))") {
                                                updateChecker.downloadAndOpenUpdate(upd)
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                            .tint(StudioTheme.accent)
                                        }
                                        Button(L("查看发布页 ↗")) {
                                            updateChecker.openDownloadPage(upd)
                                        }
                                        .buttonStyle(.link)
                                        .font(.caption)
                                    } else {
                                        Button(L("前往下载 ↗")) {
                                            updateChecker.openDownloadPage(upd)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .tint(StudioTheme.accent)
                                    }
                                }
                                if case .failed(let dlErr) = updateChecker.downloadState {
                                    Text(dlErr)
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        case .failed(let msg):
                            HStack(spacing: 8) {
                                Text(msg)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Button(L("前往 GitHub 查看 ↗")) {
                                    updateChecker.openDownloadPage(nil)
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 600, height: onClose == nil ? nil : 620)
        .padding(.vertical, onClose == nil ? 8 : 0)
        .onAppear { refreshStorageBreakdown() }
        .alert(L("无法更改存放位置"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(L("好"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .sheet(isPresented: $showMediaSourceBrowser) {
            MediaSourceBrowserSheet(
                store: model.mediaSourceStore,
                libraryRoot: SongLibrary.userRoot,
                initialQuery: nil,
                onOpenWebPlugin: { [weak model] cfg, query in
                    showMediaSourceBrowser = false
                    onClose?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        model?.openWebPlugin(cfg, initialQuery: query)
                    }
                },
                onSongAdded: { [weak model] song in
                    model?.mediaSourceSongAdded(song)
                }
            )
            .studioSheet()
        }
        .sheet(isPresented: $showPluginManager) {
            PluginManagerSheet(
                model: model,
                sourceStore: model.mediaSourceStore,
                onOpenMediaSources: { showMediaSourceBrowser = true },
                onOpenWebPlugin: { [weak model] cfg in
                    showPluginManager = false
                    onClose?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        model?.openWebPlugin(cfg)
                    }
                }
            )
            .studioSheet()
        }
    }

    private func refreshStorageBreakdown() {
        loadingStorage = true
        Task {
            let res = await model.computeStorageBreakdown()
            storageBreakdown = res
            loadingStorage = false
        }
    }

    private func storageRow(_ label: String, bytes: Int64, bold: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(bold ? .callout.bold() : .callout)
                .foregroundStyle(bold ? .primary : .secondary)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .font(.system(size: 12, weight: bold ? .bold : .medium, design: .monospaced))
                .foregroundStyle(bold ? StudioTheme.accent : .primary)
        }
    }

    private func location(_ path: String) -> some View {
        Text(path)
            .textSelection(.enabled)
            .lineLimit(2)
            .help(path)
    }

    private func chooseDirectory(title: String, initial: URL?, use: (URL) throws -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = initial
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do { try use(folder) }
        catch { self.error = error.localizedDescription }
    }
}
