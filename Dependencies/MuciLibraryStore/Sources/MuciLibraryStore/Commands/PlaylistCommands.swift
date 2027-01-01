import Foundation
import GRDB
import Synchronization

/// Playlist commands. Membership rules are v1's
/// `ReferencedPlaylistMembershipStore` (design §3.3 playlist_entry): a member
/// is manual, or brought in by source bindings, or both.
extension LibraryStore {
    /// Creates a playlist, with these tracks when given, and returns its ID.
    /// `server`: the playlist belongs there and holds its songs only.
    public func createPlaylist(name: String, description: String? = nil, trackIDs: [String] = [], server: String? = nil,
                               id: String = UUID().uuidString) async throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CommandError.invalid("playlist name is empty") }
        _ = try await perform { db, context in
            try db.execute(sql: """
                INSERT INTO playlist (id, name, description, artwork_mode, updated_seq, created_at, updated_at) VALUES (?1, ?2, ?3, 'none', ?4, ?5, ?5)
                """, arguments: [id, name, description, context.seq, context.now])
            if let server {
                try db.execute(sql: "INSERT INTO server_playlist (playlist_id, server_id, is_editable, name) VALUES (?, ?, 1, '')", arguments: [id, server])
                try self.putSortChoice(db, .playlist(id), sortKey: Self.customKey, ascending: true, context: &context)
            }
            context.batch.playlists.insert(id)
            _ = try self.insertEntries(db, playlist: id, trackIDs: trackIDs, at: nil, context: &context)
        }
        return id
    }

    /// Renames or re-describes a playlist; `nil` leaves a field as it is.
    @discardableResult
    public func updatePlaylist(_ id: String, name: String? = nil, description: String?? = nil) async throws -> LibraryChangeBatch? {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if name?.isEmpty == true { throw CommandError.invalid("playlist name is empty") }
        return try await perform { db, context in
            guard let row = try Row.fetchOne(db, sql: "SELECT name, description FROM playlist WHERE id = ?", arguments: [id]) else {
                throw CommandError.notFound(id)
            }
            let newName = name ?? row["name"]
            let newDescription: String? = description ?? row["description"]
            guard newName != row["name"] as String || newDescription != row["description"] as String? else { return }
            try Self.requireEditable(db, playlist: id)
            try db.execute(sql: "UPDATE playlist SET name = ?, description = ?, updated_seq = ?, updated_at = ? WHERE id = ?",
                           arguments: [newName, newDescription, context.seq, context.now, id])
            context.batch.playlists.insert(id)
        }
    }

    @discardableResult
    public func deletePlaylist(_ id: String) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            try Self.requireEditable(db, playlist: id)
            try db.execute(sql: """
                INSERT OR IGNORE INTO server_deleted_playlist (server_id, remote_playlist_id)
                SELECT server_id, remote_playlist_id FROM server_playlist WHERE playlist_id = ? AND remote_playlist_id IS NOT NULL
                """, arguments: [id])
            try self.deletePlaylist(db, id, context: &context)
        }
    }

    func deletePlaylist(_ db: Database, _ id: String, context: inout CommandContext) throws {
        try db.execute(sql: "DELETE FROM playlist WHERE id = ?", arguments: [id])
        guard db.changesCount > 0 else { return }
        try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type = 'allPlaylists' AND item_id = ?", arguments: [id])
        try context.tombstone(db, "playlist", id)
        context.batch.playlists.insert(id)
        context.batch.playlistEntries.insert(id)
    }

    /// Adds tracks by hand, in the given order, at the end or before
    /// `index`. A track already in the playlist stays where it is and
    /// becomes manual. Earlier removals of these tracks are forgotten:
    /// their source bindings may bring them back again.
    @discardableResult
    public func addToPlaylist(_ id: String, trackIDs: [String], at index: Int? = nil) async throws -> LibraryChangeBatch? {
        guard !trackIDs.isEmpty else { return nil }
        return try await perform { db, context in
            try Self.requireEditable(db, playlist: id)
            let outcome = try self.insertEntries(db, playlist: id, trackIDs: trackIDs, at: index, context: &context)
            if outcome.elsewhere > 0 { throw CommandError.invalid("\(outcome.elsewhere) songs are not on the server of \(id)") }
        }
    }

    /// `addToPlaylist` at the end, saying how many tracks joined and how
    /// many were members already (the sidebar's drop notice).
    public func addTracks(_ trackIDs: [String], toPlaylist id: String) async throws -> AssignmentOutcome {
        guard !trackIDs.isEmpty else { return AssignmentOutcome() }
        let outcome = Mutex(AssignmentOutcome())
        _ = try await perform { db, context in
            try Self.requireEditable(db, playlist: id)
            let result = try self.insertEntries(db, playlist: id, trackIDs: trackIDs, at: nil, context: &context)
            outcome.withLock { $0 = result }
        }
        return outcome.withLock { $0 }
    }

    func insertEntries(_ db: Database, playlist id: String, trackIDs: [String], at index: Int?,
                       promotingExisting: Bool = true, context: inout CommandContext) throws -> AssignmentOutcome {
        guard try Bool.fetchOne(db, sql: "SELECT 1 FROM playlist WHERE id = ?", arguments: [id]) == true else { throw CommandError.notFound(id) }
        guard !trackIDs.isEmpty else { return AssignmentOutcome() }
        if let server = try Self.server(ofPlaylist: id, db) {
            return try insertServerEntries(db, playlist: id, server: server, trackIDs: trackIDs, at: index, context: &context)
        }
        return try insertOwnEntries(db, playlist: id, trackIDs: trackIDs, at: index, promotingExisting: promotingExisting, context: &context)
    }

    /// Songs the playlist's server lacks stay out; one that is in under
    /// another version is in.
    private func insertServerEntries(_ db: Database, playlist id: String, server: (id: String, isEditable: Bool), trackIDs: [String], at index: Int?,
                                     context: inout CommandContext) throws -> AssignmentOutcome {
        let known = try existingTracks(db, trackIDs)
        let members = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [id])
        let items = try Self.items(db, of: trackIDs + members, server: server.id)
        var present = Set(members.compactMap { items[$0] })
        var outcome = AssignmentOutcome(), joining: [String] = []
        for track in Set(trackIDs) where !known.contains(track) || !server.isEditable || items[track] == nil {
            if known.contains(track) { outcome.elsewhere += 1 } else { outcome.missing += 1 }
        }
        var seen: Set<String> = []
        for track in trackIDs where seen.insert(track).inserted && known.contains(track) && server.isEditable {
            guard let item = items[track] else { continue }
            if present.insert(item).inserted { joining.append(track) } else { outcome.unchanged += 1 }
        }
        guard !joining.isEmpty else { return outcome }
        outcome.changed = try insertOwnEntries(db, playlist: id, trackIDs: joining, at: index, promotingExisting: false, context: &context).changed
        try playlistEdited(db, id)
        return outcome
    }

    private func insertOwnEntries(_ db: Database, playlist id: String, trackIDs: [String], at index: Int?,
                                  promotingExisting: Bool, context: inout CommandContext) throws -> AssignmentOutcome {
        let known = try existingTracks(db, trackIDs)
        let members = Set(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [id]))
        var seen: Set<String> = []
        let fresh = trackIDs.filter { known.contains($0) && !members.contains($0) && seen.insert($0).inserted }
        var changed = false
        try forgetExclusions(db, playlist: id, tracks: trackIDs.filter(known.contains))
        if promotingExisting {
            for track in trackIDs where known.contains(track) {
                if members.contains(track) {
                    try db.execute(sql: "UPDATE playlist_entry SET manual = 1 WHERE playlist_id = ? AND track_id = ? AND manual = 0", arguments: [id, track])
                    changed = changed || db.changesCount > 0
                }
            }
        }
        if !fresh.isEmpty {
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM playlist_entry WHERE playlist_id = ?", arguments: [id]) ?? 0
            // Where the list shows positions last first, "before `index`" and
            // the order of the new songs turn around with it.
            let isReversed = try Self.isCustomReversed(db, .playlist(id))
            let shown = min(max(index ?? count, 0), count)
            let start = isReversed && index != nil ? count - shown : shown
            let joining = isReversed ? fresh.reversed() : fresh
            // Positions stay 0..<n: open a gap of `fresh.count` at `start`.
            try db.execute(sql: "UPDATE playlist_entry SET position = position + ? WHERE playlist_id = ? AND position >= ?",
                           arguments: [fresh.count, id, start])
            for (offset, track) in joining.enumerated() {
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES (?, ?, ?, ?, 1)",
                               arguments: [id, track, start + offset, context.now])
            }
            changed = true
        }
        if changed { context.batch.playlistEntries.insert(id) }
        let requested = Set(trackIDs)
        return AssignmentOutcome(changed: fresh.count, unchanged: requested.intersection(known).count - fresh.count,
                                 missing: requested.subtracting(known).count)
    }

    /// The user wants these tracks here: their earlier removals from the
    /// playlist no longer count.
    func forgetExclusions(_ db: Database, playlist: String, tracks: [String]) throws {
        let json = EffectiveMetadata.jsonArray(tracks)
        try db.execute(sql: "DELETE FROM playlist_exclusion WHERE playlist_id = ? AND track_id IN (SELECT value FROM json_each(?))", arguments: [playlist, json])
        try db.execute(sql: """
            DELETE FROM binding_exclusion WHERE track_id IN (SELECT value FROM json_each(?))
              AND binding_id IN (SELECT id FROM playlist_source_binding WHERE playlist_id = ?)
            """, arguments: [json, playlist])
    }

    /// Removes tracks by hand. Bindings that brought a track in record an
    /// exclusion so a rescan does not bring it back; a track no binding
    /// brought gets a playlist exclusion (design §10.5).
    @discardableResult
    public func removeFromPlaylist(_ id: String, trackIDs: [String]) async throws -> LibraryChangeBatch? {
        guard !trackIDs.isEmpty else { return nil }
        return try await perform { db, context in
            try Self.requireEditable(db, playlist: id)
            try self.removeEntries(db, playlist: id, trackIDs: trackIDs, context: &context)
        }
    }

    func removeEntries(_ db: Database, playlist id: String, trackIDs: [String], context: inout CommandContext) throws {
        var removed = false
        for track in Set(trackIDs) {
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM playlist_entry WHERE playlist_id = ? AND track_id = ?", arguments: [id, track]) == true
            else { continue }
            let bindings = try String.fetchAll(db, sql: "SELECT binding_id FROM playlist_entry_source WHERE playlist_id = ? AND track_id = ?",
                                               arguments: [id, track])
            for binding in bindings {
                try db.execute(sql: "INSERT OR IGNORE INTO binding_exclusion (binding_id, track_id) VALUES (?, ?)", arguments: [binding, track])
            }
            if bindings.isEmpty {
                try db.execute(sql: "INSERT OR IGNORE INTO playlist_exclusion (playlist_id, track_id) VALUES (?, ?)", arguments: [id, track])
            }
            try db.execute(sql: "DELETE FROM playlist_entry WHERE playlist_id = ? AND track_id = ?", arguments: [id, track])
            removed = true
        }
        guard removed else { return }
        try compactPositions(db, playlist: id)
        try playlistEdited(db, id)
        context.batch.playlistEntries.insert(id)
    }

    /// Puts the members in this order, as the playlist shows it. `trackIDs`
    /// must list every member as often as it is there. `ascending` also makes the entry order,
    /// in that direction, the playlist's sort choice.
    @discardableResult
    public func reorderPlaylist(_ id: String, trackIDs: [String], ascending: Bool? = nil) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let isReversed = try ascending.map { !$0 } ?? Self.isCustomReversed(db, .playlist(id))
            let trackIDs = isReversed ? trackIDs.reversed() : trackIDs
            let current = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
            guard current.sorted() == trackIDs.sorted() else {
                throw CommandError.invalid("the new order must list every member of \(id) once")
            }
            if current != trackIDs {
                try Self.requireEditable(db, playlist: id)
                try self.playlistEdited(db, id)
                // Entries of the same song keep their order among themselves.
                var entries: [String: [Int64]] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT id, track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position DESC", arguments: [id]) {
                    entries[row["track_id"], default: []].append(row["id"])
                }
                for (position, track) in trackIDs.enumerated() {
                    try db.execute(sql: "UPDATE playlist_entry SET position = ? WHERE id = ?", arguments: [position, entries[track]?.popLast()])
                }
                context.batch.playlistEntries.insert(id)
            }
            if let ascending { try self.putSortChoice(db, .playlist(id), sortKey: Self.customKey, ascending: ascending, context: &context) }
        }
    }

    /// Renumbers positions 0..<n keeping their order.
    func compactPositions(_ db: Database, playlist: String) throws {
        try db.execute(sql: """
            UPDATE playlist_entry SET position = ranked.n FROM
              (SELECT id, row_number() OVER (ORDER BY position) - 1 AS n FROM playlist_entry WHERE playlist_id = ?) AS ranked
            WHERE playlist_entry.id = ranked.id AND playlist_entry.position != ranked.n
            """, arguments: [playlist])
    }

}
