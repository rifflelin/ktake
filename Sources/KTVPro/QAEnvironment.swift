import Foundation

/// Test-only runtime isolation and native file-dialog stubs.
/// Completely inactive unless `KTAKE_QA_*` environment variables are explicitly set.
enum QAEnvironment {
    static var dataDirectoryOverride: URL? {
        guard let raw = ProcessInfo.processInfo.environment["KTAKE_QA_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    static var isActive: Bool {
        dataDirectoryOverride != nil ||
            ProcessInfo.processInfo.environment["KTAKE_QA_DEFAULTS_SUITE"]?.isEmpty == false ||
            ProcessInfo.processInfo.environment["KTAKE_QA_DIALOG_QUEUE"]?.isEmpty == false
    }

    static let defaults: UserDefaults = {
        if let suite = ProcessInfo.processInfo.environment["KTAKE_QA_DEFAULTS_SUITE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suite.isEmpty,
           let ud = UserDefaults(suiteName: suite) {
            return ud
        }
        return .standard
    }()

    private static let queueLock = NSLock()

    private struct DialogEntry: Codable {
        let kind: String // "open" or "save"
        let paths: [String]
    }

    /// Consumes the next queued file dialog response when `KTAKE_QA_DIALOG_QUEUE` is configured.
    /// Returns `nil` when not in QA mode or when no matching entry is queued (falling back to native panel).
    private static func dequeue(kind: String) -> [URL]? {
        guard let queuePath = ProcessInfo.processInfo.environment["KTAKE_QA_DIALOG_QUEUE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !queuePath.isEmpty else { return nil }
        queueLock.lock()
        defer { queueLock.unlock() }
        let url = URL(fileURLWithPath: queuePath)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.isEmpty else { return nil }
        guard let idx = lines.firstIndex(where: { line in
            guard let data = line.data(using: .utf8),
                  let entry = try? JSONDecoder().decode(DialogEntry.self, from: data) else { return false }
            return entry.kind == kind
        }) else { return nil }
        let line = lines.remove(at: idx)
        let remaining = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        try? remaining.write(to: url, atomically: true, encoding: .utf8)
        guard let data = line.data(using: .utf8),
              let entry = try? JSONDecoder().decode(DialogEntry.self, from: data),
              !entry.paths.isEmpty else { return nil }
        return entry.paths.map { URL(fileURLWithPath: $0) }
    }

    static func dequeueOpenURLs() -> [URL]? { dequeue(kind: "open") }
    static func dequeueOpenURL() -> URL? { dequeue(kind: "open")?.first }
    static func dequeueSaveURL() -> URL? { dequeue(kind: "save")?.first }
}
