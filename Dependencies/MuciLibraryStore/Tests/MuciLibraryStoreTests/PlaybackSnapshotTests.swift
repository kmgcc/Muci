import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §8.5: what playback reads of a track, by ID, in one snapshot.
@Suite struct PlaybackSnapshotTests {
    typealias Fixture = CommandTests.Fixture

    @Test func managedMediaCarriesItsPathCompanionsAndStats() async throws {
        let f = try Fixture()
        let id = try await f.track("Song", artist: "A", album: "Al", file: "song.wv")
        let asset: String = try #require(try f.column("SELECT media_asset_id FROM track WHERE id = ?", [id]))
        try await f.store.pool.write { db in
            try db.execute(sql: "UPDATE library SET mode = 'managed'")
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability)
                VALUES ('L1', ?, 'managed', 'ab/x.wv', 1, 'available')
                """, arguments: [asset])
            try db.execute(sql: "INSERT INTO media_companion (media_asset_id, role, managed_path) VALUES (?, 'wvc', 'ab/x.wvc')", arguments: [asset])
            try db.execute(sql: """
                INSERT INTO track_stats (track_id, play_count, skip_count, like_state, effective_weight, last_played_at)
                VALUES (?, 4, 1, 'liked', 2.5, 99)
                """, arguments: [id])
        }
        let items = try f.store.playbackSnapshots([id, "missing"]).value
        let item = try #require(items.first)
        #expect(items.count == 1)
        #expect(item.title == "Song" && item.artist == "A" && item.album == "Al" && item.durationMs == 1000)
        #expect(item.segment == nil)
        #expect(item.locations.map(\.managedPath) == ["ab/x.wv"] && item.locations[0].isManaged)
        #expect(item.companions.map(\.role) == ["wvc"])
        #expect(item.stats.playCount == 4 && item.stats.skipCount == 1 && item.stats.likeState == "liked")
        #expect(item.stats.effectiveWeight == 2.5 && item.stats.lastPlayedAt == 99)
        #expect(f.store.managedMediaURL("ab/x.wv").path.hasSuffix("/Media/ab/x.wv"))
    }

    @Test func referencedLocationsPutThePrimaryFirst() async throws {
        let f = try Fixture()
        let id = try await f.track("Ref")
        let asset: String = try #require(try f.column("SELECT media_asset_id FROM track WHERE id = ?", [id]))
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO source (id, kind, display_name, root_bookmark, last_known_path, monitor_policy, status)
                VALUES ('S', 'directory', 'Music', x'01', '/Music', 'watch', 'online')
                """)
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, file_bookmark, last_known_path, is_primary, availability)
                VALUES ('A-alt', ?, 'referenced', x'02', '/Other/ref.flac', 0, 'available')
                """, arguments: [asset])
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, file_bookmark, last_known_path, is_primary, availability)
                VALUES ('Z-primary', ?, 'referenced', 'S', 'a/ref.flac', x'03', '/Music/a/ref.flac', 1, 'available')
                """, arguments: [asset])
        }
        let item = try #require(try f.store.playbackSnapshots([id]).value.first)
        #expect(item.locations.map(\.id) == ["Z-primary", "A-alt"])
        #expect(item.locations[0].sourceID == "S" && item.locations[0].relativePath == "a/ref.flac" && item.locations[0].bookmark == Data([3]))
        #expect(!item.locations[1].isPrimary && item.locations[1].lastKnownPath == "/Other/ref.flac")
        let roots = try f.store.playbackSourceRoots()
        #expect(roots == [PlaybackSourceRoot(id: "S", kind: "directory", bookmark: Data([1]), lastKnownPath: "/Music", status: "online")])
    }

    @Test func segmentsTellCueFromSACDByTheFile() async throws {
        let f = try Fixture()
        let cue = try await f.track("Cue 2", file: "disc.flac", asset: "CUE", segment: 2)
        let sacd = try await f.track("SACD 1", file: "disc.iso", asset: "ISO", segment: 1)
        try await f.store.pool.write { db in
            try db.execute(sql: "UPDATE track SET segment_length = 300, segment_timescale = 75 WHERE id = ?", arguments: [cue])
            try db.execute(sql: "UPDATE track SET segment_length = 150, segment_timescale = 75, segment_area = '1' WHERE id = ?", arguments: [sacd])
            try db.execute(sql: "INSERT INTO media_companion (media_asset_id, role, source_id, relative_path) VALUES ('CUE', 'cue', NULL, 'disc.cue')")
        }
        let items = try f.store.playbackSnapshots([sacd, cue]).value
        #expect(items.map(\.id) == [sacd, cue])
        #expect(items[0].segment == PlaybackSegment(kind: .sacd, index: 1, start: 1000, length: 150, timescale: 75, area: 1))
        #expect(items[1].segment == PlaybackSegment(kind: .cue, index: 2, start: 2000, length: 300, timescale: 75, area: nil))
        #expect(items[1].companions.first?.relativePath == "disc.cue")
        #expect(items[1].stats.playCount == 0 && items[1].stats.likeState == "none")
    }
}
