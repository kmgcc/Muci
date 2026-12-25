import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §13: what search finds, and that the index never misses a change.
@Suite struct SearchTests {
    typealias Fixture = CommandTests.Fixture

    func search(_ f: Fixture, batch: Int = 500) -> LibrarySearch {
        LibrarySearch(store: f.store, url: f.root.appendingPathComponent("Derived/Search.sqlite"), batchSize: batch)
    }

    @Test func findsByWhatPeopleType() async throws {
        let f = try Fixture()
        let sunny = try await f.track("晴天", artist: "周杰伦", album: "叶惠美")
        let blinding = try await f.track("Blinding Lights", artist: "The Weeknd", album: "After Hours")
        let cafe = try await f.track("Café del Mar", artist: "Énergy 52")
        try await f.store.setLyrics(sunny, format: .ttml, text: #"<tt><body><div><p begin="1.5s">故事的小黄花</p><p begin="3s">从出生那年就飘着</p></div></body></tt>"#,
                                    source: .user(at: 1))
        let search = search(f)
        #expect(try search.search("晴天").isPartial)
        #expect(try search.search("晴天").hits.map(\.id) == [sunny])
        await search.catchUp()
        func ids(_ text: String) throws -> [String] { try search.search(text).hits.map(\.id) }
        #expect(search.state == .ready)
        for text in ["晴天", "周杰伦", "晴", "周杰伦晴天", "晴天 周杰伦", "叶惠美", "晴天周"] { #expect(try ids(text).first == sunny, "\(text)") }
        for text in ["blinding lights", "BLINDING", "weeknd", "blindng lights", "lights weeknd", "blindinglights"] { #expect(try ids(text).first == blinding, "\(text)") }
        #expect(try ids("cafe del mar") == [cafe])
        #expect(try ids("energy").first == cafe)
        #expect(try ids("不存在的歌名").isEmpty)
        #expect(try ids("！？").isEmpty)

        let hit = try #require(try search.search("出生那年").hits.first)
        #expect(hit.id == sunny)
        #expect(hit.lyric == LyricMatch(line: "从出生那年就飘着", time: 3, highlights: [SearchHighlight(location: 1, length: 4)]))
        #expect(try search.search("出生").hits.first?.lyric?.time == 3)
        #expect(try search.search("出生那年", fields: [.title]).hits.isEmpty)
        #expect(try search.search("lights", within: [sunny]).hits.isEmpty)
        #expect(try search.search("lights", within: [blinding]).hits.count == 1)
        await search.close()
    }

    @Test func everyChangeReachesTheIndex() async throws {
        let f = try Fixture()
        var ids: [String] = []
        for n in 0..<7 { ids.append(try await f.track("Song \(n)", artist: "Band")) }
        // One command, one number, more songs than a batch takes.
        try await f.store.setTrackMetadata(ids, [.album: .text("Together")], source: .user(at: 1))
        let search = search(f, batch: 3)
        await search.catchUp()
        #expect(try search.search("together").hits.count == 7)

        try await f.store.setTrackMetadata(ids, [.album: .text("Apart")], source: .user(at: 2))
        try await f.store.setLyrics(ids[0], format: .text, text: "hidden words", source: .user(at: 2))
        try await f.store.removeTracks([ids[6]])
        await search.catchUp()
        #expect(try search.search("together").hits.isEmpty)
        #expect(try search.search("apart").hits.count == 6)
        #expect(try search.search("hidden words").hits.map(\.id) == [ids[0]])
        #expect(search.syncedSeq() == (try f.store.changeSeq()))
        try await f.store.resetLyrics(ids[0])
        await search.catchUp()
        #expect(try search.search("hidden words").hits.isEmpty)

        // Closed while the library changes: picked up at the next opening.
        await search.close()
        try await f.store.setTrackMetadata([ids[1]], [.title: .text("Meanwhile")], source: .user(at: 3))
        let again = self.search(f)
        await again.catchUp()
        #expect(try again.search("meanwhile").hits.map(\.id) == [ids[1]])
        await again.close()
    }

    @Test func followsByItself() async throws {
        let f = try Fixture()
        let search = search(f)
        search.start(debounce: .milliseconds(10))
        let id = try await f.track("Arrives Later")
        for _ in 0..<200 {
            if search.state == .ready, try !search.search("arrives later").hits.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try search.search("arrives later").hits.map(\.id) == [id])
        await search.close()
        #expect(search.state == .closed)
        #expect(try search.search("arrives").isPartial)
    }

    enum Damage: CaseIterable { case bytes, generation, version, tombstones, missing }

    @Test(arguments: Damage.allCases) func anIndexThatCannotBeTrustedIsRebuilt(_ damage: Damage) async throws {
        let f = try Fixture()
        let id = try await f.track("Keeps"), gone = try await f.track("Leaves")
        let first = search(f)
        await first.catchUp()
        await first.close()
        try await f.store.removeTracks([gone])
        switch damage {
        case .bytes: try Data(repeating: 7, count: 9000).write(to: first.url)
        case .generation: try await f.store.pool.write { db in try db.execute(sql: "UPDATE library SET generation = 'restored'") }
        case .version:
            let queue = try DatabaseQueue(path: first.url.path)
            try await queue.write { db in try db.execute(sql: "UPDATE search_meta SET tokenizer_version = 0") }
            try queue.close()
        case .tombstones: try f.store.removeTombstones(through: f.store.changeSeq())
        case .missing: try FileManager.default.removeItem(at: first.url)
        }
        let second = search(f)
        await second.catchUp()
        #expect(second.state == .ready)
        #expect(try second.search("keeps").hits.map(\.id) == [id])
        #expect(try second.search("leaves").hits.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("Derived/Search.rebuilding.sqlite").path))
        await second.close()
    }

    @Test func habitsBreakTiesOnly() async throws {
        let f = try Fixture()
        let a = try await f.track("Same", artist: "One"), b = try await f.track("Same", artist: "Two")
        let c = try await f.track("Nothing like it")
        try await f.store.pool.write { db in
            for id in [b, c] { try db.execute(sql: "INSERT OR REPLACE INTO track_stats (track_id, play_count, preference_score) VALUES (?, 500, 9)", arguments: [id]) }
        }
        let search = search(f)
        await search.catchUp()
        #expect(try search.search("same").hits.map(\.id) == [b, a])
        await search.close()
    }

    @Test func lyricsAreReadInAnyFormat() {
        #expect(LyricsText("[00:02.50]two\n[00:01]one\n[ar:x]", format: .lrc).lines.prefix(2) == ["one", "two"])
        #expect(LyricsText("[00:02.50][00:05]again", format: .lrc) == LyricsText(lines: ["again", "again"], times: [2.5, 5]))
        #expect(LyricsText("a\n\n  b  c ", format: .text) == LyricsText(lines: ["a", "b c"], times: []))
        #expect(LyricsText("<tt><body>broken <p>a &amp; b", format: .ttml).lines == ["broken a & b"])
    }

    @Test func creditsSyncSearchAndPruneStaleCustomPositions() async throws {
        let f = try Fixture()
        let id = try await f.track("Track", artist: "Alpha", album: "First")
        let (oldAlbum, alphaID) = try await f.store.pool.read { db in
            (try #require(try String.fetchOne(db, sql: "SELECT album_id FROM track WHERE id = ?", arguments: [id])),
             try #require(try String.fetchOne(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [id])))
        }
        try await f.store.setCustomOrder(.album(oldAlbum), itemIDs: [id])
        try await f.store.setCustomOrder(.artist(alphaID), itemIDs: [id])

        let search = search(f)
        await search.catchUp()

        // Moving to another album removes stale custom position from the old album.
        try await f.store.setTrackMetadata([id], [.album: .text("Second")], source: .user(at: 2))
        let oldAlbumPositions = try await f.store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM collection_custom_position WHERE scope_type = 'album' AND scope_id = ? AND item_id = ?",
                             arguments: [oldAlbum, id])
        }
        #expect(oldAlbumPositions == 0)

        // Updating credits via putCredits updates Search.sqlite and clears removed artist custom positions.
        try await f.store.applyTrackEdit([id], TrackEdit(credits: .some([CreditInput(name: "Beta", role: "composer")])))
        let oldArtistPositions = try await f.store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM collection_custom_position WHERE scope_type = 'artist' AND scope_id = ? AND item_id = ?",
                             arguments: [alphaID, id])
        }
        #expect(oldArtistPositions == 0)
        await search.catchUp()
        #expect(try search.search("Beta").hits.map(\.id) == [id])

        // Artist kept under another role keeps its custom position.
        let betaID = try await f.store.pool.read { db in
            try #require(try String.fetchOne(db, sql: "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [id]))
        }
        try await f.store.setCustomOrder(.artist(betaID), itemIDs: [id])
        try await f.store.applyTrackEdit([id], TrackEdit(credits: .some([CreditInput(name: "Beta", role: "primary")])))
        let betaPositions = try await f.store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM collection_custom_position WHERE scope_type = 'artist' AND scope_id = ? AND item_id = ?",
                             arguments: [betaID, id])
        }
        #expect(betaPositions == 1)
        await search.close()
    }

    @Test func multiWordTwoCharLyricsMatchAndObserversFinishOnClose() async throws {
        let f = try Fixture()
        let id = try await f.track("Ballad")
        try await f.store.setLyrics(id, format: .text, text: "再见了朋友\n明天再相遇", source: .user(at: 1))
        let search = search(f)
        await search.catchUp()
        #expect(try search.search("再见 明天", fields: [.lyrics]).hits.map(\.id) == [id])

        let stream = search.updates()
        let collector = Task {
            var states: [LibrarySearch.State] = []
            for await state in stream { states.append(state) }
            return states
        }
        try await Task.sleep(for: .milliseconds(20))
        await search.close()
        let states = await collector.value
        #expect(states.last == .closed)
    }

    @Test func burstChangesDoNotCascadeDebounceSleeps() async throws {
        let f = try Fixture()
        let search = search(f)
        search.start(debounce: .milliseconds(80))
        await search.catchUp()
        let start = ContinuousClock.now
        var ids: [String] = []
        for n in 0..<14 { ids.append(try await f.track("BurstSong\(n)")) }
        ids.append(try await f.track("ZebraFinalBeacon"))
        for _ in 0..<200 {
            if try search.search("ZebraFinalBeacon").hits.map(\.id) == [ids[14]] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - start
        #expect(try search.search("ZebraFinalBeacon").hits.map(\.id) == [ids[14]])
        #expect(elapsed < .milliseconds(900), "elapsed \(elapsed)")
        await search.close()
    }
}
