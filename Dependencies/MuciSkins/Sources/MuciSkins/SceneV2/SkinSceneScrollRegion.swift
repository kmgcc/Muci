import AppKit
import SwiftUI

/// Observes only scrolls inside this scene node; ordinary control clicks pass through.
public struct SkinSceneScrollRegion: NSViewRepresentable {
    /// Deltas as AppKit reports them; `precise` is true for a trackpad's point deltas, false for a wheel's lines.
    let onScroll: (Double, Double, Bool) -> Void

    public init(onScroll: @escaping (Double, Double, Bool) -> Void) {
        self.onScroll = onScroll
    }
    public func makeNSView(context: Context) -> RegionView { RegionView() }
    public func updateNSView(_ view: RegionView, context: Context) { view.onScroll = onScroll }
    public static func dismantleNSView(_ view: RegionView, coordinator: ()) { view.stop() }
    public final class RegionView: NSView {
        var onScroll: ((Double, Double, Bool) -> Void)?
        private var monitor: Any?

        public init() {}
        /// Mounted regions, so the host's scroll volume can yield to them whichever monitor runs first.
        private static let mounted = NSHashTable<RegionView>.weakObjects()
        public static func claims(_ event: NSEvent) -> Bool { mounted.allObjects.contains { $0.takes(event) } }
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard window != nil else { return }
            Self.mounted.add(self)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.takes(event) else { return event }
                self.onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, event.hasPreciseScrollingDeltas)
                return nil
            }
        }
        private func takes(_ event: NSEvent) -> Bool {
            window === event.window && !isHiddenOrHasHiddenAncestor
                && bounds.contains(convert(event.locationInWindow, from: nil))
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; Self.mounted.remove(self) }
    }
}

/// Observes trackpad pinches inside this scene node; `magnification` is the change since the
/// last event (positive spreads the fingers). Clicks pass through.
struct SkinSceneMagnifyRegion: NSViewRepresentable {
    let onMagnify: (Double) -> Void
    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) { view.onMagnify = onMagnify }
    static func dismantleNSView(_ view: RegionView, coordinator: ()) { view.stop() }
    public final class RegionView: NSView {
        var onMagnify: ((Double) -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                guard let self, self.window === event.window, !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                self.onMagnify?(event.magnification)
                return nil
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}

/// Marks a panel that scrolls on its own (the play queue), so the host's scroll volume leaves
/// wheel events over it alone. It takes no events itself.
public struct SkinScrollYieldRegion: NSViewRepresentable {
    var active = true

    public init(active: Bool = true) {
        self.active = active
    }
    public func makeNSView(context: Context) -> YieldView {
        let view = YieldView()
        view.isActive = active
        return view
    }
    public func updateNSView(_ view: YieldView, context: Context) { view.isActive = active }
    public static func dismantleNSView(_ view: YieldView, coordinator: ()) { view.stop() }
    public final class YieldView: NSView {
        var isActive = true

        public init() {}
        private static let mounted = NSHashTable<YieldView>.weakObjects()
        public static func claims(_ event: NSEvent) -> Bool {
            mounted.allObjects.contains { view in
                view.isActive && view.window === event.window && !view.isHiddenOrHasHiddenAncestor
                    && view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
        }
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { Self.mounted.add(self) } else { Self.mounted.remove(self) }
        }
        func stop() { Self.mounted.remove(self) }
    }
}

struct SkinSceneCursorRegion: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) { view.name = name; view.window?.invalidateCursorRects(for: view) }
    final class CursorView: NSView {
        var name = "arrow"
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func resetCursorRects() {
            let cursor: NSCursor
            switch name {
            case "pointingHand": cursor = .pointingHand
            case "openHand": cursor = .openHand
            case "closedHand": cursor = .closedHand
            case "crosshair": cursor = .crosshair
            case "resizeLeftRight": cursor = .resizeLeftRight
            case "resizeUpDown": cursor = .resizeUpDown
            case "ibeam": cursor = .iBeam
            default: cursor = .arrow
            }
            addCursorRect(bounds, cursor: cursor)
        }
    }
}
