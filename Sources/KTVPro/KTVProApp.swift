import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: SessionModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        DispatchQueue.main.async {
            model.prepareToQuit { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

@main
struct KTakeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var i18n = AppLocalization.shared
    @StateObject private var themeStore = AppThemeStore.shared
    @State private var model: SessionModel?
    @State private var storageError: String?
    @State private var pendingDeepLinkURLs: [URL] = []

    var body: some Scene {
        Window("KTake", id: "studio") {
            Group {
                if let model {
                    ContentView(model: model)
                } else if let storageError {
                    ContentUnavailableView {
                        Label(L("数据目录暂不可用"), systemImage: "externaldrive")
                    } description: {
                        Text(storageError)
                    } actions: {
                        Button(L("重新检查")) { Task { await loadSession() } }
                    }
                } else {
                    ProgressView(L(StorageLocations.pendingDataMigration == nil ? "正在打开 KTake…" : "正在复制曲库和录音…"))
                }
            }
            .environment(\.locale, i18n.locale)
            .preferredColorScheme(themeStore.colorScheme)
            .onAppear { themeStore.applySystemAppearance() }
            .task { await loadSession() }
            .onOpenURL { url in
                if let model {
                    model.handleIncomingDeepLink(url)
                } else {
                    pendingDeepLinkURLs.append(url)
                }
            }
        }
        .defaultSize(width: 1240, height: 840)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(L("关于 KTake")) {
                    let credits = NSMutableAttributedString()
                    let baseAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 11.5),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    credits.append(NSAttributedString(string: "\(KTakeBrand.authorLine)\n", attributes: [
                        .font: NSFont.boldSystemFont(ofSize: 12),
                        .foregroundColor: NSColor.labelColor
                    ]))
                    credits.append(NSAttributedString(string: "仅限个人非商业学习与使用，严禁商用与任何形式的二次分发。\n\(KTakeBrand.officialChannelNotice)\n\n", attributes: baseAttrs))
                    credits.append(NSAttributedString(string: "GitHub：", attributes: baseAttrs))
                    credits.append(NSAttributedString(string: KTakeBrand.githubURLString, attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5),
                        .link: URL(string: KTakeBrand.githubURLString)!
                    ]))
                    credits.append(NSAttributedString(string: "\nBilibili（木木花梨）：", attributes: baseAttrs))
                    credits.append(NSAttributedString(string: KTakeBrand.bilibiliURLString, attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5),
                        .link: URL(string: KTakeBrand.bilibiliURLString)!
                    ]))
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .credits: credits,
                        NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): KTakeBrand.copyrightNotice
                    ])
                }
                Button(L("检查更新…")) {
                    AppUpdateChecker.shared.checkManually()
                    model?.showSettings = true
                }
            }
            CommandGroup(replacing: .newItem) { }
            CommandGroup(after: .saveItem) {
                Button(L("添加歌曲…")) { model?.requestOpenAddSongHub = true }
                    .keyboardShortcut("o", modifiers: [.command])
                    .disabled(model == nil || model?.busy == true)
                Button(L("导入 LRC 歌词…")) { model?.importLyrics() }
                    .keyboardShortcut("l", modifiers: [.command])
                    .disabled(model == nil || model?.busy == true)
                Divider()
                Button(L("打开录音文件夹")) { model?.revealTakes() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(model == nil)
            }
            CommandMenu(L("录唱与舞台")) {
                Button(L("播放 / 暂停")) { model?.togglePlayback() }
                    .disabled(model == nil || model?.canToggleStagePlayback == false)
                Button(L("开始 / 停止录唱")) {
                    guard let m = model else { return }
                    if m.isRecording { m.requestStopRecording() }
                    else if m.isRecordArmed { m.cancelRecordPreparation() }
                    else { m.startRecording() }
                }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(model == nil || model?.canPressRecord == false)
                Button(L("系统音频实时消音…")) { model?.requestOpenSystemCapture = true }
                    .keyboardShortcut("b", modifiers: [.command])
                    .disabled(model == nil)
                Button(L("舞台专注模式")) { model?.requestToggleFocusStage = true }
                    .keyboardShortcut("\\", modifiers: [.command])
                    .disabled(model == nil)
                Divider()
                Button(L("自由清唱模式")) { model?.enterAcapellaMode() }
                    .disabled(model == nil || model?.isRecording == true)
                Button(L("快捷键一览")) { model?.showKeyboardShortcuts = true }
                    .keyboardShortcut("/", modifiers: [.command])
                    .disabled(model == nil)
            }
        }
        Settings {
            if let model {
                StorageSettingsView(model: model)
                    .environment(\.locale, i18n.locale)
                    .preferredColorScheme(themeStore.colorScheme)
            }
        }
    }

    @MainActor private func loadSession() async {
        guard model == nil else { return }
        storageError = nil
        var migrationError: String?
        if let migration = StorageLocations.pendingDataMigration {
            do { try await Task.detached(priority: .userInitiated) { try StorageLocations.applyDataMigration(migration) }.value }
            catch { migrationError = "未能迁移 KTake 数据：\(error.localizedDescription)" }
        }
        if StorageLocations.dataRoot != StorageLocations.defaultDataRoot {
            do { _ = try StorageLocations.existingDirectory(StorageLocations.dataRoot) }
            catch {
                storageError = error.localizedDescription
                return
            }
        }
        let session = SessionModel()
        session.errorMessage = migrationError
        delegate.model = session
        model = session
        if !pendingDeepLinkURLs.isEmpty {
            let queued = pendingDeepLinkURLs
            pendingDeepLinkURLs.removeAll()
            for url in queued {
                session.handleIncomingDeepLink(url)
            }
        }
    }
}
