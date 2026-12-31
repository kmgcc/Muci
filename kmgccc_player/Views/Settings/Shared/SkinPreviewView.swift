//
//  SkinPreviewView.swift
//  kmgccc_player
//
//  Square card preview for a skin. A built-in skin uses its themed template in `SkinPreviews`,
//  a package the author's picture when the manifest names one, otherwise the scene's silhouette
//  in flat blocks. A skin with none of these shows its first letter.
//

import AppKit
import ImageIO
import MuciColor
import MuciSkins
import SwiftUI

struct SkinPreviewView: View {
    let skinID: String
    let surface: SkinSurface
    let foreground: Color
    let accent: Color
    @Environment(\.self) private var environment
    /// The last picture shown, which stays up while a new set of colours is painted.
    @State private var picture: NSImage?
    @State private var unreadable: Set<String> = []

    var body: some View {
        let skin = SkinRegistry.catalog.registeredSkin(for: skinID)
        let package = skin as? PackagedSkin
        let roles = SkinPreviewRoles(foreground: foreground, accent: accent, in: environment)
        let request = SkinPreviewCache.requests(for: package, skinID: skinID, roles: roles).first { !unreadable.contains($0.key) }
        Group {
            if let request {
                if let image = SkinPreviewCache.cached(request) ?? picture {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Color.clear
                }
            } else if let package, let silhouette = SkinPreviewCache.silhouette(for: package, surface: surface), silhouette.hasContent {
                SkinSilhouetteCanvas(silhouette: silhouette, foreground: foreground, accent: roles.color(\.accent))
            } else {
                placeholder(skin?.name ?? skinID, accent: roles.color(\.accent))
            }
        }
        .task(id: request?.key) {
            guard let request else { return }
            if let image = await SkinPreviewCache.load(request) { picture = image }
            else { unreadable.insert(request.key) }
        }
    }

    private func placeholder(_ name: String, accent: Color) -> some View {
        GeometryReader { proxy in
            ZStack {
                accent.opacity(0.16)
                Text(name.first.map(String.init) ?? "")
                    .font(.system(size: proxy.size.width * 0.38, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.55))
            }
        }
    }
}

/// The three colours a themed preview is painted in. All three read against the card: on a dark
/// card they are light, on a light card dark. The card is taken as dark when its foreground is
/// light, which also covers the fullscreen panel's fixed light-on-dark style.
nonisolated struct SkinPreviewRoles: Equatable, Sendable {
    /// Red: the theme accent at a lightness that stands out from the card.
    let accent: SIMD3<Float>
    /// Green: the card's primary foreground.
    let foreground: SIMD3<Float>
    /// Blue: a quiet neutral tinted with the accent, between the two in strength.
    let quiet: SIMD3<Float>
    let onDark: Bool

    init(foreground: Color, accent: Color, in environment: EnvironmentValues) {
        let resolvedForeground = foreground.resolve(in: environment)
        let foregroundColor = NSColor(Color(resolvedForeground))
        let foregroundLCH = OKColor.nsColorToOKLCH(foregroundColor) ?? .init(l: 0.9, c: 0, h: 0)
        onDark = foregroundLCH.l > 0.5
        let accentLCH = OKColor.nsColorToOKLCH(NSColor(Color(accent.resolve(in: environment)))) ?? foregroundLCH
        let strong = OKColor.OKLCH(l: onDark ? max(accentLCH.l, 0.8) : min(accentLCH.l, 0.42),
                                   c: min(max(accentLCH.c, 0.04), 0.14), h: accentLCH.h)
        let soft = OKColor.OKLCH(l: onDark ? 0.66 : 0.5, c: min(accentLCH.c, 0.03), h: accentLCH.h)
        func components(_ color: NSColor) -> SIMD3<Float> {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return SIMD3(Float(rgb.redComponent), Float(rgb.greenComponent), Float(rgb.blueComponent))
        }
        self.accent = components(OKColor.okLCHToNSColor(strong, alpha: 1))
        self.foreground = components(foregroundColor)
        quiet = components(OKColor.okLCHToNSColor(soft, alpha: 1))
    }

    func color(_ role: KeyPath<Self, SIMD3<Float>>) -> Color {
        let value = self[keyPath: role]
        return Color(.sRGB, red: Double(value.x), green: Double(value.y), blue: Double(value.z))
    }

    var cacheKey: String {
        [accent, foreground, quiet].map { String(format: "%.3f,%.3f,%.3f", $0.x, $0.y, $0.z) }.joined(separator: "|")
    }
}

/// A few flat blocks on the card's own surface: the scene is scaled to the square's width and
/// centred. Bars keep a minimum thickness so type still reads.
struct SkinSilhouetteCanvas: View {
    let silhouette: SkinSceneSilhouette
    let foreground: Color
    let accent: Color

    var body: some View {
        Canvas { context, size in
            let scale = size.width / max(1, silhouette.viewport.width)
            let offsetY = (size.height - silhouette.viewport.height * scale) / 2
            for block in silhouette.blocks {
                var rect = CGRect(x: block.rect.minX * scale, y: block.rect.minY * scale + offsetY,
                                  width: block.rect.width * scale, height: block.rect.height * scale)
                if rect.height < 3 { rect = rect.insetBy(dx: 0, dy: (rect.height - 3) / 2) }
                var layer = context
                layer.translateBy(x: rect.midX, y: rect.midY)
                if block.rotation != 0 { layer.rotate(by: .degrees(block.rotation)) }
                let local = CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height)
                draw(block, in: local, scale: scale, context: &layer)
            }
        }
    }

    private func draw(_ block: SkinSceneSilhouette.Block, in rect: CGRect, scale: CGFloat, context: inout GraphicsContext) {
        func shape(_ rect: CGRect, radius: CGFloat) -> Path {
            block.isCircle ? Path(ellipseIn: rect) : Path(roundedRect: rect, cornerRadius: min(radius, min(rect.width, rect.height) / 2), style: .continuous)
        }
        switch block.kind {
        case .artwork:
            context.fill(shape(rect, radius: max(2, block.cornerRadius * scale)), with: .color(accent.opacity(0.8)))
        case .lyric:
            context.fill(shape(rect, radius: rect.height / 2), with: .color(foreground.opacity(block.emphasis >= 1 ? 0.7 : 0.25)))
        case .text:
            context.fill(shape(rect, radius: rect.height / 2), with: .color(foreground.opacity(0.35)))
        case .visualizer:
            // Five even bars stepping up and down.
            let levels: [CGFloat] = [0.45, 0.8, 1, 0.65, 0.4]
            let slot = rect.width / CGFloat(levels.count)
            let barWidth = min(slot * 0.55, max(3, rect.height * 0.25))
            for (index, level) in levels.enumerated() {
                let height = max(barWidth, rect.height * level)
                let bar = CGRect(x: rect.minX + slot * (CGFloat(index) + 0.5) - barWidth / 2, y: rect.maxY - height, width: barWidth, height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: barWidth / 2), with: .color(accent.opacity(0.6)))
            }
        }
    }
}

/// Silhouettes are worked out once per compiled scene; pictures once per file and set of role colours.
@MainActor
enum SkinPreviewCache {
    private struct Entry {
        let root: SkinCompiledSceneNode
        let silhouette: SkinSceneSilhouette
    }

    private static var silhouettes: [String: Entry] = [:]
    private static var images: [String: NSImage] = [:]

    static func silhouette(for skin: PackagedSkin, surface: SkinSurface) -> SkinSceneSilhouette? {
        guard let program = skin.scenes.program(for: surface) else { return nil }
        let key = skin.id + "|" + surface.rawValue
        // A reload compiles a new program, which replaces the entry.
        if let entry = silhouettes[key], entry.root === program.root { return entry.silhouette }
        let silhouette = SkinSceneSilhouetteExtractor.silhouette(of: program, skin: skin, surface: surface)
        silhouettes[key] = Entry(root: program.root, silhouette: silhouette)
        return silhouette
    }

    /// A picture to read, and the colours to repaint it in when it is a themed template.
    nonisolated struct Request: Sendable {
        let url: URL
        let roles: SkinPreviewRoles?
        let key: String
    }

    /// The pictures a skin can show, best first: the author's, then the template shipped for a
    /// built-in skin. Built-in skins are registered as packages too, without a picture of their own.
    static func requests(for package: PackagedSkin?, skinID: String, roles: SkinPreviewRoles) -> [Request] {
        [package.flatMap { authorRequest(for: $0, roles: roles) }, builtInRequest(for: skinID, roles: roles)].compactMap { $0 }
    }

    /// The author's picture, the dark version on a dark card; a themed one is repainted in `roles`.
    private static func authorRequest(for skin: PackagedSkin, roles: SkinPreviewRoles) -> Request? {
        guard let preview = skin.manifest.preview, let root = skin.origin.resourceRoot else { return nil }
        let path = roles.onDark ? preview.dark ?? preview.image : preview.image
        guard let url = try? SkinResourceResolver.resolve(path, root: root) else { return nil }
        return request(url, themed: preview.themed, roles: roles)
    }

    /// The template shipped for a built-in skin, named after its ID.
    private static func builtInRequest(for skinID: String, roles: SkinPreviewRoles) -> Request? {
        guard let url = Bundle.main.url(forResource: skinID, withExtension: "png", subdirectory: "SkinPreviews") else { return nil }
        return request(url, themed: true, roles: roles)
    }

    private static func request(_ url: URL, themed: Bool, roles: SkinPreviewRoles) -> Request {
        // An edited picture in a linked directory has a new date, so it loads again.
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = url.path + "|" + String(modified) + (themed ? "|" + roles.cacheKey : "")
        return Request(url: url, roles: themed ? roles : nil, key: key)
    }

    static func cached(_ request: Request) -> NSImage? { images[request.key] }

    /// Decodes and repaints away from the main thread: the fullscreen panel opens over a moving scene.
    static func load(_ request: Request) async -> NSImage? {
        if let image = images[request.key] { return image }
        let decoded = await Task.detached(priority: .userInitiated) { decode(request) }.value
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        images[request.key] = image
        return image
    }

    private nonisolated static func decode(_ request: Request) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        return request.roles.flatMap { repaint(image, roles: $0) } ?? image
    }

    /// Maps the red, green and blue channels onto the three role colours. Premultiplied pixels
    /// mix linearly, so edges, opacity and overlaps keep their blend.
    private nonisolated static func repaint(_ cgImage: CGImage, roles: SkinPreviewRoles) -> CGImage? {
        let width = cgImage.width, height = cgImage.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        func clamped(_ value: SIMD3<Float>) -> SIMD3<Float> { value.clamped(lowerBound: .zero, upperBound: .one) }
        let a = clamped(roles.accent), f = clamped(roles.foreground), q = clamped(roles.quiet)
        let (ar, ag, ab) = (a.x, a.y, a.z)
        let (fr, fg, fb) = (f.x, f.y, f.z)
        let (gr, gg, gb) = (q.x, q.y, q.z)
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let r = Float(pixels[index]), gn = Float(pixels[index + 1]), b = Float(pixels[index + 2])
            let alpha = Float(pixels[index + 3])
            pixels[index] = UInt8(min(alpha, (r * ar + gn * fr + b * gr).rounded()))
            pixels[index + 1] = UInt8(min(alpha, (r * ag + gn * fg + b * gg).rounded()))
            pixels[index + 2] = UInt8(min(alpha, (r * ab + gn * fb + b * gb).rounded()))
        }
        return context.makeImage()
    }
}
