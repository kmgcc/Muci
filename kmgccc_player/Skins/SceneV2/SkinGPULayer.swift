import AppKit
import Metal
import MotionKit
import MuciColor
import MuciFoundation
import Observation
import QuartzCore
import simd
import SwiftUI

/// `render: "gpu"` on a layer draws its children (shapes, gradients, fog, particles, comets, text and
/// package shaders) into
/// one Metal surface on its own display clock, instead of one SwiftUI view per child that SwiftUI
/// rebuilds, compares and lays out every frame. The surface draws at the layer's `resolution`
/// (times the render quality), and the layer's `grain` filter is added as it is scaled up, so the
/// whole backdrop costs two GPU passes. The children keep their usual properties and expressions.
enum SkinGPULayer {
    static let shapeTypes: Set<String> = ["shape", "gradient", "fog", "particles", "comet"]
    private static let shapeKeys: Set<String> = [
        "frame", "visible", "opacity", "blendMode", "depth", "hitTesting", "color", "colors", "stops", "mode", "radius", "start", "end",
        "shape", "size", "speed", "warp", "gain", "scrollX", "scrollY", "count", "seed", "soft", "lifetime", "angle", "spread", "trail",
        "turbulence", "wander", "curve", "filter", "points", "stroke", "trimStart", "trimEnd", "rotation", "blur", "orbit", "progress",
        "sweep", "width", "brush", "zones",
    ]
    private static let shapeKinds: Set<String> = ["rectangle", "circle", "ellipse", "path"]
    private static let layerKeys: Set<String> = ["frame", "visible", "opacity", "depth", "hitTesting", "offsetX", "offsetY"]
    private static let repeatKeys: Set<String> = ["frame", "visible", "items", "limit", "layout", "hitTesting"]
    private static let shaderKeys: Set<String> = [
        "frame", "visible", "opacity", "blendMode", "depth", "hitTesting", "path", "function", "resolution", "feedback",
        "spectrum", "waveform", "args", "images",
    ]
    private static let textKeys: Set<String> = [
        "frame", "visible", "opacity", "depth", "hitTesting", "text", "font", "weight", "fontSize", "lineLimit", "alignment", "tracking",
        "lineSpacing", "color", "rotation", "scale", "offsetX", "offsetY", "blur", "subpixel", "glow", "glyphMotion", "key",
    ]
    private static let cameraKeys: Set<String> = ["x", "y", "zoom", "perspective", "rotation", "rotationX", "rotationY", "rasterize"]

    static func validate(_ children: [SkinCompiledSceneNode], camera: [String: SkinParameterValue]?, error: (String, String) -> SkinSceneError) throws {
        try validate(children, path: "", error: error)
        if let key = camera.map({ Set($0.keys).subtracting(cameraKeys) })?.sorted().first {
            throw error(".camera." + key, "render: gpu 的镜头限于 x、y、zoom、perspective、rotation、rotationX、rotationY")
        }
    }

    private static func validate(_ children: [SkinCompiledSceneNode], path: String, error: (String, String) -> SkinSceneError) throws {
        for (index, child) in children.enumerated() {
            let path = path + ".children[\(index)]"
            let allowed: Set<String>
            switch child.type {
            case "layer": allowed = layerKeys
            case "repeat": allowed = repeatKeys
            case "text": allowed = textKeys
            case let type where shapeTypes.contains(type): allowed = shapeKeys
            case "shader": allowed = shaderKeys
            default: throw error(path, "render: gpu 的子节点限于 layer、repeat、text、shape、gradient、fog、particles、comet、shader")
            }
            guard child.actions.isEmpty, child.watches.isEmpty, child.camera == nil else {
                throw error(path, "render: gpu 的子节点不带事件或镜头")
            }
            if let mask = child.mask {
                guard child.type == "shape", mask.type == "gradient", case .expression(let mode)? = mask.properties["mode"],
                      mode.constantValue?.textValue == "angular" else {
                    throw error(path + ".mask", "render: gpu 的遮罩限于 shape 上的 angular gradient")
                }
            }
            let keys = Set(child.properties.keys).union(child.variants.flatMap(\.properties.keys))
            if let key = keys.subtracting(allowed).sorted().first { throw error(path + "." + key, "render: gpu 不支持 \(key)") }
            if child.type == "shape", let shape = child.properties["shape"] {
                guard case .expression(let value) = shape, let kind = value.constantValue?.textValue, shapeKinds.contains(kind) else {
                    throw error(path + ".shape", "render: gpu 的 shape 限于 rectangle、circle、ellipse、path")
                }
            }
            if child.type == "repeat" {
                guard case .expression(let layout)? = child.properties["layout"], layout.constantValue?.textValue == "free" else {
                    throw error(path + ".layout", "render: gpu 的 repeat 须用 layout: free")
                }
            }
            if ["layer", "repeat"].contains(child.type) {
                try validate(child.children, path: path, error: error)
            } else if !child.children.isEmpty {
                throw error(path, "render: gpu 的 \(child.type) 不带子节点")
            }
        }
    }
}

// MARK: - Per-frame scene

nonisolated struct SkinGPUFrame {
    var size: SIMD2<Float>
    var time: Float
    var grain: Float
    var pointScale: Float
    var pad0: Float = 0, pad1: Float = 0, pad2: Float = 0
    var turn0 = SIMD4<Float>(1, 0, 0, 0)
    var turn1 = SIMD4<Float>(0, 1, 0, 0)
    var turn2 = SIMD4<Float>(0, 0, 1, 0)
}

nonisolated struct SkinGPUQuad {
    var origin: SIMD2<Float>
    var localSize: SIMD2<Float>
    var scale: Float
    var kind: Int32
    var stopCount: Int32 = 0
    var opacity: Float
    var color = SIMD4<Float>.zero
    var color2 = SIMD4<Float>.zero
    var params = SIMD4<Float>.zero
    var params2 = SIMD4<Float>.zero
    /// Layer points this shape travelled since the previous frame, for its motion blur.
    var velocity = SIMD4<Float>.zero
    /// An ellipse outline's `brush`: amount, dry, wobble, seed; amount 0 keeps it smooth.
    /// A fog's zones: share, scroll x, scroll y.
    var brush = SIMD4<Float>.zero
}

nonisolated struct SkinGPUDot {
    var centre: SIMD2<Float>
    var streak: SIMD2<Float>
    var radius: Float
    var soft: Float
    var pad = SIMD2<Float>.zero
    var color: SIMD4<Float>
}

nonisolated struct SkinGPUVertex {
    var position: SIMD2<Float>
    /// Signed distance from a stroke's centre line and its half width; zero for solid ribbons.
    /// A painted stroke puts its place across the stroke (±1 at the edges) in `x`.
    var edge = SIMD2<Float>.zero
    var color: SIMD4<Float>
    /// The stroke's blur (standard deviation). A painted stroke holds its seed, its place along
    /// the stroke in stroke widths, its dry-brush threshold and its brush amount instead.
    var blur = SIMD4<Float>.zero
}

nonisolated struct SkinGPURibbonMotion {
    var travel: SIMD2<Float> = .zero
    var copies: Int32 = 1
    /// 1 when the copies composite source-over (set at draw time from the pipeline), so each copy
    /// takes the alpha whose `copies`-fold stack equals the stroke's own; additive copies split it.
    var over: Int32 = 0
}

struct SkinGPUScene {
    enum Item {
        /// `stops` holds eight colours and then the eight locations, as the shader reads them.
        case quad(SkinGPUQuad, stops: [SIMD4<Float>], additive: Bool)
        case dots(Range<Int>, additive: Bool)
        case ribbons(Range<Int>, additive: Bool, motion: SkinGPURibbonMotion = SkinGPURibbonMotion())
        case glyph(SkinGPUGlyph, texture: MTLTexture, additive: Bool)
        /// A package shader: drawn into its own texture of `pixels`, then placed by `quad`.
        case shader(SkinShaderProgram, quad: SkinGPUQuad, pixels: CGSize, additive: Bool)
    }

    var items: [Item] = []
    var dots: [SkinGPUDot] = []
    var vertices: [SkinGPUVertex] = []
    /// Lit glyphs as grey luminance, one group per glow colour, each run through the bloom in
    /// turn so every light takes on its own colour.
    var blooms: [Bloom] = []
    /// How far the lights reach, in layer points, and how strong their outer veil is: each lit
    /// glyph's reach (in octaves) and haze averaged by its brightness. A light that fades in or
    /// out moves the shared pyramid by as much as it shines, so the others keep their halo
    /// instead of jumping to the widest light's.
    var bloomReach: Double { bloomWeight > 1e-6 ? exp2(bloomOctaves / bloomWeight) : 0 }
    var bloomHaze: Double { bloomWeight > 1e-6 ? bloomHazeSum / bloomWeight : 0 }
    private var bloomOctaves = 0.0
    private var bloomHazeSum = 0.0
    private var bloomWeight = 0.0
    /// False once any node drawn has a per-frame input that still moves.
    var still = true

    struct Bloom {
        var color: OKLCHColor?
        var saturation: Double
        var emitters: [Item] = []
    }

    /// The most bloom passes a frame runs; further colours join the nearest group.
    static let bloomGroups = 3

    /// Counts one light's reach (layer points) and haze toward the shared bloom, weighted by how
    /// brightly it shines.
    mutating func light(reach: Double, haze: Double, weight: Double) {
        guard weight > 0 else { return }
        bloomOctaves += log2(max(1, reach)) * weight
        bloomHazeSum += haze * weight
        bloomWeight += weight
    }

    /// Adds a lit glyph to the group of its colour.
    mutating func emit(_ item: Item, color: OKLCHColor?, saturation: Double) {
        if let index = blooms.firstIndex(where: { $0.color == color && $0.saturation == saturation }) {
            blooms[index].emitters.append(item)
        } else if blooms.count < Self.bloomGroups {
            blooms.append(Bloom(color: color, saturation: saturation, emitters: [item]))
        } else {
            func lab(_ c: OKLCHColor?) -> SIMD3<Double> {
                guard let c else { return .zero }
                let angle = (c.hue ?? 0) * 2 * .pi
                return SIMD3(c.lightness, c.chroma * cos(angle), c.chroma * sin(angle))
            }
            let target = lab(color)
            let nearest = blooms.indices.min { a, b in
                let da = lab(blooms[a].color) - target, db = lab(blooms[b].color) - target
                return (da * da).sum() < (db * db).sum()
            } ?? 0
            blooms[nearest].emitters.append(item)
        }
    }
}

nonisolated struct SkinGPUBloomPass {
    var texel: SIMD2<Float>
    var pad = SIMD2<Float>.zero
    var tint: SIMD4<Float>
}

/// Everything the surface needs from the layer's view, refreshed whenever SwiftUI updates it.
struct SkinGPULayerInputs {
    var node: SkinCompiledSceneNode
    var data: SkinSceneData
    var size: CGSize
    var locals: [String: SkinValue]
    var live: SkinLiveViewport?
    var motionTokens: MotionTokens
    var moves: Bool
    var playing: Bool
    var active: Bool
    var renderScale: Double
    var resolution: Double
    /// Optional step-print frame rate in fps (0 uses the display's native refresh rate).
    var frameRate: Double
    /// Enables extended dynamic range (HDR) output when the display supports EDR.
    var hdr: Bool = false
    var grain: Double
    /// `grain`'s tick rate; the pattern holds between ticks.
    var grainRate: Double
    var lens: SkinGPULens?
    /// The `bokeh` filter: a focus hunt at a lyric time.
    var bokeh: SkinGPUBokeh?
    /// The `heat` filter: hot air between the camera and the scene.
    var heat: SkinGPUHeat?
    /// The `lut` lookup runs in the last pass after the lens and before grain.
    var lut: SkinColorLUTFilter?
    var camera: (@MainActor (Double, SkinLetMemo?) -> SkinSceneCamera)?
    /// Whether the layer's camera rests, given whether playback runs and scene time moves.
    var cameraStill: @MainActor (Bool, Bool) -> Bool
    /// The size the children's frames read, when it is not the surface's own.
    var contentSize: CGSize?
    var metricsID: String
    /// The package root, for a `shader` child's source and images.
    var resources: URL?
    /// The track, theme and playback a `shader` child reads.
    var snapshot: SkinSceneSnapshot
}

@MainActor
final class SkinGPULayerModel {
    var inputs: SkinGPULayerInputs?
    /// A focus hunt that has started: the filter follows the line, so the next line takes it away
    /// mid-curve, and the layer finishes it from here instead of snapping back to sharp.
    private var runningBokeh: SkinGPUBokeh?
    private var grainTime = 0.0
    private var lastStill = true
    /// The camera last frame, the camera now, and the layer's `motionBlur` share: together they
    /// turn a shape's own move into the streak it leaves on the surface.
    private var previousCamera: SkinSceneCamera?
    private var previousTime: Double?
    private var frameCamera: SkinSceneCamera?
    private var frameSize = CGSize.zero
    private var previousActiveSize: CGSize?
    private var nodeDepth = 0.0
    private var motion = 0.0

    /// State a view keeps per node instance: a repeat's template has one per cell.
    private struct InstanceKey: Hashable {
        let node: ObjectIdentifier
        let cell: Int
    }

    private final class Instance {
        let followers = SkinFollowers()
        let cache = SkinNodeValueCache()
        let clock = SkinGlyphClock()
        var seen = 0
        /// Each glyph's centre in layer points last frame, for its own motion.
        var anchors: [CGPoint] = []
        /// Layer-space anchor last frame for strokes, comets and quads.
        var anchor: CGPoint?
        /// Previous orbital `progress` for curved shutter integration on `comet` nodes.
        var cometProgress: Double?
        /// Previous `(scrollX, scrollY)` and scene time for scrolling fog and particles.
        var scroll: CGPoint?
        var sampleTime: Double?
        /// The pass and text these anchors were taken at: a text drawn again after a gap, or a
        /// cell now showing other words, starts its motion afresh instead of streaking from
        /// where something else stood.
        var drawn = -1
        var text = ""
        /// A `shader` child's compiled source, inputs and frames.
        var shader: SkinShaderProgram?
        /// Cached resolved resource URLs for a `shader` child to avoid per-frame symlink syscalls.
        var shaderURLCacheKey: (root: URL?, path: String, images: [String])?
        var resolvedShaderURL: URL?
        var resolvedImageURLs: [URL?] = []
        /// Cached pre-trim geometry for hand-drawn path strokes, so static strokes skip per-frame
        /// path parsing, Catmull-Rom smoothing, and hand-drawn `sin()` displacement.
        var strokeCache: StrokeCache?
    }

    struct StrokeCache {
        let points: String
        let size: CGSize
        let strokeWidth: Double
        let brush: Brush
        let spacing: Double
        let runs: [[CGPoint]]
        let closed: [Bool]
        let rounds: [(loop: Double, phase: Double)]
        let spans: [Double]
        let total: Double
    }

    private var instances: [InstanceKey: Instance] = [:]
    private var pass = 0
    /// Reusable per-node and per-glyph let memos, reset in O(1) via generation stamp.
    let nodeMemo = SkinLetMemo()
    let glyphTextMemo = SkinLetMemo()
    let glyphMemo = SkinLetMemo()

    private func instance(_ node: SkinCompiledSceneNode, cell: Int) -> Instance {
        let key = InstanceKey(node: ObjectIdentifier(node), cell: cell)
        let found = instances[key] ?? { let created = Instance(); instances[key] = created; return created }()
        found.seen = pass
        return found
    }

    /// True when nothing on the surface moves until an input changes.
    func isStill() -> Bool {
        guard let inputs, inputs.active else { return true }
        let timeMoves = inputs.data.timeMoves(playing: inputs.playing)
        if !lastStill || inputs.data.sharedFollowers.isMoving || !inputs.cameraStill(inputs.playing, timeMoves) { return false }
        // A focus hunt that has yet to finish keeps the surface drawing while the lyrics run.
        if inputs.moves, inputs.playing,
           bokeh(lyricsTime: inputs.data.clock.lyricsTime(at: Date.timeIntervalSinceReferenceDate)) != nil { return false }
        return !((inputs.grain > 0 || inputs.heat != nil) && inputs.moves && timeMoves)
    }

    /// Evaluates the layer's optional `aperture` rect in layer points (clamped inside `bounds`).
    /// Pixels outside this rect are never allocated or rendered.
    func aperture(at now: Double, bounds: CGSize, sharedMemo: SkinLetMemo? = nil) -> CGRect {
        let full = CGRect(origin: .zero, size: bounds)
        guard let inputs, let property = inputs.node.properties["aperture"], bounds.width >= 1, bounds.height >= 1 else {
            return full
        }
        let root = instance(inputs.node, cell: -2)
        var context = SkinEvaluationContext(data: inputs.data, locals: inputs.locals, now: now, live: inputs.live)
        context.locals["self"] = .record([:])
        context.locals["parent"] = .record(["width": .number(bounds.width), "height": .number(bounds.height)])
        context.motionTokens = inputs.motionTokens
        context.moves = inputs.moves
        context.followers = root.followers
        nodeMemo.reset()
        context.memo = nodeMemo
        context.sharedMemo = sharedMemo
        let rect = property.evaluate(context)
        let viewport = inputs.live?.size ?? inputs.data.viewportSize
        func dimension(_ value: SkinValue, horizontal: Bool, signed: Bool = false) -> Double? {
            skinDimension(value, horizontal: horizontal, signed: signed, viewport: viewport, parent: bounds).map(Double.init)
        }
        let bw = Double(bounds.width), bh = Double(bounds.height)
        let rawWidth = dimension(rect[member: "width"], horizontal: true) ?? dimension(rect[member: "size"], horizontal: true) ?? bw
        let rawHeight = dimension(rect[member: "height"], horizontal: false) ?? dimension(rect[member: "size"], horizontal: false) ?? bh
        let anchorName = rect[member: "anchor"].textValue
        let anchor = unitPoint(anchorName.isEmpty ? "center" : anchorName)
        let x = dimension(rect[member: "x"], horizontal: true, signed: true) ?? bw / 2
        let y = dimension(rect[member: "y"], horizontal: false, signed: true) ?? bh / 2
        let centreX = x + (0.5 - Double(anchor.x)) * rawWidth
        let centreY = y + (0.5 - Double(anchor.y)) * rawHeight
        let minX = min(max(0.0, centreX - rawWidth / 2), max(0.0, bw - 1))
        let minY = min(max(0.0, centreY - rawHeight / 2), max(0.0, bh - 1))
        let width = max(1.0, min(rawWidth, bw - minX))
        let height = max(1.0, min(rawHeight, bh - minY))
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// The focus hunt to draw at a lyric time: one under way, whether or not its line is still
    /// current, else the coming one, so its textures are ready before it starts.
    func bokeh(lyricsTime: Double) -> SkinGPUBokeh? {
        func started(_ bokeh: SkinGPUBokeh) -> Bool {
            bokeh.pending(lyricsTime: lyricsTime) && (bokeh.hold > 0 || bokeh.age(lyricsTime: lyricsTime) > 0)
        }
        if let current = inputs?.bokeh, started(current) {
            runningBokeh = current
            return current
        }
        if let runningBokeh, started(runningBokeh) { return runningBokeh }
        runningBokeh = nil
        guard let current = inputs?.bokeh, current.pending(lyricsTime: lyricsTime) else { return nil }
        return current
    }

    func frame(at now: Double, size: CGSize, pointScale: Double, camera: SkinSceneCamera?) -> SkinGPUFrame? {
        guard let inputs else { return nil }
        if inputs.moves, inputs.data.timeMoves(playing: inputs.playing) {
            grainTime = SkinGrain.clock(now.truncatingRemainder(dividingBy: 3600), rate: inputs.grainRate)
        }
        var frame = SkinGPUFrame(size: SIMD2(Float(size.width), Float(size.height)), time: Float(grainTime),
                                 grain: Float(inputs.grain), pointScale: Float(pointScale))
        if let camera { (frame.turn0, frame.turn1, frame.turn2) = Self.turn(camera, size: size) }
        return frame
    }

    /// `rotationX` and `rotationY` with their perspective, then `rotation`, about the layer's
    /// centre, as SwiftUI's 3D rotation and rotation effects turn the view layer: a homography
    /// of the plane, by columns.
    static func turn(_ camera: SkinSceneCamera, size: CGSize) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        guard camera.rotation != 0 || camera.rotationX != 0 || camera.rotationY != 0 else {
            return (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0))
        }
        let k = Float(camera.perspective / max(1, max(size.width, size.height)))
        func tilt(_ degrees: Double, aroundX: Bool) -> simd_float3x3 {
            let angle = Float(degrees * .pi / 180), c = cos(angle), s = sin(angle)
            // The point (x, y, 0) turned in 3D; its depth z sets w, so nearer parts grow.
            if aroundX { return simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, c, 0), SIMD3(0, -s * k, 1)]) }
            return simd_float3x3(rows: [SIMD3(c, 0, 0), SIMD3(0, 1, 0), SIMD3(s * k, 0, 1)])
        }
        let angle = Float(camera.rotation * .pi / 180)
        let spin = simd_float3x3(rows: [SIMD3(cos(angle), -sin(angle), 0), SIMD3(sin(angle), cos(angle), 0), SIMD3(0, 0, 1)])
        let cx = Float(size.width / 2), cy = Float(size.height / 2)
        let toCentre = simd_float3x3(rows: [SIMD3(1, 0, -cx), SIMD3(0, 1, -cy), SIMD3(0, 0, 1)])
        let back = simd_float3x3(rows: [SIMD3(1, 0, cx), SIMD3(0, 1, cy), SIMD3(0, 0, 1)])
        let h = back * spin * tilt(camera.rotationY, aroundX: false) * tilt(camera.rotationX, aroundX: true) * toCentre
        return (SIMD4(h.columns.0, 0), SIMD4(h.columns.1, 0), SIMD4(h.columns.2, 0))
    }

    func scene(at now: Double, size: CGSize, camera: SkinSceneCamera?, pixelsPerPoint: Double, sharedMemo: SkinLetMemo? = nil) -> SkinGPUScene {
        var scene = SkinGPUScene()
        guard let inputs else { return scene }
        pass += 1
        // Compensate stored motion-blur anchors when the active aperture resizes so centred
        // content sees zero false shift from the moving frame origin.
        if let prev = previousActiveSize, abs(prev.width - size.width) > 1e-4 || abs(prev.height - size.height) > 1e-4 {
            let dx = (size.width - prev.width) / 2
            let dy = (size.height - prev.height) / 2
            for item in instances.values {
                if let anchor = item.anchor { item.anchor = CGPoint(x: anchor.x + dx, y: anchor.y + dy) }
                if !item.anchors.isEmpty {
                    for index in item.anchors.indices {
                        item.anchors[index].x += dx
                        item.anchors[index].y += dy
                    }
                }
            }
        }
        previousActiveSize = size
        // The layer's own `visible` and `opacity`, which its view leaves to the surface.
        let root = instance(inputs.node, cell: -2)
        var context = SkinEvaluationContext(data: inputs.data, locals: inputs.locals, now: now, live: inputs.live)
        context.locals["self"] = .record([:])
        context.locals["parent"] = .record(["width": .number(size.width), "height": .number(size.height)])
        context.motionTokens = inputs.motionTokens
        context.moves = inputs.moves
        context.followers = root.followers
        nodeMemo.reset()
        context.memo = nodeMemo
        context.sharedMemo = sharedMemo
        let timeMoves = inputs.data.timeMoves(playing: inputs.playing)
        if !inputs.node.frameInputs.isStill(playing: inputs.playing, timeMoves: timeMoves, following: root.followers.isMoving || inputs.data.sharedFollowers.isMoving) { scene.still = false }
        let visible = inputs.node.properties["visible"]?.evaluate(context).isTruthy != false
        let opacity = inputs.node.properties["opacity"]?.evaluate(context).number(1) ?? 1
        let fps = inputs.frameRate
        motion = Self.motionShare(inputs.node.properties["motionBlur"]?.evaluate(context))
        // At native refresh, keep exposure a fixed share of a second (1/60s) independent of 60Hz vs
        // 120Hz. Under step-printing (`frameRate > 0`), the stepped frame interval IS the shutter,
        // so longer intervals naturally produce longer slow-shutter trails.
        let interval = previousTime.map { now - $0 } ?? (fps > 0 ? 1.0 / fps : 1.0 / 60)
        let maxGap = fps > 0 ? max(0.15, (1.0 / fps) * 2.5) : 0.1
        if fps <= 0 {
            if interval > 0, interval < 0.1 { motion *= min(4, max(0.5, (1.0 / 60) / interval)) }
        } else if interval > 0, interval < 1.0 / 60 {
            motion *= min(4, (1.0 / 60) / interval)
        }
        // A gap well beyond the active frame interval (a pause, seek, or hidden surface) is a cut,
        // not continuous travel; advancing `pass` also clears per-glyph previous anchors.
        if let previousTime, now - previousTime > maxGap || now < previousTime {
            previousCamera = nil
            pass += 1
        }
        frameCamera = camera
        frameSize = size
        if visible, opacity > 0.001 {
            walk(inputs.node.children, locals: inputs.locals, cell: -1, local: .identity, depth: 0, size: inputs.contentSize ?? size, opacity: opacity,
                 camera: camera, now: now, pixelsPerPoint: pixelsPerPoint, sharedMemo: sharedMemo, into: &scene)
        }
        previousCamera = camera
        previousTime = now
        lastStill = scene.still
        if pass % 240 == 0 { instances = instances.filter { pass - $0.value.seen < 600 } }
        return scene
    }

    /// Draws `nodes` placed in a parent of `size`. `local` maps the parent's points to the
    /// layer's before the camera; each node takes the camera at its own `depth`, or its parent's.
    private func walk(_ nodes: [SkinCompiledSceneNode], locals: [String: SkinValue], cell: Int, local: CGAffineTransform, depth inheritedDepth: Double,
                      size: CGSize, opacity inherited: Double, camera: SkinSceneCamera?, now: Double, pixelsPerPoint: Double,
                      sharedMemo: SkinLetMemo?, into scene: inout SkinGPUScene) {
        guard let inputs else { return }
        let timeMoves = inputs.data.timeMoves(playing: inputs.playing)
        var baseLocals = locals
        baseLocals["self"] = .record([:])
        baseLocals["parent"] = .record(["width": .number(size.width), "height": .number(size.height)])
        for child in nodes {
            let instance = instance(child, cell: cell)
            var context = SkinEvaluationContext(data: inputs.data, locals: baseLocals, now: now, live: inputs.live)
            context.motionTokens = inputs.motionTokens
            context.moves = inputs.moves
            context.followers = instance.followers
            nodeMemo.reset()
            context.memo = nodeMemo
            context.sharedMemo = sharedMemo
            // Checked before visibility: a hidden node whose `visible` follows the clock must
            // keep the surface awake until it appears.
            if scene.still, !child.frameInputs.isStill(playing: inputs.playing, timeMoves: timeMoves, following: instance.followers.isMoving || inputs.data.sharedFollowers.isMoving) {
                scene.still = false
            }
            if child.hidesWithoutTransition, child.properties["visible"]?.evaluate(context).isTruthy == false { continue }
            let values = child.values(context, cache: instance.cache)
            guard values["visible"]?.isTruthy != false else { continue }
            let opacity = (values["opacity"]?.number(1) ?? 1) * inherited
            guard opacity > 0.001 else { continue }
            let depth = values["depth"]?.number() ?? inheritedDepth
            nodeDepth = depth
            let world = local.concatenating(cameraTransform(camera, depth: depth, size: frameSize))
            let frame = self.frame(values, parent: size)
            switch child.type {
            case "layer":
                let origin = CGPoint(x: frame.centre.x - frame.size.width / 2 + (values["offsetX"]?.number() ?? 0),
                                     y: frame.centre.y - frame.size.height / 2 + (values["offsetY"]?.number() ?? 0))
                walk(child.children, locals: locals, cell: cell, local: CGAffineTransform(translationX: origin.x, y: origin.y).concatenating(local),
                     depth: depth, size: frame.size, opacity: opacity, camera: camera, now: now, pixelsPerPoint: pixelsPerPoint, sharedMemo: sharedMemo, into: &scene)
            case "repeat":
                guard let template = child.children.first else { continue }
                let origin = CGPoint(x: frame.centre.x - frame.size.width / 2, y: frame.centre.y - frame.size.height / 2)
                let inner = CGAffineTransform(translationX: origin.x, y: origin.y).concatenating(local)
                let items = Array((values["items"]?.listValue ?? []).prefix(child.repeatLimit))
                for index in items.indices {
                    let scoped = locals.merging(["item": items[index], "index": .number(Double(index)), "count": .number(Double(items.count))]) { _, new in new }
                    walk([template], locals: scoped, cell: index, local: inner, depth: depth, size: frame.size, opacity: opacity,
                         camera: camera, now: now, pixelsPerPoint: pixelsPerPoint, sharedMemo: sharedMemo, into: &scene)
                }
            case "text":
                let shown = values["text"]?.textValue ?? ""
                if instance.drawn != pass - 1 || instance.text != shown { instance.anchors.removeAll() }
                instance.drawn = pass
                instance.text = shown
                text(child, values: values, context: context, world: world, parent: size, opacity: opacity, clock: instance.clock,
                     anchors: &instance.anchors, now: now, pixelsPerPoint: pixelsPerPoint, into: &scene)
            default:
                let additive = values["blendMode"]?.textValue == "plusLighter"
                let continuing = instance.drawn == pass - 1
                let topLeft = CGPoint(x: frame.centre.x - frame.size.width / 2, y: frame.centre.y - frame.size.height / 2).applying(world)
                let centre = frame.centre.applying(world)
                let scale = sqrt(abs(world.a * world.d - world.b * world.c))
                let trackedVelocity: CGPoint = (continuing ? instance.anchor : nil).map {
                    vectorTravel(CGPoint(x: centre.x - $0.x, y: centre.y - $0.y))
                } ?? cameraTravel(at: centre)
                let place = Placement(origin: topLeft, scale: scale, size: frame.size, velocity: trackedVelocity)
                switch child.type {
                case "shape":
                    instance.anchor = centre
                    instance.drawn = pass
                    let color = values["color"]?.colorValue ?? inputs.data.theme["theme.appForeground.primary"]?.colorValue
                    let kind = values["shape"]?.textValue ?? "rectangle"
                    if kind == "path" {
                        let mask = child.mask.map { mask in mask.values(context, cache: self.instance(mask, cell: cell).cache) }
                        stroke(values, mask: mask, frame: frame, world: world, travel: trackedVelocity, opacity: opacity, additive: additive,
                               pixelsPerPoint: pixelsPerPoint, instance: instance, into: &scene)
                    } else if kind == "circle" || kind == "ellipse" {
                        scene.items.append(.quad(ellipse(values, color: color, place: place, opacity: opacity), stops: Self.noStops, additive: additive))
                    } else {
                        var quad = place.quad(kind: 0, opacity: opacity)
                        quad.color = premultiplied(color)
                        scene.items.append(.quad(quad, stops: Self.noStops, additive: additive))
                    }
                case "comet":
                    instance.anchor = centre
                    comet(values, place: place, instance: instance, continuing: continuing, opacity: opacity, additive: additive, into: &scene)
                case "gradient":
                    instance.anchor = centre
                    instance.drawn = pass
                    scene.items.append(.quad(gradient(values, place: place, opacity: opacity), stops: stops(values), additive: additive))
                case "fog":
                    let sx = values["scrollX"]?.number() ?? 0, sy = values["scrollY"]?.number() ?? 0
                    let scrollTravel: CGPoint = (continuing ? instance.scroll : nil).map {
                        vectorTravel(CGPoint(x: -(sx - $0.x) * scale, y: -(sy - $0.y) * scale))
                    } ?? .zero
                    instance.scroll = CGPoint(x: sx, y: sy)
                    instance.anchor = centre
                    instance.drawn = pass
                    let camTravel = cameraTravel(at: centre)
                    var fogPlace = place
                    fogPlace.velocity = CGPoint(x: scrollTravel.x + camTravel.x, y: scrollTravel.y + camTravel.y)
                    let zones = fogZones(values["zones"])
                    var quad = fog(values, place: fogPlace, opacity: opacity, now: now, inputs: inputs)
                    if let zones {
                        quad.stopCount = Int32(zones.count)
                        quad.params2.w = zones.size
                        // The spots slide with the fog, at its depth, unless they name their own scroll.
                        let zoneScroll = values["zones"].map { ($0[member: "scrollX"].numberValue, $0[member: "scrollY"].numberValue) }
                        let zoneX = zoneScroll?.0.map { Float($0) } ?? quad.params2.y
                        let zoneY = zoneScroll?.1.map { Float($0) } ?? quad.params2.z
                        quad.brush = SIMD4(zones.share, zoneX, zoneY, 0)
                    }
                    scene.items.append(.quad(quad, stops: zones?.stops ?? Self.noStops, additive: additive))
                case "particles":
                    particles(values, place: place, instance: instance, continuing: continuing, opacity: opacity, additive: additive, now: now,
                              data: inputs.data, usesLayerBlur: inputs.node.properties["motionBlur"] != nil, into: &scene)
                case "shader":
                    shader(values: values, instance: instance, place: place, opacity: opacity, additive: additive, now: now,
                           pixelsPerPoint: pixelsPerPoint, into: &scene)
                default: break
                }
            }
        }
    }

    // MARK: Shaders

    /// A package shader draws at its own `resolution` of the surface's density, over its frame
    /// before the camera's zoom, so the camera moving its frame never resizes (and clears) its
    /// feedback. The renderer draws it into its own texture, then places that on the surface.
    private func shader(values: [String: SkinValue], instance: Instance, place: Placement, opacity: Double,
                        additive: Bool, now: Double, pixelsPerPoint: Double, into scene: inout SkinGPUScene) {
        guard let inputs, let device = SkinGPURenderer.shared?.device else { return }
        let program = instance.shader ?? {
            let created = SkinShaderProgram(device: device)
            instance.shader = created
            return created
        }()
        let root = inputs.resources
        let path = values["path"]?.textValue ?? ""
        let imagePaths = (values["images"]?.listValue ?? []).prefix(4).map(\.textValue)
        if instance.shaderURLCacheKey?.root != root || instance.shaderURLCacheKey?.path != path || instance.shaderURLCacheKey?.images != imagePaths {
            instance.shaderURLCacheKey = (root, path, imagePaths)
            instance.resolvedShaderURL = root.flatMap { try? SkinResourceResolver.resolve(path, root: $0) }
            instance.resolvedImageURLs = imagePaths.map { item in root.flatMap { try? SkinResourceResolver.resolve(item, root: $0) } }
        }
        program.update(url: instance.resolvedShaderURL, images: instance.resolvedImageURLs, values: values,
                       data: inputs.data, snapshot: inputs.snapshot, now: now)
        guard program.failure == nil else { return }
        // Its own clock: the surface keeps drawing while the scene's time moves.
        if inputs.moves, inputs.data.timeMoves(playing: inputs.playing) { scene.still = false }
        let share = pixelsPerPoint * SkinRenderScale.factor(values["resolution"]?.numberValue ?? 1)
        let side = Double(SkinShaderProgram.maxTextureSide * 2)
        let pixels = CGSize(width: min(side, max(1, (place.size.width * share).rounded())),
                            height: min(side, max(1, (place.size.height * share).rounded())))
        program.uniforms.pixelsPerPoint = Float(pixels.width / max(1, place.size.width))
        var quad = place.quad(kind: 4, opacity: opacity)
        quad.velocity = .zero
        scene.items.append(.shader(program, quad: quad, pixels: pixels, additive: additive))
    }

    // MARK: Placement

    struct Placement {
        var origin: CGPoint
        var scale: Double
        var size: CGSize
        /// Layer points the shape travelled this frame, for its motion blur.
        var velocity: CGPoint = .zero

        func point(_ p: CGPoint) -> SIMD2<Float> { SIMD2(Float(origin.x + p.x * scale), Float(origin.y + p.y * scale)) }

        func quad(kind: Int32, opacity: Double) -> SkinGPUQuad {
            var quad = SkinGPUQuad(origin: SIMD2(Float(origin.x), Float(origin.y)), localSize: SIMD2(Float(size.width), Float(size.height)),
                                   scale: Float(scale), kind: kind, opacity: Float(opacity))
            quad.velocity = SIMD4(Float(velocity.x), Float(velocity.y), 0, 0)
            return quad
        }
    }

    /// How far this point travelled since the previous frame, from the camera's own move: the
    /// closed form of `cameraTransform`, inverted where the point is now and applied to the
    /// camera then. Scaled by the layer's `motionBlur`, and capped so a cut cannot smear the
    /// surface across itself.
    func cameraTravel(at point: CGPoint) -> CGPoint {
        guard motion > 0, let camera = frameCamera, let before = previousCamera, frameSize.width > 1 else { return .zero }
        let dx = camera.x - before.x, dy = camera.y - before.y, dz = camera.zoom - before.zoom
        guard abs(dx) > 1e-9 || abs(dy) > 1e-9 || abs(dz) > 1e-9 else { return .zero }
        let factor = 1 / (1 + max(-0.9, nodeDepth))
        let scale = 1 + (camera.zoom - 1) * factor
        let earlier = 1 + (before.zoom - 1) * factor
        guard abs(scale) > 1e-6 else { return .zero }
        let cx = frameSize.width / 2, cy = frameSize.height / 2
        var travel = CGPoint(x: (earlier / scale - 1) * (point.x - cx) + earlier * factor * dx,
                             y: (earlier / scale - 1) * (point.y - cy) + earlier * factor * dy)
        travel.x *= motion
        travel.y *= motion
        let length = hypot(travel.x, travel.y), cap = ((inputs?.frameRate ?? 0) > 0 || motion > 2) ? 480.0 : 96.0
        guard length <= cap else { return CGPoint(x: travel.x * cap / length, y: travel.y * cap / length) }
        return travel
    }

    /// A move scaled to the shutter, for the callers that measure their own travel.
    func shutterTravel(_ travel: CGPoint) -> CGPoint {
        guard motion > 0, travel.x != 0 || travel.y != 0 else { return .zero }
        return CGPoint(x: travel.x * motion, y: travel.y * motion)
    }

    /// Scales a layer-space displacement to the shutter and caps it cleanly.
    func vectorTravel(_ travel: CGPoint, wideCap: Double = 480.0, normalCap: Double = 160.0) -> CGPoint {
        var scaled = shutterTravel(travel)
        guard scaled.x != 0 || scaled.y != 0 else { return .zero }
        let cap = ((inputs?.frameRate ?? 0) > 0 || motion > 2) ? wideCap : normalCap
        let length = hypot(scaled.x, scaled.y)
        if length > cap {
            let share = cap / length
            scaled.x *= share
            scaled.y *= share
        }
        return scaled
    }

    /// A glyph's move scaled to the shutter and capped so a cut cannot span the whole layer.
    /// Widens under step-printing (`frameRate > 0`) or strong `motionBlur` for slow-shutter trails.
    func glyphTravel(_ travel: CGPoint) -> CGPoint {
        vectorTravel(travel, wideCap: 640.0, normalCap: 160.0)
    }

    /// Instanced shutter sampling for a ribbon (path stroke, comet, or spark trail) plus the extra
    /// cross-width Gaussian blur needed so consecutive copies melt together without striping.
    private func ribbonMotion(travel: CGPoint, strokeWidth: Double) -> (motion: SkinGPURibbonMotion, extraBlur: Double) {
        let length = hypot(travel.x, travel.y)
        guard length > 0.75 else { return (SkinGPURibbonMotion(), 0) }
        let copies = min(64, max(4, Int(ceil(length / max(1.5, strokeWidth * 0.4)))))
        let gap = length / Double(copies)
        return (SkinGPURibbonMotion(travel: SIMD2(Float(travel.x), Float(travel.y)), copies: Int32(copies)), gap * 0.65)
    }

    /// A dot's streak, widened by the travel the camera gave it this frame.
    private func travelStreak(_ streak: SIMD2<Float>, at centre: SIMD2<Float>) -> SIMD2<Float> {
        let travel = cameraTravel(at: CGPoint(x: Double(centre.x), y: Double(centre.y)))
        guard travel.x != 0 || travel.y != 0 else { return streak }
        return streak + SIMD2(Float(travel.x), Float(travel.y))
    }

    /// The layer's `motionBlur`: a share of one frame's travel, 0 when it rests.
    private static func motionShare(_ value: SkinValue?) -> Double {
        guard let value else { return 0 }
        let share = value.numberValue ?? value[member: "strength"].number(1)
        return min(12, max(0, share))
    }

    /// `SkinSceneCamera.place` for every point of a child at `depth`.
    private func cameraTransform(_ camera: SkinSceneCamera?, depth: Double, size: CGSize) -> CGAffineTransform {
        guard let camera else { return .identity }
        let factor = 1 / (1 + max(-0.9, depth))
        let scale = 1 + (camera.zoom - 1) * factor
        let cx = size.width / 2, cy = size.height / 2
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: cx - (cx + camera.x * factor) * scale, ty: cy - (cy + camera.y * factor) * scale)
    }

    /// The node's frame centre and size in its parent, as the view renderer resolves them.
    private func frame(_ values: [String: SkinValue], parent: CGSize) -> (centre: CGPoint, size: CGSize) {
        let frame = values["frame"] ?? .null
        let viewport = inputs?.live?.size ?? inputs?.data.viewportSize ?? parent
        func dimension(_ value: SkinValue, horizontal: Bool, signed: Bool = false) -> Double? {
            skinDimension(value, horizontal: horizontal, signed: signed, viewport: viewport, parent: parent).map(Double.init)
        }
        let width = dimension(frame[member: "width"], horizontal: true) ?? dimension(frame[member: "size"], horizontal: true)
        let height = dimension(frame[member: "height"], horizontal: false) ?? dimension(frame[member: "size"], horizontal: false)
        let anchorName = frame[member: "anchor"].textValue
        let anchor = unitPoint(anchorName.isEmpty ? "center" : anchorName)
        let x = dimension(frame[member: "x"], horizontal: true, signed: true) ?? parent.width / 2
        let y = dimension(frame[member: "y"], horizontal: false, signed: true) ?? parent.height / 2
        return (CGPoint(x: x + (0.5 - anchor.x) * (width ?? 0), y: y + (0.5 - anchor.y) * (height ?? 0)),
                CGSize(width: width ?? parent.width, height: height ?? parent.height))
    }

    // MARK: Gradients and fog

    private static let noStops = [SIMD4<Float>](repeating: .zero, count: 10)

    private func stops(_ values: [String: SkinValue]) -> [SIMD4<Float>] {
        var entries: [(color: SIMD4<Float>, at: Float)] = (values["stops"]?.listValue ?? []).compactMap { stop in
            guard let color = stop[member: "color"].colorValue else { return nil }
            return (premultiplied(color), Float(stop[member: "at"].number().clamped01))
        }.sorted { $0.at < $1.at }
        if entries.isEmpty {
            let colors = (values["colors"]?.listValue ?? []).compactMap(\.colorValue)
            entries = colors.enumerated().map { (premultiplied($0.element), colors.count > 1 ? Float($0.offset) / Float(colors.count - 1) : 0) }
        }
        entries = Array(entries.prefix(8))
        var result = Self.noStops
        for (index, entry) in entries.enumerated() {
            result[index] = entry.color
            result[8 + index / 4][index % 4] = entry.at
        }
        return result
    }

    private func gradient(_ values: [String: SkinValue], place: Placement, opacity: Double) -> SkinGPUQuad {
        var quad = place.quad(kind: 1, opacity: opacity)
        quad.stopCount = Int32(min(8, max((values["stops"]?.listValue ?? []).filter { $0[member: "color"].colorValue != nil }.count,
                                          (values["colors"]?.listValue ?? []).compactMap(\.colorValue).count)))
        let modes: [String: Float] = ["radial": 1, "elliptical": 2, "light": 3]
        let mode = modes[values["mode"]?.textValue ?? ""] ?? 0
        let centre = unitPoint(values["start"]?.textValue ?? "center")
        // A light's `radius` is its core, a share of the frame's half size.
        let radius = values["radius"]?.number(mode == 3 ? SkinLightGradient.core : 0.5) ?? (mode == 3 ? SkinLightGradient.core : 0.5)
        quad.params = SIMD4(Float(radius), Float(centre.x), Float(centre.y), mode)
        let start = unitPoint(values["start"]?.textValue ?? "topLeading"), end = unitPoint(values["end"]?.textValue ?? "bottomTrailing")
        quad.params2 = SIMD4(Float(start.x * place.size.width), Float(start.y * place.size.height),
                             Float(end.x * place.size.width), Float(end.y * place.size.height))
        return quad
    }

    private func fog(_ values: [String: SkinValue], place: Placement, opacity: Double, now: Double, inputs: SkinGPULayerInputs) -> SkinGPUQuad {
        let colors = (values["colors"]?.listValue ?? []).compactMap(\.colorValue)
        let foreground = inputs.data.theme["theme.appForeground.primary"]?.colorValue
        var quad = place.quad(kind: 2, opacity: opacity)
        quad.color = colors.count > 1 ? premultiplied(colors[0]) : .zero
        quad.color2 = premultiplied(colors.last ?? foreground)
        let time = inputs.moves ? inputs.data.time(at: now).truncatingRemainder(dividingBy: 3600) : 0
        quad.params = SIMD4(Float(time), Float(max(1, values["size"]?.number(260) ?? 260)), Float(values["speed"]?.number(0.3) ?? 0.3),
                            Float(values["warp"]?.number(1.5) ?? 1.5))
        quad.params2 = SIMD4(Float(values["gain"]?.number(1.2) ?? 1.2), Float(values["scrollX"]?.number() ?? 0), Float(values["scrollY"]?.number() ?? 0), 0)
        return quad
    }

    /// A fog's `zones`: its smoke takes the first colour, and the rest tint it in small spots.
    /// `colors` are reduced to their distinct tones (a plain cover's tones of one hue make a
    /// single colour); `lightness` sets them to one level, keeping a little of their spread;
    /// `chroma` scales their colourfulness, the tints quieter than the lead and none louder
    /// than the dark allows. Returned in OKLab, the lead first and the tints ordered round the
    /// hue circle for the shader's ring. `size` is a spot's scale in points, `share` how often
    /// the spots appear (0 to 1). Nil when no colour has a hue, so the fog keeps its `colors`.
    private func fogZones(_ value: SkinValue?) -> (stops: [SIMD4<Float>], count: Int, size: Float, share: Float)? {
        guard let value else { return nil }
        let list = value.listValue.isEmpty ? value[member: "colors"].listValue : value.listValue
        let tones = list.compactMap(\.colorValue).filter { $0.chroma > 0.02 && $0.hue != nil }
        guard !tones.isEmpty else { return nil }
        let level = value[member: "lightness"].numberValue
        let chromaScale = max(0, value[member: "chroma"].number(1))
        let meanL = tones.map(\.lightness).reduce(0, +) / Double(tones.count)
        var lab: [SIMD3<Float>] = []
        for tone in tones.prefix(6) {
            // Oranges and yellows turn brown when dark, so a set level lifts them a little.
            let degrees = (tone.hue ?? 0) * 360
            let warm = max(0, 1 - abs(degrees - 75) / 45)
            let l = level.map { ($0 + 0.3 * (tone.lightness - meanL) + 0.06 * warm).clamped01 } ?? tone.lightness
            let chroma = min(0.36 * l, tone.chroma * chromaScale * (lab.isEmpty ? 1 : 0.6))
            let requested = OKLCHColor(lightness: l, chroma: chroma, hue: tone.hue, alpha: 1)
            let c = ColorRenderingAdapter.resolve(requested, target: .displayP3).resolvedChroma
            let h = degrees * .pi / 180
            let point = SIMD3(Float(l), Float(c * cos(h)), Float(c * sin(h)))
            // Tones of one colour, lighter or darker, count once.
            if lab.contains(where: { hypot($0.y - point.y, $0.z - point.z) < 0.04 && abs($0.x - point.x) < 0.1 }) { continue }
            lab.append(point)
        }
        // The tints are read as a ring, each passing only into its neighbours, so they go round
        // the hue circle starting from the lead's hue.
        if lab.count > 2 {
            let leadHue = atan2(lab[0].z, lab[0].y)
            func turn(_ point: SIMD3<Float>) -> Float {
                let d = atan2(point.z, point.y) - leadHue
                return d < 0 ? d + 2 * .pi : d
            }
            lab = [lab[0]] + lab.dropFirst().sorted { turn($0) < turn($1) }
        }
        var stops = Self.noStops
        for (index, point) in lab.enumerated() { stops[index] = SIMD4(point, 0) }
        let size = max(1, value[member: "size"].number(900))
        let share = value[member: "share"].number(0.5).clamped01
        return (stops, lab.count, Float(size), Float(share))
    }

    // MARK: Shapes and comets

    private func strokeStyle(_ values: [String: SkinValue]) -> (width: Double, color: OKLCHColor?)? {
        guard let stroke = values["stroke"] else { return nil }
        let color = stroke[member: "color"].colorValue ?? inputs?.data.theme["theme.appForeground.primary"]?.colorValue
        return (max(0, stroke.numberValue ?? stroke[member: "width"].number(1)), color)
    }

    /// A circle or ellipse filling the frame: its outline centred on the edge, as SwiftUI strokes
    /// a shape, and its fill when it names a `color` or has no `stroke`.
    private func ellipse(_ values: [String: SkinValue], color: OKLCHColor?, place: Placement, opacity: Double) -> SkinGPUQuad {
        let stroke = strokeStyle(values)
        let half = (stroke?.width ?? 0) / 2
        let sigma = max(0, values["blur"]?.number() ?? 0) * 0.5
        // Room for the half of this frame's travel the ring is drawn across.
        let travel = hypot(place.velocity.x, place.velocity.y) / 2 / max(place.scale, 1e-4)
        let size = place.size
        let brush = stroke == nil ? nil : brushStyle(values)
        // A painted ring's outer strokes reach a little past its edge.
        let drift: Double = brush.map { (b: Brush) -> Double in half * (0.25 + 0.3 * b.wobble) } ?? 0
        let pad = half + 3 * sigma + 2 + travel + drift
        var quad = Placement(origin: CGPoint(x: place.origin.x - pad * place.scale - place.velocity.x / 2,
                                             y: place.origin.y - pad * place.scale - place.velocity.y / 2),
                             scale: place.scale,
                             size: CGSize(width: size.width + 2 * pad, height: size.height + 2 * pad), velocity: place.velocity).quad(kind: 3, opacity: opacity)
        quad.color = stroke.map { premultiplied($0.color) } ?? .zero
        quad.color2 = stroke == nil || values["color"] != nil ? premultiplied(color) : .zero
        quad.params = SIMD4(Float(half), Float(sigma), Float(size.width / 2), Float(size.height / 2))
        quad.params2 = SIMD4(Float(pad + size.width / 2), Float(pad + size.height / 2), 0, 0)
        if let brush { quad.brush = SIMD4(Float(brush.amount), Float(brush.dry), Float(brush.wobble), Float(brush.seed)) }
        return quad
    }

    // MARK: Brush

    /// A node's `brush`: painted-stroke texture, borrowed from the brush art plan's flat brush.
    /// `amount` (0…1) sets torn edges, bristle streaks and tone; `dry` (0…1) how far the paint
    /// runs dry towards the stroke's end; `wobble` (0…1) how far a hand-drawn ring drifts off
    /// the true outline. A number is the amount alone; 0 keeps the smooth geometric line.
    struct Brush: Equatable {
        var amount: Double
        var dry: Double
        var wobble: Double
        var seed: Double
        /// How far a `path` drawn by hand strays from its exact shape (0 keeps it exact).
        var warp: Double = 0
    }

    private func brushStyle(_ values: [String: SkinValue]) -> Brush? {
        guard let value = values["brush"] else { return nil }
        let amount = (value.numberValue ?? value[member: "amount"].number(1)).clamped01
        guard amount > 0.001 else { return nil }
        let wobble = value[member: "wobble"].number(0.5).clamped01
        return Brush(amount: amount, dry: value[member: "dry"].number(0.6).clamped01, wobble: wobble,
                     seed: value[member: "seed"].numberValue ?? values["seed"]?.number() ?? 0,
                     warp: max(0, value[member: "warp"].numberValue ?? wobble))
    }

    /// A shape's outline as a hand draws it, in the shape's own points so it holds still under
    /// the camera. The hand's own slant squashes and leans the whole shape a little about its
    /// centre, a broad bend and a gentler wander pull it out of true (a wave line's crests rise
    /// and fall unevenly, its baseline drifts), and the line trembles only faintly. Every offset
    /// follows the position, so a closed outline still meets itself; it then carries on a short
    /// way past its start along the very same line, the way a pen closes a ring.
    /// `points` are already smoothed; returns the new points, whether they still close, and for
    /// a closed outline the length of one round (0 otherwise) so the stroke's sway can repeat
    /// with it and the overlap lands exactly on the start.
    private func handDrawn(_ points: [CGPoint], closed: Bool, size: CGSize, width: Double, brush: Brush) -> (points: [CGPoint], closed: Bool, loop: Double) {
        guard brush.warp > 0.001, points.count > 2 else { return (points, closed, 0) }
        let extent = max(1, Double(max(size.width, size.height)))
        let cx = Double(size.width) / 2, cy = Double(size.height) / 2
        let salt = brush.seed * 1.37 + 5.1
        let squash = 0.1 * brush.warp * (2 * hash(salt, 3) - 1), lean = 0.12 * brush.warp * (2 * hash(salt, 5) - 1)
        let axis = hash(salt, 7) * .pi, ca = cos(axis), sa = sin(axis)
        let bend = extent * 0.75, bendSize = extent * 0.07 * brush.warp
        let wander = extent * 0.3, wanderSize = extent * 0.035 * brush.warp
        let tremble = max(24, 4 * width), trembleSize = min(0.12 * width, 0.005 * extent) * brush.warp
        func field(_ x: Double, _ y: Double, _ salt: Double) -> Double {
            let ix = floor(x), iy = floor(y), fx = x - ix, fy = y - iy
            let ux = fx * fx * (3 - 2 * fx), uy = fy * fy * (3 - 2 * fy)
            func corner(_ i: Double, _ j: Double) -> Double { hash(i + j * 57.31, salt) }
            let top = corner(ix, iy) * (1 - ux) + corner(ix + 1, iy) * ux
            let bottom = corner(ix, iy + 1) * (1 - ux) + corner(ix + 1, iy + 1) * ux
            return 2 * (top * (1 - uy) + bottom * uy) - 1
        }
        var run = points.map { p -> CGPoint in
            // The slant, in the hand's own frame.
            var u = (Double(p.x) - cx) * ca + (Double(p.y) - cy) * sa, v = -(Double(p.x) - cx) * sa + (Double(p.y) - cy) * ca
            u = u * (1 + squash) + lean * v
            v *= 1 - squash
            let x = cx + u * ca - v * sa, y = cy + u * sa + v * ca
            let dx = bendSize * field(x / bend, y / bend, salt + 11) + wanderSize * field(x / wander + 2.1, y / wander, salt + 17)
                + trembleSize * field(x / tremble, y / tremble, salt + 23)
            let dy = bendSize * field(x / bend + 4.3, y / bend, salt + 13) + wanderSize * field(x / wander, y / wander + 5.3, salt + 19)
                + trembleSize * field(x / tremble, y / tremble + 7.7, salt + 29)
            return CGPoint(x: x + dx, y: y + dy)
        }
        guard closed else { return (run, false, 0) }
        var loop = 0.0
        for i in 1..<run.count { loop += Double(hypot(run[i].x - run[i - 1].x, run[i].y - run[i - 1].y)) }
        let over = min(loop * 0.05, 2.5 * width)
        var gone = 0.0
        for i in 1..<run.count where gone < over {
            gone += Double(hypot(run[i].x - run[i - 1].x, run[i].y - run[i - 1].y))
            run.append(run[i])
        }
        return (run, false, loop)
    }

    /// Smooth value noise along a closed round of length `loop`, 0…1, about one value every
    /// `wave`: it repeats each round, so a stroke that overlaps its own start sways the same way.
    private func loopNoise(_ s: Double, loop: Double, wave: Double, salt: Double) -> Double {
        let cells = max(1, (loop / max(1e-3, wave)).rounded())
        let x = s / loop * cells, i = floor(x), f = x - i
        let u = f * f * (3 - 2 * f)
        func at(_ k: Double) -> Double { hash(k - cells * floor(k / cells), salt) }
        return at(i) * (1 - u) + at(i + 1) * u
    }

    /// A painted stroke along `points` (tail to head): it widens from the dry tail to `width`
    /// at the head, ends in a round wet tip just ahead of it, and hands the shader its brush
    /// coordinates. `along` is each point's distance from where the flight began, so the bristle
    /// streaks stay where they were laid while the comet moves on. When `profile` is provided,
    /// each sample uses its pre-integrated shutter `(shade, uMid)` along the curved path.
    private func brushRibbon(_ points: [CGPoint], along: [Double], width: Double, color: OKLCHColor?, alpha: Double, brush: Brush,
                             place: Placement, extraBlur: Double = 0, profile: [(shade: Double, uMid: Double)]? = nil,
                             wetTip: Double = 1, into scene: inout SkinGPUScene) {
        guard points.count > 2, along.count == points.count, width > 0.1 else { return }
        var lengths = [0.0]
        for index in points.indices.dropFirst() {
            lengths.append(lengths[index - 1] + hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
        }
        let total = lengths.last ?? 0
        guard total > 1 else { return }
        struct Sample { var point: CGPoint; var normal: CGPoint; var half: Double; var along: Double; var shade: Float; var need: Double }
        let unit = 1 / (2 * width)
        var spine: [Sample] = []
        spine.reserveCapacity(points.count + 6)
        let usesProfile = profile?.count == points.count
        for index in points.indices {
            let a = points[max(0, index - 1)], b = points[min(points.count - 1, index + 1)]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = max(0.0001, hypot(dx, dy))
            let u = lengths[index] / total
            let uShape = usesProfile ? max(0, min(1, profile![index].uMid)) : u
            let shadeShare = usesProfile ? max(0, profile![index].shade) : pow(u, 1.5)
            // The hand presses and eases as it goes and wanders a little off the line; the paint
            // thins and dries towards the tail.
            let press = 0.66 + 0.68 * noise(along[index] * unit * 0.35, brush.seed)
            let normal = CGPoint(x: -dy / length, y: dx / length)
            let shift = width * brush.amount * 0.45 * (noise(along[index] * unit * 0.22, brush.seed + 17) - 0.5)
            let point = CGPoint(x: points[index].x + normal.x * shift, y: points[index].y + normal.y * shift)
            spine.append(Sample(point: point, normal: normal, half: width * pow(uShape, 0.5) * press,
                                along: along[index] * unit, shade: Float(alpha * shadeShare), need: brush.dry * pow(1 - uShape, 0.8)))
        }
        // The wet tip: a round end as wide as the stroke at the head (fades away once curved
        // shutter integration already feathers the leading edge along the orbit).
        if wetTip > 0.02, let last = spine.last, last.shade > 0.001 {
            let ahead = CGPoint(x: last.normal.y, y: -last.normal.x)
            let tipShade = last.shade * Float(wetTip)
            for step in 1...6 {
                let x = Double(step) / 6, reach = last.half * x
                spine.append(Sample(point: CGPoint(x: last.point.x + ahead.x * reach, y: last.point.y + ahead.y * reach), normal: last.normal,
                                    half: last.half * sqrt(max(0, 1 - x * x)), along: last.along + reach * unit, shade: tipShade, need: 0))
            }
        }
        let ink = premultiplied(color)
        // A point and a half beyond each edge, plus room for motion-blur softening across copies.
        let localBlur = extraBlur / max(place.scale, 1e-3)
        let margin = 1.5 + 3 * localBlur
        func vertex(_ s: Sample, _ side: Double) -> SkinGPUVertex {
            let half = max(0.05, s.half), reach = half + margin
            return SkinGPUVertex(position: place.point(CGPoint(x: s.point.x + s.normal.x * reach * side, y: s.point.y + s.normal.y * reach * side)),
                                 edge: SIMD2(Float(reach / half * side), Float(2.5 * localBlur / half)), color: ink * s.shade,
                                 blur: SIMD4(Float(brush.seed), Float(s.along), Float(s.need), Float(brush.amount)))
        }
        for index in 0..<(spine.count - 1) where spine[index].shade > 0.001 || spine[index + 1].shade > 0.001 {
            let a = spine[index], b = spine[index + 1]
            scene.vertices.append(contentsOf: [vertex(a, 1), vertex(a, -1), vertex(b, 1), vertex(a, -1), vertex(b, -1), vertex(b, 1)])
        }
    }

    /// A Catmull-Rom curve through `points`, sampled about every `spacing` (in the points' own
    /// units). A closed run repeats its first point at the end, and its neighbours wrap.
    /// The part of `run` between `from` and `to` points along it, ends interpolated.
    nonisolated static func cut(_ run: [CGPoint], from: Double, to: Double) -> [CGPoint] {
        guard run.count > 1, to > 0 else { return [] }
        var kept: [CGPoint] = [], walked = 0.0
        for i in 1..<run.count {
            let a = run[i - 1], b = run[i]
            let step = Double(hypot(b.x - a.x, b.y - a.y))
            let next = walked + step
            defer { walked = next }
            guard next > from, step > 1e-9 else { continue }
            if walked >= to { break }
            func at(_ d: Double) -> CGPoint {
                let t = CGFloat(min(1, max(0, (d - walked) / step)))
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            if kept.isEmpty { kept.append(walked >= from ? a : at(from)) }
            if next <= to { kept.append(b) } else { kept.append(at(to)); break }
        }
        return kept
    }

    nonisolated static func smoothed(_ points: [CGPoint], closed: Bool, spacing: Double) -> [CGPoint] {
        let count = points.count
        guard count > 1, spacing > 0 else { return points }
        let wraps = closed && count > 3
        func at(_ i: Int) -> CGPoint {
            if wraps {
                let n = count - 1
                return points[((i % n) + n) % n]
            }
            return points[min(count - 1, max(0, i))]
        }
        func curve(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ t: Double) -> Double {
            let t2 = t * t, t3 = t2 * t
            let k1: Double = c - a
            let k2: Double = 2 * a - 5 * b + 4 * c - d
            let k3: Double = 3 * b - a - 3 * c + d
            return 0.5 * (2 * b + k1 * t + k2 * t2 + k3 * t3)
        }
        var result: [CGPoint] = [points[0]]
        result.reserveCapacity(count * 4)
        for i in 0..<(count - 1) {
            let p0 = at(i - 1), p1 = points[i], p2 = points[i + 1], p3 = at(i + 2)
            let length = Double(hypot(p2.x - p1.x, p2.y - p1.y))
            let steps = max(1, min(32, Int((length / spacing).rounded(.up))))
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                let x = curve(Double(p0.x), Double(p1.x), Double(p2.x), Double(p3.x), t)
                let y = curve(Double(p0.y), Double(p1.y), Double(p2.y), Double(p3.y), t)
                result.append(CGPoint(x: x, y: y))
            }
        }
        return result
    }

    /// Smooth value noise along one axis, 0…1.
    private func noise(_ x: Double, _ salt: Double) -> Double {
        let i = floor(x), f = x - i
        let u = f * f * (3 - 2 * f)
        return hash(i, salt) * (1 - u) + hash(i + 1, salt) * u
    }

    /// A `path` shape's stroke as a ribbon that fades across its width, trimmed, turned about the
    /// frame's centre, blurred, and faded by its angular gradient mask, which stays unturned.
    private func stroke(_ values: [String: SkinValue], mask: [String: SkinValue]?, frame: (centre: CGPoint, size: CGSize), world: CGAffineTransform,
                        travel: CGPoint, opacity: Double, additive: Bool, pixelsPerPoint: Double, instance: Instance, into scene: inout SkinGPUScene) {
        guard let style = strokeStyle(values), style.width > 0 else { return }
        let size = frame.size
        let pointsText = values["points"]?.textValue ?? ""
        let from = (values["trimStart"]?.number() ?? 0).clamped01, to = (values["trimEnd"]?.number(1) ?? 1).clamped01
        guard to > from else { return }
        let brush = brushStyle(values)
        // Frame points to the parent's, turned about the frame's centre.
        let toParent = CGAffineTransform(translationX: frame.centre.x, y: frame.centre.y)
            .rotated(by: (values["rotation"]?.number() ?? 0) * .pi / 180)
            .translatedBy(x: -size.width / 2, y: -size.height / 2)
        let scale = sqrt(abs(world.a * world.d - world.b * world.c))
        let half = style.width / 2 * scale
        let (strokeMotion, extraBlur) = ribbonMotion(travel: travel, strokeWidth: style.width * scale)
        let sigma = hypot(max(0, values["blur"]?.number() ?? 0) * 0.5 * scale, extraBlur)
        let reach = half + 3 * sigma + 1.5 / max(0.5, pixelsPerPoint)
        let ink = premultiplied(style.color, alpha: opacity)
        let maskStops: [(color: SIMD4<Float>, at: Double)]? = mask.map { mask in
            (mask["stops"]?.listValue ?? []).compactMap { stop in
                stop[member: "color"].colorValue.map { (premultiplied($0, alpha: mask["opacity"]?.number(1) ?? 1), stop[member: "at"].number().clamped01) }
            }.sorted { $0.at < $1.at }
        }
        let maskTurn = mask?["rotation"]?.number() ?? 0
        func maskAlpha(_ point: CGPoint) -> Float {
            guard let stops = maskStops, let first = stops.first else { return 1 }
            var turn = (atan2(point.y - frame.centre.y, point.x - frame.centre.x) * 180 / .pi - maskTurn) / 360
            turn -= floor(turn)
            guard turn > first.at else { return first.color.w }
            for index in stops.indices.dropFirst() where turn <= stops[index].at {
                let a = stops[index - 1], b = stops[index]
                let t = Float((turn - a.at) / max(1e-4, b.at - a.at))
                return a.color.w + (b.color.w - a.color.w) * t
            }
            return stops[stops.count - 1].color.w
        }
        var runs: [[CGPoint]] = [], closed: [Bool] = []
        var rounds: [(loop: Double, phase: Double)] = []
        let brushSpacing = brush != nil ? max(1.5, min(4, Double(half))) / max(Double(scale), 1e-3) : 0
        if let brush, let cached = instance.strokeCache,
           cached.points == pointsText, cached.size == size, cached.strokeWidth == style.width,
           cached.brush == brush, abs(cached.spacing - brushSpacing) < 0.05 {
            runs = cached.runs
            closed = cached.closed
            rounds = cached.rounds
            if from > 0 || to < 1 {
                var start = 0.0, kept: [[CGPoint]] = [], keptClosed: [Bool] = [], keptRounds: [(loop: Double, phase: Double)] = []
                for index in runs.indices {
                    let piece = Self.cut(runs[index], from: from * cached.total - start, to: to * cached.total - start)
                    if piece.count > 1 {
                        kept.append(piece)
                        keptClosed.append(closed[index] && from <= 0 && to >= 1)
                        keptRounds.append((rounds[index].loop, max(0, from * cached.total - start)))
                    }
                    start += cached.spans[index]
                }
                runs = kept
                closed = keptClosed
                rounds = keptRounds
            }
        } else {
            var path = SkinSceneShape(kind: "path", points: pointsText).path(in: CGRect(origin: .zero, size: size))
            // A painted path is drawn by hand first and trimmed along the drawn line afterwards, so it
            // keeps one shape while the pen is still moving.
            if brush == nil, from > 0 || to < 1 { path = path.trimmedPath(from: from, to: to) }
            var run: [CGPoint] = []
            func finish(_ isClosed: Bool) {
                if run.count > 1 { runs.append(run); closed.append(isClosed) }
                run = []
            }
            path.forEach { element in
                switch element {
                case .move(let to): finish(false); run = [to]
                case .line(let to): run.append(to)
                case .quadCurve(let to, let control):
                    let from = run.last ?? to
                    for step in 1...12 {
                        let t = Double(step) / 12, u = 1 - t
                        run.append(CGPoint(x: u * u * from.x + 2 * u * t * control.x + t * t * to.x, y: u * u * from.y + 2 * u * t * control.y + t * t * to.y))
                    }
                case .curve(let to, let c1, let c2):
                    let from = run.last ?? to
                    for step in 1...16 {
                        let t = Double(step) / 16, u = 1 - t
                        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                        run.append(CGPoint(x: a * from.x + b * c1.x + c * c2.x + d * to.x, y: a * from.y + b * c1.y + c * c2.y + d * to.y))
                    }
                case .closeSubpath:
                    if let first = run.first { run.append(first) }
                    finish(true)
                }
            }
            finish(false)
            rounds = [(loop: Double, phase: Double)](repeating: (0, 0), count: runs.count)
            if let brush {
                for index in runs.indices {
                    let drawn = handDrawn(Self.smoothed(runs[index], closed: closed[index], spacing: brushSpacing), closed: closed[index],
                                          size: size, width: Double(style.width), brush: brush)
                    runs[index] = drawn.points
                    closed[index] = drawn.closed
                    rounds[index] = (drawn.loop, 0)
                }
                let spans = runs.map { run in zip(run, run.dropFirst()).reduce(0.0) { $0 + Double(hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)) } }
                let total = spans.reduce(0, +)
                instance.strokeCache = StrokeCache(points: pointsText, size: size, strokeWidth: style.width, brush: brush,
                                                   spacing: brushSpacing, runs: runs, closed: closed, rounds: rounds, spans: spans, total: total)
                if from > 0 || to < 1 {
                    var start = 0.0, kept: [[CGPoint]] = [], keptClosed: [Bool] = [], keptRounds: [(loop: Double, phase: Double)] = []
                    for index in runs.indices {
                        let piece = Self.cut(runs[index], from: from * total - start, to: to * total - start)
                        if piece.count > 1 {
                            kept.append(piece)
                            keptClosed.append(closed[index] && from <= 0 && to >= 1)
                            keptRounds.append((rounds[index].loop, max(0, from * total - start)))
                        }
                        start += spans[index]
                    }
                    runs = kept
                    closed = keptClosed
                    rounds = keptRounds
                }
            }
        }
        let first = scene.vertices.count
        for (index, run) in runs.enumerated() {
            let points = run
            let parent = points.map { $0.applying(toParent) }
            let layer = parent.map { $0.applying(world) }
            let loops = closed[index] && layer.count > 2
            let count = layer.count
            var normals: [CGPoint] = []
            normals.reserveCapacity(count)
            func normal(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                let dx = b.x - a.x, dy = b.y - a.y, length = max(1e-6, hypot(dx, dy))
                return CGPoint(x: -dy / length, y: dx / length)
            }
            for i in 0..<count {
                let before = i > 0 ? normal(layer[i - 1], layer[i]) : loops ? normal(layer[count - 2], layer[0]) : nil
                let after = i < count - 1 ? normal(layer[i], layer[i + 1]) : loops ? normal(layer[0], layer[1]) : nil
                guard let n1 = before ?? after, let n2 = after ?? before else { normals.append(.zero); continue }
                let sum = CGPoint(x: n1.x + n2.x, y: n1.y + n2.y), length = hypot(sum.x, sum.y)
                guard length > 1e-6 else { normals.append(n1); continue }
                let n = CGPoint(x: sum.x / length, y: sum.y / length)
                // A miter keeps the width through the bend, up to twice the reach.
                let miter = 1 / max(0.5, n.x * n1.x + n.y * n1.y)
                normals.append(CGPoint(x: n.x * miter, y: n.y * miter))
            }
            let shades = parent.map { ink * maskAlpha($0) }
            // Distances along the run in the shape's own points, so the pressure and the paint
            // stay fixed to the shape while the camera pans, zooms and turns.
            var lengths = [0.0]
            if brush != nil {
                for i in 1..<count { lengths.append(lengths[i - 1] + Double(hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y))) }
            }
            let runLength = max(1e-3, lengths.last ?? 0)
            // Signed curvature (1 / radius, positive toward +normal) at each point: on the inside
            // of a tight bend the strip may reach no further than the bend's centre, or it folds
            // over and throws out spikes.
            var bends = [Double](repeating: 0, count: brush == nil ? 0 : count)
            if brush != nil {
                for i in 0..<count {
                    let a = i > 0 ? i - 1 : loops ? count - 2 : -1
                    let c = i < count - 1 ? i + 1 : loops ? 1 : -1
                    guard a >= 0, c >= 0 else { continue }
                    let d1x = Double(layer[i].x - layer[a].x), d1y = Double(layer[i].y - layer[a].y)
                    let d2x = Double(layer[c].x - layer[i].x), d2y = Double(layer[c].y - layer[i].y)
                    let l1 = hypot(d1x, d1y), l2 = hypot(d2x, d2y)
                    guard l1 > 1e-6, l2 > 1e-6 else { continue }
                    bends[i] = (d1x * d2y - d1y * d2x) / (l1 * l2) / (0.5 * (l1 + l2))
                }
            }
            func vertex(_ i: Int, _ side: Double) -> SkinGPUVertex {
                let p = layer[i], n = normals[i]
                if let brush {
                    // A painted stroke along the shape's own line: the hand sways a little and
                    // slowly, presses and eases, lands a little blunt and lifts off into a tip
                    // whose hairs split dry. Everything is measured in the shape's own points.
                    let halfWidth = Double(half), blur = Double(sigma)
                    let localWidth: Double = max(1e-3, Double(style.width))
                    let t: Double = lengths[i] / runLength
                    let along: Double = lengths[i] / localWidth
                    let salt: Double = brush.seed + Double(index) * 3.7
                    let land: Double = 0.55 + 0.45 * SkinCometPath.smooth(lengths[i] / (0.7 * localWidth))
                    let tail: Double = min(1, max(0, (runLength - lengths[i]) / ((1.4 + 0.8 * hash(salt, 41)) * localWidth)))
                    let lift: Double = land * pow(tail, 0.65) * (1 - 0.25 * SkinCometPath.smooth((t - 0.6) / 0.4))
                    // Round a closed outline the pressure and the sway repeat, so the stretch that
                    // runs past the start lies exactly on it.
                    let cycle = rounds[index]
                    func wave(_ length: Double, _ salt: Double) -> Double {
                        cycle.loop > 0 ? loopNoise(lengths[i] + cycle.phase, loop: cycle.loop, wave: length, salt: salt)
                            : noise(lengths[i] / length, salt)
                    }
                    let press: Double = (1 + (0.15 + 0.3 * brush.wobble) * (2 * wave(max(40, 3 * localWidth), salt) - 1)) * lift
                    let width: Double = max(0.05, halfWidth * press)
                    let sway: Double = Double(scale) * min(0.45 * localWidth, 5) * brush.wobble
                    let shift: Double = sway * (2 * wave(70, salt + 17) - 1)
                    let out: Double = width + 3 * blur + 1.5 / max(0.5, Double(pixelsPerPoint))
                    var offset: Double = shift + out * side
                    let stretch: Double = max(1, Double(hypot(n.x, n.y)))
                    if bends[i] > 1e-6 { offset = min(offset, 0.9 / bends[i] / stretch) }
                    if bends[i] < -1e-6 { offset = max(offset, 0.9 / bends[i] / stretch) }
                    let x = Double(p.x) + Double(n.x) * offset, y = Double(p.y) + Double(n.y) * offset
                    let need: Double = brush.dry * (0.1 + 0.8 * t) + 0.55 * (1 - tail)
                    return SkinGPUVertex(position: SIMD2(Float(x), Float(y)), edge: SIMD2(Float((offset - shift) / width), Float(2.5 * blur / width)),
                                         color: shades[i], blur: SIMD4(Float(salt), Float(along), Float(need), Float(brush.amount)))
                }
                return SkinGPUVertex(position: SIMD2(Float(p.x + n.x * reach * side), Float(p.y + n.y * reach * side)),
                                     edge: SIMD2(Float(reach * side), Float(half)), color: shades[i], blur: SIMD4(Float(sigma), 0, 0, 0))
            }
            for i in 0..<(count - 1) where shades[i].w > 0.001 || shades[i + 1].w > 0.001 {
                scene.vertices.append(contentsOf: [vertex(i, 1), vertex(i, -1), vertex(i + 1, 1), vertex(i, -1), vertex(i + 1, -1), vertex(i + 1, 1)])
            }
        }
        if scene.vertices.count > first { scene.items.append(.ribbons(first..<scene.vertices.count, additive: additive, motion: strokeMotion)) }
    }

    /// `SkinSceneComet`: the head flies in, circles the frame's centre and leaves, its tail the
    /// path it has just travelled; `rotation` turns the flight about the centre.
    private func comet(_ values: [String: SkinValue], place: Placement, instance: Instance, continuing: Bool, opacity: Double, additive: Bool,
                       into scene: inout SkinGPUScene) {
        let orbit = values["orbit"]?.listValue.map { $0.number() } ?? []
        let rx = max(1, orbit.first ?? 120), ry = max(1, orbit.count > 1 ? orbit[1] : rx * 0.62)
        let progress = values["progress"]?.number() ?? 0
        guard progress > 0, progress < 1 else { return }
        let start = (values["angle"]?.number() ?? 180) * .pi / 180
        let sweep = (values["sweep"]?.number() ?? 300) * .pi / 180
        let trail = min(0.6, max(0.01, values["trail"]?.number() ?? 0.12))
        let head = max(0.5, values["size"]?.number() ?? 3)
        let width = max(head, values["width"]?.number() ?? head)
        let seed = values["seed"]?.number() ?? 0
        let color = values["color"]?.colorValue
        // The comet's fade and arc follow the drawn path, as the Canvas renderer draws them.
        let alpha = SkinCometPath.smooth(progress / 0.1) * (1 - SkinCometPath.smooth((progress - 0.82) / 0.18)) * opacity
        guard alpha > 0.001 else { return }
        let centre = CGPoint(x: place.size.width / 2, y: place.size.height / 2)
        let turn = (values["rotation"]?.number() ?? 0) * .pi / 180
        let (c, s) = (cos(turn), sin(turn))
        func point(_ s0: Double) -> CGPoint {
            let t = min(1, max(0, s0))
            // The comet's fade and arc follow the drawn path, as the Canvas renderer draws them.
            let arrive = 1 - SkinCometPath.smooth(t / 0.34)
            let leave = SkinCometPath.smooth((t - 0.7) / 0.3)
            let wobble = 0.07 * sin(2 * .pi * (t * 1.4) + seed * 5.1)
            let rho = 1 + 1.7 * arrive * arrive + 1.3 * leave * leave + wobble
            let theta = start + sweep * t
            let x = rx * rho * cos(theta), y = ry * rho * sin(theta)
            return CGPoint(x: centre.x + x * c - y * s, y: centre.y + x * s + y * c)
        }
        let prevProgress = continuing ? instance.cometProgress : nil
        instance.cometProgress = progress
        instance.drawn = pass
        let rawDP: Double
        if let prev = prevProgress, progress >= prev, progress - prev < 0.45 {
            rawDP = progress - prev
        } else {
            rawDP = 0
        }
        // Integrate the comet's own flight strictly along its curved orbital path `point(s)` over
        // the shutter span `[p0, progress]`, instead of dragging the curved arc rigidly along a
        // straight head-tangent chord. Camera/orbit-frame translation (`place.velocity`) is applied
        // separately as rigid world motion blur.
        let shutterDP = motion > 0 ? min(progress, max(0, rawDP * motion)) : 0
        let p0 = progress - shutterDP
        // Measure the instantaneous tail's parameter span after the `maxLength` cap so the curved
        // shutter integral matches the exact visible comet length.
        let maxLength = 1.2 * max(rx, ry)
        let instTail = max(0, progress - trail)
        let instTimes = (0...36).map { instTail + (progress - instTail) * Double($0) / 36 }
        let instPoints = instTimes.map { point($0) }
        var instLengths = [0.0]
        for index in instPoints.indices.dropFirst() {
            instLengths.append(instLengths[index - 1] + hypot(instPoints[index].x - instPoints[index - 1].x, instPoints[index].y - instPoints[index - 1].y))
        }
        var trimmedTail = instTail
        if let full = instLengths.last, full > maxLength, let index = instLengths.firstIndex(where: { $0 >= full - maxLength }), index > 0 {
            let t = (full - maxLength - instLengths[index - 1]) / max(0.0001, instLengths[index] - instLengths[index - 1])
            trimmedTail = instTimes[index - 1] + (instTimes[index] - instTimes[index - 1]) * t
        }
        let visibleTrail = max(1e-4, progress - trimmedTail)
        let sweptStart = max(0, p0 - visibleTrail)
        let steps = max(60, min(140, Int(ceil(60 * (progress - sweptStart) / max(1e-3, visibleTrail)))))
        let times = (0...steps).map { sweptStart + (progress - sweptStart) * Double($0) / Double(steps) }
        let points = times.map { point($0) }
        guard let front = points.last else { return }
        let headPoint = place.point(front)
        let worldTravel = place.velocity
        // Exact closed-form shutter integral of `u^exponent` along the curved orbit `[p0, progress]`.
        func curvedProfile(exponent p: Double) -> [(shade: Double, uMid: Double)] {
            times.map { s in
                if shutterDP <= 1e-5 {
                    let u = max(0, min(1, (s - (progress - visibleTrail)) / visibleTrail))
                    return (pow(u, p), u)
                }
                let hMin = max(p0, s)
                let hMax = min(progress, s + visibleTrail)
                guard hMax > hMin else { return (0, 0) }
                let uLo = max(0, min(1, 1 - (hMax - s) / visibleTrail))
                let uHi = max(0, min(1, 1 - (hMin - s) / visibleTrail))
                var shade = (visibleTrail / (shutterDP * (p + 1))) * (pow(uHi, p + 1) - pow(uLo, p + 1))
                if p0 < 1e-4 {
                    let entry = visibleTrail * 0.08
                    if s < entry { shade *= SkinCometPath.smooth(s / max(1e-5, entry)) }
                }
                return (shade, 0.5 * (uLo + uHi))
            }
        }
        let wetTip = shutterDP <= 0.002 ? 1.0 : max(0, 1 - (shutterDP - 0.002) / 0.012)
        let first = scene.vertices.count
        if let brush = brushStyle(values) {
            // A painted comet: no solid head; the stroke itself ends in a wet round tip. The
            // flight's length turns each sample's time into a place along the stroke.
            var span = 0.0, last = point(0)
            for step in 1...48 {
                let next = point(Double(step) / 48)
                span += hypot(next.x - last.x, next.y - last.y)
                last = next
            }
            let (cometMotion, extraBlur) = ribbonMotion(travel: worldTravel, strokeWidth: width * 2 * place.scale)
            let profile = curvedProfile(exponent: 1.5)
            brushRibbon(points, along: times.map { $0 * span }, width: width, color: color, alpha: alpha, brush: brush, place: place,
                        extraBlur: extraBlur, profile: profile, wetTip: wetTip, into: &scene)
            if scene.vertices.count > first { scene.items.append(.ribbons(first..<scene.vertices.count, additive: additive, motion: cometMotion)) }
            return
        }
        let drawnWidth = min(width, head)
        let (cometMotion, extraBlur) = ribbonMotion(travel: worldTravel, strokeWidth: drawnWidth * 2 * place.scale)
        var profile = curvedProfile(exponent: 2.2)
        // For non-brush comets, fold the circular head's curved shutter sweep over `[p0, progress]`
        // into the ribbon itself so the head blurs along the curve instead of a straight chord.
        if shutterDP > 0.002 {
            var headArc = 0.0
            for index in points.indices.dropFirst() where times[index] >= p0 {
                headArc += Double(hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
            }
            let headShare = min(1, (2 * head) / max(1, headArc)) * (1 - wetTip)
            for index in times.indices {
                let s = times[index]
                guard s >= p0, s <= progress else { continue }
                let edge = min((s - p0) / shutterDP, (progress - s) / shutterDP)
                let sweep = headShare * SkinCometPath.smooth(edge / 0.15)
                profile[index].shade = min(1, profile[index].shade + sweep)
                profile[index].uMid = max(profile[index].uMid, min(1, 0.85 + 0.15 * sweep))
            }
        }
        ribbon(points, width: drawnWidth, color: color, alpha: alpha, place: place, extraBlur: extraBlur, profile: profile, into: &scene)
        if scene.vertices.count > first { scene.items.append(.ribbons(first..<scene.vertices.count, additive: additive, motion: cometMotion)) }
        if wetTip > 0.02 {
            let dot = scene.dots.count
            scene.dots.append(SkinGPUDot(centre: headPoint, streak: SIMD2(Float(worldTravel.x), Float(worldTravel.y)), radius: Float(head * place.scale), soft: 0,
                                         color: premultiplied(color, alpha: alpha * wetTip)))
            scene.items.append(.dots(dot..<scene.dots.count, additive: additive))
        }
    }

    // MARK: Particles (the same motion as `SkinSceneParticles`)

    private func particles(_ values: [String: SkinValue], place: Placement, instance: Instance, continuing: Bool, opacity: Double, additive: Bool,
                           now: Double, data: SkinSceneData, usesLayerBlur: Bool, into scene: inout SkinGPUScene) {
        let size = place.size
        let sx = values["scrollX"]?.number() ?? 0, sy = values["scrollY"]?.number() ?? 0
        let curTime = data.time(at: now)
        let prevScroll = continuing ? instance.scroll : nil
        let prevTime = continuing ? instance.sampleTime : nil
        instance.scroll = CGPoint(x: sx, y: sy)
        instance.sampleTime = curTime
        instance.drawn = pass
        let scroll = (sx / max(1, size.width), sy / max(1, size.height))
        let scrollDelta = prevScroll.map { CGPoint(x: -(sx - $0.x) * place.scale, y: -(sy - $0.y) * place.scale) } ?? .zero
        let dt = prevTime.map { max(0, curTime - $0) } ?? 0
        let blur = (values["filter"].map { $0.type == .list ? $0.listValue : [$0] } ?? []).first { $0[member: "type"].textValue == "motionBlur" }
        let legacyStreak = SIMD2(Float(blur?[member: "x"].number() ?? 0), Float(blur?[member: "y"].number() ?? 0)) * Float(place.scale)
        let firstDot = scene.dots.count, firstVertex = scene.vertices.count
        var ribbonMotionState = SkinGPURibbonMotion()
        if let lifetime = values["lifetime"]?.numberValue, lifetime > 0 {
            ribbonMotionState = emit(values, lifetime: lifetime, place: place, opacity: opacity, scroll: scroll, scrollDelta: scrollDelta, dt: dt,
                                     legacyStreak: legacyStreak, usesLayerBlur: usesLayerBlur, now: now, data: data, into: &scene)
        } else {
            let count = max(1, min(1024, values["count"]?.integer(80) ?? 80))
            let speed = values["speed"]?.number(0.1) ?? 0.1
            let time = curTime * speed
            let color = values["color"]?.colorValue
            let radius = values["size"]?.number(2) ?? 2
            let seed = values["seed"]?.number() ?? 0
            let soft = max(0, values["soft"]?.number() ?? 0)
            scene.dots.reserveCapacity(scene.dots.count + count)
            for index in 0..<count {
                let n = Double(index) + seed
                let rate = 0.2 + fract(sin(n * 127.1 + 4) * 43758.5453)
                let drift = fract(sin(n * 311.7 + 7) * 96321.912 + time * rate)
                let x = fract(sin(n * 127.1 + 4) * 43758.5453 - scroll.0)
                let y = fract(drift + scroll.1)
                let centre = place.point(CGPoint(x: x * size.width + radius, y: (1 - y) * size.height + radius))
                let dotStreak: SIMD2<Float>
                if usesLayerBlur {
                    let dyDrift = -dt * speed * rate * size.height * place.scale
                    let own = vectorTravel(CGPoint(x: scrollDelta.x, y: scrollDelta.y + dyDrift))
                    dotStreak = travelStreak(SIMD2(Float(own.x), Float(own.y)), at: centre)
                } else {
                    dotStreak = travelStreak(legacyStreak, at: centre)
                }
                scene.dots.append(SkinGPUDot(centre: centre, streak: dotStreak, radius: Float(radius * place.scale),
                                             soft: Float(soft * place.scale), color: premultiplied(color, alpha: (0.2 + x * 0.7) * opacity)))
            }
        }
        if scene.vertices.count > firstVertex { scene.items.append(.ribbons(firstVertex..<scene.vertices.count, additive: additive, motion: ribbonMotionState)) }
        if scene.dots.count > firstDot { scene.items.append(.dots(firstDot..<scene.dots.count, additive: additive)) }
    }

    private func emit(_ values: [String: SkinValue], lifetime: Double, place: Placement, opacity: Double, scroll: (Double, Double),
                      scrollDelta: CGPoint, dt: Double, legacyStreak: SIMD2<Float>, usesLayerBlur: Bool,
                      now: Double, data: SkinSceneData, into scene: inout SkinGPUScene) -> SkinGPURibbonMotion {
        let size = place.size
        let count = max(1, min(512, values["count"]?.integer(12) ?? 12))
        let time = data.time(at: now)
        let colors = (values["colors"]?.listValue ?? []).compactMap(\.colorValue)
        let palette: [OKLCHColor?] = colors.isEmpty ? [values["color"]?.colorValue] : colors
        let radius = values["size"]?.number(2) ?? 2
        let seed = values["seed"]?.number() ?? 0
        let angle = (values["angle"]?.number(-90) ?? -90) * .pi / 180
        let spread = (values["spread"]?.number(20) ?? 20) * .pi / 180
        let speed = values["speed"]?.number(120) ?? 120
        let trail = max(0, values["trail"]?.number() ?? 0)
        let turbulence = max(0, values["turbulence"]?.number() ?? 0)
        let wander = max(0.01, values["wander"]?.number() ?? 0.65)
        let curve = values["curve"]?.number() ?? 0
        let brush = trail > 0 ? brushStyle(values) : nil
        // A painted tail's half width at the size `size` names; each particle scales it with its head.
        let brushWidth = values["width"]?.numberValue ?? radius * 3
        let scrollTravel = usesLayerBlur ? vectorTravel(scrollDelta) : .zero
        let ribbonTravel = CGPoint(x: scrollTravel.x + place.velocity.x, y: scrollTravel.y + place.velocity.y)
        let (sparkRibbonMotion, sparkExtraBlur) = ribbonMotion(travel: ribbonTravel, strokeWidth: max(radius * 2, brush != nil ? brushWidth * 2 : 0) * place.scale)
        for index in 0..<count {
            let n = Double(index) + seed * 101
            let local = time / lifetime + hash(n, 1)
            let cycle = floor(local), t = local - cycle
            let key = n + cycle * 7.13
            let x0 = fract(hash(key, 2) - scroll.0) * size.width, y0 = fract(hash(key, 3) - scroll.1) * size.height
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
            let alpha = sin(.pi * t) * opacity
            let color = palette[Int(hash(n, 6) * Double(palette.count)) % palette.count]
            let dot = radius * (0.6 + 0.8 * hash(n, 7))
            let headRadius = max(dot, 1.2)
            if trail > 0, t > 0, alpha > 0.001 {
                let tailTime = max(0, t - trail * (0.7 + 0.6 * hash(key, 12)) / lifetime)
                let times = (0...28).map { tailTime + (t - tailTime) * Double($0) / 28 }
                let points = times.map { point($0) }
                if var brush {
                    // Painted: the stroke ends in its own wet tip, so no solid head is drawn.
                    brush.seed += key
                    brushRibbon(points, along: times.map { velocity * $0 * lifetime }, width: brushWidth * dot / max(radius, 1e-4),
                                color: color, alpha: alpha, brush: brush, place: place, extraBlur: sparkExtraBlur, into: &scene)
                    continue
                }
                ribbon(points, width: headRadius, color: color, alpha: alpha, place: place, extraBlur: sparkExtraBlur, into: &scene)
            }
            guard alpha > 0.001 else { continue }
            let headPoint = place.point(head)
            let dotStreak: SIMD2<Float>
            if usesLayerBlur {
                var flight = CGPoint.zero
                if dt > 0, t > 0 {
                    let prev = point(max(0, t - dt / lifetime))
                    flight = CGPoint(x: (head.x - prev.x) * place.scale, y: (head.y - prev.y) * place.scale)
                }
                let own = vectorTravel(CGPoint(x: scrollDelta.x + flight.x, y: scrollDelta.y + flight.y))
                dotStreak = travelStreak(SIMD2(Float(own.x), Float(own.y)), at: headPoint)
            } else {
                dotStreak = travelStreak(legacyStreak, at: headPoint)
            }
            scene.dots.append(SkinGPUDot(centre: headPoint, streak: dotStreak, radius: Float(headRadius * place.scale), soft: 0,
                                         color: premultiplied(color, alpha: alpha)))
        }
        return sparkRibbonMotion
    }

    /// The tapered tail of `SkinCometPath`: it widens from nothing to `width` and fades in by
    /// the share of its length, as the Canvas path's gradient does.
    private func ribbon(_ points: [CGPoint], width: Double, color: OKLCHColor?, alpha: Double, place: Placement, extraBlur: Double = 0,
                        profile: [(shade: Double, uMid: Double)]? = nil, into scene: inout SkinGPUScene) {
        var lengths = [0.0]
        for index in points.indices.dropFirst() {
            lengths.append(lengths[index - 1] + hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
        }
        let total = lengths.last ?? 0
        guard total > 1, points.count > 2 else { return }
        let ink = premultiplied(color)
        let soften = extraBlur > 0.05
        let localBlur = soften ? extraBlur / max(place.scale, 1e-3) : 0
        let usesProfile = profile?.count == points.count
        var left: [SkinGPUVertex] = [], right: [SkinGPUVertex] = []
        for index in points.indices {
            let a = points[max(0, index - 1)], b = points[min(points.count - 1, index + 1)]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = max(0.0001, hypot(dx, dy))
            let u = lengths[index] / total
            let uShape = usesProfile ? max(0, min(1, profile![index].uMid)) : u
            let shadeShare = usesProfile ? max(0, profile![index].shade) : pow(u, 2.2)
            let half = width * pow(uShape, 1.6)
            let reach = soften ? half + 3 * localBlur + 1.0 : half
            let shade = ink * Float(alpha * shadeShare)
            let nx = -dy / length * reach, ny = dx / length * reach
            if soften {
                let halfLayer = Float(half * place.scale), reachLayer = Float(reach * place.scale), blurLayer = Float(extraBlur)
                left.append(SkinGPUVertex(position: place.point(CGPoint(x: points[index].x + nx, y: points[index].y + ny)),
                                          edge: SIMD2(reachLayer, halfLayer), color: shade, blur: SIMD4(blurLayer, 0, 0, 0)))
                right.append(SkinGPUVertex(position: place.point(CGPoint(x: points[index].x - nx, y: points[index].y - ny)),
                                           edge: SIMD2(-reachLayer, halfLayer), color: shade, blur: SIMD4(blurLayer, 0, 0, 0)))
            } else {
                left.append(SkinGPUVertex(position: place.point(CGPoint(x: points[index].x + nx, y: points[index].y + ny)), color: shade))
                right.append(SkinGPUVertex(position: place.point(CGPoint(x: points[index].x - nx, y: points[index].y - ny)), color: shade))
            }
        }
        for index in 0..<(points.count - 1) {
            scene.vertices.append(contentsOf: [left[index], right[index], left[index + 1], right[index], right[index + 1], left[index + 1]])
        }
    }

    private func hash(_ n: Double, _ salt: Double) -> Double { fract(sin(n * 127.1 + salt * 311.7) * 43758.5453) }
    private func fract(_ value: Double) -> Double { value - floor(value) }

    func premultiplied(_ color: OKLCHColor?, alpha: Double = 1) -> SIMD4<Float> {
        guard let color = color?.nsColor.usingColorSpace(.displayP3) else { return .zero }
        let a = Float(color.alphaComponent * alpha)
        return SIMD4(Float(color.redComponent) * a, Float(color.greenComponent) * a, Float(color.blueComponent) * a, a)
    }
}

/// Sizes stay non-negative; `signed` positions may lie left of or above the parent.
func skinDimension(_ value: SkinValue, horizontal: Bool, signed: Bool, viewport: CGSize, parent: CGSize) -> CGFloat? {
    let floor = signed ? -Double.infinity : 0
    if let number = value.numberValue { return CGFloat(max(floor, number)) }
    let text = value.textValue
    let units: [(String, Double)] = [("vmin", min(viewport.width, viewport.height)), ("vmax", max(viewport.width, viewport.height)),
                                     ("vw", viewport.width), ("vh", viewport.height), ("%", horizontal ? parent.width : parent.height)]
    for (suffix, base) in units where text.hasSuffix(suffix) {
        if let number = Double(text.dropLast(suffix.count)) { return CGFloat(max(floor, base * number / 100)) }
    }
    return nil
}

// MARK: - Metal

@MainActor
final class SkinGPURenderer {
    static let shared = SkinGPURenderer()

    let device: MTLDevice
    let atlas: SkinGPUGlyphAtlas
    private let queue: MTLCommandQueue
    private struct SurfacePipelines {
        let quad: [MTLRenderPipelineState]
        let dots: [MTLRenderPipelineState]
        let ribbons: [MTLRenderPipelineState]
        let glyphs: [MTLRenderPipelineState]
        let fogComposite: [MTLRenderPipelineState]
        /// A package shader's frame placed like a quad, normal and additive.
        let shader: [MTLRenderPipelineState]
        let bloomComposite: MTLRenderPipelineState
        let bokehComposite: MTLRenderPipelineState
        let heat: MTLRenderPipelineState
        let lens: MTLRenderPipelineState
        let edgeBlur: MTLRenderPipelineState
        let edgeHalfDown: MTLRenderPipelineState
        let edgeMerge: MTLRenderPipelineState
    }

    /// Cache key for sharing one `heatField` turbulence pass across layers in the same frame.
    private struct HeatFieldKey: Equatable {
        var origin: SIMD2<Float>
        var extent: SIMD2<Float>
        var distortion: Float
        var size: Float
        var detail: Float
        var boil: Float
        var rise: Float
        var blur: Float
        var patchSize: Float
        var coverage: Float
        var softness: Float
        var change: Float
        var front: Float
        var blurRise: Float
        var fieldWidth: Int
        var fieldHeight: Int

        init(_ pass: SkinGPUHeatPass, field: MTLTexture) {
            origin = pass.origin; extent = pass.extent; distortion = pass.distortion; size = pass.size
            detail = pass.detail; boil = pass.boil; rise = pass.rise; blur = pass.blur
            patchSize = pass.patchSize; coverage = pass.coverage; softness = pass.softness
            change = pass.change; front = pass.front; blurRise = pass.blurRise
            fieldWidth = field.width; fieldHeight = field.height
        }
    }

    private let standardSurface: SurfacePipelines
    private let gradedSurface: SurfacePipelines
    private let hdrSurface: SurfacePipelines
    private let present: MTLRenderPipelineState
    /// The last pass with a `lut` filter's colour lookup before the grain.
    private let presentGraded: MTLRenderPipelineState
    private let presentHDR: MTLRenderPipelineState
    private let presentGradedHDR: MTLRenderPipelineState
    /// The same last pass blended over what a shared canvas already holds: plain and graded, for
    /// each drawable format.
    private let presentOver: SkinGPUPresenter.Pipelines
    /// Single-pass multi-layer composite for shared GPU canvases (up to 4 layers).
    private let composite: MTLRenderPipelineState
    private let compositeHDR: MTLRenderPipelineState
    /// 1×1×1 placeholder 3D texture bound for ungraded slots in `skinGPUCompositeFragment`.
    private let dummyLUT: MTLTexture
    /// Last rendered `heatField` turbulence texture, reused by sibling layers with identical params.
    private var lastHeatFieldKey: HeatFieldKey?
    private weak var lastHeatFieldTexture: MTLTexture?
    private let emit: MTLRenderPipelineState
    private let bloomDown: MTLRenderPipelineState
    private let bloomUp: MTLRenderPipelineState
    private let bokehSource: MTLRenderPipelineState
    private let bokehGather: MTLRenderPipelineState
    /// The `heat` turbulence, into its own small texture.
    private let heatField: MTLRenderPipelineState
    private let heatHalve: MTLRenderPipelineState
    private let heatDown: MTLRenderPipelineState
    /// A fog into its own half-resolution surface, and that surface back onto the layer's with
    /// the fog's own blend (normal, additive).
    private let fogPass: MTLRenderPipelineState
    /// The `bokeh` source and gather from the app's optional runtime library, used in place of
    /// the default ones when the app carries them.
    private let runtimeBokeh: (source: MTLRenderPipelineState, gather: MTLRenderPipelineState)?
    /// Trilinear and clamped to the edge, for the defocus's mip taps.
    private let levelSampler: MTLSamplerState
    private let sampler: MTLSamplerState
    private let glyphSampler: MTLSamplerState
    private let bloomSampler: MTLSamplerState
    static let drawableFormat = MTLPixelFormat.bgra8Unorm
    // Preserve the dark ramps before the LUT stretches them, with the same SDR clamping.
    static let gradedSurfaceFormat = MTLPixelFormat.rgba16Unorm
    /// The bloom's surfaces hold light brighter than white.
    static let bloomFormat = MTLPixelFormat.rgba16Float
    /// Extended dynamic range surface and drawable format when HDR is active.
    nonisolated static let hdrFormat = MTLPixelFormat.rgba16Float
    /// Conservative linear headroom cap so fullscreen lyric bloom glows cleanly without glare.
    static let maxHDRLinearHeadroom: Double = 2.5

    /// Converts a linear EDR headroom multiplier into extended Display P3 encoded space.
    static func encodedHeadroom(linear: Double) -> Float {
        guard linear > 1.001 else { return 1 }
        return Float(1.055 * pow(linear, 1.0 / 2.4) - 0.055)
    }

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else {
            Log.error("render: gpu is unavailable: no Metal device or library", category: .background)
            return nil
        }
        /// `keep` blends as source plus destination times the blend colour, for the bloom's
        /// climb up its pyramid.
        func pipeline(_ vertex: String, _ fragment: String, additive: Bool?, format: MTLPixelFormat = Self.drawableFormat,
                      keep: Bool = false) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = format
            if keep {
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .one
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationRGBBlendFactor = .blendColor
                attachment.destinationAlphaBlendFactor = .blendAlpha
            } else if let additive {
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .one
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
                // Keep coverage alpha bounded in [0, 1] on float surfaces while RGB adds freely.
                attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            do { return try device.makeRenderPipelineState(descriptor: descriptor) }
            catch { Log.error("render: gpu pipeline \(fragment) failed: \(error.localizedDescription)", category: .background); return nil }
        }
        func surfacePipelines(_ format: MTLPixelFormat) -> SurfacePipelines? {
            let modes = [false, true]
            let quad = modes.compactMap { pipeline("skinGPUQuadVertex", "skinGPUQuadFragment", additive: $0, format: format) }
            let dots = modes.compactMap { pipeline("skinGPUDotVertex", "skinGPUDotFragment", additive: $0, format: format) }
            let ribbons = modes.compactMap { pipeline("skinGPURibbonVertex", "skinGPURibbonFragment", additive: $0, format: format) }
            let glyphs = modes.compactMap { pipeline("skinGPUGlyphVertex", "skinGPUGlyphFragment", additive: $0, format: format) }
            let fog = modes.compactMap { pipeline("skinGPUPresentVertex", "skinGPUFogCompositeFragment", additive: $0, format: format) }
            let shader = modes.compactMap { pipeline("skinGPUQuadVertex", "skinGPUShaderFragment", additive: $0, format: format) }
            guard quad.count == 2, dots.count == 2, ribbons.count == 2, glyphs.count == 2, fog.count == 2, shader.count == 2,
                  let bloom = pipeline("skinGPUPresentVertex", "skinGPUBloomCompositeFragment", additive: true, format: format),
                  let bokeh = pipeline("skinGPUPresentVertex", "skinGPUBokehCompositeFragment", additive: nil, format: format),
                  let heat = pipeline("skinGPUPresentVertex", "skinGPUHeatFragment", additive: nil, format: format),
                  let lens = pipeline("skinGPUPresentVertex", "skinGPULensFragment", additive: nil, format: format),
                  let edgeBlur = pipeline("skinGPUPresentVertex", "skinGPUEdgeBlurFragment", additive: nil, format: format),
                  let edgeHalfDown = pipeline("skinGPUPresentVertex", "skinGPUEdgeHalfDownFragment", additive: nil, format: format),
                  let edgeMerge = pipeline("skinGPUPresentVertex", "skinGPUEdgeMergeFragment", additive: nil, format: format)
            else { return nil }
            return SurfacePipelines(quad: quad, dots: dots, ribbons: ribbons, glyphs: glyphs, fogComposite: fog, shader: shader,
                                    bloomComposite: bloom, bokehComposite: bokeh, heat: heat, lens: lens, edgeBlur: edgeBlur,
                                    edgeHalfDown: edgeHalfDown, edgeMerge: edgeMerge)
        }
        guard let standardSurface = surfacePipelines(Self.drawableFormat),
              let gradedSurface = surfacePipelines(Self.gradedSurfaceFormat),
              let hdrSurface = surfacePipelines(Self.hdrFormat),
              let fogPass = pipeline("skinGPUQuadVertex", "skinGPUQuadFragment", additive: nil, format: Self.bloomFormat) else { return nil }
        self.standardSurface = standardSurface
        self.gradedSurface = gradedSurface
        self.hdrSurface = hdrSurface
        self.fogPass = fogPass
        let descriptor = MTLSamplerDescriptor()
        descriptor.minFilter = .linear; descriptor.magFilter = .linear
        descriptor.sAddressMode = .clampToEdge; descriptor.tAddressMode = .clampToEdge
        let masks = MTLSamplerDescriptor()
        masks.minFilter = .linear; masks.magFilter = .linear; masks.mipFilter = .linear
        masks.sAddressMode = .clampToZero; masks.tAddressMode = .clampToZero
        // Light past the surface's edge is none, so a glyph at the edge never smears its rim outwards.
        let light = MTLSamplerDescriptor()
        light.minFilter = .linear; light.magFilter = .linear
        light.sAddressMode = .clampToZero; light.tAddressMode = .clampToZero
        let levels = MTLSamplerDescriptor()
        levels.minFilter = .linear; levels.magFilter = .linear; levels.mipFilter = .linear
        levels.sAddressMode = .clampToEdge; levels.tAddressMode = .clampToEdge
        guard let bokehSource = pipeline("skinGPUPresentVertex", "skinGPUBokehSourceFragment", additive: nil, format: Self.bloomFormat),
              let bokehGather = pipeline("skinGPUPresentVertex", "skinGPUBokehGatherFragment", additive: nil, format: Self.bloomFormat),
              let heatField = pipeline("skinGPUPresentVertex", "skinGPUHeatFieldFragment", additive: nil, format: Self.bloomFormat),
              let heatHalve = pipeline("skinGPUPresentVertex", "skinGPUHeatHalveFragment", additive: nil, format: Self.bloomFormat),
              let heatDown = pipeline("skinGPUPresentVertex", "skinGPUHeatDownFragment", additive: nil, format: Self.bloomFormat),
              let levelSampler = device.makeSamplerState(descriptor: levels) else { return nil }
        self.bokehSource = bokehSource; self.bokehGather = bokehGather
        self.heatField = heatField; self.heatHalve = heatHalve; self.heatDown = heatDown
        self.levelSampler = levelSampler
        runtimeBokeh = Self.runtimeBokeh(device: device, vertex: library.makeFunction(name: "skinGPUPresentVertex"))
        guard let present = pipeline("skinGPUPresentVertex", "skinGPUPresentFragment", additive: nil),
              let presentGraded = pipeline("skinGPUPresentVertex", "skinGPUPresentGradedFragment", additive: nil),
              let presentHDR = pipeline("skinGPUPresentVertex", "skinGPUPresentFragment", additive: nil, format: Self.hdrFormat),
              let presentGradedHDR = pipeline("skinGPUPresentVertex", "skinGPUPresentGradedFragment", additive: nil, format: Self.hdrFormat),
              let over = pipeline("skinGPUPresentVertex", "skinGPUPresentFragment", additive: false),
              let overGraded = pipeline("skinGPUPresentVertex", "skinGPUPresentGradedFragment", additive: false),
              let overHDR = pipeline("skinGPUPresentVertex", "skinGPUPresentFragment", additive: false, format: Self.hdrFormat),
              let overGradedHDR = pipeline("skinGPUPresentVertex", "skinGPUPresentGradedFragment", additive: false, format: Self.hdrFormat),
              let composite = pipeline("skinGPUPresentVertex", "skinGPUCompositeFragment", additive: nil),
              let compositeHDR = pipeline("skinGPUPresentVertex", "skinGPUCompositeFragment", additive: nil, format: Self.hdrFormat),
              let emit = pipeline("skinGPUGlyphVertex", "skinGPUGlyphFragment", additive: true, format: Self.bloomFormat),
              let bloomDown = pipeline("skinGPUPresentVertex", "skinGPUBloomDownFragment", additive: nil, format: Self.bloomFormat),
              let bloomUp = pipeline("skinGPUPresentVertex", "skinGPUBloomUpFragment", additive: nil, format: Self.bloomFormat, keep: true),
              let sampler = device.makeSamplerState(descriptor: descriptor), let glyphSampler = device.makeSamplerState(descriptor: masks),
              let bloomSampler = device.makeSamplerState(descriptor: light) else { return nil }
        let dummyDesc = MTLTextureDescriptor()
        dummyDesc.textureType = .type3D
        dummyDesc.pixelFormat = .rgba16Float
        dummyDesc.width = 1; dummyDesc.height = 1; dummyDesc.depth = 1
        dummyDesc.usage = [.shaderRead]
        dummyDesc.storageMode = .shared
        guard let dummyLUT = device.makeTexture(descriptor: dummyDesc) else { return nil }
        self.device = device; self.queue = queue; self.atlas = SkinGPUGlyphAtlas(device: device)
        self.present = present; self.presentGraded = presentGraded
        self.presentHDR = presentHDR; self.presentGradedHDR = presentGradedHDR
        presentOver = .init(plain: over, graded: overGraded, hdrPlain: overHDR, hdrGraded: overGradedHDR)
        self.composite = composite; self.compositeHDR = compositeHDR; self.dummyLUT = dummyLUT
        self.emit = emit; self.bloomDown = bloomDown; self.bloomUp = bloomUp
        self.sampler = sampler; self.glyphSampler = glyphSampler; self.bloomSampler = bloomSampler
    }

    /// The runtime library's `bokeh` passes: the source writes the weighted light and the plain
    /// coverage side by side, and the gather reads both.
    private static func runtimeBokeh(device: MTLDevice, vertex: MTLFunction?)
        -> (source: MTLRenderPipelineState, gather: MTLRenderPipelineState)? {
        guard let vertex, let library = BokehTransitionMetalContext.runtimeLibrary(device: device),
              let sourceFunction = library.makeFunction(name: "skinLensSourceFragment"),
              let gatherFunction = library.makeFunction(name: "skinLensGatherFragment") else { return nil }
        let source = MTLRenderPipelineDescriptor()
        source.vertexFunction = vertex
        source.fragmentFunction = sourceFunction
        source.colorAttachments[0].pixelFormat = bloomFormat
        source.colorAttachments[1].pixelFormat = .r16Float
        let gather = MTLRenderPipelineDescriptor()
        gather.vertexFunction = vertex
        gather.fragmentFunction = gatherFunction
        gather.colorAttachments[0].pixelFormat = bloomFormat
        do {
            return (try device.makeRenderPipelineState(descriptor: source), try device.makeRenderPipelineState(descriptor: gather))
        } catch {
            Log.warning("skin bokeh runtime passes unavailable: \(error.localizedDescription)", category: .background)
            return nil
        }
    }

    /// The bloom's depth for a light reaching `reach` surface pixels, as a whole level count and
    /// how far it has crossed toward one more: each level is a Gaussian about twice as wide as
    /// the last, starting at the half-resolution emission. Rounding to whole levels made the
    /// halo jump a whole octave whenever the reach crossed a half step (a glyph lighting up a
    /// little larger, the camera pushing in); the crossing now blends over the middle half of
    /// the step, and outside it the halo is the rounded depth's exactly.
    static func bloomDepth(reach: Double) -> (levels: Int, next: Double) {
        let depth = min(8, max(2, log2(max(8, reach)) - 2))
        let lower = Int(depth.rounded(.down))
        let x = min(1, max(0, (depth - Double(lower) - 0.25) / 0.5))
        return (lower, x * x * (3 - 2 * x))
    }

    /// The pyramid levels a light reaching `reach` surface pixels needs, its blend into the next
    /// level included.
    static func bloomLevels(reach: Double) -> Int {
        let depth = bloomDepth(reach: reach)
        return depth.levels + (depth.next > 0 ? 1 : 0)
    }

    /// The pyramid's surfaces: the emission at half the surface's size, then each level half the
    /// one before, down to a few pixels.
    func bloomTextures(width: Int, height: Int, levels: Int, reusing old: [MTLTexture]) -> [MTLTexture] {
        var result: [MTLTexture] = []
        var w = max(1, width / 2), h = max(1, height / 2)
        for index in 0...levels {
            if index > 0 && (w < 2 || h < 2) { break }
            if index < old.count, old[index].width == w, old[index].height == h {
                result.append(old[index])
            } else {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.bloomFormat, width: w, height: h, mipmapped: false)
                descriptor.usage = [.renderTarget, .shaderRead]
                descriptor.storageMode = .private
                guard let texture = device.makeTexture(descriptor: descriptor) else { break }
                result.append(texture)
            }
            w = max(1, w / 2); h = max(1, h / 2)
        }
        return result
    }

    /// The surface lifted into linear scene light with its levels, spread over the lens's
    /// aperture on the level the disc is read from, then mixed over the sharp surface into `target`.
    private func defocus(_ bokeh: SkinGPUBokehFrame, targets bokehTargets: SkinGPUBokehTargets, from source: MTLTexture,
                         into target: MTLTexture, composite: MTLRenderPipelineState, buffer: MTLCommandBuffer) {
        let sourceTexture = bokehTargets.source, blurred = bokehTargets.blurred
        let surfaceWidth = Double(source.width)
        let toSource = Double(sourceTexture.width) / max(1, surfaceWidth)
        let radius = bokeh.radius * toSource
        // Below about one source texel the blur cannot show the radius, so the sharp surface
        // carries the frame there. The weight depends on the radius alone: the same radius looks
        // the same on the way out and on the way back.
        let texel = 1 / max(toSource, 1e-3)
        let t = min(1, max(0, (bokeh.radius - 0.35 * texel) / (1.25 * texel)))
        let weight = t * t * (3 - 2 * t)
        let levels = sourceTexture.mipmapLevelCount
        let plan = SkinBokehAperture.plan(radius: radius, levels: levels)
        var post = SkinGPUBokehPost(sourceSize: SIMD2(Float(sourceTexture.width), Float(sourceTexture.height)),
                                    surfaceSize: SIMD2(Float(source.width), Float(source.height)),
                                    radius: Float(radius), weight: Float(weight), breathing: Float(bokeh.breathing),
                                    lift: Float(0.85 * bokeh.glow), lod: Float(plan.lod), taps: Float(plan.taps),
                                    blurLevel: Float(plan.blurLevel))
        if runtimeBokeh != nil {
            // The runtime gather keeps highlights by weight, so the composite folds nothing back.
            let rings = SkinBokehAperture.rings(radius: radius, levels: levels)
            post.lift = 0
            post.lod = Float(rings.lod)
            post.blurLevel = Float(rings.blurLevel)
            post.rings = Float(rings.rings)
            post.importance = Float(exp2(6 * bokeh.glow))
            post.threshold = Float(bokeh.threshold)
            post.swirl = Float(0.9 * bokeh.swirl)
            post.squash = Float(0.55 * bokeh.swirl)
        }
        func pass(_ texture: MTLTexture, _ state: MTLRenderPipelineState, _ inputs: [MTLTexture?], samplers: [MTLSamplerState],
                  level: Int = 0, also: MTLTexture? = nil) {
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = texture
            descriptor.colorAttachments[0].level = level
            descriptor.colorAttachments[0].loadAction = .dontCare
            descriptor.colorAttachments[0].storeAction = .store
            if let also {
                descriptor.colorAttachments[1].texture = also
                descriptor.colorAttachments[1].loadAction = .dontCare
                descriptor.colorAttachments[1].storeAction = .store
            }
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            encoder.setRenderPipelineState(state)
            encoder.setFragmentBytes(&post, length: MemoryLayout<SkinGPUBokehPost>.stride, index: 0)
            for (index, input) in inputs.enumerated() { encoder.setFragmentTexture(input, index: index) }
            for (index, sampler) in samplers.enumerated() { encoder.setFragmentSamplerState(sampler, index: index) }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        if weight > 0, let runtimeBokeh {
            let coverage = bokehTargets.coverage
            pass(sourceTexture, runtimeBokeh.source, [source], samplers: [sampler], also: coverage)
            if let blit = buffer.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: sourceTexture)
                blit.generateMipmaps(for: coverage)
                blit.endEncoding()
            }
            pass(blurred, runtimeBokeh.gather, [sourceTexture, coverage], samplers: [levelSampler], level: Int(post.blurLevel))
        } else if weight > 0 {
            pass(sourceTexture, bokehSource, [source], samplers: [sampler])
            if let blit = buffer.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: sourceTexture)
                blit.endEncoding()
            }
            pass(blurred, bokehGather, [sourceTexture], samplers: [levelSampler], level: plan.blurLevel)
        }
        pass(target, composite, [source, blurred], samplers: [sampler, levelSampler])
    }

    /// The surface bent and blurred by hot air into `target`: the turbulence first, then the
    /// pyramid levels this frame's widest blur reads, then the one pass over the surface.
    private func shimmer(_ heat: SkinGPUHeatPass, targets heatTargets: SkinGPUHeatTargets, from source: MTLTexture, into target: MTLTexture,
                         composite: MTLRenderPipelineState, buffer: MTLCommandBuffer) {
        var uniforms = heat
        func pass(_ texture: MTLTexture, _ state: MTLRenderPipelineState, _ inputs: [MTLTexture], level: Int = 0) {
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = texture
            descriptor.colorAttachments[0].level = level
            descriptor.colorAttachments[0].loadAction = .dontCare
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            encoder.setRenderPipelineState(state)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SkinGPUHeatPass>.stride, index: 0)
            for (index, input) in inputs.enumerated() { encoder.setFragmentTexture(input, index: index) }
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        let fieldKey = HeatFieldKey(heat, field: heatTargets.field)
        let fieldTexture: MTLTexture
        if lastHeatFieldKey == fieldKey, let cached = lastHeatFieldTexture {
            fieldTexture = cached
        } else {
            pass(heatTargets.field, heatField, [])
            lastHeatFieldKey = fieldKey
            lastHeatFieldTexture = heatTargets.field
            fieldTexture = heatTargets.field
        }
        for level in 0..<min(heatTargets.levels.count, Int(heat.levels)) {
            if level == 0 {
                pass(heatTargets.pyramid, heatHalve, [source])
            } else {
                pass(heatTargets.pyramid, heatDown, [heatTargets.levels[level - 1]], level: level)
            }
        }
        pass(target, composite, [source, fieldTexture, heatTargets.pyramid])
    }

    /// Offscreen textures the passes run through, each the size of the surface.
    struct Targets {
        var surface: MTLTexture
        var scratch: [MTLTexture]
        /// The bloom's pyramid, empty when nothing glows.
        var bloom: [MTLTexture] = []
        /// One half-resolution surface per fog, in scene order; a fog without one draws in place.
        var fog: [MTLTexture] = []
        /// Two half-resolution textures for `edgeBlur` when blur reach ≥ 6 surface pixels.
        var edgeBlurHalf: [MTLTexture] = []
    }

    /// Fogs are drawn at half the surface's width and height. Their finest grain spans tens of
    /// points, so the quarter of the work looks the same once filtered back up, and their three
    /// layers of noise per pixel are most of a backdrop's cost.
    static func fogCount(_ scene: SkinGPUScene) -> Int {
        scene.items.reduce(0) { count, item in
            if case .quad(let quad, _, _) = item, quad.kind == 2 { return count + 1 }
            return count
        }
    }

    /// Each package shader's frame for this pass, by program. They draw in a command buffer of
    /// their own, committed ahead of the surface's on the same queue, so its GPU time is theirs
    /// alone and a slow shader is stopped by its own budget, never the layer's other passes. A
    /// program whose last frames are still on the GPU places its last frame again.
    private func shaders(_ scene: SkinGPUScene) -> [ObjectIdentifier: MTLTexture] {
        var frames: [ObjectIdentifier: MTLTexture] = [:]
        var drawn: [SkinShaderProgram] = []
        guard scene.items.contains(where: { if case .shader = $0 { true } else { false } }),
              let buffer = queue.makeCommandBuffer() else { return frames }
        for item in scene.items {
            guard case .shader(let program, _, let pixels, _) = item, frames[ObjectIdentifier(program)] == nil else { continue }
            let ready = program.canDraw
            guard let texture = program.frame(into: buffer, size: pixels) else { continue }
            frames[ObjectIdentifier(program)] = texture
            if ready { drawn.append(program); program.began() }
        }
        let programs = drawn
        buffer.addCompletedHandler { buffer in
            let message = buffer.error?.localizedDescription
            let seconds = buffer.gpuEndTime - buffer.gpuStartTime
            Task { @MainActor in for program in programs { program.finished(seconds: seconds, error: message) } }
        }
        buffer.commit()
        return frames
    }

    func fogTextures(width: Int, height: Int, count: Int, reusing old: [MTLTexture]) -> [MTLTexture] {
        let w = max(1, (width + 1) / 2), h = max(1, (height + 1) / 2)
        return (0..<count).compactMap { index in
            if index < old.count, old[index].width == w, old[index].height == h { return old[index] }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.bloomFormat, width: w, height: h, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
    }

    /// Lit glyphs into the pyramid's base, down the pyramid and back up with equal weight per
    /// octave (the widest two lifted by `haze`), then the light onto the surface. Each colour
    /// group runs in turn through the same textures.
    private func bloom(_ scene: SkinGPUScene, _ group: SkinGPUScene.Bloom, frame: SkinGPUFrame, levels pyramid: [MTLTexture],
                       surface: MTLTexture, composite: MTLRenderPipelineState, encodedHeadroom: Float, buffer: MTLCommandBuffer) {
        guard pyramid.count >= 2 else { return }
        var frame = frame
        func pass(_ target: MTLTexture, load: Bool) -> MTLRenderCommandEncoder? {
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = target
            descriptor.colorAttachments[0].loadAction = load ? .load : .clear
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            descriptor.colorAttachments[0].storeAction = .store
            return buffer.makeRenderCommandEncoder(descriptor: descriptor)
        }
        func filter(_ encoder: MTLRenderCommandEncoder, _ state: MTLRenderPipelineState, source: MTLTexture, tint: SIMD3<Float>, ceiling: Float = 1) {
            var uniforms = SkinGPUBloomPass(texel: SIMD2(1 / Float(source.width), 1 / Float(source.height)), pad: SIMD2(ceiling, 0), tint: SIMD4(tint, 1))
            encoder.setRenderPipelineState(state)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SkinGPUBloomPass>.stride, index: 0)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(bloomSampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        guard let encoder = pass(pyramid[0], load: false) else { return }
        encoder.setRenderPipelineState(emit)
        encoder.setVertexBytes(&frame, length: MemoryLayout<SkinGPUFrame>.stride, index: 0)
        encoder.setFragmentSamplerState(glyphSampler, index: 0)
        for item in group.emitters {
            guard case .glyph(var glyph, let texture, _) = item else { continue }
            encoder.setVertexBytes(&glyph, length: MemoryLayout<SkinGPUGlyph>.stride, index: 1)
            encoder.setFragmentBytes(&glyph, length: MemoryLayout<SkinGPUGlyph>.stride, index: 1)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        let top = pyramid.count - 1
        for level in 1...top {
            guard let encoder = pass(pyramid[level], load: false) else { return }
            filter(encoder, bloomDown, source: pyramid[level - 1], tint: SIMD3(repeating: 1))
        }
        let tints = Self.bloomTints(levels: top, depth: Self.bloomDepth(reach: scene.bloomReach * Double(frame.pointScale)),
                                    haze: scene.bloomHaze, color: group.color, saturation: group.saturation)
        for level in stride(from: top - 1, through: 0, by: -1) {
            guard let encoder = pass(pyramid[level], load: true) else { return }
            let keep = tints.weights[level]
            encoder.setBlendColor(red: keep.x, green: keep.y, blue: keep.z, alpha: 1)
            filter(encoder, bloomUp, source: pyramid[level + 1], tint: level + 1 == top ? tints.weights[top] : SIMD3(repeating: 1))
        }
        guard let encoder = pass(surface, load: true) else { return }
        filter(encoder, composite, source: pyramid[0], tint: SIMD3(repeating: 1 / tints.total), ceiling: encodedHeadroom)
    }

    /// Each octave's weight and colour. Equal weight per octave is the inverse-square law; the
    /// three finest are lighter, so the glyph's own edge stays crisp, and the two widest are
    /// lifted by `haze` into a broad veil. The colour runs from the glow's own at the glyph to
    /// its falloff tone at the widest octave, each scaled to unit luminance so only the weights
    /// set brightness. `total` divides the sum: every octave carries the emission's whole energy,
    /// so a wider light spreads it instead of brightening.
    static func bloomTints(levels top: Int, haze: Double, color: OKLCHColor?, saturation: Double) -> (weights: [SIMD3<Float>], total: Float) {
        let near: [Double] = [0.15, 0.55, 0.85]
        let base = color.map { OKColor.OKLCH(l: CGFloat($0.lightness), c: CGFloat($0.chroma), h: CGFloat($0.hue ?? 0)) }
        var weights: [SIMD3<Float>] = []
        var total = 0.0
        for level in 0...top {
            let weight = level < near.count && level < top - 1 ? near[level] : (level >= top - 1 ? 1 + max(0, haze) : 1)
            total += weight
            var rgb = SIMD3<Float>(repeating: 1)
            if let base, color?.hue != nil {
                let tone = PerceptualToneLadder.glowFalloffTone(base, t: CGFloat(level) / CGFloat(max(1, top)), saturation: CGFloat(saturation))
                let resolved = ColorRenderingAdapter.resolve(OKLCHColor(tone), target: .linearDisplayP3)
                let luminance = 0.2290 * resolved.red + 0.6917 * resolved.green + 0.0793 * resolved.blue
                if luminance > 1e-4 {
                    rgb = SIMD3(Float(resolved.red / luminance), Float(resolved.green / luminance), Float(resolved.blue / luminance))
                }
            }
            weights.append(rgb * Float(weight))
        }
        return (weights, Float(max(1e-3, total)))
    }

    /// The weights for a pyramid of `top` levels whose light sits `depth.next` of the way from
    /// `depth.levels` to one level more. The climb up the pyramid is linear in the weights, so
    /// mixing the two settings' normalised weights draws exactly the mix of the two halos.
    static func bloomTints(levels top: Int, depth: (levels: Int, next: Double), haze: Double, color: OKLCHColor?,
                           saturation: Double) -> (weights: [SIMD3<Float>], total: Float) {
        let lower = depth.levels
        guard depth.next > 0, lower >= 1, top == lower + 1 else {
            return bloomTints(levels: top, haze: haze, color: color, saturation: saturation)
        }
        let a = bloomTints(levels: lower, haze: haze, color: color, saturation: saturation)
        let b = bloomTints(levels: top, haze: haze, color: color, saturation: saturation)
        let t = Float(depth.next)
        let weights = (0...top).map { level -> SIMD3<Float> in
            (level < a.weights.count ? a.weights[level] / a.total * (1 - t) : .zero) + b.weights[level] / b.total * t
        }
        return (weights, 1)
    }

    /// A presenter for one layer, on this renderer's command queue so its passes run after the
    /// frame they finish.
    func makePresenter() -> SkinGPUPresenter {
        SkinGPUPresenter(queue: queue, single: .init(plain: present, graded: presentGraded, hdrPlain: presentHDR, hdrGraded: presentGradedHDR),
                         over: presentOver, composite: composite, compositeHDR: compositeHDR, dummyLUT: dummyLUT, sampler: sampler)
    }

    /// A transparent Display P3 layer for a surface or a shared canvas.
    static func makeMetalLayer() -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = shared?.device
        layer.pixelFormat = drawableFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        layer.framebufferOnly = true
        layer.isOpaque = false
        // A third drawable lets the window server hold one a frame longer without this layer
        // missing a frame.
        layer.maximumDrawableCount = 3
        return layer
    }

    /// The scene into `targets.surface`; the heat, the defocus, the lens and its edge blur at that
    /// resolution. Returns the finished surface, which a `SkinGPUPresenter` scales up to the
    /// drawable with grain. `completed` receives the frame's GPU time.
    func draw(_ scene: SkinGPUScene, frame: SkinGPUFrame, lens: SkinGPULens?, targets: Targets,
              bokeh: (frame: SkinGPUBokehFrame, targets: SkinGPUBokehTargets)? = nil,
              heat: (frame: SkinGPUHeatPass, targets: SkinGPUHeatTargets)? = nil,
              encodedHeadroom: Float = 1,
              completed: (@Sendable (Double) -> Void)? = nil) -> MTLTexture? {
        guard let buffer = queue.makeCommandBuffer() else { return nil }
        let fresh = atlas.takePending()
        if !fresh.isEmpty, let blit = buffer.makeBlitCommandEncoder() {
            for texture in fresh { blit.generateMipmaps(for: texture) }
            blit.endEncoding()
        }
        let pipelines: SurfacePipelines = switch targets.surface.pixelFormat {
        case Self.hdrFormat: hdrSurface
        case Self.gradedSurfaceFormat: gradedSurface
        default: standardSurface
        }
        let shaderFrames = shaders(scene)
        var frame = frame
        // Each fog into its half-resolution surface first; the clip space is the same at any size.
        var fogIndex = 0
        for item in scene.items {
            guard case .quad(var quad, let stops, _) = item, quad.kind == 2 else { continue }
            defer { fogIndex += 1 }
            guard fogIndex < targets.fog.count else { break }
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = targets.fog[fogIndex]
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { continue }
            encoder.setRenderPipelineState(fogPass)
            encoder.setVertexBytes(&frame, length: MemoryLayout<SkinGPUFrame>.stride, index: 0)
            encoder.setVertexBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
            encoder.setFragmentBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
            stops.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }
        fogIndex = 0
        var fogPost = SkinGPUPost(size: SIMD2(Float(targets.surface.width), Float(targets.surface.height)))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.surface
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        if let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setVertexBytes(&frame, length: MemoryLayout<SkinGPUFrame>.stride, index: 0)
            encoder.setFragmentSamplerState(glyphSampler, index: 0)
            let dotBuffer = scene.dots.isEmpty ? nil : device.makeBuffer(bytes: scene.dots, length: MemoryLayout<SkinGPUDot>.stride * scene.dots.count)
            let vertexBuffer = scene.vertices.isEmpty ? nil : device.makeBuffer(bytes: scene.vertices, length: MemoryLayout<SkinGPUVertex>.stride * scene.vertices.count)
            var current: MTLRenderPipelineState?
            func use(_ state: MTLRenderPipelineState) {
                if current !== state { encoder.setRenderPipelineState(state); current = state }
            }
            for item in scene.items {
                switch item {
                case .quad(let quad, _, let additive) where quad.kind == 2 && fogIndex < targets.fog.count:
                    use(pipelines.fogComposite[additive ? 1 : 0])
                    let vel = SIMD2(quad.velocity.x, quad.velocity.y)
                    fogPost.axis = vel / SIMD2(max(1, frame.size.x), max(1, frame.size.y))
                    fogPost.blur = hypot(vel.x, vel.y)
                    encoder.setFragmentBytes(&fogPost, length: MemoryLayout<SkinGPUPost>.stride, index: 0)
                    encoder.setFragmentTexture(targets.fog[fogIndex], index: 0)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    encoder.setFragmentSamplerState(glyphSampler, index: 0)
                    fogIndex += 1
                case .quad(var quad, let stops, let additive):
                    use(pipelines.quad[additive ? 1 : 0])
                    encoder.setVertexBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
                    encoder.setFragmentBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
                    stops.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                case .dots(let range, let additive):
                    guard let dotBuffer else { continue }
                    use(pipelines.dots[additive ? 1 : 0])
                    encoder.setVertexBuffer(dotBuffer, offset: range.lowerBound * MemoryLayout<SkinGPUDot>.stride, index: 1)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count)
                case .ribbons(let range, let additive, var ribbonMotion):
                    guard let vertexBuffer else { continue }
                    use(pipelines.ribbons[additive ? 1 : 0])
                    ribbonMotion.over = additive ? 0 : 1
                    encoder.setVertexBuffer(vertexBuffer, offset: range.lowerBound * MemoryLayout<SkinGPUVertex>.stride, index: 1)
                    encoder.setVertexBytes(&ribbonMotion, length: MemoryLayout<SkinGPURibbonMotion>.stride, index: 2)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: range.count, instanceCount: max(1, Int(ribbonMotion.copies)))
                case .shader(let program, var quad, _, let additive):
                    guard let texture = shaderFrames[ObjectIdentifier(program)] else { continue }
                    use(pipelines.shader[additive ? 1 : 0])
                    encoder.setVertexBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
                    encoder.setFragmentBytes(&quad, length: MemoryLayout<SkinGPUQuad>.stride, index: 1)
                    encoder.setFragmentTexture(texture, index: 0)
                    encoder.setFragmentSamplerState(sampler, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    encoder.setFragmentSamplerState(glyphSampler, index: 0)
                case .glyph(var glyph, let texture, let additive):
                    use(pipelines.glyphs[additive ? 1 : 0])
                    encoder.setVertexBytes(&glyph, length: MemoryLayout<SkinGPUGlyph>.stride, index: 1)
                    encoder.setFragmentBytes(&glyph, length: MemoryLayout<SkinGPUGlyph>.stride, index: 1)
                    encoder.setFragmentTexture(texture, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
            encoder.endEncoding()
        }
        for group in scene.blooms {
            bloom(scene, group, frame: frame, levels: targets.bloom, surface: targets.surface,
                  composite: pipelines.bloomComposite, encodedHeadroom: encodedHeadroom, buffer: buffer)
        }
        atlas.endFrame()
        var source = targets.surface
        let surfaceSize = SIMD2(Float(targets.surface.width), Float(targets.surface.height))
        // The lens measures surface pixels, whatever size the drawable is.
        let share = frame.pointScale
        // Keep the current texture on the renderer actor. Ping-pong without
        // building a temporary array or capturing mutable state in a predicate.
        @MainActor func nextTarget() -> MTLTexture? {
            if targets.surface !== source { return targets.surface }
            for candidate in targets.scratch where candidate !== source { return candidate }
            return nil
        }
        @MainActor func post(_ state: MTLRenderPipelineState, axis: SIMD2<Float> = SIMD2(1, 0)) {
            guard let target = nextTarget(), let lens else { return }
            var uniforms = SkinGPUPost(size: surfaceSize, distortion: Float(lens.distortion), chromatic: Float(lens.chromatic) * share,
                                       blur: Float(lens.blur) * share, start: Float(lens.start), axis: axis)
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = target
            descriptor.colorAttachments[0].loadAction = .dontCare
            descriptor.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            encoder.setRenderPipelineState(state)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SkinGPUPost>.stride, index: 0)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            source = target
        }
        // The air stands between the scene and the lens, so it comes before the lens's own passes.
        if let heat, let target = nextTarget() {
            shimmer(heat.frame, targets: heat.targets, from: source, into: target, composite: pipelines.heat, buffer: buffer)
            source = target
        }
        if let bokeh, let target = nextTarget() {
            defocus(bokeh.frame, targets: bokeh.targets, from: source, into: target,
                    composite: pipelines.bokehComposite, buffer: buffer)
            source = target
        }
        if let lens, !targets.scratch.isEmpty {
            if lens.bends { post(pipelines.lens) }
            if lens.blurs {
                let blurPixels = Float(lens.blur) * share
                if blurPixels >= 6.0, targets.edgeBlurHalf.count == 2, let mergedTarget = nextTarget() {
                    let halfA = targets.edgeBlurHalf[0], halfB = targets.edgeBlurHalf[1]
                    let halfSize = SIMD2(Float(halfA.width), Float(halfA.height))
                    @MainActor func encodePass(_ dst: MTLTexture, _ state: MTLRenderPipelineState, _ textures: [MTLTexture], _ uniforms: SkinGPUPost?) {
                        let descriptor = MTLRenderPassDescriptor()
                        descriptor.colorAttachments[0].texture = dst
                        descriptor.colorAttachments[0].loadAction = .dontCare
                        descriptor.colorAttachments[0].storeAction = .store
                        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
                        encoder.setRenderPipelineState(state)
                        if var u = uniforms { encoder.setFragmentBytes(&u, length: MemoryLayout<SkinGPUPost>.stride, index: 0) }
                        for (index, tex) in textures.enumerated() { encoder.setFragmentTexture(tex, index: index) }
                        encoder.setFragmentSamplerState(sampler, index: 0)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                        encoder.endEncoding()
                    }
                    encodePass(halfA, pipelines.edgeHalfDown, [source], nil)
                    let halfScale = halfSize.x / max(1, surfaceSize.x)
                    encodePass(halfB, pipelines.edgeBlur, [halfA],
                               SkinGPUPost(size: halfSize, blur: blurPixels * halfScale, start: Float(lens.start), axis: SIMD2(1, 0)))
                    encodePass(halfA, pipelines.edgeBlur, [halfB],
                               SkinGPUPost(size: halfSize, blur: blurPixels * halfScale, start: Float(lens.start), axis: SIMD2(0, 1)))
                    encodePass(mergedTarget, pipelines.edgeMerge, [source, halfA],
                               SkinGPUPost(size: surfaceSize, blur: blurPixels, start: Float(lens.start), axis: SIMD2(0, 1)))
                    source = mergedTarget
                } else {
                    post(pipelines.edgeBlur, axis: SIMD2(1, 0)); post(pipelines.edgeBlur, axis: SIMD2(0, 1))
                }
            }
        }
        if let completed {
            buffer.addCompletedHandler { buffer in completed(buffer.gpuEndTime - buffer.gpuStartTime) }
        }
        buffer.commit()
        return source
    }
}

/// A layer's last pass: waits for the layer's next drawable and scales the finished surface into
/// it with grain, on its own serial queue. A drawable the window server still holds then delays
/// only this layer's frame, never the main thread and the other layers and controls on it. Its
/// command buffers share the renderer's queue, so each runs after the frame it presents; while one
/// has not been committed yet, the layer skips its next frame instead of drawing over the surface
/// it is about to read.
nonisolated final class SkinGPUPresenter: @unchecked Sendable {
    /// The last pass without and with a colour lookup, for each drawable format.
    struct Pipelines {
        let plain: MTLRenderPipelineState
        let graded: MTLRenderPipelineState
        let hdrPlain: MTLRenderPipelineState
        let hdrGraded: MTLRenderPipelineState
    }

    struct CompositeLayer {
        var uvRect = SIMD4<Float>(0, 0, 1, 1)
        var params = SIMD4<Float>.zero
        var extra = SIMD4<Float>(1, 0, 0, 0)
    }

    struct CompositeUniforms {
        var layers: (CompositeLayer, CompositeLayer, CompositeLayer, CompositeLayer) = (.init(), .init(), .init(), .init())
        var count: Int32 = 0
        var ditherHeadroom: Float = 1
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private let queue: MTLCommandQueue
    private let single: Pipelines
    private let over: Pipelines
    private let composite: MTLRenderPipelineState
    private let compositeHDR: MTLRenderPipelineState
    private let dummyLUT: MTLTexture
    private let sampler: MTLSamplerState
    private let work = DispatchQueue(label: "kmgccc.skin.gpu.present", qos: .userInteractive)
    private let lock = NSLock()
    private var pending = false
    private var waits: [Double] = []

    init(queue: MTLCommandQueue, single: Pipelines, over: Pipelines, composite: MTLRenderPipelineState,
         compositeHDR: MTLRenderPipelineState, dummyLUT: MTLTexture, sampler: MTLSamplerState) {
        self.queue = queue; self.single = single; self.over = over
        self.composite = composite; self.compositeHDR = compositeHDR; self.dummyLUT = dummyLUT
        self.sampler = sampler
    }

    /// On the renderer's queue, so it runs after the frames already drawn.
    func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }

    /// Whether the previous frame is still waiting for its drawable.
    var isBusy: Bool { lock.withLock { pending } }

    /// Seconds each present since the last call waited for its drawable.
    func takeWaits() -> [Double] {
        lock.withLock { defer { waits.removeAll(keepingCapacity: true) }; return waits }
    }

    /// Scale the finished surface into the drawable, then apply its grade and grain.
    func present(_ frame: SkinGPUPresentation, to layer: CAMetalLayer) { present([frame], shared: false, to: layer) }

    /// Several layers' surfaces over each other, first at the bottom; none clears the drawable.
    func present(_ frames: [SkinGPUPresentation], to layer: CAMetalLayer) { present(frames, shared: true, to: layer) }

    private func present(_ frames: [SkinGPUPresentation], shared: Bool, to layer: CAMetalLayer) {
        lock.withLock { pending = true }
        nonisolated(unsafe) let layer = layer
        work.async { [self] in
            defer { lock.withLock { pending = false } }
            let start = CACurrentMediaTime()
            let drawable = layer.nextDrawable()
            let waited = CACurrentMediaTime() - start
            lock.withLock { waits.append(waited) }
            guard let drawable, let buffer = makeCommandBuffer() else { return }
            encode(frames, shared: shared, into: drawable.texture, buffer: buffer)
            buffer.present(drawable)
            buffer.commit()
        }
    }

    /// A frame with a `viewport` (a normalized `[0, 1]` sub-rect) fills only that part; what no
    /// frame covers is cleared transparent without shading.
    func encode(_ frames: [SkinGPUPresentation], shared: Bool, into target: MTLTexture, buffer: MTLCommandBuffer) {
        let dw = target.width, dh = target.height
        let isHDR = target.pixelFormat == SkinGPURenderer.hdrFormat
        // Fast path: composite 1..4 shared canvas layers in a single pass with one drawable write.
        if shared, (1...4).contains(frames.count), dw >= 1, dh >= 1 {
            let unionRect = frames.reduce(CGRect.null) { acc, frame in
                acc.union(frame.viewport ?? CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            let x0 = max(0, min(dw - 1, Int((Double(unionRect.minX) * Double(dw)).rounded())))
            let y0 = max(0, min(dh - 1, Int((Double(unionRect.minY) * Double(dh)).rounded())))
            let x1 = max(x0 + 1, min(dw, Int((Double(unionRect.maxX) * Double(dw)).rounded())))
            let y1 = max(y0 + 1, min(dh, Int((Double(unionRect.maxY) * Double(dh)).rounded())))
            let fullDrawable = x0 == 0 && y0 == 0 && x1 == dw && y1 == dh
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            if fullDrawable {
                pass.colorAttachments[0].loadAction = .dontCare
            } else {
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            }
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            defer { encoder.endEncoding() }
            encoder.setViewport(MTLViewport(originX: Double(x0), originY: Double(y0), width: Double(x1 - x0), height: Double(y1 - y0), znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            encoder.setRenderPipelineState(isHDR ? compositeHDR : composite)
            encoder.setFragmentSamplerState(sampler, index: 0)
            let vx0 = Double(x0) / Double(dw), vy0 = Double(y0) / Double(dh)
            let vw = max(1e-6, Double(x1 - x0) / Double(dw)), vh = max(1e-6, Double(y1 - y0) / Double(dh))
            func makeLayer(_ frame: SkinGPUPresentation) -> CompositeLayer {
                let r = frame.viewport ?? CGRect(x: 0, y: 0, width: 1, height: 1)
                let minX = (Double(r.minX) - vx0) / vw
                let minY = (Double(r.minY) - vy0) / vh
                let relW = max(1e-6, Double(r.width) / vw)
                let relH = max(1e-6, Double(r.height) / vh)
                let hasLUT = frame.lutAmount > 0 && frame.lut != nil
                return CompositeLayer(
                    uvRect: SIMD4(Float(minX), Float(minY), Float(1.0 / relW), Float(1.0 / relH)),
                    params: SIMD4(hasLUT ? min(1, frame.lutAmount) : 0, frame.grain, frame.time, frame.opacity),
                    extra: SIMD4(frame.encodedHeadroom, 0, 0, 0)
                )
            }
            var uniforms = CompositeUniforms(
                layers: (
                    makeLayer(frames[0]),
                    frames.count > 1 ? makeLayer(frames[1]) : .init(),
                    frames.count > 2 ? makeLayer(frames[2]) : .init(),
                    frames.count > 3 ? makeLayer(frames[3]) : .init()
                ),
                count: Int32(frames.count),
                ditherHeadroom: isHDR ? frames.map(\.encodedHeadroom).max() ?? 1 : 1
            )
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
            let fallbackSurface = frames[0].surface
            for i in 0..<4 {
                let frame = i < frames.count ? frames[i] : nil
                encoder.setFragmentTexture(frame?.surface ?? fallbackSurface, index: i)
                let lut = (frame.flatMap { $0.lutAmount > 0 ? $0.lut : nil }) ?? dummyLUT
                encoder.setFragmentTexture(lut, index: 4 + i)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        if shared || frames.first?.viewport != nil {
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        } else {
            pass.colorAttachments[0].loadAction = .dontCare
        }
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }
        let pipelines = shared ? over : single
        encoder.setFragmentSamplerState(sampler, index: 0)
        for frame in frames {
            var x0 = 0, y0 = 0, x1 = dw, y1 = dh
            if let rect = frame.viewport, dw >= 1, dh >= 1 {
                x0 = max(0, min(dw - 1, Int((Double(rect.minX) * Double(dw)).rounded())))
                y0 = max(0, min(dh - 1, Int((Double(rect.minY) * Double(dh)).rounded())))
                x1 = max(x0 + 1, min(dw, Int((Double(rect.maxX) * Double(dw)).rounded())))
                y1 = max(y0 + 1, min(dh, Int((Double(rect.maxY) * Double(dh)).rounded())))
            }
            encoder.setViewport(MTLViewport(originX: Double(x0), originY: Double(y0), width: Double(x1 - x0), height: Double(y1 - y0),
                                            znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            let lut = frame.lutAmount > 0 ? frame.lut : nil
            var uniforms = SkinGPUPost(size: SIMD2(Float(x1 - x0), Float(y1 - y0)), grain: frame.grain, time: frame.time,
                                       pointScale: frame.pointScale, lut: min(1, frame.lutAmount), headroom: frame.encodedHeadroom,
                                       opacity: frame.opacity)
            encoder.setRenderPipelineState(isHDR ? (lut == nil ? pipelines.hdrPlain : pipelines.hdrGraded)
                                                 : (lut == nil ? pipelines.plain : pipelines.graded))
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SkinGPUPost>.stride, index: 0)
            encoder.setFragmentTexture(frame.surface, index: 0)
            if let lut { encoder.setFragmentTexture(lut, index: 1) }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
}

/// One layer's finished surface and what the last pass still does to it.
nonisolated struct SkinGPUPresentation: @unchecked Sendable {
    var surface: MTLTexture
    var grain: Float = 0
    var time: Float = 0
    var pointScale: Float = 1
    var lut: MTLTexture?
    var lutAmount: Float = 0
    /// The part of the drawable it fills, normalized; nil fills all of it.
    var viewport: CGRect?
    var encodedHeadroom: Float = 1
    /// Whether the surface holds light brighter than white.
    var hdr = false
    /// How far an entrance has faded the layer in, on a shared canvas.
    var opacity: Float = 1
}

/// The surface: a Metal layer drawn on the display's own clock, at its full refresh rate, that
/// rests while nothing on it moves and wakes when an input it read changes.
final class SkinGPULayerNSView: NSView {
    let model = SkinGPULayerModel()
    private var link: CADisplayLink?
    private var surface: MTLTexture?
    private var scratch: [MTLTexture] = []
    private var edgeBlurHalf: [MTLTexture] = []
    private var bloomTextures: [MTLTexture] = []
    private var fogTextures: [MTLTexture] = []
    /// The `heat` filter's textures, held while the filter is on.
    private var heatTargets: SkinGPUHeatTargets?
    private var clearedEmpty = false
    /// The defocus's textures, held only from a focus hunt's first open frame to its end.
    private var bokehTargets: SkinGPUBokehTargets?
    private var bokehKeepUntil = 0.0
    private let bokehTiming = SkinGPUBokehTiming()
    private lazy var presenter = canvas == nil ? SkinGPURenderer.shared?.makePresenter() : nil
    /// The display time of the last frame drawn, nil while the surface rests.
    private var lastDrawn: CFTimeInterval?
    /// Quantized step-print bucket last drawn so multiple GPU layers step in lockstep.
    private var lastStepBucket: Int64?
    /// Monotonic sample timestamp last passed to the scene model.
    private var lastSampleNow: Double?
    /// Forces the next tick to draw immediately (resize, seek, pause, or frameRate change).
    private var immediateDraw = false
    private var lastSeekRevision: UInt64 = 0
    private var lastFrameRate = 0.0
    private var lastPlaying: Bool?
    private var lastHDR = false
    private var hdrActive = false
    /// Last active aperture rect drawn, so aperture transitions glide smoothly even during step-printing.
    private var lastDrawnAperture: CGRect?
    /// Whether the `lut` filter's lookup is still loading, so the surface draws until it is ready.
    private var lutPending = false
    /// Whether a tracking registration is still waiting for the inputs it read to change.
    private var observing = false
    /// Reusable per-frame shared let memo (for lets independent of node-local bindings).
    private let sharedMemo = SkinLetMemo()
    /// The canvas the layer shares with its neighbours; without one it presents its own drawable.
    private let canvas: SkinGPUCanvas?
    private var canvasOrder = 0
    /// On a shared canvas, the layer's latest finished frame; nil while it draws nothing.
    private(set) var presentation: SkinGPUPresentation?
    /// On a shared canvas, whether the latest frame stands until an input changes.
    private var resting = false
    private var metal: CAMetalLayer? { layer as? CAMetalLayer }

    init(slot: SkinGPUCanvasSlot? = nil) {
        canvas = slot?.canvas
        canvasOrder = slot?.order ?? 0
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func makeBackingLayer() -> CALayer {
        canvas == nil ? SkinGPURenderer.makeMetalLayer() : CALayer()
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate(); link = nil
        if let canvas {
            if window == nil { canvas.leave(self) } else { immediateDraw = true; resting = false; canvas.join(self, order: canvasOrder) }
            return
        }
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        let fastest = Float(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        self.link = link
        resize()
    }

    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); immediateDraw = true; resize(); wake() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); immediateDraw = true; resize(); wake() }

    private func resize() {
        let scale = window?.backingScaleFactor ?? 2
        metal?.contentsScale = scale
        // Keep the drawable tiny until SwiftUI hands over inputs; once mounted, `draw(at:)`
        // updates `drawableSize` right before `nextDrawable()` so resizing never flashes blank.
        if model.inputs == nil {
            metal?.drawableSize = CGSize(width: 1, height: 1)
        }
    }

    /// The drawable's share of the backing resolution: the surface's own, so a scene drawn at a
    /// lower `resolution` does not also keep a full-size drawable, except that grain needs the
    /// render quality's full resolution to stay one fine grain per pixel. The scene itself stays
    /// at its resolution; only the last pass, which scales it up and adds the grain, is larger.
    static func drawableShare(_ inputs: SkinGPULayerInputs) -> Double {
        let quality = SkinRenderScale.factor(inputs.renderScale)
        let surface = SkinRenderScale.factor(inputs.resolution * quality)
        return inputs.grain > 0 ? max(surface, quality) : surface
    }

    /// Draws again from the next display frame; called when SwiftUI hands over new inputs.
    func wake() {
        resting = false
        link?.isPaused = false
        canvas?.wake()
    }

    /// The layer's place may move when an edited package reloads.
    func update(slot: SkinGPUCanvasSlot?) {
        guard let slot, let canvas, slot.order != canvasOrder else { return }
        canvasOrder = slot.order
        if window != nil { canvas.join(self, order: canvasOrder) }
    }

    func update(inputs: SkinGPULayerInputs) {
        let prev = model.inputs
        let seek = inputs.data.seekRevision
        let structuralChange = prev == nil
            || prev?.size != inputs.size
            || prev?.contentSize != inputs.contentSize
            || prev?.resolution != inputs.resolution
            || prev?.renderScale != inputs.renderScale
            || prev?.moves != inputs.moves
            || prev?.active != inputs.active
            || prev?.grain != inputs.grain
            || prev?.grainRate != inputs.grainRate
            || prev?.lens != inputs.lens
            || prev?.bokeh != inputs.bokeh
            || prev?.heat != inputs.heat
            || prev?.lut != inputs.lut
            || prev?.resources != inputs.resources
            || prev?.locals != inputs.locals
        if !inputs.playing || inputs.frameRate != lastFrameRate || seek != lastSeekRevision
            || inputs.playing != lastPlaying || inputs.hdr != lastHDR {
            immediateDraw = true
            if inputs.frameRate != lastFrameRate { lastStepBucket = nil }
            lastFrameRate = inputs.frameRate
            lastSeekRevision = seek
            lastPlaying = inputs.playing
            lastHDR = inputs.hdr
        }
        model.inputs = inputs
        if !resting || !observing || immediateDraw || structuralChange {
            wake()
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let step = advance(link) else { return }
        pace(link, drawn: step.drawn, waits: presenter?.takeWaits() ?? [])
        // A skipped frame is drawn on the next tick, even when nothing moves any more.
        if step.still && step.drawn && !lutPending { link.isPaused = true; lastDrawn = nil }
    }

    /// One display frame on a shared canvas: whether the layer has a new frame, and whether it
    /// needs no more until an input changes.
    func sharedStep(_ link: CADisplayLink, waits: [Double]) -> (drew: Bool, rests: Bool) {
        guard !resting else { return (false, true) }
        guard let step = advance(link) else { return (false, false) }
        pace(link, drawn: step.drawn, waits: waits)
        resting = step.still && step.drawn && !lutPending
        if resting { lastDrawn = nil }
        return (step.drawn, resting)
    }

    /// Draws the frame due at the link's next display time, or nil while a stepped frame rate
    /// holds the last one.
    private func advance(_ link: CADisplayLink) -> (drawn: Bool, still: Bool)? {
        let now = Date.timeIntervalSinceReferenceDate + (link.targetTimestamp - CACurrentMediaTime())
        var sampleNow = now
        var steppedBucket: Int64?
        if let inputs = model.inputs, inputs.frameRate > 0 {
            let maxFPS = Double(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
            let fps = inputs.frameRate
            if fps < maxFPS - 0.5 {
                let bucket = Int64(floor(now * fps))
                if inputs.data.seekRevision != lastSeekRevision {
                    lastSeekRevision = inputs.data.seekRevision
                    immediateDraw = true
                }
                var apertureMoving = false
                if inputs.node.properties["aperture"] != nil, bounds.width >= 1, bounds.height >= 1 {
                    let peek = model.aperture(at: now, bounds: bounds.size)
                    apertureMoving = inputs.data.sharedFollowers.hasActiveSprings
                        || lastDrawnAperture.map {
                            abs($0.minX - peek.minX) > 0.05 || abs($0.minY - peek.minY) > 0.05
                                || abs($0.width - peek.width) > 0.05 || abs($0.height - peek.height) > 0.05
                        } ?? true
                }
                if !immediateDraw, !apertureMoving, let lastStepBucket, bucket == lastStepBucket {
                    return nil
                }
                sampleNow = (immediateDraw || apertureMoving) ? now : Double(bucket) / fps
                steppedBucket = apertureMoving ? nil : bucket
            } else {
                lastStepBucket = nil
                immediateDraw = false
            }
        } else {
            lastStepBucket = nil
            immediateDraw = false
        }
        if let lastSampleNow, sampleNow < lastSampleNow { sampleNow = lastSampleNow }
        var still = false
        var drawn = true
        // Whatever the frame read wakes the surface when it changes, so it may rest in between.
        // A registration never fires while its inputs stay put, so only one is kept pending: a
        // fresh one per frame would pile up a registrar entry per frame on the scene it reads.
        if observing {
            drawn = draw(at: sampleNow)
            still = model.isStill()
        } else {
            withObservationTracking {
                drawn = draw(at: sampleNow)
                still = model.isStill()
            } onChange: { [weak self] in
                Task { @MainActor in
                    self?.observing = false
                    self?.wake()
                }
            }
            observing = true
        }
        if drawn {
            if let steppedBucket { lastStepBucket = steppedBucket }
            lastSampleNow = sampleNow
            immediateDraw = false
        }
        return (drawn, still)
    }

    /// Frame pacing for `skin.runtime`: frames that came later than one and a half display
    /// frames after the previous one, frames skipped while the last one waited for its
    /// drawable, and how long presents waited.
    private func pace(_ link: CADisplayLink, drawn: Bool, waits: [Double]) {
        guard let inputs = model.inputs else { return }
        let key = inputs.metricsID + "/" + inputs.node.id
        let displayInterval = max(1.0 / 240, link.targetTimestamp - link.timestamp)
        let interval = inputs.frameRate > 0 ? max(displayInterval, 1.0 / inputs.frameRate) : displayInterval
        var gap: Double?
        if drawn {
            if let lastDrawn { gap = link.timestamp - lastDrawn }
            lastDrawn = link.timestamp
        }
        SkinSceneRuntimeMetrics.shared.pace(key) { pacing in
            if drawn { pacing.frames &+= 1 } else { pacing.skipped &+= 1 }
            if let gap {
                pacing.worstGap = max(pacing.worstGap, gap)
                if gap > 1.5 * interval { pacing.late &+= 1 }
            }
            for wait in waits {
                pacing.waitTotal += wait
                pacing.worstWait = max(pacing.worstWait, wait)
                if wait > 0.004 { pacing.longWaits &+= 1 }
            }
        }
    }

    /// False when the frame was skipped because the previous one still waits for its drawable.
    private func draw(at now: Double) -> Bool {
        guard let renderer = SkinGPURenderer.shared, let inputs = model.inputs, bounds.width >= 1, bounds.height >= 1 else { return true }
        if presenter?.isBusy == true { return false }
        let scale = metal?.contentsScale ?? window?.backingScaleFactor ?? 2
        sharedMemo.reset()
        let rawAperture = model.aperture(at: now, bounds: bounds.size, sharedMemo: sharedMemo)
        let fullBounds = rawAperture.minX <= 0.25 && rawAperture.minY <= 0.25
            && abs(rawAperture.width - bounds.width) <= 0.5 && abs(rawAperture.height - bounds.height) <= 0.5
        let aperture = fullBounds ? CGRect(origin: .zero, size: bounds.size) : rawAperture
        let activeSize = aperture.size
        let share = SkinRenderScale.factor(inputs.resolution * SkinRenderScale.factor(inputs.renderScale))
        // Offscreen targets size strictly to the active aperture so cropped areas are never rendered.
        let width = max(1, Int((activeSize.width * scale * share).rounded())), height = max(1, Int((activeSize.height * scale * share).rounded()))
        let linearHeadroom: Double = inputs.hdr
            ? min(Double(ColorRenderingAdapter.visualizationHeadroom(for: window?.screen)), SkinGPURenderer.maxHDRLinearHeadroom)
            : 1.0
        let useHDR = linearHeadroom > 1.001
        let encodedHeadroom = SkinGPURenderer.encodedHeadroom(linear: linearHeadroom)
        if useHDR != hdrActive {
            hdrActive = useHDR
        }
        if let metal, metal.wantsExtendedDynamicRangeContent != useHDR {
            metal.pixelFormat = useHDR ? SkinGPURenderer.hdrFormat : SkinGPURenderer.drawableFormat
            metal.colorspace = CGColorSpace(name: useHDR ? CGColorSpace.extendedDisplayP3 : CGColorSpace.displayP3)
            metal.wantsExtendedDynamicRangeContent = useHDR
        }
        let surfaceFormat = useHDR
            ? SkinGPURenderer.hdrFormat
            : (inputs.lut == nil ? SkinGPURenderer.drawableFormat : SkinGPURenderer.gradedSurfaceFormat)
        let heat = inputs.moves && inputs.active ? inputs.heat : nil
        func target() -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: surfaceFormat, width: width, height: height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            return renderer.device.makeTexture(descriptor: descriptor)
        }
        if surface?.width != width || surface?.height != height || surface?.pixelFormat != surfaceFormat {
            surface = target()
            scratch = []
            edgeBlurHalf = []
        }
        if heat == nil { heatTargets = nil }
        if inputs.lens?.blurs != true { edgeBlurHalf = [] }
        if let metal {
            // The drawable holds the full layer's pixels (more only while there is grain) and stays
            // fixed-size across aperture transitions so `CAMetalLayer` never reallocates or flashes.
            let drawableShare = Self.drawableShare(inputs)
            let drawableWidth = max(1, Int((bounds.width * scale * drawableShare).rounded()))
            let drawableHeight = max(1, Int((bounds.height * scale * drawableShare).rounded()))
            if metal.drawableSize.width != CGFloat(drawableWidth) || metal.drawableSize.height != CGFloat(drawableHeight) {
                metal.drawableSize = CGSize(width: drawableWidth, height: drawableHeight)
                DebugUIHooks.record("gpu-layer surface=\(width)x\(height) drawable=\(drawableWidth)x\(drawableHeight) bounds=\(Int(bounds.width))x\(Int(bounds.height)) scale=\(scale) share=\(share)")
            }
        }
        let bokeh = defocus(inputs, now: now, renderer: renderer, width: width, height: height, activeWidth: activeSize.width)
        // The heat, defocus and lens passes ping-pong between the surface and one more surface.
        if inputs.lens?.bends == true || inputs.lens?.blurs == true || bokehTargets != nil || heat != nil, scratch.isEmpty {
            scratch = [target()].compactMap { $0 }
        }
        if let lens = inputs.lens, lens.blurs, Double(lens.blur) * scale * share >= 6.0 {
            let hw = max(1, (width + 1) / 2), hh = max(1, (height + 1) / 2)
            if edgeBlurHalf.count != 2 || edgeBlurHalf[0].width != hw || edgeBlurHalf[0].height != hh || edgeBlurHalf[0].pixelFormat != surfaceFormat {
                let halfDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: surfaceFormat, width: hw, height: hh, mipmapped: false)
                halfDesc.usage = [.renderTarget, .shaderRead]
                halfDesc.storageMode = .private
                edgeBlurHalf = (0..<2).compactMap { _ in renderer.device.makeTexture(descriptor: halfDesc) }
            }
        } else if !edgeBlurHalf.isEmpty {
            edgeBlurHalf = []
        }
        let camera = inputs.camera?(now, sharedMemo)
        guard let surface, var frame = model.frame(at: now, size: activeSize, pointScale: scale, camera: camera) else { return true }
        frame.pointScale = Float(CGFloat(width) / max(1, activeSize.width))
        let scene = model.scene(at: now, size: activeSize, camera: camera, pixelsPerPoint: scale * share, sharedMemo: sharedMemo)
        lastDrawnAperture = aperture
        // An empty surface draws one clear frame and then hides, so the window server has
        // nothing of it to composite until something appears again.
        if canvas != nil {
            // Nothing of the layer goes on the canvas.
            if scene.items.isEmpty { presentation = nil; return true }
        } else if let metal, scene.items.isEmpty {
            if metal.isHidden { return true }
            if clearedEmpty { metal.isHidden = true; return true }
            clearedEmpty = true
        } else {
            clearedEmpty = false
            if let metal, metal.isHidden { metal.isHidden = false }
        }
        // The bloom's pyramid, sized to how far this frame's widest light reaches. Levels a
        // smaller light leaves unused stay allocated, so a light that grows again reuses them.
        var bloom: [MTLTexture] = []
        if !scene.blooms.isEmpty {
            let levels = SkinGPURenderer.bloomLevels(reach: scene.bloomReach * Double(frame.pointScale))
            bloomTextures = renderer.bloomTextures(width: width, height: height, levels: max(levels, bloomTextures.count - 1),
                                                   reusing: bloomTextures)
            bloom = Array(bloomTextures.prefix(levels + 1))
        }
        let fogs = SkinGPURenderer.fogCount(scene)
        if fogs != fogTextures.count || fogTextures.first.map({ $0.width != max(1, (width + 1) / 2) || $0.height != max(1, (height + 1) / 2) }) == true {
            fogTextures = renderer.fogTextures(width: width, height: height, count: fogs, reusing: fogTextures)
        }
        var completed: (@Sendable (Double) -> Void)?
        if bokeh != nil {
            let timing = bokehTiming
            completed = { seconds in Task { @MainActor in timing.record(seconds) } }
        }
        var air: (frame: SkinGPUHeatPass, targets: SkinGPUHeatTargets)?
        if let heat, !scene.items.isEmpty {
            let extent = SIMD2(Float(activeSize.width), Float(activeSize.height))
            if heatTargets?.fits(extent: extent, width: width, height: height) != true {
                heatTargets = SkinGPUHeatTargets(device: renderer.device, extent: extent, width: width, height: height)
            }
            if let heatTargets {
                air = (heat.pass(time: inputs.data.time(at: now), origin: SIMD2(Float(aperture.minX), Float(aperture.minY)),
                                 extent: extent, surface: SIMD2(Float(width), Float(height)),
                                 pyramidLevels: heatTargets.levels.count), heatTargets)
            }
        }
        guard let finished = renderer.draw(scene, frame: frame, lens: inputs.lens,
                                           targets: .init(surface: surface, scratch: scratch, bloom: bloom, fog: fogTextures, edgeBlurHalf: edgeBlurHalf),
                                           bokeh: bokeh, heat: air, encodedHeadroom: encodedHeadroom, completed: completed) else { return true }
        // A lookup still loading draws the frame ungraded and keeps the surface awake until it lands.
        let lutResource = inputs.lut?.resource
        let lut = lutResource.flatMap { SkinColorLUTLibrary.shared.lut(for: $0) }
        lutPending = lut == nil && (lutResource.map { SkinColorLUTLibrary.shared.isLoading($0) } ?? false)
        let presentViewport: CGRect? = fullBounds ? nil : CGRect(
            x: aperture.minX / bounds.width,
            y: aperture.minY / bounds.height,
            width: aperture.width / bounds.width,
            height: aperture.height / bounds.height
        )
        let output = SkinGPUPresentation(surface: finished, grain: frame.grain, time: frame.time, pointScale: frame.pointScale,
                                         lut: lut?.texture, lutAmount: Float(inputs.lut?.amount ?? 0), viewport: presentViewport,
                                         encodedHeadroom: encodedHeadroom, hdr: useHDR)
        if canvas != nil { presentation = output }
        else if let metal { presenter?.present(output, to: metal) }
        lastDrawnAperture = aperture
        SkinSceneRuntimeMetrics.shared.frame(inputs.metricsID, audioReaders: inputs.data.audioReaders.count)
        return true
    }

    /// This frame's defocus, when the layer's focus hunt is open. The textures are made two
    /// seconds before a hunt starts, so its first frame allocates nothing, and kept eight seconds
    /// after it ends, so hunts close together reuse them. Each hunt's GPU time is logged at its end.
    private func defocus(_ inputs: SkinGPULayerInputs, now: Double, renderer: SkinGPURenderer, width: Int,
                         height: Int, activeWidth: CGFloat) -> (frame: SkinGPUBokehFrame, targets: SkinGPUBokehTargets)? {
        let lyricsTime = inputs.data.clock.lyricsTime(at: now)
        guard inputs.moves, inputs.active, let bokeh = model.bokeh(lyricsTime: lyricsTime),
              bokeh.approaching(lyricsTime: lyricsTime, lead: 2) else {
            if bokehTiming.isOpen { bokehTiming.finish(refresh: Double(window?.screen?.maximumFramesPerSecond ?? 60)) }
            if bokehTargets != nil, now > bokehKeepUntil || !inputs.active {
                bokehTargets = nil
                if inputs.lens == nil, inputs.heat == nil { scratch = [] }
            }
            return nil
        }
        bokehKeepUntil = now + 8
        if bokehTargets?.fits(surfaceWidth: width, surfaceHeight: height, detail: bokeh.detail) != true {
            bokehTargets = SkinGPUBokehTargets(device: renderer.device, surfaceWidth: width, surfaceHeight: height, detail: bokeh.detail)
        }
        guard let bokehTargets else { return nil }
        let level = bokeh.level(lyricsTime: lyricsTime)
        guard level > 0.002 else { return nil }
        if !bokehTiming.isOpen {
            bokehTiming.begin("\(inputs.metricsID)/\(inputs.node.id) surface=\(width)x\(height) "
                              + "source=\(bokehTargets.source.width)x\(bokehTargets.source.height)")
        }
        let pixelsPerPoint = Double(width) / max(1.0, Double(activeWidth))
        return (SkinGPUBokehFrame(radius: bokeh.radius * level * pixelsPerPoint, breathing: bokeh.breathing * level, glow: bokeh.glow,
                                  threshold: bokeh.threshold, swirl: bokeh.swirl),
                bokehTargets)
    }
}

struct SkinGPULayerSurface: NSViewRepresentable {
    let inputs: SkinGPULayerInputs
    var slot: SkinGPUCanvasSlot?

    func makeNSView(context: Context) -> SkinGPULayerNSView {
        let view = SkinGPULayerNSView(slot: slot)
        view.update(inputs: inputs)
        return view
    }

    func updateNSView(_ view: SkinGPULayerNSView, context: Context) {
        view.update(slot: slot)
        view.update(inputs: inputs)
    }
}
