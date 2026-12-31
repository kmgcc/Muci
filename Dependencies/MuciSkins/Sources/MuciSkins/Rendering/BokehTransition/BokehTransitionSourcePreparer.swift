//
//  BokehTransitionSourcePreparer.swift
//  myPlayer2
//

import AppKit
import CoreGraphics
import Foundation
import MuciInterface
import MuciPlayer

/// How the transition draws its panorama: the settled layers' profiles,
/// fill and tint, so both ends of the movement match them exactly.
public nonisolated struct BokehTransitionSourceStyle: Sendable {
    public let leading: CoverProgressiveBlurProfile
    public let centered: CoverProgressiveBlurProfile
    public let edgeFill: CoverProgressiveBlurRenderer.EdgeFill
    public let overlay: CoverProgressiveBlurRenderer.Overlay?

    public init(
        leading: CoverProgressiveBlurProfile,
        centered: CoverProgressiveBlurProfile,
        edgeFill: CoverProgressiveBlurRenderer.EdgeFill,
        overlay: CoverProgressiveBlurRenderer.Overlay?
    ) {
        self.leading = leading
        self.centered = centered
        self.edgeFill = edgeFill
        self.overlay = overlay
    }
}

/// One square cover. The renderer draws every panorama of the movement
/// from it, so the moving image and the settled layers share one geometry.
public nonisolated struct BokehTransitionSourceSet: @unchecked Sendable {
    let identity: BokehTransitionSourceIdentity
    let cover: CGImage
    let style: BokehTransitionSourceStyle
}

/// Decodes and crops the cover off the main actor.
public nonisolated struct BokehTransitionSourceRequest: @unchecked Sendable {
    public let artworkData: Data?
    public let artworkImage: NSImage?
    public let viewport: CGSize
    public let displayScale: CGFloat
    public let checksum: UInt64
    public let sourceKey: String
    public let tier: BokehTransitionRenderTier
    public let style: BokehTransitionSourceStyle

    public init(
        artworkData: Data?,
        artworkImage: NSImage?,
        viewport: CGSize,
        displayScale: CGFloat,
        checksum: UInt64,
        sourceKey: String,
        tier: BokehTransitionRenderTier,
        style: BokehTransitionSourceStyle
    ) {
        self.artworkData = artworkData
        self.artworkImage = artworkImage
        self.viewport = viewport
        self.displayScale = displayScale
        self.checksum = checksum
        self.sourceKey = sourceKey
        self.tier = tier
        self.style = style
    }

    var renderSize: BokehTransitionRenderSize? {
        BokehTransitionRenderSize.make(
            backingPixelSize: CGSize(
                width: viewport.width * displayScale,
                height: viewport.height * displayScale
            ),
            tier: tier
        )
    }

    public func prepare() -> BokehTransitionSourceSet? {
        autoreleasepool {
            guard !Task.isCancelled,
                  viewport.width > 1, viewport.height > 1,
                  let renderSize,
                  let decoded = CoverGradientBlurRenderer.preparedArtworkImage(
                      artworkData: artworkData,
                      artworkImage: artworkImage,
                      targetSize: CGSize(width: viewport.height, height: viewport.height)
                  ),
                  !Task.isCancelled else { return nil }
            return BokehTransitionSourceSet(
                identity: BokehTransitionSourceIdentity(
                    artworkChecksum: checksum,
                    sourceKey: sourceKey,
                    logicalViewportSize: viewport,
                    displayScale: displayScale,
                    renderSize: renderSize,
                    tier: tier
                ),
                cover: MotionArtworkFrameGeometry.centerSquareCrop(decoded),
                style: style
            )
        }
    }
}
