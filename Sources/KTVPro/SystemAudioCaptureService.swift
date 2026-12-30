import Accelerate
import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreImage
import CoreMedia
import Darwin
import Foundation
import QuartzCore
import ScreenCaptureKit

struct CapturableMediaTarget: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case systemAudio
        case window(pid: pid_t, bundleID: String, windowID: CGWindowID)
        case application(pid: pid_t, bundleID: String)
    }

    let id: String
    let displayName: String
    let windowTitle: String
    let kind: Kind
    let isLikelyMediaApp: Bool

    var hasVideoWindow: Bool {
        switch kind {
        case .window, .systemAudio: return true
        case .application: return false
        }
    }

    var suggestedSongTitle: String {
        if case .systemAudio = kind { return "" }
        let trimmed = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != displayName else { return "" }
        var cleaned = trimmed
        for suffix in [
            " - Google Chrome", " - Safari", " - Microsoft Edge", " - Arc", " - Firefox",
            " - Brave", " - YouTube", " _哔哩哔哩_bilibili", "_哔哩哔哩_bilibili", " - 哔哩哔哩"
        ] {
            if cleaned.hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned
    }
}

struct SystemCaptureOutput: Sendable {
    let audioURL: URL
    let videoURL: URL?
    let durationSec: Double
}

struct LiveTakeBackingOutput: Sendable {
    let instURL: URL
    let origURL: URL
    let videoURL: URL?
    let durationSec: Double
    var firstHostTime: UInt64? = nil
    var stretchLatencySec: Double = 0
}

/// Native macOS 14+ ScreenCaptureKit + macOS 14.2+ CoreAudio Process Tap stage-integrated live capture engine.
/// - Streams target browser/app video straight onto KTake's center stage (latency-compensated to match live AI vocal removal)
/// - Runs real-time sliding-window CoreML vocal removal (`极速消人声`, 0.56s stride on 1.47s window) + ±6 st Signalsmith Stretch pitch shift
/// - Auto-mutes external source audio on macOS 14.2+ via `CATapDescription.muteBehavior = .mutedWhenTapped` (excluding KTake)
/// - Supports synchronized live vocal take recording & optional full-session library archiving
@MainActor
final class SystemAudioCaptureService: ObservableObject {
    @Published private(set) var targets: [CapturableMediaTarget] = []
    @Published private(set) var loadingTargets = false
    @Published private(set) var isCapturing = false
    @Published private(set) var isRecordingTakeVideo = false
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var hasLiveVideo = false
    @Published private(set) var liveVideoWidth: Int = 1920
    @Published private(set) var liveVideoHeight: Int = 1080
    @Published private(set) var hasReceivedFirstVideoFrame = false
    @Published private(set) var canInteractWithTargetWindow = false
    @Published private(set) var accessibilityTrusted: Bool = AXIsProcessTrusted()
    @Published private(set) var interactionHint: String?
    @Published private(set) var liveMonitorActive = false
    @Published private(set) var liveBuffering = false
    @Published private(set) var sourceAutoMuted = false
    @Published private(set) var singleAppMuted = false
    @Published private(set) var isRecordingArchiveClip = false
    @Published private(set) var archiveClipSeconds: Double = 0
    @Published private(set) var adaptiveStrideSeconds: Double = 0.56
    @Published private(set) var activeEngineBackendLabel: String = ""
    @Published private(set) var activeTargetName = ""
    @Published private(set) var activeSongTitle = ""
    @Published private(set) var activeArtist = ""
    @Published var liveVocalBlend: Float = 0 {
        didSet {
            let clamped = max(0, min(1, liveVocalBlend))
            if abs(clamped - liveVocalBlend) > 0.0001 { liveVocalBlend = clamped; return }
            liveMonitor?.vocalBlend = clamped
            let isOrig = clamped >= 0.99
            if liveMonitorPreferOriginal != isOrig {
                liveMonitorPreferOriginal = isOrig
            }
        }
    }
    @Published var liveMonitorPreferOriginal = false {
        didSet {
            let targetBlend: Float = liveMonitorPreferOriginal ? 1.0 : 0.0
            if (liveMonitorPreferOriginal && liveVocalBlend < 0.99) || (!liveMonitorPreferOriginal && liveVocalBlend >= 0.99) {
                liveVocalBlend = targetBlend
            }
            liveMonitor?.vocalBlend = liveVocalBlend
        }
    }
    @Published var liveMonitorVolume: Float = 0.85 {
        didSet { liveMonitor?.outputGain = liveMonitorVolume }
    }
    @Published var livePitchSemitones: Int = 0 {
        didSet {
            let clamped = max(-6, min(6, livePitchSemitones))
            if clamped != livePitchSemitones { livePitchSemitones = clamped; return }
            liveMonitor?.setPitchSemitones(clamped)
        }
    }
    @Published private(set) var liveSeparationChunksProcessed = 0
    @Published private(set) var liveDeadlineMisses = 0
    @Published private(set) var liveBacklogDrops = 0
    @Published private(set) var permissionDenied = false
    @Published private(set) var appBundleReplacedOnDisk = false
    @Published private(set) var statusText = ""
    @Published private(set) var errorText: String?

    private struct ExecutableFingerprint: Equatable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let launchExecutableFingerprint = SystemAudioCaptureService.currentExecutableFingerprint()

    private var stream: SCStream?
    private var outputBridge: CaptureStreamBridge?
    private var liveMonitor: LiveStreamRemovalMonitor?
    private var processTap: (any ExternalAudioTapHandle)?
    private var frameTimer: Timer?
    private var captureStagingDir: URL?
    private var captureAudioURL: URL?
    private var captureVideoURL: URL?
    private var captureStartedAt: Date?
    private var clipStartedAt: Date?
    private var activeTargetPID: pid_t?
    private var activeTargetBundleID: String?
    private var activeTargetWindowID: CGWindowID?
    private var activeStreamConfig: SCStreamConfiguration?
    private var lastResizeCheckAt: Date = .distantPast
    private var interactionHintTask: Task<Void, Never>?

    private static let likelyMediaKeywords: [String] = [
        "music", "qqmusic", "netease", "cloudmusic", "spotify", "safari", "chrome",
        "edge", "arc", "firefox", "brave", "bilibili", "vlc", "iina", "quicktime",
        "youtube", "kugou", "kuwo", "potplayer"
    ]

    private static func currentExecutableFingerprint() -> ExecutableFingerprint? {
        guard let path = Bundle.main.executablePath else { return nil }
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return ExecutableFingerprint(
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    /// Detects whether this running process's `.app` bundle was rebuilt, replaced, or moved on disk
    /// while KTake remained open. On macOS, unlinking a running executable causes `tccd`'s
    /// `proc_pidpath_audittoken()` to fail with `ENOENT`, producing a misleading TCC ScreenCapture denial.
    private func isRunningBundleReplacedOnDisk() -> Bool {
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let resolvedLen = proc_pidpath(getpid(), &pathBuf, UInt32(pathBuf.count))
        if resolvedLen <= 0 {
            return true
        }
        if let launchFP = launchExecutableFingerprint {
            guard let currentFP = Self.currentExecutableFingerprint(), currentFP == launchFP else {
                return true
            }
        }
        return false
    }

    private static let staleBundleGuidance = "应用已更新，请重启 KTake 后继续使用，无需重新开启录屏权限。"

    func relaunchCurrentAppBundle() {
        let bundleURL = Bundle.main.bundleURL
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            errorText = "未在原路径找到新版 KTake.app（\(bundleURL.path)），请手动重新打开应用。"
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { [weak self] _, err in
            DispatchQueue.main.async {
                if let err {
                    self?.errorText = "自动重启失败：\(err.localizedDescription)，请手动退出并重新打开 KTake。"
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    var onStreamStoppedExternally: ((String) -> Void)?

    func requestScreenCapturePermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    struct CaptureWindowCandidate: Sendable {
        let windowID: CGWindowID
        let pid: pid_t
        let bundleID: String
        let appName: String
        let title: String
        let width: Double
        let height: Double
        let windowLayer: Int
        let isOnScreen: Bool
        let isActive: Bool
    }

    struct CaptureAppCandidate: Sendable {
        let pid: pid_t
        let bundleID: String
        let appName: String
    }

    private static let ignoredSystemBundlePrefixes = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.spotlight",
        "com.apple.systemuiserver",
        "com.apple.windowmanager",
        "com.apple.wallpaper",
        "com.apple.screencaptureui",
        "com.apple.textinputmenuagent",
        "com.apple.autofill"
    ]

    private static let ignoredSystemAppNames: Set<String> = [
        "window server", "dock", "control center", "notification center",
        "spotlight", "systemuiserver", "wallpaper", "autofill",
        "控制中心", "通知中心", "聚焦", "程序坞", "墙纸"
    ]

    private nonisolated static func isHelperOrBackgroundProcess(appName: String, bundleID: String) -> Bool {
        let lowerName = appName.lowercased()
        let lowerBundle = bundleID.lowercased()
        if lowerName.contains("helper") || lowerName.contains("renderer")
            || lowerName.contains("crashpad") || lowerName.contains("webcontent")
            || lowerName.contains("networking") || lowerName.contains("gpu process")
            || lowerName.contains("plugin host") {
            return true
        }
        if lowerBundle.contains(".helper") || lowerBundle.contains(".xpc")
            || lowerBundle.hasSuffix(".renderer") || lowerBundle.hasSuffix(".gpu") {
            return true
        }
        return false
    }

    private nonisolated static func isSystemChromeApp(appName: String, bundleID: String) -> Bool {
        let lowerName = appName.lowercased()
        let lowerBundle = bundleID.lowercased()
        if ignoredSystemAppNames.contains(lowerName) { return true }
        return ignoredSystemBundlePrefixes.contains { lowerBundle.hasPrefix($0) }
    }

    private nonisolated static func normalizedWindowTitle(_ title: String, appName: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.caseInsensitiveCompare(appName) == .orderedSame { return "" }
        return trimmed
    }

    private nonisolated static func isBetterWindow(_ lhs: CaptureWindowCandidate, than rhs: CaptureWindowCandidate) -> Bool {
        if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
        if lhs.isActive != rhs.isActive { return lhs.isActive }
        let lhsArea = lhs.width * lhs.height
        let rhsArea = rhs.width * rhs.height
        if abs(lhsArea - rhsArea) > 1 { return lhsArea > rhsArea }
        return lhs.windowID < rhs.windowID
    }

    /// Filter out macOS floating overlays, off-screen ghost helper windows, and Chromium/Electron helper sub-processes,
    /// and deduplicate same-app untitled/generic windows down to the single best on-screen main window so users
    /// don't see 4-5 identical entries (e.g. QQ Music) where only one captures video.
    nonisolated static func buildCapturableTargets(
        windows: [CaptureWindowCandidate],
        applications: [CaptureAppCandidate],
        myPID: pid_t
    ) -> [CapturableMediaTarget] {
        var candidatesByPID: [pid_t: [CaptureWindowCandidate]] = [:]

        for win in windows {
            guard win.pid != myPID else { continue }
            // Keep only standard application windows (layer 0); drops floating lyrics bars, overlays, tooltips, popovers.
            guard win.windowLayer == 0 else { continue }
            guard win.width >= 260, win.height >= 180 else { continue }
            let appName = win.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appName.isEmpty else { continue }
            guard !isSystemChromeApp(appName: appName, bundleID: win.bundleID) else { continue }
            guard !isHelperOrBackgroundProcess(appName: appName, bundleID: win.bundleID) else { continue }

            let bundle = win.bundleID.lowercased()
            let lowerName = appName.lowercased()
            let isMedia = Self.likelyMediaKeywords.contains { bundle.contains($0) || lowerName.contains($0) }
            let normTitle = normalizedWindowTitle(win.title, appName: appName)

            // Non-media apps must be on-screen and titled to avoid cluttering the picker with background helpers.
            if !isMedia && (!win.isOnScreen || normTitle.isEmpty) { continue }
            candidatesByPID[win.pid, default: []].append(win)
        }

        var windowItems: [CapturableMediaTarget] = []
        var coveredPIDs: Set<pid_t> = []
        var coveredBundleIDs: Set<String> = []
        var coveredAppNames: Set<String> = []

        for (pid, pidWindows) in candidatesByPID {
            guard let sample = pidWindows.first else { continue }
            let appName = sample.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundle = sample.bundleID.lowercased()
            let lowerName = appName.lowercased()
            let isMedia = Self.likelyMediaKeywords.contains { bundle.contains($0) || lowerName.contains($0) }

            let hasAnyOnScreen = pidWindows.contains { $0.isOnScreen }
            let filteredForPID: [CaptureWindowCandidate]
            if hasAnyOnScreen {
                // Once an app has at least one visible on-screen window, drop off-screen ghost windows
                // (e.g. QQ Music / Electron hidden off-screen webviews that produce no video frames).
                filteredForPID = pidWindows.filter { $0.isOnScreen }
            } else {
                // App is minimized / on another Space: keep only the single best window as fallback.
                if let best = pidWindows.sorted(by: { isBetterWindow($0, than: $1) }).first {
                    filteredForPID = [best]
                } else {
                    filteredForPID = []
                }
            }

            // Deduplicate per normalized title within the same PID (all untitled / app-name-only windows collapse to 1).
            var bestByTitleKey: [String: CaptureWindowCandidate] = [:]
            for win in filteredForPID {
                let normTitle = normalizedWindowTitle(win.title, appName: appName)
                let key = normTitle.lowercased()
                if let existing = bestByTitleKey[key] {
                    if isBetterWindow(win, than: existing) {
                        bestByTitleKey[key] = win
                    }
                } else {
                    bestByTitleKey[key] = win
                }
            }

            // If this app already has a titled on-screen window that is at least as large as its untitled window,
            // drop the smaller untitled helper panel so the app doesn't show a spurious duplicate entry.
            if let untitled = bestByTitleKey[""], bestByTitleKey.count > 1 {
                let untitledArea = untitled.width * untitled.height
                let hasLargerOrEqualTitled = bestByTitleKey.contains { key, win in
                    !key.isEmpty && (win.width * win.height) >= untitledArea * 0.9
                }
                if hasLargerOrEqualTitled {
                    bestByTitleKey.removeValue(forKey: "")
                }
            }

            let chosen = bestByTitleKey.values.sorted { isBetterWindow($0, than: $1) }
            guard !chosen.isEmpty else { continue }

            coveredPIDs.insert(pid)
            if !bundle.isEmpty { coveredBundleIDs.insert(bundle) }
            coveredAppNames.insert(lowerName)

            for win in chosen {
                let normTitle = normalizedWindowTitle(win.title, appName: appName)
                windowItems.append(CapturableMediaTarget(
                    id: "win:\(win.windowID)",
                    displayName: appName,
                    windowTitle: normTitle,
                    kind: .window(pid: pid, bundleID: win.bundleID, windowID: win.windowID),
                    isLikelyMediaApp: isMedia
                ))
            }
        }

        // Include media apps that truly have zero normal windows (e.g. menu-bar player or fully closed window),
        // skipping helper sub-processes and any app already represented by a window above.
        for app in applications {
            guard app.pid != myPID, !coveredPIDs.contains(app.pid) else { continue }
            let name = app.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let bundle = app.bundleID.lowercased()
            let lowerName = name.lowercased()
            guard !isSystemChromeApp(appName: name, bundleID: app.bundleID) else { continue }
            guard !isHelperOrBackgroundProcess(appName: name, bundleID: app.bundleID) else { continue }
            if !bundle.isEmpty && coveredBundleIDs.contains(bundle) { continue }
            if coveredAppNames.contains(lowerName) { continue }
            let isMedia = Self.likelyMediaKeywords.contains { bundle.contains($0) || lowerName.contains($0) }
            guard isMedia else { continue }

            coveredPIDs.insert(app.pid)
            if !bundle.isEmpty { coveredBundleIDs.insert(bundle) }
            coveredAppNames.insert(lowerName)
            windowItems.append(CapturableMediaTarget(
                id: "app:\(app.pid)",
                displayName: name,
                windowTitle: "",
                kind: .application(pid: app.pid, bundleID: app.bundleID),
                isLikelyMediaApp: true
            ))
        }

        windowItems.sort { lhs, rhs in
            if lhs.isLikelyMediaApp != rhs.isLikelyMediaApp { return lhs.isLikelyMediaApp }
            if lhs.hasVideoWindow != rhs.hasVideoWindow { return lhs.hasVideoWindow }
            if lhs.windowTitle.isEmpty != rhs.windowTitle.isEmpty { return !lhs.windowTitle.isEmpty }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        var list = windowItems
        list.append(CapturableMediaTarget(
            id: "system-audio",
            displayName: "整个屏幕 / 全系统音频（自动排除 KTake）",
            windowTitle: "捕获主显示器画面及本机任意播放声音",
            kind: .systemAudio,
            isLikelyMediaApp: true
        ))
        return list
    }

    func refreshTargets() async {
        loadingTargets = true
        errorText = nil
        permissionDenied = false
        appBundleReplacedOnDisk = false
        if isRunningBundleReplacedOnDisk() {
            loadingTargets = false
            appBundleReplacedOnDisk = true
            errorText = Self.staleBundleGuidance
            return
        }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let myPID = ProcessInfo.processInfo.processIdentifier
            let winCandidates: [CaptureWindowCandidate] = content.windows.compactMap { win in
                guard let app = win.owningApplication else { return nil }
                return CaptureWindowCandidate(
                    windowID: win.windowID,
                    pid: app.processID,
                    bundleID: app.bundleIdentifier,
                    appName: app.applicationName,
                    title: win.title ?? "",
                    width: Double(win.frame.width),
                    height: Double(win.frame.height),
                    windowLayer: win.windowLayer,
                    isOnScreen: win.isOnScreen,
                    isActive: win.isActive
                )
            }
            let appCandidates: [CaptureAppCandidate] = content.applications.map { app in
                CaptureAppCandidate(
                    pid: app.processID,
                    bundleID: app.bundleIdentifier,
                    appName: app.applicationName
                )
            }
            targets = Self.buildCapturableTargets(
                windows: winCandidates,
                applications: appCandidates,
                myPID: myPID
            )
            loadingTargets = false
        } catch {
            loadingTargets = false
            handlePermissionError(error)
        }
    }

    private func refreshEngineLabel() {
        guard let m = liveMonitor else {
            activeEngineBackendLabel = ""
            return
        }
        let info = m.telemetrySnapshot()
        if info.loadFailed {
            activeEngineBackendLabel = "⚠️ 极速消人声加载失败"
        } else if info.chunks > 0 {
            let ms = Int((info.lastInferSec * 1000).rounded())
            activeEngineBackendLabel = "⚡ 极速消人声"
        } else {
            activeEngineBackendLabel = "⚡ 极速消人声 · 准备中"
        }
    }

    func startCapture(
        target: CapturableMediaTarget,
        songTitle: String = "",
        songArtist: String = "",
        recordVideo: Bool = true,
        enableLiveVocalRemoval: Bool = true,
        autoMuteExternalSource: Bool = true,
        autoStartArchiveRecording: Bool = false
    ) async throws {
        guard !isCapturing else { return }
        errorText = nil
        permissionDenied = false
        appBundleReplacedOnDisk = false
        if isRunningBundleReplacedOnDisk() {
            appBundleReplacedOnDisk = true
            errorText = Self.staleBundleGuidance
            throw AppFailure(message: Self.staleBundleGuidance)
        }
        liveSeparationChunksProcessed = 0
        hasReceivedFirstVideoFrame = false
        livePitchSemitones = 0
        liveVocalBlend = 0
        liveMonitorPreferOriginal = false

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            handlePermissionError(error)
            throw error
        }

        guard let primaryDisplay = content.displays.first else {
            throw AppFailure(message: "未检测到可用的显示器用于启动系统音频捕获。")
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let myApp = content.applications.first(where: { $0.processID == myPID })
        let filter: SCContentFilter
        var captureWidth = 1280
        var captureHeight = 720
        var actuallyCapturesVideo = recordVideo

        let backingScale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        var resolvedTargetPID: pid_t? = nil
        var resolvedTargetBundleID: String? = nil
        var resolvedTargetWindowID: CGWindowID? = nil

        switch target.kind {
        case .systemAudio:
            let excluded = myApp.map { [$0] } ?? []
            filter = SCContentFilter(display: primaryDisplay, excludingApplications: excluded, exceptingWindows: [])
            let rawW = Double(primaryDisplay.width) * backingScale
            let rawH = Double(primaryDisplay.height) * backingScale
            let scale = min(1.0, min(1920.0 / max(1, rawW), 1200.0 / max(1, rawH)))
            captureWidth = max(640, (Int(rawW * scale) / 2) * 2)
            captureHeight = max(360, (Int(rawH * scale) / 2) * 2)

        case .window(let pid, let bundleID, let windowID):
            resolvedTargetPID = pid
            resolvedTargetBundleID = bundleID
            resolvedTargetWindowID = windowID
            if recordVideo, let win = content.windows.first(where: { $0.windowID == windowID }) {
                filter = SCContentFilter(desktopIndependentWindow: win)
                let rawW = Double(win.frame.width) * backingScale
                let rawH = Double(win.frame.height) * backingScale
                if rawW > 0 && rawH > 0 {
                    // Capture at crisp Retina pixel resolution (up to 1920x1200) for sharp text & MV video
                    let scale = min(1.0, min(1920.0 / rawW, 1200.0 / rawH))
                    captureWidth = max(640, (Int(rawW * scale) / 2) * 2)
                    captureHeight = max(360, (Int(rawH * scale) / 2) * 2)
                }
            } else if let targetApp = content.applications.first(where: { $0.processID == pid }) {
                filter = SCContentFilter(display: primaryDisplay, including: [targetApp], exceptingWindows: [])
                actuallyCapturesVideo = false
            } else {
                let excluded = myApp.map { [$0] } ?? []
                filter = SCContentFilter(display: primaryDisplay, excludingApplications: excluded, exceptingWindows: [])
                actuallyCapturesVideo = false
            }

        case .application(let pid, let bundleID):
            resolvedTargetPID = pid
            resolvedTargetBundleID = bundleID
            actuallyCapturesVideo = false
            if let targetApp = content.applications.first(where: { $0.processID == pid }) {
                filter = SCContentFilter(display: primaryDisplay, including: [targetApp], exceptingWindows: [])
            } else {
                let excluded = myApp.map { [$0] } ?? []
                filter = SCContentFilter(display: primaryDisplay, excludingApplications: excluded, exceptingWindows: [])
            }
        }

        var monitor: LiveStreamRemovalMonitor?
        if enableLiveVocalRemoval {
            activeEngineBackendLabel = "⚡ 极速消人声 · 加载模型中…"
            // Live screen capture auto-selects Medium (on fast Metal GPU) or Tiny (CPU/older GPU) transparently.
            // Run CoreML decryption/compilation & AVAudioEngine start off @MainActor so starting capture never freezes UI.
            let roformerWeights = AccompanimentExtractor.bundledFastRoformerMediumURL()
                ?? AccompanimentExtractor.bundledFastRoformerTinyURL()
            let initialBlend = liveVocalBlend
            let initialGain = liveMonitorVolume
            let telemetryCallback: @Sendable (Int, Double, String, Int, Int) -> Void = { [weak self] count, strideSec, label, misses, drops in
                Task { @MainActor in
                    self?.liveSeparationChunksProcessed = count
                    self?.liveDeadlineMisses = misses
                    self?.liveBacklogDrops = drops
                    self?.liveBuffering = false
                    self?.adaptiveStrideSeconds = strideSec
                    self?.activeEngineBackendLabel = label
                }
            }
            let m = try await Task.detached(priority: .userInitiated) {
                let instance = try LiveStreamRemovalMonitor(
                    weights: roformerWeights,
                    vocalBlend: initialBlend,
                    gain: initialGain,
                    onTelemetryUpdate: telemetryCallback
                )
                try instance.start()
                return instance
            }.value
            monitor = m
            let initSnap = m.telemetrySnapshot()
            activeEngineBackendLabel = initSnap.loadFailed
                ? "⚠️ 极速消人声加载失败"
                : "⚡ 极速消人声 · 准备中"
        }

        let bridge = CaptureStreamBridge(
            liveMonitor: monitor,
            enableStageVideoPreview: actuallyCapturesVideo,
            onStreamStopped: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, self.isCapturing else { return }
                    self.onStreamStoppedExternally?(reason)
                }
            }
        )

        var staging: URL? = nil
        var wavURL: URL? = nil
        var mp4URL: URL? = nil
        var activeTap: (any ExternalAudioTapHandle)? = nil
        var didTargetSingleApp = false
        let scStream: SCStream
        let cfg: SCStreamConfiguration
        do {
            if autoStartArchiveRecording {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ktake-syscap-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                staging = dir
                let wURL = dir.appendingPathComponent("captured.wav")
                let mURL: URL? = actuallyCapturesVideo ? dir.appendingPathComponent("captured-mv.mp4") : nil
                try bridge.beginClipRecording(
                    wavURL: wURL,
                    videoURL: mURL,
                    videoWidth: captureWidth,
                    videoHeight: captureHeight
                )
                wavURL = wURL
                mp4URL = mURL
            }

            // Try macOS 14.2+ CoreAudio Process Tap with single-app process-tree muting (falls back to global excluding KTake).
            // Also listens for default output device changes (AirPods/headphones hot-plug) to rebuild transparently.
            if autoMuteExternalSource && enableLiveVocalRemoval {
                if #available(macOS 14.2, *) {
                    let targetPIDCopy = resolvedTargetPID
                    let targetBundleCopy = resolvedTargetBundleID
                    let tapOutcome = await Task.detached(priority: .userInitiated) { () -> (CoreAudioAutoMuteTap, Bool)? in
                        let tap = CoreAudioAutoMuteTap()
                        let tapRes = tap.start(
                            targetPID: targetPIDCopy,
                            targetBundleID: targetBundleCopy,
                            onStereoFrames: { [weak bridge] l, r, sr in
                                bridge?.ingestExternalStereo(left: l, right: r, sampleRate: sr)
                            }
                        )
                        return tapRes.ok ? (tap, tapRes.targetedSingleApp) : nil
                    }.value
                    if let (tap, targetedSingle) = tapOutcome {
                        activeTap = tap
                        didTargetSingleApp = targetedSingle
                    }
                }
            }

            cfg = SCStreamConfiguration()
            // If Process Tap is handling audio + auto-mute, disable SCStream audio so we never double-feed audio
            cfg.capturesAudio = (activeTap == nil)
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = FastRoformerLiveChunkProcessor.sampleRate
            cfg.channelCount = 2
            if actuallyCapturesVideo {
                cfg.width = captureWidth
                cfg.height = captureHeight
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                cfg.scalesToFit = true
                cfg.showsCursor = false
                cfg.queueDepth = 8
            } else {
                cfg.width = 64
                cfg.height = 64
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 2)
            }

            scStream = SCStream(filter: filter, configuration: cfg, delegate: bridge)
            if activeTap == nil {
                try scStream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: bridge.audioQueue)
            }
            if actuallyCapturesVideo {
                try scStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: bridge.videoQueue)
            }
            try await scStream.startCapture()
        } catch {
            activeTap?.stop()
            monitor?.stop()
            _ = try? await bridge.finishClipRecording()
            if let staging { try? FileManager.default.removeItem(at: staging) }
            handlePermissionError(error)
            throw error
        }

        let cleanTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty
            ? (target.suggestedSongTitle.isEmpty ? target.displayName : target.suggestedSongTitle)
            : cleanTitle

        self.stream = scStream
        self.activeStreamConfig = cfg
        self.outputBridge = bridge
        self.liveMonitor = monitor
        self.processTap = activeTap
        self.captureStagingDir = staging
        self.captureAudioURL = wavURL
        self.captureVideoURL = mp4URL
        self.captureStartedAt = Date()
        self.clipStartedAt = autoStartArchiveRecording ? Date() : nil
        self.isRecordingArchiveClip = autoStartArchiveRecording
        self.archiveClipSeconds = 0
        self.adaptiveStrideSeconds = 0.56
        self.activeTargetPID = resolvedTargetPID
        self.activeTargetBundleID = resolvedTargetBundleID
        self.activeTargetWindowID = resolvedTargetWindowID
        self.liveVideoWidth = captureWidth
        self.liveVideoHeight = captureHeight
        self.hasReceivedFirstVideoFrame = false
        self.canInteractWithTargetWindow = (resolvedTargetPID != nil && resolvedTargetWindowID != nil && actuallyCapturesVideo)
        self.accessibilityTrusted = AXIsProcessTrusted()
        self.interactionHint = nil
        self.activeTargetName = target.windowTitle.isEmpty ? target.displayName : "\(target.displayName) · \(target.windowTitle)"
        self.activeSongTitle = resolvedTitle
        self.activeArtist = songArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        self.hasLiveVideo = actuallyCapturesVideo
        self.isCapturing = true
        self.liveMonitorActive = (monitor != nil)
        self.liveBuffering = (monitor != nil)
        self.sourceAutoMuted = (activeTap != nil)
        self.singleAppMuted = didTargetSingleApp
        self.elapsedSeconds = 0
        self.inputLevel = 0
        self.statusText = enableLiveVocalRemoval
            ? "舞台实时捕获中：正在对「\(resolvedTitle)」实时消音…"
            : "舞台实时捕获中：「\(resolvedTitle)」"

        // Lightweight 10 Hz HUD timer (video frames are pushed directly at 60 fps via AVSampleBufferDisplayLayer!)
        frameTimer?.invalidate()
        frameTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let bridge = self.outputBridge else { return }
                self.inputLevel = bridge.currentLevel()
                let now = Date()
                if let started = self.captureStartedAt {
                    self.elapsedSeconds = now.timeIntervalSince(started)
                }
                if self.isRecordingArchiveClip, let clipStart = self.clipStartedAt {
                    self.archiveClipSeconds = now.timeIntervalSince(clipStart)
                }
                if self.hasLiveVideo && !self.hasReceivedFirstVideoFrame && bridge.hasAnyVideoFrame() {
                    self.hasReceivedFirstVideoFrame = true
                }
                // Dynamically follow target window resize when not locked to an active MP4 AVAssetWriter
                if self.hasLiveVideo && !self.isRecordingArchiveClip && !self.isRecordingTakeVideo,
                   now.timeIntervalSince(self.lastResizeCheckAt) >= 1.2 {
                    self.lastResizeCheckAt = now
                    self.syncWindowCaptureResolutionIfNeeded()
                }
            }
        }
    }

    /// Dynamically updates `SCStream` Retina capture resolution when the user resizes the target browser/music window
    /// (skipped while an H.264 MP4 clip or take video is actively recording so `AVAssetWriter` dimensions stay strictly consistent).
    private func syncWindowCaptureResolutionIfNeeded() {
        guard hasLiveVideo, !isRecordingArchiveClip, !isRecordingTakeVideo,
              let wid = activeTargetWindowID,
              let scStream = stream,
              let cfg = activeStreamConfig,
              let bounds = Self.liveWindowBounds(for: wid),
              bounds.width >= 200, bounds.height >= 140 else { return }
        let backingScale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        let rawW = Double(bounds.width) * backingScale
        let rawH = Double(bounds.height) * backingScale
        let scale = min(1.0, min(1920.0 / rawW, 1200.0 / rawH))
        let nextW = max(640, (Int(rawW * scale) / 2) * 2)
        let nextH = max(360, (Int(rawH * scale) / 2) * 2)
        guard abs(nextW - liveVideoWidth) >= 24 || abs(nextH - liveVideoHeight) >= 24 else { return }
        cfg.width = nextW
        cfg.height = nextH
        liveVideoWidth = nextW
        liveVideoHeight = nextH
        Task {
            try? await scStream.updateConfiguration(cfg)
        }
    }

    // MARK: - On-Demand Archive Clip Recording (Start / Save Clip Without Stopping Live Capture!)

    func startArchiveClipRecording(includeVideo: Bool = true) throws {
        guard isCapturing, let bridge = outputBridge, !isRecordingArchiveClip else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ktake-syscap-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wavURL = dir.appendingPathComponent("captured.wav")
        let mp4URL: URL? = (includeVideo && hasLiveVideo) ? dir.appendingPathComponent("captured-mv.mp4") : nil
        try bridge.beginClipRecording(
            wavURL: wavURL,
            videoURL: mp4URL,
            videoWidth: liveVideoWidth,
            videoHeight: liveVideoHeight
        )
        captureStagingDir = dir
        captureAudioURL = wavURL
        captureVideoURL = mp4URL
        clipStartedAt = Date()
        archiveClipSeconds = 0
        isRecordingArchiveClip = true
    }

    func finishArchiveClipRecording() async throws -> SystemCaptureOutput {
        guard isCapturing, let bridge = outputBridge, isRecordingArchiveClip, let wavURL = captureAudioURL else {
            throw AppFailure(message: "当前没有正在录制的音视频片段。")
        }
        isRecordingArchiveClip = false
        clipStartedAt = nil
        archiveClipSeconds = 0
        let (durationSec, finalizedVideo) = try await bridge.finishClipRecording()
        captureAudioURL = nil
        captureVideoURL = nil
        let stagingDir = captureStagingDir
        captureStagingDir = nil
        guard durationSec >= 0.5 else {
            if let stagingDir { try? FileManager.default.removeItem(at: stagingDir) }
            throw AppFailure(message: "录制片段时长过短（< 0.5 秒），请确认源应用正在播放声音。")
        }
        return SystemCaptureOutput(audioURL: wavURL, videoURL: finalizedVideo, durationSec: durationSec)
    }

    /// Pulled directly by the 60 Hz `AVSampleBufferDisplayLayer` host view (zero SwiftUI view-tree invalidation).
    func popNextDisplaySampleBuffer() -> CMSampleBuffer? {
        guard hasLiveVideo, let bridge = outputBridge else { return nil }
        let delaySec: Double
        if let mon = liveMonitor, liveMonitorActive {
            delaySec = mon.currentAudioDelaySeconds()
        } else {
            delaySec = 0.02
        }
        return bridge.popDisplaySampleBuffer(audioDelaySec: delaySec)
    }

    // MARK: - Target Window Interaction (Focus / Click-Through / Scroll / Play-Pause)

    func refreshAccessibilityTrust() {
        accessibilityTrusted = AXIsProcessTrusted()
    }

    func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        accessibilityTrusted = AXIsProcessTrusted()
        showInteractionHint("请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 KTake，开启后即可直接点击画面按钮")
    }

    /// Brings the captured browser/app window to the front (zero extra permission needed).
    func activateTargetWindow() {
        guard let pid = activeTargetPID else { return }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// Sends a Space key toggle to the captured browser/media window to pause/resume playback.
    func toggleTargetPlayPause() {
        guard let pid = activeTargetPID else { return }
        accessibilityTrusted = AXIsProcessTrusted()
        guard accessibilityTrusted else {
            requestAccessibilityPermission()
            return
        }
        let ktakeWin = NSApp.keyWindow
        let targetApp = NSRunningApplication(processIdentifier: pid)
        targetApp?.activate(options: [.activateIgnoringOtherApps])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false) {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
                NSApp.activate(ignoringOtherApps: true)
                ktakeWin?.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// Maps normalized `(u, v)` in `[0, 1]` on the rendered stage video to the target window's live screen coordinates
    /// and forwards left/double/right clicks seamlessly (briefly raises target window if behind KTake, then restores KTake).
    @discardableResult
    func forwardClick(normalizedX u: CGFloat, normalizedY v: CGFloat, clickCount: Int = 1, rightClick: Bool = false) -> Bool {
        guard let pid = activeTargetPID, let wid = activeTargetWindowID else { return false }
        accessibilityTrusted = AXIsProcessTrusted()
        guard accessibilityTrusted else {
            requestAccessibilityPermission()
            return false
        }
        guard let bounds = Self.liveWindowBounds(for: wid), bounds.width > 10, bounds.height > 10 else {
            showInteractionHint("目标窗口已最小化或关闭，请先点「切到原窗口」恢复显示")
            return false
        }
        let sx = bounds.origin.x + min(max(u, 0.0), 1.0) * bounds.width
        let sy = bounds.origin.y + min(max(v, 0.0), 1.0) * bounds.height
        let screenPoint = CGPoint(x: sx, y: sy)

        let ktakeWin = NSApp.keyWindow
        let savedCursor = CGEvent(source: nil)?.location
        let targetApp = NSRunningApplication(processIdentifier: pid)
        targetApp?.activate(options: [.activateIgnoringOtherApps])

        let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = rightClick ? .right : .left
        let clicks = max(1, min(2, clickCount))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: screenPoint, mouseButton: btn) {
                move.post(tap: .cghidEventTap)
            }
            // AppKit already invokes mouseDown once per click (clickCount = 1, then 2 on double-click).
            // Post a single down/up pair carrying the current clickState so double-clicking sends 2 clicks, not 3.
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: screenPoint, mouseButton: btn),
               let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: screenPoint, mouseButton: btn) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            if !rightClick {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    if let savedCursor {
                        CGWarpMouseCursorPosition(savedCursor)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    ktakeWin?.makeKeyAndOrderFront(nil)
                }
            }
        }
        return true
    }

    /// Forwards vertical and horizontal scroll wheel gestures (both notched mouse wheels and precise trackpads)
    /// to the captured window at the hovered location.
    func forwardScroll(
        normalizedX u: CGFloat,
        normalizedY v: CGFloat,
        deltaX: CGFloat = 0,
        deltaY: CGFloat,
        hasPreciseDeltas: Bool = false
    ) {
        guard let pid = activeTargetPID, let wid = activeTargetWindowID else { return }
        guard AXIsProcessTrusted() else { return }
        guard let bounds = Self.liveWindowBounds(for: wid), bounds.width > 10, bounds.height > 10 else { return }
        let sx = bounds.origin.x + min(max(u, 0.0), 1.0) * bounds.width
        let sy = bounds.origin.y + min(max(v, 0.0), 1.0) * bounds.height
        let pt = CGPoint(x: sx, y: sy)

        let units: CGScrollEventUnit
        let wheelY: Int32
        let wheelX: Int32
        if hasPreciseDeltas {
            units = .pixel
            wheelY = Int32(max(-240, min(240, Int(deltaY.rounded()))))
            wheelX = Int32(max(-240, min(240, Int(deltaX.rounded()))))
        } else {
            units = .line
            func notchedLines(_ d: CGFloat) -> Int32 {
                guard abs(d) > 0.001 else { return 0 }
                let rounded = Int(d.rounded())
                let nonZero = rounded == 0 ? (d > 0 ? 1 : -1) : rounded
                return Int32(max(-12, min(12, nonZero)))
            }
            wheelY = notchedLines(deltaY)
            wheelX = notchedLines(deltaX)
        }
        guard wheelY != 0 || wheelX != 0 else { return }
        if let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: units,
            wheelCount: 2,
            wheel1: wheelY,
            wheel2: wheelX,
            wheel3: 0
        ) {
            ev.location = pt
            ev.postToPid(pid)
        }
    }

    private func showInteractionHint(_ text: String) {
        interactionHint = text
        interactionHintTask?.cancel()
        interactionHintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, self.interactionHint == text else { return }
            self.interactionHint = nil
        }
    }

    private static func liveWindowBounds(for windowID: CGWindowID) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let first = infoList.first,
              let boundsDict = first[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        var rect = CGRect.zero
        guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) else { return nil }
        return rect
    }

    // MARK: - Synchronized Take Backing Recording (while singing live on stage)

    func beginTakeBackingRecording(in directory: URL, takeID: UUID) throws {
        guard isCapturing else { return }
        let tag = String(takeID.uuidString.prefix(8))
        let instURL = directory.appendingPathComponent(".livecap-inst-\(tag).wav")
        let origURL = directory.appendingPathComponent(".livecap-orig-\(tag).wav")
        if let mon = liveMonitor {
            try mon.beginRecordingBacking(instURL: instURL, origURL: origURL)
        } else if let bridge = outputBridge {
            try bridge.beginRecordingBacking(instURL: instURL, origURL: origURL)
        }
        if hasLiveVideo, let bridge = outputBridge {
            let vidURL = directory.appendingPathComponent(".livecap-vid-\(tag).mp4")
            try? FileManager.default.removeItem(at: vidURL)
            if (try? bridge.beginTakeVideoRecording(
                videoURL: vidURL,
                videoWidth: max(2, liveVideoWidth),
                videoHeight: max(2, liveVideoHeight)
            )) != nil {
                isRecordingTakeVideo = true
            }
        }
    }

    func finishTakeBackingRecording() async -> LiveTakeBackingOutput? {
        isRecordingTakeVideo = false
        let videoURL = await outputBridge?.finishTakeVideoRecording()
        let audioOut: LiveTakeBackingOutput?
        if let mon = liveMonitor {
            audioOut = await mon.finishRecordingBacking()
        } else if let bridge = outputBridge {
            audioOut = await bridge.finishRecordingBacking()
        } else {
            audioOut = nil
        }
        guard let audioOut else {
            if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
            return nil
        }
        return LiveTakeBackingOutput(
            instURL: audioOut.instURL,
            origURL: audioOut.origURL,
            videoURL: videoURL,
            durationSec: audioOut.durationSec,
            firstHostTime: audioOut.firstHostTime,
            stretchLatencySec: audioOut.stretchLatencySec
        )
    }

    func cancelTakeBackingRecording() {
        isRecordingTakeVideo = false
        liveMonitor?.cancelRecordingBacking()
        outputBridge?.cancelRecordingBacking()
        outputBridge?.cancelTakeVideoRecording()
    }

    // MARK: - Stop / Archive / Cancel

    func stopAndFinalize() async throws -> SystemCaptureOutput {
        guard isCapturing, let scStream = stream, let bridge = outputBridge else {
            throw AppFailure(message: "当前没有正在进行的系统捕获。")
        }
        let hadClip = isRecordingArchiveClip
        let wavURL = captureAudioURL
        frameTimer?.invalidate()
        frameTimer = nil
        isCapturing = false
        isRecordingArchiveClip = false
        clipStartedAt = nil
        archiveClipSeconds = 0
        liveMonitorActive = false
        liveBuffering = false
        hasLiveVideo = false
        hasReceivedFirstVideoFrame = false
        canInteractWithTargetWindow = false
        activeTargetPID = nil
        activeTargetBundleID = nil
        activeTargetWindowID = nil
        activeStreamConfig = nil
        interactionHint = nil
        sourceAutoMuted = false
        singleAppMuted = false

        processTap?.stop()
        processTap = nil
        try? await scStream.stopCapture()
        liveMonitor?.stop()
        liveMonitor = nil
        stream = nil

        let (durationSec, finalizedVideo) = try await bridge.finish()
        outputBridge = nil
        guard hadClip, let wavURL, durationSec >= 0.5 else {
            if let dir = captureStagingDir { try? FileManager.default.removeItem(at: dir) }
            captureStagingDir = nil
            captureAudioURL = nil
            captureVideoURL = nil
            throw AppFailure(message: hadClip ? "捕获到的音频时长过短（< 0.5 秒），请确认源应用正在播放声音。" : "未开启片段录制（如需保存曲目请点击「录片段」）。")
        }

        statusText = String(format: "捕获完成（%.1f 秒），正在写入曲库…", durationSec)
        return SystemCaptureOutput(audioURL: wavURL, videoURL: finalizedVideo, durationSec: durationSec)
    }

    func cancelAndDiscard() async {
        frameTimer?.invalidate()
        frameTimer = nil
        isCapturing = false
        isRecordingArchiveClip = false
        clipStartedAt = nil
        archiveClipSeconds = 0
        liveMonitorActive = false
        liveBuffering = false
        hasLiveVideo = false
        hasReceivedFirstVideoFrame = false
        canInteractWithTargetWindow = false
        activeTargetPID = nil
        activeTargetBundleID = nil
        activeTargetWindowID = nil
        activeStreamConfig = nil
        interactionHint = nil
        sourceAutoMuted = false
        singleAppMuted = false
        processTap?.stop()
        processTap = nil
        if let scStream = stream { try? await scStream.stopCapture() }
        liveMonitor?.stop()
        liveMonitor = nil
        stream = nil
        if let bridge = outputBridge { _ = try? await bridge.finish() }
        outputBridge = nil
        if let dir = captureStagingDir { try? FileManager.default.removeItem(at: dir) }
        captureStagingDir = nil
        captureAudioURL = nil
        captureVideoURL = nil
        elapsedSeconds = 0
        inputLevel = 0
        statusText = "已退出舞台实时捕获。"
    }

    func cleanupStaging(for output: SystemCaptureOutput) {
        let dir = output.audioURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: dir)
        if captureStagingDir == dir {
            captureStagingDir = nil
            captureAudioURL = nil
            captureVideoURL = nil
        }
    }

    private func handlePermissionError(_ error: Error) {
        if isRunningBundleReplacedOnDisk() {
            appBundleReplacedOnDisk = true
            permissionDenied = false
            errorText = Self.staleBundleGuidance
            return
        }
        let ns = error as NSError
        let msg = error.localizedDescription.lowercased()
        if ns.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
            || msg.contains("declined") || msg.contains("permission") || msg.contains("tcc") || msg.contains("not permitted") {
            permissionDenied = true
            errorText = "需要「屏幕与系统音频录制」权限（代码 \(ns.code)）。若系统设置中开关已开启却仍提示无权限，请在列表中选中 KTake 点左下角「−」删除旧记录，再点「＋」重新添加当前 KTake.app 并重启软件。"
        } else {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - macOS 14.2+ CoreAudio Process Tap (Auto-Mutes External Apps While Keeping KTake Audible)

private protocol ExternalAudioTapHandle: AnyObject, Sendable {
    func stop()
}

@available(macOS 14.2, *)
private final class CoreAudioAutoMuteTap: ExternalAudioTapHandle, @unchecked Sendable {
    private let lifecycleQueue = DispatchQueue(label: "ktake.syscap.coreaudio-tap", qos: .userInitiated)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var started = false
    private var stopped = false
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?

    private var savedTargetPID: pid_t?
    private var savedTargetBundleID: String?
    private var savedCallback: (@Sendable ([Float], [Float], Double) -> Void)?

    func start(
        targetPID: pid_t?,
        targetBundleID: String?,
        onStereoFrames: @escaping @Sendable ([Float], [Float], Double) -> Void
    ) -> (ok: Bool, targetedSingleApp: Bool) {
        savedTargetPID = targetPID
        savedTargetBundleID = targetBundleID
        savedCallback = onStereoFrames
        stopped = false

        let result = buildAndStartTap(targetPID: targetPID, targetBundleID: targetBundleID, onStereoFrames: onStereoFrames)
        if result.ok {
            installDefaultOutputDeviceListener()
        }
        return result
    }

    private func buildAndStartTap(
        targetPID: pid_t?,
        targetBundleID: String?,
        onStereoFrames: @escaping @Sendable ([Float], [Float], Double) -> Void
    ) -> (ok: Bool, targetedSingleApp: Bool) {
        teardownTapOnly()

        let desc: CATapDescription
        var targetedSingleApp = false

        // Prefer single-app process-tree muting (AudioCap pattern): only mute/capture the selected app & its helper subprocesses
        // so WeChat, system alerts, and other apps remain audible. Fall back to global-excluding-KTake if no active audio process matches.
        let matchedProcesses = Self.matchingAudioProcessObjects(targetPID: targetPID, targetBundleID: targetBundleID)
        if !matchedProcesses.isEmpty {
            desc = CATapDescription(stereoMixdownOfProcesses: matchedProcesses)
            desc.name = "KTake Single-App Capture"
            desc.isPrivate = true
            desc.isMixdown = true
            desc.muteBehavior = .mutedWhenTapped
            targetedSingleApp = true
        } else {
            guard let myAudioProcessID = Self.audioProcessObjectID(forPID: ProcessInfo.processInfo.processIdentifier) else {
                return (false, false)
            }
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [myAudioProcessID])
            desc.name = "KTake Live Stage Capture"
            desc.isPrivate = true
            desc.isMixdown = true
            desc.isExclusive = true
            desc.muteBehavior = .mutedWhenTapped
        }

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        guard AudioHardwareCreateProcessTap(desc, &createdTapID) == noErr,
              createdTapID != kAudioObjectUnknown else {
            return (false, false)
        }
        tapID = createdTapID

        let aggUID = "studio.ktvpro.live-tap.\(UUID().uuidString)"
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey as String: desc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey as String: true
        ]
        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "KTake Live Capture Tap",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [tapEntry]
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        guard AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &createdAggID) == noErr,
              createdAggID != kAudioObjectUnknown else {
            teardownTapOnly()
            return (false, false)
        }
        aggregateDeviceID = createdAggID

        // Query stream format on input scope
        var asbd = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let gotFmt = AudioObjectGetPropertyData(aggregateDeviceID, &fmtAddr, 0, nil, &propSize, &asbd) == noErr
        let sampleRate = (gotFmt && asbd.mSampleRate >= 8000) ? asbd.mSampleRate : 48_000.0
        let isNonInterleaved = gotFmt ? ((asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0) : false

        var createdProcID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, aggregateDeviceID, nil) {
            _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard !abl.isEmpty else { return }
            if isNonInterleaved && abl.count >= 2 {
                let n = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                guard n > 0,
                      let pL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                      let pR = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return }
                let left = Array(UnsafeBufferPointer(start: pL, count: n))
                let right = Array(UnsafeBufferPointer(start: pR, count: n))
                onStereoFrames(left, right, sampleRate)
            } else {
                let buf = abl[0]
                let ch = max(1, Int(buf.mNumberChannels))
                let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let frames = totalFloats / ch
                guard frames > 0, let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { return }
                var left = [Float](repeating: 0, count: frames)
                var right = [Float](repeating: 0, count: frames)
                if ch == 1 {
                    for i in 0..<frames {
                        left[i] = ptr[i]
                        right[i] = ptr[i]
                    }
                } else {
                    for i in 0..<frames {
                        left[i] = ptr[i * ch]
                        right[i] = ptr[i * ch + 1]
                    }
                }
                onStereoFrames(left, right, sampleRate)
            }
        }
        guard status == noErr, let procID = createdProcID else {
            teardownTapOnly()
            return (false, false)
        }
        ioProcID = procID

        guard AudioDeviceStart(aggregateDeviceID, procID) == noErr else {
            teardownTapOnly()
            return (false, false)
        }
        started = true
        return (true, targetedSingleApp)
    }

    private func installDefaultOutputDeviceListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            // Wait briefly for CoreAudio HAL route switch (e.g. AirPods / USB DAC plug-in) then rebuild tap transparently
            self.lifecycleQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.stopped, let cb = self.savedCallback else { return }
                _ = self.buildAndStartTap(
                    targetPID: self.savedTargetPID,
                    targetBundleID: self.savedTargetBundleID,
                    onStereoFrames: cb
                )
            }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, lifecycleQueue, block) == noErr {
            defaultDeviceListenerBlock = block
        }
    }

    private func removeDefaultOutputDeviceListener() {
        guard let block = defaultDeviceListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, lifecycleQueue, block)
        defaultDeviceListenerBlock = nil
    }

    private func teardownTapOnly() {
        if let procID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            if started { AudioDeviceStop(aggregateDeviceID, procID) }
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil
        started = false
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    func stop() {
        lifecycleQueue.sync {
            stopped = true
            removeDefaultOutputDeviceListener()
            teardownTapOnly()
            savedCallback = nil
        }
    }

    /// Finds CoreAudio process objects belonging to `targetPID` or its bundle family (including browser audio helper subprocesses
    /// like Chrome/Edge/Brave/Arc/Firefox helpers and Safari WebKit GPU). Never includes KTake itself.
    private static func matchingAudioProcessObjects(targetPID: pid_t?, targetBundleID: String?) -> [AudioObjectID] {
        guard targetPID != nil || (targetBundleID?.isEmpty == false) else { return [] }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let bundlePrefix = targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var allObjects = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &allObjects) == noErr else {
            return []
        }

        var matched: [AudioObjectID] = []
        for obj in allObjects where obj != kAudioObjectUnknown {
            let pid = processPID(for: obj)
            if pid == myPID { continue }

            var hit = false
            if let tpid = targetPID, pid == tpid {
                hit = true
            }
            if !hit, !bundlePrefix.isEmpty, let objBundle = processBundleID(for: obj)?.lowercased(), !objBundle.isEmpty {
                if objBundle == bundlePrefix || objBundle.hasPrefix(bundlePrefix + ".") {
                    hit = true
                } else if bundlePrefix == "com.apple.safari" && (objBundle == "com.apple.webkit.gpu" || objBundle == "com.apple.webkit.webcontent") {
                    hit = true
                }
            }
            if hit {
                matched.append(obj)
            }
        }
        return matched
    }

    private static func processPID(for obj: AudioObjectID) -> pid_t {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr else { return 0 }
        return pid
    }

    private static func processBundleID(for obj: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private static func audioProcessObjectID(forPID pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var targetPID = pid
        var objID: AudioObjectID = kAudioObjectUnknown
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &targetPID,
            &outSize,
            &objID
        )
        guard status == noErr, objID != kAudioObjectUnknown else { return nil }
        return objID
    }
}

// MARK: - Streaming WAV + H.264 MP4 + Latency-Compensated Stage Video Preview Bridge

private final class CaptureStreamBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let audioQueue = DispatchQueue(label: "ktake.syscap.audio", qos: .userInitiated)
    let videoQueue = DispatchQueue(label: "ktake.syscap.video", qos: .userInitiated)

    private let clipLock = NSLock()
    private var wavHandle: FileHandle?
    private var totalAudioFrames: Int64 = 0
    private let targetSampleRate: Double = Double(FastRoformerLiveChunkProcessor.sampleRate)
    private let liveMonitor: LiveStreamRemovalMonitor?
    // Continuous-phase 4-point Catmull-Rom stereo resampler (eliminates 10.6ms block-edge clicks on 48kHz -> 44.1kHz taps)
    private var resampleSrcRate: Double = 0
    private var resampleBufL: [Float] = []
    private var resampleBufR: [Float] = []
    private var resampleReadPos: Double = 0

    private var videoWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var videoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var videoSessionStarted = false
    private var videoFramesWritten = 0
    private var videoURL: URL?
    private var clipAudioStartHostTime: CFTimeInterval?
    private var clipVideoLastPTS: Double = -1

    // Stage live video delay ring buffer: IOSurface-backed NV12 CVPixelBuffers (zero CIContext / zero CGImage / silky 60 fps)
    private let enableStageVideoPreview: Bool
    private let previewLock = NSLock()
    private var previewFrames: [(timestamp: CFTimeInterval, buffer: CVPixelBuffer)] = []
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var poolFormat: OSType = 0
    private var cachedFormatDesc: CMVideoFormatDescription?
    private var smoothedAudioDelay: Double = -1
    private var lastDisplayedTimestamp: CFTimeInterval = -1
    private var hasEverReceivedVideo = false

    // Direct take-backing recording fallback (when liveMonitor is disabled)
    private let takeRecLock = NSLock()
    private var takeInstHandle: FileHandle?
    private var takeOrigHandle: FileHandle?
    private var takeInstURL: URL?
    private var takeOrigURL: URL?
    private var takeFrames: Int64 = 0

    // Independent video writer for live vocal takes (does not collide with clip recording)
    private let takeVideoLock = NSLock()
    private var takeVideoWriter: AVAssetWriter?
    private var takeVideoInput: AVAssetWriterInput?
    private var takeVideoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var takeVideoSessionStarted = false
    private var takeVideoFramesWritten = 0
    private var takeVideoURL: URL?
    private var takeVideoStartHostTime: CFTimeInterval = 0
    private var takeVideoLastPTS: Double = -1

    private let levelLock = NSLock()
    private var latestLevel: Float = 0
    private let onStreamStopped: ((String) -> Void)?
    private var didReportStreamStop = false

    init(
        liveMonitor: LiveStreamRemovalMonitor?,
        enableStageVideoPreview: Bool,
        onStreamStopped: ((String) -> Void)? = nil
    ) {
        self.liveMonitor = liveMonitor
        self.enableStageVideoPreview = enableStageVideoPreview
        self.onStreamStopped = onStreamStopped
        super.init()
    }

    func beginClipRecording(wavURL: URL, videoURL: URL?, videoWidth: Int, videoHeight: Int) throws {
        FileManager.default.createFile(atPath: wavURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: wavURL)
        handle.write(Self.makeWavHeader(sampleRate: UInt32(FastRoformerLiveChunkProcessor.sampleRate), channels: 2, dataBytes: 0))

        var newWriter: AVAssetWriter? = nil
        var newInput: AVAssetWriterInput? = nil
        var newAdaptor: AVAssetWriterInputPixelBufferAdaptor? = nil
        if let videoURL {
            let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: videoWidth,
                AVVideoHeightKey: videoHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 5_500_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: videoWidth,
                kCVPixelBufferHeightKey as String: videoHeight
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
            if writer.canAdd(input) {
                writer.add(input)
                writer.startWriting()
                newWriter = writer
                newInput = input
                newAdaptor = adaptor
            }
        }

        clipLock.lock()
        wavHandle = handle
        totalAudioFrames = 0
        self.videoURL = videoURL
        videoWriter = newWriter
        videoInput = newInput
        videoAdaptor = newAdaptor
        videoSessionStarted = false
        videoFramesWritten = 0
        clipAudioStartHostTime = nil
        clipVideoLastPTS = -1
        clipLock.unlock()
    }

    func finishClipRecording() async throws -> (durationSec: Double, videoURL: URL?) {
        clipLock.lock()
        let activeWav = wavHandle
        let activeWriter = videoWriter
        let activeInput = videoInput
        let activeVideoURL = videoURL
        wavHandle = nil
        videoWriter = nil
        videoInput = nil
        videoAdaptor = nil
        videoURL = nil
        clipAudioStartHostTime = nil
        clipVideoLastPTS = -1
        clipLock.unlock()

        let frames: Int64 = await withCheckedContinuation { cont in
            audioQueue.async {
                self.clipLock.lock()
                let total = self.totalAudioFrames
                self.totalAudioFrames = 0
                self.clipLock.unlock()
                if let activeWav {
                    let dataBytes = UInt32(min(UInt64(UInt32.max - 44), UInt64(max(0, total)) * 4))
                    try? activeWav.seek(toOffset: 0)
                    activeWav.write(Self.makeWavHeader(sampleRate: UInt32(FastRoformerLiveChunkProcessor.sampleRate), channels: 2, dataBytes: dataBytes))
                    try? activeWav.close()
                }
                cont.resume(returning: total)
            }
        }

        var finalizedVideo: URL? = nil
        if let writer = activeWriter, let input = activeInput {
            let wroteFrames: Int = await withCheckedContinuation { cont in
                videoQueue.async {
                    self.clipLock.lock()
                    let started = self.videoSessionStarted
                    let count = self.videoFramesWritten
                    self.videoSessionStarted = false
                    self.videoFramesWritten = 0
                    self.clipLock.unlock()
                    if started {
                        input.markAsFinished()
                        writer.finishWriting {
                            cont.resume(returning: writer.status == .completed ? count : 0)
                        }
                    } else {
                        writer.cancelWriting()
                        cont.resume(returning: 0)
                    }
                }
            }
            if wroteFrames > 5, let activeVideoURL {
                finalizedVideo = activeVideoURL
            } else if let activeVideoURL {
                try? FileManager.default.removeItem(at: activeVideoURL)
            }
        }
        return (Double(frames) / targetSampleRate, finalizedVideo)
    }

    func currentLevel() -> Float {
        levelLock.lock()
        defer { levelLock.unlock() }
        return latestLevel
    }

    func hasAnyVideoFrame() -> Bool {
        previewLock.lock()
        defer { previewLock.unlock() }
        return hasEverReceivedVideo
    }

    /// Pops the latency-compensated `CMSampleBuffer` matching `now - smoothedDelay` for direct 60 fps
    /// `AVSampleBufferDisplayLayer` rendering (zero GPU readback, zero SwiftUI redraws, slew-rate limited delay).
    func popDisplaySampleBuffer(audioDelaySec: Double) -> CMSampleBuffer? {
        let now = CACurrentMediaTime()
        let clampedDelay = max(0, min(4.5, audioDelaySec))

        previewLock.lock()
        if smoothedAudioDelay < 0 {
            smoothedAudioDelay = clampedDelay
        } else {
            // Slew-rate limit delay drift to <= ±0.35 ms per 60 Hz tick (~2% playback speed)
            // so targetTime is mathematically guaranteed to advance smoothly at ~1.0x with zero freeze/speedup.
            let delta = clampedDelay - smoothedAudioDelay
            let maxStep = 0.00035
            if abs(delta) <= maxStep {
                smoothedAudioDelay = clampedDelay
            } else {
                smoothedAudioDelay += delta > 0 ? maxStep : -maxStep
            }
        }
        let targetTime = now - smoothedAudioDelay
        guard !previewFrames.isEmpty else {
            previewLock.unlock()
            return nil
        }

        var chosenIdx = -1
        for i in 0..<previewFrames.count {
            if previewFrames[i].timestamp <= targetTime {
                chosenIdx = i
            } else {
                break
            }
        }
        let chosen: (timestamp: CFTimeInterval, buffer: CVPixelBuffer)
        if chosenIdx >= 0 {
            chosen = previewFrames[chosenIdx]
            if chosenIdx > 0 {
                previewFrames.removeFirst(chosenIdx)
            }
        } else {
            chosen = previewFrames[0]
        }

        if abs(chosen.timestamp - lastDisplayedTimestamp) < 0.0005 {
            previewLock.unlock()
            return nil
        }
        lastDisplayedTimestamp = chosen.timestamp
        let pb = chosen.buffer
        previewLock.unlock()

        return makeImmediateSampleBuffer(from: pb)
    }

    private func makeImmediateSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        previewLock.lock()
        var desc = cachedFormatDesc
        let needsNewDesc: Bool
        if let existing = desc {
            let dims = CMVideoFormatDescriptionGetDimensions(existing)
            let subType = CMFormatDescriptionGetMediaSubType(existing)
            needsNewDesc = (dims.width != w || dims.height != h || subType != fmt)
        } else {
            needsNewDesc = true
        }
        if needsNewDesc {
            var newDesc: CMVideoFormatDescription?
            let st = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &newDesc)
            if st == noErr, let created = newDesc {
                desc = created
                cachedFormatDesc = created
            } else {
                previewLock.unlock()
                return nil
            }
        }
        previewLock.unlock()
        guard let formatDesc = desc else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    private func clonePixelBufferFast(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)

        if pixelBufferPool == nil || poolWidth != w || poolHeight != h || poolFormat != fmt {
            pixelBufferPool = nil
            poolWidth = w
            poolHeight = h
            poolFormat = fmt
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 16
            ]
            let bufAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: fmt,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufAttrs as CFDictionary, &pixelBufferPool)
        }
        guard let pool = pixelBufferPool else { return nil }
        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }

        let planeCount = CVPixelBufferGetPlaneCount(src)
        if planeCount > 0 {
            for p in 0..<planeCount {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, p),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { continue }
                let sBpr = CVPixelBufferGetBytesPerRowOfPlane(src, p)
                let dBpr = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
                let rows = min(CVPixelBufferGetHeightOfPlane(src, p), CVPixelBufferGetHeightOfPlane(dst, p))
                if sBpr == dBpr {
                    memcpy(dBase, sBase, sBpr * rows)
                } else {
                    let rowCopy = min(sBpr, dBpr)
                    for r in 0..<rows {
                        memcpy(dBase.advanced(by: r * dBpr), sBase.advanced(by: r * sBpr), rowCopy)
                    }
                }
            }
        } else if let sBase = CVPixelBufferGetBaseAddress(src), let dBase = CVPixelBufferGetBaseAddress(dst) {
            let sBpr = CVPixelBufferGetBytesPerRow(src)
            let dBpr = CVPixelBufferGetBytesPerRow(dst)
            let rows = min(h, CVPixelBufferGetHeight(dst))
            if sBpr == dBpr {
                memcpy(dBase, sBase, sBpr * rows)
            } else {
                let rowCopy = min(sBpr, dBpr)
                for r in 0..<rows {
                    memcpy(dBase.advanced(by: r * dBpr), sBase.advanced(by: r * sBpr), rowCopy)
                }
            }
        }
        return dst
    }

    func ingestExternalStereo(left: [Float], right: [Float], sampleRate: Double) {
        audioQueue.async { [weak self] in
            self?.processStereoPCM(left: left, right: right, srcRate: sampleRate)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        levelLock.lock()
        let shouldNotify = !didReportStreamStop
        didReportStreamStop = true
        levelLock.unlock()
        guard shouldNotify else { return }
        let msg = error.localizedDescription.isEmpty
            ? "捕获目标窗口已关闭或系统中断了屏幕捕获"
            : "捕获目标窗口已关闭（\(error.localizedDescription)）"
        onStreamStopped?(msg)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        switch type {
        case .audio:
            handleAudioBuffer(sampleBuffer)
        case .screen:
            handleVideoBuffer(sampleBuffer)
        default:
            break
        }
    }

    private func handleAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return }

        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        let listSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let ablPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var left = [Float](repeating: 0, count: numFrames)
        var right = [Float](repeating: 0, count: numFrames)

        if isFloat && asbd.mBitsPerChannel == 32 {
            if isNonInterleaved {
                if let pL = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                    memcpy(&left, pL, numFrames * MemoryLayout<Float>.stride)
                }
                if buffers.count > 1, let pR = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                    memcpy(&right, pR, numFrames * MemoryLayout<Float>.stride)
                } else {
                    right = left
                }
            } else if let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<numFrames {
                    left[i] = p[i * channels]
                    right[i] = channels > 1 ? p[i * channels + 1] : left[i]
                }
            }
        } else if !isFloat && asbd.mBitsPerChannel == 16 {
            let scale: Float = 1.0 / 32768.0
            if isNonInterleaved {
                if let pL = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                    for i in 0..<numFrames { left[i] = Float(pL[i]) * scale }
                }
                if buffers.count > 1, let pR = buffers[1].mData?.assumingMemoryBound(to: Int16.self) {
                    for i in 0..<numFrames { right[i] = Float(pR[i]) * scale }
                } else {
                    right = left
                }
            } else if let p = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                for i in 0..<numFrames {
                    left[i] = Float(p[i * channels]) * scale
                    right[i] = channels > 1 ? Float(p[i * channels + 1]) * scale : left[i]
                }
            }
        } else {
            return
        }

        let srcRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : targetSampleRate
        processStereoPCM(left: left, right: right, srcRate: srcRate)
    }

    private func processStereoPCM(left: [Float], right: [Float], srcRate: Double) {
        let numFrames = left.count
        guard numFrames > 0 else { return }

        let outL: [Float]
        let outR: [Float]
        if abs(srcRate - targetSampleRate) > 1.0 {
            if abs(srcRate - resampleSrcRate) > 1.0 || resampleBufL.isEmpty {
                resampleSrcRate = srcRate
                resampleBufL = [left[0]]
                resampleBufR = [right[0]]
                resampleReadPos = 1.0
            }
            resampleBufL.append(contentsOf: left)
            resampleBufR.append(contentsOf: right)
            let step = srcRate / targetSampleRate
            let maxRead = resampleBufL.count - 2
            var rL: [Float] = []
            var rR: [Float] = []
            if maxRead > Int(resampleReadPos) {
                let est = max(1, Int((Double(maxRead) - resampleReadPos) / step) + 2)
                rL.reserveCapacity(est)
                rR.reserveCapacity(est)
                while Int(resampleReadPos) + 2 < resampleBufL.count {
                    let i = Int(resampleReadPos)
                    let t = Float(resampleReadPos - Double(i))
                    let t2 = t * t
                    let t3 = t2 * t
                    let p0L = resampleBufL[i - 1], p1L = resampleBufL[i], p2L = resampleBufL[i + 1], p3L = resampleBufL[i + 2]
                    let vL = 0.5 * ((2 * p1L) + (-p0L + p2L) * t + (2 * p0L - 5 * p1L + 4 * p2L - p3L) * t2 + (-p0L + 3 * p1L - 3 * p2L + p3L) * t3)
                    let p0R = resampleBufR[i - 1], p1R = resampleBufR[i], p2R = resampleBufR[i + 1], p3R = resampleBufR[i + 2]
                    let vR = 0.5 * ((2 * p1R) + (-p0R + p2R) * t + (2 * p0R - 5 * p1R + 4 * p2R - p3R) * t2 + (-p0R + 3 * p1R - 3 * p2R + p3R) * t3)
                    rL.append(vL)
                    rR.append(vR)
                    resampleReadPos += step
                }
                let drop = max(0, Int(resampleReadPos) - 1)
                if drop > 0 {
                    resampleBufL.removeFirst(drop)
                    resampleBufR.removeFirst(drop)
                    resampleReadPos -= Double(drop)
                }
            }
            guard !rL.isEmpty else { return }
            outL = rL; outR = rR
        } else {
            outL = left; outR = right
        }

        var sumSq: Float = 0
        var pcm16 = [Int16](repeating: 0, count: outL.count * 2)
        for i in 0..<outL.count {
            let l = max(-1, min(1, outL[i]))
            let r = max(-1, min(1, outR[i]))
            sumSq += 0.5 * (l * l + r * r)
            pcm16[i * 2] = Int16((l * 32767).rounded())
            pcm16[i * 2 + 1] = Int16((r * 32767).rounded())
        }
        let rms = sqrt(sumSq / Float(max(1, outL.count)))
        let meter = min(1, max(0, rms * 3.2))
        levelLock.lock()
        latestLevel = latestLevel * 0.45 + meter * 0.55
        levelLock.unlock()

        let audioNow = CACurrentMediaTime()
        pcm16.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                let d = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: raw.count, deallocator: .none)
                clipLock.lock()
                if let h = wavHandle {
                    let chunkSec = Double(outL.count) / targetSampleRate
                    if let t0 = clipAudioStartHostTime {
                        let expectedSec = max(0, (audioNow - t0) - chunkSec)
                        let writtenSec = Double(totalAudioFrames) / targetSampleRate
                        let gapSec = expectedSec - writtenSec
                        if gapSec > 0.08 && gapSec < 60.0 {
                            let padFrames = Int((gapSec * targetSampleRate).rounded())
                            if padFrames > 0 {
                                let zeros = Data(count: padFrames * 4)
                                h.write(zeros)
                                totalAudioFrames += Int64(padFrames)
                            }
                        }
                    } else {
                        clipAudioStartHostTime = audioNow - chunkSec
                    }
                    h.write(d)
                    totalAudioFrames += Int64(outL.count)
                }
                clipLock.unlock()
                takeRecLock.lock()
                if let h1 = takeInstHandle, let h2 = takeOrigHandle {
                    h1.write(d)
                    h2.write(d)
                    takeFrames += Int64(outL.count)
                }
                takeRecLock.unlock()
            }
        }
        liveMonitor?.appendCapturedStereo(left: outL, right: outR)
    }

    /// Returns the delay-compensated pixel buffer matching what is currently displayed on stage
    /// (`now - smoothedAudioDelay`) so recorded take video stays strictly phase-locked to live monitor audio.
    private func latestDelayedPixelBuffer(at now: CFTimeInterval, fallback: CVPixelBuffer?) -> CVPixelBuffer? {
        previewLock.lock()
        defer { previewLock.unlock() }
        guard !previewFrames.isEmpty else { return fallback }
        let delay = max(0, smoothedAudioDelay)
        let targetTime = now - delay
        var chosenIdx = -1
        for i in 0..<previewFrames.count {
            if previewFrames[i].timestamp <= targetTime {
                chosenIdx = i
            } else {
                break
            }
        }
        if chosenIdx >= 0 {
            return previewFrames[chosenIdx].buffer
        }
        return previewFrames.first?.buffer ?? fallback
    }

    private func appendTakeVideoFrameLockedOnVideoQueue(pixelBuffer: CVPixelBuffer, now: CFTimeInterval) {
        takeVideoLock.lock()
        let tWriter = takeVideoWriter
        let tInput = takeVideoInput
        let tAdaptor = takeVideoAdaptor
        let tStarted = takeVideoSessionStarted
        let startHost = takeVideoStartHostTime
        let lastPTS = takeVideoLastPTS
        takeVideoLock.unlock()

        guard let tWriter, let tInput, let tAdaptor,
              tWriter.status == .writing, tInput.isReadyForMoreMediaData else { return }

        let relSec: Double
        if !tStarted {
            relSec = 0.0
            tWriter.startSession(atSourceTime: .zero)
        } else {
            let rawRel = max(0.0, now - startHost)
            relSec = max(lastPTS + (1.0 / 120.0), rawRel)
        }
        let cmPts = CMTime(seconds: relSec, preferredTimescale: 600)
        if tAdaptor.append(pixelBuffer, withPresentationTime: cmPts) {
            takeVideoLock.lock()
            takeVideoSessionStarted = true
            takeVideoLastPTS = relSec
            takeVideoFramesWritten += 1
            takeVideoLock.unlock()
        }
    }

    private func handleVideoBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()

        // 1. Copy full-res Retina NV12 CVPixelBuffer into IOSurface ring buffer (<0.2 ms, zero CIContext, 60 fps)
        if enableStageVideoPreview, let copy = clonePixelBufferFast(pixelBuffer) {
            previewLock.lock()
            hasEverReceivedVideo = true
            previewFrames.append((now, copy))
            let cutoff = now - 4.8
            if let firstKeep = previewFrames.firstIndex(where: { $0.timestamp >= cutoff }), firstKeep > 0 {
                previewFrames.removeFirst(firstKeep)
            }
            if previewFrames.count > 300 {
                previewFrames.removeFirst(previewFrames.count - 300)
            }
            previewLock.unlock()
        }

        // 2. Write full-res frame into background MP4 clip writer anchored strictly to clipAudioStartHostTime
        // so video t=0 matches WAV t=0 with zero leading or silent-gap A/V drift.
        clipLock.lock()
        let writer = videoWriter
        let input = videoInput
        let adaptor = videoAdaptor
        let started = videoSessionStarted
        let audioOrigin = clipAudioStartHostTime
        let prevVideoPTS = clipVideoLastPTS
        clipLock.unlock()

        if let writer, let input, let adaptor, let audioOrigin,
           writer.status == .writing, input.isReadyForMoreMediaData {
            let relSec: Double
            if !started {
                relSec = max(0.0, now - audioOrigin)
                writer.startSession(atSourceTime: .zero)
                clipLock.lock()
                videoSessionStarted = true
                clipLock.unlock()
            } else {
                let rawRel = max(0.0, now - audioOrigin)
                relSec = max(prevVideoPTS + (1.0 / 120.0), rawRel)
            }
            let cmPts = CMTime(seconds: relSec, preferredTimescale: 600)
            if adaptor.append(pixelBuffer, withPresentationTime: cmPts) {
                clipLock.lock()
                clipVideoLastPTS = relSec
                videoFramesWritten += 1
                clipLock.unlock()
            }
        }

        // 3. Write delay-compensated stage frame into live vocal take MP4 (strictly aligned with monitor audio & mic)
        takeVideoLock.lock()
        let takeActive = (takeVideoWriter != nil)
        takeVideoLock.unlock()
        if takeActive, let syncedBuffer = latestDelayedPixelBuffer(at: now, fallback: pixelBuffer) {
            appendTakeVideoFrameLockedOnVideoQueue(pixelBuffer: syncedBuffer, now: now)
        }
    }

    func beginTakeVideoRecording(videoURL: URL, videoWidth: Int, videoHeight: Int) throws {
        let evenW = max(2, (videoWidth / 2) * 2)
        let evenH = max(2, (videoHeight / 2) * 2)
        let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: evenW,
            kCVPixelBufferHeightKey as String: evenH
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        guard writer.canAdd(input) else { return }
        writer.add(input)
        writer.startWriting()
        let startNow = CACurrentMediaTime()
        takeVideoLock.lock()
        takeVideoWriter = writer
        takeVideoInput = input
        takeVideoAdaptor = adaptor
        takeVideoURL = videoURL
        takeVideoSessionStarted = false
        takeVideoFramesWritten = 0
        takeVideoStartHostTime = startNow
        takeVideoLastPTS = -1
        takeVideoLock.unlock()

        // Immediately anchor t=0.000 with the current on-screen delayed frame so static/paused frames still start on beat
        videoQueue.async { [weak self] in
            guard let self else { return }
            if let initial = self.latestDelayedPixelBuffer(at: startNow, fallback: nil) {
                self.appendTakeVideoFrameLockedOnVideoQueue(pixelBuffer: initial, now: startNow)
            }
        }
    }

    func finishTakeVideoRecording() async -> URL? {
        takeVideoLock.lock()
        let activeWriter = takeVideoWriter
        let activeInput = takeVideoInput
        let activeAdaptor = takeVideoAdaptor
        let activeURL = takeVideoURL
        takeVideoWriter = nil
        takeVideoInput = nil
        takeVideoAdaptor = nil
        takeVideoURL = nil
        takeVideoLock.unlock()

        guard let writer = activeWriter, let input = activeInput else { return nil }
        let endNow = CACurrentMediaTime()
        let wroteFrames: Int = await withCheckedContinuation { cont in
            videoQueue.async {
                self.takeVideoLock.lock()
                var started = self.takeVideoSessionStarted
                var count = self.takeVideoFramesWritten
                let startHost = self.takeVideoStartHostTime
                let lastPTS = self.takeVideoLastPTS
                self.takeVideoLock.unlock()

                if started, let adaptor = activeAdaptor,
                   writer.status == .writing, input.isReadyForMoreMediaData,
                   let finalFrame = self.latestDelayedPixelBuffer(at: endNow, fallback: nil) {
                    let endRel = max(lastPTS + (1.0 / 120.0), max(0.0, endNow - startHost))
                    if adaptor.append(finalFrame, withPresentationTime: CMTime(seconds: endRel, preferredTimescale: 600)) {
                        count += 1
                    }
                }

                self.takeVideoLock.lock()
                self.takeVideoSessionStarted = false
                self.takeVideoFramesWritten = 0
                self.takeVideoLock.unlock()

                if started {
                    input.markAsFinished()
                    writer.finishWriting {
                        cont.resume(returning: writer.status == .completed ? count : 0)
                    }
                } else {
                    writer.cancelWriting()
                    cont.resume(returning: 0)
                }
            }
        }
        if wroteFrames >= 1, let activeURL {
            return activeURL
        }
        if let activeURL { try? FileManager.default.removeItem(at: activeURL) }
        return nil
    }

    func cancelTakeVideoRecording() {
        takeVideoLock.lock()
        let activeWriter = takeVideoWriter
        let activeURL = takeVideoURL
        takeVideoWriter = nil
        takeVideoInput = nil
        takeVideoAdaptor = nil
        takeVideoURL = nil
        takeVideoSessionStarted = false
        takeVideoFramesWritten = 0
        takeVideoLock.unlock()
        activeWriter?.cancelWriting()
        if let activeURL { try? FileManager.default.removeItem(at: activeURL) }
    }

    func beginRecordingBacking(instURL: URL, origURL: URL) throws {
        FileManager.default.createFile(atPath: instURL.path, contents: nil)
        FileManager.default.createFile(atPath: origURL.path, contents: nil)
        let h1 = try FileHandle(forWritingTo: instURL)
        let h2 = try FileHandle(forWritingTo: origURL)
        let hdr = Self.makeWavHeader(sampleRate: UInt32(FastRoformerLiveChunkProcessor.sampleRate), channels: 2, dataBytes: 0)
        h1.write(hdr)
        h2.write(hdr)
        takeRecLock.lock()
        takeInstHandle = h1
        takeOrigHandle = h2
        takeInstURL = instURL
        takeOrigURL = origURL
        takeFrames = 0
        takeRecLock.unlock()
    }

    func finishRecordingBacking() async -> LiveTakeBackingOutput? {
        takeRecLock.lock()
        let h1 = takeInstHandle
        let h2 = takeOrigHandle
        let u1 = takeInstURL
        let u2 = takeOrigURL
        let frames = takeFrames
        takeInstHandle = nil
        takeOrigHandle = nil
        takeInstURL = nil
        takeOrigURL = nil
        takeFrames = 0
        takeRecLock.unlock()

        guard let h1, let h2, let u1, let u2 else { return nil }
        let dataBytes = UInt32(min(UInt64(UInt32.max - 44), UInt64(max(0, frames)) * 4))
        let hdr = Self.makeWavHeader(sampleRate: UInt32(FastRoformerLiveChunkProcessor.sampleRate), channels: 2, dataBytes: dataBytes)
        try? h1.seek(toOffset: 0); h1.write(hdr); try? h1.close()
        try? h2.seek(toOffset: 0); h2.write(hdr); try? h2.close()
        let dur = Double(frames) / targetSampleRate
        if dur < 0.1 {
            try? FileManager.default.removeItem(at: u1)
            try? FileManager.default.removeItem(at: u2)
            return nil
        }
        return LiveTakeBackingOutput(instURL: u1, origURL: u2, videoURL: nil, durationSec: dur)
    }

    func cancelRecordingBacking() {
        takeRecLock.lock()
        let h1 = takeInstHandle; let h2 = takeOrigHandle
        let u1 = takeInstURL; let u2 = takeOrigURL
        takeInstHandle = nil; takeOrigHandle = nil
        takeInstURL = nil; takeOrigURL = nil
        takeFrames = 0
        takeRecLock.unlock()
        try? h1?.close(); try? h2?.close()
        if let u1 { try? FileManager.default.removeItem(at: u1) }
        if let u2 { try? FileManager.default.removeItem(at: u2) }
    }

    func finish() async throws -> (durationSec: Double, videoURL: URL?) {
        previewLock.lock()
        previewFrames.removeAll()
        pixelBufferPool = nil
        cachedFormatDesc = nil
        previewLock.unlock()
        cancelRecordingBacking()
        cancelTakeVideoRecording()
        return try await finishClipRecording()
    }

    static func makeWavHeader(sampleRate: UInt32, channels: UInt16, dataBytes: UInt32) -> Data {
        var header = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2
        header.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) &+ dataBytes)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(UInt16(16))
        header.append(contentsOf: "data".utf8)
        appendLE(dataBytes)
        return header
    }
}

// MARK: - Live Sliding-Window CoreML Vocal Removal + Signalsmith Stretch + Synced Take Backing Recorder

/// Sliding-window real-time deadline watchdog for live screen-capture vocal removal.
/// Tracks inference misses over a 30s window, sheds stale backlog so A/V latency stays bounded,
/// smoothly degrades to zero-latency DSP on sustained overload, and silently probes for auto-recovery.
struct LiveDeadlineWatchdog: Sendable {
    let windowSec: Double
    let maxMissesInWindow: Int
    let deadlineRatio: Double
    let initialRecoveryCooldownSec: Double
    let maxRecoveryCooldownSec: Double
    let recoveryHealthyRatio: Double

    private(set) var missTimestamps: [Double] = []
    private(set) var totalDeadlineMisses: Int = 0
    private(set) var backlogDrops: Int = 0
    private(set) var isDegraded: Bool = false
    private(set) var isProbing: Bool = false
    private(set) var currentCooldownSec: Double
    private(set) var nextProbeAt: Double = 0

    init(
        windowSec: Double = 30.0,
        maxMissesInWindow: Int = 5,
        deadlineRatio: Double = 0.92,
        initialRecoveryCooldownSec: Double = 15.0,
        maxRecoveryCooldownSec: Double = 60.0,
        recoveryHealthyRatio: Double = 0.65
    ) {
        self.windowSec = windowSec
        self.maxMissesInWindow = max(1, maxMissesInWindow)
        self.deadlineRatio = deadlineRatio
        self.initialRecoveryCooldownSec = initialRecoveryCooldownSec
        self.maxRecoveryCooldownSec = maxRecoveryCooldownSec
        self.recoveryHealthyRatio = recoveryHealthyRatio
        self.currentCooldownSec = initialRecoveryCooldownSec
    }

    mutating func reset() {
        missTimestamps.removeAll(keepingCapacity: true)
        isDegraded = false
        isProbing = false
        currentCooldownSec = initialRecoveryCooldownSec
        nextProbeAt = 0
    }

    mutating func recordBacklogDrop(now: Double) -> Bool {
        backlogDrops += 1
        return recordMiss(now: now)
    }

    mutating func recordInference(durationSec: Double, strideSec: Double, now: Double) -> Bool {
        prune(now: now)
        if durationSec > max(0.05, strideSec) * deadlineRatio {
            return recordMiss(now: now)
        }
        return false
    }

    private mutating func recordMiss(now: Double) -> Bool {
        prune(now: now)
        missTimestamps.append(now)
        totalDeadlineMisses += 1
        if !isDegraded && missTimestamps.count >= maxMissesInWindow {
            enterDegraded(now: now)
            return true
        }
        return false
    }

    mutating func enterDegraded(now: Double) {
        isDegraded = true
        isProbing = false
        currentCooldownSec = initialRecoveryCooldownSec
        nextProbeAt = now + currentCooldownSec
    }

    mutating func shouldStartRecoveryProbe(now: Double) -> Bool {
        guard isDegraded, !isProbing, now >= nextProbeAt else { return false }
        isProbing = true
        return true
    }

    /// Evaluates a silent recovery probe. Returns `true` if AI inference is healthy again and should resume.
    mutating func finishRecoveryProbe(succeeded: Bool, durationSec: Double, strideSec: Double, now: Double) -> Bool {
        isProbing = false
        if succeeded && durationSec <= max(0.05, strideSec) * recoveryHealthyRatio {
            reset()
            return true
        }
        currentCooldownSec = min(maxRecoveryCooldownSec, currentCooldownSec * 2.0)
        nextProbeAt = now + currentCooldownSec
        return false
    }

    private mutating func prune(now: Double) {
        let cutoff = now - windowSec
        if let firstValid = missTimestamps.firstIndex(where: { $0 >= cutoff }) {
            if firstValid > 0 { missTimestamps.removeFirst(firstValid) }
        } else {
            missTimestamps.removeAll(keepingCapacity: true)
        }
    }
}

private final class LiveStreamRemovalMonitor: @unchecked Sendable {
    private let processor: FastRoformerLiveChunkProcessor?
    private let processorLoadError: String?
    private let workerQueue = DispatchQueue(label: "ktake.syscap.live-fast-sep", qos: .userInitiated)
    private let takeWriteQueue = DispatchQueue(label: "ktake.syscap.take-backing", qos: .utility)
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var stretchHandle: KTakeStretchHandle?

    private let sampleRate = FastRoformerLiveChunkProcessor.sampleRate // 44,100
    private let windowLen = FastRoformerLiveChunkProcessor.windowSamples // 65,024 (~1.474s)
    // 16-frame (~186ms) right-edge lookahead margin gives the bidirectional model
    // future context on every emitted sample AND enables timestamp-aligned 40ms boundary crossfade.
    private let rightMargin = 8_192 // 16 * 512 (~0.186s)
    private var strideLen = 24_576  // 48 * 512 (~0.557s); widens up to 40,960 (~0.929s) on slower CPUs
    private var slowChunkStreak = 0
    private var watchdog = LiveDeadlineWatchdog()
    private let fadeLen = 1_764     // 40 ms crossfade (must be <= rightMargin)
    private var configObserver: NSObjectProtocol?

    private let inLock = NSLock()
    private var historyL: [Float] = []
    private var historyR: [Float] = []
    private var pendingNewSamples = 0
    private var totalCapturedFrames: Int64 = 0
    private var totalPlayedFrames: Int64 = 0
    private var isProcessing = false
    private var stopped = false
    private var chunkCount = 0
    private var lastInferenceSec: Double = 0.02

    private let outLock = NSLock()
    private var outInstL: [Float] = []
    private var outInstR: [Float] = []
    private var outOrigL: [Float] = []
    private var outOrigR: [Float] = []
    private var outReadIdx = 0
    private var prevTailInstL: [Float] = []
    private var prevTailInstR: [Float] = []

    // Synchronized take backing recording (captures exact frames played to singer's ears)
    private let recLock = NSLock()
    private var isRecordingTakeBacking = false
    private var recInstHandle: FileHandle?
    private var recOrigHandle: FileHandle?
    private var recInstURL: URL?
    private var recOrigURL: URL?
    private var recFrames: Int64 = 0
    private var recFirstHostTime: UInt64?
    private var recStretchLatencySec: Double = 0

    var vocalBlend: Float = 0 // 0.0 = pure accompaniment, 1.0 = full original vocal
    var preferOriginal: Bool {
        get { vocalBlend >= 0.99 }
        set { vocalBlend = newValue ? 1.0 : 0.0 }
    }
    var outputGain: Float = 0.85
    private var currentSemitones: Int = 0
    private let onTelemetryUpdate: @Sendable (Int, Double, String, Int, Int) -> Void

    init(
        weights: URL?,
        vocalBlend: Float,
        gain: Float,
        onTelemetryUpdate: @escaping @Sendable (Int, Double, String, Int, Int) -> Void
    ) throws {
        var loadedProcessor: FastRoformerLiveChunkProcessor? = nil
        var loadErr: String? = nil
        if let weights {
            do {
                loadedProcessor = try FastRoformerLiveChunkProcessor(weights: weights)
            } catch {
                loadErr = error.localizedDescription
                fputs("[KTake] FastRoformerLiveChunkProcessor load failed: \(error.localizedDescription)\n", stderr)
            }
        } else {
            loadErr = "未找到内置极速消人声模型"
            fputs("[KTake] Bundled KTakeRoFormerTiny.ktm not found for live capture\n", stderr)
        }
        self.processor = loadedProcessor
        self.processorLoadError = loadErr
        self.vocalBlend = max(0, min(1, vocalBlend))
        self.outputGain = gain
        self.onTelemetryUpdate = onTelemetryUpdate
        self.stretchHandle = ktake_stretch_create(2, Float(sampleRate), 0, 1)
    }

    deinit {
        if let h = stretchHandle {
            ktake_stretch_destroy(h)
            stretchHandle = nil
        }
    }

    struct TelemetrySnapshot {
        let loadFailed: Bool
        let chunks: Int
        let lastInferSec: Double
        let strideLen: Int
        let computeLabel: String
        let deadlineMisses: Int
        let backlogDrops: Int
    }

    func telemetrySnapshot() -> TelemetrySnapshot {
        inLock.lock()
        let snap = TelemetrySnapshot(
            loadFailed: processor == nil,
            chunks: chunkCount,
            lastInferSec: lastInferenceSec,
            strideLen: strideLen,
            computeLabel: processor?.activeComputeLabel ?? "AI",
            deadlineMisses: watchdog.totalDeadlineMisses,
            backlogDrops: watchdog.backlogDrops
        )
        inLock.unlock()
        return snap
    }

    private func formatBackendLabel(_ snap: TelemetrySnapshot) -> String {
        if snap.loadFailed {
            return "⚠️ 极速消人声加载失败"
        }
        if snap.chunks > 0 {
            let ms = Int((snap.lastInferSec * 1000).rounded())
            return "⚡ 极速消人声"
        }
        return "⚡ 极速消人声 · 准备中"
    }

    func setPitchSemitones(_ semitones: Int) {
        currentSemitones = semitones
        if let h = stretchHandle {
            ktake_stretch_set_semitones(h, Float(semitones))
        }
    }

    /// Exact physical end-to-end audio pipeline latency (`(totalCaptured - totalPlayed) / sampleRate`)
    /// so stage video preview stays lip-synced to the sliding-window accompaniment.
    func currentAudioDelaySeconds() -> Double {
        inLock.lock()
        let chunks = chunkCount
        let captured = totalCapturedFrames
        let inf = lastInferenceSec
        let curStride = strideLen
        inLock.unlock()
        if chunks == 0 {
            return max(0.3, min(4.2, Double(curStride + rightMargin) / Double(sampleRate) + inf))
        }
        outLock.lock()
        let played = totalPlayedFrames
        outLock.unlock()
        guard played > 0 else {
            return max(0.3, min(4.2, Double(curStride + rightMargin) / Double(sampleRate) + inf))
        }
        let inFlight = max(0, captured - played)
        return max(0.05, min(4.4, Double(inFlight) / Double(sampleRate)))
    }

    func start() throws {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2) else {
            throw AppFailure(message: "无法创建实时监听音频格式。")
        }
        let node = AVAudioSourceNode(format: fmt) { [weak self] _, timestamp, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let count = Int(frameCount)
            let ptrL = abl[0].mData?.assumingMemoryBound(to: Float.self)
            let ptrR = abl.count > 1 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : ptrL
            let gain = self.outputGain
            let blend = max(0, min(1, self.vocalBlend))
            let instW = 1 - blend

            self.outLock.lock()
            let available = self.outInstL.count - self.outReadIdx
            let toRead = min(count, max(0, available))
            var recInst: [Int16]? = nil
            var recOrig: [Int16]? = nil
            let wantRec = self.isRecordingTakeBacking
            if wantRec && self.recFirstHostTime == nil {
                let ts = timestamp.pointee
                if ts.mFlags.contains(.hostTimeValid) {
                    self.recFirstHostTime = ts.mHostTime
                }
                if self.currentSemitones != 0, let h = self.stretchHandle {
                    self.recStretchLatencySec = Double(max(0, ktake_stretch_total_latency(h))) / Double(max(8_000, self.sampleRate))
                } else {
                    self.recStretchLatencySec = 0
                }
            }

            if toRead > 0 {
                let startIdx = self.outReadIdx
                if wantRec {
                    var ri = [Int16](repeating: 0, count: count * 2)
                    var ro = [Int16](repeating: 0, count: count * 2)
                    for i in 0..<toRead {
                        let idx = startIdx + i
                        let il = self.outInstL[idx]
                        let ir = self.outInstR[idx]
                        let ol = self.outOrigL[idx]
                        let or = self.outOrigR[idx]
                        ptrL?[i] = il * instW + ol * blend
                        ptrR?[i] = ir * instW + or * blend
                        ri[i * 2] = Int16((max(-1, min(1, il)) * 32767).rounded())
                        ri[i * 2 + 1] = Int16((max(-1, min(1, ir)) * 32767).rounded())
                        ro[i * 2] = Int16((max(-1, min(1, ol)) * 32767).rounded())
                        ro[i * 2 + 1] = Int16((max(-1, min(1, or)) * 32767).rounded())
                    }
                    recInst = ri
                    recOrig = ro
                } else {
                    for i in 0..<toRead {
                        let idx = startIdx + i
                        let il = self.outInstL[idx]
                        let ir = self.outInstR[idx]
                        let ol = self.outOrigL[idx]
                        let or = self.outOrigR[idx]
                        ptrL?[i] = il * instW + ol * blend
                        ptrR?[i] = ir * instW + or * blend
                    }
                }
                self.outReadIdx += toRead
                self.totalPlayedFrames += Int64(toRead)
                if self.outReadIdx > 176_400 {
                    self.outInstL.removeFirst(self.outReadIdx)
                    self.outInstR.removeFirst(self.outReadIdx)
                    self.outOrigL.removeFirst(self.outReadIdx)
                    self.outOrigR.removeFirst(self.outReadIdx)
                    self.outReadIdx = 0
                }
            } else if wantRec {
                recInst = [Int16](repeating: 0, count: count * 2)
                recOrig = [Int16](repeating: 0, count: count * 2)
            }
            self.outLock.unlock()

            if toRead < count {
                for i in toRead..<count {
                    ptrL?[i] = 0
                    ptrR?[i] = 0
                }
            }

            // Real-time ±6 semitone Signalsmith Stretch (also pass-through on 0 semitones to reset stale state cleanly)
            if let h = self.stretchHandle, let pL = ptrL, let pR = ptrR {
                ktake_stretch_process_planar(h, pL, pR, pL, pR, Int32(count))
            }

            // Apply stage backing volume
            if let pL = ptrL, let pR = ptrR {
                for i in 0..<count {
                    pL[i] *= gain
                    pR[i] *= gain
                }
            }

            if let ri = recInst, let ro = recOrig {
                self.takeWriteQueue.async { [weak self] in
                    guard let self else { return }
                    self.recLock.lock()
                    if let h1 = self.recInstHandle, let h2 = self.recOrigHandle {
                        ri.withUnsafeBytes { raw in
                            if let b = raw.baseAddress {
                                h1.write(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: b), count: raw.count, deallocator: .none))
                            }
                        }
                        ro.withUnsafeBytes { raw in
                            if let b = raw.baseAddress {
                                h2.write(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: b), count: raw.count, deallocator: .none))
                            }
                        }
                        self.recFrames += Int64(count)
                    }
                    self.recLock.unlock()
                }
            }

            return noErr
        }
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        try engine.start()

        // Auto-recover AVAudioEngine when user plugs in headphones / switches AirPods mid-capture
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.inLock.lock()
            let isStopped = self.stopped
            self.inLock.unlock()
            guard !isStopped else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.inLock.lock()
                let stillStopped = self.stopped
                self.inLock.unlock()
                guard !stillStopped, !self.engine.isRunning else { return }
                try? self.engine.start()
            }
        }
    }

    func beginRecordingBacking(instURL: URL, origURL: URL) throws {
        FileManager.default.createFile(atPath: instURL.path, contents: nil)
        FileManager.default.createFile(atPath: origURL.path, contents: nil)
        let h1 = try FileHandle(forWritingTo: instURL)
        let h2 = try FileHandle(forWritingTo: origURL)
        let hdr = CaptureStreamBridge.makeWavHeader(sampleRate: UInt32(sampleRate), channels: 2, dataBytes: 0)
        h1.write(hdr)
        h2.write(hdr)
        recLock.lock()
        recInstHandle = h1
        recOrigHandle = h2
        recInstURL = instURL
        recOrigURL = origURL
        recFrames = 0
        recLock.unlock()

        outLock.lock()
        recFirstHostTime = nil
        recStretchLatencySec = 0
        isRecordingTakeBacking = true
        outLock.unlock()
    }

    func finishRecordingBacking() async -> LiveTakeBackingOutput? {
        outLock.lock()
        isRecordingTakeBacking = false
        let firstHost = recFirstHostTime
        let stretchLat = recStretchLatencySec
        recFirstHostTime = nil
        recStretchLatencySec = 0
        outLock.unlock()

        return await withCheckedContinuation { cont in
            takeWriteQueue.async { [weak self] in
                guard let self else { cont.resume(returning: nil); return }
                self.recLock.lock()
                let h1 = self.recInstHandle
                let h2 = self.recOrigHandle
                let u1 = self.recInstURL
                let u2 = self.recOrigURL
                let frames = self.recFrames
                self.recInstHandle = nil
                self.recOrigHandle = nil
                self.recInstURL = nil
                self.recOrigURL = nil
                self.recFrames = 0
                self.recLock.unlock()

                guard let h1, let h2, let u1, let u2 else {
                    cont.resume(returning: nil)
                    return
                }
                let dataBytes = UInt32(min(UInt64(UInt32.max - 44), UInt64(max(0, frames)) * 4))
                let hdr = CaptureStreamBridge.makeWavHeader(sampleRate: UInt32(self.sampleRate), channels: 2, dataBytes: dataBytes)
                try? h1.seek(toOffset: 0); h1.write(hdr); try? h1.close()
                try? h2.seek(toOffset: 0); h2.write(hdr); try? h2.close()
                let dur = Double(frames) / Double(self.sampleRate)
                if dur < 0.1 {
                    try? FileManager.default.removeItem(at: u1)
                    try? FileManager.default.removeItem(at: u2)
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: LiveTakeBackingOutput(instURL: u1, origURL: u2, videoURL: nil, durationSec: dur, firstHostTime: firstHost, stretchLatencySec: stretchLat))
            }
        }
    }

    func cancelRecordingBacking() {
        outLock.lock()
        isRecordingTakeBacking = false
        recFirstHostTime = nil
        recStretchLatencySec = 0
        outLock.unlock()
        takeWriteQueue.async { [weak self] in
            guard let self else { return }
            self.recLock.lock()
            let h1 = self.recInstHandle; let h2 = self.recOrigHandle
            let u1 = self.recInstURL; let u2 = self.recOrigURL
            self.recInstHandle = nil; self.recOrigHandle = nil
            self.recInstURL = nil; self.recOrigURL = nil
            self.recFrames = 0
            self.recLock.unlock()
            try? h1?.close(); try? h2?.close()
            if let u1 { try? FileManager.default.removeItem(at: u1) }
            if let u2 { try? FileManager.default.removeItem(at: u2) }
        }
    }

    func appendCapturedStereo(left: [Float], right: [Float]) {
        inLock.lock()
        guard !stopped else { inLock.unlock(); return }
        historyL.append(contentsOf: left)
        historyR.append(contentsOf: right)
        totalCapturedFrames += Int64(left.count)
        let maxKeep = windowLen + strideLen * 2
        if historyL.count > maxKeep {
            let drop = historyL.count - maxKeep
            historyL.removeFirst(drop)
            historyR.removeFirst(drop)
        }

        var dispatchAI: ([Float], [Float], Int)? = nil
        let now = CFAbsoluteTimeGetCurrent()
        if processor != nil {
            pendingNewSamples += left.count
            // Backlog shedding: never let stale frames snowball A/V latency under transient CPU spikes
            let maxPending = strideLen * 2 + rightMargin
            if pendingNewSamples > maxPending {
                pendingNewSamples = strideLen
                _ = watchdog.recordBacklogDrop(now: now)
            }
            let needed = (chunkCount == 0) ? (strideLen + rightMargin) : strideLen
            if !isProcessing && pendingNewSamples >= needed && historyL.count >= strideLen + rightMargin {
                let activeStride = strideLen
                let excess = pendingNewSamples - needed
                let snapEnd = historyL.count - excess
                if snapEnd >= activeStride + rightMargin {
                    isProcessing = true
                    pendingNewSamples = excess
                    let winStart = max(0, snapEnd - windowLen)
                    let snapL = Array(historyL[winStart..<snapEnd])
                    let snapR = Array(historyR[winStart..<snapEnd])
                    dispatchAI = (snapL, snapR, activeStride)
                }
            }
        }
        inLock.unlock()

        if let (snapL, snapR, activeStride) = dispatchAI {
            workerQueue.async { [weak self] in
                self?.processSnapshot(snapL: snapL, snapR: snapR, chunkStride: activeStride)
            }
        }
    }

    private func processSnapshot(snapL: [Float], snapR: [Float], chunkStride: Int) {
        defer {
            inLock.lock()
            isProcessing = false
            // Shed stale backlog before picking next window so latency stays bounded
            let maxPending = strideLen * 2 + rightMargin
            if pendingNewSamples > maxPending {
                pendingNewSamples = strideLen
                _ = watchdog.recordBacklogDrop(now: CFAbsoluteTimeGetCurrent())
            }
            let triggerAgain = !stopped && processor != nil && pendingNewSamples >= strideLen && historyL.count >= strideLen + rightMargin
            if triggerAgain {
                let nextStride = strideLen
                let excess = pendingNewSamples - nextStride
                let snapEnd = historyL.count - excess
                if snapEnd >= nextStride + rightMargin {
                    isProcessing = true
                    pendingNewSamples = excess
                    let winStart = max(0, snapEnd - windowLen)
                    let nextL = Array(historyL[winStart..<snapEnd])
                    let nextR = Array(historyR[winStart..<snapEnd])
                    inLock.unlock()
                    workerQueue.async { [weak self] in self?.processSnapshot(snapL: nextL, snapR: nextR, chunkStride: nextStride) }
                } else {
                    inLock.unlock()
                }
            } else {
                inLock.unlock()
            }
        }

        guard let activeProcessor = processor else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let separated = try? activeProcessor.separateWindow(left: snapL, right: snapR)
        guard let (instL, instR) = separated else {
            let snap = telemetrySnapshot()
            onTelemetryUpdate(snap.chunks, Double(snap.strideLen) / Double(sampleRate), formatBackendLabel(snap), snap.deadlineMisses, snap.backlogDrops)
            return
        }
        let dt = CFAbsoluteTimeGetCurrent() - t0
        let now = CFAbsoluteTimeGetCurrent()
        inLock.lock()
        lastInferenceSec = lastInferenceSec * 0.6 + dt * 0.4
        // Adaptive stride guard keeps latency bounded on slower CPUs without ever degrading to Mid-Side DSP
        let currentStrideSec = Double(strideLen) / Double(sampleRate)
        _ = watchdog.recordInference(durationSec: dt, strideSec: currentStrideSec, now: now)
        if dt > currentStrideSec * 0.75 {
            slowChunkStreak += 1
            if slowChunkStreak >= 2 && strideLen < 40_960 {
                strideLen = min(40_960, strideLen + 8_192) // up to ~0.929s (80*512), keeping stride+margin <= 65,024
                slowChunkStreak = 0
            }
        } else if dt < currentStrideSec * 0.55 {
            slowChunkStreak = 0
        }
        let reportedStrideSec = Double(strideLen) / Double(sampleRate)
        inLock.unlock()

        // Emit [sliceStart ..< sliceEnd] with rightMargin lookahead so every emitted sample has full
        // bidirectional context on both sides, and save [sliceEnd ..< sliceEnd + fadeLen] as timestamp-aligned prevTail!
        let n = instL.count
        let sliceEnd = max(chunkStride, n - rightMargin)
        let sliceStart = max(0, sliceEnd - chunkStride)
        var chunkL = Array(instL[sliceStart..<sliceEnd])
        var chunkR = Array(instR[sliceStart..<sliceEnd])

        let origEnd = max(0, snapL.count - rightMargin)
        let origStart = max(0, origEnd - chunkStride)
        let origCount = max(0, origEnd - origStart)
        var origL = [Float](repeating: 0, count: chunkStride)
        var origR = [Float](repeating: 0, count: chunkStride)
        if origCount > 0 {
            let offset = chunkStride - origCount
            for i in 0..<origCount {
                origL[offset + i] = snapL[origStart + i]
                origR[offset + i] = snapR[origStart + i]
            }
        }

        outLock.lock()
        if prevTailInstL.count == fadeLen {
            let ov = min(fadeLen, chunkL.count)
            for i in 0..<ov {
                let w = 0.5 * (1 - cos(Float.pi * Float(i + 1) / Float(ov + 1)))
                chunkL[i] = prevTailInstL[i] * (1 - w) + chunkL[i] * w
                chunkR[i] = prevTailInstR[i] * (1 - w) + chunkR[i] * w
            }
        }
        if sliceEnd + fadeLen <= n {
            prevTailInstL = Array(instL[sliceEnd..<(sliceEnd + fadeLen)])
            prevTailInstR = Array(instR[sliceEnd..<(sliceEnd + fadeLen)])
        }

        outInstL.append(contentsOf: chunkL)
        outInstR.append(contentsOf: chunkR)
        outOrigL.append(contentsOf: origL)
        outOrigR.append(contentsOf: origR)
        let maxBuffered = sampleRate * 5
        let buffered = outInstL.count - outReadIdx
        if buffered > maxBuffered {
            let dropped = buffered - sampleRate * 2
            outReadIdx += dropped
            totalPlayedFrames += Int64(dropped)
        }
        outLock.unlock()

        inLock.lock()
        chunkCount += 1
        let c = chunkCount
        inLock.unlock()
        let snap = telemetrySnapshot()
        onTelemetryUpdate(c, reportedStrideSec, formatBackendLabel(snap), snap.deadlineMisses, snap.backlogDrops)
    }

    func stop() {
        inLock.lock()
        stopped = true
        inLock.unlock()
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        cancelRecordingBacking()
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
    }
}
