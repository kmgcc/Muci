//
//  StoreLibraryPanes.swift
//  kmgccc_player
//
//  Main-window panes for a v2 library session (phase 4a).
//

import MuciLibraryStore
import SwiftUI

struct StoreLibrarySidebarPane: View {
    let session: StoreLibrarySession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(session.info?.displayName ?? "资料库")
                .font(.headline)
            Text(session.info?.mode == "managed" ? "托管资料库" : "原位资料库")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Shows the page the browse model selects; Home is drawn by the
/// window's full-window host.
struct StoreLibraryContentPane: View {
    let session: StoreLibrarySession

    var body: some View {
        Group {
            if let browse = session.browse, let collections = session.collections {
                page(browse: browse, collections: collections)
                    .onChange(of: browse.selection == .home, initial: true) { _, isHome in
                        HomeWindowLayoutState.shared.setHomeMode(isHome)
                    }
            } else {
                Color.clear
            }
        }
        .storeLibraryEnvironment(session)
    }

    @ViewBuilder
    private func page(browse: LibraryBrowseModel, collections: LibraryCollectionsModel) -> some View {
        switch browse.selection {
        case .allSongs, .playlist, .album, .artist:
            StoreTrackListView(session: session, browse: browse, selection: browse.selection)
        case .allAlbums:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .albums)
        case .allArtists:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .artists)
        case .allPlaylists:
            StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .playlists)
        case .folders:
            StoreFolderView(session: session, browse: browse)
        case .home:
            // Home lives in the window's full-window host below; hits and
            // scrolls fall through to it.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }
}
