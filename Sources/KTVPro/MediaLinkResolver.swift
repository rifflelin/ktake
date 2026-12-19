import AVFoundation
import Foundation

enum MediaResolverKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "none"
    case localCLI = "local_cli"
    case http = "http"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "仅直链媒体（默认）"
        case .localCLI: return "本地命令行解析插件"
        case .http: return "HTTP 解析服务（/v1/resolve-url）"
        }
    }
}

struct MediaResolverPlugin: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var kind: MediaResolverKind
    var enabled: Bool = true
    var domains: [String] = []
    var cliPath: String = ""
    var httpBaseURL: String = ""
    var httpBearerToken: String = ""

    var normalizedDomains: [String] {
        domains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    var domainsSummary: String {
        let list = normalizedDomains
        return list.isEmpty ? "通用兜底（全部非直链）" : list.joined(separator: ", ")
    }

    var endpointSummary: String {
        switch kind {
        case .http: return httpBaseURL
        case .localCLI: return cliPath
        case .none: return "仅直链"
        }
    }

    func matches(host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !h.isEmpty else { return false }
        for raw in normalizedDomains {
            let pattern = raw.hasPrefix("*.") ? String(raw.dropFirst(2)) : raw
            guard !pattern.isEmpty else { continue }
            if h == pattern || h.hasSuffix("." + pattern) {
                return true
            }
        }
        return false
    }

    var asLegacyConfig: MediaResolverConfig {
        MediaResolverConfig(kind: kind, cliPath: cliPath, httpBaseURL: httpBaseURL, httpBearerToken: httpBearerToken)
    }
}

struct MediaResolverConfig: Codable, Equatable, Sendable {
    var kind: MediaResolverKind = .none
    var cliPath: String = ""
    var httpBaseURL: String = ""
    var httpBearerToken: String = ""

    static let empty = MediaResolverConfig()
}

@MainActor
final class MediaLinkResolverStore: ObservableObject {
    private static let legacyDefaultsKey = "ktake.mediaLinkResolver.v1"
    private static let pluginsDefaultsKey = "ktake.mediaLinkResolvers.v2"

    /// Strictly empty by default — zero bundled third-party plugins.
    @Published var plugins: [MediaResolverPlugin] = [] {
        didSet { persist() }
    }

    /// Legacy single-resolver binding kept in sync with the first enabled/available plugin for compatibility.
    var config: MediaResolverConfig {
        get {
            if let active = plugins.first(where: { $0.enabled && $0.kind != .none }) {
                return active.asLegacyConfig
            }
            return .empty
        }
        set {
            if newValue.kind == .none {
                for i in plugins.indices { plugins[i].enabled = false }
                return
            }
            let endpoint = newValue.kind == .http ? newValue.httpBaseURL : newValue.cliPath
            if let idx = plugins.firstIndex(where: {
                $0.kind == newValue.kind &&
                (($0.kind == .http && $0.httpBaseURL == endpoint) || ($0.kind == .localCLI && $0.cliPath == endpoint))
            }) {
                plugins[idx].enabled = true
                plugins[idx].httpBearerToken = newValue.httpBearerToken
            } else {
                plugins.append(MediaResolverPlugin(
                    name: newValue.kind == .http ? "自定义 HTTP 解析插件" : "自定义命令行解析插件",
                    kind: newValue.kind,
                    enabled: true,
                    domains: [],
                    cliPath: newValue.cliPath,
                    httpBaseURL: newValue.httpBaseURL,
                    httpBearerToken: newValue.httpBearerToken
                ))
            }
        }
    }

    var enabledPlugins: [MediaResolverPlugin] {
        plugins.filter { $0.enabled && $0.kind != .none }
    }

    var hasActiveResolver: Bool {
        !enabledPlugins.isEmpty
    }

    init() {
        if let data = QAEnvironment.defaults.data(forKey: Self.pluginsDefaultsKey),
           let decoded = try? JSONDecoder().decode([MediaResolverPlugin].self, from: data) {
            self.plugins = decoded
        } else if let data = QAEnvironment.defaults.data(forKey: Self.legacyDefaultsKey),
                  let legacy = try? JSONDecoder().decode(MediaResolverConfig.self, from: data),
                  legacy.kind != .none {
            self.plugins = [MediaResolverPlugin(
                name: legacy.kind == .http ? "自定义 HTTP 解析插件" : "自定义命令行解析插件",
                kind: legacy.kind,
                enabled: true,
                domains: [],
                cliPath: legacy.cliPath,
                httpBaseURL: legacy.httpBaseURL,
                httpBearerToken: legacy.httpBearerToken
            )]
            persist()
        } else {
            self.plugins = []
        }
    }

    func save(_ plugin: MediaResolverPlugin) {
        if let idx = plugins.firstIndex(where: { $0.id == plugin.id }) {
            plugins[idx] = plugin
        } else {
            plugins.append(plugin)
        }
    }

    func remove(id: UUID) {
        plugins.removeAll { $0.id == id }
    }

    func toggle(id: UUID) {
        if let idx = plugins.firstIndex(where: { $0.id == id }) {
            plugins[idx].enabled.toggle()
        }
    }

    func matchingPlugin(for url: URL) -> MediaResolverPlugin? {
        MediaLinkResolverService.matchPlugin(for: url, in: plugins)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(plugins) {
            QAEnvironment.defaults.set(data, forKey: Self.pluginsDefaultsKey)
        }
    }
}

struct ResolvedMediaLink: Sendable {
    var title: String
    var artist: String
    var audioPath: String?
    var videoPath: String?
    var audioURL: URL?
    var videoURL: URL?
    var headers: [String: String]
    var lrcText: String?
    var lrcURL: URL?
    var durationSec: Double
}

enum MediaLinkResolverService {
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "ts"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "wav", "ogg", "aac", "opus", "aiff", "caf"]

    static func extractFirstHTTPURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = URL(string: trimmed),
           let scheme = direct.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           direct.host != nil {
            return direct
        }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for match in detector.matches(in: trimmed, options: [], range: range) {
            if let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               url.host != nil {
                return url
            }
        }
        return nil
    }

    static func classifyDirectExtension(_ url: URL) -> (isDirect: Bool, isVideo: Bool) {
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext) { return (true, true) }
        if audioExtensions.contains(ext) { return (true, false) }
        return (false, false)
    }

    static func probeDirectMedia(_ url: URL) async -> (isDirect: Bool, isVideo: Bool, suggestedName: String?) {
        let byExt = classifyDirectExtension(url)
        if byExt.isDirect {
            let name = url.deletingPathExtension().lastPathComponent.removingPercentEncoding
            return (true, byExt.isVideo, name)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 8
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse,
           (200...399).contains(http.statusCode) {
            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let suggested = http.suggestedFilename?.replacingOccurrences(of: #"\.[^.]+$"#, with: "", options: .regularExpression)
            if ct.hasPrefix("video/") { return (true, true, suggested) }
            if ct.hasPrefix("audio/") { return (true, false, suggested) }
        }
        return (false, false, nil)
    }

    static func matchPlugin(for url: URL, in plugins: [MediaResolverPlugin]) -> MediaResolverPlugin? {
        let active = plugins.filter { $0.enabled && $0.kind != .none }
        let host = (url.host ?? "").lowercased()
        if !host.isEmpty,
           let domainHit = active.first(where: { !$0.normalizedDomains.isEmpty && $0.matches(host: host) }) {
            return domainHit
        }
        return active.first(where: { $0.normalizedDomains.isEmpty })
    }

    static func resolve(
        rawInput: String,
        plugins: [MediaResolverPlugin],
        stagingDir: URL,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> ResolvedMediaLink {
        guard let url = extractFirstHTTPURL(from: rawInput) else {
            throw AppFailure(message: "请输入有效的 http:// 或 https:// 媒体链接。")
        }

        onStatus("正在检测链接类型…")
        let probe = await probeDirectMedia(url)
        if probe.isDirect {
            let rawTitle = (probe.suggestedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = rawTitle.isEmpty ? "网络媒体" : rawTitle
            return ResolvedMediaLink(
                title: fallback,
                artist: "",
                audioPath: nil,
                videoPath: nil,
                audioURL: probe.isVideo ? nil : url,
                videoURL: probe.isVideo ? url : nil,
                headers: [:],
                lrcText: nil,
                lrcURL: nil,
                durationSec: 0
            )
        }

        guard let plugin = matchPlugin(for: url, in: plugins) else {
            throw AppFailure(message: "该链接不是直接媒体文件地址，且未命中已启用的解析插件。请粘贴 .mp4 / .mp3 / .flac 等直链，或前往「插件管理」添加对应域名的外部解析插件。")
        }

        switch plugin.kind {
        case .none:
            throw AppFailure(message: "该链接不是直接媒体文件地址。")
        case .http:
            onStatus("正在通过插件「\(plugin.name)」解析链接…")
            return try await resolveViaHTTP(targetURL: url, config: plugin.asLegacyConfig)
        case .localCLI:
            onStatus("正在通过插件「\(plugin.name)」解析链接…")
            return try await resolveViaLocalCLI(targetURL: url, config: plugin.asLegacyConfig, stagingDir: stagingDir)
        }
    }

    static func resolve(
        rawInput: String,
        config: MediaResolverConfig,
        stagingDir: URL,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> ResolvedMediaLink {
        let list: [MediaResolverPlugin] = config.kind == .none ? [] : [
            MediaResolverPlugin(
                name: config.kind.label,
                kind: config.kind,
                enabled: true,
                domains: [],
                cliPath: config.cliPath,
                httpBaseURL: config.httpBaseURL,
                httpBearerToken: config.httpBearerToken
            )
        ]
        return try await resolve(rawInput: rawInput, plugins: list, stagingDir: stagingDir, onStatus: onStatus)
    }

    private struct HTTPResolvePayload: Decodable {
        let title: String?
        let artist: String?
        let audioPath: String?
        let videoPath: String?
        let audioUrl: String?
        let videoUrl: String?
        let url: String?
        let headers: [String: String]?
        let lrcText: String?
        let lrc: String?
        let lrcUrl: String?
        let durationSec: Double?
    }

    private static func resolveViaHTTP(targetURL: URL, config: MediaResolverConfig) async throws -> ResolvedMediaLink {
        let base = config.httpBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/v1/resolve-url"),
              let scheme = endpoint.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw AppFailure(message: "请先填写有效的自定义 HTTP 解析服务地址（例如 http://127.0.0.1:8787）。")
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = config.httpBearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["url": targetURL.absoluteString])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AppFailure(message: "外部 HTTP 解析服务未返回有效响应。")
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AppFailure(message: "外部解析服务返回 HTTP \(http.statusCode)\(detail.isEmpty ? "" : "：\(detail.prefix(140))")")
        }
        return try parseResolvedJSON(data: data, fallbackURL: targetURL)
    }

    private static func resolveViaLocalCLI(
        targetURL: URL,
        config: MediaResolverConfig,
        stagingDir: URL
    ) async throws -> ResolvedMediaLink {
        let exe = config.cliPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !exe.isEmpty, FileManager.default.isExecutableFile(atPath: exe) else {
            throw AppFailure(message: "找不到可执行的本地解析插件，请在下方重新选择文件并确保具有执行权限（chmod +x）。")
        }
        let targetStr = targetURL.absoluteString
        let outDirPath = stagingDir.path

        let (stdoutData, stderrText, exitCode) = try await Task.detached(priority: .userInitiated) { () -> (Data, String, Int32) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: exe)
            proc.arguments = ["--resolve", targetStr]
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            let extraPaths = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
            let pathParts = existingPath.split(separator: ":").map(String.init)
            let mergedPath = (extraPaths.filter { !pathParts.contains($0) } + pathParts).joined(separator: ":")
            env["PATH"] = mergedPath
            env["KTAKE_RESOLVE_URL"] = targetStr
            env["KTAKE_OUTPUT_DIR"] = outDirPath
            proc.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            try proc.run()
            if let payload = try? JSONSerialization.data(withJSONObject: ["url": targetStr, "outputDir": outDirPath]) {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: payload)
                try? stdinPipe.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
            }
            try? stdinPipe.fileHandleForWriting.close()

            // Drain stdout & stderr concurrently so plugins emitting >64 KB never deadlock the OS pipe buffer.
            let outGroup = DispatchGroup()
            let outLock = NSLock()
            var outBuf = Data()
            var errBuf = Data()
            outGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let d = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                outLock.lock(); outBuf = d; outLock.unlock()
                outGroup.leave()
            }
            outGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let d = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                outLock.lock(); errBuf = d; outLock.unlock()
                outGroup.leave()
            }

            let deadline = Date().addingTimeInterval(90)
            while proc.isRunning && Date() < deadline {
                if Task.isCancelled {
                    proc.terminate()
                    throw CancellationError()
                }
                Thread.sleep(forTimeInterval: 0.08)
            }
            if proc.isRunning {
                proc.terminate()
                throw AppFailure(message: "本地解析插件执行超时（> 90 秒）。")
            }
            proc.waitUntilExit()
            _ = outGroup.wait(timeout: .now() + 2.0)
            outLock.lock()
            let out = outBuf
            let err = errBuf
            outLock.unlock()
            return (out, String(data: err, encoding: .utf8) ?? "", proc.terminationStatus)
        }.value

        guard exitCode == 0 else {
            let tail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200)
            throw AppFailure(message: "本地解析插件退出异常（code \(exitCode)）\(tail.isEmpty ? "" : "：\(tail)")")
        }
        guard let jsonData = extractLastJSONObject(from: stdoutData) else {
            throw AppFailure(message: "本地解析插件未输出符合 KTake Resolver Protocol 的 JSON 结果。")
        }
        return try parseResolvedJSON(data: jsonData, fallbackURL: targetURL)
    }

    static func extractLastJSONObject(from data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let d = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: d)) is [String: Any] {
            return d
        }
        for line in trimmed.split(whereSeparator: \.isNewline).reversed() {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("{"), s.hasSuffix("}"),
               let d = s.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: d)) is [String: Any] {
                return d
            }
        }
        return nil
    }

    private static func parseResolvedJSON(data: Data, fallbackURL: URL) throws -> ResolvedMediaLink {
        let decoded = try JSONDecoder().decode(HTTPResolvePayload.self, from: data)
        let audioURL = safeHTTPURL(decoded.audioUrl) ?? safeHTTPURL(decoded.url)
        let videoURL = safeHTTPURL(decoded.videoUrl)
        let lrcURL = safeHTTPURL(decoded.lrcUrl)
        let audioPath = validLocalFilePath(decoded.audioPath)
        let videoPath = validLocalFilePath(decoded.videoPath)

        guard audioPath != nil || videoPath != nil || audioURL != nil || videoURL != nil else {
            throw AppFailure(message: "解析结果缺少可用的音视频文件或直链地址。")
        }

        let cleanTitle = (decoded.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = fallbackURL.deletingPathExtension().lastPathComponent
        return ResolvedMediaLink(
            title: cleanTitle.isEmpty ? (fallbackTitle.isEmpty ? "外部链接曲目" : fallbackTitle) : cleanTitle,
            artist: (decoded.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            audioPath: audioPath,
            videoPath: videoPath,
            audioURL: audioURL,
            videoURL: videoURL,
            headers: decoded.headers ?? [:],
            lrcText: decoded.lrcText ?? decoded.lrc,
            lrcURL: lrcURL,
            durationSec: decoded.durationSec ?? 0
        )
    }

    private static func safeHTTPURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let u = URL(string: raw),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return u
    }

    private static func validLocalFilePath(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: raw, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return raw
    }

    static func downloadFile(
        from url: URL,
        headers: [String: String],
        to destination: URL
    ) async throws -> URL {
        // RFC 9110 Range-chunked parallel download (1 MB chunks, up to 4 concurrent):
        // avoids per-connection CDN throttling on un-ranged full-file GETs while cleanly
        // falling back to standard single-GET when upstream returns 200 OK without Content-Range.
        let chunkSize: Int64 = 1_048_576
        var probeReq = URLRequest(url: url)
        probeReq.timeoutInterval = 45
        for (k, v) in headers { probeReq.setValue(v, forHTTPHeaderField: k) }
        probeReq.setValue("bytes=0-\(chunkSize - 1)", forHTTPHeaderField: "Range")

        let (firstData, firstResp) = try await URLSession.shared.data(for: probeReq)
        guard let http = firstResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (firstResp as? HTTPURLResponse)?.statusCode ?? -1
            throw AppFailure(message: "下载媒体流失败（HTTP \(code)）。")
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }

        // Non-Range server (200 OK) or entire file already fit inside chunk 0
        let totalFromCR = parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range"))
        guard http.statusCode == 206, let totalBytes = totalFromCR, totalBytes > Int64(firstData.count) else {
            guard firstData.count >= 64 else {
                throw AppFailure(message: "下载到的媒体文件为空。")
            }
            try firstData.write(to: destination, options: .atomic)
            return destination
        }

        // Assemble remaining 1 MB ranges in parallel (max 4 concurrent connections)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writeLock = NSLock()
        let outHandle = try FileHandle(forWritingTo: destination)
        defer { try? outHandle.close() }
        try outHandle.write(contentsOf: firstData)

        var ranges: [(Int64, Int64)] = []
        var offset = Int64(firstData.count)
        while offset < totalBytes {
            let end = min(totalBytes - 1, offset + chunkSize - 1)
            ranges.append((offset, end))
            offset = end + 1
        }

        let maxConcurrency = 4
        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIdx = 0
            func scheduleOne() {
                guard nextIdx < ranges.count else { return }
                let (start, end) = ranges[nextIdx]
                nextIdx += 1
                group.addTask {
                    var lastErr: Error? = nil
                    for attempt in 0..<2 {
                        do {
                            var req = URLRequest(url: url)
                            req.timeoutInterval = 45
                            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                            req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                            let (data, resp) = try await URLSession.shared.data(for: req)
                            guard let h = resp as? HTTPURLResponse,
                                  (h.statusCode == 206 || (start == 0 && (200...299).contains(h.statusCode))),
                                  !data.isEmpty else {
                                let c = (resp as? HTTPURLResponse)?.statusCode ?? -1
                                throw AppFailure(message: "分片下载失败（HTTP \(c)）。")
                            }
                            try writeLock.withLock {
                                try outHandle.seek(toOffset: UInt64(start))
                                try outHandle.write(contentsOf: data)
                            }
                            return
                        } catch {
                            lastErr = error
                            if attempt == 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
                        }
                    }
                    throw lastErr ?? AppFailure(message: "分片下载失败。")
                }
            }
            for _ in 0..<min(maxConcurrency, ranges.count) { scheduleOne() }
            while try await group.next() != nil {
                scheduleOne()
            }
        }
        return destination
    }

    static func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let tail = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard tail != "*", let total = Int64(tail), total > 0 else { return nil }
        return total
    }

    static func extractM4AAudio(from videoURL: URL, to outputURL: URL) async throws {
        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else {
            throw AppFailure(message: "该视频不包含音轨。")
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AppFailure(message: "无法初始化音频导出会话。")
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        await exporter.export()
        if exporter.status != .completed {
            throw exporter.error ?? AppFailure(message: "从视频提取音轨失败。")
        }
    }
}


// MARK: - Unified Neutral Config Bundle (.ktake-source.json & ktake://import-config)

struct ImportedSourceConfigBundle: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let sources: [MediaSourceConfig]
    let resolvers: [MediaResolverPlugin]
    var archiveSourceURL: URL? = nil
    var archivePluginID: String? = nil
    var archiveVersion: String? = nil

    var resolver: MediaResolverConfig? { resolvers.first?.asLegacyConfig }

    var summaryText: String {
        var parts: [String] = []
        if let ver = archiveVersion, !ver.isEmpty {
            parts.append("通用插件压缩包（版本 \(ver)，将自动安装到本机 KTake 插件目录）")
        } else if archiveSourceURL != nil {
            parts.append("通用插件压缩包（将自动安装到本机 KTake 插件目录）")
        }
        if !sources.isEmpty {
            let names = sources.prefix(3).map(\.name).joined(separator: "、")
            parts.append("搜歌 / 曲库插件 ×\(sources.count)（\(names)\(sources.count > 3 ? "等" : "")）")
        }
        if !resolvers.isEmpty {
            let names = resolvers.prefix(3).map { "\($0.name)[\($0.domainsSummary)]" }.joined(separator: "、")
            parts.append("链接解析插件 ×\(resolvers.count)（\(names)\(resolvers.count > 3 ? "等" : "")）")
        }
        return parts.isEmpty ? "空配置包" : parts.joined(separator: "\n")
    }
}

enum SourceConfigBundleParser {
    private struct RawSource: Decodable {
        let name: String?
        let kind: String?
        let baseUrl: String?
        let baseURL: String?
        let cliPath: String?
        let username: String?
        let secret: String?
        let rootPath: String?
        let enabled: Bool?
        let domains: [String]?
    }

    private struct RawResolver: Decodable {
        let name: String?
        let kind: String?
        let enabled: Bool?
        let domains: [String]?
        let cliPath: String?
        let httpBaseUrl: String?
        let httpBaseURL: String?
        let httpBearerToken: String?
    }

    private struct RawBundle: Decodable {
        let schema: String?
        let name: String?
        let sources: [RawSource]?
        let resolvers: [RawResolver]?
        let resolver: RawResolver?
        // Fallback single-source / single-resolver top-level keys
        let kind: String?
        let baseUrl: String?
        let baseURL: String?
        let username: String?
        let secret: String?
        let rootPath: String?
        let domains: [String]?
        let cliPath: String?
        let httpBaseUrl: String?
        let httpBaseURL: String?
        let httpBearerToken: String?
    }

    static func parse(data: Data) throws -> ImportedSourceConfigBundle {
        let raw = try JSONDecoder().decode(RawBundle.self, from: data)
        var parsedSources: [MediaSourceConfig] = []

        func appendSource(_ s: RawSource) {
            let kind = MediaSourceKind(rawValue: (s.kind ?? "webdav").lowercased()) ?? .webdav
            let name = (s.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if kind.isLocalPath {
                let path = (s.cliPath ?? s.baseUrl ?? s.baseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty else { return }
                parsedSources.append(MediaSourceConfig(
                    name: name.isEmpty ? kind.shortName : name,
                    kind: kind,
                    baseURL: path,
                    username: "",
                    secret: s.secret ?? "",
                    rootPath: "/",
                    enabled: s.enabled ?? true,
                    domains: s.domains ?? []
                ))
                return
            }
            let base = (s.baseUrl ?? s.baseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let u = URL(string: base),
                  let sch = u.scheme?.lowercased(), sch == "http" || sch == "https",
                  u.host != nil else { return }
            let root = (s.rootPath ?? "/").trimmingCharacters(in: .whitespacesAndNewlines)
            parsedSources.append(MediaSourceConfig(
                name: name.isEmpty ? kind.shortName : name,
                kind: kind,
                baseURL: base,
                username: (s.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                secret: s.secret ?? "",
                rootPath: root.isEmpty ? "/" : root,
                enabled: s.enabled ?? true,
                domains: s.domains ?? []
            ))
        }

        if let list = raw.sources {
            for s in list { appendSource(s) }
        } else if let k = raw.kind, let kind = MediaSourceKind(rawValue: k.lowercased()) {
            let b = raw.baseUrl ?? raw.baseURL
            if kind.isLocalPath ? !(b ?? raw.cliPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : !(b ?? "").isEmpty {
                appendSource(RawSource(
                    name: raw.name, kind: k, baseUrl: b, baseURL: nil, cliPath: raw.cliPath,
                    username: raw.username, secret: raw.secret, rootPath: raw.rootPath, enabled: true, domains: raw.domains
                ))
            }
        }

        func parseResolverPlugin(_ r: RawResolver) -> MediaResolverPlugin? {
            let kindStr = (r.kind ?? "").lowercased()
            let httpBase = (r.httpBaseUrl ?? r.httpBaseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cli = (r.cliPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let token = (r.httpBearerToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let domains = (r.domains ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            let kind: MediaResolverKind
            if let explicit = MediaResolverKind(rawValue: kindStr) {
                kind = explicit
            } else if !httpBase.isEmpty {
                kind = .http
            } else if !cli.isEmpty {
                kind = .localCLI
            } else {
                return nil
            }
            let rawName = (r.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == .http {
                guard let u = URL(string: httpBase),
                      let sch = u.scheme?.lowercased(), sch == "http" || sch == "https",
                      u.host != nil else { return nil }
                return MediaResolverPlugin(
                    name: rawName.isEmpty ? "HTTP 解析插件" : rawName,
                    kind: .http,
                    enabled: r.enabled ?? true,
                    domains: domains,
                    cliPath: "",
                    httpBaseURL: httpBase,
                    httpBearerToken: token
                )
            }
            if kind == .localCLI {
                guard !cli.isEmpty else { return nil }
                return MediaResolverPlugin(
                    name: rawName.isEmpty ? "本地 CLI 解析插件" : rawName,
                    kind: .localCLI,
                    enabled: r.enabled ?? true,
                    domains: domains,
                    cliPath: cli,
                    httpBaseURL: "",
                    httpBearerToken: ""
                )
            }
            return nil
        }

        var parsedResolvers: [MediaResolverPlugin] = []
        if let list = raw.resolvers {
            for r in list {
                if let p = parseResolverPlugin(r) { parsedResolvers.append(p) }
            }
        }
        if let r = raw.resolver, let p = parseResolverPlugin(r) {
            parsedResolvers.append(p)
        } else if parsedResolvers.isEmpty && parsedSources.isEmpty && ((raw.httpBaseUrl ?? raw.httpBaseURL ?? "").isEmpty == false || (raw.cliPath ?? "").isEmpty == false) {
            if let p = parseResolverPlugin(RawResolver(
                name: raw.name, kind: raw.kind, enabled: true, domains: raw.domains,
                cliPath: raw.cliPath, httpBaseUrl: raw.httpBaseUrl, httpBaseURL: raw.httpBaseURL,
                httpBearerToken: raw.httpBearerToken
            )) {
                parsedResolvers.append(p)
            }
        }

        guard !parsedSources.isEmpty || !parsedResolvers.isEmpty else {
            throw AppFailure(message: "配置文件中未找到有效的搜歌/曲库源或链接解析插件定义。")
        }
        let bundleName = (raw.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ImportedSourceConfigBundle(
            name: bundleName.isEmpty ? "KTake 插件配置" : bundleName,
            sources: parsedSources,
            resolvers: parsedResolvers
        )
    }

    static func exportJSON(
        name: String = "KTake 插件配置导出",
        sources: [MediaSourceConfig],
        resolvers: [MediaResolverPlugin]
    ) throws -> Data {
        var obj: [String: Any] = [
            "schema": "ktake-source-config/v1",
            "name": name,
        ]
        obj["sources"] = sources.map { s -> [String: Any] in
            var d: [String: Any] = [
                "name": s.name,
                "kind": s.kind.rawValue,
                "baseUrl": s.baseURL,
                "username": s.username,
                "secret": s.secret,
                "rootPath": s.rootPath,
                "enabled": s.enabled,
            ]
            if !s.domains.isEmpty { d["domains"] = s.domains }
            if s.kind == .localCLI { d["cliPath"] = s.baseURL }
            return d
        }
        obj["resolvers"] = resolvers.filter { $0.kind != .none }.map { r -> [String: Any] in
            [
                "name": r.name,
                "kind": r.kind.rawValue,
                "enabled": r.enabled,
                "domains": r.normalizedDomains,
                "cliPath": r.cliPath,
                "httpBaseUrl": r.httpBaseURL,
                "httpBearerToken": r.httpBearerToken,
            ]
        }
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }

    static func load(from url: URL) async throws -> ImportedSourceConfigBundle {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "ktake" {
            return try await parseDeepLink(url)
        }
        if url.isFileURL {
            let data = try Data(contentsOf: url)
            return try parse(data: data)
        }
        if scheme == "http" || scheme == "https" {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                throw AppFailure(message: "拉取配置文件失败（HTTP \(code)）。")
            }
            return try parse(data: data)
        }
        throw AppFailure(message: "不支持的配置链接格式。")
    }

    static func parseDeepLink(_ url: URL) async throws -> ImportedSourceConfigBundle {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw AppFailure(message: "无法解析 ktake:// 配置链接。")
        }
        let items = comps.queryItems ?? []
        if let dataParam = items.first(where: { $0.name == "data" })?.value, !dataParam.isEmpty {
            var b64 = dataParam
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 { b64.append("=") }
            guard let decoded = Data(base64Encoded: b64) else {
                throw AppFailure(message: "配置链接中的内联数据格式无效。")
            }
            return try parse(data: decoded)
        }
        if let urlParam = items.first(where: { $0.name == "url" })?.value,
           let remote = URL(string: urlParam),
           let sch = remote.scheme?.lowercased(), sch == "http" || sch == "https" {
            return try await load(from: remote)
        }
        throw AppFailure(message: "ktake://import-config 链接缺少 url 或 data 参数。")
    }
}

/// Inspects and installs cross-platform `.zip` / `.ktake-plugin` universal plugin archives on macOS.
enum PluginArchiveInstaller {
    private static func currentPlatformKeys() -> [String] {
        #if arch(arm64)
        return ["darwin-arm64", "darwin", "macos", "default"]
        #else
        return ["darwin-x64", "darwin", "macos", "default"]
        #endif
    }

    private static func sanitizePluginID(_ raw: String, fallback: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : raw
        let cleaned = base.lowercased().map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") { return ch }
            return "-"
        }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "plugin-\(UUID().uuidString.prefix(8))" : String(s.prefix(48))
    }

    private static func isSafeZipEntryPath(_ raw: String) -> Bool {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return true }
        if p.hasPrefix("/") || p.hasPrefix("\\") || p.hasPrefix("-") { return false }
        if p.contains(":") { return false }
        let normalized = p.replacingOccurrences(of: "\\", with: "/")
        for seg in normalized.split(separator: "/") {
            if seg == ".." { return false }
        }
        return true
    }

    private static func runTool(_ executable: String, args: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let group = DispatchGroup()
        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let d = outPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); outData = d; lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let d = errPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); errData = d; lock.unlock()
            group.leave()
        }
        proc.waitUntilExit()
        group.wait()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AppFailure(message: errText.isEmpty ? "解压插件包失败（code \(proc.terminationStatus)）" : errText)
        }
        return outData
    }

    private static func validateArchiveEntries(_ zipURL: URL) throws -> [String] {
        // Inspect Unix mode bits first via `unzip -Z` to reject symlink entries (Zip-Slip defense).
        let listingData = try runTool("/usr/bin/unzip", args: ["-Z", zipURL.path])
        let listingLines = (String(data: listingData, encoding: .utf8) ?? "").components(separatedBy: .newlines)
        for line in listingLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("l") && trimmed.count > 10 {
                let perms = trimmed.prefix(10)
                if perms.allSatisfy({ "lrwxsStT-".contains($0) }) {
                    throw AppFailure(message: "插件压缩包包含符号链接（symlink），存在安全风险已拦截。")
                }
            }
        }
        let out = try runTool("/usr/bin/unzip", args: ["-Z1", zipURL.path])
        let lines = (String(data: out, encoding: .utf8) ?? "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            throw AppFailure(message: "插件压缩包为空。")
        }
        guard lines.count <= 2000 else {
            throw AppFailure(message: "插件压缩包包含文件过多（> 2000 项），已拒绝导入。")
        }
        for entry in lines {
            guard isSafeZipEntryPath(entry) else {
                throw AppFailure(message: "插件压缩包包含不安全路径（\(entry)），已拦截。")
            }
        }
        return lines
    }

    private static func extractEntryValue(_ raw: Any?) -> String? {
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any] {
            for key in currentPlatformKeys() {
                if let s = dict[key] as? String {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func locateManifestAndPrefix(in entries: [String]) -> (entryPath: String, rootPrefix: String)? {
        let filtered = entries.filter { !$0.hasPrefix("__MACOSX/") && !$0.hasSuffix("/") }
        if filtered.contains("manifest.json") {
            return ("manifest.json", "")
        }
        let depthOne = filtered.filter { path in
            let parts = path.split(separator: "/")
            return parts.count == 2 && parts[1] == "manifest.json"
        }
        if let first = depthOne.first, let slash = first.firstIndex(of: "/") {
            return (first, String(first[...slash]))
        }
        return nil
    }

    private static func readEntryData(zipURL: URL, entryPath: String) throws -> Data {
        guard isSafeZipEntryPath(entryPath) else {
            throw AppFailure(message: "插件入口路径无效。")
        }
        // Escape glob metacharacters so unzip -p treats entryPath literally (e.g. "[Plugin] Foo/manifest.json")
        var escaped = ""
        escaped.reserveCapacity(entryPath.count + 8)
        for ch in entryPath {
            if ch == "[" || ch == "]" || ch == "*" || ch == "?" || ch == "\\" {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return try runTool("/usr/bin/unzip", args: ["-p", "--", zipURL.path, escaped])
    }

    private static func normalizeRelativeManifestPath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("./") {
            s = String(s.dropFirst(2))
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func inspectArchive(at zipURL: URL) throws -> ImportedSourceConfigBundle {
        let entries = try validateArchiveEntries(zipURL)
        let entrySet = Set(entries)
        let fallbackName = zipURL.deletingPathExtension().lastPathComponent

        if let (manifestEntry, prefix) = locateManifestAndPrefix(in: entries) {
            let data = try readEntryData(zipURL: zipURL, entryPath: manifestEntry)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AppFailure(message: "插件包内的 manifest.json 格式无效。")
            }
            let pluginID = sanitizePluginID((obj["id"] as? String) ?? "", fallback: fallbackName)
            let name = ((obj["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let version = ((obj["version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            var parsedSources: [MediaSourceConfig] = []
            if let rawSources = obj["sources"] as? [[String: Any]] {
                for s in rawSources {
                    let kindRaw = ((s["kind"] as? String) ?? "local_cli").lowercased()
                    let kind = MediaSourceKind(rawValue: kindRaw) ?? .localCLI
                    let sName = ((s["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let enabled = (s["enabled"] as? Bool) ?? true
                    let domains = (s["domains"] as? [String]) ?? []
                    if kind.isLocalPath {
                        guard let rel = extractEntryValue(s["entry"]) ?? extractEntryValue(s["cliPath"]) else { continue }
                        let cleanRel = normalizeRelativeManifestPath(rel)
                        let fullEntry = prefix + cleanRel
                        guard isSafeZipEntryPath(cleanRel), entrySet.contains(fullEntry) else {
                            throw AppFailure(message: "插件包缺少入口文件：\(cleanRel)")
                        }
                        parsedSources.append(MediaSourceConfig(
                            name: sName.isEmpty ? (name.isEmpty ? fallbackName : name) : sName,
                            kind: kind,
                            baseURL: cleanRel,
                            username: "",
                            secret: (s["secret"] as? String) ?? "",
                            rootPath: "/",
                            enabled: enabled,
                            domains: domains
                        ))
                    } else if let base = ((s["baseUrl"] as? String) ?? (s["baseURL"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                              let u = URL(string: base), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https", u.host != nil {
                        parsedSources.append(MediaSourceConfig(
                            name: sName.isEmpty ? kind.shortName : sName,
                            kind: kind,
                            baseURL: base,
                            username: (s["username"] as? String) ?? "",
                            secret: (s["secret"] as? String) ?? "",
                            rootPath: ((s["rootPath"] as? String) ?? "/").isEmpty ? "/" : ((s["rootPath"] as? String) ?? "/"),
                            enabled: enabled
                        ))
                    }
                }
            }

            var parsedResolvers: [MediaResolverPlugin] = []
            if let rawResolvers = obj["resolvers"] as? [[String: Any]] {
                for r in rawResolvers {
                    let kindRaw = ((r["kind"] as? String) ?? "local_cli").lowercased()
                    let rName = ((r["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let enabled = (r["enabled"] as? Bool) ?? true
                    let domains = (r["domains"] as? [String]) ?? []
                    if kindRaw == "local_cli" || kindRaw == "cli" {
                        guard let rel = extractEntryValue(r["entry"]) ?? extractEntryValue(r["cliPath"]) else { continue }
                        let cleanRel = normalizeRelativeManifestPath(rel)
                        let fullEntry = prefix + cleanRel
                        guard isSafeZipEntryPath(cleanRel), entrySet.contains(fullEntry) else {
                            throw AppFailure(message: "插件包缺少当前 macOS 平台解析插件文件：\(cleanRel)")
                        }
                        parsedResolvers.append(MediaResolverPlugin(
                            name: rName.isEmpty ? (name.isEmpty ? fallbackName : name) : rName,
                            kind: .localCLI,
                            enabled: enabled,
                            domains: domains,
                            cliPath: cleanRel
                        ))
                    } else if let base = ((r["httpBaseUrl"] as? String) ?? (r["httpBaseURL"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                              let u = URL(string: base), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https", u.host != nil {
                        parsedResolvers.append(MediaResolverPlugin(
                            name: rName.isEmpty ? "HTTP 解析插件" : rName,
                            kind: .http,
                            enabled: enabled,
                            domains: domains,
                            httpBaseURL: base,
                            httpBearerToken: (r["httpBearerToken"] as? String) ?? ""
                        ))
                    }
                }
            }

            guard !parsedSources.isEmpty || !parsedResolvers.isEmpty else {
                throw AppFailure(message: "该插件压缩包内没有适用于当前 macOS 平台的插件入口。")
            }
            return ImportedSourceConfigBundle(
                name: name.isEmpty ? fallbackName : name,
                sources: parsedSources,
                resolvers: parsedResolvers,
                archiveSourceURL: zipURL,
                archivePluginID: pluginID,
                archiveVersion: version.isEmpty ? nil : version
            )
        }

        // Fallback: zip containing a .ktake-source.json config file
        let jsonEntries = entries.filter { !$0.hasPrefix("__MACOSX/") && $0.lowercased().hasSuffix(".json") }
        if let firstJson = jsonEntries.first {
            let data = try readEntryData(zipURL: zipURL, entryPath: firstJson)
            return try SourceConfigBundleParser.parse(data: data)
        }
        throw AppFailure(message: "压缩包中未找到 manifest.json 或 .ktake-source.json 配置文件。")
    }

    static func installArchive(
        _ bundle: ImportedSourceConfigBundle,
        pluginsRoot: URL
    ) throws -> ImportedSourceConfigBundle {
        guard let zipURL = bundle.archiveSourceURL else { return bundle }
        let entries = try validateArchiveEntries(zipURL)
        let prefix = locateManifestAndPrefix(in: entries)?.rootPrefix ?? ""
        let pluginID = sanitizePluginID(bundle.archivePluginID ?? bundle.name, fallback: zipURL.deletingPathExtension().lastPathComponent)

        let fm = FileManager.default
        try fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        let staging = fm.temporaryDirectory.appendingPathComponent("ktake-plugin-install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        _ = try runTool("/usr/bin/ditto", args: ["-x", "-k", zipURL.path, staging.path])

        let extractedRoot = prefix.isEmpty
            ? staging
            : staging.appendingPathComponent(prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")), isDirectory: true)

        // Validate all relative entries inside staging BEFORE touching any existing installation at destDir.
        func validateStagedEntry(_ rel: String, executable: Bool) throws {
            let cleanRel = normalizeRelativeManifestPath(rel)
            let candidate = extractedRoot.appendingPathComponent(cleanRel)
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            let rootResolved = extractedRoot.resolvingSymlinksInPath().standardizedFileURL.path
            var isDir: ObjCBool = false
            guard resolved.path.hasPrefix(rootResolved + "/"),
                  fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                throw AppFailure(message: "安装后的插件入口文件不存在或不安全：\(cleanRel)")
            }
            if executable {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolved.path)
            }
        }
        for src in bundle.sources where src.kind.isLocalPath && !src.baseURL.hasPrefix("/") {
            try validateStagedEntry(src.baseURL, executable: src.kind.isLocalExecutable)
        }
        for r in bundle.resolvers where r.kind == .localCLI && !r.cliPath.hasPrefix("/") {
            try validateStagedEntry(r.cliPath, executable: true)
        }

        let destDir = pluginsRoot.appendingPathComponent(pluginID, isDirectory: true)
        var backupDir: URL?
        if fm.fileExists(atPath: destDir.path) {
            let bak = pluginsRoot.appendingPathComponent(".bak-\(pluginID)-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: destDir, to: bak)
            backupDir = bak
        }
        do {
            try fm.moveItem(at: extractedRoot, to: destDir)
            if let bak = backupDir { try? fm.removeItem(at: bak) }
        } catch {
            if let bak = backupDir, !fm.fileExists(atPath: destDir.path) {
                try? fm.moveItem(at: bak, to: destDir)
            }
            throw error
        }

        // Best-effort clear quarantine attribute so downloaded universal plugin binaries run smoothly.
        _ = try? runTool("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", destDir.path])

        func resolveInstalledPath(_ rel: String, executable: Bool) throws -> String {
            let cleanRel = normalizeRelativeManifestPath(rel)
            let candidate = destDir.appendingPathComponent(cleanRel)
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            let rootResolved = destDir.resolvingSymlinksInPath().standardizedFileURL.path
            var isDir: ObjCBool = false
            guard resolved.path.hasPrefix(rootResolved + "/"),
                  fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                throw AppFailure(message: "安装后的插件入口文件不存在或不安全：\(cleanRel)")
            }
            if executable {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolved.path)
            }
            return resolved.path
        }

        var installedSources: [MediaSourceConfig] = []
        for var src in bundle.sources {
            if src.kind.isLocalPath && !src.baseURL.hasPrefix("/") {
                src.baseURL = try resolveInstalledPath(src.baseURL, executable: src.kind.isLocalExecutable)
            }
            installedSources.append(src)
        }
        var installedResolvers: [MediaResolverPlugin] = []
        for var r in bundle.resolvers {
            if r.kind == .localCLI && !r.cliPath.hasPrefix("/") {
                r.cliPath = try resolveInstalledPath(r.cliPath, executable: true)
            }
            installedResolvers.append(r)
        }
        return ImportedSourceConfigBundle(
            name: bundle.name,
            sources: installedSources,
            resolvers: installedResolvers,
            archiveSourceURL: nil,
            archivePluginID: pluginID,
            archiveVersion: bundle.archiveVersion
        )
    }
}
