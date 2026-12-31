@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum ExternalTakeImportMode: String, CaseIterable, Identifiable, Sendable {
    case dryVocal
    case finishedMix

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dryVocal: return "纯人声干声"
        case .finishedMix: return "已混音成品"
        }
    }

    var subtitle: String {
        switch self {
        case .dryVocal:
            return "转为 48 kHz 单声道 WAV，与所选曲目伴奏同步混音，支持修音、评分、补录与分轨导出。"
        case .finishedMix:
            return "转为 48 kHz 立体声 WAV，保留原声场直接回听与分享，不叠加原伴奏，仍关联歌名、歌词与 MV。"
        }
    }
}

enum ExternalTakeImporter {
    static let targetSampleRate: Double = 48_000
    static let supportedExtensions: Set<String> = [
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "aif", "aiff", "caf", "wma", "m4b"
    ]

    struct TranscodeResult: Sendable {
        let duration: Double
        let channels: Int
        let sampleRate: Double
    }

    /// Streams any supported local audio file into a 48 kHz 24-bit PCM WAV (mono for dry vocal, stereo for finished mix).
    /// Primary path uses AVAudioFile + AVAudioConverter; falls back to bundled/system FFmpeg for ogg/opus/etc.
    static func transcodeToPCM48kWAV(
        sourceURL: URL,
        destinationURL: URL,
        channels: Int
    ) throws -> TranscodeResult {
        let targetChannels = max(1, min(2, channels))
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: sourceURL.path) else {
            throw AppFailure(message: "找不到所选音频文件或没有读取权限。")
        }
        let attrs = try? fm.attributesOfItem(atPath: sourceURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw AppFailure(message: "所选音频文件为空，无法导入。")
        }

        let dir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".import-\(UUID().uuidString).wav")
        defer { try? fm.removeItem(at: tempURL) }

        var avError: Error?
        do {
            let dur = try transcodeWithAVAudioFile(sourceURL: sourceURL, destinationURL: tempURL, channels: targetChannels)
            if fm.fileExists(atPath: destinationURL.path) {
                try? fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: tempURL, to: destinationURL)
            return TranscodeResult(duration: dur, channels: targetChannels, sampleRate: targetSampleRate)
        } catch {
            avError = error
            try? fm.removeItem(at: tempURL)
        }

        if let ffmpeg = KtvMvService.resolveFFmpegPath() {
            let dur = try transcodeWithFFmpeg(
                ffmpegPath: ffmpeg,
                sourceURL: sourceURL,
                destinationURL: tempURL,
                channels: targetChannels
            )
            if fm.fileExists(atPath: destinationURL.path) {
                try? fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: tempURL, to: destinationURL)
            return TranscodeResult(duration: dur, channels: targetChannels, sampleRate: targetSampleRate)
        }

        if let avError {
            throw AppFailure(message: "无法解码所选音频（\(sourceURL.pathExtension.uppercased())）：\(avError.localizedDescription)")
        }
        throw AppFailure(message: "不支持此音频格式或文件已损坏。")
    }

    private static func transcodeWithAVAudioFile(
        sourceURL: URL,
        destinationURL: URL,
        channels: Int
    ) throws -> Double {
        let input = try AVAudioFile(forReading: sourceURL)
        let srcFormat = input.processingFormat
        guard srcFormat.channelCount >= 1, srcFormat.sampleRate.isFinite, srcFormat.sampleRate > 0 else {
            throw AppFailure(message: "音频文件不含有效音轨。")
        }

        // Convert to intermediate 48 kHz Float32 matching source channel count (capped at 2) or stereo when upmixing,
        // then write 24-bit PCM WAV at exact target channel count (explicit (L+R)*0.5 downmix for mono).
        let intermediateChannels: AVAudioChannelCount = (channels == 1 && srcFormat.channelCount >= 2)
            ? 2
            : AVAudioChannelCount(channels)
        guard let convFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: intermediateChannels,
            interleaved: false
        ),
        let outFloatFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ),
        let converter = AVAudioConverter(from: srcFormat, to: convFormat) else {
            throw AppFailure(message: "无法初始化 48 kHz 音频转码器。")
        }

        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let outFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: wavSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        let block: AVAudioFrameCount = 8192
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: block),
              let convBuf = AVAudioPCMBuffer(pcmFormat: convFormat, frameCapacity: block),
              let monoBuf = AVAudioPCMBuffer(pcmFormat: outFloatFormat, frameCapacity: block) else {
            throw AppFailure(message: "无法分配音频转码缓冲区。")
        }

        var reachedEOF = false
        var totalFrames: Int64 = 0
        while true {
            try Task.checkCancellation()
            convBuf.frameLength = 0
            var convErr: NSError?
            let status = converter.convert(to: convBuf, error: &convErr) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: inBuf, frameCount: block)
                    if inBuf.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let convErr { throw convErr }
            let n = Int(convBuf.frameLength)
            if n > 0 {
                if channels == 1 && intermediateChannels >= 2,
                   let srcCh = convBuf.floatChannelData,
                   let dstCh = monoBuf.floatChannelData {
                    monoBuf.frameLength = convBuf.frameLength
                    let l = srcCh[0]
                    let r = srcCh[1]
                    let m = dstCh[0]
                    for i in 0..<n {
                        let v = (l[i] + r[i]) * 0.5
                        m[i] = v.isFinite ? max(-1, min(1, v)) : 0
                    }
                    try outFile.write(from: monoBuf)
                } else {
                    try outFile.write(from: convBuf)
                }
                totalFrames += Int64(n)
            }
            if status == .endOfStream || (reachedEOF && n == 0) { break }
        }

        guard totalFrames > 0 else {
            throw AppFailure(message: "音频文件没有可解码的音频帧。")
        }
        return Double(totalFrames) / targetSampleRate
    }

    private static func transcodeWithFFmpeg(
        ffmpegPath: String,
        sourceURL: URL,
        destinationURL: URL,
        channels: Int
    ) throws -> Double {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-v", "error",
            "-nostdin",
            "-y",
            "-i", sourceURL.path,
            "-vn",
            "-map", "0:a:0",
            "-ar", "\(Int(targetSampleRate))",
            "-ac", "\(channels)",
            "-c:a", "pcm_s24le",
            destinationURL.path
        ]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AppFailure(message: msg.isEmpty ? "音频文件损坏或不含有效音轨。" : "FFmpeg 转码失败：\(msg)")
        }
        let checkFile = try AVAudioFile(forReading: destinationURL)
        guard checkFile.length > 0 else {
            throw AppFailure(message: "转码后的音频时长为 0，文件可能损坏或无音轨。")
        }
        return Double(checkFile.length) / max(1.0, checkFile.processingFormat.sampleRate)
    }

    struct ImportDescriptor: Sendable {
        var sourceURL: URL
        var takesDirectory: URL
        var mode: ExternalTakeImportMode
        var songName: String
        var librarySongID: String?
        var accompanimentPath: String?
        var originalMixPath: String?
        var mediaPath: String?
        var lyricsPath: String?
        var note: String?
    }

    static func importTake(_ descriptor: ImportDescriptor) throws -> Take {
        let id = UUID()
        let filename = "\(id.uuidString).wav"
        let destURL = descriptor.takesDirectory.appendingPathComponent(filename)
        let channels = descriptor.mode == .finishedMix ? 2 : 1
        let transcoded = try transcodeToPCM48kWAV(
            sourceURL: descriptor.sourceURL,
            destinationURL: destURL,
            channels: channels
        )

        let trimmedNote = descriptor.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultNote = descriptor.sourceURL.deletingPathExtension().lastPathComponent
        let finalNote = trimmedNote.isEmpty ? (defaultNote.isEmpty ? nil : defaultNote) : trimmedNote

        let isFinished = descriptor.mode == .finishedMix
        let accPath = isFinished ? nil : descriptor.accompanimentPath
        let origPath = isFinished ? nil : descriptor.originalMixPath
        let hasBacking = !isFinished && (accPath != nil || descriptor.mediaPath != nil)
        let noFx = VocalSettings(enabled: false)

        let take = Take(
            id: id,
            createdAt: Date(),
            filename: filename,
            songName: descriptor.songName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "清唱"
                : descriptor.songName,
            mediaPath: descriptor.mediaPath,
            videoStartSeconds: 0,
            duration: transcoded.duration,
            sampleRate: transcoded.sampleRate,
            interrupted: false,
            issue: nil,
            accompanimentPath: accPath,
            lyricsPath: descriptor.lyricsPath,
            pitchSemitones: 0,
            librarySongID: descriptor.librarySongID,
            captureSongSeconds: 0,
            backingVolume: hasBacking ? 0.65 : nil,
            hasBacking: hasBacking,
            note: finalNote,
            preferred: nil,
            parentTakeID: nil,
            punchRange: nil,
            adoptedPunchID: nil,
            adoptedPunchIDs: nil,
            punchLyricSnippet: nil,
            punchOffsetMS: nil,
            punchGainDB: nil,
            recordedLyricDelay: nil,
            recordedReverb: 0,
            recordedEffects: noFx,
            reviewVocalVolume: 1.0,
            reviewBackingVolume: hasBacking ? 0.65 : nil,
            reviewOffsetMS: 0,
            reviewWithBacking: hasBacking,
            reviewEffects: noFx,
            originalMixPath: origPath,
            score: nil,
            grade: nil,
            lineScores: nil,
            importedExternal: true,
            isFinishedMix: isFinished
        )

        do {
            try take.save(in: descriptor.takesDirectory)
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            throw error
        }
        return take
    }

    /// Copies any backing/original/MV/lyrics files still referenced by existing takes (including externally imported takes)
    /// out of directories that are about to be deleted, into `Takes/.preserved/<songID>/`, and updates those takes' metadata.
    @discardableResult
    static func preserveTakeMedia(
        in takesDirectory: URL,
        dataRoot: URL,
        libRoot: URL?,
        forSongIDs ids: Set<String>
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        let allTakes = Take.loadAll(in: takesDirectory)
        guard !allTakes.isEmpty else { return false }
        let fm = FileManager.default
        let preservedRoot = takesDirectory.appendingPathComponent(".preserved", isDirectory: true)
        var prefixToSongID: [(prefix: String, songID: String)] = []
        let stdDataRoot = dataRoot.resolvingSymlinksInPath().standardizedFileURL
        let stdLibRoot = libRoot?.resolvingSymlinksInPath().standardizedFileURL
        for id in ids {
            let idHash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            let keyHash = SHA256.hash(data: Data("song:\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
            if let stdLibRoot {
                prefixToSongID.append((stdLibRoot.appendingPathComponent("Songs/\(id)", isDirectory: true).path + "/", id))
                prefixToSongID.append((stdLibRoot.appendingPathComponent("ExtractedAccompaniments/\(idHash)", isDirectory: true).path + "/", id))
                prefixToSongID.append((stdLibRoot.appendingPathComponent("ManualLyrics/\(keyHash)", isDirectory: true).path + "/", id))
            }
            prefixToSongID.append((stdDataRoot.appendingPathComponent("CustomLyrics/\(keyHash)", isDirectory: true).path + "/", id))
        }

        var copiedMap: [String: String] = [:]
        var anyMutated = false

        func preservePath(_ rawPath: String?, fallbackSongID: String?, copySiblingVocals: Bool = false) -> String? {
            guard let rawPath, !rawPath.isEmpty else { return rawPath }
            let resolvedURL = Take.recordedMediaURL(rawPath).resolvingSymlinksInPath().standardizedFileURL
            let stdPath = resolvedURL.path
            guard let match = prefixToSongID.first(where: { stdPath.hasPrefix($0.prefix) }) else {
                return rawPath
            }
            if let existing = copiedMap[stdPath] { return existing }
            guard fm.fileExists(atPath: stdPath) else { return rawPath }
            let ownerSongID = fallbackSongID ?? match.songID
            let safeOwner = ownerSongID.replacingOccurrences(of: "/", with: "_")
            let destDir = preservedRoot.appendingPathComponent(safeOwner, isDirectory: true)
            try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let pathDigest = SHA256.hash(data: Data(stdPath.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            let baseName = resolvedURL.lastPathComponent
            let destURL = destDir.appendingPathComponent("\(pathDigest)-\(baseName)")
            if !fm.fileExists(atPath: destURL.path) {
                try? fm.copyItem(at: resolvedURL, to: destURL)
            }
            if copySiblingVocals {
                let srcVoc = AccompanimentExtractor.referenceVocalURL(for: resolvedURL)
                if fm.fileExists(atPath: srcVoc.path) {
                    let dstVoc = destURL.deletingPathExtension().appendingPathExtension("vocals").appendingPathExtension(srcVoc.pathExtension)
                    if !fm.fileExists(atPath: dstVoc.path) {
                        try? fm.copyItem(at: srcVoc, to: dstVoc)
                    }
                }
            }
            if fm.fileExists(atPath: destURL.path) {
                copiedMap[stdPath] = destURL.path
                return destURL.path
            }
            return rawPath
        }

        for var take in allTakes {
            let newAcc = preservePath(take.accompanimentPath, fallbackSongID: take.librarySongID, copySiblingVocals: true)
            let newOrig = preservePath(take.originalMixPath, fallbackSongID: take.librarySongID)
            let newMedia = preservePath(take.mediaPath, fallbackSongID: take.librarySongID)
            let newLyrics = preservePath(take.lyricsPath, fallbackSongID: take.librarySongID)
            if newAcc != take.accompanimentPath || newOrig != take.originalMixPath || newMedia != take.mediaPath || newLyrics != take.lyricsPath {
                take.accompanimentPath = newAcc
                take.originalMixPath = newOrig
                take.mediaPath = newMedia
                take.lyricsPath = newLyrics
                try? take.save(in: takesDirectory)
                anyMutated = true
            }
        }
        return anyMutated
    }
}

struct ImportExternalTakeSheet: View {
    @ObservedObject var model: SessionModel
    let initialSongID: String?
    var onImported: (Take) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSongID: String = ""
    @State private var songFilter: String = ""
    @State private var selectedFileURL: URL?
    @State private var importMode: ExternalTakeImportMode = .dryVocal
    @State private var noteText: String = ""
    @State private var isImporting = false
    @State private var errorText: String?

    init(model: SessionModel, initialSongID: String?, onImported: @escaping (Take) -> Void) {
        self.model = model
        self.initialSongID = initialSongID
        self.onImported = onImported
        let preselect = initialSongID ?? model.selectedSongID ?? ""
        _selectedSongID = State(initialValue: preselect)
    }

    private var filteredSongs: [LibrarySong] {
        let q = songFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return model.songs }
        return model.songs.filter {
            $0.title.lowercased().contains(q)
                || $0.artist.lowercased().contains(q)
                || $0.displayName.lowercased().contains(q)
        }
    }

    private var selectedSong: LibrarySong? {
        guard !selectedSongID.isEmpty else { return nil }
        return model.songs.first { $0.id == selectedSongID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L("导入外部音频作为录音"), systemImage: "square.and.arrow.down.on.square")
                    .font(.headline)
                Spacer()
                Button(L("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isImporting)
            }

            // 1. Audio File Picker
            VStack(alignment: .leading, spacing: 6) {
                Text(L("选择本地音频文件")).font(.subheadline.weight(.semibold))
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .foregroundStyle(selectedFileURL == nil ? Color.secondary : StudioTheme.accent)
                    Text(selectedFileURL?.lastPathComponent ?? L("未选择音频文件（支持 mp3 / wav / m4a / flac / aac / ogg / opus / aiff / caf）"))
                        .font(.callout)
                        .foregroundStyle(selectedFileURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(L("选择文件…")) { pickAudioFile() }
                        .disabled(isImporting)
                }
                .padding(10)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 8))
            }

            // 2. Import Mode
            VStack(alignment: .leading, spacing: 6) {
                Text(L("导入模式")).font(.subheadline.weight(.semibold))
                Picker("", selection: $importMode) {
                    ForEach(ExternalTakeImportMode.allCases) { mode in
                        Text(L(mode.title)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isImporting)
                Text(L(importMode.subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 3. Associated Song
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(L("关联曲目")).font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(selectedSong?.displayName ?? L("无关联曲目（清唱）"))
                        .font(.caption)
                        .foregroundStyle(StudioTheme.accent)
                        .lineLimit(1)
                }
                TextField(L("搜索曲库歌曲…"), text: $songFilter)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isImporting)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        Button {
                            selectedSongID = ""
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: selectedSongID.isEmpty ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedSongID.isEmpty ? StudioTheme.accent : .secondary)
                                Text(L("无关联曲目（清唱）"))
                                    .font(.callout)
                                Spacer()
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(selectedSongID.isEmpty ? StudioTheme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)

                        ForEach(filteredSongs) { song in
                            let isChosen = selectedSongID == song.id
                            Button {
                                selectedSongID = song.id
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isChosen ? StudioTheme.accent : .secondary)
                                    Text(song.title).font(.callout).lineLimit(1)
                                    if !song.artist.isEmpty && song.artist != "未知歌手" {
                                        Text("· \(song.artist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(isChosen ? StudioTheme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(4)
                }
                .frame(height: 150)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 8))
                .disabled(isImporting)
            }

            // 4. Optional Note
            VStack(alignment: .leading, spacing: 6) {
                Text(L("备注（可选）")).font(.subheadline.weight(.semibold))
                TextField(
                    selectedFileURL?.deletingPathExtension().lastPathComponent ?? L("留空默认使用原文件名"),
                    text: $noteText
                )
                .textFieldStyle(.roundedBorder)
                .disabled(isImporting)
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.live)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isImporting {
                    ProgressView().controlSize(.small)
                    Text(L("正在转码并导入到我的录音…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("导入录音")) { startImport() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedFileURL == nil || isImporting)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private func pickAudioFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
            + ["ogg", "opus", "flac", "aif", "aiff", "caf", "m4a", "mp3", "wav", "aac", "wma"]
                .compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            selectedFileURL = url
            errorText = nil
        }
    }

    private func startImport() {
        guard let fileURL = selectedFileURL else { return }
        isImporting = true
        errorText = nil
        let song = selectedSong
        let mode = importMode
        let note = noteText
        Task {
            do {
                let take = try await model.importExternalTake(
                    from: fileURL,
                    associatedSong: song,
                    mode: mode,
                    note: note
                )
                await MainActor.run {
                    isImporting = false
                    onImported(take)
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isImporting = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}
