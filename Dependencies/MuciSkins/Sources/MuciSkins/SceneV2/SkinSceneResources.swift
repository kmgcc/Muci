import AppKit
import AVFoundation
import CoreText
import SwiftUI

public enum SkinResourceResolver {
    public static func resolve(_ path: String, root: URL) throws -> URL {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), !path.split(separator: "/").contains("..") else {
            throw SkinPackageError.invalidManifest("资源路径无效：\(path)")
        }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let target = base.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard target.path.hasPrefix(base.path + "/") else { throw SkinPackageError.invalidManifest("资源超出包目录：\(path)") }
        return target
    }
}

struct SkinPackageImage: View {
    let path: String
    let fit: String
    @Environment(\.skinPackageResources) private var root
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: fit == "fill" ? .fill : .fit) }
        }
        .task(id: "\(root?.path ?? "")/\(path)") {
            image = root.flatMap { try? SkinResourceResolver.resolve(path, root: $0) }.flatMap(NSImage.init(contentsOf:))
        }
    }
}

/// A `symbol` node. The scene's environment changes on every viewport tick, and a
/// system-named `Image` looks its symbol up in the asset catalog again each time the
/// environment changes. Drawing from a cached bitmap keeps that lookup off the resize
/// path; the bitmap is rendered at or above the drawn pixel size, so it only scales down.
struct SkinSymbolGlyph: View {
    let name: String
    let size: CGSize
    let color: Color
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let glyph = SkinSymbolGlyphCache.shared.glyph(named: name, fitting: size, scale: displayScale) {
            Image(decorative: glyph, scale: displayScale)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(color)
        } else {
            Image(systemName: name).resizable().scaledToFit().foregroundStyle(color)
        }
    }
}

@MainActor
final class SkinSymbolGlyphCache {
    static let shared = SkinSymbolGlyphCache()

    /// Bitmaps are rendered in steps of this many pixels on the long side, so a window
    /// drag re-renders a symbol a handful of times rather than every frame.
    private static let pixelStep: CGFloat = 16
    private static let entryLimit = 128
    private static let headroom: CGFloat = 1.25

    private struct Key: Hashable {
        let name: String
        let longSidePixels: Int
    }

    private var symbols: [String: NSImage] = [:]
    private var glyphs: [Key: CGImage] = [:]

    func glyph(named name: String, fitting size: CGSize, scale: CGFloat) -> CGImage? {
        guard let symbol = symbol(named: name),
              symbol.size.width > 0, symbol.size.height > 0,
              size.width > 0, size.height > 0
        else { return nil }

        let fit = min(size.width / symbol.size.width, size.height / symbol.size.height)
        // Headroom keeps a node's own `scale` motion (hover, pulse) from enlarging the bitmap.
        let longSide = max(symbol.size.width, symbol.size.height) * fit * max(scale, 1) * Self.headroom
        let step = Self.pixelStep
        let pixels = Int(max(step, (longSide / step).rounded(.up) * step))
        let key = Key(name: name, longSidePixels: pixels)
        if let cached = glyphs[key] { return cached }

        guard let rendered = render(symbol, longSidePixels: CGFloat(pixels)) else { return nil }
        if glyphs.count >= Self.entryLimit { glyphs.removeAll(keepingCapacity: true) }
        glyphs[key] = rendered
        return rendered
    }

    private func symbol(named name: String) -> NSImage? {
        if let cached = symbols[name] { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        symbols[name] = image
        return image
    }

    private func render(_ symbol: NSImage, longSidePixels: CGFloat) -> CGImage? {
        let ratio = longSidePixels / max(symbol.size.width, symbol.size.height)
        let width = max(1, Int((symbol.size.width * ratio).rounded()))
        let height = max(1, Int((symbol.size.height * ratio).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        symbol.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

struct SkinPackageVideo: NSViewRepresentable {
    let path: String
    let active: Bool
    let isPlaying: Bool
    @Environment(\.skinPackageResources) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeNSView(context: Context) -> PlayerView { PlayerView() }
    func updateNSView(_ view: PlayerView, context: Context) {
        let url = root.flatMap { try? SkinResourceResolver.resolve(path, root: $0) }
        view.update(url: url, playing: active && isPlaying && !reduceMotion)
    }
    static func dismantleNSView(_ view: PlayerView, coordinator: ()) { view.release() }

    final class PlayerView: NSView {
        private let playerLayer = AVPlayerLayer()
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var url: URL?
        override init(frame: NSRect) {
            super.init(frame: frame); wantsLayer = true
            playerLayer.videoGravity = .resizeAspectFill; layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); playerLayer.frame = bounds }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func update(url: URL?, playing: Bool) {
            if self.url != url {
                release(); self.url = url
                if let url {
                    let queue = AVQueuePlayer(); queue.isMuted = true
                    looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
                    player = queue; playerLayer.player = queue
                }
            }
            if playing { player?.play() } else { player?.pause() }
        }
        func release() {
            player?.pause(); looper?.disableLooping(); player?.removeAllItems()
            playerLayer.player = nil; looper = nil; player = nil; url = nil
        }
    }
}

/// Reference counts prevent one of two visible hosts from unregistering the other's font.
@MainActor
final class SkinFontLease {
    private static var references: [URL: Int] = [:]
    private var urls: [URL] = []
    func load(paths: [String], root: URL?) throws {
        release()
        guard let root else { return }
        for path in paths {
            let url = try SkinResourceResolver.resolve(path, root: root)
            if Self.references[url] == nil {
                var error: Unmanaged<CFError>?
                guard CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) else {
                    throw SkinPackageError.invalidManifest("字体无法载入：\(path)")
                }
            }
            Self.references[url, default: 0] += 1; urls.append(url)
        }
    }
    func release() {
        for url in urls {
            let remaining = (Self.references[url] ?? 1) - 1
            if remaining <= 0 { CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil); Self.references.removeValue(forKey: url) }
            else { Self.references[url] = remaining }
        }
        urls.removeAll()
    }
}

struct SkinSceneAudioCanvas: View {
    let kind: String
    let data: SkinSceneData
    let values: [String: SkinValue]
    let now: Double
    let color: Color
    var body: some View {
        Canvas { context, size in
            let count = max(1, min(512, values["count"]?.integer(32) ?? 32))
            let gain = values["gain"]?.number(1) ?? 1
            let foreground = values["color"]?.colorValue?.swiftUIColor ?? color
            if kind == "waveform" {
                let points = data.waveform(count: count)
                var path = Path()
                for (index, sample) in points.enumerated() {
                    let point = CGPoint(x: Double(index) / Double(max(1, points.count - 1)) * size.width, y: size.height * (0.5 - sample * gain * 0.5))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(foreground), lineWidth: values["lineWidth"]?.number(2) ?? 2)
            } else {
                let samples = kind == "meter" ? [data.audio.value("audio.level", now: now).number()] : data.spectrum(count: count, lowHz: 20, highHz: 16000, now: now)
                let width = size.width / Double(max(1, samples.count))
                for (index, sample) in samples.enumerated() {
                    let height = max(1, min(size.height, sample * gain * size.height))
                    let rect = CGRect(x: Double(index) * width + 1, y: size.height - height, width: max(1, width - 2), height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: min(width / 2, 4)), with: .color(foreground))
                }
            }
        }.accessibilityHidden(true)
    }
}

/// Deterministic particles: every position is a function of time and the particle's index, so
/// nothing is simulated or stored. Without `lifetime` they drift upward as dust; with `lifetime`
/// each particle is emitted at a random point, travels along `angle` ± `spread` degrees at
/// `speed` points per second, fades in and out over its life, and draws the path of its last
/// `trail` seconds as one tapered tail.
struct SkinSceneParticles: View {
    let data: SkinSceneData
    let values: [String: SkinValue]
    let now: Double
    let reduceMotion: Bool
    var body: some View {
        Canvas { context, size in
            if let lifetime = values["lifetime"]?.numberValue, lifetime > 0 {
                emit(in: &context, size: size, lifetime: lifetime)
                return
            }
            let count = max(1, min(1024, values["count"]?.integer(80) ?? 80))
            let time = data.time(at: now) * (values["speed"]?.number(0.1) ?? 0.1)
            let color = values["color"]?.colorValue?.swiftUIColor ?? .white
            let radius = values["size"]?.number(2) ?? 2
            let seed = values["seed"]?.number() ?? 0
            // `soft` feathers each dot's edge over about that many points, drawn as a gradient:
            // a `blur` on the node would filter the whole field every frame.
            let soft = max(0, values["soft"]?.number() ?? 0)
            let scroll = self.scroll(in: size)
            for index in 0..<count {
                let n = Double(index) + seed
                let drift = fract(sin(n * 311.7 + 7) * 96321.912 + time * (0.2 + fract(sin(n * 127.1 + 4) * 43758.5453)))
                let x = fract(sin(n * 127.1 + 4) * 43758.5453 - scroll.x)
                let y = fract(drift + scroll.y)
                let rect = CGRect(x: x * size.width, y: (1 - y) * size.height, width: radius * 2, height: radius * 2)
                let ink = color.opacity(0.2 + x * 0.7)
                guard soft > 0.05 else {
                    context.fill(Path(ellipseIn: rect), with: .color(ink))
                    continue
                }
                let centre = CGPoint(x: rect.midX, y: rect.midY)
                let outer = radius + 2 * soft
                let stops: [Gradient.Stop] = [
                    .init(color: ink, location: 0),
                    .init(color: ink, location: max(0, radius - soft) / outer),
                    .init(color: ink.opacity(0.5), location: radius / outer),
                    .init(color: ink.opacity(0.12), location: (radius + soft) / outer),
                    .init(color: ink.opacity(0), location: 1),
                ]
                context.fill(Path(ellipseIn: CGRect(x: centre.x - outer, y: centre.y - outer, width: 2 * outer, height: 2 * outer)),
                             with: .radialGradient(Gradient(stops: stops), center: centre, startRadius: 0, endRadius: outer))
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func emit(in context: inout GraphicsContext, size: CGSize, lifetime: Double) {
        let count = max(1, min(512, values["count"]?.integer(12) ?? 12))
        let time = data.time(at: now)
        let colors = (values["colors"]?.listValue ?? []).compactMap { $0.colorValue?.swiftUIColor }
        let palette = colors.isEmpty ? [values["color"]?.colorValue?.swiftUIColor ?? .white] : colors
        let radius = values["size"]?.number(2) ?? 2
        let seed = values["seed"]?.number() ?? 0
        let angle = (values["angle"]?.number(-90) ?? -90) * .pi / 180
        let spread = (values["spread"]?.number(20) ?? 20) * .pi / 180
        let speed = values["speed"]?.number(120) ?? 120
        let trail = max(0, values["trail"]?.number() ?? 0)
        // `turbulence` (points) sways a comet sideways along a slow wave of `wander` rad/s, and
        // `curve` (rad/s) bends its course. The sway is across a fixed forward axis, so the
        // comet never turns back on itself; speed, sway and bend vary per comet.
        let turbulence = max(0, values["turbulence"]?.number() ?? 0)
        let wander = max(0.01, values["wander"]?.number() ?? 0.65)
        let curve = values["curve"]?.number() ?? 0
        let scroll = self.scroll(in: size)
        for index in 0..<count {
            let n = Double(index) + seed * 101
            let local = time / lifetime + hash(n, 1)
            let cycle = floor(local), t = local - cycle
            let key = n + cycle * 7.13
            let x0 = fract(hash(key, 2) - scroll.x) * size.width, y0 = fract(hash(key, 3) - scroll.y) * size.height
            let direction = angle + (hash(key, 4) - 0.5) * spread
            let velocity = speed * (0.45 + 1.1 * hash(key, 5))
            let sway = turbulence * (0.4 + 1.2 * hash(key, 8))
            let pace = wander * (0.6 + 0.8 * hash(key, 10))
            let phase = hash(key, 9) * 2 * .pi
            let bend = curve * (hash(key, 11) * 2 - 1)
            let forward = CGPoint(x: cos(direction), y: sin(direction)), side = CGPoint(x: -forward.y, y: forward.x)
            func point(_ t: Double) -> CGPoint {
                let travel = t * lifetime
                let along = velocity * travel
                let across = sway * (sin(travel * pace + phase) - sin(phase)) + 0.5 * bend * velocity * travel * travel
                return CGPoint(x: x0 + forward.x * along + side.x * across, y: y0 + forward.y * along + side.y * across)
            }
            let head = point(t)
            let alpha = sin(.pi * t)
            let color = palette[Int(hash(n, 6) * Double(palette.count)) % palette.count]
            let dot = radius * (0.6 + 0.8 * hash(n, 7))
            let headRadius = max(dot, 1.2)
            if trail > 0, t > 0, alpha > 0.001 {
                let tailTime = max(0, t - trail * (0.7 + 0.6 * hash(key, 12)) / lifetime)
                let points = (0...28).map { point(tailTime + (t - tailTime) * Double($0) / 28) }
                SkinCometPath.draw(in: &context, points: points, width: headRadius, head: headRadius, color: color, alpha: alpha)
                continue
            }
            let headRect = CGRect(x: head.x - headRadius, y: head.y - headRadius,
                                  width: headRadius * 2, height: headRadius * 2)
            context.fill(Path(ellipseIn: headRect), with: .color(color.opacity(alpha)))
        }
    }

    /// `scrollX`/`scrollY` in points, as fractions of the frame: the field slides by that much
    /// and wraps at its edges, so it reaches on without end in any direction.
    private func scroll(in size: CGSize) -> (x: Double, y: Double) {
        ((values["scrollX"]?.number() ?? 0) / max(1, size.width), (values["scrollY"]?.number() ?? 0) / max(1, size.height))
    }

    private func hash(_ n: Double, _ salt: Double) -> Double { fract(sin(n * 127.1 + salt * 311.7) * 43758.5453) }
    private func fract(_ value: Double) -> Double { value - floor(value) }
}
