import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// A library of Muci 2.6.0 becomes one of the current version.
@Suite struct SchemaUpgradeTests {
    /// Two songs in a folder a playlist follows, the second also added by hand.
    private func old(at root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: root.appendingPathComponent("Library.sqlite").path)
        try pool.write { db in
            try SchemaV1.create(db)
            try db.execute(sql: """
                PRAGMA application_id = \(Schema.applicationID); PRAGMA user_version = 1;
                INSERT INTO library (id, instance_id, display_name, mode, change_seq, generation) VALUES ('L', 'I', 'Old', 'referenced', 7, 'G');
                INSERT INTO source (id, kind, display_name, last_known_path, monitor_policy, status) VALUES ('S', 'directory', 'Music', '/Music', 'automatic', 'available');
                INSERT INTO playlist (id, name, artwork_mode) VALUES ('P', 'List', 'none');
                INSERT INTO playlist_source_binding (id, playlist_id, source_id, monitor_policy) VALUES ('B', 'P', 'S', 'automatic');
                """)
            for (index, id) in ["one", "two"].enumerated() {
                try db.execute(sql: """
                    INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?1, 'file', ?1, 1);
                    """, arguments: [id])
                try db.execute(sql: """
                    INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, last_known_path, is_primary, availability, file_id, size, mtime_ns, video_source)
                    VALUES ('at ' || ?1, ?1, 'referenced', 'S', ?1, '/Music/' || ?1, 1, 'available', 5, 6, 7, 'v')
                    """, arguments: [id])
                try db.execute(sql: """
                    INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                    VALUES (?1, ?1, ?1, '', '', x'00', 1000, 'available', 0, 1, 1)
                    """, arguments: [id])
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES ('P', ?, ?, 9, ?)", arguments: [id, 1 - index, index])
                try db.execute(sql: "INSERT INTO playlist_entry_source VALUES ('P', ?, 'B')", arguments: [id])
                try db.execute(sql: "INSERT INTO track_stats (track_id, play_count, like_state) VALUES (?, 3, 'liked')", arguments: [id])
                try db.execute(sql: "INSERT INTO playback_event (track_id, played_at, title, event_uuid) VALUES (?1, 5, ?1, ?1)", arguments: [id])
            }
        }
        try pool.close()
    }

    private func schema(_ writer: some DatabaseWriter) throws -> [String: String] {
        try writer.read { db in
            // Comments and the quotes a rename leaves say nothing.
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL").map { row in
                let lines = (row["sql"] as String).split(separator: "\n").map { $0.prefix(upTo: $0.range(of: "--")?.lowerBound ?? $0.endIndex) }
                // Added columns come with other spaces.
                let text = lines.joined(separator: " ").replacing("\"", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    .replacing(" ,", with: ",").replacing(" )", with: ")")
                return (row["name"] as String, text)
            })
        }
    }

    @Test func anOldLibraryArrivesAtTheSameSchema() throws {
        let root = unusedLibraryURL(), fresh = unusedLibraryURL()
        try old(at: root)
        let upgraded = try LibraryStore.open(at: root), new = try LibraryStore.create(at: fresh, name: "New")
        let expected = try schema(new.pool), found = try schema(upgraded.pool)
        #expect(Set(found.keys) == Set(expected.keys))
        for (name, sql) in expected { #expect(found[name]?.replacing("values", with: "") == sql.replacing("values", with: ""), "\(name)") }
        #expect(try upgraded.pool.read { try Bool.fetchOne($0, sql: "PRAGMA foreign_keys") } == true)
    }

    /// Deleting a row looks for every row that refers to it; without an index
    /// that reads the whole table for each one.
    @Test func everyReferenceHasAnIndex() throws {
        let store = try LibraryStore.create(at: unusedLibraryURL(), name: "New")
        try store.pool.read { db in
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") {
                let first = Set(try String.fetchAll(db, sql: """
                    SELECT c.name FROM pragma_index_list(?1) l JOIN pragma_index_info(l.name) c WHERE c.seqno = 0
                    UNION SELECT name FROM pragma_table_info(?1) WHERE pk = 1
                    """, arguments: [table]))
                for column in try String.fetchAll(db, sql: "SELECT \"from\" FROM pragma_foreign_key_list(?)", arguments: [table]) {
                    #expect(first.contains(column), "\(table).\(column)")
                }
            }
        }
    }

    @Test func everythingIsKeptAndABackupIsMade() async throws {
        let root = unusedLibraryURL()
        try old(at: root)
        let store = try LibraryStore.open(at: root)
        #expect(try store.playlistTrackIDs("P") == ["two", "one"])
        let place = try #require(try store.playbackSnapshots(["one"]).value.first?.locations.first)
        #expect(place.id == "at one" && place.sourceID == "S" && place.relativePath == "one" && place.videoSource == "v" && place.remote == nil)
        #expect(try store.changeSeq() == 7)
        let stats = try #require(try store.trackStats(["one"])["one"])
        #expect(stats.playCount == 3 && stats.like == .liked && stats.likeChangedAt == nil)
        #expect(try store.playbackHistory().count == 2 && store.playbackHistory().allSatisfy { $0.details.remote == nil })
        let backup = try #require(LibraryStore.backups(at: root).first)
        #expect(try LibraryStore.inspectBackup(backup.url).schemaVersion == 1)
        // Folder bindings still know what they brought.
        #expect(try await store.unbindPlaylist("B") == 1)
        #expect(try store.playlistTrackIDs("P") == ["two"])
        // Opened again, there is nothing left to do.
        try store.close()
        try LibraryStore.open(at: root).close()
        #expect(LibraryStore.backups(at: root).count == 1)
    }

    @Test(arguments: ["managed", "referenced"]) func localFilesWaitForTheChoiceOfHowToKeepThem(mode: String) async throws {
        let root = unusedLibraryURL()
        let store = try LibraryStore.create(at: root, name: "Cloud", mode: "undecided")
        let media = root.appendingPathComponent("Media").path
        #expect(!FileManager.default.fileExists(atPath: media))
        func add(_ kind: String) async throws {
            try await store.pool.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO media_asset (id, kind, original_file_name, byte_size) VALUES ('A', 'file', 'a', 1)")
                try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, is_primary, availability) VALUES ('at', 'A', ?, 1, 'available')", arguments: [kind])
            }
        }
        for kind in ["managed", "referenced"] { await #expect(throws: DatabaseError.self) { try await add(kind) } }
        await #expect(throws: CommandError.self) { try await store.chooseMode("undecided") }
        try await store.chooseMode(mode)
        await #expect(throws: CommandError.self) { try await store.chooseMode(mode == "managed" ? "referenced" : "managed") }
        #expect(try store.libraryInfo().mode == mode)
        #expect(FileManager.default.fileExists(atPath: media) == (mode == "managed"))
        try await add(mode)
    }

    @Test func anOldBackupComesBack() async throws {
        let root = unusedLibraryURL()
        try old(at: root)
        let store = try LibraryStore.open(at: root)
        let backup = try #require(LibraryStore.newestUsableBackup(at: root))
        _ = try await store.removeFromPlaylist("P", trackIDs: ["one"])
        _ = try store.restore(from: backup.url)
        #expect(try store.playlistTrackIDs("P") == ["two", "one"])
        #expect(try await store.pool.read(Schema.version) == Schema.currentVersion)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Library.sqlite.restoring").path))
        try store.close()

        try Data("broken".utf8).write(to: root.appendingPathComponent("Library.sqlite"))
        try LibraryStore.replaceDamagedDatabase(at: root, with: backup.url)
        let again = try LibraryStore.open(at: root)
        #expect(try again.playlistTrackIDs("P") == ["two", "one"])
        #expect(try LibraryStore.inspectBackup(backup.url).schemaVersion == 1)
    }

    @Test func anUpgradeThatFailsLeavesTheLibraryAsItWas() throws {
        let root = unusedLibraryURL()
        try old(at: root)
        let database = root.appendingPathComponent("Library.sqlite").path
        var loose = Configuration()
        loose.foreignKeysEnabled = false
        let queue = try DatabaseQueue(path: database, configuration: loose)
        try queue.write { db in try db.execute(sql: "UPDATE media_location SET source_id = 'nowhere' WHERE id = 'at one'") }
        try queue.close()
        #expect(throws: LibraryStoreError.damaged) { _ = try LibraryStore.open(at: root) }
        let after = try DatabaseQueue(path: database, configuration: loose)
        #expect(try after.read(Schema.version) == 1)
        #expect(try after.read { try $0.tableExists("server") } == false)
    }

    @Test func anotherWriterKeepsTheUpgradeOut() throws {
        let root = unusedLibraryURL()
        try old(at: root)
        let lease = try LibraryLease.acquire(libraryRoot: root)
        #expect(throws: LibraryLeaseError.self) { _ = try LibraryStore(rootURL: root) }
        lease.release()
        _ = try LibraryStore(rootURL: root)
    }
}
