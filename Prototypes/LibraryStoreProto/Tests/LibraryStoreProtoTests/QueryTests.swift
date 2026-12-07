import Foundation
import GRDB
import Testing
@testable import LibraryStoreProto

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
}
