//
//  FullscreenWindowManager.swift
//  myPlayer2
//
//  kmgccc_player - Fullscreen Window Manager
//  Coordinates fullscreen-player presentation across a separate fullscreen window
//  and an embedded main-window route.
//

import AppKit
import Combine
import MelismaKit
import MotionKit
import MuciAudio
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLyrics
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme
import OSLog
import SwiftUI

/// Coordinates fullscreen-player presentation state and the dedicated system fullscreen window.
/// The same fullscreen player UI can be hosted either in a separate fullscreen space
/// or inside the main window detail area.
@MainActor
final class FullscreenWindowManager: NSObject, NSWindowDelegate, ObservableObject {
    enum PresentationMode: Equatable {
        case none
        case systemFullscreenSpace
        case embeddedInWindow

        var usesFullscreenPlayerUI: Bool {
            self != .none
        }
    }

    static let shared = FullscreenWindowManager()

    @Published private(set) var presentationMode: PresentationMode = .none

    private(set) var fullscreenWindow: NSWindow?
    private(set) var isTransitioning = false
    @Published private(set) var isPreparingEmbeddedFullscreen = false
    @Published private(set) var isExitingEmbeddedFullscreen = false
    /// The window mini player sits below the window edge while the embedded
    /// fullscreen surface rises or covers the window. The surface transition
    /// drives it so both move together.
    @Published private(set) var isWindowMiniPlayerRetracted = false

    var isEmbeddedFullscreenSurfaceMounted: Bool {
        isPreparingEmbeddedFullscreen || isExitingEmbeddedFullscreen || isWindowedFullscreenActive
    }
    private let embeddedTransition = EmbeddedFullscreenTransition()
    private weak var previousKeyWindow: NSWindow?
    private var escapeEventMonitor: Any?
    private var fullscreenLyricsVM: LyricsViewModel?
    private let cursorAutoHideCoordinator = FullscreenCursorAutoHideCoordinator()

    // References to shared dependencies configured by the app session.
    weak var playerVM: PlayerViewModel?
    var trackActions = LibraryTrackActions.inert
    weak var appSession: AppSessionHost?
    weak var playbackCoordinator: PlaybackCoordinator?
    weak var lyricsVM: LyricsViewModel?
    weak var ledMeterProvider: LEDMeterServiceProvider?
    weak var cacheServices: LibraryCacheServices?
    /// The queue's covers.
    private weak var thumbnails: LibraryThumbnails?
    weak var skinManager: SkinManager?
    weak var uiState: UIStateViewModel?
    weak var coverDownloadService: CoverDownloadService?
    weak var netEaseCoverService: NetEaseCoverService?

    private var suspendedMainLyricsVisibility: Bool?
    private var suspendedMainSidebarVisibility: Bool?
    private weak var embeddedHostWindow: NSWindow?
    private var embeddedHostWindowOriginalFrame: NSRect?
    private var embeddedHostWindowOriginalMinSize: NSSize?
    private var embeddedHostWindowOriginalContentMinSize: NSSize?

    private override init() {
        super.init()
        embeddedTransition.onMiniPlayerRetractedChange = { [weak self] retracted in
            guard let self, self.isWindowMiniPlayerRetracted != retracted else { return }
            self.isWindowMiniPlayerRetracted = retracted
        }
    }

    var isFullscreenPlayerPresented: Bool {
        presentationMode.usesFullscreenPlayerUI
    }

    var usesFullscreenPlayerUI: Bool {
        presentationMode.usesFullscreenPlayerUI
    }

    var isSystemFullscreenActive: Bool {
        presentationMode == .systemFullscreenSpace
    }

    var isWindowedFullscreenActive: Bool {
        presentationMode == .embeddedInWindow
    }

    /// Configure the manager with shared dependencies.
    func configure(
        appSession: AppSessionHost? = nil,
        trackActions: LibraryTrackActions,
        playerVM: PlayerViewModel,
        playbackCoordinator: PlaybackCoordinator,
        lyricsVM: LyricsViewModel,
        ledMeterProvider: LEDMeterServiceProvider,
        cacheServices: LibraryCacheServices,
        thumbnails: LibraryThumbnails?,
        skinManager: SkinManager,
        uiState: UIStateViewModel
    ) {
        self.appSession = appSession
        self.trackActions = trackActions
        self.playerVM = playerVM
        self.playbackCoordinator = playbackCoordinator
        self.lyricsVM = lyricsVM
        self.ledMeterProvider = ledMeterProvider
        self.cacheServices = cacheServices
        self.thumbnails = thumbnails
        self.skinManager = skinManager
        self.uiState = uiState
    }

    func releaseLibrarySession() async {
        if presentationMode == .embeddedInWindow || isPreparingEmbeddedFullscreen {
            closeFullscreenPlayerInWindow()
        }

        // AppKit ignores close requests during native fullscreen animation.
        // This policy is pure and covered independently from NSWindow timing.
        var releaseState = FullscreenDeferredReleaseState()
        releaseLoop: while true {
            switch releaseState.nextAction(
                isTransitioning: isTransitioning,
                hasWindow: fullscreenWindow != nil
            ) {
            case .waitForTransition:
                try? await Task.sleep(for: .milliseconds(25))
            case .requestWindowClose:
                closeFullscreenWindow()
            case .complete:
                break releaseLoop
            }
        }

        fullscreenLyricsVM = nil
        playerVM = nil
        trackActions = .inert
        playbackCoordinator = nil
        lyricsVM = nil
        ledMeterProvider = nil
        cacheServices = nil
        thumbnails = nil
        coverDownloadService = nil
        netEaseCoverService = nil
    }

    func configureEditorServices(
        coverDownloadService: CoverDownloadService,
        netEaseCoverService: NetEaseCoverService
    ) {
        self.coverDownloadService = coverDownloadService
        self.netEaseCoverService = netEaseCoverService
    }

    /// Show the fullscreen player window.
    func showFullscreenWindow() {
        guard !isTransitioning else {
            return
        }

        guard presentationMode != .embeddedInWindow else {
            return
        }

        if dismissMainWindowNowPlayingIfNeeded(before: { [weak self] in
            self?.showFullscreenWindow()
        }) {
            return
        }

        guard let playerVM = playerVM,
              let playbackCoordinator = playbackCoordinator,
              let ledMeterProvider = ledMeterProvider,
              let skinManager = skinManager else {
            print("[FullscreenWindowManager] Error: Dependencies not configured")
            return
        }

        // Request fullscreen mode - this is the single source of truth for surface switching
        LyricsSurfaceManager.shared.requestMode(.fullscreen)

        // If window already exists, just bring it to front and ensure fullscreen
        if let window = fullscreenWindow {
            suspendMainLyricsIfNeeded()
            previousKeyWindow = NSApp.keyWindow === window ? previousKeyWindow : NSApp.keyWindow
            presentationMode = .systemFullscreenSpace
            TelemetryService.shared.updateSkinState()
            installEscapeMonitorIfNeeded()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if !window.styleMask.contains(.fullScreen) {
                isTransitioning = true
                window.toggleFullScreen(nil)
            } else {
                cursorAutoHideCoordinator.start(for: window)
            }
            return
        }

        isTransitioning = true
        presentationMode = .systemFullscreenSpace
        TelemetryService.shared.updateSkinState()

        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let fullscreenLyricsVM = makeFullscreenLyricsViewModel()

        // Use a smaller initial frame so toggleFullScreen animates from current size to fullscreen
        let sourceWindow = NSApp.keyWindow
        let initialFrame: NSRect
        if let sourceWindow = sourceWindow, !sourceWindow.styleMask.contains(.fullScreen) {
            initialFrame = sourceWindow.frame
        } else if let screen = targetScreen {
            let width: CGFloat = min(900, screen.frame.width * 0.5)
            let height: CGFloat = min(700, screen.frame.height * 0.5)
            let x = screen.frame.midX - width / 2
            let y = screen.frame.midY - height / 2
            initialFrame = NSRect(x: x, y: y, width: width, height: height)
        } else {
            initialFrame = NSRect(x: 100, y: 100, width: 900, height: 700)
        }

        let window = FullscreenPlayerWindow(
            contentRect: initialFrame,
            styleMask: [.borderless, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )

        window.title = "\(Constants.appName) - Fullscreen"
        ColorRenderingAdapter.configureNativeWindowForDisplayP3(window)
        window.isRestorable = false
        window.backgroundColor = .black
        // The visible opaque backing lives in the layer-backed root view below.
        // NSWindow.isOpaque/backgroundColor is a WindowServer-level fill, not a
        // layer inside the CA render pass the lyrics' plus blend samples; the
        // embedded host has always provided an opaque layer of its own.
        window.isOpaque = false
        window.hasShadow = false
        // A fullscreen Space presents this as the primary fullscreen window.
        // Keeping it at the normal level avoids the floating-window compositing
        // path while the window is on stage before and after the transition.
        window.level = .normal
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary, .canJoinAllSpaces, .fullScreenAllowsTiling]

        // Create the content view with all necessary environment injected
        let baseContentView: AnyView = {
            let core = FullscreenPlayerView(hostContext: .systemFullscreenSpace) {
                self.closeFullscreenWindow()
            }
            .motionEnvironment()
            .environment(playerVM)
            .environment(playbackCoordinator)
            .environment(fullscreenLyricsVM)
            .environment(ledMeterProvider)
            .environment(AppSettings.shared)
            .environment(skinManager)
            .environmentObject(ThemeStore.shared)
            .environment(\.libraryTrackActions, trackActions)
            if let appSession {
                return AnyView(core.environmentObject(appSession))
            }
            return AnyView(core)
        }()

        let contentView: AnyView
        if let cacheServices,
           let coverDownloadService,
           let netEaseCoverService,
           let uiState {
            contentView = AnyView(
                baseContentView
                    .environment(cacheServices)
                    .environment(thumbnails)
                    .environment(uiState)
                    .environment(coverDownloadService)
                    .environment(netEaseCoverService)
            )
        } else {
            Log.error(
                "Fullscreen editor dependencies missing: cacheServices=\(cacheServices != nil), coverDownloadService=\(coverDownloadService != nil), netEaseCoverService=\(netEaseCoverService != nil), uiState=\(uiState != nil)",
                category: .fullscreen
            )
            contentView = AnyView(baseContentView)
        }

        let hostingView = FullscreenPlayerHostingView(rootView: contentView)
        let rootView = FullscreenPlayerWindowRootView()
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.black.cgColor
        rootView.layer?.isOpaque = true
        window.contentView = rootView
        hostingView.frame = rootView.bounds
        hostingView.autoresizingMask = [.width, .height]
        rootView.addSubview(hostingView)

        suspendMainLyricsIfNeeded()

        previousKeyWindow = NSApp.keyWindow
        fullscreenWindow = window
        FullscreenBlendDiagnostics.observe(window: window)
        installEscapeMonitorIfNeeded()

        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak window] in
            window?.toggleFullScreen(nil)
        }
    }

    /// Present the fullscreen player UI inside the main window detail area.
    func showFullscreenPlayerInWindow() {
        PaneLayoutTrace.log(
            "fullscreen.showEmbedded begin mode=\(presentationMode) ui sidebar=\(uiState?.sidebarVisible.description ?? "nil") lyrics=\(uiState?.lyricsVisible.description ?? "nil") live sidebar=\(AppKitMainSplitWindowController.isSidebarVisible()) lyrics=\(AppKitMainSplitWindowController.isLyricsVisible())"
        )
        if EmbeddedFullscreenTrace.enabled {
            Log.info(
                "[EFS t=\(EmbeddedFullscreenTrace.stamp())] showFullscreenPlayerInWindow.begin mode=\(presentationMode) transitioning=\(isTransitioning)",
                category: .fullscreen
            )
        }
        guard !isTransitioning else { return }
        guard presentationMode == .none else { return }

        if dismissMainWindowNowPlayingIfNeeded(before: { [weak self] in
            self?.showFullscreenPlayerInWindow()
        }) {
            return
        }

        guard playerVM != nil,
              playbackCoordinator != nil,
              ledMeterProvider != nil,
              skinManager != nil else {
            Log.error("Embedded fullscreen dependencies not configured", category: .fullscreen)
            return
        }

        captureEmbeddedHostWindowFrame()
        guard let window = embeddedHostWindow else { return }
        isTransitioning = true
        captureMainPaneVisibilityForEmbeddedFullscreen()
        embeddedTransition.beginEntry(in: window) { [weak self] in
            guard let self else { return }
            self.presentationMode = .embeddedInWindow
            self.isPreparingEmbeddedFullscreen = false
            self.isTransitioning = false
            TelemetryService.shared.updateSkinState()
        }
        isPreparingEmbeddedFullscreen = true
        if EmbeddedFullscreenTrace.enabled {
            let frame = embeddedHostWindowOriginalFrame
            let minSize = embeddedHostWindowOriginalMinSize
            let contentMin = embeddedHostWindowOriginalContentMinSize
            Log.info(
                "[EFS t=\(EmbeddedFullscreenTrace.stamp())] showFullscreenPlayerInWindow.captured frame=\(String(describing: frame)) min=\(String(describing: minSize)) contentMin=\(String(describing: contentMin))",
                category: .fullscreen
            )
        }
        LyricsSurfaceManager.shared.requestMode(.fullscreen)
        if EmbeddedFullscreenTrace.enabled {
            Log.info(
                "[EFS t=\(EmbeddedFullscreenTrace.stamp())] showFullscreenPlayerInWindow.setMode embeddedInWindow",
                category: .fullscreen
            )
        }
        installEscapeMonitorIfNeeded()
        if EmbeddedFullscreenTrace.enabled {
            Log.info(
                "[EFS t=\(EmbeddedFullscreenTrace.stamp())] showFullscreenPlayerInWindow.end mode=\(presentationMode)",
                category: .fullscreen
            )
        }
    }

    func closeFullscreenPlayerInWindow() {
        guard presentationMode == .embeddedInWindow || isPreparingEmbeddedFullscreen else { return }
        PaneLayoutTrace.log("fullscreen.closeEmbedded begin")
        isTransitioning = true
        isExitingEmbeddedFullscreen = true
        embeddedTransition.beginExit { [weak self] in
            self?.isExitingEmbeddedFullscreen = false
            self?.isTransitioning = false
        }
        isPreparingEmbeddedFullscreen = false
        LyricsSurfaceManager.shared.requestMode(.main)

        let sidebarToRestore = suspendedMainSidebarVisibility
        let lyricsToRestore = suspendedMainLyricsVisibility
        suspendedMainSidebarVisibility = nil
        suspendedMainLyricsVisibility = nil

        restoreEmbeddedHostWindowFrameIfNeeded()
        AppKitMainSplitWindowController.restoreFullscreenSuspendedPaneLayout(
            sidebarVisible: sidebarToRestore,
            lyricsVisible: lyricsToRestore,
            reason: "closeEmbedded"
        )
        HomeWindowLayoutState.shared.setEmbeddedFullscreenActive(false)

        presentationMode = .none
        TelemetryService.shared.updateSkinState()
        removeEscapeMonitor()
        uiState?.clearEmbeddedFullscreenTransientPaneState(reason: "closeFullscreenPlayerInWindow")
        AppKitMainSplitWindowController.synchronizeLyricsSurfaceAfterFullscreenTransition(
            reason: "closeEmbedded"
        )
        embeddedTransition.animateExit()
        PaneLayoutTrace.log("fullscreen.closeEmbedded end")
    }

    func mountEmbeddedFullscreenHost(_ host: NSHostingView<AnyView>, in window: NSWindow) {
        embeddedTransition.mount(host, in: window)
    }

    func layoutEmbeddedFullscreenHost() {
        embeddedTransition.layoutContentHost()
    }

    func revealPreparedEmbeddedFullscreen(tokens: MotionTokens, policy: MotionPolicy, onPresented: @escaping () -> Void) {
        guard isPreparingEmbeddedFullscreen else { return }
        embeddedTransition.entryDidLayout(tokens: tokens, policy: policy, onPresented: onPresented)
    }

    func mainWindowWillClose(_ window: NSWindow) {
        guard presentationMode == .embeddedInWindow || embeddedHostWindow === window || embeddedTransition.isAttached(to: window) else { return }

        embeddedTransition.cancel()
        isPreparingEmbeddedFullscreen = false
        isExitingEmbeddedFullscreen = false
        isWindowMiniPlayerRetracted = false
        isTransitioning = false

        PaneLayoutTrace.log(
            "fullscreen.mainWindowWillClose begin mode=\(presentationMode) markerPreservedForNextLaunch=true sidebarSaved=\(String(describing: suspendedMainSidebarVisibility)) lyricsSaved=\(String(describing: suspendedMainLyricsVisibility))"
        )
        LyricsSurfaceManager.shared.requestMode(.main)
        presentationMode = .none
        TelemetryService.shared.updateSkinState()
        removeEscapeMonitor()

        if embeddedHostWindow === window {
            embeddedHostWindowOriginalFrame = nil
            embeddedHostWindowOriginalMinSize = nil
            embeddedHostWindowOriginalContentMinSize = nil
            embeddedHostWindow = nil
        }

        let sidebarWasVisible = suspendedMainSidebarVisibility
        suspendedMainSidebarVisibility = nil
        AppKitMainSplitWindowController.setEmbeddedFullscreenActive(false)
        if let sidebarWasVisible {
            uiState?.sidebarVisible = sidebarWasVisible
        }

        let lyricsWereVisible = suspendedMainLyricsVisibility
        suspendedMainLyricsVisibility = nil
        if let lyricsWereVisible {
            uiState?.lyricsVisible = lyricsWereVisible
        }

        HomeWindowLayoutState.shared.setEmbeddedFullscreenActive(false)
        PaneLayoutTrace.log(
            "fullscreen.mainWindowWillClose end ui sidebar=\(uiState?.sidebarVisible.description ?? "nil") lyrics=\(uiState?.lyricsVisible.description ?? "nil") transientMarkerLeftForStartupRepair=true"
        )
    }

    func resetStaleEmbeddedFullscreenForMainWindowAttach(_ window: NSWindow) {
        guard presentationMode == .embeddedInWindow else { return }
        guard embeddedHostWindow !== window else { return }
        mainWindowWillClose(embeddedHostWindow ?? window)
    }

    /// Close the fullscreen window safely.
    func closeFullscreenWindow() {
        guard let window = fullscreenWindow else { return }

        guard !isTransitioning else { return }

        cursorAutoHideCoordinator.stop()

        if window.styleMask.contains(.fullScreen) {
            isTransitioning = true
            // First exit fullscreen, then order out in delegate callback
            window.toggleFullScreen(nil)
        } else {
            dismissFullscreenWindow(window)
        }
    }

    private func dismissFullscreenWindow(_ window: NSWindow) {
        guard fullscreenWindow === window else {
            isTransitioning = false
            return
        }

        // Request main mode before dismissing - this is the single source of truth
        LyricsSurfaceManager.shared.requestMode(.main)

        let lyricsToRestore = suspendedMainLyricsVisibility
        suspendedMainLyricsVisibility = nil
        AppKitMainSplitWindowController.restoreFullscreenSuspendedPaneLayout(
            sidebarVisible: nil,
            lyricsVisible: lyricsToRestore,
            reason: "dismissSystemFullscreen"
        )

        FullscreenBlendDiagnostics.observe(window: nil)
        window.orderOut(nil)
        window.contentView = nil
        window.delegate = nil
        fullscreenWindow = nil
        isTransitioning = false
        presentationMode = .none
        TelemetryService.shared.updateSkinState()
        cursorAutoHideCoordinator.stop()
        removeEscapeMonitor()
        teardownFullscreenLyricsIfNeeded()
        AppKitMainSplitWindowController.synchronizeLyricsSurfaceAfterFullscreenTransition(
            reason: "dismissSystemFullscreen"
        )
        DispatchQueue.main.async {
            if let previousKeyWindow = self.previousKeyWindow, previousKeyWindow.isVisible {
                previousKeyWindow.makeKeyAndOrderFront(nil)
            } else {
                NSApp.windows.first(where: { $0 !== window && $0.isVisible })?.makeKeyAndOrderFront(
                    nil)
            }
            self.previousKeyWindow = nil
        }
    }

    private func suspendMainLyricsIfNeeded() {
        let isVisible = AppKitMainSplitWindowController.isLyricsVisible() || uiState?.lyricsVisible == true
        suspendedMainLyricsVisibility = isVisible
        PaneLayoutTrace.log(
            "fullscreen.suspendLyrics visible=\(isVisible) live=\(AppKitMainSplitWindowController.isLyricsVisible()) ui=\(uiState?.lyricsVisible.description ?? "nil")"
        )
        if isVisible {
            AppKitMainSplitWindowController.setLyricsVisible(
                false,
                animated: false,
                preserveMirroredState: true
            )
        }
    }

    private func captureMainPaneVisibilityForEmbeddedFullscreen() {
        suspendedMainLyricsVisibility = AppKitMainSplitWindowController.isLyricsVisible() || uiState?.lyricsVisible == true
        let isVisible = AppKitMainSplitWindowController.isSidebarVisible() || uiState?.sidebarVisible == true
        suspendedMainSidebarVisibility = isVisible
        uiState?.beginEmbeddedFullscreenTransientPaneState(
            sidebarVisible: AppKitMainSplitWindowController.isSidebarVisible(),
            lyricsVisible: AppKitMainSplitWindowController.isLyricsVisible(),
            sidebarWidth: AppKitMainSplitWindowController.currentSidebarWidth(),
            lyricsWidth: AppKitMainSplitWindowController.currentLyricsWidth(),
            reason: "suspendMainSidebarForEmbeddedFullscreen"
        )
        PaneLayoutTrace.log(
            "fullscreen.suspendSidebar visible=\(isVisible) live=\(AppKitMainSplitWindowController.isSidebarVisible()) ui=\(uiState?.sidebarVisible.description ?? "nil")"
        )
    }

    private func captureEmbeddedHostWindowFrame() {
        guard embeddedHostWindowOriginalFrame == nil else { return }
        let candidateWindow =
            NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { window in
                window.isVisible
                    && window.canBecomeMain
                    && !window.styleMask.contains(.fullScreen)
            })
        guard let window = candidateWindow else { return }
        guard !window.styleMask.contains(.fullScreen) else { return }
        embeddedHostWindow = window
        embeddedHostWindowOriginalFrame = window.frame
        embeddedHostWindowOriginalMinSize = window.minSize
        embeddedHostWindowOriginalContentMinSize = window.contentMinSize
    }

    private func restoreEmbeddedHostWindowFrameIfNeeded() {
        defer {
            embeddedHostWindowOriginalFrame = nil
            embeddedHostWindowOriginalMinSize = nil
            embeddedHostWindowOriginalContentMinSize = nil
            embeddedHostWindow = nil
        }
        guard let frame = embeddedHostWindowOriginalFrame else { return }
        guard let window = embeddedHostWindow, window.isVisible else { return }
        guard !window.styleMask.contains(.fullScreen) else { return }
        if let contentMin = embeddedHostWindowOriginalContentMinSize,
           window.contentMinSize != contentMin {
            window.contentMinSize = contentMin
        }
        if let minSize = embeddedHostWindowOriginalMinSize,
           window.minSize != minSize {
            window.minSize = minSize
        }
        if window.frame != frame {
            window.setFrame(frame, display: true)
        }
    }

    private func enterFullscreen() {
        guard let window = fullscreenWindow else { return }
        if !window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
    }

    private func dismissMainWindowNowPlayingIfNeeded(
        before retry: @escaping @MainActor () -> Void
    ) -> Bool {
        guard uiState?.dismissNowPlayingForFullscreenPresentation() == true else { return false }

        DispatchQueue.main.async {
            retry()
        }
        return true
    }

    private func installEscapeMonitorIfNeeded() {
        guard escapeEventMonitor == nil else { return }
        escapeEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self = self else { return event }
            guard event.keyCode == 53 else { return event }

            switch self.presentationMode {
            case .systemFullscreenSpace:
                guard let window = self.fullscreenWindow else { return event }
                guard window.isVisible, window.styleMask.contains(.fullScreen), window.isKeyWindow else {
                    return event
                }
                if FullscreenTransientDismissCoordinator.shared.dismissTopmost() {
                    return nil
                }
                self.closeFullscreenWindow()
                return nil
            case .embeddedInWindow:
                let window = self.embeddedHostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
                guard let window else { return event }
                guard window.isVisible, window.isKeyWindow else { return event }
                if FullscreenTransientDismissCoordinator.shared.dismissTopmost() {
                    return nil
                }
                self.closeFullscreenPlayerInWindow()
                return nil
            case .none:
                if self.isPreparingEmbeddedFullscreen {
                    self.closeFullscreenPlayerInWindow()
                    return nil
                }
                return event
            }
        }
    }

    private func removeEscapeMonitor() {
        guard let monitor = escapeEventMonitor else { return }
        NSEvent.removeMonitor(monitor)
        escapeEventMonitor = nil
    }

    // MARK: - NSWindowDelegate

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === fullscreenWindow else {
            return
        }
        installEscapeMonitorIfNeeded()
        window.makeKey()
        isTransitioning = false
        cursorAutoHideCoordinator.start(for: window)
        FullscreenBlendDiagnostics.schedule(after: 0.5, reason: "system-fullscreen-entered")
        FullscreenBlendDiagnostics.schedule(after: 3.5, reason: "system-fullscreen-entered+3.5")
        FullscreenBlendDiagnostics.schedule(after: 9.0, reason: "system-fullscreen-entered+9")

        Task { @MainActor in
            AppCaches.purgeHomePresentationMemoryCaches()
            await ArtworkLoader.clearMemoryCache()
            if let cacheServices = self.cacheServices {
                await cacheServices.playlistArtworkPipeline.clearMemory()
            }
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === fullscreenWindow else {
            return
        }
        cursorAutoHideCoordinator.stop()
        dismissFullscreenWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === fullscreenWindow else {
            return
        }
        cursorAutoHideCoordinator.stop()
        dismissFullscreenWindow(window)
    }

    func window(
        _ window: NSWindow,
        didFailToEnterFullScreenWithError error: Error
    ) {
        guard window === fullscreenWindow else { return }
        print("[FullscreenWindowManager] Failed to enter fullscreen: \(error)")
        dismissFullscreenWindow(window)
    }

    private func makeFullscreenLyricsViewModel() -> LyricsViewModel {
        if let fullscreenLyricsVM {
            return fullscreenLyricsVM
        }

        let viewModel = LyricsViewModel(settings: AppSettings.shared)
        fullscreenLyricsVM = viewModel
        return viewModel
    }

    private func teardownFullscreenLyricsIfNeeded() {
        guard let fullscreenLyricsVM else { return }
        fullscreenLyricsVM.onSeekRequest = nil
        // Note: Surface switching is now handled by LyricsSurfaceManager.requestMode()
        // We just clean up the local ViewModel here
        self.fullscreenLyricsVM = nil
    }
}

private final class FullscreenPlayerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Opaque layer-backed root for the system-fullscreen window's content.
/// Mirrors the embedded host's `FullscreenContentContainer` so the window has
/// an opaque layer inside the Core Animation tree that owns the skin
/// background and the lyrics' plus blend, instead of relying on the
/// WindowServer-level NSWindow backing.
final class FullscreenPlayerWindowRootView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var isOpaque: Bool { true }
}

/// Opt-in Debug probe (`KMGCCC_FULLSCREEN_BLEND_DIAGNOSTICS=1`) for the
/// system-fullscreen lyric blend. Logs are public so `log stream` can read
/// them without a profile. Compiled out of Release builds.
enum FullscreenBlendDiagnostics {
    nonisolated private static let isEnabled: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["KMGCCC_FULLSCREEN_BLEND_DIAGNOSTICS"] == "1"
        #else
        false
        #endif
    }()

    nonisolated private static let logger = Logger(
        subsystem: "kmg.myplayer2",
        category: LogCategory.fullscreen.rawValue
    )

    nonisolated static func schedule(after delay: TimeInterval, reason: String) {
        #if DEBUG
        guard isEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { log(reason: reason) }
        }
        #endif
    }

    @MainActor private static var windowObservers: [NSObjectProtocol] = []

    @MainActor static func observe(window: NSWindow?) {
        #if DEBUG
        guard isEnabled else { return }
        let center = NotificationCenter.default
        for token in windowObservers { center.removeObserver(token) }
        windowObservers.removeAll()
        guard let window else { return }
        func observeKey(_ name: NSNotification.Name) -> NSObjectProtocol {
            let reason = name.rawValue
            return center.addObserver(forName: name, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    schedule(after: 0.25, reason: reason)
                }
            }
        }
        windowObservers = [
            observeKey(NSWindow.didBecomeKeyNotification),
            observeKey(NSWindow.didResignKeyNotification),
        ]
        #endif
    }

    @MainActor static func log(reason: String) {
        #if DEBUG
        guard isEnabled else { return }
        let manager = FullscreenWindowManager.shared
        guard let window = manager.fullscreenWindow else {
            emit("blend-diag [\(reason)] no fullscreen window")
            return
        }
        let scaleText = String(format: "%.1f", window.screen?.backingScaleFactor ?? 0)
        let frameText = "\(Int(window.frame.width))x\(Int(window.frame.height))"
        let windowFields: [String] = [
            "blend-diag [\(reason)] window isOpaque=\(window.isOpaque)",
            "level=\(window.level.rawValue)",
            "styleMask=\(window.styleMask.rawValue)",
            "key=\(window.isKeyWindow)",
            "main=\(window.isMainWindow)",
            "active=\(NSApp.isActive)",
            "visible=\(window.occlusionState.contains(.visible))",
            "scale=\(scaleText)",
            "frame=\(frameText)",
            "bg=\(describe(window.backgroundColor))",
            "colorSpace=\(window.colorSpace?.localizedName ?? "nil")",
        ]
        emit(windowFields.joined(separator: " "))
        for line in describeViews(window.contentView) {
            emit("blend-diag [\(reason)] view \(line)")
        }
        for line in describeLayers(window.contentView?.layer) {
            emit("blend-diag [\(reason)] layer \(line)")
        }
        let config = NativeLyricsSurfaceManager.shared.configurationForConsumers(role: .fullscreen)
        let surface = NativeLyricsSurfaceManager.shared.existingSurface(for: .fullscreen)
        let lyricsFields: [String] = [
            "blend-diag [\(reason)] lyrics",
            "surfaceBlendMode=\(String(describing: config.appearance.compositing.surfaceBlendMode))",
            "isOpaqueSurface=\(config.appearance.compositing.isOpaqueSurface)",
            "renderPass=\(String(describing: config.appearance.compositing.renderPass))",
            "defersSurfaceBlendToHost=\(surface?.view.defersSurfaceBlendToHost ?? false)",
            "renderingActive=\(surface?.isRenderingActive ?? false)",
            "inWindow=\(surface?.view.window != nil)",
            "hidden=\(((surface?.view as NSView?)?.isHiddenOrHasHiddenAncestor) ?? true)",
        ]
        emit(lyricsFields.joined(separator: " "))
        #endif
    }

    #if DEBUG
    private nonisolated static func emit(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }

    private static func describe(_ color: NSColor?) -> String {
        guard let color else { return "nil" }
        return String(describing: color)
    }

    private static func describe(_ color: CGColor?) -> String {
        guard let color else { return "nil" }
        let components = color.components?.map { String(format: "%.2f", $0) }.joined(separator: ",") ?? "?"
        return "rgba(\(components))/a\(String(format: "%.2f", color.alpha))"
    }

    private static func describe(_ layer: CALayer) -> String {
        var fields = [String(describing: type(of: layer))]
        fields.append("b=\(Int(layer.bounds.width))x\(Int(layer.bounds.height))")
        if layer.opacity < 0.999 { fields.append("op=\(String(format: "%.2f", layer.opacity))") }
        if layer.isOpaque { fields.append("opaque") }
        if layer.isHidden { fields.append("hidden") }
        if let background = layer.backgroundColor { fields.append("bg=\(describe(background))") }
        if let filter = layer.compositingFilter {
            fields.append("compositingFilter=\(String(describing: filter))")
        }
        if let filters = layer.filters, !filters.isEmpty {
            fields.append("filters=\(String(describing: filters))")
        }
        if layer.mask != nil { fields.append("hasMask") }
        if layer.masksToBounds { fields.append("clips") }
        if layer.contents != nil { fields.append("contents") }
        if !CATransform3DIsIdentity(layer.transform) { fields.append("transform") }
        return fields.joined(separator: " ")
    }

    private static func describeViews(_ root: NSView?) -> [String] {
        guard let root else { return [] }
        var lines: [String] = []
        var pending: [(NSView, String)] = [(root, "0")]
        while !pending.isEmpty && lines.count < 160 {
            let (view, path) = pending.removeFirst()
            var fields = [
                String(describing: type(of: view)),
                "f=\(Int(view.frame.width))x\(Int(view.frame.height))",
            ]
            if view.isHidden { fields.append("hidden") }
            if let layer = view.layer {
                fields.append("layer=\(String(describing: type(of: layer)))")
                if layer.isOpaque { fields.append("layerOpaque") }
                if let filter = layer.compositingFilter {
                    fields.append("compositingFilter=\(String(describing: filter))")
                }
                if layer.mask != nil { fields.append("hasMask") }
            }
            lines.append("\(path) \(fields.joined(separator: " "))")
            for (index, subview) in view.subviews.enumerated() {
                pending.append((subview, "\(path).\(index)"))
            }
        }
        return lines
    }

    private static func describeLayers(_ root: CALayer?) -> [String] {
        guard let root else { return [] }
        var lines: [String] = []
        var pending: [(CALayer, String)] = [(root, "0")]
        while !pending.isEmpty && lines.count < 260 {
            let (layer, path) = pending.removeFirst()
            lines.append("\(path) \(describe(layer))")
            for (index, sublayer) in (layer.sublayers ?? []).enumerated() {
                pending.append((sublayer, "\(path).\(index)"))
            }
        }
        return lines
    }
    #endif
}

@MainActor
private final class FullscreenCursorAutoHideCoordinator {
    private weak var window: NSWindow?
    private var eventMonitor: Any?
    private var pendingHide: DispatchWorkItem?
    private let hideDelay: TimeInterval = 2.0

    func start(for window: NSWindow) {
        guard window.styleMask.contains(.fullScreen) else {
            stop()
            return
        }

        if self.window !== window {
            stop()
            self.window = window
        }

        window.acceptsMouseMovedEvents = true
        showCursorUntilNextIdlePeriod()

        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .mouseEntered,
                .mouseExited,
                .mouseMoved,
                .leftMouseDown,
                .rightMouseDown,
                .otherMouseDown,
                .leftMouseDragged,
                .rightMouseDragged,
                .otherMouseDragged,
                .scrollWheel
            ]
        ) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    func stop() {
        pendingHide?.cancel()
        pendingHide = nil

        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }

        NSCursor.setHiddenUntilMouseMoves(false)
        window = nil
    }

    private func handle(_ event: NSEvent) {
        guard let window else {
            stop()
            return
        }
        guard event.window === window else { return }
        showCursorUntilNextIdlePeriod()
    }

    private func showCursorUntilNextIdlePeriod() {
        NSCursor.setHiddenUntilMouseMoves(false)
        scheduleHide()
    }

    private func scheduleHide() {
        pendingHide?.cancel()

        let hideWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.hideCursorIfStillIdleInFullscreen()
            }
        }
        pendingHide = hideWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: hideWorkItem)
    }

    private func hideCursorIfStillIdleInFullscreen() {
        pendingHide = nil

        guard let window else { return }
        guard window.isVisible, window.isKeyWindow, window.styleMask.contains(.fullScreen) else {
            return
        }
        guard window.frame.contains(NSEvent.mouseLocation) else {
            scheduleHide()
            return
        }

        NSCursor.setHiddenUntilMouseMoves(true)
    }
}
