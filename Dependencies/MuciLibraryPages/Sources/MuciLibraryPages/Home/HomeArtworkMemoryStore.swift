//
//  HomeArtworkMemoryStore.swift
//  myPlayer2
//
//  Bounded in-memory artwork cache shared by the Home sections.
//

import AppKit
import Foundation
import MuciInterface

@MainActor
public final class HomeArtworkMemoryStore {
    public static let shared = HomeArtworkMemoryStore()

    private var cache = CostBoundedCache<String, NSImage>(
        countLimit: 40,
        totalCostLimit: 6 * 1024 * 1024
    )

    func cachedImage(for key: String) -> NSImage? {
        cache.value(forKey: key)
    }

    func store(_ image: NSImage, for key: String) {
        cache.insert(image, forKey: key, cost: Self.estimatedCost(for: image))
    }

    public func clearMemory() {
        cache.removeAll()
    }

    /// Keys name the cover by the item's artwork identity, so a changed
    /// cover is a new key and nothing needs invalidating.
    static func heroCoverKey(identity: String) -> String {
        "hero-cover|\(identity)|480"
    }

    static func albumKey(identity: String, pixelSide: Int) -> String {
        "album|\(identity)|\(pixelSide)"
    }

    static func artistKey(identity: String, pixelSide: Int) -> String {
        "artist|\(identity)|\(pixelSide)"
    }

    static func rankKey(trackID: UUID, pixelSide: Int) -> String {
        "rank|\(trackID.uuidString)|\(pixelSide)"
    }

    static func rankPixelSide(for logicalSide: CGFloat) -> Int {
        max(68, Int(ceil(logicalSide * 2)))
    }

    static func playlistPreviewKey(trackID: UUID) -> String {
        "playlist-preview|\(trackID.uuidString)|96"
    }

    static func playlistHeaderKey(identity: String) -> String {
        "playlist-header|\(identity)"
    }

    private static func estimatedCost(for image: NSImage) -> Int {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let width = max(1, Int(ceil(image.size.width)))
        let height = max(1, Int(ceil(image.size.height)))
        return width * height * 4
    }
}
