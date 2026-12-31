import AppKit
import SwiftUI

/// Reads the actual hosting window instead of guessing from the frontmost display.
public struct SkinSceneHostProbe: NSViewRepresentable {
    public let data: SkinSceneData

    public init(data: SkinSceneData) {
        self.data = data
    }
    public func makeNSView(context: Context) -> Probe { Probe() }
    public func updateNSView(_ view: Probe, context: Context) { view.data = data; view.publish() }
    public static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }
    public final class Probe: NSView {
        weak var data: SkinSceneData?
        private var tracking: NSTrackingArea?
        public override func hitTest(_ point: NSPoint) -> NSView? { nil }
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeScreenNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed), name: name, object: window)
            }
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, SkinHoverLatch.presenceChanged] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed), name: name, object: nil)
            }
            updateTrackingAreas(); publish()
        }
        public override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
            addTrackingArea(area); tracking = area
        }
        public override func mouseEntered(with event: NSEvent) { data?.updateHostFacts(["host.pointerInside": .boolean(true)]); moved(event) }
        public override func mouseExited(with event: NSEvent) { data?.updateHostFacts(["host.pointerInside": .boolean(false)]) }
        public override func mouseMoved(with event: NSEvent) { moved(event) }
        private func moved(_ event: NSEvent?) {
            data?.pointerMoved(restartsPlaybackControlsIdle: true)
            guard let event, bounds.height > 0 else { return }
            // A pointer already inside when the probe appears reports itself only by moving.
            let point = convert(event.locationInWindow, from: nil)
            let y = isFlipped ? point.y : bounds.height - point.y
            let step = bounds.height / 24
            data?.updateHostFacts([
                "host.pointerInside": .boolean(bounds.contains(point)),
                "host.pointerY": .number(Double((y / step).rounded(.down) * step)),
            ])
        }
        @objc private func changed() { publish() }
        func publish() {
            guard let window, let data else { return }
            var hostFacts: [String: SkinValue] = [
                "host.isKeyWindow": .boolean(window.isKeyWindow),
                "host.popoutOpen": .boolean(SkinHoverLatch.isExclusiveOpen),
            ]
            if !window.isKeyWindow || !NSApp.isActive {
                hostFacts["host.pointerInside"] = .boolean(false)
            } else if bounds.height > 0 {
                let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if !bounds.contains(point) {
                    hostFacts["host.pointerInside"] = .boolean(false)
                } else if data.host["host.pointerInside"]?.isTruthy == true {
                    let y = isFlipped ? point.y : bounds.height - point.y
                    let step = bounds.height / 24
                    hostFacts["host.pointerY"] = .number(Double((y / step).rounded(.down) * step))
                }
            }
            data.updateHostFacts(hostFacts)
            let inset = safeAreaInsets
            data.updateViewportFacts([
                "viewport.maximumRefreshRate": .number(Double(window.screen?.maximumFramesPerSecond ?? 60)),
                "viewport.safeArea": .record(["top": .number(inset.top), "leading": .number(inset.left), "bottom": .number(inset.bottom), "trailing": .number(inset.right)])
            ])
        }
        func stop() {
            NotificationCenter.default.removeObserver(self)
            if let tracking { removeTrackingArea(tracking) }; tracking = nil
        }
    }
}
