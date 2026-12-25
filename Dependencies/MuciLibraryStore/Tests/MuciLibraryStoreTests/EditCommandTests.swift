import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Phase 4b user writes (design §5.3, §9): drag assignment, playlist
/// additions, the track, artist and album editors (rename and merge), and
/// the album's catalog order.
@Suite struct EditCommandTests {
    typealias Fixture = CommandTests.Fixture

    private func albumID(_ f: Fixture, track: String) throws -> String {
        try #require(try f.column("SELECT album_id FROM track WHERE id = ?", [track]) as String?)
    }

    private func artistID(_ f: Fixture, name: String) throws -> String {
        try #require(try f.column("SELECT id FROM artist WHERE display_name = ?", [name]) as String?)
    }

    // MARK: Drag assignment

    @Test func assigningToAnAlbumMovesOnlyOtherTracks() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "Singer", album: "Here")
        let b = try await f.track("B", artist: "Singer", album: "There")
        let target = try albumID(f, track: a)
        let outcome = try await f.store.assignTracks([b, a, "missing"], toAlbum: target)
        #expect(outcome == AssignmentOutcome(changed: 1, unchanged: 1, missing: 1))
        #expect(try f.column("SELECT album_id FROM track WHERE id = ?", [b]) == target)
        #expect(try f.column("SELECT album_title FROM track WHERE id = ?", [b]) == "Here")
    }

    @Test func assigningToAnArtistReplacesTheCredit() async throws {
        let f = try Fixture()
        _ = try await f.track("A", artist: "First")
        let b = try await f.track("B", artist: "Second")
        let outcome = try await f.store.assignTracks([b], toArtist: try artistID(f, name: "First"))
        #expect(outcome.changed == 1)
        #expect(try f.column("SELECT artist_display FROM track WHERE id = ?", [b]) == "First")
    }

    // MARK: Playlists

    @Test func addingTracksReportsMembersAndMissing() async throws {
        let f = try Fixture()
        let a = try await f.track("A")
        let b = try await f.track("B")
        let playlist = try await f.store.createPlaylist(name: "Mix", trackIDs: [a])
        let outcome = try await f.store.addTracks([b, a, "missing"], toPlaylist: playlist)
        #expect(outcome == AssignmentOutcome(changed: 1, unchanged: 1, missing: 1))
        let order: [String] = try await f.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [playlist])
        }
        #expect(order == [a, b])
    }

    // MARK: Track editor

    @Test func trackEditWritesValuesAndExternalIDs() async throws {
        let f = try Fixture()
        let id = try await f.track("Old", artist: "Singer", album: "Album")
        var edit = TrackEdit()
        edit.values[.title] = .text("New")
        edit.values[.genreTags] = .textList(["Pop", "Rock"])
        edit.externalIDs["qqmusic"] = "mid-1"
        try await f.store.applyTrackEdit([id], edit)
        let fields = try #require(try f.store.trackEditFields([id]).first)
        #expect(fields.title == "New")
        #expect(fields.genreTags == ["Pop", "Rock"])
        #expect(fields.qqMusicSongMid == "mid-1")
        // An unchanged save writes nothing.
        #expect(try await f.store.applyTrackEdit([id], TrackEdit()) == nil)
    }

    // MARK: Artist editor

    @Test func renamingAnArtistRewritesItsTracks() async throws {
        let f = try Fixture()
        let t = try await f.track("Song", artist: "Old、Friend", album: "Album")
        let id = try artistID(f, name: "Old")
        let outcome = try await f.store.applyArtistEdit(id, name: "New")
        #expect(outcome == EntityEditOutcome(id: id, merged: false))
        #expect(try f.column("SELECT display_name FROM artist WHERE id = ?", [id]) == "New")
        #expect(try f.column("SELECT artist_display FROM track WHERE id = ?", [t]) == "New、Friend")
    }

    @Test func renamingAnArtistOntoAnotherMerges() async throws {
        let f = try Fixture()
        _ = try await f.track("A", artist: "Keep")
        let moved = try await f.track("B", artist: "Gone")
        let keep = try artistID(f, name: "Keep")
        let gone = try artistID(f, name: "Gone")
        var edit = EntityEdit()
        edit.values[.description] = .text("Bio")
        let outcome = try await f.store.applyArtistEdit(gone, name: "Keep", edit)
        #expect(outcome == EntityEditOutcome(id: keep, merged: true))
        #expect(try f.count("SELECT count(*) FROM artist WHERE id = ?", [gone]) == 0)
        #expect(try f.column("SELECT artist_display FROM track WHERE id = ?", [moved]) == "Keep")
        // The values land on the surviving artist.
        #expect(try f.store.artistEditFields(keep)?.description == "Bio")
    }

    @Test func artistEditStoresValuesAndExternalID() async throws {
        let f = try Fixture()
        _ = try await f.track("A", artist: "Singer")
        let id = try artistID(f, name: "Singer")
        var edit = EntityEdit()
        edit.values["region"] = .text("Taipei")
        edit.externalIDs["qqmusic"] = "singer-1"
        _ = try await f.store.applyArtistEdit(id, edit)
        var fields = try #require(try f.store.artistEditFields(id))
        #expect(fields.region == "Taipei")
        #expect(fields.qqMusicSingerMid == "singer-1")
        edit = EntityEdit()
        edit.externalIDs["qqmusic"] = .some(nil)
        _ = try await f.store.applyArtistEdit(id, edit)
        fields = try #require(try f.store.artistEditFields(id))
        #expect(fields.qqMusicSingerMid == nil)
    }

    // MARK: Album editor

    @Test func renamingAnAlbumOntoAnotherOfTheArtistMerges() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "Singer", album: "First", albumArtist: "Singer")
        let b = try await f.track("B", artist: "Singer", album: "Second", albumArtist: "Singer")
        let first = try albumID(f, track: a)
        let second = try albumID(f, track: b)
        let outcome = try await f.store.applyAlbumEdit(second, title: "First")
        #expect(outcome == EntityEditOutcome(id: first, merged: true))
        #expect(try f.column("SELECT album_id FROM track WHERE id = ?", [b]) == first)
        #expect(try f.count("SELECT count(*) FROM album WHERE id = ?", [second]) == 0)
    }

    @Test func renamingAnAlbumInPlaceKeepsItsID() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "Singer", album: "Draft", albumArtist: "Singer")
        let id = try albumID(f, track: a)
        let outcome = try await f.store.applyAlbumEdit(id, title: "Final")
        #expect(outcome == EntityEditOutcome(id: id, merged: false))
        #expect(try f.column("SELECT display_title FROM album WHERE id = ?", [id]) == "Final")
        #expect(try f.column("SELECT album_title FROM track WHERE id = ?", [a]) == "Final")
    }

    @Test func albumLoudnessSwitchStoresAndClears() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "Singer", album: "Loud")
        let id = try albumID(f, track: a)
        var edit = EntityEdit()
        edit.loudnessUnified = .some(false)
        _ = try await f.store.applyAlbumEdit(id, edit)
        #expect(try f.store.albumEditFields(id)?.loudnessUnified == false)
        edit.loudnessUnified = .some(nil)
        _ = try await f.store.applyAlbumEdit(id, edit)
        #expect(try f.store.albumEditFields(id)?.loudnessUnified == nil)
    }

    @Test func catalogOrderBecomesTheAlbumsCustomOrderWithNumbers() async throws {
        let f = try Fixture()
        let a = try await f.track("A", artist: "Singer", album: "Ordered")
        let b = try await f.track("B", artist: "Singer", album: "Ordered")
        let id = try albumID(f, track: a)
        #expect(try albumID(f, track: b) == id)
        try await f.store.setAlbumCatalogOrder(id, order: [b, a], numbers: [b: 1, a: 3])
        let input = try #require(try f.store.albumOrderingInput(id))
        #expect(input.customOrder == [b, a])
        #expect(input.sortKey == "custom")
        #expect(input.catalogNumbers == [b: 1, a: 3])
        // The same order again changes nothing.
        #expect(try await f.store.setAlbumCatalogOrder(id, order: [b, a], numbers: [b: 1, a: 3]) == nil)
    }

    // MARK: Text

    @Test func artistComponentReplacementKeepsSeparators() {
        let canonical = LibraryText.normalizeArtist("Beta")
        #expect(LibraryText.replacingArtistComponent(in: "Alpha、Beta", matching: canonical, with: "Gamma") == "Alpha、Gamma")
        #expect(LibraryText.replacingArtistComponent(in: "Beta", matching: canonical, with: "Gamma") == "Gamma")
        #expect(LibraryText.replacingArtistComponent(in: "Alpha", matching: canonical, with: "Gamma") == "Alpha")
        #expect(LibraryText.replacingArtistComponent(in: "Alpha, Beta", matching: LibraryText.normalizeArtist("Alpha"), with: "Beta") == "Beta")
        #expect(LibraryText.replacingArtistComponent(in: "Alpha、Beta、Gamma", matching: canonical, with: "Alpha") == "Alpha、Gamma")
    }

    @Test func artistMergeDeduplicatesCreditsUpdatesNamesAndReportsMergedAlbums() async throws {
        let f = try Fixture()
        // Seed distinct artist-cluster "Collab" albums for Alpha and Beta.
        let shared = try await f.track("Shared", artist: "Alpha, Beta", album: "Collab", albumArtist: "Alpha")
        let other = try await f.track("KeepSong", artist: "Beta", album: "Collab", albumArtist: "Beta")
        let alpha = try artistID(f, name: "Alpha")
        let beta = try artistID(f, name: "Beta")
        let alphaAlbum = try albumID(f, track: shared)
        let betaAlbum = try albumID(f, track: other)
        #expect(alphaAlbum != betaAlbum)
        try await f.store.pool.write { db in
            try db.execute(sql: "UPDATE album SET canonical_key = 'collab•artistcluster:alpha' WHERE id = ?", arguments: [alphaAlbum])
            try db.execute(sql: "UPDATE album SET canonical_key = 'collab•artistcluster:beta' WHERE id = ?", arguments: [betaAlbum])
        }
        // Add duplicate non-performer role credits for both artists on the shared track.
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO track_artist (track_id, role, position, artist_id, credited_name)
                VALUES (?, 'composer', 0, ?, 'Alpha'), (?, 'composer', 1, ?, 'Beta')
                """, arguments: [shared, alpha, shared, beta])
        }
        try await f.store.setAlbumCatalogOrder(alphaAlbum, order: [shared], numbers: [shared: 7])
        let videoA = f.root.appendingPathComponent("a.mov")
        let videoB = f.root.appendingPathComponent("b.mov")
        try Data("video-a".utf8).write(to: videoA)
        try Data("video-b".utf8).write(to: videoB)
        let motionA = try f.store.storeMotionFile(at: videoA)
        let motionB = try f.store.storeMotionFile(at: videoB)
        try await f.store.setMotionArtwork(.album(alphaAlbum), variant: "square", hash: motionA, source: .network(provider: "appleWeb", at: 1))
        try await f.store.setMotionArtwork(.album(betaAlbum), variant: "square", hash: motionB, source: .network(provider: "appleWeb", at: 1))

        let outcome = try await f.store.applyArtistEdit(alpha, name: "Beta")
        #expect(outcome.id == beta)
        #expect(outcome.merged)
        #expect(outcome.mergedAlbums == [MergedEntity(from: alphaAlbum, to: betaAlbum)])
        #expect(try f.column("SELECT artist_display FROM track WHERE id = ?", [shared]) == "Beta")
        #expect(try f.count("SELECT count(*) FROM track_artist WHERE track_id = ? AND role = 'composer' AND artist_id = ?", [shared, beta]) == 1)
        #expect(try f.count("SELECT count(*) FROM track_artist WHERE artist_id = ? AND credited_name != 'Beta'", [beta]) == 0)
        #expect(try f.count("SELECT number FROM album_track_number WHERE album_id = ? AND track_id = ?", [betaAlbum, shared]) == 7)
        #expect(try f.count("SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_gc' AND json_extract(payload, '$.hash') = ?", [motionB]) == 1)
    }

    @Test func renamingAndMergingComposerCreditAdvancesSearchSeq() async throws {
        let f = try Fixture()
        let creditedTrack = try await f.track("Instrumental", artist: "Performer", album: "Scores")
        _ = try await f.track("Solo", artist: "Writer")
        _ = try await f.track("Target", artist: "Editor")
        let writer = try artistID(f, name: "Writer")
        let editor = try artistID(f, name: "Editor")
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO track_artist (track_id, role, position, artist_id, credited_name)
                VALUES (?, 'composer', 0, ?, 'Writer')
                """, arguments: [creditedTrack, writer])
        }
        let beforeRename: Int64 = try #require(try f.column("SELECT search_seq FROM track WHERE id = ?", [creditedTrack]))
        _ = try await f.store.applyArtistEdit(writer, name: "Author")
        let afterRename: Int64 = try #require(try f.column("SELECT search_seq FROM track WHERE id = ?", [creditedTrack]))
        #expect(afterRename > beforeRename)

        _ = try await f.store.applyArtistEdit(writer, name: "Editor")
        let afterMerge: Int64 = try #require(try f.column("SELECT search_seq FROM track WHERE id = ?", [creditedTrack]))
        #expect(afterMerge > afterRename)
        #expect(try f.count("SELECT count(*) FROM track_artist WHERE track_id = ? AND role = 'composer' AND artist_id = ? AND credited_name = 'Editor'",
                           [creditedTrack, editor]) == 1)
    }

    @Test func mergingAlbumPreservesReversedCustomOrder() async throws {
        let f = try Fixture()
        let targetTrack = try await f.track("Keep", artist: "Singer", album: "First", albumArtist: "Singer")
        let s1 = try await f.track("S1", artist: "Singer", album: "Second", albumArtist: "Singer")
        let s2 = try await f.track("S2", artist: "Singer", album: "Second", albumArtist: "Singer")
        let first = try albumID(f, track: targetTrack)
        let second = try albumID(f, track: s1)
        try await f.store.setCustomOrder(.album(second), itemIDs: [s2, s1], ascending: false)
        // Stale positions on the target should not block the source's order.
        try await f.store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO collection_custom_position (scope_type, scope_id, item_id, position)
                VALUES ('album', ?, 'stale-track', 0)
                """, arguments: [first])
        }

        let outcome = try await f.store.applyAlbumEdit(second, title: "First")
        #expect(outcome == EntityEditOutcome(id: first, merged: true))
        #expect(try f.store.customOrder(.album(first)) == [s2, s1])
        let order = try #require(try f.store.collectionOrder(.album(first)))
        #expect(order.sortKey == "custom")
        #expect(order.ascending == false)
        #expect(try f.count("SELECT count(*) FROM collection_custom_position WHERE scope_type = 'album' AND scope_id = ? AND item_id = 'stale-track'", [first]) == 0)
    }

    @Test func mergingArtistPreservesReversedCustomOrder() async throws {
        let f = try Fixture()
        _ = try await f.track("Keep", artist: "KeepArtist")
        let a1 = try await f.track("A1", artist: "GoneArtist")
        let a2 = try await f.track("A2", artist: "GoneArtist")
        let keep = try artistID(f, name: "KeepArtist")
        let gone = try artistID(f, name: "GoneArtist")
        try await f.store.setCustomOrder(.artist(gone), itemIDs: [a2, a1], ascending: false)

        let outcome = try await f.store.applyArtistEdit(gone, name: "KeepArtist")
        #expect(outcome.id == keep)
        #expect(outcome.merged)
        #expect(try f.store.customOrder(.artist(keep)) == [a2, a1])
        let order = try #require(try f.store.collectionOrder(.artist(keep)))
        #expect(order.sortKey == "custom")
        #expect(order.ascending == false)
    }

    @Test func playbackEventKeepsSnapshotFallbackAfterTrackDeletion() async throws {
        let f = try Fixture()
        let id = try await f.track("Deleted Song", artist: "Ghost Artist", album: "Ghost Album")
        _ = try await f.store.removeTracks([id])
        try await f.store.recordPlaybackEvent(PlaybackEventInput(
            trackID: id, playedAt: 1000, playedMs: 60_000, durationMs: 180_000, outcome: "completed",
            title: "Deleted Song", artist: "Ghost Artist", album: "Ghost Album"))
        let event = try #require(try f.store.playbackHistory(limit: 1).first)
        #expect(event.trackID == nil)
        #expect(event.title == "Deleted Song")
        #expect(event.artist == "Ghost Artist")
        #expect(event.album == "Ghost Album")
    }
}
