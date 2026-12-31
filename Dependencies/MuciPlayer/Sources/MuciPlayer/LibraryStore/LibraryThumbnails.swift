//
//  LibraryThumbnails.swift
//  kmgccc_player
//
//  List thumbnails of a library (design §6.2): stored in the database
//  as small variants, made from the original on first need, decoded off
//  the main thread. Rows name artwork by hash, so a changed cover is a new
//  key and nothing needs invalidating.
//

import AppKit
import MuciFoundation
import MuciLibraryStore
import MuciTheme
import Observation

@MainActor
@Observable
public final class LibraryThumbnails {
    private nonisolated struct Request: Hashable, Sendable {
        let hash: String
        /// Longest side in pixels; `nil` keeps the stored size.
        let pixelSize: Int?
    }

    /// Bumped when covers change, for views that name a song, not its cover.
    public private(set) var revision = 0

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let service: ThumbnailService
    /// Colours taken from covers, by hash; `nil` for a cover without one.
    @ObservationIgnored private var accents: [String: NSColor?] = [:]
    /// The stored size; larger covers come from the original file.
    @ObservationIgnored let storedPixelSize: Int
    /// The name the stored size has in the database.
    @ObservationIgnored let variant: String
    /// One at a time: two requests never make the same thumbnail twice.
    @ObservationIgnored private let queue = DispatchQueue(label: "muci.library.thumbnails", qos: .userInitiated)
    @ObservationIgnored private var waiting: [Request: [CheckedContinuation<NSImage?, Never>]] = [:]
    @ObservationIgnored private var batchScheduled = false
    @ObservationIgnored private var isClosed = false

    init(store: LibraryStore) {
        self.store = store
        service = ThumbnailService(store: store)
        storedPixelSize = service.maxPixel
        variant = service.variant
    }

    /// One cover. Rows ask one by one as they appear; requests made in the
    /// same main-actor turn are read together, scaled to `pixelSize` so a
    /// small row keeps a small bitmap.
    public func image(for hash: String, pixelSize: Int? = nil) async -> NSImage? {
        guard !isClosed else { return nil }
        return await withCheckedContinuation { continuation in
            guard !isClosed else {
                continuation.resume(returning: nil)
                return
            }
            waiting[Request(hash: hash, pixelSize: pixelSize), default: []].append(continuation)
            guard !batchScheduled else { return }
            batchScheduled = true
            Task { @MainActor [weak self] in
                await Task.yield()
                await self?.runBatch()
            }
        }
    }

    /// A song's cover and its colour, for queues, which hold songs only.
    public func cover(ofTrack id: UUID, pixelSize: Int) async -> (image: NSImage, hash: String)? {
        guard !isClosed else { return nil }
        let hash = try? await store.reading { try $0.trackRows([id.uuidString]).first?.artworkHash }
        guard !isClosed, !Task.isCancelled, let hash, let image = await image(for: hash, pixelSize: pixelSize) else { return nil }
        return (image, hash)
    }

    /// The colour a row takes from its cover: the stored one, or read from
    /// the cover while the background pass has not reached it.
    public func accent(for hash: String) async -> NSColor? {
        guard !isClosed else { return nil }
        if let known = accents[hash] { return known }
        let stored = try? await store.reading { try $0.artworkColors([hash])[hash].flatMap(StoredArtworkColors.decode) }
        guard !isClosed else { return nil }
        let color: NSColor?
        if let stored {
            color = stored.color
        } else {
            guard let cover = await image(for: hash) else { return nil }
            color = await Task.detached(priority: .utility) { ArtworkAssetStore.rowAccentColor(fromThumbnail: cover) }.value
        }
        guard !isClosed else { return nil }
        if accents.count > 4_000 { accents.removeAll() }
        accents[hash] = .some(color)
        return color
    }

    func coversChanged() { revision &+= 1 }

    /// A screenful at the stored size; also warms the service cache for
    /// rows that ask next.
    public func images(for hashes: [String]) async -> [String: NSImage] {
        guard !isClosed else { return [:] }
        let images = await read(Set(hashes.map { Request(hash: $0, pixelSize: nil) }))
        return Dictionary(uniqueKeysWithValues: images.map { ($0.key.hash, $0.value) })
    }

    /// Writes thumbnails made since the last batch; safe to call while the session stays open.
    func flush() async {
        let service = self.service
        await withCheckedContinuation { continuation in
            queue.async {
                do { try service.flush() } catch { Log.error("[Thumbnails] flush failed: \(error)", category: .library) }
                continuation.resume()
            }
        }
    }

    func close() async {
        isClosed = true
        drainWaiting()
        await flush()
    }

    private func drainWaiting() {
        let pending = waiting
        waiting.removeAll()
        batchScheduled = false
        for continuations in pending.values {
            for continuation in continuations { continuation.resume(returning: nil) }
        }
    }

    private func runBatch() async {
        batchScheduled = false
        let batch = waiting
        waiting.removeAll()
        guard !batch.isEmpty else { return }
        if isClosed {
            for continuations in batch.values {
                for continuation in continuations { continuation.resume(returning: nil) }
            }
            return
        }
        let images = await read(Set(batch.keys))
        for (request, continuations) in batch {
            let image = images[request]
            for continuation in continuations { continuation.resume(returning: image) }
        }
    }

    private func read(_ requests: Set<Request>) async -> [Request: NSImage] {
        guard !requests.isEmpty else { return [:] }
        let service = self.service
        let images = await withCheckedContinuation { (continuation: CheckedContinuation<[Request: CGImage], Never>) in
            queue.async {
                let stored: [String: CGImage]
                do {
                    stored = try service.thumbnails(for: Array(Set(requests.map(\.hash))))
                } catch {
                    Log.error("[Thumbnails] read failed: \(error)", category: .library)
                    stored = [:]
                }
                var result: [Request: CGImage] = [:]
                for request in requests {
                    guard let image = stored[request.hash] else { continue }
                    result[request] = request.pixelSize.flatMap { Self.scaled(image, to: $0) } ?? image
                }
                continuation.resume(returning: result)
            }
        }
        return images.mapValues { NSImage(cgImage: $0, size: .zero) }
    }

    /// `nil` when the image is already no larger than `pixelSize`.
    private nonisolated static func scaled(_ image: CGImage, to pixelSize: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard pixelSize > 0, longest > pixelSize else { return nil }
        let scale = Double(pixelSize) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
