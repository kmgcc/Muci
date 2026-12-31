import AppKit
import ImageIO
import MetalKit
import MuciFoundation
import SwiftUI

private nonisolated final class SkinShaderBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// A package's own fragment shader: its source compiled once, its inputs refreshed each frame and
/// its frames encoded into a pass or into its own texture. The `shader` node's view draws it to
/// its own drawable; a `render: "gpu"` layer draws it into a texture and places that texture on
/// its surface like any other node, so the layer's filters reach it.
@MainActor
final class SkinShaderProgram {
    typealias Uniforms = SkinSceneShader.Uniforms
    static let maxSpectrum = 256, maxWaveform = 2048, maxArgs = 16
    nonisolated static let maxTextureSide = 2048
    static let spectrumOffset = 0, waveformOffset = 1024, argsOffset = 9216, bufferLength = 9472
    static let budget = 0.025, budgetFrames = 60
    /// The format of the program's own frames: feedback and the frames a GPU layer places.
    static let frameFormat = MTLPixelFormat.rgba16Float

    let device: MTLDevice
    /// Something loaded in the background (the pipeline, the artwork, an image) is ready.
    var changed: (() -> Void)?
    /// The shader stopped, with the reason.
    var stopped: ((String) -> Void)?
    private(set) var failure: String?
    private(set) var feedback = false
    var uniforms = Uniforms()

    private var key = ""
    private var pipelines: [UInt: MTLRenderPipelineState] = [:]
    private var copyPipelines: [UInt: MTLRenderPipelineState] = [:]
    private var spectrum: [Float] = []
    private var waveform: [Float] = []
    private var args: [SIMD4<Float>] = []
    private var buffers: [MTLBuffer] = []
    private var bufferIndex = 0
    private var inFlight = 0
    private var lastNow: Double?
    private var cost = 0.0
    private var overBudget = 0
    /// A shader that stays over budget draws at a lower resolution instead of
    /// freezing: the scene keeps moving and only sharpness drops temporarily.
    private var degradedScale = 1.0
    private var recoverAt = 0.0
    private var artwork: MTLTexture?
    private var artworkKey = ""
    private var images: [MTLTexture?] = []
    private var imagesKey = ""
    private var targets: [MTLTexture] = []
    private var targetScale = 1.0
    private var targetIndex = 0
    private var targetCleared = false
    /// The frame last drawn, placed again while the GPU still holds the next one's inputs.
    private(set) var lastFrame: MTLTexture?
    private let placeholder: MTLTexture?
    private let noise3D: MTLTexture?

    private static var cachedNoise3D: [ObjectIdentifier: MTLTexture] = [:]

    /// Lazily bakes a shared 128^3 rg16Float 3D periodic quintic Perlin gradient noise texture
    /// (channel r: period 32, channel g: period 64 independent octave) once per device (~1.4 ms).
    private static func sharedNoise3D(for device: MTLDevice) -> MTLTexture? {
        let key = ObjectIdentifier(device)
        if let existing = cachedNoise3D[key] { return existing }
        let bakeSource = """
        #include <metal_stdlib>
        using namespace metal;
        constant float3 gradLUT[16] = {
            float3( 1,  1,  0), float3(-1,  1,  0), float3( 1, -1,  0), float3(-1, -1,  0),
            float3( 1,  0,  1), float3(-1,  0,  1), float3( 1,  0, -1), float3(-1,  0, -1),
            float3( 0,  1,  1), float3( 0, -1,  1), float3( 0,  1, -1), float3( 0, -1, -1),
            float3( 1,  1,  0), float3(-1,  1,  0), float3( 0, -1,  1), float3( 0, -1, -1)
        };
        static inline float gradP(int3 cell, float3 f, uint periodMask, uint seed) {
            uint3 v = uint3(cell) & uint3(periodMask);
            uint h = v.x * 0x8da6b343u ^ v.y * 0xd8163841u ^ v.z * 0xcb1ab31fu ^ seed;
            h ^= h >> 15; h *= 0x2c1b3c6du; h ^= h >> 12;
            return dot(gradLUT[h & 15u], f);
        }
        static inline float perlinP(float3 x, uint period, uint seed) {
            float3 i = floor(x);
            float3 f = x - i;
            int3 c = int3(i);
            uint mask = period - 1u;
            float3 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
            float n000 = gradP(c, f, mask, seed);
            float n100 = gradP(c + int3(1,0,0), f - float3(1,0,0), mask, seed);
            float n010 = gradP(c + int3(0,1,0), f - float3(0,1,0), mask, seed);
            float n110 = gradP(c + int3(1,1,0), f - float3(1,1,0), mask, seed);
            float n001 = gradP(c + int3(0,0,1), f - float3(0,0,1), mask, seed);
            float n101 = gradP(c + int3(1,0,1), f - float3(1,0,1), mask, seed);
            float n011 = gradP(c + int3(0,1,1), f - float3(0,1,1), mask, seed);
            float n111 = gradP(c + int3(1,1,1), f - float3(1,1,1), mask, seed);
            return mix(mix(mix(n000, n100, w.x), mix(n010, n110, w.x), w.y),
                       mix(mix(n001, n101, w.x), mix(n011, n111, w.x), w.y), w.z);
        }
        kernel void skinBakeNoise3D(texture3d<float, access::write> out [[texture(0)]],
                                    uint3 gid [[thread_position_in_grid]]) {
            uint3 dim = uint3(out.get_width(), out.get_height(), out.get_depth());
            if (gid.x >= dim.x || gid.y >= dim.y || gid.z >= dim.z) return;
            float3 uvw = (float3(gid) + 0.5) / float3(dim);
            float n1 = perlinP(uvw * 16.0, 16u, 0u);
            float n2 = perlinP(uvw * 32.0, 32u, 0x9e3779b9u);
            out.write(float4(n1, n2, 0, 0), gid);
        }
        """
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rg16Float
        desc.width = 128; desc.height = 128; desc.depth = 128
        desc.usage = [.shaderWrite, .shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc),
              let lib = try? device.makeLibrary(source: bakeSource, options: nil),
              let fn = lib.makeFunction(name: "skinBakeNoise3D"),
              let pipe = try? device.makeComputePipelineState(function: fn),
              let q = device.makeCommandQueue(),
              let cb = q.makeCommandBuffer(),
              let ce = cb.makeComputeCommandEncoder() else { return nil }
        ce.setComputePipelineState(pipe)
        ce.setTexture(tex, index: 0)
        ce.dispatchThreads(MTLSize(width: 128, height: 128, depth: 128),
                           threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 4))
        ce.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        cachedNoise3D[key] = tex
        return tex
    }

    init(device: MTLDevice) {
        self.device = device
        assert(MemoryLayout<Uniforms>.stride == 192, "SkinUniforms layout")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        placeholder = device.makeTexture(descriptor: descriptor)
        noise3D = Self.sharedNoise3D(for: device)
        var pixel: [UInt8] = [0, 0, 0, 0]
        pixel.withUnsafeMutableBytes { bytes in
            if let address = bytes.baseAddress { placeholder?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: address, bytesPerRow: 4) }
        }
    }

    /// Ready to encode a frame: compiled, not stopped, and the GPU holds fewer than two frames.
    var canDraw: Bool { failure == nil && !pipelines.isEmpty && inFlight < 2 }

    // MARK: Update

    /// Recompiles when the source, function or feedback change, then refreshes the inputs.
    /// `resolution` and `pixelsPerPoint` are the host's to set.
    func update(url: URL?, images imageURLs: [URL?], values: [String: SkinValue], data: SkinSceneData, snapshot: SkinSceneSnapshot, now: Double) {
        let wantsFeedback = values["feedback"]?.isTruthy == true
        let function = values["function"]?.textValue ?? "skinFragment"
        let nextKey = "\(url?.path ?? "")#\(function)#\(wantsFeedback)"
        if key != nextKey {
            key = nextKey; feedback = wantsFeedback; pipelines = [:]; copyPipelines = [:]; failure = nil; cost = 0; overBudget = 0; degradedScale = 1; recoverAt = 0
            targets = []; lastFrame = nil
            compile(url: url, function: function)
        }
        guard failure == nil else { return }
        loadArtwork(snapshot)
        loadImages(imageURLs)

        let audio = data.audio
        uniforms.deltaTime = Float(lastNow.map { min(0.25, max(0, now - $0)) } ?? 0); lastNow = now
        uniforms.frame += 1
        uniforms.time = Float(data.time(at: now)); uniforms.lyricsTime = Float(data.clock.lyricsTime(at: now))
        uniforms.duration = Float(data.clock.duration)
        uniforms.progress = Float(data.clock.duration > 0 ? data.clock.position(at: now) / data.clock.duration : 0)
        uniforms.playing = snapshot.playback.isPlaying ? 1 : 0
        uniforms.bass = Float(data.band(lowHz: 20, highHz: 150, now: now)); uniforms.lowMid = Float(data.band(lowHz: 150, highHz: 400, now: now))
        uniforms.mid = Float(data.band(lowHz: 400, highHz: 1200, now: now)); uniforms.vocal = Float(data.band(lowHz: 1000, highHz: 3500, now: now))
        uniforms.treble = Float(data.band(lowHz: 3500, highHz: 16000, now: now))
        uniforms.level = Float(audio.value("audio.level", now: now).number()); uniforms.beat = Float(audio.value("audio.beat", now: now).number())
        uniforms.accent = Self.rgba(NSColor(snapshot.theme.accentColor))
        uniforms.averageColor = Self.rgba(snapshot.theme.artworkAverageColor ?? NSColor.black)
        let palette = snapshot.theme.artworkPalette.map { Self.rgba($0) }
        func swatch(_ index: Int) -> SIMD4<Float> { palette.isEmpty ? uniforms.averageColor : palette[min(index, palette.count - 1)] }
        uniforms.palette = (swatch(0), swatch(1), swatch(2), swatch(3))

        let spectrumCount = min(Self.maxSpectrum, max(0, Int(values["spectrum"]?.numberValue ?? 64)))
        spectrum = spectrumCount > 0 ? data.spectrum(count: spectrumCount, lowHz: 30, highHz: 16_000, now: now).map(Float.init) : []
        let waveformCount = min(Self.maxWaveform, max(0, Int(values["waveform"]?.numberValue ?? 256)))
        waveform = waveformCount > 1 ? data.waveform(count: waveformCount).map(Float.init) : []
        args = (values["args"]?.listValue ?? []).prefix(Self.maxArgs).map(Self.vector)
        uniforms.spectrumCount = Int32(spectrum.count); uniforms.waveformCount = Int32(waveform.count)
        uniforms.argCount = Int32(args.count); uniforms.imageCount = Int32(imageURLs.count)
    }

    private func compile(url: URL?, function: String) {
        do {
            guard let url else { throw SkinPackageError.invalidManifest("着色器不可用") }
            let source = try String(contentsOf: url, encoding: .utf8)
            guard source.utf8.count <= 1024 * 1024 else { throw SkinPackageError.invalidManifest("着色器超过大小限制") }
            let full = Self.usesInputs(source, function: function)
            let expectedKey = key
            let device = device
            device.makeLibrary(source: Self.prelude + "\n" + source + "\n" + Self.entry(function, full: full), options: nil) { [weak self] library, error in
                Task { @MainActor [weak self] in
                    guard let self, self.key == expectedKey else { return }
                    do {
                        if let error { throw error }
                        guard let library else { throw SkinPackageError.invalidManifest("着色器编译失败") }
                        func make(_ fragment: String, _ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
                            let descriptor = MTLRenderPipelineDescriptor()
                            descriptor.vertexFunction = library.makeFunction(name: "skinVertex")
                            descriptor.fragmentFunction = library.makeFunction(name: fragment)
                            descriptor.colorAttachments[0].pixelFormat = format
                            return try device.makeRenderPipelineState(descriptor: descriptor)
                        }
                        // Its own frames, and straight into the node view's drawable.
                        self.pipelines[Self.frameFormat.rawValue] = try make("skinMain", Self.frameFormat)
                        self.pipelines[MTLPixelFormat.bgra8Unorm.rawValue] = try make("skinMain", .bgra8Unorm)
                        self.copyPipelines[MTLPixelFormat.bgra8Unorm.rawValue] = try make("skinCopy", .bgra8Unorm)
                        self.changed?()
                    } catch { self.fail(error.localizedDescription) }
                }
            }
        } catch { fail(error.localizedDescription) }
    }

    // MARK: Draw

    func pipeline(_ format: MTLPixelFormat) -> MTLRenderPipelineState? { pipelines[format.rawValue] }
    func copyPipeline(_ format: MTLPixelFormat) -> MTLRenderPipelineState? { copyPipelines[format.rawValue] }

    /// Binds the inputs and draws one frame of `size` pixels into `encoder`, then ends it.
    func encode(_ encoder: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState, previous: MTLTexture?, size: CGSize) {
        if buffers.isEmpty {
            buffers = (0..<3).compactMap { _ in device.makeBuffer(length: Self.bufferLength, options: .storageModeShared) }
        }
        guard buffers.count == 3 else { encoder.endEncoding(); return }
        let buffer = buffers[bufferIndex % 3]; bufferIndex &+= 1
        let base = buffer.contents()
        func write(_ bytes: UnsafeRawBufferPointer, at offset: Int) {
            if let source = bytes.baseAddress, bytes.count > 0 { base.advanced(by: offset).copyMemory(from: source, byteCount: bytes.count) }
        }
        spectrum.withUnsafeBytes { write($0, at: Self.spectrumOffset) }
        waveform.withUnsafeBytes { write($0, at: Self.waveformOffset) }
        args.withUnsafeBytes { write($0, at: Self.argsOffset) }
        uniforms.resolution = SIMD2(Float(size.width), Float(size.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBuffer(buffer, offset: Self.spectrumOffset, index: 1)
        encoder.setFragmentBuffer(buffer, offset: Self.waveformOffset, index: 2)
        encoder.setFragmentBuffer(buffer, offset: Self.argsOffset, index: 3)
        encoder.setFragmentTexture(artwork ?? placeholder, index: 0)
        encoder.setFragmentTexture(previous ?? placeholder, index: 1)
        for slot in 0..<4 { encoder.setFragmentTexture((images.indices.contains(slot) ? images[slot] : nil) ?? placeholder, index: 2 + slot) }
        encoder.setFragmentTexture(noise3D, index: 6)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// The frame to draw into and, with feedback, the one before it, cleared on first use.
    /// Always keeps two ping-pong targets so consecutive frames never serialize on a single texture.
    func frameTargets(_ size: CGSize, command: MTLCommandBuffer) -> (current: MTLTexture, previous: MTLTexture?)? {
        let scale = degradedScale
        let width = max(1, Int(size.width * scale)), height = max(1, Int(size.height * scale))
        let count = 2
        if targets.count != count || targetScale != scale
            || targets.first.map({ $0.width != width || $0.height != height }) == true {
            targetScale = scale
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.frameFormat, width: width, height: height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]; descriptor.storageMode = .private
            targets = (0..<count).compactMap { _ in device.makeTexture(descriptor: descriptor) }
            targetCleared = false; lastFrame = nil
        }
        guard targets.count == count else { return nil }
        targetIndex &+= 1
        let current = targets[targetIndex % 2], previous = targets[(targetIndex + 1) % 2]
        guard feedback else { return (current, nil) }
        if !targetCleared {
            let clear = MTLRenderPassDescriptor()
            clear.colorAttachments[0].texture = previous; clear.colorAttachments[0].loadAction = .clear
            clear.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            clear.colorAttachments[0].storeAction = .store
            command.makeRenderCommandEncoder(descriptor: clear)?.endEncoding()
            targetCleared = true
        }
        return (current, previous)
    }

    /// Draws one frame of `size` pixels into the program's own texture and returns it; while the
    /// GPU still holds two frames, returns the last one.
    func frame(into command: MTLCommandBuffer, size: CGSize) -> MTLTexture? {
        guard canDraw, let pipeline = pipeline(Self.frameFormat), let pair = frameTargets(size, command: command) else { return lastFrame }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = pair.current
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return lastFrame }
        encode(encoder, pipeline: pipeline, previous: pair.previous, size: size)
        lastFrame = pair.current
        return pair.current
    }

    /// Counts a frame the host committed; `finished` with its GPU time once it ran.
    func began() { inFlight += 1 }

    /// A shader that keeps a frame above the budget for a second lowers its
    /// own resolution for a while. Freezing the frame would read as the whole
    /// background stopping, which is worse than a softer image.
    func finished(seconds: Double, error: String?) {
        inFlight = max(0, inFlight - 1)
        guard failure == nil else { return }
        if let error { fail(error); return }
        guard seconds.isFinite, seconds > 0 else { return }
        cost = cost == 0 ? seconds : cost * 0.9 + seconds * 0.1
        overBudget = cost > Self.budget ? overBudget + 1 : 0
        let now = CACurrentMediaTime()
        if overBudget >= Self.budgetFrames {
            degradedScale = max(0.55, degradedScale - 0.15)
            recoverAt = now + 3
            cost = 0; overBudget = 0
            Log.warning("Skin shader over budget, drawing at \(Int(degradedScale * 100))% resolution", category: .ui)
        } else if degradedScale < 1, now >= recoverAt, cost < Self.budget * 0.7 {
            degradedScale = min(1, degradedScale + 0.15)
            recoverAt = now + 3
        }
    }

    private func fail(_ message: String) {
        failure = message; pipelines = [:]; copyPipelines = [:]; lastFrame = nil
        Log.warning("Skin shader failed: \(message)", category: .ui)
        stopped?(message)
    }

    func release() {
        key = ""; artwork = nil; images = []; targets = []; buffers = []; pipelines = [:]; copyPipelines = [:]; lastFrame = nil
        changed = nil; stopped = nil
    }

    // MARK: Textures

    private func loadArtwork(_ snapshot: SkinSceneSnapshot) {
        let next = "\(snapshot.track?.id.uuidString ?? "")#\(snapshot.track?.artworkChecksum ?? 0)"
        guard artworkKey != next else { return }
        artworkKey = next
        if let data = snapshot.track?.artworkData {
            load(source: .init(.data(data))) { [weak self] texture in
                guard let self, self.artworkKey == next else { return }
                self.artwork = texture; self.changed?()
            }
        } else if let image = snapshot.track?.artworkImage {
            var rect = CGRect(origin: .zero, size: image.size)
            artwork = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
                .flatMap { try? MTKTextureLoader(device: device).newTexture(cgImage: $0, options: Self.textureOptions) }
        } else {
            artwork = nil
        }
    }

    private func loadImages(_ urls: [URL?]) {
        let next = urls.map { $0?.path ?? "" }.joined(separator: "|")
        guard imagesKey != next else { return }
        imagesKey = next
        images = Array(repeating: nil, count: urls.count)
        for (index, url) in urls.enumerated() {
            guard let url else { continue }
            load(source: .init(.url(url))) { [weak self] texture in
                guard let self, self.imagesKey == next, self.images.indices.contains(index) else { return }
                self.images[index] = texture; self.changed?()
            }
        }
    }

    private nonisolated enum TextureSource { case data(Data), url(URL) }

    /// Decodes at most `maxTextureSide` pixels and uploads with mipmaps, off the main thread.
    private func load(source: SkinShaderBox<TextureSource>, done: @escaping @MainActor (MTLTexture?) -> Void) {
        let device = SkinShaderBox<MTLDevice>(device)
        Task { @MainActor in
            let texture = await Task.detached(priority: .userInitiated) { () -> SkinShaderBox<MTLTexture?> in
                autoreleasepool { SkinShaderBox(Self.makeTexture(device.value, source: source.value)) }
            }.value
            done(texture.value)
        }
    }

    nonisolated private static func makeTexture(_ device: MTLDevice, source: TextureSource) -> MTLTexture? {
        let image: CGImageSource? = switch source {
        case .data(let data): CGImageSourceCreateWithData(data as CFData, nil)
        case .url(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxTextureSide] as CFDictionary
        guard let image, let decoded = CGImageSourceCreateThumbnailAtIndex(image, 0, options) else { return nil }
        return try? MTKTextureLoader(device: device).newTexture(cgImage: decoded, options: textureOptions)
    }

    nonisolated private static var textureOptions: [MTKTextureLoader.Option: Any] {
        [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft, .generateMipmaps: true,
         .textureUsage: MTLTextureUsage.shaderRead.rawValue, .textureStorageMode: MTLStorageMode.private.rawValue]
    }

    // MARK: Values

    private static func rgba(_ color: NSColor) -> SIMD4<Float> {
        let color = color.usingColorSpace(.sRGB) ?? .white
        return SIMD4(Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent), Float(color.alphaComponent))
    }

    /// A number fills x; a list of up to four numbers fills x to w; a colour is sRGB rgba.
    private static func vector(_ value: SkinValue) -> SIMD4<Float> {
        if value.type == .color, let color = value.colorValue { return rgba(NSColor(color.swiftUIColor)) }
        if value.type == .list {
            let numbers = value.listValue.prefix(4).map { Float($0.number()) }
            return SIMD4((0..<4).map { $0 < numbers.count ? numbers[$0] : 0 })
        }
        return SIMD4(Float(value.number()), 0, 0, 0)
    }

    /// The full signature takes `SkinInputs`; the short one only the artwork.
    private static func usesInputs(_ source: String, function: String) -> Bool {
        guard let pattern = try? NSRegularExpression(pattern: "\\b\(function)\\s*\\(([^)]*)\\)") else { return false }
        let range = NSRange(source.startIndex..., in: source)
        return pattern.matches(in: source, range: range).contains { match in
            Range(match.range(at: 1), in: source).map { source[$0].contains("SkinInputs") } ?? false
        }
    }

    static let prelude = """
    #include <metal_stdlib>
    using namespace metal;
    struct SkinUniforms {
        float2 resolution; float time; float lyricsTime; float progress; float bass; float mid; float treble; float4 accent;
        float deltaTime; float frame; float level; float beat; float lowMid; float vocal; float playing; float pixelsPerPoint;
        float2 pointer; float pointerInside; float duration;
        int spectrumCount; int waveformCount; int argCount; int imageCount;
        float4 averageColor; float4 palette[4];
    };
    struct SkinVertex { float4 position [[position]]; float2 uv; };
    struct SkinInputs {
        texture2d<float> artwork; texture2d<float> previous;
        texture2d<float> image0; texture2d<float> image1; texture2d<float> image2; texture2d<float> image3;
        texture3d<half> noise3D;
        constant float* spectrumData; constant float* waveformData; constant float4* argData;
        int spectrumCount; int waveformCount; int argCount;
        float2 position;
    };
    constexpr sampler skinLinear(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    constexpr sampler skinRepeat(coord::normalized, address::repeat, filter::linear, mip_filter::linear);
    constexpr sampler skinNoise3DSampler(coord::normalized, address::repeat, filter::linear);
    // The table repeats every 16 cells, eight texels to a cell: linear reads of a coarser one crease slow gradients.
    static inline float skinNoise3D(SkinInputs in, float3 p) { return float(in.noise3D.sample(skinNoise3DSampler, p * (1.0 / 16.0)).r) * 1.45; }
    static inline half skinNoise3DH(SkinInputs in, float3 p) { return in.noise3D.sample(skinNoise3DSampler, p * (1.0 / 16.0)).r * 1.45h; }
    static inline half2 skinNoise3DPairH(SkinInputs in, float3 p) { return in.noise3D.sample(skinNoise3DSampler, p * (1.0 / 16.0)).rg * 1.45h; }
    static inline float skinSampleData(constant float* data, int count, float x) {
        if (count <= 0) return 0.0;
        float p = clamp(x, 0.0, 1.0) * float(count - 1);
        int i = int(floor(p));
        return mix(data[i], data[min(i + 1, count - 1)], p - float(i));
    }
    static inline float skinSpectrum(SkinInputs in, float x) { return skinSampleData(in.spectrumData, in.spectrumCount, x); }
    static inline float skinWaveform(SkinInputs in, float x) { return skinSampleData(in.waveformData, in.waveformCount, x); }
    static inline float4 skinArg(SkinInputs in, int index) { return index >= 0 && index < in.argCount ? in.argData[index] : float4(0.0); }
    static inline float4 skinArtwork(SkinInputs in, float2 uv, float blur = 0.0) { return in.artwork.sample(skinLinear, uv, level(blur)); }
    static inline float4 skinPrevious(SkinInputs in, float2 uv) { return in.previous.sample(skinLinear, uv); }
    static inline float4 skinImage(SkinInputs in, int index, float2 uv, float blur = 0.0) {
        switch (index) {
            case 0: return in.image0.sample(skinRepeat, uv, level(blur));
            case 1: return in.image1.sample(skinRepeat, uv, level(blur));
            case 2: return in.image2.sample(skinRepeat, uv, level(blur));
            default: return in.image3.sample(skinRepeat, uv, level(blur));
        }
    }
    vertex SkinVertex skinVertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        return {float4(p * 2.0 - 1.0, 0, 1), float2(p.x, 1.0 - p.y)};
    }
    fragment float4 skinCopy(SkinVertex in [[stage_in]], texture2d<float> source [[texture(0)]]) {
        return source.sample(skinLinear, in.uv);
    }
    """

    static func entry(_ function: String, full: Bool) -> String {
        """
        fragment float4 skinMain(SkinVertex v [[stage_in]], constant SkinUniforms& u [[buffer(0)]],
                                 constant float* spectrum [[buffer(1)]], constant float* waveform [[buffer(2)]], constant float4* args [[buffer(3)]],
                                 texture2d<float> artwork [[texture(0)]], texture2d<float> previous [[texture(1)]],
                                 texture2d<float> image0 [[texture(2)]], texture2d<float> image1 [[texture(3)]],
                                 texture2d<float> image2 [[texture(4)]], texture2d<float> image3 [[texture(5)]],
                                 texture3d<half> noise3D [[texture(6)]]) {
            \(full
              ? "SkinInputs in = {artwork, previous, image0, image1, image2, image3, noise3D, spectrum, waveform, args, u.spectrumCount, u.waveformCount, u.argCount, v.position.xy};\n    return \(function)(v.uv, u, in);"
              : "return \(function)(v.uv, u, artwork);")
        }
        """
    }
}
