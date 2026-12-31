//
//  ArtworkAssetSnapshot.swift
//  myPlayer2
//
//  kmgccc_player - Immutable snapshot of extracted artwork data
//  Caches colors and images to prevent redundant extraction.
//

import AppKit
import Foundation
import MuciColor

public final class ArtworkAssetSnapshot: NSObject, Sendable {
    public nonisolated let trackID: UUID
    public nonisolated let artworkChecksum: UInt64
    public nonisolated let thumbnailImage: NSImage?
    public nonisolated let fullImage: NSImage?
    public nonisolated let dominantColor: NSColor?
    public nonisolated let accentColor: NSColor?
    public nonisolated let palette: [NSColor]
    public nonisolated let richPalette: [NSColor]
    public nonisolated let averageColor: NSColor?
    public nonisolated let analysis: ArtworkColorAnalysis?
    let extractedAt: Date
    
    public nonisolated var cacheKey: String {
        Self.cacheKey(trackID: trackID, artworkChecksum: artworkChecksum)
    }

    /// Build the canonical cache key without holding a snapshot instance. The
    /// extractor's `cacheVersion` is folded in so a colour-algorithm bump
    /// invalidates every previously stored entry automatically.
    nonisolated static func cacheKey(trackID: UUID, artworkChecksum: UInt64) -> String {
        "\(ArtworkColorExtractor.cacheVersion)-\(trackID.uuidString)-\(artworkChecksum)"
    }
    
    nonisolated init(
        trackID: UUID,
        artworkChecksum: UInt64,
        thumbnailImage: NSImage? = nil,
        fullImage: NSImage? = nil,
        dominantColor: NSColor? = nil,
        accentColor: NSColor? = nil,
        palette: [NSColor] = [],
        richPalette: [NSColor] = [],
        averageColor: NSColor? = nil,
        analysis: ArtworkColorAnalysis? = nil
    ) {
        self.trackID = trackID
        self.artworkChecksum = artworkChecksum
        self.thumbnailImage = thumbnailImage
        self.fullImage = fullImage
        self.dominantColor = dominantColor
        self.accentColor = accentColor
        self.palette = palette
        self.richPalette = richPalette
        self.averageColor = averageColor
        self.analysis = analysis
        self.extractedAt = Date()
        super.init()
    }

    public nonisolated func replacing(fullImage: NSImage?) -> ArtworkAssetSnapshot {
        ArtworkAssetSnapshot(
            trackID: trackID,
            artworkChecksum: artworkChecksum,
            thumbnailImage: thumbnailImage,
            fullImage: fullImage,
            dominantColor: dominantColor,
            accentColor: accentColor,
            palette: palette,
            richPalette: richPalette,
            averageColor: averageColor,
            analysis: analysis
        )
    }
}
