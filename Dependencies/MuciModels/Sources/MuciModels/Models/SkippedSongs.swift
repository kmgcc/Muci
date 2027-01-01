//
//  SkippedSongs.swift
//  kmgccc_player
//
//  Songs playback had to leave out, and why.
//

import Foundation

public struct SkippedSongs: Equatable, Sendable {
    public struct Song: Equatable, Sendable, Identifiable {
        public let id: UUID
        public let title: String
        public let artist: String
        public let reason: String

        public nonisolated init(id: UUID, title: String, artist: String, reason: String) {
            self.id = id
            self.title = title
            self.artist = artist
            self.reason = reason
        }
    }

    public var songs: [Song]
    /// Playback found another song.
    public var goesOn: Bool
    /// The song that was to play last, before others were passed over.
    public private(set) var wanted: UUID?

    public nonisolated init(songs: [Song], goesOn: Bool) {
        self.songs = songs
        self.goesOn = goesOn
        wanted = songs.first?.id
    }

    /// Takes in what followed; a song is listed once, with the last reason.
    public mutating func add(_ next: SkippedSongs) {
        let ids = Set(next.songs.map(\.id))
        songs = songs.filter { !ids.contains($0.id) } + next.songs
        goesOn = next.goesOn
        wanted = next.wanted
    }

    /// In the order to try them again.
    public var retryOrder: [UUID] {
        let ids = songs.map(\.id)
        return ids.filter { $0 == wanted } + ids.filter { $0 != wanted }
    }

    /// The reason, if all of them share it.
    public var commonReason: String? {
        let reasons = Set(songs.map(\.reason))
        return reasons.count == 1 ? reasons.first : nil
    }
}

/// What the listener can look up about songs that did not play or arrive.
public struct SongProblems: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case playback, download }

    public let kind: Kind
    public var songs: [SkippedSongs.Song]

    public nonisolated init(kind: Kind, songs: [SkippedSongs.Song]) {
        self.kind = kind
        self.songs = songs
    }
    public var id: String { kind.rawValue }
}

extension SkippedSongs.Song {
    @MainActor
    public init(_ track: Track, reason: String) {
        self.init(id: track.id, title: track.title, artist: track.artist, reason: reason)
    }
}
