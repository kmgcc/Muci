import Foundation
import GRDB

extension Schema {
    /// `user_version` of the database (design §3.1).
    static let currentVersion: Int32 = 2

    static func version(_ db: Database) throws -> Int32 {
        try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }

    enum State { case empty, older, current }

    /// What has to be done before the file can be used. Refuses files that
    /// are not Muci libraries or that a newer Muci wrote. Changes nothing.
    static func state(_ db: Database) throws -> State {
        let appID = try Int32.fetchOne(db, sql: "PRAGMA application_id") ?? 0
        let tables = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") ?? 0
        if tables == 0 && (appID == 0 || appID == applicationID) { return .empty }
        guard appID == applicationID else { throw LibraryStoreError.notAMuciLibrary }
        let version = try version(db)
        guard version <= currentVersion else { throw LibraryStoreError.newerSchema(found: version, supported: currentVersion) }
        guard version >= 1 else { throw LibraryStoreError.notAMuciLibrary }
        return version == currentVersion ? .current : .older
    }

    /// Fills an empty file, in one transaction, and upgrades an older one
    /// after a backup. `hasLease`: the caller keeps other writers out.
    static func prepare(_ pool: DatabasePool, at root: URL, hasLease: Bool) throws {
        switch try pool.read(state) {
        case .current: return
        case .empty: try fill(pool)
        case .older:
            let lease = hasLease ? nil : try LibraryLease.acquire(libraryRoot: root)
            defer { lease?.release() }
            let version = try pool.read(version)
            let backup = try LibraryStore.writeBackup(of: pool, into: root.appendingPathComponent("Backups"),
                                                      named: "\(LibraryStore.backupStamp())-v\(version)")
            do { _ = try LibraryStore.inspectBackup(backup.url) }
            catch {
                try? FileManager.default.removeItem(at: backup.url)
                throw error
            }
            try SchemaUpgrade.run(pool)
        }
    }

    private static func fill(_ pool: DatabasePool) throws {
        try pool.write { db in
            guard try state(db) == .empty else { return }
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
