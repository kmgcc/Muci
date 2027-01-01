import Foundation
import GRDB

/// Which songs (design §19: automation queries run as SQL, never over a
/// list of every song in memory).
public indirect enum TrackPredicate: Sendable, Equatable {
    public enum TextField: String, Sendable { case title, artist, album, genre }
    public enum FormatField: String, Sendable { case codec, format }
    public enum Number: String, Sendable {
        case durationMs, addedAt, sampleRate, bitDepth, metadataConfidence
        case playCount, completePlayCount, skipCount, lastPlayedAt, totalPlayedMs, preferenceScore
    }
    public enum Comparison: String, Sendable { case equal = "=", above = ">", below = "<", atLeast = ">=", atMost = "<=" }

    case all([TrackPredicate])
    case any([TrackPredicate])
    case not(TrackPredicate)
    case ids([String])
    /// Title, artist or album.
    case text(String)
    case contains(TextField, String)
    case format(FormatField, String)
    case number(Number, Comparison, Double)
    /// "yyyy-MM-dd".
    case released(Comparison, String)
    case source(String)
    /// Under this folder of any source.
    case folder(String)
    case playlist(String)
    case album(String)
    case artist(String)
    case availability(String)
    /// nil: no lyrics.
    case lyrics(LyricsKind?)
    case hasLyrics(Bool)
    case hasArtwork(Bool)
    case hasMotion(Bool)
    case motionIsUserSelected(Bool)
    case like(LikeState)
}

public struct TrackOrdering: Sendable, Equatable {
    public enum Key: String, Sendable, CaseIterable {
        case title, artist, album, duration, addedAt, releaseDate, availability, codec, sampleRateHz, filePath
        case likeState, playCount, completePlayCount, skipCount, lastPlayedAt, totalPlayedSeconds, preferenceScore
    }

    public var key: Key
    public var descending: Bool

    public init(_ key: Key, descending: Bool = false) {
        self.key = key
        self.descending = descending
    }
}

/// Everything the library records about one song, for automation and export.
public struct TrackRecord: Sendable, Equatable, Identifiable {
    public struct Location: Sendable, Equatable {
        public var id: String
        public var sourceID: String?
        public var relativePath: String?
        /// Managed: inside `Media/`.
        public var managedPath: String?
        public var lastKnownPath: String?
        public var isPrimary: Bool
        public var availability: String
        public var remote: RemoteItem?
    }

    public var id: String
    /// The change that last touched the song.
    public var revision: Int64
    public var title: String
    public var artist: String
    public var album: String
    public var albumID: String?
    public var albumArtist: String?
    public var description: String
    public var genreTags: [String]
    public var language: String
    public var labelOrCompany: String
    public var releaseDate: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var durationMs: Int64
    public var availability: String
    public var addedAt: Int64
    public var importedAt: Int64?
    public var lyricsOffsetMs: Int64
    public var qqMusicSongMid: String?
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var musicBrainzReleaseID: String?
    /// Fields the user decided, cleared ones included.
    public var userFields: Set<String>
    public var credits: [ArtistCredit]
    /// What the file's own tags said when they were last read.
    public var embedded: [String: FieldValue]
    public var embeddedAt: Int64?
    public var lyrics: LyricsKind?
    public var artworkHash: String?
    public var artworkExt: String?
    public var hasMotion: Bool
    public var motionIsUserSelected: Bool
    public var assetID: String
    public var originalFileName: String
    public var segmentIndex: Int?
    public var format: String?
    public var codec: String?
    public var bitrate: Int?
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var channels: Int?
    public var isLossless: Bool?
    public var byteSize: Int64
    /// Primary first.
    public var locations: [Location]
    public var playlistIDs: [String]
    public var stats: TrackStats

    /// Where the song is, or was when last seen.
    public var path: String {
        let place = locations.first
        return place?.lastKnownPath ?? place?.managedPath ?? place?.relativePath ?? originalFileName
    }
}

public struct LibraryCounts: Sendable, Equatable {
    public var tracks = 0
    public var states: [String: Int] = [:]
    public var durationMs: Int64 = 0
    public var withLyrics = 0
    public var withArtwork = 0
    public var playlists = 0
    /// Sources that hold at least one song.
    public var sources = 0
    public var artists = 0
    public var albums = 0
}

public struct PlaylistRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var revision: Int64
    public var name: String
    public var description: String?
    public var createdAt: Int64?
    /// When its name, description, own cover or songs last changed.
    public var updatedAt: Int64?
    public var trackCount: Int
    public var durationMs: Int64
    /// custom, generated or none.
    public var artworkMode: String
    public var artworkHash: String?
    public var artworkExt: String?
}

// MARK: - SQL

private struct PredicateSQL {
    var arguments: [(any DatabaseValueConvertible)?] = []

    /// The shown value of a field that has no column of its own, in the
    /// order of `EffectiveMetadata.choose`.
    private static func effective(_ field: String) -> String {
        """
        (SELECT value FROM metadata_value WHERE entity_type = 'track' AND entity_id = t.id AND field = '\(field)'
           AND (selected_by = 'user' OR trim(coalesce(value, '')) != '')
         ORDER BY selected_by = 'user' DESC, CASE origin WHEN 'legacy' THEN 0 WHEN 'embedded' THEN 1 WHEN 'network' THEN 2 ELSE 3 END,
           confidence DESC, recorded_at DESC LIMIT 1)
        """
    }

    static let anyMotion = """
        (t.has_motion OR EXISTS (SELECT 1 FROM motion_link m WHERE m.owner_type = 'album' AND m.owner_id = t.album_id AND m.motion_hash IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM motion_link o WHERE o.owner_type = 'track' AND o.owner_id = t.id AND o.variant = m.variant)))
        """
    static let userMotion = "EXISTS (SELECT 1 FROM motion_link m WHERE m.owner_type = 'track' AND m.owner_id = t.id AND m.selected_by = 'user')"
    /// TTML first, as lyrics are shown.
    static let lyricsKind = """
        (SELECT muci_lyrics_kind(rl.role, rd.data) FROM resource_link rl JOIN resource_data rd ON rd.hash = rl.resource_hash
         WHERE rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role LIKE 'lyrics.%'
         ORDER BY CASE rl.role WHEN 'lyrics.ttml' THEN 0 WHEN 'lyrics.lrc' THEN 1 ELSE 2 END LIMIT 1)
        """

    mutating func bind(_ values: (any DatabaseValueConvertible)?...) { arguments += values }

    mutating func condition(_ predicate: TrackPredicate) -> String {
        switch predicate {
        case .all(let parts): return parts.isEmpty ? "1" : "(" + parts.map { condition($0) }.joined(separator: " AND ") + ")"
        case .any(let parts): return parts.isEmpty ? "0" : "(" + parts.map { condition($0) }.joined(separator: " OR ") + ")"
        // A condition on an absent value is NULL: "not" of it holds.
        case .not(let part): return "NOT coalesce(\(condition(part)), 0)"
        case .ids(let ids): bind(EffectiveMetadata.jsonArray(ids)); return "t.id IN (SELECT value FROM json_each(?))"
        case .text(let text):
            bind(text, text, text)
            return "(muci_contains(t.title, ?) OR muci_contains(t.artist_display, ?) OR muci_contains(t.album_title, ?))"
        case .contains(let field, let text):
            bind(text)
            let column = switch field {
            case .title: "t.title"
            case .artist: "t.artist_display"
            case .album: "t.album_title"
            case .genre: Self.effective("genreTags")
            }
            return "muci_contains(\(column), ?)"
        case .format(let field, let value): bind(value); return "a.\(field.rawValue) = ? COLLATE NOCASE"
        case .number(let number, let comparison, let value):
            bind(value)
            return "\(Self.column(number)) \(comparison.rawValue) ?"
        case .released(let comparison, let day):
            bind(day)
            return "substr(t.release_date || '-01-01', 1, 10) \(comparison.rawValue) ?"
        case .source(let id):
            bind(id)
            return "EXISTS (SELECT 1 FROM media_location l WHERE l.media_asset_id = t.media_asset_id AND l.source_id = ?)"
        case .folder(let path):
            // "a/b/" ≤ path < "a/b0", or the folder's own name for a single file.
            bind(path, path + "/", path + "0")
            return """
                EXISTS (SELECT 1 FROM media_location l WHERE l.media_asset_id = t.media_asset_id AND l.source_id IS NOT NULL
                  AND (l.relative_path = ? OR (l.relative_path >= ? AND l.relative_path < ?)))
                """
        case .playlist(let id): bind(id); return "t.id IN (SELECT track_id FROM playlist_entry WHERE playlist_id = ?)"
        case .album(let id): bind(id); return "t.album_id = ?"
        case .artist(let id): bind(id); return "t.id IN (SELECT track_id FROM track_artist WHERE artist_id = ?)"
        case .availability(let state): bind(state); return "t.availability = ?"
        case .lyrics(let kind): bind(kind?.rawValue); return "\(Self.lyricsKind) IS ?"
        case .hasLyrics(let flag): bind(flag); return "t.has_lyrics = ?"
        case .hasArtwork(let flag): bind(flag); return "t.has_artwork = ?"
        case .hasMotion(let flag): return (flag ? "" : "NOT ") + Self.anyMotion
        case .motionIsUserSelected(let flag): return (flag ? "" : "NOT ") + Self.userMotion
        case .like(let state): bind(state.rawValue); return "coalesce(s.like_state, 'none') = ?"
        }
    }

    private static func column(_ number: TrackPredicate.Number) -> String {
        switch number {
        case .durationMs: "t.duration_ms"
        case .addedAt: "t.added_at"
        case .sampleRate: "a.sample_rate"
        case .bitDepth: "a.bit_depth"
        case .metadataConfidence: "coalesce(\(effective("metadataConfidence")), 0)"
        case .playCount: "coalesce(s.play_count, 0)"
        case .completePlayCount: "coalesce(s.complete_play_count, 0)"
        case .skipCount: "coalesce(s.skip_count, 0)"
        case .lastPlayedAt: "s.last_played_at"
        case .totalPlayedMs: "coalesce(s.total_played_ms, 0)"
        case .preferenceScore: "coalesce(s.preference_score, 0)"
        }
    }

    static func order(_ key: TrackOrdering.Key) -> String {
        switch key {
        case .title: "t.title_sort"
        case .artist: "t.artist_sort"
        case .album: "t.album_sort"
        case .duration: "t.duration_ms"
        case .addedAt: "t.added_at"
        case .releaseDate: "coalesce(t.release_date, '')"
        case .availability: "t.availability"
        case .codec: "coalesce(a.codec, '') COLLATE NOCASE"
        case .sampleRateHz: "coalesce(a.sample_rate, 0)"
        case .filePath: "coalesce(\(LibraryStore.pathSQL), '') COLLATE NOCASE"
        case .likeState: "coalesce(s.like_state, 'none')"
        case .playCount: "coalesce(s.play_count, 0)"
        case .completePlayCount: "coalesce(s.complete_play_count, 0)"
        case .skipCount: "coalesce(s.skip_count, 0)"
        case .lastPlayedAt: "coalesce(s.last_played_at, 0)"
        case .totalPlayedSeconds: "coalesce(s.total_played_ms, 0)"
        case .preferenceScore: "coalesce(s.preference_score, 0)"
        }
    }
}

extension LibraryStore {
    /// The songs a predicate takes, ordered (title, artist, album when no
    /// order is given).
    public func trackIDs(matching predicate: TrackPredicate, orderedBy ordering: [TrackOrdering] = []) throws -> Snapshot<[String]> {
        var sql = PredicateSQL()
        let condition = sql.condition(predicate)
        let keys = ordering.isEmpty ? [TrackOrdering(.title), TrackOrdering(.artist), TrackOrdering(.album)] : ordering
        // A list narrowed to one playlist shows when each song joined that
        // playlist, as the scope-based list query does. Without a playlist
        // filter, and for every other list, "added" is the library's time.
        let playlistID = Self.singlePlaylistScope(in: predicate)
        var arguments = sql.arguments
        let order = keys.map { key -> String in
            if key.key == .addedAt, let playlistID {
                arguments.append(playlistID)
                return "(SELECT pe.added_at FROM playlist_entry pe WHERE pe.playlist_id = ? AND pe.track_id = t.id)"
                    + (key.descending ? " DESC" : "")
            }
            return PredicateSQL.order(key.key) + (key.descending ? " DESC" : "")
        } + ["t.id"]
        let argumentsValue = StatementArguments(arguments)
        return try snapshot { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM track t JOIN media_asset a ON a.id = t.media_asset_id
                LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                WHERE \(condition) ORDER BY \(order.joined(separator: ", "))
                """, arguments: argumentsValue)
        }
    }

    /// The playlist a UI or automation filter narrowed the list to, when it
    /// is exactly one positive condition in an AND. OR and NOT make membership
    /// time ambiguous, so they keep the library time.
    private static func singlePlaylistScope(in predicate: TrackPredicate) -> String? {
        var ids: Set<String> = []
        func collect(_ predicate: TrackPredicate) {
            switch predicate {
            case .all(let parts): parts.forEach(collect)
            case .playlist(let id): ids.insert(id)
            default: break
            }
        }
        collect(predicate)
        return ids.count == 1 ? ids.first : nil
    }

    /// Which of these songs the library has.
    public func existingTrackIDs(_ ids: [String]) throws -> Set<String> {
        try pool.read { db in try self.existingTracks(db, ids) }
    }

    /// Every song that plays from these files.
    public func trackIDs(sharing assetIDs: [String]) throws -> [String] {
        guard !assetIDs.isEmpty else { return [] }
        return try pool.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id IN (SELECT value FROM json_each(?)) ORDER BY media_asset_id, segment_index, id",
                                arguments: [String(decoding: try JSONEncoder().encode(assetIDs), as: UTF8.self)])
        }
    }

    /// Records in the order of `ids`; missing songs are left out.
    public func trackRecords(_ ids: [String]) throws -> Snapshot<[TrackRecord]> {
        try snapshot { db in
            guard !ids.isEmpty else { return [] }
            let json = EffectiveMetadata.jsonArray(ids)
            let wanted = "IN (SELECT value FROM json_each(?))"
            let shown = try EffectiveMetadata.candidates(db, type: "track", ids: ids, fields: [
                "description", "genreTags", "language", "labelOrCompany", "metadataSource", "metadataFetchedAt", "metadataConfidence", "musicBrainzReleaseID",
            ])
            var embedded: [String: [String: FieldValue]] = [:], embeddedAt: [String: Int64] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT entity_id, field, value, recorded_at FROM metadata_value WHERE entity_type = 'track' AND entity_id \(wanted) AND origin = 'embedded'
                """, arguments: [json]) {
                let id: String = row["entity_id"]
                embedded[id, default: [:]][row["field"]] = Self.fieldValue(field: row["field"], row["value"])
                if let at: Int64 = row["recorded_at"] { embeddedAt[id] = max(embeddedAt[id] ?? 0, at) }
            }
            var userFields: [String: Set<String>] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT entity_id, field FROM metadata_value WHERE entity_type = 'track' AND entity_id \(wanted) AND selected_by = 'user'
                """, arguments: [json]) {
                userFields[row["entity_id"], default: []].insert(row["field"])
            }
            var credits: [String: [ArtistCredit]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT ta.track_id, ta.artist_id, ta.role, ar.display_name, ar.canonical_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id \(wanted) ORDER BY ta.track_id, ta.role != 'primary', ta.role, ta.position
                """, arguments: [json]) {
                credits[row["track_id"], default: []].append(
                    ArtistCredit(artistID: row["artist_id"], name: row["display_name"], role: row["role"], canonicalName: row["canonical_name"]))
            }
            var playlists: [String: [String]] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT track_id, playlist_id FROM playlist_entry WHERE track_id \(wanted) ORDER BY playlist_id", arguments: [json]) {
                playlists[row["track_id"], default: []].append(row["playlist_id"])
            }
            var locations: [String: [TrackRecord.Location]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT * FROM media_location WHERE media_asset_id IN (SELECT media_asset_id FROM track WHERE id \(wanted)) ORDER BY is_primary DESC, id
                """, arguments: [json]) {
                locations[row["media_asset_id"], default: []].append(TrackRecord.Location(
                    id: row["id"], sourceID: row["source_id"], relativePath: row["relative_path"], managedPath: row["managed_path"],
                    lastKnownPath: row["last_known_path"], isPrimary: row["is_primary"], availability: row["availability"],
                    remote: RemoteItem(row)))
            }
            var records: [String: TrackRecord] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.*, a.original_file_name, a.format, a.codec, a.bitrate, a.sample_rate, a.bit_depth, a.channels, a.is_lossless, a.byte_size,
                  \(PredicateSQL.anyMotion) AS any_motion, \(PredicateSQL.userMotion) AS user_motion, \(PredicateSQL.lyricsKind) AS lyrics_kind,
                  (SELECT value FROM track_external_id WHERE owner_id = t.id AND provider = 'qqmusic') AS qq_mid,
                  r.hash AS artwork_hash, r.ext AS artwork_ext
                FROM track t JOIN media_asset a ON a.id = t.media_asset_id
                LEFT JOIN resource_link art ON art.owner_type = 'track' AND art.owner_id = t.id AND art.role = 'artwork'
                LEFT JOIN resource r ON r.hash = art.resource_hash
                WHERE t.id \(wanted)
                """, arguments: [json]) {
                let id: String = row["id"], assetID: String = row["media_asset_id"]
                func value(_ field: String) -> DatabaseValue? { EffectiveMetadata.choose(shown[id]?[field] ?? []) }
                func text(_ field: String) -> String { EffectiveMetadata.text(value(field)) ?? "" }
                records[id] = TrackRecord(
                    id: id, revision: row["updated_seq"], title: row["title"], artist: row["artist_display"], album: row["album_title"],
                    albumID: row["album_id"], albumArtist: row["album_artist_display"], description: text("description"),
                    genreTags: Self.genreTags(value("genreTags")), language: text("language"), labelOrCompany: text("labelOrCompany"),
                    releaseDate: row["release_date"], trackNumber: row["track_number"], discNumber: row["disc_number"],
                    durationMs: row["duration_ms"], availability: row["availability"], addedAt: row["added_at"], importedAt: row["imported_at"],
                    lyricsOffsetMs: row["lyrics_offset_ms"], qqMusicSongMid: row["qq_mid"],
                    metadataSource: EffectiveMetadata.text(value("metadataSource")), metadataFetchedAt: EffectiveMetadata.text(value("metadataFetchedAt")),
                    metadataConfidence: value("metadataConfidence").flatMap { Double.fromDatabaseValue($0) },
                    musicBrainzReleaseID: EffectiveMetadata.text(value("musicBrainzReleaseID")),
                    userFields: userFields[id] ?? [], credits: credits[id] ?? [], embedded: embedded[id] ?? [:], embeddedAt: embeddedAt[id],
                    lyrics: (row["lyrics_kind"] as String?).flatMap(LyricsKind.init), artworkHash: row["artwork_hash"], artworkExt: row["artwork_ext"],
                    hasMotion: row["any_motion"], motionIsUserSelected: row["user_motion"], assetID: assetID,
                    originalFileName: row["original_file_name"], segmentIndex: row["segment_index"], format: row["format"], codec: row["codec"],
                    bitrate: row["bitrate"], sampleRate: row["sample_rate"], bitDepth: row["bit_depth"], channels: row["channels"],
                    isLossless: row["is_lossless"], byteSize: row["byte_size"], locations: locations[assetID] ?? [], playlistIDs: playlists[id] ?? [],
                    stats: TrackStats())
            }
            for row in try Row.fetchAll(db, sql: "SELECT * FROM track_stats WHERE track_id \(wanted)", arguments: [json]) {
                records[row["track_id"]]?.stats = TrackStats(row: row)
            }
            return ids.compactMap { records[$0] }
        }
    }

    /// Changes whenever a song or a playlist does; listening does not count.
    public func contentRevision() throws -> Int64 {
        try pool.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT max(coalesce((SELECT max(updated_seq) FROM track), 0), coalesce((SELECT max(updated_seq) FROM playlist), 0),
                           coalesce((SELECT max(seq) FROM change_tombstone), 0), (SELECT tombstone_floor_seq FROM library))
                """) ?? 0
        }
    }

    public func libraryCounts() throws -> Snapshot<LibraryCounts> {
        try snapshot { db in
            var counts = LibraryCounts()
            for row in try Row.fetchAll(db, sql: """
                SELECT availability, count(*) AS n, sum(duration_ms) AS ms, sum(has_lyrics) AS lyrics, sum(has_artwork) AS artwork FROM track GROUP BY availability
                """) {
                counts.states[row["availability"]] = row["n"]
                counts.tracks += row["n"]
                counts.durationMs += row["ms"]
                counts.withLyrics += row["lyrics"]
                counts.withArtwork += row["artwork"]
            }
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM playlist) AS playlists, (SELECT count(DISTINCT source_id) FROM media_location) AS sources,
                  (SELECT count(*) FROM artist WHERE id IN (SELECT artist_id FROM track_artist)) AS artists,
                  (SELECT count(*) FROM album WHERE id IN (SELECT album_id FROM track)) AS albums
                """)!
            counts.playlists = row["playlists"]
            counts.sources = row["sources"]
            counts.artists = row["artists"]
            counts.albums = row["albums"]
            return counts
        }
    }

    /// Every playlist by name, or these in the order asked.
    public func playlistRecords(_ ids: [String]? = nil) throws -> Snapshot<[PlaylistRecord]> {
        try snapshot { db in
            let records = try Row.fetchAll(db, sql: """
                SELECT p.*, count(t.id) AS n, coalesce(sum(t.duration_ms), 0) AS ms,
                  (SELECT resource_hash FROM resource_link WHERE owner_type = 'playlist' AND owner_id = p.id AND role = 'playlist.' || p.artwork_mode) AS hash
                FROM playlist p LEFT JOIN playlist_entry e ON e.playlist_id = p.id LEFT JOIN track t ON t.id = e.track_id
                WHERE ?1 IS NULL OR p.id IN (SELECT value FROM json_each(?1)) GROUP BY p.id ORDER BY p.name COLLATE NOCASE, p.id
                """, arguments: [ids.map(EffectiveMetadata.jsonArray)]).map { row -> PlaylistRecord in
                let hash: String? = row["hash"]
                let ext = try hash.flatMap { try String.fetchOne(db, sql: "SELECT ext FROM resource WHERE hash = ?", arguments: [$0]) }
                return PlaylistRecord(id: row["id"], revision: row["updated_seq"], name: row["name"], description: row["description"], createdAt: row["created_at"],
                                      updatedAt: row["updated_at"], trackCount: row["n"], durationMs: row["ms"], artworkMode: row["artwork_mode"], artworkHash: hash, artworkExt: ext)
            }
            guard let ids else { return records }
            let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
            return ids.compactMap { byID[$0] }
        }
    }

    /// A playlist's members in its own order, as its page shows it.
    public func playlistTrackIDs(_ id: String) throws -> [String] {
        try pool.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
            return try Self.isCustomReversed(db, .playlist(id)) ? ids.reversed() : ids
        }
    }

    /// Makes these songs the playlist's members, in this order: missing ones
    /// join by hand, the others leave as if removed by hand.
    @discardableResult
    public func replacePlaylistTracks(_ id: String, with trackIDs: [String]) async throws -> LibraryChangeBatch? {
        var seen: Set<String> = []
        let wanted = trackIDs.filter { seen.insert($0).inserted }
        return try await perform { [seen] db, context in
            try Self.requireEditable(db, playlist: id)
            let current = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
            try self.removeEntries(db, playlist: id, trackIDs: current.filter { !seen.contains($0) }, context: &context)
            let outcome = try self.insertEntries(db, playlist: id, trackIDs: wanted, at: nil, promotingExisting: false, context: &context)
            if outcome.elsewhere > 0 { throw CommandError.invalid("\(outcome.elsewhere) songs are not on the server of \(id)") }
            let members = try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ? ORDER BY position", arguments: [id])
            let known = Set(members), kept = wanted.filter(known.contains)
            let ordered = try Self.isCustomReversed(db, .playlist(id)) ? kept.reversed() : kept
            guard ordered != members else { return }
            try self.playlistEdited(db, id)
            for (position, track) in ordered.enumerated() {
                try db.execute(sql: "UPDATE playlist_entry SET position = ? WHERE playlist_id = ? AND track_id = ?", arguments: [position, id, track])
            }
            context.batch.playlistEntries.insert(id)
        }
    }
}
