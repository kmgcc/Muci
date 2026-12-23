import Foundation
import GRDB

/// One open library (design §11.1). Prototype scope: create/open, pool
/// configuration, and the import command.
public final class LibraryStore: Sendable {
    public let rootURL: URL
    package let pool: DatabasePool
    let schemaSteps: [SchemaStep]
    /// Writer lease, held from open to close (design §16.2 step 2).
    let lease: LibraryLease?
    /// What opening found, before the upgrade it may have run.
    public let schemaState: SchemaState
    let artwork: HashFileArea
    /// Sort keys are ICU collation keys of one locale (design §8.4). The
    /// locale is stored with the library; a changed system locale means a
    /// background job regenerates the keys (phase 3), never a mixed order.
    let collation: CollationKeyMaker
    /// Change batches of this library, in `seq` order (design §8.2).
    public let changes: ChangeHub

    /// Creates a library and holds its writer lease (design §16.4).
    /// `mode`: "referenced" (files stay where they are) or "managed".
    public static func create(at rootURL: URL, name: String, mode: String = "referenced") throws -> LibraryStore {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let lease = try LibraryLease.acquire(libraryRoot: rootURL)
        let store = try LibraryStore(rootURL: rootURL, schemaSteps: Schema.steps, lease: lease)
        try store.pool.write { db in
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM library") == 0 {
                try db.execute(
                    sql: "INSERT INTO library (id, instance_id, display_name, mode, generation) VALUES (?, ?, ?, ?, ?)",
                    arguments: [UUID().uuidString, UUID().uuidString, name, mode, UUID().uuidString]
                )
            }
        }
        return store
    }

    /// Library row of a migrated library: keeps the v1 library ID (design §14).
    static func createMigrating(at rootURL: URL, id: String, name: String, mode: String,
                                migratedFrom: String, createdAt: Int64?) throws -> LibraryStore {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let lease = try LibraryLease.acquire(libraryRoot: rootURL)
        let store = try LibraryStore(rootURL: rootURL, schemaSteps: Schema.steps, lease: lease)
        try store.pool.write { db in
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM library") == 0 {
                try db.execute(
                    sql: """
                    INSERT INTO library (id, instance_id, display_name, mode, generation, migrated_from, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: StatementArguments([id, UUID().uuidString, name, mode, UUID().uuidString, migratedFrom, createdAt] as [(any DatabaseValueConvertible)?])
                )
            }
        }
        return store
    }

    var motion: HashFileArea {
        HashFileArea(root: rootURL.appendingPathComponent("Motion"), staging: rootURL.appendingPathComponent("Staging"))
    }

    /// Opens without the writer lease: tools, tests and the migrator's
    /// internal steps. The App opens with `open(at:)`.
    package convenience init(rootURL: URL) throws {
        try self.init(rootURL: rootURL, schemaSteps: Schema.steps, lease: nil)
    }

    /// `schemaSteps` lets tests add a future step to exercise upgrades.
    package init(rootURL: URL, schemaSteps: [SchemaStep], lease: LibraryLease? = nil) throws {
        self.rootURL = rootURL
        self.schemaSteps = schemaSteps
        self.lease = lease
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.maximumReaderCount = 4
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            // NORMAL for everyday writes (design §9.6); durable commits switch
            // to FULL + fullfsync around the transaction.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA journal_size_limit = 67108864")
            let cacheKiB = db.configuration.readonly ? 4096 : 8192
            try db.execute(sql: "PRAGMA cache_size = -\(cacheKiB)")
            StoreFunctions.register(db)
        }
        pool = try DatabasePool(path: rootURL.appendingPathComponent("Library.sqlite").path, configuration: config)
        schemaState = try Schema.prepare(pool, steps: schemaSteps, backupsURL: rootURL.appendingPathComponent("Backups"))
        let locale = try pool.write { db -> String in
            if let stored = try String.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = 'collation.locale'") { return stored }
            let current = Locale.current.identifier
            try db.execute(sql: "INSERT INTO library_setting (key, value) VALUES ('collation.locale', ?)", arguments: [current])
            return current
        }
        collation = CollationKeyMaker(locale: locale)
        changes = ChangeHub(after: try pool.read { db in try Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0 })
        artwork = HashFileArea(root: rootURL.appendingPathComponent("Artwork"),
                               staging: rootURL.appendingPathComponent("Staging"))
    }

    public func changeSeq() throws -> Int64 {
        try pool.read { db in try Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0 }
    }

    public func trackCount() throws -> Int {
        try pool.read { db in try Track.fetchCount(db) }
    }

    /// Releases page caches of idle connections (memory pressure, background).
    public func releaseMemory() {
        pool.releaseMemory()
    }

    struct Track: TableRecord { static let databaseTableName = "track" }
}
