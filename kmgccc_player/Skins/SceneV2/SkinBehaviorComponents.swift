import AppKit
import MotionKit
import SwiftUI

extension EnvironmentValues {
    @Entry var skinPlaybackControlsAutoHideSeconds: Double?
    @Entry var skinPlaybackControlsHasAutoHide = false
}

struct SkinBehaviorComponent: View {
    let kind: String
    let configuration: SkinComponentConfiguration
    let content: AnyView
    @State private var coordinator = FullscreenBottomControlsCoordinator()
    @Environment(\.skinSceneActions) private var actions
    @Environment(\.skinSceneData) private var data
    @Environment(\.skinSceneIsActive) private var active
    @Environment(\.skinSceneLyricsVisible) private var lyricsVisible
    @Environment(\.motionTokens) private var tokens
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch kind {
        case "autoHide":
            content.environment(\.skinPlaybackControlsHasAutoHide, true)
                .opacity(coordinator.isVisible ? 1 : 0)
                .allowsHitTesting(coordinator.isVisible)
                .background {
                    SkinAutoHidePointerProbe(
                        isVisible: coordinator.isVisible,
                        onHoverChanged: { hovering in
                            guard coordinator.isHovered != hovering else { return }
                            coordinator.isHovered = hovering
                            if hovering {
                                reveal()
                            } else {
                                schedule()
                            }
                        },
                        onDragChanged: { dragging in
                            guard coordinator.isProgressDragging != dragging else { return }
                            coordinator.isProgressDragging = dragging
                            if dragging {
                                reveal()
                            } else {
                                schedule()
                            }
                        },
                        onPointerActivity: {
                            reveal()
                        }
                    )
                }
                .motionAnimation(tokens[.control], value: coordinator.isVisible)
                .transformPreference(SkinSceneControlsKey.self) { if !coordinator.isVisible { $0 = [] } }
                .onChange(of: autoHideDelay, initial: true) { _, _ in
                    coordinator.isVisible = true
                    schedule()
                }
                .onChange(of: active) { _, isActive in
                    if isActive {
                        coordinator.isVisible = true
                        schedule()
                    } else {
                        coordinator.cancelAllScheduledWork()
                        coordinator.isHovered = false
                        coordinator.isProgressDragging = false
                    }
                }
                .onDisappear {
                    coordinator.cancelAllScheduledWork()
                    coordinator.isHovered = false
                    coordinator.isProgressDragging = false
                }
        case "scrollVolume":
            content.background { SkinSceneScrollRegion { _, y, _ in
                guard data?.playback["playback.canSetVolume"]?.isTruthy == true else { return }
                let current = data?.playback["playback.volume"]?.number() ?? 0
                actions.setVolume((current + y * configuration.number("step", fallback: 0.0025)).clamped01)
            } }
        case "windowDrag": content.gesture(WindowDragGesture())
        case "pointerOcclusion": content.skinControlRegion()
        case "lyricsEndAutoHide":
            // Sleep until the last line ends instead of sampling every frame; seeks and
            // play state changes reschedule the wait.
            content.task(id: lyricsEndKey) { @MainActor in
                guard active, lyricsVisible, let data, data.lyricsRunning,
                      let last = data.lyricsTimeline.reliableEnd else { return }
                let deadline = last + configuration.number("delay", fallback: 3)
                @MainActor func remaining() -> Double {
                    deadline - data.clock.lyricsTime(at: Date.timeIntervalSinceReferenceDate)
                }
                // Reopening the panel after this ending must leave it open.
                guard deadline.isFinite, remaining() > 0 else { return }
                while active, lyricsVisible, data.lyricsRunning, !Task.isCancelled {
                    let seconds = remaining()
                    guard seconds.isFinite else { return }
                    if seconds <= 0 { actions.toggleLyrics(); return }
                    // Sparse external samples can correct the estimate while
                    // asleep. Check again rather than missing the deadline.
                    let delay = seconds / max(0.01, data.clock.rate)
                    do { try await Task.sleep(for: .seconds(min(300, max(0.02, delay)))) }
                    catch { return }
                }
            }
        default: content
        }
    }
    private var lyricsEndKey: String {
        guard let data else { return "" }
        return "\(active)|\(lyricsVisible)|\(data.lyricsRunning)|\(data.seekRevision)|\(configuration.number("delay", fallback: 3))|\(data.lyrics["lyrics.revision"]?.number() ?? 0)"
    }

    private func reveal() { coordinator.isVisible = true; data?.pointerMoved(); schedule() }

    private var autoHideDelay: Double { configuration.number("delay", fallback: 3) }

    private func schedule() {
        coordinator.scheduleAutoHide(after: autoHideDelay,
            shouldBlock: { coordinator.isHovered || coordinator.isProgressDragging },
            setVisible: { coordinator.isVisible = $0 }, setLeftActionsExpanded: { _, _ in }, setVolumeExpanded: { _, _ in }, scheduleAgain: schedule)
    }
}

/// AppKit pointer and drag probe for `behavior.autoHide` so nested `NSSlider` tracking
/// loops and SwiftUI hover-exit drops cannot leave hover/drag latches stuck.
private struct SkinAutoHidePointerProbe: NSViewRepresentable {
    let isVisible: Bool
    let onHoverChanged: (Bool) -> Void
    let onDragChanged: (Bool) -> Void
    let onPointerActivity: () -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.controlsVisible = isVisible
        view.onHoverChanged = onHoverChanged
        view.onDragChanged = onDragChanged
        view.onPointerActivity = onPointerActivity
        view.reconcilePointerState()
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: ()) {
        view.stop()
    }

    final class ProbeView: NSView {
        var controlsVisible = true
        var onHoverChanged: ((Bool) -> Void)?
        var onDragChanged: ((Bool) -> Void)?
        var onPointerActivity: (() -> Void)?

        private var tracking: NSTrackingArea?
        private var eventMonitor: Any?
        private var observers: [NSObjectProtocol] = []
        private var isHovering = false
        private var isDragging = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reconcilePointerState() }
                },
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reconcilePointerState() }
                },
                center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reconcilePointerState() }
                },
            ]
            eventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [
                    .leftMouseDown, .leftMouseUp,
                    .rightMouseDown, .rightMouseUp,
                    .otherMouseDown, .otherMouseUp,
                    .leftMouseDragged, .mouseMoved,
                ]
            ) { [weak self] event in
                self?.handle(event)
                return event
            }
            updateTrackingAreas()
            reconcilePointerState()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                owner: self
            )
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            setHover(true)
            onPointerActivity?()
        }

        override func mouseMoved(with event: NSEvent) {
            setHover(true)
            onPointerActivity?()
            if NSEvent.pressedMouseButtons == 0 {
                setDragging(false)
            }
        }

        override func mouseExited(with event: NSEvent) {
            setHover(false)
        }

        func reconcilePointerState() {
            guard let window, window.isKeyWindow, NSApp.isActive else {
                setHover(false)
                if NSEvent.pressedMouseButtons == 0 {
                    setDragging(false)
                }
                return
            }
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if !bounds.contains(point) {
                setHover(false)
            }
            if NSEvent.pressedMouseButtons == 0 {
                setDragging(false)
            }
        }

        private func handle(_ event: NSEvent) {
            guard let window, event.window === window, window.isKeyWindow, NSApp.isActive else {
                setHover(false)
                if Self.remainingPressedButtons(after: event) == 0 {
                    setDragging(false)
                }
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            let inside = bounds.contains(point)
            switch event.type {
            case .leftMouseDown:
                if controlsVisible, inside {
                    setHover(true)
                    setDragging(true)
                    // AppKit sliders run modal tracking in `.eventTracking`, bypassing `.leftMouseUp`
                    // monitors; re-check once tracking returns to `.default`.
                    RunLoop.main.perform(inModes: [.default]) { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.reconcilePointerState()
                        }
                    }
                }
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                if Self.remainingPressedButtons(after: event) == 0 {
                    setDragging(false)
                }
                if !inside {
                    setHover(false)
                }
            case .mouseMoved:
                if !inside {
                    setHover(false)
                }
                if NSEvent.pressedMouseButtons == 0 {
                    setDragging(false)
                }
            default:
                break
            }
        }

        private func setHover(_ next: Bool) {
            guard isHovering != next else { return }
            isHovering = next
            onHoverChanged?(next)
        }

        private func setDragging(_ next: Bool) {
            guard isDragging != next else { return }
            isDragging = next
            onDragChanged?(next)
        }

        private static func remainingPressedButtons(after event: NSEvent) -> Int {
            let current = NSEvent.pressedMouseButtons
            switch event.type {
            case .leftMouseUp: return current & ~1
            case .rightMouseUp: return current & ~2
            case .otherMouseUp: return current & ~(1 << event.buttonNumber)
            default: return current
            }
        }

        func stop() {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
                self.eventMonitor = nil
            }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            if let tracking {
                removeTrackingArea(tracking)
                self.tracking = nil
            }
        }
    }
}

/// The mini player's menu, by section: `info` (music info), `track` (like, playlists, details,
/// edit, library navigation, delete), `external`, `order`, `view` (queue, lyrics, fullscreen,
/// quick panel) and `output`. `include` picks sections; `trigger: click` opens it as a button menu.
struct SkinTrackMenuComponent: View {
    static let trackSections = ["info", "track", "external"]
    static let allSections = ["info", "track", "external", "order", "view", "output"]

    let content: AnyView
    var configuration = SkinComponentConfiguration()
    var defaultSections = SkinTrackMenuComponent.trackSections
    @Environment(\.skinSceneActions) private var actions
    @Environment(\.skinSceneSurface) private var surface
    @Environment(\.skinSceneLyricsVisible) private var lyricsVisible
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(\.libraryTrackActions) private var trackActions
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        let items = SkinPlayerMenuItems(
            sections: Set(configuration.values["include"]?.arrayValue?.compactMap(\.stringValue) ?? defaultSections),
            showsLike: configuration.boolean("showsLike", fallback: true),
            showsDislike: configuration.boolean("showsDislike", fallback: true),
            showsQuickPanel: configuration.boolean("showsQuickPanel", fallback: true),
            showsQueue: configuration.boolean("showsQueue", fallback: true),
            showsLyricsToggle: configuration.boolean("showsLyricsToggle", fallback: true),
            showsFullscreen: configuration.boolean("showsFullscreen", fallback: true),
            surface: surface, lyricsVisible: lyricsVisible, actions: actions
        )
        .labelStyle(.titleAndIcon)
        .environment(playback).environment(settings).environment(uiState).environment(\.libraryTrackActions, trackActions).environment(player)
        content.overlay {
            SkinMenuAnchor(opensOnClick: configuration.text("trigger", fallback: "secondaryClick") == "click") {
                NSHostingMenu(rootView: items)
            }
        }
    }
}

/// Opens a host menu from AppKit. The scene redraws on every playback tick; a SwiftUI `Menu`
/// or `contextMenu` is rebuilt with its view, and AppKit then replaces the submenu under the
/// pointer. This menu is made when it opens and nothing in the scene reaches it afterwards.
/// Only the clicks that open it stop here; the rest pass through to the content beneath.
struct SkinMenuAnchor: NSViewRepresentable {
    let opensOnClick: Bool
    let makeMenu: () -> NSMenu

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.opensOnClick = opensOnClick
        view.makeMenu = makeMenu
    }

    final class AnchorView: NSView {
        var opensOnClick = false
        var makeMenu: (() -> NSMenu)?
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp: return super.hitTest(point)
            case .leftMouseDown, .leftMouseUp:
                return opensOnClick || event.modifierFlags.contains(.control) ? super.hitTest(point) : nil
            default: return nil
            }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func rightMouseDown(with event: NSEvent) { popUpContextMenu(event) }

        override func mouseDown(with event: NSEvent) {
            guard opensOnClick, !event.modifierFlags.contains(.control) else { popUpContextMenu(event); return }
            makeMenu?().popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        }

        private func popUpContextMenu(_ event: NSEvent) {
            guard let menu = makeMenu?() else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}

private struct SkinPlayerMenuItems: View {
    let sections: Set<String>
    let showsLike: Bool
    let showsDislike: Bool
    var showsQuickPanel: Bool = true
    var showsQueue: Bool = true
    var showsLyricsToggle: Bool = true
    var showsFullscreen: Bool = true
    let surface: SkinSurface
    let lyricsVisible: Bool
    let actions: SkinSceneActions
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(UIStateViewModel.self) private var uiState

    var body: some View {
        let presentation = playback.stablePresentation
        SkinMotionArtworkMenuItem(action: actions.viewMotionArtwork)
        if sections.contains("info"), presentation.musicEnrichment != nil {
            Button(action: actions.openMusicInfo) { Label("音乐资料", systemImage: "text.book.closed") }
        }
        if sections.contains("track") {
            SkinSceneTrackMenuItems(showsLike: showsLike, showsDislike: showsDislike)
                .environment(\.skinSceneActions, actions)
                .environment(\.skinSceneSurface, surface)
        }
        if sections.contains("external"), presentation.source.isExternal, presentation.externalStableKey != nil {
            Button(action: actions.openExternalInfo) { Label("编辑外部播放覆盖信息", systemImage: "slider.horizontal.3") }
        }
        if sections.contains("order"), presentation.isPlaybackModeControlEnabled {
            Divider()
            orderPicker(presentation)
        }
        if (sections.contains("quickPanel") || sections.contains("appearance")) && !sections.contains("view") {
            if showsQuickPanel {
                Divider()
                Button(action: actions.openQuickPanel) { Label("快速外观", systemImage: "slider.horizontal.3") }
            }
        }
        if sections.contains("view") {
            Divider()
            if presentation.source == .local, showsQueue {
                Button(action: actions.toggleQueue) {
                    Label(uiState.isWindowPlaybackQueueVisible ? "隐藏播放队列" : "显示播放队列", systemImage: "list.bullet")
                }
            }
            if showsLyricsToggle {
                Button(action: actions.toggleLyrics) {
                    Label(lyricsVisible ? "隐藏歌词" : "显示歌词", systemImage: "quote.bubble")
                }
            }
            if showsQuickPanel {
                if surface == .fullscreen {
                    Button(action: actions.openQuickPanel) { Label("快速外观", systemImage: "slider.horizontal.3") }
                }
            }
            if showsFullscreen {
                if surface == .fullscreen {
                    Button(action: actions.exit) { Label("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") }
                } else {
                    Button(action: actions.enterFullscreen) { Label("全屏播放", systemImage: "arrow.up.left.and.arrow.down.right") }
                }
            }
        }
        if sections.contains("output"), let route = AudioDSPDeviceController.current, !route.devices.isEmpty {
            Divider()
            Picker(selection: Binding(get: { settings.audioOutputDeviceUID ?? "" }, set: { actions.selectOutput($0.isEmpty ? nil : $0) })) {
                Text("跟随系统").tag("")
                ForEach(route.devices) { device in Label(device.name, systemImage: device.symbolName).tag(device.uid) }
            } label: { Label("输出设备", systemImage: route.currentDevice?.symbolName ?? "hifispeaker") }
        }
    }

    @ViewBuilder private func orderPicker(_ presentation: NowPlayingPresentation) -> some View {
        if presentation.source == .local {
            Picker(selection: Binding(get: { presentation.localPlaybackOrderMode ?? settings.playbackOrderMode }, set: { actions.setPlaybackOrder($0) })) {
                ForEach(SkinPlaybackOrderLabels.localModes, id: \.self) { mode in
                    Label(SkinPlaybackOrderLabels.title(mode), systemImage: SkinPlaybackOrderLabels.symbol(mode)).tag(mode)
                }
            } label: { Label("播放顺序", systemImage: SkinPlaybackOrderLabels.symbol(presentation.localPlaybackOrderMode ?? settings.playbackOrderMode)) }
        } else {
            Picker(selection: Binding(get: { presentation.appleMusicPlaybackMode ?? .sequence }, set: { actions.setExternalPlaybackOrder($0) })) {
                ForEach(AppleMusicPlaybackMode.allCases) { mode in Text(SkinPlaybackOrderLabels.title(mode)).tag(mode) }
            } label: { Label("播放顺序", systemImage: "list.bullet") }
        }
    }
}

extension EnvironmentValues {
    @Entry var skinSceneData: SkinSceneData?
}
