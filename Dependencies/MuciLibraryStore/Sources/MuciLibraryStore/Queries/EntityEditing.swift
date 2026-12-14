import Foundation
import GRDB

/// What the artist editor shows (v1 `ArtistInfoEditSheet`).
public struct ArtistEditFields: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var genreTags: [String]
    public var region: String
    public var foreignName: String
    public var qqMusicSingerMid: String?
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var artwork: ArtworkFile?
}

/// What the album editor shows (v1 `AlbumInfoEditSheet`).
public struct AlbumEditFields: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var description: String
    public var releaseYear: Int?
    /// "yyyy-MM-dd" as stored.
    public var releaseDate: String?
    public var albumType: String
    public var genreTags: [String]
    public var language: String
    public var labelOrCompany: String
    public var qqMusicAlbumMid: String?
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var artwork: ArtworkFile?
    /// What the album shows without its own artwork (a track's, as the
    /// album list and header pick it); nil when `artwork` is set.
    public var fallbackArtwork: ArtworkFile?
    /// The user's "专辑内响度统一" choice; nil follows the automatic judgement.
    public var loudnessUnified: Bool?
    public var trackIDs: [String]
}

/// One album as the catalog track order lookup reads it (v1
/// `AlbumTrackOrderingService.AlbumCandidate`).
public struct AlbumOrderingInput: Sendable, Equatable {
    public struct Track: Sendable, Equatable {
        public var id: String
        public var title: String
        public var durationMs: Int64
        public var qqMusicSongMid: String?
        public var albumArtist: String?
        public var artist: String
        public var compilation: Bool
        /// The file's own tags, before any edit.
        public var embeddedTitle: String?
        public var embeddedAlbum: String?
        public var embeddedAlbumArtist: String?
        public var embeddedArtist: String?
        /// The user's edited title, if any.
        public var userTitle: String?
    }

    public var albumID: String
    public var key: String
    public var title: String
    public var artist: String
    public var albumType: String
    public var qqMusicAlbumMid: String?
    /// Its songs are parts of one disc image, which has the order already.
    public var isDiscImage = false
    /// The album's saved custom order, when it has one.
    public var customOrder: [String]?
    public var sortKey: String?
    public var catalogNumbers: [String: Int]
    public var tracks: [Track]
}

extension LibraryStore {
    public func artistEditFields(_ id: String) throws -> ArtistEditFields? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT display_name FROM artist WHERE id = ?", arguments: [id]) else { return nil }
            let fields = try Self.entryFields(db, type: "artist", id: id, fields: [
                "description", "genreTags", "region", "foreignName", "metadataSource", "metadataFetchedAt", "metadataConfidence"])
            func text(_ field: String) -> String { EffectiveMetadata.text(fields[field]) ?? "" }
            return ArtistEditFields(
                id: id, name: row["display_name"], description: text("description"), genreTags: Self.genreTags(fields["genreTags"]),
                region: text("region"), foreignName: text("foreignName"),
                qqMusicSingerMid: try Self.externalID(db, type: "artist", id: id),
                metadataSource: EffectiveMetadata.text(fields["metadataSource"]),
                metadataFetchedAt: EffectiveMetadata.text(fields["metadataFetchedAt"]),
                metadataConfidence: fields["metadataConfidence"].flatMap { Double.fromDatabaseValue($0) },
                artwork: try self.linkedArtwork(db, type: "artist", id: id))
        }
    }

    public func albumEditFields(_ id: String) throws -> AlbumEditFields? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT display_title, artist_display, year, loudness_unified FROM album WHERE id = ?",
                                             arguments: [id]) else { return nil }
            let fields = try Self.entryFields(db, type: "album", id: id, fields: [
                "description", "releaseYear", "releaseDate", "albumType", "genreTags", "language", "labelOrCompany",
                "metadataSource", "metadataFetchedAt", "metadataConfidence"])
            func text(_ field: String) -> String { EffectiveMetadata.text(fields[field]) ?? "" }
            let releaseDate = EffectiveMetadata.text(fields["releaseDate"]).flatMap { $0.isEmpty ? nil : $0 }
            let artwork = try self.linkedArtwork(db, type: "album", id: id)
            return AlbumEditFields(
                id: id, title: row["display_title"], artist: row["artist_display"], description: text("description"),
                releaseYear: EffectiveMetadata.integer(fields["releaseYear"]).map(Int.init) ?? row["year"],
                releaseDate: releaseDate, albumType: text("albumType"), genreTags: Self.genreTags(fields["genreTags"]),
                language: text("language"), labelOrCompany: text("labelOrCompany"),
                qqMusicAlbumMid: try Self.externalID(db, type: "album", id: id),
                metadataSource: EffectiveMetadata.text(fields["metadataSource"]),
                metadataFetchedAt: EffectiveMetadata.text(fields["metadataFetchedAt"]),
                metadataConfidence: fields["metadataConfidence"].flatMap { Double.fromDatabaseValue($0) },
                artwork: artwork,
                fallbackArtwork: artwork != nil ? nil
                    : try Self.trackArtwork(db, albumIDs: [id])[id].flatMap { try self.artworkFile(db, hash: $0) },
                loudnessUnified: row["loudness_unified"],
                trackIDs: try String.fetchAll(db, sql: "SELECT id FROM track WHERE album_id = ? ORDER BY disc_number, track_number, title_sort",
                                              arguments: [id]))
        }
    }

    public func albumOrderingInput(_ albumID: String) throws -> AlbumOrderingInput? {
        try pool.read { db in
            guard let album = try Row.fetchOne(db, sql: "SELECT canonical_key, display_title, artist_display FROM album WHERE id = ?",
                                               arguments: [albumID]) else { return nil }
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.duration_ms, t.artist_display, t.album_artist_display,
                       (SELECT value FROM track_external_id WHERE owner_id = t.id AND provider = 'qqmusic') AS mid
                FROM track t WHERE t.album_id = ? ORDER BY t.disc_number, t.track_number, t.title_sort
                """, arguments: [albumID])
            let ids = rows.map { $0["id"] as String }
            let candidates = try EffectiveMetadata.candidates(db, type: "track", ids: ids, fields: ["compilation"])
            var embedded: [String: [String: String]] = [:]
            var userTitles: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT entity_id, field, value, origin, selected_by FROM metadata_value
                WHERE entity_type = 'track' AND entity_id IN (SELECT value FROM json_each(?))
                  AND field IN ('title', 'album', 'albumArtist', 'artist')
                  AND (origin = 'embedded' OR (selected_by = 'user' AND field = 'title'))
                """, arguments: [EffectiveMetadata.jsonArray(ids)]) {
                guard let value = EffectiveMetadata.text(row["value"]) else { continue }
                let id: String = row["entity_id"]
                if row["selected_by"] as String == "user" {
                    userTitles[id] = value
                } else {
                    embedded[id, default: [:]][row["field"]] = value
                }
            }
            let tracks = rows.map { row -> AlbumOrderingInput.Track in
                let id: String = row["id"]
                return AlbumOrderingInput.Track(
                    id: id, title: row["title"], durationMs: row["duration_ms"], qqMusicSongMid: row["mid"],
                    albumArtist: row["album_artist_display"], artist: row["artist_display"],
                    compilation: EffectiveMetadata.flag(EffectiveMetadata.choose(candidates[id]?["compilation"] ?? [])) == true,
                    embeddedTitle: embedded[id]?["title"], embeddedAlbum: embedded[id]?["album"],
                    embeddedAlbumArtist: embedded[id]?["albumArtist"], embeddedArtist: embedded[id]?["artist"],
                    userTitle: userTitles[id])
            }
            let scope = OrderScope.album(albumID)
            let positions = try String.fetchAll(db, sql: """
                SELECT item_id FROM collection_custom_position WHERE scope_type = ? AND scope_id = ? ORDER BY position
                """, arguments: [scope.type, scope.id])
            var numbers: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT track_id, number FROM album_track_number WHERE album_id = ?", arguments: [albumID]) {
                numbers[row["track_id"]] = row["number"]
            }
            let fields = try Self.entryFields(db, type: "album", id: albumID, fields: ["albumType"])
            let wholeFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM track WHERE album_id = ? AND segment_start IS NULL", arguments: [albumID]) ?? 0
            return AlbumOrderingInput(
                albumID: albumID, key: album["canonical_key"], title: album["display_title"], artist: album["artist_display"],
                albumType: EffectiveMetadata.text(fields["albumType"]) ?? "",
                qqMusicAlbumMid: try Self.externalID(db, type: "album", id: albumID),
                isDiscImage: wholeFiles == 0, customOrder: positions.isEmpty ? nil : positions,
                sortKey: try String.fetchOne(db, sql: "SELECT sort_key FROM collection_order WHERE scope_type = ? AND scope_id = ?",
                                             arguments: [scope.type, scope.id]),
                catalogNumbers: numbers, tracks: tracks)
        }
    }

    private static func externalID(_ db: Database, type: String, id: String, provider: String = "qqmusic") throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM entity_external_id WHERE owner_type = ? AND owner_id = ? AND provider = ?",
                            arguments: [type, id, provider])
    }

    /// The entity's own artwork (not a track's it falls back to).
    private func linkedArtwork(_ db: Database, type: String, id: String) throws -> ArtworkFile? {
        try String.fetchOne(db, sql: """
            SELECT resource_hash FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork' AND resource_hash IS NOT NULL
            """, arguments: [type, id]).flatMap { try artworkFile(db, hash: $0) }
    }
}
