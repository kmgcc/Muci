//
//  NowPlayingInfoContextMenu.swift
//  myPlayer2
//
//  Shared context menu for mini player now-playing metadata actions.
//

import AppKit
import SwiftUI

struct TrackDeletionConfirmationRequest: Identifiable {
    let tracks: [Track]
    let id = UUID()

    var message: String {
        if tracks.count == 1, let track = tracks.first {
            return String(
                format: NSLocalizedString("context.delete_track_confirm_message", comment: ""),
                track.title
            )
        }

        return String(
            format: NSLocalizedString("context.delete_tracks_confirm_message", comment: ""),
            tracks.count
        )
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
        onConfirm: @escaping ([Track]) -> Void
    ) -> some View {
        alert(
            NSLocalizedString("context.delete_track_confirm_title", comment: ""),
            isPresented: Binding(
                get: { item.wrappedValue != nil },
                set: { if !$0 { item.wrappedValue = nil } }
            ),
            presenting: item.wrappedValue
        ) { request in
            Button(
                NSLocalizedString("context.delete_confirm", comment: ""),
                role: .destructive
            ) {
                item.wrappedValue = nil
                onConfirm(request.tracks)
            }
            Button(
                NSLocalizedString("edit.track.cancel", comment: ""),
                role: .cancel
            ) {
                item.wrappedValue = nil
            }
        } message: { request in
            Text(request.message)
        }
    }
}

struct TrackActionMenuContent: View {
    let track: Track
    var canSelectMultiple = false
    var selectedPlaylistID: UUID?
    var onSelectMultiple: (() -> Void)?
    let onPlay: () -> Void
    var onPlayNext: (() -> Int)?
    let onEditTrack: (Track) -> Void
    let onDeleteFromLibraryRequest: (Track) -> Void
    var onRemoveFromCurrentPlaylist: ((Track) -> Void)?
    var onRelinkLocation: ((Track) -> Void)?
    var onShowDetails: ((Track) -> Void)?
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

    init(
        track: Track,
        canSelectMultiple: Bool = false,
        selectedPlaylistID: UUID? = nil,
        onSelectMultiple: (() -> Void)? = nil,
        onPlay: @escaping () -> Void,
        onPlayNext: (() -> Int)? = nil,
        onEditTrack: @escaping (Track) -> Void,
        onDeleteFromLibraryRequest: @escaping (Track) -> Void,
        onRemoveFromCurrentPlaylist: ((Track) -> Void)? = nil,
        onRelinkLocation: ((Track) -> Void)? = nil,
        onShowDetails: ((Track) -> Void)? = nil,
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
            detail: "surface=\(diagnosticSurface), track=\(FirstUseHitchDiagnostics.trackIDPrefix(track.id))"
        )
        FirstUseHitchDiagnostics.end(token)

        self.track = track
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
        if !track.availability.isPlayable, let onRelinkLocation {
            Button {
                invokeAction("relinkLocation") {
                    onRelinkLocation(track)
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

        if showsLike, let setLikeState = actions.setLikeState {
            let isManuallyLiked = currentManualLikeState == .liked
            Button {
                let nextState: ManualLikeState = isManuallyLiked ? .none : .liked
                invokeAction(isManuallyLiked ? "unlike" : "like") {
                    Task {
                        await setLikeState(nextState, track)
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
                        await setLikeState(nextState, track)
                    }
                }
            } label: {
                Label(isManuallyDisliked ? "取消不喜欢" : "不喜欢", systemImage: "hand.thumbsdown")
            }
        }

        Divider()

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
                    onRemoveFromCurrentPlaylist(track)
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
                    onShowDetails(track)
                }
            } label: {
                Label("查看详情", systemImage: "doc.text")
            }
        }

        if actions.editor != nil {
            Button {
                invokeAction("editTrack") {
                    onEditTrack(track)
                }
            } label: {
                Label("编辑歌曲信息", systemImage: "info.circle")
            }
        }

        if canRelocateAudioFile, let relocate = actions.relocate {
            Button {
                relocate(track)
            } label: {
                Label("重新定位音频文件…", systemImage: "waveform.badge.magnifyingglass")
            }
        }

        if showsNavigation && shouldShowArtistNavigation {
            Button {
                invokeAction("navigateArtist") {
                    actions.showArtist?(track)
                }
            } label: {
                Label("查看艺人", systemImage: "person.crop.circle")
            }
        }

        if showsNavigation && shouldShowAlbumNavigation {
            Button {
                invokeAction("navigateAlbum") {
                    actions.showAlbum?(track)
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
                onDeleteFromLibraryRequest(track)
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
        add: @escaping ([Track], LibraryTrackActions.PlaylistEntry) async -> Void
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
            if selectedPlaylistID?.uuidString != playlist.id {
                Button {
                    let token = ContextMenuDiagnostics.beginActionInvoke(
                        surface: diagnosticSurface,
                        detail: "action=addToPlaylist, track=\(trackIDPrefix), playlist=\(playlist.id.prefix(8))"
                    )
                    Task {
                        await add([track], playlist)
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
                    await addToNewPlaylist([track])
                    ContextMenuDiagnostics.end(token)
                }
            } label: {
                Label("新建播放列表", systemImage: "plus")
                    .labelStyle(.titleOnly)
            }
        }
    }

    private var trackIDPrefix: String {
        FirstUseHitchDiagnostics.trackIDPrefix(track.id)
    }

    private var currentManualLikeState: ManualLikeState {
        actions.likeState(track.id)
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
        guard case .artist = actions.selection() else { return true }
        return false
    }

    private var shouldShowAlbumNavigation: Bool {
        guard actions.showAlbum != nil else { return false }
        guard case .album = actions.selection() else { return true }
        return false
    }

    private var canRelocateAudioFile: Bool {
        guard track.availability != .available,
              case let .referenced(locator) = track.mediaLocator else {
            return false
        }
        return locator.sourceMemberships.isEmpty
    }
}

struct NowPlayingInfoContextMenu: View {
    let presentation: NowPlayingPresentation
    let onEditTrack: (Track) -> Void
    let onEditExternalInfo: () -> Void

    @Environment(\.libraryTrackActions) private var actions

    var body: some View {
        if let track = presentation.localTrack {
            if actions.editor != nil {
                Button {
                    onEditTrack(track)
                } label: {
                    Label("编辑歌曲信息", systemImage: "info.circle")
                }
            }

            if track.availability != .available,
               case let .referenced(locator) = track.mediaLocator,
               locator.sourceMemberships.isEmpty,
               let relocate = actions.relocate {
                Button {
                    relocate(track)
                } label: {
                    Label("重新定位音频文件…", systemImage: "waveform.badge.magnifyingglass")
                }
            }
        }

        if presentation.source.isExternal,
           presentation.externalStableKey != nil {
            Button {
                onEditExternalInfo()
            } label: {
                Label("编辑外部播放覆盖信息", systemImage: "slider.horizontal.3")
            }
        }
    }
}
