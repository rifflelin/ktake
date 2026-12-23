import AppKit
import SwiftUI

struct AddSongHubSheet: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var watchStore: WatchFolderStore
    let onImportLocalFiles: () -> Void
    let onOpenBaiduNetdisk: () -> Void
    let onOpenMediaSources: () -> Void
    let onOpenSystemCapture: () -> Void
    let onOpenPluginManager: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var presetDragGuard = HorizontalStripDragGuard()
    @State private var pendingUnbindFolder: WatchedFolder? = nil

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    quickActionsGrid
                    webPluginsSection
                    pluginManagerBanner
                    watchFoldersSection
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 640, height: 590)
        .background(StudioTheme.canvas)
        .confirmationDialog(
            L("取消监控文件夹？"),
            isPresented: Binding(
                get: { pendingUnbindFolder != nil },
                set: { if !$0 { pendingUnbindFolder = nil } }
            ),
            presenting: pendingUnbindFolder
        ) { folder in
            Button(L("解绑并移出曲库条目（不删原文件）"), role: .destructive) {
                model.unbindWatchFolder(folder, removeSongs: true)
                pendingUnbindFolder = nil
            }
            Button(L("仅取消监控（保留已入库曲目）")) {
                model.unbindWatchFolder(folder, removeSongs: false)
                pendingUnbindFolder = nil
            }
            Button(L("取消"), role: .cancel) {
                pendingUnbindFolder = nil
            }
        } message: { folder in
            let count = model.watchFolderSongCount(folderID: folder.id)
            Text(L("「\(folder.name)」当前在曲库中关联了 \(count) 首曲目。无论选择哪一项，绝不会删除你硬盘上的原始文件。"))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(StudioTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("添加歌曲到曲库"))
                    .font(.system(size: 16, weight: .bold))
                Text(L("支持本地音视频自动发现、网盘/NAS、第三方插件与实时捕获开唱"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(StudioTheme.chrome)
    }

    private var quickActionsGrid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            hubCard(
                icon: "folder.badge.plus",
                accent: StudioTheme.accent,
                title: L("选择本地音频 / 视频"),
                subtitle: L("支持多选常见音视频文件，自动匹配同名歌词"),
                badge: nil
            ) {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    onImportLocalFiles()
                }
            }

            hubCard(
                icon: "cloud.fill",
                accent: Color(red: 0.25, green: 0.62, blue: 1.0),
                title: L("百度网盘"),
                subtitle: L("扫码或账号登录，绑定网盘文件夹，点唱时自动下载"),
                badge: baiduBadgeText
            ) {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    onOpenBaiduNetdisk()
                }
            }

            hubCard(
                icon: "puzzlepiece.extension.fill",
                accent: StudioTheme.lavender,
                title: L("插件与外部源"),
                subtitle: L("打开已安装插件，或连接私有曲库"),
                badge: model.mediaSourceStore.enabledSources.isEmpty ? nil : "\(model.mediaSourceStore.enabledSources.count) 个启用"
            ) {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    onOpenMediaSources()
                }
            }

            hubCard(
                icon: "dot.radiowaves.left.and.right",
                accent: StudioTheme.rose,
                title: L("屏幕实时捕获"),
                subtitle: L("实时捕获电脑上的音乐或视频画面，边播边消人声开唱"),
                badge: model.isLiveCapturingStage ? "捕获中" : nil
            ) {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    onOpenSystemCapture()
                }
            }
        }
    }

    private var baiduBadgeText: String {
        let store = model.baiduNetdiskStore
        if !store.isSignedIn { return "扫码登录" }
        if store.boundFolders.isEmpty { return "已登录" }
        return "\(store.boundFolders.count) 个目录"
    }

    private var baiduNetdiskBanner: some View {
        let baiduBlue = Color(red: 0.25, green: 0.62, blue: 1.0)
        let store = model.baiduNetdiskStore
        let badgeText: String = {
            if !store.isSignedIn { return L("登录网盘") }
            if store.boundFolders.isEmpty { return L("已登录 · 选目录") }
            return "\(store.boundFolders.count) 个云端目录"
        }()
        return Button {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                onOpenBaiduNetdisk()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 32, height: 32)
                    .background(baiduBlue, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(L("百度网盘"))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.primary)
                        if let acc = store.account {
                            Text(acc.displayName)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(baiduBlue)
                        }
                    }
                    Text(L("扫码或账号登录，绑定网盘歌单，点唱时自动下载"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(badgeText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(baiduBlue)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(baiduBlue.opacity(0.14), in: Capsule())
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(baiduBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11).strokeBorder(baiduBlue.opacity(0.32))
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var webPluginsSection: some View {
        let enabled = model.mediaSourceStore.enabledSources
        let webPlugins = enabled.filter { $0.kind.isWebPlugin }
        if webPlugins.count > 1 || (webPlugins.count == 1 && enabled.count > 1) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(webPlugins) { plugin in
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            model.openWebPlugin(plugin)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "globe")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(StudioTheme.canvas)
                                .frame(width: 32, height: 32)
                                .background(
                                    LinearGradient(colors: [StudioTheme.accent, StudioTheme.lavender], startPoint: .topLeading, endPoint: .bottomTrailing),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("打开插件界面 · \(plugin.name)"))
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.primary)
                                Text(L("直接打开该插件自带的完整 Web 界面，试听并一键加入 KTake 曲库"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(L("打开界面"))
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(StudioTheme.canvas)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(StudioTheme.accent, in: Capsule())
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(StudioTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
                        .overlay {
                            RoundedRectangle(cornerRadius: 11).strokeBorder(StudioTheme.accent.opacity(0.35))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var pluginManagerBanner: some View {
        let totalActive = model.mediaSourceStore.enabledSources.count
        return Button {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                onOpenPluginManager()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(StudioTheme.accent)
                    .frame(width: 32, height: 32)
                    .background(StudioTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("插件管理中心"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.primary)
                    Text(L("导入通用 JS 插件包 (.zip) 或管理自定义插件，支持拖入一键安装"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(totalActive > 0 ? "\(totalActive) 个已启用" : "去配置")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(totalActive > 0 ? StudioTheme.accent : .secondary)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background((totalActive > 0 ? StudioTheme.accent : Color.white).opacity(0.12), in: Capsule())
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11).strokeBorder(StudioTheme.separator)
            }
        }
        .buttonStyle(.plain)
    }

    private func hubCard(
        icon: String,
        accent: Color,
        title: String,
        subtitle: String,
        badge: String?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 30, height: 30)
                        .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                    Spacer()
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14), in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(StudioTheme.separator)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
    }

    private var watchFoldersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("自动监控本地文件夹（放歌即自动入库）"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(L("绑定本机音乐目录、网盘同步盘或 NAS 挂载盘，新增音视频自动入库并匹配歌词"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    pickWatchFolder()
                } label: {
                    Label(L("添加文件夹"), systemImage: "folder.badge.plus")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .controlSize(.small)
                .disabled(watchStore.isScanning)
            }

            quickPresetRow

            if watchStore.folders.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                    Text(L("暂未绑定自动监控文件夹。点击上方「添加文件夹」或一键开启常用目录，放进去的标准音视频将自动出现在曲库中。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
            } else {
                VStack(spacing: 8) {
                    ForEach(watchStore.folders) { folder in
                        watchedFolderRow(folder)
                    }
                }
            }

            if watchStore.totalSkippedEncryptedCount > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(StudioTheme.amber)
                            .padding(.top, 1)
                        Text(L("已自动跳过 \(watchStore.totalSkippedEncryptedCount) 个平台加密格式文件（如 .mflac / .mgg / .ncm 等）。受保护曲目可在原软件中播放，并点击上方「舞台实时捕获开唱」实时消音录歌。"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if !watchStore.lastSkippedEncryptedNames.isEmpty {
                        Text("示例：" + watchStore.lastSkippedEncryptedNames.prefix(4).joined(separator: "、")
                             + (watchStore.lastSkippedEncryptedNames.count > 4 ? " 等" : ""))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.amber.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(StudioTheme.amber.opacity(0.26))
                        .allowsHitTesting(false)
                }
            }

            if let summary = watchStore.lastSummary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(StudioTheme.library, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(StudioTheme.separator)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var quickPresetRow: some View {
        let boundPaths = Set(watchStore.folders.map(\.path))
        let presets = AudioMetadataReader.discoverCommonMusicFolders().filter { !boundPaths.contains($0.path) }

        if !presets.isEmpty {
            HorizontalWheelDragStrip(height: 28, dragGuard: presetDragGuard) {
                HStack(spacing: 6) {
                    Text(L("快捷绑定："))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    ForEach(presets) { preset in
                        Button {
                            guard !presetDragGuard.wasRecentlyDragged else { return }
                            model.addWatchedFolder(preset.url)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text(preset.label)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(StudioTheme.inset, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(StudioTheme.separator).allowsHitTesting(false)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(watchStore.isScanning)
                    }
                }
            }
            .frame(height: 28)
        }
    }

    private func watchedFolderRow(_ folder: WatchedFolder) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { folder.enabled },
                set: { _ in
                    watchStore.toggleEnabled(id: folder.id)
                    if watchStore.folders.first(where: { $0.id == folder.id })?.enabled == true {
                        model.triggerWatchFolderScan(onlyFolderID: folder.id, silent: false)
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(folder.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    if folder.importedCount > 0 {
                        Text(L("已入库 \(folder.importedCount)"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(StudioTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(StudioTheme.accent.opacity(0.14), in: Capsule())
                    }
                    if folder.skippedEncryptedCount > 0 {
                        Text(L("跳过加密 \(folder.skippedEncryptedCount)"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(StudioTheme.amber)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(StudioTheme.amber.opacity(0.14), in: Capsule())
                    }
                }
                Text(folder.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            Toggle(L("直接引用"), isOn: Binding(
                get: { folder.zeroCopyLink },
                set: { _ in watchStore.toggleZeroCopy(id: folder.id) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .help(L("开启后直接读取原目录文件，不额外占用空间；关闭则会复制一份到曲库"))
            .disabled(watchStore.isScanning)

            Toggle(L("含子目录"), isOn: Binding(
                get: { folder.includeSubfolders },
                set: { _ in
                    watchStore.toggleSubfolders(id: folder.id)
                    model.triggerWatchFolderScan(onlyFolderID: folder.id, silent: false)
                }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .disabled(watchStore.isScanning)

            Button {
                model.triggerWatchFolderScan(onlyFolderID: folder.id, silent: false, forceRescan: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help(L("立即重新扫描该目录"))
            .disabled(watchStore.isScanning)

            Button(role: .destructive) {
                pendingUnbindFolder = folder
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(L("取消监控此文件夹（绝不会删除硬盘原文件）"))
            .disabled(watchStore.isScanning)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 9))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if watchStore.isScanning {
                ProgressView().controlSize(.small)
                if let p = watchStore.scanProgress {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("正在扫描「\(p.folderName)」 \(p.current)/\(p.total) · \(p.currentFileName)"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        ProgressView(value: Double(p.current), total: Double(max(1, p.total)))
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 260)
                    }
                } else {
                    Text(L("正在扫描监控文件夹并自动入库…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Button(L("取消")) {
                    watchStore.cancelScan()
                }
                .controlSize(.small)
            } else {
                Text(L("支持递归监控任意层子目录 · 自动读取内嵌歌词与元数据 · 同名音视频自动配对 MV"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !watchStore.folders.isEmpty {
                Button {
                    model.triggerWatchFolderScan(silent: false)
                } label: {
                    Label(L("立即扫描全部"), systemImage: "arrow.triangle.2.circlepath")
                }
                .controlSize(.small)
                .disabled(watchStore.isScanning)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(StudioTheme.chrome)
    }

    private func pickWatchFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "绑定监控"
        panel.message = "选择一个本地文件夹，放入其中的标准音视频将自动入库"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.addWatchedFolder(url)
    }
}
