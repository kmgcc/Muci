import Foundation
import GRDB

// Collection lists (design §8.1 F, G): albums, artists and playlists in the
// order v1 shows them on the All pages and in the sidebar.

/// v1 `AlbumSortKey`.
public enum AlbumSort: String, Sendable, CaseIterable {
    case title, artist, trackCount, playCountTotal, preferenceTotal, totalDuration, updatedAt, custom
}

/// v1 `ArtistSortKey`.
public enum ArtistSort: String, Sendable, CaseIterable {
    case name, trackCount, albumCount, playCountTotal, preferenceTotal, totalDuration, updatedAt, custom
}

/// v1 `PlaylistSortKey`.
public enum PlaylistSort: String, Sendable, CaseIterable {
    case name, createdAt, trackCount, playCountTotal, preferenceTotal, totalDuration, custom
}

extension AlbumSort {
    /// v1 `LibraryViewModel.init` when nothing is saved.
    public static let defaultOrder = CollectionOrder<AlbumSort>(sort: .updatedAt, ascending: false)
}

extension ArtistSort {
    public static let defaultOrder = CollectionOrder<ArtistSort>(sort: .updatedAt, ascending: false)
}

extension PlaylistSort {
    public static let defaultOrder = CollectionOrder<PlaylistSort>(sort: .name, ascending: false)
}

extension OrderScope {
    /// Top-level lists, as v1 `ordering.json` names them.
    public static let allSongs = OrderScope(type: "allSongs")
    public static let allAlbums = OrderScope(type: "allAlbums")
    public static let allArtists = OrderScope(type: "allArtists")
    public static let allPlaylists = OrderScope(type: "allPlaylists")
}

/// A total over a collection's tracks (v1 `LibraryAggregateStats.Metric`):
/// a collection with data ranks above one without, then by value.
public struct AggregateMetric: Sendable, Equatable, Comparable {
    public var value: Double
    public var hasData: Bool

    public init(value: Double = 0, hasData: Bool = false) {
        self.value = value
        self.hasData = hasData
    }

    public static func < (a: AggregateMetric, b: AggregateMetric) -> Bool {
        a.hasData != b.hasData ? !a.hasData : a.value < b.value
    }
}

public struct AlbumRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// The album's artist as v1 shows it (the runtime group's name).
    public var artist: String
    public var artistCanonical: String
    public var trackCount: Int
    public var durationMs: Int64
    /// The album's own artwork; without a link, the first track's that has one.
    public var artworkHash: String?
    public var updatedAt: Int64?
    public var plays: AggregateMetric
    public var preference: AggregateMetric
}

public struct ArtistRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var trackCount: Int
    public var albumCount: Int
    public var durationMs: Int64
    public var artworkHash: String?
    public var updatedAt: Int64?
    public var plays: AggregateMetric
    public var preference: AggregateMetric
}

public struct PlaylistRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var trackCount: Int
    public var durationMs: Int64
    public var createdAt: Int64?
    /// The artwork the playlist's mode shows, falling back to the other one (v1).
    public var artworkHash: String?
    public var plays: AggregateMetric
    public var preference: AggregateMetric
}

/// Sort inputs shared by the three lists.
private struct Ranked<Row> {
    var row: Row
    var id: String
    var nameKey: Data
    var customPosition: Int?
}

extension LibraryStore {
    public func albums(sortedBy sort: AlbumSort, ascending: Bool) throws -> Snapshot<[AlbumRow]> {
        try snapshot { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT a.id, a.display_title, a.artist_display, a.primary_artist_canonical_name, a.title_sort, a.artist_sort,
                       coalesce(a.updated_at, a.created_at) AS updated, \(Self.aggregateColumns),
                       EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS linked,
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS art,
                       cp.position
                FROM album a JOIN track t ON t.album_id = a.id LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allAlbums' AND cp.scope_id = '' AND cp.item_id = a.id
                GROUP BY a.id
                """)
            let fallback = try Self.trackArtwork(db, albumIDs: rows.filter { !($0["linked"] as Bool) }.map { $0["id"] })
            let ranked = rows.map { row -> Ranked<(AlbumRow, artistKey: Data)> in
                let id: String = row["id"]
                let album = AlbumRow(id: id, title: row["display_title"], artist: row["artist_display"],
                                     artistCanonical: row["primary_artist_canonical_name"], trackCount: row["n"], durationMs: row["d"],
                                     artworkHash: (row["linked"] as Bool) ? row["art"] : fallback[id], updatedAt: row["updated"],
                                     plays: Self.plays(row), preference: Self.preference(row))
                return Ranked(row: (album, row["artist_sort"]), id: id, nameKey: row["title_sort"], customPosition: row["position"])
            }
            // v1 `compareAlbums`: play and preference totals always run high to low.
            let sorted: [Ranked<(AlbumRow, artistKey: Data)>]
            switch sort {
            case .title: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.nameKey, $1.nameKey) }
            case .artist: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.artistKey, $1.row.artistKey) }
            case .trackCount: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.trackCount, $1.row.0.trackCount) }
            case .playCountTotal: sorted = Self.sort(ranked, ascending: false) { Self.compare($0.row.0.plays, $1.row.0.plays) }
            case .preferenceTotal: sorted = Self.sort(ranked, ascending: false) { Self.compare($0.row.0.preference, $1.row.0.preference) }
            case .totalDuration: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.durationMs, $1.row.0.durationMs) }
            case .updatedAt: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.updatedAt ?? 0, $1.row.0.updatedAt ?? 0) }
            case .custom: sorted = Self.custom(ranked)
            }
            return sorted.map(\.row.0)
        }
    }

    public func artists(sortedBy sort: ArtistSort, ascending: Bool) throws -> Snapshot<[ArtistRow]> {
        try snapshot { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT ar.id, ar.display_name, ar.sort_name, coalesce(ar.updated_at, ar.created_at) AS updated,
                       count(DISTINCT t.album_id) AS albums, \(Self.aggregateColumns),
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'artist' AND owner_id = ar.id AND role = 'artwork') AS art,
                       cp.position
                FROM artist ar JOIN (SELECT DISTINCT artist_id, track_id FROM track_artist) ta ON ta.artist_id = ar.id
                JOIN track t ON t.id = ta.track_id LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allArtists' AND cp.scope_id = '' AND cp.item_id = ar.id
                GROUP BY ar.id
                """)
            let ranked = rows.map { row -> Ranked<ArtistRow> in
                let id: String = row["id"]
                let artist = ArtistRow(id: id, name: row["display_name"], trackCount: row["n"], albumCount: row["albums"],
                                       durationMs: row["d"], artworkHash: row["art"], updatedAt: row["updated"],
                                       plays: Self.plays(row), preference: Self.preference(row))
                return Ranked(row: artist, id: id, nameKey: row["sort_name"], customPosition: row["position"])
            }
            // v1 `compareArtists` applies the chosen direction to every key.
            switch sort {
            case .name: return Self.sort(ranked, ascending: ascending) { Self.compare($0.nameKey, $1.nameKey) }.map(\.row)
            case .trackCount: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.trackCount, $1.row.trackCount) }.map(\.row)
            case .albumCount: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.albumCount, $1.row.albumCount) }.map(\.row)
            case .playCountTotal: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.plays, $1.row.plays) }.map(\.row)
            case .preferenceTotal: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.preference, $1.row.preference) }.map(\.row)
            case .totalDuration: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.durationMs, $1.row.durationMs) }.map(\.row)
            case .updatedAt: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.updatedAt ?? 0, $1.row.updatedAt ?? 0) }.map(\.row)
            case .custom: return Self.custom(ranked).map(\.row)
            }
        }
    }

    public func playlists(sortedBy sort: PlaylistSort, ascending: Bool) throws -> Snapshot<[PlaylistRow]> {
        let collation = self.collation
        return try snapshot { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.id, p.name, p.created_at, p.artwork_mode, \(Self.aggregateColumns),
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = p.id AND role = 'playlist.custom') AS custom,
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = p.id AND role = 'playlist.generated') AS generated,
                       cp.position
                FROM playlist p LEFT JOIN playlist_entry pe ON pe.playlist_id = p.id LEFT JOIN track t ON t.id = pe.track_id
                LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allPlaylists' AND cp.scope_id = '' AND cp.item_id = p.id
                GROUP BY p.id
                """)
            let ranked = rows.map { row -> Ranked<PlaylistRow> in
                let id: String = row["id"]
                let custom: String? = row["custom"]
                let generated: String? = row["generated"]
                let artwork = (row["artwork_mode"] as String) == "generated" ? generated ?? custom : custom ?? generated
                let playlist = PlaylistRow(id: id, name: row["name"], trackCount: row["n"], durationMs: row["d"], createdAt: row["created_at"],
                                           artworkHash: artwork, plays: Self.plays(row), preference: Self.preference(row))
                return Ranked(row: playlist, id: id, nameKey: collation.key(playlist.name), customPosition: row["position"])
            }
            // v1 `sortedPlaylistsForDisplay`: play and preference totals always run high to low.
            switch sort {
            case .name: return Self.sort(ranked, ascending: ascending) { Self.compare($0.nameKey, $1.nameKey) }.map(\.row)
            case .createdAt: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.createdAt ?? 0, $1.row.createdAt ?? 0) }.map(\.row)
            case .trackCount: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.trackCount, $1.row.trackCount) }.map(\.row)
            case .playCountTotal: return Self.sort(ranked, ascending: false) { Self.compare($0.row.plays, $1.row.plays) }.map(\.row)
            case .preferenceTotal: return Self.sort(ranked, ascending: false) { Self.compare($0.row.preference, $1.row.preference) }.map(\.row)
            case .totalDuration: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.durationMs, $1.row.durationMs) }.map(\.row)
            case .custom: return Self.custom(ranked).map(\.row)
            }
        }
    }

    // MARK: Shared

    /// Track count, duration and the play and preference totals over `t` / `s`.
    /// A track has preference data when it was played, scored or liked (v1).
    private static let aggregateColumns = """
        count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS d,
        coalesce(sum(max(coalesce(s.play_count, 0), 0)), 0) AS plays,
        coalesce(max(coalesce(s.play_count, 0) > 0), 0) AS has_plays,
        coalesce(sum(coalesce(s.preference_score, 0)), 0) AS pref,
        coalesce(max(coalesce(s.play_count, 0) > 0 OR coalesce(s.preference_score, 0) != 0 OR coalesce(s.like_state, 'none') != 'none'), 0) AS has_pref
        """

    private static func plays(_ row: Row) -> AggregateMetric {
        AggregateMetric(value: Double(row["plays"] as Int64), hasData: row["has_plays"])
    }

    private static func preference(_ row: Row) -> AggregateMetric {
        AggregateMetric(value: row["pref"], hasData: row["has_pref"])
    }

    /// v1 shows an album without its own artwork with a track's.
    private static func trackArtwork(_ db: Database, albumIDs: [String]) throws -> [String: String] {
        guard !albumIDs.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT t.album_id, rl.resource_hash FROM track t
            JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork' AND rl.resource_hash IS NOT NULL
            WHERE t.album_id IN (SELECT value FROM json_each(?))
            ORDER BY t.album_id, t.disc_number, t.track_number, t.title_sort, t.id
            """, arguments: [EffectiveMetadata.jsonArray(albumIDs)]) where result[row["album_id"]] == nil {
            result[row["album_id"]] = row["resource_hash"]
        }
        return result
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
    }

    private static func compare(_ a: Data, _ b: Data) -> ComparisonResult {
        a.lexicographicallyPrecedes(b) ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
    }

    /// v1 ties: name ascending, then ID, whatever the direction.
    private static func sort<Row>(_ items: [Ranked<Row>], ascending: Bool,
                                  by key: (Ranked<Row>, Ranked<Row>) -> ComparisonResult) -> [Ranked<Row>] {
        items.sorted { a, b in
            switch key(a, b) {
            case .orderedAscending: return ascending
            case .orderedDescending: return !ascending
            case .orderedSame:
                let names = compare(a.nameKey, b.nameKey)
                return names == .orderedSame ? a.id < b.id : names == .orderedAscending
            }
        }
    }

    /// v1 custom order: saved positions first; the rest by name, then ID.
    private static func custom<Row>(_ items: [Ranked<Row>]) -> [Ranked<Row>] {
        items.sorted { a, b in
            switch (a.customPosition, b.customPosition) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let names = compare(a.nameKey, b.nameKey)
                return names == .orderedSame ? a.id < b.id : names == .orderedAscending
            }
        }
    }
}
