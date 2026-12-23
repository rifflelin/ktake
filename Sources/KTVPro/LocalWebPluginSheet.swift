import AppKit
import SwiftUI
import WebKit

/// Neutral local Web UI plugin host (`kind == .localWeb`).
/// Spawns the user-installed local executable on an ephemeral loopback port (`127.0.0.1`),
/// displays its page inside an isolated `WKWebView`, and exposes a single neutral JS bridge
/// (`window.ktakePlugin.importTrack(...)`) exclusively to that loopback origin.
@MainActor
final class LocalWebPluginController: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var starting = false
    @Published private(set) var pageError: String?
    @Published private(set) var importing = false
    @Published var status = "已加载本地插件界面，可在页面内直接添加曲目至 KTake 曲库。"
    @Published var errorMessage: String?

    let config: MediaSourceConfig
    private let libraryRoot: URL?
    private let pluginsDataRoot: URL
    private let initialQuery: String?
    private let onSongImported: (LibrarySong) -> Void

    private final class StderrTailBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private let maxBytes = 8192

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            data.append(chunk)
            if data.count > maxBytes {
                data.removeFirst(data.count - maxBytes)
            }
        }

        func text() -> String {
            lock.lock()
            let copy = data
            lock.unlock()
            return String(data: copy, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    private final class NoRedirectTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let noRedirectDelegate = NoRedirectTaskDelegate()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stderrPipe: Pipe?
    private var portFileURL: URL?
    private var serviceURL: URL?
    private var jsPluginRootURL: URL?
    private var startTask: Task<Void, Never>?
    private var activeImportTasks: [String: Task<Void, Never>] = [:]
    private var activeHttpTasks: [String: Task<Void, Never>] = [:]
    private var hostURLSession: URLSession?

    private var activeHostURLSession: URLSession {
        if let existing = hostURLSession { return existing }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        let created = URLSession(configuration: cfg)
        hostURLSession = created
        return created
    }

    deinit {
        if let p = process, p.isRunning { p.terminate() }
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        try? stderrPipe?.fileHandleForReading.close()
        try? stdinPipe?.fileHandleForWriting.close()
        if let pf = portFileURL { try? FileManager.default.removeItem(at: pf) }
        hostURLSession?.invalidateAndCancel()
    }

    init(
        config: MediaSourceConfig,
        libraryRoot: URL?,
        pluginsDataRoot: URL,
        initialQuery: String?,
        onSongImported: @escaping (LibrarySong) -> Void
    ) {
        self.config = config
        self.libraryRoot = libraryRoot
        self.pluginsDataRoot = pluginsDataRoot
        let q = initialQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.initialQuery = q.isEmpty ? nil : q
        self.onSongImported = onSongImported
        super.init()
    }

    lazy var webView: WKWebView = {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let content = cfg.userContentController
        let bridge = MessageBridge(owner: self)
        content.add(bridge, contentWorld: .page, name: "ktakePluginImport")
        content.add(bridge, contentWorld: .page, name: "ktakeHostHttp")
        content.add(bridge, contentWorld: .page, name: "ktakeHostStorage")
        content.add(bridge, contentWorld: .page, name: "ktakeHostToast")
        content.addUserScript(WKUserScript(
            source: Self.bridgeScript(pluginId: config.id.uuidString, initialQuery: initialQuery),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = self
        return view
    }()

    func start() {
        stopProcessOnly()
        startTask?.cancel()
        pageError = nil
        errorMessage = nil

        let cleanLocalPath: (String) -> String = { raw in
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
                s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return (s as NSString).expandingTildeInPath
        }

        if config.kind == .jsWeb {
            starting = true
            let rawPath = cleanLocalPath(config.baseURL)
            let htmlURL = URL(fileURLWithPath: rawPath).standardizedFileURL
            guard !rawPath.isEmpty, FileManager.default.fileExists(atPath: htmlURL.path) else {
                starting = false
                let msg = "找不到 JS 插件入口页面：\(rawPath.isEmpty ? "路径为空" : rawPath)"
                pageError = msg
                errorMessage = msg
                return
            }
            let dir = htmlURL.deletingLastPathComponent()
            let rootCandidate = dir.lastPathComponent.lowercased() == "web" ? dir.deletingLastPathComponent() : dir
            jsPluginRootURL = rootCandidate.standardizedFileURL
            serviceURL = htmlURL
            starting = false
            status = "已加载通用 JS 插件界面，可在页面内直接添加曲目至 KTake 曲库。"
            webView.loadFileURL(htmlURL, allowingReadAccessTo: rootCandidate.standardizedFileURL)
            return
        }

        starting = true

        let exePath = cleanLocalPath(config.baseURL)
        let secret = config.secret
        let dataDir = pluginsDataRoot
            .appendingPathComponent(config.id.uuidString, isDirectory: true)
        let query = initialQuery

        startTask = Task {
            do {
                guard !exePath.isEmpty, FileManager.default.isExecutableFile(atPath: exePath) else {
                    throw AppFailure(message: "找不到可执行的 Web 界面插件：\(exePath.isEmpty ? "路径为空" : exePath)")
                }
                try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

                let portFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ktake-webplugin-port-\(UUID().uuidString).txt")
                try? FileManager.default.removeItem(at: portFile)
                self.portFileURL = portFile

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: exePath)
                proc.arguments = ["--serve-web", "--port", "0", "--port-file", portFile.path]
                proc.currentDirectoryURL = dataDir

                var env = ProcessInfo.processInfo.environment
                let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(basePath)"
                env["KTAKE_PLUGIN_PORT_FILE"] = portFile.path
                env["KTAKE_PLUGIN_DATA_DIR"] = dataDir.path
                if !secret.isEmpty { env["KTAKE_PLUGIN_SECRET"] = secret }
                proc.environment = env

                let inPipe = Pipe()
                let errPipe = Pipe()
                let errTail = StderrTailBuffer()
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        errTail.append(chunk)
                    }
                }
                proc.standardInput = inPipe
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = errPipe

                try Task.checkCancellation()
                try proc.run()
                self.process = proc
                self.stdinPipe = inPipe
                self.stderrPipe = errPipe

                let targetURL = try await Self.waitForLoopbackURL(
                    portFile: portFile,
                    process: proc,
                    errTail: errTail,
                    timeoutSeconds: 12.0
                )
                guard !Task.isCancelled else {
                    self.stopProcessOnly()
                    return
                }
                self.serviceURL = targetURL

                var finalURL = targetURL
                if let query, !query.isEmpty,
                   var comps = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
                    var items = comps.queryItems ?? []
                    items.append(URLQueryItem(name: "ktake_q", value: query))
                    comps.queryItems = items
                    if let u = comps.url { finalURL = u }
                }

                self.starting = false
                self.webView.load(URLRequest(url: finalURL, timeoutInterval: 30))
            } catch {
                self.stopProcessOnly()
                guard !Task.isCancelled else { return }
                self.starting = false
                self.pageError = error.localizedDescription
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func reload() {
        if let url = webView.url, isAllowedServiceOrigin(url) {
            webView.reload()
        } else {
            start()
        }
    }

    func close() {
        startTask?.cancel()
        startTask = nil
        for t in activeImportTasks.values { t.cancel() }
        activeImportTasks.removeAll()
        for t in activeHttpTasks.values { t.cancel() }
        activeHttpTasks.removeAll()
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        stopProcessOnly()
        hostURLSession?.invalidateAndCancel()
        hostURLSession = nil
    }

    private func stopProcessOnly() {
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        try? stderrPipe?.fileHandleForReading.close()
        stderrPipe = nil
        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil
        if let p = process {
            if p.isRunning { p.terminate() }
            process = nil
        }
        if let pf = portFileURL {
            try? FileManager.default.removeItem(at: pf)
            portFileURL = nil
        }
        serviceURL = nil
    }

    private static func waitForLoopbackURL(
        portFile: URL,
        process: Process,
        errTail: StderrTailBuffer,
        timeoutSeconds: Double
    ) async throws -> URL {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            if let raw = try? String(contentsOf: portFile, encoding: .utf8) {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    if let port = Int(text), port > 0 && port <= 65535,
                       let u = URL(string: "http://127.0.0.1:\(port)/") {
                        return u
                    }
                    if let u = URL(string: text),
                       let scheme = u.scheme?.lowercased(), scheme == "http",
                       let host = u.host?.lowercased(), host == "127.0.0.1" || host == "localhost" {
                        return u
                    }
                }
            }
            if !process.isRunning {
                let errMsg = errTail.text()
                throw AppFailure(message: errMsg.isEmpty
                    ? "插件本地 Web 服务提前退出（code \(process.terminationStatus)）。"
                    : "插件启动失败：\(errMsg)")
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        throw AppFailure(message: "等待插件本地 Web 服务就绪超时（> \(Int(timeoutSeconds))s）。")
    }

    private func isAllowedServiceOrigin(_ url: URL) -> Bool {
        if config.kind == .jsWeb {
            guard url.isFileURL, let root = jsPluginRootURL else { return false }
            let path = url.standardizedFileURL.path
            return path == root.path || path.hasPrefix(root.path + "/")
        }
        guard let svc = serviceURL else { return false }
        return url.scheme == svc.scheme && url.host == svc.host && url.port == svc.port
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "about" || navigationAction.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
            return
        }
        if isAllowedServiceOrigin(url) {
            if navigationAction.targetFrame == nil {
                decisionHandler(.cancel)
                if navigationAction.navigationType == .linkActivated {
                    webView.load(navigationAction.request)
                }
            } else {
                decisionHandler(.allow)
            }
            return
        }
        decisionHandler(.cancel)
        if navigationAction.navigationType == .linkActivated,
           let sch = url.scheme?.lowercased(), sch == "http" || sch == "https" {
            NSWorkspace.shared.open(url)
        }
    }

    fileprivate func handleBridgeImport(reqId: String, payload: [String: Any]) {
        guard let currentURL = webView.url, isAllowedServiceOrigin(currentURL) else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "仅允许本地插件同源页面调用导入接口"])
            return
        }
        guard let libraryRoot else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "本地曲库目录尚未就绪"])
            return
        }
        let title = ((payload["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        importing = true
        errorMessage = nil
        status = "正在导入「\(title.isEmpty ? "插件曲目" : title)」到曲库…"

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeImportTasks[reqId] = nil
                self.importing = !self.activeImportTasks.isEmpty
            }
            do {
                let song = try await MediaSourceClient.shared.importTrackFromWebPlugin(
                    payload: payload,
                    to: libraryRoot
                )
                let hasLyrics = song.lyrics != nil
                let hasCover = (song.artwork?.isEmpty == false)
                self.status = "已加入曲库：\(song.displayName)\(hasCover ? " · 已附封面" : "")\(hasLyrics ? " · 已匹配同步歌词" : "")"
                self.onSongImported(song)
                self.sendBridgeReply(reqId: reqId, result: [
                    "ok": true,
                    "title": song.title,
                    "artist": song.artist,
                    "hasLyrics": hasLyrics,
                    "hasCover": hasCover
                ])
            } catch {
                self.errorMessage = "导入失败：\(error.localizedDescription)"
                self.sendBridgeReply(reqId: reqId, result: [
                    "ok": false,
                    "error": error.localizedDescription
                ])
            }
        }
        activeImportTasks[reqId] = task
    }

    private var pluginStorageFileURL: URL {
        let dir = pluginsDataRoot.appendingPathComponent(config.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("storage.json")
    }

    private func loadPluginStorageDict() -> [String: String] {
        guard let data = try? Data(contentsOf: pluginStorageFileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func savePluginStorageDict(_ dict: [String: String]) {
        if let data = try? JSONEncoder().encode(dict) {
            try? data.write(to: pluginStorageFileURL, options: .atomic)
        }
    }

    fileprivate func handleBridgeStorage(reqId: String, payload: [String: Any]) {
        guard let currentURL = webView.url, isAllowedServiceOrigin(currentURL) else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "仅允许已安装本地插件页面调用存储接口"])
            return
        }
        let op = ((payload["op"] as? String) ?? "").lowercased()
        let key = (payload["key"] as? String) ?? ""
        var store = loadPluginStorageDict()
        switch op {
        case "get":
            if let v = store[key] {
                sendBridgeReply(reqId: reqId, result: ["ok": true, "value": v])
            } else {
                sendBridgeReply(reqId: reqId, result: ["ok": true, "value": NSNull()])
            }
        case "set":
            guard !key.isEmpty, key.count <= 256 else {
                sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "无效的 key"])
                return
            }
            if let v = payload["value"] as? String {
                store[key] = v
                savePluginStorageDict(store)
                sendBridgeReply(reqId: reqId, result: ["ok": true])
            } else {
                sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "value 必须为字符串"])
            }
        case "remove":
            store.removeValue(forKey: key)
            savePluginStorageDict(store)
            sendBridgeReply(reqId: reqId, result: ["ok": true])
        case "keys":
            sendBridgeReply(reqId: reqId, result: ["ok": true, "keys": Array(store.keys).sorted()])
        default:
            sendBridgeReply(reqId: reqId, result: ["ok": false, "error": "未知存储操作"])
        }
    }

    fileprivate func handleBridgeHttp(reqId: String, payload: [String: Any]) {
        guard let currentURL = webView.url, isAllowedServiceOrigin(currentURL) else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "status": 0, "error": "仅允许已安装本地插件页面调用网络接口"])
            return
        }
        let rawURL = ((payload["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "status": 0, "error": "仅允许合法的 http:// 或 https:// 地址"])
            return
        }
        let method = ((payload["method"] as? String) ?? "GET").uppercased()
        let allowedMethods: Set<String> = ["GET", "POST", "PUT", "DELETE", "HEAD", "PATCH"]
        guard allowedMethods.contains(method) else {
            sendBridgeReply(reqId: reqId, result: ["ok": false, "status": 0, "error": "不支持的 HTTP 方法：\(method)"])
            return
        }
        let timeoutSec = max(2.0, min(45.0, ((payload["timeoutMs"] as? Double) ?? 15000.0) / 1000.0))
        let followRedirects = (payload["followRedirects"] as? Bool) ?? true
        let responseType = ((payload["responseType"] as? String) ?? "text").lowercased()
        let headers: [String: String] = {
            guard let dict = payload["headers"] as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in dict {
                if let s = v as? String { out[k] = s }
                else if let n = v as? NSNumber { out[k] = n.stringValue }
            }
            return out
        }()
        let bodyString = payload["body"] as? String
        let bodyBase64 = payload["bodyBase64"] as? String

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.activeHttpTasks[reqId] = nil }
            do {
                var req = URLRequest(url: url, timeoutInterval: timeoutSec)
                req.httpMethod = method
                for (k, v) in headers {
                    req.setValue(v, forHTTPHeaderField: k)
                }
                if let b64 = bodyBase64, let d = Data(base64Encoded: b64) {
                    req.httpBody = d
                } else if let bs = bodyString {
                    req.httpBody = Data(bs.utf8)
                }
                let (data, resp): (Data, URLResponse)
                if followRedirects {
                    (data, resp) = try await self.activeHostURLSession.data(for: req)
                } else {
                    (data, resp) = try await self.activeHostURLSession.data(for: req, delegate: Self.noRedirectDelegate)
                }
                guard data.count <= 24 * 1024 * 1024 else {
                    self.sendBridgeReply(reqId: reqId, result: ["ok": false, "status": 0, "error": "响应体过大（超过 24 MB）"])
                    return
                }
                let http = resp as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                var respHeaders: [String: String] = [:]
                if let all = http?.allHeaderFields {
                    for (hk, hv) in all {
                        respHeaders[String(describing: hk).lowercased()] = String(describing: hv)
                    }
                }
                var out: [String: Any] = [
                    "ok": (200..<300).contains(status),
                    "status": status,
                    "finalUrl": resp.url?.absoluteString ?? rawURL,
                    "headers": respHeaders
                ]
                if responseType == "base64" {
                    out["base64"] = data.base64EncodedString()
                } else {
                    out["text"] = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                }
                self.sendBridgeReply(reqId: reqId, result: out)
            } catch {
                self.sendBridgeReply(reqId: reqId, result: [
                    "ok": false,
                    "status": 0,
                    "error": error.localizedDescription
                ])
            }
        }
        activeHttpTasks[reqId] = task
    }

    fileprivate func handleBridgeToast(message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        status = trimmed
    }

    private func sendBridgeReply(reqId: String, result: [String: Any]) {
        let packet: [String: Any] = ["reqId": reqId, "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: packet),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__ktakePluginResolve && window.__ktakePluginResolve(\(json));")
    }

    private static func bridgeScript(pluginId: String, initialQuery: String?) -> String {
        let qJSON: String
        if let q = initialQuery, let d = try? JSONSerialization.data(withJSONObject: [q]),
           let s = String(data: d, encoding: .utf8) {
            qJSON = "(\(s))[0]"
        } else {
            qJSON = "null"
        }
        let pidJSON: String
        if let d = try? JSONSerialization.data(withJSONObject: [pluginId]),
           let s = String(data: d, encoding: .utf8) {
            pidJSON = "(\(s))[0]"
        } else {
            pidJSON = "\"\""
        }
        return """
        (() => {
            if (window.ktakeHost) return;
            let seq = 0;
            const pending = new Map();
            window.__ktakePluginResolve = (packet) => {
                if (!packet || !packet.reqId) return;
                const entry = pending.get(packet.reqId);
                if (!entry) return;
                pending.delete(packet.reqId);
                entry.resolve(packet.result || { ok: false, error: 'empty response' });
            };
            const post = (handler, payload) => new Promise((resolve, reject) => {
                const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[handler];
                if (!h) { reject(new Error('KTake bridge unavailable: ' + handler)); return; }
                const reqId = String(++seq);
                pending.set(reqId, { resolve, reject });
                h.postMessage({ reqId, payload: payload || {} });
            });
            const host = Object.freeze({
                version: '1.4',
                platform: 'macos',
                pluginId: \(pidJSON),
                initialQuery: \(qJSON),
                importTrack(payload) {
                    return post('ktakePluginImport', payload || {});
                },
                httpRequest(options) {
                    return post('ktakeHostHttp', options || {});
                },
                storage: Object.freeze({
                    async get(key) { const r = await post('ktakeHostStorage', { op: 'get', key: String(key || '') }); return r && r.ok ? (r.value ?? null) : null; },
                    async set(key, value) { const r = await post('ktakeHostStorage', { op: 'set', key: String(key || ''), value: String(value ?? '') }); return Boolean(r && r.ok); },
                    async remove(key) { const r = await post('ktakeHostStorage', { op: 'remove', key: String(key || '') }); return Boolean(r && r.ok); },
                    async keys() { const r = await post('ktakeHostStorage', { op: 'keys' }); return (r && r.ok && Array.isArray(r.keys)) ? r.keys : []; }
                }),
                toast(message) {
                    const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ktakeHostToast;
                    if (h) h.postMessage({ message: String(message || '') });
                }
            });
            window.ktakeHost = host;
            window.ktakePlugin = host;
        })();
        """
    }

    private final class MessageBridge: NSObject, WKScriptMessageHandler {
        weak var owner: LocalWebPluginController?
        init(owner: LocalWebPluginController) { self.owner = owner }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "ktakeHostToast",
               let dict = message.body as? [String: Any],
               let msg = dict["message"] as? String {
                Task { @MainActor [weak self] in self?.owner?.handleBridgeToast(message: msg) }
                return
            }
            guard let dict = message.body as? [String: Any],
                  let reqId = dict["reqId"] as? String,
                  let payload = dict["payload"] as? [String: Any] else { return }
            Task { @MainActor [weak self] in
                switch message.name {
                case "ktakePluginImport":
                    self?.owner?.handleBridgeImport(reqId: reqId, payload: payload)
                case "ktakeHostHttp":
                    self?.owner?.handleBridgeHttp(reqId: reqId, payload: payload)
                case "ktakeHostStorage":
                    self?.owner?.handleBridgeStorage(reqId: reqId, payload: payload)
                default:
                    break
                }
            }
        }
    }
}

struct LocalWebPluginSheet: View {
    @ObservedObject var model: SessionModel
    let config: MediaSourceConfig
    let initialQuery: String?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller: LocalWebPluginController

    private let successGreen = Color(red: 0.34, green: 0.87, blue: 0.62)

    init(model: SessionModel, config: MediaSourceConfig, initialQuery: String? = nil) {
        self.model = model
        self.config = config
        self.initialQuery = initialQuery
        _controller = StateObject(wrappedValue: LocalWebPluginController(
            config: config,
            libraryRoot: SongLibrary.userRoot,
            pluginsDataRoot: model.pluginsDataDirectory,
            initialQuery: initialQuery,
            onSongImported: { song in
                model.mediaSourceSongAdded(song)
            }
        ))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: "globe")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(StudioTheme.accent)
                    Text(config.name)
                        .font(.system(size: 15, weight: .bold))
                    Text(L("Web 界面插件"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(StudioTheme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(StudioTheme.accent.opacity(0.14), in: Capsule())
                }
                Spacer()
                Button(L("刷新")) { controller.reload() }
                Button(L("关闭")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(StudioTheme.chrome)

            Divider().overlay(StudioTheme.separator)

            ZStack {
                LocalPluginWKWebView(webView: controller.webView)
                    .background(StudioTheme.canvas)

                if let err = controller.pageError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(StudioTheme.live)
                        Text(err)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                        Button(L("重试启动")) { controller.start() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(22)
                    .background(StudioTheme.chrome, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if controller.starting {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L("正在启动插件界面「\(config.name)」…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .background(StudioTheme.chrome, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(StudioTheme.separator)

            HStack(spacing: 9) {
                if controller.importing {
                    ProgressView().controlSize(.small)
                } else if controller.errorMessage != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioTheme.live)
                } else if controller.status.hasPrefix("已加入曲库") {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(successGreen)
                }
                Text(controller.errorMessage ?? controller.status)
                    .font(.callout)
                    .foregroundStyle(controller.errorMessage != nil ? StudioTheme.live : .secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(StudioTheme.chrome)
        }
        .background(StudioTheme.canvas)
        .frame(minWidth: 940, idealWidth: 1080, minHeight: 640, idealHeight: 760)
        .studioSheet()
        .onAppear {
            model.activeLocalWebPlugin = controller
            controller.start()
        }
        .onDisappear {
            if model.activeLocalWebPlugin === controller {
                model.activeLocalWebPlugin = nil
            }
            controller.close()
        }
    }
}

private struct LocalPluginWKWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
