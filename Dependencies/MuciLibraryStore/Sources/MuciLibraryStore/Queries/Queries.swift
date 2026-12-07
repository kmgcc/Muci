import Foundation
import GRDB

/// Query layer of design §8.1. Every result carries the `change_seq` read in
/// the same read transaction (§8.2 rule 1).
public struct Snapshot<Value: Sendable>: Sendable {
    public let value: Value
    public let seq: Int64
}

public enum TrackScope: Sendable, Hashable {
    case all
    case album(String)
    case artist(String)
    case playlist(String)
    /// Tracks directly or indirectly under `prefix` ("" = the source root).
    case folder(source: String, prefix: String)
}

/// v1 `TrackSortKey` (custom = playlist / album order).
public enum TrackSort: String, Sendable, CaseIterable {
    case importedAt, addedAt, title, artist, duration, playCount, preference, custom
}

public struct TrackRow: Sendable, Equatable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var durationMs: Int64
    public var available: Bool
    public var hasArtwork: Bool
    public var hasLyrics: Bool
    public var hasMotion: Bool
    public var playCount: Int
    public var likeState: String
    public var artworkHash: String?
}

public struct AlbumRow: Sendable {
    public var id: String
    public var title: String
    public var artistCanonical: String
    public var trackCount: Int
    public var durationMs: Int64
    public var artworkHash: String?
}

public struct ArtistRow: Sendable {
    public var id: String
    public var name: String
    public var trackCount: Int
    public var albumCount: Int
}

public struct PlaylistRow: Sendable {
    public var id: String
    public var name: String
    public var trackCount: Int
    public var durationMs: Int64
}

public enum HomeSection: String, Sendable, CaseIterable {
    case recentlyAdded, recentlyPlayed, mostPlayed, recommended
}

public struct StatsSummary: Sendable {
    public var tracks: Int
    public var durationMs: Int64
    public var plays: Int
    public var playedMs: Int64
    public var topArtists: [(id: String, name: String, plays: Int)]
    public var playsPerDay: [(day: Int64, plays: Int)]
}

public struct FolderListing: Sendable {
    public var folders: [String]
    public var trackIDs: [String]
}

public struct TrackDetail: Sendable {
    public var row: TrackRow
    /// field → (value, origin) of the effective value (§5.1 order).
    public var effective: [String: String]
    public var locations: [String]
    public var resourceRoles: [String]
}

extension LibraryStore {
    /// Reads `change_seq` and runs `body` in one read transaction.
    package func snapshot<Value: Sendable>(_ body: @Sendable (Database) throws -> Value) throws -> Snapshot<Value> {
        try pool.read { db in
            let seq = try Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0
            return Snapshot(value: try body(db), seq: seq)
        }
    }

    // MARK: ID lists (E, F/G, I, J)

    package static func trackIDsSQL(scope: TrackScope, sort: TrackSort, ascending: Bool, playableOnly: Bool) -> (String, StatementArguments) {
        var joins = ""
        var conditions: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        switch scope {
        case .all:
            break
        case .album(let id):
            conditions.append("t.album_id = ?"); arguments.append(id)
        case .artist(let id):
            conditions.append("t.id IN (SELECT track_id FROM track_artist WHERE artist_id = ?)"); arguments.append(id)
        case .playlist(let id):
            joins += " JOIN playlist_entry pe ON pe.track_id = t.id AND pe.playlist_id = ?"; arguments.append(id)
        case .folder(let source, let prefix):
            // Range over (source_id, relative_path): "a/b/" ≤ path < "a/b0".
            joins += " JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1"
            conditions.append("ml.source_id = ?"); arguments.append(source)
            if !prefix.isEmpty {
                conditions.append("ml.relative_path >= ? AND ml.relative_path < ?")
                arguments.append(prefix + "/"); arguments.append(prefix + "0")
            }
        }
        if playableOnly { conditions.append("t.availability = 'available'") }
        let direction = ascending ? "ASC" : "DESC"
        let order: String
        switch sort {
        case .title: order = "t.title_sort \(direction), t.id"
        case .artist: order = "t.artist_sort \(direction), t.title_sort, t.id"
        case .addedAt: order = "t.added_at \(direction), t.title_sort, t.id"
        case .importedAt: order = "coalesce(t.imported_at, t.added_at) \(direction), t.title_sort, t.id"
        case .duration: order = "t.duration_ms \(direction), t.title_sort, t.id"
        case .playCount:
            joins += " LEFT JOIN track_stats s ON s.track_id = t.id"
            order = "coalesce(s.play_count, 0) \(direction), t.title_sort, t.id"
        case .preference:
            if !joins.contains("track_stats") { joins += " LEFT JOIN track_stats s ON s.track_id = t.id" }
            order = "coalesce(s.preference_score, 0) \(direction), t.title_sort, t.id"
        case .custom:
            if case .playlist = scope { order = "pe.position" } else { order = "t.added_at, t.id" }
        }
        let filter = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return ("SELECT t.id FROM track t\(joins)\(filter) ORDER BY \(order)", StatementArguments(arguments))
    }

    public func trackIDs(scope: TrackScope, sort: TrackSort, ascending: Bool = true, playableOnly: Bool = false) throws -> Snapshot<[String]> {
        let (sql, arguments) = Self.trackIDsSQL(scope: scope, sort: sort, ascending: ascending, playableOnly: playableOnly)
        return try snapshot { db in try String.fetchAll(db, sql: sql, arguments: arguments) }
    }

    // MARK: Rows (B) — fetched per visible window

    public func trackRows(_ ids: [String]) throws -> [TrackRow] {
        guard !ids.isEmpty else { return [] }
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.artist_display, t.album_title, t.duration_ms, t.availability, t.has_artwork, t.has_lyrics,
                       t.has_motion OR EXISTS (SELECT 1 FROM motion_link WHERE owner_type = 'album' AND owner_id = t.album_id AND motion_hash IS NOT NULL) AS has_motion,
                       coalesce(s.play_count, 0) AS play_count, coalesce(s.like_state, 'none') AS like_state, rl.resource_hash
                FROM track t
                LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [json])
        }
        var byID: [String: TrackRow] = [:]
        for row in rows {
            let id: String = row["id"]
            byID[id] = TrackRow(id: id, title: row["title"], artist: row["artist_display"], album: row["album_title"],
                                durationMs: row["duration_ms"], available: (row["availability"] as String) == "available",
                                hasArtwork: row["has_artwork"], hasLyrics: row["has_lyrics"], hasMotion: row["has_motion"],
                                playCount: row["play_count"], likeState: row["like_state"], artworkHash: row["resource_hash"])
        }
        return ids.compactMap { byID[$0] }
    }

    // MARK: Counts (D)

    public func counts(scope: TrackScope) throws -> Snapshot<(count: Int, durationMs: Int64)> {
        let (sql, arguments) = Self.trackIDsSQL(scope: scope, sort: .custom, ascending: true, playableOnly: false)
        let inner = sql.replacingOccurrences(of: "SELECT t.id FROM", with: "SELECT t.duration_ms FROM")
            .components(separatedBy: " ORDER BY ").first!
        return try snapshot { db in
            let row = try Row.fetchOne(db, sql: "SELECT count(*) AS n, coalesce(sum(duration_ms), 0) AS d FROM (\(inner))", arguments: arguments)!
            return (row["n"], row["d"])
        }
    }

    // MARK: Grids and lists (F, G)

    public func albumGrid(byArtist: Bool = false) throws -> Snapshot<[AlbumRow]> {
        try snapshot { db in
            try Row.fetchAll(db, sql: """
                SELECT a.id, a.display_title, a.primary_artist_canonical_name, count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS d,
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS art
                FROM album a JOIN track t ON t.album_id = a.id
                GROUP BY a.id
                ORDER BY \(byArtist ? "a.artist_sort, a.title_sort, a.id" : "a.title_sort, a.id")
                """).map {
                AlbumRow(id: $0["id"], title: $0["display_title"], artistCanonical: $0["primary_artist_canonical_name"],
                         trackCount: $0["n"], durationMs: $0["d"], artworkHash: $0["art"])
            }
        }
    }

    public func artistList() throws -> Snapshot<[ArtistRow]> {
        try snapshot { db in
            try Row.fetchAll(db, sql: """
                SELECT ar.id, ar.display_name, count(DISTINCT ta.track_id) AS n, count(DISTINCT t.album_id) AS albums
                FROM artist ar JOIN track_artist ta ON ta.artist_id = ar.id JOIN track t ON t.id = ta.track_id
                GROUP BY ar.id
                ORDER BY ar.sort_name, ar.id
                """).map { ArtistRow(id: $0["id"], name: $0["display_name"], trackCount: $0["n"], albumCount: $0["albums"]) }
        }
    }

    public func playlists() throws -> Snapshot<[PlaylistRow]> {
        try snapshot { db in
            try Row.fetchAll(db, sql: """
                SELECT p.id, p.name, count(pe.track_id) AS n, coalesce(sum(t.duration_ms), 0) AS d
                FROM playlist p LEFT JOIN playlist_entry pe ON pe.playlist_id = p.id LEFT JOIN track t ON t.id = pe.track_id
                GROUP BY p.id
                """).map { PlaylistRow(id: $0["id"], name: $0["name"], trackCount: $0["n"], durationMs: $0["d"]) }
                // Few rows: sorted in Swift with v1's comparison.
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    // MARK: Home (H) and statistics

    public func homeSection(_ section: HomeSection, limit: Int = 30) throws -> Snapshot<[String]> {
        let sql: String
        switch section {
        case .recentlyAdded: sql = "SELECT id FROM track ORDER BY added_at DESC LIMIT ?"
        case .recentlyPlayed: sql = "SELECT track_id FROM track_stats WHERE last_played_at IS NOT NULL ORDER BY last_played_at DESC LIMIT ?"
        case .mostPlayed: sql = "SELECT track_id FROM track_stats WHERE play_count > 0 ORDER BY play_count DESC, track_id LIMIT ?"
        case .recommended: sql = "SELECT track_id FROM track_stats WHERE preference_score IS NOT NULL ORDER BY preference_score DESC LIMIT ?"
        }
        return try snapshot { db in try String.fetchAll(db, sql: sql, arguments: [limit]) }
    }

    public func statsSummary(days: Int = 30, now: Date = Date()) throws -> Snapshot<StatsSummary> {
        let since = Int64((now.timeIntervalSince1970 - Double(days) * 86_400) * 1000)
        return try snapshot { db in
            let totals = try Row.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM track) AS n, (SELECT coalesce(sum(duration_ms), 0) FROM track) AS d,
                       coalesce(sum(play_count), 0) AS plays, coalesce(sum(total_played_ms), 0) AS played FROM track_stats
                """)!
            let top = try Row.fetchAll(db, sql: """
                SELECT ar.id, ar.display_name, sum(s.play_count) AS plays
                FROM track_stats s JOIN track_artist ta ON ta.track_id = s.track_id AND ta.role = 'primary' AND ta.position = 0
                JOIN artist ar ON ar.id = ta.artist_id
                WHERE s.play_count > 0 GROUP BY ar.id ORDER BY plays DESC LIMIT 10
                """).map { (id: $0["id"] as String, name: $0["display_name"] as String, plays: $0["plays"] as Int) }
            let perDay = try Row.fetchAll(db, sql: """
                SELECT played_at / 86400000 AS day, count(*) AS n FROM playback_event WHERE played_at >= ? GROUP BY day ORDER BY day
                """, arguments: [since]).map { (day: $0["day"] as Int64, plays: $0["n"] as Int) }
            return StatsSummary(tracks: totals["n"], durationMs: totals["d"], plays: totals["plays"], playedMs: totals["played"],
                                topArtists: top, playsPerDay: perDay)
        }
    }

    // MARK: Folders (J)

    /// Skip scan over the (source_id, relative_path) index: one seek per
    /// child folder or direct file, so the cost follows the folder's own
    /// size, not the source's.
    public func folderChildren(source: String, prefix: String) throws -> Snapshot<FolderListing> {
        let start = prefix.isEmpty ? "" : prefix + "/"
        let end = prefix.isEmpty ? nil : prefix + "0"
        return try snapshot { db in
            let seek = try db.cachedStatement(sql: """
                SELECT relative_path, media_asset_id FROM media_location
                WHERE source_id = ? AND relative_path >= ? AND (? IS NULL OR relative_path < ?) AND is_primary = 1
                ORDER BY relative_path LIMIT 1
                """)
            var folders: [String] = []
            var assets: [String] = []
            var cursor = start
            while let row = try Row.fetchOne(seek, arguments: [source, cursor, end, end]) {
                let path: String = row["relative_path"]
                let rest = path.dropFirst(start.count)
                if let slash = rest.firstIndex(of: "/") {
                    let name = String(rest[..<slash])
                    folders.append(name)
                    cursor = start + name + "0" // past every path under "name/"
                } else {
                    assets.append(row["media_asset_id"])
                    cursor = path + "\u{0}"
                }
            }
            let tracks = assets.isEmpty ? [] : try String.fetchAll(db, sql: """
                SELECT t.id FROM track t WHERE t.media_asset_id IN (SELECT value FROM json_each(?)) ORDER BY t.title_sort, t.id
                """, arguments: [String(decoding: try JSONEncoder().encode(assets), as: UTF8.self)])
            return FolderListing(folders: folders, trackIDs: tracks)
        }
    }

    // MARK: Single track (A)

    public func track(_ id: String) throws -> TrackDetail? {
        guard let row = try trackRows([id]).first else { return nil }
        return try pool.read { db in
            var effective: [String: (rank: Int, value: String)] = [:]
            for value in try Row.fetchAll(db, sql: """
                SELECT field, value, origin, selected_by FROM metadata_value WHERE entity_type = 'track' AND entity_id = ?
                """, arguments: [id]) {
                let rank = (value["selected_by"] as String) == "user" ? 0
                    : ["legacy": 1, "embedded": 2, "network": 3, "inferred": 4][value["origin"] as String] ?? 9
                let field: String = value["field"]
                if effective[field].map({ rank < $0.rank }) ?? true {
                    effective[field] = (rank, "\((value["value"] as DatabaseValue).description) [\(value["origin"] as String)]")
                }
            }
            let locations = try String.fetchAll(db, sql: """
                SELECT coalesce(last_known_path, relative_path, '') FROM media_location
                WHERE media_asset_id = (SELECT media_asset_id FROM track WHERE id = ?) ORDER BY is_primary DESC
                """, arguments: [id])
            let roles = try String.fetchAll(db, sql: "SELECT role FROM resource_link WHERE owner_type = 'track' AND owner_id = ?", arguments: [id])
            return TrackDetail(row: row, effective: effective.mapValues(\.value), locations: locations, resourceRoles: roles)
        }
    }
}
