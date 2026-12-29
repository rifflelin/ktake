import AVFoundation
import Foundation

enum MvsepCloudModel: String, CaseIterable, Sendable {
    case bsRoformer = "MVSEP 云端纯伴奏"
    case karaoke = "MVSEP 云端留和声"

    var label: String { rawValue }

    var sepType: Int {
        switch self {
        case .bsRoformer: return 40
        case .karaoke: return 49
        }
    }

    var addOpt1: String {
        switch self {
        case .bsRoformer: return "81"
        case .karaoke: return "6"
        }
    }

    var addOpt2: String {
        switch self {
        case .bsRoformer: return "2"
        case .karaoke: return "0"
        }
    }

    var isKaraoke: Bool { self == .karaoke }
}

enum MvsepServerRegion: String, CaseIterable, Identifiable, Sendable {
    case de = "de"
    case de2 = "de2"
    case auto = "auto"
    case sg = "sg"

    static let defaultRegion: MvsepServerRegion = .de

    var id: String { rawValue }

    var webOrigin: String {
        switch self {
        case .de: return "https://de.mvsep.com"
        case .de2: return "https://de2.mvsep.com"
        case .auto: return "https://mvsep.com"
        case .sg: return "https://sg.mvsep.com"
        }
    }

    var apiBaseURL: String { "\(webOrigin)/api" }
    var tokenPageURL: URL { URL(string: "\(webOrigin)/zh/full_api")! }
    var tariffsPageURL: URL { URL(string: "\(webOrigin)/zh/tariffs")! }

    var fallbackRegion: MvsepServerRegion? {
        self == .de ? .de2 : nil
    }

    var labelKey: String {
        switch self {
        case .de: return "德国 de.mvsep.com（国内推荐）"
        case .de2: return "德国 2 de2.mvsep.com"
        case .auto: return "官方自动分流 mvsep.com"
        case .sg: return "新加坡 sg.mvsep.com"
        }
    }

    static func resolve(_ raw: String?) -> MvsepServerRegion {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return MvsepServerRegion(rawValue: cleaned) ?? .defaultRegion
    }
}

enum MvsepCloudExtractor {
    static let baseURL = MvsepServerRegion.defaultRegion.apiBaseURL
    static let tokenPageURL = MvsepServerRegion.defaultRegion.tokenPageURL
    static let tariffsPageURL = MvsepServerRegion.defaultRegion.tariffsPageURL
    static let quotaNotice = "由第三方云端服务（MVSEP）提供，免费账号有每日次数与单曲时长限制；本机离线提取无次数限制。"

    static func baseURL(for region: MvsepServerRegion) -> String {
        region.apiBaseURL
    }

    static func tokenPageURL(for region: MvsepServerRegion) -> URL {
        region.tokenPageURL
    }

    static func tariffsPageURL(for region: MvsepServerRegion) -> URL {
        region.tariffsPageURL
    }

    private static func candidateBaseURLs(for region: MvsepServerRegion) -> [String] {
        if let fallback = region.fallbackRegion {
            return [region.apiBaseURL, fallback.apiBaseURL]
        }
        return [region.apiBaseURL]
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    struct AccountStatus: Sendable {
        let valid: Bool
        let credits: Double?
        let summary: String
    }

    struct StemFile: Sendable {
        let type: String
        let url: String
        let download: String
    }

    static func formatQuotaAwareError(statusCode: Int, rawMessage: String) -> String {
        let raw = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        let suffix = raw.isEmpty ? "" : "。官方返回：\(raw)"
        if statusCode == 429
            || lower.contains("limit")
            || lower.contains("quota")
            || lower.contains("daily")
            || lower.contains("credit")
            || lower.contains("balance")
            || lower.contains("insufficient")
            || lower.contains("exceeded") {
            return "MVSEP 免费额度已达上限或点数不足（可明日再试、前往 mvsep.com 购买点数，或直接使用本机离线提取，无次数限制）\(suffix)"
        }
        if lower.contains("concurrent")
            || lower.contains("simultaneous")
            || lower.contains("already")
            || lower.contains("active")
            || lower.contains("queue")
            || lower.contains("another") {
            return "MVSEP 免费账号同时仅支持 1 个云端任务，请等待当前任务完成或取消后再试\(suffix)"
        }
        if lower.contains("size")
            || lower.contains("large")
            || lower.contains("duration")
            || lower.contains("length")
            || lower.contains("long")
            || lower.contains("100 mb")
            || lower.contains("10 min") {
            return "音频体积或时长超过 MVSEP 免费上限（单文件 ≤ 10 分钟 / 100 MB），建议换用压缩音频或本机离线提取\(suffix)"
        }
        if statusCode == 401 || statusCode == 403
            || lower.contains("token")
            || lower.contains("unauthorized")
            || lower.contains("auth")
            || lower.contains("invalid") {
            return "MVSEP API Token 无效或无权限，请在设置中核对 Token\(suffix)"
        }
        return raw.isEmpty ? "MVSEP 请求失败（HTTP \(statusCode)）" : "MVSEP 错误：\(raw)"
    }

    static func fetchAccountStatus(
        apiToken: String,
        region: MvsepServerRegion = .defaultRegion,
        urlSession: URLSession = session
    ) async -> AccountStatus {
        let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return AccountStatus(valid: false, credits: nil, summary: "请先填写 MVSEP API Token")
        }
        let candidates = candidateBaseURLs(for: region)
        var lastErrorSummary = "查询 MVSEP 额度失败：网络异常"

        for (index, base) in candidates.enumerated() {
            let canFallback = index + 1 < candidates.count
            var comps = URLComponents(string: "\(base)/purchases")!
            comps.queryItems = [
                URLQueryItem(name: "api_token", value: token),
                URLQueryItem(name: "limit", value: "1")
            ]
            guard let url = comps.url else {
                return AccountStatus(valid: false, credits: nil, summary: "无效查询地址")
            }
            var req = URLRequest(url: url)
            req.setValue("KTake/1.1.1 (macOS)", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await urlSession.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code >= 500 && canFallback {
                    lastErrorSummary = "查询失败（HTTP \(code)）"
                    continue
                }
                guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return AccountStatus(valid: false, credits: nil, summary: "查询失败（HTTP \(code)，响应格式异常）")
                }
                let payload = root["data"] as? [String: Any]
                let rawCredits = (root["credits"] as? NSNumber)?.doubleValue
                    ?? (payload?["credits"] as? NSNumber)?.doubleValue
                let ok = (root["success"] as? Bool) ?? ((200..<300).contains(code) && rawCredits != nil)
                if !ok && rawCredits == nil {
                    let rawMsg = (payload?["message"] as? String) ?? (root["message"] as? String) ?? ""
                    return AccountStatus(valid: false, credits: nil, summary: formatQuotaAwareError(statusCode: code, rawMessage: rawMsg))
                }
                if let credits = rawCredits, credits > 0 {
                    let formatted = credits.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(credits))" : String(format: "%.1f", credits)
                    return AccountStatus(valid: true, credits: credits, summary: "Token 有效 · 剩余付费点数：\(formatted) Credits（高优先级，按分钟扣费）")
                } else if let credits = rawCredits {
                    return AccountStatus(valid: true, credits: credits, summary: "Token 有效 · 剩余付费点数：0（当前走免费额度，受每日次数 / 单任务排队 / ≤10 分钟限制）")
                }
                return AccountStatus(valid: true, credits: nil, summary: "Token 有效 · 免费额度受每日次数与单任务排队限制")
            } catch {
                if isCancellation(error) {
                    return AccountStatus(valid: false, credits: nil, summary: "查询 MVSEP 额度已取消")
                }
                lastErrorSummary = "查询 MVSEP 额度失败：\(error.localizedDescription)"
                if canFallback {
                    continue
                }
                return AccountStatus(valid: false, credits: nil, summary: lastErrorSummary)
            }
        }
        return AccountStatus(valid: false, credits: nil, summary: lastErrorSummary)
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg)
    }()

    static func extract(
        source: URL,
        destination: URL,
        model: MvsepCloudModel,
        apiToken: String,
        region: MvsepServerRegion = .defaultRegion,
        urlSession: URLSession = session,
        pollIntervalNs: UInt64 = 3_000_000_000,
        downloadRetryDelayNs: UInt64 = 1_500_000_000,
        progress: @escaping @MainActor @Sendable (AccompanimentExtractor.Progress) -> Void = { _ in },
        status: @escaping @Sendable (String) -> Void
    ) async throws {
        let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw AppFailure(message: "请先在「设置」中填写免费 MVSEP API Token（mvsep.com）。")
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw AppFailure(message: "找不到曲目的原音频文件。")
        }

        try Task.checkCancellation()
        await progress(.init(phase: .preparingModel, completed: 5, total: 100, remainingSeconds: nil))
        status("正在上传音频到 MVSEP 云端（\(model.label)）…")

        let (hash, activeBaseURL) = try await createJob(
            source: source,
            model: model,
            apiToken: token,
            region: region,
            urlSession: urlSession
        )

        do {
            let files = try await pollUntilDone(
                hash: hash,
                activeBaseURL: activeBaseURL,
                model: model,
                urlSession: urlSession,
                pollIntervalNs: pollIntervalNs,
                progress: progress,
                status: status
            )
            try Task.checkCancellation()

            let (instStr, vocStr) = pickStemUrls(files: files, isKaraoke: model.isKaraoke)
            guard let instStr, let instURL = validatedStemDownloadURL(instStr) else {
                throw AppFailure(message: "MVSEP 返回结果中缺少有效的伴奏音轨链接。")
            }

            let stemProfile = AccompanimentExtractor.StemEncodingProfile.choose(
                for: source,
                durationSec: (try? AVAudioFile(forReading: source)).map { Double($0.length) / max(1, $0.processingFormat.sampleRate) } ?? 0
            )
            await progress(.init(phase: .saving, completed: 86, total: 100, remainingSeconds: nil))
            status("正在下载并保存 MVSEP 伴奏…")
            try await downloadToStem(
                url: instURL,
                destination: destination,
                profile: stemProfile,
                isVocal: false,
                urlSession: urlSession,
                retryDelayNs: downloadRetryDelayNs
            )

            let vocDestination = destination.deletingPathExtension().appendingPathExtension("vocals").appendingPathExtension(destination.pathExtension)
            if let vocStr, let vocURL = validatedStemDownloadURL(vocStr) {
                try Task.checkCancellation()
                await progress(.init(phase: .saving, completed: 94, total: 100, remainingSeconds: nil))
                status("正在下载参考人声轨（用于音准引导与自动修音）…")
                try await downloadToStem(
                    url: vocURL,
                    destination: vocDestination,
                    profile: stemProfile,
                    isVocal: true,
                    urlSession: urlSession,
                    retryDelayNs: downloadRetryDelayNs
                )
            } else {
                AccompanimentExtractor.removeAllReferenceVocals(for: destination)
            }
            await progress(.init(phase: .saving, completed: 100, total: 100, remainingSeconds: 0))
            status("\(model.label)提取完成。")
        } catch is CancellationError {
            Task.detached(priority: .utility) {
                await cancelJobBestEffort(hash: hash, activeBaseURL: activeBaseURL, apiToken: token, urlSession: urlSession)
            }
            throw CancellationError()
        }
    }

    private static func createJob(
        source: URL,
        model: MvsepCloudModel,
        apiToken: String,
        region: MvsepServerRegion,
        urlSession: URLSession
    ) async throws -> (hash: String, activeBaseURL: String) {
        let boundary = "KTakeMvsep-\(UUID().uuidString)"
        let tempBodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-mvsep-upload-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempBodyURL) }

        FileManager.default.createFile(atPath: tempBodyURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: tempBodyURL)
        defer { try? outHandle.close() }

        func writeStr(_ s: String) throws {
            if let data = s.data(using: .utf8) {
                try outHandle.write(contentsOf: data)
            }
        }
        func writeField(_ name: String, _ value: String) throws {
            try writeStr("--\(boundary)\r\n")
            try writeStr("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try writeStr("\(value)\r\n")
        }

        try writeField("api_token", apiToken)
        try writeField("sep_type", String(model.sepType))
        try writeField("add_opt1", model.addOpt1)
        try writeField("add_opt2", model.addOpt2)
        try writeField("output_format", "1")
        try writeField("is_demo", "0")

        let safeName = source.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        try writeStr("--\(boundary)\r\n")
        try writeStr("Content-Disposition: form-data; name=\"audiofile\"; filename=\"\(safeName)\"\r\n")
        try writeStr("Content-Type: application/octet-stream\r\n\r\n")

        let inHandle = try FileHandle(forReadingFrom: source)
        defer { try? inHandle.close() }
        while true {
            try Task.checkCancellation()
            let chunk = try inHandle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try outHandle.write(contentsOf: chunk)
        }
        try writeStr("\r\n--\(boundary)--\r\n")
        try outHandle.synchronize()

        let candidates = candidateBaseURLs(for: region)
        var lastError: Error = AppFailure(message: "MVSEP 创建任务失败。")

        for (index, base) in candidates.enumerated() {
            try Task.checkCancellation()
            let canFallback = index + 1 < candidates.count

            var request = URLRequest(url: URL(string: "\(base)/separation/create")!)
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("KTake/1.1.1 (macOS)", forHTTPHeaderField: "User-Agent")

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await urlSession.upload(for: request, fromFile: tempBodyURL)
            } catch {
                if isCancellation(error) { throw CancellationError() }
                lastError = error
                if canFallback { continue }
                throw error
            }

            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code >= 500 && canFallback {
                lastError = AppFailure(message: "MVSEP 创建任务失败（HTTP \(code)）。")
                continue
            }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AppFailure(message: "MVSEP 创建任务失败（HTTP \(code)）。")
            }
            let ok = (root["success"] as? Bool) ?? false
            let payload = root["data"] as? [String: Any]
            if !ok {
                let msg = (payload?["message"] as? String)
                    ?? (root["message"] as? String)
                    ?? ""
                throw AppFailure(message: formatQuotaAwareError(statusCode: code, rawMessage: msg))
            }
            guard let hash = payload?["hash"] as? String, !hash.isEmpty else {
                throw AppFailure(message: "MVSEP 未返回任务 Hash。")
            }
            return (hash, base)
        }
        throw lastError
    }

    private static func pollUntilDone(
        hash: String,
        activeBaseURL: String,
        model: MvsepCloudModel,
        urlSession: URLSession,
        pollIntervalNs: UInt64,
        progress: @escaping @MainActor @Sendable (AccompanimentExtractor.Progress) -> Void,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> [StemFile] {
        var comps = URLComponents(string: "\(activeBaseURL)/separation/get")!
        comps.queryItems = [URLQueryItem(name: "hash", value: hash)]
        guard let url = comps.url else {
            throw AppFailure(message: "无效 MVSEP 轮询地址。")
        }

        let start = Date()
        let timeoutSec: TimeInterval = 18 * 60
        var consecutiveErrors = 0

        while true {
            try Task.checkCancellation()
            if Date().timeIntervalSince(start) > timeoutSec {
                throw AppFailure(message: "MVSEP 云端等待超时，请稍后重试。")
            }

            do {
                var req = URLRequest(url: url)
                req.setValue("KTake/1.1.1 (macOS)", forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await urlSession.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    let bodyMsg = String(data: data, encoding: .utf8) ?? ""
                    if http.statusCode >= 500 || http.statusCode == 429 {
                        throw NSError(domain: "MvsepTransient", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
                    }
                    throw AppFailure(message: formatQuotaAwareError(statusCode: http.statusCode, rawMessage: bodyMsg))
                }
                guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NSError(domain: "MvsepTransient", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "MVSEP 响应格式异常"])
                }
                consecutiveErrors = 0
                let st = ((root["status"] as? String) ?? "").lowercased()
                let payload = root["data"] as? [String: Any]

                switch st {
                case "waiting":
                    let pos = (payload?["current_order"] as? Int) ?? 0
                    let total = (payload?["queue_count"] as? Int) ?? 0
                    let msg = pos > 0
                        ? "MVSEP 云端排队中（第 \(pos)/\(max(pos, total)) 位）…"
                        : "MVSEP 云端排队中…"
                    await progress(.init(phase: .separating, completed: 18, total: 100, remainingSeconds: nil))
                    status(msg)
                case "distributing":
                    let done = (payload?["finished_chunks"] as? Int) ?? 0
                    let all = (payload?["all_chunks"] as? Int) ?? 0
                    if all > 0 {
                        let pct = min(78, max(24, 24 + Int(Double(done) / Double(all) * 52.0)))
                        await progress(.init(phase: .separating, completed: pct, total: 100, remainingSeconds: nil))
                        status("MVSEP 云端推理中（\(done)/\(all) 段）…")
                    } else {
                        await progress(.init(phase: .separating, completed: 32, total: 100, remainingSeconds: nil))
                        status("云端正在准备处理…")
                    }
                case "processing":
                    let done = (payload?["finished_chunks"] as? Int) ?? 0
                    let all = (payload?["all_chunks"] as? Int) ?? 0
                    if all > 0 {
                        let pct = min(78, max(30, 30 + Int(Double(done) / Double(all) * 48.0)))
                        await progress(.init(phase: .separating, completed: pct, total: 100, remainingSeconds: nil))
                        status("云端正在提取伴奏（\(done)/\(all)）…")
                    } else {
                        await progress(.init(phase: .separating, completed: 52, total: 100, remainingSeconds: nil))
                        status("云端正在提取伴奏…")
                    }
                case "merging":
                    await progress(.init(phase: .separating, completed: 80, total: 100, remainingSeconds: nil))
                    status("云端正在生成伴奏文件…")
                case "done":
                    return parseFilesArray(payload?["files"] as? [[String: Any]])
                case "failed", "error", "not_found":
                    let msg = (payload?["message"] as? String) ?? "云端处理失败（\(st)）"
                    throw AppFailure(message: formatQuotaAwareError(statusCode: 200, rawMessage: msg))
                default:
                    await progress(.init(phase: .separating, completed: 28, total: 100, remainingSeconds: nil))
                    status("MVSEP 云端状态：\(st.isEmpty ? "处理中" : st)…")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let fail as AppFailure {
                throw fail
            } catch {
                if isCancellation(error) { throw CancellationError() }
                consecutiveErrors += 1
                if consecutiveErrors >= 6 {
                    throw AppFailure(message: "网络轮询 MVSEP 失败：\(error.localizedDescription)")
                }
            }
            if pollIntervalNs > 0 {
                try await Task.sleep(nanoseconds: pollIntervalNs)
            }
        }
    }

    private static func cancelJobBestEffort(
        hash: String,
        activeBaseURL: String,
        apiToken: String,
        urlSession: URLSession
    ) async {
        let boundary = "KTakeCancel-\(UUID().uuidString)"
        var body = ""
        body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"api_token\"\r\n\r\n\(apiToken)\r\n"
        body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"hash\"\r\n\r\n\(hash)\r\n"
        body += "--\(boundary)--\r\n"
        var req = URLRequest(url: URL(string: "\(activeBaseURL)/separation/cancel")!)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        _ = try? await urlSession.data(for: req)
    }

    static func validatedStemDownloadURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    private static func downloadToStem(
        url: URL,
        destination: URL,
        profile: AccompanimentExtractor.StemEncodingProfile,
        isVocal: Bool,
        urlSession: URLSession,
        retryDelayNs: UInt64
    ) async throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw AppFailure(message: "MVSEP 返回的音轨链接协议无效。")
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mvsep.tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let maxAttempts = 3
        var lastError: Error = AppFailure(message: "下载 MVSEP 音轨失败。")

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: tmp)

            do {
                var req = URLRequest(url: url)
                req.setValue("KTake/1.1.1 (macOS)", forHTTPHeaderField: "User-Agent")
                let (downloadedURL, response) = try await urlSession.download(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(code) else {
                    try? FileManager.default.removeItem(at: downloadedURL)
                    let httpErr = AppFailure(message: "下载 MVSEP 音轨失败（HTTP \(code)）。")
                    if code >= 500 && attempt < maxAttempts {
                        lastError = httpErr
                        if retryDelayNs > 0 {
                            try await Task.sleep(nanoseconds: retryDelayNs * UInt64(attempt))
                        }
                        continue
                    }
                    throw httpErr
                }
                try? FileManager.default.removeItem(at: tmp)
                try FileManager.default.moveItem(at: downloadedURL, to: tmp)
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)?.int64Value ?? 0
                if fileSize <= 0 {
                    try? FileManager.default.removeItem(at: tmp)
                    let emptyErr = AppFailure(message: "MVSEP 下载的音轨为空。")
                    if attempt < maxAttempts {
                        lastError = emptyErr
                        if retryDelayNs > 0 {
                            try await Task.sleep(nanoseconds: retryDelayNs * UInt64(attempt))
                        }
                        continue
                    }
                    throw emptyErr
                }
                break
            } catch let fail as AppFailure {
                try? FileManager.default.removeItem(at: tmp)
                throw fail
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                if isCancellation(error) { throw CancellationError() }
                lastError = error
                if attempt < maxAttempts {
                    if retryDelayNs > 0 {
                        try await Task.sleep(nanoseconds: retryDelayNs * UInt64(attempt))
                    }
                    continue
                }
                throw error
            }
        }

        let head: Data
        if let fh = try? FileHandle(forReadingFrom: tmp) {
            defer { try? fh.close() }
            head = (try? fh.read(upToCount: 12)) ?? Data()
        } else {
            head = Data()
        }
        let dstExt = destination.pathExtension.lowercased()
        let isRiffWav = head.count >= 12
            && head[0] == 0x52 && head[1] == 0x49 && head[2] == 0x46 && head[3] == 0x46
            && head[8] == 0x57 && head[9] == 0x41 && head[10] == 0x56 && head[11] == 0x45
        let isFlac = head.count >= 4 && head[0] == 0x66 && head[1] == 0x4C && head[2] == 0x61 && head[3] == 0x43

        if (dstExt == "wav" && isRiffWav) || (dstExt == "flac" && isFlac) {
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: destination)
            }
        } else {
            let encTmp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mvsep.\(dstExt)")
            defer { try? FileManager.default.removeItem(at: encTmp) }
            let written = try AccompanimentExtractor.convertAudioToAdaptiveStem(source: tmp, destination: encTmp, profile: profile, isVocal: isVocal)
            let finalDest = written.pathExtension.lowercased() == dstExt
                ? destination
                : destination.deletingPathExtension().appendingPathExtension(written.pathExtension)
            if FileManager.default.fileExists(atPath: finalDest.path) {
                _ = try FileManager.default.replaceItemAt(finalDest, withItemAt: written)
            } else {
                try FileManager.default.moveItem(at: written, to: finalDest)
            }
        }
    }

    static func parseFilesArray(_ arr: [[String: Any]]?) -> [StemFile] {
        guard let arr else { return [] }
        return arr.compactMap { item in
            let rawUrl = (item["url"] as? String) ?? ""
            let url = rawUrl.replacingOccurrences(of: "\\/", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { return nil }
            let type = ((item["type"] as? String)
                ?? (item["stem"] as? String)
                ?? (item["name"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let download = ((item["download"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return StemFile(type: type, url: url, download: download)
        }
    }

    private static func stripAudioExt(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        s = s.lowercased()
        for ext in [".wav", ".flac", ".mp3", ".m4a", ".ogg", ".aac"] {
            if s.hasSuffix(ext) {
                s = String(s.dropLast(ext.count))
                break
            }
        }
        return s
    }

    private static func classifyStem(_ file: StemFile) -> String? {
        let rawType = file.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ignoredTypes: Set<String> = ["", "wav", "mp3", "flac", "m4a", "ogg", "aac", "audio", "file"]
        let t = ignoredTypes.contains(rawType) ? "" : rawType
        let dlBase = stripAudioExt(file.download)
        let urlBase = stripAudioExt(file.url)
        let candidates = [t, dlBase, urlBase].filter { !$0.isEmpty }

        func matches(_ tokens: [String]) -> Bool {
            candidates.contains { c in
                tokens.contains { tok in
                    c == tok || c.hasSuffix("_\(tok)") || c.hasSuffix("-\(tok)") || c.hasSuffix(" \(tok)") || c.hasSuffix("(\(tok))")
                }
            }
        }

        if t.contains("back vocals + instrumental")
            || t.contains("instrumental + backing")
            || matches(["back-instrum", "back_instrum", "backing-instrum", "backing_instrum", "no_lead", "no-lead", "karaoke"]) {
            return "karaoke_inst"
        }
        // Must check instrumental ("no_vocals") and backing vocals ("back_vocals") BEFORE generic "vocals"
        // so suffixes like "_no_vocals" or "_back_vocals" never get misclassified as lead vocals.
        if t == "instrumental" || t == "instrum" || t == "other" || t == "instrumental only" || t == "accompaniment" || t == "no_vocals" || t == "no-vocals"
            || matches(["instrum-only", "instrum_only", "instrumental", "instrum", "accompaniment", "no_vocals", "no-vocals", "no_vocal", "other"]) {
            return "inst"
        }
        if t == "back vocals" || t == "vocals-back" || t == "backing vocals"
            || matches(["vocals-back", "vocals_back", "back_vocals", "back-vocals", "backing_vocals", "backing-vocals"]) {
            return "back_vocals"
        }
        if t == "vocals" || t == "vocal" || t == "lead vocals" || t == "lead_vocals" || t == "vocals-lead" || t == "full vocals"
            || matches(["vocals-lead", "vocals_lead", "lead_vocals", "lead-vocals", "vocals-full", "vocals_full", "vocals", "vocal", "lead"]) {
            return "vocals"
        }
        return nil
    }

    static func pickStemUrls(files: [StemFile], isKaraoke: Bool) -> (String?, String?) {
        let valid = files.filter { !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else { return (nil, nil) }

        let classified = valid.map { ($0, classifyStem($0)) }
        var inst: String? = isKaraoke
            ? (classified.first(where: { $0.1 == "karaoke_inst" })?.0.url ?? classified.first(where: { $0.1 == "inst" })?.0.url)
            : (classified.first(where: { $0.1 == "inst" })?.0.url ?? classified.first(where: { $0.1 == "karaoke_inst" })?.0.url)
        var voc: String? = classified.first(where: { $0.1 == "vocals" })?.0.url

        if inst == nil, let v = voc {
            inst = valid.first(where: { $0.url != v })?.url
        } else if voc == nil, let i = inst {
            voc = valid.first(where: { $0.url != i })?.url
        } else if inst == nil && voc == nil {
            if valid.count >= 2 {
                voc = valid[0].url
                inst = valid[1].url
            } else {
                inst = valid[0].url
            }
        }
        return (inst, voc)
    }
}
