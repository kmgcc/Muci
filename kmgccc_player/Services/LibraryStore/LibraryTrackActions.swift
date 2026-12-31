//
//  LibraryTrackActions.swift
//  kmgccc_player
//
//  What the window's playing-track surfaces (mini player, lyrics panel,
//  full-screen player, skins, history) can do with a library track.
//

import MuciLibraryStore
import SwiftUI

/// Reads are always present. A menu item whose write is nil hides. Writes
/// name tracks by ID: a list row has no `Track` to hand.
@MainActor
struct LibraryTrackActions {
    struct PlaylistEntry: Identifiable, Hashable {
        let id: String
        let name: String
        /// It belongs to a server and cannot follow a folder.
        var isOnServer = false
    }

    /// The page the window shows, so menus can drop "Show artist" on that
    /// artist's own page.
    var selection: () -> BrowseSelection? = { nil }
    var likeState: (UUID) -> ManualLikeState = { _ in .none }
    /// What deleting a song does with its file; confirmations say it.
    var deletedSongFiles: ([UUID]) -> DeletedSongFiles? = { _ in nil }
    var detail: (Track) -> TrackDetailContent = { TrackDetailResolver.resolve(for: $0, description: TrackDescription()) }
    /// Those whose songs can be changed.
    var playlists: () -> [PlaylistEntry] = { [] }
    /// Playable tracks for these IDs, in order; missing ones are left out.
    var tracks: ([UUID]) async -> [Track] = { _ in [] }
    var showArtist: ((UUID) -> Void)?
    var showAlbum: ((UUID) -> Void)?
    /// Stamped on dragged tracks so drops from another session are refused.
    var dragSessionID = UUID()
    /// Tracks can be dragged to drop targets.
    var canDragTracks = false
    /// Applies a track drop; nil leaves drop targets inert.
    var drop: ((LibraryTrackDragPayload, LibraryTrackDropTarget) async -> Bool)?

    var setLikeState: ((ManualLikeState, UUID) async -> Void)?
    var addToPlaylist: (([UUID], PlaylistEntry) async -> Void)?
    var addToNewPlaylist: (([UUID]) async -> Void)?
    var removeFromPlaylist: (([UUID], String) async -> Void)?
    var delete: (([UUID]) async -> Void)?
    var relocate: ((UUID) -> Void)?
    /// Whether any of these songs plays from outside the music folders.
    var canMoveToFolder: ([UUID]) -> Bool = { _ in false }
    var moveToFolder: (([UUID]) async -> Void)?
    /// Songs of servers can be kept as files.
    var downloads: LibraryDownloads?
    /// Whether the song can be played from several versions.
    var hasVersions: (UUID) -> Bool = { _ in false }
    /// The metadata editor sheet for one track.
    var editor: ((UUID) -> AnyView)?
    /// The batch editor sheet for several tracks.
    var batchEditor: (([UUID]) -> AnyView)?

    static let inert = LibraryTrackActions()

    func canEdit(playlist id: String) -> Bool { playlists().contains { $0.id == id } }

    func isShowing(_ target: (String) -> BrowseSelection, id: String?) -> Bool {
        guard let id else { return false }
        return selection() == target(id)
    }
}

private struct LibraryTrackActionsKey: EnvironmentKey {
    @MainActor static let defaultValue = LibraryTrackActions.inert
}

extension EnvironmentValues {
    var libraryTrackActions: LibraryTrackActions {
        get { self[LibraryTrackActionsKey.self] }
        set { self[LibraryTrackActionsKey.self] = newValue }
    }
}
