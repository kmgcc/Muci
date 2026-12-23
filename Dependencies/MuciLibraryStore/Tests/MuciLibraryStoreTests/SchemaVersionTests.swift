import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §3.1 application_id / user_version, §16.2 step 3 forced backup
/// before an upgrade, §15.3 restoring an older backup.
@Suite struct SchemaVersionTests {
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A pretend next version: one new table.
    static let next = SchemaStep(version: Schema.currentVersion + 1) { db in
        try db.execute(sql: "CREATE TABLE future_thing (id INTEGER PRIMARY KEY) STRICT")
    }

    func pragma(_ store: LibraryStore, _ name: String) throws -> Int32 {
        try store.pool.read { db in try Int32.fetchOne(db, sql: "PRAGMA \(name)")! }
    }

    func backups(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Backups").path)) ?? []).sorted()
    }

    @Test func freshLibraryIsStamped() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Fresh")
        #expect(store.schemaState.isEmpty)
        #expect(try pragma(store, "application_id") == Schema.applicationID)
        #expect(try pragma(store, "user_version") == Schema.currentVersion)
        try store.pool.close()
        let reopened = try LibraryStore(rootURL: root)
        #expect(reopened.schemaState == SchemaState(version: Schema.currentVersion, supported: Schema.currentVersion, isEmpty: false))
        #expect(backups(root).isEmpty)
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

    @Test func refusesUnknownStep() throws {
        // Same user_version, but a newer build recorded a step this one lacks.
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Old")
        try store.pool.write { db in try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v1-hotfix')") }
        try store.pool.close()
        #expect(throws: LibraryStoreError.newerSchema(found: Schema.currentVersion, supported: Schema.currentVersion)) { _ = try LibraryStore(rootURL: root) }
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

    @Test func prototypeFileWithoutStampIsStampedWithoutBackup() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Proto")
        try store.pool.write { db in try db.execute(sql: "PRAGMA user_version = 0") }
        try store.pool.close()
        let reopened = try LibraryStore(rootURL: root)
        #expect(!reopened.schemaState.needsUpgrade)
        #expect(try pragma(reopened, "user_version") == Schema.currentVersion)
        #expect(backups(root).isEmpty)
    }

    @Test func upgradeTakesForcedBackupFirst() throws {
        let root = try temp()
        let store = try LibraryStore.create(at: root, name: "Upgrade")
        try store.pool.write { db in try db.execute(sql: "UPDATE library SET change_seq = 7") }
        let id = try store.pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM library")! }
        try store.pool.close()

        let upgraded = try LibraryStore(rootURL: root, schemaSteps: Schema.steps + [Self.next])
        #expect(upgraded.schemaState.needsUpgrade && upgraded.schemaState.version == Schema.currentVersion)
        #expect(try pragma(upgraded, "user_version") == Schema.currentVersion + 1)
        #expect(try upgraded.pool.read { db in try db.tableExists("future_thing") })
        let names = backups(root)
        #expect(names.count == 1 && names[0].hasPrefix("pre-upgrade-v\(Schema.currentVersion)-") && names[0].hasSuffix(".sqlite"))
        let info = try LibraryStore.inspectBackup(root.appendingPathComponent("Backups").appendingPathComponent(names[0]))
        #expect(info.libraryID == id && info.changeSeq == 7 && info.schemaVersion == Schema.currentVersion)

        // An older build now refuses the upgraded file.
        try upgraded.pool.close()
        #expect(throws: LibraryStoreError.newerSchema(found: Schema.currentVersion + 1, supported: Schema.currentVersion)) { _ = try LibraryStore(rootURL: root) }
    }

    @Test func restoringOlderBackupUpgradesInPlace() throws {
        let root = try temp()
        let old = try LibraryStore.create(at: root, name: "Restore")
        try old.pool.close()
        let store = try LibraryStore(rootURL: root, schemaSteps: Schema.steps + [Self.next])
        let v1Backup = try #require(backups(root).first).description
        let url = root.appendingPathComponent("Backups").appendingPathComponent(v1Backup)
        _ = try store.restore(from: url)
        #expect(try pragma(store, "user_version") == Schema.currentVersion + 1)
        #expect(try store.pool.read { db in try db.tableExists("future_thing") })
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
