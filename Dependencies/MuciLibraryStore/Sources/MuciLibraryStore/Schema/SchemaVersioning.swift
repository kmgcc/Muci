import Foundation
import GRDB

/// One schema version (design §3.1). The step's number is the
/// `user_version` it leaves behind, stamped in the step's own transaction.
package struct SchemaStep: Sendable {
    package var version: Int32
    package var apply: @Sendable (Database) throws -> Void

    package init(version: Int32, apply: @escaping @Sendable (Database) throws -> Void) {
        self.version = version
        self.apply = apply
    }
}

/// What opening found before changing anything (design §16.2 step 3).
public struct SchemaState: Sendable, Equatable {
    /// Version the file is at; 0 for an empty file.
    public var version: Int32
    /// Newest version this build can write.
    public var supported: Int32
    public var isEmpty: Bool
    public var needsUpgrade: Bool { !isEmpty && version < supported }
}

extension Schema {
    static var currentVersion: Int32 { steps.last!.version }

    static func migrator(_ steps: [SchemaStep]) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        for step in steps {
            migrator.registerMigration("v\(step.version)") { db in
                try step.apply(db)
                try db.execute(sql: "PRAGMA user_version = \(step.version)")
            }
        }
        return migrator
    }

    /// The version a file is at. Libraries written before the stamp existed
    /// carry `user_version = 0` with their steps recorded by GRDB.
    static func version(_ db: Database) throws -> Int32 {
        let stamped = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        guard try db.tableExists("grdb_migrations") else { return stamped }
        let recorded = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            .compactMap { $0.hasPrefix("v") ? Int32($0.dropFirst()) : nil }.max() ?? 0
        return max(stamped, recorded)
    }

    /// Refuses files that are not Muci libraries or that a newer Muci wrote
    /// (design §3.1). Changes nothing.
    static func inspect(_ db: Database, steps: [SchemaStep]) throws -> SchemaState {
        let supported = steps.last!.version
        let appID = try Int32.fetchOne(db, sql: "PRAGMA application_id") ?? 0
        let tables = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") ?? 0
        // A crash between stamping the ID and the first step leaves an empty Muci file.
        if tables == 0 && (appID == 0 || appID == applicationID) {
            return SchemaState(version: 0, supported: supported, isEmpty: true)
        }
        guard appID == applicationID else { throw LibraryStoreError.notAMuciLibrary }
        let version = try version(db)
        guard version <= supported else { throw LibraryStoreError.newerSchema(found: version, supported: supported) }
        if try db.tableExists("grdb_migrations") {
            let known = Set(steps.map { "v\($0.version)" })
            if try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations").contains(where: { !known.contains($0) }) {
                throw LibraryStoreError.newerSchema(found: version, supported: supported)
            }
        }
        return SchemaState(version: version, supported: supported, isEmpty: false)
    }

    /// Brings an open pool to the newest step. An existing library at an
    /// older version gets a forced backup first (design §16.2 step 3).
    static func prepare(_ pool: DatabasePool, steps: [SchemaStep], backupsURL: URL) throws -> SchemaState {
        let state = try pool.read { db in try inspect(db, steps: steps) }
        if state.needsUpgrade, try pool.read({ db in try db.tableExists("library") && (try Int.fetchOne(db, sql: "SELECT count(*) FROM library") ?? 0) > 0 }) {
            let stamp = "pre-upgrade-v\(state.version)-" + LibraryStore.backupStamp()
            let made = try LibraryStore.writeBackup(of: pool, into: backupsURL, named: stamp)
            _ = try LibraryStore.inspectBackup(made.url)
        }
        if state.isEmpty {
            try pool.write { db in try db.execute(sql: "PRAGMA application_id = \(applicationID)") }
        }
        try migrator(steps).migrate(pool)
        // Files from before the stamp: every step is recorded, stamp the number.
        try pool.write { db in
            if (try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0) != state.supported {
                try db.execute(sql: "PRAGMA user_version = \(state.supported)")
            }
        }
        return state
    }
}

public enum LibraryStoreError: Error, Equatable {
    /// Not a SQLite file Muci wrote.
    case notAMuciLibrary
    /// The database cannot be read any more, or is gone while its backups are there.
    case damaged
    /// Written by a newer Muci; this build would not understand it.
    case newerSchema(found: Int32, supported: Int32)
}
