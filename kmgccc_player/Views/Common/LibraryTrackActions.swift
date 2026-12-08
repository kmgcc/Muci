//
//  LibraryTrackActions.swift
//  kmgccc_player
//
//  What the window's playing-track surfaces (mini player, lyrics panel,
//  full-screen player, skins, history) can do with a library track.
//

import MuciLibraryStore
import SwiftUI

/// Reads are always present. Writes stay nil until the store's write path
/// reaches them (phase 4b, 4c), and their menu items hide while nil.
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
    var detail: (Track) -> TrackDetailContent = { TrackDetailResolver.resolve(for: $0, description: TrackDescription()) }
    var playlists: () -> [PlaylistEntry] = { [] }
    var showArtist: ((Track) -> Void)?
    var showAlbum: ((Track) -> Void)?
    /// Stamped on dragged tracks so drops from another session are refused.
    var dragSessionID = UUID()
    /// The tracks a drag carries; nil turns track dragging off.
    var dragTracks: ((LibraryTrackDragPayload) -> [Track])?
    /// Applies a track drop; nil leaves drop targets inert.
    var drop: ((LibraryTrackDragPayload, LibraryTrackDropTarget) async -> Bool)?

    var setLikeState: ((ManualLikeState, Track) async -> Void)?
    var addToPlaylist: (([Track], PlaylistEntry) async -> Void)?
    var addToNewPlaylist: (([Track]) async -> Void)?
    var removeFromPlaylist: (([Track], String) async -> Void)?
    var delete: (([Track]) async -> Void)?
    var relocate: ((Track) -> Void)?
    /// The metadata editor sheet for a track.
    var editor: ((Track) -> AnyView)?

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
    /// Reads and navigation over a v2 session. Like, playlist, delete and
    /// relocate writes return with 4b and 4c.
    static func store(_ session: StoreLibrarySession, uiState: UIStateViewModel) -> LibraryTrackActions {
        var actions = LibraryTrackActions()
        actions.selection = { [weak session] in session?.browse?.selection }
        actions.likeState = { [weak session] id in
            guard let playback = session?.playback else { return .none }
            if let current = playback.currentTrack.track, current.id == id.uuidString {
                return ManualLikeState(rawValue: current.stats.like.rawValue) ?? .none
            }
            return playback.preferenceStatsService.getStats(for: id).manualLikeState
        }
        actions.detail = { [weak session] track in
            let current = session?.playback?.currentTrack.track
            let description = current?.id == track.id.uuidString ? current?.detail : nil
            return TrackDetailResolver.resolve(for: track, description: description ?? TrackDescription())
        }
        actions.playlists = { [weak session] in
            (session?.collections?.playlists.value ?? []).map { PlaylistEntry(id: $0.id, name: $0.name) }
        }
        actions.showAlbum = { [weak session, weak uiState] track in
            guard let session, let uiState else { return }
            Self.show(track, in: session, uiState: uiState) { owners in owners.albumID.map(BrowseSelection.album) }
        }
        actions.showArtist = { [weak session, weak uiState] track in
            guard let session, let uiState else { return }
            Self.show(track, in: session, uiState: uiState) { owners in owners.artistID.map(BrowseSelection.artist) }
        }
        return actions
    }

    private static func show(
        _ track: Track,
        in session: StoreLibrarySession,
        uiState: UIStateViewModel,
        target: @escaping @Sendable ((albumID: String?, artistID: String?)) -> BrowseSelection?
    ) {
        let id = track.id.uuidString
        Task { @MainActor in
            guard let owners = try? await session.read({ try $0.trackOwners(id) }),
                  let destination = target(owners), let browse = session.browse else { return }
            if uiState.contentMode != .library { uiState.contentMode = .library }
            browse.push(destination)
        }
    }
}
