import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

@Suite struct Queries {
    /// Skip-scan listing against the edge cases of byte order: "a.b" sorts
    /// before "a/", and "a0" right after "a/".
    @Test func folderSkipScanMatchesNaiveListing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Folders")
        let paths = ["a.b/w.mp3", "a/b/y.mp3", "a/x.mp3", "a/b/c/z.mp3", "a0/z.mp3", "root.mp3", "a/aa.mp3"]
        _ = try store.command { db, batch in
            try db.execute(sql: "INSERT INTO source (id, kind, display_name, monitor_policy, status, updated_seq) VALUES ('S', 'directory', 'S', 'on', 'available', 1)")
            for (index, path) in paths.enumerated() {
                let id = "T\(index)"
                try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', ?, 0)", arguments: [id, path])
                try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, is_primary, availability) VALUES (?, ?, 'referenced', 'S', ?, 1, 'available')",
                               arguments: ["L\(index)", id, path])
                try db.execute(sql: """
                    INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                    VALUES (?, ?, ?, '', '', ?, 1, 'available', 0, 1, 1)
                    """, arguments: [id, id, path, store.collation.key(path)])
            }
        }
        let rootListing = try store.folderChildren(source: "S", prefix: "").value
        #expect(rootListing.folders == ["a.b", "a", "a0"])
        #expect(rootListing.trackIDs == ["T5"])
        let a = try store.folderChildren(source: "S", prefix: "a").value
        #expect(a.folders == ["b"])
        #expect(Set(a.trackIDs) == ["T2", "T6"])
        #expect(try store.folderChildren(source: "S", prefix: "a/b").value.folders == ["c"])
        #expect(Set(try store.trackIDs(scope: .folder(source: "S", prefix: "a"), sort: .title).value) == ["T1", "T2", "T3", "T6"])
    }

    /// The folders page: every folder with the
    /// songs below it, excluded folders marked, songs by path then title,
    /// and songs added alone listed apart from folder sources.
    @Test func foldersPageTreeAndSongs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore.create(at: root, name: "Folders")
        let paths = ["a/b/y.mp3", "a/x.mp3", "a/b/c/z.mp3", "root.mp3", "a10/q.mp3", "a2/p.mp3", "a b/w.mp3"]
        _ = try store.command { db, batch in
            try db.execute(sql: "INSERT INTO source (id, kind, display_name, last_known_path, monitor_policy, status, updated_seq, created_at) VALUES ('S', 'directory', 'Music', '/M', 'on', 'offline', 1, 1)")
            try db.execute(sql: "INSERT INTO source (id, kind, display_name, last_known_path, monitor_policy, status, updated_seq, created_at) VALUES ('F', 'file', 'one.mp3', '/x/one.mp3', 'on', 'available', 1, 2)")
            try db.execute(sql: "INSERT INTO source_excluded_path (source_id, relative_path) VALUES ('S', 'skip/deep')")
            try db.execute(sql: "INSERT INTO playlist (id, name, artwork_mode, updated_seq) VALUES ('P', 'Bound', 'none', 1)")
            try db.execute(sql: "INSERT INTO playlist_source_binding (id, playlist_id, source_id, relative_path, monitor_policy) VALUES ('B', 'P', 'S', 'a', 'on')")
            for (index, path) in paths.enumerated() + [(9, "one.mp3")] {
                let id = "T\(index)"
                let source = index == 9 ? "F" : "S"
                try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', ?, 0)", arguments: [id, path])
                try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, last_known_path, is_primary, availability) VALUES (?, ?, 'referenced', ?, ?, ?, 1, 'available')",
                               arguments: ["L\(index)", id, source, path, "/x/\(path)"])
                try db.execute(sql: """
                    INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, duration_ms, availability, added_at, updated_seq, search_seq)
                    VALUES (?, ?, ?, 'Ar', '', ?, 1, 'available', 0, 1, 1)
                    """, arguments: [id, id, "t\(index)", store.collation.key(path)])
            }
        }
        let sources = try store.sources().value
        #expect(sources.map(\.id) == ["S", "F"])
        #expect(sources[0].kind == .directory)
        #expect(sources[0].status == "offline")
        #expect(sources[0].excludedPaths == ["skip/deep"])
        #expect(sources[0].bindings == [SourceBinding(id: "B", playlistID: "P", playlistName: "Bound", relativePath: "a", monitorPolicy: "on")])

        let tree = try store.folderTree(source: "S").value
        // "a b" must not come between "a" and what is in it.
        #expect(Array(tree.map(\.path).prefix(3)) == ["a", "a/b", "a/b/c"])
        #expect(Set(tree.map(\.path)) == ["a", "a/b", "a/b/c", "a b", "a2", "a10", "skip", "skip/deep"])
        let numbered = tree.map(\.path).filter { ["a2", "a10"].contains($0) }
        #expect(numbered == ["a2", "a10"])
        #expect(Dictionary(uniqueKeysWithValues: tree.map { ($0.path, $0.trackCount) })
                == ["a": 3, "a/b": 2, "a/b/c": 1, "a b": 1, "a2": 1, "a10": 1, "skip": 0, "skip/deep": 0])
        #expect(tree.filter(\.isExcluded).map(\.path) == ["skip/deep"])
        let deepest = tree.first { $0.path == "a/b/c" }
        #expect(deepest?.depth == 2)
        #expect(deepest?.name == "c")
        #expect(deepest?.parent == "a/b")

        #expect(try store.folderTracks(.source("S", folder: "a/b")).value.map(\.path) == ["a/b/c/z.mp3", "a/b/y.mp3"])
        #expect(try store.folderTracks(.source("S", folder: nil)).value.count == 7)
        // "a" must not take "a10" or "a2".
        #expect(try store.folderTracks(.source("S", folder: "a")).value.count == 3)
        let standalone = try store.folderTracks(.standalone).value
        #expect(standalone.map(\.id) == ["T9"])
        #expect(standalone.first?.path == "/x/one.mp3")
    }
}
