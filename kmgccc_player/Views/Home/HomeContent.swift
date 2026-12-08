//
//  HomeContent.swift
//  kmgccc_player
//
//  What the Home sections show and what they do, apart from where the
//  library lives. A v1 session builds both from `HomeViewModel` and
//  `LibraryViewModel`; a v2 session from `StoreHomeModel`.
//

import AppKit
import SwiftUI

/// A track on Home: the featured card, a ranking row, a playlist preview.
struct HomeTrackItem: Identifiable, Equatable {
    let id: UUID
    var title: String
    var artist: String
    var album: String
    var durationSeconds: Double
    var playCount: Int
    var preferenceScore: Double
    /// Featured card only: the track's description, else its album's.
    var description: String = ""
    /// Changes whenever the cover does; keys decoded images.
    var artworkIdentity: String
}

struct HomeAlbumItem: Identifiable, Equatable {
    /// The album page's key: v1 canonical key, v2 album ID.
    let id: String
    var title: String
    var artist: String
    var artworkIdentity: String
}

struct HomeArtistItem: Identifiable, Equatable {
    /// The artist page's key: v1 canonical name, v2 artist ID.
    let id: String
    var name: String
    var trackCount: Int
    var artworkIdentity: String
}

struct HomePlaylistItem: Identifiable, Equatable {
    let id: UUID
    var name: String
    var description: String
    var trackCount: Int
    var artworkIdentity: String
    /// Best-liked tracks with a cover, for the featured card; at most
    /// `HomePlaylistItem.previewLimit`.
    var previews: [HomeTrackItem]

    static let previewLimit = 8
}

struct HomeListeningStats: Equatable {
    var totalTrackCount = 0
    var weeklyPlayCount = 0
    var weeklyListeningSeconds: Double = 0
    var weeklyFavoriteArtistName: String?
    var weeklyFavoriteArtistPlayCount = 0
}

struct HomeContent: Equatable {
    var hero: HomeTrackItem?
    var artists: [HomeArtistItem] = []
    var albums: [HomeAlbumItem] = []
    var playlists: [HomePlaylistItem] = []
    /// Played tracks by preference, highest first.
    var ranking: [HomeTrackItem] = []
    var stats = HomeListeningStats()
    /// Plays per local day.
    var dailyListening: [Date: Int] = [:]
}

/// Pages Home opens; Back returns to Home.
enum HomeDestination: Equatable {
    case album(String)
    case artist(String)
    case playlist(UUID)
    case allAlbums
    case allArtists
    case allPlaylists
}

/// The queue a Home track plays in.
enum HomeTrackQueue: Equatable {
    /// The featured card: every playable song.
    case library
    /// The ranking as shown.
    case ranking([UUID])
    /// A playlist's songs.
    case playlist(UUID)
}

enum HomeArtworkSubject: Hashable {
    case album(String)
    case artist(String)
    case playlist(UUID)
    case track(UUID)
}

/// The featured card decodes its cover and analyses its colours itself.
enum HomeHeroArtwork {
    case file(URL)
    case data(Data)
}

/// What the Home sections do. Optional actions are absent where the
/// library cannot do them yet; their menu entries are left out.
@MainActor
struct HomeActions {
    var open: (HomeDestination) -> Void
    var playAlbum: (String) -> Void
    var playArtist: (String) -> Void
    var playPlaylist: (UUID) -> Void
    var playTrack: (UUID, HomeTrackQueue) -> Void
    var canPlayNext: () -> Bool
    var playNext: (UUID) -> Void
    var switchHero: () -> Void
    /// The cover at `pixelSide`, or the generated one an artist or a
    /// playlist shows without a cover.
    var artwork: (HomeArtworkSubject, _ pixelSide: Int) async -> NSImage?
    var heroArtwork: (UUID) async -> HomeHeroArtwork?
    var showHistory: ((Date) -> Void)?
    /// A track's whole menu; without it Home offers play and play next.
    var trackMenu: ((UUID, _ play: @escaping () -> Void) -> AnyView)?
    var trackDragPayload: ((UUID) -> LibraryTrackDragPayload)?
    var editAlbum: ((String) -> Void)?
    var deleteAlbum: ((String) -> Void)?
    var editArtist: ((String) -> Void)?
    var deleteArtist: ((String) -> Void)?
    var deletePlaylist: ((UUID) -> Void)?

    static let inert = HomeActions(
        open: { _ in }, playAlbum: { _ in }, playArtist: { _ in }, playPlaylist: { _ in },
        playTrack: { _, _ in }, canPlayNext: { false }, playNext: { _ in }, switchHero: {},
        artwork: { _, _ in nil }, heroArtwork: { _ in nil })
}

private struct HomeActionsKey: EnvironmentKey {
    @MainActor static let defaultValue = HomeActions.inert
}

extension EnvironmentValues {
    var homeActions: HomeActions {
        get { self[HomeActionsKey.self] }
        set { self[HomeActionsKey.self] = newValue }
    }
}

/// A Home track's context menu.
struct HomeTrackMenu: View {
    let id: UUID
    let play: () -> Void
    @Environment(\.homeActions) private var actions

    var body: some View {
        if let trackMenu = actions.trackMenu {
            trackMenu(id, play)
        } else {
            Button(action: play) {
                Label("播放", systemImage: "play.fill")
            }
            if actions.canPlayNext() {
                Button { actions.playNext(id) } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
            }
        }
    }
}

extension View {
    /// Drags the track where the library supports it.
    @ViewBuilder
    func homeTrackDrag(id: UUID, title: String, actions: HomeActions) -> some View {
        if let payload = actions.trackDragPayload {
            libraryTrackDrag(title: title) { payload(id) }
        } else {
            self
        }
    }
}
