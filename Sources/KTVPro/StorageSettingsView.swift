import AppKit
import SwiftUI

struct StorageSettingsView: View {
    @ObservedObject var model: SessionModel
    var onClose: (() -> Void)? = nil
    @State private var migration = StorageLocations.pendingDataMigration
    @State private var savingDownloadDirectory = false
    @State private var error: String?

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
                    Text("设置")
                        .font(.system(size: 16, weight: .bold))
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty {
                        Text("v\(version)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.white.opacity(0.07), in: Capsule())
                    }
                    Spacer()
                    Button("完成") { onClose() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
                Divider()
            }

            Form {
                Section("舞台歌词字号") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("歌词缩放比例")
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
                                .accessibilityLabel("舞台歌词字号")
                            Text("A").font(.system(size: 17, weight: .bold)).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            ForEach(lyricPresets, id: \.scale) { preset in
                                let active = abs(model.lyricFontScale - preset.scale) < 0.025
                                Button(preset.label) {
                                    model.lyricFontScale = preset.scale
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? StudioTheme.canvas : .primary)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(
                                    active ? StudioTheme.accent : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                            }
                            Spacer()
                        }
                        VStack(spacing: 4) {
                            Text("风吹过霓虹灯下的舞台")
                                .font(.system(size: 20 * CGFloat(model.lyricFontScale), weight: .semibold, design: .rounded))
                                .foregroundStyle(StudioTheme.lyricGlow)
                                .lineLimit(1)
                            Text("下一句歌词将按当前字号同步显示")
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
                        Text("即时生效于主舞台和专注舞台模式，不占用舞台操作区空间。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("KTake 数据") {
                    location(StorageLocations.dataRoot.path)
                    Text("存放曲库、伴奏、歌词和录音。换目录时，下次启动会复制现有数据。")
                        .foregroundStyle(.secondary)
                    if let migration {
                        Text("下次启动将迁移到 \(migration.destination.path)")
                        Button("取消迁移") {
                            StorageLocations.cancelDataMigration()
                            self.migration = nil
                        }
                    }
                    Button("选择文件夹…") {
                        chooseDirectory(title: "选择用于存放 KTake 数据的文件夹", initial: StorageLocations.dataRoot) { folder in
                            try StorageLocations.scheduleDataMigration(to: folder)
                            migration = StorageLocations.pendingDataMigration
                        }
                    }
                }

                if let importer = model.musicDLImporter {
                    Section("music-dl 下载") {
                        let current = model.musicDLDownloadDirectory ?? importer.downloadLocation.defaultDirectory
                        location(current.path)
                        Text("此设置用于 music-dl 的主动下载。已下载的文件保留在原位置。")
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("选择文件夹…") {
                                chooseDirectory(title: "选择 music-dl 下载文件夹", initial: current) { saveDownloadDirectory($0) }
                            }
                            Button("恢复默认") { saveDownloadDirectory(nil) }
                                .disabled(model.musicDLDownloadDirectory == nil)
                        }
                        .disabled(savingDownloadDirectory)
                    }
                }

                Section("伴奏分离模型（全内置离线）") {
                    Text("已内置全部 3 套原生 Apple CoreML 模型，无需额外下载或配置目录：")
                        .font(.callout)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("• 高品质带和声（Mel-Band RoFormer Karaoke，留和声推荐）")
                        Text("• 高品质不带和声（BS-RoFormer Inst Resurrection，纯器乐旗舰）")
                        Text("• 极速提取（Mini-BS-RoFormer V2.5，十几秒纯伴奏）")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("MVSEP 云端伴奏分离（第三方 · 有每日限额）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("MVSEP API Token")
                                .font(.callout)
                            Spacer()
                            Link("获取 Token ↗", destination: MvsepCloudExtractor.tokenPageURL)
                                .font(.caption)
                            Text("·").foregroundStyle(.tertiary)
                            Link("额度与套餐 ↗", destination: MvsepCloudExtractor.tariffsPageURL)
                                .font(.caption)
                        }
                        Text(MvsepCloudExtractor.quotaNotice)
                            .font(.caption)
                            .foregroundStyle(StudioTheme.amber)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        HStack(spacing: 8) {
                            TextField("粘贴你的 MVSEP API Token（自动保存）", text: $model.mvsepApiToken)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                            Button(model.mvsepCheckingAccount ? "查询中…" : "查询点数 / 校验") {
                                model.checkMvsepAccountStatus()
                            }
                            .disabled(model.mvsepCheckingAccount || model.mvsepApiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        HStack {
                            Text("今日已通过本机使用 MVSEP：\(model.mvsepTodayCount) 次")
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
            }
            .formStyle(.grouped)
        }
        .frame(width: 600, height: onClose == nil ? nil : 580)
        .padding(.vertical, onClose == nil ? 8 : 0)
        .alert("无法更改存放位置", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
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

    private func saveDownloadDirectory(_ folder: URL?) {
        savingDownloadDirectory = true
        Task {
            defer { savingDownloadDirectory = false }
            do { try await model.setMusicDLDownloadDirectory(folder) }
            catch { self.error = error.localizedDescription }
        }
    }
}
