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
            for (track, plays, score, at, weight) in [("T0", 10, 5.0, inWeek, 2.0), ("T1", 3, 9.0, inWeek, 1.0), ("T2", 4, 1.0, lastWeek, 0.5)] {
                try db.execute(sql: """
                    INSERT INTO track_stats (track_id, play_count, total_played_ms, last_played_at, preference_score, effective_weight)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [track, plays, plays * 1000, at, score, weight])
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

    @Test func listeningFootprintFollowsV1Rules() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kathmandu")!   // +5:45
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let store = try makeStore(root, calendar: calendar, now: now)
        let week = calendar.dateInterval(of: .weekOfYear, for: now)!

        let listening = try store.homeListening(week: week, calendar: calendar).value
        #expect(listening.trackCount == 4)
        // Totals of the tracks last played this week.
        #expect(listening.weeklyPlayCount == 13)
        #expect(listening.weeklyPlayedMs == 13_000)
        #expect(listening.weeklyFavoriteArtist == "A")
        #expect(listening.weeklyFavoriteArtistPlays == 13)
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
            for at in [lateEvening, lateEvening.addingTimeInterval(20 * 60)] {
                try db.execute(sql: "INSERT INTO playback_event (track_id, played_at) VALUES ('T0', ?)",
                               arguments: [Int64(at.timeIntervalSince1970 * 1000)])
            }
        }
        let days = try store.homeListening(week: week, calendar: calendar).value.dailyPlays
        #expect(days == [firstDay: 1, calendar.date(byAdding: .day, value: 1, to: firstDay)!: 1])
    }

    @Test func featuredTrackAndPlaylistPreviews() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(root, calendar: .current, now: Date())

        let candidates = try store.homeHeroCandidates().value
        #expect(candidates == [HomeHeroCandidate(id: "T0", weight: 2.0), HomeHeroCandidate(id: "T2", weight: 0.5)])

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
