import AppKit
import MetalKit
import SwiftUI

@MainActor
private enum SkinSceneMetalContext {
    static let device = MTLCreateSystemDefaultDevice()
    static let queue = device?.makeCommandQueue()
}

/// A package's own fragment shader over the node's frame. Draws only when the scene timeline
/// requests a frame; there is no second display loop. Inside a `render: "gpu"` layer the layer
/// draws the shader itself (`SkinShaderProgram`), so this view is not made.
///
/// Inputs: the uniforms below, the artwork, and on the full signature also the spectrum, the
/// waveform, up to 16 `args`, up to 4 package `images` and, with `feedback`, the previous frame.
/// Limits: 1 MB of source; textures at most 2048 pixels on their long side; at most two frames
/// queued on the GPU; a shader that keeps a frame above 25 ms of GPU time is stopped.
struct SkinSceneShader: NSViewRepresentable {
    let values: [String: SkinValue]
    let data: SkinSceneData
    let snapshot: SkinSceneSnapshot
    let now: Double
    @Environment(\.skinPackageResources) private var root
    func makeNSView(context: Context) -> ShaderView { ShaderView() }
    func updateNSView(_ view: ShaderView, context: Context) {
        let path = values["path"]?.textValue ?? ""
        view.update(url: root.flatMap { try? SkinResourceResolver.resolve(path, root: $0) },
                    images: (values["images"]?.listValue ?? []).prefix(4).map { item in root.flatMap { try? SkinResourceResolver.resolve(item.textValue, root: $0) } },
                    values: values, data: data, snapshot: snapshot, now: now)
    }
    static func dismantleNSView(_ view: ShaderView, coordinator: ()) { view.release() }

    struct Uniforms {
        var resolution = SIMD2<Float>(1, 1)
        var time: Float = 0
        var lyricsTime: Float = 0
        var progress: Float = 0
        var bass: Float = 0
        var mid: Float = 0
        var treble: Float = 0
        var accent = SIMD4<Float>(1, 1, 1, 1)
        var deltaTime: Float = 0
        var frame: Float = 0
        var level: Float = 0
        var beat: Float = 0
        var lowMid: Float = 0
        var vocal: Float = 0
        var playing: Float = 0
        var pixelsPerPoint: Float = 1
        var pointer = SIMD2<Float>(0.5, 0.5)
        var pointerInside: Float = 0
        var duration: Float = 0
        var spectrumCount: Int32 = 0
        var waveformCount: Int32 = 0
        var argCount: Int32 = 0
        var imageCount: Int32 = 0
        var averageColor = SIMD4<Float>(0, 0, 0, 1)
        var palette: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
    }

    final class ShaderView: NSView, MTKViewDelegate {
        private var metal: MTKView?
        private var program: SkinShaderProgram?
        private var queue: MTLCommandQueue?
        private var resolution: CGFloat = 1
        private var tracking: NSTrackingArea?
        private let errorLabel = NSTextField(wrappingLabelWithString: "")

        override init(frame: NSRect) {
            super.init(frame: frame)
            if let device = SkinSceneMetalContext.device {
                let view = MTKView(frame: bounds, device: device)
                view.colorPixelFormat = .bgra8Unorm; view.isPaused = true; view.enableSetNeedsDisplay = true
                view.framebufferOnly = true; view.autoResizeDrawable = false; view.delegate = self
                view.layer?.isOpaque = false
                addSubview(view); metal = view; queue = SkinSceneMetalContext.queue
                let program = SkinShaderProgram(device: device)
                program.changed = { [weak self] in self?.errorLabel.isHidden = true; self?.metal?.needsDisplay = true }
                program.stopped = { [weak self] message in
                    self?.errorLabel.stringValue = "着色器：\(message)"; self?.errorLabel.isHidden = false
                }
                self.program = program
            }
            errorLabel.isHidden = true; errorLabel.textColor = .secondaryLabelColor
            addSubview(errorLabel)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            metal?.frame = bounds; errorLabel.frame = bounds.insetBy(dx: 16, dy: 16)
            resize()
        }
        override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resize() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // MARK: Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
            addTrackingArea(area); tracking = area
        }
        override func mouseMoved(with event: NSEvent) { point(event) }
        override func mouseEntered(with event: NSEvent) { point(event); program?.uniforms.pointerInside = 1 }
        override func mouseExited(with event: NSEvent) { program?.uniforms.pointerInside = 0 }
        private func point(_ event: NSEvent) {
            let location = convert(event.locationInWindow, from: nil)
            guard bounds.width > 0, bounds.height > 0 else { return }
            program?.uniforms.pointer = SIMD2(Float(location.x / bounds.width), Float(1 - location.y / bounds.height))
        }

        // MARK: Update

        func update(url: URL?, images imageURLs: [URL?], values: [String: SkinValue], data: SkinSceneData, snapshot: SkinSceneSnapshot, now: Double) {
            let nextResolution = CGFloat(SkinRenderScale.factor(values["resolution"]?.numberValue ?? 1))
            if nextResolution != resolution { resolution = nextResolution; resize() }
            guard let program else { return }
            let failedBefore = program.failure != nil
            program.update(url: url, images: imageURLs, values: values, data: data, snapshot: snapshot, now: now)
            if failedBefore, program.failure == nil { errorLabel.isHidden = true }
            guard program.failure == nil else { return }
            metal?.needsDisplay = true
        }

        private func resize() {
            guard let metal else { return }
            let scale = (window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2) * resolution
            let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
            program?.uniforms.pixelsPerPoint = Float(scale)
            guard metal.drawableSize != size else { return }
            metal.drawableSize = size
        }

        // MARK: Draw

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            // Two frames queued at most: a slow shader lowers its own frame rate instead of
            // making the main thread wait for a drawable.
            guard let program, program.canDraw, let queue, let command = queue.makeCommandBuffer() else { return }
            let size = view.drawableSize
            if program.feedback {
                // Into the program's own half-float frame, then copied to the drawable.
                guard let copyPipeline = program.copyPipeline(.bgra8Unorm), let frame = program.frame(into: command, size: size),
                      let screen = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                      let copy = command.makeRenderCommandEncoder(descriptor: screen) else { return }
                copy.setRenderPipelineState(copyPipeline)
                copy.setFragmentTexture(frame, index: 0)
                copy.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                copy.endEncoding()
                command.present(drawable)
            } else {
                guard let pipeline = program.pipeline(.bgra8Unorm), let pass = view.currentRenderPassDescriptor,
                      let drawable = view.currentDrawable, let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
                program.encode(encoder, pipeline: pipeline, previous: nil, size: size)
                command.present(drawable)
            }
            program.began()
            command.addCompletedHandler { [weak program] buffer in
                let message = buffer.error?.localizedDescription
                let seconds = buffer.gpuEndTime - buffer.gpuStartTime
                Task { @MainActor [weak program] in program?.finished(seconds: seconds, error: message) }
            }
            command.commit()
        }

        func release() {
            metal?.delegate = nil; metal?.isPaused = true
            program?.release(); program = nil; queue = nil
        }
    }
}
