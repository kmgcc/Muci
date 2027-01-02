import Foundation
import GRDB

/// Work still open in a backlog that comes from a query (design §18):
/// a job row exists only for a target that failed or is running.
public struct Backlog<Item: Sendable>: Sendable {
    /// The next items, best first.
    public var items: [Item]
    public var completed: Int
    public var remaining: Int
    public var failed: Int

    public init(items: [Item] = [], completed: Int = 0, remaining: Int = 0, failed: Int = 0) {
        self.items = items
        self.completed = completed
        self.remaining = remaining
        self.failed = failed
    }
}

/// The artwork an automatic cover would replace.
public struct CurrentArtwork: Sendable, Equatable {
    public var hash: String
    public var width: Int?
    public var height: Int?
    public var userSelected: Bool

    /// Smaller side in pixels; nil when the image could not be measured.
    public var minimumSide: Int? { width.flatMap { width in height.map { min(width, $0) } } }
}

/// One track as network lookups ask about it, and what it lacks.
public struct EnrichmentTrack: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String?
    public var albumID: String?
    public var durationMs: Int64
    public var credits: [ArtistCredit]
    public var genreTags: [String]
    public var releaseDate: String?
    public var qqMusicSongMid: String?
    /// The catalog album this album was matched to.
    public var appleAlbumID: String?
    /// Tracks of one CUE or SACD program: names its album beyond doubt.
    public var programScope: String?
    public var artwork: CurrentArtwork?
    /// The user removed the cover: none is looked up.
    public var artworkCleared: Bool
    public var hasLyrics: Bool
    /// The user removed the lyrics: none are looked up.
    public var lyricsCleared: Bool
    /// Text fields with no value and no user decision.
    public var missing: Set<MetadataField>
    /// Names the song a lookup was for; a changed song is looked up again.
    public var scanKey: String
    /// `scanKey` of the finished catalog scan.
    public var scanned: String?

    public var isScanned: Bool { scanned == scanKey }
}

/// The motion artwork a track shows: its own choice or music video, else
/// its album's.
public struct EnrichmentMotion: Sendable, Equatable {
    public struct Asset: Sendable, Equatable {
        public var variant: String
        public var hash: String
        public var url: URL
        public var width: Int?
        public var height: Int?
        /// Length of the whole video.
        public var durationMs: Int64?
        public var loopStartMs: Int64?
        public var loopDurationMs: Int64?
        public var provenance: RecordedSource
    }

    public var albumID: String?
    public var durationMs: Int64
    public var track: [Asset]
    public var album: [Asset]
    /// The user decided for the track or the album; with no asset: "none".
    public var isTrackChosen: Bool
    public var isAlbumChosen: Bool
}

public struct EnrichmentEntity: Sendable, Equatable, Identifiable {
    public var target: JobTarget
    public var name: String
    /// Albums: the album's artist as shown.
    public var artist: String
    public var externalID: String?
    public var artwork: CurrentArtwork?
    public var artworkCleared: Bool
    public var missing: Set<MetadataField>
    /// Tracks to try for a cover when the entity itself gives none.
    public var trackIDs: [String]

    public var id: String { target.id }
}

extension MetadataField {
    public static let region: MetadataField = "region"
    public static let foreignName: MetadataField = "foreignName"
    public static let albumType: MetadataField = "albumType"
    public static let metadataFetchedAt: MetadataField = "metadataFetchedAt"
    public static let metadataConfidence: MetadataField = "metadataConfidence"
}

/// What a lookup found, ready to write: only gaps are filled.
public struct EnrichmentValues: Sendable {
    public var values: [MetadataField: FieldValue]
    /// Per provider: the matched ID, kept only when there is none.
    public var externalIDs: [String: String]
    public var source: ValueSource

    public init(values: [MetadataField: FieldValue], externalIDs: [String: String] = [:], source: ValueSource) {
        self.values = values
        self.externalIDs = externalIDs
        self.source = source
    }
}

public enum EnrichmentOutcome: Sendable, Equatable {
    case written
    /// Nothing was missing any more, or the user decided meanwhile.
    case unneeded
    /// Another song now: the lookup was for an older title, artist or album.
    case stale
}

extension LibraryStore {
    static let trackGapFields: [MetadataField] = [.album, .description, .genreTags, .language, .labelOrCompany, .releaseDate]
    static let artistGapFields: [MetadataField] = [.description, .genreTags, .region, .foreignName]
    static let albumGapFields: [MetadataField] = [.description, .releaseYear, .releaseDate, .albumType, .genreTags, .language, .labelOrCompany]

    static let scanKeySQL = "t.title || char(31) || t.artist_display || char(31) || t.album_title || char(31) || coalesce(t.album_artist_display, '')"

    // MARK: Targets

    public func enrichmentTrack(_ id: String) throws -> EnrichmentTrack? { try enrichmentTracks([id]).first }

    /// In the order asked; missing tracks are left out.
    public func enrichmentTracks(_ ids: [String]) throws -> [EnrichmentTrack] {
        guard !ids.isEmpty else { return [] }
        return try pool.read { db in
            let list = EffectiveMetadata.jsonArray(ids)
            let candidates = try EffectiveMetadata.candidates(db, type: "track", ids: ids, fields: Set(Self.trackGapFields.map(\.rawValue)))
            var credits: [String: [ArtistCredit]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT ta.track_id, ta.artist_id, ta.role, ar.display_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id IN (SELECT value FROM json_each(?)) ORDER BY ta.track_id, ta.role != 'primary', ta.role, ta.position
                """, arguments: [list]) {
                credits[row["track_id"], default: []].append(ArtistCredit(artistID: row["artist_id"], name: row["display_name"], role: row["role"]))
            }
            var lyrics: [String: (has: Bool, cleared: Bool)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT owner_id, max(resource_hash IS NOT NULL) AS has, max(resource_hash IS NULL AND selected_by = 'user') AS cleared
                FROM resource_link WHERE owner_type = 'track' AND owner_id IN (SELECT value FROM json_each(?)) AND role LIKE 'lyrics.%' GROUP BY owner_id
                """, arguments: [list]) {
                lyrics[row["owner_id"]] = (row["has"], row["cleared"])
            }
            let artwork = try Self.currentArtwork(db, type: "track", ids: list)
            var found: [String: EnrichmentTrack] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.*, \(Self.scanKeySQL) AS scan, e.scan_key AS scanned,
                  (SELECT value FROM track_external_id x WHERE x.owner_id = t.id AND x.provider = 'qqmusic') AS mid,
                  (SELECT value FROM entity_external_id x WHERE x.owner_type = 'album' AND x.owner_id = t.album_id AND x.provider = 'appleMusic') AS apple
                FROM track t LEFT JOIN enrichment_record e ON e.query_key = 'track:' || t.id
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [list]) {
                let id: String = row["id"]
                let segmentStart: Int64? = row["segment_start"]
                let album: String = row["album_title"]
                found[id] = EnrichmentTrack(
                    id: id, title: row["title"], artist: row["artist_display"], album: album,
                    albumArtist: row["album_artist_display"], albumID: row["album_id"], durationMs: row["duration_ms"],
                    credits: credits[id] ?? [],
                    genreTags: Self.genreTags(EffectiveMetadata.choose(candidates[id]?["genreTags"] ?? [])),
                    releaseDate: row["release_date"], qqMusicSongMid: row["mid"], appleAlbumID: row["apple"],
                    programScope: segmentStart == nil ? nil : "program:\(row["media_asset_id"] as String)",
                    artwork: artwork[id]?.current, artworkCleared: artwork[id]?.cleared ?? false,
                    hasLyrics: lyrics[id]?.has ?? false, lyricsCleared: lyrics[id]?.cleared ?? false,
                    missing: Self.gaps(Self.trackGapFields, candidates[id] ?? [:], album: album),
                    scanKey: row["scan"], scanned: row["scanned"])
            }
            return ids.compactMap { found[$0] }
        }
    }

    public func enrichmentMotion(_ trackID: String) throws -> EnrichmentMotion? {
        try pool.read { db in
            guard let track = try Row.fetchOne(db, sql: "SELECT album_id, duration_ms FROM track WHERE id = ?", arguments: [trackID]) else { return nil }
            var motion = EnrichmentMotion(albumID: track["album_id"], durationMs: track["duration_ms"], track: [], album: [],
                                          isTrackChosen: false, isAlbumChosen: false)
            for row in try Row.fetchAll(db, sql: """
                SELECT l.*, m.ext, m.width, m.height, m.duration_ms FROM motion_link l LEFT JOIN motion_artwork m ON m.hash = l.motion_hash
                WHERE (l.owner_type = 'track' AND l.owner_id = ?) OR (l.owner_type = 'album' AND l.owner_id = ?) ORDER BY l.variant
                """, arguments: [trackID, motion.albumID]) {
                let isTrack = (row["owner_type"] as String) == "track"
                let source = RecordedSource(row: row)
                if source.userSelected { if isTrack { motion.isTrackChosen = true } else { motion.isAlbumChosen = true } }
                guard let hash: String = row["motion_hash"], let ext: String = row["ext"] else { continue }
                let asset = EnrichmentMotion.Asset(
                    variant: row["variant"], hash: hash, url: self.motion.url(hash: hash, ext: ext), width: row["width"], height: row["height"],
                    durationMs: row["duration_ms"], loopStartMs: row["loop_start_ms"], loopDurationMs: row["loop_duration_ms"], provenance: source)
                if isTrack { motion.track.append(asset) } else { motion.album.append(asset) }
            }
            return motion
        }
    }

    public func enrichmentEntity(_ target: JobTarget) throws -> EnrichmentEntity? {
        try pool.read { db in
            let isAlbum = target.type == "album"
            guard isAlbum || target.type == "artist" else { return nil }
            guard let row = try Row.fetchOne(db, sql: isAlbum
                ? "SELECT display_title AS name, artist_display AS artist FROM album WHERE id = ?"
                : "SELECT display_name AS name, '' AS artist FROM artist WHERE id = ?", arguments: [target.id]) else { return nil }
            let fields = isAlbum ? Self.albumGapFields : Self.artistGapFields
            let candidates = try EffectiveMetadata.candidates(db, type: target.type, ids: [target.id], fields: Set(fields.map(\.rawValue)))[target.id] ?? [:]
            var missing = Self.gaps(fields, candidates, album: nil)
            // Either date form tells the year.
            if isAlbum, !(missing.contains(.releaseYear) && missing.contains(.releaseDate)) { missing.subtract([.releaseYear, .releaseDate]) }
            let artwork = try Self.currentArtwork(db, type: target.type, ids: EffectiveMetadata.jsonArray([target.id]))[target.id]
            let tracks = try String.fetchAll(db, sql: isAlbum
                ? "SELECT id FROM track WHERE album_id = ? ORDER BY disc_number, track_number, title_sort LIMIT 5"
                : "SELECT track_id FROM track_artist WHERE artist_id = ? ORDER BY role != 'primary', track_id LIMIT 5", arguments: [target.id])
            return EnrichmentEntity(
                target: target, name: row["name"], artist: row["artist"],
                externalID: try String.fetchOne(db, sql: "SELECT value FROM entity_external_id WHERE owner_type = ? AND owner_id = ? AND provider = 'qqmusic'",
                                                arguments: [target.type, target.id]),
                artwork: artwork?.current, artworkCleared: artwork?.cleared ?? false, missing: missing, trackIDs: tracks)
        }
    }

    /// Albums and artists of these tracks with gaps an import may fill.
    public func enrichmentEntities(ofTracks ids: [String]) throws -> [JobTarget] {
        try pool.read { db in
            let list = EffectiveMetadata.jsonArray(ids)
            let albums = try String.fetchAll(db, sql: """
                SELECT DISTINCT t.album_id FROM track t JOIN album a ON a.id = t.album_id WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [list])
            let artists = try Row.fetchAll(db, sql: """
                SELECT DISTINCT ar.id, ar.canonical_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id IN (SELECT value FROM json_each(?))
                """, arguments: [list])
                .filter { $0["canonical_name"] as String != LibraryText.normalizeArtist(nil) }
                .map { $0["id"] as String }
            return albums.map(JobTarget.album) + artists.map(JobTarget.artist)
        }
    }

    private static func gaps(_ fields: [MetadataField], _ candidates: [String: [EffectiveMetadata.Candidate]], album: String?) -> Set<MetadataField> {
        Set(fields.filter { field in
            let rows = candidates[field.rawValue] ?? []
            // A field the user emptied stays empty.
            if rows.contains(where: { $0.selectedBy == "user" }) { return false }
            if field == .album, let album { return LibraryText.canonicalAlbumTitle(album) == LibraryText.unknownAlbum }
            guard let value = EffectiveMetadata.choose(rows) else { return true }
            return field == .genreTags && genreTags(value).isEmpty
        })
    }

    private static func currentArtwork(_ db: Database, type: String, ids: String) throws -> [String: (current: CurrentArtwork?, cleared: Bool)] {
        var result: [String: (current: CurrentArtwork?, cleared: Bool)] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT rl.owner_id, rl.resource_hash, rl.selected_by, r.width, r.height FROM resource_link rl LEFT JOIN resource r ON r.hash = rl.resource_hash
            WHERE rl.owner_type = ? AND rl.owner_id IN (SELECT value FROM json_each(?)) AND rl.role = 'artwork'
            """, arguments: [type, ids]) {
            let byUser = (row["selected_by"] as String) == "user"
            result[row["owner_id"]] = (row["resource_hash"] as String?).map {
                (CurrentArtwork(hash: $0, width: row["width"], height: row["height"], userSelected: byUser), false)
            } ?? (nil, byUser)
        }
        return result
    }

    // MARK: Backlog

    /// Tracks whose catalog details were never looked up, or were for an
    /// older title, the ones the user plays most first.
    public func enrichmentBacklog(limit: Int, now: Int64 = LibraryStore.nowMs()) throws -> Backlog<String> {
        try pool.read { db in
            let open = """
                FROM track t LEFT JOIN enrichment_record e ON e.query_key = 'track:' || t.id
                LEFT JOIN background_job j ON j.kind = 'enrich.catalog' AND j.target_type = 'track' AND j.target_id = t.id AND j.state IN ('queued', 'running', 'failed')
                """
            let pending = "(e.scan_key IS NULL OR e.scan_key != \(Self.scanKeySQL))"
            let counts = try Row.fetchOne(db, sql: """
                SELECT count(*) AS total, coalesce(sum(\(pending)), 0) AS pending, coalesce(sum(\(pending) AND (j.state = 'failed' OR j.attempts > 0)), 0) AS failed \(open)
                """)!
            let items = try String.fetchAll(db, sql: """
                SELECT t.id \(open) LEFT JOIN track_stats s ON s.track_id = t.id
                WHERE \(pending) AND (j.id IS NULL OR (j.state = 'queued' AND coalesce(j.next_attempt_at, 0) <= ?)
                  OR (j.state = 'failed' AND j.payload IS NOT \(Self.scanKeySQL)))
                ORDER BY coalesce(j.priority, 0) DESC, coalesce(s.preference_score, 0) DESC, t.id LIMIT ?
                """, arguments: [now, limit])
            let total: Int = counts["total"], waiting: Int = counts["pending"], failed: Int = counts["failed"]
            return Backlog(items: items, completed: total - waiting, remaining: waiting - failed, failed: failed)
        }
    }

    /// Other tracks of this one's album still waiting: one album is worked
    /// at a time, so its motion artwork is looked up once.
    public func enrichmentSiblings(of id: String, limit: Int) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM track t LEFT JOIN enrichment_record e ON e.query_key = 'track:' || t.id
                WHERE t.album_id = (SELECT album_id FROM track WHERE id = ?1) AND t.id != ?1
                  AND (e.scan_key IS NULL OR e.scan_key != \(Self.scanKeySQL))
                  AND NOT EXISTS (SELECT 1 FROM background_job j WHERE j.kind = 'enrich.catalog' AND j.target_type = 'track' AND j.target_id = t.id
                                  AND j.state IN ('queued', 'running', 'failed'))
                ORDER BY t.disc_number, t.track_number, t.id LIMIT ?2
                """, arguments: [id, limit])
        }
    }

    /// The catalog scan of this track is finished, found or not.
    public func markEnrichmentScanned(_ id: String, scanKey: String, now: Int64 = LibraryStore.nowMs()) throws {
        try pool.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM track WHERE id = ?", arguments: [id]) == true else { return }
            try db.execute(sql: """
                INSERT INTO enrichment_record (query_key, entity_type, payload, fetched_at, scan_key) VALUES (?, 'track', '{}', ?, ?)
                ON CONFLICT(query_key) DO UPDATE SET scan_key = excluded.scan_key
                """, arguments: ["track:\(id)", now, scanKey])
        }
    }

    /// Looks these tracks (nil: all) up again.
    public func clearEnrichmentScans(_ ids: [String]? = nil) throws {
        try pool.write { db in
            if let ids {
                try db.execute(sql: "UPDATE enrichment_record SET scan_key = NULL WHERE query_key IN (SELECT 'track:' || value FROM json_each(?))",
                               arguments: [EffectiveMetadata.jsonArray(ids)])
            } else {
                try db.execute(sql: "UPDATE enrichment_record SET scan_key = NULL WHERE scan_key IS NOT NULL")
            }
        }
    }

    // MARK: Records (provider snapshots, kept as the App wrote them)

    public func enrichmentRecord(_ key: String) throws -> (payload: String, fetchedAt: Int64?)? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT payload, fetched_at FROM enrichment_record WHERE query_key = ? AND payload != '{}'", arguments: [key])
                .map { ($0["payload"], $0["fetched_at"]) }
        }
    }

    /// Records describe what providers said, not the library: saving one
    /// does not advance `change_seq`.
    public func saveEnrichmentRecord(_ key: String, payload: String, fetchedAt: Int64 = LibraryStore.nowMs()) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO enrichment_record (query_key, entity_type, payload, fetched_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(query_key) DO UPDATE SET payload = excluded.payload, fetched_at = excluded.fetched_at WHERE payload != excluded.payload
                """, arguments: [key, String(key.prefix { $0 != ":" }), payload, fetchedAt])
        }
    }

    public func enrichmentRecords(offset: Int, limit: Int) throws -> (payloads: [String], nextOffset: Int?) {
        try pool.read { db in
            let rows = try String.fetchAll(db, sql: "SELECT payload FROM enrichment_record WHERE payload != '{}' ORDER BY query_key LIMIT ? OFFSET ?",
                                           arguments: [limit + 1, offset])
            return (Array(rows.prefix(limit)), rows.count > limit ? offset + limit : nil)
        }
    }

    // MARK: Writing results

    /// Fills the gaps a lookup for `scanKey` can fill. Everything is
    /// compared inside the transaction, so a field the user wrote while the
    /// network was busy stays.
    @discardableResult
    public func fillTrackMetadata(_ id: String, _ found: EnrichmentValues, scanKey: String) async throws -> EnrichmentOutcome {
        try await fill(.track(id), found, gaps: Self.trackGapFields, scanKey: scanKey)
    }

    @discardableResult
    public func fillEntityMetadata(_ target: JobTarget, _ found: EnrichmentValues) async throws -> EnrichmentOutcome {
        try await fill(target, found, gaps: target.type == "album" ? Self.albumGapFields : Self.artistGapFields, scanKey: nil)
    }

    private func fill(_ target: JobTarget, _ found: EnrichmentValues, gaps fields: [MetadataField], scanKey: String?) async throws -> EnrichmentOutcome {
        let outcome = ResultBox<EnrichmentOutcome>(.unneeded)
        _ = try await perform(now: found.source.recordedAt) { db, context in
            let (type, id) = (target.type, target.id)
            if let scanKey {
                guard let current = try String.fetchOne(db, sql: "SELECT \(Self.scanKeySQL) FROM track t WHERE id = ?", arguments: [id]), current == scanKey
                else { outcome.value = .stale; return }
            } else if try Bool.fetchOne(db, sql: "SELECT 1 FROM \(type) WHERE id = ?", arguments: [id]) != true {
                outcome.value = .stale
                return
            }
            let rows = try EffectiveMetadata.candidates(db, type: type, ids: [id], fields: Set(fields.map(\.rawValue)))[id] ?? [:]
            let album = type == "track" ? try String.fetchOne(db, sql: "SELECT album_title FROM track WHERE id = ?", arguments: [id]) : nil
            let missing = Self.gaps(fields, rows, album: album)
            var touched: Set<String> = []
            for (field, value) in found.values where missing.contains(field) {
                // An unknown-album tag counts as a gap; it gives way to the found title.
                if field == .album {
                    try db.execute(sql: "DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = 'album' AND selected_by = 'auto'",
                                   arguments: [id])
                }
                if try self.putMetadata(db, type: type, id: id, field: field.rawValue, value: value, source: found.source) { touched.insert(field.rawValue) }
            }
            var changed = !touched.isEmpty
            let table = type == "track" ? "track_external_id" : "entity_external_id"
            for (provider, value) in found.externalIDs where !value.isEmpty {
                try db.execute(sql: type == "track"
                    ? "INSERT OR IGNORE INTO \(table) (owner_id, provider, value) VALUES (?, ?, ?)"
                    : "INSERT OR IGNORE INTO \(table) (owner_type, owner_id, provider, value) VALUES ('\(type)', ?, ?, ?)",
                    arguments: [id, provider, value])
                changed = changed || db.changesCount > 0
            }
            guard changed else { return }
            // Where the values came from, as the editors show it.
            if !touched.isEmpty {
                let stamp: [MetadataField: FieldValue?] = [
                    .metadataSource: .text(found.source.provider),
                    .metadataFetchedAt: .text(Self.iso(found.source.recordedAt)),
                    .metadataConfidence: found.source.confidence.map(FieldValue.real)]
                for (field, value) in stamp {
                    _ = try self.putMetadata(db, type: type, id: id, field: field.rawValue, value: value, source: found.source)
                }
            }
            outcome.value = .written
            switch type {
            case "track":
                context.trackUpdated(id, [.sources])
                try self.applyTrackFields(db, ids: [id], touched: touched, context: &context)
            case "album":
                try self.applyAlbumFields(db, ids: [id], context: &context)
            default:
                try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
                context.batch.artists.insert(id)
            }
        }
        return outcome.value
    }

    /// Lyrics for a track that has none and whose lyrics the user did not remove.
    /// `replacingEarlier`: also in place of any that were found automatically, by the same provider or another.
    @discardableResult
    public func fillLyrics(_ id: String, format: LyricsFormat, text: String, source: ValueSource, scanKey: String? = nil,
                           replacingEarlier: Bool = false) async throws -> EnrichmentOutcome {
        let outcome = ResultBox<EnrichmentOutcome>(.unneeded)
        _ = try await perform { db, context in
            if let scanKey, try String.fetchOne(db, sql: "SELECT \(Self.scanKeySQL) FROM track t WHERE id = ?", arguments: [id]) != scanKey {
                outcome.value = .stale
                return
            }
            let links = try Row.fetchAll(db, sql: "SELECT role, origin, selected_by, provider, resource_hash FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%'",
                                         arguments: [id])
            if !links.isEmpty {
                let hash = HashFileArea.sha256(Data(text.utf8))
                guard replacingEarlier, links.allSatisfy({ $0["selected_by"] == "auto" && $0["origin"] == "network" }),
                      links.count > 1 || links[0]["provider"] != source.provider || links[0]["resource_hash"] != hash else { return }
                for role in links.map({ $0["role"] as String }) where role != format.role {
                    try db.execute(sql: "DELETE FROM resource_link WHERE owner_type = 'track' AND owner_id = ? AND role = ?", arguments: [id, role])
                }
            }
            try self.putLyrics(db, id, format: format, text: text, source: source, context: &context)
            outcome.value = .written
        }
        return outcome.value
    }

    /// A found cover: for an owner without one, or in place of an automatic
    /// one with fewer pixels (v1: an online cover never downgrades).
    /// `orSameSize`: also one as large, when the old one is known to be poor.
    @discardableResult
    public func fillArtwork(_ owner: ResourceOwner, hash: String, source: ValueSource, scanKey: String? = nil, orSameSize: Bool = false) async throws -> EnrichmentOutcome {
        let outcome = ResultBox<EnrichmentOutcome>(.unneeded)
        _ = try await perform { db, context in
            if let scanKey, try String.fetchOne(db, sql: "SELECT \(Self.scanKeySQL) FROM track t WHERE id = ?", arguments: [owner.id]) != scanKey {
                outcome.value = .stale
                return
            }
            let state = try Self.currentArtwork(db, type: owner.type, ids: EffectiveMetadata.jsonArray([owner.id]))[owner.id]
            if state?.cleared == true || state?.current?.userSelected == true { return }
            if let current = state?.current {
                guard current.hash != hash, let old = current.minimumSide,
                      let found = try Row.fetchOne(db, sql: "SELECT width, height FROM resource WHERE hash = ?", arguments: [hash]),
                      let width: Int = found["width"], let height: Int = found["height"], min(width, height) + (orSameSize ? 1 : 0) > old else { return }
            }
            try self.putArtwork(db, owner, hash: hash, source: source, context: &context)
            outcome.value = .written
        }
        return outcome.value
    }

    static func iso(_ ms: Int64) -> String { Date(timeIntervalSince1970: Double(ms) / 1000).formatted(.iso8601) }
}

/// Carries a value out of a transaction body.
final class ResultBox<Value: Sendable>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
