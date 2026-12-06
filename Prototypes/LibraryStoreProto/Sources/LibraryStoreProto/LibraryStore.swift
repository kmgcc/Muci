import Foundation
import GRDB

/// One open library (design §11.1). Prototype scope: create/open, pool
/// configuration, and the import command.
public final class LibraryStore: Sendable {
    public let rootURL: URL
    let pool: DatabasePool
    let artwork: HashFileArea

    public static func create(at rootURL: URL, name: String) throws -> LibraryStore {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let store = try LibraryStore(rootURL: rootURL)
        try store.pool.write { db in
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM library") == 0 {
                try db.execute(
                    sql: "INSERT INTO library (id, instance_id, display_name, mode, generation) VALUES (?, ?, ?, 'referenced', ?)",
                    arguments: [UUID().uuidString, UUID().uuidString, name, UUID().uuidString]
                )
            }
        }
        return store
    }

    public init(rootURL: URL) throws {
        self.rootURL = rootURL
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
        }
        pool = try DatabasePool(path: rootURL.appendingPathComponent("Library.sqlite").path, configuration: config)
        try pool.write { db in
            let appID = try Int32.fetchOne(db, sql: "PRAGMA application_id") ?? 0
            if appID == 0 {
                try db.execute(sql: "PRAGMA application_id = \(Schema.applicationID)")
            } else if appID != Schema.applicationID {
                throw LibraryStoreError.notAMuciLibrary
            }
        }
        try Schema.migrator.migrate(pool)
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

public enum LibraryStoreError: Error {
    case notAMuciLibrary
}
