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
    /// The track's own description, else its album's (v1 rule).
    public var description: String
    public var artwork: ArtworkFile?
}

/// A track the featured card may show, with its shuffle weight.
public struct HomeHeroCandidate: Sendable, Equatable {
    public var id: String
    public var weight: Double
}

/// The listening footprint with v1 semantics: weekly figures count the
/// totals of tracks last played this week; the favourite artist is the
/// track artist as displayed.
public struct HomeListening: Sendable, Equatable {
    public var trackCount: Int
    public var weeklyPlayCount: Int
    public var weeklyPlayedMs: Int64
    public var weeklyFavoriteArtist: String?
    public var weeklyFavoriteArtistPlays: Int
    /// Played tracks by preference score, highest first.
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
            let trackCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM track") ?? 0
            let weekly = try Row.fetchOne(db, sql: """
                SELECT coalesce(sum(play_count), 0) AS plays, coalesce(sum(total_played_ms), 0) AS played
                FROM track_stats WHERE last_played_at >= ? AND last_played_at < ?
                """, arguments: [weekStart, weekEnd])!
            let favorite = try Row.fetchOne(db, sql: """
                SELECT t.artist_display AS artist, sum(s.play_count) AS plays
                FROM track_stats s JOIN track t ON t.id = s.track_id
                WHERE s.last_played_at >= ? AND s.last_played_at < ?
                GROUP BY t.artist_display ORDER BY plays DESC, t.artist_display LIMIT 1
                """, arguments: [weekStart, weekEnd])
            let ranking = try Row.fetchAll(db, sql: """
                SELECT \(Self.homeTrackColumns)
                FROM track_stats s JOIN track t ON t.id = s.track_id
                LEFT JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
                WHERE s.play_count > 0
                ORDER BY coalesce(s.preference_score, 0) DESC, t.id LIMIT ?
                """, arguments: [rankingLimit]).map(Self.homeTrack)
            return HomeListening(
                trackCount: trackCount,
                weeklyPlayCount: weekly["plays"], weeklyPlayedMs: weekly["played"],
                weeklyFavoriteArtist: favorite?["artist"], weeklyFavoriteArtistPlays: favorite?["plays"] ?? 0,
                ranking: ranking,
                dailyPlays: try Self.dailyPlays(db, calendar: calendar))
        }
    }

    /// Available tracks with a cover, weighted like a shuffle pick.
    public func homeHeroCandidates() throws -> Snapshot<[HomeHeroCandidate]> {
        try snapshot { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, coalesce(s.effective_weight, 1.0) AS w
                FROM track t LEFT JOIN track_stats s ON s.track_id = t.id
                WHERE t.availability = 'available' AND t.has_artwork
                ORDER BY t.id
                """).map { HomeHeroCandidate(id: $0["id"], weight: $0["w"]) }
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
                  WHERE pe.playlist_id IN (SELECT value FROM json_each(?)) AND t.availability = 'available'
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
            SELECT played_at / ? AS q, count(*) AS n FROM playback_event GROUP BY q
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
