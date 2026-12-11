import SwiftUI

struct LibrarySidebar: View {
    @ObservedObject var model: SessionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let accent: Color
    let reviewTake: (Take) -> Void
    let shareTake: (Take) -> Void
    let openMusicDL: (String?) -> Void
    @State private var section: Section = .songs
    @State private var songQuery = ""
    @State private var takeQuery = ""
    @State private var songOrder: SongOrder = .recent
    @State private var songScrollID: String?
    @State private var visibleSongs: [LibrarySong] = []
    @State private var visibleTakes: [Take] = []
    @State private var pendingRemoval: Removal?
    @State private var editingNote: Take?
    @State private var garageBandExport: GarageBandExportRequest?
    @State private var selectionMode = false
    @State private var selectedTakeIDs: Set<UUID> = []

    private enum Section: Hashable { case songs, takes }
    private enum SongOrder: String, CaseIterable { case recent = "最近加入", title = "歌名", artist = "歌手" }
    private enum Removal: Identifiable {
        case song(LibrarySong, moveFiles: Bool)
        case take(Take)
        case takes([Take])
        var id: String {
            switch self {
            case .song(let song, _): return song.id
            case .take(let take): return take.id.uuidString
            case .takes(let list): return "batch-\(list.count)-\(list.first?.id.uuidString ?? "none")"
            }
        }
    }

    private var libraryLocked: Bool { model.busy || model.loadingMedia }
    private var query: Binding<String> { section == .songs ? $songQuery : $takeQuery }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if section == .songs { songList } else { takeList }
            Divider()
            tools
        }
        .background(StudioTheme.library)
        .onReceive(model.$songs) { updateSongs($0) }
        .onReceive(model.didImportAccompaniment) { id in
            section = .songs
            if let song = model.songs.first(where: { $0.id == id }), !matches([song.title, song.artist], tokens: searchTokens(songQuery)) {
                songQuery = ""
            }
            songScrollID = id
        }
        .onReceive(model.$takes) { updateTakes($0) }
        .onChange(of: songQuery) { _, _ in updateSongs(model.songs) }
        .onChange(of: songOrder) { _, _ in updateSongs(model.songs) }
        .onChange(of: takeQuery) { _, _ in updateTakes(model.takes) }
        .onChange(of: section) { _, newSection in
            if newSection != .takes {
                selectionMode = false
                selectedTakeIDs.removeAll()
            }
        }
        .onChange(of: model.separatingSongID) { _, id in
            if let id {
                section = .songs
                songScrollID = id
            }
        }
        .alert(item: $pendingRemoval, content: removalAlert)
        .sheet(item: $editingNote) { take in
            TakeNoteSheet(take: take) { model.saveTakeNote(take.id, $0) }
        }
        .sheet(item: $garageBandExport) { request in
            GarageBandExportSheet(request: request)
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Picker("资料库", selection: $section) {
                Text("曲库").tag(Section.songs)
                Text("我的录音").tag(Section.takes)
            }.pickerStyle(.segmented).labelsHidden()

            if section == .songs {
                Button {
                    let q = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    openMusicDL(q.isEmpty ? nil : q)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .bold))
                        Text("全网搜歌（music-dl）")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .bold))
                            .opacity(0.75)
                    }
                    .foregroundStyle(StudioTheme.canvas)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(
                        LinearGradient(colors: [StudioTheme.accent, StudioTheme.lavender], startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                }
                .buttonStyle(.plain)
                .disabled(libraryLocked)
                .help("在内置 music-dl 中全网搜索歌曲并一键加入曲库")
            }

            HStack(spacing: 8) {
                Image(systemName: section == .songs ? "line.3.horizontal.decrease" : "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(section == .songs ? "筛选已存曲库（歌名或歌手）" : "筛选我的录音", text: query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(section == .songs ? "筛选已存曲库" : "筛选录音")
                    .onSubmit {
                        if section == .songs {
                            let q = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !q.isEmpty && visibleSongs.isEmpty {
                                openMusicDL(q)
                            }
                        }
                    }
                if !query.wrappedValue.isEmpty {
                    Button { query.wrappedValue = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel("清除筛选")
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 9).frame(height: 32)
            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7).strokeBorder(StudioTheme.separator).allowsHitTesting(false)
            }

            if section == .songs {
                let trimmed = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    Button {
                        openMusicDL(trimmed)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                            Text("去 music-dl 搜全网「\(trimmed)」")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7).strokeBorder(accent.opacity(0.32)).allowsHitTesting(false)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked)
                }
            }

            HStack {
                let count = section == .songs ? visibleSongs.count : visibleTakes.count
                let total = section == .songs ? model.songs.count : model.takes.count
                Text("\(count == total ? "\(total)" : "\(count) / \(total)") \(section == .songs ? "首" : "条录音")")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if section == .songs {
                    Menu {
                        Picker("排序", selection: $songOrder) {
                            ForEach(SongOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Label(songOrder.rawValue, systemImage: "arrow.up.arrow.down")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .fixedSize().help("曲库排序")
                } else {
                    Button {
                        if selectionMode {
                            selectionMode = false
                            selectedTakeIDs.removeAll()
                        } else {
                            selectionMode = true
                        }
                    } label: {
                        Label(selectionMode ? "完成" : "批量管理",
                              systemImage: selectionMode ? "checkmark.circle.fill" : "checklist")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selectionMode ? accent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy || (!selectionMode && visibleTakes.isEmpty))
                    .help(selectionMode ? "退出批量管理" : "批量选择并删除多条录音")
                }
            }.font(.system(size: 11))

            if section == .takes && selectionMode {
                let visibleIDs = Set(visibleTakes.map(\.id))
                let selectedVisible = selectedTakeIDs.intersection(visibleIDs)
                let allSelected = !visibleIDs.isEmpty && selectedVisible.count == visibleIDs.count
                HStack(spacing: 8) {
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected {
                            selectedTakeIDs.subtract(visibleIDs)
                        } else {
                            selectedTakeIDs.formUnion(visibleIDs)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                    .disabled(visibleIDs.isEmpty)

                    Text("已选 \(selectedVisible.count) 条")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        let chosen = visibleTakes.filter { selectedVisible.contains($0.id) }
                        if !chosen.isEmpty { pendingRemoval = .takes(chosen) }
                    } label: {
                        Label("删除 (\(selectedVisible.count))", systemImage: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selectedVisible.isEmpty ? Color.secondary : Color.white)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(
                                (selectedVisible.isEmpty ? Color.white.opacity(0.08) : StudioTheme.live),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy || selectedVisible.isEmpty)
                    .help("将所选录音批量移到废纸篓")
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(accent.opacity(0.30)).allowsHitTesting(false)
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var songList: some View {
        Group {
            if visibleSongs.isEmpty {
                let trimmed = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                emptyList(trimmed.isEmpty ? "曲库暂无歌曲" : "已存曲库中没有「\(trimmed)」",
                          detail: trimmed.isEmpty ? "点击上方「全网搜歌」在线找歌，或点击右上角「导入本地」添加音频。" : "点击上方「去 music-dl 搜全网」在线查找并一键入库。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visibleSongs) { song in songRow(song) }
                    }.scrollTargetLayout().padding(.horizontal, 7).padding(.vertical, 7)
                }
                .scrollPosition(id: $songScrollID, anchor: .center)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var takeList: some View {
        Group {
            if visibleTakes.isEmpty {
                emptyList(takeQuery.isEmpty ? "还没有录音" : "没有找到录音",
                          detail: takeQuery.isEmpty ? "完成录制后会显示在这里。" : "试试录音所用的歌名。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(takeGroups, id: \.key) { group in
                            let groupIDs = Set(group.takes.map(\.id))
                            let allGroupSelected = !groupIDs.isEmpty && groupIDs.isSubset(of: selectedTakeIDs)
                            HStack(spacing: 6) {
                                Text(group.takes[0].songName).lineLimit(1)
                                Spacer(minLength: 4)
                                if selectionMode {
                                    Button(allGroupSelected ? "取消本曲" : "全选本曲") {
                                        if allGroupSelected {
                                            selectedTakeIDs.subtract(groupIDs)
                                        } else {
                                            selectedTakeIDs.formUnion(groupIDs)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(accent)
                                } else {
                                    Text("\(group.takes.count) 版").monospacedDigit()
                                }
                            }.font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 8).padding(.top, 9).padding(.bottom, 3)
                            ForEach(group.takes) { take in takeRow(take) }
                        }
                    }.padding(.horizontal, 7).padding(.vertical, 7)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var takeGroups: [(key: String, takes: [Take])] {
        var seen = Set<String>()
        let groups = Dictionary(grouping: visibleTakes, by: \.songGroupKey)
        return visibleTakes.compactMap { take in
            guard seen.insert(take.songGroupKey).inserted, let group = groups[take.songGroupKey] else { return nil }
            return (take.songGroupKey, group.filter { $0.preferred == true } + group.filter { $0.preferred != true })
        }
    }

    private func songRow(_ song: LibrarySong) -> some View {
        let selected = model.selectedSongID == song.id
        let version = model.libraryAudioVersion(for: song.id)
        let isExtracting = model.separatingSongID == song.id
        let hasExtracted = !(model.extractedAccompaniments[song.id]?.isEmpty ?? true)
        let progress = isExtracting ? model.accompanimentProgress : nil
        let fillRatio: Double = {
            guard isExtracting else { return 0 }
            if progress?.phase == .saving { return 0.98 }
            if let f = progress?.fraction { return min(1.0, max(0.06, f)) }
            return 0.10
        }()
        let percentBadge: String = {
            if progress?.phase == .saving { return "98%" }
            if let f = progress?.fraction { return "\(Int((f * 100).rounded()))%" }
            return "加载中"
        }()
        let extractionSubtitle: String = {
            let modelTag = model.separatingLabel ?? model.separatingModel?.rawValue ?? "伴奏"
            switch progress?.phase {
            case .downloadingModel: return "\(modelTag) · 下载模型…"
            case .preparingModel, .loadingModel, .none: return "\(modelTag) · 加载模型…"
            case .separating:
                if let sec = progress?.remainingSeconds, sec.isFinite, sec > 0 {
                    return "\(modelTag) · 剩 \(timeLabel(ceil(sec)))"
                }
                return "\(modelTag) · 分离人声中…"
            case .saving: return "正在保存伴奏…"
            }
        }()
        let normalSubtitle = song.duration.map { "\(song.artist) · \(timeLabel($0.rounded()))" } ?? song.artist
        let extractedColor = Color(red: 0.34, green: 0.87, blue: 0.62)

        return HStack(spacing: 2) {
            Button {
                if !selected { model.selectSong(song.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExtracting ? "sparkles" : selected ? "waveform" : song.musicDL != nil ? "music.note.list" : "music.note")
                        .font(.system(size: 12))
                        .foregroundStyle(isExtracting ? StudioTheme.amber : selected ? accent : .secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.system(size: 13, weight: (selected || isExtracting) ? .semibold : .medium)).lineLimit(1)
                        Text(isExtracting ? extractionSubtitle : normalSubtitle)
                            .font(.system(size: 10.5, weight: isExtracting ? .medium : .regular))
                            .foregroundStyle(isExtracting ? StudioTheme.amber : .secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isExtracting {
                        Text(percentBadge)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(StudioTheme.amber)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(StudioTheme.canvas.opacity(0.65), in: Capsule())
                            .accessibilityLabel("伴奏提取进度 \(percentBadge)")
                    } else {
                        Text(hasExtracted ? "已提取伴奏" : "未提取伴奏")
                            .font(.system(size: 9.5, weight: hasExtracted ? .semibold : .medium))
                            .foregroundStyle(hasExtracted ? extractedColor : Color.white.opacity(0.48))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(
                                (hasExtracted ? extractedColor.opacity(0.15) : Color.white.opacity(0.07)),
                                in: Capsule()
                            )
                            .help(hasExtracted ? "已提取伴奏，可在舞台下方「原唱/伴唱」或「选择伴奏音轨」切换" : "尚未提取伴奏，点击「选择伴奏音轨」或右侧菜单提取")
                    }
                }
                .padding(.leading, 9).frame(height: 54).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(libraryLocked)
                .accessibilityLabel(song.displayName)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(song.displayName)
            if isExtracting {
                Button {
                    model.cancelAccompanimentExtraction()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(StudioTheme.amber.opacity(0.85))
                        .frame(width: 24, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消提取伴奏")
                .help("取消提取伴奏")
            } else {
                Menu {
                    let versions = model.extractedAccompaniments[song.id] ?? [:]
                    if !versions.isEmpty {
                        ForEach(model.availableAudioVersions(for: song.id), id: \.self) { option in
                            Button("使用 \(option.label)", systemImage: version == option ? "checkmark" : "waveform") {
                                model.setLibraryAudioVersion(for: song, version: option)
                            }.disabled(libraryLocked)
                        }
                    }
                    ForEach(LibraryAudioVersion.extracted.filter {
                        versions[$0] == nil && $0.extractionModel?.isSupported == true
                    }, id: \.self) { option in
                        Button("提取 \(option.label)", systemImage: "waveform.badge.minus") {
                            model.extractAccompaniment(for: song, version: option)
                        }.disabled(libraryLocked || model.separatingSongID != nil)
                    }
                    ForEach(LibraryAudioVersion.extracted.filter {
                        versions[$0] == nil && $0.mvsepModel != nil
                    }, id: \.self) { option in
                        Button("提取 \(option.label)", systemImage: "icloud.and.arrow.up") {
                            model.extractAccompaniment(for: song, version: option)
                        }.disabled(libraryLocked || model.separatingSongID != nil)
                    }
                    Divider()
                    Button("在 Finder 中显示", systemImage: "folder") { model.revealLibrarySong(song) }
                    Divider()
                    Button("移出曲库…", systemImage: "trash", role: .destructive) {
                        pendingRemoval = .song(song, moveFiles: model.canTrashLibrarySong(song))
                    }.disabled(libraryLocked || model.separatingSongID == song.id)
                } label: { rowMenuIcon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("曲目操作：\(song.title)").help("曲目操作")
            }
        }
        .background {
            if isExtracting {
                GeometryReader { geo in
                    let w = max(6, geo.size.width * fillRatio)
                    ZStack(alignment: .leading) {
                        StudioTheme.amber.opacity(0.09)
                        LinearGradient(
                            colors: [StudioTheme.amber.opacity(0.30), accent.opacity(0.36)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: w)
                        Rectangle()
                            .fill(StudioTheme.amber.opacity(0.85))
                            .frame(width: 2)
                            .offset(x: max(0, w - 2))
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            LinearGradient(colors: [StudioTheme.amber, accent], startPoint: .leading, endPoint: .trailing)
                                .frame(width: w, height: 2.5)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: fillRatio)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? accent.opacity(0.105) : .clear)
            }
        }
        .overlay {
            if isExtracting {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(StudioTheme.amber.opacity(0.62), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) {
            Capsule().fill(StudioTheme.action).frame(width: 3, height: 22)
                .opacity((selected && !isExtracting) ? 1 : 0).allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : StudioTheme.quick, value: selected)
    }

    private func toggleTakeSelection(_ id: UUID) {
        if selectedTakeIDs.contains(id) {
            selectedTakeIDs.remove(id)
        } else {
            selectedTakeIDs.insert(id)
        }
    }

    private func takeRow(_ take: Take) -> some View {
        let playing = model.playingTakeID == take.id
        let isSelected = selectionMode && selectedTakeIDs.contains(take.id)
        let effects = take.quickPlaybackEffects(fallback: model.vocalSettings)
        let playHelp: String
        if take.recordedEffects != nil {
            playHelp = effects.enabled ? "按录制时的人声效果回听" : "回听干声"
        } else if let reverb = take.recordedReverb {
            playHelp = reverb > 0 ? "按录制时的混响回听（\(Int(effects.reverb.rounded()))%）" : "回听干声"
        } else {
            playHelp = "旧录音未保存混响，使用当前设置（\(Int(effects.reverb.rounded()))%）"
        }
        return HStack(spacing: 8) {
            if selectionMode {
                Button { toggleTakeSelection(take.id) } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isSelected ? accent : Color.secondary.opacity(0.75))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelected ? "取消选择 \(take.songName)" : "选择 \(take.songName)")
            } else {
                Button { model.toggleTake(take) } label: {
                    Image(systemName: playing ? "stop.fill" : "play.fill")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 26, height: 26)
                        .background(StudioTheme.inset, in: Circle())
                        .foregroundStyle(playing ? accent : .primary)
                }.buttonStyle(.plain).disabled(model.busy || take.duration <= 0)
                    .accessibilityLabel(playing ? "停止回听" : "回听 \(take.songName)")
                    .help(playing ? "停止回听" : playHelp)
            }
            Button {
                if selectionMode { toggleTakeSelection(take.id) }
                else { reviewTake(take) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        if take.preferred == true { Image(systemName: "star.fill").foregroundStyle(accent).accessibilityLabel("首选") }
                        Text(take.createdAt, format: .dateTime.month().day().hour().minute())
                        if take.parentTakeID != nil { Text("补录").foregroundStyle(accent) }
                    }.font(.system(size: 12, weight: .medium)).lineLimit(1)
                    HStack(spacing: 5) {
                        Text(take.pitchSemitones.map { $0 == 0 ? "原调" : String(format: "%+d 半音", $0) } ?? "调性未记录")
                        if take.interrupted { Text("提前结束").foregroundStyle(StudioTheme.amber) }
                        if let note = take.note { Text(note).lineLimit(1) }
                    }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!selectionMode && (model.busy || model.loadingMedia || take.duration <= 0))
                .accessibilityLabel("\(take.songName) · \(take.createdAt.formatted(.dateTime.month().day().hour().minute()))\(take.parentTakeID != nil ? " · 补录" : "")\(take.preferred == true ? " · 首选" : "")")
                .help(selectionMode ? "点击勾选或取消勾选" : "打开回听与混音")
            Spacer(minLength: 2)
            if let score = take.score, let grade = take.grade {
                TakeRowScoreBadge(score: score, grade: grade)
            }
            durationLabel(take.duration)
            if !selectionMode {
                Menu {
                    Button("回听与混音…", systemImage: "slider.horizontal.3") { reviewTake(take) }
                        .disabled(model.busy || model.loadingMedia || take.duration <= 0)
                    Button("导出短视频/分享…", systemImage: "film.stack") { shareTake(take) }
                        .disabled(model.busy || model.loadingMedia || take.duration <= 0)
                    Button("导出原始 WAV…", systemImage: "square.and.arrow.up") { model.exportTake(take) }
                        .disabled(model.busy)
                    Button("导出到 GarageBand…", systemImage: "music.note.list") {
                        garageBandExport = model.garageBandExportRequest(for: take)
                    }.disabled(libraryLocked || take.duration <= 0)
                    Button(take.preferred == true ? "取消首选" : "标为首选", systemImage: "star") { model.togglePreferredTake(take.id) }
                        .disabled(model.busy)
                    Button("编辑备注…", systemImage: "square.and.pencil") { editingNote = take }
                        .disabled(model.busy)
                    Divider()
                    Button("批量管理…", systemImage: "checklist") {
                        selectionMode = true
                        selectedTakeIDs = [take.id]
                    }.disabled(model.busy)
                    Button("删除录音…", systemImage: "trash", role: .destructive) { pendingRemoval = .take(take) }
                        .disabled(model.busy)
                } label: { rowMenuIcon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("录音操作：\(take.songName)").help("录音操作")
            }
        }.padding(.leading, 8).padding(.trailing, selectionMode ? 8 : 0).frame(height: 52)
            .background(isSelected ? accent.opacity(0.14) : (playing ? accent.opacity(0.10) : .clear),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(accent.opacity(0.55), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : StudioTheme.quick, value: playing)
            .animation(reduceMotion ? nil : StudioTheme.quick, value: isSelected)
    }

    private var rowMenuIcon: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            .frame(width: 24, height: 26)
    }

    private func durationLabel(_ seconds: Double) -> some View {
        Text(timeLabel(seconds.rounded())).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
    }

    private func emptyList(_ title: String, detail: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.system(size: 13, weight: .medium))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(16)
    }

    private var tools: some View {
        HStack(spacing: 7) {
            if section == .songs {
                Text("内置 3 套离线伴奏模型")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if !model.hiddenSongIDs.isEmpty {
                    Menu {
                        Button("恢复隐藏曲目（\(model.hiddenSongIDs.count)）") { model.restoreHiddenSongs() }
                    } label: { rowMenuIcon }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(libraryLocked).accessibilityLabel("管理隐藏曲目")
                }
                refresh("刷新曲库", disabled: libraryLocked) { model.refreshLibrary() }
            } else {
                Button { model.revealTakes() } label: { Label("打开录音文件夹", systemImage: "folder") }
                Spacer()
                refresh("刷新录音", disabled: model.busy) { model.refreshTakes() }
            }
        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.horizontal, 15).frame(height: 43)
    }

    private func refresh(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "arrow.clockwise").frame(width: 24, height: 26) }
            .disabled(disabled).accessibilityLabel(title).help(title)
    }

    private func removalAlert(_ removal: Removal) -> Alert {
        switch removal {
        case .song(let song, let moveFiles):
            return Alert(title: Text("移出曲库？"),
                         message: Text(moveFiles ? "「\(song.displayName)」的曲库副本将移到废纸篓。" :
                                        "「\(song.displayName)」将从曲库中隐藏。你可以稍后恢复。"),
                         primaryButton: .destructive(Text(moveFiles ? "移到废纸篓" : "隐藏曲目")) {
                             model.removeLibrarySong(song.id, moveFiles: moveFiles)
                         }, secondaryButton: .cancel(Text("取消")))
        case .take(let take):
            let date = take.createdAt.formatted(.dateTime.month().day().hour().minute())
            return Alert(title: Text("删除录音？"),
                         message: Text("「\(take.songName)」 · \(date) · \(timeLabel(take.duration))\n这条录音将移到废纸篓。"),
                         primaryButton: .destructive(Text("移到废纸篓")) { model.removeTake(take.id) },
                         secondaryButton: .cancel(Text("取消")))
        case .takes(let list):
            let ids = Set(list.map(\.id))
            return Alert(title: Text("批量删除 \(list.count) 条录音？"),
                         message: Text("所选的 \(list.count) 条录音将全部移到废纸篓，可在废纸篓中恢复。"),
                         primaryButton: .destructive(Text("移到废纸篓 (\(list.count))")) {
                             model.removeTakes(ids)
                             selectedTakeIDs.subtract(ids)
                             if model.takes.isEmpty { selectionMode = false }
                         },
                         secondaryButton: .cancel(Text("取消")))
        }
    }

    private func updateSongs(_ songs: [LibrarySong]) {
        let tokens = searchTokens(songQuery)
        let filtered = tokens.isEmpty ? songs : songs.filter { matches([$0.title, $0.artist], tokens: tokens) }
        switch songOrder {
        case .recent: visibleSongs = Array(filtered.reversed())
        case .title: visibleSongs = filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .artist: visibleSongs = filtered.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
        }
    }

    private func updateTakes(_ takes: [Take]) {
        let tokens = searchTokens(takeQuery)
        visibleTakes = tokens.isEmpty ? takes : takes.filter { matches([$0.songName, $0.note ?? ""], tokens: tokens) }
        let existing = Set(takes.map(\.id))
        selectedTakeIDs.formIntersection(existing)
        if takes.isEmpty { selectionMode = false }
    }

    private func searchTokens(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map { searchKey(String($0)) }.filter { !$0.isEmpty }
    }

    private func matches(_ fields: [String], tokens: [String]) -> Bool {
        let keys = fields.map(searchKey)
        return tokens.allSatisfy { token in keys.contains(where: { $0.contains(token) }) }
    }

    private func searchKey(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}

private struct TakeNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var note: String
    let take: Take
    let save: (String) -> Void

    init(take: Take, save: @escaping (String) -> Void) {
        self.take = take
        self.save = save
        _note = State(initialValue: take.note ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("录音备注").font(.title2.bold())
            Text(take.songName).font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $note).frame(height: 110).accessibilityLabel("录音备注")
                .scrollContentBackground(.hidden)
                .padding(4).background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save(note); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 400).studioSheet()
    }
}
