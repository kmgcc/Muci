//
//  StoreTrackListView.swift
//  kmgccc_player
//
//  A library's track list page: All Songs, and playlist, album and
//  artist pages with their header on top. The rows are the
//  library's shared row view in the shared AppKit table; only the visible
//  ones are read.
//

import MotionKit
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

public struct StoreTrackListView: View {
    let session: StoreLibrarySession
    let browse: LibraryBrowseModel
    let selection: BrowseSelection

    @State private var page: StoreTrackListPage?
    @State private var header = LiveQueryModel<StoreDetailHeader?>()
    @State private var headerSelection: BrowseSelection?
    @State private var scrollFadeTopChromeInset: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var rowsTop: CGFloat = 0
    @State private var editRequest: TrackEditRequest?
    @State private var deletionRequest: TrackDeletionConfirmationRequest?
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(\.libraryTrackActions) private var trackActions

    public init(session: StoreLibrarySession, browse: LibraryBrowseModel, selection: BrowseSelection) {
        self.session = session
        self.browse = browse
        self.selection = selection
    }

    private struct PageKey: Hashable {
        let generation: UInt64
        let selection: BrowseSelection
    }

    public var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(
                PlaylistTopChromeInsetReader(topInset: $scrollFadeTopChromeInset)
                    .allowsHitTesting(false)
            )
            .frame(minWidth: 320)
            .dismissTextEditingOnOutsideClick()
            .task(id: PageKey(generation: session.generation, selection: selection)) {
                page?.stop()
                let page = StoreTrackListPage(session: session, selection: selection, playback: .session(session))
                self.page = page
                page?.show(order: order)
                page?.search(browse.searchText)
                if let page { browse.setActiveTrackPage(page) }
                if hasHeader {
                    browse.header.begin(selection)
                    headerSelection = selection
                    header.stop()
                    header.start(session: session, selection: selection)
                } else {
                    headerSelection = nil
                    header.stop()
                }
            }
            .onChange(of: header.value) { _, newValue in
                guard hasHeader, headerSelection == selection, browse.selection == selection,
                      case .some(nil) = newValue else { return }
                browse.forget([selection])
            }
            .onChange(of: page?.ids) { _, newIDs in
                guard let page, newIDs != nil, page.multiselect.isActive else { return }
                page.multiselect.prune(to: Set(page.orderedUUIDs))
            }
            .onChange(of: browse.trackOrder) {
                page?.show(order: order)
            }
            .onChange(of: browse.searchText) { _, text in
                page?.search(text)
            }
            .sheet(item: $editRequest, onDismiss: { page?.multiselect.clear() }) { request in
                if request.ids.count == 1, let editor = trackActions.editor {
                    editor(request.ids[0])
                } else if let editor = trackActions.batchEditor {
                    editor(request.ids)
                }
            }
            .trackDeletionConfirmation(item: $deletionRequest) { ids in
                page?.multiselect.clear()
                Task { await trackActions.delete?(ids) }
            }
            .onDisappear {
                if let page { browse.clearActiveTrackPage(page) }
                page?.stop()
                page = nil
                headerSelection = nil
                header.stop()
                browse.header.end(selection)
            }
            .onChange(of: selection) { previous, _ in browse.header.end(previous) }
    }

    /// Home has no sort choice of its own: its search starts from the
    /// newest songs.
    private var order: TrackOrder? {
        selection == .home ? TrackOrder(sort: .importedAt, ascending: false) : browse.trackOrder
    }

    private var hasHeader: Bool {
        switch selection {
        case .playlist, .album, .artist: true
        default: false
        }
    }

    @ViewBuilder
    private var content: some View {
        if let page, let failure = page.failure {
            LibraryLoadFailedView(message: failure) {
                page.list.ids.refresh()
                page.summary.refresh()
            }
        } else if let page, let ids = page.ids {
            if hasHeader, case .some(nil) = header.value {
                PlaylistDetailSkeletonView(showHeader: hasHeader)
            } else if ids.isEmpty, page.isSearching, page.moreIDs.isEmpty, !hasHeader {
                noResultsView(page.searchText)
            } else if ids.isEmpty, !page.isSearching, !hasHeader {
                LibraryNoSongsView(onImport: session.importer.map { importer in
                    { Task { await importer.importFromPicker() } }
                })
            } else {
                trackList(page: page, ids: ids)
            }
        } else {
            PlaylistDetailSkeletonView(showHeader: hasHeader)
        }
    }

    private func noResultsView(_ text: String) -> some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "magnifyingglass")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)

            Text("library.no_results")
                .font(.title3)
                .foregroundStyle(.secondary)

            Text(String(format: NSLocalizedString("library.no_matches", comment: ""), text))
                .font(.subheadline)
                .foregroundStyle(.tertiary)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noResultsSection: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text("library.no_results")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity)
    }

    private func trackList(page: StoreTrackListPage, ids: [String]) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    if hasHeader {
                        Color.clear
                            .frame(height: 0)
                            .background(DetailScrollOffsetSensor { offset in
                                browse.header.halo.updateScroll(offset: offset, viewportHeight: proxy.size.height)
                            })
                            .allowsHitTesting(false)
                    }
                    if hasHeader, let value = header.value ?? nil {
                        StoreDetailHeaderView(
                            header: value,
                            appearance: browse.header,
                            canPlay: (page.summary.value?.count ?? 0) > 0,
                            onPlay: { playAll(page) },
                            onOpenArtist: { artists in
                                LibraryNavigator(session: session, uiState: uiState).showArtist(among: artists)
                            },
                            selection: selection
                        )
                        Spacer().frame(height: 12)
                    }
                    if page.isSearching, page.matches?.isPartial == true {
                        Text("正在建立搜索索引，暂时只按歌名、歌手和专辑查找")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                            .padding(.bottom, 8)
                            .transaction { $0.animation = nil }
                    }
                    // Selecting is for the list's own songs.
                    let more = page.multiselect.isActive ? [] : page.moreIDs
                    if ids.isEmpty, page.isSearching {
                        if more.isEmpty {
                            noResultsSection
                                .transaction { $0.animation = nil }
                        }
                    } else {
                        StoreTrackRows(page: page, ids: ids, onEdit: { editRequest = TrackEditRequest(ids: $0) },
                                       onDelete: { deletionRequest = $0 }, endsList: more.isEmpty)
                            .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.contentSpace)).minY } action: {
                                rowsTop = $0
                            }
                            .transaction { transaction in
                                // The rows below a drag have to travel to their new
                                // places. Suppress scroll-driven layout animation at
                                // every other time, including the cleanup after the drag.
                                if !(page.multiselect.isActive && page.multiselect.isDragActive) {
                                    transaction.animation = nil
                                }
                            }
                    }
                    if !more.isEmpty {
                        Text("更多结果")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                            .padding(.top, 20)
                            .padding(.bottom, 6)
                            .transaction { $0.animation = nil }
                        StoreTrackRows(page: page, ids: more, isMore: true, onEdit: { editRequest = TrackEditRequest(ids: $0) },
                                       onDelete: { deletionRequest = $0 })
                            .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                            .transaction { $0.animation = nil }
                    }
                }
                .padding(.top, contentTopPadding + scrollFadeTopChromeInset)
                .padding(.bottom, listBottomPadding)
                .coordinateSpace(name: Self.contentSpace)
            }
            .scrollPosition($scrollPosition)
            .onChange(of: browse.revealRequest, initial: true) { _, request in
                reveal(request, ids: ids, viewport: proxy.size.height)
            }
            .contentMargins(.top, scrollFadeTopChromeInset, for: .scrollIndicators)
            .frame(width: proxy.size.width, height: proxy.size.height + scrollFadeTopChromeInset, alignment: .topLeading)
            .modifier(
                ScrollEdgeFadeTrackingMask(
                    topFadeHeight: fadeHeight,
                    bottomFadeHeight: fadeHeight,
                    topChromeInset: scrollFadeTopChromeInset
                )
            )
            .coordinateSpace(name: DetailScrollSpace.name)
            .offset(y: -scrollFadeTopChromeInset)
        }
        .id(PageKey(generation: session.generation, selection: selection))
    }

    private nonisolated static let contentSpace = "StoreTrackListContent"

    /// Centres the requested song in the viewport.
    private func reveal(_ request: LibraryBrowseModel.RevealRequest?, ids: [String], viewport: CGFloat) {
        guard let request, request.selection == selection else { return }
        browse.finishReveal(request)
        guard let page, let index = ids.firstIndex(of: request.trackID) else { return }
        let above = ids[..<index].reduce(0) { $0 + page.rowHeight($1) }
        let y = rowsTop + above - (viewport - page.rowHeight(request.trackID)) / 2
        withAnimation(.smooth) { scrollPosition.scrollTo(y: max(0, y)) }
    }

    private func playAll(_ page: StoreTrackListPage) {
        Task {
            do {
                try await page.playAll()
            } catch {
                Log.error("[StoreTrackList] play all failed: \(error)", category: .audio)
            }
        }
    }

    private var contentTopPadding: CGFloat { 16 }
    private var listBottomPadding: CGFloat { 16 }
    private var fadeHeight: CGFloat { 32 }
}

/// The editor sheet's tracks: one from a row's menu, several from a selection.
struct TrackEditRequest: Identifiable {
    let id = UUID()
    let ids: [UUID]
}

/// What makes the table reload: another list or a new ID list.
private struct StoreTrackRowsData: Equatable {
    let selection: BrowseSelection
    let order: TrackOrder?
    let seq: Int64
    let count: Int
    let matchesRevision: Int
}

/// What makes visible rows rebuild in place.
private struct StoreTrackRowsPresentation: Equatable {
    let rowsRevision: Int
    /// Album pages: the catalog numbers arrived or changed.
    let trackNumbersSeq: Int64
    let currentTrackID: UUID?
    let trackDragActive: Bool
    let colorScheme: ColorScheme
    let accentColor: Color
    let primaryColor: Color
    let secondaryColor: Color
    let tertiaryColor: Color
    let artworkTintMode: AppSettings.ArtworkTintMode
    /// The library has songs of servers.
    let marksDownloads: Bool
    let showsAudioQuality: Bool
}

/// A row of the selection list, named by its track.
private struct StoreTrackRowItem: Identifiable {
    let id: UUID
}

/// The rows: the shared AppKit table, or in selection mode the shared
/// multiselect list, which also reorders lists that keep a custom order
///.
private struct StoreTrackRows: View {
    let page: StoreTrackListPage
    let ids: [String]
    /// 「更多结果」: songs from outside the list.
    var isMore = false
    let onEdit: ([UUID]) -> Void
    let onDelete: (TrackDeletionConfirmationRequest) -> Void
    var endsList = true

    @Environment(\.storeLibrarySession) private var session
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(PlayerViewModel.self) private var playerVM
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy

    private var bottomSpacerHeight: CGFloat { endsList ? 160 : 0 }

    var body: some View {
        let palette = themeStore.appForegroundPalette
        let presentation = StoreTrackRowsPresentation(
            rowsRevision: page.list.rowsRevision,
            trackNumbersSeq: page.trackNumbers?.seq ?? -1,
            currentTrackID: playerVM.currentTrack?.id,
            trackDragActive: page.multiselect.isDragActive,
            colorScheme: themeStore.colorScheme,
            accentColor: themeStore.accentColor,
            primaryColor: palette.primaryColor,
            secondaryColor: palette.secondaryColor,
            tertiaryColor: palette.tertiaryColor,
            artworkTintMode: settings.artworkTintMode,
            marksDownloads: session?.servers?.states.isEmpty == false,
            showsAudioQuality: settings.trackAudioQualityVisible
        )
        Group {
            if page.multiselect.isActive, !isMore {
                selectionRows(presentation: presentation)
                    .transition(.identity)
            } else {
                tableRows(presentation: presentation)
                    .transition(.identity)
            }
        }
        .animation(nil, value: page.multiselect.isActive)
    }

    private func tableRows(presentation: StoreTrackRowsPresentation) -> some View {
        TrackRowsTable(
            rowCount: ids.count,
            dataRevision: StoreTrackRowsData(selection: page.selection, order: page.order,
                                             seq: page.list.ids.seq, count: ids.count,
                                             matchesRevision: page.matchesRevision),
            presentation: presentation,
            holdsUpdates: presentation.trackDragActive,
            rowID: { AnyHashable(ids[$0]) },
            rowHeight: { page.rowHeight(ids[$0]) },
            rowContent: { index in
                row(ids[index], at: index, isSelected: false, continuity: .isolated, presentation: presentation)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: page.rowHeight(ids[index]), alignment: .leading)
            },
            onRowPrepared: { page.prepareRows(around: $0, in: ids) }
        )
        .frame(maxWidth: .infinity)
        .frame(height: page.rowsHeight(ids) + bottomSpacerHeight, alignment: .top)
    }

    private func selectionRows(presentation: StoreTrackRowsPresentation) -> some View {
        let ordered = page.orderedUUIDs
        let indices = Dictionary(ordered.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        return ReorderableMultiselectRowsSection(
            rows: ordered.map(StoreTrackRowItem.init),
            isMultiselectMode: true,
            selectedIDs: page.multiselect.selectedIDs,
            canReorder: page.canReorder && page.playlistID.map(trackActions.canEdit(playlist:)) ?? true,
            trackDragPayload: { dragged in
                LibraryTrackDragPayload(sessionID: trackActions.dragSessionID,
                                        sourceSelectionIdentity: page.selection.queueIdentity, trackIDs: dragged)
            },
            isSearchFiltering: page.isSearching,
            coordinateSpaceName: "storeTrackReorderSpace",
            rowCornerRadius: Constants.Layout.TrackRow.cornerRadius,
            bottomSpacerHeight: bottomSpacerHeight,
            badgeText: { "\($0)" },
            rowHeight: { page.rowHeight($0.id.uuidString) },
            onClearSelection: { page.multiselect.clear() },
            onBeginReorder: { page.multiselect.isDragActive = true },
            onEndReorder: { page.multiselect.isDragActive = false },
            onCommitOrder: { orderedIDs in
                guard let session else { return false }
                let selection = page.selection
                let writes = StoreLibraryWrites(session: session, uiState: uiState)
                return await writes.saveCustomOrder(orderedIDs.map(\.uuidString), for: selection)
            },
            rowContent: { item, isSelected, continuity in
                let index = indices[item.id] ?? 0
                row(item.id.uuidString, at: index, isSelected: isSelected, continuity: continuity, presentation: presentation)
                    .onAppear { page.prepareRows(around: index) }
            },
            floatingContent: { item in
                floatingCard(item.id.uuidString, at: indices[item.id] ?? 0, presentation: presentation)
            }
        )
    }

    @ViewBuilder
    private func row(_ id: String, at index: Int, isSelected: Bool, continuity: TrackRowSelectionContinuity,
                     presentation: StoreTrackRowsPresentation) -> some View {
        Group {
            if let model = page.row(id) {
                TrackRowView(
                    model: model,
                    isPlaying: presentation.currentTrackID == model.id,
                    isSelected: isSelected,
                    selectionContinuity: continuity,
                    showsSelectionBackground: false,
                    leadingIndexText: isMore ? nil : page.leadingIndexText(for: id, at: index),
                    showsArtwork: isMore || page.showsArtwork,
                    downloads: presentation.marksDownloads ? session?.downloads : nil,
                    showsAudioQuality: presentation.showsAudioQuality,
                    onTap: { extending in tap(model.id, extending: extending) },
                    onLyricSnippetTap: model.lyricSnippetStartTime.map { time in { play(from: id, at: time) } },
                    rowPrimaryColor: presentation.primaryColor,
                    rowSecondaryColor: presentation.secondaryColor,
                    rowTertiaryColor: presentation.tertiaryColor,
                    artworkTintMode: presentation.artworkTintMode,
                    rowColorScheme: presentation.colorScheme
                ) {
                    menu(for: model)
                }
                .equatable()
                .libraryTrackDrag(
                    isEnabled: !page.multiselect.isActive,
                    title: model.title,
                    onSessionChanged: { page.multiselect.isDragActive = $0 },
                    onSinkDropCompleted: { page.multiselect.clear() },
                    previewContent: AnyView(floatingCard(id, at: index, presentation: presentation)),
                    previewHeight: page.rowHeight(id),
                    cards: { dragged in dragged.compactMap { page.row($0.uuidString) } }
                ) {
                    LibraryTrackDragPayload(
                        sessionID: trackActions.dragSessionID,
                        sourceSelectionIdentity: isMore ? "search" : page.selection.queueIdentity,
                        trackIDs: isMore ? [model.id] : LibraryTrackDragPayload.draggedIDs(
                            startingAt: model.id, selectedIDs: page.multiselect.selectedIDs, orderedIDs: page.orderedUUIDs)
                    )
                }
            } else {
                Color.clear
            }
        }
        // Each cell is its own hosting root.
        .modifier(StoreHostedRowEnvironment(session: session, actions: trackActions, uiState: uiState,
                                            presentation: presentation, motionTokens: motionTokens, motionPolicy: motionPolicy))
    }

    private func floatingCard(_ id: String, at index: Int, presentation: StoreTrackRowsPresentation) -> some View {
        Group {
            if let model = page.row(id) {
                TrackRowView(
                    model: model,
                    isPlaying: presentation.currentTrackID == model.id,
                    isSelected: true,
                    enableSecondaryInteractions: false,
                    leadingIndexText: isMore ? nil : page.leadingIndexText(for: id, at: index),
                    showsArtwork: isMore || page.showsArtwork,
                    downloads: presentation.marksDownloads ? session?.downloads : nil,
                    showsAudioQuality: presentation.showsAudioQuality,
                    onTap: { _ in },
                    rowPrimaryColor: presentation.primaryColor,
                    rowSecondaryColor: presentation.secondaryColor,
                    rowTertiaryColor: presentation.tertiaryColor,
                    artworkTintMode: presentation.artworkTintMode,
                    rowColorScheme: presentation.colorScheme
                ) {
                    EmptyView()
                }
                .equatable()
            } else {
                Color.clear
            }
        }
        .modifier(StoreHostedRowEnvironment(session: session, actions: trackActions, uiState: uiState,
                                            presentation: presentation, motionTokens: motionTokens, motionPolicy: motionPolicy))
    }

    // MARK: Menus

    private var removeFromCurrentPlaylist: ((UUID) -> Void)? {
        guard !isMore, let playlistID = page.playlistID, trackActions.canEdit(playlist: playlistID),
              let remove = trackActions.removeFromPlaylist else { return nil }
        return { id in
            Task<Void, Never> { await remove([id], playlistID) }
        }
    }

    @ViewBuilder
    private func menu(for model: TrackRowModel) -> some View {
        if !isMore, page.multiselect.isActive, page.multiselect.selectedIDs.contains(model.id) {
            selectionMenu
        } else {
            TrackActionMenuContent(
                subject: TrackMenuSubject(id: model.id, isPlayable: !model.isMissing,
                                          canRelocate: page.list.row(model.id.uuidString)?.canRelocate == true,
                                          isOnServer: page.list.row(model.id.uuidString)?.isOnServer,
                                          hasVersions: page.list.row(model.id.uuidString)?.hasVersions, artist: model.artist),
                canSelectMultiple: !page.isSearching,
                selectedPlaylistID: isMore ? nil : page.playlistID,
                onSelectMultiple: { page.multiselect.begin(at: model.id) },
                onPlay: { play(from: model.id.uuidString) },
                onPlayNext: playbackCoordinator.canInsertTracksAfterCurrent ? { playNext([model.id]); return 0 } : nil,
                onEditTrack: { onEdit([$0]) },
                onDeleteFromLibraryRequest: { onDelete(TrackDeletionConfirmationRequest(trackIDs: [$0], title: model.title)) },
                onRemoveFromCurrentPlaylist: removeFromCurrentPlaylist,
                showsDeleteFromLibrary: trackActions.delete != nil
            )
        }
    }

    @ViewBuilder
    private var selectionMenu: some View {
        let selected = page.multiselect.selected(in: page.orderedUUIDs)
        Text("已选择 \(selected.count) 首歌曲")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)

        Divider()

        if playbackCoordinator.canInsertTracksAfterCurrent {
            Button {
                playNext(selected)
                page.multiselect.clear()
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Divider()
        }

        DownloadMenuItems(downloads: trackActions.downloads, subject: .tracks(selected.map(\.uuidString)))

        if trackActions.batchEditor != nil {
            Button {
                onEdit(selected)
            } label: {
                Label("批量编辑歌曲信息…", systemImage: "square.stack.3d.forward.dottedline")
            }

            Divider()
        }

        if let addToPlaylist = trackActions.addToPlaylist {
            Menu {
                ForEach(trackActions.playlists()) { playlist in
                    if playlist.id != page.playlistID {
                        Button {
                            finish { await addToPlaylist(selected, playlist) }
                        } label: {
                            Label(playlist.name, systemImage: "music.note.list")
                        }
                    }
                }
                if let addToNewPlaylist = trackActions.addToNewPlaylist {
                    Divider()
                    Button {
                        finish { await addToNewPlaylist(selected) }
                    } label: {
                        Label("新建播放列表", systemImage: "plus")
                    }
                }
            } label: {
                Label("添加到播放列表...", systemImage: "plus.circle")
            }
        }

        if let moveToFolder = trackActions.moveToFolder, trackActions.canMoveToFolder(selected) {
            Button {
                finish { await moveToFolder(selected) }
            } label: {
                Label("移到音乐文件夹", systemImage: "folder")
            }
        }

        if let playlistID = page.playlistID, trackActions.canEdit(playlist: playlistID), let remove = trackActions.removeFromPlaylist {
            Button {
                finish { await remove(selected, playlistID) }
            } label: {
                Label("从当前播放列表移除", systemImage: "minus.circle")
            }
        }

        if trackActions.delete != nil {
            Divider()

            Button(role: .destructive) {
                onDelete(TrackDeletionConfirmationRequest(
                    trackIDs: selected, title: selected.first.flatMap { page.row($0.uuidString)?.title } ?? ""))
            } label: {
                Label("从资料库删除", systemImage: "trash")
            }
        }
    }

    // MARK: Actions

    private func tap(_ id: UUID, extending: Bool) {
        if isMore {
            play(from: id.uuidString)
            return
        }
        if LibraryRowInput.selectionModifiersHeld {
            page.multiselect.updateModifiers(held: true, isAllowed: !ids.isEmpty)
        }
        if page.multiselect.isActive {
            page.multiselect.tap(id, extendingRange: extending, orderedIDs: page.orderedUUIDs)
        } else {
            play(from: id.uuidString)
        }
    }

    /// Runs a selection action, then leaves selection mode.
    private func finish(_ action: @escaping () async -> Void) {
        Task {
            await action()
            page.multiselect.clear()
        }
    }

    private func play(from id: String, at time: Double? = nil) {
        Task {
            do {
                if isMore {
                    try await page.playMore(from: id, at: time)
                } else {
                    try await page.play(from: id, at: time)
                }
            } catch {
                Log.error("[StoreTrackList] play failed: \(error)", category: .audio)
            }
        }
    }

    private func playNext(_ ids: [UUID]) {
        Task {
            do {
                if try await page.playNext(ids) > 0 { uiState.showSidebarNotice("已加入下一首") }
            } catch {
                Log.error("[StoreTrackList] play next failed: \(error)", category: .audio)
            }
        }
    }
}

private struct StoreHostedRowEnvironment: ViewModifier {
    let session: StoreLibrarySession?
    let actions: LibraryTrackActions
    let uiState: UIStateViewModel
    let presentation: StoreTrackRowsPresentation
    let motionTokens: MotionTokens
    let motionPolicy: MotionPolicy

    func body(content: Content) -> some View {
        Group {
            if let session {
                content.storeLibraryEnvironment(session)
            } else {
                content
            }
        }
        .environment(\.libraryTrackActions, actions)
        .environment(uiState)
        .environment(\.libraryPresentedAccentColor, presentation.accentColor)
        .tint(presentation.accentColor)
        .accentColor(presentation.accentColor)
        .environment(\.colorScheme, presentation.colorScheme)
        .environment(\.motionTokens, motionTokens)
        .environment(\.motionPolicy, motionPolicy)
    }
}
