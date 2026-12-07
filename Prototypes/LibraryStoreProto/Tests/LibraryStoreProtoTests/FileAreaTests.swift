import Foundation
import GRDB
import Testing
@testable import LibraryStoreProto

/// design §7.2–§7.4: grace-period GC, backup and in-use holds, identity
/// re-check, crash recovery, orphans and missing files.
@Suite struct FileAreaTests {
    let hour: Int64 = 3_600_000

    func makeStore() throws -> (LibraryStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fa-\(UUID().uuidString)")
        return (try LibraryStore.create(at: root, name: "fa"), root)
    }

    func image(_ root: URL, _ name: String, bytes: Int = 4096) throws -> URL {
        let url = root.appendingPathComponent("in-\(name).jpg")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        return url
    }

    func fileURL(_ store: LibraryStore, _ hash: String) -> URL { store.artwork.url(hash: hash, ext: "jpg") }
    func exists(_ store: LibraryStore, _ hash: String) -> Bool { FileManager.default.fileExists(atPath: fileURL(store, hash).path) }
    func ops(_ store: LibraryStore) throws -> [Row] {
        try store.pool.read { db in try Row.fetchAll(db, sql: "SELECT state, payload, not_before FROM pending_file_operation") }
    }

    /// t1 → A, then t1 → B: A becomes a candidate.
    func replaced(_ store: LibraryStore, _ root: URL, now: Int64) throws -> (a: String, b: String) {
        let a = try store.storeArtworkFile(at: image(root, "a"))
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t1", hash: a, now: now)
        let b = try store.storeArtworkFile(at: image(root, "b"))
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t1", hash: b, now: now)
        return (a, b)
    }

    @Test func replacedFileWaitsOutGraceThenGoes() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let (a, b) = try replaced(store, root, now: now)
        #expect(try store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM resource WHERE hash = ?", arguments: [a]) } == 0)
        #expect(try ops(store).count == 1)
        let early = try store.collectGarbage(now: now + 23 * hour)
        #expect(early.notDue == 1 && early.deleted.isEmpty && exists(store, a))
        let late = try store.collectGarbage(now: now + 25 * hour)
        #expect(late.deleted == [a] && late.freedBytes == 4096)
        #expect(!exists(store, a) && exists(store, b))
        #expect(try ops(store).isEmpty)
    }

    @Test func backupAndInUseHoldTheFile() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let a = try store.storeArtworkFile(at: image(root, "a"))
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t1", hash: a, now: now)
        // A kept backup taken before the replacement still references A.
        try FileManager.default.createDirectory(at: store.backupsURL, withIntermediateDirectories: true)
        let backup = try DatabaseQueue(path: store.backupsURL.appendingPathComponent("b1.sqlite").path)
        try store.pool.backup(to: backup)
        // Backups are single files (no -wal/-shm), so read-only opens work.
        try backup.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA journal_mode = DELETE") }
        try backup.close()
        let b = try store.storeArtworkFile(at: image(root, "b"))
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t1", hash: b, now: now)

        let held = try store.collectGarbage(now: now + 25 * hour)
        #expect(held.heldByBackup == [a] && exists(store, a))
        try FileManager.default.removeItem(at: store.backupsURL.appendingPathComponent("b1.sqlite"))

        let inUse = InUseRegistry()
        inUse.acquire(a)
        let playing = try store.collectGarbage(now: now + 50 * hour, inUse: inUse)
        #expect(playing.heldInUse == [a] && exists(store, a))
        inUse.release(a)
        let freed = try store.collectGarbage(now: now + 51 * hour, inUse: inUse)
        #expect(freed.deleted == [a] && !exists(store, a))
    }

    @Test func choosingTheSameFileAgainCancels() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let (a, _) = try replaced(store, root, now: now)
        // Undo: the same bytes come back within the grace period.
        let again = try store.storeArtworkFile(at: fileURL(store, a))
        #expect(again == a)
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t2", hash: a, now: now)
        #expect(try ops(store).isEmpty)
        let report = try store.collectGarbage(now: now + 25 * hour)
        #expect(report.deleted.isEmpty && exists(store, a))

        // A candidate whose row reappeared without going through storeArtworkFile.
        try store.pool.write { db in
            try LibraryStore.queueCandidate(db, area: .artwork, hash: a, ext: "jpg", size: 4096, now: now)
        }
        let cancelled = try store.collectGarbage(now: now + 25 * hour)
        #expect(cancelled.cancelledReferenced == [a] && exists(store, a))
        #expect(try ops(store).isEmpty)
    }

    @Test func tamperedFileIsKept() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let (a, _) = try replaced(store, root, now: now)
        try Data(repeating: 7, count: 4096).write(to: fileURL(store, a))
        let report = try store.collectGarbage(now: now + 25 * hour)
        #expect(report.identityMismatch == [a] && report.deleted.isEmpty && exists(store, a))
        #expect(try ops(store).first?["state"] as String? == "quarantined")
        // Quarantined entries are not retried.
        let again = try store.collectGarbage(now: now + 50 * hour)
        #expect(again.deleted.isEmpty && exists(store, a))
    }

    @Test func crashAfterDurableIntentIsRecovered() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let (a, _) = try replaced(store, root, now: now)
        _ = try store.collectGarbage(now: now + 25 * hour, crashAfterIntent: true)
        #expect(try ops(store).first?["state"] as String? == "deleting" && exists(store, a))
        // Crash after the unlink but before the row went: file already gone.
        try FileManager.default.removeItem(at: fileURL(store, a))
        let report = try store.collectGarbage(now: now + 25 * hour)
        #expect(report.deleted == [a])
        #expect(try ops(store).isEmpty)
    }

    @Test func orphansMissingFilesAndWriteRecovery() throws {
        let (store, root) = try makeStore()
        let now: Int64 = 1_000_000_000_000
        let kept = try store.storeArtworkFile(at: image(root, "kept"))
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t1", hash: kept, now: now)
        // A crash between the rename and the row: file without a row,
        // plus the intent and a staging leftover.
        let stray = try store.artwork.storeFile(at: image(root, "stray"), ext: "jpg")
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO pending_file_operation (id, kind, state, payload, created_at) VALUES ('w1', 'asset_file_write', 'prepared', '{}', 0)")
        }
        let staging = root.appendingPathComponent("Staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: staging.appendingPathComponent("leftover"))

        let recovered = try store.recoverFileOperations(now: now)
        #expect(recovered.writes == 1 && recovered.staging == 1)
        #expect(try ops(store).count == 1)  // the stray file is now a candidate
        #expect(try store.scanOrphans(now: now) == 0)  // not queued twice
        let report = try store.collectGarbage(now: now + 25 * hour)
        #expect(report.deleted == [stray.hash] && exists(store, kept))

        try FileManager.default.removeItem(at: fileURL(store, kept))
        #expect(try store.missingFiles() == [kept])
    }
}
