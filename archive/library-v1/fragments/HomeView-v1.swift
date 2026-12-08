// Archived from Views/Home/HomeView.swift (Library V2 4a step 10).
// The v1 Home root: content from HomeViewModel, actions on LibraryViewModel.

/// Home on a v1 library: `HomeViewModel` snapshots the library when Home
/// becomes visible and after library changes.
struct HomeView: View {
    @Environment(LibraryViewModel.self) private var libraryVM
    @Environment(PlayerViewModel.self) private var playerVM
    @Environment(UIStateViewModel.self) private var uiState
    /// Command owner only. Keep it as a plain dependency in Home: reading the
    /// observable coordinator from the Home root would subscribe the whole
    /// page to its 4 Hz live presentation samples.
    let playbackCoordinator: PlaybackCoordinator
    @Environment(LibraryCacheServices.self) private var cacheServices

    @Environment(HomeViewModel.self) private var homeVM
    @State private var didPassStartupGate = false
    @State private var startupFallbackExpired = false
    @State private var layout = HomeWindowLayoutState.shared
    @State private var editing = HomeV1Editing()
    /// Sample playback history only when Home is activated. Keeping the store
    /// behind a plain provider prevents its per-play revision from becoming a
    /// Home body dependency.
    private let listeningFootprintProvider: () -> [Date: Int]

    init(
        playbackCoordinator: PlaybackCoordinator,
        listeningFootprintProvider: @escaping () -> [Date: Int]
    ) {
        self.playbackCoordinator = playbackCoordinator
        self.listeningFootprintProvider = listeningFootprintProvider
    }

    private func traceBodyChanges() {
        guard HomeDebugFlags.logBodyChanges else { return }
        let _ = Self._printChanges()
        Log.debug("[HomeView/body] re-eval homeVM.total=\(homeVM.totalTrackCount) state=\(libraryVM.state)", category: .ui)
    }

    var body: some View {
        let _ = traceBodyChanges()
        HomePage(
            content: homeVM.content(libraryVM: libraryVM),
            isPreparing: shouldShowStartupLoading,
            warmArtwork: { mode, sectionOrder in
                HomeArtworkPreheater.shared.schedule(
                    heroTrack: homeVM.heroTrack,
                    albums: homeVM.albums,
                    artists: homeVM.artists,
                    playlists: homeVM.playlists,
                    preferenceRanking: homeVM.preferenceRanking,
                    libraryVM: libraryVM,
                    cacheServices: cacheServices,
                    mode: mode,
                    sectionOrder: sectionOrder
                )
            }
        )
        .environment(\.homeActions, .v1(
            libraryVM: libraryVM,
            homeVM: homeVM,
            uiState: uiState,
            coordinator: playbackCoordinator,
            cacheServices: cacheServices,
            editing: editing
        ))
        .modifier(HomeV1EditingHost(editing: editing, libraryVM: libraryVM))
        .onAppear {
            let token = FirstUseHitchDiagnostics.begin(
                "HomeView.onAppear",
                detail: "tracks=\(homeVM.totalTrackCount), state=\(libraryVM.state)"
            )
            FirstUseHitchDiagnostics.end(token)
        }
        .task(id: "\(startupPreparationToken)-\(layout.allowsHomeInteraction)") {
            guard layout.allowsHomeInteraction else { return }
            let token = FirstUseHitchDiagnostics.begin(
                "HomeView.task",
                detail: "tracks=\(homeVM.totalTrackCount), state=\(libraryVM.state)"
            )
            defer { FirstUseHitchDiagnostics.end(token) }

            await prepareStartupGate()
        }
        .onChange(of: libraryVM.homeContentRevision) { _, _ in
            homeVM.scheduleDeferredRefresh(
                from: libraryVM,
                playbackIsActive: { playbackIsActive }
            )
            if !didPassStartupGate {
                Task { await prepareStartupGate() }
            }
        }
        // `trackUpdateEvent` is deliberately not observed here. It is an
        // auxiliary-data signal for detail/lyrics owners (lyrics, artwork and
        // preference metadata), and it can arrive while the current song is
        // playing. Home owns an activation-time footprint snapshot and must
        // not rebuild or re-evaluate its hierarchy for those events.
        .onReceive(NotificationCenter.default.publisher(for: .playbackTrackDidChange)) { _ in
            // The home artwork preheater only fills caches. Stop it at the
            // transport boundary so it cannot compete with the new track's
            // first frames or the fullscreen lyric layer commit.
            homeVM.cancelDeferredRefresh()
            HomeArtworkPreheater.shared.cancel()
        }
        .onChange(of: libraryVM.artistSortKey) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.albumSortKey) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.playlistSortKey) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.collectionSortRevision) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.trackSortOrder) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.artistSortOrder) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.albumSortOrder) { _, _ in
            homeVM.refreshArtistAlbumSort(from: libraryVM)
        }
        .onChange(of: libraryVM.state) { _, new in
            if new == .loaded {
                Task { await prepareStartupGate() }
            }
        }
    }

    private var shouldShowStartupLoading: Bool {
        guard !startupFallbackExpired else { return false }
        guard !didPassStartupGate else { return false }
        guard !libraryVM.loadingPhase.isFailed else { return false }

        if libraryVM.state == .loading || libraryVM.loadingPhase.isLoading {
            return true
        }
        return libraryVM.state == .loaded && !homeVM.hasPreparedContent
    }

    private var startupPreparationToken: String {
        let stateToken = libraryVM.state == .loading ? "loading" : "loaded"
        let phaseToken: String
        if libraryVM.loadingPhase.isLoading {
            phaseToken = "loading"
        } else if libraryVM.loadingPhase.isFailed {
            phaseToken = "failed"
        } else {
            phaseToken = "settled"
        }
        return "\(stateToken)|\(phaseToken)|tracks:\(homeVM.totalTrackCount)"
    }

    private func prepareStartupGate() async {
        if libraryVM.state == .loading, !didPassStartupGate {
            homeVM.invalidatePreparedContentForStartupGate()
        }

        if libraryVM.state == .loaded || libraryVM.loadingPhase.isFailed {
            // The All Artists / All Albums pages change the shared sort while
            // Home is unmounted, so re-entering Home must reconcile the rails
            // with the sort the user just picked. The call is signature-gated,
            // so an unchanged sort costs only the hash.
            if libraryVM.state == .loaded, homeVM.hasPreparedContent {
                homeVM.refreshArtistAlbumSort(from: libraryVM)
            }

            if !libraryVM.allTracks.isEmpty, !homeVM.hasPreparedContent {
                // The first Home snapshot is required to render the page at
                // startup. It is a one-time aggregation, so do not park it
                // behind active playback; doing that lets the four-second
                // fallback reveal an empty scrollContent and leaves Home
                // blank until another view transition happens. Subsequent
                // library/statistics changes still use the deferred path.
                homeVM.refresh(from: libraryVM)
            }

            if libraryVM.allTracks.isEmpty || homeVM.hasPreparedContent || libraryVM.loadingPhase.isFailed {
                homeVM.refreshListeningFootprint(
                    dailyPlayCounts: listeningFootprintProvider()
                )
                revealStartupContent()
                return
            }
        }

        guard shouldShowStartupLoading else { return }

        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, shouldShowStartupLoading else { return }

        if libraryVM.state == .loaded, !libraryVM.allTracks.isEmpty, !homeVM.hasPreparedContent {
            // Keep the startup gate honest: never reveal the full Home
            // hierarchy while its required snapshot is still empty.
            homeVM.refresh(from: libraryVM)
        }

        guard libraryVM.allTracks.isEmpty
            || homeVM.hasPreparedContent
            || libraryVM.loadingPhase.isFailed
        else {
            return
        }

        homeVM.refreshListeningFootprint(
            dailyPlayCounts: listeningFootprintProvider()
        )
        startupFallbackExpired = true
        revealStartupContent()
    }

    private var playbackIsActive: Bool {
        // `PlayerViewModel.isPlaying` changes only at the transport boundary;
        // the coordinator's live `presentation` changes several times per
        // second and must not drive Home's deferred-refresh gate.
        playerVM.isPlaying
    }

    private func revealStartupContent() {
        didPassStartupGate = true
    }
}
