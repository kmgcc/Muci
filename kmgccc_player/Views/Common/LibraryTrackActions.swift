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
    }

    /// The page the window shows, so menus can drop "Show artist" on that
    /// artist's own page.
    var selection: () -> BrowseSelection? = { nil }
    var likeState: (UUID) -> ManualLikeState = { _ in .none }
    /// What deleting a song does with its file; confirmations say it.
    var deletedSongFiles: () -> DeletedSongFiles? = { nil }
    var detail: (Track) -> TrackDetailContent = { TrackDetailResolver.resolve(for: $0, description: TrackDescription()) }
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
    /// The metadata editor sheet for one track.
    var editor: ((UUID) -> AnyView)?
    /// The batch editor sheet for several tracks.
    var batchEditor: (([UUID]) -> AnyView)?

    static let inert = LibraryTrackActions()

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
        actions.deletedSongFiles = { [weak session] in session?.deletedSongFiles }
        actions.detail = { [weak session] track in
            let current = session?.playback?.currentTrack.track
            let description = current?.id == track.id.uuidString ? current?.detail : nil
            return TrackDetailResolver.resolve(for: track, description: description ?? TrackDescription())
        }
        actions.playlists = { [weak session] in
            (session?.collections?.playlists.value ?? []).map { PlaylistEntry(id: $0.id, name: $0.name) }
        }
        actions.showAlbum = { [weak session, weak uiState] id in
            guard let session, let uiState else { return }
            Self.show(id, in: session, uiState: uiState) { owners in owners.albumID.map(BrowseSelection.album) }
        }
        actions.showArtist = { [weak session, weak uiState] id in
            guard let session, let uiState else { return }
            Self.show(id, in: session, uiState: uiState) { owners in owners.artistID.map(BrowseSelection.artist) }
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
        let editor = StoreTrackEditor(session: session)
        actions.editor = { id in AnyView(TrackEditSheet(editor: editor, trackID: id)) }
        actions.batchEditor = { ids in AnyView(BatchTrackEditSheet(editor: editor, trackIDs: ids)) }
        return actions
    }

    private static func show(
        _ id: UUID,
        in session: StoreLibrarySession,
        uiState: UIStateViewModel,
        target: @escaping @Sendable ((albumID: String?, artistID: String?)) -> BrowseSelection?
    ) {
        let id = id.uuidString
        Task { @MainActor in
            guard let owners = try? await session.read({ try $0.trackOwners(id) }),
                  let destination = target(owners), let browse = session.browse else { return }
            if uiState.contentMode != .library { uiState.contentMode = .library }
            browse.push(destination)
        }
    }
}
