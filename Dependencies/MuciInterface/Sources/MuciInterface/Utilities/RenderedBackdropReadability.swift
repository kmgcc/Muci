//
//  RenderedBackdropReadability.swift
//  myPlayer2
//
//  Local, per-surface foreground-polarity engine.
//
//  The global `ArtworkForegroundPolarityPolicy` decides polarity from
//  whole-image statistics. That is conservative by design: it does not know
//  where text/controls actually land on the *final rendered* backdrop. This
//  file samples the rendered backdrop (Hero card image, Cover Gradient Blur
//  background) at the exact pixel regions occupied by foreground elements and
//  compares the two candidate foregrounds' WCAG contrast directly. The result
//  may override the global polarity for that one surface only.
//
//  Layering rules:
//    - `RenderedBackdropReadabilityMap` owns final-backdrop pixels + region
//      stats only. It never touches hue/chroma semantics.
//    - Score opaque ink directly. For plus blending, compare available
//      contrast toward the two output limits, not uncomposited source ink.
//    - The engine is a pure value-type utility: no SwiftUI / ThemeStore. It
//      runs inside SelfCheck and the Golden Master CLI as well as on render
//      threads.
//
//  Coordinate convention: map origin is the TOP-LEFT corner, matching SwiftUI
//  layout rects. Region row 0 is the top scanline of the source image. The
//  `checkRenderedBackdropReadabilityMap` self-check asserts this with a
//  top-white / bottom-black synthetic image.
//

import AppKit
import CoreGraphics
import Foundation
import MuciColor

/// A rectangle in normalized [0,1] backdrop coordinates, top-left origin.
public nonisolated struct NormalizedReadabilityRegion: Sendable, Equatable {
    public let x: CGFloat
    public let y: CGFloat
    public let width: CGFloat
    public let height: CGFloat

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public func rect(in size: CGSize) -> CGRect {
        CGRect(x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height)
    }

    /// Build a normalized region from a view-space `CGRect` given the canvas
    /// size it was expressed in. The caller is responsible for any aspect-fill
    /// mapping beforehand (see `AspectFillReadabilityMapping`).
    public static func from(rect: CGRect, canvasSize: CGSize) -> Self {
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            return Self(x: 0, y: 0, width: 0, height: 0)
        }
        return Self(
            x: rect.minX / canvasSize.width,
            y: rect.minY / canvasSize.height,
            width: rect.width / canvasSize.width,
            height: rect.height / canvasSize.height
        )
    }
}

/// Low-resolution WCAG luminance map of a rendered backdrop. Built once per
/// final `CGImage` (Hero backdrop, Cover Blur background) on a render thread;
/// queried by region from the view layer.
public nonisolated struct RenderedBackdropReadabilityMap: Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// WCAG relative luminance per pixel, row-major, row 0 = top scanline.
    public let luma: [Float]

    public init(pixelWidth: Int, pixelHeight: Int, luma: [Float]) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.luma = luma
    }

    /// Downscale `image` so its longest edge is at most `maximumDimension`,
    /// render to an sRGB 8-bit buffer, and compute WCAG relative luminance.
    /// Returns nil if the image cannot be rendered.
    public static func make(
        from image: CGImage,
        maximumDimension: Int = ColorSystemTokens.ReadabilityForeground.mapMaximumDimension
    ) -> Self? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0, maximumDimension > 0 else { return nil }

        let longest = max(srcW, srcH)
        let scale = longest > maximumDimension
            ? CGFloat(maximumDimension) / CGFloat(longest)
            : 1
        let w = max(1, Int((CGFloat(srcW) * scale).rounded()))
        let h = max(1, Int((CGFloat(srcH) * scale).rounded()))
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixels,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // sRGB -> linear -> WCAG relative luminance. Same transfer function as
        // `ColorMath.relativeLuminance`, inlined for the Float buffer.
        func linearize(_ c: Float) -> Float {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var luma = [Float](repeating: 0, count: w * h)
        // CGContext bitmap memory: row 0 of the buffer is the TOP scanline of
        // the rendered image (row 0 = top), matching the SwiftUI convention.
        for row in 0..<h {
            let base = row * bytesPerRow
            let outBase = row * w
            for col in 0..<w {
                let p = base + col * 4
                // Premultiplied last: undo premultiply for luma (alpha affects
                // compositing, not the surface's intrinsic luminance).
                let a = Float(pixels[p + 3]) / 255.0
                let r: Float
                let g: Float
                let b: Float
                if a > 0 {
                    r = (Float(pixels[p]) / 255.0) / a
                    g = (Float(pixels[p + 1]) / 255.0) / a
                    b = (Float(pixels[p + 2]) / 255.0) / a
                } else {
                    r = 0; g = 0; b = 0
                }
                let rl = linearize(min(1, max(0, r)))
                let gl = linearize(min(1, max(0, g)))
                let bl = linearize(min(1, max(0, b)))
                luma[outBase + col] = 0.2126 * rl + 0.7152 * gl + 0.0722 * bl
            }
        }
        return Self(pixelWidth: w, pixelHeight: h, luma: luma)
    }

    /// Luma at an integer pixel (top-left origin). Out-of-bounds returns nil.
    func lumaAt(col: Int, row: Int) -> Float? {
        guard col >= 0, col < pixelWidth, row >= 0, row < pixelHeight else {
            return nil
        }
        return luma[row * pixelWidth + col]
    }

    /// Keep ranges into the shared map. Even a full-screen query copies no pixels.
    public func sample(
        region: NormalizedReadabilityRegion,
        minimumSampleCount: Int = ColorSystemTokens.ReadabilityForeground.minimumRegionSampleCount
    ) -> RegionReadabilitySample? {
        let x0 = max(0, min(pixelWidth, Int(region.x * CGFloat(pixelWidth))))
        let y0 = max(0, min(pixelHeight, Int(region.y * CGFloat(pixelHeight))))
        let x1 = max(0, min(pixelWidth, Int((region.x + region.width) * CGFloat(pixelWidth))))
        let y1 = max(0, min(pixelHeight, Int((region.y + region.height) * CGFloat(pixelHeight))))
        guard x1 > x0, y1 > y0 else { return nil }

        let sample = RegionReadabilitySample(columns: x0..<x1, rows: y0..<y1)
        return sample.sampleCount >= minimumSampleCount ? sample : nil
    }
}

public nonisolated struct RegionReadabilitySample: Sendable {
    let columns: Range<Int>
    let rows: Range<Int>
    var sampleCount: Int { columns.count * rows.count }
}

/// Pure aspect-fill mapping from a SwiftUI view-space rect to a normalized
/// backdrop-image region. Covers the Hero's leading-aligned, center-vertical
/// aspect-fill. The same math applies to any surface that aspect-fills a
/// backing image.
public nonisolated enum AspectFillReadabilityMapping {
    public enum HorizontalAlignment: Sendable {
        case leading
        case center
        case trailing
    }
    public enum VerticalAlignment: Sendable {
        case top
        case center
        case bottom
    }

    /// Returns the normalized image region (top-left origin) visible behind
    /// `viewRect`, or nil if the inputs are degenerate. The result is clamped
    /// to [0,1]; callers should still tolerate an undersized sample.
    public static func map(
        viewRect: CGRect,
        viewSize: CGSize,
        imageSize: CGSize,
        horizontalAlignment: HorizontalAlignment,
        verticalAlignment: VerticalAlignment
    ) -> NormalizedReadabilityRegion? {
        guard viewSize.width > 0, viewSize.height > 0,
              imageSize.width > 0, imageSize.height > 0 else {
            return nil
        }
        let scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        guard scale > 0 else { return nil }
        let scaledW = imageSize.width * scale
        let scaledH = imageSize.height * scale

        let offsetX: CGFloat
        switch horizontalAlignment {
        case .leading: offsetX = 0
        case .center: offsetX = (viewSize.width - scaledW) / 2
        case .trailing: offsetX = viewSize.width - scaledW
        }
        let offsetY: CGFloat
        switch verticalAlignment {
        case .top: offsetY = 0
        case .center: offsetY = (viewSize.height - scaledH) / 2
        case .bottom: offsetY = viewSize.height - scaledH
        }

        let nx0 = (viewRect.minX - offsetX) / scaledW
        let ny0 = (viewRect.minY - offsetY) / scaledH
        let nx1 = (viewRect.maxX - offsetX) / scaledW
        let ny1 = (viewRect.maxY - offsetY) / scaledH

        let x = max(0, min(1, nx0))
        let y = max(0, min(1, ny0))
        let xMax = max(0, min(1, nx1))
        let yMax = max(0, min(1, ny1))
        return NormalizedReadabilityRegion(
            x: x,
            y: y,
            width: max(0, xMax - x),
            height: max(0, yMax - y)
        )
    }
}

/// Maps a viewport-space foreground region into a backdrop image whose frame
/// may be wider than and offset from that viewport. Cover Blur uses this for
/// representative start/middle/end frames of its oversized transition layer.
public nonisolated enum BackdropFrameReadabilityMapping {
    public static func map(
        viewportRegion: NormalizedReadabilityRegion,
        viewportSize: CGSize,
        backdropFrame: CGRect
    ) -> NormalizedReadabilityRegion? {
        guard viewportSize.width > 0, viewportSize.height > 0,
              backdropFrame.width > 0, backdropFrame.height > 0 else {
            return nil
        }

        let viewRect = viewportRegion.rect(in: viewportSize)
        let nx0 = (viewRect.minX - backdropFrame.minX) / backdropFrame.width
        let ny0 = (viewRect.minY - backdropFrame.minY) / backdropFrame.height
        let nx1 = (viewRect.maxX - backdropFrame.minX) / backdropFrame.width
        let ny1 = (viewRect.maxY - backdropFrame.minY) / backdropFrame.height
        let x0 = max(0, min(1, nx0))
        let y0 = max(0, min(1, ny0))
        let x1 = max(0, min(1, nx1))
        let y1 = max(0, min(1, ny1))
        guard x1 > x0, y1 > y0 else { return nil }
        return NormalizedReadabilityRegion(
            x: x0,
            y: y0,
            width: x1 - x0,
            height: y1 - y0
        )
    }
}

/// Local polarity decision produced by the contrast engine.
public nonisolated struct LocalForegroundDecision: Sendable, Equatable {
    public let polarity: ArtworkForegroundPolarity
    public let darkForegroundRobustContrast: CGFloat
    public let lightForegroundRobustContrast: CGFloat
    let requiresContrastAssist: Bool
    public let reason: Reason

    public enum Reason: String, Sendable {
        /// No valid region samples; caller must fall back to global polarity.
        case noValidSamples
        /// Dark clearly beats light by the required margin at AA contrast.
        case darkClearlyBetter
        /// Light reaches AA contrast.
        case lightClear
        /// Dark reaches AA but light does not (and dark did not clear the
        /// advantage margin, so this branch is only hit when light is poor).
        case darkOnly
        /// Best of two weak scores (>= floor but < AA); dark still needs the
        /// configured advantage, and contrast assist is flagged.
        case bestEffort
        /// Both below the floor; light chosen unless dark leads by margin.
        case fallback
    }
}

/// A surface can span several rectangles and background placements. Capture
/// only the immutable maps and geometry before leaving the UI actor.
public nonisolated struct BackdropReadabilityQuery: Sendable {
    public typealias Sample = (map: RenderedBackdropReadabilityMap, regions: [NormalizedReadabilityRegion])
    let samples: [Sample]
    let brightness: CGFloat

    public init(
        map: RenderedBackdropReadabilityMap, rect: CGRect, viewportSize: CGSize,
        imageSize: CGSize? = nil, alignment: AspectFillReadabilityMapping.HorizontalAlignment = .center,
        brightness: CGFloat = 1
    ) {
        self.brightness = brightness
        samples = [Self.aspectFillSample(
            map: map, rects: [rect], viewportSize: viewportSize,
            imageSize: imageSize ?? viewportSize, alignment: alignment
        )]
    }

    /// A held frame can be cropped during resize. Clip to the viewport before
    /// mapping to the image so offscreen text never scores hidden pixels.
    public static func aspectFillSample(
        map: RenderedBackdropReadabilityMap, rects: [CGRect], viewportSize: CGSize,
        imageSize: CGSize, alignment: AspectFillReadabilityMapping.HorizontalAlignment
    ) -> Sample {
        let viewport = CGRect(origin: .zero, size: viewportSize)
        let regions = rects.compactMap { rect -> NormalizedReadabilityRegion? in
            let visible = rect.intersection(viewport)
            guard !visible.isEmpty else { return nil }
            return AspectFillReadabilityMapping.map(
                viewRect: visible, viewSize: viewportSize, imageSize: imageSize,
                horizontalAlignment: alignment, verticalAlignment: .center
            )
        }
        return (map, regions)
    }

    public init(samples: [Sample], brightness: CGFloat = 1) {
        self.brightness = brightness
        self.samples = samples
    }

    public func polarity(dark: NSColor, light: NSColor) async -> ArtworkForegroundPolarity? {
        await decision(dark: dark, light: light)?.polarity
    }

    public func decision(dark: NSColor, light: NSColor) async -> LocalForegroundDecision? {
        await decision(darkLuma: ColorMath.relativeLuminance(of: dark),
                       lightLuma: ColorMath.relativeLuminance(of: light))
    }

    /// Plus darker subtracts and plus lighter adds. Compare contrast headroom
    /// toward black and white. This estimates direction, not actual glyph contrast.
    public func plusBlendPolarity() async -> ArtworkForegroundPolarity? {
        await plusBlendDecision()?.polarity
    }

    public func plusBlendDecision() async -> LocalForegroundDecision? {
        await decision(darkLuma: 0, lightLuma: 1)
    }

    private func decision(darkLuma: CGFloat, lightLuma: CGFloat) async -> LocalForegroundDecision? {
        await ReadabilityWorker.shared.score(self, dark: darkLuma, light: lightLuma)
    }
}

/// Serialize bursts from scene nodes. A cancelled view cannot start stale work.
/// Reuse one scratch buffer across both candidates, regions and requests.
private actor ReadabilityWorker {
    static let shared = ReadabilityWorker()
    private var scratch: [CGFloat] = []

    func score(_ query: BackdropReadabilityQuery, dark: CGFloat, light: CGFloat) -> LocalForegroundDecision? {
        guard !Task.isCancelled else { return nil }
        let decision = RenderedBackdropReadability.decide(
            darkForegroundLuma: dark, lightForegroundLuma: light, samples: query.samples,
            brightness: query.brightness, scratch: &scratch
        )
        return decision.reason == .noValidSamples ? nil : decision
    }
}

/// Stateless local contrast engine.
public nonisolated enum RenderedBackdropReadability {
    /// WCAG contrast ratio between a foreground luminance and a background
    /// luminance.
    public static func contrastRatio(foregroundLuma: CGFloat, backgroundLuma: CGFloat) -> CGFloat {
        let hi = max(foregroundLuma, backgroundLuma)
        let lo = min(foregroundLuma, backgroundLuma)
        return (hi + 0.05) / (lo + 0.05)
    }

    /// Exact nearest-rank p10. Three-way partition skips flat colours in one
    /// pass. Bound the number of partitions even for adversarial pixel order.
    static func tenthPercentile(_ values: inout [CGFloat]) -> CGFloat {
        let rank = (values.count - 1) / 10
        var low = 0
        var high = values.count
        var budget = 2 * (Int.bitWidth - high.leadingZeroBitCount)
        while high - low > 24, budget > 0 {
            budget -= 1
            let pivot = values[(low + high) / 2]
            var left = low, index = low, right = high
            while index < right {
                if values[index] < pivot {
                    values.swapAt(index, left)
                    index += 1
                    left += 1
                } else if values[index] > pivot {
                    right -= 1
                    values.swapAt(index, right)
                } else {
                    index += 1
                }
            }
            if rank < left { high = left }
            else if rank >= right { low = right }
            else { return pivot }
        }
        values[low..<high].sort()
        return values[rank]
    }

    private static func robustContrast(
        _ foreground: CGFloat, map: RenderedBackdropReadabilityMap,
        sample: RegionReadabilitySample, brightness: CGFloat, scratch: inout [CGFloat]
    ) -> CGFloat {
        scratch.removeAll(keepingCapacity: true)
        scratch.reserveCapacity(sample.sampleCount)
        for row in sample.rows {
            let offset = row * map.pixelWidth
            for col in sample.columns {
                let luma = CGFloat(map.luma[offset + col]) * brightness
                scratch.append(contrastRatio(foregroundLuma: foreground, backgroundLuma: luma))
            }
        }
        return tenthPercentile(&scratch)
    }

    /// Decide local polarity from the worst-case robust contrast of each
    /// candidate across every (map, regions) pair. `darkForeground` and
    /// `lightForeground` are the exact NSColors the surface will render.
    public static func decide(
        darkForeground: NSColor,
        lightForeground: NSColor,
        samples: [(map: RenderedBackdropReadabilityMap, regions: [NormalizedReadabilityRegion])]
    ) -> LocalForegroundDecision {
        let darkLuma = ColorMath.relativeLuminance(of: darkForeground)
        let lightLuma = ColorMath.relativeLuminance(of: lightForeground)
        return decide(
            darkForegroundLuma: darkLuma,
            lightForegroundLuma: lightLuma,
            samples: samples
        )
    }

    /// Luma-based overload (avoids re-computing luma when callers cache it).
    static func decide(
        darkForegroundLuma: CGFloat,
        lightForegroundLuma: CGFloat,
        samples: [(map: RenderedBackdropReadabilityMap, regions: [NormalizedReadabilityRegion])]
    ) -> LocalForegroundDecision {
        var scratch: [CGFloat] = []
        return decide(darkForegroundLuma: darkForegroundLuma, lightForegroundLuma: lightForegroundLuma,
                      samples: samples, brightness: 1, scratch: &scratch)
    }

    fileprivate static func decide(
        darkForegroundLuma: CGFloat, lightForegroundLuma: CGFloat,
        samples: [BackdropReadabilityQuery.Sample], brightness: CGFloat, scratch: inout [CGFloat]
    ) -> LocalForegroundDecision {
        let T = ColorSystemTokens.ReadabilityForeground.self
        var darkWorst: CGFloat?
        var lightWorst: CGFloat?
        for entry in samples {
            for region in entry.regions {
                guard let regionSample = entry.map.sample(region: region) else { continue }
                let dark = robustContrast(darkForegroundLuma, map: entry.map, sample: regionSample,
                                          brightness: brightness, scratch: &scratch)
                let light = robustContrast(lightForegroundLuma, map: entry.map, sample: regionSample,
                                           brightness: brightness, scratch: &scratch)
                darkWorst = min(darkWorst ?? dark, dark)
                lightWorst = min(lightWorst ?? light, light)
            }
        }

        guard let darkScore = darkWorst, let lightScore = lightWorst else {
            return LocalForegroundDecision(
                polarity: .lightOnDarkBackground,
                darkForegroundRobustContrast: darkWorst ?? 0,
                lightForegroundRobustContrast: lightWorst ?? 0,
                requiresContrastAssist: true,
                reason: .noValidSamples
            )
        }

        // Decision order (plan section 6.5). Dark must clear AA AND beat light
        // by the advantage margin; otherwise light wins ties.
        if darkScore >= T.minimumRobustContrast,
           darkScore >= lightScore + T.darkSelectionAdvantage {
            return LocalForegroundDecision(
                polarity: .darkOnLightBackground,
                darkForegroundRobustContrast: darkScore,
                lightForegroundRobustContrast: lightScore,
                requiresContrastAssist: false,
                reason: .darkClearlyBetter
            )
        }
        if lightScore >= T.minimumRobustContrast {
            return LocalForegroundDecision(
                polarity: .lightOnDarkBackground,
                darkForegroundRobustContrast: darkScore,
                lightForegroundRobustContrast: lightScore,
                requiresContrastAssist: false,
                reason: .lightClear
            )
        }
        if darkScore >= T.minimumRobustContrast {
            return LocalForegroundDecision(
                polarity: .darkOnLightBackground,
                darkForegroundRobustContrast: darkScore,
                lightForegroundRobustContrast: lightScore,
                requiresContrastAssist: false,
                reason: .darkOnly
            )
        }
        if max(darkScore, lightScore) >= T.absoluteContrastFloor {
            let darkWins = darkScore >= lightScore + T.darkSelectionAdvantage
            return LocalForegroundDecision(
                polarity: darkWins ? .darkOnLightBackground : .lightOnDarkBackground,
                darkForegroundRobustContrast: darkScore,
                lightForegroundRobustContrast: lightScore,
                requiresContrastAssist: true,
                reason: .bestEffort
            )
        }
        let darkWins = darkScore >= lightScore + T.darkSelectionAdvantage
        return LocalForegroundDecision(
            polarity: darkWins ? .darkOnLightBackground : .lightOnDarkBackground,
            darkForegroundRobustContrast: darkScore,
            lightForegroundRobustContrast: lightScore,
            requiresContrastAssist: true,
            reason: .fallback
        )
    }
}
