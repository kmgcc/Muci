import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Music servers, their songs and playlists that repeat a song.
@Suite struct ServerTests {
    private let nas = ServerRecord(id: "NAS", pluginID: "opensubsonic", displayName: "Home", account: "me",
                                   routes: [URL(string: "http://nas.local:4533")!, URL(string: "https://music.example")!])

    private func song(_ db: Database, _ id: String, server: String, item: String) throws {
        try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?1, 'file', ?1, 1)", arguments: [id])
        try db.execute(sql: """
            INSERT INTO media_location (id, media_asset_id, kind, server_id, remote_item_id, is_primary, availability) VALUES (?1, ?1, 'remote', ?2, ?3, 1, 'available')
            """, arguments: [id, server, item])
        try db.execute(sql: """
            INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
            VALUES (?1, ?1, ?1, '', '', x'00', 60000, 'available', 0, 1, 1)
            """, arguments: [id])
    }

    @Test func aServerKeepsItsIdentityAcrossAddresses() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        try await store.saveServer(nas)
        #expect(try store.servers() == [nas])
        var moved = nas
        moved.routes.reverse()
        moved.displayName = "Attic"
        try await store.saveServer(moved)
        #expect(try store.servers() == [moved])
        var other = nas
        other.account = "you"
        await #expect(throws: CommandError.self) { try await store.saveServer(other) }
    }

    @Test(arguments: ["managed", "referenced"]) func songsOfAServerFitEveryLibrary(mode: String) async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L", mode: mode)
        try await store.saveServer(nas)
        var second = nas
        second.id = "NAS 2"
        try await store.saveServer(second)
        try await store.pool.write { db in
            try song(db, "a", server: "NAS", item: "1")
            // The same ID on another server is another song.
            try song(db, "b", server: "NAS 2", item: "1")
        }
        let remote = try #require(try store.playbackSnapshots(["a"]).value.first?.locations.first?.remote)
        #expect(remote.serverID == "NAS" && remote.itemID == "1")
        await #expect(throws: DatabaseError.self) { try await store.pool.write { try song($0, "c", server: "NAS", item: "1") } }
        await #expect(throws: DatabaseError.self) { try await store.pool.write { try $0.execute(sql: "DELETE FROM server WHERE id = 'NAS'") } }
        // It has no file here to delete or to find again.
        #expect(try store.hasLocalFiles(tracks: ["a", "b"]) == false)
        #expect(try store.hasFilingSubjects(tracks: ["a", "b"]) == false)
        #expect(try store.trackRows(["a"]).first?.canRelocate == false)
        #expect(try store.trackRows(["a"]).first?.isOnServer == !store.serverSongs(among: ["a"]).isEmpty)
        // Nothing fetches whole songs to measure them unasked.
        let standard = AnalysisStandard(kind: "loudness", version: 1)
        #expect(try store.analysisBacklog(standard, job: .analyzeLoudness, limit: 10).items.isEmpty)
    }

    @Test func aListIsReadAgainWithoutLosingWhatTheUserDid() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        try await store.saveServer(nas)
        let audio = ImportedAudio(format: "flac", bitrateKbps: 900, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true)
        var one = ServerSong(id: "1", title: "One", artists: ["A", "B & C"], album: "Record", albumArtists: ["A"], milliseconds: 60_000,
                             trackNumber: 1, year: 2001, genre: "Pop", audio: audio, bytes: 5)
        let two = ServerSong(id: "2", title: "Two", artists: ["A"], album: "Record", albumArtists: ["A"], milliseconds: 61_000, trackNumber: 2)
        #expect(try await store.putServerSongs([one, two, one], server: "NAS")?.tracksInserted.count == 2)
        try await store.finishServerCatalog("NAS", listed: ["1", "2"])
        var overview = try #require(try store.serverOverviews().value.first)
        #expect(overview.server == nas && overview.songs == 2 && overview.indexedAt != nil)

        struct Shown {
            var id: String, title: String, artist: String, credits: Int, year: Int?, genre: String?, album: String?, ms: Int, availability: String
        }
        func track(_ item: String) throws -> Shown {
            try store.pool.read { db in
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT t.*, (SELECT count(*) FROM track_artist WHERE track_id = t.id) AS credits FROM track t
                    JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.remote_item_id = ?
                    """, arguments: [item]))
                return Shown(id: row["id"], title: row["title"], artist: row["artist_display"], credits: row["credits"], year: row["year"],
                             genre: row["genre"], album: row["album_id"], ms: row["duration_ms"], availability: row["availability"])
            }
        }
        let first = try track("1"), second = try track("2"), id = first.id
        #expect(first.title == "One" && first.artist == "A、B & C" && first.credits == 2 && first.year == 2001 && first.genre == "Pop")
        #expect(first.album != nil && first.album == second.album)
        // Its size is the server's, not the library's.
        #expect(try store.librarySummary().value.bytes == 0)

        // The same list again changes nothing.
        #expect(try await store.putServerSongs([one, two], server: "NAS") == nil)
        // The user's title stays when the server changes its own.
        _ = try await store.setTrackMetadata([id], [.title: .text("Mine")], source: .user(at: 1))
        one.title = "Uno"
        one.artists = ["A", "D & E"]
        one.genre = nil
        one.milliseconds = 62_000
        #expect(try await store.putServerSongs([one, two], server: "NAS")?.tracksUpdated.keys.sorted() == [id])
        let changed = try track("1")
        #expect(changed.id == id && changed.title == "Mine" && changed.artist == "A、D & E" && changed.credits == 2)
        #expect(changed.genre == nil && changed.ms == 62_000)

        // Gone from the server and back.
        try await store.finishServerCatalog("NAS", listed: ["2"])
        #expect(try track("1").availability == "missing")
        #expect(try store.unavailableTracks().value.isEmpty)
        overview = try #require(try store.serverOverviews().value.first)
        #expect(overview.songs == 1)
        try await store.finishServerCatalog("NAS", listed: [])
        #expect(try track("2").availability == "available")
        _ = try await store.putServerSongs([one], server: "NAS")
        #expect(try track("1").availability == "available" && track("1").id == id)

        #expect(try store.isForeignCatalog(["8", "9"], server: "NAS"))
        #expect(try !store.isForeignCatalog(["2", "9"], server: "NAS"))

        // Taken out by the user, it stays out.
        _ = try await store.removeTracks([id])
        #expect(try await store.putServerSongs([one, two], server: "NAS") == nil)
        #expect(try store.librarySummary().value.tracks == 1)

        try await store.removeServer("NAS")
        #expect(try store.servers().isEmpty)
        #expect(try store.librarySummary().value.tracks == 0)
        await #expect(throws: CommandError.self) { _ = try await store.putServerSongs([one], server: "NAS") }
        // Added again, everything returns.
        try await store.saveServer(nas)
        #expect(try await store.putServerSongs([one, two], server: "NAS")?.tracksInserted.count == 2)
    }

    /// FLAC audio named `.mp3`: the server lists a second.
    @Test func theLengthFoundInTheFileStaysOverTheListedOne() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        try await store.saveServer(nas)
        var song = ServerSong(id: "1", title: "One", milliseconds: 1_000, audio: ImportedAudio(format: "mp3", bitrateKbps: 80), bytes: 5)
        try await store.putServerSongs([song], server: "NAS")
        let id = try #require(try await store.pool.read { try String.fetchOne($0, sql: "SELECT id FROM track") })
        func length() throws -> Int64? { try store.trackRows([id]).first?.durationMs }
        try await store.serverSongMeasured(id, milliseconds: 192_027)
        #expect(try length() == 192_027)
        #expect(try await store.putServerSongs([song], server: "NAS") == nil)
        #expect(try length() == 192_027)
        // An estimate a little off is no reason to change it.
        try await store.serverSongMeasured(id, milliseconds: 194_000)
        #expect(try length() == 192_027)
        // Another file on the server.
        song.bytes = 9
        song.milliseconds = 200_000
        try await store.putServerSongs([song], server: "NAS")
        #expect(try length() == 200_000)
    }

    @Test func aServerIsBrowsedOnItsOwn() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        var second = nas
        second.id = "NAS 2"
        for server in [nas, second] { try await store.saveServer(server) }
        func song(_ id: String, _ title: String, _ artist: String, _ album: String, _ number: Int) -> ServerSong {
            ServerSong(id: id, title: title, artists: [artist], album: album, albumArtists: [artist], milliseconds: 1_000, trackNumber: number)
        }
        try await store.putServerSongs([song("1", "Zebra", "A", "Record", 1), song("2", "Apple", "A", "Record", 2), song("3", "Mango", "B", "Other", 1)],
                                       server: "NAS")
        try await store.putServerSongs([song("1", "Pear", "A", "Record", 3)], server: "NAS 2")

        func titles(_ part: ServerPart?) throws -> [String] { try store.folderTracks(.server("NAS", part: part)).value.map(\.title) }
        #expect(try titles(nil) == ["Apple", "Mango", "Zebra"])
        #expect(try store.folderTracks(.server("NAS", part: nil)).value.map(\.album) == ["Record", "Other", "Record"])
        let groups = try store.serverGroups("NAS").value
        // The other server's song in the same album is not counted.
        #expect(groups.albums.map(\.name) == ["Other", "Record"] && groups.albums.map(\.trackCount) == [1, 2])
        #expect(groups.artists.map(\.name) == ["A", "B"] && groups.artists.map(\.trackCount) == [2, 1])
        #expect(try titles(.album(#require(groups.albums.last?.id))) == ["Zebra", "Apple"])
        #expect(try titles(.artist(#require(groups.artists.last?.id))) == ["Mango"])
        #expect(try store.serverGroups("NAS 2").value.albums.map(\.trackCount) == [1])
    }

    @Test func aSongThatRepeatsKeepsItsPlaces() async throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "L")
        try await store.saveServer(nas)
        try await store.pool.write { db in
            for (index, id) in ["a", "b"].enumerated() { try song(db, id, server: "NAS", item: "\(index)") }
            try db.execute(sql: "INSERT INTO playlist (id, name, artwork_mode) VALUES ('P', 'P', 'none')")
            for (position, id) in ["a", "b", "a"].enumerated() {
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, manual) VALUES ('P', ?, ?, 1)", arguments: [id, position])
            }
        }
        #expect(try store.playlistTrackIDs("P") == ["a", "b", "a"])
        try await store.reorderPlaylist("P", trackIDs: ["a", "a", "b"])
        #expect(try store.playlistTrackIDs("P") == ["a", "a", "b"])
        await #expect(throws: CommandError.self) { try await store.reorderPlaylist("P", trackIDs: ["a", "b", "b"]) }
        try await store.removeFromPlaylist("P", trackIDs: ["a"])
        #expect(try store.playlistTrackIDs("P") == ["b"])
        #expect(try await store.pool.read { try Int.fetchOne($0, sql: "SELECT position FROM playlist_entry") } == 0)
    }
}
