import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// The preference score and the raw plays it is computed from.
@Suite struct ListeningScoreTests {
    typealias Fixture = CommandTests.Fixture

    private let day: Int64 = 86_400_000

    private func play(_ id: String, _ at: Int64, heard: Double = 1, outcome: String = "completed") -> PlaybackEventInput {
        PlaybackEventInput(trackID: id, playedAt: at, playedMs: Int64(heard * 1000), durationMs: 1000, outcome: outcome)
    }

    /// Statistics and event of one play, as playback writes them.
    private func record(_ store: LibraryStore, _ event: PlaybackEventInput) async throws {
        try await store.updateStats([event.trackID], event: event) { _, stats in
            stats.playCount += 1
            stats.totalPlayedMs += event.playedMs ?? 0
            stats.lastPlayedAt = event.playedAt
        }
    }

    private func score(_ store: LibraryStore, _ id: String) throws -> Double { try store.trackStats([id])[id]?.preferenceScore ?? 0 }

    @Test func daysCountMoreThanLoopsAndFade() {
        #expect(ListeningScore.value([(10, 1)], today: 10) == 1)
        #expect(ListeningScore.value([(10, 1)], today: 55) == 0.5)
        #expect(ListeningScore.value([(10, 7)], today: 10) == 3)
        #expect(ListeningScore.value([(8, 1), (9, 1), (10, 1), (10, 0)], today: 10) > 2.9)
        #expect(ListeningScore.day(3 * 3_600_000 + day, utcOffset: 0) == 0)
        #expect(ListeningScore.day(3 * 3_600_000 + day, utcOffset: 3600) == 1)
    }

    @Test func theRankingFollowsWhatIsHeard() async throws {
        let f = try Fixture()
        let steady = try await f.track("Steady"), looped = try await f.track("Looped"), skipped = try await f.track("Skipped")
        let now = LibraryStore.nowMs()
        for n in 0..<8 {
            try await record(f.store, play(steady, now - Int64(n) * day))
            try await record(f.store, play(looped, now - day))
            try await record(f.store, play(looped, now - day))
            for _ in 0..<4 { try await record(f.store, play(skipped, now - Int64(n) * day, heard: 0.05, outcome: "skipped")) }
        }
        let week = DateInterval(start: Date(timeIntervalSinceNow: -7 * 86_400), duration: 8 * 86_400)
        let ranking = try f.store.homeListening(week: week, calendar: .current).value.ranking
        #expect(ranking.map(\.id) == [steady, looped, skipped])
        #expect(ranking.map(\.playCount) == [8, 16, 32])
    }

    @Test func aNewDayRescoresEverySong() async throws {
        let f = try Fixture()
        let old = try await f.track("Old"), new = try await f.track("New")
        let now = LibraryStore.nowMs()
        try await record(f.store, play(old, now))
        try await f.store.pool.write { db in _ = try ListeningScore.refresh(db, [], now: now + 45 * day) }
        #expect(abs(try score(f.store, old) - 0.5) < 0.001)
        try await record(f.store, play(new, now))
        #expect(abs(try score(f.store, old) - 1) < 0.001)
        #expect(abs(try score(f.store, new) - 1) < 0.001)
    }

    @Test func aResetForgetsTheScoreAndKeepsTheRows() async throws {
        let f = try Fixture()
        let id = try await f.track("A"), untouched = try await f.track("B")
        try await record(f.store, play(id, LibraryStore.nowMs() - day))
        try await f.store.resetStats([id, untouched])
        #expect(try score(f.store, id) == 0)
        #expect(try f.store.playbackHistory().count == 1)
        #expect(try f.count("SELECT count(*) FROM track_stats WHERE track_id = ?", [untouched]) == 0)
        try await record(f.store, play(id, LibraryStore.nowMs() + 1000))
        #expect(abs(try score(f.store, id) - 1) < 0.001)
    }

    @Test func listeningWithoutRowsStillCounts() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        let now = LibraryStore.nowMs()
        for n in 0..<3 { try await record(f.store, play(id, now - Int64(n) * day)) }
        let before = try score(f.store, id)
        try await f.store.deletePlaybackHistory(before: Int64.max)
        let after = try score(f.store, id)
        #expect(after > 0 && after < before)
    }

    @Test func touchedSongsAreKeptAndCountNowhere() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        var event = play(id, 5_000_000_000, heard: 0.5, outcome: PlaybackEventInput.tooShort)
        event.details.startReason = "next"
        event.details.seeked = false
        event.details.utcOffsetSeconds = 28_800
        try await f.store.recordPlaybackEvent(event)
        #expect(try f.store.playbackHistory().isEmpty && f.store.playbackHistoryCount(before: Int64.max) == 0)
        #expect(try f.count("SELECT count(*) FROM playback_event WHERE outcome = 'too_short' AND start_reason = 'next' AND seeked = 0 AND utc_offset_s = 28800", []) == 1)

        event = play(id, 5_000_000_001)
        event.details.queueSource = "album-A"
        event.details.furthestMs = 1000
        try await f.store.recordPlaybackEvent(event)
        #expect(try f.store.playbackHistory().map(\.details) == [event.details])
    }

    /// A v2 library gets the columns and scores from the plays it has.
    @Test func upgradingScoresTheHistoryOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue: DatabasePool
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        queue = try DatabasePool(path: root.appendingPathComponent("v2.sqlite").path)
        try Schema.migrator(Array(Schema.steps.prefix(2))).migrate(queue)
        let now = LibraryStore.nowMs()
        try queue.write { db in
            try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES ('T', 'file', 'T.mp3', 0)")
            try db.execute(sql: """
                INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, has_artwork, added_at, updated_seq, search_seq)
                VALUES ('T', 'T', 't', 'a', 'al', x'00', 1000, 'available', 0, 0, 1, 1)
                """)
            try db.execute(sql: "INSERT INTO track_stats (track_id, play_count, total_played_ms, last_played_at, preference_score, effective_weight) VALUES ('T', 1, 1000, ?, -0.4, 0.8)", arguments: [now])
            try db.execute(sql: "INSERT INTO playback_event (track_id, played_at, played_ms, duration_ms) VALUES ('T', ?, 1000, 1000)", arguments: [now])
        }
        try Schema.migrator(Schema.steps).migrate(queue)
        let score = try queue.read { db in try Double.fetchOne(db, sql: "SELECT preference_score FROM track_stats") }
        #expect(abs((score ?? 0) - 1) < 0.001)
    }
}
