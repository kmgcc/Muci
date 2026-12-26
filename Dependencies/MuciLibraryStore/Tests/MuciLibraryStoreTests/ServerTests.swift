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
        // Nothing fetches whole songs to measure them unasked.
        let standard = AnalysisStandard(kind: "loudness", version: 1)
        #expect(try store.analysisBacklog(standard, job: .analyzeLoudness, limit: 10).items.isEmpty)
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
