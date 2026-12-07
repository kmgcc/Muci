import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §8.1 query forms A, F/G custom order, K, L and the §8.2
/// dependency rules phase 4 models rely on.
@Suite struct QueryLayerTests {
    typealias Fixture = CommandTests.Fixture

    @Test func detailShowsEverySourceAndTheEffectiveOne() async throws {
        let f = try Fixture()
        let id = try await f.track("Embedded", artist: "A、B", album: "Al")
        try await f.store.setTrackMetadata([id], ["title": .text("Typed"), "genreTags": .textList(["Rock"])], source: .user(at: 2))
        try await f.store.setTrackMetadata([id], ["title": .text("Net")], source: .network(provider: "qqmusic", confidence: 0.8, at: 3))
        let detail = try #require(try f.store.trackDetail(id)).value
        #expect(detail.row.title == "Typed")
        let titles = try #require(detail.values["title"])
        #expect(titles.count == 3)
        #expect(titles.first?.isEffective == true && titles.first?.value == .text("Typed") && titles.first?.source.origin == "user")
        #expect(titles.contains { $0.source.provider == "qqmusic" && !$0.isEffective })
        #expect(detail.values["genreTags"]?.first?.value == .textList(["Rock"]))
        #expect(detail.credits.map(\.name) == ["A", "B"])
        #expect(detail.media.originalFileName == "Embedded.flac")
        #expect(detail.genre == "Rock")
        #expect(try f.store.trackDetail("missing") == nil)
    }

    @Test func albumCustomOrderPutsSavedTracksFirst() async throws {
        let f = try Fixture()
        var ids: [String] = []
        for (n, title) in ["a", "b", "c"].enumerated() {
            let id = try await f.track(title, artist: "X", album: "Same")
            try await f.store.pool.write { db in try db.execute(sql: "UPDATE track SET added_at = ? WHERE id = ?", arguments: [n, id]) }
            ids.append(id)
        }
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [ids[0]])!
        let order = { try f.store.trackIDs(scope: .album(album), sort: .custom).value }
        #expect(try order() == ids)
        let batch = try await f.store.setCustomOrder(.album(album), itemIDs: [ids[2], ids[0]])
        #expect(try order() == [ids[2], ids[0], ids[1]])
        let dependency = ChangeDependency(membership: .album(album), orderedBy: .custom)
        #expect(dependency.listAffected(by: try #require(batch)))
        #expect(!ChangeDependency(membership: .album(album), orderedBy: .title).listAffected(by: batch!))
    }

    @Test func playlistPagesSeeTheirEntryChanges() async throws {
        let f = try Fixture()
        let a = try await f.track("a")
        let playlist = try await f.store.createPlaylist(name: "P")
        let batch = try #require(try await f.store.addToPlaylist(playlist, trackIDs: [a]))
        #expect(ChangeDependency(membership: .playlist(playlist), orderedBy: .custom).listAffected(by: batch))
        #expect(!ChangeDependency(membership: .playlist("other"), orderedBy: .custom).listAffected(by: batch))
        #expect(ChangeDependency(collections: [.playlists]).collectionsAffected(by: batch))
        #expect(!ChangeDependency(collections: [.albums]).collectionsAffected(by: batch))
    }

    @Test func currentTrackSeesStatsOnlyWhenAsked() async throws {
        let f = try Fixture()
        let a = try await f.track("a")
        let b = try await f.track("b")
        let played = try #require(try await f.store.updateStats([a]) { _, stats in stats.playCount += 1 })
        #expect(ChangeDependency(stats: true, tracks: [a]).tracksAffected(by: played) == [a])
        #expect(ChangeDependency(tracks: [a]).tracksAffected(by: played).isEmpty)
        // A list without statistics is untouched by playback.
        #expect(!ChangeDependency(membership: .all, orderedBy: .title, rows: true).affected(by: played, visible: [a, b]))
        let edited = try #require(try await f.store.setTrackMetadata([b], ["title": .text("B2")], source: .user(at: 2)))
        #expect(ChangeDependency(tracks: [b]).tracksAffected(by: edited) == [b])
    }

    @Test func externalPlaybackMatchesByTitleThenScores() async throws {
        let f = try Fixture()
        let right = try await f.track("Song", artist: "Singer", album: "Record")
        let other = try await f.track("song", artist: "Someone Else", album: "Other")
        _ = try await f.track("Different")
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE track SET duration_ms = 200000 WHERE id = ?", arguments: [right]) }
        let matches = try f.store.matchTracks(title: "SONG", artist: "Singer feat. X", album: "record", durationMs: 201_000)
        #expect(matches.map(\.id) == [right, other])
        #expect(matches[0].score == 1)
        #expect(try f.store.matchTracks(title: "Nothing", artist: nil, album: nil, durationMs: nil).isEmpty)
    }

    @Test func enumerationWalksEveryTrackInBatches() async throws {
        let f = try Fixture()
        var expected = Set<String>()
        for n in 0..<7 { expected.insert(try await f.track("t\(n)")) }
        var seen: [String] = []
        var batches = 0
        try f.store.enumerateTrackIDs(batchSize: 3) { batch in batches += 1; seen += batch; return true }
        #expect(Set(seen) == expected && seen.count == 7 && batches == 3)
        var first: [String] = []
        try f.store.enumerateTrackIDs(batchSize: 3) { batch in first = batch; return false }
        #expect(first.count == 3)
    }
}
