import Foundation
import Network

/// Local loopback (`127.0.0.1`) progressive HTTP/1.1 Range server that lets `AVPlayer` stream
/// a remote MP4/fMP4 video **instantly** (< 0.5s) while simultaneously downloading & caching it
/// once to a local file for permanent offline playback.
///
/// - Zero double-bandwidth for sequential playback: serves bytes directly from the growing local file.
/// - Instant far-seeking: if `AVPlayer` requests a byte range far ahead of the sequential download,
///   forwards that exact `Range` request upstream with the original custom HTTP headers.
/// - Always serves `Content-Type: video/mp4` + `Accept-Ranges: bytes` so `.m4s` DASH fMP4 streams
///   play natively in `AVPlayer` with hardware H.264/HEVC decoding.
final class StreamingVideoProxy: @unchecked Sendable {
    private let remoteURL: URL
    private let headers: [String: String]
    private let cacheFileURL: URL
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let onComplete: @Sendable (URL?) -> Void

    private let ioQueue = DispatchQueue(label: "ktake.streamproxy.io", qos: .userInitiated)
    private let serverQueue = DispatchQueue(label: "ktake.streamproxy.net", qos: .userInitiated)

    private var listener: NWListener?
    private var port: UInt16 = 0
    private var downloadSession: URLSession?
    private var cacheTask: Task<Void, Never>?
    private var writeHandle: FileHandle?

    private let stateLock = NSLock()
    private var totalLength: Int64 = -1
    private var downloadedBytes: Int64 = 0
    private var downloadFinished = false
    private var downloadFailed = false
    private var stopped = false
    private var metaWaiters: [() -> Void] = []
    private var dataWaiters: [() -> Void] = []
    private var completedCallbackFired = false

    var localPlaybackURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/\(token)/mv.mp4")
    }

    init(
        remoteURL: URL,
        headers: [String: String],
        cacheFileURL: URL,
        onComplete: @escaping @Sendable (URL?) -> Void
    ) {
        self.remoteURL = remoteURL
        self.headers = headers
        self.cacheFileURL = cacheFileURL
        self.onComplete = onComplete
    }

    /// Starts both the loopback HTTP Range listener and the background sequential cache download.
    /// Returns the local `http://127.0.0.1:<port>/.../mv.mp4` URL immediately once the listener binds.
    func start() async throws -> URL {
        FileManager.default.createFile(atPath: cacheFileURL.path, contents: nil)
        writeHandle = try FileHandle(forWritingTo: cacheFileURL)

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            var resumed = false
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed, let p = nwListener.port?.rawValue, p > 0 {
                        resumed = true
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if !resumed {
                        resumed = true
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if !resumed {
                        resumed = true
                        cont.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            nwListener.start(queue: serverQueue)
        }
        self.port = boundPort

        // Kick off RFC 9110 Range-chunked background cache loop (512 KB initial chunk + 1.5 MB chunks)
        // so throttled CDNs deliver full burst speed while caching once to disk.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 600
        let sess = URLSession(configuration: cfg)
        self.downloadSession = sess
        self.cacheTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runRangeCacheLoop(session: sess)
        }

        guard let url = localPlaybackURL else {
            throw AppFailure(message: "无法启动本地视频流代理。")
        }
        return url
    }

    /// Waits briefly (up to `timeoutSec`) for HTTP metadata & first chunk to arrive so AVPlayer opens immediately.
    func waitUntilStreamReady(timeoutSec: Double = 3.0) async {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline && !Task.isCancelled {
            let ready = stateLock.withLock {
                stopped || downloadFailed || (totalLength > 0 && downloadedBytes >= min(totalLength, 65_536))
            }
            if ready { return }
            do {
                try await Task.sleep(nanoseconds: 40_000_000)
            } catch {
                return
            }
        }
    }

    func stop() {
        let shouldFailCallback: Bool = stateLock.withLock {
            if stopped { return false }
            stopped = true
            let fire = !completedCallbackFired
            completedCallbackFired = true
            let m = metaWaiters; metaWaiters.removeAll()
            let d = dataWaiters; dataWaiters.removeAll()
            serverQueue.async {
                m.forEach { $0() }
                d.forEach { $0() }
            }
            return fire
        }
        cacheTask?.cancel()
        cacheTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        listener?.cancel()
        listener = nil
        ioQueue.async { [weak self] in
            try? self?.writeHandle?.close()
            self?.writeHandle = nil
        }
        if shouldFailCallback {
            onComplete(nil)
        }
    }

    // MARK: - RFC 9110 Range-Chunked Sequential Caching

    private func runRangeCacheLoop(session: URLSession) async {
        let initialChunkSize: Int64 = 524_288     // 512 KB for fast ftyp/moov/first keyframes
        let steadyChunkSize: Int64 = 1_572_864    // 1.5 MB chunks avoid per-connection CDN throttling

        var cursor: Int64 = 0
        var knownTotal: Int64 = -1

        while !Task.isCancelled && !stateLock.withLock({ stopped }) {
            let chunkLen = (cursor == 0) ? initialChunkSize : steadyChunkSize
            let reqEnd = (knownTotal > 0) ? min(knownTotal - 1, cursor + chunkLen - 1) : (cursor + chunkLen - 1)

            var fetchedData: Data? = nil
            var fetchedHTTP: HTTPURLResponse? = nil

            for attempt in 0..<3 {
                if Task.isCancelled || stateLock.withLock({ stopped }) { return }
                var req = URLRequest(url: remoteURL)
                req.timeoutInterval = 35
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                req.setValue("bytes=\(cursor)-\(reqEnd)", forHTTPHeaderField: "Range")
                do {
                    let (data, resp) = try await session.data(for: req)
                    if let http = resp as? HTTPURLResponse, !data.isEmpty {
                        let validStatus = (cursor == 0) ? (200...299).contains(http.statusCode) : (http.statusCode == 206)
                        if validStatus {
                            fetchedData = data
                            fetchedHTTP = http
                            break
                        }
                    }
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                } catch {
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                }
            }

            guard let data = fetchedData, let http = fetchedHTTP else {
                closeWriteHandle()
                markDownloadFailed()
                return
            }

            // Parse total size from Content-Range (206) or fallback to Content-Length (200)
            if knownTotal <= 0 {
                if http.statusCode == 206, let crTotal = Self.parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range")) {
                    knownTotal = crTotal
                } else if http.statusCode == 200 {
                    knownTotal = max(http.expectedContentLength, Int64(data.count))
                }
                if knownTotal > 0 {
                    let totalCopy = knownTotal
                    let waiters: [() -> Void] = stateLock.withLock {
                        totalLength = totalCopy
                        let w = metaWaiters
                        metaWaiters.removeAll()
                        return w
                    }
                    serverQueue.async { waiters.forEach { $0() } }
                }
            }

            // Append chunk to cache file on ioQueue
            let writeOk: Bool = await withCheckedContinuation { cont in
                ioQueue.async { [weak self] in
                    guard let self, let h = self.writeHandle else {
                        cont.resume(returning: false)
                        return
                    }
                    do {
                        try h.write(contentsOf: data)
                        cont.resume(returning: true)
                    } catch {
                        cont.resume(returning: false)
                    }
                }
            }
            guard writeOk else {
                closeWriteHandle()
                markDownloadFailed()
                return
            }

            cursor += Int64(data.count)
            let waiters: [() -> Void] = stateLock.withLock {
                downloadedBytes = cursor
                let w = dataWaiters
                dataWaiters.removeAll()
                return w
            }
            serverQueue.async { waiters.forEach { $0() } }

            // Done if 200 OK delivered whole file or we reached knownTotal
            if http.statusCode == 200 || (knownTotal > 0 && cursor >= knownTotal) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    ioQueue.async { [weak self] in
                        try? self?.writeHandle?.close()
                        self?.writeHandle = nil
                        cont.resume()
                    }
                }
                let (allWaiters, fireCallback): ([() -> Void], Bool) = stateLock.withLock {
                    if totalLength <= 0 { totalLength = cursor }
                    downloadFinished = true
                    let w = metaWaiters + dataWaiters
                    metaWaiters.removeAll()
                    dataWaiters.removeAll()
                    let fire = !completedCallbackFired && !stopped
                    completedCallbackFired = true
                    return (w, fire)
                }
                serverQueue.async { allWaiters.forEach { $0() } }
                if fireCallback { onComplete(cacheFileURL) }
                return
            }
        }
    }

    private func closeWriteHandle() {
        ioQueue.async { [weak self] in
            try? self?.writeHandle?.close()
            self?.writeHandle = nil
        }
    }

    private static func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let tail = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard tail != "*", let total = Int64(tail), total > 0 else { return nil }
        return total
    }

    private func markDownloadFailed() {
        let (waiters, fireCallback): ([() -> Void], Bool) = stateLock.withLock {
            downloadFailed = true
            let w = metaWaiters + dataWaiters
            metaWaiters.removeAll()
            dataWaiters.removeAll()
            let fire = !completedCallbackFired
            completedCallbackFired = true
            return (w, fire)
        }
        serverQueue.async { waiters.forEach { $0() } }
        if fireCallback { onComplete(nil) }
    }

    // MARK: - Loopback HTTP/1.1 Range Server

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: serverQueue)
        receiveHTTPRequest(conn, accumulated: Data())
    }

    private func receiveHTTPRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = accumulated
            if let data { buf.append(data) }
            if let headerRange = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buf[..<headerRange.lowerBound]
                self.dispatchHTTPRequest(conn, headerData: headerData)
            } else if isComplete || buf.count > 32_768 {
                conn.cancel()
            } else {
                self.receiveHTTPRequest(conn, accumulated: buf)
            }
        }
    }

    private func dispatchHTTPRequest(_ conn: NWConnection, headerData: Data) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            conn.cancel(); return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { conn.cancel(); return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        guard (method == "GET" || method == "HEAD"), path == "/\(token)/mv.mp4" else {
            sendSimple(conn, status: "404 Not Found")
            return
        }

        var rangeHeader: String? = nil
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if k == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        waitForMetadata { [weak self] total in
            guard let self else { conn.cancel(); return }
            guard total > 0 else {
                self.sendSimple(conn, status: "502 Bad Gateway")
                return
            }

            let isRangeRequest = (rangeHeader != nil)
            let (start, end): (Int64, Int64)
            if let rh = rangeHeader {
                guard let parsed = Self.parseRange(rh, totalLength: total) else {
                    self.sendSimple(conn, status: "416 Range Not Satisfiable")
                    return
                }
                (start, end) = parsed
            } else {
                (start, end) = (0, total - 1)
            }
            guard start >= 0, end >= start, end < total else {
                self.sendSimple(conn, status: "416 Range Not Satisfiable")
                return
            }
            let contentLength = end - start + 1

            var resp = isRangeRequest ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            resp += "Content-Type: video/mp4\r\n"
            resp += "Accept-Ranges: bytes\r\n"
            resp += "Content-Length: \(contentLength)\r\n"
            if isRangeRequest {
                resp += "Content-Range: bytes \(start)-\(end)/\(total)\r\n"
            }
            resp += "Connection: close\r\n\r\n"

            let headerBytes = Data(resp.utf8)
            if method == "HEAD" {
                conn.send(content: headerBytes, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            let curDownloaded = self.stateLock.withLock { self.downloadedBytes }
            let isDone = self.stateLock.withLock { self.downloadFinished }
            // If request is far ahead of the sequential download (> 2 MB ahead), proxy directly upstream for instant seek!
            if !isDone && start > curDownloaded + 2_097_152 {
                self.streamUpstreamRange(conn: conn, start: start, end: end, total: total)
                return
            }

            conn.send(content: headerBytes, completion: .contentProcessed { [weak self] err in
                guard let self, err == nil else { conn.cancel(); return }
                self.streamFromCacheFile(conn: conn, cursor: start, end: end)
            })
        }
    }

    private func streamFromCacheFile(conn: NWConnection, cursor: Int64, end: Int64) {
        if cursor > end {
            conn.cancel()
            return
        }
        let (avail, finished, failed, isStopped) = stateLock.withLock {
            (downloadedBytes, downloadFinished, downloadFailed, stopped)
        }
        if isStopped || (failed && cursor >= avail) {
            conn.cancel()
            return
        }
        if cursor < avail {
            let chunkMax: Int64 = 131_072 // 128 KB chunks
            let toRead = Int(min(chunkMax, min(end, avail - 1) - cursor + 1))
            var chunk: Data? = nil
            if let reader = try? FileHandle(forReadingFrom: cacheFileURL) {
                defer { try? reader.close() }
                try? reader.seek(toOffset: UInt64(cursor))
                chunk = try? reader.read(upToCount: toRead)
            }
            guard let data = chunk, !data.isEmpty else {
                conn.cancel()
                return
            }
            let nextCursor = cursor + Int64(data.count)
            conn.send(content: data, completion: .contentProcessed { [weak self] err in
                guard let self, err == nil else { conn.cancel(); return }
                self.streamFromCacheFile(conn: conn, cursor: nextCursor, end: end)
            })
        } else if finished {
            conn.cancel()
        } else {
            waitForMoreData { [weak self] in
                self?.streamFromCacheFile(conn: conn, cursor: cursor, end: end)
            }
        }
    }

    private func streamUpstreamRange(conn: NWConnection, start: Int64, end: Int64, total: Int64) {
        // Cap single upstream burst to 4 MB so AVPlayer seeking stays snappy & memory-bounded
        let cappedEnd = min(end, start + 4_194_303)
        var req = URLRequest(url: remoteURL)
        req.timeoutInterval = 30
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=\(start)-\(cappedEnd)", forHTTPHeaderField: "Range")

        URLSession.shared.dataTask(with: req) { data, resp, err in
            guard err == nil, let data, !data.isEmpty,
                  let http = resp as? HTTPURLResponse, http.statusCode == 206,
                  start + Int64(data.count) - 1 < total else {
                conn.cancel()
                return
            }
            let actualEnd = start + Int64(data.count) - 1
            var hdr = "HTTP/1.1 206 Partial Content\r\n"
            hdr += "Content-Type: video/mp4\r\n"
            hdr += "Accept-Ranges: bytes\r\n"
            hdr += "Content-Length: \(data.count)\r\n"
            hdr += "Content-Range: bytes \(start)-\(actualEnd)/\(total)\r\n"
            hdr += "Connection: close\r\n\r\n"
            var full = Data(hdr.utf8)
            full.append(data)
            conn.send(content: full, completion: .contentProcessed { _ in conn.cancel() })
        }.resume()
    }

    private func waitForMetadata(_ block: @escaping @Sendable (Int64) -> Void) {
        let immediate: Int64? = stateLock.withLock {
            if totalLength > 0 { return totalLength }
            if downloadFailed || stopped { return 0 }
            metaWaiters.append { [weak self] in
                let len = self?.stateLock.withLock { self?.totalLength ?? 0 } ?? 0
                block(len)
            }
            return nil
        }
        if let immediate { block(immediate) }
    }

    private func waitForMoreData(_ block: @escaping @Sendable () -> Void) {
        let shouldWait: Bool = stateLock.withLock {
            if downloadFinished || downloadFailed || stopped { return false }
            dataWaiters.append(block)
            return true
        }
        if !shouldWait { block() }
    }

    private func sendSimple(_ conn: NWConnection, status: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    private static func parseRange(_ header: String, totalLength: Int64) -> (Int64, Int64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let sStr = bounds[0].trimmingCharacters(in: .whitespaces)
        let eStr = bounds[1].trimmingCharacters(in: .whitespaces)
        if sStr.isEmpty {
            guard let suffix = Int64(eStr), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return (start, totalLength - 1)
        }
        guard let start = Int64(sStr), start >= 0 else { return nil }
        let end: Int64
        if eStr.isEmpty {
            end = totalLength - 1
        } else {
            guard let parsedEnd = Int64(eStr) else { return nil }
            end = min(totalLength - 1, parsedEnd)
        }
        return (start, end)
    }
}
