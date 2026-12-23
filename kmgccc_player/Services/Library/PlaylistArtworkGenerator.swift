//
//  PlaylistArtworkGenerator.swift
//  myPlayer2
//
//  Deterministic playlist artwork generation plus canonical detail-header artwork resolution.
//

import AppKit

struct PlaylistArtworkSnapshot: Sendable {
    let id: UUID
    let artworkData: Data?
    let artworkFileURL: URL?

    @MainActor
    init(track: Track) {
        self.id = track.id
        let artworkFileURL = track.existingArtworkURL()
        self.artworkData = artworkFileURL == nil ? track.artworkData : nil
        self.artworkFileURL = artworkFileURL
    }

    nonisolated init(id: UUID, artworkData: Data?, artworkFileURL: URL? = nil) {
        self.id = id
        self.artworkData = artworkData
        self.artworkFileURL = artworkFileURL
    }
}

actor PlaylistArtworkGenerator {

    static let shared = PlaylistArtworkGenerator()

    /// Generates artwork with optional variation seed for manual regeneration.
    /// - variationSeed: when nil, uses deterministic hash from playlistID (for initial generation).
    ///              when provided, uses that seed for varied regeneration (for manual refresh).
    func generateArtwork(
        playlistID: UUID,
        snapshots: [PlaylistArtworkSnapshot],
        variationSeed: Int? = nil,
        priority: TaskPriority = .userInitiated
    ) async -> NSImage? {
        return await Task.detached(priority: priority) {
            PlaylistArtworkGenerator.generate(
                playlistID: playlistID,
                snapshots: snapshots,
                variationSeed: variationSeed
            )
        }.value
    }

    func generateArtwork(
        playlistID: UUID,
        snapshots: [(id: UUID, artworkData: Data?)],
        variationSeed: Int? = nil
    ) async -> NSImage? {
        await generateArtwork(
            playlistID: playlistID,
            snapshots: snapshots.map { PlaylistArtworkSnapshot(id: $0.id, artworkData: $0.artworkData) },
            variationSeed: variationSeed
        )
    }

    // MARK: - Generation (nonisolated, runs off main thread)

    private static nonisolated func generate(
        playlistID: UUID,
        snapshots: [PlaylistArtworkSnapshot],
        variationSeed: Int? = nil
    ) -> NSImage? {
        // Use variation seed if provided (manual regenerate), otherwise deterministic hash
        let hash = variationSeed ?? stableHash(for: playlistID.uuidString)

        let baseImage = loadBaseImage(hash: hash)
        guard let baseImage else {
            logGenerator("playlistID=\(playlistID) phase=base-image-load-failed allBasesFailed=true")
            return nil
        }

        let artSnapshots = snapshots.filter {
            ($0.artworkData?.isEmpty == false) || $0.artworkFileURL != nil
        }
        guard !artSnapshots.isEmpty else {
            let baseNames = ["cov1", "cov2", "cov3", "cov4"]
            logGenerator("playlistID=\(playlistID) phase=empty-playlist-fallback baseName=\(baseNames[hash % 4])")
            return tintedFallback(baseImage: baseImage)
        }

        // For manual regeneration with variation, use different sample strategy
        let sampleCount = min(5, artSnapshots.count)
        let indices: [Int]
        if let seed = variationSeed {
            // Use seeded random for varied selection
            indices = variedSampleIndices(seed: seed, count: sampleCount, total: artSnapshots.count)
        } else {
            // Use deterministic hash-based selection
            indices = sampleIndices(from: hash, count: sampleCount, total: artSnapshots.count)
        }

        var colors: [NSColor] = []
        for idx in indices {
            guard let data = artworkData(for: artSnapshots[idx]) else { continue }
            let palette = ArtworkColorExtractor.uiThemePalette(from: data, maxColors: 3)
            colors.append(contentsOf: palette)
        }
        guard !colors.isEmpty else {
            logGenerator("playlistID=\(playlistID) phase=no-colors fallback=tinted")
            return tintedFallback(baseImage: baseImage)
        }

        let sorted = colors.sorted { luminance($0) < luminance($1) }
        let representative = deduped(sorted, maxCount: 5)
        let normalized = ensureLuminanceSpread(representative)
        let lut = buildLUT(from: normalized)
        return recolor(baseImage: baseImage, lut: lut) ?? tintedFallback(baseImage: baseImage)
    }

    private static nonisolated func artworkData(for snapshot: PlaylistArtworkSnapshot) -> Data? {
        if let artworkData = snapshot.artworkData, !artworkData.isEmpty {
            return artworkData
        }
        guard let artworkFileURL = snapshot.artworkFileURL else { return nil }
        return try? Data(contentsOf: artworkFileURL)
    }

    // MARK: - Stable Hash

    static nonisolated func stableHash(for string: String) -> Int {
        var hash: Int = 5381
        for byte in string.utf8 {
            hash = (hash &* 33) ^ Int(byte)
        }
        return abs(hash)
    }

    private static nonisolated func sampleIndices(from hash: Int, count: Int, total: Int) -> [Int] {
        var result: [Int] = []
        var seen = Set<Int>()
        var h = hash
        while result.count < count {
            let idx = abs(h) % total
            if seen.insert(idx).inserted {
                result.append(idx)
            }
            h = (h &* 1_664_525) &+ 1_013_904_223
        }
        return result
    }

    /// Varied sample indices for manual regeneration - produces different results each time.
    private static nonisolated func variedSampleIndices(seed: Int, count: Int, total: Int) -> [Int] {
        var result: [Int] = []
        var seen = Set<Int>()
        // Use a different hash mixing for variety
        var h = seed &+ 0x9E3779B9  // Golden ratio additive
        while result.count < count {
            // LCG parameters for good distribution
            h = (h &* 1_103_515_245) &+ 12_345
            let idx = abs(h) % total
            if seen.insert(idx).inserted {
                result.append(idx)
            }
        }
        return result
    }

    static func contentSignature(tracks: [Track]) -> String {
        let sortedIDs = tracks.map(\.id.uuidString).sorted().joined()
        return String(stableHash(for: sortedIDs))
    }

    private static nonisolated func luminance(_ color: NSColor) -> CGFloat {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return 0 }
        return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
    }

    private static nonisolated func deduped(_ colors: [NSColor], maxCount: Int) -> [NSColor] {
        var result: [NSColor] = []
        for color in colors {
            let lum = luminance(color)
            if !result.contains(where: { abs(luminance($0) - lum) < 0.08 }) {
                result.append(color)
                if result.count == maxCount { break }
            }
        }
        return result.isEmpty ? Array(colors.prefix(maxCount)) : result
    }

    /// Ensures the palette spans at least a minimum luminance range.
    /// If all colors collapse into a narrow band, injects a dark and light anchor
    /// so the grayscale base pattern remains visible after recoloring.
    private static nonisolated func ensureLuminanceSpread(_ colors: [NSColor]) -> [NSColor] {
        guard !colors.isEmpty else { return colors }
        let lums = colors.map { luminance($0) }
        let minLum = lums.min()!
        let maxLum = lums.max()!
        let spread = maxLum - minLum

        // If spread is already decent, return as-is
        if spread >= 0.25 { return colors }

        // Derive dark and light anchors from the midpoint color
        let midColor = colors[colors.count / 2]
        guard let rgb = midColor.usingColorSpace(.deviceRGB) else { return colors }

        let darkAnchor = NSColor(
            calibratedRed: rgb.redComponent * 0.25,
            green: rgb.greenComponent * 0.25,
            blue: rgb.blueComponent * 0.25,
            alpha: 1
        )
        let lightAnchor = NSColor(
            calibratedRed: min(1, rgb.redComponent * 0.5 + 0.5),
            green: min(1, rgb.greenComponent * 0.5 + 0.5),
            blue: min(1, rgb.blueComponent * 0.5 + 0.5),
            alpha: 1
        )

        var result = [darkAnchor] + colors + [lightAnchor]
        result.sort { luminance($0) < luminance($1) }
        return result
    }

    private static nonisolated func buildLUT(from colors: [NSColor]) -> [NSColor] {
        guard !colors.isEmpty else { return Array(repeating: .gray, count: 256) }
        var lut = [NSColor](repeating: .black, count: 256)
        for i in 0..<256 {
            let t = CGFloat(i) / 255.0
            lut[i] = interpolateColor(t: t, stops: colors)
        }
        return lut
    }

    private static nonisolated func interpolateColor(t: CGFloat, stops: [NSColor]) -> NSColor {
        let count = stops.count
        guard count > 1 else { return stops[0] }
        let scaled = t * CGFloat(count - 1)
        let lower = min(Int(scaled), count - 2)
        let upper = lower + 1
        let localT = scaled - CGFloat(lower)
        return blend(stops[lower], stops[upper], t: localT)
    }

    private static nonisolated func blend(_ a: NSColor, _ b: NSColor, t: CGFloat) -> NSColor {
        guard let ac = a.usingColorSpace(.deviceRGB),
              let bc = b.usingColorSpace(.deviceRGB) else { return a }
        return NSColor(
            calibratedRed: ac.redComponent + (bc.redComponent - ac.redComponent) * t,
            green: ac.greenComponent + (bc.greenComponent - ac.greenComponent) * t,
            blue: ac.blueComponent + (bc.blueComponent - ac.blueComponent) * t,
            alpha: 1.0
        )
    }

    private static nonisolated func recolor(baseImage: NSImage, lut: [NSColor]) -> NSImage? {
        guard let source = baseImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width = source.width
        let height = source.height
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }

        // The map is resolved to bytes once; per-pixel color objects made a
        // full-size cover take seconds.
        let map = lut.map { color -> (r: Int, g: Int, b: Int) in
            let device = color.usingColorSpace(.deviceRGB) ?? .gray
            let mapped = NSColor(
                calibratedRed: device.redComponent, green: device.greenComponent,
                blue: device.blueComponent, alpha: 1
            ).usingColorSpace(.deviceRGB) ?? device
            func byte(_ value: CGFloat) -> Int { Int(max(0, min(255, (value * 255).rounded()))) }
            return (byte(mapped.redComponent), byte(mapped.greenComponent), byte(mapped.blueComponent))
        }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        map.withUnsafeBufferPointer { map in
            for offset in stride(from: 0, to: width * height * 4, by: 4) {
                let alpha = Int(pixels[offset + 3])
                guard alpha > 0 else { continue }
                let gray = min(255, Int(pixels[offset]) * 255 / alpha)
                let color = map[gray]
                pixels[offset] = UInt8(color.r * alpha / 255)
                pixels[offset + 1] = UInt8(color.g * alpha / 255)
                pixels[offset + 2] = UInt8(color.b * alpha / 255)
            }
        }
        guard let output = context.makeImage() else { return nil }
        return NSImage(cgImage: output, size: NSSize(width: width, height: height))
    }

    /// One of the grayscale bases ("cov1" to "cov4") colored from dark to light.
    nonisolated static func cover(baseName: String, stops: [NSColor], maxPixel: Int) -> NSImage? {
        guard let base = ArtAssetLoader.shared.xcAssetImage(
            named: baseName, maxPixel: maxPixel, fallbackToProgrammaticArt: true
        ) else { return nil }
        return recolor(baseImage: base, lut: buildLUT(from: stops))
    }

    /// Loads a deterministic grayscale base image, trying all four bases if the primary fails.
    private static nonisolated func loadBaseImage(hash: Int) -> NSImage? {
        let baseNames = ["cov1", "cov2", "cov3", "cov4"]
        let primaryIndex = hash % 4
        // Try primary first, then the others as fallbacks
        for offset in 0..<4 {
            let name = baseNames[(primaryIndex + offset) % 4]
            if let image = ArtAssetLoader.shared.xcAssetImage(
                named: name,
                maxPixel: 2048,
                fallbackToProgrammaticArt: true
            ) {
                return image
            }
        }
        return nil
    }

    private static nonisolated func tintedFallback(baseImage: NSImage) -> NSImage? {
        let fallbackColors: [NSColor] = [
            NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.32, alpha: 1),   // dark anchor
            NSColor(calibratedRed: 0.22, green: 0.36, blue: 0.78, alpha: 1),
            NSColor(calibratedRed: 0.42, green: 0.58, blue: 0.88, alpha: 1),
            NSColor(calibratedRed: 0.72, green: 0.80, blue: 0.95, alpha: 1),
            NSColor(calibratedRed: 0.88, green: 0.91, blue: 0.98, alpha: 1),   // light anchor
        ]
        let lut = buildLUT(from: fallbackColors)
        let result = recolor(baseImage: baseImage, lut: lut)
        if result == nil {
            logGenerator("phase=tinted-fallback-recolor-failed")
        }
        return result
    }

    private static nonisolated func logGenerator(_ message: String) {
        print("🎨 [PlaylistArtworkGenerator] \(message)")
    }
}

@MainActor
final class DetailHeaderArtworkResolver {
    private let libraryService: LocalLibraryService
    private let paths: LibraryPaths
    private let generator = PlaylistArtworkGenerator.shared

    init(libraryService: LocalLibraryService) {
        self.libraryService = libraryService
        self.paths = libraryService.paths
    }

    /// Locates a playlist's persisted artwork without decoding it: `image`
    /// is nil and `fileURL` points at the file. Grids of covers use this and
    /// decode through `PlaylistArtworkPipeline`, off the main thread.
    func resolvePersistedFile(playlistID: UUID, selectionIdentity: String) -> ResolvedHeaderArtwork? {
        guard let file = libraryService.persistedPlaylistArtworkFile(playlistID: playlistID) else {
            return nil
        }
        return ResolvedHeaderArtwork(
            selectionIdentity: selectionIdentity,
            selectionType: .playlist,
            source: file.source == .custom ? .custom : .persistedGenerated,
            image: nil,
            fileURL: file.fileURL,
            generationSignature: nil
        )
    }

    func resolveImmediately(for request: DetailHeaderArtworkRequest) -> ResolvedHeaderArtwork? {
        switch request {
        case .playlist(let selectionIdentity, let playlistID, _):
            let record = libraryService.loadPlaylistArtworkRecord(playlistID: playlistID)

            if let custom = record.customArtwork {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .playlist,
                    source: .custom,
                    image: custom.image,
                    fileURL: custom.fileURL,
                    generationSignature: nil
                )
            }

            // Rule: Once generated artwork exists, it stays stable regardless of content changes.
            // Only manual user action can change it (import custom or explicit regenerate).
            if let generated = record.generatedArtwork {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .playlist,
                    source: .persistedGenerated,
                    image: generated.image,
                    fileURL: generated.fileURL,
                    generationSignature: nil
                )
            }

            return nil

        case .artist(let selectionIdentity, let entry, let tracks):
            if let data = entry.artworkData,
               let image = ArtworkLoader.headerPreviewImage(data: data, maxPixelSize: 320)
            {
                let fileURL = entry.artworkFileURL ?? entry.artworkFileName.map {
                    paths.artistFolderURL(for: entry.id).appendingPathComponent($0)
                }
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .artist,
                    source: .custom,
                    image: image,
                    fileURL: fileURL,
                    generationSignature: nil
                )
            }

            if let fileURL = entry.artworkFileURL ?? entry.artworkFileName.map({
                paths.artistFolderURL(for: entry.id).appendingPathComponent($0)
            }),
               let image = ArtworkLoader.headerPreviewImage(fileURL: fileURL, maxPixelSize: 320) {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .artist,
                    source: .custom,
                    image: image,
                    fileURL: fileURL,
                    generationSignature: nil
                )
            }

            let placeholderImage = ArtistArtworkGenerator.placeholderArtwork(
                artistName: entry.displayName,
                trackSources: tracks.map { $0.artistArtworkSource() },
                pixelSide: ArtistArtworkGenerator.headerPixelSide
            )
            return ResolvedHeaderArtwork(
                selectionIdentity: selectionIdentity,
                selectionType: .artist,
                source: .placeholder,
                image: placeholderImage,
                fileURL: nil,
                generationSignature: nil
            )

        case .album(let selectionIdentity, let entry, let fallbackImage):
            let artworkFileURL = entry.artworkFileURL ?? entry.artworkFileName.map {
                paths.albumFolderURL(for: entry.id).appendingPathComponent($0)
            }
            if let data = entry.artworkData,
               let image = ArtworkLoader.squareHeaderPreviewImage(data: data, maxPixelSize: 320) {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .album,
                    source: .custom,
                    image: image,
                    fileURL: artworkFileURL,
                    generationSignature: nil
                )
            }
            if let artworkFileURL,
               let image = ArtworkLoader.squareHeaderPreviewImage(
                fileURL: artworkFileURL,
                maxPixelSize: 320
               ) {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .album,
                    source: .custom,
                    image: image,
                    fileURL: artworkFileURL,
                    generationSignature: nil
                )
            }

            let fallbackPreview = entry.artworkData.flatMap {
                ArtworkLoader.squareHeaderPreviewImage(data: $0, maxPixelSize: 320)
            } ?? fallbackImage
            if let image = fallbackPreview {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .album,
                    source: .albumFallback,
                    image: image,
                    fileURL: nil,
                    generationSignature: nil
                )
            }

            return ResolvedHeaderArtwork(
                selectionIdentity: selectionIdentity,
                selectionType: .album,
                source: .placeholder,
                image: nil,
                fileURL: nil,
                generationSignature: nil
            )
        }
    }

    /// `priority` is the quality of service of the generation; background
    /// preparation passes its own so idle work does not run at user level.
    func resolveDeferredArtwork(
        for request: DetailHeaderArtworkRequest,
        priority: TaskPriority = .userInitiated
    ) async -> ResolvedHeaderArtwork? {
        switch request {
        case .playlist(let selectionIdentity, let playlistID, let tracks):
            // Existing artwork wins (Rule: artwork is stable). Return its file
            // undecoded; callers already decode from fileURL off the main thread.
            if let persisted = resolvePersistedFile(playlistID: playlistID, selectionIdentity: selectionIdentity) {
                return persisted
            }

            // No artwork exists - generate for first-time initialization only
            let snapshots = tracks.map { PlaylistArtworkSnapshot(track: $0) }

            guard let image = await generator.generateArtwork(
                playlistID: playlistID,
                snapshots: snapshots,
                priority: priority
            ) else {
                logResolver("selectionType=playlist selectionIdentity=\(playlistID) source=first-generation phase=generation-failed")
                return nil
            }

            // Double-check if artwork was created while we were generating (race condition)
            let postGenerationRecord = libraryService.loadPlaylistArtworkRecord(playlistID: playlistID)
            if let custom = postGenerationRecord.customArtwork {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .playlist,
                    source: .custom,
                    image: custom.image,
                    fileURL: custom.fileURL,
                    generationSignature: nil
                )
            }
            if let generated = postGenerationRecord.generatedArtwork {
                return ResolvedHeaderArtwork(
                    selectionIdentity: selectionIdentity,
                    selectionType: .playlist,
                    source: .persistedGenerated,
                    image: generated.image,
                    fileURL: generated.fileURL,
                    generationSignature: nil
                )
            }

            // Save the newly generated artwork
            let signature = PlaylistArtworkGenerator.contentSignature(tracks: tracks)
            libraryService.savePlaylistGeneratedArtwork(
                playlistID: playlistID,
                image: image,
                signature: signature
            )

            // Hand back the saved file like any later visit. The image just drawn is full size, and
            // a page of cards holding it kept several megabytes for each one.
            if let persisted = resolvePersistedFile(playlistID: playlistID, selectionIdentity: selectionIdentity) {
                return persisted
            }

            let generatedURL = paths.playlistGeneratedArtworkURL(for: playlistID)
            return ResolvedHeaderArtwork(
                selectionIdentity: selectionIdentity,
                selectionType: .playlist,
                source: .newlyGenerated,
                image: image,
                fileURL: generatedURL,
                generationSignature: nil
            )

        case .artist, .album:
            return nil
        }
    }

    private func logResolver(_ message: String) {
        print("🎨 [HeaderArtworkResolver] \(message)")
    }
}
