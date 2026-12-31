//
//  NowPlayingInfoContextMenu.swift
//  myPlayer2
//
//  Shared context menu for mini player now-playing metadata actions.
//

import AppKit
import MuciFoundation
import MuciMetadata
import SwiftUI

struct TrackDeletionConfirmationRequest: Identifiable {
    let trackIDs: [UUID]
    /// The only track's title.
    let title: String
    let id = UUID()

    init(trackIDs: [UUID], title: String = "") {
        self.trackIDs = trackIDs
        self.title = title
    }

    init(tracks: [Track]) {
        self.init(trackIDs: tracks.map(\.id), title: tracks.first?.title ?? "")
    }

    func message(_ files: DeletedSongFiles?) -> String {
        let songs = if trackIDs.count == 1 {
            String(format: NSLocalizedString("context.delete_track_confirm_message", comment: ""), title)
        } else {
            String(format: NSLocalizedString("context.delete_tracks_confirm_message", comment: ""), trackIDs.count)
        }
        return songs + (files?.consequence ?? "")
    }
}

/// What happens to the file of a song taken out of the library.
enum DeletedSongFiles: CaseIterable {
    /// The library's own copy goes with the song.
    case deleted
    /// The file stays where it is.
    case kept
    /// The file moves to the Trash.
    case recycled

    /// The confirmation's last sentence.
    var consequence: String {
        switch self {
        case .deleted: NSLocalizedString("delete.files_deleted", comment: "")
        case .kept: NSLocalizedString("delete.files_kept", comment: "")
        case .recycled: NSLocalizedString("delete.files_recycled", comment: "")
        }
    }
}

private struct TrackDeletionConfirmation: ViewModifier {
    @Binding var item: TrackDeletionConfirmationRequest?
    let onConfirm: ([UUID]) -> Void

    @Environment(\.libraryTrackActions) private var actions

    func body(content: Content) -> some View {
        content.alert(
            NSLocalizedString("context.delete_track_confirm_title", comment: ""),
            isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }),
            presenting: item
        ) { request in
            Button(NSLocalizedString("context.delete_confirm", comment: ""), role: .destructive) {
                item = nil
                onConfirm(request.trackIDs)
            }
            Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) { item = nil }
        } message: { request in
            Text(request.message(actions.deletedSongFiles(request.trackIDs)))
        }
    }
}

extension View {
    /// Keeps SF Symbol icons visible in SwiftUI context menus on macOS 27.
    func contextMenuWithVisibleIcons<MenuItems: View>(
        @ViewBuilder menuItems: @escaping () -> MenuItems
    ) -> some View {
        contextMenu {
            menuItems()
                .labelStyle(.titleAndIcon)
        }
    }

    func trackDeletionConfirmation(
        item: Binding<TrackDeletionConfirmationRequest?>,
        onConfirm: @escaping ([UUID]) -> Void
    ) -> some View {
        modifier(TrackDeletionConfirmation(item: item, onConfirm: onConfirm))
    }
}

/// What a track menu needs to know about its track. List rows have only
/// these values, not a `Track`.
struct TrackMenuSubject: Equatable {
    let id: UUID
    let isPlayable: Bool
    /// A referenced file outside every source, which the user can point at
    /// its new place.
    let canRelocate: Bool
    /// `nil`: not known yet.
    let isOnServer: Bool?
    /// It can be played from several versions; `nil`: not known yet.
    let hasVersions: Bool?
    /// The artist line; several names lead to several artists.
    let artist: String

    init(id: UUID, isPlayable: Bool, canRelocate: Bool = false, isOnServer: Bool? = nil, hasVersions: Bool? = nil, artist: String = "") {
        self.id = id
        self.artist = artist
        self.isPlayable = isPlayable
        self.canRelocate = canRelocate
        self.isOnServer = isOnServer
        self.hasVersions = hasVersions
    }

    init(_ track: Track) {
        id = track.id
        artist = track.artist
        isPlayable = track.availability.isPlayable
        isOnServer = nil
        hasVersions = track.versions.count > 1
        if track.availability != .available, case let .referenced(locator) = track.mediaLocator {
            canRelocate = locator.sourceMemberships.isEmpty
        } else {
            canRelocate = false
        }
    }
}

struct TrackActionMenuContent: View {
    let subject: TrackMenuSubject
    var canSelectMultiple = false
    /// The playlist page the menu is on; it is left out of "Add to playlist".
    var selectedPlaylistID: String?
    var onSelectMultiple: (() -> Void)?
    let onPlay: () -> Void
    var onPlayNext: (() -> Int)?
    let onEditTrack: (UUID) -> Void
    let onDeleteFromLibraryRequest: (UUID) -> Void
    var onRemoveFromCurrentPlaylist: ((UUID) -> Void)?
    var onRelinkLocation: ((UUID) -> Void)?
    var onShowDetails: ((UUID) -> Void)?
    var showsPlay: Bool = true
    var showsNavigation: Bool = true
    var showsDeleteFromLibrary: Bool = true
    var showsLike: Bool = true
    var showsDislike: Bool = false
    /// Names the playlist in the removal item, for menus away from that playlist's page.
    var removeFromPlaylistName: String?
    var diagnosticSurface: String = "TrackContextMenu"

    @Environment(\.libraryTrackActions) private var actions
    @Environment(UIStateViewModel.self) private var uiState

    /// A list row's menu.
    init(
        subject: TrackMenuSubject,
        canSelectMultiple: Bool = false,
        selectedPlaylistID: String? = nil,
        onSelectMultiple: (() -> Void)? = nil,
        onPlay: @escaping () -> Void,
        onPlayNext: (() -> Int)? = nil,
        onEditTrack: @escaping (UUID) -> Void,
        onDeleteFromLibraryRequest: @escaping (UUID) -> Void,
        onRemoveFromCurrentPlaylist: ((UUID) -> Void)? = nil,
        onRelinkLocation: ((UUID) -> Void)? = nil,
        onShowDetails: ((UUID) -> Void)? = nil,
        showsPlay: Bool = true,
        showsNavigation: Bool = true,
        showsDeleteFromLibrary: Bool = true,
        showsLike: Bool = true,
        showsDislike: Bool = false,
        removeFromPlaylistName: String? = nil,
        diagnosticSurface: String = "TrackContextMenu"
    ) {
        let token = FirstUseHitchDiagnostics.begin(
            "TrackActionMenuContent.init",
            detail: "surface=\(diagnosticSurface), track=\(FirstUseHitchDiagnostics.trackIDPrefix(subject.id))"
        )
        FirstUseHitchDiagnostics.end(token)

        self.subject = subject
        self.canSelectMultiple = canSelectMultiple
        self.selectedPlaylistID = selectedPlaylistID
        self.onSelectMultiple = onSelectMultiple
        self.onPlay = onPlay
        self.onPlayNext = onPlayNext
        self.onEditTrack = onEditTrack
        self.onDeleteFromLibraryRequest = onDeleteFromLibraryRequest
        self.onRemoveFromCurrentPlaylist = onRemoveFromCurrentPlaylist
        self.onRelinkLocation = onRelinkLocation
        self.onShowDetails = onShowDetails
        self.showsPlay = showsPlay
        self.showsNavigation = showsNavigation
        self.showsDeleteFromLibrary = showsDeleteFromLibrary
        self.showsLike = showsLike
        self.showsDislike = showsDislike
        self.removeFromPlaylistName = removeFromPlaylistName
        self.diagnosticSurface = diagnosticSurface
    }

    /// The menu of a track the caller holds (now playing, history).
    init(
        track: Track,
        onPlay: @escaping () -> Void,
        onPlayNext: (() -> Int)? = nil,
        onEditTrack: @escaping (Track) -> Void,
        onDeleteFromLibraryRequest: @escaping (Track) -> Void,
        onRemoveFromCurrentPlaylist: ((Track) -> Void)? = nil,
        onShowDetails: ((Track) -> Void)? = nil,
        showsPlay: Bool = true,
        showsNavigation: Bool = true,
        showsDeleteFromLibrary: Bool = true,
        showsLike: Bool = true,
        showsDislike: Bool = false,
        removeFromPlaylistName: String? = nil,
        diagnosticSurface: String = "TrackContextMenu"
    ) {
        self.init(
            subject: TrackMenuSubject(track),
            onPlay: onPlay,
            onPlayNext: onPlayNext,
            onEditTrack: { _ in onEditTrack(track) },
            onDeleteFromLibraryRequest: { _ in onDeleteFromLibraryRequest(track) },
            onRemoveFromCurrentPlaylist: onRemoveFromCurrentPlaylist.map { remove in { _ in remove(track) } },
            onShowDetails: onShowDetails.map { show in { _ in show(track) } },
            showsPlay: showsPlay,
            showsNavigation: showsNavigation,
            showsDeleteFromLibrary: showsDeleteFromLibrary,
            showsLike: showsLike,
            showsDislike: showsDislike,
            removeFromPlaylistName: removeFromPlaylistName,
            diagnosticSurface: diagnosticSurface
        )
    }

    var body: some View {
        FirstUseHitchDiagnostics.measure(
            "TrackActionMenuContent.body",
            detail: "surface=\(diagnosticSurface), track=\(trackIDPrefix)"
        ) {
            menuBody
        }
    }

    @ViewBuilder
    private var menuBody: some View {
        if !subject.isPlayable, let onRelinkLocation {
            Button {
                invokeAction("relinkLocation") {
                    onRelinkLocation(subject.id)
                }
            } label: {
                Label("连接的位置…", systemImage: "link")
            }

            Divider()
        }

        if canSelectMultiple, let onSelectMultiple {
            Button {
                invokeAction("selectMultiple") {
                    onSelectMultiple()
                }
            } label: {
                Label("多选歌曲…", systemImage: "checkmark.circle")
            }

            Divider()
        }

        if showsPlay {
            Button {
                invokeAction("play") {
                    onPlay()
                }
            } label: {
                Label("播放", systemImage: "play")
            }

            if let onPlayNext {
                Button {
                    invokeAction("playNext") {
                        if onPlayNext() > 0 {
                            uiState.showSidebarNotice("已加入下一首")
                        }
                    }
                } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
            }

            Divider()
        }

        // The popup belongs to the main window.
        if showsNavigation, subject.hasVersions ?? actions.hasVersions(subject.id) {
            Button {
                invokeAction("chooseVersion") {
                    uiState.versionChoice = TrackVersionChoice(trackID: subject.id, start: onPlay)
                }
            } label: {
                Label("播放其他版本…", systemImage: "square.stack")
            }

            Divider()
        }

        if showsLike, let setLikeState = actions.setLikeState {
            let isManuallyLiked = currentManualLikeState == .liked
            Button {
                let nextState: ManualLikeState = isManuallyLiked ? .none : .liked
                invokeAction(isManuallyLiked ? "unlike" : "like") {
                    Task {
                        await setLikeState(nextState, subject.id)
                    }
                }
            } label: {
                if isManuallyLiked {
                    Label("取消喜欢", systemImage: "heart.slash")
                } else {
                    Label("喜欢", systemImage: "heart")
                }
            }
        }

        if showsDislike, let setLikeState = actions.setLikeState {
            let isManuallyDisliked = currentManualLikeState == .disliked
            Button {
                let nextState: ManualLikeState = isManuallyDisliked ? .none : .disliked
                invokeAction(isManuallyDisliked ? "undislike" : "dislike") {
                    Task {
                        await setLikeState(nextState, subject.id)
                    }
                }
            } label: {
                Label(isManuallyDisliked ? "取消不喜欢" : "不喜欢", systemImage: "hand.thumbsdown")
            }
        }

        Divider()

        DownloadMenuItems(downloads: actions.downloads, subject: .tracks([subject.id.uuidString]), isOnServer: subject.isOnServer)
            .labelStyle(.titleOnly)

        if let addToPlaylist = actions.addToPlaylist {
            let playlists = actions.playlists()
            Menu {
                playlistSubmenuContent(playlists, add: addToPlaylist)
            } label: {
                Label("添加到播放列表...", systemImage: "plus.circle")
                    .labelStyle(.titleOnly)
            }
            .id("single_add_to_playlist_\(playlists.count)")
        }

        if let onRemoveFromCurrentPlaylist {
            Button {
                invokeAction("removeFromCurrentPlaylist") {
                    onRemoveFromCurrentPlaylist(subject.id)
                }
            } label: {
                Group {
                    if let removeFromPlaylistName {
                        Label("从「\(removeFromPlaylistName)」移除", systemImage: "minus.circle")
                    } else {
                        Label("从当前播放列表移除", systemImage: "minus.circle")
                    }
                }
                .labelStyle(.titleOnly)
            }
        }

        Divider()

        if let onShowDetails {
            Button {
                invokeAction("showDetails") {
                    onShowDetails(subject.id)
                }
            } label: {
                Label("查看详情", systemImage: "doc.text")
            }
        }

        if actions.editor != nil {
            Button {
                invokeAction("editTrack") {
                    onEditTrack(subject.id)
                }
            } label: {
                Label("编辑歌曲信息", systemImage: "info.circle")
            }
        }

        if subject.canRelocate, let relocate = actions.relocate {
            Button {
                relocate(subject.id)
            } label: {
                Label("重新定位音频文件…", systemImage: "waveform.badge.magnifyingglass")
            }
        }

        if let moveToFolder = actions.moveToFolder, actions.canMoveToFolder([subject.id]) {
            Button {
                Task { await moveToFolder([subject.id]) }
            } label: {
                Label("移到音乐文件夹", systemImage: "folder")
            }
        }

        if showsNavigation && shouldShowArtistNavigation {
            Button {
                invokeAction("navigateArtist") {
                    actions.showArtist?(subject.id)
                }
            } label: {
                Label("查看艺人", systemImage: "person.crop.circle")
            }
        }

        if showsNavigation && shouldShowAlbumNavigation {
            Button {
                invokeAction("navigateAlbum") {
                    actions.showAlbum?(subject.id)
                }
            } label: {
                Label("查看专辑", systemImage: "rectangle.stack")
            }
        }

        if showsDeleteFromLibrary, actions.delete != nil {
            Divider()

            Button(role: .destructive) {
                let token = ContextMenuDiagnostics.beginActionInvoke(
                    surface: diagnosticSurface,
                    detail: "action=deleteTrack, track=\(trackIDPrefix)"
                )
                onDeleteFromLibraryRequest(subject.id)
                ContextMenuDiagnostics.end(token)
            } label: {
                Label("从资料库删除", systemImage: "trash")
                    .labelStyle(.titleOnly)
            }
        }
    }

    @ViewBuilder
    private func playlistSubmenuContent(
        _ playlists: [LibraryTrackActions.PlaylistEntry],
        add: @escaping ([UUID], LibraryTrackActions.PlaylistEntry) async -> Void
    ) -> some View {
        let detail = "track=\(trackIDPrefix), playlists=\(playlists.count)"
        let submenuToken = ContextMenuDiagnostics.beginSubmenuBuild(
            surface: diagnosticSurface,
            detail: detail
        )
        let playlistToken = FirstUseHitchDiagnostics.begin(
            "PlaylistActionSubmenu.build",
            detail: "surface=\(diagnosticSurface), \(detail)"
        )
        let hoverToken = FirstUseHitchDiagnostics.begin(
            "PlaylistActionSubmenu.hoverOpen",
            detail: "surface=\(diagnosticSurface), \(detail)"
        )
        let _ = FirstUseHitchDiagnostics.end(hoverToken)
        let _ = FirstUseHitchDiagnostics.end(playlistToken)
        let _ = ContextMenuDiagnostics.end(submenuToken)

        ForEach(playlists) { playlist in
            if selectedPlaylistID?.caseInsensitiveCompare(playlist.id) != .orderedSame {
                Button {
                    let token = ContextMenuDiagnostics.beginActionInvoke(
                        surface: diagnosticSurface,
                        detail: "action=addToPlaylist, track=\(trackIDPrefix), playlist=\(playlist.id.prefix(8))"
                    )
                    Task {
                        await add([subject.id], playlist)
                        ContextMenuDiagnostics.end(token)
                    }
                } label: {
                    Label(playlist.name, systemImage: "music.note.list")
                        .labelStyle(.titleOnly)
                }
            }
        }

        if let addToNewPlaylist = actions.addToNewPlaylist {
            Divider()

            Button {
                let token = ContextMenuDiagnostics.beginActionInvoke(
                    surface: diagnosticSurface,
                    detail: "action=createPlaylistAndAdd, track=\(trackIDPrefix)"
                )
                Task {
                    await addToNewPlaylist([subject.id])
                    ContextMenuDiagnostics.end(token)
                }
            } label: {
                Label("新建播放列表", systemImage: "plus")
                    .labelStyle(.titleOnly)
            }
        }
    }

    private var trackIDPrefix: String {
        FirstUseHitchDiagnostics.trackIDPrefix(subject.id)
    }

    private var currentManualLikeState: ManualLikeState {
        actions.likeState(subject.id)
    }

    private func invokeAction(_ actionName: String, _ action: () -> Void) {
        let token = ContextMenuDiagnostics.beginActionInvoke(
            surface: diagnosticSurface,
            detail: "action=\(actionName), track=\(trackIDPrefix)"
        )
        action()
        ContextMenuDiagnostics.end(token)
    }

    private var shouldShowArtistNavigation: Bool {
        guard actions.showArtist != nil else { return false }
        // On an artist's page, for the others who made the song.
        guard case .artist = actions.selection() else { return true }
        return LibraryNormalization.artistComponents(subject.artist).count > 1
    }

    private var shouldShowAlbumNavigation: Bool {
        guard actions.showAlbum != nil else { return false }
        guard case .album = actions.selection() else { return true }
        return false
    }
}
