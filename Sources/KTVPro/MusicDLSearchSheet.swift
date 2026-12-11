import AppKit
import SwiftUI
import WebKit

@MainActor
private final class MusicDLBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var pageError: String?
    @Published var status = "搜索并试听后，点击歌曲卡片上的「加入曲库」即可自动下载并匹配同步歌词。"
    @Published var errorMessage: String?
    @Published private(set) var adding = false
    @Published private(set) var starting = false

    private let importer: MusicDLImporter
    private let onAdded: (LibrarySong) -> Void
    private var existingSongs: [LibrarySong]
    private var addTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var serviceURL: URL?
    private var pendingAutoSearchQuery: String?

    init(importer: MusicDLImporter, existingSongs: [LibrarySong], initialQuery: String? = nil, onAdded: @escaping (LibrarySong) -> Void) {
        self.importer = importer
        self.existingSongs = existingSongs
        let trimmed = initialQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.pendingAutoSearchQuery = trimmed.isEmpty ? nil : trimmed
        self.onAdded = onAdded
    }

    func updateExistingSongs(_ songs: [LibrarySong]) {
        existingSongs = songs
    }

    lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let content = configuration.userContentController
        content.add(MessageBridge(browser: self), contentWorld: .defaultClient, name: "ktakeImport")
        content.addUserScript(WKUserScript(source: Self.ktakeSkinAndBridgeScript, injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true, in: .defaultClient))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = self
        return view
    }()

    func load() {
        loadTask?.cancel()
        pageError = nil
        errorMessage = nil
        starting = true
        loadTask = Task {
            do {
                let url = try await importer.serviceURL()
                guard !Task.isCancelled else { return }
                serviceURL = url
                webView.load(URLRequest(url: url, timeoutInterval: 30))
            } catch {
                guard !Task.isCancelled else { return }
                pageError = error.localizedDescription
                errorMessage = error.localizedDescription
            }
            starting = false
        }
    }

    func reload() {
        if let url = webView.url, isServicePage(url) {
            webView.reload()
        } else {
            load()
        }
    }

    func close() {
        loadTask?.cancel()
        addTask?.cancel()
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    func cancelAdd() { addTask?.cancel() }

    private func importTrack(_ track: MusicDLTrack) {
        guard !adding else { return }
        adding = true
        errorMessage = nil
        status = "正在下载「\(track.title)」并校验音频哈希、匹配同步歌词…"
        markButtonState(source: track.source, id: track.id, state: "loading")
        addTask = Task {
            defer {
                adding = false
                addTask = nil
            }
            do {
                let (song, alreadyExisted) = try await importer.add(track)
                if !existingSongs.contains(where: { $0.id == song.id }) {
                    existingSongs.append(song)
                }
                if alreadyExisted {
                    status = "「\(song.title)」的相同音频文件已在曲库中，无需重复添加"
                } else {
                    let lyricMsg = song.lyrics == nil ? "未找到匹配的同步歌词" : "已匹配同步歌词"
                    status = "已加入曲库：\(song.displayName) · \(lyricMsg)"
                }
                markButtonState(source: track.source, id: track.id, state: "done")
                onAdded(song)
            } catch {
                if Task.isCancelled {
                    status = "已取消加入曲库。"
                    markButtonState(source: track.source, id: track.id, state: "idle")
                } else {
                    errorMessage = "加入曲库失败：\(error.localizedDescription)"
                    markButtonState(source: track.source, id: track.id, state: "retry")
                }
            }
        }
    }

    private func markButtonState(source: String, id: String, state: String) {
        guard let payload = try? JSONSerialization.data(withJSONObject: ["source": source, "id": id, "state": state]),
              let json = String(data: payload, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__ktakeSetImportState && window.__ktakeSetImportState(\(json));")
    }

    private func isServicePage(_ url: URL) -> Bool {
        guard let service = serviceURL else { return false }
        return url.scheme == service.scheme && url.host == service.host && url.port == service.port &&
            (url.path == service.path || url.path.hasPrefix(service.path + "/"))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "about" || action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
        } else if isServicePage(url) {
            if action.targetFrame == nil {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated { webView.load(action.request) }
            } else { decisionHandler(.allow) }
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? "") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let query = pendingAutoSearchQuery, !query.isEmpty,
              let url = webView.url, isServicePage(url) else { return }
        pendingAutoSearchQuery = nil
        if let jsonData = try? JSONSerialization.data(withJSONObject: [query]),
           let jsonArray = String(data: jsonData, encoding: .utf8) {
            let js = """
            (() => {
                const q = (\(jsonArray))[0];
                const inp = document.querySelector('#search-keyword, input[name="q"]');
                const btn = document.querySelector('#search-form button.search-btn, button.search-btn');
                if (inp && btn) {
                    inp.value = q;
                    inp.dispatchEvent(new Event('input', { bubbles: true }));
                    btn.click();
                }
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            pageError = "无法打开内置 music-dl，请点「刷新」重试。"
        }
    }

    private final class MessageBridge: NSObject, WKScriptMessageHandler {
        weak var browser: MusicDLBrowser?
        init(browser: MusicDLBrowser) { self.browser = browser }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let browser, message.frameInfo.isMainFrame, let page = message.frameInfo.request.url,
                  browser.isServicePage(page), let fields = message.body as? [String: String],
                  let track = MusicDLTrack(fields: fields) else { return }
            browser.importTrack(track)
        }
    }

    private static let ktakeSkinAndBridgeScript = """
    (() => {
        if (window.__ktakeSkinInstalled) return;
        window.__ktakeSkinInstalled = true;
        const style = document.createElement('style');
        style.textContent = `
            :root {
                color-scheme: dark;
                --primary-color: #ffa6c2 !important;
                --primary-gradient: linear-gradient(135deg, #ffa6c2 0%, #bd94ff 100%) !important;
                --bg-color: #0f0a14 !important;
                --card-bg: #1a1222 !important;
                --text-main: #f4eef9 !important;
                --text-sub: #a89bb8 !important;
                --shadow: 0 8px 24px rgba(0, 0, 0, 0.34) !important;
                --shadow-active: 0 10px 28px rgba(189, 148, 255, 0.22) !important;
                --error-color: #ff6e82 !important;
                --btn-switch-bg: rgba(255, 196, 107, 0.14) !important;
                --btn-switch-text: #ffc46b !important;
                --btn-switch-border: rgba(255, 196, 107, 0.35) !important;
                --btn-dl-bg: rgba(189, 148, 255, 0.14) !important;
                --btn-dl-text: #d7beff !important;
                --btn-dl-border: rgba(189, 148, 255, 0.34) !important;
                --btn-warn-bg: rgba(255, 110, 130, 0.15) !important;
                --btn-warn-text: #ff6e82 !important;
                --btn-warn-border: rgba(255, 110, 130, 0.35) !important;
            }
            html, body {
                background: #0f0a14 !important;
                background-image:
                    radial-gradient(at 0% 0%, rgba(255, 166, 194, 0.12) 0, transparent 48%),
                    radial-gradient(at 85% 0%, rgba(189, 148, 255, 0.14) 0, transparent 52%) !important;
                background-attachment: fixed !important;
                color: #f4eef9 !important;
                padding-top: 20px !important;
            }
            .cookie-item:has(#setting-download-dir),
            .cookie-item:has([id^="setting-vg-"]),
            .source-option:has(input[value="fivesing"]),
            [onclick="openAboutAppModal()"],
            #sakana-widget, .sakana-box { display: none !important; }
            .search-box, .category-current-bar, .category-panel, .batch-toolbar {
                background: rgba(26, 18, 34, 0.92) !important;
                border: 1px solid rgba(255, 255, 255, 0.09) !important;
                color: #f4eef9 !important;
            }
            .search-box { padding: 22px 24px !important; margin-bottom: 20px !important; }
            .search-box h1 { font-size: 1.55rem !important; margin-bottom: 16px !important; }
            input[type="text"], input[type="password"], input[type="search"], textarea, select {
                background: #23192e !important;
                border-color: rgba(255, 255, 255, 0.12) !important;
                color: #f4eef9 !important;
            }
            input[type="text"]::placeholder, input[type="password"]::placeholder, textarea::placeholder {
                color: #8f80a3 !important;
            }
            input[type="text"]:focus, input[type="password"]:focus, textarea:focus, select:focus {
                border-color: #ffa6c2 !important;
                background: #281d35 !important;
                box-shadow: 0 0 0 3px rgba(255, 166, 194, 0.18) !important;
            }
            .search-btn { color: #140d1b !important; box-shadow: 0 4px 14px rgba(255, 166, 194, 0.28) !important; }
            .type-option { color: #a89bb8 !important; }
            .type-option input { accent-color: #ffa6c2 !important; }
            .type-option:hover, .type-option input:checked + span { color: #ffa6c2 !important; }
            .quick-actions .btn-pill {
                background: #23192e !important;
                color: #f4eef9 !important;
                border: 1px solid rgba(255, 255, 255, 0.11) !important;
                box-shadow: none !important;
                font-size: 13px !important;
                padding: 7px 14px !important;
                white-space: nowrap !important;
            }
            .quick-actions .btn-pill:hover {
                border-color: rgba(255, 166, 194, 0.55) !important;
                background: rgba(255, 166, 194, 0.14) !important;
                color: #ffa6c2 !important;
            }
            .source-header { border-bottom-color: rgba(255, 255, 255, 0.08) !important; }
            .source-card {
                background: #21172c !important;
                border: 1.5px solid rgba(255, 255, 255, 0.09) !important;
            }
            .source-name { color: #e2d8ee !important; }
            .source-desc { color: #8f80a3 !important; }
            .source-checkbox:checked + .source-card {
                border-color: #ffa6c2 !important;
                background: rgba(255, 166, 194, 0.13) !important;
                box-shadow: 0 4px 14px rgba(255, 166, 194, 0.15) !important;
            }
            .source-checkbox:checked + .source-card .source-name { color: #ffa6c2 !important; }
            .source-checkbox:disabled + .source-card { background: #171020 !important; border-color: rgba(255,255,255,0.05) !important; }
            .ctrl-btn { color: #b9acc9 !important; }
            .ctrl-btn:hover { background: rgba(255, 255, 255, 0.08) !important; color: #ffa6c2 !important; }
            .ctrl-btn.primary, .song-sort-control, .page-size-control, .song-list-tools-trigger {
                background: #23192e !important;
                color: #ffa6c2 !important;
                border: 1px solid rgba(255, 166, 194, 0.32) !important;
            }
            .song-sort-control select, .page-size-control select { color: #ffa6c2 !important; background: transparent !important; }
            .song-sort-control .sort-dir-btn, .song-list-sort-direction, .song-list-tool-action {
                background: #23192e !important;
                border-color: rgba(255, 255, 255, 0.12) !important;
                color: #f4eef9 !important;
            }
            .song-list-tools-popover, .action-more-menu {
                background: #1e1529 !important;
                border: 1px solid rgba(255, 255, 255, 0.12) !important;
                box-shadow: 0 14px 36px rgba(0, 0, 0, 0.55) !important;
            }
            .list-header .result-count .count { color: #ffa6c2 !important; }
            .song-card, .playlist-card, .toplist-card {
                background: #1a1222 !important;
                border: 1px solid rgba(255, 255, 255, 0.08) !important;
                color: #f4eef9 !important;
            }
            .song-card:hover, .playlist-card:hover, .toplist-card:hover {
                border-color: rgba(255, 166, 194, 0.42) !important;
            }
            .song-card.playing-active {
                border-color: #bd94ff !important;
                background: rgba(189, 148, 255, 0.14) !important;
            }
            .song-card.selected {
                border-color: #ffa6c2 !important;
                background: rgba(255, 166, 194, 0.10) !important;
            }
            .cover-wrapper, .playlist-cover { background: #261b33 !important; }
            .song-title-link, .song-info h3, .playlist-title { color: #f4eef9 !important; }
            .song-title-link:hover, .meta-link:hover { color: #ffa6c2 !important; }
            .tag { background: rgba(255, 255, 255, 0.08) !important; color: #c7bbd6 !important; }
            .tag-src { background: rgba(189, 148, 255, 0.18) !important; color: #d8c2ff !important; }
            .tag-success { background: rgba(87, 222, 158, 0.16) !important; color: #57de9e !important; }
            .tag-fail { background: rgba(255, 110, 130, 0.18) !important; color: #ff6e82 !important; }
            .tag-loading { background: rgba(255, 196, 107, 0.14) !important; color: #ffc46b !important; }
            .tag-preview { background: rgba(255, 196, 107, 0.18) !important; color: #ffc46b !important; }
            .song-card .actions { display: flex !important; align-items: center !important; flex-wrap: wrap !important; gap: 8px !important; }
            .song-card .actions button, .btn-pill { white-space: nowrap !important; flex-shrink: 0 !important; }
            .btn-play { color: #140d1b !important; box-shadow: 0 4px 12px rgba(255, 166, 194, 0.25) !important; }
            .btn-dl, .action-more-toggle {
                background: #241a30 !important;
                color: #c7bbd6 !important;
                border: 1px solid rgba(255, 255, 255, 0.12) !important;
            }
            .btn-dl:hover, .action-more-toggle:hover { border-color: #ffa6c2 !important; color: #ffa6c2 !important; }
            .btn-fav { background: rgba(255, 110, 130, 0.14) !important; color: #ff8aa0 !important; border-color: rgba(255, 110, 130, 0.3) !important; }
            .category-source-tab, .category-chip {
                background: #23192e !important;
                color: #d6cbe3 !important;
                border-color: rgba(255, 255, 255, 0.1) !important;
            }
            .category-source-tab.is-active, .category-chip:hover {
                background: rgba(255, 166, 194, 0.18) !important;
                color: #ffa6c2 !important;
                border-color: rgba(255, 166, 194, 0.5) !important;
            }
            .category-current-badge {
                background: rgba(255, 166, 194, 0.16) !important;
                color: #ffa6c2 !important;
                border-color: rgba(255, 166, 194, 0.35) !important;
            }
            .right-toolbar .rt-btn, .rt-page-num {
                background: rgba(26, 18, 34, 0.94) !important;
                color: #e2d8ee !important;
                border: 1px solid rgba(255, 255, 255, 0.12) !important;
                box-shadow: 0 4px 16px rgba(0, 0, 0, 0.4) !important;
            }
            .right-toolbar .rt-btn:hover, .rt-page-num:hover { color: #ffa6c2 !important; border-color: rgba(255, 166, 194, 0.5) !important; }
            .modal, .modal-content, .settings-modal-content {
                background: #1b1324 !important;
                color: #f4eef9 !important;
                border: 1px solid rgba(255, 255, 255, 0.12) !important;
            }
            .modal-close { color: #a89bb8 !important; }
            .modal-close:hover { background: rgba(255, 110, 130, 0.16) !important; color: #ff6e82 !important; }
            .settings-tab { color: #a89bb8 !important; }
            .settings-tab.is-active { background: #291e36 !important; color: #ffa6c2 !important; }
            .cookie-item, .utility-modal-list, .download-records-list, .duplicate-group, .duplicate-row {
                background: #23192e !important;
                border-color: rgba(255, 255, 255, 0.1) !important;
                color: #f4eef9 !important;
            }
            .qr-code-container img, img[id*="qr"], img[class*="qr"] {
                background: #ffffff !important;
                padding: 8px !important;
                border-radius: 10px !important;
            }
            .error-msg {
                background: rgba(255, 110, 130, 0.14) !important;
                border-color: rgba(255, 110, 130, 0.35) !important;
                color: #ff8596 !important;
            }
            /* APlayer Dark Theme */
            .aplayer, .aplayer.aplayer-fixed .aplayer-body, .aplayer.aplayer-fixed .aplayer-list {
                background: #1a1222 !important;
                color: #f4eef9 !important;
                border-color: rgba(255, 255, 255, 0.1) !important;
            }
            .aplayer .aplayer-info { border-top-color: rgba(255, 255, 255, 0.1) !important; }
            .aplayer .aplayer-info .aplayer-music .aplayer-title { color: #f4eef9 !important; }
            .aplayer .aplayer-info .aplayer-music .aplayer-author { color: #a89bb8 !important; }
            .aplayer .aplayer-miniswitcher { background: #261b33 !important; }
            .aplayer .aplayer-list ol li { border-top-color: rgba(255, 255, 255, 0.06) !important; color: #d6cbe3 !important; }
            .aplayer .aplayer-list ol li:hover, .aplayer .aplayer-list ol li.aplayer-list-light { background: rgba(255, 166, 194, 0.14) !important; }
            .aplayer .aplayer-list ol li .aplayer-list-cur { background: #ffa6c2 !important; }
            .aplayer .aplayer-info .aplayer-controller .aplayer-bar-wrap .aplayer-bar .aplayer-played { background: #ffa6c2 !important; }
            .aplayer .aplayer-info .aplayer-controller .aplayer-bar-wrap .aplayer-bar .aplayer-played .aplayer-thumb { background: #ffa6c2 !important; }
            .aplayer .aplayer-lrc:before, .aplayer .aplayer-lrc:after { background: transparent !important; }
            .aplayer .aplayer-lrc p { color: #b9acc9 !important; text-shadow: 0 1px 4px rgba(0, 0, 0, 0.85) !important; }
            .aplayer .aplayer-lrc p.aplayer-lrc-current { color: #ffa6c2 !important; }
            .aplayer.aplayer-fixed .player-track-action, .aplayer.aplayer-fixed .playmode-toggle-btn {
                background: #261b33 !important;
                color: #e2d8ee !important;
                border-color: rgba(255, 255, 255, 0.12) !important;
            }
            /* KTake Import Button */
            button[data-ktake-import] {
                border: none !important;
                border-radius: 999px !important;
                padding: 7px 14px !important;
                background: linear-gradient(135deg, #ffa6c2 0%, #bd94ff 100%) !important;
                color: #140d1b !important;
                font: inherit !important;
                font-size: 12px !important;
                font-weight: 700 !important;
                cursor: pointer !important;
                white-space: nowrap !important;
                transition: opacity 0.15s, transform 0.15s !important;
            }
            button[data-ktake-import]:hover:not(:disabled) { opacity: 0.92 !important; transform: translateY(-1px) !important; }
            button[data-ktake-import]:disabled { opacity: 0.72 !important; cursor: default !important; }
            button[data-ktake-import][data-state="done"] {
                background: rgba(87, 222, 158, 0.18) !important;
                color: #57de9e !important;
                border: 1px solid rgba(87, 222, 158, 0.45) !important;
            }
        `;
        document.head.append(style);

        const uncheckFiveSing = () => {
            const cb = document.querySelector('input.source-checkbox[value="fivesing"]');
            if (cb && cb.checked) cb.checked = false;
        };

        window.__ktakeSetImportState = ({ source, id, state }) => {
            for (const card of document.querySelectorAll('.song-card[data-id][data-source]')) {
                if (card.dataset.source !== source || card.dataset.id !== id) continue;
                const btn = card.querySelector('button[data-ktake-import]');
                if (!btn) continue;
                btn.dataset.state = state;
                if (state === 'loading') { btn.disabled = true; btn.textContent = '加入中…'; }
                else if (state === 'done') { btn.disabled = true; btn.textContent = '已在曲库 ✓'; }
                else if (state === 'retry') { btn.disabled = false; btn.textContent = '重试加入'; }
                else { btn.disabled = false; btn.textContent = '加入曲库'; }
            }
        };

        const addButtons = () => {
            uncheckFiveSing();
            for (const card of document.querySelectorAll('.song-card[data-id][data-source]')) {
                const actions = card.querySelector('.actions');
                if (!actions || actions.querySelector('[data-ktake-import]')) continue;
                const button = document.createElement('button');
                button.type = 'button';
                button.setAttribute('data-ktake-import', '');
                button.textContent = '加入曲库';
                button.addEventListener('click', (event) => {
                    if (!event.isTrusted) return;
                    event.preventDefault();
                    event.stopPropagation();
                    const { id, source, name, artist, album, duration, extra } = card.dataset;
                    window.webkit.messageHandlers.ktakeImport.postMessage({
                        id: id || '', source: source || '', title: name || '', artist: artist || '',
                        album: album || '', duration: duration || '', extra: extra || '',
                        link: card.querySelector('a.song-title-link')?.href || ''
                    });
                });
                const play = actions.querySelector('.btn-play');
                if (play) play.after(button);
                else actions.prepend(button);
            }
        };
        addButtons();
        new MutationObserver(addButtons).observe(document.body, { childList: true, subtree: true });
    })();
    """
}

struct MusicDLSearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser: MusicDLBrowser
    let existingSongs: [LibrarySong]

    private let successGreen = Color(red: 0.34, green: 0.87, blue: 0.62)

    init(importer: MusicDLImporter, existingSongs: [LibrarySong] = [], initialQuery: String? = nil, onAdded: @escaping (LibrarySong) -> Void) {
        self.existingSongs = existingSongs
        _browser = StateObject(wrappedValue: MusicDLBrowser(importer: importer, existingSongs: existingSongs, initialQuery: initialQuery, onAdded: onAdded))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(StudioTheme.separator)

            ZStack {
                MusicDLWebView(webView: browser.webView)
                    .background(StudioTheme.canvas)

                if let error = browser.pageError {
                    VStack(spacing: 10) {
                        Text(error).font(.callout)
                        Button("重试") { browser.load() }
                    }
                    .padding(20)
                    .background(StudioTheme.chrome, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if browser.starting {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在启动内置 music-dl…").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .background(StudioTheme.chrome, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(StudioTheme.separator)

            HStack(spacing: 9) {
                if browser.adding {
                    ProgressView().controlSize(.small)
                } else if browser.errorMessage != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioTheme.live)
                } else if browser.status.hasPrefix("已加入曲库") {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(successGreen)
                }
                Text(browser.errorMessage ?? browser.status)
                    .font(.callout)
                    .foregroundStyle(browser.errorMessage != nil ? StudioTheme.live : .secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                if browser.adding {
                    Button("取消加入") { browser.cancelAdd() }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(StudioTheme.chrome)
        }
        .background(StudioTheme.canvas)
        .frame(minWidth: 920, idealWidth: 1040, minHeight: 620, idealHeight: 740)
        .studioSheet()
        .onAppear {
            browser.updateExistingSongs(existingSongs)
            browser.load()
        }
        .onChange(of: existingSongs.map(\.id)) { _, _ in
            browser.updateExistingSongs(existingSongs)
        }
        .onDisappear { browser.close() }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [StudioTheme.accent, StudioTheme.lavender], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 28, height: 28)
                    Image(systemName: "music.note.list")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(StudioTheme.canvas)
                }
                Text("聚合搜歌")
                    .font(.system(size: 16, weight: .bold))
                Text("music-dl")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(StudioTheme.inset, in: Capsule())
            }

            Spacer()

            Button("刷新") { browser.reload() }
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(StudioTheme.chrome)
    }
}

private struct MusicDLWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
