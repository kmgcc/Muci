import Foundation
import GRDB

/// One physical place of a track's media (design §2.1, §8.5). Managed paths
/// are relative to `Media/`; referenced ones to their source root, with the
/// file bookmark as the fallback.
/// A song of a music server.
public struct RemoteItem: Sendable, Equatable {
    public var serverID: String
    public var itemID: String

    public init(serverID: String, itemID: String) {
        self.serverID = serverID
        self.itemID = itemID
    }

    init?(_ row: Row) {
        guard let server: String = row["server_id"], let item: String = row["remote_item_id"] else { return nil }
        (serverID, itemID) = (server, item)
    }
}

public struct PlaybackLocation: Sendable, Equatable {
    public var id: String
    public var isManaged: Bool
    public var managedPath: String?
    public var sourceID: String?
    public var relativePath: String?
    public var bookmark: Data?
    public var lastKnownPath: String?
    public var isPrimary: Bool
    public var availability: String
    /// Set when the location is audio extracted from a video; the source
    /// relative path then names the video, and only the bookmark plays.
    public var videoSource: String?
    /// Set for a song that is on a server instead of on this Mac.
    public var remote: RemoteItem?
}

/// A file beside the media: WavPack correction (`wvc`) or a CUE sheet (`cue`).
public struct PlaybackCompanion: Sendable, Equatable {
    public var role: String
    public var managedPath: String?
    public var sourceID: String?
    public var relativePath: String?
    public var bookmark: Data?
}

/// One CUE or SACD track inside a program file. v1 told the two apart by
/// the file: an `.iso` image is SACD, anything else with segments is CUE.
public struct PlaybackSegment: Sendable, Equatable {
    public enum Kind: String, Sendable { case cue, sacd }
    public var kind: Kind
    public var index: Int
    public var start: Int64
    public var length: Int64
    public var timescale: Int64
    public var area: Int?
}

public struct PlaybackStats: Sendable, Equatable {
    public var playCount: Int
    public var completePlayCount: Int
    public var skipCount: Int
    public var quickSkipCount: Int
    public var totalPlayedMs: Int64
    public var lastPlayedAt: Int64?
    public var lastCompletedAt: Int64?
    public var lastSkippedAt: Int64?
    public var likeState: String
    public var preferenceScore: Double?
}

/// What playback needs of one track, read in one snapshot (design §8.5):
/// shown values, media and where it lives, and the stats shuffle weighs.
public struct PlaybackSnapshot: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var albumArtist: String?
    public var albumID: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var genre: String?
    public var releaseDate: String?
    public var durationMs: Int64
    public var addedAt: Int64
    public var importedAt: Int64?
    public var lyricsOffsetMs: Int64
    public var availability: String
    /// The song's own cover; nil when it has none.
    public var artworkHash: String?
    public var hasLyrics: Bool
    public var hasMotion: Bool

    public var assetID: String
    public var originalFileName: String
    public var format: String?
    public var codec: String?
    public var bitrate: Int?
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var channels: Int?
    public var decodedSampleRate: Double?
    public var isLossless: Bool?
    public var byteSize: Int64

    public var segment: PlaybackSegment?
    /// Primary first, then the others by ID.
    public var locations: [PlaybackLocation]
    public var companions: [PlaybackCompanion]
    public var stats: PlaybackStats
    /// The other songs of the same recording, by ID.
    public var versions: [PlaybackSnapshot] = []
}

extension LibraryStore {
    /// Absolute URL of a managed media or companion path.
    public func managedMediaURL(_ relativePath: String) -> URL {
        media.url(relativePath)
    }

    /// Playback snapshots in the order of `ids`; missing IDs are skipped.
    public func playbackSnapshots(_ ids: [String]) throws -> Snapshot<[PlaybackSnapshot]> {
        return try snapshot { db in
            guard !ids.isEmpty else { return [] }
            let others = try Self.otherVersions(db, of: ids)
            let json = EffectiveMetadata.jsonArray(Array(Set(ids).union(others.values.joined())))
            var byID: [String: PlaybackSnapshot] = [:]
            var assets = Set<String>()
            for row in try Row.fetchAll(db, sql: """
                SELECT t.*, a.original_file_name, a.format, a.codec, a.bitrate, a.sample_rate, a.bit_depth, a.channels,
                       a.decoded_sample_rate, a.is_lossless, a.byte_size,
                       t.has_motion OR EXISTS (SELECT 1 FROM motion_link WHERE owner_type = 'album' AND owner_id = t.album_id AND motion_hash IS NOT NULL) AS any_motion,
                       (SELECT resource_hash FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role = 'artwork') AS artwork_hash,
                       s.track_id AS stats_id, s.play_count, s.complete_play_count, s.skip_count, s.quick_skip_count, s.total_played_ms,
                       s.last_played_at, s.last_completed_at, s.last_skipped_at, s.like_state, s.preference_score
                FROM track t
                JOIN media_asset a ON a.id = t.media_asset_id
                LEFT JOIN track_stats s ON s.track_id = t.id
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [json]) {
                let id: String = row["id"]
                let assetID: String = row["media_asset_id"]
                let fileName: String = row["original_file_name"]
                assets.insert(assetID)
                var segment: PlaybackSegment?
                if let index: Int = row["segment_index"], let start: Int64 = row["segment_start"],
                   let length: Int64 = row["segment_length"], let timescale: Int64 = row["segment_timescale"] {
                    let isSACD = (fileName as NSString).pathExtension.lowercased() == "iso"
                    segment = PlaybackSegment(kind: isSACD ? .sacd : .cue, index: index, start: start, length: length,
                                              timescale: timescale, area: (row["segment_area"] as String?).flatMap(Int.init))
                }
                let hasStats = (row["stats_id"] as String?) != nil
                let stats = PlaybackStats(
                    playCount: hasStats ? row["play_count"] : 0, completePlayCount: hasStats ? row["complete_play_count"] : 0,
                    skipCount: hasStats ? row["skip_count"] : 0, quickSkipCount: hasStats ? row["quick_skip_count"] : 0,
                    totalPlayedMs: hasStats ? row["total_played_ms"] : 0, lastPlayedAt: row["last_played_at"],
                    lastCompletedAt: row["last_completed_at"], lastSkippedAt: row["last_skipped_at"],
                    likeState: (row["like_state"] as String?) ?? "none", preferenceScore: row["preference_score"])
                byID[id] = PlaybackSnapshot(
                    id: id, title: row["title"], artist: row["artist_display"], album: row["album_title"],
                    albumArtist: row["album_artist_display"], albumID: row["album_id"], trackNumber: row["track_number"],
                    discNumber: row["disc_number"], year: row["year"], genre: row["genre"], releaseDate: row["release_date"],
                    durationMs: row["duration_ms"], addedAt: row["added_at"], importedAt: row["imported_at"],
                    lyricsOffsetMs: row["lyrics_offset_ms"], availability: row["availability"],
                    artworkHash: row["artwork_hash"], hasLyrics: row["has_lyrics"], hasMotion: row["any_motion"],
                    assetID: assetID, originalFileName: fileName, format: row["format"], codec: row["codec"],
                    bitrate: row["bitrate"], sampleRate: row["sample_rate"], bitDepth: row["bit_depth"], channels: row["channels"],
                    decodedSampleRate: row["decoded_sample_rate"], isLossless: row["is_lossless"], byteSize: row["byte_size"],
                    segment: segment, locations: [], companions: [], stats: stats)
            }
            let assetJSON = String(decoding: try JSONEncoder().encode(Array(assets)), as: UTF8.self)
            var locations: [String: [PlaybackLocation]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT * FROM media_location WHERE media_asset_id IN (SELECT value FROM json_each(?))
                ORDER BY media_asset_id, is_primary DESC, id
                """, arguments: [assetJSON]) {
                locations[row["media_asset_id"], default: []].append(PlaybackLocation(
                    id: row["id"], isManaged: (row["kind"] as String) == "managed", managedPath: row["managed_path"],
                    sourceID: row["source_id"], relativePath: row["relative_path"], bookmark: row["file_bookmark"],
                    lastKnownPath: row["last_known_path"], isPrimary: row["is_primary"], availability: row["availability"],
                    videoSource: row["video_source"], remote: RemoteItem(row)))
            }
            var companions: [String: [PlaybackCompanion]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT * FROM media_companion WHERE media_asset_id IN (SELECT value FROM json_each(?)) ORDER BY media_asset_id, role
                """, arguments: [assetJSON]) {
                companions[row["media_asset_id"], default: []].append(PlaybackCompanion(
                    role: row["role"], managedPath: row["managed_path"], sourceID: row["source_id"],
                    relativePath: row["relative_path"], bookmark: row["file_bookmark"]))
            }
            func item(_ id: String) -> PlaybackSnapshot? {
                guard var item = byID[id] else { return nil }
                item.locations = locations[item.assetID] ?? []
                item.companions = companions[item.assetID] ?? []
                return item
            }
            return ids.compactMap { id in
                var found = item(id)
                found?.versions = (others[id] ?? []).compactMap(item)
                return found
            }
        }
    }
}

/// One track as the loudness plan sees it (design §8.5 "响度计划"): what
/// the album judgement reads, plus its stored measurement.
public struct LoudnessMember: Sendable, Equatable {
    public var trackID: String
    public var albumID: String?
    public var album: String
    public var albumArtist: String?
    public var artist: String
    public var codec: String?
    public var format: String?
    public var sampleRate: Double?
    /// The stored `loudness` analysis (v1 record JSON), if any.
    public var measurement: Data?
    /// False when the file changed after it was measured (D11 input check).
    public var measurementMatchesInput: Bool
}

public struct LoudnessAlbum: Sendable, Equatable {
    public var id: String
    /// Effective `albumType` of the album.
    public var albumType: String?
    /// The album's own switch; nil follows the automatic judgement.
    public var unified: Bool?
    public var memberIDs: [String]
}

public struct LoudnessInputs: Sendable, Equatable {
    public var tracks: [String: LoudnessMember]
    public var albums: [String: LoudnessAlbum]
}

extension LibraryStore {
    /// The tracks, their albums, and every member of those albums, so the
    /// App can plan track and album gain without another read.
    public func loudnessInputs(_ trackIDs: [String]) throws -> Snapshot<LoudnessInputs> {
        let json = EffectiveMetadata.jsonArray(trackIDs)
        return try snapshot { db in
            guard !trackIDs.isEmpty else { return LoudnessInputs(tracks: [:], albums: [:]) }
            var tracks: [String: LoudnessMember] = [:]
            var albumMembers: [String: [String]] = [:]
            for row in try Row.fetchAll(db, sql: """
                WITH wanted(id) AS (
                  SELECT value FROM json_each(?1)
                  UNION SELECT t2.id FROM track t1 JOIN track t2 ON t2.album_id = t1.album_id
                  WHERE t1.id IN (SELECT value FROM json_each(?1)) AND t1.album_id IS NOT NULL
                )
                SELECT t.id, t.album_id, t.album_title, t.album_artist_display, t.artist_display,
                       a.codec, a.format, a.sample_rate, aa."values" AS measurement,
                       aa.input_size, aa.input_mtime_ns, aa.input_digest, ml.size, ml.mtime_ns, ml.content_digest
                FROM wanted w
                JOIN track t ON t.id = w.id
                JOIN media_asset a ON a.id = t.media_asset_id
                LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                LEFT JOIN audio_analysis aa ON aa.media_asset_id = t.media_asset_id AND aa.kind = 'loudness'
                     AND aa.segment_key = CASE WHEN t.segment_start IS NULL THEN ''
                         ELSE t.segment_start || '+' || coalesce(t.segment_length, 0) || '@' || coalesce(t.segment_timescale, 0) END
                ORDER BY t.album_id, t.disc_number, t.track_number, t.title_sort, t.id
                """, arguments: [json]) {
                let id: String = row["id"]
                let stored = InputIdentity(size: row["input_size"] ?? -1, mtimeNs: row["input_mtime_ns"] ?? -1, digest: row["input_digest"])
                let current = InputIdentity(size: row["size"] ?? -2, mtimeNs: row["mtime_ns"] ?? -2, digest: row["content_digest"])
                let albumID: String? = row["album_id"]
                tracks[id] = LoudnessMember(
                    trackID: id, albumID: albumID, album: row["album_title"], albumArtist: row["album_artist_display"],
                    artist: row["artist_display"], codec: row["codec"], format: row["format"], sampleRate: row["sample_rate"],
                    measurement: row["measurement"], measurementMatchesInput: stored.matches(current))
                if let albumID { albumMembers[albumID, default: []].append(id) }
            }
            let albumIDs = Array(albumMembers.keys)
            let types = try EffectiveMetadata.candidates(db, type: "album", ids: albumIDs, fields: ["albumType"])
            var albums: [String: LoudnessAlbum] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, loudness_unified FROM album WHERE id IN (SELECT value FROM json_each(?))",
                                        arguments: [EffectiveMetadata.jsonArray(albumIDs)]) {
                let id: String = row["id"]
                let albumType = EffectiveMetadata.text(EffectiveMetadata.choose(types[id]?["albumType"] ?? []))
                albums[id] = LoudnessAlbum(id: id, albumType: albumType, unified: row["loudness_unified"],
                                           memberIDs: albumMembers[id] ?? [])
            }
            return LoudnessInputs(tracks: tracks, albums: albums)
        }
    }
}

extension LibraryStore {
    /// The newest songs that can be played now, those with lyrics first
    /// (the onboarding's first song).
    public func newestPlayableTracks(limit: Int, includesTracksWithoutLyrics: Bool) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT id FROM track t WHERE \(Self.isPlayable) AND id NOT IN (\(Self.mergedTracks)) AND (?1 OR has_lyrics)
                ORDER BY has_lyrics DESC, added_at DESC, id LIMIT ?2
                """, arguments: [includesTracksWithoutLyrics, limit])
        }
    }

    /// Playable songs picked at random, in random order.
    public func randomTrackIDs(limit: Int) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM track t WHERE \(Self.isPlayable) AND id NOT IN (\(Self.mergedTracks)) ORDER BY random() LIMIT ?",
                                arguments: [limit])
        }
    }

    public func hasTracks() throws -> Bool {
        try pool.read { try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM track)") ?? false }
    }
}
