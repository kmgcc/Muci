import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §16.2 open (lease, unfinished migration), §11.4 close, §14.4
/// holding v1's writer lock without writing the old library.
@Suite struct LeaseTests {
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func secondWriterIsRefusedUntilClose() throws {
        let root = try temp().appendingPathComponent("Lib")
        let first = try LibraryStore.create(at: root, name: "Lib")
        #expect(first.holdsWriterLease)
        #expect(throws: LibraryLeaseError.inUse(root.appendingPathComponent("Library.lock"))) {
            _ = try LibraryStore.open(at: root)
        }
        try first.close()
        #expect(!first.holdsWriterLease)
        let second = try LibraryStore.open(at: root)
        #expect(second.holdsWriterLease)
        try second.close()
        // The lock file stays empty: it carries no state.
        let size = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("Library.lock").path)[.size] as? NSNumber
        #expect(size?.intValue == 0)
    }

    @Test func releasingTheStoreDropsTheLease() throws {
        let root = try temp().appendingPathComponent("Lib")
        do {
            let store = try LibraryStore.create(at: root, name: "Lib")
            try store.pool.close()
        }
        let again = try LibraryStore.open(at: root)
        try again.close()
    }

    @Test func openNeverCreatesALibrary() throws {
        let root = try temp()
        #expect(throws: LibraryOpenError.noLibrary(root)) { _ = try LibraryStore.open(at: root) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Library.sqlite").path))
        let missing = root.appendingPathComponent("gone")
        #expect(throws: LibraryOpenError.noLibrary(missing)) { _ = try LibraryStore.open(at: missing) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func unfinishedMigrationIsNotOpenedAsALibrary() throws {
        let root = try temp().appendingPathComponent("Lib")
        let store = try LibraryStore.create(at: root, name: "Lib")
        try store.pool.write { db in try db.execute(sql: "INSERT INTO migration_state (key, value) VALUES ('phase', 'verified')") }
        try store.close()
        #expect(throws: LibraryOpenError.migrationNotFinished(phase: "verified")) { _ = try LibraryStore.open(at: root) }
        // The refused open let go of the lease.
        let lease = try LibraryLease.acquire(libraryRoot: root)
        lease.release()

        let raw = try LibraryStore(rootURL: root)
        try raw.pool.write { db in try db.execute(sql: "UPDATE migration_state SET value = 'committed' WHERE key = 'phase'") }
        try raw.pool.close()
        let opened = try LibraryStore.open(at: root)
        try opened.close()
    }

    @Test func legacyLockIsHeldWithoutWriting() throws {
        let old = try temp()
        #expect(try LibraryLease.holdLegacy(libraryRoot: old) == nil)
        #expect(!FileManager.default.fileExists(atPath: old.appendingPathComponent("Settings").path))

        let settings = old.appendingPathComponent("Settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        let lockURL = settings.appendingPathComponent(".writer.lock")
        try Data("schema=1\npid=1\n".utf8).write(to: lockURL)
        let before = try FileManager.default.attributesOfItem(atPath: lockURL.path)

        let held = try #require(try LibraryLease.holdLegacy(libraryRoot: old))
        // The old App's own acquire (flock on its fd) now fails.
        #expect(throws: LibraryLeaseError.inUse(lockURL)) { _ = try LibraryLease.holdLegacy(libraryRoot: old) }
        held.release()
        let again = try #require(try LibraryLease.holdLegacy(libraryRoot: old))
        again.release()

        let after = try FileManager.default.attributesOfItem(atPath: lockURL.path)
        #expect(before[.modificationDate] as? Date == after[.modificationDate] as? Date)
        #expect(try Data(contentsOf: lockURL) == Data("schema=1\npid=1\n".utf8))
    }
}
