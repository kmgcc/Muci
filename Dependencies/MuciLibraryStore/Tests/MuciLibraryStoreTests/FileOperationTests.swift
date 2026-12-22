import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §10.2: each kind's crash cases and startup compensation.
@Suite struct FileOperationTests {
    func setup() throws -> (store: LibraryStore, outside: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("fo-\(UUID().uuidString)")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let store = try LibraryStore.create(at: base.appendingPathComponent("Lib"), name: "Lib")
        try store.pool.write { db in try db.execute(sql: "UPDATE library SET mode = 'managed'") }
        return (store, outside)
    }

    func file(_ dir: URL, _ name: String, _ text: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func operations(_ store: LibraryStore) throws -> [String] {
        try store.pool.read { db in try String.fetchAll(db, sql: "SELECT kind || ':' || state FROM pending_file_operation ORDER BY kind") }
    }

    func insertAsset(_ db: Database, _ pending: PlacedMedia) throws {
        try db.execute(sql: "INSERT INTO media_asset (id, kind, original_file_name, byte_size) VALUES (?, 'file', 'a.flac', 5)", arguments: [pending.assetID])
        try db.execute(sql: "INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability) VALUES (?, ?, 'managed', ?, 1, 'available')",
                       arguments: [UUID().uuidString, pending.assetID, pending.main.managedPath])
    }

    @Test func importConfirmedOrUndone() throws {
        let (store, outside) = try setup()
        let source = try file(outside, "a.flac", "audio")

        // Normal: placed, then confirmed.
        let ok = try store.placeManagedMedia(source)
        try store.pool.write { db in try insertAsset(db, ok) }
        try store.finishOperation(ok.operationID)
        #expect(try operations(store).isEmpty)

        // Crash after the rename, before confirmation: the copy goes, the source stays.
        let lost = try store.placeManagedMedia(source)
        // Crash with only a staging file.
        let staged = UUID().uuidString, stagingURL = store.rootURL.appendingPathComponent("Staging/import-\(staged)")
        try store.pool.write { db in
            try store.insertOperation(db, id: staged, kind: "import_media",
                                      payload: LibraryStore.ImportMediaPayload(assetID: "x", managedPath: "xx/x.flac", staging: "import-\(staged)"))
        }
        try FileManager.default.createDirectory(at: stagingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: stagingURL)
        // Crash after confirming rows but before the row delete cannot happen
        // (one transaction); simulate rows present with the op still there.
        let confirmed = try store.placeManagedMedia(source)
        try store.pool.write { db in try insertAsset(db, confirmed) }

        let result = try store.compensateFileOperations()
        #expect(Set(result.failed) == [lost.operationID, staged])
        #expect(result.completed == [confirmed.operationID])
        #expect(!FileManager.default.fileExists(atPath: store.media.url(lost.main.managedPath).path))
        #expect(!FileManager.default.fileExists(atPath: stagingURL.path))
        #expect(FileManager.default.fileExists(atPath: store.media.url(ok.main.managedPath).path))
        #expect(FileManager.default.fileExists(atPath: store.media.url(confirmed.main.managedPath).path))
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try operations(store) == ["import_media:failed", "import_media:failed"])
    }

    @Test func deleteChecksIdentityAndUse() throws {
        let (store, outside) = try setup()
        let source = try file(outside, "b.flac", "bytes")
        var paths: [String] = []
        for _ in 0..<3 {
            let pending = try store.placeManagedMedia(source)
            paths.append(pending.main.managedPath)
            try store.finishOperation(pending.operationID)
        }
        let queued = paths
        _ = try store.durableWrite { db in for path in queued { try store.queueMediaDeletion(db, managedPath: path) } }
        // Path 1 was replaced by a different file meanwhile; path 2 is playing.
        try FileManager.default.removeItem(at: store.media.url(paths[1]))
        try Data("another file!".utf8).write(to: store.media.url(paths[1]))
        let playing = InUseRegistry()
        playing.acquire(paths[2])

        let startup = try store.compensateFileOperations()
        #expect(startup.conflicts.count == 1 && startup.waiting.count == 2)
        let run = try store.runFileOperations(inUse: playing)
        #expect(run.executed.count == 1 && run.waiting.count == 1)
        #expect(!FileManager.default.fileExists(atPath: store.media.url(paths[0]).path))
        #expect(FileManager.default.fileExists(atPath: store.media.url(paths[1]).path))
        #expect(FileManager.default.fileExists(atPath: store.media.url(paths[2]).path))
        // Playback ended: deleted on the next due run.
        playing.release(paths[2])
        let later = try store.runFileOperations(now: LibraryStore.nowMs() + 120_000, inUse: playing)
        #expect(later.executed.count == 1)
        #expect(try operations(store) == ["delete_media:conflict"])
    }

    @Test func trashNeedsTheSameFile() throws {
        let (store, outside) = try setup()
        let keep = try file(outside, "keep.mp3", "mine")
        let gone = try file(outside, "gone.mp3", "mine too")
        try store.queueTrash(locationID: "L1", path: keep)
        try store.queueTrash(locationID: "L2", path: gone)
        // Before running: the user replaced `keep`, and `gone` was trashed already.
        try FileManager.default.removeItem(at: keep)
        try Data("replaced".utf8).write(to: keep)
        try FileManager.default.removeItem(at: gone)
        let result = try store.compensateFileOperations()
        #expect(result.conflicts.count == 1 && result.completed.count == 1)
        #expect(FileManager.default.fileExists(atPath: keep.path))
        #expect(try operations(store) == ["trash_user_file:conflict"])
    }

    @Test func ncmOutputKeptOnlyWhenComplete() throws {
        let (store, outside) = try setup()
        let complete = outside.appendingPathComponent("song.flac")
        let partial = outside.appendingPathComponent("half.flac")
        let first = try store.beginNCMOutput(to: complete)
        try Data("decoded audio".utf8).write(to: complete)
        try store.markNCMOutputWritten(first, size: 13, digest: HashFileArea.hashFile(complete)!)
        let second = try store.beginNCMOutput(to: partial)
        try Data("deco".utf8).write(to: partial)
        #expect(throws: CocoaError.self) { _ = try store.beginNCMOutput(to: complete) }

        let result = try store.compensateFileOperations()
        #expect(result.waiting == [first] && result.failed == [second])
        #expect(FileManager.default.fileExists(atPath: complete.path))
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        try store.finishOperation(first)
        #expect(try operations(store).isEmpty)
    }
}
