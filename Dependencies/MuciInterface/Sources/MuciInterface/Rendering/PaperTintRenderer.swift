//
//  PaperTintRenderer.swift
//  myPlayer2
//
//  kmgccc_player - Tints for the Art BK paper and circles
//

import CoreGraphics
import CoreVideo
import Metal
import MuciTheme
import simd

/// Core Image can only compute, and any compute pass makes the driver keep about
/// 40 MB for some ten seconds. The backdrop changes more often than that, so it
/// held the memory for as long as it ran. These tints are drawn instead.
public nonisolated final class PaperTintRenderer: @unchecked Sendable {
    public struct Paper {
        /// Red, green and blue in sRGB, evenly spaced from dark to light.
        public var gradient: [SIMD3<Float>]
        public var mapAlpha: Float
        public var originalSaturation: Float
        /// 1 leaves the composed picture as it is.
        public var saturationBoost: Float
        public var isDark: Bool

        public nonisolated init(
            gradient: [SIMD3<Float>],
            mapAlpha: Float,
            originalSaturation: Float,
            saturationBoost: Float,
            isDark: Bool
        ) {
            self.gradient = gradient
            self.mapAlpha = mapAlpha
            self.originalSaturation = originalSaturation
            self.saturationBoost = saturationBoost
            self.isDark = isDark
        }
    }

    public struct Circle {
        public var saturation: Float
        public var contrast: Float
        public var brightness: Float
        public var alpha: Float
        public var scale: SIMD3<Float>
        public var bias: SIMD3<Float>

        public nonisolated init(
            saturation: Float,
            contrast: Float,
            brightness: Float,
            alpha: Float,
            scale: SIMD3<Float>,
            bias: SIMD3<Float>
        ) {
            self.saturation = saturation
            self.contrast = contrast
            self.brightness = brightness
            self.alpha = alpha
            self.scale = scale
            self.bias = bias
        }
    }

    private struct Uniforms {
        var adjust: SIMD4<Float>
        var tone: SIMD4<Float>
        var scale: SIMD4<Float> = .one
        var bias: SIMD4<Float> = .zero
    }

    public static let shared: PaperTintRenderer? = {
        guard let device = MTLCreateSystemDefaultDevice(), let library = device.makeDefaultLibrary() else { return nil }
        return PaperTintRenderer(device: device, library: library)
    }()

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let paperPipeline: MTLRenderPipelineState
    private let circlePipeline: MTLRenderPipelineState

    init?(device: MTLDevice, library: MTLLibrary) {
        func pipeline(_ fragment: String) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "paper_tint_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let queue = device.makeCommandQueue(),
              let paper = pipeline("paper_tint_fragment"),
              let circle = pipeline("circle_tint_fragment") else { return nil }
        queue.label = "kmgccc.paperTint"
        self.device = device
        self.queue = queue
        paperPipeline = paper
        circlePipeline = circle
    }

    /// Blocks until the picture is drawn.
    public func render(_ image: CGImage, paper: Paper) -> CGImage? {
        guard !paper.gradient.isEmpty else { return nil }
        let boosts = abs(paper.saturationBoost - 1) > 0.01
        return draw(
            image,
            pipeline: paperPipeline,
            uniforms: Uniforms(
                adjust: SIMD4(paper.mapAlpha, paper.originalSaturation, boosts ? paper.saturationBoost : 1, boosts ? 1.02 : 1),
                tone: SIMD4(paper.isDark ? 1.010 : 1.015, paper.isDark ? 0.004 : 0.032, 0, 0)),
            gradient: Self.linearGradient(paper.gradient))
    }

    /// Blocks until the picture is drawn.
    public func render(_ image: CGImage, circle: Circle) -> CGImage? {
        draw(
            image,
            pipeline: circlePipeline,
            uniforms: Uniforms(
                adjust: SIMD4(circle.saturation, circle.contrast, circle.brightness, circle.alpha),
                tone: .zero,
                scale: SIMD4(circle.scale, 1),
                bias: SIMD4(circle.bias, 0)),
            gradient: nil)
    }

    private static func linearGradient(_ stops: [SIMD3<Float>]) -> [SIMD4<Float>] {
        (0..<256).map { index in
            let position = Float(index) / 255 * Float(stops.count - 1)
            let left = min(max(0, stops.count - 2), Int(position)), right = min(stops.count - 1, left + 1)
            let color = simd_clamp(stops[left] + (stops[right] - stops[left]) * (position - Float(left)), .zero, .one)
            func linear(_ value: Float) -> Float { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return SIMD4(linear(color.x), linear(color.y), linear(color.z), 1)
        }
    }

    private func draw(_ image: CGImage, pipeline: MTLRenderPipelineState, uniforms: Uniforms, gradient: [SIMD4<Float>]?) -> CGImage? {
        autoreleasepool {
            let width = image.width, height = image.height
            let isP3 = image.colorSpace?.isWideGamutRGB == true
            guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
                  let inputSpace = isP3 ? p3 : CGColorSpace(name: CGColorSpace.sRGB),
                  let source = upload(image, colorSpace: inputSpace),
                  let buffer = SurfaceBackedImage.makeBuffer(width: width, height: height, colorSpace: p3),
                  let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard pass.colorAttachments[0].texture != nil, let commands = queue.makeCommandBuffer(),
                  let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            var uniforms = uniforms
            uniforms.tone.z = isP3 ? 1 : 0
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            if let gradient {
                encoder.setFragmentBytes(gradient, length: gradient.count * MemoryLayout<SIMD4<Float>>.stride, index: 1)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            guard commands.status == .completed else { return nil }
            return SurfaceBackedImage.image(showing: buffer)
        }
    }

    private func upload(_ image: CGImage, colorSpace: CGColorSpace) -> MTLTexture? {
        let alignment = device.minimumLinearTextureAlignment(for: .rgba8Unorm)
        let bytesPerRow = (image.width * 4 + alignment - 1) / alignment * alignment
        guard let buffer = device.makeBuffer(length: bytesPerRow * image.height, options: .storageModeShared),
              let context = CGContext(
                  data: buffer.contents(), width: image.width, height: image.height, bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: bytesPerRow)
    }
}
