import Foundation
import GRDB

/// Removing tracks from the library (design §9.3, §9.6).
///
/// One durable transaction deletes the rows and leaves tombstones; the
/// file work it implies is only queued:
/// - a CUE / SACD segment whose file keeps other tracks is marked
///   `removed` in `track_segment_state`, so the next scan does not bring
///   it back;
/// - a file left with no track loses its `media_asset`. A managed file is
///   queued as `delete_media` (run by `runFileOperations`); an in-place
///   file gets an `ignore_rule` and stays on disk;
/// - artwork and motion files left with no link become GC candidates;
///   inline lyrics left with no link are deleted with their bytes.
///
/// Albums and artists left with no tracks stay as rows: lists join
/// through tracks, and their user edits come back with the next import.
extension LibraryStore {
    @discardableResult
    public func removeTracks(_ ids: [String]) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty else { return nil }
        return try await perform(durable: true) { db, context in
            try self.removeTracks(db, ids, context: &context)
        }
    }

    func removeTracks(_ db: Database, _ ids: [String], context: inout CommandContext) throws {
        let json = EffectiveMetadata.jsonArray(Array(Set(ids)))
        let inList = "IN (SELECT value FROM json_each(?))"
        let tracks = try Row.fetchAll(db, sql: "SELECT id, media_asset_id, segment_index, album_id FROM track WHERE id \(inList)", arguments: [json])
        guard !tracks.isEmpty else { return }

        let playlists = try String.fetchAll(db, sql: "SELECT DISTINCT playlist_id FROM playlist_entry WHERE track_id \(inList)", arguments: [json])
        let artists = try String.fetchAll(db, sql: "SELECT DISTINCT artist_id FROM track_artist WHERE track_id \(inList)", arguments: [json])
        let resources = try Row.fetchAll(db, sql: """
            SELECT DISTINCT r.hash, r.storage FROM resource_link rl JOIN resource r ON r.hash = rl.resource_hash
            WHERE rl.owner_type = 'track' AND rl.owner_id \(inList)
            """, arguments: [json])
        let motions = try String.fetchAll(db, sql: """
            SELECT DISTINCT motion_hash FROM motion_link WHERE owner_type = 'track' AND motion_hash IS NOT NULL AND owner_id \(inList)
            """, arguments: [json])

        // Rows keyed by track ID without a foreign key.
        try db.execute(sql: "DELETE FROM resource_link WHERE owner_type = 'track' AND owner_id \(inList)", arguments: [json])
        try db.execute(sql: "DELETE FROM motion_link WHERE owner_type = 'track' AND owner_id \(inList)", arguments: [json])
        try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id \(inList)", arguments: [json])
        try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type IN ('album','artist') AND item_id \(inList)", arguments: [json])
        // The rest cascades (artists, stats, playlist entries, exclusions);
        // history keeps its snapshot with track_id NULL.
        try db.execute(sql: "DELETE FROM track WHERE id \(inList)", arguments: [json])

        for track in tracks {
            let id: String = track["id"]
            try context.tombstone(db, "track", id)
            context.batch.tracksDeleted.insert(id)
            if let album: String = track["album_id"] { context.batch.albums.insert(album) }
        }
        context.batch.artists.formUnion(artists)
        for playlist in playlists {
            try compactPositions(db, playlist: playlist)
            context.batch.playlistEntries.insert(playlist)
        }

        for row in resources {
            let hash: String = row["hash"]
            if (row["storage"] as String) == "file" {
                try Self.releaseIfUnreferenced(db, area: .artwork, hash: hash, now: context.now)
            } else {
                try db.execute(sql: """
                    DELETE FROM resource WHERE hash = ? AND NOT EXISTS (SELECT 1 FROM resource_link WHERE resource_hash = ?)
                    """, arguments: [hash, hash])
            }
        }
        for hash in motions { try Self.releaseIfUnreferenced(db, area: .motion, hash: hash, now: context.now) }

        var assets: [String: [Int64]] = [:]
        for track in tracks {
            let asset: String = track["media_asset_id"]
            let segment: Int64? = track["segment_index"]
            assets[asset, default: []].append(contentsOf: segment.map { [$0] } ?? [])
        }
        for (asset, segments) in assets {
            let remaining = try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE media_asset_id = ?", arguments: [asset]) ?? 0
            if remaining > 0 {
                for segment in segments {
                    try db.execute(sql: "INSERT OR IGNORE INTO track_segment_state (media_asset_id, segment_index, state) VALUES (?, ?, 'removed')",
                                   arguments: [asset, segment])
                }
            } else {
                try releaseAsset(db, asset, now: context.now)
            }
        }
    }

    /// The asset's last track is gone: queue managed files, ignore in-place ones.
    private func releaseAsset(_ db: Database, _ asset: String, now: Int64) throws {
        let locations = try Row.fetchAll(db, sql: """
            SELECT ml.kind, ml.managed_path, ml.volume_uuid, ml.file_id, ml.partial_digest,
                   coalesce(ml.last_known_path, s.last_known_path || '/' || ml.relative_path) AS path
            FROM media_location ml LEFT JOIN source s ON s.id = ml.source_id
            WHERE ml.media_asset_id = ?
            """, arguments: [asset])
        for location in locations {
            if (location["kind"] as String) == "managed" {
                if let path: String = location["managed_path"] { try queueMediaDeletion(db, managedPath: path) }
            } else {
                try db.execute(sql: """
                    INSERT INTO ignore_rule (id, volume_uuid, file_id, partial_digest, last_known_path, reason, created_at)
                    VALUES (?, ?, ?, ?, ?, 'removed', ?)
                    """, arguments: [UUID().uuidString, location["volume_uuid"], location["file_id"], location["partial_digest"],
                                     location["path"], now])
            }
        }
        for path in try String.fetchAll(db, sql: "SELECT managed_path FROM media_companion WHERE media_asset_id = ? AND managed_path IS NOT NULL",
                                        arguments: [asset]) {
            try queueMediaDeletion(db, managedPath: path)
        }
        try db.execute(sql: "DELETE FROM media_asset WHERE id = ?", arguments: [asset])
    }
}
