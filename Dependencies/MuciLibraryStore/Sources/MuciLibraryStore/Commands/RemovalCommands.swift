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
///   file still in its place gets an `ignore_rule`, as do the movie or NCM
///   file it was made from, and stays on disk unless the user asked for the Trash
///   (`trash_user_file`, queued in the same transaction);
/// - artwork and motion files left with no link become GC candidates;
///   inline lyrics left with no link are deleted with their bytes.
///
/// Albums and artists left with no tracks stay as rows: lists join
/// through tracks, and their user edits come back with the next import.
extension LibraryStore {
    /// `trash`: the in-place files to move to the Trash, by asset ID (the
    /// app resolves them). One whose asset keeps other tracks stays.
    @discardableResult
    public func removeTracks(_ ids: [String], trash: [String: URL] = [:]) async throws -> LibraryChangeBatch? {
        guard !ids.isEmpty else { return nil }
        return try await perform(durable: true) { db, context in
            try self.removeTracks(db, ids, trash: trash, context: &context)
        }
    }

    /// Every song of these albums and artists (v1: deleting an album or
    /// artist deletes its songs).
    public func trackIDs(albums: [String] = [], artists: [String] = []) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT id FROM track WHERE album_id IN (SELECT value FROM json_each(?))
                UNION SELECT track_id FROM track_artist WHERE artist_id IN (SELECT value FROM json_each(?))
                """, arguments: [EffectiveMetadata.jsonArray(albums), EffectiveMetadata.jsonArray(artists)])
        }
    }

    /// All the tracks of the files these tracks play from, by asset:
    /// moving a shared original to the Trash takes every one of them.
    public func tracksSharingMedia(with ids: [String]) throws -> [String: [String]] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT media_asset_id, id FROM track WHERE media_asset_id IN
                  (SELECT media_asset_id FROM track WHERE id IN (SELECT value FROM json_each(?))) ORDER BY segment_index, id
                """, arguments: [EffectiveMetadata.jsonArray(ids)])
                .reduce(into: [:]) { $0[$1["media_asset_id"], default: []].append($1["id"]) }
        }
    }

    /// `ignoring: false` leaves no ignore rules: the files may come back
    /// with their source.
    func removeTracks(_ db: Database, _ ids: [String], ignoring: Bool = true, trash: [String: URL] = [:], context: inout CommandContext) throws {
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
        let volumes = ignoring ? VolumeFiles.reachable() : [:]
        for (asset, segments) in assets {
            let remaining = try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE media_asset_id = ?", arguments: [asset]) ?? 0
            if remaining > 0 {
                for segment in segments {
                    try db.execute(sql: "INSERT OR IGNORE INTO track_segment_state (media_asset_id, segment_index, state) VALUES (?, ?, 'removed')",
                                   arguments: [asset, segment])
                }
            } else {
                try releaseAsset(db, asset, ignoring: ignoring ? volumes : nil, trash: trash[asset], now: context.now)
            }
        }
    }

    /// The asset's last track is gone: queue managed files, ignore in-place
    /// ones on the given volumes or away from them.
    private func releaseAsset(_ db: Database, _ asset: String, ignoring volumes: [String: URL]?, trash: URL?, now: Int64) throws {
        let locations = try Row.fetchAll(db, sql: """
            SELECT ml.kind, ml.server_id, ml.remote_item_id, ml.managed_path, ml.volume_uuid, ml.file_id, ml.partial_digest, ml.video_source,
                   coalesce(ml.last_known_path, s.last_known_path || '/' || ml.relative_path) AS path
            FROM media_location ml LEFT JOIN source s ON s.id = ml.source_id
            WHERE ml.media_asset_id = ?
            """, arguments: [asset])
        for location in locations {
            if (location["kind"] as String) == "managed" {
                if let path: String = location["managed_path"] { try queueMediaDeletion(db, managedPath: path) }
            } else if (location["kind"] as String) == "remote" {
                try db.execute(sql: "DELETE FROM server_download WHERE server_id = ? AND remote_item_id = ?",
                               arguments: [location["server_id"] as String, location["remote_item_id"] as String])
                guard volumes != nil else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO server_removed_item (server_id, remote_item_id, removed_at) VALUES (?, ?, ?)",
                               arguments: [location["server_id"] as String, location["remote_item_id"] as String, now])
            } else if let volumes {
                try ignore(db, volumes, volume: location["volume_uuid"], fileID: location["file_id"], digest: location["partial_digest"],
                           path: location["path"], now: now)
                // The movie the sound came from must not return either.
                if let text: String = location["video_source"] {
                    let source = LJ(try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                    let identity = LegacyFileIdentity(source["fingerprint"]["identity"])
                    try ignore(db, volumes, volume: identity.volumeUUID, fileID: identity.fileID, digest: nil, path: source["path"].string, now: now)
                }
            }
        }
        let inPlace = locations.contains { ($0["kind"] as String) == "referenced" }
        if let volumes, inPlace {
            for row in try Row.fetchAll(db, sql: "SELECT source_path, source_identity FROM conversion_record WHERE output_media_asset_id = ?", arguments: [asset]) {
                let json = LJ((row["source_identity"] as String?).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
                let identity = ImportOrigins.identity(json)
                try ignore(db, volumes, volume: identity.volume, fileID: identity.fileID, digest: nil, path: row["source_path"], now: now)
            }
        }
        if let trash, inPlace { try queueTrash(db, path: trash) }
        // Kept, it would name a file the library no longer has.
        try db.execute(sql: "DELETE FROM conversion_record WHERE output_media_asset_id = ?", arguments: [asset])
        for path in try String.fetchAll(db, sql: "SELECT managed_path FROM media_companion WHERE media_asset_id = ? AND managed_path IS NOT NULL",
                                        arguments: [asset]) {
            try queueMediaDeletion(db, managedPath: path)
        }
        try db.execute(sql: "DELETE FROM media_asset WHERE id = ?", arguments: [asset])
    }

    /// A file that already left needs no rule: put back, it is wanted again.
    private func ignore(_ db: Database, _ volumes: [String: URL], volume: String?, fileID: Int64?, digest: String?, path: String?, now: Int64) throws {
        guard fileID != nil || path != nil, !VolumeFiles.isGone(path: path, volume: volume, fileID: fileID, volumes: volumes) else { return }
        try db.execute(sql: """
            INSERT INTO ignore_rule (id, volume_uuid, file_id, partial_digest, last_known_path, reason, created_at) VALUES (?, ?, ?, ?, ?, 'removed', ?)
            """, arguments: [UUID().uuidString, volume, fileID, digest, path, now])
    }
}
