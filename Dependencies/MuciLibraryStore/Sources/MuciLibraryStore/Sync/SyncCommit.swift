import Foundation
import GRDB

/// How far a volume's events have been taken in (design §12.1).
public struct SyncCursor: Sendable, Equatable {
    /// The sources up to date with it.
    public var sourceIDs: [String]
    public var eventID: UInt64?
    public var historyUUID: String?

    public init(sourceIDs: [String], eventID: UInt64?, historyUUID: String?) {
        self.sourceIDs = sourceIDs
        self.eventID = eventID
        self.historyUUID = historyUUID
    }
}

/// A source as the file sync sees it.
public struct SyncSource: Sendable, Equatable, Identifiable {
    public var id: String
    public var isFolder: Bool
    public var displayName: String
    public var bookmark: Data?
    public var path: String?
    public var volumeUUID: String?
    public var monitorPolicy: String
    public var status: String
    public var lastEventID: UInt64?
    public var historyUUID: String?
    public var lastCheckedAt: Int64?
}

extension LibraryStore {
    public func syncSources() throws -> [SyncSource] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM source ORDER BY created_at, id").map { row in
                SyncSource(id: row["id"], isFolder: (row["kind"] as String) == "directory", displayName: row["display_name"], bookmark: row["root_bookmark"],
                           path: row["last_known_path"], volumeUUID: row["volume_uuid"], monitorPolicy: row["monitor_policy"], status: row["status"],
                           lastEventID: (row["fsevents_last_event_id"] as Int64?).map { UInt64(bitPattern: $0) }, historyUUID: row["fsevents_device_uuid"],
                           lastCheckedAt: row["last_reconciled_at"])
            }
        }
    }

    /// The folders that hold `planLooseFiles`' files.
    public func looseFileFolders() throws -> Set<String> {
        try pool.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT ml.last_known_path FROM media_location ml LEFT JOIN source s ON s.id = ml.source_id
                WHERE ml.kind = 'referenced' AND ml.last_known_path IS NOT NULL
                  AND (ml.source_id IS NULL OR s.kind = 'file' OR ml.video_source IS NOT NULL OR lower(ml.relative_path) LIKE '%.ncm')
                """).map { ($0 as NSString).deletingLastPathComponent })
        }
    }

    // MARK: Applying

    /// Writes a plan in one transaction (design §12.2), with the cursor when
    /// the plan has no new files: those are imported first, so that a stop
    /// in between finds them again. Rows that changed since the plan was
    /// made are left as they are.
    @discardableResult
    public func applySync(_ plan: SyncPlan, cursor: SyncCursor? = nil) async throws -> LibraryChangeBatch? {
        // Not library data: no change batch.
        if !plan.liftedRules.isEmpty { try await liftRules(plan.liftedRules) }
        let batch = plan.hasChanges ? try await perform { db, context in
            try self.apply(db, plan, context: &context)
            if let cursor { try Self.save(db, cursor, now: context.now) }
        } : nil
        if batch == nil, let cursor { try await saveSyncCursor(cursor) }
        return batch
    }

    private func liftRules(_ ids: [String]) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM ignore_rule WHERE id IN (SELECT value FROM json_each(?))", arguments: [EffectiveMetadata.jsonArray(ids)])
        }
    }

    /// Not library data: no change batch.
    public func saveSyncCursor(_ cursor: SyncCursor) async throws {
        guard !cursor.sourceIDs.isEmpty else { return }
        try await pool.write { db in try Self.save(db, cursor, now: Self.nowMs()) }
    }

    /// The managed `Media/` folder has no source row to keep its cursor in.
    public func saveMediaCursor(eventID: UInt64?, historyUUID: String?) async throws {
        let object: [String: Any] = ["eventID": eventID.map { String($0) } ?? "", "historyUUID": historyUUID ?? "", "checkedAt": Self.nowMs()]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        try await pool.write { db in try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES ('sync.media', ?)", arguments: [text]) }
    }

    public func mediaCursor() throws -> (eventID: UInt64?, historyUUID: String?, checkedAt: Int64?) {
        let text = try pool.read { db in try String.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = 'sync.media'") }
        let json = LJ(text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
        return (json["eventID"].string.flatMap(UInt64.init), json["historyUUID"].string.flatMap { $0.isEmpty ? nil : $0 }, (json["checkedAt"].value as? NSNumber)?.int64Value)
    }

    private static func save(_ db: Database, _ cursor: SyncCursor, now: Int64) throws {
        try db.execute(sql: """
            UPDATE source SET fsevents_last_event_id = ?, fsevents_device_uuid = ?, last_reconciled_at = ? WHERE id IN (SELECT value FROM json_each(?))
            """, arguments: [cursor.eventID.map { Int64(bitPattern: $0) }, cursor.historyUUID, now, EffectiveMetadata.jsonArray(cursor.sourceIDs)])
    }

    private func apply(_ db: Database, _ plan: SyncPlan, context: inout CommandContext) throws {
        let current = try db.cachedStatement(sql: """
            SELECT source_id, coalesce(managed_path, relative_path, '') AS path, file_id, size, mtime_ns FROM media_location WHERE id = ?
            """)
        func isCurrent(_ old: KnownLocation) throws -> Bool {
            guard let row = try Row.fetchOne(current, arguments: [old.id]) else { return false }
            return row["source_id"] == old.sourceID && row["path"] == old.path && row["file_id"] == old.fileID && row["size"] == old.size
                && row["mtime_ns"] == old.mtimeNs
        }
        let changes = try plan.changes.filter { change in
            switch change {
            case .restored(let old), .identified(let old, _), .changed(let old, _), .moved(let old, _, _), .missing(let old, _), .unavailable(let old, _):
                try isCurrent(old)
            case .new: false
            }
        }
        /// Media whose playability may have changed.
        var assets: Set<String> = []
        /// Media now somewhere else or with other bytes or location availability.
        var touched: Set<String> = []
        /// Media whose displayed path changed outside `moved`.
        var pathChanged: Set<String> = []
        var moved: [(old: KnownLocation, file: ScannedFile)] = []
        let availability = try db.cachedStatement(sql: "UPDATE media_location SET availability = ?, availability_checked_at = ? WHERE id = ? AND availability != ?")
        let identity = try db.cachedStatement(sql: """
            UPDATE media_location SET volume_uuid = ?, file_id = ?, size = ?, mtime_ns = ?, availability = 'available', availability_checked_at = ?,
              content_digest = CASE WHEN ? THEN content_digest END, partial_digest = CASE WHEN ? THEN partial_digest END,
              file_bookmark = coalesce(?, file_bookmark)
            WHERE id = ?
            """)
        func recordIdentity(_ old: KnownLocation, _ file: ScannedFile) throws {
            let stat = file.stat, same = old.hasContent(of: stat)
            try identity.execute(arguments: [stat.volumeUUID, stat.fileID, stat.size, stat.mtimeNs, context.now, same, same, plan.bookmarks[old.id], old.id])
            if !same { try db.execute(sql: "UPDATE media_asset SET byte_size = ? WHERE id = ?", arguments: [stat.size, old.assetID]) }
            assets.insert(old.assetID)
            touched.insert(old.assetID)
        }
        for change in changes {
            switch change {
            case .restored(let old):
                try availability.execute(arguments: ["available", context.now, old.id, "available"])
                if db.changesCount > 0 { assets.insert(old.assetID); touched.insert(old.assetID) }
            case .unavailable(let old, let state):
                try availability.execute(arguments: [state, context.now, old.id, state])
                if db.changesCount > 0 { assets.insert(old.assetID); touched.insert(old.assetID) }
            case .missing(let old, let pathTaken):
                try availability.execute(arguments: ["missing", context.now, old.id, "missing"])
                if db.changesCount > 0 { assets.insert(old.assetID); touched.insert(old.assetID) }
                // It keeps the identity: the file may turn up elsewhere.
                if pathTaken {
                    try db.execute(sql: "UPDATE media_location SET source_id = NULL, relative_path = NULL WHERE id = ?", arguments: [old.id])
                    if db.changesCount > 0 {
                        assets.insert(old.assetID)
                        touched.insert(old.assetID)
                        pathChanged.insert(old.assetID)
                    }
                }
            case .identified(let old, let file), .changed(let old, let file):
                try recordIdentity(old, file)
            case .moved(let old, let file, _):
                try recordIdentity(old, file)
                // Every moved file leaves first: two may have swapped names.
                try db.execute(sql: "UPDATE media_location SET source_id = NULL, relative_path = NULL WHERE id = ?", arguments: [old.id])
                moved.append((old, file))
            case .new: break
            }
        }

        for (old, file) in moved {
            let path = file.sourceID == nil ? nil : file.relativePath
            if let source = file.sourceID {
                for asset in try String.fetchAll(db, sql: """
                    UPDATE media_location SET source_id = NULL, relative_path = NULL, availability = 'missing' WHERE source_id = ? AND relative_path = ?
                    RETURNING media_asset_id
                    """, arguments: [source, path]) { assets.insert(asset); touched.insert(asset); pathChanged.insert(asset) }
            }
            try db.execute(sql: "UPDATE media_location SET source_id = ?, relative_path = ?, last_known_path = ? WHERE id = ?",
                           arguments: [file.sourceID, path, file.url.path, old.id])
            // A file chosen on its own is its source.
            if let source = old.sourceID, source == file.sourceID {
                try db.execute(sql: "UPDATE source SET last_known_path = ?, root_bookmark = coalesce(?, root_bookmark), updated_seq = ? WHERE id = ? AND kind = 'file'",
                               arguments: [file.url.path, plan.bookmarks[old.id] ?? FileBookmark.make(file.url), context.seq, source])
                if db.changesCount > 0 { context.batch.sources.insert(source) }
            }
            for source in Set([old.sourceID, file.sourceID].compactMap { $0 }) { context.batch.sources.insert(source) }
        }
        try dropEmptyFileSources(db, Set(moved.compactMap { $0.old.sourceID == $0.file.sourceID ? nil : $0.old.sourceID }), context: &context)

        for (location, file) in plan.originals where try isCurrent(location) {
            let taken = try Bool.fetchOne(db, sql: "SELECT 1 FROM media_location WHERE source_id = ? AND relative_path = ?",
                                          arguments: [location.sourceID, file.relativePath]) == true
            guard !taken else { continue }
            try db.execute(sql: "UPDATE media_location SET relative_path = ? WHERE id = ?", arguments: [file.relativePath, location.id])
            try db.execute(sql: "UPDATE conversion_record SET source_path = ?, source_identity = ? WHERE output_media_asset_id = ?",
                           arguments: [file.url.path, Self.originJSON(path: file.url.path, stat: file.stat), location.assetID])
            touched.insert(location.assetID)
            pathChanged.insert(location.assetID)
        }
        for companion in plan.companions {
            try db.execute(sql: """
                UPDATE media_companion SET source_id = ?, relative_path = ?, file_bookmark = coalesce(?, file_bookmark), volume_uuid = ?, file_id = ?, size = ?, mtime_ns = ?
                WHERE media_asset_id = ? AND role = ?
                """, arguments: [companion.sourceID, companion.relativePath, companion.bookmark, companion.stat.volumeUUID, companion.stat.fileID,
                                 companion.stat.size, companion.stat.mtimeNs, companion.assetID, companion.role])
            touched.insert(companion.assetID)
        }
        for (asset, reading) in plan.readings { try apply(db, reading, asset: asset, context: &context) }

        try refreshAvailability(db, assets, context: &context)
        let relocated = Set(moved.map(\.old.assetID))
        if !relocated.isEmpty {
            let tracks = try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id IN (SELECT value FROM json_each(?)) ORDER BY media_asset_id, segment_index",
                                             arguments: [EffectiveMetadata.jsonArray(Array(relocated))])
            try followMoves(db, tracks, context: &context)
            try context.searchTextChanged(db, tracks: tracks)
        }
        let otherPathChanged = pathChanged.subtracting(relocated)
        if !otherPathChanged.isEmpty {
            let tracks = try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id IN (SELECT value FROM json_each(?))",
                                             arguments: [EffectiveMetadata.jsonArray(Array(otherPathChanged))])
            try context.searchTextChanged(db, tracks: tracks)
        }
        // Players and pages hold file places.
        context.batch.media.formUnion(try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id IN (SELECT value FROM json_each(?))",
                                                          arguments: [EffectiveMetadata.jsonArray(Array(touched))]))
    }

    /// A track plays while any of its file's places does; otherwise it
    /// says what is wrong with the main one.
    func refreshAvailability(_ db: Database, _ assets: Set<String>, context: inout CommandContext) throws {
        guard !assets.isEmpty else { return }
        for id in try String.fetchAll(db, sql: """
            UPDATE track SET availability = v.state, updated_seq = ?
            FROM (SELECT media_asset_id, CASE WHEN max(availability = 'available') THEN 'available'
                    ELSE coalesce(max(CASE WHEN is_primary THEN availability END), 'missing') END AS state
                  FROM media_location WHERE media_asset_id IN (SELECT value FROM json_each(?)) GROUP BY media_asset_id) v
            WHERE track.media_asset_id = v.media_asset_id AND track.availability != v.state
            RETURNING id
            """, arguments: [context.seq, EffectiveMetadata.jsonArray(Array(assets))]) {
            context.trackUpdated(id, [.display])
            context.batch.media.insert(id)
        }
    }

    private func dropEmptyFileSources(_ db: Database, _ ids: Set<String>, context: inout CommandContext) throws {
        for id in ids {
            try db.execute(sql: "DELETE FROM source WHERE id = ? AND kind = 'file' AND NOT EXISTS (SELECT 1 FROM media_location ml WHERE ml.source_id = source.id)",
                           arguments: [id])
            guard db.changesCount > 0 else { continue }
            try context.tombstone(db, "source", id)
            context.batch.sources.insert(id)
        }
    }

    /// Playlists that follow a folder follow its files: a song moved
    /// out of the folder leaves, one moved in joins. A song that left every
    /// source stays, as if the user had put it there.
    private func followMoves(_ db: Database, _ tracks: [String], context: inout CommandContext) throws {
        let json = EffectiveMetadata.jsonArray(tracks)
        try db.execute(sql: """
            UPDATE playlist_entry SET manual = 1 WHERE manual = 0 AND track_id IN (SELECT value FROM json_each(?))
              AND NOT EXISTS (SELECT 1 FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                              WHERE t.id = playlist_entry.track_id AND ml.source_id IS NOT NULL)
            """, arguments: [json])
        try db.execute(sql: """
            DELETE FROM playlist_entry_source WHERE track_id IN (SELECT value FROM json_each(?))
              AND NOT EXISTS (SELECT 1 FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                              JOIN playlist_source_binding b ON b.source_id = ml.source_id AND b.id = playlist_entry_source.binding_id
                              WHERE t.id = playlist_entry_source.track_id
                                AND (b.relative_path = '' OR substr(ml.relative_path, 1, length(b.relative_path) + 1) = b.relative_path || '/'))
            """, arguments: [json])
        let left = try String.fetchAll(db, sql: """
            DELETE FROM playlist_entry WHERE manual = 0 AND track_id IN (SELECT value FROM json_each(?))
              AND NOT EXISTS (SELECT 1 FROM playlist_entry_source s WHERE s.playlist_id = playlist_entry.playlist_id AND s.track_id = playlist_entry.track_id)
            RETURNING playlist_id
            """, arguments: [json])
        for playlist in Set(left) {
            try compactPositions(db, playlist: playlist)
            context.batch.playlistEntries.insert(playlist)
        }
        _ = try applyBindings(db, tracks, context: &context)
    }

    // MARK: Changed files

    /// What the file says now replaces what it said before; values from the
    /// user, the network or an old library stay as they are.
    private func apply(_ db: Database, _ reading: SyncReading, asset: String, context: inout CommandContext) throws {
        if let audio = reading.audio {
            try db.execute(sql: """
                UPDATE media_asset SET format = coalesce(?, format), codec = ?, bitrate = ?, sample_rate = ?, bit_depth = ?, channels = ?,
                  decoded_sample_rate = ?, is_lossless = ? WHERE id = ?
                """, arguments: [audio.format, audio.codec, audio.bitrateKbps, audio.sampleRate, audio.bitDepth, audio.channels, audio.decodedSampleRate,
                                 audio.isLossless, asset])
        }
        let known = try existingTracks(db, reading.tracks.map(\.id))
        let tracks = reading.tracks.filter { known.contains($0.id) }
        let fields = EffectiveMetadata.jsonArray(reading.fields.map(\.rawValue))
        for track in tracks {
            try db.execute(sql: """
                DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND selected_by != 'user'
                  AND (origin = 'embedded' OR (origin = 'inferred' AND provider = 'fileName')) AND field IN (SELECT value FROM json_each(?))
                """, arguments: [track.id, fields])
            try putValues(db, track)
            if track.durationMs > 0 {
                try db.execute(sql: "UPDATE track SET duration_ms = ?, updated_seq = ? WHERE id = ? AND duration_ms != ?",
                               arguments: [track.durationMs, context.seq, track.id, track.durationMs])
                if db.changesCount > 0 { context.trackUpdated(track.id, [.display]) }
            }
            // A cover or lyrics from elsewhere stay.
            if let artwork = track.artwork, try linkOrigin(db, track.id, role: "artwork", in: ["embedded"]) {
                try Self.putImageRow(db, artwork)
                try putArtwork(db, .track(track.id), hash: artwork.hash, source: track.artworkSource ?? .embedded(at: context.now), context: &context)
            }
            if let lyrics = track.lyrics, try linkOrigin(db, track.id, role: track.lyricsFormat.role, in: ["embedded", "local_file"]) {
                try putLyrics(db, track.id, format: track.lyricsFormat, text: lyrics, source: track.lyricsSource ?? .embedded(at: context.now), context: &context)
            }
        }
        let touched = Set(reading.fields.map(\.rawValue))
        try applyTrackFields(db, ids: tracks.map(\.id), touched: touched.intersection(TrackColumns.fields.union(TrackColumns.placementFields)), context: &context)
    }

    /// The slot is empty or holds something the file itself gave.
    private func linkOrigin(_ db: Database, _ track: String, role: String, in origins: Set<String>) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT origin, selected_by FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role = ?",
                                         arguments: [track, role]) else { return true }
        return (row["selected_by"] as String) != "user" && origins.contains(row["origin"])
    }

    // MARK: Sources that come and go

    /// The disk is away (`offline`) or access was refused
    /// (`permissionDenied`): nothing is judged missing (design §12.4).
    @discardableResult
    public func markSourceUnavailable(_ id: String, isDenied: Bool) async throws -> LibraryChangeBatch? {
        let (status, availability) = isDenied ? ("permissionDenied", "permissionDenied") : ("offline", "volumeUnavailable")
        return try await perform { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM source WHERE id = ?", arguments: [id]) == true else { throw CommandError.notFound(id) }
            try db.execute(sql: "UPDATE source SET status = ?, updated_seq = ? WHERE id = ? AND status != ?", arguments: [status, context.seq, id, status])
            if db.changesCount > 0 { context.batch.sources.insert(id) }
            let assets = try String.fetchAll(db, sql: """
                UPDATE media_location SET availability = ?, availability_checked_at = ? WHERE source_id = ? AND availability NOT IN ('missing', ?)
                RETURNING media_asset_id
                """, arguments: [availability, context.now, id, availability])
            try self.refreshAvailability(db, Set(assets), context: &context)
        }
    }

    /// The source's folder is reachable at `url`: after its disk came back,
    /// its bookmark was renewed, or the user chose it again (design §17).
    /// Its songs play again once it was looked at.
    @discardableResult
    public func setSourceRoot(_ id: String, url: URL, bookmark: Data?) async throws -> LibraryChangeBatch? {
        let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return try await perform { db, context in
            guard let row = try Row.fetchOne(db, sql: "SELECT status, last_known_path, volume_uuid FROM source WHERE id = ?", arguments: [id])
            else { throw CommandError.notFound(id) }
            let moved = row["last_known_path"] != url.path || row["volume_uuid"] != volume
            guard moved || bookmark != nil || (row["status"] as String) != "available" else { return }
            try db.execute(sql: """
                UPDATE source SET status = 'available', last_known_path = ?, volume_uuid = ?, root_bookmark = coalesce(?, root_bookmark), updated_seq = ?
                WHERE id = ?
                """, arguments: [url.path, volume, bookmark, context.seq, id])
            if moved {
                // Events of the old place say nothing about this one.
                try db.execute(sql: "UPDATE source SET fsevents_last_event_id = NULL, fsevents_device_uuid = NULL WHERE id = ?", arguments: [id])
                try db.execute(sql: """
                    UPDATE media_location SET last_known_path = ? || '/' || relative_path
                    WHERE source_id = ? AND video_source IS NULL AND lower(relative_path) NOT LIKE '%.ncm' AND (SELECT kind FROM source WHERE id = ?) = 'directory'
                    """, arguments: [url.path, id, id])
            }
            context.batch.sources.insert(id)
        }
    }
}
