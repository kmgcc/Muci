import Foundation
import Metal

// `heat` on a `render: "gpu"` layer: the scene seen from far away through hot air. Large, slow
// turbulence bends the picture, and patches of blur rise through it. The turbulence is drawn each
// frame into a texture of a few points per texel, the surface into a half-resolution pyramid, and
// one pass over the surface bends and blurs it from both. Scene time drives it, so the layers of
// a scene move as one.

/// The filter's settings, as the layer's view evaluated them. Lengths are in points.
nonisolated struct SkinGPUHeat: Equatable {
    /// The whole effect's strength, 0 to 1.
    var amount: Double
    /// Furthest the air bends the picture.
    var distortion: Double
    /// Size of one swell of turbulence.
    var size: Double
    /// Share of a second, finer octave, 0 to 1.
    var detail: Double
    /// How fast the turbulence changes shape.
    var boil: Double
    /// How fast it rises, in points a second.
    var rise: Double
    /// Blur reach at the centre of a patch.
    var blur: Double
    /// Size of one blurred patch.
    var patch: Double
    /// Share of the picture inside blurred patches, 0 to 1.
    var coverage: Double
    /// How wide a patch's edge is, 0 to 1, over which its blur radius falls to zero.
    var softness: Double
    /// How fast patches rise, in points a second; the turbulence's own speed when left out.
    var blurRise: Double
    /// How fast patches change shape as they rise.
    var pace: Double
    /// How steep a patch's upper edge is, 0 to 1: how suddenly things lose focus as it arrives.
    var front: Double

    @MainActor init?(_ value: SkinValue) {
        amount = value[member: "amount"].number(1).clamped01
        distortion = min(60, max(0, value[member: "distortion"].number(10)))
        size = min(1200, max(40, value[member: "size"].number(220)))
        detail = value[member: "detail"].number(0.2).clamped01
        boil = min(4, max(0, value[member: "boil"].number(0.35)))
        rise = min(4000, max(0, value[member: "rise"].number(30)))
        blur = min(64, max(0, value[member: "blur"].number(14)))
        patch = min(1600, max(30, value[member: "patch"].number(160)))
        coverage = value[member: "coverage"].number(0.5).clamped01
        softness = value[member: "softness"].number(0.6).clamped01
        blurRise = min(4000, max(0, value[member: "blurRise"].number(rise)))
        pace = min(4, max(0, value[member: "pace"].number(1)))
        front = value[member: "front"].number(0.5).clamped01
        guard amount > 0.001, distortion > 0.05 || blur > 0.25 else { return nil }
    }

    /// This frame's uniforms. `origin` is the layer point at the surface's top-left corner, so
    /// layers with the same top-left corner share one turbulence whatever their aperture. Rises
    /// and changes wrap where the shader's noise repeats, which keeps them exact at any speed.
    func pass(time: Double, origin: SIMD2<Float>, extent: SIMD2<Float>, surface: SIMD2<Float>, pyramidLevels: Int) -> SkinGPUHeatPass {
        func wrapped(_ value: Double, _ period: Double) -> Float { Float(value.truncatingRemainder(dividingBy: period)) }
        let pointScale = surface.x / max(1, extent.x)
        let reach = blur * amount * Double(pointScale)
        // The deepest level the widest reach reads; none while nothing blurs past a few pixels.
        let levels = coverage > 0 && reach > 2.4 ? min(pyramidLevels, max(1, Int(log2(0.449 * reach).rounded(.up)))) : 0
        return SkinGPUHeatPass(origin: origin, extent: extent, surface: surface, pointScale: pointScale,
                               distortion: Float(distortion * amount), size: Float(size), detail: Float(detail),
                               boil: wrapped(time * boil, 256), rise: wrapped(time * rise * 1.3 / size, 64),
                               blur: Float(blur * amount), patchSize: Float(patch),
                               coverage: Float(coverage * (0.7 + 0.3 * amount)), softness: Float(softness),
                               change: wrapped(time * pace * 0.08, 256), front: Float(front),
                               blurRise: wrapped(time * blurRise * 1.15 / patch, 64), levels: Float(levels))
    }
}

nonisolated struct SkinGPUHeatPass {
    var origin: SIMD2<Float>
    var extent: SIMD2<Float>
    var surface: SIMD2<Float>
    var pointScale: Float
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
    var levels: Float
}

/// A layer's heat textures, held while the filter is on.
final class SkinGPUHeatTargets {
    /// Layer points per texel of the turbulence, which is smooth far beyond this.
    private static let pointsPerTexel = 4.0
    private static let maxLevels = 6

    /// Half-float x and y bend and blur reach, in points.
    let field: MTLTexture
    /// The surface at half its size and smaller; the composite reads its levels.
    let pyramid: MTLTexture
    /// The pyramid's levels one by one, for each to be drawn from the one before.
    let levels: [MTLTexture]
    private let key: SIMD4<Int>

    init?(device: MTLDevice, extent: SIMD2<Float>, width: Int, height: Int) {
        func side(_ points: Float) -> Int { min(1024, max(8, Int((Double(points) / Self.pointsPerTexel).rounded(.up)))) }
        let halfWidth = max(1, (width + 1) / 2), halfHeight = max(1, (height + 1) / 2)
        let count = min(Self.maxLevels, max(1, Int(log2(Double(min(halfWidth, halfHeight)))) - 1))
        func texture(_ width: Int, _ height: Int, levels: Int) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            descriptor.mipmapLevelCount = levels
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
        guard let field = texture(side(extent.x), side(extent.y), levels: 1),
              let pyramid = texture(halfWidth, halfHeight, levels: count) else { return nil }
        let views = (0..<count).compactMap {
            pyramid.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D, levels: $0..<($0 + 1), slices: 0..<1)
        }
        guard views.count == count else { return nil }
        self.field = field
        self.pyramid = pyramid
        levels = views
        key = Self.key(extent: extent, width: width, height: height)
    }

    func fits(extent: SIMD2<Float>, width: Int, height: Int) -> Bool {
        key == Self.key(extent: extent, width: width, height: height)
    }

    private static func key(extent: SIMD2<Float>, width: Int, height: Int) -> SIMD4<Int> {
        SIMD4(Int(extent.x.rounded()), Int(extent.y.rounded()), width, height)
    }
}
