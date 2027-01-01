import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §9 write commands: one transaction and one published batch per
/// command, effective values (§5.1), album placement (D9), playlists
/// (§10.5), statistics, ordering, settings, sources and removal.
@Suite struct CommandTests {
    final class Fixture {
        let store: LibraryStore
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("commands-\(UUID().uuidString)")
            store = try LibraryStore.create(at: root, name: "Commands")
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        /// A bare track row; its shown values come from embedded rows.
        @discardableResult
        func track(_ title: String, artist: String = "", album: String = "", albumArtist: String? = nil, file: String? = nil,
                   asset: String? = nil, segment: Int? = nil) async throws -> String {
            let id = UUID().uuidString
            let assetID = asset ?? UUID().uuidString
            try await store.pool.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', ?, 0)",
                               arguments: [assetID, file ?? "\(title).flac"])
                try db.execute(sql: """
                    INSERT INTO track (id, media_asset_id, segment_index, segment_start, title, artist_display, album_title, title_sort,
                                       duration_ms, availability, added_at, updated_seq, search_seq)
                    VALUES (?, ?, ?, ?, '', '', '', x'', 1000, 'available', 0, 0, 0)
                    """, arguments: [id, assetID, segment, segment.map { $0 * 1000 }])
            }
            var values: [MetadataField: FieldValue?] = ["title": .text(title), "artist": .text(artist), "album": .text(album)]
            if let albumArtist { values["albumArtist"] = .text(albumArtist) }
            try await store.setTrackMetadata([id], values, source: .embedded(at: 1))
            return id
        }

        func column<T: DatabaseValueConvertible>(_ sql: String, _ arguments: StatementArguments = []) throws -> T? {
            try store.pool.read { db in try T.fetchOne(db, sql: sql, arguments: arguments) }
        }

        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int {
            try column(sql, arguments) ?? 0
        }
    }

    // MARK: Metadata

    @Test func userValueWinsAndClearingFallsBack() async throws {
        let f = try Fixture()
        let id = try await f.track("Embedded", file: "file-name.flac")
        try await f.store.setTrackMetadata([id], ["title": .text("Typed")], source: .user(at: 2))
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [id]) == "Typed")
        try await f.store.clearUserMetadata([id], fields: ["title"])
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [id]) == "Embedded")
        // A user NULL is "cleared by the user": the file name shows.
        try await f.store.setTrackMetadata([id], ["title": nil], source: .user(at: 3))
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [id]) == "file-name")
    }

    @Test func aPlaylistKnowsWhenItLastChanged() async throws {
        let f = try Fixture()
        let song = try await f.track("Song")
        let list = try await f.store.createPlaylist(name: "P")
        func forget() async throws { try await f.store.pool.write { try $0.execute(sql: "UPDATE playlist SET updated_at = NULL") } }
        func changed() throws -> Bool { try f.store.playlistRecords([list]).value.first?.updatedAt != nil }
        #expect(try changed())
        try await forget()
        try await f.store.updatePlaylist(list, name: "P")
        #expect(try !changed())
        try await f.store.updatePlaylist(list, name: "Q")
        #expect(try changed())
        try await forget()
        try await f.store.addToPlaylist(list, trackIDs: [song])
        #expect(try changed())
    }

    @Test func retainedValuesAreCountedAndReleased() async throws {
        let f = try Fixture()
        let kept = try await f.track("Embedded A"), edited = try await f.track("Embedded B")
        try await f.store.setTrackMetadata([edited], ["title": .text("Typed")], source: .user(at: 2))
        try await f.store.pool.write { db in
            for id in [kept, edited] {
                try db.execute(sql: """
                    INSERT INTO metadata_value (entity_type, entity_id, field, value, origin, selected_by, recorded_at)
                    VALUES ('track', ?, 'title', 'Old', 'legacy', 'auto', 1)
                    """, arguments: [id])
            }
        }
        // The edited song shows the user's title, so nothing is retained there.
        #expect(try f.store.legacyValueCount() == 1)
        #expect(try f.store.legacyValueCount(.tracks([kept])) == 1)
        #expect(try f.store.legacyValueCount(.tracks([edited])) == 0)
        #expect(try f.store.legacyValueCount(.albums([kept])) == 0)
        try await f.store.releaseLegacyValues(.library)
        #expect(try f.store.legacyValueCount() == 0)
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [kept]) == "Embedded A")
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [edited]) == "Typed")
    }

    @Test func networkRowsRankByConfidence() async throws {
        let f = try Fixture()
        let id = try await f.track("T", album: "")
        try await f.store.setTrackMetadata([id], ["genreTags": .textList(["Rock", "Pop"])],
                                           source: .network(provider: "a", confidence: 0.4, at: 5))
        try await f.store.setTrackMetadata([id], ["genreTags": .textList(["Jazz"])],
                                           source: .network(provider: "b", confidence: 0.9, at: 4))
        #expect(try f.column("SELECT genre FROM track WHERE id = ?", [id]) == "Jazz")
        try await f.store.setTrackMetadata([id], ["genreTags": .textList(["Folk"])], source: .embedded(at: 6))
        #expect(try f.column("SELECT genre FROM track WHERE id = ?", [id]) == "Folk")
    }

    @Test func unchangedWriteRollsBackWithoutSeq() async throws {
        let f = try Fixture()
        let id = try await f.track("Same")
        let seq = try f.store.changeSeq()
        let batch = try await f.store.setTrackMetadata([id], ["title": .text("Same")], source: .embedded(at: 1))
        #expect(batch == nil)
        #expect(try f.store.changeSeq() == seq)
        #expect(try await f.store.setSetting("k", nil) == nil)
        #expect(try f.store.changeSeq() == seq)
    }

    @Test func artistEditRebuildsCredits() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A")
        let batch = try await f.store.setTrackMetadata([id], ["artist": .text("A feat. B、C")], source: .user(at: 2))
        let credits = try await f.store.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT ar.display_name, ta.position, ta.role FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id = ? ORDER BY ta.position
                """, arguments: [id]).map { "\($0["role"] as String):\($0["position"] as Int):\($0["display_name"] as String)" }
        }
        #expect(credits == ["primary:0:A", "primary:1:B", "primary:2:C"])
        #expect(batch?.artists.isEmpty == false)
        #expect(batch?.tracksUpdated[id]?.contains(.display) == true)
    }

    @Test func featuringWithADotSplitsCleanly() {
        let cases: [String: [String]] = [
            "A feat. B": ["A", "B"], "A ft.B": ["A", "B"], "A vs. B": ["A", "B"], "A feat B": ["A", "B"],
            "A (feat. B)": ["A", "B"], "A（ft. B）": ["A", "B"], "A featuring B": ["A", "B"],
            "Without Words": ["Without Words"], "Feather": ["Feather"], "A & B": ["A & B"],
        ]
        for (input, expected) in cases {
            #expect(LibraryText.splitArtistDisplayNames(input) == expected, "\(input)")
        }
    }

    // MARK: Album placement (D9)

    @Test func albumFollowsAlbumDecidingFields() async throws {
        let f = try Fixture()
        let one = try await f.track("1", artist: "Queen", album: "Greatest Hits", albumArtist: "Queen")
        let two = try await f.track("2", artist: "Queen", album: "Greatest Hits", albumArtist: "Queen")
        let abba = try await f.track("3", artist: "ABBA", album: "Greatest Hits", albumArtist: "ABBA")
        let album: (String) throws -> String? = { try f.column("SELECT album_id FROM track WHERE id = ?", [$0]) }
        #expect(try album(one) == album(two))
        #expect(try album(one) != album(abba))
        let old = try album(two)!
        // An artist edit does not move the track (D9).
        try await f.store.setTrackMetadata([two], ["artist": .text("Freddie")], source: .user(at: 2))
        #expect(try album(two) == old)
        let batch = try await f.store.setTrackMetadata([two], ["album": .text("Innuendo")], source: .user(at: 3))
        #expect(try album(two) != old)
        #expect(batch?.albums.contains(old) == true)
        #expect(batch?.tracksUpdated[two]?.contains(.membership) == true)
    }

    // MARK: Batches

    @Test func batchesArePublishedInSeqOrder() async throws {
        let f = try Fixture()
        let subscription = f.store.changes.subscribe()
        let start = try f.store.changeSeq()
        let id = try await f.track("A")
        try await f.store.setSetting("theme", .text("dark"))
        _ = try await f.store.createPlaylist(name: "P")
        var seqs: [Int64] = []
        for _ in 0..<3 {
            guard case .batch(let batch)? = await subscription.next() else { Issue.record("no batch"); return }
            seqs.append(batch.seq)
        }
        #expect(seqs == [start + 1, start + 2, start + 3])
        #expect(try f.count("SELECT count(*) FROM track WHERE id = ? AND updated_seq = ?", [id, start + 1]) == 1)
    }

    // MARK: Statistics and history

    @Test func concurrentStatUpdatesNeverLoseACount() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        let store = f.store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<40 {
                group.addTask {
                    let event = PlaybackEventInput(trackID: id, playedAt: Int64(n), playedMs: 1000, durationMs: 1000, outcome: "completed")
                    try await store.updateStats([id], event: event) { _, stats in stats.playCount += 1 }
                }
            }
            try await group.waitForAll()
        }
        #expect(try f.store.trackStats([id])[id]?.playCount == 40)
        #expect(try f.store.playbackHistory(limit: 100).count == 40)
    }

    @Test func historyDedupesAndOutlivesTheTrack() async throws {
        let f = try Fixture()
        let id = try await f.track("Gone", artist: "X")
        let event = PlaybackEventInput(trackID: id, playedAt: 10, playedMs: 500, durationMs: 1000, outcome: "skipped", eventUUID: "e1")
        try await f.store.recordPlaybackEvent(event)
        #expect(try await f.store.recordPlaybackEvent(event) == nil)
        try await f.store.setLike([id], .liked)
        try await f.store.resetStats([id])
        #expect(try f.store.trackStats([id])[id]?.like == .liked)
        try await f.store.removeTracks([id])
        let history = try f.store.playbackHistory()
        #expect(history.count == 1)
        #expect(history.first?.trackID == nil)
        #expect(history.first?.title == "Gone")
    }

    // MARK: Playlists (§10.5)

    @Test func playlistMembershipAndPositions() async throws {
        let f = try Fixture()
        var tracks: [String] = []
        for title in ["a", "b", "c", "d"] { tracks.append(try await f.track(title)) }
        let (a, b, c, d) = (tracks[0], tracks[1], tracks[2], tracks[3])
        let playlist = try await f.store.createPlaylist(name: "  Mix ")
        #expect(try f.column("SELECT name FROM playlist WHERE id = ?", [playlist]) == "Mix")
        try await f.store.addToPlaylist(playlist, trackIDs: [a, b, c])
        try await f.store.addToPlaylist(playlist, trackIDs: [d, a], at: 1)
        let members = { try f.store.trackIDs(scope: .playlist(playlist), sort: .custom).value }
        #expect(try members() == [a, d, b, c])

        let removal = try await f.store.removeFromPlaylist(playlist, trackIDs: [b])
        #expect(removal?.playlistEntries == [playlist])
        #expect(try members() == [a, d, c])
        #expect(try f.count("SELECT count(*) FROM playlist_exclusion WHERE playlist_id = ? AND track_id = ?", [playlist, b]) == 1)
        #expect(try f.column("SELECT group_concat(position) FROM (SELECT position FROM playlist_entry WHERE playlist_id = ? ORDER BY position)",
                             [playlist]) == "0,1,2")
        // Adding it back by hand forgets the exclusion.
        try await f.store.addToPlaylist(playlist, trackIDs: [b])
        #expect(try f.count("SELECT count(*) FROM playlist_exclusion") == 0)

        await #expect(throws: CommandError.self) { try await f.store.reorderPlaylist(playlist, trackIDs: [a, b]) }
        try await f.store.reorderPlaylist(playlist, trackIDs: [c, b, d, a])
        #expect(try members() == [c, b, d, a])

        try await f.store.deletePlaylist(playlist)
        #expect(try f.count("SELECT count(*) FROM change_tombstone WHERE entity_type = 'playlist' AND entity_id = ?", [playlist]) == 1)
        #expect(try f.count("SELECT count(*) FROM playlist_entry") == 0)
    }

    @Test func removingABoundTrackExcludesItFromItsBinding() async throws {
        let f = try Fixture()
        let a = try await f.track("a")
        let playlist = try await f.store.createPlaylist(name: "Folder")
        let source = try await f.store.addSource(SourceInput(kind: .directory, displayName: "Music", bookmark: nil, path: "/Music"))
        try await f.store.pool.write { db in
            try db.execute(sql: "INSERT INTO playlist_source_binding (id, playlist_id, source_id, monitor_policy) VALUES ('bind', ?, ?, 'on')",
                           arguments: [playlist, source])
            try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, manual) VALUES (?, ?, 0, 0)", arguments: [playlist, a])
            try db.execute(sql: "INSERT INTO playlist_entry_source (playlist_id, track_id, binding_id) VALUES (?, ?, 'bind')", arguments: [playlist, a])
        }
        try await f.store.removeFromPlaylist(playlist, trackIDs: [a])
        #expect(try f.count("SELECT count(*) FROM binding_exclusion WHERE binding_id = 'bind' AND track_id = ?", [a]) == 1)
        #expect(try f.count("SELECT count(*) FROM playlist_exclusion") == 0)
        try await f.store.addToPlaylist(playlist, trackIDs: [a])
        #expect(try f.count("SELECT count(*) FROM binding_exclusion") == 0)
        #expect(try f.count("SELECT manual FROM playlist_entry WHERE track_id = ?", [a]) == 1)
    }

    // MARK: Ordering, settings, sources

    @Test func orderingSettingsAndSources() async throws {
        let f = try Fixture()
        let scope = OrderScope(type: "albums")
        #expect(try await f.store.setCollectionOrder(scope, sortKey: "title", ascending: false)?.orders == ["albums:"])
        #expect(try await f.store.setCollectionOrder(scope, sortKey: "title", ascending: false) == nil)
        #expect(try f.store.collectionOrder(scope)?.ascending == false)
        try await f.store.setCustomOrder(.album("x"), itemIDs: ["3", "1", "3", "2"])
        #expect(try f.store.customOrder(.album("x")) == ["3", "1", "2"])

        try await f.store.setSetting("volume", .real(0.5))
        #expect(try f.store.setting("volume") == .real(0.5))
        try await f.store.setSetting("volume", nil)
        #expect(try f.store.setting("volume") == nil)

        let source = try await f.store.addSource(SourceInput(kind: .directory, displayName: "Music", bookmark: Data([1]), path: "/Music"))
        #expect(try await f.store.updateSource(source, displayName: "Music") == nil)
        #expect(try await f.store.updateSource(source, monitorPolicy: "off")?.sources == [source])
        try await f.store.setExcludedPaths(source, ["Podcasts", "Demos"])
        try await f.store.setExcludedPaths(source, ["Demos"])
        #expect(try f.store.excludedPaths(source) == ["Demos"])
        await #expect(throws: CommandError.notFound("nope")) { try await f.store.updateSource("nope", status: "missing") }
    }

    // MARK: Removal (§9.3, §9.6)

    @Test func removingSegmentsMarksThemThenReleasesTheFile() async throws {
        let f = try Fixture()
        let source = try await f.store.addSource(SourceInput(kind: .directory, displayName: "M", bookmark: nil, path: "/M"))
        let first = try await f.track("one", asset: "cue", segment: 0)
        let second = try await f.track("two", asset: "cue", segment: 1)
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, is_primary, availability, volume_uuid, file_id)
                VALUES ('loc', 'cue', 'referenced', ?, 'a/disc.flac', 1, 'available', 'vol', 42)
                """, arguments: [source])
        }
        let batch = try await f.store.removeTracks([first])
        #expect(batch?.tracksDeleted == [first])
        #expect(try f.count("SELECT count(*) FROM track_segment_state WHERE media_asset_id = 'cue' AND segment_index = 0") == 1)
        #expect(try f.count("SELECT count(*) FROM change_tombstone WHERE entity_type = 'track' AND entity_id = ?", [first]) == 1)

        try await f.store.removeTracks([second])
        #expect(try f.count("SELECT count(*) FROM media_asset WHERE id = 'cue'") == 0)
        #expect(try f.column("SELECT last_known_path FROM ignore_rule WHERE volume_uuid = 'vol' AND file_id = 42") == "/M/a/disc.flac")
        #expect(try await f.store.removeTracks([second]) == nil)
    }

    @Test func removingAManagedTrackQueuesItsFilesAndResources() async throws {
        let f = try Fixture()
        try await f.store.pool.write { db in try db.execute(sql: "UPDATE library SET mode = 'managed'") }
        let id = try await f.track("managed", asset: "m")
        let relative = "m.flac"
        try FileManager.default.createDirectory(at: f.store.media.url(""), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: f.store.media.url(relative))
        let artwork = f.root.appendingPathComponent("cover.jpg")
        try Data("jpeg".utf8).write(to: artwork)
        let hash = try f.store.storeArtworkFile(at: artwork)
        try await f.store.setArtwork(.track(id), hash: hash, source: .userFile(path: artwork.path, at: 2))
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [id])
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability) VALUES ('ml', 'm', 'managed', ?, 1, 'available')
                """, arguments: [relative])
            try db.execute(sql: "INSERT INTO resource (hash, kind, storage, ext, byte_size) VALUES ('lyr', 'lyrics', 'inline', 'lrc', 1)")
            try db.execute(sql: "INSERT INTO resource_data (hash, data) VALUES ('lyr', x'00')")
            try db.execute(sql: """
                INSERT INTO resource_link (owner_type, owner_id, role, resource_hash, origin, selected_by) VALUES ('track', ?, 'lyrics', 'lyr', 'embedded', 'auto')
                """, arguments: [id])
        }
        let batch = try await f.store.removeTracks([id])
        #expect(batch?.playlistEntries == [playlist])
        #expect(try f.count("SELECT count(*) FROM pending_file_operation WHERE kind = 'delete_media' AND json_extract(payload, '$.path') = ?", [relative]) == 1)
        #expect(try f.count("SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_gc' AND json_extract(payload, '$.hash') = ?", [hash]) == 1)
        #expect(try f.count("SELECT count(*) FROM resource WHERE hash IN ('lyr', ?)", [hash]) == 0)
        #expect(try f.count("SELECT count(*) FROM resource_data") == 0)
        #expect(try f.count("SELECT count(*) FROM metadata_value WHERE entity_id = ?", [id]) == 0)
        // The queued deletion runs later; the file is still there now.
        #expect(FileManager.default.fileExists(atPath: f.store.media.url(relative).path))
        let recovery = try f.store.runFileOperations()
        #expect(!FileManager.default.fileExists(atPath: f.store.media.url(relative).path), "\(recovery)")
    }
}
