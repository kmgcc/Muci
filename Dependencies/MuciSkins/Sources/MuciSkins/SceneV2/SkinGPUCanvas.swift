import AppKit
import Metal
import MuciFoundation
import QuartzCore
import SwiftUI

/// Neighbouring `render: "gpu"` layers draw into one drawable.
///
/// Each layer keeps its own surface, camera, filters and clock; only the last pass is shared. It
/// places the finished surfaces over each other in scene order, so three full-window layers hold
/// one set of window-sized drawables instead of three, and the window server composites one layer.
/// The renderer decides which layers share while the scene compiles; a skin writes nothing for it.
@MainActor
final class SkinGPUCanvas {
    private struct Member {
        weak var view: SkinGPULayerNSView?
        var order: Int
    }

    /// What the last present drew, so a canvas whose layers all rest stays as it is.
    private struct Placed: Equatable {
        var rect: CGRect
        var opacity: Float
    }

    private var members: [Member] = []
    private let canvasView = SkinGPUCanvasView(frame: .zero)
    private let presenter = SkinGPURenderer.shared?.makePresenter()
    private var link: CADisplayLink?
    private weak var linkedWindow: NSWindow?
    private var placed: [Placed?] = []
    private var isBlank = true
    /// An entrance fades the layers from outside their surfaces, so the canvas keeps looking at
    /// them for this long after a layer arrives.
    private var settleUntil = 0.0
    private static let settleTime = 2.0

    var isBusy: Bool { presenter?.isBusy == true }

    func join(_ view: SkinGPULayerNSView, order: Int) {
        members.removeAll { $0.view == nil || $0.view === view }
        members.append(Member(view: view, order: order))
        members.sort { $0.order < $1.order }
        settleUntil = CACurrentMediaTime() + Self.settleTime
        host()
        wake()
    }

    func leave(_ view: SkinGPULayerNSView) {
        members.removeAll { $0.view == nil || $0.view === view }
        host()
        wake()
    }

    func wake() { link?.isPaused = false }

    /// The canvas sits in the lowest layer's view, so whatever lies below or above the group in the
    /// scene stays there.
    private func host() {
        guard let base = members.first?.view, let window = base.window else {
            link?.invalidate(); link = nil; linkedWindow = nil
            canvasView.removeFromSuperview()
            return
        }
        if canvasView.superview !== base {
            canvasView.removeFromSuperview()
            base.addSubview(canvasView)
            placed = []
        }
        guard link == nil || linkedWindow !== window else { return }
        link?.invalidate()
        let link = canvasView.displayLink(target: self, selector: #selector(tick(_:)))
        let fastest = Float(max(60, window.screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: fastest, preferred: fastest)
        link.add(to: .main, forMode: .common)
        self.link = link
        linkedWindow = window
    }

    @objc private func tick(_ link: CADisplayLink) {
        let views = members.compactMap(\.view)
        guard let base = views.first, let metal = canvasView.metal else { link.isPaused = true; return }
        // The presenter still reads the surfaces the layers would draw over.
        let waits = presenter?.takeWaits() ?? []
        guard !isBusy else { return }
        var changed = false
        var rests = true
        for view in views {
            let step = view.sharedStep(link, waits: view === base ? waits : [])
            changed = changed || step.drew
            rests = rests && step.rests
        }

        let rects = views.map { $0 === base ? base.bounds : $0.convert($0.bounds, to: base) }
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        var frames: [SkinGPUPresentation] = []
        var placement: [Placed?] = []
        for (view, rect) in zip(views, rects) {
            guard var frame = view.presentation else { placement.append(nil); continue }
            let opacity = Self.opacity(of: view, below: base)
            placement.append(Placed(rect: rect, opacity: opacity))
            guard opacity > 0.001 else { continue }
            frame.opacity = opacity
            let area = frame.viewport.map {
                CGRect(x: rect.minX + $0.minX * rect.width, y: rect.minY + $0.minY * rect.height,
                       width: $0.width * rect.width, height: $0.height * rect.height)
            } ?? rect
            frame.viewport = area == bounds ? nil : CGRect(x: (area.minX - bounds.minX) / bounds.width, y: (area.minY - bounds.minY) / bounds.height,
                                                           width: area.width / bounds.width, height: area.height / bounds.height)
            frames.append(frame)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if canvasView.frame != bounds { canvasView.frame = bounds; changed = true }
        let scale = base.window?.backingScaleFactor ?? 2
        if metal.contentsScale != scale { metal.contentsScale = scale }
        let hdr = frames.contains(where: \.hdr)
        let format = hdr ? SkinGPURenderer.hdrFormat : SkinGPURenderer.drawableFormat
        if metal.pixelFormat != format {
            metal.pixelFormat = format
            metal.colorspace = CGColorSpace(name: hdr ? CGColorSpace.extendedDisplayP3 : CGColorSpace.displayP3)
            metal.wantsExtendedDynamicRangeContent = hdr
            changed = true
        }
        // Sized by every layer of the group, shown or not, so one coming or going never
        // reallocates the drawables.
        let share = views.compactMap { $0.model.inputs.map(SkinGPULayerNSView.drawableShare) }.max() ?? 1
        let size = CGSize(width: max(1, (bounds.width * scale * share).rounded()), height: max(1, (bounds.height * scale * share).rounded()))
        if metal.drawableSize != size {
            metal.drawableSize = size
            changed = true
            DebugUIHooks.record("gpu-canvas layers=\(views.count) drawable=\(Int(size.width))x\(Int(size.height)) scale=\(scale) share=\(share)")
        }

        if changed || placement != placed {
            placed = placement
            if frames.isEmpty {
                // One clear frame, then nothing for the window server to composite.
                if isBlank { canvasView.isHidden = true }
                else { presenter?.present([], to: metal); isBlank = true }
            } else {
                canvasView.isHidden = false
                isBlank = false
                presenter?.present(frames, to: metal)
            }
        } else if frames.isEmpty, !canvasView.isHidden {
            canvasView.isHidden = true
        }
        if rests, CACurrentMediaTime() > settleUntil { link.isPaused = true }
    }

    /// The opacity a layer's own ancestors give it, up to the one it shares with the canvas: an
    /// entrance fades the view, and the canvas draws somewhere else.
    private static func opacity(of view: SkinGPULayerNSView, below base: SkinGPULayerNSView) -> Float {
        guard view !== base else { return 1 }
        var shared: Set<ObjectIdentifier> = []
        var layer = base.layer
        while let current = layer { shared.insert(ObjectIdentifier(current)); layer = current.superlayer }
        var opacity: Float = 1
        layer = view.layer
        while let current = layer, !shared.contains(ObjectIdentifier(current)) {
            if current.isHidden { return 0 }
            opacity *= (current.presentation() ?? current).opacity
            layer = current.superlayer
        }
        return opacity
    }
}

/// The one Metal layer a group of GPU layers draws into.
final class SkinGPUCanvasView: NSView {
    var metal: CAMetalLayer? { layer as? CAMetalLayer }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func makeBackingLayer() -> CALayer { SkinGPURenderer.makeMetalLayer() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A layer's place in the canvas it shares.
struct SkinGPUCanvasSlot {
    let canvas: SkinGPUCanvas
    let order: Int
    /// Set for a plain gradient or shape between two GPU layers: the size its frame is laid out in,
    /// which can be smaller than the surface it borrows from the layer below.
    var contentSize: CGSize?
}

/// Which children of a layer share a canvas, worked out once per compiled node.
struct SkinGPUCanvasPlan {
    public struct Entry {
        let group: Int
        let order: Int
        /// The node to draw: the child itself, or a GPU layer around a plain shape.
        let node: SkinCompiledSceneNode
        let wrapsShape: Bool
    }

    /// By the child's place among its siblings.
    private(set) var entries: [Int: Entry] = [:]

    init(children: [SkinCompiledSceneNode]) {
        guard children.filter(Self.isGPULayer).count > 1,
              !children.contains(where: { $0.properties["zIndex"] != nil || $0.variants.contains { $0.properties["zIndex"] != nil } }) else { return }
        var group = 0
        var run: [(index: Int, node: SkinCompiledSceneNode, wraps: Bool)] = []
        func close() {
            while run.last?.wraps == true { run.removeLast() }
            if run.count > 1 {
                for (order, item) in run.enumerated() {
                    entries[item.index] = Entry(group: group, order: order, node: item.node, wrapsShape: item.wraps)
                }
                group += 1
            }
            run = []
        }
        for (index, child) in children.enumerated() {
            if Self.canShare(child) {
                run.append((index, child, false))
            } else if Self.drawsNothing(child) {
                continue
            } else if let base = run.last(where: { !$0.wraps })?.node, let wrapped = Self.wrap(child, over: base) {
                run.append((index, wrapped, true))
            } else {
                close()
            }
        }
        close()
    }

    private static func constant(_ property: SkinCompiledProperty?) -> SkinValue? {
        guard case .expression(let value)? = property else { return nil }
        return value.constantValue
    }

    static func isGPULayer(_ node: SkinCompiledSceneNode) -> Bool {
        node.type == "layer" && constant(node.properties["render"])?.textValue == "gpu"
    }

    private static let layerKeys: Set<String> = [
        "frame", "visible", "opacity", "hitTesting", "render", "resolution", "frameRate", "motionBlur", "hdr", "aperture", "filter",
        "camera", "enter", "transition",
    ]

    /// A layer whose view only places it: anything SwiftUI would add on top (a blend mode, a mask,
    /// a scale) acts on the view, and the shared canvas is not in it.
    static func canShare(_ node: SkinCompiledSceneNode) -> Bool {
        guard isGPULayer(node), node.actions.isEmpty, node.watches.isEmpty, node.mask == nil, node.variants.isEmpty,
              layerKeys.isSuperset(of: node.properties.keys) else { return false }
        guard let enter = node.properties["enter"] else { return true }
        if case .object(let fields) = enter { return constant(fields["type"])?.textValue == "fade" }
        return constant(enter)?.textValue == "fade"
    }

    /// A helper that only watches values, kept at a constant opacity of zero.
    private static func drawsNothing(_ node: SkinCompiledSceneNode) -> Bool {
        constant(node.properties["opacity"])?.numberValue == 0 && node.variants.isEmpty && node.properties["effects"] == nil
            && node.properties["keyframes"] == nil
    }

    private static let gradientKeys: Set<String> = ["frame", "visible", "opacity", "hitTesting", "colors", "stops", "mode", "radius", "start", "end"]
    private static let gradientModes: Set<String> = ["", "linear", "radial", "elliptical"]

    /// A plain gradient between two GPU layers (a vignette) would split the canvas in two, so it is
    /// drawn as a GPU layer of its own, over the surface of the layer below it.
    private static func wrap(_ node: SkinCompiledSceneNode, over base: SkinCompiledSceneNode) -> SkinCompiledSceneNode? {
        guard node.type == "gradient", node.actions.isEmpty, node.watches.isEmpty, node.mask == nil, node.variants.isEmpty,
              gradientKeys.isSuperset(of: node.properties.keys), constant(node.properties["hitTesting"])?.isTruthy == false,
              startsAtOrigin(base.properties["frame"]), stopCount(node) <= 8 else { return nil }
        if let mode = node.properties["mode"] {
            guard let name = constant(mode)?.textValue, gradientModes.contains(name) else { return nil }
        }
        var properties: [String: SkinCompiledProperty] = [
            "render": .expression(.constant(.text("gpu"))),
            "resolution": .expression(.constant(.number(0.5))),
            "hitTesting": .expression(.constant(.boolean(false))),
        ]
        properties["frame"] = base.properties["frame"]
        if let frameRate = base.properties["frameRate"] {
            properties["frameRate"] = frameRate
        }
        return SkinCompiledSceneNode(id: node.id, type: "layer", properties: properties, children: [node], variants: [], actions: [:],
                                     mask: nil, component: nil)
    }

    private static func stopCount(_ node: SkinCompiledSceneNode) -> Int {
        for key in ["stops", "colors"] {
            if case .array(let items)? = node.properties[key] { return items.count }
        }
        return .max
    }

    /// Whether a frame's top-left corner is its parent's, whatever its size.
    private static func startsAtOrigin(_ frame: SkinCompiledProperty?) -> Bool {
        guard let frame else { return true }
        guard case .object(let fields) = frame, Set(["x", "y", "anchor", "width", "height"]).isSuperset(of: fields.keys) else { return false }
        return constant(fields["x"])?.numberValue == 0 && constant(fields["y"])?.numberValue == 0
            && constant(fields["anchor"])?.textValue == "topLeading"
    }
}

/// Holds the canvases of one layer's children for as long as the layer is on screen.
struct SkinGPUCanvasStack<Child: View>: View {
    let node: SkinCompiledSceneNode
    let size: CGSize
    @ViewBuilder let child: (SkinCompiledSceneNode, SkinGPUCanvasSlot?) -> Child
    @State private var canvases = Canvases()

    @MainActor
    private final class Canvases {
        private var groups: [Int: SkinGPUCanvas] = [:]
        subscript(_ group: Int) -> SkinGPUCanvas {
            if let canvas = groups[group] { return canvas }
            let canvas = SkinGPUCanvas()
            groups[group] = canvas
            return canvas
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(node.children.enumerated()), id: \.element.id) { index, element in
                if let entry = node.canvasPlan.entries[index] {
                    child(entry.node, SkinGPUCanvasSlot(canvas: canvases[entry.group], order: entry.order,
                                                        contentSize: entry.wrapsShape ? size : nil))
                } else {
                    child(element, nil)
                }
            }
        }
    }
}
