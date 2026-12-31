//
//  HeaderHaloState.swift
//  kmgccc_player
//
//  Where the glow behind a page header sits while the page scrolls.
//

import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
public final class HeaderHaloState {
    private static let anchorEpsilon: CGFloat = 0.5
    private static let scrollEpsilon: CGFloat = 6.0
    public static let bloomSize: CGFloat = 220 * 4.0
    private static let bloomVerticalExtent: CGFloat = bloomSize * 1.42
    private static let maximumScale: CGFloat = baseScale + maxScaleGrowth
    private static let scrollVisibilityOverscan: CGFloat = 96

    private(set) var selectionIdentity: String?
    public private(set) var anchor: CGPoint?
    private(set) var scrollDelta: CGFloat = 0

    /// Scroll offset at the moment the anchor was first captured. The halo's
    /// vertical position is normalized against this so it stays aligned with
    /// the header artwork even if the anchor is captured while the list is
    /// already scrolled (e.g. after a reveal scroll or a scroll-position
    /// restore). Without this, `anchor.y` would reflect a scrolled position
    /// while the parallax baseline assumed scroll 0, pinning the halo too low.
    private var anchorCaptureOffset: CGFloat = 0
    /// Latest raw scroll offset reported by `updateScroll`.
    @ObservationIgnored private var latestScrollOffset: CGFloat = 0

    private static let parallaxFraction: CGFloat = 0.6
    private static let baseScale: CGFloat = 0.72
    private static let maxScaleGrowth: CGFloat = 0.5
    private static let scaleRange: CGFloat = 500

    public var contentSpaceOffset: CGFloat {
        // haloY = anchor.y + contentSpaceOffset, and we want:
        //   haloY = (anchor.y - anchorCaptureOffset) + latestScrollOffset * parallaxFraction
        // where (anchor.y - anchorCaptureOffset) is the artwork's Y at scroll 0.
        // Solving: contentSpaceOffset = latestScrollOffset * parallaxFraction - anchorCaptureOffset
        latestScrollOffset * Self.parallaxFraction - anchorCaptureOffset
    }

    public var scale: CGFloat {
        let upwardScroll = max(0, -scrollDelta)
        let t = min(upwardScroll / Self.scaleRange, 1.0)
        let eased = 1.0 - pow(1.0 - t, 2.5)
        return Self.baseScale + Self.maxScaleGrowth * eased
    }

    func beginSession(selectionIdentity: String) {
        self.selectionIdentity = selectionIdentity
        self.anchor = nil
        self.anchorCaptureOffset = 0
        self.latestScrollOffset = 0
        self.scrollDelta = 0
    }

    func clear() {
        selectionIdentity = nil
        anchor = nil
        anchorCaptureOffset = 0
        latestScrollOffset = 0
        scrollDelta = 0
    }

    @discardableResult
    public func updateAnchor(bounds: CGRect?) -> Bool {
        guard let bounds, bounds.width > 0, bounds.height > 0 else { return false }
        let nextAnchor = CGPoint(x: bounds.midX, y: bounds.midY)
        if let anchor {
            guard abs(anchor.x - nextAnchor.x) >= Self.anchorEpsilon else { return false }
            self.anchor = CGPoint(x: nextAnchor.x, y: anchor.y)
            return true
        }
        anchor = nextAnchor
        // Record the scroll offset at capture time as the parallax baseline.
        // The anchor's Y corresponds to this scroll position, so contentSpaceOffset
        // normalizes against it. This fixes the halo being pinned at the wrong Y
        // when the anchor is captured while the list is scrolled.
        anchorCaptureOffset = latestScrollOffset
        return true
    }

    @discardableResult
    public func updateScroll(offset: CGFloat, viewportHeight: CGFloat) -> Bool {
        latestScrollOffset = offset
        guard isHaloNearViewport(offset: offset, viewportHeight: viewportHeight) else {
            return false
        }
        // scrollDelta is the absolute scroll from the top (baseline = 0), used
        // by `scale`. Previously this was `offset - initialScrollOffset`, where
        // initialScrollOffset was captured on the first updateScroll call —
        // which fires when isHeaderEffectsEnabled becomes true (potentially
        // mid-reveal-scroll), producing a wrong baseline for both the parallax
        // and the scale.
        let nextDelta = offset
        if abs(nextDelta - scrollDelta) < Self.scrollEpsilon {
            return false
        }
        scrollDelta = nextDelta
        return true
    }

    private func isHaloNearViewport(offset: CGFloat, viewportHeight: CGFloat) -> Bool {
        guard let anchor,
              viewportHeight.isFinite,
              viewportHeight > 0
        else {
            return true
        }

        // The window-level halo is much taller than its artwork, so keep
        // tracking until the entire rendered extent is safely outside the
        // scroll viewport. Using the maximum scale and an overscan preserves
        // the visible edge while avoiding SwiftUI updates for an offscreen
        // background during long playlist scrolls.
        let centerY = anchor.y + offset * Self.parallaxFraction - anchorCaptureOffset
        let halfExtent = Self.bloomVerticalExtent * Self.maximumScale / 2
        let top = -Self.scrollVisibilityOverscan
        let bottom = viewportHeight + Self.scrollVisibilityOverscan
        return centerY + halfExtent >= top && centerY - halfExtent <= bottom
    }
}
