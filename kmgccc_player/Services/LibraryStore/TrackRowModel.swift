//
//  TrackRowModel.swift
//  kmgccc_player
//
//  What a row of a track list shows.
//

import AppKit

struct TrackRowModel: Identifiable, Equatable {
    let id: UUID
    let title: String
    let artist: String
    let lyricSnippetLine: String?
    let lyricSnippetStartTime: Double?
    let lyricHighlightRanges: [SearchHighlightRange]
    let durationText: String
    let artworkData: Data?
    let artworkFileURL: URL?
    let artworkIdentity: String
    /// A library song's cover, read from the thumbnails; `artworkData` and
    /// `artworkFileURL` are then nil.
    let artworkHash: String?
    let isMissing: Bool
    /// Row identity can differ from the track identity for event timelines
    /// (for example, two history records for the same song). Artwork requests
    /// must still use the real track ID for cache reuse.
    let artworkTrackID: UUID
    /// `nil` when the file has not been read.
    let audioQuality: AudioQuality?

    init(
        id: UUID,
        title: String,
        artist: String,
        lyricSnippetLine: String?,
        lyricSnippetStartTime: Double?,
        lyricHighlightRanges: [SearchHighlightRange],
        durationText: String,
        artworkData: Data?,
        artworkFileURL: URL?,
        artworkIdentity: String,
        artworkHash: String? = nil,
        isMissing: Bool,
        artworkTrackID: UUID? = nil,
        audioQuality: AudioQuality? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.lyricSnippetLine = lyricSnippetLine
        self.lyricSnippetStartTime = lyricSnippetStartTime
        self.lyricHighlightRanges = lyricHighlightRanges
        self.durationText = durationText
        self.artworkData = artworkData
        self.artworkFileURL = artworkFileURL
        self.artworkIdentity = artworkIdentity
        self.artworkHash = artworkHash
        self.isMissing = isMissing
        self.artworkTrackID = artworkTrackID ?? id
        self.audioQuality = audioQuality
    }

    static func == (lhs: TrackRowModel, rhs: TrackRowModel) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.lyricSnippetLine == rhs.lyricSnippetLine
            && lhs.lyricSnippetStartTime == rhs.lyricSnippetStartTime
            && lhs.lyricHighlightRanges == rhs.lyricHighlightRanges
            && lhs.durationText == rhs.durationText
            && lhs.artworkIdentity == rhs.artworkIdentity
            && lhs.isMissing == rhs.isMissing
            && lhs.artworkTrackID == rhs.artworkTrackID
            && lhs.audioQuality == rhs.audioQuality
    }

    var highArtworkCacheKey: String {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let side = max(1, Constants.Layout.artworkSmallSize) * max(1, scale)
        return "\(artworkIdentity)|rowHigh|\(Int(side))x\(Int(side))"
    }
}

nonisolated struct SearchHighlightRange: Sendable, Hashable {
    let location: Int
    let length: Int

    init(location: Int, length: Int) {
        self.location = max(0, location)
        self.length = max(0, length)
    }
}
