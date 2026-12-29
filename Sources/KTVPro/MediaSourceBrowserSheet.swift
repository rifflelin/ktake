import AppKit
import SwiftUI

struct MediaSourceBrowserSheet: View {
    @ObservedObject var store: MediaSourceStore
    let libraryRoot: URL?
    let initialQuery: String?
    var onOpenWebPlugin: ((MediaSourceConfig, String?) -> Void)? = nil
    let onSongAdded: (LibrarySong) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var browsingSourceID: UUID?
    @State private var query: String = ""
    @State private var currentPath: String = "/"
    @State private var pathHistory: [String] = []
    @State private var items: [MediaSourceItem] = []
    @State private var loading = false
    @State private var importingID: String?
    @State private var statusText: String?
    @State private var errorText: String?
    @State private var editingConfig: MediaSourceConfig?
    @State private var showingEditor = false
    @State private var browseTask: Task<Void, Never>?

    private var availableSources: [MediaSourceConfig] {
        let enabled = store.enabledSources
        return enabled.isEmpty ? store.sources : enabled
    }

    private var selectedSource: MediaSourceConfig? {
        guard let id = browsingSourceID else { return nil }
        return availableSources.first(where: { $0.id == id })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.sources.isEmpty {
                emptySourcesState
            } else if let src = selectedSource {
                sourceToolbar(for: src)
                Divider()
                contentList
            } else {
                pluginLauncherList
            }
            if let errorText {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioTheme.live)
                    Text(errorText).font(.caption).foregroundStyle(StudioTheme.live).lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
                .background(StudioTheme.live.opacity(0.08))
            } else if let statusText {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioTheme.accent)
                    Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .frame(width: 720, height: 520)
        .background(StudioTheme.chrome)
        .onAppear {
            browsingSourceID = nil
        }
        .onDisappear {
            browseTask?.cancel()
            browseTask = nil
        }
        .sheet(isPresented: $showingEditor) {
            MediaSourceEditorSheet(initial: editingConfig) { saved in
                store.save(saved)
                showingEditor = false
                browseTask?.cancel()
                browseTask = nil
                items = []
                errorText = nil
                statusText = nil
                if saved.enabled && !saved.kind.isWebPlugin {
                    browsingSourceID = saved.id
                    currentPath = saved.rootPath
                    pathHistory = []
                    if saved.supportsBrowse { loadBrowse(saved, path: saved.rootPath) }
                }
            } onDelete: { id in
                store.remove(id: id)
                showingEditor = false
                browseTask?.cancel()
                browseTask = nil
                if browsingSourceID == id { browsingSourceID = nil }
                items = []
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if selectedSource != nil {
                Button {
                    browseTask?.cancel()
                    browseTask = nil
                    loading = false
                    browsingSourceID = nil
                    items = []
                    query = ""
                    errorText = nil
                    statusText = nil
                } label: {
                    Label(L("返回列表"), systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
            } else {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(StudioTheme.accent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(selectedSource?.name ?? "插件与外部源")
                    .font(.system(size: 15, weight: .bold))
                Text(selectedSource == nil
                     ? "点击已安装插件直接进入插件界面，或选择你的 WebDAV / Subsonic 私有曲库"
                     : (selectedSource?.kind.shortName ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                editingConfig = nil
                showingEditor = true
            } label: {
                Label(L("添加私有源"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            Button(L("关闭")) { dismiss() }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private var emptySourcesState: some View {
        VStack(spacing: 16) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 40))
                .foregroundStyle(StudioTheme.accent.opacity(0.8))
            Text(L("尚未安装插件或外部曲库"))
                .font(.system(size: 16, weight: .semibold))
            Text(L("拖入 .zip 插件包即可安装插件，也可点击下方连接私有曲库。"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
            Button {
                editingConfig = nil
                showingEditor = true
            } label: {
                Label(L("添加私有曲库源"), systemImage: "plus.circle.fill")
                    .padding(.horizontal, 14).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var pluginLauncherList: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(availableSources) { src in
                    HStack(spacing: 12) {
                        Button {
                            if src.kind.isWebPlugin {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    onOpenWebPlugin?(src, nil)
                                }
                            } else {
                                browsingSourceID = src.id
                                items = []
                                query = ""
                                errorText = nil
                                statusText = nil
                                pathHistory = []
                                currentPath = src.rootPath
                                if src.supportsBrowse { loadBrowse(src, path: src.rootPath) }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: src.kind.isWebPlugin ? "globe" : "externaldrive.connected.to.line.below")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(src.kind.isWebPlugin ? StudioTheme.canvas : StudioTheme.accent)
                                    .frame(width: 38, height: 38)
                                    .background(
                                        src.kind.isWebPlugin
                                            ? AnyShapeStyle(LinearGradient(colors: [StudioTheme.accent, StudioTheme.lavender], startPoint: .topLeading, endPoint: .bottomTrailing))
                                            : AnyShapeStyle(StudioTheme.accent.opacity(0.14)),
                                        in: RoundedRectangle(cornerRadius: 9)
                                    )
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(src.name)
                                        .font(.system(size: 13.5, weight: .bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(src.kind.isWebPlugin ? "点击直接打开插件界面" : "\(src.kind.shortName) · 点击进入浏览")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(L("打开"))
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundStyle(StudioTheme.canvas)
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                    .background(StudioTheme.accent, in: Capsule())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            editingConfig = src
                            showingEditor = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .help(L("配置此源"))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 11))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11).strokeBorder(StudioTheme.separator).allowsHitTesting(false)
                    }
                }
            }
            .padding(18)
        }
    }

    private func sourceToolbar(for src: MediaSourceConfig) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    editingConfig = src
                    showingEditor = true
                } label: {
                    Label(L("配置"), systemImage: "slider.horizontal.3")
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(src.supportsBrowse ? "在当前目录筛选文件名" : "在此源中检索", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit { runSearch(src) }
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9).frame(height: 30)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 7))

                Button(loading ? "加载中…" : (src.supportsBrowse && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "刷新" : "检索")) {
                    if src.supportsBrowse && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        loadBrowse(src, path: currentPath)
                    } else {
                        runSearch(src)
                    }
                }
                .disabled(loading)
            }

            if src.supportsBrowse {
                HStack(spacing: 8) {
                    Button {
                        guard let prev = pathHistory.popLast() else { return }
                        currentPath = prev
                        loadBrowse(src, path: prev)
                    } label: {
                        Label(L("返回上级"), systemImage: "chevron.left")
                            .font(.caption)
                    }
                    .disabled(pathHistory.isEmpty || loading)
                    Text(L("路径：\(currentPath)"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private var contentList: some View {
        Group {
            if loading && items.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(L("正在读取私有曲库…")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "music.note.list").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(selectedSource?.supportsBrowse == true ? "当前目录暂无音视频文件" : "输入关键词并回车开始检索")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    HStack(spacing: 10) {
                        Image(systemName: icon(for: item))
                            .foregroundStyle(item.mediaType == .directory ? StudioTheme.amber : StudioTheme.accent)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(item.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                if !item.format.isEmpty {
                                    Text(item.format.uppercased())
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.white.opacity(0.08), in: Capsule())
                                }
                            }
                        }
                        Spacer()
                        if item.mediaType == .directory {
                            Button(L("打开")) {
                                guard let src = selectedSource, let next = item.remotePath else { return }
                                pathHistory.append(currentPath)
                                currentPath = next
                                loadBrowse(src, path: next)
                            }
                        } else {
                            Button(importingID == item.id ? "导入中…" : "加入曲库") {
                                guard let src = selectedSource else { return }
                                importItem(item, from: src)
                            }
                            .disabled(importingID != nil)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.inset)
            }
        }
    }

    private func icon(for item: MediaSourceItem) -> String {
        switch item.mediaType {
        case .directory: return "folder.fill"
        case .video: return "film"
        case .audio: return "music.note"
        }
    }

    private func loadBrowse(_ config: MediaSourceConfig, path: String) {
        browseTask?.cancel()
        loading = true
        errorText = nil
        browseTask = Task {
            do {
                let list = try await MediaSourceClient.shared.browseWebDAV(config, path: path)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard browsingSourceID == config.id, currentPath == path else { return }
                    items = list
                    loading = false
                    statusText = "已加载 \(list.count) 项"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard browsingSourceID == config.id else { return }
                    loading = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func runSearch(_ config: MediaSourceConfig) {
        browseTask?.cancel()
        loading = true
        errorText = nil
        let q = query
        let pathForWebDAV = config.kind == .webdav ? currentPath : nil
        browseTask = Task {
            do {
                let list = try await MediaSourceClient.shared.search(config, query: q, path: pathForWebDAV)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard browsingSourceID == config.id else { return }
                    items = list
                    loading = false
                    statusText = "共找到 \(list.count) 条结果"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard browsingSourceID == config.id else { return }
                    loading = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func importItem(_ item: MediaSourceItem, from config: MediaSourceConfig) {
        guard let root = libraryRoot else {
            errorText = "本地曲库目录尚未就绪。"
            return
        }
        importingID = item.id
        errorText = nil
        statusText = "正在导入「\(item.title)」…"
        Task {
            do {
                let song = try await MediaSourceClient.shared.downloadAndImport(item, from: config, to: root)
                await MainActor.run {
                    importingID = nil
                    statusText = "已加入曲库：\(song.displayName)"
                    onSongAdded(song)
                }
            } catch {
                await MainActor.run {
                    importingID = nil
                    errorText = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

struct MediaSourceEditorSheet: View {
    let initial: MediaSourceConfig?
    let onSave: (MediaSourceConfig) -> Void
    let onDelete: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var kind: MediaSourceKind = .customHTTP
    @State private var baseURL: String = ""
    @State private var username: String = ""
    @State private var secret: String = ""
    @State private var rootPath: String = "/"
    @State private var enabled: Bool = true
    @State private var testing = false
    @State private var testResult: String?
    @State private var testFailed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(initial == nil ? "添加搜歌 / 外部曲库插件" : "编辑搜歌 / 外部曲库插件")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Button(L("取消")) { dismiss() }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            Form {
                TextField(L("显示名称"), text: $name, prompt: Text(L("例如：本地搜歌插件 / 家用 NAS")))
                Picker(L("协议类型"), selection: $kind) {
                    ForEach(MediaSourceKind.allCases) { k in
                        Text(k.displayName).tag(k)
                    }
                }
                if kind.isLocalPath {
                    HStack(spacing: 8) {
                        TextField(kind == .jsWeb ? "插件入口 HTML 路径" : "可执行文件路径", text: $baseURL, prompt: Text(kind.placeholderURL))
                        Button(L("选择…")) {
                            let panel = NSOpenPanel()
                            panel.title = kind == .jsWeb ? "选择通用 JS 插件入口 HTML" : (kind == .localWeb ? "选择本地 Web 界面插件" : "选择本地命令行搜歌插件")
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let u = panel.url {
                                baseURL = u.path
                            }
                        }
                    }
                    Text(kind == .jsWeb
                         ? L("网页插件（支持导入 .zip 安装）")
                         : (kind == .localWeb
                            ? L("本地网页插件")
                            : L("本地命令行插件")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField(L("服务地址"), text: $baseURL, prompt: Text(kind.placeholderURL))
                }
                if kind == .webdav || kind == .subsonic {
                    TextField(L("用户名"), text: $username)
                }
                SecureField(kind.secretLabel, text: $secret)
                if kind == .webdav {
                    TextField(L("起始路径"), text: $rootPath, prompt: Text("/"))
                }
                Toggle(L("启用此插件"), isOn: $enabled)
                if let testResult {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(testFailed ? StudioTheme.live : StudioTheme.accent)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let initial {
                    Button(L("删除此插件"), role: .destructive) { onDelete(initial.id) }
                }
                Spacer()
                Button(testing ? "测试中…" : "测试连通") { runTest() }
                    .disabled(testing || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(L("保存")) {
                    onSave(buildConfig())
                }
                .buttonStyle(.borderedProminent)
                .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 500, height: 420)
        .onAppear {
            if let initial {
                name = initial.name
                kind = initial.kind
                baseURL = initial.baseURL
                username = initial.username
                secret = initial.secret
                rootPath = initial.rootPath
                enabled = initial.enabled
            }
        }
    }

    private func buildConfig() -> MediaSourceConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return MediaSourceConfig(
            id: initial?.id ?? UUID(),
            name: trimmedName.isEmpty ? kind.shortName : trimmedName,
            kind: kind,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            secret: secret,
            rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : rootPath,
            enabled: enabled,
            domains: initial?.domains ?? []
        )
    }

    private func runTest() {
        testing = true
        testResult = nil
        testFailed = false
        let cfg = buildConfig()
        Task {
            do {
                let msg = try await MediaSourceClient.shared.testConnection(cfg)
                await MainActor.run {
                    testing = false
                    testResult = msg
                    testFailed = false
                }
            } catch {
                await MainActor.run {
                    testing = false
                    testResult = error.localizedDescription
                    testFailed = true
                }
            }
        }
    }
}
