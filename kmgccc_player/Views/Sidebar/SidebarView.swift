//
//  SidebarView.swift
//  myPlayer2
//
//  kmgccc_player - Sidebar View
//  NO custom blur/material - let macOS 26 system render Liquid Glass.
//  Supports:
//  - New Playlist creation (creates and selects immediately)
//  - Playlist selection
//  - Settings access
//

import Observation
import AppKit
import MotionKit
import MuciAudio
import MuciBackgroundWork
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import PopupKit
import MuciLibraryStore
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI

/// Sidebar view for navigation and playlists.
/// IMPORTANT: Do NOT add .background(material) or NSVisualEffectView here!
/// The NavigationSplitView sidebar column automatically gets system Liquid Glass.
struct SidebarView: View {

    @Environment(LibraryBrowseModel.self) private var browse
    @Environment(LibraryCollectionsModel.self) private var collections
    @Environment(\.storeLibrarySession) private var storeSession
    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?
    @Environment(PlayerViewModel.self) private var playerVM
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(LyricsViewModel.self) private var lyricsVM
    @Environment(LEDMeterServiceProvider.self) private var ledMeterProvider
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var currentColorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @ObservedObject private var updateCoordinator = UpdateCoordinator.shared

    @State private var showSettings = false
    @State private var showCrashReportSettingsTip = false
    @State private var crashReportTipTask: Task<Void, Never>?
    @State private var showFolderSyncTip = false
    @State private var failedEnrichmentEditRequest: FailedEnrichmentEditRequest?
    @State private var playlistDeletion: PlaylistRow?
    @State private var entityEditRequest: SidebarEntityEditRequest?
    @State private var collectionDeletion: StoreCollectionDeletion?
    @State private var showingPlaylistSheet = false
    @State private var isHoveringPlaylists = false
    @State private var isHoveringPlaylistHeader = false
    @State private var isPlaylistsExpanded = true
    @State private var isArtistsExpanded = false
    @State private var isAlbumsExpanded = false
    @State private var artistSearchText = ""
    @State private var albumSearchText = ""

    @State private var isHoveringArtists = false
    @State private var isHoveringAlbums = false
    @State private var settingsRotateTrigger = 0
    @State private var appearanceRotateTrigger = 0
    @State private var scrollFadeState = ScrollEdgeFadeState()
    @State private var showingLibraryImportStatus = false
    @State private var settingsInitialCategory: SettingsCategory?
    @State private var settingsInitialAnchor: String?
    @State private var updateReleaseNotesToShow: UpdateReleaseNotesNotice?
    @State private var menuBarTrackToEdit: Track?
    @State private var menuBarTrackForDetails: Track?
    @State private var menuBarShowingExternalInfoEditor = false
    @State private var menuBarShowingMusicEnrichment = false

    private let scrollFadeHeight: CGFloat = 28

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    private var microInteractionAnimation: Animation? {
        motionPolicy.animation(for: motionTokens[.microInteraction])
    }

    private var controlAnimation: Animation? {
        motionPolicy.animation(for: motionTokens[.control])
    }

    var body: some View {
        @Bindable var uiState = uiState
        VStack(spacing: 0) {
            if settings.showPlaybackSourceSwitcher {
                playbackSourceSwitcher
                    .padding(.horizontal, 14)
                    .padding(.top, 5)
                    .padding(.bottom, 12)
            } else {
                legacyAppHeader
                    .padding(.horizontal, 14)
                    .padding(.top, 5)
                    .padding(.bottom, 12)
            }

            primaryNavigation

            // Playlists List
            List {
                Section {
                    if isPlaylistsExpanded {
                        ForEach(collections.playlists.value ?? []) { playlist in
                        Button {
                            handleSelection(.playlist(playlist.id))
                        } label: {
                            sidebarCollectionRowLabel(
                                title: playlist.name,
                                isSelected: currentSelection == .playlist(playlist.id),
                                serverName: playlist.server?.name
                            ) {
                                SidebarArtworkThumbnail(hash: playlist.artworkHash, style: .playlist)
                            }
                        }
                        .buttonStyle(.plain)
                        .libraryTrackDropTarget(.playlist(playlist.id))
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowBackground(Color.clear)
                        .contextMenuWithVisibleIcons {
                            Button {
                                play(playlist)
                            } label: {
                                Label("播放该播放列表", systemImage: "play.fill")
                            }
                            DownloadMenuItems(downloads: appSession.trackActions.downloads, subject: .page(.playlist(playlist.id)))

                            if playlist.server?.isEditable != false {
                                Divider()

                                Button(role: .destructive) {
                                    playlistDeletion = playlist
                                } label: {
                                    Label(
                                        NSLocalizedString("edit.playlist.delete", comment: ""),
                                        systemImage: "trash"
                                    )
                                    .labelStyle(.titleOnly)
                                }
                            }
                        }
                        }
                    }
                } header: {
                    HStack {
                        Button {
                            setPlaylistsExpanded(!isPlaylistsExpanded)
                        } label: {
                            HStack(spacing: 5) {
                                Text("sidebar.playlists")
                                    .font(.caption.bold())
                                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                Text("\(collections.playlists.value?.count ?? 0)")
                                    .font(.caption2.bold())
                                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor.opacity(0.65))
                                Image(systemName: "chevron.right")
                                    .font(.caption2.bold())
                                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                    .rotationEffect(.degrees(isPlaylistsExpanded ? 90 : 0))
                                    .opacity(isHoveringPlaylistHeader ? 1 : 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer()

                        Button {
                            showingPlaylistSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                .frame(width: 18, height: 18)
                                .background(.secondary.opacity(0.1))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .opacity(isHoveringPlaylists ? 1 : 0)
                        .allowsHitTesting(isHoveringPlaylists)
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
                    .contentShape(Rectangle())
                    .onHover { isHoveringPlaylistHeader = $0 }
                    .libraryTrackDropGroup(isExpanded: $isPlaylistsExpanded, notice: "请将歌曲拖到具体的播放列表")
                    .popover(isPresented: $showFolderSyncTip, arrowEdge: .trailing) {
                        FeatureTipTextView(
                            title: "播放列表与文件夹同步",
                            text: "由文件夹建立的播放列表会随文件夹更新，新增或移走的歌曲将自动反映在列表中。"
                        ) {
                            FeatureTipStore.shared.markDismissed(.folderPlaylistSync)
                            showFolderSyncTip = false
                        }
                    }
                    .task(id: folderSyncTipTaskID) {
                        await scheduleFolderSyncTipIfNeeded()
                    }
                }

                // Artists Section
                Section {
                    if isArtistsExpanded {
                        let artists = visibleArtists

                        SidebarCollectionSearchField(
                            text: $artistSearchText,
                            placeholder: "搜索艺人"
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 4, trailing: 6))
                        .listRowBackground(Color.clear)

                        Button {
                            handleSelection(.allArtists)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "person.2")
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(width: 18, height: 18)
                                Text("查看全部艺人")
                                    .lineLimit(1)
                                Spacer()
                            }
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                selectionFill(isSelected: currentSelection == .allArtists)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowBackground(Color.clear)

                        ForEach(artists) { artist in
                            Button {
                                handleSelection(.artist(artist.id))
                            } label: {
                                sidebarCollectionRowLabel(
                                    title: artist.name,
                                    isSelected: currentSelection == .artist(artist.id)
                                ) {
                                    SidebarArtworkThumbnail(hash: artist.artworkHash, style: .artist)
                                }
                            }
                            .buttonStyle(.plain)
                            .libraryTrackDropTarget(.artist(artist.id))
                            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                            .listRowBackground(Color.clear)
                            .contextMenuWithVisibleIcons {
                                DownloadMenuItems(downloads: appSession.trackActions.downloads, subject: .page(.artist(artist.id)))
                                Button {
                                    entityEditRequest = .artist(artist.id)
                                } label: {
                                    Label("编辑艺人", systemImage: "info.circle")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    collectionDeletion = .init(kind: .artist, id: artist.id, name: artist.name, trackCount: artist.trackCount)
                                } label: {
                                    Label("sidebar.delete_artist", systemImage: "trash")
                                        .labelStyle(.titleOnly)
                                }
                            }
                        }

                        if artists.isEmpty, !normalizedArtistSearchText.isEmpty {
                            SidebarCollectionSearchEmptyLabel(text: "没有找到艺人")
                                .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                                .listRowBackground(Color.clear)
                        }
                    }
                } header: {
                    Button {
                        withAnimation(microInteractionAnimation) {
                            isArtistsExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text("sidebar.artists")
                                .font(.caption.bold())
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                            Image(systemName: "chevron.right")
                                .font(.caption2.bold())
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                .rotationEffect(.degrees(isArtistsExpanded ? 90 : 0))
                                .opacity(isHoveringArtists ? 1 : 0)
                            Spacer()
                        }
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringArtists = $0 }
                    .libraryTrackDropGroup(isExpanded: $isArtistsExpanded, notice: "请将歌曲拖到具体的艺人")
                }

                // Albums Section
                Section {
                    if isAlbumsExpanded {
                        let albums = visibleAlbums

                        SidebarCollectionSearchField(
                            text: $albumSearchText,
                            placeholder: "搜索专辑"
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 4, trailing: 6))
                        .listRowBackground(Color.clear)

                        Button {
                            handleSelection(.allAlbums)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "square.stack")
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(width: 18, height: 18)
                                Text("查看全部专辑")
                                    .lineLimit(1)
                                Spacer()
                            }
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                selectionFill(isSelected: currentSelection == .allAlbums)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowBackground(Color.clear)

                        ForEach(albums) { album in
                            Button {
                                handleSelection(.album(album.id))
                            } label: {
                                sidebarCollectionRowLabel(
                                    title: album.title,
                                    isSelected: currentSelection == .album(album.id)
                                ) {
                                    SidebarArtworkThumbnail(hash: album.artworkHash, style: .album)
                                }
                            }
                            .buttonStyle(.plain)
                            .libraryTrackDropTarget(.album(album.id))
                            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                            .listRowBackground(Color.clear)
                            .contextMenuWithVisibleIcons {
                                DownloadMenuItems(downloads: appSession.trackActions.downloads, subject: .page(.album(album.id)))
                                Button {
                                    entityEditRequest = .album(album.id)
                                } label: {
                                    Label("编辑专辑", systemImage: "info.circle")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    collectionDeletion = .init(kind: .album, id: album.id, name: album.title, trackCount: album.trackCount)
                                } label: {
                                    Label("sidebar.delete_album", systemImage: "trash")
                                        .labelStyle(.titleOnly)
                                }
                            }
                        }

                        if albums.isEmpty, !normalizedAlbumSearchText.isEmpty {
                            SidebarCollectionSearchEmptyLabel(text: "没有找到专辑")
                                .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                                .listRowBackground(Color.clear)
                        }
                    }
                } header: {
                    Button {
                        withAnimation(microInteractionAnimation) {
                            isAlbumsExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text("sidebar.albums")
                                .font(.caption.bold())
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                            Image(systemName: "chevron.right")
                                .font(.caption2.bold())
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                .rotationEffect(.degrees(isAlbumsExpanded ? 90 : 0))
                                .opacity(isHoveringAlbums ? 1 : 0)
                            Spacer()
                        }
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringAlbums = $0 }
                    .libraryTrackDropGroup(isExpanded: $isAlbumsExpanded, notice: "请将歌曲拖到具体的专辑")
                }
            }
            .listStyle(.sidebar)
            .onScrollGeometryChange(for: ScrollEdgeFadeState.self) { geometry in
                ScrollEdgeFadeState(geometry: geometry, fadeHeight: scrollFadeHeight)
            } action: { _, newState in
                scrollFadeState = newState
            }
            .scrollEdgeFadeMask(scrollFadeState, fadeHeight: scrollFadeHeight)
            .onHover { hovering in
                isHoveringPlaylists = hovering
            }

            sidebarTaskProgressStack
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, hasSidebarTaskProgress ? 8 : 0)

            Divider()

            // Bottom controls
            HStack(spacing: 0) {
                SidebarSetBar(configuration: settings.sidebarSetBarConfiguration) { item in
                    switch item.kind {
                    case .settings:
                        SidebarSetBarHoverableButton(kind: item.kind) {
                            settingsButton(
                                isTipAnchor: item.id == settings.sidebarSetBarConfiguration.items.first(where: { $0.kind == .settings })?.id,
                                showsHelp: false
                            )
                        }
                    case .appearance:
                        SidebarSetBarHoverableButton(kind: item.kind) { appearanceSwitchButton(showsHelp: false) }
                    case .fullscreen:
                        SidebarSetBarHoverableButton(kind: item.kind) { fullscreenButton(showsHelp: false) }
                    case .hdr:
                        SidebarSetBarHDRButton()
                    case .volumeTarget, .soundEffects, .externalPlayback, .backgroundPreparation,
                         .latencyCompensation, .motionArtwork, .systemAppearance, .lyrics:
                        SidebarSetBarHoverableButton(kind: item.kind) {
                            SidebarSetBarButton(kind: item.kind, isSegment: true, showsHelp: false) {
                                switch item.kind {
                                case .volumeTarget:
                                    settings.volumeControlTarget = settings.volumeControlTarget == .app ? .system : .app
                                case .soundEffects:
                                    let controller = appSession.audioDSPController
                                    Task { @MainActor in
                                        await controller.ensureLoaded()
                                        controller.updateConfiguration(commit: true) {
                                            $0.enabled.toggle()
                                        }
                                    }
                                case .externalPlayback:
                                    settings.showPlaybackSourceSwitcher.toggle()
                                case .backgroundPreparation:
                                    settings.backgroundPreparationEnabled.toggle()
                                case .latencyCompensation:
                                    settings.audioLookaheadEnabled.toggle()
                                case .motionArtwork: settings.motionArtworkEnabled.toggle()
                                case .systemAppearance:
                                    settings.appearanceMode = settings.followSystemAppearance
                                        ? (settings.resolvedColorScheme == .dark ? .dark : .light)
                                        : .system
                                    settings.applyAppearanceToAppAndWindows()
                                case .lyrics: AppKitMainSplitWindowController.toggleLyricsVisibility()
                                default: break
                                }
                            }
                        }
                    case .scanLibrary:
                        SidebarSetBarHoverableButton(kind: item.kind) {
                            SidebarSetBarButton(kind: item.kind, isSegment: true, showsHelp: false) {
                                Task { await storeSession?.sync?.scanAll() }
                            }
                            .disabled(storeSession?.sync?.isScanningAll != false)
                        }
                    case .separator: EmptyView()
                    }
                } separator: { _ in
                    Color.clear
                }
                Spacer(minLength: 0)
            }
            .tint(themeStore.accentColor)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        .background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: SidebarWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(SidebarWidthPreferenceKey.self) { width in
            uiState.updateSidebarWidth(width)
        }
        .onAppear {
            loadPlaylistsExpandedForActiveLibrary()
            ensureSelectedPlaylistGroupExpanded()
            scheduleCrashReportSettingsTipIfNeeded()
        }
        .onChange(of: storeSession?.context.id) { _, _ in
            loadPlaylistsExpandedForActiveLibrary()
            ensureSelectedPlaylistGroupExpanded()
            artistSearchText = ""
            albumSearchText = ""
        }
        .onDisappear {
            crashReportTipTask?.cancel()
            crashReportTipTask = nil
            showCrashReportSettingsTip = false
            AppPromptCoordinator.shared.finishTip(.automaticCrashReports)
            AppPromptCoordinator.shared.finishTip(.folderPlaylistSync)
        }
        .onChange(of: showFolderSyncTip) { _, isPresented in
            if !isPresented {
                AppPromptCoordinator.shared.finishTip(.folderPlaylistSync)
            }
        }
        .onChange(of: showCrashReportSettingsTip) { _, isPresented in
            if !isPresented {
                AppPromptCoordinator.shared.finishTip(.automaticCrashReports)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .presentSettingsFromMenu)) { _ in
            openSettings()
        }
        .onChange(of: uiState.pendingSettingsNavigation) { _, request in
            guard let request, !showSettings else { return }
            uiState.pendingSettingsNavigation = nil
            openSettings(category: request.category, anchor: request.anchor)
        }
        .onChange(of: uiState.pendingMenuBarTrackAction) { _, action in
            guard let action else { return }
            uiState.pendingMenuBarTrackAction = nil
            switch action {
            case .editTrack(let trackID):
                Task { menuBarTrackToEdit = await appSession.trackActions.tracks([trackID]).first }
            case .showTrackDetails(let trackID):
                Task { menuBarTrackForDetails = await appSession.trackActions.tracks([trackID]).first }
            case .editExternalPlaybackInfo:
                menuBarShowingExternalInfoEditor = true
            case .showMusicEnrichment:
                if playbackCoordinator.presentation.musicEnrichment != nil {
                    menuBarShowingMusicEnrichment = true
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: false)
        }) {
            SettingsView(
                hasActiveLibrarySession: true,
                initialCategory: settingsInitialCategory,
                initialAnchor: settingsInitialAnchor
            )
                .environment(settings)
                .environment(uiState)
                .environment(\.storeLibrarySession, storeSession)
                .environment(\.libraryTrackActions, appSession.trackActions)
                .environment(storeSession?.thumbnails)
                .environment(playerVM)
                .environment(playbackCoordinator)
                .environment(lyricsVM)
                .environment(ledMeterProvider)
                .environment(cacheServices)
                .environmentObject(appSession)
                .environmentObject(themeStore)
        }
        .sheet(item: $uiState.pendingAudioAreaChoice) { request in
            AudioProgramAreaChoiceView(request: request)
        }
        .sheet(item: $uiState.libraryPlaceChoice) { choice in
            LibraryPlaceChoiceView(choice: choice)
        }
        .sheet(item: $uiState.versionChoice) { choice in
            if let storeSession {
                TrackVersionsView(choice: choice, editor: StoreTrackEditor(session: storeSession), playback: playbackCoordinator)
                    .environmentObject(themeStore)
            }
        }
        .sheet(item: $uiState.shownSongProblems) { problems in
            SongProblemsView(problems: problems, downloads: appSession.trackActions.downloads, onRetry: retrySkippedSongs)
                .environmentObject(themeStore)
        }
        .sheet(isPresented: $showingLibraryImportStatus) {
            LibraryImportStatusDialogView(
                reports: uiState.libraryImportFailureReports,
                tasks: appSession.activeLibraryTasks,
                onClear: { uiState.clearLibraryImportFailureReports() }
            )
            .environmentObject(themeStore)
        }
        .sheet(item: $updateReleaseNotesToShow) { notice in
            UpdateReleaseNotesView(notice: notice)
                .environmentObject(themeStore)
        }
        .onChange(of: settings.enableSystemNowPlayingMode) { _, enabled in
            if !enabled, playbackCoordinator.activeSource == .systemNowPlaying {
                withAnimation(microInteractionAnimation) {
                    playbackCoordinator.setActiveSource(.local)
                }
            }
        }
        .motionAnimation(.microInteraction, value: importEnrichmentService?.hasOutstandingWork)
        .motionAnimation(.microInteraction, value: libraryCompletionService?.showsInSidebar)
        .motionAnimation(.microInteraction, value: uiState.sidebarNotice?.id)
        .motionAnimation(.microInteraction, value: hasSidebarTaskProgress)
        .sheet(item: $menuBarTrackToEdit) { track in
            if let editor = appSession.trackActions.editor {
                editor(track.id).environmentObject(themeStore)
            }
        }
        .sheet(item: $menuBarTrackForDetails) { track in
            TrackDetailDescriptionSheet(track: track)
                .environmentObject(themeStore)
        }
        .sheet(isPresented: $menuBarShowingExternalInfoEditor) {
            ExternalPlaybackInfoEditorView(
                presentation: playbackCoordinator.presentation,
                metadataStore: cacheServices.externalPlaybackMetadataStore,
                onSaved: { onlyOffsetChanged in
                    playbackCoordinator.invalidateExternalPlaybackResolution(onlyOffsetChanged: onlyOffsetChanged)
                }
            )
            .environmentObject(themeStore)
        }
        .sheet(isPresented: $menuBarShowingMusicEnrichment) {
            if let snapshot = playbackCoordinator.presentation.musicEnrichment {
                MusicEnrichmentDetailView(
                    snapshot: snapshot,
                    title: playbackCoordinator.presentation.title,
                    artist: playbackCoordinator.presentation.artist
                )
                .environmentObject(themeStore)
            }
        }
        .sheet(isPresented: $showingPlaylistSheet) {
            if let storeSession {
                PlaylistEditSheet(writes: StoreLibraryWrites(session: storeSession, uiState: uiState),
                                  servers: storeSession.servers?.playlistServers ?? [])
            }
        }
        .sheet(item: $entityEditRequest) { request in
            if let storeSession {
                switch request {
                case .artist(let id):
                    ArtistInfoEditSheet(editor: StoreEntityEditor(session: storeSession), artistID: id)
                        .presentationSizing(.page)
                case .album(let id):
                    AlbumInfoEditSheet(editor: StoreEntityEditor(session: storeSession), albumID: id)
                        .presentationSizing(.page)
                }
            }
        }
        .collectionDeletionConfirmation($collectionDeletion, session: storeSession, uiState: uiState)
        .alert(
            NSLocalizedString("edit.playlist.delete_confirm_title", comment: ""),
            isPresented: Binding(
                get: { playlistDeletion != nil },
                set: { if !$0 { playlistDeletion = nil } }
            ),
            presenting: playlistDeletion
        ) { request in
            Button(NSLocalizedString("edit.playlist.delete_confirm", comment: ""), role: .destructive) {
                playlistDeletion = nil
                guard let storeSession else { return }
                let writes = StoreLibraryWrites(session: storeSession, uiState: uiState)
                Task { await writes.deletePlaylist(request.id) }
            }
            Button(NSLocalizedString("edit.track.cancel", comment: ""), role: .cancel) {
                playlistDeletion = nil
            }
        } message: { playlist in
            Text(playlist.deletionNote)
        }
        .sheet(item: $failedEnrichmentEditRequest) { request in
            // Reuses the exact multi-track metadata editor from the library
            // list so failed enrichment items can be fixed by hand.
            BatchTrackEditSheet(editor: request.editor, trackIDs: request.trackIDs)
        }
        .dismissTextEditingOnOutsideClick()
        .task(id: sidebarThumbnailPrefetchRevision) {
            await prefetchSidebarThumbnails()
        }
        .onChange(of: collectionQueryState, initial: true) { _, state in
            syncCollectionQueries(state)
        }
    }

    private var legacyAppHeader: some View {
        Button {
            uiState.showLibrary()
        } label: {
            Label(Constants.appName, systemImage: "music.pages.fill")
                .font(.headline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.primary, themeStore.accentColor)
        }
        .buttonStyle(.plain)
    }

    private var primaryNavigation: some View {
        VStack(spacing: 2) {
            sidebarNavigationRow(
                title: "主页",
                systemImage: "house",
                selection: .home
            ) {
                handleSelection(.home)
            }

            sidebarNavigationRow(
                title: "sidebar.all_songs",
                systemImage: "music.note.list",
                selection: .allSongs
            ) {
                handleSelection(.allSongs)
            }

            if storeSession?.hasMusicSources == true {
                sidebarNavigationRow(
                    title: "音乐来源",
                    systemImage: "folder",
                    selection: .folders
                ) {
                    handleSelection(.folders)
                }
            }

            sidebarNavigationRow(
                title: "播放历史",
                systemImage: "clock.arrow.circlepath",
                selection: .history
            ) {
                handleSelection(.history)
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 12)
    }

    private func sidebarNavigationRow(
        title: LocalizedStringKey,
        systemImage: String,
        selection: SidebarSelection,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 18, height: 18, alignment: .center)

                Text(title)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
            .padding(.horizontal, 16)
            .frame(height: 32, alignment: .center)
            .background(
                selectionFill(
                    isSelected: currentSelection == selection,
                    shape: .capsule
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
    }

    private var updateSidebarProgress: SidebarTaskProgress? {
        switch updateCoordinator.state {
        case .checking(let manual):
            guard manual else { return nil }
            return SidebarTaskProgress(
                title: "正在检查更新",
                detail: "正在获取最新版本信息",
                fractionCompleted: nil,
                state: .running
            )
        case .downloading(let progress):
            return SidebarTaskProgress(
                title: "正在下载更新",
                detail: "",
                fractionCompleted: progress,
                state: .running
            )
        case .preparing(let progress):
            return SidebarTaskProgress(
                title: "正在准备更新",
                detail: "正在校验安装包",
                fractionCompleted: progress,
                state: .running
            )
        case .installReplyPending:
            return SidebarTaskProgress(
                title: "正在准备退出",
                detail: "正在保存播放状态并关闭辅助进程",
                fractionCompleted: nil,
                state: .running
            )
        case .waitingForTermination(_, let retryInFlight):
            return SidebarTaskProgress(
                title: retryInFlight ? "正在再次退出" : "等待应用退出",
                detail: retryInFlight ? "正在请求安装程序继续更新" : "点击重试以再次退出并完成更新",
                fractionCompleted: nil,
                state: .running
            )
        case .installing:
            return SidebarTaskProgress(
                title: "正在安装更新",
                detail: "应用将退出并在完成后重新启动",
                fractionCompleted: nil,
                state: .running
            )
        case .failed(let failure):
            return SidebarTaskProgress(
                title: failure.title,
                detail: failure.message,
                fractionCompleted: nil,
                state: .failed
            )
        case .idle, .ready, .suppressed:
            return nil
        }
    }

    private var updateProgressDismissAction: (() -> Void)? {
        switch updateCoordinator.state {
        case .checking, .downloading:
            guard updateCoordinator.canCancelCurrentOperation else { return nil }
            return { updateCoordinator.cancelCurrentOperation() }
        case .failed:
            return { updateCoordinator.dismissFailure() }
        default:
            return nil
        }
    }

    private var updateProgressRetryAction: (() -> Void)? {
        if case .waitingForTermination(_, let retryInFlight) = updateCoordinator.state {
            return retryInFlight ? nil : { updateCoordinator.retryTerminatingApplication() }
        }
        guard case .failed = updateCoordinator.state else { return nil }
        return { updateCoordinator.retryFailedUpdate() }
    }

    private var currentUpdateReleaseNotesAction: (() -> Void)? {
        guard updateCoordinator.currentUpdateReleaseNotes != nil else { return nil }
        return {
            guard let notice = self.updateCoordinator.currentUpdateReleaseNotes else { return }
            self.updateReleaseNotesToShow = notice
        }
    }

    private var hasSidebarTaskProgress: Bool {
        uiState.sidebarNotice != nil
            || appSession.whatsNew.isSetAside
            || updateSidebarProgress != nil
            || updateCoordinator.readyUpdate != nil
            || updateCoordinator.postUpdateNotice != nil
            || importEnrichmentService?.hasOutstandingWork == true
            || importEnrichmentService?.completionSummary != nil
            || libraryCompletionService?.showsInSidebar == true
            || activeLibraryImportTask != nil
            || !uiState.libraryImportFailureReports.isEmpty
            || backgroundLoudnessSidebarProgress != nil
            || hasArtworkRenovationForSidebar
    }

    private var work: StoreBackgroundWork? { storeSession?.work }
    private var importEnrichmentService: StoreImportEnrichment? { work?.enrichment }
    private var libraryCompletionService: StoreLibraryCompletion? { work?.completion }

    /// Library-wide loudness measurement running in idle time. A Job the
    /// listener started has its own card above.
    private var backgroundLoudnessSidebarProgress: SidebarTaskProgress? {
        guard let loudness = work?.loudness, loudness.isBackgroundAnalysisVisible,
              !appSession.activeLibraryTasks.contains(where: {
                  !$0.state.isTerminal && $0.kind == .loudnessAnalysis
              }) else { return nil }
        let progress = loudness.progress
        // Only a large library pass interrupts; a short one stays on the
        // Background Tasks page.
        guard progress.remaining >= SidebarTaskVisibility.largeBatchCount else { return nil }
        let done = progress.measured + progress.failed
        let total = max(done + progress.remaining, 1)
        return SidebarTaskProgress(
            title: "正在分析",
            detail: "分析歌曲音量以提供音量均衡",
            fractionCompleted: Double(done) / Double(total),
            state: .running,
            systemImage: "minus.forwardslash.plus"
        )
    }

    private var sidebarTaskProgressStack: some View {
        VStack(spacing: 6) {
            SidebarArtworkRenovationRow()
                .transition(.opacity)
            if let notice = uiState.sidebarNotice {
                SidebarNoticeView(
                    notice: notice,
                    onDismiss: { uiState.dismissSidebarNotice(userInitiated: true) },
                    onAction: {
                        if !uiState.triggerSidebarNoticeAction(notice) {
                            handleSidebarNoticeAction(notice)
                        }
                    }
                )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if appSession.whatsNew.isSetAside {
                SidebarNoticeView(
                    notice: SidebarNotice(
                        message: "\(appSession.whatsNew.announcement.version) 更新导览",
                        style: .feature,
                        actionTitle: "继续查看",
                        destination: nil,
                        isSticky: true,
                        tag: nil,
                        sourceID: nil
                    ),
                    onDismiss: { appSession.whatsNew.close() },
                    onAction: { appSession.whatsNew.reopen() }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let progress = libraryImportSidebarProgress {
                Button {
                    showingLibraryImportStatus = true
                } label: {
                    SidebarTaskProgressView(progress: progress)
                }
                .buttonStyle(.plain)
                .help("点击查看导入状态")
                .transition(.opacity)
            }

            if let progress = backgroundLoudnessSidebarProgress {
                SidebarTaskProgressView(
                    progress: progress,
                    onPause: { work?.loudness.setPausedByListener(true) }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let progress = updateSidebarProgress {
                SidebarTaskProgressView(
                    progress: progress,
                    onDismiss: updateProgressDismissAction,
                    onRetry: updateProgressRetryAction,
                    onShowReleaseNotes: currentUpdateReleaseNotesAction
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let readyUpdate = updateCoordinator.readyUpdate {
                SidebarUpdateReadyView(
                    update: readyUpdate,
                    onInstall: {
                        updateCoordinator.restartAndInstall()
                    },
                    onDismiss: {
                        updateCoordinator.dismissReadyUpdate()
                    },
                    onShowReleaseNotes: currentUpdateReleaseNotesAction
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let notice = updateCoordinator.postUpdateNotice {
                SidebarUpdateCompletedView(
                    notice: notice,
                    onShowReleaseNotes: {
                        updateReleaseNotesToShow = notice
                    },
                    onDismiss: {
                        updateCoordinator.markPostUpdateNoticePresented()
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let importEnrichmentService, importEnrichmentService.hasOutstandingWork {
                // Deferred enrichment runs after the import sheet closes, so
                // this card is the only place its progress appears.
                Button {
                    EnrichmentStatusDialogPresenter.present(service: importEnrichmentService)
                } label: {
                    SidebarTaskProgressView(progress: Self.enrichmentProgress(importEnrichmentService))
                }
                .buttonStyle(.plain)
                .help("点击查看每首歌曲的补全状态")
                .transition(.opacity)
            } else if let importEnrichmentService, let summary = importEnrichmentService.completionSummary {
                SidebarEnrichmentCompletionNotice(
                    summary: summary,
                    onShowFailures: { showFailedEnrichmentEditor(failedTrackIDs: summary.failedTrackIDs) },
                    onDismiss: { importEnrichmentService.dismissCompletionSummary() }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let libraryCompletionService, libraryCompletionService.showsInSidebar {
                SidebarLibraryCompletionRow(service: libraryCompletionService)
                    .transition(.opacity)
            }
        }
    }

    /// Cheap gate for `hasSidebarTaskProgress`: does not read the scheduler's
    /// activity revision, so a background unit starting or pausing does not
    /// re-evaluate the whole sidebar. The progress row itself observes the
    /// revision (see `SidebarArtworkRenovationRow`).
    private var hasArtworkRenovationForSidebar: Bool {
        guard let source = work?.renovation, source.isVisible, !source.isPaused else { return false }
        return appSession.backgroundWorkScheduler.activity(of: .artworkRenovation).running > 0
    }

    /// The latest running task the sidebar shows. Each task kind registers its
    /// own rule (see `SidebarTaskVisibility`); the host applies it and the
    /// anti-flicker delay.
    private var activeLibraryImportTask: LibraryOperationTaskDescriptor? {
        appSession.activeLibraryTasks.reversed().first { task in
            !task.state.isTerminal && appSession.sidebarVisibleTaskIDs.contains(task.id)
        }
    }

    private var libraryImportSidebarProgress: SidebarTaskProgress? {
        if let task = activeLibraryImportTask {
            let title: String
            switch task.kind {
            case .libraryBundleExport: title = "正在导出资料库"
            case .embeddedTagWrite: title = "正在写入音频标签"
            case .sourceScan: title = "正在扫描来源"
            case .ncmConversion: title = "正在转换歌曲"
            case .enrichment: title = "正在补全信息"
            case .automation: title = "正在处理自动化任务"
            case .loudnessAnalysis: title = "正在测量响度"
            default: title = "正在导入歌曲"
            }
            if task.kind == .loudnessAnalysis, let total = task.totalCount, total > 0 {
                let completed = min(task.completedCount ?? 0, total)
                return SidebarTaskProgress(
                    title: title,
                    detail: "\(completed) / \(total)",
                    fractionCompleted: Double(completed) / Double(total),
                    state: .running,
                    systemImage: "waveform"
                )
            }
            return SidebarTaskProgress(
                title: title,
                detail: task.lastCheckpointLabel ?? "正在处理",
                fractionCompleted: nil,
                state: .running
            )
        }

        let failureCount = uiState.libraryImportFailureReports
            .flatMap(\.failures)
            .count
        guard failureCount > 0 else { return nil }
        return SidebarTaskProgress(
            title: "导入有失败",
            detail: "\(failureCount) 项需要查看",
            fractionCompleted: nil,
            state: .failed
        )
    }

    private var playbackSourceSwitcher: some View {
        let metrics = PlaybackSourceSwitcherMetrics.self
        let availableSources: [PlaybackSource] = settings.enableSystemNowPlayingMode
            ? PlaybackSource.allCases
            : [.local, .appleMusic]

        return SlidingSelector(
            segments: availableSources,
            selection: Binding(
                get: { playbackCoordinator.activeSource },
                set: { source in
                    withAnimation(microInteractionAnimation) {
                        playbackCoordinator.setActiveSource(source)
                    }
                }
            ),
            hSpacing: 0,
            background: {
                Color.clear
            },
            knob: {
                Capsule(style: .continuous)
                    .fill(themeStore.accentColor.opacity(currentColorScheme == .dark ? 0.36 : 0.18))
            },
            content: { source, isSelected in
                playbackSourceSegment(source, isSelected: isSelected)
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: metrics.knobHeight)
        .padding(metrics.knobInset)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(currentColorScheme == .dark ? 0.12 : 0.08))
        )
        .frame(maxWidth: .infinity)
        .frame(height: metrics.trayHeight)
        .help(LocalizedStringKey("playback.source.help"))
    }

    private func playbackSourceSegment(_ source: PlaybackSource, isSelected: Bool) -> some View {
        let title = LocalizedStringKey(source.localizedTitleKey)
        let foregroundColor = isSelected ? selectedPlaybackSourceTextColor : Color.secondary
        let isTwoSegmentMode = !settings.enableSystemNowPlayingMode
        let minWidth: CGFloat = {
            switch source {
            case .appleMusic:
                return isTwoSegmentMode ? 80 : 88
            case .local:
                return isTwoSegmentMode ? 80 : 46
            case .systemNowPlaying:
                return 46
            }
        }()

        return Text(title)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .foregroundStyle(foregroundColor)
            .frame(minWidth: minWidth, maxWidth: .infinity)
            .frame(height: PlaybackSourceSwitcherMetrics.knobHeight)
            .contentShape(Rectangle())
    }

    private var selectedPlaybackSourceTextColor: Color {
        currentColorScheme == .dark ? .primary : themeStore.accentColor
    }

    private func settingsButton(isTipAnchor: Bool, showsHelp: Bool) -> some View {
        GlassIconButton(
            systemImage: "gear",
            size: GlassStyleTokens.headerControlHeight,
            iconSize: 14,
            isPrimary: false,
            help: showsHelp ? LocalizedStringKey("sidebar.settings") : nil,
            surfaceVariant: .sidebarBottom
        ) {
            openSettings()
        }
        .accessibilityLabel(Text("sidebar.settings"))
        .symbolEffect(.rotate, value: settingsRotateTrigger)
        .popover(isPresented: Binding(
            get: { isTipAnchor && showCrashReportSettingsTip },
            set: { showCrashReportSettingsTip = $0 }
        ), arrowEdge: .bottom) {
            CrashReportSettingsTipView(
                onOpenSettings: {
                    showCrashReportSettingsTip = false
                    FeatureTipStore.shared.markDismissed(.automaticCrashReports)
                    AppPromptCoordinator.shared.finishTip(.automaticCrashReports)
                    openSettings()
                },
                onDismiss: {
                    showCrashReportSettingsTip = false
                    AppPromptCoordinator.shared.finishTip(.automaticCrashReports)
                }
            )
        }
    }

    private func openSettings() {
        openSettings(category: nil, anchor: nil)
    }

    private func openSettings(category: SettingsCategory?, anchor: String?) {
        settingsInitialCategory = category
        settingsInitialAnchor = anchor
        AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: true)
        settingsRotateTrigger += 1
        showSettings = true
    }

    /// Routes a notice action to the place that can resolve it. Notices
    /// without an explicit destination keep the historical fallback.
    private func handleSidebarNoticeAction(_ notice: SidebarNotice) {
        switch notice.destination {
        case .audioProgramExpansion:
            guard !uiState.pendingAudioExpansions.isEmpty else { return }
            let proposals = uiState.pendingAudioExpansions
            Task { await storeSession?.importer?.reviewSplits(proposals) }
        case .libraryImportStatus:
            showingLibraryImportStatus = true
        case .albumOrderingFailures:
            AlbumOrderingFailureDialogPresenter.present(uiState: uiState, appSession: appSession)
        case .songProblems(let kind):
            uiState.showSongProblems(kind)
        case .retrySkippedSongs:
            retrySkippedSongs()
        case .librarySettings(let anchor):
            openSettings(category: .library, anchor: anchor)
        case .revealPath(let path):
            if !FinderRevealHelper.reveal(path: path) {
                uiState.showSidebarNotice("无法打开文件位置", style: .warning)
            }
        case nil:
            if activeLibraryImportTask != nil || !uiState.libraryImportFailureReports.isEmpty {
                showingLibraryImportStatus = true
            } else {
                openSettings()
            }
        }
    }

    private func retrySkippedSongs() {
        let ids = uiState.takeSkippedSongs()
        playbackCoordinator.playAgain(ids) {
            Task {
                let tracks = await appSession.trackActions.tracks(ids)
                if !tracks.isEmpty { playbackCoordinator.playTracks(tracks) }
            }
        }
    }

    /// The crash-report preference tip anchors to the sidebar Settings button.
    private var canAnchorCrashReportSettingsTip: Bool {
        settings.sidebarSetBarConfiguration.items.contains(where: { $0.kind == .settings })
            && !showSettings
            && !showCrashReportSettingsTip
    }

    private func scheduleCrashReportSettingsTipIfNeeded() {
        crashReportTipTask?.cancel()
        let tip = FeatureTip.automaticCrashReports
        guard canAnchorCrashReportSettingsTip, FeatureTipStore.shared.isEligible(tip) else { return }

        crashReportTipTask = Task { @MainActor in
            try? await Task.sleep(for: tip.presentationDelay)
            guard !Task.isCancelled, canAnchorCrashReportSettingsTip else { return }
            AppPromptCoordinator.shared.requestTip(tip) { [self] in
                guard canAnchorCrashReportSettingsTip else { return false }
                showCrashReportSettingsTip = true
                return true
            }
        }
    }

    private var folderSyncTipTaskID: String {
        let count = collections.playlists.value?.count ?? 0
        guard let storeSession, storeSession.capabilities.followsFolders, count > 0 else { return "inactive" }
        return "\(storeSession.context.id)-\(count)"
    }

    /// Shown once a folder keeps a playlist in step.
    private func scheduleFolderSyncTipIfNeeded() async {
        let tip = FeatureTip.folderPlaylistSync
        guard folderSyncTipTaskID != "inactive", FeatureTipStore.shared.isEligible(tip) else { return }
        do {
            try await Task.sleep(for: tip.presentationDelay)
        } catch {
            return
        }
        guard let sources = try? await storeSession?.read({ try $0.sources().value }), !Task.isCancelled,
              sources.contains(where: { $0.kind == .directory && !$0.bindings.isEmpty })
        else { return }
        AppPromptCoordinator.shared.requestTip(tip) { [self] in
            guard folderSyncTipTaskID != "inactive", !showSettings, !showingPlaylistSheet,
                  !FullscreenWindowManager.shared.usesFullscreenPlayerUI else { return false }
            showFolderSyncTip = true
            return true
        }
    }

    private func appearanceSwitchButton(showsHelp: Bool) -> some View {
        let effectiveManualMode: AppSettings.ManualAppearance = {
            if settings.followSystemAppearance {
                return settings.resolvedColorScheme == .dark ? .dark : .light
            }
            return settings.manualAppearance
        }()
        let icon: String = {
            effectiveManualMode == .dark ? "moon" : "sun.max"
        }()

        let helpText: LocalizedStringKey = {
            effectiveManualMode == .dark ? "sidebar.appearance_dark" : "sidebar.appearance_light"
        }()

        return GlassIconButton(
            systemImage: icon,
            size: GlassStyleTokens.headerControlHeight,
            iconSize: 14,
            isPrimary: true,
            help: showsHelp ? helpText : nil,
            surfaceVariant: .sidebarBottom
        ) {
            let target = nextAppearanceTarget()
            if target == .light {
                appearanceRotateTrigger += 1
            }
            cycleAppearance(to: target)
        }
        .accessibilityLabel(Text(helpText))
        .symbolEffect(.rotate, value: appearanceRotateTrigger)
        .contentTransition(
            .symbolEffect(.replace.magic(fallback: .offUp.byLayer), options: .nonRepeating)
        )
        .motionAnimation(.microInteraction, value: icon)
    }

    private func fullscreenButton(showsHelp: Bool) -> some View {
        GlassIconButton(
            systemImage: "arrow.up.left.and.arrow.down.right",
            size: GlassStyleTokens.headerControlHeight,
            iconSize: 14,
            isPrimary: false,
            help: showsHelp ? LocalizedStringKey("sidebar.fullscreen") : nil,
            surfaceVariant: .sidebarBottom
        ) {
            FullscreenWindowManager.shared.showFullscreenWindow()
        }
        .accessibilityLabel(Text("sidebar.fullscreen"))
    }

    private func cycleAppearance(to target: AppSettings.ManualAppearance) {
        withAnimation(controlAnimation) {
            if settings.followSystemAppearance {
                settings.followSystemAppearance = false
            }
            settings.manualAppearance = target
        }
        settings.applyAppearanceToAppAndWindows()
    }

    private func nextAppearanceTarget() -> AppSettings.ManualAppearance {
        let currentManual: AppSettings.ManualAppearance = {
            if settings.followSystemAppearance {
                return settings.resolvedColorScheme == .dark ? .dark : .light
            }
            return settings.manualAppearance
        }()
        return currentManual == .dark ? .light : .dark
    }

    private func handleSelection(_ item: SidebarSelection) {
        let target: BrowseSelection
        switch item {
        case .history:
            uiState.showPlaybackHistory()
            return
        case .home: target = .home
        case .allSongs: target = .allSongs
        case .folders: target = .folders
        case .allPlaylists: target = .allPlaylists
        case .allAlbums: target = .allAlbums
        case .allArtists: target = .allArtists
        case .playlist(let id): target = .playlist(id)
        case .artist(let id): target = .artist(id)
        case .album(let id): target = .album(id)
        }
        withAnimation(target == browse.selection ? nil : motionPolicy.animation(for: motionTokens[.navigation])) {
            browse.push(target)
        }
        uiState.showLibrary()
    }

    // MARK: - Collection lists

    private struct CollectionQueryState: Hashable {
        var artistsExpanded: Bool
        var albumsExpanded: Bool
        var orders: CollectionOrders
    }

    private var collectionQueryState: CollectionQueryState {
        CollectionQueryState(artistsExpanded: isArtistsExpanded, albumsExpanded: isAlbumsExpanded, orders: browse.collectionOrders)
    }

    /// Playlists always run (the header shows their count); artists and
    /// albums only while their section is open.
    private func syncCollectionQueries(_ state: CollectionQueryState) {
        collections.show(.playlists, for: .sidebar, orders: state.orders)
        if state.artistsExpanded { collections.show(.artists, for: .sidebar, orders: state.orders) } else { collections.hide(.artists, for: .sidebar) }
        if state.albumsExpanded { collections.show(.albums, for: .sidebar, orders: state.orders) } else { collections.hide(.albums, for: .sidebar) }
    }

    private var playlistsExpandedStorageKey: String {
        let libraryID = storeSession?.context.id.uuidString ?? "no-library"
        return "sidebar.playlists.expanded.\(libraryID)"
    }

    private func loadPlaylistsExpandedForActiveLibrary() {
        let stored = UserDefaults.standard.object(forKey: playlistsExpandedStorageKey) as? Bool
        isPlaylistsExpanded = stored ?? true
    }

    private func setPlaylistsExpanded(_ expanded: Bool) {
        withAnimation(controlAnimation) {
            isPlaylistsExpanded = expanded
        }
        UserDefaults.standard.set(expanded, forKey: playlistsExpandedStorageKey)
    }

    /// Spec 4.2: a selected playlist keeps its group open.
    private func ensureSelectedPlaylistGroupExpanded() {
        guard case .playlist = browse.selection, !isPlaylistsExpanded else { return }
        setPlaylistsExpanded(true)
    }

    private var currentSelection: SidebarSelection {
        if uiState.contentMode == .playbackHistory {
            return .history
        }
        switch browse.selection {
        case .home: return .home
        case .allPlaylists: return .allPlaylists
        case .allAlbums: return .allAlbums
        case .allArtists: return .allArtists
        case .allSongs: return .allSongs
        case .folders: return .folders
        case .playlist(let id): return .playlist(id)
        case .artist(let id): return .artist(id)
        case .album(let id): return .album(id)
        }
    }

    private enum SidebarSelectionHighlightShape {
        case capsule
        case roundedRectangle
    }

    @ViewBuilder
    private func selectionFill(
        isSelected: Bool,
        shape: SidebarSelectionHighlightShape = .roundedRectangle
    ) -> some View {
        let fill = isSelected ? themeStore.selectionFill : Color.clear
        Group {
            switch shape {
            case .capsule:
                Capsule(style: .continuous)
                    .fill(fill)
            case .roundedRectangle:
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(fill)
            }
        }
        .motionAnimation(.microInteraction, value: isSelected)
    }

    private var normalizedArtistSearchText: String {
        artistSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedAlbumSearchText: String {
        albumSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleArtists: [ArtistRow] {
        let artists = collections.artists.value ?? []
        let query = normalizedArtistSearchText
        guard !query.isEmpty else { return artists }
        return artists.filter { $0.name.localizedStandardContains(query) }
    }

    private var visibleAlbums: [AlbumRow] {
        let albums = collections.albums.value ?? []
        let query = normalizedAlbumSearchText
        guard !query.isEmpty else { return albums }
        return albums.filter {
            $0.title.localizedStandardContains(query)
                || $0.artist.localizedStandardContains(query)
        }
    }

    /// Changes only when an open section's order or membership changes, so
    /// ordinary library refreshes do not restart prefetch.
    private var sidebarThumbnailPrefetchRevision: [String] {
        (isArtistsExpanded ? visibleArtists.prefix(Self.thumbnailPrefetchCount).compactMap(\.artworkHash) : [])
            + (isAlbumsExpanded ? visibleAlbums.prefix(Self.thumbnailPrefetchCount).compactMap(\.artworkHash) : [])
    }

    /// Roughly two sidebar viewports: cover a normal scroll without reading
    /// the whole library's artwork when a section opens.
    private static let thumbnailPrefetchCount = 32

    private func prefetchSidebarThumbnails() async {
        _ = await thumbnails?.images(for: sidebarThumbnailPrefetchRevision)
    }

    /// Playlist, artist and album rows share one label so the selected row can
    /// reuse the track-title marquee, feathered edges included.
    private func sidebarCollectionRowLabel<Thumbnail: View>(
        title: String,
        isSelected: Bool,
        serverName: String? = nil,
        @ViewBuilder thumbnail: () -> Thumbnail
    ) -> some View {
        HStack(spacing: 9) {
            thumbnail()
            if isSelected {
                SeamlessMarqueeText(
                    text: title,
                    style: .body,
                    fontWeight: .regular,
                    color: themeStore.appForegroundPalette.primaryColor
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            } else {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            if let serverName {
                Image(systemName: "server.rack")
                    .font(.caption2)
                    .foregroundStyle(themeStore.appForegroundPalette.tertiaryColor)
                    .help(serverName)
                    .accessibilityLabel(serverName)
            }
        }
        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(selectionFill(isSelected: isSelected))
        .contentShape(Rectangle())
    }

    private func play(_ playlist: PlaylistRow) {
        guard let storeSession else { return }
        Task { @MainActor in
            do {
                let tracks = try await storeSession.tracks(in: .playlist(playlist.id))
                playbackCoordinator.playRandomTracks(
                    tracks,
                    libraryQueueSource: .librarySelection("sidebar-playlist-\(playlist.id)")
                )
            } catch {
                Log.error("[Sidebar] playlist not played: \(error)", category: .library)
            }
        }
    }

    private static func enrichmentProgress(_ service: StoreImportEnrichment) -> SidebarTaskProgress {
        let progress = service.progress
        let fraction = progress.total > 0
            ? Double(progress.completed) / Double(progress.total)
            : nil
        return SidebarTaskProgress(
            title: "正在补全导入内容",
            detail: progress.sidebarText,
            fractionCompleted: fraction,
            state: .running
        )
    }

    private func showFailedEnrichmentEditor(failedTrackIDs: [UUID]) {
        guard !failedTrackIDs.isEmpty, let storeSession else { return }
        failedEnrichmentEditRequest = FailedEnrichmentEditRequest(
            editor: StoreTrackEditor(session: storeSession), trackIDs: failedTrackIDs)
    }

}

// MARK: - Sidebar Selection

private enum SidebarEntityEditRequest: Identifiable {
    case artist(String)
    case album(String)

    var id: String {
        switch self {
        case .artist(let id): "artist-" + id
        case .album(let id): "album-" + id
        }
    }
}

private struct FailedEnrichmentEditRequest: Identifiable {
    let id = UUID()
    let editor: StoreTrackEditor
    let trackIDs: [UUID]
}

/// Notice shown after all background enrichment finishes.
/// Automatically dismisses after 6 seconds when all tracks succeed; stays
/// until dismissed when any part failed, allowing the user to inspect failures.
private struct SidebarEnrichmentCompletionNotice: View {
    let summary: ImportEnrichmentCompletionSummary
    let onShowFailures: () -> Void
    let onDismiss: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    /// Songs without some metadata are common, so they get no warning color.
    private var tint: Color { summary.failedCount > 0 ? themeStore.accentColor : .green }

    var body: some View {
        // Title row and action row stack vertically — the sidebar is too
        // narrow to fit icon + title + action + close on one line.
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: summary.failedCount > 0 ? "info.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)

                Text(summary.failedCount > 0 ? "部分内容未找到部分元数据" : "歌曲信息补全完毕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                .help("关闭")
            }

            if summary.failedCount > 0 {
                HStack {
                    Spacer(minLength: 0)

                    Button("查看 \(summary.failedCount) 首") {
                        onShowFailures()
                    }
                    .buttonStyle(
                        SidebarNoticeCapsuleButtonStyle(
                            accentColor: themeStore.accentColor,
                            accentNSColor: themeStore.accentNSColor
                        )
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.08))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if summary.failedCount > 0 {
                onShowFailures()
            }
        }
    }
}

private enum SidebarSelection: Hashable {
    case home
    case allSongs
    case folders
    case history
    case allPlaylists
    case allAlbums
    case allArtists
    case playlist(String)
    case artist(String)
    case album(String)
}

private struct SidebarCollectionSearchField: View {
    @Binding var text: String
    let placeholder: String
    @EnvironmentObject private var themeStore: ThemeStore
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)
                .onChange(of: isFocused) { _, isFocused in
                    // Inside a list AppKit gives the field editor an opaque
                    // background, a box on top of the capsule.
                    guard isFocused, let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                          editor.isFieldEditor else { return }
                    editor.drawsBackground = false
                }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            themeStore.appForegroundPalette.secondaryColor.opacity(0.10),
            in: Capsule(style: .continuous)
        )
        .contentShape(Capsule(style: .continuous))
    }
}

private struct SidebarCollectionSearchEmptyLabel: View {
    let text: String
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
    }
}

/// A sidebar row's 24 pt artwork, by hash from the library's thumbnails.
private struct SidebarArtworkThumbnail: View {
    enum Style { case playlist, artist, album }

    let hash: String?
    let style: Style

    @State private var image: NSImage?
    @Environment(LibraryThumbnails.self) private var thumbnails: LibraryThumbnails?
    @Environment(\.displayScale) private var displayScale

    private let side: CGFloat = 24

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if style == .playlist {
                Image(systemName: "music.note.list")
                    .font(.system(size: 15, weight: .medium))
            }
        }
        .frame(width: side, height: side)
        .clipShape(style == .artist ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 5, style: .continuous)))
        .task(id: hash) {
            guard let hash else { image = nil; return }
            let loaded = await thumbnails?.image(for: hash, pixelSize: Int((side * displayScale).rounded(.up)))
            guard !Task.isCancelled else { return }
            image = loaded
        }
        .accessibilityHidden(true)
    }
}

private struct SidebarNoticeView: View {
    let notice: SidebarNotice
    let onDismiss: () -> Void
    let onAction: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    private var symbolName: String {
        if let systemImage = notice.systemImage {
            return systemImage
        }
        return switch notice.style {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .feature: "sparkles"
        }
    }

    private var cardBackgroundColor: Color {
        switch notice.style {
        case .feature:
            return themeStore.accentColor.opacity(0.09)
        case .success, .info, .warning:
            return themeStore.appForegroundPalette.primaryColor.opacity(0.055)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: notice.detail == nil ? .center : .top, spacing: 8) {
                Image(systemName: symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(notice.style == .warning ? Color.orange : themeStore.accentColor)
                    .padding(.top, notice.detail == nil ? 0 : 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(notice.message)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                        .fixedSize(horizontal: false, vertical: true)

                    if let detail = notice.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)

                if notice.isSticky {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }
            }

            if let actionTitle = notice.actionTitle {
                HStack {
                    Spacer(minLength: 0)

                    Button(actionTitle, action: onAction)
                        .buttonStyle(
                            notice.style == .warning
                                ? SidebarNoticeCapsuleButtonStyle(fillColor: Color.orange, labelColor: .white)
                                : SidebarNoticeCapsuleButtonStyle(
                                    accentColor: themeStore.accentColor,
                                    accentNSColor: themeStore.accentNSColor
                                )
                        )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(cardBackgroundColor)
        )
    }
}

private struct SidebarUpdateCompletedView: View {
    let notice: UpdateReleaseNotesNotice
    let onShowReleaseNotes: () -> Void
    let onDismiss: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green)

                Text("更新成功")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                .help("关闭")
            }

            Text("已更新到 \(notice.version)")
                .font(.caption)
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)

            HStack {
                Spacer(minLength: 0)

                Button("查看更新日志", action: onShowReleaseNotes)
                    .buttonStyle(
                        SidebarNoticeCapsuleButtonStyle(
                            accentColor: themeStore.accentColor,
                            accentNSColor: themeStore.accentNSColor
                        )
                    )
                    .help("查看更新日志")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.green.opacity(0.08))
        )
    }
}

private struct SidebarUpdateReadyView: View {
    let update: UpdateReadyMetadata
    let onInstall: () -> Void
    let onDismiss: () -> Void
    let onShowReleaseNotes: (() -> Void)?

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(themeStore.accentColor)

                Text("新版本 \(update.version) 已准备好")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                .help("删除并忽略此版本")
            }

            HStack(spacing: 10) {
                if let onShowReleaseNotes {
                    Button("查看更新日志", action: onShowReleaseNotes)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(themeStore.accentColor)
                        .help("查看更新日志")
                }

                Spacer(minLength: 0)

                Button("立即重启更新", action: onInstall)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(
                        SidebarNoticeCapsuleButtonStyle(
                            accentColor: themeStore.accentColor,
                            accentNSColor: themeStore.accentNSColor
                        )
                    )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(themeStore.appForegroundPalette.primaryColor.opacity(0.055))
        )
    }
}

private struct SidebarNoticeCapsuleButtonStyle: ButtonStyle {
    let fillColor: Color
    let labelColor: Color

    init(fillColor: Color, labelColor: Color) {
        self.fillColor = fillColor
        self.labelColor = labelColor
    }

    init(accentColor: Color, accentNSColor: NSColor) {
        self.fillColor = accentColor
        self.labelColor = Color(nsColor: SemanticPaletteFactory.accentForeground(on: accentNSColor))
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.semibold))
            .foregroundStyle(labelColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(fillColor)
            )
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(Capsule(style: .continuous))
    }
}

private typealias SidebarUpdateInstallButtonStyle = SidebarNoticeCapsuleButtonStyle

/// Artwork renovation progress row.
///
/// Isolated on purpose: it reads the background scheduler's activity revision,
/// which advances on every unit start, pause and resume. Reading that from
/// `SidebarView.body` made the whole sidebar re-evaluate whenever background
/// work advanced.
private struct SidebarArtworkRenovationRow: View {
    @EnvironmentObject private var appSession: AppSessionHost

    var body: some View {
        if let source = source {
            SidebarTaskProgressView(
                progress: SidebarTaskProgress(
                    title: "正在翻新资料库封面",
                    detail: "已检查 \(source.completed)/\(source.total) 首",
                    fractionCompleted: source.isReady
                        ? Double(source.completed) / Double(max(1, source.total))
                        : nil,
                    state: .running,
                    systemImage: "photo.badge.arrow.down"
                ),
                onShowDetails: { ArtworkRenovationDialogPresenter.present(source: source) }
            )
        }
    }

    private var source: StoreArtworkRenovation? {
        let scheduler = appSession.backgroundWorkScheduler
        // Activity is stored outside Observation; its revision publishes
        // starts, scheduler pauses, resumes and completions without polling.
        _ = scheduler.activityRevision
        guard let source = appSession.storeSession?.work?.renovation,
              source.isVisible, !source.isPaused,
              scheduler.activity(of: .artworkRenovation).running > 0 else { return nil }
        return source
    }
}

private struct SidebarLibraryCompletionRow: View {
    let service: StoreLibraryCompletion
    @EnvironmentObject private var appSession: AppSessionHost

    var body: some View {
        Button {
            LibraryCompletionDialogPresenter.present(service: service, appSession: appSession)
        } label: {
            SidebarTaskProgressView(progress: progress)
        }
        .buttonStyle(.plain)
        .help("查看补全详情")
    }

    private var progress: SidebarTaskProgress {
        if let result = service.result {
            return SidebarTaskProgress(
                title: result.cancelled ? "全库补全已停止" : "全库补全完成",
                detail: "已检查 \(result.processedTrackCount) 首",
                fractionCompleted: nil,
                state: result.cancelled ? .reminder : (result.failureCount == 0 ? .completed : .failed)
            )
        }

        let progress = service.progress
        return SidebarTaskProgress(
            title: service.isStopping ? "正在停止全库补全" : "正在补全本地曲库",
            detail: progress.detail,
            fractionCompleted: progress.totalCount > 0 ? progress.fractionCompleted : nil,
            state: .running,
            systemImage: "arrow.triangle.2.circlepath"
        )
    }
}

private struct SidebarTaskProgressView: View {
    let progress: SidebarTaskProgress
    let onDismiss: (() -> Void)?
    let onRetry: (() -> Void)?
    let onShowReleaseNotes: (() -> Void)?
    let onPause: (() -> Void)?
    let onShowDetails: (() -> Void)?

    @EnvironmentObject private var themeStore: ThemeStore

    init(
        progress: SidebarTaskProgress,
        onDismiss: (() -> Void)? = nil,
        onRetry: (() -> Void)? = nil,
        onShowReleaseNotes: (() -> Void)? = nil,
        onPause: (() -> Void)? = nil,
        onShowDetails: (() -> Void)? = nil
    ) {
        self.progress = progress
        self.onDismiss = onDismiss
        self.onRetry = onRetry
        self.onShowReleaseNotes = onShowReleaseNotes
        self.onPause = onPause
        self.onShowDetails = onShowDetails
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                statusIcon

                Text(progress.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if let percentageText = progress.percentageText {
                    Text(percentageText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                }

                if let onRetry {
                    Button(action: onRetry) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(themeStore.accentColor)
                    .help("重新检查更新")
                }

                if let onPause {
                    Button(action: onPause) {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                    .help("暂停分析")
                    .accessibilityLabel("暂停分析")
                }

                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                    .help("关闭")
                }
            }

            if let fraction = progress.fractionCompleted {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(themeStore.accentColor)
            }

            if !progress.detail.isEmpty || onShowDetails != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if !progress.detail.isEmpty {
                        Text(progress.detail)
                            .font(.caption)
                            .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 0)

                    if let onShowDetails {
                        Button("查看详情", action: onShowDetails)
                            .buttonStyle(SidebarNoticeCapsuleButtonStyle(
                                accentColor: themeStore.accentColor, accentNSColor: themeStore.accentNSColor
                            ))
                            .fixedSize()
                    }
                }
            }

            if let onShowReleaseNotes {
                HStack {
                    Spacer(minLength: 0)

                    Button("查看更新日志", action: onShowReleaseNotes)
                        .buttonStyle(
                            SidebarNoticeCapsuleButtonStyle(
                                accentColor: themeStore.accentColor,
                                accentNSColor: themeStore.accentNSColor
                            )
                        )
                        .help("查看更新日志")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(themeStore.appForegroundPalette.primaryColor.opacity(0.055))
        )
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch progress.state {
        case .running:
            if progress.fractionCompleted == nil {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .tint(themeStore.accentColor)
            } else {
                Image(systemName: progress.systemImage ?? "arrow.down.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(themeStore.accentColor)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)
        case .reminder:
            Image(systemName: "bell.badge")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(themeStore.accentColor)
        }
    }
}

private enum PlaybackSourceSwitcherMetrics {
    static let trayHeight: CGFloat = 32
    static let knobInset: CGFloat = 3
    static let knobHeight: CGFloat = trayHeight - knobInset * 2
}

private struct SidebarWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = Constants.Layout.sidebarDefaultWidth

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Preview
