import Foundation
import GRDB

/// One audio file whose codec, bitrate and resolution are to be read.
public struct AudioPropertiesWork: Sendable, Equatable {
    /// A track that plays it.
    public var trackID: String
    public var target: AnalysisTarget
}

/// Technical properties of audio files that came into the library without
/// them, such as those of migrated libraries. A file has been read once its
/// codec is known; failed tries, and files to be read once more, are in the
/// job queue (design §18).
extension LibraryStore {
    private static let audioPropertiesRevisionKey = "audio.properties.revision"

    /// Queues every file already read when that was by a reader older than
    /// `revision`. What is stored stays until its file has been read again.
    public func rereadAudioProperties(revision: Int, now: Int64 = LibraryStore.nowMs()) throws {
        func isCurrent(_ db: Database) throws -> Bool {
            try Int.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [Self.audioPropertiesRevisionKey]) ?? 1 >= revision
        }
        if try pool.read(isCurrent) { return }
        try pool.write { db in
            if try isCurrent(db) { return }
            let kind = JobKind.readAudioProperties.rawValue
            try db.execute(sql: """
                DELETE FROM background_job WHERE kind = ? AND state NOT IN ('queued', 'running')
                """, arguments: [kind])
            try db.execute(sql: """
                INSERT OR IGNORE INTO background_job (id, kind, target_type, target_id, state, created_at)
                SELECT hex(randomblob(16)), ?, 'media_asset', id || '|', 'queued', ? FROM media_asset WHERE codec IS NOT NULL
                """, arguments: [kind, now])
            try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES (?, ?)",
                           arguments: [Self.audioPropertiesRevisionKey, revision])
        }
    }

    /// Playable files whose codec is unknown or that are queued to be read
    /// again, each file once. Songs only a server has are left out: there is
    /// no file here to read.
    public func audioPropertiesBacklog(limit: Int, now: Int64 = LibraryStore.nowMs()) throws -> Backlog<AudioPropertiesWork> {
        try pool.read { db in
            let source = """
                FROM media_asset a JOIN media_location ml ON ml.media_asset_id = a.id AND ml.is_primary = 1
                LEFT JOIN background_job j ON j.kind = :job AND j.target_type = 'media_asset' AND j.state IN ('queued', 'running', 'failed')
                  AND j.target_id = a.id || '|'
                WHERE ml.kind != 'remote' AND EXISTS (SELECT 1 FROM track t WHERE t.media_asset_id = a.id AND t.availability = 'available')
                """
            let common: [String: (any DatabaseValueConvertible)?] = ["job": JobKind.readAudioProperties.rawValue, "now": now]
            let counts = try Row.fetchOne(db, sql: """
                SELECT count(*) AS total, coalesce(sum(unread), 0) AS unread, coalesce(sum(unread AND held), 0) AS held FROM (
                  SELECT (a.codec IS NULL OR j.id IS NOT NULL) AS unread, coalesce(\(Self.heldBack), 0) AS held \(source))
                """, arguments: StatementArguments(common))!
            let items = try Row.fetchAll(db, sql: """
                SELECT a.id, ml.size, ml.mtime_ns, ml.content_digest,
                       (SELECT min(t.id) FROM track t WHERE t.media_asset_id = a.id AND t.availability = 'available') AS track_id
                \(source) AND (a.codec IS NULL OR j.id IS NOT NULL) AND NOT coalesce(\(Self.heldBack), 0)
                ORDER BY a.id LIMIT :limit
                """, arguments: StatementArguments(common.merging(["limit": limit]) { $1 })).map {
                AudioPropertiesWork(trackID: $0["track_id"], target: AnalysisTarget(
                    assetID: $0["id"], segmentKey: "",
                    input: InputIdentity(size: $0["size"], mtimeNs: $0["mtime_ns"], digest: $0["content_digest"])))
            }
            let total: Int = counts["total"], unread: Int = counts["unread"], held: Int = counts["held"]
            return Backlog(items: items, completed: total - unread, remaining: unread - held, failed: held)
        }
    }

    /// Saves what the files say. One that changed while it was read is left
    /// for the next try.
    @discardableResult
    public func recordAudioProperties(_ read: [(target: AnalysisTarget, audio: ImportedAudio)]) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            for (target, audio) in read {
                guard try Self.inputStillCurrent(db, target) else { continue }
                let stored = try Row.fetchOne(db, sql: "SELECT \(Self.audioPropertyColumns) FROM media_asset a WHERE a.id = ?",
                                              arguments: [target.assetID]).map(ImportedAudio.init(row:))
                if stored == audio { continue }
                try Self.putAudioProperties(db, audio, asset: target.assetID)
                for track in try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id = ?", arguments: [target.assetID]) {
                    context.trackUpdated(track, [.display])
                }
            }
        }
    }

    /// Columns of `media_asset a` that `ImportedAudio(row:)` reads.
    static let audioPropertyColumns = "a.format, a.codec, a.bitrate, a.sample_rate, a.bit_depth, a.channels, a.decoded_sample_rate, a.is_lossless"

    static func putAudioProperties(_ db: Database, _ audio: ImportedAudio, asset: String) throws {
        try db.execute(sql: """
            UPDATE media_asset SET format = coalesce(?, format), codec = ?, bitrate = ?, sample_rate = ?, bit_depth = ?, channels = ?,
              decoded_sample_rate = ?, is_lossless = ? WHERE id = ?
            """, arguments: [audio.format, audio.codec, audio.bitrateKbps, audio.sampleRate, audio.bitDepth, audio.channels,
                             audio.decodedSampleRate, audio.isLossless, asset])
    }
}

extension ImportedAudio {
    init(row: Row) {
        self.init(format: row["format"], codec: row["codec"], bitrateKbps: row["bitrate"], sampleRate: row["sample_rate"], bitDepth: row["bit_depth"],
                  channels: row["channels"], decodedSampleRate: row["decoded_sample_rate"], isLossless: row["is_lossless"])
    }
}
