import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Plays in other players have a file of their own, beside every library.
@Suite struct ExternalPlayStoreTests {
    private func play(_ title: String, key: String, at playedAt: Int64) -> ExternalPlay {
        var play = ExternalPlay(player: "com.example.player", songKey: key, title: title, playedAt: playedAt)
        (play.artist, play.durationMs, play.playedMs, play.endedAt) = ("A", 200_000, 90_000, playedAt + 100_000)
        (play.endPositionMs, play.utcOffsetSeconds, play.attributes) = (95_000, 28_800, #"{"genreNames":["Pop"]}"#)
        return play
    }

    @Test func playsComeBackAndOneSongIsKeptOnce() async throws {
        let place = unusedLibraryURL()
        let store = ExternalPlayStore(directory: place)
        #expect(!FileManager.default.fileExists(atPath: place.path))
        var first = play("Song", key: "k", at: 1000), again = play("Song (Live)", key: "k", at: 2000)
        first.album = "Al"
        again.match = .init(libraryID: "L", trackID: "T")
        try await store.record(first)
        try await store.record(again)
        try await store.record(again)
        try await store.record(play("Other", key: "o", at: 500))

        // Opened anew, as after a restart.
        let plays = try await ExternalPlayStore(directory: place).plays()
        #expect(plays.map(\.playedAt) == [2000, 1000, 500])
        // What the player no longer says of the song is not lost.
        again.album = "Al"
        #expect(plays.first == again)
        #expect(plays[1].match == nil && plays[1].title == "Song (Live)")
    }

    @Test func aFileOfANewerVersionIsLeftAlone() async throws {
        let place = unusedLibraryURL()
        try await ExternalPlayStore(directory: place).record(play("Song", key: "k", at: 1))
        let file = place.appendingPathComponent(ExternalPlayStore.fileName).path
        let queue = try DatabaseQueue(path: file)
        try await queue.write { try $0.execute(sql: "PRAGMA user_version = 9") }
        await #expect(throws: CommandError.self) { try await ExternalPlayStore(directory: place).record(self.play("Two", key: "l", at: 2)) }
        #expect(try await queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM play") } == 1)
    }
}
