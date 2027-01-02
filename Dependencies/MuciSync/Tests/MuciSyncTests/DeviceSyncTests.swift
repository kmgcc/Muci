import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore
@testable import MuciSync

/// A Mac with its own library of the same server.
struct Mac: Sendable {
    let store: LibraryStore
    let service: any DeviceSyncService

    /// What the server has itself.
    static let lyrics: Set<String> = ["3"]

    init(_ connection: (any DeviceSyncService, epoch: String), songs: ClosedRange<Int> = 1...4) async throws {
        store = try LibraryStore.create(at: FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)"), name: "L", mode: "referenced")
        service = connection.0
        let server = UUID().uuidString
        try await store.saveServer(ServerRecord(id: server, pluginID: "p", displayName: "Home", account: "me", routes: [URL(string: "http://nas.local")!]))
        try await list(songs)
        try await store.saveDeviceSync(DeviceSync(id: "S", kind: "test", serverID: server, url: URL(string: "http://nas.local:4534")!, deviceID: "D", epoch: connection.epoch))
    }

    var server: String { get throws { try store.servers()[0].id } }

    func list(_ songs: ClosedRange<Int>, removesGone: Bool = false) async throws {
        let server = try server
        _ = try await store.putServerSongs(songs.map {
            ServerSong(id: "\($0)", title: "Song \($0)", artists: ["Artist \($0 % 3)"], album: "Album \($0 % 3)", milliseconds: Int64($0) * 10_000, bytes: Int64($0) * 1000)
        }, server: server)
        try await store.finishServerCatalog(server, listed: Set(songs.map(String.init)), removesGone: removesGone)
    }

    @discardableResult
    func sync(_ question: @escaping DeviceSyncRound.Question = { if case .lyrics(let item) = $0 { Mac.lyrics.contains(item) } else { false } }) async throws -> DeviceSyncRound.Report {
        try await DeviceSyncRound("S", in: store, with: service, question: question).run()
    }

    func track(_ item: Int) throws -> String {
        try #require(try store.pool.read { try String.fetchOne($0, sql: "SELECT t.id FROM track t JOIN media_location ml USING (media_asset_id) WHERE ml.remote_item_id = ?", arguments: ["\(item)"]) })
    }

    func id(_ type: String, of item: Int) throws -> String {
        let track = try track(item)
        return try #require(try store.pool.read {
            try String.fetchOne($0, sql: type == "album" ? "SELECT album_id FROM track WHERE id = ?" : "SELECT artist_id FROM track_artist WHERE track_id = ?", arguments: [track])
        })
    }

    func title(_ item: Int) throws -> String { try #require(try store.trackRows([track(item)]).first).title }

    func lyrics(_ item: Int) throws -> String? {
        try store.pool.read { [track = try track(item)] db in
            try Data.fetchOne(db, sql: "SELECT data FROM resource_link JOIN resource_data ON hash = resource_hash WHERE owner_id = ? AND role LIKE 'lyrics.%'", arguments: [track])
        }.map { String(decoding: $0, as: UTF8.self) }
    }

    func setTitle(_ item: Int, _ title: String, at time: Int64 = LibraryStore.nowMs()) async throws {
        try await store.setTrackMetadata([track(item)], [.title: .text(title)], source: .user(at: time))
    }

    /// All that can be told apart, by what both Macs know it by.
    func everything() throws -> [String] {
        try store.pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT 'track ' || ml.remote_item_id || ' ' || t.title || '|' || t.artist_display || '|' || t.album_title || '|' || t.lyrics_offset_ms
                  || '|' || coalesce(t.genre, '') || '|' || coalesce(t.year, '') || '|' || t.has_lyrics || t.has_artwork
                  || '|' || (SELECT group_concat(role || credited_name, ',') FROM (SELECT * FROM track_artist WHERE track_id = t.id ORDER BY role, position))
                FROM track t JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'link ' || ml.remote_item_id || l.role || coalesce(l.resource_hash, '-') || l.selected_by
                FROM resource_link l JOIN track t ON t.id = l.owner_id JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'stats ' || ml.remote_item_id || '|' || s.play_count || '|' || s.complete_play_count || '|' || s.skip_count || '|' || s.quick_skip_count
                  || '|' || s.total_played_ms || '|' || coalesce(s.last_played_at, '') || '|' || s.like_state || '|' || coalesce(s.counted_from, '')
                FROM track_stats s JOIN track t ON t.id = s.track_id JOIN media_location ml USING (media_asset_id)
                WHERE s.play_count + s.total_played_ms + s.skip_count != 0 OR s.like_state != 'none'
                UNION ALL SELECT 'play ' || event_uuid || '|' || played_at || '|' || coalesce(played_ms, '') || '|' || coalesce(title, '') || '|' || remote_item_id || '|' || (track_id IS NULL)
                FROM playback_event WHERE remote_item_id IS NOT NULL
                UNION ALL SELECT 'sort ' || scope_type || sort_key || sort_order FROM collection_order
                UNION ALL SELECT 'number ' || ml.remote_item_id || n.number FROM album_track_number n JOIN track t ON t.id = n.track_id JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'version ' || (SELECT group_concat(k, ',') FROM (SELECT ml.remote_item_id AS k FROM recording_version v JOIN track t ON t.id = v.track_id
                  JOIN media_location ml USING (media_asset_id) WHERE v.recording_id = r.recording_id ORDER BY 1)) FROM (SELECT DISTINCT recording_id FROM recording_version) r
                UNION ALL SELECT 'apart ' || min(a.remote_item_id, b.remote_item_id) || ',' || max(a.remote_item_id, b.remote_item_id) FROM recording_separation s
                  JOIN track t ON t.id = s.track_id JOIN media_location a ON a.media_asset_id = t.media_asset_id
                  JOIN track o ON o.id = s.other_id JOIN media_location b ON b.media_asset_id = o.media_asset_id
                UNION ALL SELECT 'removed ' || remote_item_id FROM server_removed_item
                UNION ALL SELECT 'match ' || ml.remote_item_id || x.provider || x.value FROM track_external_id x JOIN track t ON t.id = x.owner_id JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'video ' || ml.remote_item_id || l.variant || coalesce(l.motion_hash, '-') || coalesce(l.loop_start_ms, '') || l.selected_by
                FROM motion_link l JOIN track t ON t.id = l.owner_id JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'measured ' || ml.remote_item_id || x.kind || x.algorithm_version || CAST(x."values" AS TEXT)
                FROM audio_analysis x JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'aligned ' || ml.remote_item_id || x.motion_hash || coalesce(x.offset_ms, '-') || x.matched FROM motion_alignment x JOIN media_location ml USING (media_asset_id)
                UNION ALL SELECT 'artist ' || a.canonical_name || v.field || v.value || v.selected_by FROM artist a JOIN metadata_value v ON v.entity_id = a.id
                UNION ALL SELECT 'artist ' || a.canonical_name || coalesce(l.resource_hash, '-') || l.selected_by FROM artist a JOIN resource_link l ON l.owner_id = a.id
                UNION ALL SELECT 'album ' || a.display_title || a.primary_artist_canonical_name || v.field || v.value || v.selected_by FROM album a JOIN metadata_value v ON v.entity_id = a.id
                UNION ALL SELECT 'album ' || a.display_title || a.primary_artist_canonical_name || coalesce(l.resource_hash, '-') || l.selected_by FROM album a JOIN resource_link l ON l.owner_id = a.id
                ORDER BY 1
                """)
        }
    }
}

let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

/// Until nothing moves any more, then once more on each: nothing may be sent
/// back and forth.
func settle(_ macs: Mac...) async throws {
    for _ in 1...3 { for mac in macs { try await mac.sync() } }
    for mac in macs {
        let report = try await mac.sync()
        #expect(report.sent == 0 && report.received == 0 && !report.isIncomplete)
        #expect(try !mac.store.hasDeviceSyncChanges("S"))
    }
    let first = try macs[0].everything()
    for mac in macs.dropFirst() {
        let other = try mac.everything()
        #expect(other == first, "\(other.filter { !first.contains($0) }) instead of \(first.filter { !other.contains($0) })")
    }
}

func online(_ provider: String = "qq", at time: Int64 = 1000) -> ValueSource { .network(provider: provider, itemID: "9", confidence: 0.9, at: time) }

@Suite struct DeviceSyncTests {
    private func macs(_ count: Int = 2) async throws -> [Mac] {
        var result: [Mac] = []
        for connection in try await Services.make(count) { result.append(try await Mac(connection)) }
        return result
    }

    /// What is small goes at once, a pile of files bit by bit.
    @Test func aRoundSendsOnlySoManyFiles() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        for item in 1...4 { try await a.store.setLyrics(a.track(item), format: .lrc, text: "words \(item)", source: .user(at: 1000)) }
        try await a.setTitle(4, "Renamed")
        func round() async throws -> DeviceSyncRound.Report {
            try await DeviceSyncRound("S", in: a.store, with: a.service, fileLimit: 3) { _ in false }.run()
        }
        let first = try await round()
        #expect(first.filesLeft == 1 && !first.isIncomplete)
        try await b.sync()
        #expect(try b.title(4) == "Renamed")
        #expect(try (1...4).filter { try b.lyrics($0) != nil }.count == 3)
        #expect(try a.store.hasDeviceSyncChanges("S"))

        #expect(try await round().filesLeft == 0)
        try await b.sync()
        #expect(try (1...4).allSatisfy { try b.lyrics($0) == "words \($0)" })
        let last = try await round()
        #expect(last.sent == 0 && last.filesLeft == 0)
    }

    /// Stopped while it waits, it goes on from there another time.
    @Test func aRoundThatWaitsCanBeStopped() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.setTitle(1, "Renamed")
        await #expect(throws: CancellationError.self) {
            _ = try await DeviceSyncRound("S", in: a.store, with: a.service, pause: { throw CancellationError() }) { _ in false }.run()
        }
        try await a.sync()
        try await b.sync()
        #expect(try b.title(1) == "Renamed")
    }

    @Test func changesMadeApartComeTogether() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.setTitle(1, "新歌名")
        try await a.store.setTrackMetadata([a.track(1)], [.lyricsTimeOffsetMs: .integer(-250), .genreTags: .textList(["Jazz", "Soul"])], source: .user(at: 5000))
        let cover = try a.store.storeArtwork(data: png, ext: "png")
        try await a.store.setArtwork(.track(a.track(2)), hash: cover, source: .userFile(path: "/Users/me/Pictures/cover.png", at: 5000))
        try await a.store.setArtwork(.artist(a.id("artist", of: 1)), hash: cover, source: online())
        try await b.store.setLyrics(b.track(1), format: .ttml, text: "<tt>词</tt>", source: online())
        try await b.store.setLyrics(b.track(4), format: .lrc, text: nil, source: .user(at: 5000))
        try await b.store.setAlbumMetadata([b.id("album", of: 2)], [.description: .text("About"), .releaseYear: .integer(1999)], source: online())
        try await settle(a, b)
        #expect(try b.title(1) == "新歌名" && a.lyrics(1) == "<tt>词</tt>")
        #expect(try a.store.artwork.url(hash: cover, ext: "png").path.isEmpty == false && FileManager.default.fileExists(atPath: b.store.artwork.url(hash: cover, ext: "png").path))
        // Where a file lay on one Mac is nobody else's business.
        #expect(try await b.store.pool.read { try String.fetchAll($0, sql: "SELECT source_url FROM resource_link WHERE source_url IS NOT NULL") }.isEmpty)
    }

    @Test func theLaterEditWinsAndTheUsersChoiceComesFirst() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.setTitle(1, "Later", at: 3000)
        try await b.setTitle(1, "Earlier", at: 2000)
        try await a.store.setLyrics(a.track(2), format: .ttml, text: "mine", source: .user(at: 1000))
        try await b.store.setLyrics(b.track(2), format: .ttml, text: "found", source: online(at: 9000))
        try await settle(a, b)
        #expect(try b.title(1) == "Later" && b.lyrics(2) == "mine")
        // Both knew of it, and both changed it again.
        try await a.setTitle(1, "A2", at: 6000)
        try await b.setTitle(1, "B2", at: 7000)
        try await settle(a, b)
        #expect(try a.title(1) == "B2")
    }

    @Test func onlyWhatTheServerLacksIsSent() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        for song in [3, 4] { try await a.store.setLyrics(a.track(song), format: .ttml, text: "found \(song)", source: online()) }
        // From the server itself.
        try await a.store.setLyrics(a.track(1), format: .ttml, text: "server", source: .network(provider: a.server, at: 1))
        let asked = Counter()
        let report = try await a.sync { asked.add(); return $0 == .lyrics(item: "3") }
        #expect(report.sent == 1 && report.unneeded == 1 && asked.value == 2)
        try await a.store.compareAllForDeviceSync("S")
        #expect(try await a.sync { _ in asked.add(); return false }.sent == 0 && asked.value == 2)
        try await b.sync()
        #expect(try b.lyrics(3) == nil && b.lyrics(4) == "found 4" && b.lyrics(1) == nil)
        // What the user picks is sent all the same.
        try await a.store.setLyrics(a.track(3), format: .ttml, text: "picked", source: .user(at: 2))
        try await a.sync()
        try await b.sync()
        #expect(try b.lyrics(3) == "picked")
    }

    @Test func aServerThatCannotBeAskedKeepsOnlyThatWaiting() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.setLyrics(a.track(4), format: .ttml, text: "found", source: online())
        try await a.setTitle(4, "Edited")
        let report = try await a.sync { _ in nil }
        #expect(report.isIncomplete && report.sent == 1)
        #expect(try a.store.hasDeviceSyncChanges("S"))
        try await b.sync()
        #expect(try b.title(4) == "Edited" && b.lyrics(4) == nil)
        try await settle(a, b)
        #expect(try b.lyrics(4) == "found")
    }

    @Test func whatIsFoundOnlineNeverReplacesTheServersOwn() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await b.store.setLyrics(b.track(1), format: .ttml, text: "server", source: .network(provider: b.server, at: 1))
        try await a.store.setLyrics(a.track(1), format: .ttml, text: "found", source: online())
        try await a.sync()
        try await b.sync()
        #expect(try b.lyrics(1) == "server")
        // The server has it after all: the other copy is withdrawn.
        try await a.sync()
        #expect(try a.lyrics(1) == nil)
    }

    @Test func undoingAnEditUndoesItEverywhere() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let cover = try a.store.storeArtwork(data: png, ext: "png")
        try await a.setTitle(1, "Edited")
        try await a.store.setArtwork(.track(a.track(1)), hash: cover, source: .user(at: 1))
        try await a.store.setLyrics(a.track(1), format: .ttml, text: "x", source: .user(at: 1))
        try await settle(a, b)
        try await b.store.clearUserMetadata([b.track(1)], fields: [.title])
        try await b.store.resetArtwork(.track(b.track(1)))
        try await b.store.resetLyrics(b.track(1))
        try await settle(a, b)
        #expect(try a.title(1) == "Song 1" && a.lyrics(1) == nil)
        // Removed there and edited here: the edit stays.
        try await a.setTitle(1, "Again")
        try await settle(a, b)
        try await b.store.clearUserMetadata([b.track(1)], fields: [.title])
        try await a.setTitle(1, "And again")
        try await settle(a, b)
        #expect(try b.title(1) == "And again")
    }

    @Test func aSongMayComeLaterAndMayComeBack() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.list(1...6)
        try await a.setTitle(6, "Six")
        try await a.store.setLyrics(a.track(6), format: .ttml, text: "six", source: .user(at: 1))
        try await a.sync()
        try await b.sync()
        try await b.list(1...6)
        try await settle(a, b)
        #expect(try b.title(6) == "Six" && b.lyrics(6) == "six")
        // Leaving the library is no edit.
        for _ in 1...2 { try await b.list(1...5, removesGone: true) }
        #expect(try b.store.librarySummary().value.tracks == 5)
        try await settleGone(a, b)
        #expect(try a.title(6) == "Six")
        try await b.list(1...6)
        try await settle(a, b)
        #expect(try b.title(6) == "Six" && b.lyrics(6) == "six")
    }

    private func settleGone(_ a: Mac, _ b: Mac) async throws {
        for _ in 1...2 { #expect(try await b.sync().sent == 0); try await a.sync() }
    }

    @Test func whoMadeTheSongGoesAlong() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let credits = [CreditInput(name: "Mia"), CreditInput(name: "Noah", role: "composer")]
        try await a.store.applyTrackEdit([a.track(1)], TrackEdit(values: [.artist: .text("Mia")], credits: credits))
        try await settle(a, b)
        func names(_ mac: Mac) throws -> [String] {
            let track = try mac.track(1)
            return try mac.store.pool.read {
                try String.fetchAll($0, sql: "SELECT role || ' ' || credited_name FROM track_artist WHERE track_id = ? ORDER BY role", arguments: [track])
            }
        }
        #expect(try names(b) == ["composer Noah", "primary Mia"])
        try await b.store.applyTrackEdit([b.track(1)], TrackEdit(values: [.artist: .text("Mia Lee")]))
        try await settle(a, b)
        #expect(try names(a) == ["composer Noah", "primary Mia Lee"])
    }

    @Test func onlyThisServersSongsTakePart() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.pool.write { db in
            try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES ('F', 'file', 'f', 1)")
            try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, is_primary, availability) VALUES ('F', 'F', 'referenced', 1, 'available')")
            try db.execute(sql: """
                INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                VALUES ('F', 'F', 'F', '', '', x'00', 1, 'available', 0, 1, 1)
                """)
        }
        try await a.store.applyTrackEdit(["F"], TrackEdit(values: [.title: .text("Mine"), .artist: .text("Solo")], lyrics: [.ttml: "x"]))
        #expect(try await a.sync().sent == 0)
        #expect(try await b.sync().received == 0)
    }

    /// The round computed what to send; then the user edits once more.
    @Test func anEditDuringARoundIsNotLost() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.store.setLyrics(a.track(4), format: .ttml, text: "found", source: online())
        try await a.sync { _ in
            try await a.store.setLyrics(a.track(4), format: .ttml, text: "typed", source: .user(at: 2))
            return false
        }
        try await settle(a, b)
        #expect(try b.lyrics(4) == "typed")
    }

    @Test func manySongsTakeSeveralPages() async throws {
        let macs = try await macs(3), (a, b, c) = (macs[0], macs[1], macs[2])
        for mac in macs { try await mac.list(1...450) }
        let tracks = try (1...450).map { try a.track($0) }
        try await a.store.setTrackMetadata(tracks, [.language: .text("ja")], source: .user(at: 1000))
        for song in stride(from: 1, to: 450, by: 2) { try await b.store.setLyrics(b.track(song), format: .lrc, text: "line \(song)", source: .user(at: 1)) }
        // All at once.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for mac in macs { group.addTask { for _ in 1...3 { try await mac.sync() } } }
            try await group.waitForAll()
        }
        try await settle(a, b, c)
        #expect(try c.lyrics(449) == "line 449")
        #expect(try await c.store.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM metadata_value WHERE field = 'language' AND value = 'ja'") } == 450)
    }

    @Test(.enabled(if: Services.address == nil)) func aRestoredServiceGetsBackWhatItLost() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        let service = a.service as! MemoryService
        try await a.setTitle(1, "One")
        try await settle(a, b)
        let backup = await service.position
        try await a.setTitle(2, "Two")
        try await b.setTitle(1, "One more")
        try await settle(a, b)
        await service.restore(to: backup)
        try await settle(a, b)
        #expect(try a.title(1) == "One more" && b.title(2) == "Two")
    }

    @Test(.enabled(if: Services.address == nil)) func aMacThatWasAwayLongLearnsOfDeletions() async throws {
        let macs = try await macs(), (a, b) = (macs[0], macs[1])
        try await a.setTitle(1, "One")
        try await a.setTitle(2, "Two")
        try await settle(a, b)
        try await a.store.clearUserMetadata([a.track(1)], fields: [.title])
        try await a.sync()
        await (a.service as! MemoryService).forgetDeletions()
        try await settle(a, b)
        #expect(try b.title(1) == "Song 1" && b.title(2) == "Two")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
