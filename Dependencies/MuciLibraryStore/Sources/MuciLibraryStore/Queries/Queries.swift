import Foundation
import GRDB

/// Query layer of design §8.1. Every result carries the `change_seq` read in
/// the same read transaction (§8.2 rule 1).
public struct Snapshot<Value: Sendable>: Sendable {
    public let value: Value
    public let seq: Int64

    /// For values combined from several reads: pass the lowest sequence.
    public init(value: Value, seq: Int64) {
        self.value = value
        self.seq = seq
    }
}

public enum TrackScope: Sendable, Hashable {
    case all
    case album(String)
    case artist(String)
    case playlist(String)
    /// Tracks directly or indirectly under `prefix` ("" = the source root).
    case folder(source: String, prefix: String)
}

extension TrackScope {
    var isPlaylist: Bool {
        if case .playlist = self { true } else { false }
    }

    var isArtist: Bool {
        if case .artist = self { true } else { false }
    }

    /// The sort keys this list offers. All Songs has no arrangement of its
    /// own, and an artist's songs all have that artist.
    public var sortKeys: [TrackSort] {
        switch self {
        case .all: TrackSort.allCases.filter { $0 != .custom }
        case .artist: TrackSort.allCases.filter { $0 != .artist }
        case .album, .playlist: TrackSort.allCases
        case .folder: []
        }
    }

    /// Where this list's sort choice is saved (v1 `ordering.json` for All
    /// Songs, the sidecar for the others). Folders have none.
    public var orderScope: OrderScope? {
        switch self {
        case .all: .allSongs
        case .album(let id): .album(id)
        case .artist(let id): .artist(id)
        case .playlist(let id): .playlist(id)
        case .folder: nil
        }
    }

    /// `collection_custom_position.scope_type` of the scope's own track
    /// order. A playlist's is its entries' positions.
    var orderScopeType: String {
        switch self {
        case .album: "album"
        case .artist: "artist"
        case .playlist, .all, .folder: ""
        }
    }
}

/// v1 `TrackSortKey` (custom = playlist / album order).
public enum TrackSort: String, Sendable, CaseIterable {
    case importedAt, addedAt, title, artist, duration, playCount, preference, custom
}

public struct TrackRow: Sendable, Equatable, Identifiable {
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
    /// The file is gone and no source watches it: the listener can point at
    /// its new place.
    public var canRelocate = false
    /// A server has the song and lets it be fetched.
    public var isOnServer = false
    /// Its recording has other versions.
    public var hasVersions = false
    /// Properties of the file; all nil until it has been read.
    public var audio = ImportedAudio()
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

/// One source row of a field, as the detail panel's "source" shows it.
public struct MetadataSourceValue: Sendable, Equatable {
    /// nil: empty (for a user row, cleared by the user).
    public var value: FieldValue?
    public var source: RecordedSource
    /// The row the shown value comes from (§5.1 order).
    public var isEffective: Bool
}

public struct MediaLocationInfo: Sendable, Equatable {
    public enum Kind: String, Sendable { case managed, referenced, remote }
    public var kind: Kind
    /// Managed: path inside `Media/`. Referenced: the source path joined
    /// with the relative path, or the last known path. Remote: nil.
    public var path: String?
    public var sourceID: String?
    public var availability: String
    public var isPrimary: Bool
}

public struct MediaInfo: Sendable, Equatable {
    public var assetID: String
    public var kind: String
    public var originalFileName: String
    public var format: String?
    public var codec: String?
    public var bitrate: Int?
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var channels: Int?
    public var isLossless: Bool?
    public var byteSize: Int64
    /// CUE / SACD segment: index, start and length in `timescale` units.
    public var segment: (index: Int, start: Int64, length: Int64?, timescale: Int64?)?
    public var locations: [MediaLocationInfo]

    public static func == (a: MediaInfo, b: MediaInfo) -> Bool {
        a.assetID == b.assetID && a.locations == b.locations && a.byteSize == b.byteSize && a.segment?.index == b.segment?.index
    }
}

public struct ArtistCredit: Sendable, Equatable {
    public var artistID: String
    public var name: String
    public var role: String
    /// Read only where a client asks for it.
    public var canonicalName: String? = nil
}

/// Query A (§8.1): everything the detail panel and the editor show.
public struct TrackDetail: Sendable {
    public var row: TrackRow
    public var albumArtist: String?
    public var albumID: String?
    public var year: Int?
    public var genre: String?
    public var releaseDate: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var lyricsOffsetMs: Int64
    public var addedAt: Int64
    public var importedAt: Int64?
    public var credits: [ArtistCredit]
    /// Every source row by field, the effective one first.
    public var values: [String: [MetadataSourceValue]]
    public var media: MediaInfo
    public var resources: [ResourceLink]
    public var motion: [MotionLink]
    public var stats: TrackStats
}

/// A library song that another player's song may be.
public struct MatchCandidate: Sendable, Equatable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var durationMs: Int64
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
        var joinArguments: [(any DatabaseValueConvertible)?] = []
        var conditions: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        switch scope {
        case .all:
            conditions.append("t.id NOT IN (\(mergedTracks))")
        case .album(let id):
            conditions.append("t.album_id = ? AND NOT \(isMergedInAlbum)"); arguments.append(id)
        case .artist(let id):
            conditions.append("t.id IN (SELECT track_id FROM track_artist WHERE artist_id = ?)"); arguments.append(id)
            conditions.append("NOT \(isMergedForArtist("?"))"); arguments.append(id)
        case .playlist(let id):
            joins += " JOIN playlist_entry pe ON pe.track_id = t.id AND pe.playlist_id = ?"; joinArguments.append(id)
        case .folder(let source, let prefix):
            // Range over (source_id, relative_path): "a/b/" ≤ path < "a/b0".
            joins += " JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1"
            conditions.append("ml.source_id = ?"); arguments.append(source)
            if !prefix.isEmpty {
                conditions.append("ml.relative_path >= ? AND ml.relative_path < ?")
                arguments.append(prefix + "/"); arguments.append(prefix + "0")
            }
        }
        if playableOnly { conditions.append(isPlayable) }
        let direction = ascending ? "ASC" : "DESC"
        let order: String
        switch sort {
        case .title: order = "t.title_sort \(direction), t.id"
        case .artist: order = "t.artist_sort \(direction), t.title_sort, t.id"
        // A playlist shows when the song joined the playlist; other lists
        // show when it joined the library.
        case .addedAt: order = "\(scope.isPlaylist ? "pe.added_at" : "t.added_at") \(direction), t.title_sort, t.id"
        case .importedAt: order = "coalesce(t.imported_at, t.added_at) \(direction), t.title_sort, t.id"
        case .duration: order = "t.duration_ms \(direction), t.title_sort, t.id"
        case .playCount:
            joins += " LEFT JOIN track_stats s ON s.track_id = t.id"
            order = "coalesce(s.play_count, 0) \(direction), t.title_sort, t.id"
        case .preference:
            joins += " LEFT JOIN track_stats s ON s.track_id = t.id"
            order = "coalesce(s.preference_score, 0) \(direction), t.title_sort, t.id"
        case .custom:
            switch scope {
            case .playlist:
                order = "pe.position \(direction)"
            case .album(let id), .artist(let id):
                // Tracks in the saved order first, the rest in library order;
                // descending is exactly the reverse.
                joins += " LEFT JOIN collection_custom_position cp ON cp.scope_type = ? AND cp.scope_id = ? AND cp.item_id = t.id"
                joinArguments.append(scope.orderScopeType); joinArguments.append(id)
                order = "cp.position IS NULL \(direction), cp.position \(direction), t.added_at \(direction), t.id \(direction)"
            case .all, .folder:
                order = "t.added_at \(direction), t.id \(direction)"
            }
        }
        let filter = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return ("SELECT t.id FROM track t\(joins)\(filter) ORDER BY \(order)", StatementArguments(joinArguments + arguments))
    }

    public func trackIDs(scope: TrackScope, sort: TrackSort, ascending: Bool = true, playableOnly: Bool = false) throws -> Snapshot<[String]> {
        let (sql, arguments) = Self.trackIDsSQL(scope: scope, sort: sort, ascending: ascending, playableOnly: playableOnly)
        return try snapshot { db in try String.fetchAll(db, sql: sql, arguments: arguments) }
    }

    /// The list's tracks as its page shows them.
    public func listedTrackIDs(_ scope: TrackScope, playableOnly: Bool = false) throws -> [String] {
        let order = try trackOrder(for: scope)
        return try trackIDs(scope: scope, sort: order.sort, ascending: order.ascending, playableOnly: playableOnly).value
    }

    // MARK: Rows (B) — fetched per visible window

    public func trackRows(_ ids: [String]) throws -> [TrackRow] {
        try trackRowsSnapshot(ids).value
    }

    /// Rows with the `change_seq` they were read at, so a row cache can
    /// tell whether a later batch already replaced them (§8.2 rule 4).
    public func trackRowsSnapshot(_ ids: [String]) throws -> Snapshot<[TrackRow]> {
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        return try snapshot { db in
            guard !ids.isEmpty else { return [] }
            var byID: [String: TrackRow] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.artist_display, t.album_title, t.duration_ms, \(Self.isPlayable) AS playable, t.has_artwork, t.has_lyrics,
                       t.has_motion OR EXISTS (
                         SELECT 1 FROM motion_link am WHERE am.owner_type = 'album' AND am.owner_id = t.album_id AND am.motion_hash IS NOT NULL
                           AND NOT EXISTS (SELECT 1 FROM motion_link tm WHERE tm.owner_type = 'track' AND tm.owner_id = t.id AND tm.variant = am.variant)
                       ) AS has_motion,
                       coalesce(s.play_count, 0) AS play_count, coalesce(s.like_state, 'none') AS like_state, rl.resource_hash,
                       CASE WHEN \(Self.isPlayable) THEN 0 ELSE
                         EXISTS (SELECT 1 FROM media_location l WHERE l.media_asset_id = t.media_asset_id AND l.kind = 'referenced')
                         AND NOT EXISTS (SELECT 1 FROM media_location l WHERE l.media_asset_id = t.media_asset_id AND l.source_id IS NOT NULL)
                       END AS can_relocate,
                       EXISTS (SELECT 1 FROM media_location l WHERE l.media_asset_id = t.media_asset_id AND l.kind = 'remote' AND l.availability = 'available') AS on_server,
                       EXISTS (SELECT 1 FROM recording_version v WHERE v.track_id = t.id) AS has_versions,
                       \(Self.audioPropertyColumns)
                FROM track t
                JOIN media_asset a ON a.id = t.media_asset_id
                LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [json]) {
                let id: String = row["id"]
                byID[id] = TrackRow(id: id, title: row["title"], artist: row["artist_display"], album: row["album_title"],
                                    durationMs: row["duration_ms"], available: row["playable"],
                                    hasArtwork: row["has_artwork"], hasLyrics: row["has_lyrics"], hasMotion: row["has_motion"],
                                    playCount: row["play_count"], likeState: row["like_state"], artworkHash: row["resource_hash"],
                                    canRelocate: row["can_relocate"], isOnServer: row["on_server"], hasVersions: row["has_versions"],
                                    audio: ImportedAudio(row: row))
            }
            return ids.compactMap { byID[$0] }
        }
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

    // MARK: Home (H) and statistics

    public func homeSection(_ section: HomeSection, limit: Int = 30) throws -> Snapshot<[String]> {
        let sql: String
        switch section {
        case .recentlyAdded: sql = "SELECT id FROM track WHERE id NOT IN (\(Self.mergedTracks)) ORDER BY added_at DESC LIMIT ?"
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
                SELECT (SELECT count(*) FROM track WHERE id NOT IN (\(Self.mergedTracks))) AS n,
                       (SELECT coalesce(sum(duration_ms), 0) FROM track WHERE id NOT IN (\(Self.mergedTracks))) AS d,
                       coalesce(sum(play_count), 0) AS plays, coalesce(sum(total_played_ms), 0) AS played FROM track_stats
                """)!
            let top = try Row.fetchAll(db, sql: """
                SELECT ar.id, ar.display_name, sum(s.play_count) AS plays
                FROM track_stats s JOIN track_artist ta ON ta.track_id = s.track_id AND ta.role = 'primary' AND ta.position = 0
                JOIN artist ar ON ar.id = ta.artist_id
                WHERE s.play_count > 0 GROUP BY ar.id ORDER BY plays DESC LIMIT 10
                """).map { (id: $0["id"] as String, name: $0["display_name"] as String, plays: $0["plays"] as Int) }
            let perDay = try Row.fetchAll(db, sql: """
                SELECT played_at / 86400000 AS day, count(*) AS n FROM playback_event WHERE played_at >= ? AND \(Self.isPlay) GROUP BY day ORDER BY day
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

    public func trackDetail(_ id: String) throws -> Snapshot<TrackDetail>? {
        guard let row = try trackRows([id]).first else { return nil }
        let snapshot = try snapshot { db -> TrackDetail? in
            guard let track = try Row.fetchOne(db, sql: "SELECT * FROM track WHERE id = ?", arguments: [id]) else { return nil }
            let credits = try Row.fetchAll(db, sql: """
                SELECT ta.artist_id, ta.role, ar.display_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id = ? ORDER BY ta.role != 'primary', ta.role, ta.position
                """, arguments: [id]).map { ArtistCredit(artistID: $0["artist_id"], name: $0["display_name"], role: $0["role"]) }
            var values: [String: [MetadataSourceValue]] = [:]
            var rowsByField: [String: [Row]] = [:]
            for value in try Row.fetchAll(db, sql: "SELECT * FROM metadata_value WHERE entity_type = 'track' AND entity_id = ?", arguments: [id]) {
                rowsByField[value["field"], default: []].append(value)
            }
            for (field, rows) in rowsByField {
                let candidates = rows.map {
                    EffectiveMetadata.Candidate(value: $0["value"], origin: $0["origin"], selectedBy: $0["selected_by"],
                                                confidence: $0["confidence"], recordedAt: $0["recorded_at"])
                }
                let chosen = EffectiveMetadata.chooseIndex(candidates)
                values[field] = rows.enumerated().map { index, row in
                    MetadataSourceValue(value: Self.fieldValue(field: field, row["value"]), source: RecordedSource(row: row), isEffective: index == chosen)
                }.sorted { $0.isEffective && !$1.isEffective }
            }
            let asset = try Row.fetchOne(db, sql: "SELECT * FROM media_asset WHERE id = ?", arguments: [track["media_asset_id"] as String])!
            let locations = try Row.fetchAll(db, sql: """
                SELECT ml.*, s.last_known_path AS source_path FROM media_location ml LEFT JOIN source s ON s.id = ml.source_id
                WHERE ml.media_asset_id = ? ORDER BY ml.is_primary DESC
                """, arguments: [asset["id"] as String]).map { location -> MediaLocationInfo in
                let kind = MediaLocationInfo.Kind(rawValue: location["kind"]) ?? .referenced
                let joined = (location["source_path"] as String?).flatMap { root in
                    (location["relative_path"] as String?).map { root + "/" + $0 }
                }
                return MediaLocationInfo(kind: kind, path: kind == .managed ? location["managed_path"] : (joined ?? location["last_known_path"]),
                                         sourceID: location["source_id"], availability: location["availability"], isPrimary: location["is_primary"])
            }
            let segment: (Int, Int64, Int64?, Int64?)? = (track["segment_index"] as Int?).map {
                ($0, track["segment_start"], track["segment_length"], track["segment_timescale"])
            }
            let media = MediaInfo(assetID: asset["id"], kind: asset["kind"], originalFileName: asset["original_file_name"], format: asset["format"],
                                  codec: asset["codec"], bitrate: asset["bitrate"], sampleRate: asset["sample_rate"], bitDepth: asset["bit_depth"],
                                  channels: asset["channels"], isLossless: asset["is_lossless"], byteSize: asset["byte_size"],
                                  segment: segment, locations: locations)
            let resources = try Row.fetchAll(db, sql: "SELECT * FROM resource_link WHERE owner_type = 'track' AND owner_id = ? ORDER BY role", arguments: [id])
                .map { ResourceLink(role: $0["role"], hash: $0["resource_hash"], format: $0["format"], provenance: RecordedSource(row: $0)) }
            let motion = try Row.fetchAll(db, sql: "SELECT * FROM motion_link WHERE owner_type = 'track' AND owner_id = ? ORDER BY variant", arguments: [id])
                .map { MotionLink(variant: $0["variant"], hash: $0["motion_hash"], loopStartMs: $0["loop_start_ms"],
                                  loopDurationMs: $0["loop_duration_ms"], provenance: RecordedSource(row: $0)) }
            let stats = try Row.fetchOne(db, sql: "SELECT * FROM track_stats WHERE track_id = ?", arguments: [id]).map(TrackStats.init(row:)) ?? TrackStats()
            return TrackDetail(row: row, albumArtist: track["album_artist_display"], albumID: track["album_id"], year: track["year"],
                               genre: track["genre"], releaseDate: track["release_date"], trackNumber: track["track_number"],
                               discNumber: track["disc_number"], lyricsOffsetMs: track["lyrics_offset_ms"], addedAt: track["added_at"],
                               importedAt: track["imported_at"], credits: credits, values: values, media: media,
                               resources: resources, motion: motion, stats: stats)
        }
        return snapshot.value.map { Snapshot(value: $0, seq: snapshot.seq) }
    }

    /// Stored values back as `FieldValue`; list fields are JSON arrays.
    static func fieldValue(field: String, _ value: DatabaseValue) -> FieldValue? {
        switch value.storage {
        case .null: return nil
        case .int64(let number): return .integer(number)
        case .double(let number): return .real(number)
        case .blob(let data): return .text(String(decoding: data, as: UTF8.self))
        case .string(let text):
            if field == MetadataField.genreTags.rawValue, let list = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) {
                return .textList(list)
            }
            return .text(text)
        }
    }

    // MARK: External playback matching (K)

    /// Songs with this title, then the other songs of its artists: titles
    /// are written differently between services, so the caller compares them.
    public func matchCandidates(title: String, artist: String?, limit: Int = 1000) throws -> [MatchCandidate] {
        let key = collation.key(title.trimmingCharacters(in: .whitespacesAndNewlines))
        let artists = LibraryText.artistComponents(artist).map(\.canonicalName)
        return try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, title, artist_display, album_title, duration_ms FROM track WHERE id IN (
                  SELECT id FROM track WHERE title_sort = ?
                  UNION SELECT track_id FROM track_artist WHERE artist_id IN (
                    SELECT id FROM artist WHERE canonical_name IN (\(artists.isEmpty ? "NULL" : databaseQuestionMarks(count: artists.count)))))
                ORDER BY title_sort = ? DESC, id LIMIT ?
                """, arguments: [key] + StatementArguments(artists) + [key, limit])
            return rows.map {
                MatchCandidate(id: $0["id"], title: $0["title"], artist: $0["artist_display"], album: $0["album_title"], durationMs: $0["duration_ms"])
            }
        }
    }

    // MARK: Background walks (C, L)

    /// Every track ID in batches, each batch its own short read; `body`
    /// returns false to stop. Writes may land between batches.
    public func enumerateTrackIDs(batchSize: Int = 500, _ body: ([String]) throws -> Bool) throws {
        var after = ""
        while true {
            let batch = try pool.read { db in
                try String.fetchAll(db, sql: "SELECT id FROM track WHERE id > ? ORDER BY id LIMIT ?", arguments: [after, batchSize])
            }
            guard let last = batch.last, try body(batch) else { return }
            after = last
        }
    }
}
