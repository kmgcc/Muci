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

// MARK: - v2 session

extension LibraryTrackActions {
    /// The session's reads, navigation and writes.
    static func store(_ session: StoreLibrarySession, uiState: UIStateViewModel) -> LibraryTrackActions {
        var actions = LibraryTrackActions()
        actions.selection = { [weak session] in session?.browse?.selection }
        actions.likeState = { [weak session] id in
            guard let playback = session?.playback else { return .none }
            // The cache holds a change before the store confirms it.
            if let cached = playback.preferenceStatsService.likeState(for: id) { return cached }
            if let current = playback.currentTrack.track, current.id == id.uuidString {
                return ManualLikeState(rawValue: current.stats.like.rawValue) ?? .none
            }
            // Any other row: menus are built synchronously, and one stats
            // row is a sub-millisecond read.
            let key = id.uuidString
            guard let stored = try? session?.store?.trackStats([key])[key] else { return .none }
            return ManualLikeState(rawValue: stored.like.rawValue) ?? .none
        }
        actions.setLikeState = { [weak session] state, id in
            session?.playback?.preferenceStatsService.setManualLikeState(trackID: id, state: state)
        }
        actions.tracks = { [weak session] ids in
            guard let session, let playback = session.playback else { return [] }
            return (try? await playback.tracks(ids.map(\.uuidString), session: session)) ?? []
        }
        actions.deletedSongFiles = { [weak session] ids in session?.deletedSongFiles { _ in ids.map(\.uuidString) } }
        actions.detail = { [weak session] track in
            let current = session?.playback?.currentTrack.track
            let description = current?.id == track.id.uuidString ? current?.detail : nil
            return TrackDetailResolver.resolve(for: track, description: description ?? TrackDescription())
        }
        actions.playlists = { [weak session] in
            (session?.collections?.playlists.value ?? []).filter { $0.server?.isEditable != false }
                .map { PlaylistEntry(id: $0.id, name: $0.name, isOnServer: $0.server != nil) }
        }
        actions.showAlbum = { [weak session, weak uiState] id in
            guard let session, let uiState else { return }
            LibraryNavigator(session: session, uiState: uiState).showAlbum(ofTrack: id)
        }
        actions.showArtist = { [weak session, weak uiState] id in
            guard let session, let uiState else { return }
            LibraryNavigator(session: session, uiState: uiState).showArtist(ofTrack: id)
        }

        let writes = StoreLibraryWrites(session: session, uiState: uiState)
        actions.canDragTracks = true
        let sessionID = actions.dragSessionID
        actions.drop = { payload, target in await writes.drop(payload, on: target, sessionID: sessionID) }
        actions.addToPlaylist = { ids, playlist in await writes.add(ids, to: playlist) }
        actions.addToNewPlaylist = { ids in await writes.addToNewPlaylist(ids) }
        actions.removeFromPlaylist = { ids, playlistID in await writes.remove(ids, from: playlistID) }
        actions.delete = { ids in await writes.deleteTracks(ids) }
        actions.relocate = { [weak session] id in Task { await session?.sync?.relocate(track: id.uuidString) } }
        if session.capabilities.followsFolders {
            // Menus are built synchronously, and this is an indexed read.
            actions.canMoveToFolder = { [weak session] ids in (try? session?.store?.hasFilingSubjects(tracks: ids.map(\.uuidString))) ?? false }
            actions.moveToFolder = { [weak session] ids in await session?.importer?.moveToFolder(ids) }
        }
        actions.downloads = LibraryDownloads(session: session, uiState: uiState)
        actions.hasVersions = { [weak session] id in (try? session?.store?.hasVersions(id.uuidString)) ?? false }
        let editor = StoreTrackEditor(session: session)
        actions.editor = { id in AnyView(TrackEditSheet(editor: editor, trackID: id)) }
        actions.batchEditor = { ids in AnyView(BatchTrackEditSheet(editor: editor, trackIDs: ids)) }
        return actions
    }
}
