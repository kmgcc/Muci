import Foundation
import GRDB

/// design §18: kinds of background work. One table, one queue.
public struct JobKind: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    /// Lyrics, cover and metadata of a track just imported.
    public static let enrichTrack: JobKind = "enrich.track"
    /// Catalog details and motion artwork, looked up while idle.
    public static let scanCatalog: JobKind = "enrich.catalog"
    public static let enrichAlbum: JobKind = "enrich.album"
    public static let enrichArtist: JobKind = "enrich.artist"
    public static let renovateArtwork: JobKind = "artwork.renovate"
    public static let alignMotion: JobKind = "motion.align"
    public static let analyzeLoudness: JobKind = "analysis.loudness"

    public static let enrichment: [JobKind] = [.enrichTrack, .enrichAlbum, .enrichArtist]
}

public struct JobTarget: Hashable, Sendable {
    public var type: String
    public var id: String

    public init(type: String, id: String) {
        self.type = type
        self.id = id
    }

    public static func track(_ id: String) -> JobTarget { JobTarget(type: "track", id: id) }
    public static func album(_ id: String) -> JobTarget { JobTarget(type: "album", id: id) }
    public static func artist(_ id: String) -> JobTarget { JobTarget(type: "artist", id: id) }
}

public struct JobRequest: Sendable {
    /// Songs just imported: before the backlog, after what the user asks for.
    public static let importPriority = 10
    public static let userPriority = 20

    public var kind: JobKind
    public var target: JobTarget?
    /// Higher runs first: work the user waits for above the backlog.
    public var priority: Int
    public var payload: String?

    public init(kind: JobKind, target: JobTarget?, priority: Int = 0, payload: String? = nil) {
        self.kind = kind
        self.target = target
        self.priority = priority
        self.payload = payload
    }
}

public struct Job: Sendable, Equatable, Identifiable {
    public enum State: String, Sendable, CaseIterable {
        case queued, running, succeeded, failed, partial, cancelled
        /// The target changed under the work, or needs it no more (§18).
        case skipped

        public var isFinal: Bool { self != .queued && self != .running }
    }

    public var id: String
    public var kind: JobKind
    public var target: JobTarget?
    public var state: State
    public var priority: Int
    public var attempts: Int
    public var nextAttemptAt: Int64?
    public var payload: String?
    public var result: String?
    public var lastError: String?
    public var createdAt: Int64
    public var updatedAt: Int64?

    init?(row: Row) {
        guard let state = State(rawValue: row["state"]) else { return nil }
        id = row["id"]
        kind = JobKind(rawValue: row["kind"])
        target = (row["target_type"] as String?).flatMap { type in (row["target_id"] as String?).map { JobTarget(type: type, id: $0) } }
        self.state = state
        priority = row["priority"]
        attempts = row["attempts"]
        nextAttemptAt = row["next_attempt_at"]
        payload = row["payload"]
        result = row["result"]
        lastError = row["last_error"]
        createdAt = row["created_at"]
        updatedAt = row["updated_at"]
    }
}

public struct JobCounts: Sendable, Equatable {
    public var queued = 0
    public var running = 0
    public var succeeded = 0
    public var failed = 0

    public init() {}
    public var outstanding: Int { queued + running }
}

public enum JobFailure: Sendable, Equatable {
    /// Retried while attempts are left: `attempts` so far, next try at.
    case willRetry(at: Int64)
    case gaveUp
}

/// The job queue (design §18). Claiming leases a job to one session
/// generation; the work itself runs outside any transaction and writes its
/// result through commands. Job rows do not advance `change_seq`: they
/// describe work, not the library.
extension LibraryStore {
    public static let jobAttemptLimit = 5
    public static let jobLeaseMs: Int64 = 10 * 60 * 1000
    public static let jobRetentionMs: Int64 = 30 * 24 * 3600 * 1000

    /// Wait before the next try after `attempts` failures (v1 completion).
    public static func jobRetryDelayMs(after attempts: Int) -> Int64 {
        switch attempts {
        case ...1: 10 * 60_000
        case 2: 60 * 60_000
        case 3: 6 * 60 * 60_000
        default: 24 * 60 * 60_000
        }
    }

    // MARK: Queueing

    /// Queues the work. A target already queued or running keeps its one
    /// job; a higher priority or a retry the user asked for moves it up.
    /// A finished or failed record of the same target is replaced, or with
    /// `unlessRecorded` answers the request: that was tried lately.
    @discardableResult
    public func enqueueJobs(_ requests: [JobRequest], unlessRecorded: Bool = false, now: Int64 = LibraryStore.nowMs()) throws -> Int {
        guard !requests.isEmpty else { return 0 }
        return try pool.write { db in
            var added = 0
            for request in requests {
                if let target = request.target {
                    if unlessRecorded, try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (SELECT 1 FROM background_job WHERE kind = ? AND target_type = ? AND target_id = ?)
                        """, arguments: [request.kind.rawValue, target.type, target.id]) == true { continue }
                    try db.execute(sql: """
                        DELETE FROM background_job WHERE kind = ? AND target_type = ? AND target_id = ? AND state NOT IN ('queued', 'running')
                        """, arguments: [request.kind.rawValue, target.type, target.id])
                    try db.execute(sql: """
                        UPDATE background_job SET priority = max(priority, ?), next_attempt_at = NULL, updated_at = ?
                        WHERE kind = ? AND target_type = ? AND target_id = ? AND state = 'queued' AND priority <= ?
                        """, arguments: [request.priority, now, request.kind.rawValue, target.type, target.id, request.priority])
                }
                try db.execute(sql: """
                    INSERT OR IGNORE INTO background_job (id, kind, target_type, target_id, state, priority, payload, created_at)
                    VALUES (?, ?, ?, ?, 'queued', ?, ?, ?)
                    """, arguments: [UUID().uuidString, request.kind.rawValue, request.target?.type, request.target?.id,
                                     request.priority, request.payload, now])
                added += db.changesCount
            }
            return added
        }
    }

    // MARK: Leases

    /// Takes the next due job of these kinds for `generation`.
    public func claimJob(_ kinds: [JobKind], generation: String, minimumPriority: Int = .min,
                         now: Int64 = LibraryStore.nowMs()) throws -> Job? {
        try pool.write { db in
            guard let id = try String.fetchOne(db, sql: """
                SELECT id FROM background_job
                WHERE state = 'queued' AND kind IN (SELECT value FROM json_each(?)) AND priority >= ? AND coalesce(next_attempt_at, 0) <= ?
                ORDER BY priority DESC, coalesce(next_attempt_at, 0), created_at, rowid LIMIT 1
                """, arguments: [Self.kindList(kinds), minimumPriority, now]) else { return nil }
            return try Self.lease(db, id: id, generation: generation, now: now)
        }
    }

    /// Takes the job of one target, creating it when there is none: backlog
    /// work gets a row only once it starts. `nil` when someone has it.
    public func claimJob(_ kind: JobKind, for target: JobTarget, generation: String, payload: String? = nil,
                         now: Int64 = LibraryStore.nowMs()) throws -> Job? {
        try pool.write { db in
            let active = try Row.fetchOne(db, sql: """
                SELECT id, state FROM background_job WHERE kind = ? AND target_type = ? AND target_id = ? AND state IN ('queued', 'running')
                """, arguments: [kind.rawValue, target.type, target.id])
            if let active {
                guard (active["state"] as String) == "queued" else { return nil }
                if let payload {
                    try db.execute(sql: "UPDATE background_job SET payload = ? WHERE id = ?", arguments: [payload, active["id"] as String])
                }
                return try Self.lease(db, id: active["id"], generation: generation, now: now)
            }
            try db.execute(sql: "DELETE FROM background_job WHERE kind = ? AND target_type = ? AND target_id = ?",
                           arguments: [kind.rawValue, target.type, target.id])
            let id = UUID().uuidString
            try db.execute(sql: """
                INSERT INTO background_job (id, kind, target_type, target_id, state, payload, created_at) VALUES (?, ?, ?, ?, 'queued', ?, ?)
                """, arguments: [id, kind.rawValue, target.type, target.id, payload, now])
            return try Self.lease(db, id: id, generation: generation, now: now)
        }
    }

    private static func lease(_ db: Database, id: String, generation: String, now: Int64) throws -> Job? {
        try Row.fetchOne(db, sql: """
            UPDATE background_job SET state = 'running', lease_generation = ?, lease_expires_at = ?, updated_at = ? WHERE id = ? RETURNING *
            """, arguments: [generation, now + jobLeaseMs, now, id]).flatMap(Job.init(row:))
    }

    /// Ends a job. `false`: the lease is no longer this session's.
    @discardableResult
    public func finishJob(_ id: String, generation: String, as state: Job.State = .succeeded, result: String? = nil,
                          error: String? = nil, now: Int64 = LibraryStore.nowMs()) throws -> Bool {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET state = ?, result = ?, last_error = ?, next_attempt_at = NULL,
                  lease_generation = NULL, lease_expires_at = NULL, updated_at = ?
                WHERE id = ? AND state = 'running' AND lease_generation = ?
                """, arguments: [state.rawValue, result, error, now, id, generation])
            return db.changesCount > 0
        }
    }

    /// Ends backlog work whose result is its own record (an analysis, a
    /// scan): the job row goes.
    public func completeJob(_ id: String, generation: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM background_job WHERE id = ? AND state = 'running' AND lease_generation = ?", arguments: [id, generation])
        }
    }

    /// Records a failed try: queued again later, or failed for good.
    @discardableResult
    public func failJob(_ id: String, generation: String, error: String, retryable: Bool = true,
                        now: Int64 = LibraryStore.nowMs()) throws -> JobFailure {
        try pool.write { db in
            let attempts = (try Int.fetchOne(db, sql: "SELECT attempts FROM background_job WHERE id = ?", arguments: [id]) ?? 0) + 1
            let retry = retryable && attempts < Self.jobAttemptLimit
            let next = now + Self.jobRetryDelayMs(after: attempts)
            try db.execute(sql: """
                UPDATE background_job SET state = ?, attempts = ?, next_attempt_at = ?, last_error = ?,
                  lease_generation = NULL, lease_expires_at = NULL, updated_at = ?
                WHERE id = ? AND state = 'running' AND lease_generation = ?
                """, arguments: [retry ? "queued" : "failed", attempts, retry ? next : nil, error, now, id, generation])
            return retry ? .willRetry(at: next) : .gaveUp
        }
    }

    /// Puts back work that was stopped, not failed.
    public func releaseJob(_ id: String, generation: String, now: Int64 = LibraryStore.nowMs()) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET state = 'queued', lease_generation = NULL, lease_expires_at = NULL, updated_at = ?
                WHERE id = ? AND state = 'running' AND lease_generation = ?
                """, arguments: [now, id, generation])
        }
    }

    /// At open: what another generation was running was cut off (§18).
    @discardableResult
    public func recoverJobs(generation: String, now: Int64 = LibraryStore.nowMs()) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET attempts = attempts + 1, lease_generation = NULL, lease_expires_at = NULL, updated_at = ?1,
                  state = CASE WHEN attempts + 1 >= ?2 THEN 'failed' ELSE 'queued' END, last_error = 'interrupted'
                WHERE state = 'running' AND lease_generation IS NOT ?3 AND kind != 'import' AND kind NOT GLOB 'automation.*'
                """, arguments: [now, Self.jobAttemptLimit, generation])
            return db.changesCount
        }
    }

    // MARK: Control

    /// Failed work of these kinds, and work waiting for its next try, is due now.
    @discardableResult
    public func retryFailedJobs(_ kinds: [JobKind], now: Int64 = LibraryStore.nowMs()) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET state = 'queued', attempts = 0, next_attempt_at = NULL, updated_at = ?
                WHERE kind IN (SELECT value FROM json_each(?)) AND (state = 'failed' OR (state = 'queued' AND next_attempt_at IS NOT NULL))
                """, arguments: [now, Self.kindList(kinds)])
            return db.changesCount
        }
    }

    @discardableResult
    public func cancelJobs(_ kinds: [JobKind], targets: [String]? = nil, now: Int64 = LibraryStore.nowMs()) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET state = 'cancelled', updated_at = ? WHERE kind IN (SELECT value FROM json_each(?)) AND state = 'queued'
                """ + (targets == nil ? "" : " AND target_id IN (SELECT value FROM json_each(?))"),
                arguments: targets == nil ? [now, Self.kindList(kinds)] : [now, Self.kindList(kinds), EffectiveMetadata.jsonArray(targets!)])
            return db.changesCount
        }
    }

    /// Finished records older than 30 days (§18).
    @discardableResult
    public func cleanUpJobs(now: Int64 = LibraryStore.nowMs()) throws -> Int {
        try pool.write { db in
            try db.execute(sql: """
                DELETE FROM background_job WHERE state NOT IN ('queued', 'running') AND coalesce(updated_at, created_at) < ?
                """, arguments: [now - Self.jobRetentionMs])
            return db.changesCount
        }
    }

    // MARK: Reading

    public func job(_ id: String) throws -> Job? {
        try pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM background_job WHERE id = ?", arguments: [id]).flatMap(Job.init(row:)) }
    }

    public func jobs(_ kinds: [JobKind], states: [Job.State] = Job.State.allCases, minimumPriority: Int = .min,
                     offset: Int = 0, limit: Int = 100) throws -> [Job] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM background_job WHERE kind IN (SELECT value FROM json_each(?)) AND state IN (SELECT value FROM json_each(?)) AND priority >= ?
                ORDER BY state != 'running', priority DESC, created_at, rowid LIMIT ? OFFSET ?
                """, arguments: [Self.kindList(kinds), EffectiveMetadata.jsonArray(states.map(\.rawValue)), minimumPriority, limit, offset])
                .compactMap(Job.init(row:))
        }
    }

    public func jobCounts(_ kinds: [JobKind], minimumPriority: Int = .min, since: Int64 = 0) throws -> JobCounts {
        try pool.read { db in
            var counts = JobCounts()
            for row in try Row.fetchAll(db, sql: """
                SELECT state, count(*) AS n FROM background_job WHERE kind IN (SELECT value FROM json_each(?)) AND priority >= ? AND created_at >= ? GROUP BY state
                """, arguments: [Self.kindList(kinds), minimumPriority, since]) {
                let n: Int = row["n"]
                switch Job.State(rawValue: row["state"]) {
                case .queued: counts.queued += n
                case .running: counts.running += n
                case .failed: counts.failed += n
                case .succeeded, .partial, .skipped: counts.succeeded += n
                case .cancelled, nil: break
                }
            }
            return counts
        }
    }

    public func hasDueJob(_ kinds: [JobKind], minimumPriority: Int = .min, now: Int64 = LibraryStore.nowMs()) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT 1 FROM background_job WHERE state = 'queued' AND kind IN (SELECT value FROM json_each(?)) AND priority >= ? AND coalesce(next_attempt_at, 0) <= ? LIMIT 1
                """, arguments: [Self.kindList(kinds), minimumPriority, now]) == true
        }
    }

    /// When the earliest job waiting for another try becomes due.
    public func nextJobRetry(_ kinds: [JobKind]) throws -> Int64? {
        try pool.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT min(next_attempt_at) FROM background_job WHERE state = 'queued' AND next_attempt_at IS NOT NULL AND kind IN (SELECT value FROM json_each(?))
                """, arguments: [Self.kindList(kinds)])
        }
    }

    static func kindList(_ kinds: [JobKind]) -> String { EffectiveMetadata.jsonArray(kinds.map(\.rawValue)) }
}
