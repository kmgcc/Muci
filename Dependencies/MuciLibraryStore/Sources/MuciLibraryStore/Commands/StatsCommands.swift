import Foundation
import GRDB

public enum LikeState: String, Sendable, Hashable, CaseIterable {
    case none, liked, disliked
}

/// One track's playback statistics (`track_stats`). The App owns how a
/// playback outcome maps to these numbers and how scores are computed;
/// the store keeps them atomic and durable.
public struct TrackStats: Sendable, Equatable {
    public var playCount = 0
    public var completePlayCount = 0
    public var skipCount = 0
    public var quickSkipCount = 0
    public var totalPlayedMs: Int64 = 0
    public var lastPlayedAt: Int64?
    public var lastCompletedAt: Int64?
    public var lastSkippedAt: Int64?
    public var like: LikeState = .none
    public var preferenceScore: Double?
    public var effectiveWeight: Double?

    public init() {}

    init(row: Row) {
        playCount = row["play_count"]
        completePlayCount = row["complete_play_count"]
        skipCount = row["skip_count"]
        quickSkipCount = row["quick_skip_count"]
        totalPlayedMs = row["total_played_ms"]
        lastPlayedAt = row["last_played_at"]
        lastCompletedAt = row["last_completed_at"]
        lastSkippedAt = row["last_skipped_at"]
        like = LikeState(rawValue: row["like_state"]) ?? .none
        preferenceScore = row["preference_score"]
        effectiveWeight = row["effective_weight"]
    }
}

/// One playback history row. Title, artist and album are a snapshot: the
/// row keeps them after the track is edited or removed.
public struct PlaybackEventInput: Sendable, Equatable {
    public var trackID: String
    public var playedAt: Int64
    public var playedMs: Int64?
    public var durationMs: Int64?
    public var outcome: String?
    /// Makes a retried write a no-op.
    public var eventUUID: String?

    public init(trackID: String, playedAt: Int64, playedMs: Int64?, durationMs: Int64?, outcome: String?, eventUUID: String? = UUID().uuidString) {
        self.trackID = trackID
        self.playedAt = playedAt
        self.playedMs = playedMs
        self.durationMs = durationMs
        self.outcome = outcome
        self.eventUUID = eventUUID
    }
}

public struct PlaybackEvent: Sendable, Equatable {
    public var id: Int64
    public var trackID: String?
    public var playedAt: Int64
    public var playedMs: Int64?
    public var durationMs: Int64?
    public var title: String?
    public var artist: String?
    public var album: String?
    public var outcome: String?
    /// Stable identity across retries and migration (v1 record UUID).
    public var eventUUID: String?
}

extension LibraryStore {
    /// Changes the statistics of these tracks in one small transaction
    /// (design §9.4) and, when given, appends the playback event. `update`
    /// runs inside the transaction with the stored values, so concurrent
    /// updates never lose a count. Only `stats` is reported, so lists and
    /// pages that do not show statistics stay put.
    @discardableResult
    public func updateStats(_ trackIDs: [String], event: PlaybackEventInput? = nil,
                            _ update: @escaping @Sendable (String, inout TrackStats) -> Void) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let known = try self.existingTracks(db, trackIDs)
            for id in trackIDs where known.contains(id) {
                let old = try Row.fetchOne(db, sql: "SELECT * FROM track_stats WHERE track_id = ?", arguments: [id]).map(TrackStats.init(row:))
                var stats = old ?? TrackStats()
                update(id, &stats)
                guard stats != (old ?? TrackStats()) else { continue }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO track_stats (track_id, play_count, complete_play_count, skip_count, quick_skip_count, total_played_ms,
                      last_played_at, last_completed_at, last_skipped_at, like_state, preference_score, effective_weight)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, stats.playCount, stats.completePlayCount, stats.skipCount, stats.quickSkipCount, stats.totalPlayedMs,
                                     stats.lastPlayedAt, stats.lastCompletedAt, stats.lastSkippedAt, stats.like.rawValue,
                                     stats.preferenceScore, stats.effectiveWeight])
                context.batch.stats.insert(id)
            }
            // A track removed while it played still leaves its history row.
            if let event { try self.insertEvent(db, event, context: &context) }
        }
    }

    /// Appends a playback event without touching statistics.
    @discardableResult
    public func recordPlaybackEvent(_ event: PlaybackEventInput) async throws -> LibraryChangeBatch? {
        try await perform { db, context in try self.insertEvent(db, event, context: &context) }
    }

    private func insertEvent(_ db: Database, _ event: PlaybackEventInput, context: inout CommandContext) throws {
        if let uuid = event.eventUUID,
           try Bool.fetchOne(db, sql: "SELECT 1 FROM playback_event WHERE event_uuid = ?", arguments: [uuid]) == true { return }
        let snapshot = try Row.fetchOne(db, sql: "SELECT title, artist_display, album_title FROM track WHERE id = ?", arguments: [event.trackID])
        try db.execute(sql: """
            INSERT INTO playback_event (track_id, played_at, played_ms, duration_ms, title, artist, album, outcome, event_uuid)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [snapshot == nil ? nil : event.trackID, event.playedAt, event.playedMs, event.durationMs,
                             snapshot?["title"] as String?, snapshot?["artist_display"] as String?, snapshot?["album_title"] as String?,
                             event.outcome, event.eventUUID])
        context.batch.history = true
    }

    /// Sets like / dislike; `rescore` recomputes the cached scores with the
    /// App's scorer in the same transaction.
    @discardableResult
    public func setLike(_ trackIDs: [String], _ state: LikeState,
                        rescore: @escaping @Sendable (inout TrackStats) -> Void = { _ in }) async throws -> LibraryChangeBatch? {
        try await updateStats(trackIDs) { _, stats in
            stats.like = state
            rescore(&stats)
        }
    }

    /// Clears statistics of these tracks; likes survive unless `likes` is set.
    @discardableResult
    public func resetStats(_ trackIDs: [String], likes: Bool = false) async throws -> LibraryChangeBatch? {
        try await updateStats(trackIDs) { _, stats in
            let like = stats.like
            stats = TrackStats()
            if !likes { stats.like = like }
        }
    }

    /// Deletes history rows by ID, or every row of the given tracks, or every
    /// row older than `before`.
    @discardableResult
    public func deletePlaybackHistory(eventIDs: [Int64] = [], trackIDs: [String] = [], before: Int64? = nil) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            var removed = 0
            if !eventIDs.isEmpty {
                try db.execute(sql: "DELETE FROM playback_event WHERE id IN (SELECT value FROM json_each(?))",
                               arguments: [String(decoding: try JSONEncoder().encode(eventIDs), as: UTF8.self)])
                removed += db.changesCount
            }
            if !trackIDs.isEmpty {
                try db.execute(sql: "DELETE FROM playback_event WHERE track_id IN (SELECT value FROM json_each(?))",
                               arguments: [EffectiveMetadata.jsonArray(trackIDs)])
                removed += db.changesCount
            }
            if let before {
                try db.execute(sql: "DELETE FROM playback_event WHERE played_at < ?", arguments: [before])
                removed += db.changesCount
            }
            if removed > 0 { context.batch.history = true }
        }
    }

    // MARK: Reads

    public func trackStats(_ ids: [String]) throws -> [String: TrackStats] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM track_stats WHERE track_id IN (SELECT value FROM json_each(?))",
                             arguments: [EffectiveMetadata.jsonArray(ids)])
                .reduce(into: [:]) { $0[$1["track_id"]] = TrackStats(row: $1) }
        }
    }

    /// Newest first.
    public func playbackHistory(limit: Int = 200, before: Int64? = nil) throws -> [PlaybackEvent] {
        try playbackHistory(from: nil, to: before, limit: limit)
    }

    /// Events played in `[from, to)` (milliseconds since 1970), newest first.
    public func playbackHistory(from: Int64?, to: Int64?, limit: Int?) throws -> [PlaybackEvent] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM playback_event WHERE played_at >= ? AND played_at < ?
                ORDER BY played_at DESC, id DESC LIMIT ?
                """, arguments: [from ?? Int64.min, to ?? Int64.max, limit ?? -1]).map {
                PlaybackEvent(id: $0["id"], trackID: $0["track_id"], playedAt: $0["played_at"], playedMs: $0["played_ms"],
                              durationMs: $0["duration_ms"], title: $0["title"], artist: $0["artist"], album: $0["album"],
                              outcome: $0["outcome"], eventUUID: $0["event_uuid"])
            }
        }
    }

    /// Changes whenever the history does: plays are only added or removed.
    public func playbackHistoryRevision() throws -> String {
        try pool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT count(*) AS n, coalesce(max(id), 0) AS last, coalesce(max(played_at), 0) AS at FROM playback_event")!
            return "history-v2-\(row["n"] as Int)-\(row["last"] as Int64)-\(row["at"] as Int64)"
        }
    }

    public func playbackHistoryCount(before: Int64) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_event WHERE played_at < ?", arguments: [before]) ?? 0
        }
    }
}
