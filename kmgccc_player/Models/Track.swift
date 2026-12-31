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

nonisolated final class Track: Identifiable, Hashable, Equatable, @unchecked Sendable {
    var id: UUID

    // MARK: Shown values

    var title: String
    var artist: String
    var artistCredits: [TrackCredit]
    var album: String
    var albumArtist: String?
    var genreTags: [String]
    var releaseDate: Date?
    /// The album's identity in the library; empty when the song has none.
    var albumGroupKey: String
    /// Set for a song cut from a whole-disc file: songs with the same scope
    /// belong to one album, whatever their tags say.
    var programScope: String?
    /// Seconds.
    var duration: Double
    var addedAt: Date
    var importedAt: Date?
    /// Milliseconds, either way.
    var lyricsTimeOffsetMs: Double
    /// The song's own cover in the library; nil when it has none.
    var artworkHash: String?
    var hasLyrics: Bool

    // MARK: Media

    var mediaLocator: TrackMediaLocator
    var availability: TrackAvailability
    var audioProperties: TrackAudioProperties?
    /// Everything this recording can be played from, best first; empty when
    /// that is only the song's own file.
    var versions: [TrackAudioVersion] = []
    /// Another version that plays in place of the song's own file.
    private(set) var substitute: TrackAudioVersion?
    /// Properties of the actual stream, separate from the library's original.
    private var streamProperties: TrackAudioProperties?
    /// The library folder this song was read from.
    var libraryRootSnapshot: String

    init(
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

    static func == (lhs: Track, rhs: Track) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var isPlayable: Bool { availability.isPlayable }

    var hasArtwork: Bool { artworkHash != nil }

    /// False for a song that is only played: plays, likes and lookups are not
    /// recorded for it.
    let isInLibrary: Bool

    /// The part of the file this song plays; nil for a whole file.
    var mediaSelection: AudioMediaSelection? { own.mediaSelection }

    private var own: TrackAudioVersion { TrackAudioVersion(trackID: id, locator: mediaLocator, audioProperties: audioProperties, duration: duration) }

    /// What playback tries, in order.
    var playbackVersions: [TrackAudioVersion] { versions.isEmpty ? [own] : versions }
    /// What plays, or played last.
    var playing: TrackAudioVersion {
        var version = substitute ?? own
        if let streamProperties { version.audioProperties = streamProperties }
        return version
    }

    func play(version trackID: UUID, streamProperties: TrackAudioProperties? = nil) {
        substitute = trackID == id ? nil : versions.first { $0.trackID == trackID }
        self.streamProperties = streamProperties
    }
}

enum TrackLyricsDraft {
    struct Storage: Equatable {
        let ttmlText: String?
        let plainText: String?
    }

    static func storage(from editorText: String) -> Storage {
        let trimmed = editorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, LyricsFormatSupport.validateTTML(trimmed).isValid else {
            return Storage(ttmlText: nil, plainText: nil)
        }
        return Storage(ttmlText: trimmed, plainText: nil)
    }
}
