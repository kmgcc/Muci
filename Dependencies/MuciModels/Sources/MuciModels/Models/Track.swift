//
//  Track.swift
//  kmgccc_player
//
//  One song as the player carries it: what the queue, the player and the
//  lyrics need without another read. Everything else a page shows comes from
//  the library database.
//

import Foundation
import MuciAudio

public nonisolated final class Track: Identifiable, Hashable, Equatable, @unchecked Sendable {
    public internal(set) var id: UUID

    // MARK: Shown values

    public var title: String
    public var artist: String
    public var artistCredits: [TrackCredit]
    public var album: String
    public var albumArtist: String?
    public var genreTags: [String]
    public var releaseDate: Date?
    /// The album's identity in the library; empty when the song has none.
    public var albumGroupKey: String
    /// Set for a song cut from a whole-disc file: songs with the same scope
    /// belong to one album, whatever their tags say.
    public var programScope: String?
    /// Seconds.
    public var duration: Double
    public var addedAt: Date
    public var importedAt: Date?
    /// Milliseconds, either way.
    public var lyricsTimeOffsetMs: Double
    /// The song's own cover in the library; nil when it has none.
    public var artworkHash: String?
    public var hasLyrics: Bool

    // MARK: Media

    public var mediaLocator: TrackMediaLocator
    public var availability: TrackAvailability
    public var audioProperties: TrackAudioProperties?
    /// Everything this recording can be played from, best first; empty when
    /// that is only the song's own file.
    public var versions: [TrackAudioVersion] = []
    /// Another version that plays in place of the song's own file.
    private(set) var substitute: TrackAudioVersion?
    /// Properties of the actual stream, separate from the library's original.
    private var streamProperties: TrackAudioProperties?
    /// The library folder this song was read from.
    public internal(set) var libraryRootSnapshot: String

    public init(
        id: UUID = UUID(),
        title: String,
        artist: String = "",
        artistCredits: [TrackCredit]? = nil,
        album: String = "",
        albumArtist: String? = nil,
        genreTags: [String] = [],
        releaseDate: Date? = nil,
        albumGroupKey: String = "",
        programScope: String? = nil,
        duration: Double = 0,
        addedAt: Date = Date(),
        importedAt: Date? = nil,
        lyricsTimeOffsetMs: Double = 0,
        artworkHash: String? = nil,
        hasLyrics: Bool = false,
        mediaLocator: TrackMediaLocator = .referenced(ReferencedFileLocator(fileBookmarkData: Data(), lastKnownPath: "")),
        availability: TrackAvailability = .available,
        audioProperties: TrackAudioProperties? = nil,
        libraryRootSnapshot: String = "",
        isInLibrary: Bool = true
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.artistCredits = artistCredits ?? TrackCredit.fallback(for: artist)
        self.album = album
        self.albumArtist = albumArtist
        self.genreTags = genreTags
        self.releaseDate = releaseDate
        self.albumGroupKey = albumGroupKey
        self.programScope = programScope
        self.duration = duration
        self.addedAt = addedAt
        self.importedAt = importedAt ?? addedAt
        self.lyricsTimeOffsetMs = lyricsTimeOffsetMs
        self.artworkHash = artworkHash
        self.hasLyrics = hasLyrics
        self.mediaLocator = mediaLocator
        self.availability = availability
        self.audioProperties = audioProperties
        self.libraryRootSnapshot = libraryRootSnapshot
        self.isInLibrary = isInLibrary
    }

    public static func == (lhs: Track, rhs: Track) -> Bool { lhs.id == rhs.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var isPlayable: Bool { availability.isPlayable }

    public var hasArtwork: Bool { artworkHash != nil }

    /// False for a song that is only played: plays, likes and lookups are not
    /// recorded for it.
    public let isInLibrary: Bool

    /// The part of the file this song plays; nil for a whole file.
    public var mediaSelection: AudioMediaSelection? { own.mediaSelection }

    private var own: TrackAudioVersion { TrackAudioVersion(trackID: id, locator: mediaLocator, audioProperties: audioProperties, duration: duration) }

    /// What playback tries, in order.
    public var playbackVersions: [TrackAudioVersion] { versions.isEmpty ? [own] : versions }
    /// What plays, or played last.
    public var playing: TrackAudioVersion {
        var version = substitute ?? own
        if let streamProperties { version.audioProperties = streamProperties }
        return version
    }

    public func play(version trackID: UUID, streamProperties: TrackAudioProperties? = nil) {
        substitute = trackID == id ? nil : versions.first { $0.trackID == trackID }
        self.streamProperties = streamProperties
    }
}

public enum TrackLyricsDraft {
    public struct Storage: Equatable {
        public let ttmlText: String?
        let plainText: String?
    }

    public static func storage(from editorText: String) -> Storage {
        let trimmed = editorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, LyricsFormatSupport.validateTTML(trimmed).isValid else {
            return Storage(ttmlText: nil, plainText: nil)
        }
        return Storage(ttmlText: trimmed, plainText: nil)
    }
}
