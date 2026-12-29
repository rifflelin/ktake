@preconcurrency import AVFoundation
import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum ExternalMvShortVideoStrategy: String, CaseIterable, Identifiable, Sendable {
    case loop
    case freezeLastFrame

    var id: String { rawValue }

    var title: String {
        switch self {
        case .loop: return "循环画面至音频结束"
        case .freezeLastFrame: return "停在最后一帧"
        }
    }
}

enum ExternalMvTargetMode: String, CaseIterable, Identifiable, Sendable {
    case replaceInPlace
    case saveAsNewSong

    var id: String { rawValue }

    var title: String {
        switch self {
        case .replaceInPlace: return "原位增加 / 替换当前曲目 MV"
        case .saveAsNewSong: return "另存为独立新曲目（保留原曲）"
        }
    }
}

enum ExternalMvMuxService {
    struct MuxResult: Sendable {
        let outputURL: URL
        let durationSec: Double
        let usedStreamCopy: Bool
    }

    static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "flv", "avi", "ts", "m2ts", "mpg", "mpeg", "wmv", "3gp", "ogv"
    ]

    /// Mutes the external video completely and muxes its visual stream with `audioURL` (audio file or MV audio track)
    /// into a faststart `.mp4` at `outputURL`, matching `audioURL`'s exact duration.
    static func mux(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        shortStrategy: ExternalMvShortVideoStrategy = .loop,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MuxResult {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: videoURL.path) else {
            throw AppFailure(message: "找不到所选外部视频文件或没有读取权限。")
        }
        guard fm.isReadableFile(atPath: audioURL.path) else {
            throw AppFailure(message: "找不到当前曲目的原音频文件。")
        }
        let vSize = (try? fm.attributesOfItem(atPath: videoURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let aSize = (try? fm.attributesOfItem(atPath: audioURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard vSize > 0 else { throw AppFailure(message: "所选外部视频文件为空。") }
        guard aSize > 0 else { throw AppFailure(message: "原音频文件为空。") }

        let dir = outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpOut = dir.appendingPathComponent(".mux-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: tmpOut) }

        let ffmpeg = KtvMvService.resolveFFmpegPath()
        let videoProbe = ffmpeg.flatMap { KtvMvService.probeWithFFmpeg(ffmpegPath: $0, fileURL: videoURL) }
        let audioProbe = ffmpeg.flatMap { KtvMvService.probeWithFFmpeg(ffmpegPath: $0, fileURL: audioURL) }

        let audioDuration = try await resolveAudioDuration(url: audioURL, probe: audioProbe)
        guard audioDuration.isFinite, audioDuration > 0.05 else {
            throw AppFailure(message: "原音频不含有效音轨或时长为 0。")
        }
        let videoDuration = try await resolveVideoDuration(url: videoURL, probe: videoProbe)
        guard videoDuration.isFinite, videoDuration > 0.05 else {
            throw AppFailure(message: "所选外部视频不含可播放的视频画面。")
        }

        try Task.checkCancellation()

        // Path A: FFmpeg (stream-copy fast path first, safe re-encode fallback)
        if let ffmpeg {
            let vStream = videoProbe?.videoStreams.first
            let aStream = audioProbe?.audioStreams.first
            let vCodec = vStream?.codec.lowercased() ?? ""
            let pixFmt = vStream?.pixFmt.lowercased() ?? ""
            let hasEvenDims = ((vStream?.width ?? 0) % 2 == 0) && ((vStream?.height ?? 0) % 2 == 0)
            let aCodec = aStream?.codec.lowercased() ?? ""
            let audioExt = audioURL.pathExtension.lowercased()
            let canCopyAudio = (aCodec == "aac" || aCodec == "mp3")
                && ["mp4", "m4v", "mov", "m4a", "aac", "mp3"].contains(audioExt)
            let audioCopyArgs: [String]? = canCopyAudio
                ? (audioExt == "aac" ? ["-c:a", "copy", "-bsf:a", "aac_adtstoasc"] : ["-c:a", "copy"])
                : nil
            let audioReencodeArgs: [String] = ["-c:a", "aac", "-b:a", "256k", "-ar", "48000", "-ac", "2"]
            let audioArgAttempts: [[String]] = audioCopyArgs.map { [$0, audioReencodeArgs] } ?? [audioReencodeArgs]

            let needsExtend = videoDuration < audioDuration - 0.05
            let canCopyVideo = shortStrategy == .loop
                && hasEvenDims
                && (vCodec == "h264" || vCodec == "hevc")
                && (pixFmt.isEmpty || pixFmt == "yuv420p" || pixFmt == "nv12" || pixFmt == "yuvj420p")

            if canCopyVideo {
                onProgress?("正在极速无损封装 MV（零重编码）…")
                for audioArgs in audioArgAttempts {
                    try Task.checkCancellation()
                    try? fm.removeItem(at: tmpOut)
                    var args: [String] = ["-v", "error", "-nostdin", "-y"]
                    if needsExtend {
                        args += ["-stream_loop", "-1"]
                    }
                    args += ["-fflags", "+genpts", "-i", videoURL.path, "-i", audioURL.path]
                    args += ["-map", "0:v:0", "-map", "1:a:0", "-sn", "-dn"]
                    args += ["-c:v", "copy"]
                    args += audioArgs
                    args += ["-t", String(format: "%.3f", audioDuration)]
                    args += ["-movflags", "+faststart", tmpOut.path]

                    if runFFmpeg(ffmpegPath: ffmpeg, args: args) == 0,
                       let verifiedDur = await verifyPlayableMuxedMP4(tmpOut, expectedDuration: audioDuration) {
                        try moveReplacing(tmpOut, to: outputURL)
                        return MuxResult(outputURL: outputURL, durationSec: verifiedDur, usedStreamCopy: true)
                    }
                }
                try? fm.removeItem(at: tmpOut)
            }

            try Task.checkCancellation()
            onProgress?(shortStrategy == .freezeLastFrame && needsExtend ? "正在按尾帧定格补齐并封装 MV…" : "正在转码并封装兼容 MV…")

            let encoders: [[String]] = [
                ["-c:v", "h264_videotoolbox", "-b:v", "6000k", "-pix_fmt", "yuv420p"],
                ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p"],
                ["-c:v", "mpeg4", "-q:v", "4", "-pix_fmt", "yuv420p"]
            ]

            for encArgs in encoders {
                for audioArgs in audioArgAttempts {
                    try Task.checkCancellation()
                    try? fm.removeItem(at: tmpOut)
                    var args: [String] = ["-v", "error", "-nostdin", "-y"]
                    if needsExtend && shortStrategy == .loop {
                        args += ["-stream_loop", "-1"]
                    }
                    args += ["-i", videoURL.path, "-i", audioURL.path]
                    args += ["-map", "0:v:0", "-map", "1:a:0", "-sn", "-dn"]
                    if needsExtend && shortStrategy == .freezeLastFrame {
                        let padSec = max(0.5, (audioDuration - videoDuration) + 1.0)
                        args += ["-vf", String(format: "tpad=stop_mode=clone:stop_duration=%.3f,scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p", padSec)]
                    } else {
                        args += ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p"]
                    }
                    args += encArgs
                    args += audioArgs
                    args += ["-t", String(format: "%.3f", audioDuration)]
                    args += ["-movflags", "+faststart", tmpOut.path]

                    if runFFmpeg(ffmpegPath: ffmpeg, args: args) == 0,
                       let verifiedDur = await verifyPlayableMuxedMP4(tmpOut, expectedDuration: audioDuration) {
                        try moveReplacing(tmpOut, to: outputURL)
                        return MuxResult(outputURL: outputURL, durationSec: verifiedDur, usedStreamCopy: false)
                    }
                }
            }
            try? fm.removeItem(at: tmpOut)
        }

        // Path B: Native AVFoundation composition fallback
        onProgress?("正在通过系统引擎封装 MV…")
        let dur = try await muxWithAVFoundation(
            videoURL: videoURL,
            audioURL: audioURL,
            outputURL: tmpOut,
            audioDuration: audioDuration,
            videoDuration: videoDuration,
            shortStrategy: shortStrategy
        )
        try moveReplacing(tmpOut, to: outputURL)
        return MuxResult(outputURL: outputURL, durationSec: dur, usedStreamCopy: false)
    }

    private static func moveReplacing(_ src: URL, to dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: src)
        } else {
            try fm.moveItem(at: src, to: dst)
        }
    }

    private static func runFFmpeg(ffmpegPath: String, args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    private static func resolveAudioDuration(url: URL, probe: KtvMvService.ProbeResult?) async throws -> Double {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        if let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
           let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0.05 {
            return dur.seconds
        }
        if let probe, !probe.audioStreams.isEmpty, probe.durationSec.isFinite, probe.durationSec > 0.05 {
            return probe.durationSec
        }
        throw AppFailure(message: "找不到当前曲目的有效音频轨。")
    }

    private static func resolveVideoDuration(url: URL, probe: KtvMvService.ProbeResult?) async throws -> Double {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        if let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
           let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0.05 {
            return dur.seconds
        }
        if let probe, !probe.videoStreams.isEmpty, probe.durationSec.isFinite, probe.durationSec > 0.05 {
            return probe.durationSec
        }
        throw AppFailure(message: "所选外部文件不含可播放的视频画面。")
    }

    private static func verifyPlayableMuxedMP4(_ url: URL, expectedDuration: Double) async -> Double? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let vTracks = try? await asset.loadTracks(withMediaType: .video), !vTracks.isEmpty,
              let aTracks = try? await asset.loadTracks(withMediaType: .audio), !aTracks.isEmpty,
              let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0.05 else {
            return nil
        }
        if abs(dur.seconds - expectedDuration) > max(0.8, expectedDuration * 0.15) {
            return nil
        }
        return dur.seconds
    }

    private static func muxWithAVFoundation(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL,
        audioDuration: Double,
        videoDuration: Double,
        shortStrategy: ExternalMvShortVideoStrategy
    ) async throws -> Double {
        let vAsset = AVURLAsset(url: videoURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let aAsset = AVURLAsset(url: audioURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let vSrc = try await vAsset.loadTracks(withMediaType: .video).first else {
            throw AppFailure(message: "所选外部视频不含可读取的视频轨。")
        }
        guard let aSrc = try await aAsset.loadTracks(withMediaType: .audio).first else {
            throw AppFailure(message: "当前曲目不含可读取的音频轨。")
        }

        let comp = AVMutableComposition()
        guard let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AppFailure(message: "无法创建 MV 合成轨道。")
        }
        compV.preferredTransform = try await vSrc.load(.preferredTransform)

        let targetTime = CMTime(seconds: audioDuration, preferredTimescale: 600)
        try compA.insertTimeRange(CMTimeRange(start: .zero, duration: targetTime), of: aSrc, at: .zero)

        let srcVRange = try await vSrc.load(.timeRange)
        let usableVDur = CMTimeMinimum(srcVRange.duration, CMTime(seconds: videoDuration, preferredTimescale: 600))
        guard usableVDur.seconds > 0.02 else {
            throw AppFailure(message: "所选外部视频时长无效。")
        }

        if usableVDur >= targetTime {
            try compV.insertTimeRange(CMTimeRange(start: srcVRange.start, duration: targetTime), of: vSrc, at: .zero)
        } else if shortStrategy == .loop {
            var cursor = CMTime.zero
            while cursor < targetTime {
                let rem = CMTimeSubtract(targetTime, cursor)
                let slice = CMTimeMinimum(usableVDur, rem)
                if slice.seconds < 0.005 { break }
                try compV.insertTimeRange(CMTimeRange(start: srcVRange.start, duration: slice), of: vSrc, at: cursor)
                cursor = CMTimeAdd(cursor, slice)
            }
        } else {
            // Freeze last frame by stretching the tail frame slice to cover the remaining audio duration
            try compV.insertTimeRange(CMTimeRange(start: srcVRange.start, duration: usableVDur), of: vSrc, at: .zero)
            let remaining = CMTimeSubtract(targetTime, usableVDur)
            if remaining.seconds > 0.01 {
                let tailSlice = CMTimeMinimum(CMTime(seconds: 0.05, preferredTimescale: 600), usableVDur)
                let tailStart = CMTimeSubtract(CMTimeAdd(srcVRange.start, usableVDur), tailSlice)
                try compV.insertTimeRange(CMTimeRange(start: tailStart, duration: tailSlice), of: vSrc, at: usableVDur)
                compV.scaleTimeRange(CMTimeRange(start: usableVDur, duration: tailSlice), toDuration: remaining)
            }
        }

        let presets: [String] = shortStrategy == .loop
            ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
            : [AVAssetExportPresetHighestQuality]
        var lastError: Error? = nil
        for preset in presets {
            try? FileManager.default.removeItem(at: outputURL)
            guard let exporter = AVAssetExportSession(asset: comp, presetName: preset) else { continue }
            exporter.outputURL = outputURL
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            exporter.timeRange = CMTimeRange(start: .zero, duration: targetTime)
            await exporter.export()
            if exporter.status == .completed,
               let verified = await verifyPlayableMuxedMP4(outputURL, expectedDuration: audioDuration) {
                return verified
            }
            lastError = exporter.error
        }
        throw lastError ?? AppFailure(message: "无法导出混搭 MV，请尝试换一个视频文件。")
    }

    static func extractKeyframeJPEG(from videoURL: URL) -> Data? {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        let target = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cgImg = (try? gen.copyCGImage(at: target, actualTime: nil))
            ?? (try? gen.copyCGImage(at: .zero, actualTime: nil)) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImg)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.84])
    }

    /// Replaces or attaches a muxed MV in-place inside KTake's managed `Songs/<id>/MV-Muxed.mp4` folder
    /// (never overwriting external `isLinkedReference` files), preserves stems/lyrics/takes, sets `mvProbeDone = true`,
    /// and backfills cover art from a keyframe when the song has no artwork yet.
    static func attachMuxedMVInPlace(muxedFile: URL, to songID: String, root: URL) throws -> (song: LibrarySong, videoURL: URL) {
        let fm = FileManager.default
        let coverData = extractKeyframeJPEG(from: muxedFile)
        LibraryImporter.catalogLock.lock()
        defer { LibraryImporter.catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs
        guard let idx = songs.firstIndex(where: { $0.id == songID }) else {
            throw AppFailure(message: "曲库中找不到对应歌曲。")
        }
        let folder = root.appendingPathComponent("Songs/\(songID)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let rel = "Songs/\(songID)/MV-Muxed.mp4"
        let dest = root.appendingPathComponent(rel)
        let tmp = folder.appendingPathComponent(".tmp-muxed-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: muxedFile, to: tmp)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dest)
        }
        let prevCompatRel = songs[idx].mvCompatVideo
        songs[idx].video = rel
        songs[idx].mvCompatVideo = nil
        songs[idx].mvProbeDone = true
        // Remove stale orphan compat video files inside this managed song folder
        var staleCompatCandidates: [URL] = [
            folder.appendingPathComponent("MV-Compat.mp4"),
            folder.appendingPathComponent("mv-compat.mp4")
        ]
        if let prevCompatRel, !prevCompatRel.isEmpty, prevCompatRel != songs[idx].accompaniment {
            let prevURL = root.appendingPathComponent(prevCompatRel).standardizedFileURL
            if prevURL.path.hasPrefix(folder.standardizedFileURL.path + "/") {
                staleCompatCandidates.append(prevURL)
            }
        }
        let destStdPath = dest.standardizedFileURL.path
        let accStdPath = root.appendingPathComponent(songs[idx].accompaniment).standardizedFileURL.path
        for stale in staleCompatCandidates {
            let p = stale.standardizedFileURL.path
            if p != destStdPath && p != accStdPath && fm.fileExists(atPath: p) {
                try? fm.removeItem(at: stale)
            }
        }
        if songs[idx].artwork == nil, let coverData {
            let artRel = "Songs/\(songID)/cover.jpg"
            if (try? coverData.write(to: root.appendingPathComponent(artRel), options: .atomic)) != nil {
                songs[idx].artwork = artRel
            }
        }
        try LibraryImporter.writeCatalog(songs, to: root)
        return (songs[idx], dest)
    }

    /// Saves a muxed MV as a brand-new standalone song without triggering `audioSha256` deduplication
    /// against the source song, preserving the original song untouched and copying its lyrics.
    static func saveMuxedMVAsNewSong(
        muxedFile: URL,
        sourceSong: LibrarySong,
        sourceLyricsURL: URL?,
        durationSec: Double,
        root: URL
    ) throws -> (song: LibrarySong, videoURL: URL) {
        let fm = FileManager.default
        let coverData = extractKeyframeJPEG(from: muxedFile)
        LibraryImporter.catalogLock.lock()
        defer { LibraryImporter.catalogLock.unlock() }
        let library = try SongLibrary(root: root)
        var songs = library.songs

        let newID = "mv-\(UUID().uuidString)"
        let folder = root.appendingPathComponent("Songs/\(newID)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let rel = "Songs/\(newID)/MV-Muxed.mp4"
        let dest = root.appendingPathComponent(rel)
        try fm.copyItem(at: muxedFile, to: dest)

        var lrcRel: String? = nil
        if let srcLrc = sourceLyricsURL, fm.isReadableFile(atPath: srcLrc.path) {
            let dstLrc = folder.appendingPathComponent("lyrics.lrc")
            if (try? fm.copyItem(at: srcLrc, to: dstLrc)) != nil {
                lrcRel = "Songs/\(newID)/lyrics.lrc"
            }
        }

        var artRel: String? = nil
        if let coverData {
            let dstArt = folder.appendingPathComponent("cover.jpg")
            if (try? coverData.write(to: dstArt, options: .atomic)) != nil {
                artRel = "Songs/\(newID)/cover.jpg"
            }
        }

        let baseTitle = sourceSong.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = baseTitle.hasSuffix("(MV)") ? "\(baseTitle) 新版" : "\(baseTitle) (MV)"
        let newSong = LibrarySong(
            id: newID,
            title: newTitle,
            artist: sourceSong.artist,
            accompaniment: rel,
            video: rel,
            lyrics: lrcRel,
            duration: durationSec,
            audioSha256: nil,
            album: sourceSong.album,
            artwork: artRel,
            sourceKind: "local_import",
            sourceGroupId: "src:local",
            sourceGroupName: "本地导入",
            mvCompatVideo: nil,
            mvAudioMeta: nil,
            mvProbeDone: true
        )
        songs.insert(newSong, at: 0)
        try LibraryImporter.writeCatalog(songs, to: root)
        return (newSong, dest)
    }
}

struct MuxExternalMvSheet: View {
    @ObservedObject var model: SessionModel
    let song: LibrarySong
    var onCompleted: (LibrarySong, ExternalMvTargetMode) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var pickedVideoURL: URL?
    @State private var saveAsNewSong = false
    @State private var shortStrategy: ExternalMvShortVideoStrategy = .loop
    @State private var isMuxing = false
    @State private var progressText = ""
    @State private var errorText: String?
    @State private var muxTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L(song.video != nil ? "替换 MV 画面" : "增加 MV 画面"), systemImage: "film.stack")
                    .font(.headline)
                Spacer()
                Button(L("取消")) {
                    muxTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Image(systemName: "music.note")
                    .foregroundStyle(StudioTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(L(song.video != nil ? "原 MV 主音轨" : "原曲音频"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(StudioTheme.inset, in: Capsule())
            }
            .padding(10)
            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 8))

            // 1. Video file picker
            VStack(alignment: .leading, spacing: 6) {
                Text(L("选择外部视频文件（将自动消音）")).font(.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    Image(systemName: "video")
                        .foregroundStyle(pickedVideoURL == nil ? Color.secondary : StudioTheme.accent)
                    Text(pickedVideoURL?.lastPathComponent ?? L("未选择视频文件（支持 mp4 / mov / m4v / mkv / webm / flv / avi / ts）"))
                        .font(.callout)
                        .foregroundStyle(pickedVideoURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(L("选择视频…")) { pickVideoFile() }
                        .disabled(isMuxing)
                }
                .padding(10)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 8))
            }

            // 2. Short video strategy
            VStack(alignment: .leading, spacing: 6) {
                Text(L("视频短于音频时")).font(.subheadline.weight(.semibold))
                Picker("", selection: $shortStrategy) {
                    ForEach(ExternalMvShortVideoStrategy.allCases) { s in
                        Text(L(s.title)).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isMuxing)
                Text(L("外部视频将被彻底消音并与当前曲目原声音混搭；视频长于音频时自动按音频时长精确截断。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 3. Target mode
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L("另存为独立新曲目（保留原曲）"), isOn: $saveAsNewSong)
                    .toggleStyle(.checkbox)
                    .disabled(isMuxing)
                Text(L(saveAsNewSong
                       ? "生成全新 MV 曲目并复制原歌词，原曲音频、伴奏与历史录音保持不变。"
                       : "原位更新当前曲目 MV 画面，完整保留已提取 AI 伴奏、歌词、收藏与历史录音。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.live)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isMuxing {
                    ProgressView().controlSize(.small)
                    Text(progressText.isEmpty ? L("正在混搭封装新 MV…") : progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(L("开始混搭生成 MV")) { startMux() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(pickedVideoURL == nil || isMuxing)
            }
        }
        .padding(18)
        .frame(width: 500)
        .onDisappear { muxTask?.cancel() }
    }

    private func pickVideoFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
            + ["mkv", "webm", "flv", "avi", "ts", "m2ts", "mpg", "mpeg", "wmv", "3gp", "ogv", "m4v"]
                .compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            pickedVideoURL = url
            errorText = nil
        }
    }

    private func startMux() {
        guard let videoURL = pickedVideoURL else { return }
        isMuxing = true
        errorText = nil
        progressText = L("正在分析视频与音轨…")
        let targetMode: ExternalMvTargetMode = saveAsNewSong ? .saveAsNewSong : .replaceInPlace
        let strategy = shortStrategy
        muxTask = Task {
            do {
                let updated = try await model.muxExternalVideoWithSong(
                    videoURL: videoURL,
                    song: song,
                    targetMode: targetMode,
                    shortStrategy: strategy
                ) { msg in
                    Task { @MainActor in progressText = msg }
                }
                await MainActor.run {
                    isMuxing = false
                    onCompleted(updated, targetMode)
                    dismiss()
                }
            } catch is CancellationError {
                await MainActor.run { isMuxing = false }
            } catch {
                await MainActor.run {
                    isMuxing = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}
