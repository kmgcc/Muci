import Foundation
import GRDB
import Synchronization

// What goes both ways between the library and a server: plays, likes and
// playlists. Changes made here wait in the database until the server has
// them, so they survive being offline and a quit. Every item is named by the
// server's own ID.

/// A song heard here that the server has not been told of.
public struct PendingPlay: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var itemID: String
    public var playedAt: Int64
    /// It was sent before and no answer came: the server may have it.
    public var wasSent: Bool
}

public struct PendingLike: Sendable, Equatable {
    public var itemID: String
    public var liked: Bool
}

/// A playlist as its server lists it.
public struct ServerPlaylist: Sendable, Equatable {
    public var id: String
    public var name: String
    public var comment: String
    public var isEditable: Bool
    /// Differs once the list has changed; `nil` when the server does not say.
    public var revision: String?
    /// `nil`: not read, because it is as the library knows it.
    public var items: [String]?

    public init(id: String, name: String, comment: String = "", isEditable: Bool = true, revision: String? = nil, items: [String]? = nil) {
        self.id = id
        self.name = name
        self.comment = comment
        self.isEditable = isEditable
        self.revision = revision
        self.items = items
    }
}

/// A playlist here that belongs to a server.
public struct LinkedPlaylist: Sendable, Equatable, Identifiable {
    /// The playlist's ID in the library.
    public var id: String
    /// `nil` until the server has it.
    public var remoteID: String?
    public var isEditable: Bool
    public var name: String
    public var comment: String
    public var hasNewName: Bool
    public var revision: String?
    /// Counts edits of its songs the server does not have; 0: none.
    public var edits: Int
    /// The songs it holds here.
    public var items: [String]
    /// The songs both sides last agreed on, as far as they were shown here.
    var agreed: [String]

    /// What the server should hold, given what it holds now.
    public func merged(with remote: [String]) -> [String] { PlaylistMerge.merge(agreed: agreed, here: items, there: remote) }
}

/// Where a playlist is kept other than in the library.
public struct PlaylistServer: Sendable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var isEditable: Bool

    public init(id: String, name: String, isEditable: Bool) {
        self.id = id
        self.name = name
        self.isEditable = isEditable
    }
}

enum PlaylistMerge {
    /// Songs added or removed on either side since both agreed are added or
    /// removed; the order is the one here. Songs may repeat.
    static func merge(agreed: [String], here: [String], there: [String]) -> [String] {
        guard here != agreed else { return there }
        guard there != agreed else { return here }
        func counts(_ items: [String]) -> [String: Int] { items.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
        var gone = counts(agreed)
        for item in there { gone[item, default: 0] -= 1 }
        // Joined here as well: once is enough.
        var alsoHere = counts(here)
        for item in agreed { alsoHere[item, default: 0] -= 1 }

        var result: [(item: String, isMatched: Bool)] = []
        for item in here.reversed() {
            if let left = gone[item], left > 0 { gone[item] = left - 1 } else { result.append((item, false)) }
        }
        result.reverse()
        var known = counts(agreed), place = 0
        for item in there {
            if known[item, default: 0] > 0 {
                known[item]! -= 1
            } else if alsoHere[item, default: 0] > 0 {
                alsoHere[item]! -= 1
            } else {
                result.insert((item, true), at: place)
                place += 1
                continue
            }
            // What the server added goes after the song it follows there.
            if let index = result.firstIndex(where: { !$0.isMatched && $0.item == item }) {
                result[index].isMatched = true
                place = index + 1
            }
        }
        return result.map(\.item)
    }
}

extension LibraryStore {
    /// Whether this server has yet to hear of something that changed here.
    public func hasServerChanges(_ server: String) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM server_play WHERE server_id = ?1)
                    OR EXISTS (SELECT 1 FROM server_like WHERE server_id = ?1 AND wanted IS NOT NULL)
                    OR EXISTS (SELECT 1 FROM server_deleted_playlist WHERE server_id = ?1)
                    OR EXISTS (SELECT 1 FROM server_playlist sp JOIN playlist p ON p.id = sp.playlist_id WHERE sp.server_id = ?1 AND sp.is_editable
                                 AND (sp.edits > 0 OR sp.remote_playlist_id IS NULL OR \(Self.isRenamed)))
                """, arguments: [server]) ?? false
        }
    }

    // MARK: Plays

    /// A song counts as heard after half of it or four minutes, as on the
    /// services servers pass plays on to.
    static func isHeard(_ event: PlaybackEventInput) -> Bool {
        guard event.outcome != PlaybackEventInput.tooShort else { return false }
        guard let length = event.durationMs, length > 0 else { return event.outcome == "completed" }
        return (event.playedMs ?? 0) >= min(length / 2, 240_000)
    }

    /// Every server that has the song hears of the play, once.
    func queuePlay(_ db: Database, track: String, at time: Int64) throws {
        var told: Set<String> = []
        for item in try Self.serverItems(db, of: track) where told.insert(item.serverID).inserted {
            try db.execute(sql: "INSERT INTO server_play (server_id, remote_item_id, played_at, was_sent) VALUES (?, ?, ?, 0)",
                           arguments: [item.serverID, item.itemID, time])
        }
    }

    public func pendingPlays(_ server: String, limit: Int = 200) throws -> [PendingPlay] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM server_play WHERE server_id = ? ORDER BY played_at, id LIMIT ?", arguments: [server, limit]).map {
                PendingPlay(id: $0["id"], itemID: $0["remote_item_id"], playedAt: $0["played_at"], wasSent: $0["was_sent"])
            }
        }
    }

    /// Noted before it is sent: should the answer get lost, the play is not
    /// simply sent again.
    public func markPlaySent(_ id: Int64, _ sent: Bool) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "UPDATE server_play SET was_sent = ? WHERE id = ?", arguments: [sent, id])
            context.keepsRecords = true
        }
    }

    public func removePendingPlay(_ id: Int64) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "DELETE FROM server_play WHERE id = ?", arguments: [id])
            context.keepsRecords = true
        }
    }

    // MARK: Likes

    /// The songs of one recording share one like. Servers hear of it where
    /// theirs is another. `time`: when the user decided, if not just now.
    func putLike(_ db: Database, _ track: String, _ state: LikeState, at time: Int64? = nil, context: inout CommandContext) throws {
        let songs = try [track] + (Self.otherVersions(db, of: [track])[track] ?? [])
        let list = EffectiveMetadata.jsonArray(songs)
        for id in try String.fetchAll(db, sql: """
            INSERT INTO track_stats (track_id, like_state, like_changed_at) SELECT value, ?1, ?3 FROM json_each(?2) WHERE true
            ON CONFLICT (track_id) DO UPDATE SET like_state = excluded.like_state, like_changed_at = excluded.like_changed_at
              WHERE like_state != excluded.like_state RETURNING track_id
            """, arguments: [state.rawValue, list, time ?? context.now]) { context.batch.stats.insert(id) }
        try db.execute(sql: """
            INSERT INTO server_like (server_id, remote_item_id, wanted)
            SELECT ml.server_id, ml.remote_item_id, ?1 FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
            WHERE t.id IN (SELECT value FROM json_each(?2)) AND ml.kind = 'remote'
              AND (?1 OR EXISTS (SELECT 1 FROM server_like sl WHERE sl.server_id = ml.server_id AND sl.remote_item_id = ml.remote_item_id))
            ON CONFLICT (server_id, remote_item_id) DO UPDATE SET wanted = CASE WHEN liked IS excluded.wanted THEN NULL ELSE excluded.wanted END
            """, arguments: [state == .liked, list])
    }

    public func pendingLikes(_ server: String) throws -> [PendingLike] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT remote_item_id, wanted FROM server_like WHERE server_id = ? AND wanted IS NOT NULL ORDER BY remote_item_id",
                             arguments: [server]).map { PendingLike(itemID: $0["remote_item_id"], liked: $0["wanted"]) }
        }
    }

    /// The server has it. `isKnown: false`: it no longer has the song.
    public func likeSent(_ like: PendingLike, server: String, isKnown: Bool = true) async throws {
        _ = try await perform { db, context in
            if isKnown {
                // Changed again in the meantime, it waits for the next time.
                try db.execute(sql: """
                    UPDATE server_like SET liked = ?1, wanted = CASE WHEN wanted IS ?1 THEN NULL ELSE wanted END WHERE server_id = ?2 AND remote_item_id = ?3
                    """, arguments: [like.liked, server, like.itemID])
            } else {
                try db.execute(sql: "DELETE FROM server_like WHERE server_id = ? AND remote_item_id = ?", arguments: [server, like.itemID])
            }
            context.keepsRecords = true
        }
    }

    /// Takes over what changed on the server; what the user changed here and
    /// the server has not heard of stays. A like is only taken away when
    /// `listIsFresh`: a song that left the server is not one the user stopped
    /// liking. `times`: when they were liked, where the server says so.
    /// Returns whether such a like was met without it.
    public func putServerLikes(_ liked: Set<String>, at times: [String: Int64] = [:], server: String, listIsFresh: Bool) async throws -> Bool {
        let needsList = Mutex(false)
        _ = try await perform { db, context in
            context.keepsRecords = true
            // Set at once for all: the likes of a recording are passed on to
            // its other songs, which must not take the old state for news.
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.id, ml.remote_item_id AS item, sl.liked, sl.wanted, coalesce(s.like_state, 'none') AS state
                FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                LEFT JOIN server_like sl ON sl.server_id = ml.server_id AND sl.remote_item_id = ml.remote_item_id
                LEFT JOIN track_stats s ON s.track_id = t.id
                WHERE ml.server_id = ? AND ml.availability = 'available'
                """, arguments: [server])
            var news: [(track: String, state: LikeState, time: Int64?)] = []
            for row in rows {
                let item: String = row["item"], isLiked = liked.contains(item), state = LikeState(rawValue: row["state"]) ?? .none
                let before: Bool? = row["liked"]
                var wanted: Bool? = row["wanted"]
                if wanted == nil {
                    switch (before, isLiked) {
                    case (nil, false):
                        // Liked before the two ever met.
                        guard state == .liked else { continue }
                        wanted = true
                    case (true, false):
                        guard listIsFresh else {
                            needsList.withLock { $0 = true }
                            continue
                        }
                        if state == .liked { news.append((row["id"], .none, nil)) }
                    case (nil, true), (false, true):
                        // The user's dislike is kept here.
                        if state == .none { news.append((row["id"], .liked, times[item])) }
                    default: continue
                    }
                }
                if wanted == isLiked { wanted = nil }
                try db.execute(sql: "INSERT OR REPLACE INTO server_like (server_id, remote_item_id, liked, wanted) VALUES (?, ?, ?, ?)",
                               arguments: [server, item, isLiked, wanted])
            }
            // A like among several songs of one recording wins.
            for change in news.sorted(by: { $0.state == .none && $1.state == .liked }) {
                try self.putLike(db, change.track, change.state, at: change.time, context: &context)
            }
        }
        return needsList.withLock { $0 }
    }

    // MARK: Playlists

    static let isRenamed = "(p.name != sp.name OR coalesce(p.description, '') != sp.comment)"

    /// Where the server has these songs, themselves or another of the same recording.
    static func items(_ db: Database, of tracks: [String], server: String) throws -> [String: String] {
        let others = try otherVersions(db, of: Set(tracks))
        let all = Array(Set(tracks).union(others.values.joined()))
        let own = try Row.fetchAll(db, sql: """
            SELECT t.id, ml.remote_item_id FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
            WHERE ml.server_id = ? AND t.id IN (SELECT value FROM json_each(?))
            """, arguments: [server, EffectiveMetadata.jsonArray(all)]).reduce(into: [String: String]()) { $0[$1["id"]] = $1["remote_item_id"] }
        return Set(tracks).reduce(into: [:]) { result, track in
            result[track] = own[track] ?? others[track]?.lazy.compactMap { own[$0] }.first
        }
    }

    static func server(ofPlaylist id: String, _ db: Database) throws -> (id: String, isEditable: Bool)? {
        try Row.fetchOne(db, sql: "SELECT server_id, is_editable FROM server_playlist WHERE playlist_id = ?", arguments: [id])
            .map { ($0["server_id"], $0["is_editable"]) }
    }

    /// Only for what the user asks for by hand.
    static func requireEditable(_ db: Database, playlist id: String) throws {
        if try server(ofPlaylist: id, db)?.isEditable == false { throw CommandError.invalid("the server does not let \(id) be changed") }
    }

    /// The user changed which songs a playlist holds, or their order.
    func playlistEdited(_ db: Database, _ id: String) throws {
        try db.execute(sql: "UPDATE server_playlist SET edits = edits + 1 WHERE playlist_id = ?", arguments: [id])
    }

    public func linkedPlaylists(_ server: String) throws -> [LinkedPlaylist] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT sp.*, p.name AS now, coalesce(p.description, '') AS about, \(Self.isRenamed) AS renamed
                FROM server_playlist sp JOIN playlist p ON p.id = sp.playlist_id WHERE sp.server_id = ? ORDER BY p.created_at, p.id
                """, arguments: [server]).map { row in
                    let id: String = row["playlist_id"]
                    let tracks = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
                    let items = try Self.items(db, of: tracks, server: server)
                    // A song that left the library was not taken out of the playlist.
                    let known = try Self.known(db, Self.list(row["shown"]), server: server)
                    return LinkedPlaylist(id: id, remoteID: row["remote_playlist_id"], isEditable: row["is_editable"], name: row["now"], comment: row["about"],
                                          hasNewName: row["renamed"], revision: row["revision"], edits: row["edits"],
                                          items: tracks.compactMap { items[$0] }, agreed: known)
                }
        }
    }

    private static func known(_ db: Database, _ items: [String], server: String) throws -> [String] {
        let known = try tracks(db, of: items, server: server)
        return items.filter { known[$0] != nil }
    }

    private static func tracks(_ db: Database, of items: [String], server: String) throws -> [String: String] {
        try Row.fetchAll(db, sql: """
            SELECT ml.remote_item_id, t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
            WHERE ml.server_id = ? AND ml.remote_item_id IN (SELECT value FROM json_each(?))
            """, arguments: [server, EffectiveMetadata.jsonArray(items)]).reduce(into: [:]) { $0[$1["remote_item_id"]] = $1["id"] }
    }

    private static func list(_ json: String) -> [String] { (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [] }

    /// Playlists the user deleted here and the server still has.
    public func deletedServerPlaylists(_ server: String) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT remote_playlist_id FROM server_deleted_playlist WHERE server_id = ?", arguments: [server])
        }
    }

    public func serverPlaylistDeleted(_ remoteID: String, server: String) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "DELETE FROM server_deleted_playlist WHERE server_id = ? AND remote_playlist_id = ?", arguments: [server, remoteID])
            context.keepsRecords = true
        }
    }

    /// Takes a playlist over as the server has it. A name or songs changed
    /// here in the meantime stay and are sent later.
    @discardableResult
    public func putServerPlaylist(_ list: ServerPlaylist, server: String) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            context.keepsRecords = true
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM server_deleted_playlist WHERE server_id = ? AND remote_playlist_id = ?)",
                                    arguments: [server, list.id]) == false else { return }
            let link = try Row.fetchOne(db, sql: """
                SELECT sp.*, \(Self.isRenamed) AS renamed FROM server_playlist sp JOIN playlist p ON p.id = sp.playlist_id
                WHERE sp.server_id = ? AND sp.remote_playlist_id = ?
                """, arguments: [server, list.id])
            let id: String = link?["playlist_id"] ?? UUID().uuidString
            if link == nil {
                try db.execute(sql: "INSERT INTO playlist (id, name, description, artwork_mode, updated_seq, created_at, updated_at) VALUES (?1, ?2, ?3, 'none', ?4, ?5, ?5)",
                               arguments: [id, list.name, list.comment.isEmpty ? nil : list.comment, context.seq, context.now])
                try db.execute(sql: """
                    INSERT INTO server_playlist (playlist_id, server_id, remote_playlist_id, is_editable, name, comment) VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [id, server, list.id, list.isEditable, list.name, list.comment])
                // Shown in the server's order until the user picks another.
                try self.putSortChoice(db, .playlist(id), sortKey: Self.customKey, ascending: true, context: &context)
                context.batch.playlists.insert(id)
            } else if !list.isEditable || link?["renamed"] == false {
                try db.execute(sql: """
                    UPDATE playlist SET name = ?1, description = ?2, updated_seq = ?3, updated_at = ?5 WHERE id = ?4 AND (name != ?1 OR coalesce(description, '') != coalesce(?2, ''))
                    """, arguments: [list.name, list.comment.isEmpty ? nil : list.comment, context.seq, id, context.now])
                if db.changesCount > 0 { context.batch.playlists.insert(id) }
            }
            if let was: Bool = link?["is_editable"], was != list.isEditable { context.batch.playlists.insert(id) }
            try db.execute(sql: """
                UPDATE server_playlist SET is_editable = ?1, name = ?2, comment = ?3, edits = CASE WHEN ?1 THEN edits ELSE 0 END WHERE playlist_id = ?4
                """, arguments: [list.isEditable, list.name, list.comment, id])
            guard try Int.fetchOne(db, sql: "SELECT edits FROM server_playlist WHERE playlist_id = ?", arguments: [id]) == 0 else { return }
            if let items = list.items {
                try db.execute(sql: "UPDATE server_playlist SET items = ?, revision = ? WHERE playlist_id = ?",
                               arguments: [EffectiveMetadata.jsonArray(items), list.revision, id])
            }
            try self.showServerItems(db, playlist: id, server: server, context: &context)
        }
    }

    /// The server now has this playlist under `remoteID`.
    public func serverPlaylistCreated(_ id: String, remoteID: String, name: String, comment: String) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "UPDATE server_playlist SET remote_playlist_id = ?, name = ?, comment = ? WHERE playlist_id = ?",
                           arguments: [remoteID, name, comment, id])
            if db.changesCount == 0 {
                // Deleted here while it was on its way.
                throw CommandError.notFound(id)
            }
            context.keepsRecords = true
        }
    }

    public func serverPlaylistRenamed(_ id: String, name: String, comment: String) async throws {
        _ = try await perform { db, context in
            try db.execute(sql: "UPDATE server_playlist SET name = ?, comment = ? WHERE playlist_id = ?", arguments: [name, comment, id])
            context.keepsRecords = true
        }
    }

    /// The server holds `items` now, after `sent` was brought together with
    /// what it held.
    public func serverPlaylistSent(_ sent: LinkedPlaylist, items: [String], server: String) async throws {
        _ = try await perform { db, context in
            context.keepsRecords = true
            // Both agree on what was here and arrived there; what else the
            // server has is news to a list edited again in the meantime.
            var left = sent.items.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            let agreed = items.filter { item in
                guard let count = left[item], count > 0 else { return false }
                left[item] = count - 1
                return true
            }
            try db.execute(sql: """
                UPDATE server_playlist SET items = ?1, shown = ?2, revision = NULL, edits = CASE WHEN edits = ?3 THEN 0 ELSE edits END WHERE playlist_id = ?4
                """, arguments: [EffectiveMetadata.jsonArray(items), EffectiveMetadata.jsonArray(agreed), sent.edits, sent.id])
            guard try Int.fetchOne(db, sql: "SELECT edits FROM server_playlist WHERE playlist_id = ?", arguments: [sent.id]) == 0 else { return }
            try self.showServerItems(db, playlist: sent.id, server: server, context: &context)
        }
    }

    /// Playlists the server no longer has go here too. One with changes the
    /// server never got stays, as a playlist of the library's own.
    public func finishServerPlaylists(_ server: String, listed: Set<String>) async throws {
        _ = try await perform { db, context in
            for row in try Row.fetchAll(db, sql: """
                SELECT sp.playlist_id, sp.remote_playlist_id, sp.edits > 0 OR \(Self.isRenamed) AS changed
                FROM server_playlist sp JOIN playlist p ON p.id = sp.playlist_id WHERE sp.server_id = ? AND sp.remote_playlist_id IS NOT NULL
                """, arguments: [server]) where !listed.contains(row["remote_playlist_id"]) {
                let id: String = row["playlist_id"]
                if row["changed"] {
                    try db.execute(sql: "DELETE FROM server_playlist WHERE playlist_id = ?", arguments: [id])
                    context.batch.playlists.insert(id)
                } else {
                    try self.deletePlaylist(db, id, context: &context)
                }
            }
        }
    }

    /// Makes the entries follow the server's list. Songs the library does not
    /// have are left out, and stay on the server. Entries that stay keep when
    /// they were added.
    private func showServerItems(_ db: Database, playlist id: String, server: String, context: inout CommandContext) throws {
        let row = try Row.fetchOne(db, sql: "SELECT items, shown FROM server_playlist WHERE playlist_id = ?", arguments: [id])
        let items = Self.list(row?["items"] ?? "[]"), tracks = try Self.tracks(db, of: items, server: server)
        let shown = items.filter { tracks[$0] != nil }
        let json = EffectiveMetadata.jsonArray(shown)
        if json != row?["shown"] { try db.execute(sql: "UPDATE server_playlist SET shown = ? WHERE playlist_id = ?", arguments: [json, id]) }

        let entries = try Row.fetchAll(db, sql: "SELECT id, track_id, position FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
        let held = try Self.items(db, of: entries.map { $0["track_id"] }, server: server)
        guard entries.map({ held[$0["track_id"]] }) != shown.map(Optional.some) else { return }
        var free: [String: [Row]] = [:]
        for entry in entries.reversed() { if let item = held[entry["track_id"]] { free[item, default: []].append(entry) } }
        var kept: [(entry: Int64, position: Int)] = [], new: [(track: String, position: Int)] = []
        for (position, item) in shown.enumerated() {
            if let entry = free[item]?.popLast() { kept.append((entry["id"], position)) } else if let track = tracks[item] { new.append((track, position)) }
        }
        let staying = Set(kept.map(\.entry))
        for entry in entries where !staying.contains(entry["id"]) {
            try db.execute(sql: "DELETE FROM playlist_entry WHERE id = ?", arguments: [entry["id"] as Int64])
        }
        for item in kept { try db.execute(sql: "UPDATE playlist_entry SET position = ?1 WHERE id = ?2 AND position != ?1", arguments: [item.position, item.entry]) }
        for item in new {
            try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES (?, ?, ?, ?, 1)",
                           arguments: [id, item.track, item.position, context.now])
        }
        context.batch.playlistEntries.insert(id)
    }
}
