import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PluginManagerSheet: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var sourceStore: MediaSourceStore
    let onOpenMediaSources: () -> Void
    var onOpenWebPlugin: ((MediaSourceConfig) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var editingSource: MediaSourceConfig?
    @State private var showingSourceEditor = false
    @State private var importLinkInput = ""
    @State private var showImportLinkField = false
    @State private var isDroppingPlugin = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    importExportBar
                    dropImportBanner
                    installedPluginsSection
                    complianceNotice
                }
                .padding(18)
            }

            if let err = errorMessage {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioTheme.live)
                    Text(err).font(.caption).foregroundStyle(StudioTheme.live).lineLimit(2)
                    Spacer()
                    Button(L("关闭")) { errorMessage = nil }.buttonStyle(.plain).font(.caption)
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
                .background(StudioTheme.live.opacity(0.08))
            } else if let msg = statusMessage {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioTheme.accent)
                    Text(msg).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .frame(width: 720, height: 610)
        .background(StudioTheme.canvas)
        .overlay {
            if isDroppingPlugin {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(StudioTheme.accent, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(StudioTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(StudioTheme.accent)
                            Text(L("松手即可安装通用插件包 (.zip) / 配置包 (.json) 或独立插件文件"))
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isDroppingPlugin) { providers in
            handleDroppedProviders(providers)
        }
        .alert(
            "确认导入外部配置",
            isPresented: Binding(
                get: { model.pendingConfigBundle != nil },
                set: { if !$0 { model.pendingConfigBundle = nil } }
            ),
            presenting: model.pendingConfigBundle
        ) { _ in
            Button(L("取消"), role: .cancel) { model.pendingConfigBundle = nil }
            Button(L("确认导入")) {
                let name = model.pendingConfigBundle?.name ?? "插件"
                model.errorMessage = nil
                model.confirmPendingConfigBundle()
                if let err = model.errorMessage {
                    errorMessage = err
                    statusMessage = nil
                } else {
                    errorMessage = nil
                    statusMessage = "已导入「\(name)」"
                }
            }
        } message: { bundle in
            Text(L("即将导入由你选择的外部配置「\(bundle.name)」：\n\n\(bundle.summaryText)\n\n请确认配置来源可靠。"))
        }
        .sheet(isPresented: $showingSourceEditor) {
            MediaSourceEditorSheet(initial: editingSource) { saved in
                sourceStore.save(saved)
                showingSourceEditor = false
                statusMessage = "已保存插件「\(saved.name)」"
            } onDelete: { id in
                sourceStore.remove(id: id)
                showingSourceEditor = false
                statusMessage = "已移除插件"
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(StudioTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("插件管理中心"))
                    .font(.system(size: 16, weight: .bold))
                Text(L("统一管理所有已安装插件，支持跨平台通用 JS 插件包 (.zip) 与自定义配置"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("完成")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(StudioTheme.chrome)
    }

    private var importExportBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    importBundleFromDisk()
                } label: {
                    Label(L("导入插件"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    showImportLinkField.toggle()
                } label: {
                    Label(L("从链接导入"), systemImage: "link")
                }
                .buttonStyle(.bordered)

                Button {
                    exportBundleToDisk()
                } label: {
                    Label(L("导出配置"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(sourceStore.sources.isEmpty)

                Spacer()

                let activeCount = sourceStore.enabledSources.count
                Text(L("已启用 \(activeCount) 个"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(activeCount > 0 ? StudioTheme.accent : .secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(
                        (activeCount > 0 ? StudioTheme.accent : Color.white).opacity(0.12),
                        in: Capsule()
                    )
            }

                if showImportLinkField {
                HStack(spacing: 8) {
                    TextField(L("粘贴 .ktake-source.json 链接或 ktake://import-config?..."), text: $importLinkInput)
                        .textFieldStyle(.roundedBorder)
                    Button(L("导入")) {
                        let raw = importLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let u = URL(string: raw),
                              let scheme = u.scheme?.lowercased(),
                              ["http", "https", "ktake"].contains(scheme),
                              (scheme == "ktake" || !(u.host ?? "").isEmpty) else {
                            errorMessage = "请输入有效的 http(s):// 或 ktake://import-config 链接。"
                            return
                        }
                        errorMessage = nil
                        showImportLinkField = false
                        importLinkInput = ""
                        model.prepareConfigImport(from: u)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(importLinkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var dropImportBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isDroppingPlugin ? StudioTheme.accent : .secondary)
            Text(L("将插件包（.zip）直接拖入窗口即可一键安装"))
                .font(.system(size: 11.5))
                .foregroundStyle(isDroppingPlugin ? .primary : .secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDroppingPlugin ? StudioTheme.accent.opacity(0.14) : Color.white.opacity(0.03))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            isDroppingPlugin ? StudioTheme.accent : Color.white.opacity(0.12),
                            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                        )
                )
        )
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let rawURL: URL?
                if let data = item as? Data {
                    rawURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    rawURL = u
                } else {
                    rawURL = nil
                }
                guard let fileURL = rawURL else { return }
                Task { @MainActor in
                    if !model.handleDroppedPluginFile(fileURL) {
                        errorMessage = "未识别为插件文件（请拖入 .zip / .ktake-plugin / .ktake-source.json 或可执行插件文件）：\(fileURL.lastPathComponent)"
                    }
                }
            }
        }
        return accepted
    }

    private var installedPluginsSection: some View {
        let totalCount = sourceStore.sources.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L("已安装插件（\(totalCount)）"), systemImage: "square.grid.2x2.fill")
                    .font(.system(size: 13.5, weight: .bold))
                Spacer()
                Button {
                    editingSource = nil
                    showingSourceEditor = true
                } label: {
                    Label(L("手动添加"), systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if totalCount == 0 {
                emptyCard(
                    title: L("尚未安装插件"),
                    subtitle: L("点击上方「导入插件」或直接拖入插件包（.zip）即可安装。")
                )
            } else {
                VStack(spacing: 8) {
                    ForEach(sourceStore.sources) { src in
                        HStack(spacing: 12) {
                            Toggle("", isOn: Binding(
                                get: { src.enabled },
                                set: { _ in sourceStore.toggle(id: src.id) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(src.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(src.enabled ? .primary : .secondary)
                                    Text(src.kind.shortName)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(StudioTheme.lavender)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(StudioTheme.lavender.opacity(0.15), in: Capsule())
                                }
                                Text(src.normalizedDomains.isEmpty ? src.baseURL : "匹配域名：\(src.normalizedDomains.joined(separator: ", "))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if src.kind.isWebPlugin {
                                Button(L("打开")) {
                                    dismiss()
                                    if let onOpenWebPlugin {
                                        onOpenWebPlugin(src)
                                    } else {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                            model.openWebPlugin(src)
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            Button(L("编辑")) {
                                editingSource = src
                                showingSourceEditor = true
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                sourceStore.remove(id: src.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help(L("删除插件"))
                        }
                        .padding(12)
                        .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.separator)
                        }
                    }
                }
            }
        }
    }

    private var complianceNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .foregroundStyle(StudioTheme.accent)
            Text(L("KTake 默认不含第三方曲源，所有插件均由你自行导入与管理。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func emptyCard(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.inset.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(StudioTheme.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
    }

    private func importBundleFromDisk() {
        let url: URL
        if let qaURL = QAEnvironment.dequeueOpenURL() {
            url = qaURL
        } else {
            let panel = NSOpenPanel()
            panel.title = "导入 KTake 插件压缩包 (.zip / .ktake-plugin) 或配置包 (.json)"
            var types: [UTType] = [.zip, .json]
            if let ktakePlugin = UTType(filenameExtension: "ktake-plugin") {
                types.append(ktakePlugin)
            }
            panel.allowedContentTypes = types
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let picked = panel.url else { return }
            url = picked
        }
        _ = model.handleDroppedPluginFile(url)
    }

    private func exportBundleToDisk() {
        do {
            let data = try SourceConfigBundleParser.exportJSON(
                sources: sourceStore.sources,
                resolvers: model.linkResolverStore.plugins
            )
            let dst: URL
            if let qaURL = QAEnvironment.dequeueSaveURL() {
                dst = qaURL
            } else {
                let panel = NSSavePanel()
                panel.title = "导出 KTake 插件配置包"
                panel.nameFieldStringValue = "my-plugins.ktake-source.json"
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let picked = panel.url else { return }
                dst = picked
            }
            try data.write(to: dst, options: .atomic)
            statusMessage = "已导出配置包到 \(dst.lastPathComponent)"
            errorMessage = nil
        } catch {
            errorMessage = "导出失败：\(error.localizedDescription)"
        }
    }
}

private struct ResolverPluginEditorSheet: View {
    let initial: MediaResolverPlugin?
    let onSave: (MediaResolverPlugin) -> Void
    let onDelete: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var kind: MediaResolverKind = .localCLI
    @State private var domainsText: String = ""
    @State private var cliPath: String = ""
    @State private var httpBaseURL: String = ""
    @State private var httpBearerToken: String = ""
    @State private var enabled: Bool = true

    private var canSave: Bool {
        switch kind {
        case .localCLI:
            return !cliPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .http:
            return !httpBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .none:
            return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(initial == nil ? "添加链接解析插件" : "编辑链接解析插件")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Button(L("取消")) { dismiss() }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()

            Form {
                TextField(L("插件名称"), text: $name, prompt: Text(L("例如：自定义视频解析")))
                Picker(L("插件类型"), selection: $kind) {
                    Text(L("本地命令行解析插件（--resolve <url>）")).tag(MediaResolverKind.localCLI)
                    Text(L("HTTP 解析服务（POST /v1/resolve-url）")).tag(MediaResolverKind.http)
                }
                TextField(L("路由域名（逗号分隔，留空为通用兜底）"), text: $domainsText, prompt: Text(L("例如：example.com, *.media.org")))

                if kind == .localCLI {
                    HStack(spacing: 8) {
                        TextField(L("可执行文件路径"), text: $cliPath, prompt: Text("/path/to/resolver"))
                        Button(L("选择…")) {
                            let panel = NSOpenPanel()
                            panel.title = "选择本地命令行解析插件"
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let u = panel.url {
                                cliPath = u.path
                            }
                        }
                    }
                } else {
                    TextField(L("HTTP 服务地址"), text: $httpBaseURL, prompt: Text("http://127.0.0.1:8787"))
                    SecureField(L("Bearer Token（可选）"), text: $httpBearerToken)
                }

                Toggle(L("启用此插件"), isOn: $enabled)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                if let initial {
                    Button(L("删除此插件"), role: .destructive) { onDelete(initial.id) }
                }
                Spacer()
                Button(L("保存")) {
                    let parsedDomains = domainsText
                        .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " || $0 == ";" })
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                        .filter { !$0.isEmpty }
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fallbackName = kind == .localCLI ? "本地 CLI 解析插件" : "HTTP 解析插件"
                    onSave(MediaResolverPlugin(
                        id: initial?.id ?? UUID(),
                        name: trimmedName.isEmpty ? fallbackName : trimmedName,
                        kind: kind,
                        enabled: enabled,
                        domains: parsedDomains,
                        cliPath: cliPath.trimmingCharacters(in: .whitespacesAndNewlines),
                        httpBaseURL: httpBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        httpBearerToken: httpBearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 520, height: 390)
        .onAppear {
            if let initial {
                name = initial.name
                kind = initial.kind == .none ? .localCLI : initial.kind
                domainsText = initial.domains.joined(separator: ", ")
                cliPath = initial.cliPath
                httpBaseURL = initial.httpBaseURL
                httpBearerToken = initial.httpBearerToken
                enabled = initial.enabled
            }
        }
    }
}
