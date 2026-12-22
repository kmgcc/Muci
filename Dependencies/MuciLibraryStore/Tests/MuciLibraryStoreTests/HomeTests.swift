import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

@Suite struct HomeTests {
    /// Tracks T0…T3 by artist A, A, B, B; T0 and T2 have covers, T3 is
    /// missing. Stats: T0 10 plays score 5 played this week; T1 3 plays
    /// score 9 played this week; T2 4 plays score 1 last week; T3 none.
    private func makeStore(_ root: URL, calendar: Calendar, now: Date) throws -> LibraryStore {
        let store = try LibraryStore.create(at: root, name: "Home")
        let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)!
        let inWeek = Int64(thisWeek.start.timeIntervalSince1970 * 1000) + 3_600_000
        let lastWeek = Int64(thisWeek.start.timeIntervalSince1970 * 1000) - 86_400_000
        _ = try store.command { db, _ in
            try db.execute(sql: "INSERT INTO resource (hash, kind, storage, ext, byte_size) VALUES ('h0', 'image', 'file', 'jpg', 10), ('h2', 'image', 'file', 'png', 10)")
            try db.execute(sql: "INSERT INTO album (id, canonical_key, display_title, updated_seq) VALUES ('AL', 'al', 'Album', 1)")
            let artists = ["A", "A", "B", "B"]
            for index in 0..<4 {
                let id = "T\(index)"
                try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', ?, 0)", arguments: [id, "\(id).mp3"])
                try db.execute(sql: """
                    INSERT INTO track (id, media_asset_id, album_id, title, artist_display, album_title, title_sort, duration_ms, availability, has_artwork, added_at, updated_seq, search_seq)
                    VALUES (?, ?, 'AL', ?, ?, 'Album', ?, 1000, ?, ?, 0, 1, 1)
                    """, arguments: [id, id, "t\(index)", artists[index], store.collation.key("t\(index)"),
                                     index == 3 ? "missing" : "available", index == 0 || index == 2])
            }
            for (track, hash) in [("T0", "h0"), ("T2", "h2")] {
                try db.execute(sql: "INSERT INTO resource_link (owner_type, owner_id, role, resource_hash, origin, selected_by) VALUES ('track', ?, 'artwork', ?, 'embedded', 'auto')",
                               arguments: [track, hash])
            }
            for (track, plays, score, at) in [("T0", 10, 5.0, inWeek), ("T1", 3, 9.0, inWeek), ("T2", 4, 1.0, lastWeek)] {
                try db.execute(sql: """
                    INSERT INTO track_stats (track_id, play_count, total_played_ms, last_played_at, preference_score)
                    VALUES (?, ?, ?, ?, ?)
                    """, arguments: [track, plays, plays * 1000, at, score])
            }
            try db.execute(sql: "INSERT INTO metadata_value (entity_type, entity_id, field, value, origin, selected_by) VALUES ('album', 'AL', 'description', 'About the album', 'legacy', 'auto')")
            try db.execute(sql: "INSERT INTO metadata_value (entity_type, entity_id, field, value, origin, selected_by) VALUES ('track', 'T2', 'description', ' Own words ', 'legacy', 'auto')")
            try db.execute(sql: "INSERT INTO playlist (id, name, artwork_mode) VALUES ('P', 'Mix', 'none'), ('Q', 'Empty', 'none')")
            for (index, track) in ["T2", "T0", "T1", "T3"].enumerated() {
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, manual) VALUES ('P', ?, ?, 1)", arguments: [track, index])
            }
        }
        return store
    }

    @Test func theListeningFootprintComesFromThePlays() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kathmandu")!   // +5:45
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let store = try makeStore(root, calendar: calendar, now: now)
        let week = calendar.dateInterval(of: .weekOfYear, for: now)!

        let listening = try store.homeListening(week: week, calendar: calendar).value
        #expect(listening.trackCount == 4)
        // Lifetime totals say nothing about this week.
        #expect(listening.weeklyPlayCount == 0 && listening.weeklyPlayedMs == 0 && listening.weeklyFavoriteArtist == nil)
        #expect(listening.ranking.map(\.id) == ["T1", "T0", "T2"])
        #expect(listening.ranking.first?.playCount == 3)
        #expect(listening.ranking.map(\.artworkHash) == [nil, "h0", "h2"])

        // No history yet: each track's plays land on its last day.
        let firstDay = calendar.startOfDay(for: week.start.addingTimeInterval(3600))
        #expect(listening.dailyPlays[firstDay] == 13)
        #expect(listening.dailyPlays.values.reduce(0, +) == 17)

        // With history, days come from the events in local time.
        let lateEvening = calendar.date(bySettingHour: 23, minute: 50, second: 0, of: firstDay)!
        _ = try store.command { db, _ in
            // Two short plays of A, a long one of B, one only touched, one last week.
            let plays: [(String, Date, Int, String?)] = [
                ("T0", lateEvening, 200, nil), ("T0", lateEvening.addingTimeInterval(20 * 60), 300, "skipped"),
                ("T2", lateEvening, 900, "completed"), ("T1", lateEvening, 100, "too_short"),
                ("T1", week.start.addingTimeInterval(-3600), 1000, "completed")
            ]
            for (track, at, played, outcome) in plays {
                try db.execute(sql: "INSERT INTO playback_event (track_id, played_at, played_ms, duration_ms, outcome) VALUES (?, ?, ?, 1000, ?)",
                               arguments: [track, Int64(at.timeIntervalSince1970 * 1000), played, outcome])
            }
        }
        let played = try store.homeListening(week: week, calendar: calendar).value
        #expect(played.dailyPlays == [firstDay: 2, calendar.date(byAdding: .day, value: 1, to: firstDay)!: 1,
                                      calendar.date(byAdding: .day, value: -1, to: firstDay)!: 1])
        #expect(played.weeklyPlayCount == 3 && played.weeklyPlayedMs == 1400)
        #expect(played.weeklyFavoriteArtist == "B" && played.weeklyFavoriteArtistPlays == 1)

        _ = try store.command { db, _ in try db.execute(sql: "UPDATE track_stats SET like_state = 'disliked' WHERE track_id = 'T1'") }
        #expect(try store.homeListening(week: week, calendar: calendar).value.ranking.map(\.id) == ["T0", "T2"])
    }

    @Test func featuredTrackAndPlaylistPreviews() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(root, calendar: .current, now: Date())

        let candidates = try store.homeHeroCandidates().value
        #expect(candidates.map(\.id) == ["T0", "T2"] && candidates.map(\.stats.playCount) == [10, 4] && candidates[0].durationMs == 1000)
        #expect(try store.playedShuffleCandidates().map(\.id) == ["T0", "T1", "T2"])

        let hero = try #require(try store.homeHero("T0").value)
        #expect(hero.track.title == "t0")
        #expect(hero.description == "About the album")
        #expect(hero.artwork?.hash == "h0")
        #expect(hero.artwork?.url.pathExtension == "jpg")
        #expect(try store.homeHero("T2").value?.description == "Own words")
        #expect(try store.homeHero("T1").value?.artwork == nil)
        #expect(try store.homeHero("nope").value == nil)

        // Available tracks with a cover, best liked first.
        let previews = try store.playlistPreviews(["P", "Q"], limit: 8).value
        #expect(previews["P"]?.map(\.id) == ["T0", "T2"])
        #expect(previews["Q"] == nil)
        #expect(try store.playlistPreviews(["P"], limit: 1).value["P"]?.map(\.id) == ["T0"])
    }
}
