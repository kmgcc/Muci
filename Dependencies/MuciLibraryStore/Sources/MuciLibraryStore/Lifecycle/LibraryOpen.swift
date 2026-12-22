import Foundation
import GRDB

public enum LibraryOpenError: Error, Equatable, Sendable {
    /// No `Library.sqlite` at the location.
    case noLibrary(URL)
    /// A migration target that was never enabled (design §14.6): it goes
    /// through "finish migration", not the normal session.
    case migrationNotFinished(phase: String)
}

/// design §16.2 open and §11.4 close for one library root.
extension LibraryStore {
    /// 1. lease, 2. schema check and upgrade (forced backup first),
    /// 3. refuse an unfinished migration. Copy detection (§16.3) and file
    /// operation compensation (§10) follow in the session.
    public static func open(at root: URL) throws -> LibraryStore {
        if hasLostItsDatabase(root) { throw LibraryStoreError.damaged }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Library.sqlite").path) else {
            throw LibraryOpenError.noLibrary(root)
        }
        let lease = try LibraryLease.acquire(libraryRoot: root)
        let store = try LibraryStore(rootURL: root, schemaSteps: Schema.steps, lease: lease)
        if let phase = try store.migrationPhase(), phase != "committed" {
            try? store.pool.close()
            lease.release()
            throw LibraryOpenError.migrationNotFinished(phase: phase)
        }
        return store
    }

    /// `migration_state.phase`, or nil for a library that was never migrated.
    func migrationPhase() throws -> String? {
        try pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'phase'")
        }
    }

    /// §11.4 steps 3–4: passive checkpoint, close the pool, drop the lease.
    /// The session has already stopped its services and waited for writes.
    public func close() throws {
        _ = try? pool.writeWithoutTransaction { db in try db.checkpoint(.passive) }
        try pool.close()
        lease?.release()
    }

    public var holdsWriterLease: Bool { lease?.isHeld ?? false }
}
