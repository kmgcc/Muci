import AppKit
import ImageIO
import MuciColor
import MuciFoundation
import MuciInterface
import MuciTheme
import SwiftUI

/// A background advertises its own coordinate mapping, not an image of the window.
/// The map shares the renderer's immutable pixel storage. Equality never walks pixels.
public nonisolated struct BackdropLayer: Equatable, Sendable {
    public struct Poster: Sendable {
        let artworkChecksum: UInt64
        let renderKey: String
        let canvasPixelSize: CGSize
        let alignment: AspectFillReadabilityMapping.HorizontalAlignment
        let map: RenderedBackdropReadabilityMap
    }
    public enum Content: Sendable {
        case awaitingPoster
        case poster(Poster)
        case artwork(blur: CGFloat)
        case dimming(CGFloat)
    }
    public let frame: CGRect
    public let content: Content

    public init(frame: CGRect, content: Content) {
        self.frame = frame
        self.content = content
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.frame == rhs.frame else { return false }
        switch (lhs.content, rhs.content) {
        case (.awaitingPoster, .awaitingPoster): return true
        case let (.poster(a), .poster(b)):
            return a.artworkChecksum == b.artworkChecksum && a.renderKey == b.renderKey
                && a.alignment == b.alignment && a.canvasPixelSize == b.canvasPixelSize
        case let (.artwork(a), .artwork(b)), let (.dimming(a), .dimming(b)): return a == b
        default: return false
        }
    }
}

public struct BackdropLayersKey: PreferenceKey {
    public static var defaultValue: [BackdropLayer] { [] }
    public static func reduce(value: inout [BackdropLayer], nextValue: () -> [BackdropLayer]) {
        value.append(contentsOf: nextValue())
    }
}

extension EnvironmentValues {
    @Entry public var regionalBackdrop: RegionalBackdrop?
    @Entry public var publishesArtworkBounds = false
}

/// Read layout at the cover itself, after the skin's scale and offsets. A HUD
/// may be displaced relative to the cover by a visualizer or decorative frame.
struct ArtworkBackdropLayer: ViewModifier {
    @Environment(\.publishesArtworkBounds) private var enabled
    var insetScale: CGFloat = 1

    func body(content: Content) -> some View {
        content.backdropLayer(enabled ? .artwork(blur: 0) : nil, insetScale: insetScale)
    }
}

private struct BackdropLayerPublisher: ViewModifier {
    let layer: BackdropLayer.Content?
    let insetScale: CGFloat
    @Environment(\.skinBackdropHidden) private var hidden

    func body(content: Content) -> some View {
        content.background {
            if let layer, !hidden {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(RegionalBackdrop.space))
                    let inset = (1 - insetScale) / 2
                    Color.clear.preference(key: BackdropLayersKey.self, value: [
                        BackdropLayer(frame: frame.insetBy(dx: frame.width * inset, dy: frame.height * inset),
                                      content: layer)
                    ])
                }
                .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Removing a layer also removes its contribution.
    public func backdropLayer(_ layer: BackdropLayer.Content?, insetScale: CGFloat = 1) -> some View {
        modifier(BackdropLayerPublisher(layer: layer, insetScale: insetScale))
    }
}

/// Last-resort source for a static cover without a rendered poster. One lazy,
/// bounded cache per host. Neither a visible poster nor an inactive node decodes art.
public actor ArtworkReadabilityCache {
    public nonisolated struct Artwork: Sendable {
        public let key: String
        public let image: NSImage?
        public let data: Data?

        public init(key: String, image: NSImage?, data: Data?) {
            self.key = key
            self.image = image
            self.data = data
        }
    }
    private var key: String?
    private var source: RenderedBackdropReadabilityMap?
    private var blurred: (radius: Int, map: RenderedBackdropReadabilityMap)?

    public init() {}

    func map(for artwork: Artwork, blur: CGFloat, size: CGSize) -> RenderedBackdropReadabilityMap? {
        guard !Task.isCancelled, size.width > 0, size.height > 0 else { return nil }
        if key != artwork.key {
            key = artwork.key
            blurred = nil
            source = Self.makeMap(artwork)
        }
        guard let source else { return nil }
        let scale = max(size.width / CGFloat(source.pixelWidth), size.height / CGFloat(source.pixelHeight))
        // Match the blur footprint at thumbnail resolution. Quantize to a map pixel.
        let radius = Int(min(128, max(0, blur * sqrt(3) / scale)).rounded())
        guard radius > 0 else { return source }
        if let blurred, blurred.radius == radius { return blurred.map }
        let filtered = Self.boxBlur(source, radius: radius)
        blurred = (radius, filtered)
        return filtered
    }

    private static func makeMap(_ artwork: Artwork) -> RenderedBackdropReadabilityMap? {
        let limit = 128
        if let image = artwork.image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return .make(from: cg, maximumDimension: limit)
        }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary
        guard let data = artwork.data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return .make(from: image, maximumDimension: limit)
    }

    /// A running sum per axis keeps cost linear even at large blur radii.
    private static func boxBlur(_ map: RenderedBackdropReadabilityMap, radius: Int) -> RenderedBackdropReadabilityMap {
        func pass(_ input: [Float], width: Int, height: Int) -> [Float] {
            var output = [Float](repeating: 0, count: input.count)
            for y in 0..<height {
                let start = y * width
                var sum: Float = 0
                for x in 0..<min(width, radius) { sum += input[start + x] }
                for x in 0..<width {
                    if x + radius < width { sum += input[start + x + radius] }
                    if x > radius { sum -= input[start + x - radius - 1] }
                    let count = min(width, x + radius + 1) - max(0, x - radius)
                    output[x * height + y] = sum / Float(count)
                }
            }
            return output
        }
        let w = map.pixelWidth, h = map.pixelHeight
        let first = pass(map.luma, width: w, height: h)
        return .init(pixelWidth: w, pixelHeight: h, luma: pass(first, width: h, height: w))
    }
}

public nonisolated struct RegionalBackdrop: Equatable, Sendable {
    public static let space = "regionalBackdrop"
    public let viewport: CGRect
    public let checksum: UInt64
    public let layers: [BackdropLayer]
    public var artwork: ArtworkReadabilityCache.Artwork?
    public var cache: ArtworkReadabilityCache?

    public init(
        viewport: CGRect,
        checksum: UInt64,
        layers: [BackdropLayer],
        artwork: ArtworkReadabilityCache.Artwork? = nil,
        cache: ArtworkReadabilityCache? = nil
    ) {
        self.viewport = viewport
        self.checksum = checksum
        self.layers = layers
        self.artwork = artwork
        self.cache = cache
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewport == rhs.viewport && lhs.checksum == rhs.checksum && lhs.layers == rhs.layers
            && lhs.artwork?.key == rhs.artwork?.key && lhs.cache === rhs.cache
    }

    func query(for rects: [CGRect]) async -> BackdropReadabilityQuery? {
        let visible = rects.map { $0.intersection(viewport) }.filter { !$0.isEmpty }
        guard let first = visible.first else { return nil }
        var brightness: CGFloat = 1
        var frame = viewport
        var blur: CGFloat = 0
        var imageSize: CGSize?
        var alignment = AspectFillReadabilityMapping.HorizontalAlignment.center
        var map: RenderedBackdropReadabilityMap?
        // Later layers draw above earlier ones. A veil below an opaque layer
        // cannot dim it. Ignore providers outside this control's footprint.
        let center = CGPoint(x: first.midX, y: first.midY)
        search: for layer in layers.reversed() where layer.frame.contains(center) {
            switch layer.content {
            case .dimming(let opacity): brightness *= 1 - min(1, max(0, opacity))
            case .awaitingPoster: return nil
            case .poster(let poster):
                guard poster.artworkChecksum == checksum else { return nil }
                frame = layer.frame
                imageSize = poster.canvasPixelSize
                alignment = poster.alignment
                map = poster.map
                break search
            case .artwork(let radius):
                frame = layer.frame
                blur = radius
                break search
            }
        }
        if map == nil, let artwork, let cache {
            map = await cache.map(for: artwork, blur: blur, size: frame.size)
        }
        guard let map, !Task.isCancelled else { return nil }
        let local = visible.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) }
        let sample = BackdropReadabilityQuery.aspectFillSample(
            map: map, rects: local, viewportSize: frame.size,
            imageSize: imageSize ?? CGSize(width: map.pixelWidth, height: map.pixelHeight), alignment: alignment
        )
        // An icon may occupy only two map pixels on a large screen. Grow
        // undersized probes around their own centre, clamped to the map.
        let regions = sample.regions.map { region -> NormalizedReadabilityRegion in
            guard map.sample(region: region) == nil else { return region }
            let side = ceil(sqrt(CGFloat(ColorSystemTokens.ReadabilityForeground.minimumRegionSampleCount))) + 1
            let width = min(1, max(region.width, side / CGFloat(map.pixelWidth)))
            let height = min(1, max(region.height, side / CGFloat(map.pixelHeight)))
            return .init(x: min(1 - width, max(0, region.x + (region.width - width) / 2)),
                         y: min(1 - height, max(0, region.y + (region.height - height) / 2)),
                         width: width, height: height)
        }
        return .init(samples: [(map, regions)], brightness: brightness)
    }
}

public protocol RegionalInk {
    var primary: NSColor { get }
    static func candidates(_ palette: SemanticPalette) -> (dark: Self, light: Self)
}

extension FullscreenOverlayForegroundProfile: RegionalInk {
    public static func candidates(_ palette: SemanticPalette) -> (dark: Self, light: Self) {
        FullscreenMiniPlayerForegroundStrategy.overlayCandidateProfiles(palette: palette)
    }
}

extension FullscreenMiniPlayerForegroundProfile: RegionalInk {
    public static func candidates(_ palette: SemanticPalette) -> (dark: Self, light: Self) {
        FullscreenMiniPlayerForegroundStrategy.artworkCandidateProfiles(palette: palette)
    }
}

extension FullscreenControlsGlassStyle {
    public func withScheme(_ scheme: ColorScheme) -> Self {
        Self(colorScheme: scheme, accentColor: accentColor, materialStyle: materialStyle)
    }
}

/// A transient overlay and a skin node use the same probe. Only the selected
/// polarity is state; palette changes always supply fresh ink and glass.
public struct RegionalForeground<Ink: RegionalInk, Content: View>: View {
    let fallback: Ink
    var enabled = true
    var stableFrames: [CGRect]? = nil
    @ViewBuilder let content: (Ink) -> Content
    @Environment(\.regionalBackdrop) private var backdrop
    @Environment(\.skinBackdropHidden) private var hidden
    @EnvironmentObject private var theme: ThemeStore
    @State private var frame = CGRect.zero
    @State private var polarity: ArtworkForegroundPolarity?

    public init(
        fallback: Ink,
        enabled: Bool = true,
        stableFrames: [CGRect]? = nil,
        @ViewBuilder content: @escaping (Ink) -> Content
    ) {
        self.fallback = fallback
        self.enabled = enabled
        self.stableFrames = stableFrames
        self.content = content
    }

    private struct Key: Equatable {
        let backdrop: RegionalBackdrop?
        let frames: [CGRect]
        let dark: NSColor
        let light: NSColor
    }

    public var body: some View {
        let candidates = Ink.candidates(theme.semanticPalette)
        let key = Key(backdrop: enabled && !hidden ? backdrop : nil, frames: stableFrames ?? [frame],
                      dark: candidates.dark.primary, light: candidates.light.primary)
        let selected = enabled && backdrop != nil ? polarity : nil
        let ink: Ink = switch selected {
        case .darkOnLightBackground: candidates.dark
        case .lightOnDarkBackground: candidates.light
        case nil: fallback
        }
        let measure = key.backdrop != nil && stableFrames == nil
        content(ink)
            .onGeometryChange(for: CGRect.self) { proxy in
                guard measure else { return .zero }
                return RegionalBackdrop.quantized(proxy.frame(in: .named(RegionalBackdrop.space)))
            } action: { frame = $0 }
            .task(id: key) {
                guard !hidden else { return }
                if polarity != nil, key.backdrop != nil {
                    // Coalesce rapid moves and resizes; avoid delaying the initial reading.
                    do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
                }
                let query = await key.backdrop?.query(for: key.frames)
                let next = await query?.polarity(dark: key.dark, light: key.light)
                guard !Task.isCancelled else { return }
                if next != polarity { polarity = next }
            }
    }
}

extension RegionalBackdrop {
    nonisolated static func quantized(_ rect: CGRect) -> CGRect {
        func step(_ value: CGFloat) -> CGFloat { (value / 8).rounded() * 8 }
        guard !rect.isEmpty else { return .zero }
        return CGRect(x: step(rect.midX) - max(8, step(rect.width)) / 2,
                      y: step(rect.midY) - max(8, step(rect.height)) / 2,
                      width: max(8, step(rect.width)), height: max(8, step(rect.height)))
    }
}
