//
//  AppKitMainSplitPanes.swift
//  myPlayer2
//
//  SwiftUI roots hosted inside AppKitMainSplitViewController panes.
//  These views intentionally avoid SwiftUI .toolbar/.searchable and custom glass backgrounds.
//

import AppKit
import MotionKit
import MuciColor
import MuciInterface
import MuciLibraryPages
import MuciLyrics
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI

struct AppKitMainSidebarPaneRoot: View {
    @ObservedObject var appSession: AppSessionHost

    var body: some View {
        if let environment = WindowLibraryEnvironment(appSession) {
            SidebarView()
                .motionEnvironment()
                .windowLibraryEnvironment(environment)
                .preferredColorScheme(AppSettings.shared.colorScheme)
        } else if appSession.libraries.isTransitioning {
            LibraryLoadingIndicator()
        } else if appSession.isAwaitingFirstRunLibrarySetup {
            Color.clear
        } else if appSession.hasCompletedInitialSetup, appSession.awaitsLibraryUpgrade {
            LibraryUpgradeSidebarPane()
                .modifier(NoLibrarySettingsHost(appSession: appSession))
        } else if appSession.hasCompletedInitialSetup {
            // Setup finished without an active library: keep the sidebar and
            // content pane in the same explicit recovery state instead of
            // leaving one half of the window blank.
            LibraryStartupRecoverySidebarPane(appSession: appSession)
                .modifier(NoLibrarySettingsHost(appSession: appSession))
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct LibraryLoadingIndicator: View {
    var body: some View {
        ProgressView("正在加载音乐资料库")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown while no library is open: before first-run setup creates one, or while
/// the lifecycle owner is repairing the active library. A normal empty library
/// is rendered by HomeView.
private struct NoLibraryContentPane: View {
    @ObservedObject var appSession: AppSessionHost
    /// The sidebar that hosts notices is absent here, so a failed open is
    /// reported in place.
    @State private var openFailureMessage: String?

    var body: some View {
        ZStack {
            ThemedBaseBackgroundColorView()
            if appSession.libraries.isTransitioning {
                LibraryLoadingIndicator()
            } else if appSession.hasCompletedInitialSetup, appSession.isAwaitingFirstRunLibrarySetup {
                firstRunState
            } else if appSession.hasCompletedInitialSetup, appSession.awaitsLibraryUpgrade {
                upgradeState
            } else if appSession.hasCompletedInitialSetup {
                recoveryState
            } else {
                ProgressView("正在打开资料库…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(AppSettings.shared.colorScheme)
        .task { appSession.autoPresentLibrarySetupIfNeeded() }
    }

    private var firstRunState: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note.list")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            Text("建立资料库")
                .font(.title3.weight(.semibold))

            Text(openFailureMessage ?? "新建资料库，或打开已有的资料库。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                Button("新建资料库…") { appSession.presentFirstRunLibrarySetup() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .primary, tint: ThemeStore.shared.accentColor))

                Button("打开资料库…") { openLibraryPanel() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
            }
            .padding(.top, 10)
        }
        .padding(32)
    }

    private var upgradeState: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            Text(LibraryUpgradeText.callToUpgrade)
                .font(.title3.weight(.semibold))

            Text(openFailureMessage ?? LibraryUpgradeText.benefits)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                Button("升级资料库…") { appSession.libraryUpgrade.request() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .primary, tint: ThemeStore.shared.accentColor))

                Button("新建资料库…", action: presentLibrarySetup)
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))

                Button("打开资料库…") { openLibraryPanel() }
                    .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
            }
            .padding(.top, 10)
        }
        .padding(32)
    }

    private func presentLibrarySetup() {
        appSession.librarySetupFlow.present(.setup(.referenced))
        LibrarySetupPanelPresenter.present(appSession: appSession)
    }

    /// Laid out explicitly rather than with `ContentUnavailableView`: the
    /// failure reason is the only explanation the user gets for a library that
    /// could not open, so it has to render in every appearance and system
    /// version.
    private var recoveryState: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.xmark")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            Text("资料库暂时无法打开")
                .font(.title3.weight(.semibold))

            Text(openFailureMessage ?? damagedMessage ?? appSession.libraryStartupFailureMessage ?? "重试，或打开一个已有资料库。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            if appSession.isRetryingLibraryStartup {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在重试…")
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 10)
            } else {
                HStack(spacing: 10) {
                    let damaged = appSession.libraries.damaged.flatMap { $0.backup == nil ? nil : $0 }
                    let tint = ThemeStore.shared.accentColor
                    if let damaged {
                        Button("恢复备份") { recover(damaged) }
                            .buttonStyle(AppDialogGlassButtonStyle(kind: .primary, tint: tint))
                    }
                    Button("重试") { Task { await appSession.retryLibraryStartup() } }
                        .buttonStyle(AppDialogGlassButtonStyle(kind: damaged == nil ? .primary : .secondary, tint: tint))
                    Button("新建资料库…", action: presentLibrarySetup)
                        .buttonStyle(AppDialogGlassButtonStyle(tint: tint))
                    Button("打开资料库…") { openLibraryPanel() }
                        .buttonStyle(AppDialogGlassButtonStyle(tint: tint))
                }
                .padding(.top, 10)
            }
        }
        .padding(32)
    }

    private var damagedMessage: String? {
        appSession.libraries.damaged.map(LibraryManager.message(for:))
    }

    private func recover(_ damaged: LibraryManager.DamagedLibrary) {
        openFailureMessage = nil
        Task {
            do { try await appSession.libraries.recoverDamaged(damaged) } catch {
                openFailureMessage = "未能恢复备份，资料库保持原样。"
            }
        }
    }

    private func openLibraryPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "打开"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            openFailureMessage = nil
            Task {
                do { try await appSession.libraries.openChosen(at: url) } catch {
                    openFailureMessage = LibraryManagerError.message(for: error)
                }
            }
        }
    }
}

/// Opens Settings from the menu while no library is open, when the sidebar
/// that does it otherwise is absent. Pages about a library are left out.
private struct NoLibrarySettingsHost: ViewModifier {
    let appSession: AppSessionHost
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .presentSettingsFromMenu)) { _ in
                AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: true)
                isPresented = true
            }
            .sheet(isPresented: $isPresented, onDismiss: {
                AppPromptCoordinator.shared.setObstruction(.settingsSheet, active: false)
            }) {
                SettingsView()
                    .environment(AppSettings.shared)
                    .environment(appSession.uiState)
                    .environmentObject(appSession)
                    .environmentObject(ThemeStore.shared)
            }
    }
}

/// The sidebar while only an old library is there.
private struct LibraryUpgradeSidebarPane: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
            Text("资料库等待升级")
                .font(.callout.weight(.medium))
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(AppSettings.shared.colorScheme)
    }
}

/// Compact companion for the sidebar when the exceptional startup recovery
/// surface is active. The content pane owns the recovery actions; the sidebar
/// only states the condition and points at them.
private struct LibraryStartupRecoverySidebarPane: View {
    @ObservedObject var appSession: AppSessionHost

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.xmark")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
            Text("资料库暂时无法打开")
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
            if appSession.isRetryingLibraryStartup {
                Text("正在重试…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("在右侧重试，或打开其他资料库。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(AppSettings.shared.colorScheme)
    }
}

/// Slides the window mini player below the window edge while the embedded
/// fullscreen surface rises, and springs it back as the surface leaves.
/// The offset is visual only, so the reported mini player frame stays put.
private struct EmbeddedFullscreenMiniPlayerRetraction: ViewModifier {
    @Environment(\.motionTokens) private var motionTokens
    let isRetracted: Bool

    func body(content: Content) -> some View {
        let retracted = isRetracted
        content
            .visualEffect { effect, proxy in
                effect.offset(y: retracted ? proxy.size.height + 16 : 0)
            }
            .motionAnimation(spec, value: isRetracted)
    }

    /// Leaving runs alongside the rising surface; returning carries a light
    /// rebound as the mini player lands back in place.
    private var spec: MotionSpec {
        isRetracted
            ? motionTokens.phaseSpec(for: .navigation, duration: 0.32, bounce: 0)
            : motionTokens.phaseSpec(for: .emphasis, duration: 0.48, bounce: 0.26)
    }
}

struct AppKitMainContentPaneRoot: View {
    @ObservedObject var appSession: AppSessionHost
    @ObservedObject private var fullscreenWindowManager = FullscreenWindowManager.shared
    @ObservedObject private var crashReportService = CrashReportService.shared
    @ObservedObject private var seasonalEffects = SeasonalEffects.shared
    @StateObject private var themeStore = ThemeStore.shared
    @ObservedObject var artBackgroundController: BKArtBackgroundController
    @State private var settings = AppSettings.shared
    @State private var hasPresentedNowPlayingArtBackground = false
    @Environment(\.colorScheme) private var swiftUIColorScheme

    var body: some View {
        Group {
            if let environment = WindowLibraryEnvironment(appSession) {
                contentView(environment)
            } else {
                NoLibraryContentPane(appSession: appSession)
            }
        }
    }

    /// True when the browse selection is `.home` and content mode is
    /// `.library`. The center pane renders a transparent placeholder in that
    /// case (the real Home lives in the full-window Home host) and the
    /// passthrough hosting view forwards clicks to the host below.
    private func isHomeMode(uiState: UIStateViewModel, browse: LibraryBrowseModel) -> Bool {
        uiState.contentMode == .library && browse.selection == .home
    }

    private func pageDestinationIdentity(uiState: UIStateViewModel, browse: LibraryBrowseModel) -> String {
        switch uiState.contentMode {
        case .playbackHistory: "playback-history"
        case .nowPlaying: "now-playing"
        case .library: "library-\(browse.selection.queueIdentity)\(browse.selection == .home && browse.isSearching ? "-search" : "")"
        }
    }

    @ViewBuilder
    private func libraryPage(_ environment: WindowLibraryEnvironment, browse: LibraryBrowseModel) -> some View {
        let session = environment.session
        if let collections = session.collections {
            switch browse.selection {
            case .allSongs, .playlist, .album, .artist:
                StoreTrackListView(session: session, browse: browse, selection: browse.selection)
            case .allAlbums:
                StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .albums)
            case .allArtists:
                StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .artists)
            case .allPlaylists:
                StoreCollectionListView(session: session, browse: browse, collections: collections, kind: .playlists)
            case .folders:
                StoreFolderView(session: session, browse: browse)
            case .home:
                if browse.isSearching {
                    // Home's search shows matches among all songs.
                    StoreTrackListView(session: session, browse: browse, selection: .home)
                } else {
                    // The real Home is rendered by HomeFullWindowRoot in the
                    // window's full-window host; hits and scrolls fall through.
                    Color.clear
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func contentView(_ environment: WindowLibraryEnvironment) -> some View {
        let uiState = environment.uiState
        let browse = environment.browse
        let playerVM = environment.playback.playerViewModel
        let playbackCoordinator = environment.playback.playbackCoordinator
        let homeMode = isHomeMode(uiState: uiState, browse: browse)
        let homeSearchActive = homeMode && browse.isSearching
        let destinationIdentity = pageDestinationIdentity(uiState: uiState, browse: browse)
        let readiness = uiState.contentMode != .playbackHistory || !appSession.playbackHistoryViewModel.isLoading

        let base = ZStack(alignment: .bottomLeading) {
            // Transparent center-rect probe. Reports the center pane's
            // presence so the center pane keeps its normal layout footprint.
            // AppKitMainSplitViewController publishes the center rect
            // synchronously from the split view frames; doing it here with a
            // SwiftUI geometry callback lags during live window resize.
            Color.clear
                .allowsHitTesting(false)

            PagePresentation(
                revision: destinationIdentity,
                colorScheme: themeStore.colorScheme,
                accentColor: themeStore.accentColor,
                isPresented: (!homeMode || homeSearchActive) && readiness
            ) {
              Group {
                switch uiState.contentMode {
                case .library:
                    libraryPage(environment, browse: browse)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                EmptyView()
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
                        .overlay(alignment: .topTrailing) {
                            ChristmasMiniPlayerOverlay(
                                availableBarWidth: proxy.size.width - 2 * GlassStyleTokens.miniPlayerHorizontalPadding
                            )
                        }
                        .overlay(alignment: .topTrailing) {
                            if seasonalEffects.showsCloseButton {
                                SeasonalCloseButton { seasonalEffects.dismissByUser() }
                                    .onGeometryChange(for: CGRect.self) { geometry in
                                        geometry.frame(in: .global)
                                    } action: { newRect in
                                        HomeWindowLayoutState.shared.setMiniPlayerAccessoryFrame(newRect)
                                    }
                                    .onDisappear {
                                        HomeWindowLayoutState.shared.setMiniPlayerAccessoryFrame(.zero)
                                    }
                                    .offset(y: -(SeasonalCloseButton.diameter + 6))
                                    .transition(.opacity)
                            }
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
                    .windowLibraryEnvironment(environment)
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
            .onChange(of: swiftUIColorScheme) { (_: ColorScheme, newScheme: ColorScheme) in
                syncThemeStoreWithSwiftUIColorScheme(newScheme)
            }
            // Theme/artwork updates depend on playbackCoordinator.presentation, which the
            // 0.25s presentationTimer reassigns during playback. Subscribing to it here
            // would invalidate this body every 0.25s and tear down an open
            // contextMenu's hover state. Isolate it in a tiny child view so only
            // that child re-renders on presentation ticks.
            .background(PlaybackThemeArtworkWatcher())

        let withEvents: some View = withTasks
            .onChange(of: uiState.contentMode) { (_: MuciPlayer.ContentMode, newValue: MuciPlayer.ContentMode) in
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

        _ = playerVM
        return withEvents
            .windowLibraryEnvironment(environment)
            .environment(AppSettings.shared)
            .environmentObject(themeStore)
            .preferredColorScheme(settings.colorScheme)
            .motionEnvironment()
            .sheet(item: crashPromptBinding) { _ in
                CrashReportPromptSheet(
                    onCancel: {
                        crashReportService.cancelCurrentPrompt()
                    },
                    onExport: { description in
                        try await crashReportService.exportCurrentPrompt(description: description)
                    },
                    onSend: { description in
                        crashReportService.sendCurrentPrompt(description: description)
                    }
                )
            }
    }

    private var crashPromptBinding: Binding<CrashReportPromptPresentation?> {
        Binding(
            get: { crashReportService.currentPrompt },
            set: { _ in }
        )
    }

    private func handleContentModeChange(
        _ newValue: MuciPlayer.ContentMode,
        playbackCoordinator: PlaybackCoordinator,
        uiState: UIStateViewModel
    ) {
        guard newValue == .nowPlaying else { return }
        guard shouldTriggerArtBackgroundTransition(playbackCoordinator: playbackCoordinator, uiState: uiState) else {
            return
        }
        if markNowPlayingArtBackgroundPresentationIfNeeded() {
            return
        }
        artBackgroundController.triggerTransition()
    }

    private func shouldShowArtBackground(
        playbackCoordinator: PlaybackCoordinator,
        uiState: UIStateViewModel
    ) -> Bool {
        uiState.contentMode == .nowPlaying
            && !uiState.usesSkinScene
            && settings.nowPlayingArtBackgroundEnabled
            && SkinRegistry.descriptor(for: settings.selectedNowPlayingSkinID).presentation.windowBackgroundPlacement != .parent
            && playbackCoordinator.stablePresentation.hasTrack
            && !fullscreenWindowManager.usesFullscreenPlayerUI
    }

    private func shouldTriggerArtBackgroundTransition(
        playbackCoordinator: PlaybackCoordinator,
        uiState: UIStateViewModel
    ) -> Bool {
        shouldShowArtBackground(playbackCoordinator: playbackCoordinator, uiState: uiState)
    }

    private func artworkBackgroundTrackID(playbackCoordinator: PlaybackCoordinator) -> UUID? {
        let presentation = playbackCoordinator.stablePresentation
        if let artworkTrackID = presentation.artworkDisplayTrackID {
            return artworkTrackID
        }
        if let localID = presentation.localTrack?.id {
            return localID
        }
        return presentation.source.isExternal && presentation.hasTrack
            ? UUID(uuidString: "3C7BB22E-1A57-4B8B-8461-A48B9646AA7C")
            : nil
    }

    @discardableResult
    private func markNowPlayingArtBackgroundPresentationIfNeeded() -> Bool {
        let isFirstPresentation = !hasPresentedNowPlayingArtBackground
        if isFirstPresentation {
            hasPresentedNowPlayingArtBackground = true
        }
        return isFirstPresentation
    }

    private func applyAppearanceToWindows() {
        settings.applyAppearanceToAppAndWindows()
    }

    private func syncThemeStoreWithSwiftUIColorScheme(_ newScheme: ColorScheme) {
        let targetScheme = settings.followSystemAppearance
            ? newScheme
            : (settings.manualAppearance == .dark ? .dark : .light)
        themeStore.updateColorScheme(targetScheme, reason: "swiftui_colorScheme_changed")
    }

    private func syncFullscreenWindowEditorDependencies() {
        guard let cacheServices = appSession.cacheServices else { return }
        FullscreenWindowManager.shared.configureEditorServices(
            coverDownloadService: cacheServices.coverDownloadService,
            netEaseCoverService: cacheServices.netEaseCoverService
        )
    }
}

/// Subscribes to `playbackCoordinator.presentation` in isolation so the parent
/// content pane's body does not re-evaluate every 0.25 s when the presentation
/// timer reassigns the value. Renders an invisible zero-size layer.
private struct PlaybackThemeArtworkWatcher: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .task(id: artworkIdentity) {
                // Artwork extraction and the resulting ThemeStore publication
                // are visual follow-up work. Let the track switch prepare and
                // commit the palette first, and coalesce intermediate artwork
                // identities during a rapid track switch.
                let switchGeneration = playbackCoordinator.switchGeneration
                do {
                    try await Task.sleep(for: .milliseconds(400))
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      switchGeneration == playbackCoordinator.switchGeneration
                else { return }
                playbackCoordinator.requestAppearanceRefresh()
            }
    }

    private var artworkIdentity: String {
        let presentation = playbackCoordinator.stablePresentation
        let identity =
            presentation.artworkIdentity
            ?? presentation.externalStableKey
            ?? presentation.lyricsIdentity
            ?? presentation.localTrack?.id.uuidString
            ?? "none"
        return "\(presentation.source.rawValue)|track:\(presentation.hasTrack)|art:\(identity)|loading:\(presentation.isArtworkLoading)|sig:\(ArtworkDataFingerprint.sampledString(for: presentation.artworkData))|switch:\(playbackCoordinator.switchGeneration)"
    }
}

struct AppKitMainLyricsPaneRoot: View {
    @ObservedObject var appSession: AppSessionHost

    var body: some View {
        if let environment = WindowLibraryEnvironment(appSession) {
            LyricsPanelView(hostContainer: .appKitInspector)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // Let the inspector pane content visually extend under the unified titlebar/toolbar glass,
                // matching the system split+inspector pattern (avoids a “fake” blank strip at the top).
                .ignoresSafeArea(.container, edges: .top)
                .windowLibraryEnvironment(environment)
                .preferredColorScheme(AppSettings.shared.colorScheme)
                .motionEnvironment()
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct AppKitMainWindowArtBackgroundLayer: View {
    @ObservedObject var appSession: AppSessionHost
    @ObservedObject var artBackgroundController: BKArtBackgroundController
    @ObservedObject private var fullscreenWindowManager = FullscreenWindowManager.shared
    @StateObject private var themeStore = ThemeStore.shared
    @State private var settings = AppSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                ThemedBaseBackgroundColorView()

                if let header = shownDetailHeader {
                    HeaderFullWindowBackgroundView(
                        state: header.halo,
                        source: header.haloImage,
                        presentationOpacity: header.haloOpacity,
                        xOffset: detailHeaderBackgroundXOffset,
                        yOffset: 32
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: .all)
                }

                if let playbackCoordinator = appSession.playbackCoordinator,
                   isRenderableWindowBackgroundSize(proxy.size),
                   shouldShowSkinWindowBackground(playbackCoordinator: playbackCoordinator) {
                    SkinRegistry.skin(for: settings.selectedNowPlayingSkinID)
                        .makeBackground(context: makeWindowSkinContext(
                            windowSize: proxy.size,
                            playbackCoordinator: playbackCoordinator
                        ))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .ignoresSafeArea(.container, edges: .all)
                        .allowsHitTesting(false)
                }

                if let playbackCoordinator = appSession.playbackCoordinator,
                   shouldShowArtBackground(playbackCoordinator: playbackCoordinator) {
                    BKArtBackgroundView(
                        controller: artBackgroundController,
                        trackID: artworkBackgroundTrackID(playbackCoordinator: playbackCoordinator),
                        artworkData: renderingArtworkData(playbackCoordinator: playbackCoordinator),
                        isPlaying: playbackCoordinator.stablePresentation.isPlaying,
                        artworkFileURL: playbackCoordinator.stablePresentation.source == .local
                            ? playbackCoordinator.stablePresentation.localArtworkFileURL
                            : nil,
                        animationEnabled: appSession.uiState.contentMode == .nowPlaying
                            && !fullscreenWindowManager.usesFullscreenPlayerUI,
                        resourceProfile: .init(skinProfile: SkinRegistry.descriptor(for: settings.selectedNowPlayingSkinID).presentation.artBackgroundResourceProfile),
                        initialPalette: [themeStore.accentNSColor],
                        isArtworkLoading: playbackCoordinator.stablePresentation.isArtworkLoading
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .ignoresSafeArea(.container, edges: .all)
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .all)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .all)
        .preferredColorScheme(settings.colorScheme)
        .motionEnvironment()
    }

    private var shownDetailHeader: DetailHeaderAppearance? {
        guard appSession.uiState.contentMode == .library, !fullscreenWindowManager.usesFullscreenPlayerUI,
              let header = appSession.storeSession?.browse?.header, header.haloImage != nil else { return nil }
        return header
    }

    private var detailHeaderBackgroundXOffset: CGFloat {
        guard appSession.uiState.sidebarVisible else { return 0 }
        return max(appSession.uiState.sidebarLastWidth, Constants.Layout.sidebarMinWidth)
    }

    private func shouldShowArtBackground(playbackCoordinator: PlaybackCoordinator) -> Bool {
        appSession.uiState.contentMode == .nowPlaying
            && !appSession.uiState.usesSkinScene
            && settings.nowPlayingArtBackgroundEnabled
            && SkinRegistry.descriptor(for: settings.selectedNowPlayingSkinID).presentation.windowBackgroundPlacement != .parent
            && playbackCoordinator.stablePresentation.hasTrack
            && !fullscreenWindowManager.usesFullscreenPlayerUI
    }

    private func shouldShowSkinWindowBackground(playbackCoordinator: PlaybackCoordinator) -> Bool {
        appSession.uiState.contentMode == .nowPlaying
            && !appSession.uiState.usesSkinScene
            && SkinRegistry.descriptor(for: settings.selectedNowPlayingSkinID).presentation.windowBackgroundPlacement == .parent
            && !fullscreenWindowManager.usesFullscreenPlayerUI
    }

    private func isRenderableWindowBackgroundSize(_ size: CGSize) -> Bool {
        size.width.isFinite
            && size.height.isFinite
            && size.width > 1
            && size.height > 1
    }

    private func artworkBackgroundTrackID(playbackCoordinator: PlaybackCoordinator) -> UUID? {
        let presentation = playbackCoordinator.stablePresentation
        if let artworkTrackID = presentation.artworkDisplayTrackID {
            return artworkTrackID
        }
        if let localID = presentation.localTrack?.id {
            return localID
        }
        return presentation.source.isExternal && presentation.hasTrack
            ? UUID(uuidString: "3C7BB22E-1A57-4B8B-8461-A48B9646AA7C")
            : nil
    }

    private func renderingArtworkData(playbackCoordinator: PlaybackCoordinator) -> Data? {
        let presentation = playbackCoordinator.stablePresentation
        if let artworkData = presentation.artworkData, !artworkData.isEmpty {
            return artworkData
        }
        // A file-backed cover is a real source even when its inline bytes were
        // released. Let BKArt resolve that file instead of coloring a fallback.
        if presentation.source == .local, presentation.localArtworkFileURL != nil {
            return nil
        }
        guard ArtworkRenderingFallback.shouldUse(
            for: presentation.artworkData,
            isArtworkLoading: presentation.isArtworkLoading
        ) else {
            return nil
        }
        return ArtworkRenderingFallback.data(for: artworkBackgroundTrackID(playbackCoordinator: playbackCoordinator))
    }

    private func makeWindowSkinContext(
        windowSize: CGSize,
        playbackCoordinator: PlaybackCoordinator
    ) -> SkinContext {
        let presentation = playbackCoordinator.stablePresentation
        let effectiveArtworkData = renderingArtworkData(playbackCoordinator: playbackCoordinator)
        let artworkChecksum = ArtworkDataFingerprint.sampledHash(for: effectiveArtworkData)

        let trackMeta: SkinContext.TrackMetadata? = presentation.hasTrack
            ? SkinContext.TrackMetadata(
                id: presentation.artworkDisplayTrackID
                    ?? presentation.displayTrackID
                    ?? presentation.localTrack?.id
                    ?? UUID(uuidString: "9D7D2E53-8CC0-4E65-8B19-7D9E772E6D43")!,
                title: presentation.title,
                artist: presentation.artist,
                album: presentation.album ?? "",
                duration: presentation.duration,
                artworkChecksum: artworkChecksum,
                artworkData: effectiveArtworkData,
                artworkFileURL: presentation.source == .local
                    && presentation.artworkData?.isEmpty != false
                    ? presentation.localArtworkFileURL
                    : nil,
                artworkImage: nil,
                displayedArtworkID: nil,
                motionArtwork: presentation.motionArtwork,
                tallMotionArtwork: presentation.tallMotionArtwork
            )
            : nil

        let playback = SkinContext.PlaybackState(
            isPlaying: presentation.isPlaying
        )

        let analysis = themeStore.semanticPalette.analysis
        let primary: [NSColor]
        if !analysis.displayPalette.isEmpty {
            primary = analysis.displayPalette
        } else if !analysis.topPalette.isEmpty {
            primary = analysis.topPalette
        } else {
            primary = [
                themeStore.semanticPalette.artBackgroundPrimary,
                themeStore.semanticPalette.artBackgroundSecondary,
            ]
        }
        let chosen = Array(primary.prefix(2))
        let spectrumArtworkColors = SpectrumColorResolver.prepareSpectrumColors(chosen, analysis: analysis)

        let theme = SkinContext.ThemeTokens(
            accentColor: themeStore.accentColor,
            colorScheme: themeStore.colorScheme,
            artworkAccentColor: themeStore.hasArtworkThemeColor ? themeStore.accentColor : nil,
            artworkPalette: primary,
            artworkAverageColor: nil,
            artBackgroundIsUltraDark: false,
            spectrumArtworkColors: spectrumArtworkColors,
            spectrumUsesDarkForeground: analysis.usesDarkForeground
        )

        return SkinContext(
            track: trackMeta,
            playback: playback,
            theme: theme,
            motionTokens: motionTokens,
            motionPolicy: motionPolicy,
            windowSize: windowSize,
            contentBounds: CGRect(origin: .zero, size: windowSize),
            fullscreenScale: 1.0,
            lyricsVisible: appSession.uiState.lyricsVisible,
            presentationMode: .nowPlaying,
            fullscreenHostMode: .none
        )
    }
}

// MARK: - Flat AppKit lyrics background view

/// Background layer for `LyricsFlatAppKitHostViewController`.
/// Mirrors `LyricsPanelView.appKitInspectorBackgroundLayer` so the lyrics panel
/// material setting is respected in the flat host diagnostic path.
/// Observes `AppSettings.lyricsBackgroundMode` and updates live when changed.
struct FlatLyricsBackgroundView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        switch settings.lyricsBackgroundMode {
        case .sidebar:
            // System inspector pane provides the Liquid Glass background automatically.
            Color.clear
                .allowsHitTesting(false)
        case .clear:
            Rectangle()
                .fill(Color.black.opacity(0.12))
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Flat AppKit lyrics driver view

/// Zero-sized SwiftUI driver for the flat AppKit lyrics host.
/// Provides the non-visual LyricsViewModel observation/lifecycle with no
/// SwiftUI view owning a second lyrics renderer.
struct LyricsFlatDriverView: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(LyricsViewModel.self) private var lyricsVM
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    // Keep the persisted setting key stable while the renderer is native.
    @AppStorage("amllLyricsRenderQuality") private var lyricsRenderQuality: String = "medium"

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                setupSeekCallback()
                syncMainLyricsVisibility(
                    isVisible: isLyricsSurfaceActive,
                    reason: "flat driver appear"
                )
            }
            .onDisappear {
                if !uiState.usesSkinScene { LyricsSurfaceManager.shared.reportMainVisible(false) }
            }
            .onChange(of: uiState.lyricsVisible) { _, isVisible in
                syncMainLyricsVisibility(
                    isVisible: isVisible && !uiState.isWindowPlaybackQueueVisible,
                    reason: isVisible ? "flat lyrics expanded" : "flat lyrics collapsed"
                )
            }
            .onChange(of: uiState.isWindowPlaybackQueueVisible) { _, isQueueVisible in
                syncMainLyricsVisibility(
                    isVisible: uiState.lyricsVisible && !isQueueVisible,
                    reason: isQueueVisible ? "flat window queue opened" : "flat window queue closed"
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .libraryTrackDidUpdate)) { notification in
                guard isLyricsSurfaceActive else { return }
                guard
                    let trackID = notification.userInfo?["trackID"] as? UUID,
                    trackID == playbackCoordinator.presentation.localTrack?.id
                else { return }
                reloadLyrics(reason: "library track update", forceLyricsReload: true)
            }
            .onChange(of: themeStore.colorScheme) { _, _ in
                guard isLyricsSurfaceActive else { return }
                lyricsVM.refreshConfigFromSettings()
            }
            // LyricsPlaybackPipeline owns the high-frequency transport bridge.
            // Keep this zero-sized driver limited to visibility, settings and
            // seek wiring so a 4 Hz presentation tick cannot invalidate its
            // SwiftUI hosting view and the surrounding split-window layout.
            .modifier(LyricsSettingsObserver(lyricsVM: lyricsVM, isActive: isLyricsSurfaceActive))
            .onChange(of: lyricsRenderQuality) { _, newValue in
                guard isLyricsSurfaceActive else { return }
                let scale = AppSettings.LyricsRenderQuality(rawValue: newValue)?.renderScale ?? 0.75
                NativeLyricsSurfaceManager.shared.setRenderScale(scale, for: .main)
            }
    }

    private var isLyricsSurfaceActive: Bool {
        // uiState stays true across fullscreen only as a restoration marker.
        // Do not let the hidden flat-host driver keep syncing the window surface.
        !uiState.usesSkinScene && LyricsSurfaceManager.shared.targetMode == .main
            && uiState.lyricsVisible
            && !uiState.isWindowPlaybackQueueVisible
    }

    private func setupSeekCallback() {
        let coordinator = playbackCoordinator
        lyricsVM.onSeekRequest = { seconds in
            coordinator.seekAndResumeIfNeeded(to: seconds)
        }
    }

    private func syncMainLyricsVisibility(
        isVisible: Bool,
        reason: String,
        hasTrackOverride: Bool? = nil
    ) {
        guard !uiState.usesSkinScene else { return }
        setupSeekCallback()
        guard LyricsSurfaceManager.shared.targetMode == .main else {
            LyricsSurfaceManager.shared.reportMainVisible(false)
            return
        }
        let hasTrack = hasTrackOverride ?? playbackCoordinator.presentation.hasTrack
        guard isVisible, hasTrack else {
            LyricsSurfaceManager.shared.reportMainVisible(false)
            return
        }

        let shouldRevealExistingLyrics =
            LyricsSurfaceManager.shared.currentMode == .main
            && LyricsSurfaceManager.shared.switchState == .idle
            && LyricsSurfaceManager.shared.hasReadySurface(for: .main)

        LyricsSurfaceManager.shared.reportMainVisible(true)
        reloadLyrics(reason: reason)
        // A mode switch/new surface already receives the full lyric entrance
        // from snapshot replay. Only a ready, already
        // active main surface uses the lightweight existing-line relayout.
        if shouldRevealExistingLyrics {
            lyricsVM.revealExistingLyrics(reason: reason)
        }
    }

    private func reloadLyrics(reason: String, forceLyricsReload: Bool = false) {
        lyricsVM.ensureLyricsLoaded(
            presentation: playbackCoordinator.presentation,
            reason: reason,
            forceLyricsReload: forceLyricsReload
        )
    }
}
