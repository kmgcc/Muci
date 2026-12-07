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

    public static func == (a: AnalysisTarget, b: AnalysisTarget) -> Bool { a.assetID == b.assetID && a.segmentKey == b.segmentKey }
    public func hash(into hasher: inout Hasher) { hasher.combine(assetID); hasher.combine(segmentKey) }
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
               ml.size, ml.mtime_ns, ml.content_digest
        FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
        """

    private static func target(_ row: Row) -> AnalysisTarget {
        AnalysisTarget(assetID: row["media_asset_id"],
                       segmentKey: segmentKey(start: row["segment_start"], length: row["segment_length"], timescale: row["segment_timescale"]),
                       input: InputIdentity(size: row["size"], mtimeNs: row["mtime_ns"], digest: row["content_digest"]))
    }

    /// The track's audio as it is now (primary location's identity).
    public func analysisTarget(trackID: String) throws -> AnalysisTarget? {
        try pool.read { db in try Row.fetchOne(db, sql: Self.targetSQL + " WHERE t.id = ?", arguments: [trackID]).map(Self.target) }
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

    private static func inputStillCurrent(_ db: Database, _ target: AnalysisTarget) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT size, mtime_ns, content_digest FROM media_location WHERE media_asset_id = ? AND is_primary = 1",
                                         arguments: [target.assetID]) else { return false }
        return InputIdentity(size: row["size"], mtimeNs: row["mtime_ns"], digest: row["content_digest"]).matches(target.input)
    }

    /// Playable audio with no `kind` result, or a stale one.
    public func staleAnalyses(kind: String, currentVersion: Int, limit: Int = 500) throws -> [AnalysisTarget] {
        try pool.read { db in
            var seen = Set<AnalysisTarget>()
            var result: [AnalysisTarget] = []
            let rows = try Row.fetchCursor(db, sql: Self.targetSQL + """
                 LEFT JOIN audio_analysis a ON a.media_asset_id = t.media_asset_id AND a.kind = ?
                   AND a.segment_key = CASE WHEN t.segment_start IS NULL THEN ''
                       ELSE t.segment_start || '+' || coalesce(t.segment_length, 0) || '@' || coalesce(t.segment_timescale, 0) END
                WHERE t.availability = 'available' AND (a.media_asset_id IS NULL OR a.algorithm_version < ?
                  OR (a.input_digest IS NOT NULL AND ml.content_digest IS NOT NULL AND a.input_digest != ml.content_digest)
                  OR ((a.input_digest IS NULL OR ml.content_digest IS NULL)
                      AND (a.input_size IS NOT ml.size OR a.input_mtime_ns IS NOT ml.mtime_ns)))
                ORDER BY t.id
                """, arguments: [kind, currentVersion])
            while result.count < limit, let row = try rows.next() {
                let target = Self.target(row)
                if seen.insert(target).inserted { result.append(target) }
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

    /// Pairs of audio and the motion videos its track shows (its own, else
    /// its album's) that have no alignment or a stale one.
    public func staleAlignments(currentVersion: Int, limit: Int = 500) throws -> [(target: AnalysisTarget, motionHash: String)] {
        try pool.read { db in
            var seen = Set<String>()
            var result: [(AnalysisTarget, String)] = []
            let rows = try Row.fetchCursor(db, sql: """
                WITH shown AS (
                  SELECT t.id AS track_id, ml.motion_hash FROM track t JOIN motion_link ml ON ml.owner_type = 'track' AND ml.owner_id = t.id
                  WHERE ml.motion_hash IS NOT NULL
                  UNION
                  SELECT t.id, ml.motion_hash FROM track t JOIN motion_link ml ON ml.owner_type = 'album' AND ml.owner_id = t.album_id
                  WHERE ml.motion_hash IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM motion_link own WHERE own.owner_type = 'track' AND own.owner_id = t.id)
                )
                SELECT t.id, t.media_asset_id, t.segment_start, t.segment_length, t.segment_timescale, loc.size, loc.mtime_ns, loc.content_digest,
                       shown.motion_hash, a.algorithm_version, a.input_size, a.input_mtime_ns, a.input_digest, a.media_asset_id AS aligned
                FROM shown JOIN track t ON t.id = shown.track_id
                JOIN media_location loc ON loc.media_asset_id = t.media_asset_id AND loc.is_primary = 1
                LEFT JOIN motion_alignment a ON a.media_asset_id = t.media_asset_id AND a.motion_hash = shown.motion_hash
                  AND a.segment_key = CASE WHEN t.segment_start IS NULL THEN ''
                      ELSE t.segment_start || '+' || coalesce(t.segment_length, 0) || '@' || coalesce(t.segment_timescale, 0) END
                WHERE t.availability = 'available'
                ORDER BY t.id, shown.motion_hash
                """)
            while result.count < limit, let row = try rows.next() {
                let target = Self.target(row)
                let hash: String = row["motion_hash"]
                let stale = (row["aligned"] as String?) == nil
                    || (row["algorithm_version"] as Int) < currentVersion
                    || !Self.storedInput(row).matches(target.input)
                guard stale, seen.insert("\(target.assetID)|\(target.segmentKey)|\(hash)").inserted else { continue }
                result.append((target, hash))
            }
            return result
        }
    }

    // MARK: Jobs (design §18)

    /// Queues one job per stale target; a target already queued or running
    /// keeps its job (partial unique index). Returns how many were added.
    @discardableResult
    public func queueAnalysisJobs(kind: String, targets: [AnalysisTarget], now: Int64 = LibraryStore.nowMs()) throws -> Int {
        guard !targets.isEmpty else { return 0 }
        return try pool.write { db in
            var added = 0
            for target in targets {
                let payload = String(decoding: try JSONEncoder().encode(["assetID": target.assetID, "segmentKey": target.segmentKey]), as: UTF8.self)
                try db.execute(sql: """
                    INSERT OR IGNORE INTO background_job (id, kind, target_type, target_id, state, payload, created_at)
                    VALUES (?, ?, 'media_asset', ?, 'queued', ?, ?)
                    """, arguments: [UUID().uuidString, kind, "\(target.assetID)|\(target.segmentKey)", payload, now])
                added += db.changesCount
            }
            return added
        }
    }
}
