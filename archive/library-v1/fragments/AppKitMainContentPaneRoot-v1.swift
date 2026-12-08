// Archived from AppKit/AppKitMainSplitPanes.swift (4a step 10): the v1 content pane over LibraryViewModel and PlaylistPageController.

    let pageController: PlaylistPageController

    var body: some View {
        let uiState = appSession.uiState
        Group {
            if let libraryVM = appSession.libraryVM,
               let playerVM = appSession.playerVM,
               let playbackCoordinator = appSession.playbackCoordinator,
               let lyricsVM = appSession.lyricsVM,
               let ledMeterProvider = appSession.ledMeterProvider,
               let importEnrichmentService = appSession.importEnrichmentService,
               let cacheServices = appSession.cacheServices,
               let skinManager = appSession.skinManager {
                contentView(
                    uiState: uiState,
                    libraryVM: libraryVM,
                    playerVM: playerVM,
                    playbackCoordinator: playbackCoordinator,
                    lyricsVM: lyricsVM,
                    ledMeterProvider: ledMeterProvider,
                    importEnrichmentService: importEnrichmentService,
                    cacheServices: cacheServices,
                    skinManager: skinManager
                )
            } else if let storeSession = appSession.storeSession {
                StoreLibraryContentPane(session: storeSession)
            } else {
                NoLibraryContentPane(appSession: appSession)
            }
        }
        .sheet(isPresented: $appSession.isLibraryRepairPresented) {
            LibraryRepairSheet(appSession: appSession)
                .environmentObject(themeStore)
        }
    }

    /// True when the active library selection is `.home` and content mode is
    /// `.library`. The center pane renders a transparent placeholder in that
    /// case (the real `HomeView` lives in the full-window Home host) and the
    /// passthrough hosting view forwards clicks to the host below.
    private func isHomeMode(uiState: UIStateViewModel, libraryVM: LibraryViewModel) -> Bool {
        uiState.contentMode == .library && libraryVM.currentSelection == .home
    }

    private func pageDestinationIdentity(
        uiState: UIStateViewModel,
        libraryVM: LibraryViewModel,
        homeSearchActive: Bool
    ) -> String {
        switch uiState.contentMode {
        case .playbackHistory:
            return "playback-history"
        case .nowPlaying:
            return "now-playing"
        case .library:
            switch libraryVM.currentSelection {
            case .home:
                return homeSearchActive ? "home-search" : "home"
            case .allPlaylists:
                return "all-playlists"
            case .allAlbums:
                return "all-albums"
            case .allArtists:
                return "all-artists"
            case .folders:
                return "folders"
            case .allSongs, .playlist, .artist, .album:
                // These pages share one stateful detail host. Selection changes
                // are handled by PlaylistDetailView without rebuilding its owner.
                return "library-detail"
            }
        }
    }

    private func contentView(
        uiState: UIStateViewModel,
        libraryVM: LibraryViewModel,
        playerVM: PlayerViewModel,
        playbackCoordinator: PlaybackCoordinator,
        lyricsVM: LyricsViewModel,
        ledMeterProvider: LEDMeterServiceProvider,
        importEnrichmentService: ImportEnrichmentService,
        cacheServices: LibraryCacheServices,
        skinManager: SkinManager
    ) -> some View {
        let homeMode = isHomeMode(uiState: uiState, libraryVM: libraryVM)
        let homeSearchActive = homeMode
            && !pageController.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let destinationIdentity = pageDestinationIdentity(
            uiState: uiState,
            libraryVM: libraryVM,
            homeSearchActive: homeSearchActive
        )
        let selectionIdentity = libraryVM.currentSelection.selectionIdentity(in: libraryVM)
        let detailReady = pageController.page?.selection == libraryVM.currentSelection
            && !pageController.isSelectionTransitioning
        let isDetail = destinationIdentity == "library-detail" || homeSearchActive
        let readiness = isDetail
            ? (detailReady || libraryVM.loadingPhase.isFailed)
            : (uiState.contentMode != .playbackHistory || !appSession.playbackHistoryViewModel.isLoading)
        let presentationRevision = "\(destinationIdentity)-\(selectionIdentity)"

        let base = ZStack(alignment: .bottomLeading) {
            // Transparent center-rect probe. Reports the center pane's
            // presence so the center pane keeps its normal layout footprint.
            // AppKitMainSplitViewController publishes the center rect
            // synchronously from the split view frames; doing it here with a
            // SwiftUI geometry callback lags during live window resize.
            Color.clear
                .allowsHitTesting(false)

            PagePresentation(
                revision: presentationRevision,
                isPresented: (!homeMode || homeSearchActive) && readiness
            ) {
              Group {
                switch uiState.contentMode {
                case .library:
                    switch libraryVM.currentSelection {
                    case .home:
                        if homeSearchActive {
                            PlaylistDetailView(pageController: pageController)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .id("appkit-main-home-search")
                        } else {
                            // The real HomeView is rendered by
                            // HomeFullWindowRoot in the AppKit window's
                            // full-window Home host. The center pane only
                            // contributes a transparent passthrough here so
                            // hits/scrolls fall through to that host below.
                            Color.clear
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .allowsHitTesting(false)
                                .id("appkit-main-home")
                        }
                    case .allPlaylists:
                        AllPlaylistsView(pageController: pageController)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .id("appkit-main-all-playlists")
                    case .allAlbums:
                        AllAlbumsView(pageController: pageController)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .id("appkit-main-all-albums")
                    case .allArtists:
                        AllArtistsView(pageController: pageController)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .id("appkit-main-all-artists")
                    case .folders:
                        ReferencedFolderView(appSession: appSession, pageController: pageController)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .id("appkit-main-referenced-folders")
                    case .allSongs, .playlist, .artist, .album:
                        PlaylistDetailView(pageController: pageController)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                case .playbackHistory:
                    PlaybackHistoryView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .id("appkit-main-playback-history")
                case .nowPlaying:
                    GeometryReader { proxy in
                        NowPlayingHostView(
                            mainContentWidth: proxy.size.width,
                            artBackgroundIsUltraDark: settings.nowPlayingArtBackgroundEnabled
                                && artBackgroundController.isUltraDarkActive
                        )
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .ignoresSafeArea(.container, edges: .top)
                    }
                    .ignoresSafeArea(.container, edges: .top)
                    .id("appkit-main-nowplaying")
                }
              }
            } placeholder: {
                if destinationIdentity == "library-detail" || homeSearchActive {
                    PlaylistDetailSkeletonView(showHeader: libraryVM.currentSelection != .allSongs && !homeSearchActive)
                }
            }

            // The window mini player is fixed: author scenes lay out above it and never replace it.
            //
            // While the embedded fullscreen surface covers it, the mini player is
            // invisible, so it must leave the view tree: it observes the
            // now-playing presentation, progress and artwork, and staying
            // mounted made every track switch rebuild a subtree nobody sees.
            if !fullscreenWindowManager.isWindowedFullscreenActive {
                GeometryReader { proxy in
                    MiniPlayerView()
                        .onGeometryChange(for: CGRect.self) { geometry in
                            geometry.frame(in: .global)
                        } action: { newRect in
                            HomeWindowLayoutState.shared.setMiniPlayerFrame(newRect)
                        }
                        .frame(maxWidth: proxy.size.width, alignment: .leading)
                        .padding(.leading, GlassStyleTokens.miniPlayerHorizontalPadding)
                        .padding(.trailing, GlassStyleTokens.miniPlayerHorizontalPadding)
                        .padding(.bottom, 12)
                        .modifier(
                            EmbeddedFullscreenMiniPlayerRetraction(
                                isRetracted: fullscreenWindowManager.isWindowMiniPlayerRetracted
                            )
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }

            if fullscreenWindowManager.isEmbeddedFullscreenSurfaceMounted {
                EmbeddedFullscreenSurface {
                    FullscreenPlayerView(hostContext: .embeddedWindow) {
                        fullscreenWindowManager.closeFullscreenPlayerInWindow()
                    }
                    .environment(AppSettings.shared)
                    .environment(appSession.uiState)
                    .environment(libraryVM)
                    .environment(playerVM)
                    .environment(playbackCoordinator)
                    .environment(lyricsVM)
                    .environment(ledMeterProvider)
                    .environment(importEnrichmentService)
                    .environment(cacheServices)
                    .environment(skinManager)
                    .environment(cacheServices.coverDownloadService)
                    .environment(cacheServices.netEaseCoverService)
                    .environmentObject(themeStore)
                    .environment(\.libraryPresentedAccentColor, themeStore.accentColor)
                    .modelContainer(appSession.sharedModelContainer)
                    .tint(themeStore.accentColor)
                    .accentColor(themeStore.accentColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(1)
            }
        }

        let withAppear: some View = base
            .onAppear {
                applyAppearanceToWindows()
                syncThemeStoreWithSwiftUIColorScheme(swiftUIColorScheme)
                syncFullscreenWindowEditorDependencies()
                HomeWindowLayoutState.shared.setEmbeddedFullscreenActive(
                    fullscreenWindowManager.isWindowedFullscreenActive
                )
                HomeWindowLayoutState.shared.setHomeMode(homeMode)
                HomeWindowLayoutState.shared.setHomeSearchActive(homeSearchActive)
                if shouldTriggerArtBackgroundTransition(playbackCoordinator: playbackCoordinator, uiState: uiState) {
                    _ = markNowPlayingArtBackgroundPresentationIfNeeded()
                }
            }
            .onChange(of: homeMode) { _, newValue in
                HomeWindowLayoutState.shared.setHomeMode(newValue)
            }
            .onChange(of: homeSearchActive) { _, newValue in
                HomeWindowLayoutState.shared.setHomeSearchActive(newValue)
            }
            .onChange(of: libraryVM.searchResetTrigger) { _, _ in
                pageController.clearSearchAndRebuildIfNeeded(reason: "search-reset")
            }

        let withSettingsChanges: some View = withAppear
            .onChange(of: settings.followSystemAppearance) { (_: Bool, _: Bool) in
                applyAppearanceToWindows()
            }
            .onChange(of: settings.manualAppearance) { (_: AppSettings.ManualAppearance, _: AppSettings.ManualAppearance) in
                applyAppearanceToWindows()
            }
            .onChange(of: settings.globalArtworkTintEnabled) { (_: Bool, _: Bool) in
                Task { @MainActor in
                    await themeStore.refreshPalette(reason: "global_artwork_tint_toggle")
                }
            }

        let withTasks: some View = withSettingsChanges
            .task(id: libraryVM.state) {
                guard libraryVM.state == .loading else { return }
                // Avoid double-reload when reloadLibrary() is already in progress.
                guard libraryVM.loadingPhase.isIdle || libraryVM.loadingPhase.isFailed else { return }
                await libraryVM.load()
            }
            .onChange(of: libraryVM.lastLoadingError, initial: true) { _, message in
                guard let message else {
                    uiState.dismissSidebarNotice(tag: .libraryScan)
                    return
                }
                uiState.showSidebarNotice(
                    message,
                    style: .warning,
                    actionTitle: "检查资料库",
                    destination: .libraryRepair,
                    isSticky: true,
                    tag: .libraryScan
                )
            }
            .onChange(of: swiftUIColorScheme) { (_: ColorScheme, newScheme: ColorScheme) in
                syncThemeStoreWithSwiftUIColorScheme(newScheme)
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryTrackDidUpdate)) { notification in
                guard let trackID = notification.userInfo?["trackID"] as? UUID else { return }
                guard let refreshedTrack = libraryVM.visibleTrack(id: trackID) else {
                    return
                }
                playerVM.refreshTracks([refreshedTrack])
            }
            // Theme/artwork updates depend on playbackCoordinator.presentation, which the
            // 0.25s presentationTimer reassigns during playback. Subscribing to it here
            // would invalidate this body every 0.25s, reinstantiating PlaylistDetailView
            // and tearing down the open contextMenu's hover state. Isolate it in a tiny
            // child view so only that child re-renders on presentation ticks.
            .background(PlaybackThemeArtworkWatcher())

        let withEvents: some View = withTasks
            .onChange(of: uiState.contentMode) { (_: ContentMode, newValue: ContentMode) in
                handleContentModeChange(newValue, playbackCoordinator: playbackCoordinator, uiState: uiState)
            }
            // Follow the committed presentation so the background crossfade
            // starts in the same frame as the cover, palette and lyric
            // document instead of ahead of them on the raw audio track change.
            .onChange(of: playbackCoordinator.stablePresentation.localTrack?.id) { (_: UUID?, newTrackID: UUID?) in
                if shouldTriggerArtBackgroundTransition(playbackCoordinator: playbackCoordinator, uiState: uiState) {
                    artBackgroundController.triggerTransition(
                        for: playbackCoordinator.stablePresentation.source == .local ? newTrackID : nil
                    )
                }
            }
            .onChange(of: settings.nowPlayingArtBackgroundEnabled) { (_: Bool, enabled: Bool) in
                if enabled && shouldTriggerArtBackgroundTransition(playbackCoordinator: playbackCoordinator, uiState: uiState) {
                    artBackgroundController.triggerTransition()
                }
            }
            .onChange(of: fullscreenWindowManager.presentationMode) { (_: FullscreenWindowManager.PresentationMode, mode: FullscreenWindowManager.PresentationMode) in
                HomeWindowLayoutState.shared.setEmbeddedFullscreenActive(mode == .embeddedInWindow)
                if mode == .none && shouldTriggerArtBackgroundTransition(playbackCoordinator: playbackCoordinator, uiState: uiState) {
                    artBackgroundController.triggerTransition()
                }
            }

        return withEvents
            .environment(AppSettings.shared)
            .environment(appSession.uiState)
            .environment(appSession.homeVM)
            .environment(appSession.playbackHistoryStore)
            .environment(appSession.playbackHistoryViewModel)
            .environment(libraryVM)
            .environment(playerVM)
            .environment(playbackCoordinator)
            .environment(lyricsVM)
            .environment(ledMeterProvider)
            .environment(importEnrichmentService)

            .environment(cacheServices)
            .environment(skinManager)
            .environment(cacheServices.coverDownloadService)
            .environment(cacheServices.netEaseCoverService)
            .environmentObject(themeStore)
            .environment(\.libraryPresentedAccentColor, themeStore.accentColor)
            .modelContainer(appSession.sharedModelContainer)
            .tint(themeStore.accentColor)
            .accentColor(themeStore.accentColor)
            .preferredColorScheme(settings.colorScheme)
