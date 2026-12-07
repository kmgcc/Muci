//
//  LibraryThumbnails.swift
//  kmgccc_player
//
//  List thumbnails of a v2 library (design §6.2): stored in the database
//  as small variants, made from the original on first need, decoded off
//  the main thread. Rows name artwork by hash, so a changed cover is a new
//  key and nothing needs invalidating.
//

import AppKit
import MuciLibraryStore
import Observation

@MainActor
@Observable
final class LibraryThumbnails {
    @ObservationIgnored private let service: ThumbnailService
    /// One at a time: two requests never make the same thumbnail twice.
    @ObservationIgnored private let queue = DispatchQueue(label: "muci.library.thumbnails", qos: .userInitiated)

    init(store: LibraryStore) {
        service = ThumbnailService(store: store)
    }

    func image(for hash: String) async -> NSImage? {
        await images(for: [hash])[hash]
    }

    /// One read for a screenful; missing ones are made from the originals.
    func images(for hashes: [String]) async -> [String: NSImage] {
        guard !hashes.isEmpty else { return [:] }
        let service = self.service
        let images = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try service.thumbnails(for: hashes))
                } catch {
                    Log.error("[Thumbnails] read failed: \(error)", category: .library)
                    continuation.resume(returning: [:])
                }
            }
        }
        return images.mapValues { NSImage(cgImage: $0, size: .zero) }
    }

    /// Writes thumbnails made since the last batch; the session calls it before closing.
    func flush() async {
        let service = self.service
        await withCheckedContinuation { continuation in
            queue.async {
                do { try service.flush() } catch { Log.error("[Thumbnails] flush failed: \(error)", category: .library) }
                continuation.resume()
            }
        }
    }
}
