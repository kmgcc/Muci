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
        installWindowObservers(for: window)
        refreshFromCurrentMouseLocation()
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
