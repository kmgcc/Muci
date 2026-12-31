//
//  MenuBarController.swift
//  myPlayer2
//
//  App-owned native macOS NSStatusItem & NSPopover coordinator.
//  - Left click: toggle compact MenuBarPopoverView.
//  - Option + left click: play/pause directly without opening popover.
//  - Right click: native NSMenu sharing Mini Player track context capabilities
//    plus app-level actions (Show Main Window, Settings, Quit).
//  - Manages Dock icon activation policy safely so the user always retains an
//    entry point to reopen the main window.
//

import AppKit
import Foundation
import MelismaKit
import MelismaModel
import MotionKit
import MuciInterface
import MuciLibraryPages
import MuciLyrics
import MuciMenuBar
import MuciModels
import MuciPlayer
import MuciTheme
import Observation
import SwiftUI

@MainActor
private final class MenuBarActionBox: NSObject {
    let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }
}

@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate, NSMenuDelegate {

    // MARK: - Dependencies

    private weak var appSession: AppSessionHost?
    private weak var playbackCoordinator: PlaybackCoordinator?
    private weak var playerVM: PlayerViewModel?
    private weak var cacheServices: LibraryCacheServices?

    // MARK: - Status Bar & Popover

    private var statusItem: NSStatusItem?
    private var statusItemView: MenuBarStatusItemView?
    private var popover: NSPopover?
    private let popoverLifecycle = MenuBarPopoverLifecycleState()
    private var activeContextMenu: NSMenu?

    // MARK: - Observation & Lyrics Cue State

    private var settingsObserver: NSObjectProtocol?
    private var dockPolicyObserver: NSObjectProtocol?
    private var focusObservers: [NSObjectProtocol] = []
    private var statusButtonAppearanceObservation: NSKeyValueObservation?
    private var isAppearanceSyncScheduled = false
    private var isAppWindowFocused = false
    private var isStarted = false
    private var isObservingSession = false
    private var observationGeneration: UInt64 = 0
    private var lastTrackIdentity: String?
    private var lastSeekRevision: Int?
    private var lastLyricsCueTask: Task<Void, Never>?
    private var cachedCueKey: CueKey?
    private var cachedCueSheet: LyricsCueSheet?
    private var spectrumArtworkTask: Task<Void, Never>?
    private var cachedSpectrumArtworkKey: String?
    private var cachedSpectrumArtwork: MenuBarSpectrumArtwork?

    private static let externalSpectrumArtworkTrackID = UUID(
        uuidString: "7B164F9B-0C32-49E3-8F39-1E56C3D427D1"
    )!

    private struct CueKey: Equatable {
        let trackID: UUID?
        let ttml: String
        let mediaDuration: Double?
        let timingTrackOffset: Double
        let timingLeadIn: Double
        let timingNearSwitchGap: Double
    }

    // MARK: - Lifecycle

    func start() {
        guard !KmgcccPlayerApp.isRunningTests else { return }
        guard !isStarted else { return }
        isStarted = true

        settingsObserver = NotificationCenter.default.addObserver(
            forName: .menuBarSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileSettings(animated: true)
            }
        }

        dockPolicyObserver = NotificationCenter.default.addObserver(
            forName: .dockIconVisibilityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyDockIconActivationPolicy()
            }
        }

        installFocusObservers()
        isAppWindowFocused = evaluateAppWindowFocused()

        applyDockIconActivationPolicy()
        reconcileSettings(animated: false)
    }

    func configure(appSession: AppSessionHost) {
        self.appSession = appSession
        self.playbackCoordinator = appSession.playbackCoordinator
        self.playerVM = appSession.playerVM
        self.cacheServices = appSession.cacheServices
        self.lastTrackIdentity = nil
        self.lastSeekRevision = appSession.playbackCoordinator?.lyricsSeekRevision
        self.cachedCueKey = nil
        self.cachedCueSheet = nil

        rebuildPopoverContent()

        if statusItem != nil {
            startObservingIfNeeded()
            syncFromCurrentState(forceResetLyrics: true, allowBanner: false)
        }
    }

    func releaseLibrarySession() {
        closePopover()
        stopObserving()
        playbackCoordinator = nil
        playerVM = nil
        cacheServices = nil
        lastTrackIdentity = nil
        lastSeekRevision = nil
        cachedCueKey = nil
        cachedCueSheet = nil
        spectrumArtworkTask?.cancel()
        spectrumArtworkTask = nil
        cachedSpectrumArtworkKey = nil
        cachedSpectrumArtwork = nil
        statusItemView?.updateSpectrumArtwork(nil)
        popover?.contentViewController = nil
        statusItemView?.updatePlaybackState(
            hasTrack: false,
            title: "",
            isPlaying: false,
            source: .local,
            externalCaptureEnabled: false,
            externalRealAudioAvailable: false,
            trackChanged: false
        )
        statusItemView?.updateLyricsCueSheet(nil, currentTime: 0, isPlaying: false, resetState: true)
    }

    func shutdown() {
        closePopover()
        stopObserving()
        teardownStatusItem()
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let dockPolicyObserver {
            NotificationCenter.default.removeObserver(dockPolicyObserver)
            self.dockPolicyObserver = nil
        }
        statusButtonAppearanceObservation = nil
        removeFocusObservers()
        isStarted = false
    }

    /// Invoked on PlaybackCoordinator progress ticks so menu bar lyrics stay tightly
    /// anchored to playback time without polling loops.
    func handlePlaybackProgressChanged(_ presentation: NowPlayingPresentation) {
        guard statusItem != nil,
              let coordinator = playbackCoordinator,
              AppSettings.shared.menuBarDisplayMode == .lyrics,
              !isAppWindowFocused else {
            return
        }
        let seekRevision = coordinator.lyricsSeekRevision
        let forceSeek = lastSeekRevision != nil && lastSeekRevision != seekRevision
        lastSeekRevision = seekRevision
        statusItemView?.syncLyricsClock(
            time: coordinator.liveLyricsTime,
            isPlaying: presentation.effectiveLyricsIsPlaying,
            forceSeek: forceSeek
        )
    }

    // MARK: - App Window Focus Tracking (Avoid Redundant Live Lyrics When App Is Focused)

    private func installFocusObservers() {
        removeFocusObservers()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        focusObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let closingWindow: NSWindow? = (name == NSWindow.willCloseNotification)
                    ? (notification.object as? NSWindow)
                    : nil
                Task { @MainActor [weak self] in
                    self?.refreshAppWindowFocus(excluding: closingWindow)
                }
            }
        }
    }

    private func removeFocusObservers() {
        let center = NotificationCenter.default
        for observer in focusObservers {
            center.removeObserver(observer)
        }
        focusObservers.removeAll()
    }

    private func evaluateAppWindowFocused(excluding closingWindow: NSWindow? = nil) -> Bool {
        // Opening the panel activates Muci even when the user came from another app, so the
        // state from before it opened holds until it closes.
        if popover?.isShown == true { return isAppWindowFocused }
        guard NSApp.isActive else { return false }
        let popoverWindow = popover?.contentViewController?.view.window
        let statusWindow = statusItem?.button?.window

        func isEligibleAppWindow(_ window: NSWindow?) -> Bool {
            guard let window,
                  window !== closingWindow,
                  window !== popoverWindow,
                  window !== statusWindow,
                  window.isVisible,
                  !window.isMiniaturized else {
                return false
            }
            if window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return false
            }
            return true
        }

        if isEligibleAppWindow(NSApp.keyWindow) {
            return true
        }
        if NSApp.keyWindow === popoverWindow, isEligibleAppWindow(NSApp.mainWindow) {
            return true
        }
        return isEligibleAppWindow(NSApp.mainWindow)
    }

    private func refreshAppWindowFocus(excluding closingWindow: NSWindow? = nil) {
        let focused = evaluateAppWindowFocused(excluding: closingWindow)
        guard isAppWindowFocused != focused else { return }
        isAppWindowFocused = focused
        statusItemView?.setAppWindowFocused(focused)

        // When returning from app-focused song title back to live lyrics, resync the
        // lyrics clock immediately so karaoke sweep resumes on the exact syllable.
        if !focused,
           AppSettings.shared.menuBarDisplayMode == .lyrics,
           let coordinator = playbackCoordinator {
            statusItemView?.syncLyricsClock(
                time: coordinator.liveLyricsTime,
                isPlaying: coordinator.presentation.effectiveLyricsIsPlaying,
                forceSeek: true
            )
        }
    }

    // MARK: - Settings & Dock Activation Policy

    private func reconcileSettings(animated: Bool) {
        let settings = AppSettings.shared
        applyDockIconActivationPolicy()

        if settings.menuBarEnabled {
            installStatusItemIfNeeded()
            statusItemView?.applySettings(
                iconStyle: settings.menuBarIconStyle,
                nymphaeaStyle: settings.menuBarNymphaeaStyle,
                nymphaeaColorMode: settings.menuBarNymphaeaColorMode,
                nymphaeaDotEffect: settings.menuBarNymphaeaDotEffect,
                wordmarkColorMode: settings.menuBarWordmarkColorMode,
                wordmarkAudioReactiveEnabled: settings.menuBarWordmarkAudioReactiveEnabled,
                spectrumAudioReactiveEnabled: settings.menuBarSpectrumAudioReactiveEnabled,
                spectrumColorMode: settings.menuBarSpectrumColorMode,
                displayMode: settings.menuBarDisplayMode,
                maxTextWidth: settings.menuBarMaxTextWidth,
                fixedWidthEnabled: settings.menuBarFixedWidthEnabled,
                capsuleBackgroundEnabled: settings.menuBarCapsuleBackgroundEnabled,
                trackChangeBannerEnabled: settings.menuBarTrackChangeBannerEnabled,
                animated: animated
            )
            isAppWindowFocused = evaluateAppWindowFocused()
            statusItemView?.setAppWindowFocused(isAppWindowFocused)
            startObservingIfNeeded()
            syncFromCurrentState(forceResetLyrics: false, allowBanner: false)
        } else {
            closePopover()
            stopObserving()
            teardownStatusItem()
        }
    }

    func applyDockIconActivationPolicy() {
        guard !KmgcccPlayerApp.isRunningTests else { return }
        let showDock = AppSettings.shared.effectiveDockIconVisible
        let desired: NSApplication.ActivationPolicy = showDock ? .regular : .accessory
        guard NSApp.activationPolicy() != desired else { return }

        let applied = NSApp.setActivationPolicy(desired)
        if applied, showDock {
            AppDelegate.shared?.refreshDockTileAfterBecomingRegular()
        }
    }

    /// Returns true if `window` is hosted by the menu bar status item or its popover.
    func ownsWindow(_ window: NSWindow) -> Bool {
        if window === statusItem?.button?.window {
            return true
        }
        if window === popover?.contentViewController?.view.window {
            return true
        }
        return statusItemView?.ownsWindow(window) == true
    }

    // MARK: - Status Item Management

    private func installStatusItemIfNeeded() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.isVisible = true

        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }

        // Ensure the status bar window and button always inherit macOS's wallpaper-driven
        // menu bar appearance rather than any app-level override.
        button.appearance = nil
        button.window?.appearance = nil
        button.title = ""
        button.image = nil
        button.setAccessibilityLabel("Muci")

        let customView = MenuBarStatusItemView(frame: NSRect(x: 0, y: 0, width: 30, height: NSStatusBar.system.thickness))
        customView.autoresizingMask = [.width, .height]
        customView.onPreferredLengthChanged = { [weak self, weak item] length in
            guard let self, let item, self.statusItem === item else { return }
            self.applyStatusItemLength(length, to: item)
        }
        customView.onLeftClick = { [weak self, weak button] in
            guard let self, let button else { return }
            self.togglePopover(relativeTo: button)
        }
        customView.onOptionLeftClick = { [weak self] in
            self?.playbackCoordinator?.playPause()
        }
        customView.onRightClick = { [weak self, weak button] in
            guard let self, let button else { return }
            self.closePopover()
            self.presentContextMenu(from: button)
        }
        button.addSubview(customView)

        statusItem = item
        statusItemView = customView

        statusButtonAppearanceObservation = button.observe(
            \.effectiveAppearance,
            options: [.initial, .new]
        ) { [weak self] _, _ in
            // The system flips this dozens of times in a row while it snapshots the item.
            MainActor.assumeIsolated {
                guard let self, !self.isAppearanceSyncScheduled else { return }
                self.isAppearanceSyncScheduled = true
                Task { @MainActor [weak self] in
                    self?.isAppearanceSyncScheduled = false
                    self?.syncMenuBarAppearance()
                }
            }
        }

        let settings = AppSettings.shared
        customView.applySettings(
            iconStyle: settings.menuBarIconStyle,
            nymphaeaStyle: settings.menuBarNymphaeaStyle,
            nymphaeaColorMode: settings.menuBarNymphaeaColorMode,
            nymphaeaDotEffect: settings.menuBarNymphaeaDotEffect,
            wordmarkColorMode: settings.menuBarWordmarkColorMode,
            wordmarkAudioReactiveEnabled: settings.menuBarWordmarkAudioReactiveEnabled,
            spectrumAudioReactiveEnabled: settings.menuBarSpectrumAudioReactiveEnabled,
            spectrumColorMode: settings.menuBarSpectrumColorMode,
            displayMode: settings.menuBarDisplayMode,
            maxTextWidth: settings.menuBarMaxTextWidth,
            fixedWidthEnabled: settings.menuBarFixedWidthEnabled,
            capsuleBackgroundEnabled: settings.menuBarCapsuleBackgroundEnabled,
            trackChangeBannerEnabled: settings.menuBarTrackChangeBannerEnabled,
            animated: false
        )
        isAppWindowFocused = evaluateAppWindowFocused()
        customView.setAppWindowFocused(isAppWindowFocused)
        // Always assign a concrete initial length immediately so NSStatusItem
        // never opens at variableLength (-1) and clips the "Mu" wordmark at launch.
        applyStatusItemLength(customView.preferredLength, to: item)
    }

    private func applyStatusItemLength(_ length: CGFloat, to item: NSStatusItem) {
        item.length = length
        item.button?.frame.size.width = length
        statusItemView?.frame = item.button?.bounds ?? NSRect(x: 0, y: 0, width: length, height: NSStatusBar.system.thickness)
    }

    private func teardownStatusItem() {
        statusButtonAppearanceObservation = nil
        statusItemView?.teardown()
        statusItemView?.removeFromSuperview()
        statusItemView = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func isMenuBarDarkAppearance() -> Bool {
        guard let appearance = statusItem?.button?.effectiveAppearance else {
            return true
        }
        let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        return match == .darkAqua || match == .vibrantDark
    }

    private func syncMenuBarAppearance() {
        if let button = statusItem?.button {
            if button.appearance != nil { button.appearance = nil }
            if button.window?.appearance != nil { button.window?.appearance = nil }
        }
        let isDark = isMenuBarDarkAppearance()
        let targetScheme: ColorScheme = isDark ? .dark : .light
        if popoverLifecycle.menuBarColorScheme != targetScheme {
            popoverLifecycle.menuBarColorScheme = targetScheme
        }
        let targetAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if let popover {
            if popover.appearance?.name != targetAppearance?.name {
                popover.appearance = targetAppearance
            }
            if let popoverWindow = popover.contentViewController?.view.window,
               popoverWindow.appearance?.name != targetAppearance?.name {
                popoverWindow.appearance = targetAppearance
            }
        }
    }

    // MARK: - Popover Management

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        if let popover, popover.isShown {
            closePopover()
            return
        }
        showPopover(relativeTo: button)
    }

    /// Opens the player from inside the App.
    func openPopover() {
        guard let button = statusItem?.button, popover?.isShown != true else { return }
        showPopover(relativeTo: button)
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        let popover = ensurePopover()
        if popover.contentViewController == nil {
            rebuildPopoverContent()
        }
        syncMenuBarAppearance()
        popoverLifecycle.hidesLyrics = isAppWindowFocused
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let anchorRect = statusItemView?.visibleContentRect ?? button.bounds
        popover.show(relativeTo: anchorRect, of: button, preferredEdge: .minY)
        syncMenuBarAppearance()
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() {
        guard let popover, popover.isShown else { return }
        popover.performClose(nil)
    }

    private func ensurePopover() -> NSPopover {
        if let popover {
            return popover
        }
        let created = NSPopover()
        created.behavior = .transient
        created.delegate = self
        popover = created
        return created
    }

    private func rebuildPopoverContent() {
        let popover = ensurePopover()
        guard let playbackCoordinator,
              let playerVM,
              let cacheServices else {
            let placeholder = VStack(spacing: 8) {
                Text("正在准备资料库")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("打开主窗口") { [weak self] in
                    self?.closePopover()
                    self?.revealMainWindow()
                }
                .buttonStyle(AppPanelButtonStyle())
            }
            .padding(20)
            .frame(width: 240)
            popover.contentViewController = NSHostingController(rootView: placeholder)
            return
        }

        let rootView = MenuBarPopoverView(
            lifecycle: popoverLifecycle,
            onOpenMainWindow: { [weak self] in
                self?.revealMainWindow()
            },
            onDismissPopover: { [weak self] in
                self?.closePopover()
            }
        )
        .environment(playbackCoordinator)
        .environment(playerVM)
        .environment(\.libraryTrackActions, appSession?.trackActions ?? .inert)
        .environment(\.storeLibrarySession, appSession?.storeSession)
        .environment(appSession?.storeSession?.thumbnails)
        .environment(cacheServices)
        .environment(AppSettings.shared)
        .environmentObject(ThemeStore.shared)
        .motionEnvironment()

        let controller = NSHostingController(rootView: rootView)
        popover.contentViewController = controller
    }

    func popoverWillShow(_ notification: Notification) {
        statusItemView?.setPopoverPresented(true)
        popoverLifecycle.markPresented()
    }

    func popoverDidClose(_ notification: Notification) {
        statusItemView?.setPopoverPresented(false)
        popoverLifecycle.markDismissed()
        // Focus changes were held back while the panel was open.
        Task { @MainActor [weak self] in
            self?.refreshAppWindowFocus()
        }
    }

    // MARK: - Right-Click Native Context Menu (Shared Track Capabilities + App Actions)

    private func presentContextMenu(from button: NSStatusBarButton) {
        let menu = buildContextMenu()
        menu.delegate = self
        activeContextMenu = menu
        // Pop up anchored cleanly below the status item without leaving statusItem.menu set
        // (which would intercept left clicks).
        let anchorPoint = NSPoint(x: 0, y: button.bounds.height + 4)
        menu.popUp(positioning: nil, at: anchorPoint, in: button)
    }

    func menuDidClose(_ menu: NSMenu) {
        if activeContextMenu === menu {
            activeContextMenu = nil
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        var addedTrackSection = false
        if let playbackCoordinator, let actions = appSession?.trackActions {
            let presentation = playbackCoordinator.presentation

            if presentation.musicEnrichment != nil {
                menu.addItem(makeMenuItem(title: "音乐资料", systemImage: "text.book.closed") { [weak self] in
                    self?.openMainWindowAndPerform(.showMusicEnrichment)
                })
                addedTrackSection = true
            }

            if let track = presentation.localTrack {
                addedTrackSection = true
                appendLocalTrackMenuItems(
                    to: menu,
                    track: track,
                    actions: actions
                )

                if presentation.canEditExternalInfo {
                    menu.addItem(.separator())
                    menu.addItem(makeMenuItem(title: "编辑外部播放覆盖信息", systemImage: "slider.horizontal.3") { [weak self] in
                        self?.openMainWindowAndPerform(.editExternalPlaybackInfo)
                    })
                }
            } else if presentation.canEditExternalInfo {
                addedTrackSection = true
                menu.addItem(makeMenuItem(title: "编辑外部播放覆盖信息", systemImage: "slider.horizontal.3") { [weak self] in
                    self?.openMainWindowAndPerform(.editExternalPlaybackInfo)
                })
            }
        }

        if addedTrackSection {
            menu.addItem(.separator())
        }

        // Application-level actions (always available, including when main window is closed or Dock is hidden)
        menu.addItem(makeMenuItem(
            title: NSLocalizedString("menu.show_main_window", value: "显示主窗口", comment: "Show Main Window"),
            systemImage: "macwindow"
        ) { [weak self] in
            self?.revealMainWindow()
        })

        menu.addItem(makeMenuItem(
            title: NSLocalizedString("menu.settings", value: "设置…", comment: "Settings"),
            systemImage: "gearshape"
        ) { [weak self] in
            self?.openSettings()
        })

        menu.addItem(.separator())

        menu.addItem(makeMenuItem(title: "退出 Muci", systemImage: "power") {
            NSApp.terminate(nil)
        })

        return menu
    }

    /// Mirrors `MiniPlayerLeftSection.nowPlayingInfoContextMenu` + `TrackActionMenuContent`
    /// capabilities so the menu bar shares the exact same track actions and confirmations.
    private func appendLocalTrackMenuItems(
        to menu: NSMenu,
        track: Track,
        actions: LibraryTrackActions
    ) {
        if let setLikeState = actions.setLikeState {
            let isLiked = actions.likeState(track.id) == .liked
            menu.addItem(makeMenuItem(
                title: isLiked ? "取消喜欢" : "喜欢",
                systemImage: isLiked ? "heart.slash" : "heart"
            ) {
                Task { await setLikeState(isLiked ? .none : .liked, track.id) }
            })
            menu.addItem(.separator())
        }

        if let addToPlaylist = actions.addToPlaylist {
            let playlistMenuItem = NSMenuItem(title: "添加到播放列表...", action: nil, keyEquivalent: "")
            playlistMenuItem.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: nil)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let playlists = actions.playlists()
            for playlist in playlists {
                submenu.addItem(makeMenuItem(title: playlist.name, systemImage: "music.note.list") {
                    Task { await addToPlaylist([track.id], playlist) }
                })
            }
            if let addToNewPlaylist = actions.addToNewPlaylist {
                if !playlists.isEmpty { submenu.addItem(.separator()) }
                submenu.addItem(makeMenuItem(title: "新建播放列表", systemImage: "plus") {
                    Task { await addToNewPlaylist([track.id]) }
                })
            }
            playlistMenuItem.submenu = submenu
            menu.addItem(playlistMenuItem)
            menu.addItem(.separator())
        }

        menu.addItem(makeMenuItem(title: "查看详情", systemImage: "doc.text") { [weak self] in
            self?.openMainWindowAndPerform(.showTrackDetails(track.id))
        })

        if actions.editor != nil {
            menu.addItem(makeMenuItem(title: "编辑歌曲信息", systemImage: "info.circle") { [weak self] in
                self?.openMainWindowAndPerform(.editTrack(track.id))
            })
        }

        if TrackMenuSubject(track).canRelocate, let relocate = actions.relocate {
            menu.addItem(makeMenuItem(title: "重新定位音频文件…", systemImage: "waveform.badge.magnifyingglass") { [weak self] in
                // The panel is a sheet of the main window.
                self?.openMainWindow { relocate(track.id) }
            })
        }

        if let moveToFolder = actions.moveToFolder, actions.canMoveToFolder([track.id]) {
            menu.addItem(makeMenuItem(title: "移到音乐文件夹", systemImage: "folder") { [weak self] in
                // Asks for the folder in the main window when none is chosen.
                self?.openMainWindow { Task { await moveToFolder([track.id]) } }
            })
        }

        if let showArtist = actions.showArtist, !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            menu.addItem(makeMenuItem(title: "查看艺人", systemImage: "person.crop.circle") { [weak self] in
                self?.openMainWindow { showArtist(track.id) }
            })
        }

        if let showAlbum = actions.showAlbum, !track.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            menu.addItem(makeMenuItem(title: "查看专辑", systemImage: "rectangle.stack") { [weak self] in
                self?.openMainWindow { showAlbum(track.id) }
            })
        }

        if let delete = actions.delete {
            menu.addItem(.separator())
            menu.addItem(makeMenuItem(title: "从资料库删除", systemImage: "trash") { [weak self] in
                self?.confirmAndDeleteTrack(track, delete: delete)
            })
        }
    }

    private func confirmAndDeleteTrack(_ track: Track, delete: @escaping ([UUID]) async -> Void) {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("context.delete_track_confirm_title", value: "从资料库删除歌曲？", comment: "")
        alert.informativeText = TrackDeletionConfirmationRequest(tracks: [track]).message(appSession?.trackActions.deletedSongFiles([track.id]))
        let deleteButton = alert.addButton(
            withTitle: NSLocalizedString("context.delete_confirm", value: "删除", comment: "")
        )
        deleteButton.hasDestructiveAction = true
        alert.addButton(
            withTitle: NSLocalizedString("edit.track.cancel", value: "取消", comment: "")
        )

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if track.mediaSelection != nil {
            // Shared CUE / SACD original deletion may ask a follow-up prompt inside the main window.
            revealMainWindow()
        }
        Task { await delete([track.id]) }
    }

    private func makeMenuItem(
        title: String,
        systemImage: String,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(handleDynamicMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = MenuBarActionBox(action)
        item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        item.isEnabled = true
        return item
    }

    @objc private func handleDynamicMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuBarActionBox else {
            return
        }
        box.action()
    }

    // MARK: - Window & Settings Routing

    func revealMainWindow() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let appSession {
            Task { @MainActor in
                await appSession.setupIfNeeded()
                _ = AppKitMainSplitWindowController.reveal(appSession: appSession)
            }
            return
        }
        if !AppKitMainSplitWindowController.bringToFrontIfPossible() {
            AppDelegate.showMainWindow()
        }
    }

    private func openSettings() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let appSession {
            Task { @MainActor in
                await appSession.setupIfNeeded()
                _ = AppKitMainSplitWindowController.reveal(appSession: appSession)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .presentSettingsFromMenu, object: nil)
                }
            }
        } else {
            revealMainWindow()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .presentSettingsFromMenu, object: nil)
            }
        }
    }

    private func openMainWindowAndPerform(_ action: UIStateViewModel.PendingMenuBarTrackAction) {
        openMainWindow { [weak self] in self?.appSession?.uiState.pendingMenuBarTrackAction = action }
    }

    /// Runs `action` once the main window is there.
    private func openMainWindow(then action: @escaping @MainActor () -> Void) {
        guard let appSession else {
            revealMainWindow()
            return
        }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            await appSession.setupIfNeeded()
            _ = AppKitMainSplitWindowController.reveal(appSession: appSession)
            DispatchQueue.main.async { action() }
        }
    }

    // MARK: - Reactive State Observation (Zero Polling)

    private func startObservingIfNeeded() {
        guard !isObservingSession, statusItem != nil, playbackCoordinator != nil else { return }
        isObservingSession = true
        observationGeneration &+= 1
        observeSessionLoop(generation: observationGeneration)
    }

    private func stopObserving() {
        isObservingSession = false
        observationGeneration &+= 1
        lastLyricsCueTask?.cancel()
        lastLyricsCueTask = nil
        spectrumArtworkTask?.cancel()
        spectrumArtworkTask = nil
    }

    private func observeSessionLoop(generation: UInt64) {
        guard isObservingSession,
              generation == observationGeneration,
              let playbackCoordinator else {
            return
        }

        withObservationTracking {
            _ = playbackCoordinator.stablePresentation
            _ = playbackCoordinator.activeSource
            _ = NativeLyricsSurfaceManager.shared.documentPublication.revision
            _ = ExternalAudioCaptureCoordinator.shared.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isObservingSession,
                      generation == self.observationGeneration else {
                    return
                }
                self.syncFromCurrentState(forceResetLyrics: false, allowBanner: true)
                self.observeSessionLoop(generation: generation)
            }
        }
    }

    private func syncFromCurrentState(forceResetLyrics: Bool, allowBanner: Bool) {
        guard let statusItemView, let playbackCoordinator else { return }

        let presentation = playbackCoordinator.stablePresentation
        let identity = Self.trackIdentity(for: presentation)
        let trackChanged = lastTrackIdentity != identity
        let shouldFireBanner = allowBanner && trackChanged && lastTrackIdentity != nil
        lastTrackIdentity = identity

        // Capture runs only while something asks for it. The menu bar must ask whenever
        // capture is enabled, not once it is already running: with the main window closed,
        // nothing else would start it.
        let externalCaptureEnabled = presentation.source.isExternal
            && AppSettings.shared.externalAudioCaptureEnabled
        let externalRealAudioAvailable = externalCaptureEnabled
            && ExternalAudioCaptureCoordinator.shared.usesLiveExternalAudio

        statusItemView.updatePlaybackState(
            hasTrack: presentation.hasTrack,
            title: presentation.title,
            isPlaying: presentation.isPlaying,
            source: presentation.source,
            externalCaptureEnabled: externalCaptureEnabled,
            externalRealAudioAvailable: externalRealAudioAvailable,
            trackChanged: shouldFireBanner
        )

        if AppSettings.shared.menuBarDisplayMode == .lyrics {
            refreshLyricsCueSheetIfNeeded(
                presentation: presentation,
                forceReset: forceResetLyrics || trackChanged
            )
        } else {
            lastLyricsCueTask?.cancel()
            lastLyricsCueTask = nil
        }

        refreshSpectrumArtworkIfNeeded(presentation: presentation)
    }

    private func refreshSpectrumArtworkIfNeeded(presentation: NowPlayingPresentation) {
        let settings = AppSettings.shared
        guard settings.menuBarIconStyle == .spectrum,
              settings.menuBarSpectrumColorMode == .artwork,
              presentation.hasTrack else {
            spectrumArtworkTask?.cancel()
            spectrumArtworkTask = nil
            statusItemView?.updateSpectrumArtwork(nil)
            return
        }

        let artworkKey: String = {
            if presentation.source == .local, let sourceKey = presentation.localArtworkSourceKey {
                return "local-\(sourceKey)"
            }
            let id = presentation.artworkIdentity
                ?? presentation.lyricsIdentity
                ?? presentation.localTrack?.id.uuidString
                ?? "none"
            return "ext-\(id)-\(ArtworkDataFingerprint.sampledString(for: presentation.artworkData))"
        }()

        if cachedSpectrumArtworkKey == artworkKey {
            statusItemView?.updateSpectrumArtwork(cachedSpectrumArtwork)
            return
        }

        spectrumArtworkTask?.cancel()
        let cacheServices = self.cacheServices
        let localSource = presentation.source == .local
            ? presentation.localDisplayArtworkSource
            : nil
        let artworkData = presentation.artworkData
        let trackID = presentation.artworkDisplayTrackID
            ?? presentation.displayTrackID
            ?? presentation.localTrack?.id
            ?? Self.externalSpectrumArtworkTrackID
        let isArtworkLoading = presentation.isArtworkLoading

        spectrumArtworkTask = Task { @MainActor [weak self] in
            var nsImage: NSImage?
            if let localSource, let cacheServices {
                nsImage = await cacheServices.trackArtworkCache.thumbnail(for: localSource)
            } else if let artworkData, !artworkData.isEmpty {
                let snapshot = await ArtworkAssetStore.shared.snapshotMetadata(
                    trackID: trackID,
                    artworkData: artworkData
                )
                nsImage = snapshot?.thumbnailImage ?? snapshot?.fullImage
            }

            guard !Task.isCancelled, let self else { return }

            guard let sourceCG = nsImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                if !isArtworkLoading {
                    self.cachedSpectrumArtworkKey = artworkKey
                    self.cachedSpectrumArtwork = nil
                    self.statusItemView?.updateSpectrumArtwork(nil)
                }
                return
            }

            // Bake the blurred cover texture ONCE off the main actor (zero real-time blur).
            let baked = await Task.detached(priority: .utility) {
                MenuBarSpectrumArtworkBaker.bake(from: sourceCG)
            }.value

            guard !Task.isCancelled else { return }
            self.cachedSpectrumArtworkKey = artworkKey
            self.cachedSpectrumArtwork = baked
            self.statusItemView?.updateSpectrumArtwork(baked)
        }
    }

    private func refreshLyricsCueSheetIfNeeded(
        presentation: NowPlayingPresentation,
        forceReset: Bool
    ) {
        guard let playbackCoordinator else { return }
        let manager = NativeLyricsSurfaceManager.shared
        let trackID = presentation.displayTrackID
        let ttml = manager.currentTrackID == trackID ? manager.currentTTML : ""
        let duration = manager.currentMediaDuration ?? (presentation.duration > 0 ? presentation.duration : nil)
        let config = manager.configurationForConsumers(role: .main)

        let key = CueKey(
            trackID: trackID,
            ttml: ttml,
            mediaDuration: duration,
            timingTrackOffset: config.behavior.timing.trackOffset,
            timingLeadIn: config.behavior.timing.leadIn,
            timingNearSwitchGap: config.behavior.timing.nearSwitchGap
        )

        if ttml.isEmpty {
            lastLyricsCueTask?.cancel()
            lastLyricsCueTask = nil
            cachedCueKey = key
            cachedCueSheet = nil
            statusItemView?.updateLyricsCueSheet(
                nil,
                currentTime: playbackCoordinator.liveLyricsTime,
                isPlaying: presentation.effectiveLyricsIsPlaying,
                resetState: true
            )
            return
        }

        if cachedCueKey == key, let cachedCueSheet {
            statusItemView?.updateLyricsCueSheet(
                cachedCueSheet,
                currentTime: playbackCoordinator.liveLyricsTime,
                isPlaying: presentation.effectiveLyricsIsPlaying,
                resetState: forceReset
            )
            return
        }

        lastLyricsCueTask?.cancel()
        lastLyricsCueTask = Task { @MainActor [weak self] in
            let document = await manager.documentForConsumers()
            guard !Task.isCancelled, let self, let coordinator = self.playbackCoordinator else { return }
            guard let document else {
                self.cachedCueKey = key
                self.cachedCueSheet = nil
                self.statusItemView?.updateLyricsCueSheet(
                    nil,
                    currentTime: coordinator.liveLyricsTime,
                    isPlaying: coordinator.presentation.effectiveLyricsIsPlaying,
                    resetState: true
                )
                return
            }

            // Build the immutable LyricsCueSheet off the main actor.
            let preparedCues = await Task.detached(priority: .userInitiated) {
                LyricsCueSheet(
                    document: document,
                    configuration: config,
                    mediaDuration: duration
                )
            }.value

            guard !Task.isCancelled else { return }
            self.cachedCueKey = key
            self.cachedCueSheet = preparedCues
            self.statusItemView?.updateLyricsCueSheet(
                preparedCues,
                currentTime: coordinator.liveLyricsTime,
                isPlaying: coordinator.presentation.effectiveLyricsIsPlaying,
                resetState: true
            )
        }
    }

    private static func trackIdentity(for presentation: NowPlayingPresentation) -> String? {
        if let localTrackID = presentation.localTrack?.id {
            return localTrackID.uuidString
        }
        if let stableKey = presentation.externalStableKey, !stableKey.isEmpty {
            return stableKey
        }
        guard presentation.hasTrack else { return nil }
        return "\(presentation.source.rawValue)|\(presentation.title)|\(presentation.artist)|\(presentation.duration)"
    }
}
