import Foundation
import GRDB

/// What the track editor shows: every editable field
/// at its effective value, the track's own artwork and lyrics, and the
/// album's description the editor offers when the track has none.
public struct TrackEditFields: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String?
    public var description: String
    public var genreTags: [String]
    public var language: String
    public var labelOrCompany: String
    /// "yyyy-MM-dd", or the year alone.
    public var releaseDate: String?
    public var trackNumber: Int64?
    public var discNumber: Int64?
    public var lyricsOffsetMs: Int64
    public var durationMs: Int64
    public var qqMusicSongMid: String?
    /// The last metadata lookup the user applied (v1 bookkeeping fields).
    public var metadataSource: String?
    public var metadataFetchedAt: String?
    public var metadataConfidence: Double?
    public var artwork: ArtworkFile?
    /// The user chose the artwork: automatic covers leave it alone.
    public var artworkIsUserSelected: Bool
    /// The user chose motion artwork, or none, for this song itself.
    public var motionIsUserSelected: Bool
    /// TTML first (v1 preference).
    public var lyrics: [Lyrics]
    public var albumDescription: String?
    /// Properties of the file, shown and not edited; all nil until it has been read.
    public var audio: ImportedAudio
}

extension LibraryStore {
    /// The editor's fields of these tracks, in the order asked; missing
    /// tracks are left out.
    public func trackEditFields(_ ids: [String]) throws -> [TrackEditFields] {
        try pool.read { db in
            let fields: Set<String> = ["description", "genreTags", "language", "labelOrCompany", "metadataSource",
                                       "metadataFetchedAt", "metadataConfidence"]
            let candidates = try EffectiveMetadata.candidates(db, type: "track", ids: ids, fields: fields)
            var rows: [String: Row] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.*, \(Self.audioPropertyColumns) FROM track t JOIN media_asset a ON a.id = t.media_asset_id
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [EffectiveMetadata.jsonArray(ids)]) {
                rows[row["id"]] = row
            }
            var albumDescriptions: [String: String] = [:]
            return try ids.compactMap { id -> TrackEditFields? in
                guard let track = rows[id] else { return nil }
                func value(_ field: String) -> DatabaseValue? { EffectiveMetadata.choose(candidates[id]?[field] ?? []) }
                func text(_ field: String) -> String { EffectiveMetadata.text(value(field)) ?? "" }
                let artworkLink = try Row.fetchOne(db, sql: """
                    SELECT r.hash, r.ext, r.byte_size, rl.selected_by FROM resource_link rl
                    JOIN resource r ON r.hash = rl.resource_hash AND r.storage = 'file'
                    WHERE rl.owner_type = 'track' AND rl.owner_id = ? AND rl.role = 'artwork'
                    """, arguments: [id])
                let albumID: String? = track["album_id"]
                var albumDescription: String?
                if let albumID {
                    if let known = albumDescriptions[albumID] {
                        albumDescription = known
                    } else {
                        let text = EffectiveMetadata.text(try Self.entryFields(db, type: "album", id: albumID, fields: ["description"])["description"])?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        albumDescriptions[albumID] = text
                        albumDescription = text
                    }
                }
                let mid = try String.fetchOne(db, sql: "SELECT value FROM track_external_id WHERE owner_id = ? AND provider = 'qqmusic'",
                                              arguments: [id])
                return TrackEditFields(
                    id: id, title: track["title"], artist: track["artist_display"], album: track["album_title"],
                    albumArtist: track["album_artist_display"], description: text("description"),
                    genreTags: Self.genreTags(value("genreTags")), language: text("language"), labelOrCompany: text("labelOrCompany"),
                    releaseDate: track["release_date"], trackNumber: track["track_number"], discNumber: track["disc_number"],
                    lyricsOffsetMs: track["lyrics_offset_ms"], durationMs: track["duration_ms"], qqMusicSongMid: mid,
                    metadataSource: EffectiveMetadata.text(value("metadataSource")),
                    metadataFetchedAt: EffectiveMetadata.text(value("metadataFetchedAt")),
                    metadataConfidence: value("metadataConfidence").flatMap { Double.fromDatabaseValue($0) },
                    artwork: artworkLink.map { ArtworkFile(hash: $0["hash"], url: self.artwork.url(hash: $0["hash"], ext: $0["ext"]), byteSize: $0["byte_size"]) },
                    artworkIsUserSelected: (artworkLink?["selected_by"] as String?) == "user",
                    motionIsUserSelected: try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (SELECT 1 FROM motion_link WHERE owner_type = 'track' AND owner_id = ? AND selected_by = 'user')
                        """, arguments: [id]) ?? false,
                    lyrics: try Self.lyrics(db, trackID: id),
                    albumDescription: albumDescription?.isEmpty == false ? albumDescription : nil,
                    audio: ImportedAudio(row: track))
            }
        }
    }

    /// A `genreTags` value: a JSON list, or one genre as text.
    static func genreTags(_ value: DatabaseValue?) -> [String] {
        guard let text = EffectiveMetadata.text(value)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return [] }
        if text.hasPrefix("["), let list = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) {
            return list.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        return [text]
    }
}
