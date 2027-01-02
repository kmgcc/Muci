import Foundation
import GRDB

/// What an analysis was computed from (design §3.3 `audio_analysis`): a
/// content digest when there is one, otherwise size and modification time.
public struct InputIdentity: Sendable, Equatable {
    public var size: Int64
    public var mtimeNs: Int64
    public var digest: String?

    public init(size: Int64, mtimeNs: Int64, digest: String? = nil) {
        self.size = size
        self.mtimeNs = mtimeNs
        self.digest = digest
    }

    /// Digests decide when both sides have one.
    func matches(_ other: InputIdentity) -> Bool {
        if let digest, let otherDigest = other.digest { return digest == otherDigest }
        return size == other.size && mtimeNs == other.mtimeNs
    }
}

/// The audio one analysis belongs to: an asset, or one CUE / SACD segment
/// of it. Shared media and segments of one file are analysed once each.
public struct AnalysisTarget: Sendable, Hashable {
    public var assetID: String
    /// "" for the whole file, else `<start>+<length>@<timescale>`; segment
    /// numbers change on rescans, ranges do not.
    public var segmentKey: String
    public var input: InputIdentity
    /// A server has it: there is no file here to analyse.
    public var isRemote = false

    /// As `background_job.target_id` names it.
    public var id: String { "\(assetID)|\(segmentKey)" }
    public var job: JobTarget { JobTarget(type: "media_asset", id: id) }
    /// A failed job's payload: another try only once the file changed.
    public var inputKey: String { "\(input.size):\(input.mtimeNs)" }

    public static func == (a: AnalysisTarget, b: AnalysisTarget) -> Bool { a.assetID == b.assetID && a.segmentKey == b.segmentKey }
    public func hash(into hasher: inout Hasher) { hasher.combine(assetID); hasher.combine(segmentKey) }
}

/// One piece of audio to analyse, named by a track that plays it.
public struct AnalysisWork: Sendable, Equatable {
    public var trackID: String
    public var target: AnalysisTarget
}

/// What makes a stored analysis current and useful. The paths are JSON paths
/// into its values.
public struct AnalysisStandard: Sendable {
    public var kind: String
    public var version: Int
    /// Values a current result has; one without the value, such as a result
    /// that says the file cannot be decoded, is current.
    public var expecting: [String: Int]
    /// Values a result with something in it has, none of them zero.
    public var requiring: [String]

    public init(kind: String, version: Int, expecting: [String: Int] = [:], requiring: [String] = []) {
        self.kind = kind
        self.version = version
        self.expecting = expecting
        self.requiring = requiring
    }
}

public struct AnalysisFailure: Sendable, Equatable, Identifiable {
    public var trackID: String
    public var title: String
    public var artist: String
    /// Why the last try failed; nil when the audio itself holds nothing.
    public var message: String?

    public var id: String { trackID }
}

public struct AlignmentWork: Sendable, Equatable {
    public var trackID: String
    public var target: AnalysisTarget
    public var motionHash: String
    public var motionURL: URL

    public var job: JobTarget { JobTarget(type: "media_asset", id: "\(target.id)|\(motionHash)") }
}

public enum StaleReason: String, Sendable { case algorithm, input }

public struct AnalysisRecord: Sendable, Equatable {
    public var kind: String
    public var algorithmVersion: Int
    public var values: Data
    public var analyzedAt: Int64?
}

public struct AlignmentRecord: Sendable, Equatable {
    public var motionHash: String
    public var algorithmVersion: Int
    public var offsetMs: Int64?
    public var matched: Bool
    public var confidence: Double?
}

/// D11: a stored result and whether it still fits. Stale rows are kept
/// and still returned (playback keeps using them) until a recompute
/// replaces them.
public enum Analyzed<Record: Sendable & Equatable>: Sendable, Equatable {
    case current(Record)
    case stale(Record, StaleReason)
    case missing

    public var record: Record? {
        switch self {
        case .current(let record), .stale(let record, _): record
        case .missing: nil
        }
    }
}

/// D11: audio analysis (loudness, waveform, …) and motion artwork
/// alignment, with their invalidation. Results are derived data: writing
/// them does not advance `change_seq` (like thumbnails), and the jobs
/// that compute them run outside any transaction (design §18).
extension LibraryStore {
    // MARK: Targets

    static func segmentKey(start: Int64?, length: Int64?, timescale: Int64?) -> String {
        guard let start else { return "" }
        return "\(start)+\(length ?? 0)@\(timescale ?? 0)"
    }

    private static let targetSQL = """
        SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale,
               \(inputSize), ml.mtime_ns, ml.content_digest, ml.kind AS location_kind
        FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
        """

    /// Of a server's song, which takes up nothing here, the size the server lists.
    private static let inputSize = "CASE ml.kind WHEN 'remote' THEN (SELECT byte_size FROM media_asset WHERE id = ml.media_asset_id) ELSE ml.size END AS size"

    private static func target(_ row: Row) -> AnalysisTarget {
        AnalysisTarget(assetID: row["media_asset_id"],
                       segmentKey: segmentKey(start: row["segment_start"], length: row["segment_length"], timescale: row["segment_timescale"]),
                       input: InputIdentity(size: row["size"], mtimeNs: row["mtime_ns"], digest: row["content_digest"]),
                       isRemote: (row["location_kind"] as String?) == "remote")
    }

    /// The track's audio as it is now (primary location's identity).
    public func analysisTarget(trackID: String) throws -> AnalysisTarget? {
        try pool.read { db in try Row.fetchOne(db, sql: Self.targetSQL + " WHERE t.id = ?", arguments: [trackID]).map(Self.target) }
    }

    /// A server's song as the library has it. `nil`: not here, or the server
    /// does not say how large its file is, so that no result could be told
    /// from one of an earlier file.
    public func analysisTarget(server: String, item: String) throws -> AnalysisWork? {
        try pool.read { db in
            try Row.fetchOne(db, sql: Self.targetSQL + " WHERE ml.server_id = ? AND ml.remote_item_id = ?", arguments: [server, item])
                .map { AnalysisWork(trackID: $0["id"], target: Self.target($0)) }
        }.flatMap { $0.target.input.size > 0 ? $0 : nil }
    }

    // MARK: Audio analysis

    public func analysis(trackID: String, kind: String, currentVersion: Int) throws -> Analyzed<AnalysisRecord> {
        try pool.read { db in
            guard let target = try Row.fetchOne(db, sql: Self.targetSQL + " WHERE t.id = ?", arguments: [trackID]).map(Self.target),
                  let row = try Row.fetchOne(db, sql: """
                      SELECT * FROM audio_analysis WHERE media_asset_id = ? AND segment_key = ? AND kind = ?
                      """, arguments: [target.assetID, target.segmentKey, kind]) else { return .missing }
            let record = AnalysisRecord(kind: kind, algorithmVersion: row["algorithm_version"], values: row["values"] ?? Data(), analyzedAt: row["analyzed_at"])
            return Self.judge(record, version: record.algorithmVersion, currentVersion: currentVersion, stored: Self.storedInput(row), now: target.input)
        }
    }

    private static func storedInput(_ row: Row) -> InputIdentity {
        InputIdentity(size: row["input_size"] ?? -1, mtimeNs: row["input_mtime_ns"] ?? -1, digest: row["input_digest"])
    }

    private static func judge<Record>(_ record: Record, version: Int, currentVersion: Int, stored: InputIdentity, now: InputIdentity) -> Analyzed<Record> {
        if version < currentVersion { return .stale(record, .algorithm) }
        if !stored.matches(now) { return .stale(record, .input) }
        return .current(record)
    }

    /// Saves a result computed from `target.input`. Returns false (and
    /// saves nothing) when the file changed while it was analysed.
    @discardableResult
    public func recordAnalysis(_ target: AnalysisTarget, kind: String, algorithmVersion: Int, values: Data,
                               analyzedAt: Int64 = LibraryStore.nowMs()) throws -> Bool {
        try pool.write { db in
            guard try Self.inputStillCurrent(db, target) else { return false }
            try db.execute(sql: """
                INSERT OR REPLACE INTO audio_analysis (media_asset_id, segment_key, kind, algorithm_version, input_size, input_mtime_ns,
                                                       input_digest, "values", analyzed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [target.assetID, target.segmentKey, kind, algorithmVersion, target.input.size, target.input.mtimeNs,
                                 target.input.digest, values, analyzedAt])
            return true
        }
    }

    static func inputStillCurrent(_ db: Database, _ target: AnalysisTarget) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT \(inputSize), mtime_ns, content_digest FROM media_location ml WHERE media_asset_id = ? AND is_primary = 1",
                                         arguments: [target.assetID]) else { return false }
        return InputIdentity(size: row["size"], mtimeNs: row["mtime_ns"], digest: row["content_digest"]).matches(target.input)
    }

    /// The segment of `t` as `audio_analysis` and `motion_alignment` key it.
    private static let segmentSQL = """
        CASE WHEN t.segment_start IS NULL THEN ''
             ELSE t.segment_start || '+' || coalesce(t.segment_length, 0) || '@' || coalesce(t.segment_timescale, 0) END
        """

    /// Job `j` keeps its target out of a backlog: running, waiting for its
    /// next try, or failed for the file as it still is.
    static let heldBack = """
        (j.state = 'running' OR (j.state = 'queued' AND coalesce(j.next_attempt_at, 0) > :now)
         OR (j.state = 'failed' AND j.payload IS ml.size || ':' || ml.mtime_ns))
        """

    private static func staleAnalysis(_ standard: AnalysisStandard) -> String {
        let mismatched = standard.expecting.sorted { $0.key < $1.key }
            .map { " OR coalesce(json_extract(CAST(a.\"values\" AS TEXT), '\($0.key)'), \($0.value)) != \($0.value)" }.joined()
        return """
            (a.media_asset_id IS NULL OR a.algorithm_version < :version
              OR (a.input_digest IS NOT NULL AND ml.content_digest IS NOT NULL AND a.input_digest != ml.content_digest)
              OR ((a.input_digest IS NULL OR ml.content_digest IS NULL)
                  AND (a.input_size IS NOT ml.size OR a.input_mtime_ns IS NOT ml.mtime_ns))\(mismatched))
            """
    }

    /// The result says there was nothing to measure.
    private static func emptyAnalysis(_ standard: AnalysisStandard) -> String {
        guard !standard.requiring.isEmpty else { return "0" }
        return "(a.media_asset_id IS NOT NULL AND ("
            + standard.requiring.map { "coalesce(json_extract(CAST(a.\"values\" AS TEXT), '\($0)'), 0) = 0" }.joined(separator: " OR ") + "))"
    }

    private static let analysisSourceSQL = """
        FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
        LEFT JOIN audio_analysis a ON a.media_asset_id = t.media_asset_id AND a.kind = :kind AND a.segment_key = \(segmentSQL)
        LEFT JOIN background_job j ON j.kind = :job AND j.target_type = 'media_asset' AND j.state IN ('queued', 'running', 'failed')
          AND j.target_id = t.media_asset_id || '|' || \(segmentSQL)
        WHERE t.availability = 'available' AND ml.kind != 'remote'
        """

    /// Playable audio with no result, or a stale one, each shared file once:
    /// `first` (track IDs), then the songs the user plays most.
    public func analysisBacklog(_ standard: AnalysisStandard, job: JobKind, first: [String] = [], limit: Int,
                                now: Int64 = LibraryStore.nowMs()) throws -> Backlog<AnalysisWork> {
        try pool.read { db in
            let stale = Self.staleAnalysis(standard)
            let source = Self.analysisSourceSQL
            let common: [String: (any DatabaseValueConvertible)?] = ["kind": standard.kind, "version": standard.version, "now": now, "job": job.rawValue]
            let counts = try Row.fetchOne(db, sql: """
                SELECT count(*) AS total, coalesce(sum(stale), 0) AS stale, coalesce(sum(stale AND held), 0) AS held,
                       coalesce(sum(empty AND NOT stale), 0) AS empty FROM (
                  SELECT \(stale) AS stale, \(Self.emptyAnalysis(standard)) AS empty, coalesce(\(Self.heldBack), 0) AS held
                  \(source) GROUP BY t.media_asset_id, \(Self.segmentSQL))
                """, arguments: StatementArguments(common))!
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale, ml.size, ml.mtime_ns, ml.content_digest,
                       max(coalesce(s.preference_score, 0)) AS score
                \(source.replacingOccurrences(of: "WHERE t.availability", with: "LEFT JOIN track_stats s ON s.track_id = t.id WHERE t.availability"))
                  AND \(stale) AND NOT coalesce(\(Self.heldBack), 0)
                GROUP BY t.media_asset_id, \(Self.segmentSQL)
                ORDER BY max(t.id IN (SELECT value FROM json_each(:first))) DESC, score DESC, t.id LIMIT :limit
                """, arguments: StatementArguments(common.merging(["limit": limit, "first": EffectiveMetadata.jsonArray(first)]) { $1 }))
            let total: Int = counts["total"], waiting: Int = counts["stale"], held: Int = counts["held"], empty: Int = counts["empty"]
            return Backlog(items: rows.map { AnalysisWork(trackID: $0["id"], target: Self.target($0)) },
                           completed: total - waiting - empty, remaining: waiting - held, failed: held + empty)
        }
    }

    /// Songs whose audio could not be analysed, by title: their last try
    /// failed, or the result holds nothing.
    public func analysisFailures(_ standard: AnalysisStandard, job: JobKind, limit: Int = 500, now: Int64 = LibraryStore.nowMs()) throws -> [AnalysisFailure] {
        try pool.read { db in
            let stale = Self.staleAnalysis(standard)
            return try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.artist_display, CASE WHEN \(stale) THEN j.last_error END AS message
                \(Self.analysisSourceSQL)
                  AND ((\(stale) AND coalesce(\(Self.heldBack), 0) AND j.state != 'running') OR (NOT \(stale) AND \(Self.emptyAnalysis(standard))))
                ORDER BY t.title_sort, t.id LIMIT :limit
                """, arguments: ["kind": standard.kind, "version": standard.version, "now": now, "job": job.rawValue, "limit": limit])
                .map { AnalysisFailure(trackID: $0["id"], title: $0["title"], artist: $0["artist_display"] ?? "", message: $0["message"]) }
        }
    }

    /// Stored `kind` results of these tracks, current or not.
    public func analyses(_ trackIDs: [String], kind: String, currentVersion: Int) throws -> [String: Analyzed<AnalysisRecord>] {
        try pool.read { db in
            var result: [String: Analyzed<AnalysisRecord>] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale, \(Self.inputSize), ml.mtime_ns, ml.content_digest,
                       a.algorithm_version, a."values", a.analyzed_at, a.input_size, a.input_mtime_ns, a.input_digest
                FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                JOIN audio_analysis a ON a.media_asset_id = t.media_asset_id AND a.kind = ? AND a.segment_key = \(Self.segmentSQL)
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [kind, EffectiveMetadata.jsonArray(trackIDs)]) {
                let record = AnalysisRecord(kind: kind, algorithmVersion: row["algorithm_version"], values: row["values"] ?? Data(), analyzedAt: row["analyzed_at"])
                result[row["id"]] = Self.judge(record, version: record.algorithmVersion, currentVersion: currentVersion,
                                               stored: Self.storedInput(row), now: Self.target(row).input)
            }
            return result
        }
    }

    // MARK: Motion alignment

    /// The alignment of this track's audio with one motion video.
    public func alignment(trackID: String, motionHash: String, currentVersion: Int) throws -> Analyzed<AlignmentRecord> {
        try pool.read { db in
            guard let target = try Row.fetchOne(db, sql: Self.targetSQL + " WHERE t.id = ?", arguments: [trackID]).map(Self.target),
                  let row = try Row.fetchOne(db, sql: """
                      SELECT * FROM motion_alignment WHERE media_asset_id = ? AND segment_key = ? AND motion_hash = ?
                      """, arguments: [target.assetID, target.segmentKey, motionHash]) else { return .missing }
            let record = AlignmentRecord(motionHash: motionHash, algorithmVersion: row["algorithm_version"], offsetMs: row["offset_ms"],
                                         matched: row["matched"], confidence: row["confidence"])
            return Self.judge(record, version: record.algorithmVersion, currentVersion: currentVersion, stored: Self.storedInput(row), now: target.input)
        }
    }

    /// A video replaced by another simply has no row for the new hash; the
    /// old rows go with their `motion_artwork` (cascade).
    @discardableResult
    public func recordAlignment(_ target: AnalysisTarget, motionHash: String, algorithmVersion: Int, offsetMs: Int64?, matched: Bool,
                                confidence: Double?, analyzedAt: Int64 = LibraryStore.nowMs()) throws -> Bool {
        try pool.write { db in
            guard try Self.inputStillCurrent(db, target),
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM motion_artwork WHERE hash = ?", arguments: [motionHash]) == true else { return false }
            try db.execute(sql: """
                INSERT OR REPLACE INTO motion_alignment (media_asset_id, segment_key, motion_hash, algorithm_version, input_size, input_mtime_ns,
                                                         input_digest, offset_ms, matched, confidence, analyzed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [target.assetID, target.segmentKey, motionHash, algorithmVersion, target.input.size, target.input.mtimeNs,
                                 target.input.digest, offsetMs, matched, confidence, analyzedAt])
            return true
        }
    }

    /// Audio and the music video its track shows (its own, else its
    /// album's) with no alignment or a stale one. A short loop has nothing
    /// to align with: only a video about as long as the song counts.
    /// `track`: only this one, which a server may have, as its audio is at hand.
    public func alignmentBacklog(currentVersion: Int, limit: Int, track: String? = nil, now: Int64 = LibraryStore.nowMs()) throws -> Backlog<AlignmentWork> {
        try pool.read { db in
            let length = "coalesce(m.duration_ms, shown.loop_ms, 0)"
            let rows = try Row.fetchAll(db, sql: """
                WITH shown AS (
                  SELECT t.id AS track_id, l.motion_hash, l.loop_duration_ms AS loop_ms FROM track t
                  JOIN motion_link l ON l.owner_type = 'track' AND l.owner_id = t.id WHERE l.motion_hash IS NOT NULL
                  UNION
                  SELECT t.id, l.motion_hash, l.loop_duration_ms FROM track t JOIN motion_link l ON l.owner_type = 'album' AND l.owner_id = t.album_id
                  WHERE l.motion_hash IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM motion_link own WHERE own.owner_type = 'track' AND own.owner_id = t.id)
                )
                SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale, \(Self.inputSize), ml.mtime_ns, ml.content_digest,
                       shown.motion_hash, m.ext, a.algorithm_version, a.input_size, a.input_mtime_ns, a.input_digest, a.media_asset_id AS aligned,
                       coalesce(\(Self.heldBack), 0) AS held
                FROM shown JOIN track t ON t.id = shown.track_id JOIN motion_artwork m ON m.hash = shown.motion_hash
                JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                LEFT JOIN motion_alignment a ON a.media_asset_id = t.media_asset_id AND a.motion_hash = shown.motion_hash AND a.segment_key = \(Self.segmentSQL)
                LEFT JOIN background_job j ON j.kind = 'motion.align' AND j.target_type = 'media_asset' AND j.state IN ('queued', 'running', 'failed')
                  AND j.target_id = t.media_asset_id || '|' || \(Self.segmentSQL) || '|' || shown.motion_hash
                WHERE t.availability = 'available' AND CASE WHEN :track IS NULL THEN ml.kind != 'remote' ELSE t.id = :track END AND t.duration_ms >= 30000 AND \(length) >= 60000
                  AND abs(\(length) - t.duration_ms) <= max(20000, t.duration_ms / 5)
                ORDER BY t.id, shown.motion_hash
                """, arguments: ["now": now, "track": track])
            var seen = Set<String>()
            var backlog = Backlog<AlignmentWork>()
            for row in rows {
                let target = Self.target(row)
                let hash: String = row["motion_hash"]
                guard seen.insert("\(target.id)|\(hash)").inserted else { continue }
                let current = (row["aligned"] as String?) != nil && (row["algorithm_version"] as Int) >= currentVersion
                    && Self.storedInput(row).matches(target.input)
                if current { backlog.completed += 1; continue }
                if row["held"] as Bool { backlog.failed += 1; continue }
                backlog.remaining += 1
                if backlog.items.count < limit {
                    backlog.items.append(AlignmentWork(trackID: row["id"], target: target, motionHash: hash,
                                                       motionURL: self.motion.url(hash: hash, ext: row["ext"])))
                }
            }
            return backlog
        }
    }
}
