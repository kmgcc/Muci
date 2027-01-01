import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §19: queries, revisions and records for automation and export.
@Suite struct TrackQueryTests {
    typealias Fixture = CommandTests.Fixture

    private func ids(_ f: Fixture, _ predicate: TrackPredicate) throws -> Set<String> { Set(try f.store.trackIDs(matching: predicate).value) }

    @Test func predicatesCombine() async throws {
        let f = try Fixture()
        let night = try await f.track("ÉTÉ Night", artist: "Amy", album: "Summer")
        let day = try await f.track("Day", artist: "Ben", album: "Summer")
        let quiet = try await f.track("Quiet", artist: "Amy", album: "Winter")
        try await f.store.setTrackMetadata([night], ["genreTags": .textList(["Jazz", "Vocal"]), "releaseDate": .text("2020-05-01")], source: .user(at: 1))
        try await f.store.setLyrics(night, format: .lrc, text: "[00:01]a", source: .user(at: 1))
        try await f.store.setLyrics(day, format: .text, text: "plain", source: .user(at: 1))
        try await f.store.setLike([quiet], .liked)
        try await f.store.updateStats([day]) { _, stats in stats.playCount = 4 }

        #expect(try ids(f, .text("été")) == [night])
        #expect(try ids(f, .text("summer")) == [night, day])
        #expect(try ids(f, .all([.contains(.artist, "amy"), .not(.contains(.album, "winter"))])) == [night])
        #expect(try ids(f, .contains(.genre, "jazz")) == [night])
        #expect(try ids(f, .any([.like(.liked), .number(.playCount, .atLeast, 4)])) == [quiet, day])
        #expect(try ids(f, .released(.atLeast, "2020-01-01")) == [night])
        #expect(try ids(f, .lyrics(.lineSynced)) == [night])
        #expect(try ids(f, .lyrics(.plain)) == [day])
        #expect(try ids(f, .lyrics(nil)) == [quiet])
        #expect(try ids(f, .hasLyrics(false)) == [quiet])
        #expect(try ids(f, .ids([night, "missing"])) == [night])
        #expect(try ids(f, .any([])).isEmpty)
        #expect(try ids(f, .all([])).count == 3)
    }

    @Test func ordersByEveryKey() async throws {
        let f = try Fixture()
        let b = try await f.track("b", artist: "X"), a = try await f.track("a", artist: "Y")
        try await f.store.updateStats([b]) { _, stats in stats.playCount = 2 }
        #expect(try f.store.trackIDs(matching: .all([])).value == [a, b])
        #expect(try f.store.trackIDs(matching: .all([]), orderedBy: [.init(.playCount, descending: true)]).value == [b, a])
        #expect(try f.store.trackIDs(matching: .all([]), orderedBy: [.init(.title, descending: true)]).value == [b, a])
        for key in TrackOrdering.Key.allCases { #expect(try f.store.trackIDs(matching: .all([]), orderedBy: [.init(key)]).value.count == 2) }
    }

    @Test func recordsFollowTheOrderAskedAndNameWhatTheUserDecided() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "X、Y", album: "Al"), b = try await f.track("B")
        try await f.store.setTrackMetadata([a], ["language": .text("ja"), "genreTags": nil], source: .user(at: 2))
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [a])
        let records = try f.store.trackRecords([b, "missing", a]).value
        #expect(records.map(\.id) == [b, a])
        let record = try #require(records.last)
        #expect(record.language == "ja" && record.album == "Al" && record.credits.map(\.name) == ["X", "Y"])
        #expect(record.userFields.isSuperset(of: ["language"]))
        #expect(record.embedded["title"] == .text("A") && record.playlistIDs == [playlist])
        #expect(record.lyrics == nil && record.artworkHash == nil)
    }

    @Test func countsAndRevisions() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "X", album: "Al")
        _ = try await f.track("B", artist: "X", album: "Al")
        let playlist = try await f.store.createPlaylist(name: "P")
        let counts = try f.store.libraryCounts().value
        #expect(counts.tracks == 2 && counts.playlists == 1 && counts.artists == 1 && counts.albums == 1 && counts.durationMs == 2000)

        let before = try f.store.contentRevision()
        try await f.store.updateStats([a]) { _, stats in stats.playCount += 1 }
        #expect(try f.store.contentRevision() == before)
        // Members are part of a playlist.
        let listed = try #require(try f.store.playlistRecords([playlist]).value.first).revision
        try await f.store.addToPlaylist(playlist, trackIDs: [a])
        #expect(try #require(try f.store.playlistRecords([playlist]).value.first).revision > listed)
        let joined = try f.store.contentRevision()
        #expect(joined > before)
        try await f.store.removeTracks([a])
        #expect(try f.store.contentRevision() > joined)
    }

    @Test func aWriteAgainstAnOldRevisionChangesNothing() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        let seen = try #require(try f.store.trackRecords([id]).value.first).revision
        try await f.store.setTrackMetadata([id], ["title": .text("Mine")], source: .user(at: 1))
        let now = try #require(try f.store.trackRecords([id]).value.first).revision
        let old = LibraryRevision(.track, id, seen)
        await #expect(throws: CommandError.changed(old, actual: now)) {
            try await f.store.expecting([old]) { try await f.store.setTrackMetadata([id], ["title": .text("Late")], source: .user(at: 2)) }
        }
        await #expect(throws: CommandError.notFound("gone")) {
            try await f.store.expecting([LibraryRevision(.album, "gone", 1)]) {
                try await f.store.setTrackMetadata([id], ["title": .text("Late")], source: .user(at: 2))
            }
        }
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [id]) == "Mine")
        try await f.store.expecting([LibraryRevision(.track, id, now)]) {
            _ = try await f.store.setTrackMetadata([id], ["title": .text("Right")], source: .user(at: 3))
        }
        #expect(try f.column("SELECT title FROM track WHERE id = ?", [id]) == "Right")
    }

    @Test func coversCountAsAChangeOfTheirAlbumAndArtist() async throws {
        let f = try Fixture()
        _ = try await f.track("A", artist: "X", album: "Al")
        let album = try #require(try f.store.albumRecords(limit: 10).value.records.first)
        let artist = try #require(try f.store.artistRecords(limit: 10).value.records.first)
        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 8, height: 8, seed: 1), ext: "png")
        try await f.store.setArtwork(.album(album.id), hash: cover, source: .user(at: 1))
        try await f.store.setArtwork(.artist(artist.id), hash: cover, source: .user(at: 1))
        let after = try #require(try f.store.albumRecords([album.id]).value.first)
        #expect(after.revision > album.revision && after.artworkHash == cover && after.trackCount == 1)
        #expect(try #require(try f.store.artistRecords([artist.id]).value.first).revision > artist.revision)
        #expect(try f.store.albumID(canonicalKey: album.canonicalKey) == album.id)
        #expect(try f.store.artistRecords(containing: "nobody", limit: 10).value.total == 0)
    }

    @Test func replacingAPlaylistKeepsOrderAndRemembersWhoLeft() async throws {
        let f = try Fixture()
        let a = try await f.track("a"), b = try await f.track("b"), c = try await f.track("c")
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [a, b])
        try await f.store.replacePlaylistTracks(playlist, with: [c, b, c])
        #expect(try f.store.playlistTrackIDs(playlist) == [c, b])
        #expect(try f.count("SELECT count(*) FROM playlist_exclusion WHERE playlist_id = ? AND track_id = ?", [playlist, a]) == 1)
        #expect(try await f.store.replacePlaylistTracks(playlist, with: [c, b]) == nil)
    }

    @Test func theUsersCreditsReplaceTheArtistStringUntilTakenBack() async throws {
        let f = try Fixture()
        let id = try await f.track("A", artist: "X feat. Y")
        func credits() throws -> [String] { try #require(try f.store.trackRecords([id]).value.first).credits.map { "\($0.role):\($0.name)" } }
        let original = try credits()
        let own = [CreditInput(name: "Z"), CreditInput(name: "W", role: "composer")]
        try await f.store.applyTrackEdit([id], TrackEdit(credits: .some(own)))
        #expect(Set(try credits()) == ["primary:Z", "composer:W"])
        #expect(try await f.store.applyTrackEdit([id], TrackEdit(credits: .some(own))) == nil)
        try await f.store.applyTrackEdit([id], TrackEdit(credits: .some(nil)))
        #expect(try credits() == original)
    }

    @Test func songsOfOneFileAreFoundTogether() async throws {
        let f = try Fixture()
        let asset = UUID().uuidString
        let second = try await f.track("2", asset: asset, segment: 2), first = try await f.track("1", asset: asset, segment: 1)
        _ = try await f.track("other")
        #expect(try f.store.trackIDs(sharing: [asset]) == [first, second])
        #expect(try f.store.trackIDs(sharing: []).isEmpty)
    }

    @Test func newestSongsWithLyricsComeFirst() async throws {
        let f = try Fixture()
        let old = try await f.track("old"), new = try await f.track("new"), plain = try await f.track("plain"), gone = try await f.track("gone")
        for id in [old, new, gone] { try await f.store.setLyrics(id, format: .lrc, text: "[00:01]a", source: .user(at: 1)) }
        try await f.store.pool.write { db in
            for (id, at) in [(old, 1), (new, 2), (plain, 3), (gone, 4)] { try db.execute(sql: "UPDATE track SET added_at = ? WHERE id = ?", arguments: [at, id]) }
            try db.execute(sql: "UPDATE track SET availability = 'missing' WHERE id = ?", arguments: [gone])
        }
        #expect(try f.store.newestPlayableTracks(limit: 10, includesTracksWithoutLyrics: false) == [new, old])
        #expect(try f.store.newestPlayableTracks(limit: 10, includesTracksWithoutLyrics: true) == [new, old, plain])
        #expect(try f.store.hasTracks())
    }

    @Test func snapshotsAndEditorsSeeCoversAndOwnMotion() async throws {
        let f = try Fixture()
        let id = try await f.track("A", artist: "X", album: "Al")
        #expect(try f.store.playbackSnapshots([id]).value.first?.artworkHash == nil)
        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 8, height: 8, seed: 1), ext: "png")
        try await f.store.setArtwork(.track(id), hash: cover, source: .user(at: 1))
        #expect(try f.store.playbackSnapshots([id]).value.first?.artworkHash == cover)
        #expect(try #require(try f.store.trackEditFields([id]).first).motionIsUserSelected == false)
        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: nil, source: .user(at: 2))
        #expect(try #require(try f.store.trackEditFields([id]).first).motionIsUserSelected)
    }

    @Test func lyricsKinds() {
        #expect(LyricsKind(format: .lrc, text: "[01:02.50]a") == .lineSynced)
        #expect(LyricsKind(format: .text, text: "a [x] b") == .plain)
        #expect(LyricsKind(format: .ttml, text: "<p begin='1s'>a</p>") == .lineSynced)
        #expect(LyricsKind(format: .ttml, text: "<p><span begin='1s'>a</span><span begin='2s'>b</span></p>") == .wordSynced)
        // A translation is no second word.
        #expect(LyricsKind(format: .ttml, text: "<p><span begin='1s'>a</span><span ttm:role='x-translation' begin='1s'>b</span></p>") == .lineSynced)
    }

    @Test func theHistoryRevisionFollowsPlaysAndRemovals() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        let empty = try f.store.playbackHistoryRevision()
        try await f.store.recordPlaybackEvent(PlaybackEventInput(trackID: id, playedAt: 5, playedMs: 10, durationMs: 20, outcome: "completed"))
        let one = try f.store.playbackHistoryRevision()
        #expect(one != empty)
        try await f.store.setLike([id], .liked)
        #expect(try f.store.playbackHistoryRevision() == one)
        try await f.store.deletePlaybackHistory(trackIDs: [id])
        #expect(try f.store.playbackHistoryRevision() != one)
    }

    // MARK: Jobs

    @Test func operationRecordsAreKeptAndTheQueueLeavesThemAlone() async throws {
        let f = try Fixture()
        func record(_ id: String, _ state: OperationRecord.State, at time: Int64) -> OperationRecord {
            OperationRecord(id: id, kind: "importFiles", state: state, createdAt: time, document: "{\"\(id)\":1}")
        }
        try f.store.saveOperations([record("old", .succeeded, at: 1), record("run", .running, at: 2), record("new", .failed, at: 3)])
        #expect(try f.store.operations().map(\.id) == ["new", "run", "old"])
        // The limit is for finished ones only.
        #expect(try f.store.operations(limit: 1).map(\.id) == ["new", "run"])
        #expect(try f.store.recoverJobs(generation: "other") == 0)
        try f.store.saveOperations([record("run", .cancelled, at: 2)])
        #expect(try f.store.operations().first { $0.id == "run" } == record("run", .cancelled, at: 2))
        #expect(try f.store.jobItems("run") == nil)
    }

    // MARK: Files

    @Test func orphansStagingAndThumbnails() async throws {
        let f = try Fixture()
        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 8, height: 8, seed: 1), ext: "png")
        let id = try await f.track("A")
        try await f.store.setArtwork(.track(id), hash: cover, source: .user(at: 1))
        #expect(try f.store.orphanFiles().isEmpty)
        let stray = f.root.appendingPathComponent("Media/Left/song.flac")
        try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: stray)
        #expect(try f.store.orphanFiles() == ["Media/Left/song.flac"])

        let staging = f.root.appendingPathComponent("Staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let left = staging.appendingPathComponent("left"), fresh = staging.appendingPathComponent("fresh")
        for url in [left, fresh] { try Data([1]).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: left.path)
        #expect(try f.store.clearStaging(before: Date(timeIntervalSinceNow: -3600)) == 1)
        #expect(FileManager.default.fileExists(atPath: fresh.path) && !FileManager.default.fileExists(atPath: left.path))

        try f.store.clearThumbnails()
        #expect(try f.count("SELECT count(*) FROM resource_variant") == 0)
        #expect(try f.store.artworkFile(cover) != nil)
    }

    @Test func backupsAreListedNewestFirstAndDeletedByName() throws {
        let f = try Fixture()
        _ = try f.store.createBackup(named: "one")
        _ = try f.store.createBackup(named: "two")
        let one = try f.store.backup(named: "one")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: one.url.path)
        #expect(try f.store.backups().map(\.name) == ["two", "one"])
        try f.store.deleteBackup(named: "one")
        #expect(try f.store.backups().map(\.name) == ["two"])
        #expect(throws: CommandError.notFound("one")) { try f.store.deleteBackup(named: "one") }
    }

    @Test func aBackupNeverReplacesAnother() async throws {
        let f = try Fixture()
        _ = try await f.store.createPlaylist(name: "Before")
        _ = try f.store.createBackup(named: "same")
        _ = try await f.store.createPlaylist(name: "After")
        let second = try f.store.createBackup(named: "same")
        #expect(second.url.lastPathComponent == "same-2.sqlite")
        func names() throws -> Set<String> { Set(try f.store.playlistRecords().value.map(\.name)) }
        // Back and forth within one second: each state is still there.
        let first = try f.store.restore(from: f.store.backup(named: "same").url).forced
        #expect(try names() == ["Before"])
        _ = try f.store.restore(from: first.url)
        #expect(try names() == ["Before", "After"])
    }

    // MARK: Open format

    private func lines(_ url: URL) throws -> [[String: Any]] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    @Test func theOpenFormatHoldsEverythingAndAppearsOnlyWhole() async throws {
        let f = try Fixture()
        let id = try await f.track("Song", artist: "X", album: "Al"), lost = try await f.track("Lost")
        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 8, height: 8, seed: 1), ext: "png")
        try await f.store.setArtwork(.track(id), hash: cover, source: .user(at: 1))
        try await f.store.setLyrics(id, format: .lrc, text: "[00:01]hi", source: .user(at: 1))
        let playlist = try await f.store.createPlaylist(name: "P")
        try await f.store.addToPlaylist(playlist, trackIDs: [id])
        try await f.store.recordPlaybackEvent(PlaybackEventInput(trackID: id, playedAt: 5, playedMs: 10, durationMs: 20, outcome: "completed"))
        // One song in a source folder, one whose file is gone.
        let music = f.root.appendingPathComponent("music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: music.appendingPathComponent("song.flac"))
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO source (id, kind, display_name, last_known_path, monitor_policy, status) VALUES ('S', 'directory', 'Music', ?, 'on', 'available')
                """, arguments: [music.path])
            for (track, name) in [(id, "song.flac"), (lost, "lost.flac")] {
                try db.execute(sql: """
                    INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, last_known_path, is_primary, availability)
                    SELECT ?, media_asset_id, 'referenced', 'S', ?, ?, 1, 'available' FROM track WHERE id = ?
                    """, arguments: [UUID().uuidString, name, music.appendingPathComponent(name).path, track])
            }
        }
        try await f.store.pool.write { db in
            try db.execute(sql: "UPDATE track SET import_fingerprint = ? WHERE id = ?", arguments: [#"{"path":"/Before/song.flac"}"#, id])
        }
        let out = f.root.appendingPathComponent("Export")
        let result = try await f.store.exportOpenFormat(to: out, includesAudio: true, sources: ["S": music])
        #expect(result.tracks == 2 && result.playlists == 1 && result.failures.count == 1)
        let tracks = try lines(out.appendingPathComponent("tracks.jsonl"))
        let song = try #require(tracks.first { $0["id"] as? String == id })
        #expect(song["importedFrom"] as? String == "/Before/song.flac")
        let artwork = try #require(song["artwork"] as? String)
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent(artwork).path))
        let lyrics = try #require((song["lyrics"] as? [[String: Any]])?.first?["file"] as? String)
        #expect(try String(contentsOf: out.appendingPathComponent(lyrics), encoding: .utf8) == "[00:01]hi")
        let audio = try #require((song["audio"] as? [String: Any])?["file"] as? String)
        #expect(try Data(contentsOf: out.appendingPathComponent(audio)) == Data("audio".utf8))
        #expect((tracks.first { $0["id"] as? String == lost }?["audio"] as? [String: Any])?["file"] == nil)
        #expect(try lines(out.appendingPathComponent("albums.jsonl")).count == 1)
        #expect(try lines(out.appendingPathComponent("artists.jsonl")).count == 1)
        #expect(try lines(out.appendingPathComponent("history.jsonl")).count == 1)
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("library.json").path))

        // Without the audio, and never over something that is there.
        let light = f.root.appendingPathComponent("Light")
        _ = try await f.store.exportOpenFormat(to: light, includesAudio: false, sources: [:])
        #expect(!FileManager.default.fileExists(atPath: light.appendingPathComponent("audio").path))
        await #expect(throws: (any Error).self) { try await f.store.exportOpenFormat(to: out, includesAudio: false, sources: [:]) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).allSatisfy { !$0.hasSuffix(".partial") })
    }
}
