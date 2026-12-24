import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §3.1: application_id and user_version of the one database format.
@Suite struct SchemaVersionTests {
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func pragma(_ store: LibraryStore, _ name: String) throws -> Int32 {
        try store.pool.read { db in try Int32.fetchOne(db, sql: "PRAGMA \(name)")! }
    }

    @Test func freshLibraryIsStamped() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Fresh")
        #expect(try pragma(store, "application_id") == Schema.applicationID)
        #expect(try pragma(store, "user_version") == Schema.currentVersion)
        try store.pool.close()
        _ = try LibraryStore(rootURL: root)
        #expect(LibraryStore.backups(at: root).isEmpty)
    }

    /// The database file alone, without `-wal` and `-shm`, is a whole library.
    @Test func aDatabaseWithoutItsLogFilesIsRecognized() throws {
        let root = try temp(), copy = try temp()
        let store = try LibraryStore.create(at: root, name: "Alone")
        try store.pool.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
        try store.pool.close()
        try FileManager.default.copyItem(at: root.appendingPathComponent("Library.sqlite"), to: copy.appendingPathComponent("Library.sqlite"))
        guard case .library(let info) = try LibraryFolder.inspect(copy) else { Issue.record("not recognized"); return }
        #expect(info.displayName == "Alone")
    }

    @Test func refusesNewerVersion() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Old")
        try store.pool.write { db in try db.execute(sql: "PRAGMA user_version = 99") }
        try store.pool.close()
        #expect(throws: LibraryStoreError.newerSchema(found: 99, supported: Schema.currentVersion)) {
            _ = try LibraryStore(rootURL: root)
        }
    }

    @Test func refusesForeignFiles() throws {
        let other = try temp()
        let queue = try DatabaseQueue(path: other.appendingPathComponent("Library.sqlite").path)
        try queue.write { db in try db.execute(sql: "CREATE TABLE notes (body TEXT)") }
        try queue.close()
        #expect(throws: LibraryStoreError.notAMuciLibrary) { _ = try LibraryStore(rootURL: other) }

        let wrongID = try temp()
        let q2 = try DatabaseQueue(path: wrongID.appendingPathComponent("Library.sqlite").path)
        try q2.write { db in try db.execute(sql: "PRAGMA application_id = 1234; CREATE TABLE t (x)") }
        try q2.close()
        #expect(throws: LibraryStoreError.notAMuciLibrary) { _ = try LibraryStore(rootURL: wrongID) }
    }

    @Test func restoreRefusesNewerBackup() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Restore")
        let made = try store.createBackup(named: "b")
        let queue = try DatabaseQueue(path: made.url.path)
        try queue.write { db in try db.execute(sql: "PRAGMA user_version = 5") }
        try queue.close()
        #expect(throws: BackupError.newerSchema) { _ = try store.restore(from: made.url) }
    }
}
