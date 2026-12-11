import Foundation

struct PlayAlongAnalysis {
    let interpreter: URL
    let runtime: URL
    let script: URL
    let bundledScores: URL

    static func configured(in bundle: Bundle = .main) -> Self? {
        guard let settings = bundle.object(forInfoDictionaryKey: "KTakePlayAlongAnalysis") as? [String: String],
              let python = settings["Interpreter"], let environment = settings["Runtime"],
              let resources = bundle.resourceURL,
              let script = bundle.url(forResource: "AnalyzePlayAlong", withExtension: "py") else { return nil }
        return Self(interpreter: URL(fileURLWithPath: python), runtime: URL(fileURLWithPath: environment),
                    script: script, bundledScores: resources.appendingPathComponent("SongLibrary/PlayAlong"))
    }

    func chart(for audio: URL, lyrics: URL?, cache: URL) throws -> PlayAlongChart {
        let audioID = try PlayAlongChart.fingerprint(of: audio)
        let lyricsID = try lyrics.map { try PlayAlongChart.fingerprint(of: $0) } ?? "instrumental"
        let analysisID = try PlayAlongChart.fingerprint(of: script).prefix(12)
        let result = cache.appendingPathComponent("v1-\(analysisID)-\(audioID)-\(lyricsID).json")
        if let cached = try? PlayAlongChart.load(from: result, fingerprint: audioID) { return cached }
        try Task.checkCancellation()

        let files = FileManager.default
        let temporary = cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        let generated = temporary.appendingPathComponent("chart.json")
        let process = Process()
        process.executableURL = interpreter
        var arguments = [script.path, audio.path, generated.path, "--beat-checkpoint",
                         runtime.appendingPathComponent("final0.ckpt").path]
        if let lyrics { arguments += ["--lyrics", lyrics.path] }
        if let existing = seed(matching: audioID) { arguments += ["--base-chart", existing.path] }
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PYTHONPATH"] = runtime.appendingPathComponent("python").path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["NUMBA_CACHE_DIR"] = cache.appendingPathComponent("Numba").path
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.10)
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw AppFailure(message: "自动制谱失败。请检查音频和本地分析环境。")
        }
        let chart = try PlayAlongChart.load(from: generated, fingerprint: audioID)
        try Data(contentsOf: generated).write(to: result, options: .atomic)
        return chart
    }

    private func seed(matching fingerprint: String) -> URL? {
        let scores = (try? FileManager.default.contentsOfDirectory(at: bundledScores, includingPropertiesForKeys: nil)) ?? []
        return scores.first { url in
            url.pathExtension == "json" && (try? PlayAlongChart.load(from: url, fingerprint: fingerprint)) != nil
        }
    }
}
