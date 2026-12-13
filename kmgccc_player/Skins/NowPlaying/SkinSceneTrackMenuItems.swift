import SwiftUI

/// The now-playing track's actions in a scene skin's right-click menus: the items the built-in
/// Mini Player offers, plus removal from the playlist the queue was started from.
struct SkinSceneTrackMenuItems: View {
    var showsLike = true
    var showsDislike = false

    @Environment(\.skinSceneActions) private var actions
    @Environment(\.skinSceneSurface) private var surface
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(PlayerViewModel.self) private var player
    @Environment(\.libraryTrackActions) private var trackActions

    var body: some View {
        if let track = playback.stablePresentation.localTrack {
            let playlist = trackActions.queueSourcePlaylist(player.activeLibraryQueueSource)
            TrackActionMenuContent(
                track: track, onPlay: {}, onEditTrack: { _ in actions.openTrackEdit() },
                onDeleteFromLibraryRequest: { _ in actions.deleteTrack() },
                onRemoveFromCurrentPlaylist: playlist.flatMap { playlist in
                    trackActions.removeFromPlaylist.map { remove in { (track: Track) in _ = Task { await remove([track.id], playlist.id) } } }
                },
                onShowDetails: { _ in actions.openTrackDetail() },
                showsPlay: false, showsNavigation: surface == .window,
                showsLike: showsLike, showsDislike: showsDislike,
                removeFromPlaylistName: playlist?.name,
                diagnosticSurface: "SkinSceneMenu"
            )
        }
    }
}

/// Every scene menu offers the cover video, whichever menu the skin draws.
struct SkinMotionArtworkMenuItem: View {
    let action: (() -> Void)?

    var body: some View {
        if let action {
            Button(action: action) {
                Label("查看动态封面", systemImage: "play.rectangle")
            }
            Divider()
        }
    }
}

extension LibraryTrackActions {
    /// The playlist the current queue was started from.
    func queueSourcePlaylist(_ source: LibraryQueueSource?) -> PlaylistEntry? {
        let prefix = "playlist-"
        guard case .librarySelection(let identity)? = source, identity.hasPrefix(prefix) else { return nil }
        let id = String(identity.dropFirst(prefix.count))
        return playlists().first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }
}
