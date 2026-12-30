import AppKit
import SwiftUI
import WebKit

struct BaiduNetdiskSheet: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var store: BaiduNetdiskStore
    @Environment(\.dismiss) private var dismiss

    @State private var appKeyDraft = ""
    @State private var secretKeyDraft = ""
    @State private var showOpenAPIWebAuth = false
    @State private var showKeyConfig = false
    @State private var showManualToken = false
    @State private var manualTokenDraft = ""

    @State private var deviceAuth: BaiduDeviceCodeResponse?
    @State private var authLoading = false
    @State private var authError: String?
    @State private var authRequestTask: Task<Void, Never>?
    @State private var pollTask: Task<Void, Never>?
    @State private var browseTask: Task<Void, Never>?

    @State private var currentPath = "/"
    @State private var items: [BaiduFileItem] = []
    @State private var browsing = false
    @State private var browseError: String?
    @State private var includeSubfolders = true
    @State private var boundFoldersDragGuard = HorizontalStripDragGuard()

    private let baiduBlue = Color(red: 0.25, green: 0.62, blue: 1.0)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.isSignedIn {
                signedInBody
            } else {
                signInBody
            }
            Divider()
            footer
        }
        .frame(width: 680, height: 610)
        .background(StudioTheme.canvas)
        .onAppear {
            appKeyDraft = store.credentials.appKey
            secretKeyDraft = store.credentials.secretKey
            showKeyConfig = !store.credentials.hasAppKey
            if store.isSignedIn {
                loadDirectory("/")
            }
        }
        .sheet(isPresented: $showOpenAPIWebAuth) {
            BaiduWebLoginSheet(
                onCookieCaptured: { cookieHeader in
                    showOpenAPIWebAuth = false
                    handleWebCookieLogin(cookieHeader)
                },
                onCancel: { showOpenAPIWebAuth = false }
            )
        }
        .onDisappear {
            authRequestTask?.cancel()
            authRequestTask = nil
            pollTask?.cancel()
            pollTask = nil
            browseTask?.cancel()
            browseTask = nil
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "cloud.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(baiduBlue)
                .frame(width: 34, height: 34)
                .background(baiduBlue.opacity(0.16), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(L("百度网盘云端曲库"))
                        .font(.system(size: 16, weight: .bold))
                    Text(L("扫码 / 账号密码 / 短信"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(baiduBlue)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(baiduBlue.opacity(0.16), in: Capsule())
                }
                Text(L("绑定网盘文件夹即可入库，点唱时自动下载，节省本机空间"))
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

    // MARK: - Sign In View

    private var signInBody: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 14) {
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(baiduBlue)
                        .padding(.top, 10)
                    Text(L("登录百度网盘"))
                        .font(.system(size: 18, weight: .bold))
                    Text(L("支持扫码、账号密码或短信验证码登录，登录后即可浏览并添加网盘中的歌曲。"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    Button {
                        authError = nil
                        showOpenAPIWebAuth = true
                    } label: {
                        HStack(spacing: 8) {
                            if authLoading { ProgressView().controlSize(.small) }
                            Image(systemName: "person.crop.circle.badge.checkmark")
                                .font(.system(size: 14, weight: .semibold))
                            Text(L(authLoading ? "正在验证登录状态…" : "登录百度网盘"))
                                .font(.system(size: 13.5, weight: .bold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 24).padding(.vertical, 11)
                        .background(baiduBlue, in: Capsule())
                        .shadow(color: baiduBlue.opacity(0.35), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .disabled(authLoading)

                    Text(L("登录状态仅保存在本机，可随时退出清除。"))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)

                    if let authError {
                        Text(authError)
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.live)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 34)
                .padding(.horizontal, 24)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(baiduBlue.opacity(0.28)) }
            }
            .padding(22)
        }
    }

    // MARK: - Signed In View (Bound Folders + Directory Browser)

    private var signedInBody: some View {
        VStack(spacing: 0) {
            if let acc = store.account {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(baiduBlue)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(acc.displayName)
                                .font(.system(size: 13, weight: .bold))
                            if let vip = acc.vipLabel {
                                Text(vip)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(StudioTheme.canvas)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(StudioTheme.amber, in: Capsule())
                            }
                        }
                        Text(L("已绑定 \(store.boundFolders.count) 个云端曲库文件夹 · 选定文件夹后即刻入库"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !store.boundFolders.isEmpty {
                        Button {
                            model.syncAllBaiduBoundFolders(silent: false)
                        } label: {
                            Label(store.isSyncing ? "同步中…" : "全部刷新", systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .disabled(store.isSyncing)
                    }
                    Button(L("退出登录")) {
                        authRequestTask?.cancel()
                        authRequestTask = nil
                        pollTask?.cancel()
                        pollTask = nil
                        browseTask?.cancel()
                        browseTask = nil
                        store.signOut()
                        currentPath = "/"
                        items = []
                        browsing = false
                        browseError = nil
                        deviceAuth = nil
                        authError = nil
                    }
                    .font(.system(size: 11.5))
                }
                .padding(.horizontal, 18).padding(.vertical, 11)
                .background(StudioTheme.inset.opacity(0.75))
                Divider()
            }

            if !store.boundFolders.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("已绑定的百度网盘曲库文件夹"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HorizontalWheelDragStrip(height: 44, dragGuard: boundFoldersDragGuard) {
                        HStack(spacing: 8) {
                            ForEach(store.boundFolders) { folder in
                                HStack(spacing: 7) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(baiduBlue)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(folder.displayName)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text(L("\(folder.lastSyncedCount) 首 · \(folder.path)"))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    if !folder.ignoredFsIds.isEmpty {
                                        Button {
                                            guard !boundFoldersDragGuard.wasRecentlyDragged else { return }
                                            model.restoreIgnoredBaiduTracks(for: folder)
                                        } label: {
                                            Text(L("恢复已移出 (\(folder.ignoredFsIds.count))"))
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(baiduBlue)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(baiduBlue.opacity(0.14), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(store.isSyncing)
                                        .help(L("恢复此目录此前手动移出的云端曲目并重新同步"))
                                    }
                                    Button {
                                        guard !boundFoldersDragGuard.wasRecentlyDragged else { return }
                                        model.syncBaiduBoundFolder(folder, silent: false)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(store.isSyncing)
                                    .help(L("立即增量同步此文件夹"))
                                    Button {
                                        guard !boundFoldersDragGuard.wasRecentlyDragged else { return }
                                        model.unbindBaiduFolder(folder)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(store.isSyncing)
                                    .help(L("取消绑定此云端文件夹"))
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(baiduBlue.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8).strokeBorder(baiduBlue.opacity(0.30))
                                }
                            }
                        }
                    }
                    .frame(height: 44)
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                Divider()
            }

            // Directory browser toolbar
            HStack(spacing: 8) {
                Button {
                    loadDirectory("/")
                } label: {
                    Image(systemName: "house")
                }
                .disabled(currentPath == "/" || browsing)
                .help(L("回到网盘根目录"))

                Button {
                    let parent = (currentPath as NSString).deletingLastPathComponent
                    loadDirectory(parent.isEmpty ? "/" : parent)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(currentPath == "/" || browsing)
                .help(L("返回上一级"))

                Text(currentPath)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 6))

                Spacer()

                Toggle(L("含子文件夹"), isOn: $includeSubfolders)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))

                let currentAlreadyBound = store.boundFolders.contains(where: { $0.path == currentPath })
                if currentAlreadyBound {
                    Text(L("已绑定此目录"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.14), in: Capsule())
                } else {
                    Button {
                        let bound = store.bindFolder(path: currentPath, includeSubfolders: includeSubfolders)
                        model.syncBaiduBoundFolder(bound, silent: false)
                    } label: {
                        Label(L("绑定当前文件夹"), systemImage: "plus.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(currentPath == "/" ? Color.secondary.opacity(0.4) : baiduBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSyncing || currentPath == "/")
                    .help(currentPath == "/" ? "请先进入具体存放歌曲的子目录再绑定" : "将当前目录绑定为云端曲库")
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 9)
            Divider()

            // Directory list
            Group {
                if browsing {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L("正在读取百度网盘目录…"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let browseError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24))
                            .foregroundStyle(StudioTheme.amber)
                        Text(browseError)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        HStack(spacing: 10) {
                            Button(L("重试")) { loadDirectory(currentPath) }
                            if currentPath == "/" {
                                Button(L("进入 /apps 目录")) { loadDirectory("/apps") }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if items.isEmpty {
                    VStack(spacing: 6) {
                        Text(L("此目录为空"))
                            .font(.system(size: 13, weight: .semibold))
                        Text(L("可返回上级或选择其他存放音乐/MV 的目录。"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            let dirs = items.filter(\.isDir)
                            let media = items.filter {
                                !$0.isDir && (BaiduNetdiskClient.audioExtensions.contains($0.fileExtension)
                                              || BaiduNetdiskClient.videoExtensions.contains($0.fileExtension))
                            }
                            ForEach(dirs) { dir in
                                let isBound = store.boundFolders.contains(where: { $0.path == dir.path })
                                HStack(spacing: 10) {
                                    Button {
                                        loadDirectory(dir.path)
                                    } label: {
                                        HStack(spacing: 9) {
                                            Image(systemName: "folder.fill")
                                                .font(.system(size: 14))
                                                .foregroundStyle(baiduBlue)
                                            Text(dir.serverFilename)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if isBound {
                                        Text(L("已绑定"))
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(Color(red: 0.34, green: 0.87, blue: 0.62))
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(Color(red: 0.34, green: 0.87, blue: 0.62).opacity(0.14), in: Capsule())
                                    } else {
                                        Button(L("＋ 绑定曲库")) {
                                            let bound = store.bindFolder(
                                                path: dir.path,
                                                displayName: dir.serverFilename,
                                                includeSubfolders: includeSubfolders
                                            )
                                            model.syncBaiduBoundFolder(bound, silent: false)
                                        }
                                        .controlSize(.small)
                                        .disabled(store.isSyncing)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(StudioTheme.inset.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                            }

                            if !media.isEmpty {
                                HStack {
                                    Text(L("当前目录音视频预览（\(media.count) 首）"))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 3)

                                ForEach(media) { file in
                                    HStack(spacing: 9) {
                                        Image(systemName: BaiduNetdiskClient.videoExtensions.contains(file.fileExtension) ? "film" : "music.note")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                        Text(file.serverFilename)
                                            .font(.system(size: 12))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                }
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack {
            Text(L("绑定后在左侧曲库顶部「来源栏」即可一键筛选每个百度网盘文件夹，点击歌曲自动按需下载并缓存。"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(StudioTheme.chrome)
    }

    // MARK: - Actions

    private func startDeviceCodeAuth() {
        store.saveCredentials(appKey: appKeyDraft, secretKey: secretKeyDraft)
        guard store.credentials.isConfigured else { return }
        authLoading = true
        authError = nil
        authRequestTask?.cancel()
        pollTask?.cancel()
        pollTask = nil
        let appKey = store.credentials.effectiveAppKey
        let secretKey = store.credentials.effectiveSecretKey

        authRequestTask = Task {
            do {
                let res = try await BaiduNetdiskClient.shared.requestDeviceCode(appKey: appKey)
                guard !Task.isCancelled else { return }
                authLoading = false
                deviceAuth = res
                pollTask = Task {
                    var delaySec = Double(res.interval)
                    let deadline = Date().addingTimeInterval(TimeInterval(res.expiresIn))
                    while !Task.isCancelled && Date() < deadline {
                        try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                        if Task.isCancelled { return }
                        do {
                            let poll = try await BaiduNetdiskClient.shared.pollDeviceToken(
                                deviceCode: res.deviceCode,
                                appKey: appKey,
                                secretKey: secretKey
                            )
                            if Task.isCancelled { return }
                            switch poll {
                            case .pending:
                                continue
                            case .slowDown:
                                delaySec += 2
                            case .authorized(let access, let refresh, let expiresIn):
                                var info = try await BaiduNetdiskClient.shared.fetchUserInfo(accessToken: access)
                                if Task.isCancelled { return }
                                info.refreshToken = refresh
                                info.expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
                                store.saveAccount(info)
                                deviceAuth = nil
                                model.showToast("☁️ 百度网盘已登录：\(info.displayName)", kind: .success, seconds: 3.5)
                                loadDirectory("/")
                                return
                            case .failed(let msg):
                                authError = msg
                                deviceAuth = nil
                                return
                            }
                        } catch {
                            if Task.isCancelled { return }
                            authError = error.localizedDescription
                            deviceAuth = nil
                            return
                        }
                    }
                    if !Task.isCancelled {
                        authError = "二维码已超时，请重新生成。"
                        deviceAuth = nil
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                authLoading = false
                authError = error.localizedDescription
            }
        }
    }

    private func handleWebCookieLogin(_ cookieHeader: String) {
        authRequestTask?.cancel()
        authError = nil
        authLoading = true
        let token = BaiduNetdiskClient.cookieAuthPrefix + cookieHeader
        authRequestTask = Task {
            do {
                let info = try await BaiduNetdiskClient.shared.fetchUserInfo(accessToken: token)
                guard !Task.isCancelled else { return }
                store.saveAccount(info)
                authLoading = false
                model.showToast("☁️ 百度网盘已登录：\(info.displayName)", kind: .success, seconds: 3.5)
                loadDirectory("/")
            } catch {
                guard !Task.isCancelled else { return }
                authLoading = false
                authError = error.localizedDescription
            }
        }
    }

    private func startOpenAPIWebAuth() {
        store.saveCredentials(appKey: appKeyDraft, secretKey: secretKeyDraft)
        guard store.credentials.hasAppKey else {
            showKeyConfig = true
            authError = "请先填写百度开放平台 AppKey。"
            return
        }
        authError = nil
        deviceAuth = nil
        pollTask?.cancel()
        pollTask = nil
        showOpenAPIWebAuth = true
    }

    private func handleOpenAPICallback(_ result: BaiduOpenAPICallbackResult) {
        authRequestTask?.cancel()
        authError = nil
        switch result {
        case .error(let msg):
            authError = "百度授权未完成：\(msg)"
        case .token(let accessToken, let expiresIn):
            authLoading = true
            authRequestTask = Task {
                do {
                    var info = try await BaiduNetdiskClient.shared.fetchUserInfo(accessToken: accessToken)
                    guard !Task.isCancelled else { return }
                    info.expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
                    store.saveAccount(info)
                    authLoading = false
                    model.showToast("☁️ 百度网盘已登录：\(info.displayName)", kind: .success, seconds: 3.5)
                    loadDirectory("/")
                } catch {
                    guard !Task.isCancelled else { return }
                    authLoading = false
                    authError = error.localizedDescription
                }
            }
        case .code(let code):
            authLoading = true
            let ak = store.credentials.effectiveAppKey
            let sk = store.credentials.effectiveSecretKey
            authRequestTask = Task {
                do {
                    let exchanged = try await BaiduNetdiskClient.shared.exchangeAuthorizationCode(code: code, appKey: ak, secretKey: sk)
                    var info = try await BaiduNetdiskClient.shared.fetchUserInfo(accessToken: exchanged.accessToken)
                    guard !Task.isCancelled else { return }
                    info.refreshToken = exchanged.refreshToken
                    info.expiresAt = Date().addingTimeInterval(TimeInterval(exchanged.expiresIn))
                    store.saveAccount(info)
                    authLoading = false
                    model.showToast("☁️ 百度网盘已登录：\(info.displayName)", kind: .success, seconds: 3.5)
                    loadDirectory("/")
                } catch {
                    guard !Task.isCancelled else { return }
                    authLoading = false
                    authError = error.localizedDescription
                }
            }
        }
    }

    private func verifyManualToken() {
        let token = manualTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        authRequestTask?.cancel()
        authRequestTask = nil
        pollTask?.cancel()
        pollTask = nil
        deviceAuth = nil
        authLoading = true
        authError = nil
        authRequestTask = Task {
            do {
                let info = try await BaiduNetdiskClient.shared.fetchUserInfo(accessToken: token)
                guard !Task.isCancelled else { return }
                store.saveAccount(info)
                manualTokenDraft = ""
                authLoading = false
                model.showToast("☁️ 百度网盘已登录：\(info.displayName)", kind: .success, seconds: 3.5)
                loadDirectory("/")
            } catch {
                guard !Task.isCancelled else { return }
                authLoading = false
                authError = error.localizedDescription
            }
        }
    }

    private func loadDirectory(_ path: String) {
        browseTask?.cancel()
        browsing = true
        browseError = nil
        let targetPath = BaiduBoundFolder.normalizedPath(path)
        currentPath = targetPath
        browseTask = Task {
            do {
                let token = try await store.validAccessToken()
                let list = try await BaiduNetdiskClient.shared.listDirectory(path: targetPath, accessToken: token)
                guard !Task.isCancelled, currentPath == targetPath, store.isSignedIn else { return }
                items = list
                browsing = false
            } catch {
                guard !Task.isCancelled, currentPath == targetPath, store.isSignedIn else { return }
                browsing = false
                browseError = error.localizedDescription
            }
        }
    }
}

private struct BaiduWebLoginSheet: View {
    let onCookieCaptured: (String) -> Void
    let onCancel: () -> Void
    @State private var isLoading = true
    @State private var manualCheckSeq = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "cloud.fill")
                    .foregroundStyle(Color(red: 0.25, green: 0.62, blue: 1.0))
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("登录百度网盘"))
                        .font(.system(size: 13.5, weight: .bold))
                    Text(L("支持扫码、账号密码或手机短信验证码登录，完成后自动进入曲库"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button(L("我已登录")) { manualCheckSeq += 1 }
                    .controlSize(.small)
                Button(L("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(StudioTheme.chrome)
            Divider()
            BaiduWebLoginWKView(
                isLoading: $isLoading,
                manualCheckSeq: manualCheckSeq,
                onCookieCaptured: onCookieCaptured
            )
        }
        .frame(width: 920, height: 680)
    }
}

private struct BaiduWebLoginWKView: NSViewRepresentable {
    @Binding var isLoading: Bool
    let manualCheckSeq: Int
    let onCookieCaptured: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = BaiduNetdiskClient.webBrowserUA
        wv.navigationDelegate = context.coordinator
        context.coordinator.attach(wv)
        wv.load(URLRequest(url: BaiduNetdiskClient.webLoginURL))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if context.coordinator.lastManualSeq != manualCheckSeq {
            context.coordinator.lastManualSeq = manualCheckSeq
            context.coordinator.checkCookies(requireStoken: false)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: BaiduWebLoginWKView
        weak var webView: WKWebView?
        private var pollTimer: Timer?
        private var delivered = false
        var lastManualSeq = 0

        init(parent: BaiduWebLoginWKView) { self.parent = parent }

        func attach(_ wv: WKWebView) {
            self.webView = wv
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                self?.checkCookies(requireStoken: true)
            }
        }

        func stopPolling() {
            pollTimer?.invalidate()
            pollTimer = nil
        }

        func checkCookies(requireStoken: Bool) {
            guard !delivered, let wv = webView else { return }
            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.delivered else { return }
                let baiduCookies = cookies.filter { $0.domain.lowercased().contains("baidu.com") }
                var map: [String: String] = [:]
                for c in baiduCookies {
                    if map[c.name] == nil || c.domain.lowercased().contains("pan.baidu.com") {
                        map[c.name] = c.value
                    }
                }
                guard let bduss = map["BDUSS"], !bduss.isEmpty else { return }
                let hasStoken = !(map["STOKEN"] ?? "").isEmpty
                if requireStoken && !hasStoken { return }
                let header = map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                self.delivered = true
                self.stopPolling()
                DispatchQueue.main.async {
                    self.parent.onCookieCaptured(header)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = true }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = false }
            checkCookies(requireStoken: true)
        }
    }
}

private struct BaiduOpenAPIWebAuthSheet: View {
    let authorizeURL: URL
    let onCallback: (BaiduOpenAPICallbackResult) -> Void
    let onCancel: () -> Void
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color(red: 0.25, green: 0.62, blue: 1.0))
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("登录百度网盘"))
                        .font(.system(size: 13.5, weight: .bold))
                    Text(L("支持扫码、账号密码或短信验证码登录"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button(L("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(StudioTheme.chrome)
            Divider()
            BaiduOpenAPIWKWebView(
                authorizeURL: authorizeURL,
                isLoading: $isLoading,
                onCallback: onCallback
            )
        }
        .frame(width: 520, height: 640)
    }
}

private struct BaiduOpenAPIWKWebView: NSViewRepresentable {
    let authorizeURL: URL
    @Binding var isLoading: Bool
    let onCallback: (BaiduOpenAPICallbackResult) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.load(URLRequest(url: authorizeURL))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: BaiduOpenAPIWKWebView
        private var delivered = false

        init(parent: BaiduOpenAPIWKWebView) {
            self.parent = parent
        }

        private func tryHandle(_ url: URL?) -> Bool {
            guard !delivered, let url, let res = BaiduNetdiskClient.parseOpenAPICallback(url: url) else {
                return false
            }
            delivered = true
            DispatchQueue.main.async {
                self.parent.onCallback(res)
            }
            return true
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if tryHandle(navigationAction.request.url) {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = true }
            _ = tryHandle(webView.url)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async { self.parent.isLoading = false }
            if tryHandle(webView.url) { return }
            webView.evaluateJavaScript("window.location.href") { [weak self] val, _ in
                if let href = val as? String, let u = URL(string: href) {
                    _ = self?.tryHandle(u)
                }
            }
        }
    }
}
