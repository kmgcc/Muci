import Foundation
import GRDB

// Artists and albums as clients read them: one by ID, or a page of a search.
// Columns come from the entity; described fields are read for the page only.

public struct ArtistRecord: Sendable, Equatable, Identifiable {
    public var id: String
    /// The change that last touched the artist.
    public var revision: Int64
    public var canonicalName: String
    public var displayName: String
    public var createdAt: Int64?
    public var updatedAt: Int64?
    public var description: String
    public var genreTags: [String]
    public var region: String
    public var foreignName: String
    public var qqMusicSingerMid: String?
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var artworkHash: String?
    public var artworkExt: String?
    /// Zero: kept for what the user wrote, but no song names the artist.
    public var trackCount: Int
    public var albumCount: Int
    public var durationMs: Int64
}

public struct AlbumRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var revision: Int64
    public var canonicalKey: String
    public var title: String
    public var artist: String
    public var primaryArtistCanonicalName: String
    public var createdAt: Int64?
    public var updatedAt: Int64?
    public var description: String
    /// What the album shows; `releaseYear` is the described field alone.
    public var year: Int?
    public var releaseYear: Int?
    public var releaseDate: String?
    public var albumType: String
    public var genreTags: [String]
    public var language: String
    public var labelOrCompany: String
    public var qqMusicAlbumMid: String?
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var artworkHash: String?
    public var artworkExt: String?
    public var trackCount: Int
    public var durationMs: Int64
    public var loudnessUnified: Bool?
}

/// One page of a list, how many there are in all, and the list's revision.
public struct RecordPage<Record: Sendable>: Sendable {
    public var records: [Record]
    public var total: Int
    public var revision: Int64
}

extension LibraryStore {
    /// Artists whose name, foreign name or description contains `text`, by name.
    public func artistRecords(containing text: String? = nil, offset: Int = 0, limit: Int) throws -> Snapshot<RecordPage<ArtistRecord>> {
        try snapshot { db in
            let found = try Self.entityPage(db, type: "artist", text: text, columns: ["display_name", "canonical_name"], order: "sort_name, id",
                                            offset: offset, limit: limit)
            return RecordPage(records: try self.artists(db, found.ids), total: found.total, revision: found.revision)
        }
    }

    public func artistRecords(_ ids: [String]) throws -> Snapshot<[ArtistRecord]> {
        try snapshot { db in try self.artists(db, ids) }
    }

    /// Albums whose title, artist or description contains `text`, by title.
    public func albumRecords(containing text: String? = nil, offset: Int = 0, limit: Int) throws -> Snapshot<RecordPage<AlbumRecord>> {
        try snapshot { db in
            let found = try Self.entityPage(db, type: "album", text: text, columns: ["display_title", "artist_display", "primary_artist_canonical_name"],
                                            order: "title_sort, id", offset: offset, limit: limit)
            return RecordPage(records: try self.albums(db, found.ids), total: found.total, revision: found.revision)
        }
    }

    public func albumRecords(_ ids: [String]) throws -> Snapshot<[AlbumRecord]> {
        try snapshot { db in try self.albums(db, ids) }
    }

    /// The album with this canonical key (v1 `AlbumEntry.canonicalKey`).
    public func albumID(canonicalKey: String) throws -> String? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM album WHERE canonical_key = ?", arguments: [canonicalKey]) }
    }

    private static func entityPage(_ db: Database, type: String, text: String?, columns: [String], order: String, offset: Int,
                                   limit: Int) throws -> (ids: [String], total: Int, revision: Int64) {
        var condition = "1", arguments: StatementArguments = []
        if let text, !text.isEmpty {
            condition = (columns.map { "muci_contains(\($0), ?)" } + ["""
                EXISTS (SELECT 1 FROM metadata_value v WHERE v.entity_type = '\(type)' AND v.entity_id = \(type).id
                  AND v.field IN ('description', 'foreignName') AND muci_contains(v.value, ?))
                """]).joined(separator: " OR ")
            arguments = StatementArguments(Array(repeating: text, count: columns.count + 1))
        }
        let total = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(type) WHERE \(condition)", arguments: arguments) ?? 0
        let ids = try String.fetchAll(db, sql: "SELECT id FROM \(type) WHERE \(condition) ORDER BY \(order) LIMIT ? OFFSET ?",
                                      arguments: arguments + [limit, offset])
        let revision = try Int64.fetchOne(db, sql: """
            SELECT max(coalesce((SELECT max(updated_seq) FROM \(type)), 0),
              coalesce((SELECT max(seq) FROM change_tombstone WHERE entity_type = ?), 0), (SELECT tombstone_floor_seq FROM library))
            """, arguments: [type]) ?? 0
        return (ids, total, revision)
    }

    private static let describedFields: Set<String> = [
        "description", "genreTags", "region", "foreignName", "releaseYear", "releaseDate", "albumType", "language", "labelOrCompany",
        "metadataSource", "metadataFetchedAt", "metadataConfidence",
    ]

    /// Shown values of a page's described fields.
    private struct Described {
        var values: [String: [String: [EffectiveMetadata.Candidate]]]

        func value(_ id: String, _ field: String) -> DatabaseValue? { EffectiveMetadata.choose(values[id]?[field] ?? []) }
        func text(_ id: String, _ field: String) -> String? { EffectiveMetadata.text(value(id, field)) }
        func number(_ id: String, _ field: String) -> Double? { value(id, field).flatMap { Double.fromDatabaseValue($0) } }
    }

    private static func entityColumns(_ type: String) -> String {
        """
        (SELECT value FROM entity_external_id x WHERE x.owner_type = '\(type)' AND x.owner_id = e.id AND x.provider = 'qqmusic') AS qq_mid,
        r.hash AS artwork_hash, r.ext AS artwork_ext
        FROM \(type) e LEFT JOIN resource_link l ON l.owner_type = '\(type)' AND l.owner_id = e.id AND l.role = 'artwork'
        LEFT JOIN resource r ON r.hash = l.resource_hash
        """
    }

    private func artists(_ db: Database, _ ids: [String]) throws -> [ArtistRecord] {
        guard !ids.isEmpty else { return [] }
        let json = EffectiveMetadata.jsonArray(ids)
        let described = Described(values: try EffectiveMetadata.candidates(db, type: "artist", ids: ids, fields: Self.describedFields))
        var totals: [String: (tracks: Int, albums: Int, ms: Int64)] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT artist_id, count(*) AS n, count(DISTINCT album_id) AS albums, sum(duration_ms) AS ms FROM (
              SELECT DISTINCT ta.artist_id, t.id, t.album_id, t.duration_ms FROM track_artist ta JOIN track t ON t.id = ta.track_id
              WHERE ta.artist_id IN (SELECT value FROM json_each(?))) GROUP BY artist_id
            """, arguments: [json]) {
            totals[row["artist_id"]] = (row["n"], row["albums"], row["ms"])
        }
        let records = try Row.fetchAll(db, sql: "SELECT e.*, \(Self.entityColumns("artist")) WHERE e.id IN (SELECT value FROM json_each(?))",
                                       arguments: [json]).map { row -> ArtistRecord in
            let id: String = row["id"], total = totals[id]
            return ArtistRecord(
                id: id, revision: row["updated_seq"], canonicalName: row["canonical_name"], displayName: row["display_name"],
                createdAt: row["created_at"], updatedAt: row["updated_at"], description: described.text(id, "description") ?? "",
                genreTags: Self.genreTags(described.value(id, "genreTags")), region: described.text(id, "region") ?? "",
                foreignName: described.text(id, "foreignName") ?? "", qqMusicSingerMid: row["qq_mid"],
                metadataSource: described.text(id, "metadataSource"), metadataFetchedAt: described.text(id, "metadataFetchedAt"),
                metadataConfidence: described.number(id, "metadataConfidence"), artworkHash: row["artwork_hash"], artworkExt: row["artwork_ext"],
                trackCount: total?.tracks ?? 0, albumCount: total?.albums ?? 0, durationMs: total?.ms ?? 0)
        }
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    private func albums(_ db: Database, _ ids: [String]) throws -> [AlbumRecord] {
        guard !ids.isEmpty else { return [] }
        let json = EffectiveMetadata.jsonArray(ids)
        let described = Described(values: try EffectiveMetadata.candidates(db, type: "album", ids: ids, fields: Self.describedFields))
        let records = try Row.fetchAll(db, sql: """
            SELECT e.*, (SELECT count(*) FROM track t WHERE t.album_id = e.id) AS n,
              (SELECT coalesce(sum(t.duration_ms), 0) FROM track t WHERE t.album_id = e.id) AS ms, \(Self.entityColumns("album"))
            WHERE e.id IN (SELECT value FROM json_each(?))
            """, arguments: [json]).map { row -> AlbumRecord in
            let id: String = row["id"]
            return AlbumRecord(
                id: id, revision: row["updated_seq"], canonicalKey: row["canonical_key"], title: row["display_title"], artist: row["artist_display"],
                primaryArtistCanonicalName: row["primary_artist_canonical_name"], createdAt: row["created_at"], updatedAt: row["updated_at"],
                description: described.text(id, "description") ?? "", year: row["year"],
                releaseYear: EffectiveMetadata.integer(described.value(id, "releaseYear")).map(Int.init),
                releaseDate: described.text(id, "releaseDate").flatMap { $0.isEmpty ? nil : $0 }, albumType: described.text(id, "albumType") ?? "",
                genreTags: Self.genreTags(described.value(id, "genreTags")), language: described.text(id, "language") ?? "",
                labelOrCompany: described.text(id, "labelOrCompany") ?? "", qqMusicAlbumMid: row["qq_mid"],
                metadataSource: described.text(id, "metadataSource"), metadataFetchedAt: described.text(id, "metadataFetchedAt"),
                metadataConfidence: described.number(id, "metadataConfidence"), artworkHash: row["artwork_hash"], artworkExt: row["artwork_ext"],
                trackCount: row["n"], durationMs: row["ms"], loudnessUnified: row["loudness_unified"])
        }
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }
}
