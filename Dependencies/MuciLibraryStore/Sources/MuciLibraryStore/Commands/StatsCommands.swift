import Foundation
import GRDB

public enum LikeState: String, Sendable, Hashable, CaseIterable {
    case none, liked, disliked
}

/// One track's playback statistics (`track_stats`). The App owns how a
/// playback outcome maps to these numbers; the store keeps them atomic and
/// durable, and derives the preference score from the play history.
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
    /// See `ListeningScore`; changes made through `updateStats` are ignored.
    public var preferenceScore: Double?
    /// Set by a reset: plays before it no longer count toward the score.
    var countedFrom: Int64?
    /// When `like` last changed, as far as that is known; kept by the store.
    public internal(set) var likeChangedAt: Int64?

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
        countedFrom = row["counted_from"]
        likeChangedAt = row["like_changed_at"]
    }
}

/// How a play came about and ended, as it happened. Plays migrated
/// from the JSON format have none of it.
public struct PlaybackEventDetails: Sendable, Equatable {
    /// What started the song: chosen, next, previous, automatic, …
    public var startReason: String?
    public var endReason: String?
    public var orderMode: String?
    /// How the song got into the queue: from the list, drawn, added by hand.
    public var placement: String?
    /// The list or page the queue was started from.
    public var queueSource: String?
    public var endedAt: Int64?
    /// Position in the song when it ended, and the furthest one reached.
    public var endPositionMs: Int64?
    public var furthestMs: Int64?
    public var seeked: Bool?
    /// The listener's time zone, for the local day of the play.
    public var utcOffsetSeconds: Int?
    /// The server's song that was heard; nil for a file of the library's own.
    public var remote: RemoteItem?

    public init() {}

    init(row: Row) {
        startReason = row["start_reason"]
        endReason = row["end_reason"]
        orderMode = row["order_mode"]
        placement = row["placement"]
        queueSource = row["queue_source"]
        endedAt = row["ended_at"]
        endPositionMs = row["end_position_ms"]
        furthestMs = row["furthest_ms"]
        seeked = row["seeked"]
        utcOffsetSeconds = row["utc_offset_s"]
        remote = RemoteItem(row)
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
    /// Snapshot fallback when the track row is already deleted before the event lands.
    public var title: String?
    public var artist: String?
    public var album: String?
    public var details: PlaybackEventDetails
    /// Makes a retried write a no-op.
    public var eventUUID: String?

    /// The outcome of a song that was only touched: its row is kept, and
    /// left out of everything that lists or counts plays.
    public static let tooShort = "too_short"

    public init(trackID: String, playedAt: Int64, playedMs: Int64?, durationMs: Int64?, outcome: String?,
                title: String? = nil, artist: String? = nil, album: String? = nil,
                details: PlaybackEventDetails = PlaybackEventDetails(), eventUUID: String? = UUID().uuidString) {
        self.trackID = trackID
        self.playedAt = playedAt
        self.playedMs = playedMs
        self.durationMs = durationMs
        self.outcome = outcome
        self.title = title
        self.artist = artist
        self.album = album
        self.details = details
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
    public var details: PlaybackEventDetails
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
            var reset: [String] = []
            for id in trackIDs where known.contains(id) {
                let old = try Row.fetchOne(db, sql: "SELECT * FROM track_stats WHERE track_id = ?", arguments: [id]).map(TrackStats.init(row:))
                var stats = old ?? TrackStats()
                update(id, &stats)
                let likeChanged = stats.like != (old?.like ?? LikeState.none)
                stats.likeChangedAt = likeChanged ? context.now : old?.likeChangedAt
                guard stats != (old ?? TrackStats()) else { continue }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO track_stats (track_id, play_count, complete_play_count, skip_count, quick_skip_count, total_played_ms,
                      last_played_at, last_completed_at, last_skipped_at, like_state, preference_score, counted_from, like_changed_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, stats.playCount, stats.completePlayCount, stats.skipCount, stats.quickSkipCount, stats.totalPlayedMs,
                                     stats.lastPlayedAt, stats.lastCompletedAt, stats.lastSkippedAt, stats.like.rawValue,
                                     old?.preferenceScore, stats.countedFrom, stats.likeChangedAt])
                context.batch.stats.insert(id)
                if likeChanged { try self.putLike(db, id, stats.like, context: &context) }
                if stats.countedFrom != old?.countedFrom { reset.append(id) }
            }
            if !reset.isEmpty { try ListeningScore.refresh(db, reset) }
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
        let title = (snapshot?["title"] as String?) ?? event.title
        let artist = (snapshot?["artist_display"] as String?) ?? event.artist
        let album = (snapshot?["album_title"] as String?) ?? event.album
        try db.execute(sql: """
            INSERT INTO playback_event (track_id, played_at, played_ms, duration_ms, title, artist, album, outcome, event_uuid,
              start_reason, end_reason, order_mode, placement, queue_source, ended_at, end_position_ms, furthest_ms, seeked, utc_offset_s,
              server_id, remote_item_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [snapshot == nil ? nil : event.trackID, event.playedAt, event.playedMs, event.durationMs,
                             title, artist, album,
                             event.outcome, event.eventUUID, event.details.startReason, event.details.endReason, event.details.orderMode,
                             event.details.placement, event.details.queueSource, event.details.endedAt, event.details.endPositionMs,
                             event.details.furthestMs, event.details.seeked, event.details.utcOffsetSeconds,
                             event.details.remote?.serverID, event.details.remote?.itemID])
        context.batch.history = true
        if snapshot != nil, Self.isHeard(event) { try queuePlay(db, track: event.trackID, at: event.playedAt) }
        if snapshot != nil, event.outcome != PlaybackEventInput.tooShort {
            context.batch.stats.formUnion(try ListeningScore.refresh(db, [event.trackID]))
        }
    }

    /// Sets like / dislike.
    @discardableResult
    public func setLike(_ trackIDs: [String], _ state: LikeState) async throws -> LibraryChangeBatch? {
        try await updateStats(trackIDs) { _, stats in stats.like = state }
    }

    /// Clears statistics of these tracks; likes survive unless `likes` is set.
    /// The history keeps its rows, which stop counting toward the score.
    @discardableResult
    public func resetStats(_ trackIDs: [String], likes: Bool = false) async throws -> LibraryChangeBatch? {
        let now = Self.nowMs()
        return try await updateStats(trackIDs) { _, stats in
            let like = stats.like, played = stats.playCount > 0 || stats.totalPlayedMs > 0
            let countedFrom = played ? now : stats.countedFrom
            stats = TrackStats()
            stats.countedFrom = countedFrom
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
            guard removed > 0 else { return }
            context.batch.history = true
            context.batch.stats.formUnion(try ListeningScore.refresh(db, nil))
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

    /// Rows that are plays, not merely touched songs.
    static let isPlay = "outcome IS NOT '\(PlaybackEventInput.tooShort)'"

    /// Newest first.
    public func playbackHistory(limit: Int = 200, before: Int64? = nil) throws -> [PlaybackEvent] {
        try playbackHistory(from: nil, to: before, limit: limit)
    }

    /// Events played in `[from, to)` (milliseconds since 1970), newest first.
    public func playbackHistory(from: Int64?, to: Int64?, limit: Int?) throws -> [PlaybackEvent] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM playback_event WHERE played_at >= ? AND played_at < ? AND \(Self.isPlay)
                ORDER BY played_at DESC, id DESC LIMIT ?
                """, arguments: [from ?? Int64.min, to ?? Int64.max, limit ?? -1]).map {
                PlaybackEvent(id: $0["id"], trackID: $0["track_id"], playedAt: $0["played_at"], playedMs: $0["played_ms"],
                              durationMs: $0["duration_ms"], title: $0["title"], artist: $0["artist"], album: $0["album"],
                              outcome: $0["outcome"], details: PlaybackEventDetails(row: $0), eventUUID: $0["event_uuid"])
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
            try Int.fetchOne(db, sql: "SELECT count(*) FROM playback_event WHERE played_at < ? AND \(Self.isPlay)", arguments: [before]) ?? 0
        }
    }
}
