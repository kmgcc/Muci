//
//  DebugAutomationHandler.swift
//  kmgccc_player
//
//  Debug-only UI control surface for local Agent test runs.
//
//  Requests arrive through the normal Automation IPC listener, so they use the
//  same socket, installation secret and peer checks as every other automation
//  call. The handler is compiled only into Debug builds and only answers while
//  the App runs with `KMGCCC_DEBUG_UI_HOOKS=1` or `KMGCCC_TEST_MODE=1`. It calls
//  the same entry points as the sidebar, toolbar, menu commands and fullscreen
//  manager; it never writes the resulting state directly.
//

import MuciFoundation
import MuciModels
import MuciPlayer
import MuciSkins

#if DEBUG

import AppKit
import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol

@MainActor
struct DebugAutomationHandler {
    private weak var appSession: AppSessionHost?

    init(appSession: AppSessionHost?) {
        self.appSession = appSession
    }

    static var isEnabled: Bool { DebugUIHooks.diagnosticsEnabled }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        guard Self.isEnabled else {
            return .failure(for: request, error: AutomationError(
                code: .methodNotFound,
                message: "Debug UI automation is not enabled for this launch."
            ))
        }
        guard let appSession else {
            return .failure(for: request, error: AutomationError(
                code: .serverUnavailable,
                message: "The player App is no longer available.",
                retryable: true
            ))
        }

        let params = request.params?.objectValue ?? [:]
        switch request.method {
        case "debug.ui.state":
            return .success(for: request, result: Self.state(appSession: appSession))
        case "debug.ui.action":
            guard let action = params["action"]?.stringValue else {
                return .failure(for: request, error: AutomationError(
                    code: .invalidRequest,
                    message: "debug.ui.action needs an action string."
                ))
            }
            var arguments = params["params"]?.objectValue ?? [:]
            for (key, value) in params where key != "action" && key != "params" {
                arguments[key] = value
            }
            do {
                let result = try await Self.perform(action, params: arguments, appSession: appSession)
                return .success(for: request, result: result)
            } catch let error as DebugActionError {
                return .failure(for: request, error: AutomationError(
                    code: .invalidRequest,
                    message: error.message
                ))
            } catch {
                return .failure(for: request, error: AutomationError(
                    code: .internalError,
                    message: error.localizedDescription
                ))
            }
        default:
            return .failure(for: request, error: AutomationError(
                code: .methodNotFound,
                message: "Unknown debug method \(request.method)."
            ))
        }
    }

    // MARK: - State

    static func state(appSession: AppSessionHost) -> AutomationJSONValue {
        let uiState = appSession.uiState
        let presentation = appSession.playbackCoordinator?.presentation
        let settings = AppSettings.shared
        let fullscreen = FullscreenWindowManager.shared

        let contentMode: String
        switch uiState.contentMode {
        case .library: contentMode = "library"
        case .nowPlaying: contentMode = "nowPlaying"
        case .playbackHistory: contentMode = "playbackHistory"
        }

        let fullscreenMode: String
        switch fullscreen.presentationMode {
        case .none: fullscreenMode = "none"
        case .systemFullscreenSpace: fullscreenMode = "system"
        case .embeddedInWindow: fullscreenMode = "embedded"
        }

        let selection = appSession.storeSession?.browse?.selection.queueIdentity ?? "nil"
        let windows: [AutomationJSONValue] = NSApp.windows
            .filter { $0.isVisible || $0 === fullscreenKeyWindow() }
            .map { window in
                .object([
                    "title": .string(window.title),
                    "width": .number(Double(window.frame.width)),
                    "height": .number(Double(window.frame.height)),
                    "x": .number(Double(window.frame.origin.x)),
                    "y": .number(Double(window.frame.origin.y)),
                    "isKey": .boolean(window.isKeyWindow),
                    "isMain": .boolean(window === NSApp.mainWindow),
                ])
            }

        var payload: [String: AutomationJSONValue] = [
            "pid": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "contentMode": .string(contentMode),
            "selection": .string(selection),
            "fullscreenMode": .string(fullscreenMode),
            "usesFullscreenPlayerUI": .boolean(fullscreen.usesFullscreenPlayerUI),
            "sidebarVisible": .boolean(uiState.sidebarVisible),
            "lyricsVisible": .boolean(uiState.lyricsVisible),
            "windowSkinID": .string(settings.selectedNowPlayingSkinID),
            "fullscreenSkinID": .string(settings.fullscreen.skinID),
            "miniPlayerGlassMaterial": .string(settings.fullscreenMiniPlayerGlassMaterial.rawValue),
            "playbackControlsAutoHideSeconds": .number(
                settings.fullscreen.playbackControlsAutoHideSeconds(for: settings.fullscreen.skinID)
            ),
            "windowSkins": .array(SkinRegistry.nowPlayingOptions.map(skinOption)),
            "fullscreenSkins": .array(SkinRegistry.fullscreenOptions.map(skinOption)),
            "windows": .array(windows),
            "trackCount": .number(Double((try? appSession.storeSession?.store?.counts(scope: .all).value.count) ?? 0)),
            "playlistCount": .number(Double(appSession.storeSession?.collections?.playlists.value?.count ?? 0)),
        ]
        // Layout facts a visual reviewer needs: the usable page above the mini
        // player, the toolbar inset and reserve around the Now Playing content,
        // and the offset its host adds. Without these, "is the cover centred"
        // can only be guessed from pixels.
        let layoutState = HomeWindowLayoutState.shared
        let geometry = layoutState.geometry
        let miniPlayer = layoutState.miniPlayerFrameInWindow
        let reserve = SkinHostLayout.windowMiniPlayerReserve(measuredHeight: miniPlayer.height)
        let centerPaneHeight = max(0, geometry.centerMaxYInWindow - geometry.centerMinYInWindow)
        let mainWindow = NSApp.windows.first { $0.isVisible && $0.title.hasPrefix("Muci") }
        let topInset = mainWindow.map { max(0, $0.frame.height - $0.contentLayoutRect.height) } ?? 0
        let contentHeight = max(0, centerPaneHeight - topInset - reserve)
        let contentOffset = SkinHostLayout.windowContentOffset(
            for: SkinRegistry.descriptor(for: settings.selectedNowPlayingSkinID),
            contentHeight: contentHeight, topInset: topInset
        )
        payload["layout"] = .object([
            "windowHeight": .number(Double(mainWindow?.frame.height ?? 0)),
            "contentLayoutHeight": .number(Double(mainWindow?.contentLayoutRect.height ?? 0)),
            "centerPaneHeight": .number(Double(centerPaneHeight)),
            "miniPlayerTop": .number(Double(miniPlayer.minY)),
            "miniPlayerHeight": .number(Double(miniPlayer.height)),
            "topInset": .number(Double(topInset)),
            "reserve": .number(Double(reserve)),
            "contentHeight": .number(Double(contentHeight)),
            "contentCenterY": .number(Double(geometry.centerMinYInWindow + topInset + contentHeight / 2 + contentOffset)),
            "contentOffset": .number(Double(contentOffset)),
        ])
        payload["pane"] = .object(AppKitMainSplitWindowController.debugPaneDiagnostics().mapValues { Self.jsonValue($0) })
        if let presentation {
            payload["playback"] = .object([
                "title": .string(presentation.title),
                "artist": .string(presentation.artist),
                "album": .string(presentation.album ?? ""),
                "isPlaying": .boolean(presentation.isPlaying),
                "currentTime": .number(presentation.currentTime),
                "duration": .number(presentation.duration),
                "source": .string(presentation.source == .local ? "local" : "external"),
                "activeSource": .string(appSession.playbackCoordinator?.activeSource.rawValue ?? "local"),
                "trackID": .string(presentation.localTrack?.id.uuidString ?? ""),
                "hasArtwork": .boolean(presentation.artworkData != nil || presentation.localArtworkFileURL != nil),
            ])
        }
        payload["externalAudioCapture"] = .object([
            "enabled": .boolean(settings.externalAudioCaptureEnabled),
            "state": .string(ExternalAudioCaptureCoordinator.shared.state.statusTitle),
            "isAuthorizationProbing": .boolean(ExternalAudioCaptureCoordinator.shared.isAuthorizationProbing),
            "guideState": .string(appSession.externalAudioCaptureGuide?.state.rawValue ?? "none"),
            "guidePresentedThisLaunch": .boolean(appSession.externalAudioCaptureGuide?.hasPresentedInCurrentLaunch ?? false),
        ])
        if let notice = uiState.sidebarNotice {
            payload["sidebarNotice"] = .object([
                "message": .string(notice.message),
                "detail": .string(notice.detail ?? ""),
                "actionTitle": .string(notice.actionTitle ?? ""),
                "noticeKey": .string(notice.noticeKey ?? ""),
                "isSticky": .boolean(notice.isSticky),
            ])
        } else {
            payload["sidebarNotice"] = .null
        }
        return .object(payload)
    }

    private static func skinOption(_ option: SkinOption) -> AutomationJSONValue {
        .object([
            "id": .string(option.id),
            "name": .string(option.name),
            "customPackage": .boolean(option.isCustomPackage),
        ])
    }

    private static func fullscreenKeyWindow() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.title.contains("Fullscreen") }
    }

    private static func jsonValue(_ value: Any) -> AutomationJSONValue {
        switch value {
        case let flag as Bool: return .boolean(flag)
        case let number as Int: return .number(Double(number))
        case let number as Double: return .number(number)
        case let text as String: return .string(text)
        default: return .string(String(describing: value))
        }
    }

    // MARK: - Actions

    private static func perform(
        _ action: String,
        params: [String: AutomationJSONValue],
        appSession: AppSessionHost
    ) async throws -> AutomationJSONValue {
        let uiState = appSession.uiState
        switch action {
        case "route":
            let target = params["selection"]?.stringValue ?? "allSongs"
            guard let session = appSession.storeSession, let browse = session.browse else {
                throw DebugActionError("The active library is not ready.")
            }
            func named(_ make: (String) -> BrowseSelection) async throws -> BrowseSelection {
                guard let id = params["id"]?.stringValue, let scope = make(id).trackScope,
                      try await session.read({ try $0.counts(scope: scope).value.count }) > 0 else {
                    throw DebugActionError("No songs under this \(target) id.")
                }
                return make(id)
            }
            let selection: BrowseSelection
            switch target {
            case "home": selection = .home
            case "allSongs": selection = .allSongs
            case "folders": selection = .folders
            case "allPlaylists": selection = .allPlaylists
            case "allAlbums": selection = .allAlbums
            case "allArtists": selection = .allArtists
            case "playlist": selection = try await named(BrowseSelection.playlist)
            case "artist": selection = try await named(BrowseSelection.artist)
            case "album": selection = try await named(BrowseSelection.album)
            default:
                throw DebugActionError("Unknown route selection \(target).")
            }
            browse.clearHistory()
            browse.select(selection)
            uiState.showLibrary()
            return state(appSession: appSession)

        case "nowplaying.enter":
            uiState.showNowPlaying()
            return state(appSession: appSession)

        case "nowplaying.exit":
            uiState.showLibrary()
            return state(appSession: appSession)

        case "skin.set":
            let kind = params["kind"]?.stringValue ?? "window"
            guard let id = params["id"]?.stringValue else {
                throw DebugActionError("skin.set needs an id.")
            }
            if kind == "fullscreen" {
                guard SkinRegistry.fullscreenOptions.contains(where: { $0.id == id }) else {
                    throw DebugActionError("Unknown fullscreen skin id \(id).")
                }
                AppSettings.shared.fullscreen.setSkinID(id)
            } else {
                guard SkinRegistry.nowPlayingOptions.contains(where: { $0.id == id }) else {
                    throw DebugActionError("Unknown window skin id \(id).")
                }
                AppSettings.shared.selectedNowPlayingSkinID = id
            }
            return state(appSession: appSession)

        case "fullscreen.enter":
            let mode = params["mode"]?.stringValue ?? "embedded"
            if mode == "system" {
                FullscreenWindowManager.shared.showFullscreenWindow()
            } else {
                FullscreenWindowManager.shared.showFullscreenPlayerInWindow()
            }
            return state(appSession: appSession)

        case "fullscreen.exit":
            let mode = params["mode"]?.stringValue
            if mode == "system" || (mode == nil && FullscreenWindowManager.shared.presentationMode == .systemFullscreenSpace) {
                FullscreenWindowManager.shared.closeFullscreenWindow()
            } else {
                FullscreenWindowManager.shared.closeFullscreenPlayerInWindow()
            }
            return state(appSession: appSession)

        case "window.resize":
            guard let width = params["width"]?.numberValue,
                  let height = params["height"]?.numberValue,
                  width >= 640, height >= 480 else {
                throw DebugActionError("window.resize needs width >= 640 and height >= 480.")
            }
            guard let window = mainWindow() else {
                throw DebugActionError("The main window is not available.")
            }
            var frame = window.frame
            let contentFrame = window.contentRect(forFrameRect: frame)
            let newContent = NSSize(width: width, height: height)
            let newFrame = window.frameRect(forContentRect: NSRect(origin: contentFrame.origin, size: newContent))
            frame = newFrame
            if let screen = window.screen ?? NSScreen.main {
                frame.origin.x = screen.visibleFrame.midX - frame.width / 2
                frame.origin.y = screen.visibleFrame.midY - frame.height / 2
            }
            window.setFrame(frame, display: true, animate: false)
            return state(appSession: appSession)

        case "window.preset":
            let preset = params["preset"]?.stringValue ?? "regular"
            let size: NSSize
            switch preset {
            case "small": size = NSSize(width: 1000, height: 640)
            case "wide": size = NSSize(width: 1680, height: 820)
            default: size = NSSize(width: 1388, height: 741)
            }
            guard let window = mainWindow() else {
                throw DebugActionError("The main window is not available.")
            }
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            if let screen = window.screen ?? NSScreen.main {
                frame.origin.x = screen.visibleFrame.midX - frame.width / 2
                frame.origin.y = screen.visibleFrame.midY - frame.height / 2
            }
            window.setFrame(frame, display: true, animate: false)
            return state(appSession: appSession)

        case "window.move":
            guard let x = params["x"]?.numberValue,
                  let y = params["y"]?.numberValue else {
                throw DebugActionError("window.move needs x and y.")
            }
            guard let window = mainWindow() else {
                throw DebugActionError("The main window is not available.")
            }
            window.setFrameOrigin(NSPoint(x: x, y: y))
            return state(appSession: appSession)

        case "settings.material":
            guard let raw = params["value"]?.stringValue,
                  let material = AppSettings.FullscreenMiniPlayerGlassMaterial(rawValue: raw) else {
                throw DebugActionError("settings.material needs clear or normal.")
            }
            AppSettings.shared.fullscreenMiniPlayerGlassMaterial = material
            return state(appSession: appSession)

        case "settings.autohide":
            guard let seconds = params["seconds"]?.numberValue, seconds >= 0 else {
                throw DebugActionError("settings.autohide needs a non-negative seconds value.")
            }
            let skinID = params["skinID"]?.stringValue ?? AppSettings.shared.fullscreen.skinID
            AppSettings.shared.fullscreen.setPlaybackControlsAutoHideSeconds(seconds, for: skinID)
            return state(appSession: appSession)

        case "quickpanel.toggle":
            NotificationCenter.default.post(name: DebugUIHooks.fullscreenQuickPanelToggleNotification, object: nil)
            return state(appSession: appSession)

        case "search.set":
            guard let text = params["text"]?.stringValue else {
                throw DebugActionError("search.set needs text.")
            }
            NotificationCenter.default.post(
                name: DebugUIHooks.searchTextNotification,
                object: nil,
                userInfo: ["text": text]
            )
            return .object(["query": .string(text)])

        case "remote.connect", "remote.tracks", "remote.play", "remote.state":
            return try await DebugRemotePlayback.perform(action, params: params, appSession: appSession)

        case _ where action.hasPrefix("page.") || action.hasPrefix("server.") || action.hasPrefix("recording."):
            return try await DebugPages.perform(action, params: params, appSession: appSession)

        case "playback.playTrack":
            guard let raw = params["trackID"]?.stringValue,
                  let id = UUID(uuidString: raw),
                  let track = await appSession.trackActions.tracks([id]).first else {
                throw DebugActionError("Unknown track id.")
            }
            appSession.playbackCoordinator?.play(track: track)
            uiState.showNowPlaying()
            return state(appSession: appSession)

        case "playback.seek":
            guard let seconds = params["seconds"]?.numberValue else {
                throw DebugActionError("playback.seek needs seconds.")
            }
            appSession.playbackCoordinator?.seek(to: seconds)
            return state(appSession: appSession)

        case "playback.toggle":
            appSession.playbackCoordinator?.playPause()
            return state(appSession: appSession)

        case "playback.source":
            guard let raw = params["source"]?.stringValue,
                  let source = PlaybackSource(rawValue: raw) else {
                throw DebugActionError("playback.source needs source in local|appleMusic|systemNowPlaying.")
            }
            if source == .systemNowPlaying {
                AppSettings.shared.enableSystemNowPlayingMode = true
            }
            appSession.playbackCoordinator?.setActiveSource(source)
            return state(appSession: appSession)

        case "notice.action":
            guard let notice = uiState.sidebarNotice else {
                throw DebugActionError("No sidebar notice is currently visible.")
            }
            _ = uiState.triggerSidebarNoticeAction(notice)
            return state(appSession: appSession)

        case "notice.dismiss":
            uiState.dismissSidebarNotice(userInitiated: true)
            return state(appSession: appSession)

        case "guide.reset":
            if let guide = appSession.externalAudioCaptureGuide {
                // Test mode does not start the guide at launch; asking for it does.
                if !guide.isStarted {
                    guide.start(currentSource: appSession.playbackCoordinator?.activeSource ?? .local)
                }
                guide.resetForDebugging()
            }
            return state(appSession: appSession)

        case "capture.setEnabled":
            guard case .boolean(let enabled) = params["enabled"] else {
                throw DebugActionError("capture.setEnabled needs a boolean enabled parameter.")
            }
            let captureCoordinator = ExternalAudioCaptureCoordinator.shared
            AppSettings.shared.externalAudioCaptureEnabled = enabled
            if enabled {
                captureCoordinator.triggerAuthorizationOrRetry()
            } else {
                captureCoordinator.setCaptureEnabled(false)
            }
            appSession.externalAudioCaptureGuide?.handleCaptureSettingChanged(
                enabled: enabled,
                captureState: captureCoordinator.state,
                isAuthorizationProbing: captureCoordinator.isAuthorizationProbing
            )
            return state(appSession: appSession)

        case "lyrics.set":
            let visible = params["visible"]?.boolValue ?? true
            AppKitMainSplitWindowController.setLyricsVisible(visible, animated: params["animated"]?.boolValue ?? true)
            return state(appSession: appSession)

        case "lyrics.toggleCustom":
            AppKitMainSplitWindowController.toggleLyricsVisibility(animated: params["animated"]?.boolValue ?? true)
            return state(appSession: appSession)

        case "lyrics.toggleAppKit":
            AppKitMainSplitWindowController.toggleInspector(appSession: appSession)
            return state(appSession: appSession)

        case "wait":
            let seconds = min(max(params["seconds"]?.numberValue ?? 0.3, 0), 10)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return state(appSession: appSession)

        default:
            throw DebugActionError("Unknown debug action \(action).")
        }
    }

    private static func mainWindow() -> NSWindow? {
        if let window = NSApp.mainWindow, !window.title.contains("Fullscreen") {
            return window
        }
        return NSApp.windows.first {
            $0.isVisible && !$0.title.contains("Fullscreen") && $0.contentView != nil
        }
    }
}

struct DebugActionError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

extension AutomationJSONValue {
    var arrayValue: [AutomationJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: AutomationJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        switch self {
        case .boolean(let value): return value
        case .number(let value): return value != 0
        default: return nil
        }
    }
}

#endif
