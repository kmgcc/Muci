import Foundation
import GRDB

/// What one file of an import became.
public struct JobItem: Sendable, Equatable {
    public var seq: Int
    public var path: String
    /// `succeeded`, `skipped` or `failed`.
    public var state: String
    /// Every song of the file: a CUE or SACD image has several.
    public var trackIDs: [String]
    /// Why it failed, or `duplicate` for a song that was there already.
    public var error: String?
}

extension LibraryStore {
    /// A page of an import's files in the order they were read; nil when the
    /// job is not known (any more).
    public func jobItems(_ jobID: String, state: String? = nil, offset: Int = 0, limit: Int = 200) throws -> (items: [JobItem], total: Int)? {
        try pool.read { db in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM background_job WHERE id = ? AND kind = 'import'", arguments: [jobID]) == true else { return nil }
            let filter = "job_id = ?1 AND (?2 IS NULL OR state = ?2)"
            let total = try Int.fetchOne(db, sql: "SELECT count(*) FROM background_job_item WHERE \(filter)", arguments: [jobID, state]) ?? 0
            let items = try Row.fetchAll(db, sql: """
                SELECT i.*, (SELECT json_group_array(id) FROM (SELECT id FROM track WHERE media_asset_id = i.media_asset_id ORDER BY segment_index, id)) AS tracks
                FROM background_job_item i WHERE \(filter) ORDER BY seq LIMIT ?3 OFFSET ?4
                """, arguments: [jobID, state, limit, offset]).map { row in
                JobItem(seq: row["seq"], path: row["input"], state: row["state"],
                        trackIDs: (try? JSONDecoder().decode([String].self, from: Data((row["tracks"] as String).utf8))) ?? [], error: row["error"])
            }
            return (items, total)
        }
    }
}
