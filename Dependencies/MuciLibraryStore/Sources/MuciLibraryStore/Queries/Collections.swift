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
    /// The order when nothing is saved.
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

/// A total over a collection's tracks:
/// a collection with data ranks above one without, then by value.
public struct AggregateMetric: Sendable, Equatable, Comparable {
    public var value: Double
    public var hasData: Bool

    public init(value: Double = 0, hasData: Bool = false) {
        self.value = value
        self.hasData = hasData
    }

    static func + (a: AggregateMetric, b: AggregateMetric?) -> AggregateMetric {
        guard let b else { return a }
        return AggregateMetric(value: a.value + b.value, hasData: a.hasData || b.hasData)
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
    /// v1 `AlbumEntry.year`, shown on the album list.
    public var year: Int?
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
    /// Without artwork of its own: the cover v1 draws the artist's
    /// placeholder from (the first of its tracks by ID that has one).
    public var placeholderArtwork: ArtworkFile?
    public var updatedAt: Int64?
    public var plays: AggregateMetric
    public var preference: AggregateMetric
}

public struct PlaylistRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var trackCount: Int
    public var durationMs: Int64
    public var createdAt: Int64?
    /// The artwork the playlist's mode shows, falling back to the other one.
    public var artworkHash: String?
    public var plays: AggregateMetric
    public var preference: AggregateMetric
    /// `nil` for a playlist of the library's own.
    public var server: PlaylistServer?
}

/// A playlist page's header.
public struct PlaylistDetail: Sendable, Equatable {
    public var id: String
    public var name: String
    public var description: String
    public var trackCount: Int
    public var durationMs: Int64
    /// As `PlaylistRow.artworkHash`, as the original file.
    public var artwork: ArtworkFile?
    /// As `PlaylistRow.server`.
    public var server: PlaylistServer?
}

/// An album page's header.
public struct AlbumDetail: Sendable, Equatable {
    public var id: String
    public var title: String
    public var artist: String
    /// The artists `artist` names, for the header's artist link.
    public var artists: [ArtistCredit]
    /// v1 `releaseYear ?? year`.
    public var year: Int?
    public var albumType: String
    public var genres: [String]
    public var description: String
    public var trackCount: Int
    public var durationMs: Int64
    /// As `AlbumRow.artworkHash`, as the original file.
    public var artwork: ArtworkFile?
    /// The album's own square loop; nil when none or turned off.
    public var motion: MotionFile?
}

/// An artist page's header.
public struct ArtistDetail: Sendable, Equatable {
    public var id: String
    public var name: String
    public var genres: [String]
    public var region: String
    public var foreignName: String
    public var description: String
    public var trackCount: Int
    public var albumCount: Int
    public var durationMs: Int64
    public var artwork: ArtworkFile?
    public var placeholderArtwork: ArtworkFile?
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
        try snapshot { db in try self.albums(db, sortedBy: sort, ascending: ascending) }
    }

    func albums(_ db: Database, sortedBy sort: AlbumSort, ascending: Bool) throws -> [AlbumRow] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT a.id, a.display_title, a.artist_display, a.primary_artist_canonical_name, a.title_sort, a.artist_sort, a.year,
                   coalesce(a.updated_at, a.created_at) AS updated, \(Self.aggregateColumns),
                   EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS linked,
                   (SELECT resource_hash FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS art,
                   cp.position
            FROM album a JOIN track t ON t.album_id = a.id LEFT JOIN track_stats s ON s.track_id = t.id
            LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allAlbums' AND cp.scope_id = '' AND cp.item_id = a.id
            WHERE NOT \(Self.isMergedInAlbum)
            GROUP BY a.id
            """)
        let merged = try Self.mergedListening(db, by: "t.album_id", where: Self.isMergedInAlbum)
        let fallback = try Self.trackArtwork(db, albumIDs: rows.filter { !($0["linked"] as Bool) }.map { $0["id"] })
        let ranked = rows.map { row -> Ranked<(AlbumRow, artistKey: Data)> in
            let id: String = row["id"]
            let album = AlbumRow(id: id, title: row["display_title"], artist: row["artist_display"],
                                 artistCanonical: row["primary_artist_canonical_name"], year: row["year"],
                                 trackCount: row["n"], durationMs: row["d"],
                                 artworkHash: (row["linked"] as Bool) ? row["art"] : fallback[id], updatedAt: row["updated"],
                                 plays: Self.plays(row) + merged[id]?.plays, preference: Self.preference(row) + merged[id]?.preference)
            return Ranked(row: (album, row["artist_sort"]), id: id, nameKey: row["title_sort"], customPosition: row["position"])
        }
        // The chosen direction applies to every key; v1 always ran play and
        // preference totals high to low.
        let sorted: [Ranked<(AlbumRow, artistKey: Data)>]
        switch sort {
        case .title: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.nameKey, $1.nameKey) }
        case .artist: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.artistKey, $1.row.artistKey) }
        case .trackCount: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.trackCount, $1.row.0.trackCount) }
        case .playCountTotal: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.plays, $1.row.0.plays) }
        case .preferenceTotal: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.preference, $1.row.0.preference) }
        case .totalDuration: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.durationMs, $1.row.0.durationMs) }
        case .updatedAt: sorted = Self.sort(ranked, ascending: ascending) { Self.compare($0.row.0.updatedAt ?? 0, $1.row.0.updatedAt ?? 0) }
        case .custom: sorted = Self.custom(ranked, ascending: ascending)
        }
        return sorted.map(\.row.0)
    }

    public func artists(sortedBy sort: ArtistSort, ascending: Bool) throws -> Snapshot<[ArtistRow]> {
        try snapshot { db in try self.artists(db, sortedBy: sort, ascending: ascending) }
    }

    func artists(_ db: Database, sortedBy sort: ArtistSort, ascending: Bool) throws -> [ArtistRow] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT ar.id, ar.display_name, ar.sort_name, coalesce(ar.updated_at, ar.created_at) AS updated,
                   count(DISTINCT t.album_id) AS albums, \(Self.aggregateColumns),
                   (SELECT resource_hash FROM resource_link WHERE owner_type = 'artist' AND owner_id = ar.id AND role = 'artwork') AS art,
                   cp.position
            FROM artist ar JOIN (SELECT DISTINCT artist_id, track_id FROM track_artist) ta ON ta.artist_id = ar.id
            JOIN track t ON t.id = ta.track_id LEFT JOIN track_stats s ON s.track_id = t.id
            LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allArtists' AND cp.scope_id = '' AND cp.item_id = ar.id
            WHERE NOT \(Self.isMergedForArtist("ar.id"))
            GROUP BY ar.id
            """)
        let merged = try Self.mergedListening(
            db, by: "ta.artist_id",
            joining: "JOIN (SELECT DISTINCT artist_id, track_id FROM track_artist WHERE track_id IN (\(Self.mergedTracks))) ta ON ta.track_id = t.id",
            where: Self.isMergedForArtist("ta.artist_id"))
        let placeholders = try self.artistPlaceholderArtwork(db, artistIDs: rows.filter { ($0["art"] as String?) == nil }.map { $0["id"] })
        let ranked = rows.map { row -> Ranked<ArtistRow> in
            let id: String = row["id"]
            let artist = ArtistRow(id: id, name: row["display_name"], trackCount: row["n"], albumCount: row["albums"],
                                   durationMs: row["d"], artworkHash: row["art"], placeholderArtwork: placeholders[id], updatedAt: row["updated"],
                                   plays: Self.plays(row) + merged[id]?.plays, preference: Self.preference(row) + merged[id]?.preference)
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
        case .custom: return Self.custom(ranked, ascending: ascending).map(\.row)
        }
    }

    public func playlists(sortedBy sort: PlaylistSort, ascending: Bool) throws -> Snapshot<[PlaylistRow]> {
        try snapshot { db in try self.playlists(db, sortedBy: sort, ascending: ascending) }
    }

    func playlists(_ db: Database, sortedBy sort: PlaylistSort, ascending: Bool) throws -> [PlaylistRow] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id, p.name, p.description, p.created_at, p.artwork_mode, \(Self.aggregateColumns),
                   \(Self.playlistArtworkColumns), \(Self.playlistServerColumns),
                   cp.position
            FROM playlist p LEFT JOIN playlist_entry pe ON pe.playlist_id = p.id LEFT JOIN track t ON t.id = pe.track_id
            LEFT JOIN track_stats s ON s.track_id = t.id
            LEFT JOIN collection_custom_position cp ON cp.scope_type = 'allPlaylists' AND cp.scope_id = '' AND cp.item_id = p.id
            GROUP BY p.id
            """)
        let ranked = rows.map { row -> Ranked<PlaylistRow> in
            let id: String = row["id"]
            let playlist = PlaylistRow(id: id, name: row["name"], description: row["description"] ?? "",
                                       trackCount: row["n"], durationMs: row["d"], createdAt: row["created_at"],
                                       artworkHash: Self.playlistArtwork(row), plays: Self.plays(row), preference: Self.preference(row),
                                       server: Self.playlistServer(row))
            return Ranked(row: playlist, id: id, nameKey: collation.key(playlist.name), customPosition: row["position"])
        }
        // The chosen direction applies to every key, as for albums.
        switch sort {
        case .name: return Self.sort(ranked, ascending: ascending) { Self.compare($0.nameKey, $1.nameKey) }.map(\.row)
        case .createdAt: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.createdAt ?? 0, $1.row.createdAt ?? 0) }.map(\.row)
        case .trackCount: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.trackCount, $1.row.trackCount) }.map(\.row)
        case .playCountTotal: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.plays, $1.row.plays) }.map(\.row)
        case .preferenceTotal: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.preference, $1.row.preference) }.map(\.row)
        case .totalDuration: return Self.sort(ranked, ascending: ascending) { Self.compare($0.row.durationMs, $1.row.durationMs) }.map(\.row)
        case .custom: return Self.custom(ranked, ascending: ascending).map(\.row)
        }
    }

    // MARK: Album and artist pages (header)

    public func playlistDetail(_ id: String) throws -> Snapshot<PlaylistDetail?> {
        try snapshot { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT p.id, p.name, p.description, p.artwork_mode, count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS d,
                       \(Self.playlistArtworkColumns), \(Self.playlistServerColumns)
                FROM playlist p LEFT JOIN playlist_entry pe ON pe.playlist_id = p.id LEFT JOIN track t ON t.id = pe.track_id
                WHERE p.id = ? GROUP BY p.id
                """, arguments: [id]) else { return nil }
            return PlaylistDetail(id: id, name: row["name"], description: row["description"] ?? "",
                                  trackCount: row["n"], durationMs: row["d"],
                                  artwork: try Self.playlistArtwork(row).flatMap { try self.artworkFile(db, hash: $0) },
                                  server: Self.playlistServer(row))
        }
    }

    /// The custom and generated covers of `p`.
    private static let playlistArtworkColumns = """
        (SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = p.id AND role = 'playlist.custom') AS custom,
        (SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = p.id AND role = 'playlist.generated') AS generated
        """

    /// The server `p` belongs to.
    private static let playlistServerColumns = """
        (SELECT server_id FROM server_playlist WHERE playlist_id = p.id) AS server_id,
        (SELECT sv.display_name FROM server_playlist sp JOIN server sv ON sv.id = sp.server_id WHERE sp.playlist_id = p.id) AS server_name,
        (SELECT is_editable FROM server_playlist WHERE playlist_id = p.id) AS server_edits
        """

    private static func playlistServer(_ row: Row) -> PlaylistServer? {
        (row["server_id"] as String?).map { PlaylistServer(id: $0, name: row["server_name"] ?? "", isEditable: row["server_edits"] ?? false) }
    }

    /// The cover the playlist's mode shows, falling back to the other one.
    private static func playlistArtwork(_ row: Row) -> String? {
        let custom: String? = row["custom"]
        let generated: String? = row["generated"]
        return (row["artwork_mode"] as String) == "generated" ? generated ?? custom : custom ?? generated
    }

    public func albumDetail(_ id: String) throws -> Snapshot<AlbumDetail?> {
        try snapshot { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT a.id, a.display_title, a.artist_display, a.primary_artist_canonical_name, a.year,
                       count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS d,
                       EXISTS (SELECT 1 FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork') AS linked
                FROM album a LEFT JOIN track t ON t.album_id = a.id AND NOT \(Self.isMergedInAlbum)
                WHERE a.id = ? GROUP BY a.id
                """, arguments: [id]) else { return nil }
            let canonical: String = row["primary_artist_canonical_name"]
            func entry(_ canonicalName: String) throws -> ArtistCredit? {
                try Row.fetchOne(db, sql: """
                    SELECT id, display_name FROM artist WHERE canonical_name = ? ORDER BY disambiguation != '', id LIMIT 1
                    """, arguments: [canonicalName]).map { ArtistCredit(artistID: $0["id"], name: $0["display_name"], role: "primary") }
            }
            var artists = try LibraryText.artistComponents(row["artist_display"]).compactMap { try entry($0.canonicalName) }
            if artists.isEmpty, !canonical.isEmpty, let artist = try entry(canonical) { artists = [artist] }
            let fields = try Self.entryFields(db, type: "album", id: id,
                                              fields: ["description", "albumType", "genreTags", "releaseYear"])
            let artwork: ArtworkFile?
            if row["linked"] as Bool {
                artwork = try self.artworkFile(db, ownerType: "album", ownerID: id)
            } else {
                artwork = try Self.trackArtwork(db, albumIDs: [id])[id].flatMap { try self.artworkFile(db, hash: $0) }
            }
            return AlbumDetail(
                id: id, title: row["display_title"], artist: row["artist_display"], artists: artists,
                year: EffectiveMetadata.integer(fields["releaseYear"]).map(Int.init) ?? row["year"],
                albumType: EffectiveMetadata.text(fields["albumType"]) ?? "",
                genres: Self.genres(fields["genreTags"]),
                description: EffectiveMetadata.text(fields["description"]) ?? "",
                trackCount: row["n"], durationMs: row["d"], artwork: artwork,
                motion: try self.albumMotion(db, id))
        }
    }

    private func albumMotion(_ db: Database, _ id: String) throws -> MotionFile? {
        try Row.fetchOne(db, sql: """
            SELECT ml.variant, ml.motion_hash, ml.loop_start_ms, ml.loop_duration_ms, ma.ext
            FROM motion_link ml JOIN motion_artwork ma ON ma.hash = ml.motion_hash
            WHERE ml.owner_type = 'album' AND ml.owner_id = ? AND ml.variant = 'square'
            """, arguments: [id]).map { row in
            MotionFile(variant: row["variant"], hash: row["motion_hash"], url: motion.url(hash: row["motion_hash"], ext: row["ext"]),
                       loopStartMs: row["loop_start_ms"], loopDurationMs: row["loop_duration_ms"], fromAlbum: true)
        }
    }

    /// The album's catalog positions by track ID, as an online catalog
    /// lookup recorded them; empty when the album never had one.
    public func albumTrackNumbers(_ albumID: String) throws -> Snapshot<[String: Int]> {
        try snapshot { db in
            let rows = try Row.fetchAll(db, sql: "SELECT track_id, number FROM album_track_number WHERE album_id = ?",
                                        arguments: [albumID])
            return Dictionary(rows.map { ($0["track_id"] as String, $0["number"] as Int) }, uniquingKeysWith: { first, _ in first })
        }
    }

    public func artistDetail(_ id: String) throws -> Snapshot<ArtistDetail?> {
        try snapshot { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT ar.id, ar.display_name, count(t.id) AS n, count(DISTINCT t.album_id) AS albums, coalesce(sum(t.duration_ms), 0) AS d
                FROM artist ar LEFT JOIN (SELECT DISTINCT artist_id, track_id FROM track_artist) ta ON ta.artist_id = ar.id
                LEFT JOIN track t ON t.id = ta.track_id AND NOT \(Self.isMergedForArtist("ar.id"))
                WHERE ar.id = ? GROUP BY ar.id
                """, arguments: [id]) else { return nil }
            let fields = try Self.entryFields(db, type: "artist", id: id,
                                              fields: ["description", "genreTags", "region", "foreignName"])
            let artwork = try self.artworkFile(db, ownerType: "artist", ownerID: id)
            return ArtistDetail(
                id: id, name: row["display_name"],
                genres: Self.genres(fields["genreTags"]),
                region: EffectiveMetadata.text(fields["region"]) ?? "",
                foreignName: EffectiveMetadata.text(fields["foreignName"]) ?? "",
                description: EffectiveMetadata.text(fields["description"]) ?? "",
                trackCount: row["n"], albumCount: row["albums"], durationMs: row["d"],
                artwork: artwork,
                placeholderArtwork: artwork == nil ? try self.artistPlaceholderArtwork(db, artistIDs: [id])[id] : nil)
        }
    }

    // MARK: Shared

    /// Track count, duration and the play and preference totals over `t` / `s`.
    /// A track has preference data when it was played, scored or liked.
    private static let aggregateColumns = "count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS d, \(listeningColumns)"

    private static let listeningColumns = """
        coalesce(sum(max(coalesce(s.play_count, 0), 0)), 0) AS plays,
        coalesce(max(coalesce(s.play_count, 0) > 0), 0) AS has_plays,
        coalesce(sum(coalesce(s.preference_score, 0)), 0) AS pref,
        coalesce(max(coalesce(s.play_count, 0) > 0 OR coalesce(s.preference_score, 0) != 0 OR coalesce(s.like_state, 'none') != 'none'), 0) AS has_pref
        """

    /// What was heard of the songs an album or artist leaves out of its list
    /// because another version stands for them, by `owner`.
    private static func mergedListening(_ db: Database, by owner: String, joining join: String = "",
                                        where merged: String) throws -> [String: (plays: AggregateMetric, preference: AggregateMetric)] {
        try Row.fetchAll(db, sql: """
            SELECT \(owner) AS merged_owner, \(listeningColumns)
            FROM recording_version v JOIN track t ON t.id = v.track_id \(join) JOIN track_stats s ON s.track_id = t.id
            WHERE v.is_lead = 0 AND \(merged) GROUP BY merged_owner
            """).reduce(into: [:]) { $0[$1["merged_owner"]] = (plays($1), preference($1)) }
    }

    private static func plays(_ row: Row) -> AggregateMetric {
        AggregateMetric(value: Double(row["plays"] as Int64), hasData: row["has_plays"])
    }

    private static func preference(_ row: Row) -> AggregateMetric {
        AggregateMetric(value: row["pref"], hasData: row["has_pref"])
    }

    /// Effective values of an album's or artist's own fields.
    static func entryFields(_ db: Database, type: String, id: String, fields: Set<String>) throws -> [String: DatabaseValue] {
        let candidates = try EffectiveMetadata.candidates(db, type: type, ids: [id], fields: fields)[id] ?? [:]
        return candidates.compactMapValues { EffectiveMetadata.choose($0) }
    }

    /// v1 `genreTags`: a JSON list, or one plain value.
    private static func genres(_ value: DatabaseValue?) -> [String] {
        guard let text = EffectiveMetadata.text(value) else { return [] }
        let list = text.hasPrefix("[") ? (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? [] : [text]
        return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The original file behind an owner's artwork link.
    private func artworkFile(_ db: Database, ownerType: String, ownerID: String) throws -> ArtworkFile? {
        try String.fetchOne(db, sql: """
            SELECT resource_hash FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork'
            """, arguments: [ownerType, ownerID]).flatMap { try artworkFile(db, hash: $0) }
    }

    func artworkFile(_ db: Database, hash: String) throws -> ArtworkFile? {
        try Row.fetchOne(db, sql: "SELECT hash, ext, byte_size FROM resource WHERE hash = ? AND storage = 'file'", arguments: [hash])
            .map { ArtworkFile(hash: $0["hash"], url: artwork.url(hash: $0["hash"], ext: $0["ext"]), byteSize: $0["byte_size"]) }
    }

    /// v1 `ArtistArtworkGenerator`: the placeholder takes its colours from
    /// the first of the artist's tracks, by ID, that has a cover.
    private func artistPlaceholderArtwork(_ db: Database, artistIDs: [String]) throws -> [String: ArtworkFile] {
        guard !artistIDs.isEmpty else { return [:] }
        var result: [String: ArtworkFile] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT ta.artist_id, r.hash, r.ext, r.byte_size
            FROM (SELECT DISTINCT artist_id, track_id FROM track_artist WHERE artist_id IN (SELECT value FROM json_each(?))) ta
            JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = ta.track_id AND rl.role = 'artwork' AND rl.resource_hash IS NOT NULL
            JOIN resource r ON r.hash = rl.resource_hash AND r.storage = 'file'
            ORDER BY ta.artist_id, ta.track_id
            """, arguments: [EffectiveMetadata.jsonArray(artistIDs)]) where result[row["artist_id"]] == nil {
            result[row["artist_id"]] = ArtworkFile(hash: row["hash"], url: artwork.url(hash: row["hash"], ext: row["ext"]), byteSize: row["byte_size"])
        }
        return result
    }

    /// v1 shows an album without its own artwork with a track's.
    static func trackArtwork(_ db: Database, albumIDs: [String]) throws -> [String: String] {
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
    private static func custom<Row>(_ items: [Ranked<Row>], ascending: Bool) -> [Ranked<Row>] {
        let arranged = items.sorted { a, b in
            switch (a.customPosition, b.customPosition) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let names = compare(a.nameKey, b.nameKey)
                return names == .orderedSame ? a.id < b.id : names == .orderedAscending
            }
        }
        return ascending ? arranged : arranged.reversed()
    }
}
