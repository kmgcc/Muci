//
//  StoreHomeView.swift
//  kmgccc_player
//
//  Home on a library: the shared `HomePage` over `StoreHomeModel`.
//  Mounted by `HomeFullWindowRoot`; the content pane leaves a transparent
//  passthrough while Home shows.
//

import MuciLibraryStore
import MuciModels
import MuciPlayer
import SwiftUI

public struct StoreHomeView: View {
    let home: StoreHomeModel
    let browse: LibraryBrowseModel
    let collections: LibraryCollectionsModel

    @Environment(\.storeLibrarySession) private var session
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @State private var editing = StoreHomeEditing()

    public init(home: StoreHomeModel, browse: LibraryBrowseModel, collections: LibraryCollectionsModel) {
        self.home = home
        self.browse = browse
        self.collections = collections
    }

    public var body: some View {
        let content = home.content(collections: collections)
        HomePage(content: content, isPreparing: home.isPreparing,
                 // The source is read only while the library is empty.
                 isExternalEmptyState: content.stats.totalTrackCount == 0 && playbackCoordinator.activeSource.isExternal)
            .environment(\.homeActions, actions)
            .onAppear { home.show() }
            .onDisappear { home.hide() }
            .onChange(of: browse.collectionOrders) { home.ordersChanged() }
            .onChange(of: content.playlists.map(\.id), initial: true) { _, ids in
                home.showPreviews(for: ids.map(\.uuidString))
            }
            .modifier(StoreHomeEditingHost(editing: editing, session: session, uiState: uiState,
                                           trackActions: trackActions))
    }

    /// v1 Home's menus: track menus, drags, and the album, artist and
    /// playlist edits. Deleting an album or artist deletes its songs.
    private var actions: HomeActions {
        var actions = HomeActions.store(home, browse: browse)
        let editing = editing
        let coordinator = playbackCoordinator
        let trackActions = trackActions
        if trackActions.editor != nil {
            let playNext = actions.playNext
            actions.trackMenu = { id, play in
                AnyView(TrackActionMenuContent(
                    subject: TrackMenuSubject(id: id, isPlayable: true),
                    onPlay: play,
                    onPlayNext: coordinator.canInsertTracksAfterCurrent ? { playNext(id); return 0 } : nil,
                    onEditTrack: { editing.sheet = .track($0) },
                    onDeleteFromLibraryRequest: { id in
                        Task {
                            let title = await trackActions.tracks([id]).first?.title ?? ""
                            editing.trackDeletion = TrackDeletionConfirmationRequest(trackIDs: [id], title: title)
                        }
                    },
                    showsDeleteFromLibrary: trackActions.delete != nil
                ))
            }
        }
        if trackActions.canDragTracks {
            let sessionID = trackActions.dragSessionID
            actions.trackDragPayload = { LibraryTrackDragPayload(sessionID: sessionID, trackIDs: [$0]) }
        }
        let collections = collections
        actions.editAlbum = { editing.sheet = .album($0) }
        actions.deleteAlbum = { id in
            guard let album = collections.albums.value?.first(where: { $0.id == id }) else { return }
            editing.collectionDeletion = .init(kind: .album, id: id, name: album.title, trackCount: album.trackCount)
        }
        actions.editArtist = { editing.sheet = .artist($0) }
        actions.deleteArtist = { id in
            guard let artist = collections.artists.value?.first(where: { $0.id == id }) else { return }
            editing.collectionDeletion = .init(kind: .artist, id: id, name: artist.name, trackCount: artist.trackCount)
        }
        actions.deletePlaylist = { editing.playlistDeletion = $0 }
        return actions
    }
}

@MainActor @Observable
final class StoreHomeEditing {
    enum Sheet: Identifiable {
        case track(UUID)
        case artist(String)
        case album(String)

        var id: String {
            switch self {
            case .track(let id): "track-" + id.uuidString
            case .artist(let id): "artist-" + id
            case .album(let id): "album-" + id
            }
        }
    }

    var sheet: Sheet?
    var playlistDeletion: UUID?
    var trackDeletion: TrackDeletionConfirmationRequest?
    var collectionDeletion: StoreCollectionDeletion?
}

private struct StoreHomeEditingHost: ViewModifier {
    @Bindable var editing: StoreHomeEditing
    let session: StoreLibrarySession?
    let uiState: UIStateViewModel
    let trackActions: LibraryTrackActions

    func body(content: Content) -> some View {
        content
            .sheet(item: $editing.sheet) { sheet in
                if let session {
                    switch sheet {
                    case .track(let id):
                        trackActions.editor?(id)
                    case .artist(let id):
                        ArtistInfoEditSheet(editor: StoreEntityEditor(session: session), artistID: id)
                            .presentationSizing(.page)
                    case .album(let id):
                        AlbumInfoEditSheet(editor: StoreEntityEditor(session: session), albumID: id)
                            .presentationSizing(.page)
                    }
                }
            }
            .trackDeletionConfirmation(item: $editing.trackDeletion) { ids in
                Task { await trackActions.delete?(ids) }
            }
            .collectionDeletionConfirmation($editing.collectionDeletion, session: session, uiState: uiState)
            .alert(
                NSLocalizedString("edit.playlist.delete_confirm_title", comment: ""),
                isPresented: Binding(
                    get: { editing.playlistDeletion != nil },
                    set: { if !$0 { editing.playlistDeletion = nil } }
                ),
                presenting: editing.playlistDeletion
            ) { id in
                Button(NSLocalizedString("edit.playlist.delete_confirm", comment: ""), role: .destructive) {
                    editing.playlistDeletion = nil
                    guard let session else { return }
                    let writes = StoreLibraryWrites(session: session, uiState: uiState)
                    Task { await writes.deletePlaylist(id.uuidString) }
                }
                Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                    editing.playlistDeletion = nil
                }
            } message: { _ in
                Text(NSLocalizedString("edit.playlist.delete_desc", comment: ""))
            }
    }
}
