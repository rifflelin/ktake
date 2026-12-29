import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

struct LibrarySidebar: View {
    @ObservedObject var model: SessionModel
    @ObservedObject private var i18n = AppLocalization.shared
    @ObservedObject private var themeStore = AppThemeStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let accent: Color
    let reviewTake: (Take) -> Void
    let shareTake: (Take) -> Void
    let openMediaSources: (String?) -> Void
    let openAddSongHub: () -> Void
    var onCollapse: (() -> Void)? = nil
    @State private var sourceStripDragGuard = HorizontalStripDragGuard()
    @State private var filterStripDragGuard = HorizontalStripDragGuard()
    @State private var section: Section = .songs
    @State private var songQuery = ""
    @State private var takeQuery = ""
    @State private var songOrder: SongOrder = .recent
    @State private var songFilter: SongFilter = .all
    @State private var selectedSourceBucketID: String = "all"
    @State private var collapsedSectionKeys: Set<String> = []
    @State private var songOrderInitialized = false
    @State private var draggingSongID: String?
    @State private var dragEndMonitor: Any?
    @State private var songScrollID: String?
    @State private var visibleSongs: [LibrarySong] = []
    @State private var visibleTakes: [Take] = []
    @State private var cachedGroupedSongs: [(key: String, title: String, icon: String, songs: [LibrarySong])] = []
    @State private var cachedTakeGroups: [(key: String, takes: [Take])] = []
    @State private var songBucketsByID: [String: LibrarySourceBucket] = [:]
    @State private var sourceBuckets: [(bucket: LibrarySourceBucket, count: Int)] = []
    @State private var artworkCacheEpoch: UInt64 = 0
    @State private var pendingRemoval: Removal?
    @State private var editingNote: Take?
    @State private var editingSong: LibrarySong?
    @State private var scrapingSong: LibrarySong?
    @State private var muxingMvSong: LibrarySong?
    @State private var garageBandExport: GarageBandExportRequest?
    @State private var showImportTakeSheet = false
    @State private var importTakeInitialSongID: String? = nil
    @State private var selectionMode = false
    @State private var selectedTakeIDs: Set<UUID> = []
    @State private var songSelectionMode = false
    @State private var selectedSongIDs: Set<String> = []
    @State private var showQueuePopover = false

    private enum Section: Hashable { case songs, takes }
    private enum SongOrder: String, CaseIterable {
        case recent = "最近加入"
        case bySource = "按来源分组"
        case byArtist = "按歌手分组"
        case title = "歌名 A–Z"
        case custom = "自定义排序"
    }
    private enum SongFilter: String, CaseIterable {
        case all = "全部"
        case favorites = "⭐ 收藏"
        case hasLyrics = "有歌词"
        case missingLyrics = "缺歌词"
        case hasMV = "带MV"
        case hasInst = "有伴奏"
        case cloudOnly = "☁️ 云端未缓存"
    }
    private static let songOrderDefaultsKey = "ktake.library.songOrder"
    private enum Removal: Identifiable {
        case song(LibrarySong, moveFiles: Bool)
        case songs([LibrarySong])
        case take(Take)
        case takes([Take])
        var id: String {
            switch self {
            case .song(let song, _): return song.id
            case .songs(let list): return "batch-songs-\(list.count)-\(list.first?.id ?? "none")"
            case .take(let take): return take.id.uuidString
            case .takes(let list): return "batch-\(list.count)-\(list.first?.id.uuidString ?? "none")"
            }
        }
    }

    private var libraryLocked: Bool { model.busy || model.loadingMedia || model.isLiveCapturingStage }
    private var query: Binding<String> { section == .songs ? $songQuery : $takeQuery }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if section == .songs { songList } else { takeList }
            if section == .takes {
                Divider()
                tools
            }
        }
        .background(StudioTheme.library)
        .onReceive(model.$songs) { songs in
            if !songOrderInitialized {
                songOrderInitialized = true
                if let raw = QAEnvironment.defaults.string(forKey: Self.songOrderDefaultsKey),
                   let saved = SongOrder(rawValue: raw) {
                    songOrder = saved
                } else if !model.customSongOrder.isEmpty {
                    songOrder = .custom
                }
            }
            if draggingSongID != nil && (NSEvent.pressedMouseButtons & 1) == 0 {
                draggingSongID = nil
            }
            if draggingSongID == nil { updateSongs(songs) }
        }
        .onReceive(model.$customSongOrder) { _ in
            if draggingSongID != nil && (NSEvent.pressedMouseButtons & 1) == 0 {
                draggingSongID = nil
            }
            if draggingSongID == nil { updateSongs(model.songs) }
        }
        .onReceive(model.$extractedAccompaniments) { _ in
            if draggingSongID == nil { updateSongs(model.songs) }
        }
        .onReceive(model.$favoriteSongIDs) { _ in
            if draggingSongID == nil { updateSongs(model.songs) }
        }
        .onChange(of: draggingSongID) { _, next in
            if next != nil {
                if dragEndMonitor == nil {
                    dragEndMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .keyDown]) { event in
                        if event.type == .leftMouseUp || (event.type == .keyDown && event.keyCode == 53) {
                            DispatchQueue.main.async {
                                if draggingSongID != nil {
                                    draggingSongID = nil
                                    updateSongs(model.songs)
                                }
                            }
                        }
                        return event
                    }
                }
            } else if let mon = dragEndMonitor {
                NSEvent.removeMonitor(mon)
                dragEndMonitor = nil
            }
        }
        .onDisappear {
            if let mon = dragEndMonitor {
                NSEvent.removeMonitor(mon)
                dragEndMonitor = nil
            }
            draggingSongID = nil
        }
        .onReceive(model.didImportAccompaniment) { id in
            section = .songs
            if let song = model.songs.first(where: { $0.id == id }), !matches([song.title, song.artist], tokens: searchTokens(songQuery)) {
                songQuery = ""
            }
            songScrollID = id
        }
        .onReceive(model.$takes) { updateTakes($0) }
        .onChange(of: songQuery) { _, _ in updateSongs(model.songs) }
        .onChange(of: songFilter) { _, _ in updateSongs(model.songs) }
        .onChange(of: selectedSourceBucketID) { _, _ in updateSongs(model.songs) }
        .onChange(of: songOrder) { _, next in
            QAEnvironment.defaults.set(next.rawValue, forKey: Self.songOrderDefaultsKey)
            if draggingSongID == nil { updateSongs(model.songs) }
        }
        .onChange(of: takeQuery) { _, _ in updateTakes(model.takes) }
        .onChange(of: section) { _, newSection in
            if newSection != .takes {
                selectionMode = false
                selectedTakeIDs.removeAll()
            }
            if newSection != .songs {
                songSelectionMode = false
                selectedSongIDs.removeAll()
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
            TakeNoteSheet(take: take) { title, note in model.saveTakeNote(take.id, note, title: title) }
        }
        .sheet(item: $editingSong) { song in
            SongMetadataEditSheet(song: song, currentArtworkURL: model.artworkURL(for: song)) { title, artist, album, artData in
                model.updateLibrarySongMetadata(songID: song.id, title: title, artist: artist, album: album, artworkData: artData)
                if artData != nil {
                    CoverThumbnailCache.shared.invalidateAll()
                    artworkCacheEpoch &+= 1
                }
            }
        }
        .sheet(item: $garageBandExport) { request in
            GarageBandExportSheet(request: request)
        }
        .sheet(isPresented: $showImportTakeSheet) {
            ImportExternalTakeSheet(model: model, initialSongID: importTakeInitialSongID) { _ in
                section = .takes
                takeQuery = ""
            }
        }
        .sheet(item: $muxingMvSong) { song in
            MuxExternalMvSheet(model: model, song: song) { updated, mode in
                artworkCacheEpoch &+= 1
                if mode == .saveAsNewSong {
                    section = .songs
                    songScrollID = updated.id
                }
            }
        }
        .sheet(item: $scrapingSong) { song in
            SongScrapeSheet(song: song, accent: accent) { candidate in
                Task {
                    await model.applyScrapedCandidate(candidate, to: song, fillMissingOnly: false)
                    CoverThumbnailCache.shared.invalidateAll()
                    artworkCacheEpoch &+= 1
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                Picker(L("曲库"), selection: $section) {
                    Text(L("曲库")).tag(Section.songs)
                    Text(L("我的录音")).tag(Section.takes)
                }.pickerStyle(.segmented).labelsHidden()
                if let onCollapse {
                    Button {
                        onCollapse()
                    } label: {
                        Image(systemName: "chevron.left.to.line")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 6))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(StudioTheme.separator).allowsHitTesting(false)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(L("收起侧边栏 (⌘B)"))
                    .accessibilityLabel("收起侧边栏")
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L(section == .songs ? "搜索曲库歌名、歌手或拼音 (zjl)" : "筛选我的录音"), text: query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(section == .songs ? "筛选已存曲库" : "筛选录音")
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
                // Dynamic Source Group Filter Strip (supports mouse wheel + click-drag horizontal panning + trackpad)
                if sourceBuckets.count > 1 || sourceBuckets.contains(where: { $0.bucket.kind == "baidu_netdisk" || $0.bucket.kind == "watch_folder" }) {
                    HorizontalWheelDragStrip(height: 26, dragGuard: sourceStripDragGuard) {
                        HStack(spacing: 5) {
                            sourceBucketPill(id: "all", icon: "tray.full.fill", label: "全部来源", count: model.songs.count, isBaidu: false)
                            ForEach(sourceBuckets, id: \.bucket.id) { entry in
                                sourceBucketPill(
                                    id: entry.bucket.id,
                                    icon: entry.bucket.icon,
                                    label: entry.bucket.label,
                                    count: entry.count,
                                    isBaidu: entry.bucket.kind == "baidu_netdisk"
                                )
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .frame(height: 26)
                }

                HorizontalWheelDragStrip(height: 24, dragGuard: filterStripDragGuard) {
                    HStack(spacing: 5) {
                        ForEach(SongFilter.allCases, id: \.self) { f in
                            if f == .cloudOnly && !model.songs.contains(where: \.isCloudOnly) {
                                EmptyView()
                            } else {
                                let active = songFilter == f
                                Button {
                                    guard !filterStripDragGuard.wasRecentlyDragged else { return }
                                    songFilter = f
                                } label: {
                                    Text(L(f.rawValue))
                                        .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? StudioTheme.canvas : .secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(active ? accent : StudioTheme.inset, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(height: 24)
            }

            HStack {
                let topLevelTakeCount = model.takes.filter { $0.parentTakeID == nil }.count
                let count = section == .songs ? visibleSongs.count : visibleTakes.count
                let total = section == .songs ? model.songs.count : topLevelTakeCount
                let unit = section == .songs ? L("首") : L("条录音")
                Text("\(count == total ? "\(total)" : "\(count) / \(total)") \(unit)")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize()
                Spacer()
                if section == .songs {
                    if let scrapeStatus = model.batchScrapeStatus {
                        Button {
                            model.cancelBatchScrape()
                        } label: {
                            HStack(spacing: 3) {
                                ProgressView().controlSize(.mini)
                                Text(scrapeStatus).lineLimit(1)
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(accent)
                        }
                        .buttonStyle(.plain)
                        .help(L("点击取消批量智能刮削"))
                    } else if model.songs.contains(where: { $0.artwork == nil || $0.lyrics == nil || AudioMetadataReader.isPlaceholderArtist($0.artist) }) {
                        Button {
                            model.batchScrapeIncompleteSongs(userInitiated: true)
                        } label: {
                            Label(L("刮削"), systemImage: "sparkles")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .buttonStyle(.plain)
                        .disabled(libraryLocked)
                        .help(L("轻量高速智能刮削：自动为残缺曲目补全歌手、专辑、封面与同步歌词（不修改原文件）"))
                    }
                    Menu {
                        Picker(L("排序"), selection: $songOrder) {
                            ForEach(SongOrder.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
                        }
                    } label: {
                        Label(L(songOrder.rawValue), systemImage: "arrow.up.arrow.down")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .fixedSize().help(L("曲库排序"))
                    if !model.hiddenSongIDs.isEmpty {
                        Menu {
                            let hiddenList = model.hiddenSongsMetadata()
                            if !hiddenList.isEmpty {
                                ForEach(hiddenList) { hiddenSong in
                                    Button(L("恢复「\(hiddenSong.title)」")) { model.unhideSong(hiddenSong.id) }
                                }
                                Divider()
                            }
                            Button(L("恢复全部隐藏曲目（\(model.hiddenSongIDs.count)）")) { model.restoreHiddenSongs() }
                        } label: {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .disabled(libraryLocked).help(L("管理隐藏曲目"))
                    }
                    Button {
                        if songSelectionMode {
                            songSelectionMode = false
                            selectedSongIDs.removeAll()
                        } else {
                            songSelectionMode = true
                        }
                    } label: {
                        Image(systemName: songSelectionMode ? "checkmark.circle.fill" : "checklist")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(songSelectionMode ? accent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked || (!songSelectionMode && visibleSongs.isEmpty))
                    .help(songSelectionMode ? "退出曲目多选" : "多选曲目：批量提取伴奏或移出")
                    Button {
                        model.enterAcapellaMode()
                    } label: {
                        Image(systemName: "mic.badge.plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(model.selectedSongID == nil ? accent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked)
                    .help(L("自由清唱模式（卸载当前伴奏，纯人声录唱）"))
                    if !model.singingQueue.isEmpty {
                        Button {
                            showQueuePopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "text.badge.plus")
                                    .font(.system(size: 10.5, weight: .bold))
                                Text("\(model.singingQueue.count)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                            .background(accent.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showQueuePopover, arrowEdge: .trailing) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(L("待唱队列（\(model.singingQueue.count)）")).font(.headline)
                                    Spacer()
                                    Button(L("切下一首")) {
                                        model.playNextInQueue()
                                        if model.singingQueue.isEmpty { showQueuePopover = false }
                                    }
                                    .buttonStyle(.borderedProminent).controlSize(.small)
                                    .disabled(libraryLocked || model.singingQueue.isEmpty)
                                }
                                Toggle(L("唱完自动切下一首"), isOn: $model.autoAdvanceQueue)
                                    .toggleStyle(.checkbox).font(.caption)
                                Divider()
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(Array(model.singingQueue.enumerated()), id: \.offset) { idx, sid in
                                            if let qSong = model.songs.first(where: { $0.id == sid }) {
                                                HStack(spacing: 6) {
                                                    Text("\(idx + 1).").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                                    VStack(alignment: .leading, spacing: 1) {
                                                        Text(qSong.title).font(.caption.weight(.semibold)).lineLimit(1)
                                                        Text(qSong.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                                    }
                                                    Spacer()
                                                    Button {
                                                        model.removeFromQueue(at: idx)
                                                    } label: {
                                                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                                    }.buttonStyle(.plain)
                                                }
                                                .padding(.vertical, 3)
                                            }
                                        }
                                    }
                                }
                                .frame(maxHeight: 220)
                                HStack {
                                    Spacer()
                                    Button(L("清空队列")) {
                                        model.clearQueue()
                                        showQueuePopover = false
                                    }.font(.caption).foregroundStyle(.secondary).buttonStyle(.plain)
                                }
                            }
                            .padding(14)
                            .frame(width: 280)
                        }
                        .help(L("打开待唱点歌队列"))
                    }
                    Button { model.refreshLibrary() } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked)
                    .help(L("刷新曲库"))
                } else {
                    Button {
                        importTakeInitialSongID = model.selectedSongID
                        showImportTakeSheet = true
                    } label: {
                        Label(L("导入音频"), systemImage: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked)
                    .help(L("导入外部音频文件作为一条录音记录"))
                    Button {
                        if selectionMode {
                            selectionMode = false
                            selectedTakeIDs.removeAll()
                        } else {
                            selectionMode = true
                        }
                    } label: {
                        Label(L(selectionMode ? "完成" : "批量管理"),
                              systemImage: selectionMode ? "checkmark.circle.fill" : "checklist")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selectionMode ? accent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy || (!selectionMode && visibleTakes.isEmpty))
                    .help(selectionMode ? "退出批量管理" : "批量选择并删除多条录音")
                }
            }.font(.system(size: 11))

            if section == .songs && songSelectionMode {
                let visibleIDs = Set(visibleSongs.map(\.id))
                let selectedVisible = selectedSongIDs.intersection(visibleIDs)
                let allSelected = !visibleIDs.isEmpty && selectedVisible.count == visibleIDs.count
                HStack(spacing: 6) {
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected { selectedSongIDs.subtract(visibleIDs) }
                        else { selectedSongIDs.formUnion(visibleIDs) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accent)
                    Text(L("已选 \(selectedVisible.count)"))
                        .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Button {
                        let ids = visibleSongs.map(\.id).filter { selectedVisible.contains($0) }
                        model.enqueueBatchExtraction(songIDs: ids, version: .fastRoformer)
                        songSelectionMode = false
                        selectedSongIDs.removeAll()
                    } label: {
                        Label(L("提伴奏"), systemImage: "bolt.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(selectedVisible.isEmpty ? Color.secondary : StudioTheme.canvas)
                            .padding(.horizontal, 7).padding(.vertical, 3.5)
                            .background(selectedVisible.isEmpty ? Color.white.opacity(0.08) : accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked || selectedVisible.isEmpty)
                    Button {
                        let chosen = visibleSongs.filter { selectedVisible.contains($0.id) }
                        if !chosen.isEmpty { pendingRemoval = .songs(chosen) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(selectedVisible.isEmpty ? Color.secondary : Color.white)
                            .padding(.horizontal, 7).padding(.vertical, 3.5)
                            .background(selectedVisible.isEmpty ? Color.white.opacity(0.08) : StudioTheme.live, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(libraryLocked || selectedVisible.isEmpty)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(accent.opacity(0.30)).allowsHitTesting(false)
                }
            }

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

                    Text(L("已选 \(selectedVisible.count) 条"))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        let chosen = visibleTakes.filter { selectedVisible.contains($0.id) }
                        if !chosen.isEmpty { pendingRemoval = .takes(chosen) }
                    } label: {
                        Label(L("删除 (\(selectedVisible.count))"), systemImage: "trash")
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
                    .help(L("将所选录音批量移到废纸篓"))
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(accent.opacity(0.30)).allowsHitTesting(false)
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var canReorderSongs: Bool {
        !libraryLocked
            && !songSelectionMode
            && songFilter == .all
            && selectedSourceBucketID == "all"
            && songOrder != .bySource
            && songOrder != .byArtist
            && songQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && visibleSongs.count > 1
    }

    private func sourceBucketPill(id: String, icon: String, label: String, count: Int, isBaidu: Bool) -> some View {
        let active = selectedSourceBucketID == id
        let tintColor = isBaidu ? Color(red: 0.25, green: 0.62, blue: 1.0) : accent
        return Button {
            guard !sourceStripDragGuard.wasRecentlyDragged else { return }
            selectedSourceBucketID = id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .opacity(active ? 0.85 : 0.65)
            }
            .foregroundStyle(active ? (isBaidu ? Color.white : StudioTheme.canvas) : (isBaidu ? tintColor : .primary.opacity(0.82)))
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                active ? tintColor : (isBaidu ? tintColor.opacity(0.12) : StudioTheme.inset),
                in: Capsule()
            )
            .overlay {
                if !active {
                    Capsule().strokeBorder(isBaidu ? tintColor.opacity(0.30) : StudioTheme.separator.opacity(0.8))
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var groupedVisibleSongs: [(key: String, title: String, icon: String, songs: [LibrarySong])] {
        let wfNames = watchFolderNameMap
        if songOrder == .bySource {
            var order: [String] = []
            var map: [String: (title: String, icon: String, songs: [LibrarySong])] = [:]
            for s in visibleSongs {
                let b = s.resolvedSourceBucket(watchFolderNames: wfNames)
                if map[b.id] == nil {
                    order.append(b.id)
                    map[b.id] = (b.label, b.icon, [])
                }
                map[b.id]?.songs.append(s)
            }
            return order.compactMap { k in map[k].map { (k, $0.title, $0.icon, $0.songs) } }
        }
        if songOrder == .byArtist {
            var order: [String] = []
            var map: [String: [LibrarySong]] = [:]
            for s in visibleSongs {
                let key = s.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知歌手" : s.artist
                if map[key] == nil { order.append(key) }
                map[key, default: []].append(s)
            }
            order.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            return order.map { k in (k, k, "person.fill", map[k] ?? []) }
        }
        return []
    }

    private var songList: some View {
        Group {
            if visibleSongs.isEmpty {
                let trimmed = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                emptyList(trimmed.isEmpty ? "当前筛选下暂无歌曲" : "已存曲库中没有「\(trimmed)」",
                          detail: trimmed.isEmpty ? "可切换上方来源筛选，或点击「添加歌曲」导入本地/百度网盘曲库。" : "尝试修改筛选关键词，或切换回「全部来源」。")
            } else if songOrder == .bySource || songOrder == .byArtist {
                let sections = cachedGroupedSongs
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                        ForEach(sections, id: \.key) { sec in
                            let collapsed = collapsedSectionKeys.contains(sec.key)
                            SwiftUI.Section {
                                if !collapsed {
                                    ForEach(sec.songs) { song in
                                        songRow(song)
                                    }
                                }
                            } header: {
                                Button {
                                    if collapsed { collapsedSectionKeys.remove(sec.key) }
                                    else { collapsedSectionKeys.insert(sec.key) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.tertiary)
                                        Image(systemName: sec.icon)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(sec.icon == "cloud.fill" ? Color(red: 0.25, green: 0.62, blue: 1.0) : accent)
                                        Text(sec.title)
                                            .font(.system(size: 11.5, weight: .bold))
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(L("\(sec.songs.count) 首"))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(StudioTheme.library.opacity(0.95))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollTargetLayout().padding(.horizontal, 7).padding(.vertical, 5)
                }
                .scrollPosition(id: $songScrollID, anchor: .center)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visibleSongs) { song in
                            if canReorderSongs {
                                songRow(song)
                                    .opacity(draggingSongID == song.id ? 0.42 : 1.0)
                                    .onDrag {
                                        draggingSongID = song.id
                                        return NSItemProvider(object: song.id as NSString)
                                    }
                                    .onDrop(
                                        of: [.text],
                                        delegate: SongReorderDropDelegate(
                                            targetID: song.id,
                                            draggingID: $draggingSongID,
                                            visibleSongs: $visibleSongs,
                                            reduceMotion: reduceMotion,
                                            onCommit: { ids in
                                                songOrder = .custom
                                                QAEnvironment.defaults.set(SongOrder.custom.rawValue, forKey: Self.songOrderDefaultsKey)
                                                model.saveCustomSongOrder(ids)
                                            }
                                        )
                                    )
                            } else {
                                songRow(song)
                            }
                        }
                    }.scrollTargetLayout().padding(.horizontal, 7).padding(.vertical, 7)
                }
                .scrollPosition(id: $songScrollID, anchor: .center)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var takeList: some View {
        Group {
            if visibleTakes.isEmpty {
                VStack(spacing: 10) {
                    emptyList(takeQuery.isEmpty ? "还没有录音" : "没有找到录音",
                              detail: takeQuery.isEmpty ? "完成录制后会显示在这里，也可直接导入外部音频。" : "试试录音所用的歌名。")
                    if takeQuery.isEmpty {
                        Button {
                            importTakeInitialSongID = model.selectedSongID
                            showImportTakeSheet = true
                        } label: {
                            Label(L("导入外部音频…"), systemImage: "square.and.arrow.down")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(libraryLocked)
                    }
                }
                .padding(.bottom, 24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(cachedTakeGroups, id: \.key) { group in
                            let groupIDs = Set(group.takes.map(\.id))
                            let allGroupSelected = !groupIDs.isEmpty && groupIDs.isSubset(of: selectedTakeIDs)
                            let groupSongID = group.takes.first?.librarySongID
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
                                    Button {
                                        importTakeInitialSongID = groupSongID ?? model.selectedSongID
                                        showImportTakeSheet = true
                                    } label: {
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(libraryLocked)
                                    .help(L("导入外部录音到此曲…"))
                                    let countLabel = AppLocalization.shared.language == .en
                                        ? "\(group.takes.count) takes"
                                        : "\(group.takes.count) 版"
                                    Text(countLabel).monospacedDigit()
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
        let isDownloadingCloud = model.cloudDownloadSongID == song.id
        let hasExtracted = !(model.extractedAccompaniments[song.id]?.isEmpty ?? true)
        let progress = isExtracting ? model.accompanimentProgress : nil
        let fillRatio: Double = {
            if isDownloadingCloud { return max(0.06, min(1.0, model.cloudDownloadProgress)) }
            guard isExtracting else { return 0 }
            if progress?.phase == .saving { return 0.98 }
            if let f = progress?.fraction { return min(1.0, max(0.06, f)) }
            return 0.10
        }()
        let percentBadge: String = {
            if isDownloadingCloud { return "\(Int((model.cloudDownloadProgress * 100).rounded()))%" }
            if progress?.phase == .saving { return "98%" }
            if let f = progress?.fraction { return "\(Int((f * 100).rounded()))%" }
            return "加载中"
        }()
        let extractionSubtitle: String = {
            if isDownloadingCloud { return "☁️ 正在从百度网盘按需缓存…" }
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
        let bucket = songBucketsByID[song.id] ?? song.resolvedSourceBucket(watchFolderNames: [:])
        let showSourceTag = selectedSourceBucketID == "all" && songOrder != .bySource && (bucket.kind == "baidu_netdisk" || bucket.kind == "watch_folder")
        let normalSubtitle: String = {
            var parts: [String] = [song.artist]
            if let dur = song.duration { parts.append(timeLabel(dur.rounded())) }
            if showSourceTag { parts.append(bucket.label) }
            return parts.joined(separator: " · ")
        }()
        let extractedColor = Color(red: 0.34, green: 0.87, blue: 0.62)
        let cloudColor = Color(red: 0.25, green: 0.62, blue: 1.0)
        let activeProgressTint = isDownloadingCloud ? cloudColor : StudioTheme.amber

        return HStack(spacing: 2) {
            if songSelectionMode {
                let isChosen = selectedSongIDs.contains(song.id)
                Button {
                    if isChosen { selectedSongIDs.remove(song.id) } else { selectedSongIDs.insert(song.id) }
                } label: {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isChosen ? accent : Color.secondary.opacity(0.75))
                        .frame(width: 24, height: 26)
                }
                .buttonStyle(.plain)
                .padding(.leading, 4)
            } else if canReorderSongs {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)
                    .padding(.leading, 4)
                    .help(L("拖动调整曲目顺序"))
            }
            Button {
                if songSelectionMode {
                    if selectedSongIDs.contains(song.id) { selectedSongIDs.remove(song.id) } else { selectedSongIDs.insert(song.id) }
                    return
                }
                draggingSongID = nil
                if !selected || song.isCloudOnly { model.selectSong(song.id) }
            } label: {
                HStack(spacing: 8) {
                    SongCoverThumb(
                        url: model.artworkURL(for: song),
                        cacheEpoch: artworkCacheEpoch,
                        fallbackSymbol: isDownloadingCloud ? "icloud.and.arrow.down" : isExtracting ? "sparkles" : selected ? "waveform" : song.isCloudOnly ? "cloud.fill" : song.video != nil ? "film" : "music.note",
                        fallbackColor: isDownloadingCloud ? cloudColor : isExtracting ? StudioTheme.amber : selected ? accent : song.isCloudOnly ? cloudColor.opacity(0.85) : .secondary,
                        ringColor: (isDownloadingCloud || isExtracting) ? activeProgressTint : (selected ? accent : nil)
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.system(size: 13, weight: (selected || isExtracting || isDownloadingCloud) ? .semibold : .medium)).lineLimit(1)
                        Text((isExtracting || isDownloadingCloud) ? extractionSubtitle : normalSubtitle)
                            .font(.system(size: 10.5, weight: (isExtracting || isDownloadingCloud) ? .medium : .regular))
                            .foregroundStyle((isExtracting || isDownloadingCloud) ? activeProgressTint : .secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isExtracting || isDownloadingCloud {
                        Text(percentBadge)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(activeProgressTint)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(StudioTheme.canvas.opacity(0.65), in: Capsule())
                    } else if song.isCloudOnly {
                        HStack(spacing: 3) {
                            Image(systemName: "icloud.and.arrow.down")
                                .font(.system(size: 8.5, weight: .bold))
                            Text(L("云端"))
                        }
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(cloudColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(cloudColor.opacity(0.14), in: Capsule())
                        .help(L("点击即从百度网盘按需下载缓存并开唱"))
                    } else {
                        let readyInst = hasExtracted || song.isPreSeparatedAccompaniment == true
                        if readyInst {
                            Image(systemName: "waveform.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(extractedColor)
                                .help(hasExtracted ? "已提取伴奏，可在舞台下方滑块或「选择伴奏音轨」自由调节" : "原版伴奏，可直接录唱")
                        }
                    }
                }
                .padding(.leading, canReorderSongs ? 3 : 9).frame(height: 54).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(libraryLocked)
                .accessibilityLabel(song.displayName)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(song.displayName)
            if isExtracting || isDownloadingCloud {
                Button {
                    if isDownloadingCloud { model.cancelCloudDownload() }
                    else { model.cancelAccompanimentExtraction() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(activeProgressTint.opacity(0.85))
                        .frame(width: 24, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDownloadingCloud ? "取消云端下载" : "取消提取伴奏")
                .help(isDownloadingCloud ? "取消云端下载" : "取消提取伴奏")
            } else {
                Menu {
                    let versions = model.extractedAccompaniments[song.id] ?? [:]
                    let extractedOnly = model.extractedVersions(for: song.id)
                    if !extractedOnly.isEmpty {
                        ForEach(extractedOnly, id: \.self) { option in
                            Button(L("切换伴奏：\(option.label)"), systemImage: version == option ? "checkmark" : "waveform") {
                                model.setLibraryAudioVersion(for: song, version: option)
                            }.disabled(libraryLocked)
                        }
                    }
                    if versions[.mvTrack] != nil {
                        Button(L("互换 MV 原唱 / 伴奏"), systemImage: "arrow.left.arrow.right") {
                            model.swapMvTracks(for: song)
                        }.disabled(libraryLocked)
                    } else {
                        ForEach(LibraryAudioVersion.extracted.filter {
                            versions[$0] == nil && $0.extractionModel?.isSupported == true
                        }, id: \.self) { option in
                            Button(L("⚡ \(option.label)（边播边提）"), systemImage: option == .fastRoformer ? "bolt.fill" : "sparkles") {
                                model.extractAccompaniment(for: song, version: option)
                            }.disabled(libraryLocked || model.separatingSongID != nil || song.isCloudOnly)
                        }
                        ForEach(LibraryAudioVersion.extracted.filter {
                            versions[$0] == nil && $0.mvsepModel != nil
                        }, id: \.self) { option in
                            Button(option.label, systemImage: "icloud.and.arrow.up") {
                                model.extractAccompaniment(for: song, version: option)
                            }.disabled(libraryLocked || model.separatingSongID != nil || song.isCloudOnly)
                        }
                    }
                    Divider()
                    let isFav = model.favoriteSongIDs.contains(song.id)
                    Button(isFav ? "取消收藏" : "⭐ 收藏曲目", systemImage: isFav ? "star.slash" : "star.fill") {
                        model.toggleFavoriteSong(song.id)
                    }
                    Button(L("加入待唱队列"), systemImage: "text.badge.plus") {
                        model.enqueueSong(song.id, playNext: false)
                    }
                    Button(L("置顶为下一首唱"), systemImage: "text.line.first.and.arrowtriangle.forward") {
                        model.enqueueSong(song.id, playNext: true)
                    }
                    Divider()
                    if visibleSongs.first?.id != song.id {
                        Button(L("置顶到曲库首位"), systemImage: "arrow.up.to.line") {
                            songOrder = .custom
                            QAEnvironment.defaults.set(SongOrder.custom.rawValue, forKey: Self.songOrderDefaultsKey)
                            model.moveSongToTop(song.id, currentVisibleIDs: visibleSongs.map(\.id))
                        }
                    }
                    Button(L("编辑曲目信息…"), systemImage: "pencil") {
                        editingSong = song
                    }.disabled(libraryLocked)
                    Button(L("导入外部录音到此曲…"), systemImage: "square.and.arrow.down") {
                        importTakeInitialSongID = song.id
                        showImportTakeSheet = true
                    }.disabled(libraryLocked)
                    Button(L(song.video != nil ? "替换 MV 画面…" : "增加 MV 画面…"), systemImage: "film.stack") {
                        muxingMvSong = song
                    }.disabled(libraryLocked || song.isCloudOnly)
                    Button(L("✦ 智能刮削信息/封面/歌词…"), systemImage: "sparkles") {
                        scrapingSong = song
                    }.disabled(libraryLocked)
                    if extractedOnly.contains(where: { $0 != .mvTrack }) {
                        Button(L("删除已提取伴奏（释放空间）"), systemImage: "waveform.slash") {
                            model.deleteExtractedAccompaniments(for: song.id)
                        }.disabled(libraryLocked || model.separatingSongID == song.id)
                    }
                    if song.artist != "未知歌手" && !song.artist.isEmpty {
                        Button(L("对调歌名与歌手"), systemImage: "arrow.left.arrow.right") {
                            model.swapLibrarySongTitleArtist(song.id)
                        }.disabled(libraryLocked)
                    }
                    Button(L("在 Finder 中显示"), systemImage: "folder") { model.revealLibrarySong(song) }
                        .disabled(song.isCloudOnly)
                    Divider()
                    Button(L("移出曲库…"), systemImage: "trash", role: .destructive) {
                        pendingRemoval = .song(song, moveFiles: model.canTrashLibrarySong(song))
                    }.disabled(libraryLocked || model.separatingSongID == song.id)
                } label: { rowMenuIcon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("曲目操作：\(song.title)").help(L("曲目操作"))
            }
        }
        .background {
            if isExtracting || isDownloadingCloud {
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
        let pitchText: String = {
            guard let st = take.pitchSemitones else { return L("调性未记录") }
            if st == 0 { return L("原调") }
            return AppLocalization.shared.language == .en ? String(format: "%+d st", st) : String(format: "%+d 半音", st)
        }()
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
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            if take.preferred == true { Image(systemName: "star.fill").foregroundStyle(accent).accessibilityLabel(L("首选")) }
                            Text(take.createdAt, format: .dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                                .monospacedDigit()
                            if take.parentTakeID != nil { Text(L("补录")).foregroundStyle(accent) }
                            if take.isFinishedMix == true {
                                Text(L("成品"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.25, green: 0.72, blue: 1.0))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Color(red: 0.25, green: 0.72, blue: 1.0).opacity(0.14), in: Capsule())
                            } else if take.importedExternal == true {
                                Text(L("导入"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(accent.opacity(0.14), in: Capsule())
                            }
                        }.font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        HStack(spacing: 5) {
                            Text(pitchText)
                            if take.interrupted { Text(L("提前结束")).foregroundStyle(StudioTheme.amber) }
                            if let note = take.note { Text(note).lineLimit(1) }
                        }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 2)
                    if let score = take.score, let grade = take.grade {
                        TakeRowScoreBadge(score: score, grade: grade)
                    }
                    durationLabel(take.duration)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!selectionMode && (model.busy || model.loadingMedia || take.duration <= 0))
                .accessibilityLabel("\(take.songName) · \(take.createdAt.formatted(.dateTime.month().day().hour().minute()))\(take.parentTakeID != nil ? " · 补录" : "")\(take.preferred == true ? " · 首选" : "")")
                .help(L(selectionMode ? "点击勾选或取消勾选" : "打开回听与混音"))
            if !selectionMode {
                Menu {
                    Button(L("回听与混音…"), systemImage: "slider.horizontal.3") { reviewTake(take) }
                        .disabled(model.busy || model.loadingMedia || take.duration <= 0)
                    Button(L("导出短视频/分享…"), systemImage: "film.stack") { shareTake(take) }
                        .disabled(model.busy || model.loadingMedia || take.duration <= 0)
                    Button(L("导出原始 WAV…"), systemImage: "square.and.arrow.up") { model.exportTake(take) }
                        .disabled(model.busy)
                    if take.isFinishedMix != true {
                        Button(L("导出到 GarageBand…"), systemImage: "music.note.list") {
                            garageBandExport = model.garageBandExportRequest(for: take)
                        }.disabled(libraryLocked || take.duration <= 0)
                    }
                    Button(take.preferred == true ? "取消首选" : "标为首选", systemImage: "star") { model.togglePreferredTake(take.id) }
                        .disabled(model.busy)
                    Button(L("重命名 / 编辑备注…"), systemImage: "square.and.pencil") { editingNote = take }
                        .disabled(model.busy)
                    Divider()
                    Button(L("批量管理…"), systemImage: "checklist") {
                        selectionMode = true
                        selectedTakeIDs = [take.id]
                    }.disabled(model.busy)
                    Button(L("删除录音…"), systemImage: "trash", role: .destructive) { pendingRemoval = .take(take) }
                        .disabled(model.busy)
                } label: { rowMenuIcon }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("录音操作：\(take.songName)").help(L("录音操作"))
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

    @ViewBuilder
    private var tools: some View {
        if section == .takes {
            HStack(spacing: 7) {
                Button { model.revealTakes() } label: { Label(L("打开录音文件夹"), systemImage: "folder") }
                Spacer()
                refresh("刷新录音", disabled: model.busy) { model.refreshTakes() }
            }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.horizontal, 15).frame(height: 38)
        }
    }

    private func refresh(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "arrow.clockwise").frame(width: 24, height: 26) }
            .disabled(disabled).accessibilityLabel(title).help(title)
    }

    private func removalAlert(_ removal: Removal) -> Alert {
        switch removal {
        case .song(let song, let moveFiles):
            let isCloud = song.cloudRef != nil
            let isExternal = song.isLinkedReference == true || song.accompaniment.hasPrefix("/")
            let takeCount = model.associatedTakeCount(forSongIDs: [song.id])
            let takeNote = takeCount > 0 ? "\n（已检测到 \(takeCount) 条关联录音，移出后仍可正常回听伴奏与画面。）" : ""
            let message: String
            let buttonLabel: String
            if isCloud {
                message = "「\(song.displayName)」将仅从 KTake 曲库移出并清理本地缓存，绝不会删除百度网盘云端原文件，且后续同步不再重复拉入（可在百度网盘管理中恢复）。\(takeNote)"
                buttonLabel = "移出曲库"
            } else if isExternal {
                message = "「\(song.displayName)」将仅从 KTake 曲库移出，绝不会删除你硬盘上的原始文件。\(takeNote)"
                buttonLabel = "移出曲库"
            } else if moveFiles {
                message = "「\(song.displayName)」的 KTake 曲库副本将移到废纸篓（不影响导入前的源文件）。\(takeNote)"
                buttonLabel = "移到废纸篓"
            } else {
                message = "「\(song.displayName)」将从曲库中隐藏。你可以稍后恢复。"
                buttonLabel = "隐藏曲目"
            }
            return Alert(title: Text(L("移出曲库？")),
                         message: Text(message),
                         primaryButton: .destructive(Text(buttonLabel)) {
                             model.removeLibrarySong(song.id, moveFiles: moveFiles)
                         }, secondaryButton: .cancel(Text(L("取消"))))
        case .songs(let list):
            let cloudCount = list.filter { $0.cloudRef != nil }.count
            let externalCount = list.filter { $0.cloudRef == nil && ($0.isLinkedReference == true || $0.accompaniment.hasPrefix("/")) }.count
            let localCount = list.count - cloudCount - externalCount
            let takeCount = model.associatedTakeCount(forSongIDs: Set(list.map(\.id)))
            var parts: [String] = []
            if localCount > 0 { parts.append("\(localCount) 首本地导入副本移到废纸篓") }
            if externalCount > 0 { parts.append("\(externalCount) 首外链曲目仅移出目录（保留硬盘原文件）") }
            if cloudCount > 0 { parts.append("\(cloudCount) 首百度云端曲目仅清本地缓存（不动网盘，同步不再重复拉入）") }
            var msg = parts.isEmpty
                ? "将从 KTake 曲库移出所选曲目，绝不会删除原始本地或云端文件。"
                : parts.joined(separator: "；") + "。"
            if takeCount > 0 {
                msg += "\n已检测到 \(takeCount) 条关联录音，移出后仍可正常回听伴奏与画面。"
            }
            return Alert(title: Text(L("移出所选 \(list.count) 首曲目？")),
                         message: Text(msg),
                         primaryButton: .destructive(Text(L("确认移出"))) {
                             model.batchRemoveLibrarySongs(list.map(\.id))
                             songSelectionMode = false
                             selectedSongIDs.removeAll()
                         },
                         secondaryButton: .cancel(Text(L("取消"))))
        case .take(let take):
            let date = take.createdAt.formatted(.dateTime.month().day().hour().minute())
            return Alert(title: Text(L("删除录音？")),
                         message: Text(L("「\(take.songName)」 · \(date) · \(timeLabel(take.duration))\n这条录音将移到废纸篓。")),
                         primaryButton: .destructive(Text(L("移到废纸篓"))) { model.removeTake(take.id) },
                         secondaryButton: .cancel(Text(L("取消"))))
        case .takes(let list):
            let ids = Set(list.map(\.id))
            return Alert(title: Text(L("批量删除 \(list.count) 条录音？")),
                         message: Text(L("所选的 \(list.count) 条录音将全部移到废纸篓，可在废纸篓中恢复。")),
                         primaryButton: .destructive(Text(L("移到废纸篓 (\(list.count))"))) {
                             model.removeTakes(ids)
                             selectedTakeIDs.subtract(ids)
                             if model.takes.isEmpty { selectionMode = false }
                         },
                         secondaryButton: .cancel(Text(L("取消"))))
        }
    }

    private var watchFolderNameMap: [String: String] {
        var map: [String: String] = [:]
        for folder in model.watchFolderStore.folders {
            map[folder.id.uuidString] = folder.name
            map[folder.id.uuidString.lowercased()] = folder.name
        }
        return map
    }

    private func updateSongs(_ songs: [LibrarySong]) {
        if songFilter == .cloudOnly && !songs.contains(where: \.isCloudOnly) {
            songFilter = .all
        }
        let wfNames = watchFolderNameMap
        var bucketOrder: [String] = []
        var bucketMap: [String: (bucket: LibrarySourceBucket, count: Int)] = [:]
        var resolvedBuckets: [String: LibrarySourceBucket] = [:]
        resolvedBuckets.reserveCapacity(songs.count)
        for song in songs {
            let b = song.resolvedSourceBucket(watchFolderNames: wfNames)
            resolvedBuckets[song.id] = b
            if bucketMap[b.id] == nil {
                bucketOrder.append(b.id)
                bucketMap[b.id] = (b, 0)
            }
            bucketMap[b.id]?.count += 1
        }
        songBucketsByID = resolvedBuckets
        let buckets = bucketOrder.compactMap { bucketMap[$0] }
        sourceBuckets = buckets
        if selectedSourceBucketID != "all" && !buckets.contains(where: { $0.bucket.id == selectedSourceBucketID }) {
            selectedSourceBucketID = "all"
        }

        let bySource: [LibrarySong] = selectedSourceBucketID == "all" ? songs : songs.filter {
            resolvedBuckets[$0.id]?.id == selectedSourceBucketID
        }
        let baseFiltered: [LibrarySong] = bySource.filter { song in
            switch songFilter {
            case .all: return true
            case .favorites: return model.favoriteSongIDs.contains(song.id)
            case .hasLyrics: return song.lyrics != nil
            case .missingLyrics: return song.lyrics == nil
            case .hasMV: return song.video != nil
            case .hasInst:
                return !(model.extractedAccompaniments[song.id]?.isEmpty ?? true)
                    || song.isPreSeparatedAccompaniment == true
            case .cloudOnly:
                return song.isCloudOnly
            }
        }
        let trimmedQuery = songQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = trimmedQuery.isEmpty ? baseFiltered : baseFiltered.filter {
            PinyinSearch.matches(query: trimmedQuery, in: [$0.title, $0.artist, $0.album ?? ""])
        }
        let sortedVisible: [LibrarySong]
        switch songOrder {
        case .custom:
            let orderMap = Dictionary(uniqueKeysWithValues: model.customSongOrder.enumerated().map { ($1, $0) })
            let fallback = Array(filtered.reversed())
            sortedVisible = fallback.sorted { a, b in
                let ia = orderMap[a.id] ?? Int.max
                let ib = orderMap[b.id] ?? Int.max
                if ia != ib { return ia < ib }
                return false
            }
        case .recent, .bySource:
            sortedVisible = Array(filtered.reversed())
        case .title:
            sortedVisible = filtered.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .byArtist:
            sortedVisible = filtered.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
        }
        visibleSongs = sortedVisible
        if songOrder == .bySource {
            var order: [String] = []
            var map: [String: (title: String, icon: String, songs: [LibrarySong])] = [:]
            for s in sortedVisible {
                let b = resolvedBuckets[s.id] ?? s.resolvedSourceBucket(watchFolderNames: wfNames)
                if map[b.id] == nil {
                    order.append(b.id)
                    map[b.id] = (b.label, b.icon, [])
                }
                map[b.id]?.songs.append(s)
            }
            cachedGroupedSongs = order.compactMap { k in map[k].map { (k, $0.title, $0.icon, $0.songs) } }
        } else if songOrder == .byArtist {
            var order: [String] = []
            var map: [String: [LibrarySong]] = [:]
            for s in sortedVisible {
                let key = s.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知歌手" : s.artist
                if map[key] == nil { order.append(key) }
                map[key, default: []].append(s)
            }
            order.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            cachedGroupedSongs = order.map { k in (k, k, "person.fill", map[k] ?? []) }
        } else {
            cachedGroupedSongs = []
        }
    }

    private func updateTakes(_ takes: [Take]) {
        // Keep child punch-in takes nested inside their parent's Take Review instead of cluttering top-level sidebar
        let topLevel = takes.filter { $0.parentTakeID == nil }
        let tokens = searchTokens(takeQuery)
        let filteredTakes = tokens.isEmpty ? topLevel : topLevel.filter { matches([$0.songName, $0.note ?? ""], tokens: tokens) }
        visibleTakes = filteredTakes
        var seen = Set<String>()
        let groups = Dictionary(grouping: filteredTakes, by: \.songGroupKey)
        cachedTakeGroups = filteredTakes.compactMap { take in
            let k = take.songGroupKey
            guard seen.insert(k).inserted, let group = groups[k] else { return nil }
            return (k, group.filter { $0.preferred == true } + group.filter { $0.preferred != true })
        }
        let existing = Set(topLevel.map(\.id))
        selectedTakeIDs.formIntersection(existing)
        if topLevel.isEmpty { selectionMode = false }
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

private final class CoverThumbnailCache: @unchecked Sendable {
    static let shared = CoverThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        return c
    }()

    func cached(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func store(_ image: NSImage, for path: String) {
        cache.setObject(image, forKey: path as NSString)
    }

    func invalidateAll() {
        cache.removeAllObjects()
    }

    /// Downsamples cover artwork to 96×96 px (3× Retina for 30×30 pt) to avoid caching multi-MB decoded bitmaps.
    static func loadDownsampledThumbnail(atPath path: String, maxPixelSize: Int = 96) -> NSImage? {
        let url = URL(fileURLWithPath: path)
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        return NSImage(contentsOfFile: path)
    }
}

private struct SongCoverThumb: View {
    let url: URL?
    let cacheEpoch: UInt64
    let fallbackSymbol: String
    let fallbackColor: Color
    let ringColor: Color?
    @State private var loadedImage: NSImage?

    private var cacheKey: String? {
        guard let path = url?.path else { return nil }
        return "\(path)#\(cacheEpoch)"
    }

    var body: some View {
        let key = cacheKey
        Group {
            if let img = loadedImage ?? key.flatMap({ CoverThumbnailCache.shared.cached(for: $0) }) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        if let ringColor {
                            RoundedRectangle(cornerRadius: 6).strokeBorder(ringColor, lineWidth: 1.5)
                        }
                    }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.06))
                        .frame(width: 30, height: 30)
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(fallbackColor)
                }
                .overlay {
                    if let ringColor {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(ringColor, lineWidth: 1.2)
                    }
                }
            }
        }
        .task(id: key) {
            guard let path = url?.path, let key else {
                loadedImage = nil
                return
            }
            if let hit = CoverThumbnailCache.shared.cached(for: key) {
                loadedImage = hit
                return
            }
            let img = await Task.detached(priority: .utility) { () -> NSImage? in
                CoverThumbnailCache.loadDownsampledThumbnail(atPath: path, maxPixelSize: 96)
            }.value
            if let img {
                CoverThumbnailCache.shared.store(img, for: key)
                loadedImage = img
            }
        }
    }
}

private struct SongReorderDropDelegate: DropDelegate {
    let targetID: String
    @Binding var draggingID: String?
    @Binding var visibleSongs: [LibrarySong]
    let reduceMotion: Bool
    let onCommit: ([String]) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging = draggingID, dragging != targetID,
              let from = visibleSongs.firstIndex(where: { $0.id == dragging }),
              let to = visibleSongs.firstIndex(where: { $0.id == targetID }) else { return }
        let moveAction = {
            visibleSongs.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
        if reduceMotion { moveAction() }
        else { withAnimation(.easeInOut(duration: 0.16), moveAction) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingID != nil ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard draggingID != nil else { return false }
        draggingID = nil
        onCommit(visibleSongs.map(\.id))
        return true
    }
}

private struct TakeNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var titleText: String
    @State private var note: String
    let take: Take
    let save: (String, String) -> Void

    init(take: Take, save: @escaping (String, String) -> Void) {
        self.take = take
        self.save = save
        _titleText = State(initialValue: take.songName)
        _note = State(initialValue: take.note ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("重命名与备注")).font(.title2.bold())
            VStack(alignment: .leading, spacing: 4) {
                Text(L("作品名称")).font(.caption).foregroundStyle(.secondary)
                TextField(L("输入作品名称"), text: $titleText)
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L("录音备注")).font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $note).frame(height: 96).accessibilityLabel("录音备注")
                    .scrollContentBackground(.hidden)
                    .padding(4).background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 6))
            }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存")) { save(titleText, note); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 420).studioSheet()
    }
}

private struct SongMetadataEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let song: LibrarySong
    let currentArtworkURL: URL?
    let onSave: (String, String, String?, Data?) -> Void

    @State private var titleText: String
    @State private var artistText: String
    @State private var albumText: String
    @State private var pickedArtworkData: Data? = nil
    @State private var pickedPreview: NSImage? = nil
    @State private var existingPreview: NSImage? = nil

    init(song: LibrarySong, currentArtworkURL: URL?, onSave: @escaping (String, String, String?, Data?) -> Void) {
        self.song = song
        self.currentArtworkURL = currentArtworkURL
        self.onSave = onSave
        _titleText = State(initialValue: song.title)
        _artistText = State(initialValue: song.artist == "未知歌手" ? "" : song.artist)
        _albumText = State(initialValue: song.album ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("编辑曲目信息")).font(.title2.bold())
            HStack(spacing: 14) {
                Group {
                    if let img = pickedPreview ?? existingPreview {
                        Image(nsImage: img).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Color.white.opacity(0.08)
                            Image(systemName: "music.note").font(.system(size: 24)).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: 68, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .task(id: currentArtworkURL) {
                    guard let url = currentArtworkURL else {
                        existingPreview = nil
                        return
                    }
                    let path = url.path
                    existingPreview = await Task.detached(priority: .userInitiated) {
                        CoverThumbnailCache.loadDownsampledThumbnail(atPath: path, maxPixelSize: 204)
                    }.value
                }
                VStack(alignment: .leading, spacing: 6) {
                    Button(L("更换封面图片…")) { pickCoverImage() }
                    Text(L("仅更新 KTake 曲库显示与封面缓存，绝不修改原始音视频文件。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("歌名"), text: $titleText).textFieldStyle(.roundedBorder)
                TextField(L("歌手"), text: $artistText).textFieldStyle(.roundedBorder)
                TextField(L("专辑（可选）"), text: $albumText).textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存")) {
                    onSave(titleText, artistText, albumText, pickedArtworkData)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .studioSheet()
    }

    private func pickCoverImage() {
        let panel = NSOpenPanel()
        panel.title = "选择封面图片"
        panel.allowedContentTypes = [.jpeg, .png, .webP, .gif]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              data.count >= 512, data.count <= 2_500_000,
              let img = NSImage(data: data) else { return }
        pickedArtworkData = data
        pickedPreview = img
    }
}


private struct SongScrapeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let song: LibrarySong
    let accent: Color
    let onApply: (ScrapedTrackCandidate) -> Void

    @State private var query: String
    @State private var loading = false
    @State private var errorMsg: String? = nil
    @State private var candidates: [ScrapedTrackCandidate] = []

    init(song: LibrarySong, accent: Color, onApply: @escaping (ScrapedTrackCandidate) -> Void) {
        self.song = song
        self.accent = accent
        self.onApply = onApply
        let cleanTitle = LyricMatcher.queryTitle(song.title)
        let cleanArtist = AudioMetadataReader.isPlaceholderArtist(song.artist) ? "" : song.artist
        _query = State(initialValue: cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("✦ 智能刮削元数据与封面")).font(.headline)
                    Text("源曲目：\(song.title)" + (song.duration.map { " · \(timeLabel($0.rounded()))" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(L("关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                TextField(L("输入歌名或歌手关键词"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }
                Button(L("搜索")) { runSearch() }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .disabled(loading || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在从 Apple Music 中国区检索候选…")).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 160)
            } else if let errorMsg {
                Text(errorMsg).font(.caption).foregroundStyle(StudioTheme.amber)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else if candidates.isEmpty {
                Text(L("未找到匹配候选，可简化关键词（如仅保留歌名）后重试。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(candidates) { c in
                            candidateRow(c)
                        }
                    }
                }.frame(minHeight: 180, maxHeight: 320)
            }

            Text(L("提示：应用后仅更新 KTake 曲库信息、缓存缩略封面并自动匹配同步歌词，绝不修改原本地文件。"))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(18)
        .frame(width: 480)
        .studioSheet()
        .task { runSearch() }
    }

    private func candidateRow(_ c: ScrapedTrackCandidate) -> some View {
        let durDelta: Double? = (song.duration ?? 0) > 10 && c.durationSec > 10
            ? abs(c.durationSec - (song.duration ?? 0)) : nil
        return Button {
            onApply(c)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                if let urlStr = c.artworkURL, let url = URL(string: urlStr) {
                    AsyncImage(url: url) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill()
                        } else {
                            Color.white.opacity(0.08)
                        }
                    }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                } else {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 40, height: 40)
                        .overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(c.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                        Text(c.syncedLyrics != nil ? "\(c.source) · 含歌词" : c.source)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(c.syncedLyrics != nil ? Color(red: 0.34, green: 0.87, blue: 0.62) : .secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background((c.syncedLyrics != nil ? Color(red: 0.34, green: 0.87, blue: 0.62) : Color.white).opacity(0.12), in: Capsule())
                    }
                    Text([c.artist, c.album.isEmpty ? nil : c.album].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    if c.durationSec > 0 {
                        Text(timeLabel(c.durationSec.rounded()))
                            .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    if let d = durDelta {
                        Text(d <= 3 ? "时长一致" : "差 \(Int(d.rounded()))s")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(d <= 3 ? Color(red: 0.34, green: 0.87, blue: 0.62) : StudioTheme.amber)
                    }
                }
                Text(L("应用"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.canvas)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(accent, in: Capsule())
            }
            .padding(8)
            .background(StudioTheme.inset, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        loading = true
        errorMsg = nil
        Task {
            do {
                let res = try await MusicMetadataScraper.shared.search(query: q)
                await MainActor.run {
                    candidates = res
                    loading = false
                }
            } catch {
                await MainActor.run {
                    errorMsg = error.localizedDescription
                    loading = false
                }
            }
        }
    }
}

/// Shared drag-vs-click guard so horizontal drag panning on chip strips never fires accidental pill clicks.
final class HorizontalStripDragGuard {
    var lastDragEndedAt: CFTimeInterval = 0
    var wasRecentlyDragged: Bool {
        CACurrentMediaTime() - lastDragEndedAt < 0.10
    }
}

/// AppKit-backed horizontal strip that supports:
/// 1) Standard vertical mouse wheel -> smooth horizontal scrolling (with edge pass-through to parent vertical ScrollViews);
/// 2) Trackpad / Magic Mouse native horizontal scrolling;
/// 3) Left-click & drag panning directly over buttons/chips without accidental click triggers.
struct HorizontalWheelDragStrip<Content: View>: NSViewRepresentable {
    let height: CGFloat
    let dragGuard: HorizontalStripDragGuard
    let content: Content

    init(height: CGFloat, dragGuard: HorizontalStripDragGuard = HorizontalStripDragGuard(), @ViewBuilder content: () -> Content) {
        self.height = height
        self.dragGuard = dragGuard
        self.content = content()
    }

    func makeNSView(context: Context) -> HorizontalWheelDragNSScrollView<Content> {
        let scroll = HorizontalWheelDragNSScrollView(
            rootView: content,
            rowHeight: height,
            dragGuard: dragGuard
        )
        return scroll
    }

    func updateNSView(_ nsView: HorizontalWheelDragNSScrollView<Content>, context: Context) {
        nsView.updateContent(content, rowHeight: height)
    }
}

final class HorizontalWheelDragNSScrollView<Content: View>: NSScrollView {
    private let hosting: NSHostingView<AnyView>
    private let dragGuard: HorizontalStripDragGuard
    private var rowHeight: CGFloat
    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var isTrackingDrag = false
    private var didExceedDragThreshold = false
    private var dragStartWindowX: CGFloat = 0
    private var dragStartOriginX: CGFloat = 0

    init(rootView: Content, rowHeight: CGFloat, dragGuard: HorizontalStripDragGuard) {
        self.rowHeight = rowHeight
        self.dragGuard = dragGuard
        self.hosting = NSHostingView(rootView: AnyView(rootView.fixedSize(horizontal: true, vertical: false)))
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        documentView = hosting
        syncDocumentSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        teardownMonitor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
            syncDocumentSize()
        } else {
            teardownMonitor()
        }
    }

    override func layout() {
        super.layout()
        syncDocumentSize()
    }

    func updateContent(_ rootView: Content, rowHeight: CGFloat) {
        self.rowHeight = rowHeight
        hosting.rootView = AnyView(rootView.fixedSize(horizontal: true, vertical: false))
        syncDocumentSize()
    }

    private func syncDocumentSize() {
        let fit = hosting.fittingSize
        let visW = max(1, contentView.bounds.width)
        let targetW = max(visW, ceil(fit.width))
        let targetH = max(rowHeight, ceil(fit.height))
        if abs(hosting.frame.width - targetW) > 0.5 || abs(hosting.frame.height - targetH) > 0.5 {
            hosting.frame = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        }
        clampScrollOrigin()
    }

    private var maxScrollX: CGFloat {
        max(0, hosting.frame.width - contentView.bounds.width)
    }

    private func clampScrollOrigin() {
        let maxX = maxScrollX
        let cur = contentView.bounds.origin.x
        let clamped = min(maxX, max(0, cur))
        if abs(clamped - cur) > 0.5 {
            contentView.scroll(to: NSPoint(x: clamped, y: 0))
            reflectScrolledClipView(contentView)
        }
    }

    private func scrollHorizontally(by deltaX: CGFloat) {
        let maxX = maxScrollX
        guard maxX > 0.5 else { return }
        let nextX = min(maxX, max(0, contentView.bounds.origin.x + deltaX))
        contentView.scroll(to: NSPoint(x: nextX, y: 0))
        reflectScrolledClipView(contentView)
    }

    override func scrollWheel(with event: NSEvent) {
        let maxX = maxScrollX
        guard maxX > 0.5 else {
            super.scrollWheel(with: event)
            return
        }
        let dxRaw = event.scrollingDeltaX
        let dyRaw = event.scrollingDeltaY
        let step: CGFloat
        if abs(dxRaw) >= abs(dyRaw) && abs(dxRaw) > 0.01 {
            step = event.hasPreciseScrollingDeltas ? -dxRaw : -dxRaw * 18
        } else if abs(dyRaw) > 0.01 {
            // Convert vertical mouse scroll wheel directly into smooth horizontal scrolling.
            step = event.hasPreciseScrollingDeltas ? -dyRaw : -dyRaw * 22
        } else {
            super.scrollWheel(with: event)
            return
        }
        let curX = contentView.bounds.origin.x
        if (step < 0 && curX <= 0.5) || (step > 0 && curX >= maxX - 0.5) {
            // At horizontal boundary: pass scroll event to parent vertical ScrollView.
            super.scrollWheel(with: event)
            return
        }
        scrollHorizontally(by: step)
    }

    private func installMonitorIfNeeded() {
        if eventMonitor == nil {
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handleMouseEvent(event)
            }
        }
        if resignObserver == nil, let window {
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.endActiveDrag(recordGuard: false)
            }
        }
    }

    private func endActiveDrag(recordGuard: Bool) {
        isTrackingDrag = false
        if didExceedDragThreshold {
            didExceedDragThreshold = false
            NSCursor.pop()
            if recordGuard {
                dragGuard.lastDragEndedAt = CACurrentMediaTime()
            }
        }
    }

    private func teardownMonitor() {
        if let mon = eventMonitor {
            NSEvent.removeMonitor(mon)
            eventMonitor = nil
        }
        if let obs = resignObserver {
            NotificationCenter.default.removeObserver(obs)
            resignObserver = nil
        }
        endActiveDrag(recordGuard: false)
    }

    private func handleMouseEvent(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown:
            if isTrackingDrag || didExceedDragThreshold {
                endActiveDrag(recordGuard: false)
            }
            guard event.window === self.window, !isHiddenOrHasHiddenAncestor, maxScrollX > 0.5 else {
                isTrackingDrag = false
                return event
            }
            let pt = convert(event.locationInWindow, from: nil)
            if visibleRect.contains(pt),
               let hit = window?.contentView?.hitTest(event.locationInWindow),
               hit === self || hit.isDescendant(of: self) {
                isTrackingDrag = true
                didExceedDragThreshold = false
                dragStartWindowX = event.locationInWindow.x
                dragStartOriginX = contentView.bounds.origin.x
            } else {
                isTrackingDrag = false
            }
            return event

        case .leftMouseDragged:
            guard isTrackingDrag else { return event }
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                endActiveDrag(recordGuard: false)
                return event
            }
            let dx = event.locationInWindow.x - dragStartWindowX
            if !didExceedDragThreshold && abs(dx) >= 4 {
                didExceedDragThreshold = true
                NSCursor.closedHand.push()
            }
            if didExceedDragThreshold {
                let targetX = min(maxScrollX, max(0, dragStartOriginX - dx))
                contentView.scroll(to: NSPoint(x: targetX, y: 0))
                reflectScrolledClipView(contentView)
                return nil
            }
            return event

        case .leftMouseUp:
            guard isTrackingDrag else { return event }
            endActiveDrag(recordGuard: true)
            return event

        case .rightMouseDown:
            if isTrackingDrag {
                endActiveDrag(recordGuard: false)
            }
            return event

        default:
            return event
        }
    }
}
