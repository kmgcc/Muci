import Foundation
import GRDB
import Synchronization

/// How a folder relates to the directory sources the library has (§12.3).
public enum SourceOverlap: Sendable, Equatable {
    case none
    /// The folder is this source, or lies inside it.
    case inside(String)
    /// The folder holds these sources: adding it merges them.
    case contains([String])
}

/// Following sources from playlists, and taking sources out of the library.
extension LibraryStore {
    // MARK: Overlap (§12.3)

    public func sourceOverlap(path: String) throws -> SourceOverlap {
        func folder(_ path: String) -> String { path.hasSuffix("/") ? path : path + "/" }
        let candidate = folder(path)
        let roots = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, last_known_path FROM source WHERE kind = 'directory' AND last_known_path IS NOT NULL ORDER BY created_at, id")
                .map { (id: $0["id"] as String, path: folder($0["last_known_path"])) }
        }
        if let outer = roots.first(where: { candidate.hasPrefix($0.path) }) { return .inside(outer.id) }
        let inner = roots.filter { $0.path.hasPrefix(candidate) }.map(\.id)
        return inner.isEmpty ? .none : .contains(inner)
    }

    /// Moves everything `inner` sources hold (locations, excluded folders,
    /// playlist bindings) under `outer`, whose folder contains them, and
    /// drops them. Songs, their statistics and playlists do not change.
    @discardableResult
    public func mergeSources(_ inner: [String], into outer: String) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard let root = try String.fetchOne(db, sql: "SELECT last_known_path FROM source WHERE id = ?", arguments: [outer]) else {
                throw CommandError.notFound(outer)
            }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            for id in inner where id != outer {
                guard let path = try String.fetchOne(db, sql: "SELECT last_known_path FROM source WHERE id = ?", arguments: [id]) else {
                    throw CommandError.notFound(id)
                }
                guard path.hasPrefix(prefix) else { throw CommandError.invalid("\(id) is not inside \(outer)") }
                let below = String(path.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let moved = "CASE WHEN relative_path = '' THEN ?2 ELSE ?2 || '/' || relative_path END"
                let tracks = try String.fetchAll(db, sql: """
                    SELECT DISTINCT t.id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.source_id = ?
                    """, arguments: [id])
                for table in ["media_location", "media_companion"] {
                    try db.execute(sql: "UPDATE OR IGNORE \(table) SET source_id = ?1, relative_path = \(moved) WHERE source_id = ?3 AND relative_path IS NOT NULL",
                                   arguments: [outer, below, id])
                }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO source_excluded_path (source_id, relative_path) SELECT ?1, \(moved) FROM source_excluded_path WHERE source_id = ?3
                    """, arguments: [outer, below, id])
                let innerBindings = try Row.fetchAll(db, sql: """
                    SELECT id, playlist_id, CASE WHEN relative_path = '' THEN ?1 ELSE ?1 || '/' || relative_path END AS target_path
                    FROM playlist_source_binding WHERE source_id = ?2
                    """, arguments: [below, id])
                for binding in innerBindings {
                    let innerBindingID: String = binding["id"]
                    let playlistID: String = binding["playlist_id"]
                    let targetPath: String = binding["target_path"]
                    if let existingID = try String.fetchOne(db, sql: """
                        SELECT id FROM playlist_source_binding WHERE playlist_id = ? AND source_id = ? AND relative_path = ?
                        """, arguments: [playlistID, outer, targetPath]) {
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO playlist_entry_source (playlist_id, track_id, binding_id)
                            SELECT playlist_id, track_id, ?1 FROM playlist_entry_source WHERE binding_id = ?2
                            """, arguments: [existingID, innerBindingID])
                        try db.execute(sql: """
                            INSERT OR IGNORE INTO binding_exclusion (binding_id, track_id)
                            SELECT ?1, track_id FROM binding_exclusion WHERE binding_id = ?2
                            """, arguments: [existingID, innerBindingID])
                        try db.execute(sql: "DELETE FROM playlist_source_binding WHERE id = ?", arguments: [innerBindingID])
                    } else {
                        try db.execute(sql: "UPDATE playlist_source_binding SET source_id = ?, relative_path = ? WHERE id = ?",
                                       arguments: [outer, targetPath, innerBindingID])
                    }
                }
                try db.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id])
                try context.tombstone(db, "source", id)
                context.batch.sources.insert(id)
                context.batch.media.formUnion(tracks)
                try context.searchTextChanged(db, tracks: tracks)
            }
            guard !context.batch.sources.isEmpty else { return }
            try db.execute(sql: "UPDATE source SET updated_seq = ? WHERE id = ?", arguments: [context.seq, outer])
            context.batch.sources.insert(outer)
        }
    }

    // MARK: Playlist bindings

    /// The playlist follows the source, or one folder of it: the songs it
    /// has now join, and later ones join as they are found. Returns the
    /// binding's ID; an existing one is used again.
    @discardableResult
    public func bindPlaylist(_ playlist: String, toSource source: String, folder: String = "") async throws -> String {
        let result = Mutex("")
        _ = try await perform { db, context in
            let id = try self.bind(db, playlist: playlist, source: source, folder: folder, context: &context)
            _ = try self.applyBindings(db, try Self.tracks(db, inSource: source, folder: folder), context: &context)
            result.withLock { $0 = id }
        }
        return result.withLock { $0 }
    }

    private static func tracks(_ db: Database, inSource source: String, folder: String) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
            WHERE ml.source_id = ?1 AND ml.availability != 'missing'
              AND (?2 = '' OR substr(ml.relative_path, 1, length(?2) + 1) = ?2 || '/')
              AND NOT EXISTS (
                SELECT 1 FROM source_excluded_path sep
                WHERE sep.source_id = ml.source_id
                  AND (sep.relative_path = '' OR ml.relative_path = sep.relative_path
                       OR substr(ml.relative_path, 1, length(sep.relative_path) + 1) = sep.relative_path || '/')
              )
            GROUP BY t.id ORDER BY min(ml.relative_path), t.segment_index, t.id
            """, arguments: [source, folder])
    }

    /// How many songs would join the playlist at once if it followed this
    /// source or folder. What the user took out of it stays out.
    public func tracksJoining(playlist: String, source: String, folder: String = "") throws -> Int {
        try pool.read { db in
            let tracks = try Self.tracks(db, inSource: source, folder: folder)
            return try Int.fetchOne(db, sql: """
                SELECT count(*) FROM json_each(?1) ids
                WHERE NOT EXISTS (SELECT 1 FROM playlist_entry e WHERE e.playlist_id = ?2 AND e.track_id = ids.value)
                  AND NOT EXISTS (SELECT 1 FROM playlist_exclusion x WHERE x.playlist_id = ?2 AND x.track_id = ids.value)
                """, arguments: [EffectiveMetadata.jsonArray(tracks), playlist]) ?? 0
        }
    }

    /// How many songs `unbindPlaylist` takes out of the playlist.
    public func tracksOnlyHeld(byBinding binding: String) throws -> Int {
        try pool.read { db in try Self.onlyHeld(db, by: [binding]).count }
    }

    func bind(_ db: Database, playlist: String, source: String, folder: String = "", context: inout CommandContext) throws -> String {
        for (table, id) in [("playlist", playlist), ("source", source)] {
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM \(table) WHERE id = ?", arguments: [id]) == true else { throw CommandError.notFound(id) }
        }
        guard try Self.server(ofPlaylist: playlist, db) == nil else { throw CommandError.invalid("\(playlist) belongs to a server") }
        if let id = try String.fetchOne(db, sql: "SELECT id FROM playlist_source_binding WHERE playlist_id = ? AND source_id = ? AND relative_path = ?",
                                        arguments: [playlist, source, folder]) { return id }
        let id = UUID().uuidString
        try db.execute(sql: """
            INSERT INTO playlist_source_binding (id, playlist_id, source_id, relative_path, monitor_policy, created_at) VALUES (?, ?, ?, ?, 'inherit', ?)
            """, arguments: [id, playlist, source, folder, context.now])
        context.batch.sources.insert(source)
        return id
    }

    /// The playlist stops following: songs only this binding brought leave
    /// the playlist, or stay as if added by
    /// hand. Returns how many left.
    @discardableResult
    public func unbindPlaylist(_ binding: String, keepingTracks: Bool = false) async throws -> Int {
        let count = Mutex(0)
        _ = try await perform { db, context in
            guard let row = try Row.fetchOne(db, sql: "SELECT playlist_id, source_id FROM playlist_source_binding WHERE id = ?", arguments: [binding]) else { return }
            if keepingTracks {
                try db.execute(sql: """
                    UPDATE playlist_entry SET manual = 1 WHERE playlist_id = ?1 AND manual = 0
                      AND track_id IN (SELECT track_id FROM playlist_entry_source WHERE playlist_id = ?1 AND binding_id = ?2)
                    """, arguments: [row["playlist_id"] as String, binding])
            }
            let left = try self.dropContribution(db, bindings: [binding], context: &context)
            try db.execute(sql: "DELETE FROM playlist_source_binding WHERE id = ?", arguments: [binding])
            context.batch.sources.insert(row["source_id"])
            count.withLock { $0 = left }
        }
        return count.withLock { $0 }
    }

    /// Entries no one but these bindings put there.
    private static func onlyHeld(_ db: Database, by bindings: [String]) throws -> [Row] {
        try Row.fetchAll(db, sql: """
            SELECT e.playlist_id, e.track_id FROM playlist_entry e
            WHERE e.manual = 0
              AND EXISTS (SELECT 1 FROM playlist_entry_source s WHERE s.playlist_id = e.playlist_id AND s.track_id = e.track_id
                          AND s.binding_id IN (SELECT value FROM json_each(?1)))
              AND NOT EXISTS (SELECT 1 FROM playlist_entry_source s WHERE s.playlist_id = e.playlist_id AND s.track_id = e.track_id
                              AND s.binding_id NOT IN (SELECT value FROM json_each(?1)))
            """, arguments: [EffectiveMetadata.jsonArray(bindings)])
    }

    private func dropContribution(_ db: Database, bindings: [String], context: inout CommandContext) throws -> Int {
        let json = EffectiveMetadata.jsonArray(bindings)
        let leaving = try Self.onlyHeld(db, by: bindings)
        for row in leaving {
            try db.execute(sql: "DELETE FROM playlist_entry WHERE playlist_id = ? AND track_id = ?",
                           arguments: [row["playlist_id"] as String, row["track_id"] as String])
        }
        try db.execute(sql: "DELETE FROM playlist_entry_source WHERE binding_id IN (SELECT value FROM json_each(?))", arguments: [json])
        for playlist in Set(leaving.map { $0["playlist_id"] as String }) {
            try compactPositions(db, playlist: playlist)
            context.batch.playlistEntries.insert(playlist)
        }
        return leaving.count
    }

    /// Puts these tracks into every playlist that follows a source they are
    /// in, at the end and in this order. Returns, by playlist, the tracks
    /// its bindings hold.
    func applyBindings(_ db: Database, _ tracks: [String], context: inout CommandContext) throws -> [String: Set<String>] {
        guard !tracks.isEmpty else { return [:] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT b.id AS binding, b.playlist_id AS playlist, t.id AS track
            FROM json_each(?) ids JOIN track t ON t.id = ids.value
            JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.source_id IS NOT NULL AND ml.availability != 'missing'
            JOIN playlist_source_binding b ON b.source_id = ml.source_id AND b.monitor_policy != 'off'
              AND (b.relative_path = '' OR substr(ml.relative_path, 1, length(b.relative_path) + 1) = b.relative_path || '/')
            WHERE NOT EXISTS (SELECT 1 FROM binding_exclusion x WHERE x.binding_id = b.id AND x.track_id = t.id)
              AND NOT EXISTS (SELECT 1 FROM playlist_exclusion x WHERE x.playlist_id = b.playlist_id AND x.track_id = t.id)
              AND NOT EXISTS (
                SELECT 1 FROM source_excluded_path sep
                WHERE sep.source_id = ml.source_id
                  AND (sep.relative_path = '' OR ml.relative_path = sep.relative_path
                       OR substr(ml.relative_path, 1, length(sep.relative_path) + 1) = sep.relative_path || '/')
              )
            """, arguments: [EffectiveMetadata.jsonArray(tracks)])
        guard !rows.isEmpty else { return [:] }
        var result: [String: Set<String>] = [:]
        var bindings: [String: [String: [String]]] = [:]
        for row in rows {
            result[row["playlist"], default: []].insert(row["track"])
            bindings[row["playlist"], default: [:]][row["track"], default: []].append(row["binding"])
        }
        for (playlist, held) in result {
            let members = Set(try String.fetchAll(db, sql: """
                SELECT track_id FROM playlist_entry WHERE playlist_id = ? AND track_id IN (SELECT value FROM json_each(?))
                """, arguments: [playlist, EffectiveMetadata.jsonArray(Array(held))]))
            let isReversed = try Self.isCustomReversed(db, .playlist(playlist))
            var next = (try Int.fetchOne(db, sql: "SELECT max(position) FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]) ?? -1) + 1
            var seen: Set<String> = []
            let ordered = tracks.filter { held.contains($0) && seen.insert($0).inserted }
            let joining = isReversed ? ordered.reversed() : ordered
            for track in joining {
                if !members.contains(track) {
                    try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES (?, ?, ?, ?, 0)",
                                   arguments: [playlist, track, next, context.now])
                    next += 1
                    context.batch.playlistEntries.insert(playlist)
                }
                for binding in bindings[playlist]?[track] ?? [] {
                    try db.execute(sql: "INSERT OR IGNORE INTO playlist_entry_source (playlist_id, track_id, binding_id) VALUES (?, ?, ?)",
                                   arguments: [playlist, track, binding])
                }
            }
        }
        return result
    }

    // MARK: Removing a source

    /// How many songs `removeSource` takes out of the library.
    public func tracksOnlyInSource(_ id: String) throws -> Int {
        try pool.read { db in try Self.tracksOnly(db, inSource: id).count }
    }

    private static func tracksOnly(_ db: Database, inSource id: String) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT DISTINCT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
            WHERE ml.source_id = ?1
              AND NOT EXISTS (SELECT 1 FROM media_location o WHERE o.media_asset_id = ml.media_asset_id AND o.source_id IS NOT ?1)
              AND NOT EXISTS (SELECT 1 FROM playlist_entry e WHERE e.track_id = t.id AND e.manual = 1)
            """, arguments: [id])
    }

    /// Takes a source out: its songs leave the library and their files stay
    /// (no ignore rule: adding the folder again brings them back). As in v1,
    /// a song that is also elsewhere stays, and one the user put into a
    /// playlist stays as missing.
    @discardableResult
    public func removeSource(_ id: String) async throws -> LibraryChangeBatch? {
        try await perform(durable: true) { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM source WHERE id = ?", arguments: [id]) == true else { throw CommandError.notFound(id) }
            let bindings = try String.fetchAll(db, sql: "SELECT id FROM playlist_source_binding WHERE source_id = ?", arguments: [id])
            _ = try self.dropContribution(db, bindings: bindings, context: &context)
            try self.removeTracks(db, try Self.tracksOnly(db, inSource: id), ignoring: false, context: &context)

            let staying = try Row.fetchAll(db, sql: """
                SELECT ml.id, ml.media_asset_id, ml.is_primary,
                       (SELECT o.id FROM media_location o WHERE o.media_asset_id = ml.media_asset_id AND o.source_id IS NOT ?1
                        ORDER BY o.availability != 'available', o.id LIMIT 1) AS other
                FROM media_location ml WHERE ml.source_id = ?1
                """, arguments: [id])
            var searchChanged: Set<String> = []
            for row in staying {
                let asset: String = row["media_asset_id"], location: String = row["id"]
                let tracks = try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id = ?", arguments: [asset])
                context.batch.media.formUnion(tracks)
                if let other: String = row["other"] {
                    try db.execute(sql: "DELETE FROM media_location WHERE id = ?", arguments: [location])
                    if row["is_primary"] {
                        try db.execute(sql: "UPDATE media_location SET is_primary = 1 WHERE id = ?", arguments: [other])
                        searchChanged.formUnion(tracks)
                    }
                } else {
                    try db.execute(sql: "UPDATE media_location SET source_id = NULL, relative_path = NULL, availability = 'missing' WHERE id = ?", arguments: [location])
                    try db.execute(sql: "UPDATE track SET availability = 'missing', updated_seq = ? WHERE media_asset_id = ?", arguments: [context.seq, asset])
                    for track in tracks { context.trackUpdated(track, [.display]) }
                    searchChanged.formUnion(tracks)
                }
            }
            try context.searchTextChanged(db, tracks: searchChanged)
            try db.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id])
            try context.tombstone(db, "source", id)
            context.batch.sources.insert(id)
        }
    }
}
