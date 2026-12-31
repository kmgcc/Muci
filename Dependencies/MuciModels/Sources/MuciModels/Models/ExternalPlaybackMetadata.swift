//
//  ExternalPlaybackMetadata.swift
//  myPlayer2
//
//  Raw/effective metadata and cache models for external playback sources.
//

import Foundation
import MuciMetadata

public struct ExternalPlaybackRawMetadata: Codable, Equatable, Sendable {
    public var source: PlaybackSource
    public var persistentID: String?
    public var title: String
    public var artist: String
    public var album: String?
    public nonisolated var duration: Double

    public nonisolated init(
        source: PlaybackSource,
        persistentID: String? = nil,
        title: String,
        artist: String,
        album: String? = nil,
        duration: Double
    ) {
        self.source = source
        self.persistentID = persistentID
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
    }

    public var stableKey: String {
        if let persistentID, !persistentID.isEmpty {
            return "\(source.rawValue):pid:\(persistentID)"
        }
        let normalizedTitle = ExternalPlaybackTextNormalizer.normalizedKey(title)
        let normalizedArtist = ExternalPlaybackTextNormalizer.normalizedKey(artist)
        let durationBucket = Int((duration / 2).rounded()) * 2
        return "\(source.rawValue):meta:\(normalizedTitle)|\(normalizedArtist)|\(durationBucket)"
    }
}

public struct ExternalPlaybackEffectiveMetadata: Codable, Equatable, Sendable {
    public nonisolated var title: String
    public nonisolated var artist: String
    public nonisolated var album: String?
    public var usesOverride: Bool

    public nonisolated init(title: String, artist: String, album: String? = nil, usesOverride: Bool) {
        self.title = title
        self.artist = artist
        self.album = album
        self.usesOverride = usesOverride
    }
}

public nonisolated struct ExternalPlaybackMatchOverride: Codable, Equatable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var manuallySelectedLyrics: String?
    public var manuallySelectedLyricsSource: String?
    public var lyricsTimeOffsetMs: Double?
    public var updatedAt: Date

    public init(
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        manuallySelectedLyrics: String? = nil,
        manuallySelectedLyricsSource: String? = nil,
        lyricsTimeOffsetMs: Double? = nil,
        updatedAt: Date
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.manuallySelectedLyrics = manuallySelectedLyrics
        self.manuallySelectedLyricsSource = manuallySelectedLyricsSource
        self.lyricsTimeOffsetMs = lyricsTimeOffsetMs
        self.updatedAt = updatedAt
    }

    /// `manuallySelectedLyrics` is nil when there is no manual lyrics decision
    /// (fall back to local/auto), an empty string when explicitly cleared
    /// (suppress fallback, show no lyrics), and non-empty text when locked.
    /// An explicit clear is a meaningful override state, so it must NOT count
    /// toward `isEmpty` or it would be dropped on save.
    public var isEmpty: Bool {
        (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && manuallySelectedLyrics == nil
            && lyricsTimeOffsetMs == nil
    }

    public var fingerprint: String {
        [
            title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        ].joined(separator: "|")
    }

    public var manualLyricsFingerprint: String {
        let text = manuallySelectedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = manuallySelectedLyricsSource ?? ""
        return "\(text.count):\(text.hashValue):\(source)"
    }
}

public struct ExternalPlaybackMatchResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case matched
        case noResult
        case lowConfidenceRejected
    }

    public nonisolated var status: Status
    public nonisolated var trackID: UUID?
    public nonisolated var confidence: Double
    public nonisolated var reason: String

    public nonisolated init(status: Status, trackID: UUID? = nil, confidence: Double, reason: String) {
        self.status = status
        self.trackID = trackID
        self.confidence = confidence
        self.reason = reason
    }
}

public struct ExternalPlaybackTrackCandidate: Sendable {
    public nonisolated var id: UUID
    public nonisolated var title: String
    public nonisolated var artist: String
    public nonisolated var album: String
    public nonisolated var duration: Double

    public nonisolated init(id: UUID, title: String, artist: String, album: String, duration: Double) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
    }
}

public struct ExternalPlaybackCacheRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int
    public var stableKey: String
    public var input: ExternalPlaybackRawMetadata
    public var effective: ExternalPlaybackEffectiveMetadata
    public var overrideFingerprint: String?
    public var libraryFingerprint: String
    public var matchResult: ExternalPlaybackMatchResult
    public var artworkSource: String?
    public var lyricsSource: String?
    public var networkArtworkFileName: String?
    public var networkLyrics: String?
    public var manualLyricsFingerprint: String?
    public var createdAt: Date
    public var updatedAt: Date

    public nonisolated init(
        version: Int,
        stableKey: String,
        input: ExternalPlaybackRawMetadata,
        effective: ExternalPlaybackEffectiveMetadata,
        overrideFingerprint: String? = nil,
        libraryFingerprint: String,
        matchResult: ExternalPlaybackMatchResult,
        artworkSource: String? = nil,
        lyricsSource: String? = nil,
        networkArtworkFileName: String? = nil,
        networkLyrics: String? = nil,
        manualLyricsFingerprint: String? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.version = version
        self.stableKey = stableKey
        self.input = input
        self.effective = effective
        self.overrideFingerprint = overrideFingerprint
        self.libraryFingerprint = libraryFingerprint
        self.matchResult = matchResult
        self.artworkSource = artworkSource
        self.lyricsSource = lyricsSource
        self.networkArtworkFileName = networkArtworkFileName
        self.networkLyrics = networkLyrics
        self.manualLyricsFingerprint = manualLyricsFingerprint
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isCurrentVersion: Bool {
        version == Self.currentVersion
    }
}

public struct ExternalPlaybackResolution {
    public var raw: ExternalPlaybackRawMetadata
    public var effective: ExternalPlaybackEffectiveMetadata
    public var stableKey: String
    public var matchedTrack: Track?
    public var matchResult: ExternalPlaybackMatchResult
    public var cacheRecord: ExternalPlaybackCacheRecord
    public var cacheHit: Bool

    public nonisolated init(
        raw: ExternalPlaybackRawMetadata,
        effective: ExternalPlaybackEffectiveMetadata,
        stableKey: String,
        matchedTrack: Track? = nil,
        matchResult: ExternalPlaybackMatchResult,
        cacheRecord: ExternalPlaybackCacheRecord,
        cacheHit: Bool
    ) {
        self.raw = raw
        self.effective = effective
        self.stableKey = stableKey
        self.matchedTrack = matchedTrack
        self.matchResult = matchResult
        self.cacheRecord = cacheRecord
        self.cacheHit = cacheHit
    }
}
