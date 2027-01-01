import Foundation
import GRDB

/// What the library holds and what is wrong with it (design §19
/// `diagnostics.health`, the settings page's diagnostics).
public struct LibrarySummary: Sendable, Equatable {
    public struct Format: Sendable, Equatable {
        public var name: String
        public var count: Int
    }

    /// A recording counts once, as in the lists, whatever number of versions it has.
    public var tracks = 0
    /// Songs by file availability: available, missing, volumeUnavailable, permissionDenied…
    /// One that another version can stand in for is available.
    public var states: [String: Int] = [:]
    public var durationMs: Int64 = 0
    /// Each file once, whatever number of songs share it.
    public var bytes: Int64 = 0
    /// Most songs first.
    public var formats: [Format] = []
    public var duplicateGroups = 0

    public var playable: Int { states["available"] ?? 0 }
    public var missing: Int { states["missing"] ?? 0 }
    public init() {}
}

/// Songs that may be the same recording: same title, artists, album and
/// length to the second.
public struct DuplicateGroup: Sendable, Equatable, Identifiable {
    public struct Song: Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        public var artist: String
        public var available: Bool
        public var path: String
        public var artworkHash: String?
    }

    public var id: String
    public var title: String
    public var artist: String
    public var songs: [Song]
}

public struct UnavailableTrack: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var state: String
    public var path: String
    public var sourceID: String?
}

extension LibraryStore {
    public func librarySummary() throws -> Snapshot<LibrarySummary> {
        try snapshot { db in
            var summary = LibrarySummary()
            for row in try Row.fetchAll(db, sql: """
                SELECT CASE WHEN \(Self.isPlayable) THEN 'available' ELSE t.availability END AS state, count(*) AS n, coalesce(sum(t.duration_ms), 0) AS ms
                FROM track t WHERE t.id NOT IN (\(Self.mergedTracks)) GROUP BY state
                """) {
                summary.states[row["state"]] = row["n"]
                summary.tracks += row["n"]
                summary.durationMs += row["ms"]
            }
            summary.bytes = try Int64.fetchOne(db, sql: """
                SELECT coalesce(sum(size), 0) FROM media_location WHERE is_primary = 1 AND media_asset_id IN (SELECT media_asset_id FROM track)
                """) ?? 0
            var formats: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT m.original_file_name, ml.managed_path, ml.relative_path, ml.last_known_path, m.codec, count(*) AS n
                FROM track t JOIN media_asset m ON m.id = t.media_asset_id
                LEFT JOIN media_location ml ON ml.media_asset_id = m.id AND ml.is_primary = 1
                WHERE t.id NOT IN (\(Self.mergedTracks)) GROUP BY m.id
                """) {
                let path: String = row["managed_path"] ?? row["relative_path"] ?? row["last_known_path"] ?? row["original_file_name"]
                let ext = (path as NSString).pathExtension.lowercased()
                let codec = ((row["codec"] as String?) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let name = ext.isEmpty ? (codec.isEmpty ? "unknown" : codec)
                    : codec.isEmpty || codec.caseInsensitiveCompare(ext) == .orderedSame ? ext : "\(ext) / \(codec)"
                formats[name, default: 0] += row["n"]
            }
            summary.formats = formats.map { LibrarySummary.Format(name: $0.key, count: $0.value) }.sorted { ($1.count, $0.name) < ($0.count, $1.name) }
            summary.duplicateGroups = try Self.duplicateKeys(db).count
            return summary
        }
    }

    public func duplicateGroups() throws -> Snapshot<[DuplicateGroup]> {
        try snapshot { db in
            let groups = try Self.duplicateKeys(db)
            var songs: [String: DuplicateGroup.Song] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.artist_display, t.availability, \(Self.pathSQL) AS path, rl.resource_hash
                FROM track t LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [EffectiveMetadata.jsonArray(groups.flatMap(\.value))]) {
                songs[row["id"]] = DuplicateGroup.Song(id: row["id"], title: row["title"], artist: row["artist_display"],
                                                       available: (row["availability"] as String) == "available", path: row["path"] ?? "",
                                                       artworkHash: row["resource_hash"])
            }
            return groups.map { key, ids in
                let members = ids.compactMap { songs[$0] }
                return DuplicateGroup(id: key, title: members.first?.title ?? "", artist: members.first?.artist ?? "", songs: members)
            }.sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
    }

    /// Where the primary copy is, or was when last seen.
    static let pathSQL = "coalesce(ml.last_known_path, ml.managed_path, ml.relative_path)"

    /// Among files here: a song that is also on a server is not a copy to clean up.
    private static func duplicateKeys(_ db: Database) throws -> [String: [String]] {
        var groups: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT t.id, t.title, t.artist_display, t.album_title, t.duration_ms FROM track t
            WHERE NOT EXISTS (SELECT 1 FROM media_location ml WHERE ml.media_asset_id = t.media_asset_id AND ml.kind = 'remote') ORDER BY t.id
            """) {
            let title = LibraryText.comparisonKey(LibraryText.collapsedWhitespace(row["title"])), artist = LibraryText.normalizeArtist(row["artist_display"])
            guard !title.isEmpty else { continue }
            let seconds = Int(((row["duration_ms"] as Double) / 1000).rounded())
            groups["\(title)|\(artist)|\(LibraryText.normalizedAlbumKey(row["album_title"]))|\(seconds)", default: []].append(row["id"])
        }
        return groups.filter { $0.value.count > 1 }
    }

    /// Songs whose file cannot be played now, in title order. `states`: only
    /// these; nil: any.
    public func unavailableTracks(states: [String]? = nil, offset: Int = 0, limit: Int = .max) throws -> Snapshot<[UnavailableTrack]> {
        try snapshot { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.artist_display, t.availability, ml.source_id, \(Self.pathSQL) AS path
                FROM track t LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                WHERE t.availability != 'available' AND ml.kind IS NOT 'remote' AND (?1 IS NULL OR t.availability IN (SELECT value FROM json_each(?1)))
                ORDER BY t.title_sort, t.id LIMIT ?2 OFFSET ?3
                """, arguments: [states.map(EffectiveMetadata.jsonArray), limit, offset]).map {
                UnavailableTrack(id: $0["id"], title: $0["title"], artist: $0["artist_display"], state: $0["availability"],
                                 path: $0["path"] ?? "", sourceID: $0["source_id"])
            }
        }
    }
}
