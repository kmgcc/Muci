//
//  HomeContent.swift
//  kmgccc_player
//
//  What the Home sections show and what they do, apart from where the
//  library lives. `StoreHomeModel` builds both.
//

import AppKit
import MuciModels
import SwiftUI

/// A track on Home: the featured card, a ranking row, a playlist preview.
public struct HomeTrackItem: Identifiable, Equatable {
    public let id: UUID
    public var title: String
    public var artist: String
    public var album: String
    public var durationSeconds: Double
    public var playCount: Int
    public var preferenceScore: Double
    /// Featured card only: the track's description, else its album's.
    public var description: String = ""
    /// Changes whenever the cover does; keys decoded images.
    public var artworkIdentity: String
}

public struct HomeAlbumItem: Identifiable, Equatable {
    /// The album's ID.
    public let id: String
    public var title: String
    public var artist: String
    public var artworkIdentity: String
}

public struct HomeArtistItem: Identifiable, Equatable {
    /// The artist's ID.
    public let id: String
    public var name: String
    var trackCount: Int
    public var artworkIdentity: String
}

public struct HomePlaylistItem: Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var description: String
    public var trackCount: Int
    public var artworkIdentity: String
    /// Best-liked tracks with a cover, for the featured card; at most
    /// `HomePlaylistItem.previewLimit`.
    public var previews: [HomeTrackItem]

    static let previewLimit = 8
}

public struct HomeListeningStats: Equatable {
    public var totalTrackCount = 0
    public var weeklyPlayCount = 0
    public var weeklyListeningSeconds: Double = 0
    public var weeklyFavoriteArtistName: String?
    public var weeklyFavoriteArtistPlayCount = 0
}

public struct HomeContent: Equatable {
    public var hero: HomeTrackItem?
    public var artists: [HomeArtistItem] = []
    public var albums: [HomeAlbumItem] = []
    public var playlists: [HomePlaylistItem] = []
    /// Played tracks by preference, highest first.
    public var ranking: [HomeTrackItem] = []
    public var stats = HomeListeningStats()
    /// Plays per local day.
    public var dailyListening: [Date: Int] = [:]
}

/// Pages Home opens; Back returns to Home.
public enum HomeDestination: Equatable {
    case album(String)
    case artist(String)
    case playlist(UUID)
    case allAlbums
    case allArtists
    case allPlaylists
}

/// The queue a Home track plays in.
public enum HomeTrackQueue: Equatable {
    /// The featured card: every playable song.
    case library
    /// The ranking as shown.
    case ranking([UUID])
    /// A playlist's songs.
    case playlist(UUID)
}

public enum HomeArtworkSubject: Hashable {
    case album(String)
    case artist(String)
    case playlist(UUID)
    case track(UUID)
}

/// The featured card decodes its cover and analyses its colours itself.
public enum HomeHeroArtwork {
    case file(URL)
    case data(Data)
}

/// What the Home sections do. Optional actions are absent where the
/// library cannot do them yet; their menu entries are left out.
@MainActor
public struct HomeActions {
    public var open: (HomeDestination) -> Void
    public var playAlbum: (String) -> Void
    public var playArtist: (String) -> Void
    public var playPlaylist: (UUID) -> Void
    public var playTrack: (UUID, HomeTrackQueue) -> Void
    public var canPlayNext: () -> Bool
    public var playNext: (UUID) -> Void
    public var switchHero: () -> Void
    /// The cover at `pixelSide`, or the generated one an artist or a
    /// playlist shows without a cover.
    public var artwork: (HomeArtworkSubject, _ pixelSide: Int) async -> NSImage?
    public var heroArtwork: (UUID) async -> HomeHeroArtwork?
    public var showHistory: ((Date) -> Void)?
    /// A track's whole menu; without it Home offers play and play next.
    public var trackMenu: ((UUID, _ play: @escaping () -> Void) -> AnyView)?
    public var trackDragPayload: ((UUID) -> LibraryTrackDragPayload)?
    public var editAlbum: ((String) -> Void)?
    public var deleteAlbum: ((String) -> Void)?
    public var editArtist: ((String) -> Void)?
    public var deleteArtist: ((String) -> Void)?
    public var deletePlaylist: ((UUID) -> Void)?

    static let inert = HomeActions(
        open: { _ in }, playAlbum: { _ in }, playArtist: { _ in }, playPlaylist: { _ in },
        playTrack: { _, _ in }, canPlayNext: { false }, playNext: { _ in }, switchHero: {},
        artwork: { _, _ in nil }, heroArtwork: { _ in nil })
}

private struct HomeActionsKey: EnvironmentKey {
    @MainActor static let defaultValue = HomeActions.inert
}

extension EnvironmentValues {
    public var homeActions: HomeActions {
        get { self[HomeActionsKey.self] }
        set { self[HomeActionsKey.self] = newValue }
    }
}
