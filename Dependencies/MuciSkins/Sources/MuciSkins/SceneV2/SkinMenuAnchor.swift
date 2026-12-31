//
//  SkinMenuAnchor.swift
//  kmgccc_player
//
//  Opens a host menu from AppKit.
//

import AppKit
import SwiftUI

/// Opens a host menu from AppKit. The scene redraws on every playback tick; a SwiftUI `Menu`
/// or `contextMenu` is rebuilt with its view, and AppKit then replaces the submenu under the
/// pointer. This menu is made when it opens and nothing in the scene reaches it afterwards.
/// Only the clicks that open it stop here; the rest pass through to the content beneath.
public struct SkinMenuAnchor: NSViewRepresentable {
    let opensOnClick: Bool
    let makeMenu: () -> NSMenu

    public init(opensOnClick: Bool, makeMenu: @escaping () -> NSMenu) {
        self.opensOnClick = opensOnClick
        self.makeMenu = makeMenu
    }

    public func makeNSView(context: Context) -> AnchorView { AnchorView() }

    public func updateNSView(_ view: AnchorView, context: Context) {
        view.opensOnClick = opensOnClick
        view.makeMenu = makeMenu
    }

    public final class AnchorView: NSView {
        var opensOnClick = false
        var makeMenu: (() -> NSMenu)?
        public override var isFlipped: Bool { true }

        public override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseUp: return super.hitTest(point)
            case .leftMouseDown, .leftMouseUp:
                return opensOnClick || event.modifierFlags.contains(.control) ? super.hitTest(point) : nil
            default: return nil
            }
        }

        public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        public override func rightMouseDown(with event: NSEvent) { popUpContextMenu(event) }

        public override func mouseDown(with event: NSEvent) {
            guard opensOnClick, !event.modifierFlags.contains(.control) else { popUpContextMenu(event); return }
            makeMenu?().popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        }

        private func popUpContextMenu(_ event: NSEvent) {
            guard let menu = makeMenu?() else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}
