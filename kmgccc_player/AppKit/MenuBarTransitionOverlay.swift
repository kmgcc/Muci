//
//  MenuBarTransitionOverlay.swift
//  myPlayer2
//
//  Transparent strip above the menu bar that draws the capsule while its width changes.
//
//  A status item is clipped to its slot, and the system crops a shrinking slot from the
//  right before sliding it back. Drawing in a window of our own keeps the right edge
//  fixed. At rest the content returns to the status item, so displays, Spaces, dragging
//  and menu bar utilities keep seeing an ordinary item.
//

import AppKit

@MainActor
final class MenuBarTransitionOverlay {

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class OverlayPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// Coordinate space for hosted content: flipped, spanning the screen's width, with
    /// the same vertical extent as the status item view.
    let stage: NSView = FlippedView()
    private let panel: NSPanel

    init() {
        panel = OverlayPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.setAccessibilityElement(false)

        let content = FlippedView()
        content.wantsLayer = true
        stage.wantsLayer = true
        content.addSubview(stage)
        panel.contentView = content
    }

    func owns(_ window: NSWindow) -> Bool { window === panel }

    /// Lines the strip up with the menu bar that currently holds `item`. Runs while the
    /// strip is empty, so moving the window is never visible.
    func align(with item: NSView) {
        guard let window = item.window, let screen = window.screen else { return }
        let frame = NSRect(
            x: screen.frame.minX,
            y: window.frame.minY,
            width: screen.frame.width,
            height: window.frame.height
        )
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
        }
        let itemRect = window.convertToScreen(item.convert(item.bounds, to: nil))
        stage.frame = NSRect(
            x: 0,
            y: frame.maxY - itemRect.maxY,
            width: frame.width,
            height: itemRect.height
        )
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    /// Right edge of `item` in stage coordinates.
    func rightEdge(of item: NSView) -> CGFloat? {
        guard let window = item.window else { return nil }
        return window.convertToScreen(item.convert(item.bounds, to: nil)).maxX - panel.frame.minX
    }

    /// The strip may only take over where the menu bar is really on screen: never above a
    /// full-screen app or an auto-hidden menu bar.
    func canCover(_ item: NSView) -> Bool {
        guard let window = item.window, let screen = window.screen else { return false }
        return panel.isVisible
            && panel.isOnActiveSpace
            && window.occlusionState.contains(.visible)
            && abs(window.frame.maxY - screen.frame.maxY) < 1
            && isMenuBarShown(on: screen)
            && abs(panel.frame.maxY - screen.frame.maxY) < 1
            && panel.frame.minX == screen.frame.minX
            && NSApp.currentSystemPresentationOptions.isDisjoint(
                with: [.hideMenuBar, .autoHideMenuBar, .fullScreen]
            )
    }

    private func isMenuBarShown(on screen: NSScreen) -> Bool {
        if screen.visibleFrame.maxY < screen.frame.maxY - 1 { return true }
        // Sidecar and some other displays report a full-height visible frame even while
        // their menu bar shows, so look for the menu bar window itself.
        guard let primary = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[CFString: Any]] else { return false }
        let top = primary.frame.maxY - screen.frame.maxY
        return windows.contains { info in
            guard info[kCGWindowLayer] as? Int == Int(CGWindowLevelForKey(.mainMenuWindow)),
                  let bounds = info[kCGWindowBounds] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
            return abs(rect.minX - screen.frame.minX) < 1
                && abs(rect.minY - top) < 1
                && abs(rect.width - screen.frame.width) < 1
        }
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}
