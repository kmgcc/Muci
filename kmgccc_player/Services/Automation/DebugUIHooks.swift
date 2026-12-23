//
//  DebugUIHooks.swift
//  kmgccc_player
//
//  Repeatable UI actions for local memory measurement.
//

import AppKit
import Foundation
import MuciLibraryStore
import OSLog

/// Lets a measurement script repeat the navigation, fullscreen and skin actions
/// that drive memory, without accessibility access. Inactive unless the process
/// is launched with `KMGCCC_DEBUG_UI_HOOKS=1` or in test mode (`AppTestMode`).
/// Each action is a Darwin notification, for example
/// `notifyutil -p kmgccc.player.debug.route.home`; it calls the same entry
/// point as the sidebar row, menu command or setting it stands for, then logs
/// the resulting state in the `ui` category.
@MainActor
enum DebugUIHooks {
    fileprivate static let prefix = "kmgccc.player.debug."
    private static let actions = [
        "state",
        "route.home", "route.allsongs", "route.folders",
        "route.albums", "route.artists", "route.playlists",
        "route.playlist.1", "route.playlist.2", "route.playlist.3",
        "route.album.1", "route.album.2", "route.artist.1", "route.artist.2",
        "browse.back", "browse.forward",
        "fullscreen.embedded.enter", "fullscreen.embedded.exit",
        "fullscreen.system.enter", "fullscreen.system.exit",
        "fullscreen.lyrics.toggle",
        "fullscreen.quickpanel.toggle",
        "nowplaying.enter", "nowplaying.exit",
        "lyrics.toggle",
        "skin.fullscreen.next", "skin.window.next",
        "track.next", "track.previous",
        // Measurement needs a deterministic transport state: a relaunched App
        // restores paused, and an entrance-animation sample only exists while
        // the lyrics clock is running.
        "playback.play", "playback.pause", "playback.toggle",
        "memory.relief",
        "library.import",
    ]
    /// Release has no hook path at all: the compiler folds this to `false`, so
    /// `record` and `installIfEnabled` cost nothing and no notification is
    /// registered. The call sites stay readable instead of being wrapped in
    /// `#if DEBUG` one by one.
    private nonisolated static let isEnabled: Bool = {
        #if DEBUG
        isRequested(in: ProcessInfo.processInfo.environment)
        #else
        false
        #endif
    }()
    #if DEBUG
    nonisolated static func isRequested(in environment: [String: String]) -> Bool {
        environment["KMGCCC_DEBUG_UI_HOOKS"] == "1" || AppTestMode.isRequested(in: environment)
    }
    #endif
    nonisolated static var diagnosticsEnabled: Bool { isEnabled }
    private static weak var appSession: AppSessionHost?
    private static var isInstalled = false
    static let fullscreenLyricsToggleNotification = Notification.Name("kmgccc.player.debug.fullscreen.lyrics.toggle")
    static let fullscreenQuickPanelToggleNotification = Notification.Name("kmgccc.player.debug.fullscreen.quickpanel.toggle")
    static let searchTextNotification = Notification.Name("kmgccc.player.debug.search.text")
    // The `ui` log category with public text: the measurement script reads
    // these lines from `log stream`, where `Log` interpolations are redacted.
    private nonisolated static let logger = Logger(subsystem: "kmg.myplayer2", category: LogCategory.ui.rawValue)

    /// Logs a measurement from any thread when the hooks are enabled, such as
    /// how long an offscreen render took.
    nonisolated static func record(_ line: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = "debug-ui " + line()
        logger.notice("\(text, privacy: .public)")
    }

    static func installIfEnabled(appSession: AppSessionHost) {
        guard isEnabled, !isInstalled else { return }
        isInstalled = true
        self.appSession = appSession
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for action in actions {
            CFNotificationCenterAddObserver(
                center,
                nil,
                debugUIHookReceived,
                (prefix + action) as CFString,
                nil,
                .deliverImmediately
            )
        }
        let line = "debug-ui installed prefix=\(prefix) actions=\(actions.joined(separator: ","))"
        logger.notice("\(line, privacy: .public)")
    }

    static func perform(_ name: String) {
        guard name.hasPrefix(prefix), let appSession else { return }
        let action = String(name.dropFirst(prefix.count))
        switch action {
        case "route.home":
            select(.home, in: appSession)
        case "route.allsongs":
            select(.allSongs, in: appSession)
        case "route.folders":
            select(.folders, in: appSession)
        case "route.albums":
            select(.allAlbums, in: appSession)
        case "route.artists":
            select(.allArtists, in: appSession)
        case "route.playlists":
            select(.allPlaylists, in: appSession)
        case let route where route.hasPrefix("route.playlist."):
            let ids = appSession.storeSession?.collections?.playlists.value?.map(\.id) ?? []
            if let id = item(route, "route.playlist.", in: ids) { select(.playlist(id), in: appSession) }
        case let route where route.hasPrefix("route.album."):
            let ids = appSession.storeSession?.collections?.albums.value?.map(\.id) ?? []
            if let id = item(route, "route.album.", in: ids) { select(.album(id), in: appSession) }
        case let route where route.hasPrefix("route.artist."):
            let ids = appSession.storeSession?.collections?.artists.value?.map(\.id) ?? []
            if let id = item(route, "route.artist.", in: ids) { select(.artist(id), in: appSession) }
        case "browse.back":
            appSession.storeSession?.browse?.goBack()
        case "browse.forward":
            appSession.storeSession?.browse?.goForward()
        case "fullscreen.embedded.enter":
            PlaybackCommandActions.enterWindowedFullscreenNowPlaying(appSession: appSession)
        case "fullscreen.embedded.exit":
            FullscreenWindowManager.shared.closeFullscreenPlayerInWindow()
        case "fullscreen.system.enter":
            AppKitMainSplitWindowController.reveal(appSession: appSession)
            FullscreenWindowManager.shared.showFullscreenWindow()
        case "fullscreen.system.exit":
            FullscreenWindowManager.shared.closeFullscreenWindow()
        case "fullscreen.lyrics.toggle":
            NotificationCenter.default.post(name: fullscreenLyricsToggleNotification, object: nil)
        case "fullscreen.quickpanel.toggle":
            NotificationCenter.default.post(name: fullscreenQuickPanelToggleNotification, object: nil)
        case "nowplaying.enter":
            PlaybackCommandActions.openWindowNowPlaying(appSession: appSession)
        case "nowplaying.exit":
            appSession.uiState.showLibrary()
        case "lyrics.toggle":
            AppKitMainSplitWindowController.toggleInspector(appSession: appSession)
        case "skin.fullscreen.next":
            let fullscreen = AppSettings.shared.fullscreen
            fullscreen.setSkinID(nextID(after: fullscreen.skinID, in: SkinRegistry.fullscreenOptions))
        case "skin.window.next":
            let settings = AppSettings.shared
            settings.selectedNowPlayingSkinID = nextID(
                after: settings.selectedNowPlayingSkinID,
                in: SkinRegistry.nowPlayingOptions
            )
        case "track.next":
            Task { await appSession.performPlaybackCommand(.next) }
        case "track.previous":
            Task { await appSession.performPlaybackCommand(.previous) }
        case "playback.play":
            Task { await appSession.performPlaybackCommand(.play) }
        case let hide where hide == "window.content.hide" || hide == "window.content.show":
            // Diagnostic: toggles the window content pane below the embedded
            // fullscreen surface so the two states can be pixel-compared.
            for window in NSApp.windows where window.isVisible && window.contentView != nil {
                window.contentView?.isHidden = hide == "window.content.hide"
            }
        case "playback.pause":
            Task { await appSession.performPlaybackCommand(.pause) }
        case "playback.toggle":
            Task { await appSession.performPlaybackCommand(.playPause) }
        case "memory.relief":
            // Measures how much the routine malloc relief returns at this moment.
            measure("relief") { CacheManager.trimProcessMemory() }
        case "library.import":
            // The picker's way in, for the paths listed in a file, one a line.
            guard let list = ProcessInfo.processInfo.environment["KMGCCC_DEBUG_IMPORT_LIST"],
                  let paths = try? String(contentsOfFile: list, encoding: .utf8).split(separator: "\n"),
                  let importer = appSession.storeSession?.importer else { break }
            let urls = paths.map { URL(fileURLWithPath: String($0)) }
            let start = ContinuousClock.now
            Task {
                let summary = await importer.importFiles(urls, to: importer.currentTarget(), origin: .menu)
                let failures = summary?.failures.map { "\($0.url.lastPathComponent): \($0.message)" } ?? []
                let line = "debug-ui import \(String(describing: start.duration(to: .now))) new=\(summary?.newTracks ?? -1) "
                    + "duplicates=\(summary?.duplicates ?? -1) failed=\(summary?.failed ?? -1) \(failures)"
                logger.notice("\(line, privacy: .public)")
            }
        default:
            break
        }
        logState(action: action, appSession: appSession)
    }

    /// Mirrors the sidebar row action: list pages push, the rest select.
    private static func select(_ target: BrowseSelection, in appSession: AppSessionHost) {
        guard let browse = appSession.storeSession?.browse else { return }
        switch target {
        case .allPlaylists, .allAlbums, .allArtists: browse.push(target)
        default: browse.select(target)
        }
        appSession.uiState.showLibrary()
    }

    /// The 1-based `position` at the end of `route`, in the list's current order.
    private static func item(_ route: String, _ prefix: String, in ids: [String]) -> String? {
        guard let position = Int(route.dropFirst(prefix.count)), ids.indices.contains(position - 1) else { return nil }
        return ids[position - 1]
    }

    private static func measure(_ name: String, _ operation: () -> Void) {
        let before = physicalFootprint()
        let start = ContinuousClock.now
        operation()
        let elapsed = start.duration(to: .now)
        let after = physicalFootprint()
        let line = String(
            format: "debug-ui %@ before=%.1f after=%.1f ms=%.1f",
            name,
            Double(before) / 1_048_576,
            Double(after) / 1_048_576,
            Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        )
        logger.notice("\(line, privacy: .public)")
    }

    private static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    private static func nextID(after current: String, in options: [SkinOption]) -> String {
        guard let index = options.firstIndex(where: { $0.id == current }) else {
            return options.first?.id ?? current
        }
        return options[(index + 1) % options.count].id
    }

    private static func logState(action: String, appSession: AppSessionHost) {
        let browse = appSession.storeSession?.browse
        let selection = browse.map { $0.selection.queueIdentity } ?? "nil"
        var line = "debug-ui action=\(action) selection=\(selection) "
            + "content=\(appSession.uiState.contentMode) "
            + "fullscreen=\(FullscreenWindowManager.shared.presentationMode) "
            + "fullscreenSkin=\(AppSettings.shared.fullscreen.skinID) "
            + "windowSkin=\(AppSettings.shared.selectedNowPlayingSkinID) "
            + "lyrics=\(AppKitMainSplitWindowController.isLyricsVisible()) "
            + "track=\(appSession.playerVM?.currentTrack?.title ?? "nil")"
        if action == "state" {
            let windows = NSApp.windows.filter(\.isVisible).map {
                "\(Int($0.contentView?.bounds.width ?? 0))x\(Int($0.contentView?.bounds.height ?? 0))"
                    + ":visible=\($0.occlusionState.contains(.visible))"
            }
            let playlists = appSession.storeSession?.collections?.playlists.value?.prefix(3).map(\.name) ?? []
            line += " | back=\(browse?.backStack.count ?? 0) forward=\(browse?.forwardStack.count ?? 0)"
                + " playlists=\(playlists) fullscreenSkins=\(SkinRegistry.fullscreenOptions.map(\.id))"
                + " windowSkins=\(SkinRegistry.nowPlayingOptions.map(\.id))"
                + " motionEnabled=\(AppSettings.shared.motionArtworkEnabled) windows=\(windows)"
        }
        logger.notice("\(line, privacy: .public)")
    }
}

private nonisolated func debugUIHookReceived(
    center: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    name: CFNotificationName?,
    object: UnsafeRawPointer?,
    userInfo: CFDictionary?
) {
    guard let rawName = name?.rawValue else { return }
    let action = rawName as String
    Task { @MainActor in DebugUIHooks.perform(action) }
}
