import Foundation
import GRDB

/// The cover file a track shows: content-addressed, immutable (design §6).
public struct ArtworkFile: Sendable, Equatable {
    public var hash: String
    public var url: URL
    public var byteSize: Int64
}

/// One motion artwork variant in effect for a track (design §7).
public struct MotionFile: Sendable, Equatable {
    public var variant: String
    public var hash: String
    public var url: URL
    public var loopStartMs: Int64?
    public var loopDurationMs: Int64?
    /// Inherited from the track's album: the track has no link of its own.
    public var fromAlbum: Bool
}

/// The playing track as Now Playing, the mini player, full screen, lyrics
/// and skins show it (design §8.2 "当前曲目"): one snapshot, so the cover,
/// lyrics and text never come from different moments. Audio properties
/// travel with the queue's `PlaybackSnapshot`.
public struct NowPlayingTrack: Sendable, Equatable {
    public var id: String
    public var title: String
    public var artist: String
    public var credits: [ArtistCredit]
    public var album: String
    public var albumArtist: String?
    public var albumID: String?
    public var durationMs: Int64
    public var lyricsOffsetMs: Int64
    public var available: Bool
    /// The track's own `artwork` link; nil when none or cleared by the user.
    public var artwork: ArtworkFile?
    /// True when the user explicitly cleared this track's artwork (`selected_by = 'user' AND resource_hash IS NULL`).
    public var artworkCleared = false
    /// Every lyrics format the track has, TTML first (v1 preference).
    public var lyrics: [Lyrics]
    /// True when the user explicitly cleared this track's lyrics (`selected_by = 'user' AND resource_hash IS NULL`).
    public var lyricsCleared = false
    /// Per variant: the track's link wins, even one the user turned off;
    /// otherwise the album's.
    public var motion: [MotionFile]
    public var stats: TrackStats
    /// The track's description, else its album's, else its primary artist's
    /// (v1 detail rule).
    public var detail = TrackDescription()
    public var language = ""
    public var labelOrCompany = ""

    /// Whether `batch` may change this value. Album-level motion is read
    /// through the album, so the album's resources count too.
    public func isAffected(by batch: LibraryChangeBatch) -> Bool {
        batch.tracksUpdated[id] != nil || batch.tracksDeleted.contains(id) || batch.stats.contains(id)
            || batch.media.contains(id) || batch.resources.contains(id)
            || albumID.map { batch.resources.contains($0) || batch.albums.contains($0) } == true
            || credits.contains { batch.artists.contains($0.artistID) }
    }
}

/// Where a track's detail text comes from.
public struct TrackDescription: Sendable, Equatable {
    public enum Origin: Sendable, Equatable {
        case track
        case album(title: String)
        case artist(name: String)
    }

    public var text: String
    public var origin: Origin?

    public init(text: String = "", origin: Origin? = nil) {
        self.text = text
        self.origin = origin
    }
}

extension LibraryStore {
    /// The playing track in one read transaction; nil when it was removed.
    public func nowPlayingTrack(_ id: String) throws -> Snapshot<NowPlayingTrack?> {
        try snapshot { db in
            guard let track = try Row.fetchOne(db, sql: """
                SELECT * FROM track WHERE id = ?
                """, arguments: [id]) else { return nil }
            let albumID: String? = track["album_id"]
            let credits = try Row.fetchAll(db, sql: """
                SELECT ta.artist_id, ta.role, ar.display_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id = ? ORDER BY ta.role != 'primary', ta.role, ta.position
                """, arguments: [id]).map { ArtistCredit(artistID: $0["artist_id"], name: $0["display_name"], role: $0["role"]) }
            let artwork = try Row.fetchOne(db, sql: """
                SELECT r.hash, r.ext, r.byte_size FROM resource_link rl JOIN resource r ON r.hash = rl.resource_hash AND r.storage = 'file'
                WHERE rl.owner_type = 'track' AND rl.owner_id = ? AND rl.role = 'artwork'
                """, arguments: [id]).map { ArtworkFile(hash: $0["hash"], url: self.artwork.url(hash: $0["hash"], ext: $0["ext"]), byteSize: $0["byte_size"]) }
            let artworkCleared = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                  SELECT 1 FROM resource_link
                  WHERE owner_type = 'track' AND owner_id = ? AND role = 'artwork'
                    AND selected_by = 'user' AND resource_hash IS NULL
                )
                """, arguments: [id]) ?? false
            let lyrics = try Self.lyrics(db, trackID: id)
            let lyricsCleared = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                  SELECT 1 FROM resource_link
                  WHERE owner_type = 'track' AND owner_id = ? AND role LIKE 'lyrics.%'
                    AND selected_by = 'user' AND resource_hash IS NULL
                )
                """, arguments: [id]) ?? false
            // Track links first, so the first row per variant is the one in effect.
            var motion: [MotionFile] = []
            var decided: Set<String> = []
            for row in try Row.fetchAll(db, sql: """
                SELECT ml.owner_type, ml.variant, ml.motion_hash, ml.loop_start_ms, ml.loop_duration_ms, ma.ext
                FROM motion_link ml LEFT JOIN motion_artwork ma ON ma.hash = ml.motion_hash
                WHERE (ml.owner_type = 'track' AND ml.owner_id = ?) OR (ml.owner_type = 'album' AND ml.owner_id = ?)
                ORDER BY ml.owner_type = 'album', ml.variant
                """, arguments: [id, albumID]) {
                let variant: String = row["variant"]
                guard decided.insert(variant).inserted, let hash: String = row["motion_hash"], let ext: String = row["ext"] else { continue }
                motion.append(MotionFile(variant: variant, hash: hash, url: self.motion.url(hash: hash, ext: ext),
                                         loopStartMs: row["loop_start_ms"], loopDurationMs: row["loop_duration_ms"],
                                         fromAlbum: (row["owner_type"] as String) == "album"))
            }
            let stats = try Row.fetchOne(db, sql: "SELECT * FROM track_stats WHERE track_id = ?", arguments: [id]).map(TrackStats.init(row:)) ?? TrackStats()
            let detail = try Self.trackDescription(db, trackID: id, albumID: albumID, albumTitle: track["album_title"],
                                                        primaryArtist: credits.first { $0.role == "primary" })
            let values = try Self.entryFields(db, type: "track", id: id, fields: ["language", "labelOrCompany"])
            return NowPlayingTrack(
                id: id, title: track["title"], artist: track["artist_display"], credits: credits,
                album: track["album_title"], albumArtist: track["album_artist_display"], albumID: albumID,
                durationMs: track["duration_ms"], lyricsOffsetMs: track["lyrics_offset_ms"],
                available: (track["availability"] as String) == "available",
                artwork: artwork, artworkCleared: artworkCleared, lyrics: lyrics, lyricsCleared: lyricsCleared,
                motion: motion, stats: stats, detail: detail,
                language: EffectiveMetadata.text(values["language"]) ?? "", labelOrCompany: EffectiveMetadata.text(values["labelOrCompany"]) ?? "")
        }
    }

    /// The album a track is in.
    public func trackAlbumID(_ id: String) throws -> String? {
        try pool.read { db in try String.fetchOne(db, sql: "SELECT album_id FROM track WHERE id = ?", arguments: [id]) }
    }

    /// The artists credited on a track, performers first, each once.
    public func trackArtists(_ id: String) throws -> [ArtistCredit] {
        try pool.read { db in
            var seen: Set<String> = []
            return try Row.fetchAll(db, sql: """
                SELECT ta.artist_id, ta.role, ar.display_name FROM track_artist ta JOIN artist ar ON ar.id = ta.artist_id
                WHERE ta.track_id = ? ORDER BY ta.role != 'primary', ta.role, ta.position
                """, arguments: [id])
                .map { ArtistCredit(artistID: $0["artist_id"], name: $0["display_name"], role: $0["role"]) }
                .filter { seen.insert($0.artistID).inserted }
        }
    }

    /// The albums that hold a song: the track's own first, then those with
    /// another copy, a track of the same title by one of its artists.
    public func albumsHoldingSong(_ id: String) throws -> [(id: String, title: String, artist: String)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT a.id, a.display_title, a.artist_display FROM track t JOIN album a ON a.id = t.album_id OR (
                  a.canonical_key != ?2 AND a.id IN (
                    SELECT other.album_id FROM track other WHERE other.title_sort = t.title_sort AND EXISTS (
                      SELECT 1 FROM track_artist mine JOIN track_artist theirs ON theirs.artist_id = mine.artist_id AND theirs.role = 'primary'
                      JOIN artist ar ON ar.id = mine.artist_id
                      WHERE mine.track_id = t.id AND mine.role = 'primary' AND theirs.track_id = other.id AND ar.canonical_name != ?3)))
                WHERE t.id = ?1 ORDER BY a.id != t.album_id, a.title_sort, a.id
                """, arguments: [id, LibraryText.normalizedAlbumKey(nil), LibraryText.normalizeArtist(nil)])
                .map { ($0["id"], $0["display_title"], $0["artist_display"]) }
        }
    }

    static func trackDescription(_ db: Database, trackID: String, albumID: String?, albumTitle: String,
                                 primaryArtist: ArtistCredit?) throws -> TrackDescription {
        func text(_ type: String, _ id: String) throws -> String {
            EffectiveMetadata.text(try entryFields(db, type: type, id: id, fields: ["description"])["description"])?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let own = try text("track", trackID)
        if !own.isEmpty { return TrackDescription(text: own, origin: .track) }
        if let albumID {
            let album = try text("album", albumID)
            if !album.isEmpty { return TrackDescription(text: album, origin: .album(title: albumTitle)) }
        }
        if let primaryArtist {
            let artist = try text("artist", primaryArtist.artistID)
            if !artist.isEmpty { return TrackDescription(text: artist, origin: .artist(name: primaryArtist.name)) }
        }
        return TrackDescription()
    }
}
