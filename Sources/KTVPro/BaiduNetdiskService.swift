import Foundation

// MARK: - Baidu Netdisk Official OAuth 2.0 & Open Platform Client

/// Set your registered Baidu Netdisk Open Platform credentials here (https://pan.baidu.com/union/home)
/// to enable zero-config 1-click login for all users, or leave blank to let users enter their own in the UI.
enum BaiduNetdiskDefaults {
    static let appKey = ""
    static let secretKey = ""
}

struct BaiduOAuthCredentials: Codable, Equatable, Sendable {
    var appKey: String = BaiduNetdiskDefaults.appKey
    var secretKey: String = BaiduNetdiskDefaults.secretKey

    var effectiveAppKey: String {
        let t = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? BaiduNetdiskDefaults.appKey : t
    }
    var effectiveSecretKey: String {
        let t = secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? BaiduNetdiskDefaults.secretKey : t
    }
    var hasAppKey: Bool { !effectiveAppKey.isEmpty }
    var isConfigured: Bool { !effectiveAppKey.isEmpty && !effectiveSecretKey.isEmpty }
}

enum BaiduOpenAPICallbackResult: Sendable, Equatable {
    case token(accessToken: String, expiresIn: Int)
    case code(String)
    case error(String)
}

struct BaiduDeviceCodeResponse: Sendable, Equatable {
    let deviceCode: String
    let userCode: String
    let verificationURL: String
    let qrcodeURL: String
    let expiresIn: Int
    let interval: Int
}

struct BaiduAccountSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var baiduName: String
    var netdiskName: String
    var avatarURL: String?
    var vipType: Int
    var uk: Int64

    var displayName: String {
        let n = netdiskName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let b = baiduName.trimmingCharacters(in: .whitespacesAndNewlines)
        return b.isEmpty ? "百度网盘用户" : b
    }

    var vipLabel: String? {
        switch vipType {
        case 2: return "SVIP"
        case 1: return "VIP"
        default: return nil
        }
    }

    var isNearExpiry: Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(3600) >= expiresAt
    }
}

struct BaiduBoundFolder: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var path: String
    var displayName: String
    var includeSubfolders: Bool = true
    var lastSyncedAt: Date? = nil
    var lastSyncedCount: Int = 0
    /// Cloud `fsId`s explicitly removed from KTake by the user so future syncs will not re-import them.
    var ignoredFsIds: [Int64] = []

    enum CodingKeys: String, CodingKey {
        case id, path, displayName, includeSubfolders, lastSyncedAt, lastSyncedCount, ignoredFsIds
    }

    init(
        id: String,
        path: String,
        displayName: String,
        includeSubfolders: Bool = true,
        lastSyncedAt: Date? = nil,
        lastSyncedCount: Int = 0,
        ignoredFsIds: [Int64] = []
    ) {
        self.id = id
        self.path = path
        self.displayName = displayName
        self.includeSubfolders = includeSubfolders
        self.lastSyncedAt = lastSyncedAt
        self.lastSyncedCount = lastSyncedCount
        self.ignoredFsIds = ignoredFsIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        displayName = try c.decode(String.self, forKey: .displayName)
        includeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includeSubfolders) ?? true
        lastSyncedAt = try c.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        lastSyncedCount = try c.decodeIfPresent(Int.self, forKey: .lastSyncedCount) ?? 0
        ignoredFsIds = try c.decodeIfPresent([Int64].self, forKey: .ignoredFsIds) ?? []
    }

    static func normalizedPath(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "/" { return "/" }
        var result = t.hasPrefix("/") ? t : "/" + t
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

struct BaiduFileItem: Identifiable, Equatable, Sendable {
    let fsId: Int64
    let path: String
    let serverFilename: String
    let size: Int64
    let isDir: Bool
    let serverMtime: Int64
    let md5: String?

    var id: String { "\(fsId)-\(path)" }
    var fileExtension: String { (serverFilename as NSString).pathExtension.lowercased() }
}

struct BaiduCloudSongCandidate: Sendable {
    let fsId: Int64
    let remotePath: String
    let fileName: String
    let fileSize: Int64
    let isVideo: Bool
    let title: String
    let artist: String
    let album: String
    let isAccompaniment: Bool
    let lrcFsId: Int64?
    let pairedVideoFsId: Int64?
    let pairedVideoPath: String?
}

enum BaiduDevicePollResult: Sendable {
    case pending
    case slowDown
    case authorized(accessToken: String, refreshToken: String?, expiresIn: Int)
    case failed(String)
}

actor BaiduNetdiskClient {
    static let shared = BaiduNetdiskClient()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "aif", "aiff", "alac", "caf"
    ]
    static let videoExtensions: Set<String> = KtvMvService.allSupportedVideoExtensions

    /// Pure metadata parser for a remote Baidu path relative to a bound folder root.
    static func parseRemoteTrackMetadata(remotePath: String, boundRoot: String) -> (title: String, artist: String, album: String, isAccompaniment: Bool) {
        let normRoot = BaiduBoundFolder.normalizedPath(boundRoot)
        let normPath = BaiduBoundFolder.normalizedPath(remotePath)
        let fileName = (normPath as NSString).lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        let parsed = AudioMetadataReader.parseFilenameIdentity(stem)
        let isAcc = AudioMetadataReader.detectAccompanimentHint(stem)

        var relParent = (normPath as NSString).deletingLastPathComponent
        if normRoot != "/" {
            if relParent == normRoot {
                relParent = ""
            } else if relParent.hasPrefix(normRoot + "/") {
                relParent = String(relParent.dropFirst(normRoot.count))
            }
        }
        let segments = relParent.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        var artist = parsed.artist
        var album = ""
        if artist.isEmpty && !segments.isEmpty {
            let syntheticRoot = URL(fileURLWithPath: "/ktake-baidu-root", isDirectory: true)
            var syntheticFile = syntheticRoot
            for seg in segments { syntheticFile.appendPathComponent(seg, isDirectory: true) }
            syntheticFile.appendPathComponent(fileName)
            let inferred = AudioMetadataReader.inferFromFolderHierarchy(file: syntheticFile, watchRoot: syntheticRoot)
            if !inferred.artist.isEmpty { artist = inferred.artist }
            if !inferred.album.isEmpty { album = inferred.album }
        }
        let cleanTitle = parsed.title.isEmpty ? stem : parsed.title
        return (cleanTitle, artist.isEmpty ? "未知歌手" : artist, album, isAcc)
    }

    /// Pairs audio, video, and sibling `.lrc` entries discovered in a Baidu Netdisk folder.
    static func buildSongCandidates(from items: [BaiduFileItem], boundRoot: String) -> [BaiduCloudSongCandidate] {
        var lrcByDirAndStem: [String: Int64] = [:]
        var audioItems: [BaiduFileItem] = []
        var videoItems: [BaiduFileItem] = []

        for item in items where !item.isDir {
            let ext = item.fileExtension
            let dir = (item.path as NSString).deletingLastPathComponent.lowercased()
            let stem = LyricMatcher.normalized((item.serverFilename as NSString).deletingPathExtension)
            if ext == "lrc" {
                if !stem.isEmpty { lrcByDirAndStem["\(dir)|\(stem)"] = item.fsId }
            } else if audioExtensions.contains(ext) {
                audioItems.append(item)
            } else if videoExtensions.contains(ext) {
                videoItems.append(item)
            }
        }

        // Map videos by directory+normalized stem for smart Audio+MV pairing
        var pairedVideoIDs = Set<Int64>()
        var videoByKey: [String: BaiduFileItem] = [:]
        for v in videoItems {
            let dir = (v.path as NSString).deletingLastPathComponent.lowercased()
            let stem = LyricMatcher.normalized((v.serverFilename as NSString).deletingPathExtension)
            if !stem.isEmpty { videoByKey["\(dir)|\(stem)"] = v }
        }

        var result: [BaiduCloudSongCandidate] = []
        for a in audioItems {
            let dir = (a.path as NSString).deletingLastPathComponent.lowercased()
            let stem = LyricMatcher.normalized((a.serverFilename as NSString).deletingPathExtension)
            let key = "\(dir)|\(stem)"
            let meta = parseRemoteTrackMetadata(remotePath: a.path, boundRoot: boundRoot)
            let pairedVideo = videoByKey[key]
            if let pv = pairedVideo { pairedVideoIDs.insert(pv.fsId) }
            result.append(BaiduCloudSongCandidate(
                fsId: a.fsId,
                remotePath: a.path,
                fileName: a.serverFilename,
                fileSize: a.size,
                isVideo: false,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                isAccompaniment: meta.isAccompaniment,
                lrcFsId: lrcByDirAndStem[key],
                pairedVideoFsId: pairedVideo?.fsId,
                pairedVideoPath: pairedVideo?.path
            ))
        }
        for v in videoItems where !pairedVideoIDs.contains(v.fsId) {
            let dir = (v.path as NSString).deletingLastPathComponent.lowercased()
            let stem = LyricMatcher.normalized((v.serverFilename as NSString).deletingPathExtension)
            let key = "\(dir)|\(stem)"
            let meta = parseRemoteTrackMetadata(remotePath: v.path, boundRoot: boundRoot)
            result.append(BaiduCloudSongCandidate(
                fsId: v.fsId,
                remotePath: v.path,
                fileName: v.serverFilename,
                fileSize: v.size,
                isVideo: true,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                isAccompaniment: meta.isAccompaniment,
                lrcFsId: lrcByDirAndStem[key],
                pairedVideoFsId: nil,
                pairedVideoPath: nil
            ))
        }
        return result
    }

    // MARK: - OpenAPI Web OAuth 2.0 (QR / Password / SMS)

    static func buildOpenAPIAuthorizeURL(appKey: String, useCodeFlow: Bool, display: String = "popup") -> URL? {
        var comps = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "response_type", value: useCodeFlow ? "code" : "token"),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "redirect_uri", value: "oob"),
            URLQueryItem(name: "scope", value: "basic,netdisk"),
            URLQueryItem(name: "display", value: display),
            URLQueryItem(name: "force_login", value: "1"),
        ]
        return comps.url
    }

    static func parseOpenAPICallback(url: URL) -> BaiduOpenAPICallbackResult? {
        let lower = url.absoluteString.lowercased()
        let isCallbackHost = lower.contains("openapi.baidu.com/oauth/2.0/login_success")
            || lower.contains("access_token=")
            || (lower.contains("openapi.baidu.com") && (lower.contains("code=") || lower.contains("error=")))
        guard isCallbackHost else { return nil }

        func parseKV(_ raw: String?) -> [String: String] {
            guard let raw, !raw.isEmpty else { return [:] }
            var map: [String: String] = [:]
            for pair in raw.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let k = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                let v = String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(parts[1])
                map[k] = v
            }
            return map
        }

        var params = parseKV(url.query)
        for (k, v) in parseKV(url.fragment) { params[k] = v }

        if let token = params["access_token"], !token.isEmpty {
            let exp = Int(params["expires_in"] ?? "") ?? 2_592_000
            return .token(accessToken: token, expiresIn: exp)
        }
        if let code = params["code"], !code.isEmpty {
            return .code(code)
        }
        if let err = params["error_description"] ?? params["error"], !err.isEmpty {
            return .error(err)
        }
        return nil
    }

    func exchangeAuthorizationCode(code: String, appKey: String, secretKey: String) async throws -> (accessToken: String, refreshToken: String?, expiresIn: Int) {
        var comps = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")!
        comps.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "client_secret", value: secretKey),
            URLQueryItem(name: "redirect_uri", value: "oob"),
        ]
        guard let url = comps.url else { throw AppFailure(message: "授权码换取令牌地址无效。") }
        let (data, _) = try await session.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "百度网盘返回数据无法解析。")
        }
        if let err = json["error_description"] as? String ?? json["error"] as? String {
            throw AppFailure(message: "百度授权换取令牌失败：\(err)")
        }
        guard let token = json["access_token"] as? String, !token.isEmpty else {
            throw AppFailure(message: "未获取到有效的 access_token。")
        }
        return (token, json["refresh_token"] as? String, (json["expires_in"] as? Int) ?? 2_592_000)
    }

    // MARK: - OAuth 2.0 Device Code Flow

    func requestDeviceCode(appKey: String) async throws -> BaiduDeviceCodeResponse {
        var comps = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/device/code")!
        comps.queryItems = [
            URLQueryItem(name: "response_type", value: "device_code"),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "scope", value: "basic,netdisk"),
        ]
        guard let url = comps.url else { throw AppFailure(message: "百度网盘授权地址构造失败。") }
        let (data, _) = try await session.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "百度网盘返回数据无法解析。")
        }
        if let err = json["error_description"] as? String ?? json["error"] as? String {
            throw AppFailure(message: "申请百度授权码失败：\(err)")
        }
        guard let deviceCode = json["device_code"] as? String,
              let userCode = json["user_code"] as? String,
              let verificationURL = json["verification_url"] as? String else {
            throw AppFailure(message: "百度网盘未返回有效的设备授权码，请检查 AppKey。")
        }
        let qr = (json["qrcode_url"] as? String) ?? ""
        let expiresIn = (json["expires_in"] as? Int) ?? 300
        let interval = max(3, (json["interval"] as? Int) ?? 5)
        return BaiduDeviceCodeResponse(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: verificationURL,
            qrcodeURL: qr,
            expiresIn: expiresIn,
            interval: interval
        )
    }

    func pollDeviceToken(deviceCode: String, appKey: String, secretKey: String) async throws -> BaiduDevicePollResult {
        var comps = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")!
        comps.queryItems = [
            URLQueryItem(name: "grant_type", value: "device_token"),
            URLQueryItem(name: "code", value: deviceCode),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "client_secret", value: secretKey),
        ]
        guard let url = comps.url else { return .failed("地址无效") }
        let (data, _) = try await session.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failed("响应解析失败")
        }
        if let token = json["access_token"] as? String, !token.isEmpty {
            let refresh = json["refresh_token"] as? String
            let expiresIn = (json["expires_in"] as? Int) ?? 2_592_000
            return .authorized(accessToken: token, refreshToken: refresh, expiresIn: expiresIn)
        }
        let err = (json["error"] as? String) ?? ""
        if err == "authorization_pending" { return .pending }
        if err == "slow_down" { return .slowDown }
        let desc = (json["error_description"] as? String) ?? err
        return .failed(desc.isEmpty ? "授权已取消或超时" : desc)
    }

    func refreshAccessToken(refreshToken: String, appKey: String, secretKey: String) async throws -> (accessToken: String, refreshToken: String?, expiresIn: Int) {
        var comps = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")!
        comps.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "client_secret", value: secretKey),
        ]
        guard let url = comps.url else { throw AppFailure(message: "刷新令牌地址无效。") }
        let (data, _) = try await session.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty else {
            throw AppFailure(message: "百度网盘令牌已过期，请重新扫码登录。")
        }
        return (token, json["refresh_token"] as? String, (json["expires_in"] as? Int) ?? 2_592_000)
    }

    // MARK: - Web Cookie Auth & File APIs

    static let cookieAuthPrefix = "cookie:"
    static let webLoginURL = URL(string: "https://passport.baidu.com/v2/?login&u=https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain")!
    static let webBrowserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    static func cookieHeader(from accessToken: String) -> String? {
        guard accessToken.hasPrefix(cookieAuthPrefix) else { return nil }
        let raw = String(accessToken.dropFirst(cookieAuthPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private func makeWebRequest(url: URL, cookie: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(Self.webBrowserUA, forHTTPHeaderField: "User-Agent")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("https://pan.baidu.com/disk/main", forHTTPHeaderField: "Referer")
        return req
    }

    func fetchUserInfo(accessToken: String) async throws -> BaiduAccountSession {
        if let cookie = Self.cookieHeader(from: accessToken) {
            // 1. Try xpan uinfo with Cookie
            if let u1 = URL(string: "https://pan.baidu.com/rest/2.0/xpan/nas?method=uinfo") {
                if let (data, _) = try? await session.data(for: makeWebRequest(url: u1, cookie: cookie)),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   ((json["errno"] as? Int) ?? -1) == 0 {
                    return BaiduAccountSession(
                        accessToken: accessToken,
                        refreshToken: nil,
                        expiresAt: Date().addingTimeInterval(365 * 86_400),
                        baiduName: (json["baidu_name"] as? String) ?? "",
                        netdiskName: (json["netdisk_name"] as? String) ?? "",
                        avatarURL: json["avatar_url"] as? String,
                        vipType: (json["vip_type"] as? Int) ?? 0,
                        uk: (json["uk"] as? NSNumber)?.int64Value ?? 0
                    )
                }
            }
            // 2. Fallback to standard web loginStatus API
            let u2 = URL(string: "https://pan.baidu.com/api/loginStatus?clienttype=0&app_id=250528&web=1")!
            let (data, _) = try await session.data(for: makeWebRequest(url: u2, cookie: cookie))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AppFailure(message: "无法解析百度账号登录状态。")
            }
            if let errno = json["errno"] as? Int, errno != 0 {
                throw AppFailure(message: Self.describeErrno(errno))
            }
            let info = (json["login_info"] as? [String: Any]) ?? json
            let username = (info["username"] as? String) ?? (info["baidu_name"] as? String) ?? ""
            let uk = (info["uk"] as? NSNumber)?.int64Value ?? (info["uk_str"] as? String).flatMap(Int64.init) ?? 0
            let vip = (info["vip_identity"] as? Int) ?? (info["vip_type"] as? Int) ?? 0
            guard uk != 0 || !username.isEmpty else {
                throw AppFailure(message: "尚未检测到有效登录态，请在页面完成登录后重试。")
            }
            return BaiduAccountSession(
                accessToken: accessToken,
                refreshToken: nil,
                expiresAt: Date().addingTimeInterval(365 * 86_400),
                baiduName: username,
                netdiskName: username,
                avatarURL: info["photo_url"] as? String,
                vipType: vip,
                uk: uk
            )
        }

        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/nas")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "uinfo"),
            URLQueryItem(name: "access_token", value: accessToken),
        ]
        guard let url = comps.url else { throw AppFailure(message: "用户信息请求无效。") }
        var req = URLRequest(url: url)
        req.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "无法解析百度账号信息。")
        }
        if let errno = json["errno"] as? Int, errno != 0 {
            throw AppFailure(message: Self.describeErrno(errno))
        }
        return BaiduAccountSession(
            accessToken: accessToken,
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(2_592_000),
            baiduName: (json["baidu_name"] as? String) ?? "",
            netdiskName: (json["netdisk_name"] as? String) ?? "",
            avatarURL: json["avatar_url"] as? String,
            vipType: (json["vip_type"] as? Int) ?? 0,
            uk: (json["uk"] as? NSNumber)?.int64Value ?? 0
        )
    }

    func listDirectory(path: String, accessToken: String, start: Int = 0, limit: Int = 500) async throws -> [BaiduFileItem] {
        let dir = BaiduBoundFolder.normalizedPath(path)
        if let cookie = Self.cookieHeader(from: accessToken) {
            let page = max(1, (start / max(1, limit)) + 1)
            var comps = URLComponents(string: "https://pan.baidu.com/api/list")!
            comps.queryItems = [
                URLQueryItem(name: "dir", value: dir),
                URLQueryItem(name: "order", value: "name"),
                URLQueryItem(name: "desc", value: "0"),
                URLQueryItem(name: "num", value: "\(limit)"),
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "showempty", value: "0"),
                URLQueryItem(name: "clienttype", value: "0"),
                URLQueryItem(name: "app_id", value: "250528"),
            ]
            guard let url = comps.url else { throw AppFailure(message: "目录请求无效。") }
            let (data, _) = try await session.data(for: makeWebRequest(url: url, cookie: cookie))
            return try parseFileListJSON(data)
        }
        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/file")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "list"),
            URLQueryItem(name: "dir", value: dir),
            URLQueryItem(name: "order", value: "name"),
            URLQueryItem(name: "start", value: "\(start)"),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "web", value: "0"),
            URLQueryItem(name: "folder", value: "0"),
            URLQueryItem(name: "access_token", value: accessToken),
        ]
        guard let url = comps.url else { throw AppFailure(message: "目录请求无效。") }
        var req = URLRequest(url: url)
        req.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        return try parseFileListJSON(data)
    }

    func listAllMediaCandidates(in folderPath: String, recursive: Bool, accessToken: String) async throws -> [BaiduCloudSongCandidate] {
        let dir = BaiduBoundFolder.normalizedPath(folderPath)
        var collected: [BaiduFileItem] = []

        if let cookie = Self.cookieHeader(from: accessToken) {
            if recursive {
                var listAllSucceeded = false
                var cursor = 0
                var pages = 0
                while pages < 12 {
                    pages += 1
                    var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
                    comps.queryItems = [
                        URLQueryItem(name: "method", value: "listall"),
                        URLQueryItem(name: "path", value: dir),
                        URLQueryItem(name: "recursion", value: "1"),
                        URLQueryItem(name: "start", value: "\(cursor)"),
                        URLQueryItem(name: "limit", value: "1000"),
                        URLQueryItem(name: "web", value: "1"),
                    ]
                    guard let url = comps.url,
                          let (data, _) = try? await session.data(for: makeWebRequest(url: url, cookie: cookie)),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          ((json["errno"] as? Int) ?? -1) == 0 else {
                        break
                    }
                    listAllSucceeded = true
                    let pageItems = parseRawListArray(json["list"] as? [[String: Any]] ?? [])
                    collected.append(contentsOf: pageItems)
                    let hasMore = (json["has_more"] as? Int ?? 0) == 1
                    let nextCursor = (json["cursor"] as? Int) ?? (cursor + pageItems.count)
                    if !hasMore || pageItems.isEmpty || nextCursor <= cursor { break }
                    cursor = nextCursor
                }
                if !listAllSucceeded {
                    // Fallback: BFS walk using standard web `/api/list`
                    var queue: [String] = [dir]
                    var visited = Set<String>([dir])
                    var foldersScanned = 0
                    while !queue.isEmpty && foldersScanned < 40 {
                        let curDir = queue.removeFirst()
                        foldersScanned += 1
                        var pageStart = 0
                        while pageStart < 5000 {
                            let page = try await listDirectory(path: curDir, accessToken: accessToken, start: pageStart, limit: 500)
                            for entry in page {
                                if entry.isDir {
                                    if visited.insert(entry.path).inserted { queue.append(entry.path) }
                                } else {
                                    collected.append(entry)
                                }
                            }
                            if page.count < 500 { break }
                            pageStart += page.count
                        }
                    }
                }
            } else {
                var start = 0
                while start < 5000 {
                    let page = try await listDirectory(path: dir, accessToken: accessToken, start: start, limit: 500)
                    collected.append(contentsOf: page)
                    if page.count < 500 { break }
                    start += page.count
                }
            }
            return Self.buildSongCandidates(from: collected, boundRoot: dir)
        }

        if recursive {
            var cursor = 0
            var pages = 0
            while pages < 12 {
                pages += 1
                var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
                comps.queryItems = [
                    URLQueryItem(name: "method", value: "listall"),
                    URLQueryItem(name: "path", value: dir),
                    URLQueryItem(name: "recursion", value: "1"),
                    URLQueryItem(name: "start", value: "\(cursor)"),
                    URLQueryItem(name: "limit", value: "1000"),
                    URLQueryItem(name: "access_token", value: accessToken),
                ]
                guard let url = comps.url else { break }
                var req = URLRequest(url: url)
                req.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
                let (data, _) = try await session.data(for: req)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
                if let errno = json["errno"] as? Int, errno != 0 {
                    throw AppFailure(message: Self.describeErrno(errno))
                }
                let pageItems = parseRawListArray(json["list"] as? [[String: Any]] ?? [])
                collected.append(contentsOf: pageItems)
                let hasMore = (json["has_more"] as? Int ?? 0) == 1
                let nextCursor = (json["cursor"] as? Int) ?? (cursor + pageItems.count)
                if !hasMore || pageItems.isEmpty || nextCursor <= cursor { break }
                cursor = nextCursor
            }
        } else {
            var start = 0
            while start < 5000 {
                let page = try await listDirectory(path: dir, accessToken: accessToken, start: start, limit: 500)
                collected.append(contentsOf: page)
                if page.count < 500 { break }
                start += page.count
            }
        }
        return Self.buildSongCandidates(from: collected, boundRoot: dir)
    }

    func resolveDownloadLink(fsId: Int64, accessToken: String) async throws -> URL {
        if let cookie = Self.cookieHeader(from: accessToken) {
            var comps = URLComponents(string: "https://pan.baidu.com/api/filemetas")!
            comps.queryItems = [
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "fsids", value: "[\(fsId)]"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "clienttype", value: "0"),
                URLQueryItem(name: "app_id", value: "250528"),
            ]
            if let url = comps.url,
               let (data, _) = try? await session.data(for: makeWebRequest(url: url, cookie: cookie)),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let errno = json["errno"] as? Int, errno != 0 {
                    throw AppFailure(message: Self.describeErrno(errno))
                }
                let arr = (json["info"] as? [[String: Any]]) ?? (json["list"] as? [[String: Any]]) ?? []
                if let dlink = arr.first?["dlink"] as? String, !dlink.isEmpty,
                   let finalURL = URL(string: dlink) {
                    return finalURL
                }
            }
            var comps2 = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
            comps2.queryItems = [
                URLQueryItem(name: "method", value: "filemetas"),
                URLQueryItem(name: "fsids", value: "[\(fsId)]"),
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "web", value: "1"),
            ]
            guard let url2 = comps2.url else { throw AppFailure(message: "获取下载链接请求无效。") }
            let (data2, _) = try await session.data(for: makeWebRequest(url: url2, cookie: cookie))
            guard let json2 = try JSONSerialization.jsonObject(with: data2) as? [String: Any] else {
                throw AppFailure(message: "无法解析百度网盘文件元数据。")
            }
            if let errno = json2["errno"] as? Int, errno != 0 {
                throw AppFailure(message: Self.describeErrno(errno))
            }
            guard let list = json2["list"] as? [[String: Any]],
                  let dlink = list.first?["dlink"] as? String, !dlink.isEmpty,
                  let finalURL = URL(string: dlink) else {
                throw AppFailure(message: "百度网盘未返回该文件的下载链接（可能已被移动或删除）。")
            }
            return finalURL
        }

        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "filemetas"),
            URLQueryItem(name: "fsids", value: "[\(fsId)]"),
            URLQueryItem(name: "dlink", value: "1"),
            URLQueryItem(name: "access_token", value: accessToken),
        ]
        guard let url = comps.url else { throw AppFailure(message: "获取下载链接请求无效。") }
        var req = URLRequest(url: url)
        req.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "无法解析百度网盘文件元数据。")
        }
        if let errno = json["errno"] as? Int, errno != 0 {
            throw AppFailure(message: Self.describeErrno(errno))
        }
        guard let list = json["list"] as? [[String: Any]],
              let first = list.first,
              let dlink = first["dlink"] as? String, !dlink.isEmpty else {
            throw AppFailure(message: "百度网盘未返回该文件的下载链接（可能已被移动或删除）。")
        }
        let sep = dlink.contains("?") ? "&" : "?"
        var queryValueAllowed = CharacterSet.urlQueryAllowed
        queryValueAllowed.remove(charactersIn: "&=+#")
        let encoded = accessToken.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? accessToken
        guard let finalURL = URL(string: "\(dlink)\(sep)access_token=\(encoded)"),
              let sch = finalURL.scheme?.lowercased(), sch == "https" || sch == "http" else {
            throw AppFailure(message: "百度网盘下载链接无效。")
        }
        return finalURL
    }

    /// Streams a Baidu Netdisk file to `destination` with required `User-Agent: pan.baidu.com` & Cookie across redirects.
    func downloadFile(
        fsId: Int64,
        accessToken: String,
        to destination: URL,
        expectedSize: Int64? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let cookie = Self.cookieHeader(from: accessToken)
        let dlink = try await resolveDownloadLink(fsId: fsId, accessToken: accessToken)
        let delegate = BaiduRedirectDelegate(cookieHeader: cookie)
        let dlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { dlSession.finishTasksAndInvalidate() }

        var req = URLRequest(url: dlink)
        req.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        if let cookie {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            req.setValue("https://pan.baidu.com/disk/main", forHTTPHeaderField: "Referer")
        }
        let (asyncBytes, response) = try await dlSession.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AppFailure(message: "百度网盘下载失败（HTTP \(code)），请稍后重试或重新授权。")
        }
        let totalBytes = max(http.expectedContentLength, expectedSize ?? 0)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        var downloadSucceeded = false
        defer {
            try? handle.close()
            if !downloadSucceeded {
                try? FileManager.default.removeItem(at: destination)
            }
        }

        var received: Int64 = 0
        var chunk = Data()
        chunk.reserveCapacity(65_536)
        var lastEmit = Date.distantPast
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            chunk.append(byte)
            if chunk.count >= 65_536 {
                try handle.write(contentsOf: chunk)
                received += Int64(chunk.count)
                chunk.removeAll(keepingCapacity: true)
                let now = Date()
                if totalBytes > 0 && now.timeIntervalSince(lastEmit) >= 0.12 {
                    lastEmit = now
                    onProgress(min(0.99, Double(received) / Double(totalBytes)))
                }
            }
        }
        if !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
            received += Int64(chunk.count)
        }
        guard received > 64 else {
            try? FileManager.default.removeItem(at: destination)
            throw AppFailure(message: "下载到的音频文件为空。")
        }
        downloadSucceeded = true
        onProgress(1.0)
    }

    func downloadText(fsId: Int64, accessToken: String) async -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ktake-bd-lrc-\(UUID().uuidString).lrc")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? await downloadFile(fsId: fsId, accessToken: accessToken, to: tmp, onProgress: { _ in })) != nil,
              let data = try? Data(contentsOf: tmp) else { return nil }
        return AudioMetadataReader.decodeSidecarText(data)
    }

    private func parseFileListJSON(_ data: Data) throws -> [BaiduFileItem] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "无法解析百度网盘目录响应。")
        }
        if let errno = json["errno"] as? Int, errno != 0 {
            throw AppFailure(message: Self.describeErrno(errno))
        }
        return parseRawListArray(json["list"] as? [[String: Any]] ?? [])
    }

    private func parseRawListArray(_ rawList: [[String: Any]]) -> [BaiduFileItem] {
        rawList.compactMap { item in
            guard let fsId = (item["fs_id"] as? NSNumber)?.int64Value,
                  let path = item["path"] as? String,
                  let name = item["server_filename"] as? String else { return nil }
            return BaiduFileItem(
                fsId: fsId,
                path: path,
                serverFilename: name,
                size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                isDir: ((item["isdir"] as? NSNumber)?.intValue ?? 0) == 1,
                serverMtime: (item["server_mtime"] as? NSNumber)?.int64Value ?? 0,
                md5: item["md5"] as? String
            )
        }
    }

    static func describeErrno(_ errno: Int) -> String {
        switch errno {
        case -6: return "百度网盘登录凭证已失效，请重新扫码授权。"
        case -7: return "目录名非法或路径不存在。"
        case -9: return "网盘目录不存在或已被删除。"
        case 2: return "参数错误或无该目录访问权限（若应用未开通全盘权限，请先访问 /apps/<应用名>）。"
        case 31034: return "请求过于频繁，请稍后再试。"
        case 42213: return "当前应用没有全盘访问权限，请前往百度开放平台申请全盘权限或先浏览 /apps 目录。"
        default: return "百度网盘接口返回错误（errno=\(errno)）。"
        }
    }
}

private final class BaiduRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let cookieHeader: String?
    init(cookieHeader: String? = nil) { self.cookieHeader = cookieHeader }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var next = request
        next.setValue("pan.baidu.com", forHTTPHeaderField: "User-Agent")
        if let cookie = cookieHeader {
            next.setValue(cookie, forHTTPHeaderField: "Cookie")
            next.setValue("https://pan.baidu.com/disk/main", forHTTPHeaderField: "Referer")
        }
        completionHandler(next)
    }
}

// MARK: - Persistent Store

@MainActor
final class BaiduNetdiskStore: ObservableObject {
    private struct PersistedState: Codable {
        var credentials: BaiduOAuthCredentials
        var account: BaiduAccountSession?
        var boundFolders: [BaiduBoundFolder]
    }

    @Published var credentials = BaiduOAuthCredentials()
    @Published private(set) var account: BaiduAccountSession?
    @Published private(set) var boundFolders: [BaiduBoundFolder] = []
    @Published private(set) var isSyncing = false

    private var storeURL: URL {
        StorageLocations.dataRoot.appendingPathComponent("baidu-netdisk.json")
    }

    var isSignedIn: Bool { account != nil }

    init() {
        load()
    }

    func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let data = try? Data(contentsOf: storeURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        credentials = state.credentials
        account = state.account
        boundFolders = state.boundFolders
    }

    private func persist() {
        let state = PersistedState(credentials: credentials, account: account, boundFolders: boundFolders)
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    func saveCredentials(appKey: String, secretKey: String) {
        credentials = BaiduOAuthCredentials(
            appKey: appKey.trimmingCharacters(in: .whitespacesAndNewlines),
            secretKey: secretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        persist()
    }

    func saveAccount(_ session: BaiduAccountSession) {
        account = session
        persist()
    }

    func signOut() {
        account = nil
        persist()
    }

    func validAccessToken() async throws -> String {
        guard var current = account else {
            throw AppFailure(message: "尚未登录百度网盘，请先登录。")
        }
        if current.isNearExpiry,
           let refresh = current.refreshToken, !refresh.isEmpty,
           credentials.isConfigured {
            let refreshed = try await BaiduNetdiskClient.shared.refreshAccessToken(
                refreshToken: refresh,
                appKey: credentials.effectiveAppKey,
                secretKey: credentials.effectiveSecretKey
            )
            current.accessToken = refreshed.accessToken
            if let r = refreshed.refreshToken, !r.isEmpty { current.refreshToken = r }
            current.expiresAt = Date().addingTimeInterval(TimeInterval(refreshed.expiresIn))
            account = current
            persist()
        }
        return current.accessToken
    }

    @discardableResult
    func bindFolder(path: String, displayName: String? = nil, includeSubfolders: Bool = true) -> BaiduBoundFolder {
        let norm = BaiduBoundFolder.normalizedPath(path)
        let label = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (norm == "/" ? "百度网盘根目录" : (norm as NSString).lastPathComponent)
        if let idx = boundFolders.firstIndex(where: { $0.path == norm }) {
            boundFolders[idx].displayName = label
            boundFolders[idx].includeSubfolders = includeSubfolders
            persist()
            return boundFolders[idx]
        }
        let folder = BaiduBoundFolder(
            id: "baidu-" + UUID().uuidString.lowercased().prefix(8),
            path: norm,
            displayName: label,
            includeSubfolders: includeSubfolders
        )
        boundFolders.append(folder)
        persist()
        return folder
    }

    func removeBoundFolder(id: String) {
        boundFolders.removeAll { $0.id == id }
        persist()
    }

    /// Marks Baidu cloud `fsId`s as user-ignored so future folder syncs do not re-add them.
    func ignoreTracks(_ fsIdsByGroupID: [String: [Int64]]) {
        guard !fsIdsByGroupID.isEmpty else { return }
        var mutated = false
        for (groupID, fsIds) in fsIdsByGroupID where !fsIds.isEmpty {
            let folderID = groupID.hasPrefix("baidu:") ? String(groupID.dropFirst("baidu:".count)) : groupID
            guard let idx = boundFolders.firstIndex(where: { $0.id == folderID }) else { continue }
            var set = Set(boundFolders[idx].ignoredFsIds)
            let before = set.count
            for id in fsIds { set.insert(id) }
            if set.count != before {
                boundFolders[idx].ignoredFsIds = set.sorted()
                mutated = true
            }
        }
        if mutated { persist() }
    }

    func restoreIgnoredTracks(folderID: String) -> Int {
        guard let idx = boundFolders.firstIndex(where: { $0.id == folderID }) else { return 0 }
        let count = boundFolders[idx].ignoredFsIds.count
        guard count > 0 else { return 0 }
        boundFolders[idx].ignoredFsIds = []
        persist()
        return count
    }

    func recordSync(folderID: String, count: Int) {
        guard let idx = boundFolders.firstIndex(where: { $0.id == folderID }) else { return }
        boundFolders[idx].lastSyncedAt = Date()
        boundFolders[idx].lastSyncedCount = count
        persist()
    }

    func setSyncing(_ syncing: Bool) {
        isSyncing = syncing
    }
}
