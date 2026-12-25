import Foundation
import GRDB

/// Colours, thumbnails and drawn playlist covers (design §6.2): all derived
/// from `Artwork/`, so writing colours and thumbnails does not advance
/// `change_seq`. What is outstanding is a query; nothing is a ledger.
extension LibraryStore {
    /// Rotates whenever the library is restored or replaced, so derived
    /// caches keyed by it never serve stale post-backup entries.
    public func libraryGeneration() throws -> String {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT generation FROM library") ?? "" }
    }
    /// Artwork something shows: an unlinked image waits for GC instead.
    private static let shownArtwork = "EXISTS (SELECT 1 FROM resource_link rl WHERE rl.resource_hash = r.hash)"

    // MARK: Colours

    /// Colours as the App stored them (its JSON), for images that have them.
    public func artworkColors(_ hashes: [String]) throws -> [String: String] {
        guard !hashes.isEmpty else { return [:] }
        return try pool.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT hash, colors FROM artwork_color WHERE hash IN (SELECT value FROM json_each(?))",
                                                              arguments: [EffectiveMetadata.jsonArray(hashes)])
                .map { ($0["hash"] as String, $0["colors"] as String) })
        }
    }

    /// An image removed meanwhile is skipped.
    public func recordArtworkColors(_ colors: [String: String]) throws {
        guard !colors.isEmpty else { return }
        try pool.write { db in
            for (hash, json) in colors {
                try db.execute(sql: "INSERT OR REPLACE INTO artwork_color (hash, colors) SELECT hash, ? FROM resource WHERE hash = ?", arguments: [json, hash])
            }
        }
    }

    /// Images without colours, or with ones from an older algorithm
    /// (`$.version` below `version`).
    public func artworkColorBacklog(version: Int, limit: Int) throws -> Backlog<String> {
        try imageBacklog(limit: limit, missing: """
            NOT EXISTS (SELECT 1 FROM artwork_color c WHERE c.hash = r.hash AND coalesce(json_extract(c.colors, '$.version'), 0) >= ?)
            """, argument: version)
    }

    /// Every list thumbnail; each is made again when it is next shown, or
    /// when nothing else is going on.
    public func clearThumbnails() throws { try pool.write { db in try db.execute(sql: "DELETE FROM resource_variant") } }

    /// Images whose list thumbnail is not stored yet.
    public func thumbnailBacklog(variant: String, limit: Int) throws -> Backlog<String> {
        try imageBacklog(limit: limit, missing: "NOT EXISTS (SELECT 1 FROM resource_variant v WHERE v.hash = r.hash AND v.variant = ?)", argument: variant)
    }

    private func imageBacklog(limit: Int, missing: String, argument: any DatabaseValueConvertible) throws -> Backlog<String> {
        try pool.read { db in
            let images = "FROM resource r WHERE r.kind = 'image' AND r.storage = 'file' AND \(Self.shownArtwork)"
            let total = try Int.fetchOne(db, sql: "SELECT count(*) \(images)") ?? 0
            let left = try Int.fetchOne(db, sql: "SELECT count(*) \(images) AND \(missing)", arguments: [argument]) ?? 0
            let items = try String.fetchAll(db, sql: "SELECT r.hash \(images) AND \(missing) ORDER BY r.rowid DESC LIMIT ?", arguments: [argument, limit])
            return Backlog(items: items, completed: total - left, remaining: left)
        }
    }

    /// The original file of an image.
    public func artworkFile(_ hash: String) throws -> ArtworkFile? { try pool.read { db in try self.artworkFile(db, hash: hash) } }

    public func artworkFiles(_ hashes: [String]) throws -> [String: ArtworkFile] {
        try pool.read { db in
            try hashes.reduce(into: [:]) { result, hash in result[hash] = try self.artworkFile(db, hash: hash) }
        }
    }

    // MARK: Playlist covers

    /// Playlists with songs and no cover of either kind. Once drawn a cover
    /// stays, whatever happens to the songs.
    public func playlistsWithoutCover() throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT p.id FROM playlist p
                WHERE EXISTS (SELECT 1 FROM playlist_entry pe WHERE pe.playlist_id = p.id)
                  AND NOT EXISTS (SELECT 1 FROM resource_link rl WHERE rl.owner_type = 'playlist' AND rl.owner_id = p.id AND rl.resource_hash IS NOT NULL)
                ORDER BY p.created_at, p.id
                """)
        }
    }

    /// The covers of a playlist's songs, in playlist order, for drawing one.
    public func playlistTrackArtwork(_ id: String) throws -> [(trackID: String, file: ArtworkFile)] {
        try pool.read { db in
            let direction = try Self.isCustomReversed(db, .playlist(id)) ? "DESC" : "ASC"
            return try Row.fetchAll(db, sql: """
                SELECT pe.track_id, rl.resource_hash FROM playlist_entry pe
                JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = pe.track_id AND rl.role = 'artwork' AND rl.resource_hash IS NOT NULL
                WHERE pe.playlist_id = ? ORDER BY pe.position \(direction)
                """, arguments: [id])
                .compactMap { row in try self.artworkFile(db, hash: row["resource_hash"]).map { (row["track_id"], $0) } }
        }
    }

    /// Saves a drawn cover. `replacing`: the user asked for a new one, and
    /// it takes the place of a chosen cover too; otherwise it only fills an
    /// empty slot.
    @discardableResult
    public func setGeneratedPlaylistArtwork(_ id: String, hash: String, signature: String?, replacing: Bool = false) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let owner = ResourceOwner.playlist(id)
            try self.requireOwner(db, owner)
            let links = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ? AND resource_hash IS NOT NULL
                """, arguments: [id]) ?? 0
            guard replacing || links == 0 else { return }
            var removedCustom = false
            if replacing {
                let oldCustom = try String.fetchAll(db, sql: """
                    DELETE FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ? AND role = 'playlist.custom' RETURNING coalesce(resource_hash, '')
                    """, arguments: [id])
                removedCustom = !oldCustom.isEmpty
                for old in oldCustom where !old.isEmpty { try Self.releaseResource(db, old, now: context.now) }
            }
            let generatedBefore = try String.fetchOne(db, sql: """
                SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = ? AND role = 'playlist.generated'
                """, arguments: [id])
            try self.putArtwork(db, owner, hash: hash, source: .generated(at: context.now), context: &context)
            if removedCustom, generatedBefore == hash {
                try self.ownerChanged(db, owner, context: &context)
            }
            try db.execute(sql: "UPDATE playlist SET generated_artwork_signature = ? WHERE id = ?", arguments: [signature, id])
        }
    }
}
