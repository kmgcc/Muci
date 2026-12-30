import Foundation
import GRDB

// Home page reads (design §8.1 A): the featured track, the listening
// footprint, and the playlist cards' track previews. The rails reuse the
// collection lists in their All-page order.

/// One track as a home card or ranking row shows it.
public struct HomeTrack: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var durationMs: Int64
    public var playCount: Int
    public var preferenceScore: Double
    public var artworkHash: String?
}

/// The featured track: its card shows the description and decodes the
/// original cover for the backdrop.
public struct HomeHeroTrack: Sendable, Equatable {
    public var track: HomeTrack
    /// The track's own description, else its album's.
    public var description: String
    public var artwork: ArtworkFile?
}

/// What shuffle weighs of one song.
public struct ShuffleCandidate: Sendable, Equatable {
    public var id: String
    public var durationMs: Int64
    public var stats: TrackStats
}

/// The listening footprint. Weekly figures come from the week's plays; the
/// favourite artist is the one listened to longest, as displayed.
public struct HomeListening: Sendable, Equatable {
    public var trackCount: Int
    public var weeklyPlayCount: Int
    public var weeklyPlayedMs: Int64
    public var weeklyFavoriteArtist: String?
    public var weeklyFavoriteArtistPlays: Int
    /// Tracks by listening score, highest first, without disliked ones.
    public var ranking: [HomeTrack]
    /// Plays per local day (start of day). From the play history; a
    /// library without history counts each track's plays on its last day.
    public var dailyPlays: [Date: Int]
}

extension LibraryStore {
    public func homeListening(week: DateInterval, calendar: Calendar, rankingLimit: Int = 30) throws -> Snapshot<HomeListening> {
        let weekStart = Self.epochMs(week.start)
        let weekEnd = Self.epochMs(week.end)
        return try snapshot { db in
            let trackCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE id NOT IN (\(Self.mergedTracks))") ?? 0
            let weekly = try Row.fetchOne(db, sql: """
                SELECT count(*) AS plays, coalesce(sum(played_ms), 0) AS played
                FROM playback_event WHERE played_at >= ? AND played_at < ? AND \(Self.isPlay)
                """, arguments: [weekStart, weekEnd])!
            let favorite = try Row.fetchOne(db, sql: """
                SELECT coalesce(t.artist_display, e.artist) AS name, count(*) AS plays
                FROM playback_event e LEFT JOIN track t ON t.id = e.track_id
                WHERE e.played_at >= ? AND e.played_at < ? AND e.\(Self.isPlay) AND coalesce(t.artist_display, e.artist, '') != ''
                GROUP BY name ORDER BY sum(e.played_ms) DESC, name LIMIT 1
                """, arguments: [weekStart, weekEnd])
            let ranking = try Row.fetchAll(db, sql: """
                SELECT \(Self.homeTrackColumns)
                FROM track_stats s JOIN track t ON t.id = s.track_id
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE s.preference_score > 0 AND s.like_state != 'disliked'
                ORDER BY s.preference_score DESC, t.id LIMIT ?
                """, arguments: [rankingLimit]).map(Self.homeTrack)
            return HomeListening(
                trackCount: trackCount,
                weeklyPlayCount: weekly["plays"], weeklyPlayedMs: weekly["played"],
                weeklyFavoriteArtist: favorite?["name"], weeklyFavoriteArtistPlays: favorite?["plays"] ?? 0,
                ranking: ranking,
                dailyPlays: try Self.dailyPlays(db, calendar: calendar))
        }
    }

    /// Available tracks with a cover, for a pick weighted like shuffle.
    public func homeHeroCandidates() throws -> Snapshot<[ShuffleCandidate]> {
        try snapshot { db in try Self.shuffleCandidates(db, where: "\(Self.isPlayable) AND t.id NOT IN (\(Self.mergedTracks)) AND t.has_artwork") }
    }

    /// Every played song: what a single shuffle weight is measured against.
    public func playedShuffleCandidates() throws -> [ShuffleCandidate] {
        try pool.read { db in try Self.shuffleCandidates(db, where: "s.play_count > 0") }
    }

    private static func shuffleCandidates(_ db: Database, where condition: String) throws -> [ShuffleCandidate] {
        try Row.fetchAll(db, sql: """
            SELECT t.id, t.duration_ms, s.*
            FROM track t LEFT JOIN track_stats s ON s.track_id = t.id
            WHERE \(condition) ORDER BY t.id
            """).map { row in
            ShuffleCandidate(id: row["id"], durationMs: row["duration_ms"],
                             stats: (row["track_id"] as String?) == nil ? TrackStats() : TrackStats(row: row))
        }
    }

    public func homeHero(_ id: String) throws -> Snapshot<HomeHeroTrack?> {
        try snapshot { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT \(Self.homeTrackColumns), t.album_id
                FROM track t LEFT JOIN track_stats s ON s.track_id = t.id
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE t.id = ?
                """, arguments: [id]) else { return nil }
            let track = Self.homeTrack(row)
            var description = EffectiveMetadata.text(try Self.entryFields(db, type: "track", id: id, fields: ["description"])["description"])?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if description.isEmpty, let albumID: String = row["album_id"] {
                description = EffectiveMetadata.text(try Self.entryFields(db, type: "album", id: albumID, fields: ["description"])["description"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            return HomeHeroTrack(track: track, description: description,
                                 artwork: try track.artworkHash.flatMap { try self.artworkFile(db, hash: $0) })
        }
    }

    /// Each playlist's best-liked available tracks with a cover, by
    /// preference score and then playlist order (v1 featured-card previews).
    public func playlistPreviews(_ playlistIDs: [String], limit: Int) throws -> Snapshot<[String: [HomeTrack]]> {
        try snapshot { db in
            guard !playlistIDs.isEmpty else { return [:] }
            var result: [String: [HomeTrack]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT * FROM (
                  SELECT pe.playlist_id, \(Self.homeTrackColumns),
                         row_number() OVER (PARTITION BY pe.playlist_id
                                            ORDER BY coalesce(s.preference_score, 0) DESC, pe.position) AS n
                  FROM playlist_entry pe JOIN track t ON t.id = pe.track_id
                  LEFT JOIN track_stats s ON s.track_id = t.id
                  JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                                        AND rl.resource_hash IS NOT NULL
                  WHERE pe.playlist_id IN (SELECT value FROM json_each(?)) AND \(Self.isPlayable)
                ) WHERE n <= ? ORDER BY playlist_id, n
                """, arguments: [EffectiveMetadata.jsonArray(playlistIDs), limit]) {
                result[row["playlist_id"], default: []].append(Self.homeTrack(row))
            }
            return result
        }
    }

    private static let homeTrackColumns = """
        t.id, t.title, t.artist_display, t.album_title, t.duration_ms,
        coalesce(s.play_count, 0) AS play_count, coalesce(s.preference_score, 0) AS preference_score, rl.resource_hash
        """

    private static func homeTrack(_ row: Row) -> HomeTrack {
        HomeTrack(id: row["id"], title: row["title"], artist: row["artist_display"], album: row["album_title"],
                  durationMs: row["duration_ms"], playCount: row["play_count"],
                  preferenceScore: row["preference_score"], artworkHash: row["resource_hash"])
    }

    /// Grouped in SQL by quarter hour, the finest step of any time zone
    /// offset, then by local day here so DST days stay whole.
    private static func dailyPlays(_ db: Database, calendar: Calendar) throws -> [Date: Int] {
        let quarter: Int64 = 15 * 60 * 1000
        var events = try Row.fetchAll(db, sql: """
            SELECT played_at / ? AS q, count(*) AS n FROM playback_event WHERE \(Self.isPlay) GROUP BY q
            """, arguments: [quarter])
        if events.isEmpty {
            events = try Row.fetchAll(db, sql: """
                SELECT last_played_at / ? AS q, sum(play_count) AS n FROM track_stats
                WHERE last_played_at IS NOT NULL GROUP BY q
                """, arguments: [quarter])
        }
        var days: [Date: Int] = [:]
        for row in events {
            let start = Date(timeIntervalSince1970: Double((row["q"] as Int64) * quarter) / 1000)
            days[calendar.startOfDay(for: start), default: 0] += row["n"] as Int
        }
        return days.filter { $0.value > 0 }
    }

    private static func epochMs(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
