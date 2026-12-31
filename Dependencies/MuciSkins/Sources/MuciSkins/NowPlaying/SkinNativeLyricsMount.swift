import AppKit
import MelismaKit
import MuciLyrics
import MuciModels
import SwiftUI

/// A layout-owned container borrows the single manager-owned view. Removing an outgoing
/// container never detaches a view already moved to the next adaptive branch.
public struct SkinNativeLyricsMount: NSViewRepresentable {
    let role: LyricsSurfaceRole
    @Environment(\.skinSceneHitRegions) private var hitRegions

    public init(role: LyricsSurfaceRole) {
        self.role = role
    }

    public func makeNSView(context: Context) -> Container { Container() }

    public func updateNSView(_ container: Container, context: Context) {
        container.hitRegions = hitRegions
        let lyrics = NativeLyricsSurfaceManager.shared.surface(for: role).view
        if lyrics.superview !== container {
            lyrics.removeFromSuperview()
            container.addSubview(lyrics)
        }
        // The scene's frame is the visible area; another host may have cropped the view.
        lyrics.visibleCanvasRect = nil
        lyrics.frame = container.bounds
        lyrics.autoresizingMask = [.width, .height]
    }

    public static func dismantleNSView(_ container: Container, coordinator: ()) {
        for child in container.subviews {
            child.removeFromSuperview()
            NativeLyricsSurfaceManager.shared.viewWasDetached(child)
        }
    }

    public final class Container: NSView {
        var hitRegions: SkinSceneHitRegions?
        public override func hitTest(_ point: NSPoint) -> NSView? {
            let windowPoint = superview?.convert(point, to: nil) ?? point
            guard hitRegions?.contains(windowPoint) != true else { return nil }
            return super.hitTest(point)
        }
        public override func layout() {
            super.layout()
            for child in subviews { child.frame = bounds }
        }
    }
}
