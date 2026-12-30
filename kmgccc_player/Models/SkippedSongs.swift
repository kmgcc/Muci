//
//  SkippedSongs.swift
//  kmgccc_player
//
//  Songs playback had to leave out, and why.
//

import Foundation

struct SkippedSongs: Equatable, Sendable {
    struct Song: Equatable, Sendable, Identifiable {
        let id: UUID
        let title: String
        let artist: String
        let reason: String
    }

    var songs: [Song]
    /// Playback found another song.
    var goesOn: Bool

    /// Takes in what followed; a song is listed once, with the last reason.
    mutating func add(_ next: SkippedSongs) {
        let ids = Set(next.songs.map(\.id))
        songs = songs.filter { !ids.contains($0.id) } + next.songs
        goesOn = next.goesOn
    }
}

/// What the listener can look up about songs that did not play or arrive.
struct SongProblems: Equatable, Sendable, Identifiable {
    enum Kind: String, Sendable { case playback, download }

    let kind: Kind
    var songs: [SkippedSongs.Song]
    var id: String { kind.rawValue }
}

extension SkippedSongs.Song {
    @MainActor
    init(_ track: Track, reason: String) {
        self.init(id: track.id, title: track.title, artist: track.artist, reason: reason)
    }
}
