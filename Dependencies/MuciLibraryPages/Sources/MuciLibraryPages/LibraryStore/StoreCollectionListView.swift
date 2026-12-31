//
//  StoreCollectionListView.swift
//  kmgccc_player
//
//  The All Playlists, All Albums and All Artists pages of a library
//  (design §8.1 F, G): the shared collection lists in the sort the toolbar
//  chose, v1's rows, covers from the thumbnail store. A row opens its
//  page; a drag reorders the list into its custom order, selection mode
//  moves several rows at once. Playlists shuffle and delete from their
//  menu; albums and artists open their information editor or delete with
//  their songs.
//

import MuciBackgroundWork
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

public struct StoreCollectionListView: View {
    public enum Kind { case playlists, albums, artists }

    let session: StoreLibrarySession
    let browse: LibraryBrowseModel
    let collections: LibraryCollectionsModel
    let kind: Kind

    @Environment(UIStateViewModel.self) private var uiState
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var toolbarTopInset: CGFloat = 0
    @State private var page: StoreCollectionPage?
    @State private var playlistDeletion: PlaylistRow?
    @State private var infoEditor: InfoEditor?
    @State private var collectionDeletion: StoreCollectionDeletion?

    public init(
        session: StoreLibrarySession,
        browse: LibraryBrowseModel,
        collections: LibraryCollectionsModel,
        kind: Kind
    ) {
        self.session = session
        self.browse = browse
        self.collections = collections
        self.kind = kind
    }

    private enum InfoEditor: Identifiable {
        case artist(String), album(String)
        var id: String {
            switch self {
            case .artist(let id): "artist-" + id
            case .album(let id): "album-" + id
            }
        }
    }

    /// A row keyed by its UUID for the reorderable list, with the stored ID.
    private struct Item<Row>: Identifiable {
        let id: UUID
        let key: String
        let row: Row
    }

    private var list: LibraryCollectionsModel.List {
        switch kind {
        case .playlists: .playlists
        case .albums: .albums
        case .artists: .artists
        }
    }

    private var selection: BrowseSelection {
        switch kind {
        case .playlists: .allPlaylists
        case .albums: .allAlbums
        case .artists: .allArtists
        }
    }

    private var itemCount: Int {
        switch kind {
        case .playlists: playlists.count
        case .albums: albums.count
        case .artists: artists.count
        }
    }

    // The toolbar's field filters the list by name.
    private var searchText: String { browse.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var playlists: [PlaylistRow] { matching(collections.playlists.value) { [$0.name, $0.description] } }
    private var albums: [AlbumRow] { matching(collections.albums.value) { [$0.title, $0.artist] } }
    private var artists: [ArtistRow] { matching(collections.artists.value) { [$0.name] } }

    private func matching<Row>(_ rows: [Row]?, _ texts: (Row) -> [String]) -> [Row] {
        let rows = rows ?? [], search = searchText
        return search.isEmpty ? rows : rows.filter { texts($0).contains { $0.lowercased().contains(search) } }
    }

    public var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(
                PlaylistTopChromeInsetReader(topInset: $toolbarTopInset)
                    .allowsHitTesting(false)
            )
            .onAppear {
                collections.show(list, for: .page, orders: browse.collectionOrders)
                let page = StoreCollectionPage(selection: selection)
                page.itemCount = itemCount
                self.page = page
                browse.setActiveCollectionPage(page)
            }
            .onChange(of: browse.collectionOrders) { _, orders in
                collections.show(list, for: .page, orders: orders)
            }
            .onChange(of: orderedIDs) { _, ids in
                page?.itemCount = ids.count
                if ids.isEmpty {
                    page?.multiselect.clear()
                } else if page?.multiselect.isActive == true {
                    page?.multiselect.prune(to: Set(ids))
                }
            }
            .onChange(of: searchText.isEmpty) { page?.multiselect.clear() }
            .onDisappear {
                collections.hide(list, for: .page)
                if let page {
                    page.multiselect.clear()
                    browse.clearActiveCollectionPage(page)
                }
            }
            .sheet(item: $infoEditor) { editor in
                switch editor {
                case .artist(let id):
                    ArtistInfoEditSheet(editor: StoreEntityEditor(session: session), artistID: id)
                        .presentationSizing(.page)
                case .album(let id):
                    AlbumInfoEditSheet(editor: StoreEntityEditor(session: session), albumID: id)
                        .presentationSizing(.page)
                }
            }
            .collectionDeletionConfirmation($collectionDeletion, session: session, uiState: uiState)
            .alert(
                NSLocalizedString("edit.playlist.delete_confirm_title", comment: ""),
                isPresented: Binding(
                    get: { playlistDeletion != nil },
                    set: { if !$0 { playlistDeletion = nil } }
                ),
                presenting: playlistDeletion
            ) { playlist in
                Button(NSLocalizedString("edit.playlist.delete_confirm", comment: ""), role: .destructive) {
                    playlistDeletion = nil
                    let writes = StoreLibraryWrites(session: session, uiState: uiState)
                    Task { await writes.deletePlaylist(playlist.id) }
                }
                Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                    playlistDeletion = nil
                }
            } message: { playlist in
                Text(playlist.deletionNote)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch kind {
        case .playlists:
            if let failure = collections.playlists.failure {
                LibraryLoadFailedView(message: failure) { collections.playlists.refresh() }
            } else {
                scrollList(playlists, key: \.id, row: playlistRow)
            }
        case .albums:
            if let failure = collections.albums.failure {
                LibraryLoadFailedView(message: failure) { collections.albums.refresh() }
            } else {
                scrollList(albums, key: \.id, row: albumRow)
            }
        case .artists:
            if let failure = collections.artists.failure {
                LibraryLoadFailedView(message: failure) { collections.artists.refresh() }
            } else {
                scrollList(artists, key: \.id, row: artistRow)
            }
        }
    }

    /// v1's collection lists: a drag reorders and saves the list's custom
    /// order; in selection mode the selected rows move together.
    private func scrollList<Row, RowView: View>(
        _ rows: [Row],
        key: KeyPath<Row, String>,
        @ViewBuilder row: @escaping (Row, _ isFloating: Bool) -> RowView
    ) -> some View {
        let items = rows.compactMap { row in
            UUID(uuidString: row[keyPath: key]).map { Item(id: $0, key: row[keyPath: key], row: row) }
        }
        let keys = Dictionary(items.map { ($0.id, $0.key) }) { first, _ in first }
        let multiselect = page?.multiselect
        let selection = selection
        return GeometryReader { proxy in
            ScrollView(.vertical) {
                ReorderableMultiselectRowsSection(
                    rows: items,
                    isMultiselectMode: multiselect?.isActive == true,
                    selectedIDs: multiselect?.selectedIDs ?? [],
                    canReorder: true,
                    isSearchFiltering: browse.isSearching,
                    coordinateSpaceName: "storeCollectionReorderSpace",
                    rowCornerRadius: 12,
                    bottomSpacerHeight: Self.bottomSpacerHeight,
                    badgeText: { "\($0)" },
                    rowHeight: { _ in Self.rowHeight },
                    onClearSelection: { multiselect?.clear() },
                    onBeginReorder: { multiselect?.isDragActive = true },
                    onEndReorder: { multiselect?.isDragActive = false },
                    onCommitOrder: { orderedIDs in
                        let ids = orderedIDs.compactMap { keys[$0] }
                        let writes = StoreLibraryWrites(session: session, uiState: uiState)
                        return await writes.saveCollectionOrder(ids, for: selection)
                    },
                    rowContent: { item, _, _ in
                        row(item.row, false)
                    },
                    floatingContent: { item in
                        row(item.row, true)
                    }
                )
                .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                .padding(.top, 16 + toolbarTopInset)
            }
            .contentMargins(.top, toolbarTopInset, for: .scrollIndicators)
            .frame(width: proxy.size.width, height: proxy.size.height + toolbarTopInset, alignment: .topLeading)
            .modifier(
                ScrollEdgeFadeTrackingMask(
                    topFadeHeight: 32,
                    bottomFadeHeight: 32,
                    topChromeInset: toolbarTopInset
                )
            )
            .offset(y: -toolbarTopInset)
        }
    }

    private static let rowHeight: CGFloat = 76
    private static let bottomSpacerHeight: CGFloat = 120

    /// A click opens the row's page, or picks it in selection mode (v1
    /// `handleRowTap`).
    private func tap(_ key: String, open: () -> Void) {
        guard let page, let id = UUID(uuidString: key) else { return open() }
        if LibraryRowInput.selectionModifiersHeld {
            page.multiselect.updateModifiers(held: true, isAllowed: page.itemCount > 0)
        }
        if page.multiselect.isActive {
            page.multiselect.tap(id, extendingRange: LibraryRowInput.isShiftPressed, orderedIDs: orderedIDs)
        } else {
            open()
        }
    }

    private var orderedIDs: [UUID] {
        let keys: [String] = switch kind {
        case .playlists: playlists.map(\.id)
        case .albums: albums.map(\.id)
        case .artists: artists.map(\.id)
        }
        return keys.compactMap(UUID.init(uuidString:))
    }

    private func playlistRow(_ playlist: PlaylistRow, isFloating: Bool) -> some View {
        let palette = themeStore.appForegroundPalette
        return StorePlaylistListRow(
            playlist: playlist,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            metaColor: palette.tertiaryColor,
            enableSecondaryInteractions: !isFloating,
            onOpen: { tap(playlist.id) { browse.push(.playlist(playlist.id)) } },
            onPlay: { shuffle(playlist) },
            onDelete: playlist.server?.isEditable == false ? nil : { playlistDeletion = playlist }
        )
        .libraryTrackDropTarget(.playlist(playlist.id), cornerRadius: 12, sinkAnchor: .center)
    }

    /// v1 names this queue after the All Playlists page.
    private func shuffle(_ playlist: PlaylistRow) {
        Task {
            do {
                try await StoreTrackListPage.shuffle(.playlist(playlist.id),
                                                     source: .librarySelection("all-playlists-\(playlist.id)"),
                                                     session: session, playback: .session(session))
            } catch {
                Log.error("[StoreCollectionList] shuffle failed: \(error)", category: .audio)
            }
        }
    }

    private func albumRow(_ album: AlbumRow, isFloating: Bool) -> some View {
        let palette = themeStore.appForegroundPalette
        return StoreAlbumListRow(
            album: album,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            metaColor: palette.tertiaryColor,
            enableSecondaryInteractions: !isFloating,
            onOpen: { tap(album.id) { browse.push(.album(album.id)) } },
            onEdit: { infoEditor = .album(album.id) },
            onDelete: { collectionDeletion = .init(kind: .album, id: album.id, name: album.title, trackCount: album.trackCount) }
        )
        .libraryTrackDropTarget(.album(album.id), cornerRadius: 12)
    }

    private func artistRow(_ artist: ArtistRow, isFloating: Bool) -> some View {
        let palette = themeStore.appForegroundPalette
        return StoreArtistListRow(
            artist: artist,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            enableSecondaryInteractions: !isFloating,
            onOpen: { tap(artist.id) { browse.push(.artist(artist.id)) } },
            onEdit: { infoEditor = .artist(artist.id) },
            onDelete: { collectionDeletion = .init(kind: .artist, id: artist.id, name: artist.name, trackCount: artist.trackCount) }
        )
        .libraryTrackDropTarget(.artist(artist.id), cornerRadius: 12)
    }
}

extension PlaylistRow {
    /// What deleting it does, for the confirmation.
    public var deletionNote: String {
        guard let server else { return NSLocalizedString("edit.playlist.delete_desc", comment: "") }
        return "“\(server.name)”上的播放列表将一并删除，歌曲保留。"
    }
}

/// A playlist row; the cover comes from the thumbnail store. A playlist
/// without one keeps the placeholder until its cover is drawn.
private struct StorePlaylistListRow: View {
    let playlist: PlaylistRow
    let titleColor: Color
    let subtitleColor: Color
    let metaColor: Color
    let enableSecondaryInteractions: Bool
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onDelete: (() -> Void)?

    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?
    @Environment(\.storeLibrarySession) private var session

    var body: some View {
        PlaylistListRow(
            name: playlist.name,
            description: playlist.description,
            trackCount: playlist.trackCount,
            durationSeconds: Double(playlist.durationMs) / 1000,
            serverName: playlist.server?.name,
            artworkIdentity: playlist.artworkHash ?? "none:\(playlist.id)",
            loadArtwork: { [hash = playlist.artworkHash, thumbnails] in
                guard let hash else { return nil }
                return await thumbnails?.image(for: hash, pixelSize: AlbumListRow.artworkPixelSide)
            },
            titleColor: titleColor,
            subtitleColor: subtitleColor,
            metaColor: metaColor,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            onPlay: onPlay,
            onDelete: onDelete
        )
        .onChange(of: playlist.artworkHash == nil && playlist.trackCount > 0, initial: true) { _, lacksCover in
            if lacksCover { session?.work?.artwork.covers.request([playlist.id], priority: .userRequested) }
        }
    }
}

/// An album row; the cover comes from the thumbnail store.
private struct StoreAlbumListRow: View {
    let album: AlbumRow
    let titleColor: Color
    let subtitleColor: Color
    let metaColor: Color
    let enableSecondaryInteractions: Bool
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?

    var body: some View {
        AlbumListRow(
            title: album.title,
            artist: album.artist,
            trackCount: album.trackCount,
            year: album.year,
            artworkIdentity: album.artworkHash ?? "none:\(album.id)",
            loadArtwork: { [hash = album.artworkHash, thumbnails] in
                guard let hash else { return nil }
                return await thumbnails?.image(for: hash, pixelSize: AlbumListRow.artworkPixelSide)
            },
            titleColor: titleColor,
            subtitleColor: subtitleColor,
            metaColor: metaColor,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            onEdit: onEdit,
            onDelete: onDelete
        )
    }
}

/// An artist row: its cover from the thumbnail store, or a drawn one.
private struct StoreArtistListRow: View {
    let artist: ArtistRow
    let titleColor: Color
    let subtitleColor: Color
    let enableSecondaryInteractions: Bool
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?

    var body: some View {
        ArtistListRow(
            name: artist.name,
            trackCount: artist.trackCount,
            albumCount: artist.albumCount,
            artworkIdentity: artworkIdentity,
            loadArtwork: { [artist, thumbnails] in
                if let hash = artist.artworkHash {
                    return await thumbnails?.image(for: hash, pixelSize: ArtistListRow.artworkPixelSide)
                }
                return await ArtistArtworkGenerator.shared.placeholder(
                    artistName: artist.name, cover: artist.placeholderArtwork,
                    pixelSide: ArtistListRow.artworkPixelSide)
            },
            titleColor: titleColor,
            subtitleColor: subtitleColor,
            enableSecondaryInteractions: enableSecondaryInteractions,
            onOpen: onOpen,
            onEdit: onEdit,
            onDelete: onDelete
        )
    }

    private var artworkIdentity: String {
        if let hash = artist.artworkHash { return "thumb:\(hash)" }
        return "drawn:\(artist.name):\(artist.placeholderArtwork?.hash ?? "")"
    }
}
