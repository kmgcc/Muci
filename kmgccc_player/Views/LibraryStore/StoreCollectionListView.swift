//
//  StoreCollectionListView.swift
//  kmgccc_player
//
//  The All Playlists, All Albums and All Artists pages of a v2 library
//  (design §8.1 F, G): the shared collection lists in the sort the toolbar
//  chose, v1's rows, covers from the thumbnail store. A row opens its
//  page; a playlist's menu also shuffles it. Reorder, multiselect, editing
//  and deleting return with the v2 edit commands.
//

import MuciLibraryStore
import SwiftUI

struct StoreCollectionListView: View {
    enum Kind { case playlists, albums, artists }

    let session: StoreLibrarySession
    let browse: LibraryBrowseModel
    let collections: LibraryCollectionsModel
    let kind: Kind

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var toolbarTopInset: CGFloat = 0

    private var list: LibraryCollectionsModel.List {
        switch kind {
        case .playlists: .playlists
        case .albums: .albums
        case .artists: .artists
        }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(
                PlaylistTopChromeInsetReader(topInset: $toolbarTopInset)
                    .allowsHitTesting(false)
            )
            .onAppear { collections.show(list, for: .page, orders: browse.collectionOrders) }
            .onChange(of: browse.collectionOrders) { _, orders in
                collections.show(list, for: .page, orders: orders)
            }
            .onDisappear { collections.hide(list, for: .page) }
    }

    @ViewBuilder
    private var content: some View {
        switch kind {
        case .playlists:
            if let failure = collections.playlists.failure {
                LibraryLoadFailedView(message: failure) { collections.playlists.refresh() }
            } else {
                scrollList(collections.playlists.value ?? [], row: playlistRow)
            }
        case .albums:
            if let failure = collections.albums.failure {
                LibraryLoadFailedView(message: failure) { collections.albums.refresh() }
            } else {
                scrollList(collections.albums.value ?? [], row: albumRow)
            }
        case .artists:
            if let failure = collections.artists.failure {
                LibraryLoadFailedView(message: failure) { collections.artists.refresh() }
            } else {
                scrollList(collections.artists.value ?? [], row: artistRow)
            }
        }
    }

    private func scrollList<Row: Identifiable, RowView: View>(
        _ rows: [Row],
        @ViewBuilder row: @escaping (Row) -> RowView
    ) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { item in
                        row(item)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: Self.rowHeight, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    Color.clear.frame(height: Self.bottomSpacerHeight)
                }
                .padding(.horizontal, Constants.Layout.listHorizontalPadding)
                .padding(.top, 16 + toolbarTopInset)
            }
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

    private func playlistRow(_ playlist: PlaylistRow) -> some View {
        let palette = themeStore.appForegroundPalette
        return StorePlaylistListRow(
            playlist: playlist,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            metaColor: palette.tertiaryColor,
            onOpen: { browse.push(.playlist(playlist.id)) },
            onPlay: { shuffle(playlist) }
        )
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

    private func albumRow(_ album: AlbumRow) -> some View {
        let palette = themeStore.appForegroundPalette
        return StoreAlbumListRow(
            album: album,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            metaColor: palette.tertiaryColor,
            onOpen: { browse.push(.album(album.id)) }
        )
    }

    private func artistRow(_ artist: ArtistRow) -> some View {
        let palette = themeStore.appForegroundPalette
        return StoreArtistListRow(
            artist: artist,
            titleColor: palette.primaryColor,
            subtitleColor: palette.secondaryColor,
            onOpen: { browse.push(.artist(artist.id)) }
        )
    }
}

/// A playlist row; the cover comes from the thumbnail store. A playlist
/// without one keeps the placeholder until its cover is generated (4e).
private struct StorePlaylistListRow: View {
    let playlist: PlaylistRow
    let titleColor: Color
    let subtitleColor: Color
    let metaColor: Color
    let onOpen: () -> Void
    let onPlay: () -> Void

    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?

    var body: some View {
        PlaylistListRow(
            name: playlist.name,
            description: playlist.description,
            trackCount: playlist.trackCount,
            durationSeconds: Double(playlist.durationMs) / 1000,
            artworkIdentity: playlist.artworkHash ?? "none:\(playlist.id)",
            loadArtwork: { [hash = playlist.artworkHash, thumbnails] in
                guard let hash else { return nil }
                return await thumbnails?.image(for: hash, pixelSize: AlbumListRow.artworkPixelSide)
            },
            titleColor: titleColor,
            subtitleColor: subtitleColor,
            metaColor: metaColor,
            onOpen: onOpen,
            onPlay: onPlay
        )
    }
}

/// An album row; the cover comes from the thumbnail store.
private struct StoreAlbumListRow: View {
    let album: AlbumRow
    let titleColor: Color
    let subtitleColor: Color
    let metaColor: Color
    let onOpen: () -> Void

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
            onOpen: onOpen
        )
    }
}

/// An artist row: its cover from the thumbnail store, or a drawn one.
private struct StoreArtistListRow: View {
    let artist: ArtistRow
    let titleColor: Color
    let subtitleColor: Color
    let onOpen: () -> Void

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
            onOpen: onOpen
        )
    }

    private var artworkIdentity: String {
        if let hash = artist.artworkHash { return "thumb:\(hash)" }
        return "drawn:\(artist.name):\(artist.placeholderArtwork?.hash ?? "")"
    }
}
