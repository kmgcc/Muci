//
//  LibraryTrackActions.swift
//  kmgccc_player
//
//  What the window's playing-track surfaces (mini player, lyrics panel,
//  full-screen player, skins, history) can do with a library track.
//

import MuciLibraryStore
import MuciModels
import SwiftUI

/// Reads are always present. A menu item whose write is nil hides. Writes
/// name tracks by ID: a list row has no `Track` to hand.
@MainActor
public struct LibraryTrackActions {
    public struct PlaylistEntry: Identifiable, Hashable {
        public let id: String
        public let name: String
        /// It belongs to a server and cannot follow a folder.
        public var isOnServer = false

        public nonisolated init(id: String, name: String, isOnServer: Bool = false) {
            self.id = id
            self.name = name
            self.isOnServer = isOnServer
        }
    }

    /// The page the window shows, so menus can drop "Show artist" on that
    /// artist's own page.
    public var selection: () -> BrowseSelection? = { nil }
    public var likeState: (UUID) -> ManualLikeState = { _ in .none }
    /// What deleting a song does with its file; confirmations say it.
    public var deletedSongFiles: ([UUID]) -> DeletedSongFiles? = { _ in nil }
    public var detail: (Track) -> TrackDetailContent = { TrackDetailResolver.resolve(for: $0, description: TrackDescription()) }
    /// Those whose songs can be changed.
    public var playlists: () -> [PlaylistEntry] = { [] }
    /// Playable tracks for these IDs, in order; missing ones are left out.
    public var tracks: ([UUID]) async -> [Track] = { _ in [] }
    public var showArtist: ((UUID) -> Void)?
    public var showAlbum: ((UUID) -> Void)?
    /// Stamped on dragged tracks so drops from another session are refused.
    public var dragSessionID = UUID()
    /// Tracks can be dragged to drop targets.
    public var canDragTracks = false
    /// Applies a track drop; nil leaves drop targets inert.
    public var drop: ((LibraryTrackDragPayload, LibraryTrackDropTarget) async -> Bool)?

    public var setLikeState: ((ManualLikeState, UUID) async -> Void)?
    public var addToPlaylist: (([UUID], PlaylistEntry) async -> Void)?
    public var addToNewPlaylist: (([UUID]) async -> Void)?
    public var removeFromPlaylist: (([UUID], String) async -> Void)?
    public var delete: (([UUID]) async -> Void)?
    public var relocate: ((UUID) -> Void)?
    /// Whether any of these songs plays from outside the music folders.
    public var canMoveToFolder: ([UUID]) -> Bool = { _ in false }
    public var moveToFolder: (([UUID]) async -> Void)?
    /// Songs of servers can be kept as files.
    public var downloads: LibraryDownloads?
    /// Whether the song can be played from several versions.
    public var hasVersions: (UUID) -> Bool = { _ in false }
    /// The metadata editor sheet for one track.
    public var editor: ((UUID) -> AnyView)?
    /// The batch editor sheet for several tracks.
    public var batchEditor: (([UUID]) -> AnyView)?

    public init(
        selection: @escaping () -> BrowseSelection? = { nil },
        likeState: @escaping (UUID) -> ManualLikeState = { _ in .none },
        deletedSongFiles: @escaping ([UUID]) -> DeletedSongFiles? = { _ in nil },
        detail: @escaping (Track) -> TrackDetailContent = { TrackDetailResolver.resolve(for: $0, description: TrackDescription()) },
        playlists: @escaping () -> [PlaylistEntry] = { [] },
        tracks: @escaping ([UUID]) async -> [Track] = { _ in [] },
        showArtist: ((UUID) -> Void)? = nil,
        showAlbum: ((UUID) -> Void)? = nil,
        dragSessionID: UUID = UUID(),
        canDragTracks: Bool = false,
        drop: ((LibraryTrackDragPayload, LibraryTrackDropTarget) async -> Bool)? = nil,
        setLikeState: ((ManualLikeState, UUID) async -> Void)? = nil,
        addToPlaylist: (([UUID], PlaylistEntry) async -> Void)? = nil,
        addToNewPlaylist: (([UUID]) async -> Void)? = nil,
        removeFromPlaylist: (([UUID], String) async -> Void)? = nil,
        delete: (([UUID]) async -> Void)? = nil,
        relocate: ((UUID) -> Void)? = nil,
        canMoveToFolder: @escaping ([UUID]) -> Bool = { _ in false },
        moveToFolder: (([UUID]) async -> Void)? = nil,
        downloads: LibraryDownloads? = nil,
        hasVersions: @escaping (UUID) -> Bool = { _ in false },
        editor: ((UUID) -> AnyView)? = nil,
        batchEditor: (([UUID]) -> AnyView)? = nil
    ) {
        self.selection = selection
        self.likeState = likeState
        self.deletedSongFiles = deletedSongFiles
        self.detail = detail
        self.playlists = playlists
        self.tracks = tracks
        self.showArtist = showArtist
        self.showAlbum = showAlbum
        self.dragSessionID = dragSessionID
        self.canDragTracks = canDragTracks
        self.drop = drop
        self.setLikeState = setLikeState
        self.addToPlaylist = addToPlaylist
        self.addToNewPlaylist = addToNewPlaylist
        self.removeFromPlaylist = removeFromPlaylist
        self.delete = delete
        self.relocate = relocate
        self.canMoveToFolder = canMoveToFolder
        self.moveToFolder = moveToFolder
        self.downloads = downloads
        self.hasVersions = hasVersions
        self.editor = editor
        self.batchEditor = batchEditor
    }

    public static let inert = LibraryTrackActions()

    public func canEdit(playlist id: String) -> Bool { playlists().contains { $0.id == id } }

    func isShowing(_ target: (String) -> BrowseSelection, id: String?) -> Bool {
        guard let id else { return false }
        return selection() == target(id)
    }
}

private struct LibraryTrackActionsKey: EnvironmentKey {
    @MainActor static let defaultValue = LibraryTrackActions.inert
}

extension EnvironmentValues {
    public var libraryTrackActions: LibraryTrackActions {
        get { self[LibraryTrackActionsKey.self] }
        set { self[LibraryTrackActionsKey.self] = newValue }
    }
}
