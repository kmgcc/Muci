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
    }
}
