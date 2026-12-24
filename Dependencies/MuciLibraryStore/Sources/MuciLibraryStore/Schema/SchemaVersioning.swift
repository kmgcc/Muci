import Foundation
import GRDB

extension Schema {
    /// `user_version` of the database (design §3.1).
    static let currentVersion: Int32 = 1

    static func version(_ db: Database) throws -> Int32 {
        try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }

    /// Whether the file still has to be filled. Refuses files that are not
    /// Muci libraries or that a newer Muci wrote. Changes nothing.
    static func isEmpty(_ db: Database) throws -> Bool {
        let appID = try Int32.fetchOne(db, sql: "PRAGMA application_id") ?? 0
        let tables = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") ?? 0
        if tables == 0 && (appID == 0 || appID == applicationID) { return true }
        guard appID == applicationID else { throw LibraryStoreError.notAMuciLibrary }
        let version = try version(db)
        guard version <= currentVersion else { throw LibraryStoreError.newerSchema(found: version, supported: currentVersion) }
        guard version == currentVersion else { throw LibraryStoreError.notAMuciLibrary }
        return false
    }

    /// Fills an empty file, in one transaction.
    static func prepare(_ pool: DatabasePool) throws {
        guard try pool.read(isEmpty) else { return }
        try pool.write { db in
            guard try isEmpty(db) else { return }
            try create(db)
            try db.execute(sql: "PRAGMA application_id = \(applicationID); PRAGMA user_version = \(currentVersion)")
        }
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
