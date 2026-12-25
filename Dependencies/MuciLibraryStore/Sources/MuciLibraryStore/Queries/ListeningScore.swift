import Foundation
import GRDB

/// How much a song is listened to, from the play history: the preference
/// score behind the Home ranking and every sort by preference.
///
/// Each day adds log2(1 + songs heard), where a play counts for the share of
/// the song that was heard. Skips therefore add next to nothing, coming back
/// on another day counts for more than looping on one, and a day's worth is
/// halved every 45 days so the ranking follows present taste.
///
/// `track_stats.preference_score` only stores the result; the history can
/// always produce it again. All rows are worth the same day, kept in the
/// `preference.day` setting: the first play of a new day rescores the library.
enum ListeningScore {
    static let halfLifeDays = 45.0
    /// A night belongs to the evening it started in.
    static let dayStartHour: Int64 = 4
    static let daySetting = "preference.day"

    static func value(_ days: [(day: Int64, songs: Double)], today: Int64) -> Double {
        days.reduce(0) { sum, heard in
            sum + log2(1 + max(0, heard.songs)) * pow(0.5, Double(max(0, today - heard.day)) / halfLifeDays)
        }
    }

    static func day(_ ms: Int64, utcOffset: Int64) -> Int64 {
        (ms + (utcOffset - dayStartHour * 3600) * 1000) / 86_400_000
    }

    /// Rescores these tracks, or the whole library when `trackIDs` is nil or
    /// the stored scores are worth another day. Returns the tracks asked for
    /// whose score changed; ageing alone keeps the order and is not reported.
    @discardableResult
    static func refresh(_ db: Database, _ trackIDs: [String]?, now: Int64 = LibraryStore.nowMs()) throws -> Set<String> {
        let offset = Int64(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(now) / 1000)))
        let today = day(now, utcOffset: offset)
        let stored = try Int64.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [daySetting])
        let scope = stored == today ? trackIDs : nil
        let json = scope.map(EffectiveMetadata.jsonArray)

        // Plays before `counted_from` were reset by the listener; songs only
        // touched are no plays.
        var days: [String: [(day: Int64, songs: Double)]] = [:]
        var recorded: [String: Int64] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT e.track_id, (e.played_at + (coalesce(e.utc_offset_s, :offset) - :start) * 1000) / 86400000 AS day,
                   sum(min(1.0, CAST(e.played_ms AS REAL) / e.duration_ms)) AS songs, sum(e.played_ms) AS played
            FROM playback_event e JOIN track_stats s ON s.track_id = e.track_id
            WHERE e.played_ms > 0 AND e.duration_ms > 0 AND e.played_at >= coalesce(s.counted_from, e.played_at)
              AND e.\(LibraryStore.isPlay)
              AND (:ids IS NULL OR e.track_id IN (SELECT value FROM json_each(:ids)))
            GROUP BY e.track_id, day
            """, arguments: ["offset": offset, "start": dayStartHour * 3600, "ids": json]) {
            let id: String = row["track_id"]
            days[id, default: []].append((day: row["day"], songs: row["songs"]))
            recorded[id, default: 0] += row["played"] as Int64
        }

        var changed: Set<String> = []
        for row in try Row.fetchAll(db, sql: """
            SELECT s.track_id, s.total_played_ms, s.last_played_at, s.preference_score, t.duration_ms
            FROM track_stats s JOIN track t ON t.id = s.track_id
            WHERE :ids IS NULL OR s.track_id IN (SELECT value FROM json_each(:ids))
            """, arguments: ["ids": json]) {
            let id: String = row["track_id"]
            var heard = days[id] ?? []
            // Listening whose rows are gone or older than the history counts
            // as one day, on the day the song was last played.
            let duration: Int64 = row["duration_ms"], missing = (row["total_played_ms"] as Int64) - (recorded[id] ?? 0)
            if duration > 0, missing >= duration, let last: Int64 = row["last_played_at"] {
                heard.append((day: day(last, utcOffset: offset), songs: Double(missing) / Double(duration)))
            }
            let score = value(heard, today: today)
            guard (row["preference_score"] as Double?) != score else { continue }
            try db.execute(sql: "UPDATE track_stats SET preference_score = ? WHERE track_id = ?", arguments: [score, id])
            changed.insert(id)
        }
        if stored != today {
            try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES (?, ?)", arguments: [daySetting, today])
        }
        return trackIDs.map { changed.intersection($0) } ?? changed
    }
}
