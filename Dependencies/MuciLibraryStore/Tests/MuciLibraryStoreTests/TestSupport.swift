import Foundation
import GRDB
@testable import MuciLibraryStore

/// Where a library can be made; nothing is there yet.
func unusedLibraryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("library-\(UUID().uuidString)")
}

extension LibraryStore {
    /// File-area tests link artwork to bare owner IDs at a fixed clock;
    /// the real command (`setArtwork`) needs an existing owner and a source.
    func linkArtwork(ownerType: String, ownerID: String, hash: String?, now: Int64 = LibraryStore.nowMs()) throws {
        try pool.write { db in
            let old = try String.fetchOne(db, sql: "SELECT resource_hash FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork'",
                                          arguments: [ownerType, ownerID])
            if let hash {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO resource_link (owner_type, owner_id, role, resource_hash, origin, selected_by, provider, recorded_at)
                    VALUES (?, ?, 'artwork', ?, 'user_file', 'user', '', ?)
                    """, arguments: [ownerType, ownerID, hash, now])
                try Self.cancelCandidate(db, hash)
            } else {
                try db.execute(sql: "DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork'", arguments: [ownerType, ownerID])
            }
            if let old, old != hash { try Self.releaseIfUnreferenced(db, area: .artwork, hash: old, now: now) }
        }
    }
}
