import AppKit
import Foundation

struct FullscreenMiniPlayerOcclusionRegion: Equatable {
    static let inactive = FullscreenMiniPlayerOcclusionRegion(
        rect: .zero,
        cornerRadius: 0,
        isEnabled: false
    )

    let rect: CGRect
    let cornerRadius: CGFloat
    let isEnabled: Bool

    func contains(_ point: CGPoint) -> Bool {
        guard isEnabled, rect.contains(point) else { return false }

        let radius = min(cornerRadius, rect.width * 0.5, rect.height * 0.5)
        guard radius > 0 else { return true }

        return CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ).contains(point)
    }
}

struct FullscreenPointerActivitySnapshot: Equatable {
    let isPointerInsideWindow: Bool
    let locationInWindow: CGPoint?
    let hasPressedMouseButtons: Bool
}

@MainActor
final class FullscreenPointerOcclusionMonitor {
    private weak var window: NSWindow?
    private var region: FullscreenMiniPlayerOcclusionRegion = .inactive
    private var eventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var onOcclusionChanged: ((Bool) -> Void)?
    private var onPointerActivity: ((FullscreenPointerActivitySnapshot) -> Void)?
    private var isOccluded = false

    func setWindow(_ window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        window.acceptsMouseMovedEvents = true
        installTrackingOverlayIfNeeded(for: window)
        installWindowObservers(for: window)
        refreshFromCurrentMouseLocation()
    }

    private func installTrackingOverlayIfNeeded(for window: NSWindow) {
        guard let contentView = window.contentView else { return }
        let overlay: FullscreenPointerTrackingOverlay
        if let existing = contentView.subviews.compactMap({ $0 as? FullscreenPointerTrackingOverlay }).first {
            overlay = existing
        } else {
            overlay = FullscreenPointerTrackingOverlay(frame: contentView.bounds)
            overlay.autoresizingMask = [.width, .height]
            contentView.addSubview(overlay)
        }
        overlay.onPointerMove = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromCurrentMouseLocation()
            }
        }
        overlay.onPointerInsideChanged = { [weak self] inside in
            Task { @MainActor [weak self] in
                guard let self, !inside else { return }
                self.updateOcclusion(false)
                self.onPointerActivity?(
                    FullscreenPointerActivitySnapshot(
                        isPointerInsideWindow: false,
                        locationInWindow: nil,
                        hasPressedMouseButtons: NSEvent.pressedMouseButtons != 0
                    )
                )
            }
        }
    }

    func start(
        onOcclusionChanged: @escaping (Bool) -> Void,
        onPointerActivity: ((FullscreenPointerActivitySnapshot) -> Void)? = nil
    ) {
        self.onOcclusionChanged = onOcclusionChanged
        self.onPointerActivity = onPointerActivity
        if window == nil, let keyWindow = NSApp.keyWindow {
            setWindow(keyWindow)
        } else if let window {
            installWindowObservers(for: window)
        }
        guard eventMonitor == nil else {
            refreshFromCurrentMouseLocation()
            return
        }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .mouseEntered,
                .mouseExited,
                .mouseMoved,
                .leftMouseDown,
                .leftMouseUp,
                .rightMouseDown,
                .rightMouseUp,
                .otherMouseDown,
                .otherMouseUp,
                .leftMouseDragged,
                .rightMouseDragged,
                .otherMouseDragged
            ]
        ) { [weak self] event in
            self?.handle(event)
            return event
        }

        refreshFromCurrentMouseLocation()
    }

    func stop() {
        removeNotificationObservers()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        updateOcclusion(false)
        onOcclusionChanged = nil
        onPointerActivity = nil
        window = nil
        region = .inactive
    }

    func updateRegion(_ region: FullscreenMiniPlayerOcclusionRegion) {
        self.region = region
        refreshFromCurrentMouseLocation()
    }

    private func installWindowObservers(for window: NSWindow) {
        removeNotificationObservers()
        let center = NotificationCenter.default
        notificationObservers = [
            // Entering system full screen again can reuse the SwiftUI view while
            // the presentation moves to a newly created window. Follow the key
            // window there, or the overlay stays on the previous window and the
            // pointer never reaches the monitor.
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let keyWindow = note.object as? NSWindow,
                      let contentView = keyWindow.contentView,
                      contentView is FullscreenPlayerHostingView
                          || contentView.subviews.contains(where: { $0 is FullscreenPlayerHostingView })
                else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.window !== keyWindow else { return }
                    self.setWindow(keyWindow)
                    self.refreshFromCurrentMouseLocation()
                }
            },
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromCurrentMouseLocation()
                }
            },
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshFromCurrentMouseLocation()
                }
            },
        ]
    }

    private func removeNotificationObservers() {
        let center = NotificationCenter.default
        for observer in notificationObservers {
            center.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }

    private func handle(_ event: NSEvent) {
        if window == nil, let eventWindow = event.window {
            setWindow(eventWindow)
        }
        let pressedButtons = Self.remainingPressedMouseButtons(after: event)
        guard let window, event.window === window, window.isKeyWindow, NSApp.isActive else {
            updateOcclusion(false)
            onPointerActivity?(
                FullscreenPointerActivitySnapshot(
                    isPointerInsideWindow: false,
                    locationInWindow: nil,
                    hasPressedMouseButtons: pressedButtons != 0
                )
            )
            return
        }
        let point = event.locationInWindow
        let contentBounds = window.contentView?.bounds ?? CGRect(origin: .zero, size: window.frame.size)
        let isInside = event.type != .mouseExited && contentBounds.contains(point)
        updateOcclusion(isInside && region.contains(point))
        onPointerActivity?(
            FullscreenPointerActivitySnapshot(
                isPointerInsideWindow: isInside,
                locationInWindow: isInside ? point : nil,
                hasPressedMouseButtons: pressedButtons != 0
            )
        )
    }

    private func refreshFromCurrentMouseLocation() {
        guard let window, window.isKeyWindow, NSApp.isActive else {
            updateOcclusion(false)
            onPointerActivity?(
                FullscreenPointerActivitySnapshot(
                    isPointerInsideWindow: false,
                    locationInWindow: nil,
                    hasPressedMouseButtons: NSEvent.pressedMouseButtons != 0
                )
            )
            return
        }
        let point = window.mouseLocationOutsideOfEventStream
        let contentBounds = window.contentView?.bounds ?? CGRect(origin: .zero, size: window.frame.size)
        let isInside = contentBounds.contains(point)
        updateOcclusion(isInside && region.contains(point))
        onPointerActivity?(
            FullscreenPointerActivitySnapshot(
                isPointerInsideWindow: isInside,
                locationInWindow: isInside ? point : nil,
                hasPressedMouseButtons: NSEvent.pressedMouseButtons != 0
            )
        )
    }

    private static func remainingPressedMouseButtons(after event: NSEvent) -> Int {
        let current = NSEvent.pressedMouseButtons
        switch event.type {
        case .leftMouseUp:
            return current & ~1
        case .rightMouseUp:
            return current & ~2
        case .otherMouseUp:
            return current & ~(1 << event.buttonNumber)
        default:
            return current
        }
    }

    private func updateOcclusion(_ nextValue: Bool) {
        guard nextValue != isOccluded else { return }
        isOccluded = nextValue
        onOcclusionChanged?(nextValue)
    }
}


/// Transparent overlay that reports pointer movement from the window that
/// actually hosts the fullscreen presentation. The system-fullscreen window is
/// not the one the SwiftUI hover regions were built against, so hovering the
/// bottom edge never reached them; this overlay feeds the same pointer state
/// straight into the monitor. It returns `nil` from hit testing, so clicks and
/// drags reach the content below it unchanged.
final class FullscreenPointerTrackingOverlay: NSView {
    var onPointerMove: ((NSPoint) -> Void)?
    var onPointerInsideChanged: ((Bool) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMove?(convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerInsideChanged?(true)
        onPointerMove?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onPointerInsideChanged?(false)
    }
}
