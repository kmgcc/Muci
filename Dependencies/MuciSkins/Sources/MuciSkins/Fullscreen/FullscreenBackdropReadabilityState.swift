//
//  FullscreenBackdropReadabilityState.swift
//  myPlayer2
//
//  Holds the rendered-backdrop readability maps for the Cover Gradient Blur
//  fullscreen skin: leading (lyrics visible), centered-symmetric (no lyrics),
//  and the oversized transition background. `FullscreenPlayerView` owns one
//  instance and injects it into the fullscreen background subtree; the Cover
//  Blur background bridge writes snapshots here as each background finishes
//  rendering.
//
//  Not a singleton: system fullscreen and embedded fullscreen can run on
//  different canvases, and a shared singleton would let a stale window's
//  snapshot leak into another host.
//

import MuciInterface
import SwiftUI

/// Which Cover Blur background a snapshot describes.
enum CoverGradientBlurReadabilityPlacement: String, Sendable, Equatable {
    case leading
    case centeredSymmetric
    case transition
}

/// One rendered Cover Blur background plus its readability map. For the
/// transition background, `transitionFrames` carries the three representative
/// display frames (start / middle / end of the lyrics-show transition) in
/// fullscreen background coordinates (top-left origin); it is empty for the
/// two static placements.
public struct CoverGradientBlurReadabilitySnapshot: Sendable {
    let artworkChecksum: UInt64
    /// Render cache key / config signature used by the consumer's input
    /// signature. The publishing view rejects a completion whose key is no
    /// longer current before constructing this snapshot.
    public let renderKey: String
    let canvasPixelSize: CGSize
    let placement: CoverGradientBlurReadabilityPlacement
    let readabilityMap: RenderedBackdropReadabilityMap
    let transitionFrames: [CGRect]

    init(
        artworkChecksum: UInt64,
        renderKey: String,
        canvasPixelSize: CGSize,
        placement: CoverGradientBlurReadabilityPlacement,
        readabilityMap: RenderedBackdropReadabilityMap,
        transitionFrames: [CGRect] = []
    ) {
        self.artworkChecksum = artworkChecksum
        self.renderKey = renderKey
        self.canvasPixelSize = canvasPixelSize
        self.placement = placement
        self.readabilityMap = readabilityMap
        self.transitionFrames = transitionFrames
    }

    public var poster: BackdropLayer.Poster {
        .init(artworkChecksum: artworkChecksum, renderKey: renderKey, canvasPixelSize: canvasPixelSize,
              alignment: placement == .leading ? .leading : .center, map: readabilityMap)
    }

    func withTransitionFrames(_ frames: [CGRect]) -> Self {
        Self(
            artworkChecksum: artworkChecksum,
            renderKey: renderKey,
            canvasPixelSize: canvasPixelSize,
            placement: placement,
            readabilityMap: readabilityMap,
            transitionFrames: frames
        )
    }
}

@Observable
@MainActor
public final class FullscreenBackdropReadabilityState {
    public private(set) var artworkChecksum: UInt64 = 0
    public private(set) var leading: CoverGradientBlurReadabilitySnapshot?
    public private(set) var centered: CoverGradientBlurReadabilitySnapshot?
    public private(set) var transition: CoverGradientBlurReadabilitySnapshot?

    public init() {}

    /// Called when a new artwork begins rendering. Clears any snapshots that
    /// belong to the previous artwork so a stale map cannot drive the new
    /// track's polarity. A zero checksum is a transient lazy-loading gap; keep
    /// the previous snapshot because the renderer also keeps displaying the
    /// previous background until real artwork arrives.
    func beginArtwork(checksum: UInt64) {
        guard checksum != 0 else { return }
        guard checksum != artworkChecksum else { return }
        artworkChecksum = checksum
        leading = nil
        centered = nil
        transition = nil
    }

    /// Accept a freshly rendered snapshot. Stale artwork is rejected here; the
    /// source view rejects stale render-key completions before publishing.
    func accept(_ snapshot: CoverGradientBlurReadabilitySnapshot) {
        // Child tasks can finish before the bridge's initial onAppear callback.
        // Adopt only into a pristine state; once an artwork is known, mismatched
        // snapshots (including an outgoing view's late completion) stay rejected.
        if artworkChecksum == 0 {
            beginArtwork(checksum: snapshot.artworkChecksum)
        }
        guard snapshot.artworkChecksum == artworkChecksum else { return }
        switch snapshot.placement {
        case .leading: leading = snapshot
        case .centeredSymmetric: centered = snapshot
        case .transition: transition = snapshot
        }
    }

    public func clear() {
        artworkChecksum = 0
        leading = nil
        centered = nil
        transition = nil
    }

    /// Lyrics and queue only appear over the leading placement. A centered
    /// cover or an oversized transition may be cached but never under this ink.
    public func rightPanelQuery(rect: CGRect, viewportSize: CGSize) -> BackdropReadabilityQuery? {
        guard let leading else { return nil }
        return BackdropReadabilityQuery(
            map: leading.readabilityMap, rect: rect, viewportSize: viewportSize,
            imageSize: leading.canvasPixelSize, alignment: .leading
        )
    }

    /// Controls can persist across placements. Only the leading poster is
    /// always mounted. Bokeh transitions never render the oversized poster.
    public func persistentQuery(
        regions: [NormalizedReadabilityRegion], viewportSize: CGSize
    ) -> BackdropReadabilityQuery? {
        guard let leading, !regions.isEmpty else { return nil }
        let rects = regions.map { $0.rect(in: viewportSize) }
        var samples = [BackdropReadabilityQuery.aspectFillSample(
            map: leading.readabilityMap, rects: rects, viewportSize: viewportSize,
            imageSize: leading.canvasPixelSize, alignment: .leading
        )]
        if let centered {
            samples.append(BackdropReadabilityQuery.aspectFillSample(
                map: centered.readabilityMap, rects: rects, viewportSize: viewportSize,
                imageSize: centered.canvasPixelSize, alignment: .center
            ))
        }
        if let transition {
            for frame in transition.transitionFrames where abs(frame.height - viewportSize.height) < 1 {
                let mapped = regions.compactMap {
                    BackdropFrameReadabilityMapping.map(
                        viewportRegion: $0, viewportSize: viewportSize, backdropFrame: frame
                    )
                }
                if !mapped.isEmpty { samples.append((transition.readabilityMap, mapped)) }
            }
        }
        return BackdropReadabilityQuery(samples: samples)
    }
}

/// Pure value type that computes the fullscreen bottom-controls rectangles
/// in base-canvas (1470×923) top-left coordinates. Centralizes the layout
/// formula shared by the visible bar, pointer occlusion, and readability
/// sampling. The readability engine consumes normalized versions of these
/// rects (scale-invariant, so any render size maps correctly).
public nonisolated struct FullscreenBottomControlsGeometry: Equatable, Sendable {
    public struct Configuration: Equatable, Sendable {
        public var buttonSize: CGFloat = 60
        public var spacing: CGFloat = 20
        public var horizontalPadding: CGFloat = 80
        public var miniPlayerMaxWidth: CGFloat = 1200
        public var miniPlayerPillWidthReduction: CGFloat = 160
        public var leadingExpandedWidth: CGFloat = 180
        public var leadingCollapsedWidth: CGFloat = 120
        public var volumeExpandedWidth: CGFloat = 180
        public var volumeCollapsedWidth: CGFloat = 60
        public var canvasWidth: CGFloat = 1470
        public var canvasHeight: CGFloat = 923
        public var bottomPadding: CGFloat = 72

        public nonisolated init(
            buttonSize: CGFloat = 60,
            spacing: CGFloat = 20,
            horizontalPadding: CGFloat = 80,
            miniPlayerMaxWidth: CGFloat = 1200,
            miniPlayerPillWidthReduction: CGFloat = 160,
            leadingExpandedWidth: CGFloat = 180,
            leadingCollapsedWidth: CGFloat = 120,
            volumeExpandedWidth: CGFloat = 180,
            volumeCollapsedWidth: CGFloat = 60,
            canvasWidth: CGFloat = 1470,
            canvasHeight: CGFloat = 923,
            bottomPadding: CGFloat = 72
        ) {
            self.buttonSize = buttonSize
            self.spacing = spacing
            self.horizontalPadding = horizontalPadding
            self.miniPlayerMaxWidth = miniPlayerMaxWidth
            self.miniPlayerPillWidthReduction = miniPlayerPillWidthReduction
            self.leadingExpandedWidth = leadingExpandedWidth
            self.leadingCollapsedWidth = leadingCollapsedWidth
            self.volumeExpandedWidth = volumeExpandedWidth
            self.volumeCollapsedWidth = volumeCollapsedWidth
            self.canvasWidth = canvasWidth
            self.canvasHeight = canvasHeight
            self.bottomPadding = bottomPadding
        }
    }

    public enum InteractionLayout: CaseIterable, Sendable {
        case collapsed
        case leadingExpanded
        case volumeExpanded
        case bothExpanded

        public var isLeftActionsExpanded: Bool {
            self == .leadingExpanded || self == .bothExpanded
        }

        public var isVolumeExpanded: Bool {
            self == .volumeExpanded || self == .bothExpanded
        }
    }

    public let leadingControlsRect: CGRect
    public let miniPlayerRect: CGRect
    public let volumeRect: CGRect
    public let fullGroupRect: CGRect

    public static func make(
        isLeftActionsExpanded: Bool,
        isVolumeExpanded: Bool,
        configuration: Configuration = Configuration()
    ) -> FullscreenBottomControlsGeometry {
        let buttonSize = configuration.buttonSize
        let spacing = configuration.spacing
        let horizontalPadding = configuration.horizontalPadding
        let miniPlayerMaxWidth = configuration.miniPlayerMaxWidth
        let miniPlayerPillWidthReduction = configuration.miniPlayerPillWidthReduction
        let leadingExpandedWidth = configuration.leadingExpandedWidth
        let leadingCollapsedWidth = configuration.leadingCollapsedWidth
        let volumeExpandedWidth = configuration.volumeExpandedWidth
        let volumeCollapsedWidth = configuration.volumeCollapsedWidth
        let canvasWidth = configuration.canvasWidth
        let canvasHeight = configuration.canvasHeight
        let bottomPadding = configuration.bottomPadding
        let leadingControlsWidth = isLeftActionsExpanded ? leadingExpandedWidth : leadingCollapsedWidth
        let leadingControlsExtraWidth = leadingControlsWidth - leadingCollapsedWidth
        let volumeWidth = isVolumeExpanded ? volumeExpandedWidth : volumeCollapsedWidth
        let volumeExtraWidth = volumeWidth - volumeCollapsedWidth
        let leadingMiniPlayerOriginX = leadingCollapsedWidth + spacing
        let fixedControlWidth = leadingCollapsedWidth + spacing + spacing + volumeCollapsedWidth
        let availableGroupWidth = max(0, canvasWidth - horizontalPadding * 2)
        let collapsedMiniPlayerWidth = max(
            0,
            min(availableGroupWidth - fixedControlWidth, miniPlayerMaxWidth)
                - miniPlayerPillWidthReduction
        )
        let groupWidth = fixedControlWidth + collapsedMiniPlayerWidth
        let currentMiniPlayerWidth = max(
            0,
            collapsedMiniPlayerWidth - leadingControlsExtraWidth - volumeExtraWidth
        )
        let groupOriginX = max(0, (canvasWidth - groupWidth) * 0.5)
        let leadingOriginX = groupOriginX
        let miniPlayerOriginX = groupOriginX + leadingMiniPlayerOriginX + leadingControlsExtraWidth
        let volumeOriginX = max(0, groupOriginX + groupWidth - volumeWidth)
        // Top-left origin: the group sits `bottomPadding` above the canvas bottom.
        let top = canvasHeight - bottomPadding - buttonSize
        return FullscreenBottomControlsGeometry(
            leadingControlsRect: CGRect(x: leadingOriginX, y: top, width: leadingControlsWidth, height: buttonSize),
            miniPlayerRect: CGRect(x: miniPlayerOriginX, y: top, width: currentMiniPlayerWidth, height: buttonSize),
            volumeRect: CGRect(x: volumeOriginX, y: top, width: volumeWidth, height: buttonSize),
            fullGroupRect: CGRect(x: groupOriginX, y: top, width: groupWidth, height: buttonSize)
        )
    }

    /// Normalized sampling regions (top-left origin) in the actual fullscreen
    /// viewport. The base-canvas controls are scaled and centered exactly like
    /// `fullscreenBottomBarLayer`, including letterbox margins. Each rectangle
    /// is expanded by the scaled neighbourhood token, then clamped. The three
    /// regions stay in Capsule order so unrelated controls never share a score.
    public func readabilityRegions(
        viewportSize: CGSize,
        baseCanvasSize: CGSize = CGSize(width: 1470, height: 923),
        expansionPoints: CGFloat
    ) -> [NormalizedReadabilityRegion] {
        guard viewportSize.width > 0, viewportSize.height > 0,
              baseCanvasSize.width > 0, baseCanvasSize.height > 0 else { return [] }
        let scale = min(
            viewportSize.width / baseCanvasSize.width,
            viewportSize.height / baseCanvasSize.height
        )
        guard scale > 0 else { return [] }
        let canvasOrigin = CGPoint(
            x: max(0, (viewportSize.width - baseCanvasSize.width * scale) * 0.5),
            y: max(0, (viewportSize.height - baseCanvasSize.height * scale) * 0.5)
        )
        let scaledExpansion = expansionPoints * scale

        func norm(_ baseRect: CGRect) -> NormalizedReadabilityRegion {
            let scaledRect = CGRect(
                x: canvasOrigin.x + baseRect.minX * scale,
                y: canvasOrigin.y + baseRect.minY * scale,
                width: baseRect.width * scale,
                height: baseRect.height * scale
            )
            let r = scaledRect.insetBy(dx: -scaledExpansion, dy: -scaledExpansion)
            let x0 = max(0, r.minX)
            let y0 = max(0, r.minY)
            let x1 = min(viewportSize.width, r.maxX)
            let y1 = min(viewportSize.height, r.maxY)
            return NormalizedReadabilityRegion(
                x: x0 / viewportSize.width,
                y: y0 / viewportSize.height,
                width: max(0, (x1 - x0) / viewportSize.width),
                height: max(0, (y1 - y0) / viewportSize.height)
            )
        }
        return [norm(leadingControlsRect), norm(miniPlayerRect), norm(volumeRect)]
    }

    public enum Capsule: Int, CaseIterable, Sendable { case leading, player, volume }

    /// One stable sampling set for the complete interaction lifecycle. The
    /// foreground decision must be valid for collapsed, leading-expanded,
    /// volume-expanded, and transient both-expanded layouts so pointer hover
    /// never becomes a semantic color input.
    public static func stableReadabilityRegions(
        for capsule: Capsule? = nil,
        viewportSize: CGSize,
        baseCanvasSize: CGSize = CGSize(width: 1470, height: 923),
        expansionPoints: CGFloat,
        configuration: Configuration = Configuration()
    ) -> [NormalizedReadabilityRegion] {
        var result: [NormalizedReadabilityRegion] = []
        for layout in InteractionLayout.allCases {
            let regions = make(
                isLeftActionsExpanded: layout.isLeftActionsExpanded,
                isVolumeExpanded: layout.isVolumeExpanded,
                configuration: configuration
            ).readabilityRegions(
                viewportSize: viewportSize,
                baseCanvasSize: baseCanvasSize,
                expansionPoints: expansionPoints
            )
            if let capsule {
                guard regions.indices.contains(capsule.rawValue) else { continue }
                let region = regions[capsule.rawValue]
                if !result.contains(region) { result.append(region) }
            } else {
                result.append(contentsOf: regions)
            }
        }
        return result
    }
}

// MARK: - Environment

private struct FullscreenBackdropReadabilityStateKey: EnvironmentKey {
    static let defaultValue: FullscreenBackdropReadabilityState? = nil
}

extension EnvironmentValues {
    /// The Cover Blur fullscreen background subtree writes readability maps
    /// here; `FullscreenPlayerView` reads them to resolve the local control
    /// polarity. nil outside the fullscreen Cover Blur skin.
    public var fullscreenBackdropReadabilityState: FullscreenBackdropReadabilityState? {
        get { self[FullscreenBackdropReadabilityStateKey.self] }
        set { self[FullscreenBackdropReadabilityStateKey.self] = newValue }
    }
}
