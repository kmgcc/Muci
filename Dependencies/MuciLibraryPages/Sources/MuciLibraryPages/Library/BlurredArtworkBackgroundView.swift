//
//  BlurredArtworkBackgroundView.swift
//  myPlayer2
//
//  Header halo runtime state + lightweight halo renderer.
//

import AppKit
import MotionKit
import MuciPlayer
import Observation
import SwiftUI

public struct HeaderFullWindowBackgroundView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    let state: HeaderHaloState
    let source: NSImage?
    let presentationOpacity: Double
    var xOffset: CGFloat = 0
    var yOffset: CGFloat = 0
    var bloomSize: CGFloat = HeaderHaloState.bloomSize

    public init(
        state: HeaderHaloState,
        source: NSImage?,
        presentationOpacity: Double,
        xOffset: CGFloat = 0,
        yOffset: CGFloat = 0,
        bloomSize: CGFloat = HeaderHaloState.bloomSize
    ) {
        self.state = state
        self.source = source
        self.presentationOpacity = presentationOpacity
        self.xOffset = xOffset
        self.yOffset = yOffset
        self.bloomSize = bloomSize
    }

    public var body: some View {
        Group {
            if let anchor = state.anchor, let source {
                let haloY = anchor.y + state.contentSpaceOffset + yOffset
                LowCostHaloLayerView(
                    source: source,
                    bloomSize: bloomSize
                )
                .opacity(presentationOpacity)
                .scaleEffect(state.scale)
                .position(x: xOffset + anchor.x, y: haloY)
                .animation(scrollInterpolation, value: state.contentSpaceOffset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var scrollInterpolation: Animation? {
        let policy = configuredMotionPolicy.resolving(
            accessibilityReduceMotion: accessibilityReduceMotion
        )
        guard policy == .full else {
            return nil
        }
        return .linear(duration: 1.0 / 20.0)
    }
}

private struct LowCostHaloLayerView: View {
    let source: NSImage
    let bloomSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    private let internalRenderScale: CGFloat = 0.42
    private var verticalExtent: CGFloat { bloomSize * 1.42 }

    var body: some View {
        let s = max(0.25, min(1.0, internalRenderScale))
        let scaledBloom = bloomSize * s
        let scaledExtent = verticalExtent * s
        let blurRadius = 20.0 * s

        ZStack {
            ZStack {
                Image(nsImage: source)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
            }
            .frame(width: scaledBloom, height: scaledExtent)
            .blur(radius: blurRadius, opaque: false)
            .saturation(colorScheme == .dark ? 1.18 : 1.08)
            .brightness(colorScheme == .dark ? 0.01 : 0.05)
            .opacity(colorScheme == .dark ? 0.42 : 0.30)

            Ellipse()
                .fill(colorScheme == .dark ? .regularMaterial : .thickMaterial)
                .frame(width: scaledBloom * 1.00, height: scaledExtent * 0.94)
                .opacity(colorScheme == .dark ? 0.62 : 0.54)

            Ellipse()
                .fill(.regularMaterial)
                .frame(width: scaledBloom * 0.92, height: scaledExtent * 0.86)
                .opacity(colorScheme == .dark ? 0.44 : 0.36)

            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.08 : 0.12),
                            .clear
                        ],
                        center: UnitPoint(x: 0.5, y: 0.40),
                        startRadius: 0,
                        endRadius: scaledBloom * 0.45
                    )
                )
                .frame(width: scaledBloom, height: scaledExtent)
        }
        .mask(
            EllipticalGradient(
                colors: [
                    .black,
                    .black.opacity(0.74),
                    .black.opacity(0.24),
                    .clear
                ],
                center: UnitPoint(x: 0.5, y: 0.38),
                startRadiusFraction: 0.05,
                endRadiusFraction: 0.52
            )
        )
        .scaleEffect(1.0 / s)
        .frame(width: bloomSize, height: verticalExtent)
    }
}
