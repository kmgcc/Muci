import Foundation
import GRDB
import Synchronization

/// Cancels a running migration at the next batch boundary (design §14.4).
/// Everything committed so far stays; `run()` on the same target resumes.
public final class MigrationControl: Sendable {
    private let flag = Atomic<Bool>(false)
    public init() {}
    public func cancel() { flag.store(true, ordering: .relaxed) }
    public var isCancelled: Bool { flag.load(ordering: .relaxed) }
}

public struct MigrationProgress: Sendable, Equatable {
    public var stage: String
    /// Items finished since the migration first started, of `total` (songs
    /// in "tracks", songs and files in "verify"; both 0 elsewhere).
    public var done: Int
    public var total: Int
}

/// design §14.4 resume when the old library changed while paused: changed
/// tracks are rebuilt by old ID, every stage after the track stage runs
/// again (each is safe to repeat), and a structural change restarts.
extension LegacyMigrator {
    /// Stages that read the track rows; rerun after any re-processing.
    static let stagesAfterTracks = ["segments", "albumTrackNumbers", "albumMotion", "resourceFlags", "playlists", "ordering", "enrichment",
                                    "external", "conversions", "history", "analysis", "retention"]

    /// Drops both stores; `run()` opens them again.
    func closeStores() {
        try? store?.close()
        try? global?.pool.close()
        store = nil
        global = nil
    }

    func checkCancelled() throws {
        if control?.isCancelled == true { throw MigrationError.cancelled }
    }

    /// Before the stages run: nothing to do on a fresh target; otherwise
    /// compare the old library with the manifest recorded at the start.
    /// Returns a restart reason when the target must be discarded.
    func prepareResume() throws -> String? {
        let started = try store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'stage.manifest'")
        } == "done"
        guard started else { return nil }
        switch try Self.resumeDecision(legacyRoot: legacy, target: target) {
        case .unchanged:
            return nil
        case .restart(let reason):
            return reason
        case .reprocess(let paths):
            return try prepareReprocess(paths)
        }
    }

    /// Maps changed old files to old track IDs, removes those tracks (and
    /// their managed files) from the new library and clears the markers of
    /// the stages that must run again.
    func prepareReprocess(_ paths: [String]) throws -> String? {
        var ids: Set<String> = []
        var programs: Set<String> = []
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            switch (parts.first, parts.count) {
            case ("Tracks", 2...):
                ids.insert(parts[1])
            case ("Artists", 2...), ("Albums", 2...):
                // Rows of a removed artist or album may still be referenced.
                if !FileManager.default.fileExists(atPath: legacy.appendingPathComponent("\(parts[0])/\(parts[1])/meta.json").path) {
                    return "\(parts[0]) folder removed: \(parts[1])"
                }
            case ("MediaAssets", 2...):
                // A managed CUE / SACD program: every segment of it.
                programs.insert(parts[1].uppercased())
            case ("Enrichment", 3...) where parts[1] == "Records":
                guard let record = load(url(path), kind: "enrichment") else {
                    // A removed record cannot be traced to its track.
                    return "enrichment record removed or unreadable: \(path)"
                }
                if let key = record["query"]["key"].string, key.hasPrefix("track:") { ids.insert(String(key.dropFirst(6)).uppercased()) }
            default:
                continue  // read again by the stages that run after the tracks
            }
        }
        if !programs.isEmpty {
            ids.formUnion(try store.pool.read { db in
                try String.fetchAll(db, sql: "SELECT id FROM track WHERE media_asset_id IN (SELECT value FROM json_each(?))",
                                    arguments: [LJ(Array(programs)).jsonText])
            })
        }
        ids.formUnion(try tracksSharingPaths(with: ids))
        // Files first, rows second: a crash in between finds the same
        // change again and repeats both steps.
        let (assets, files) = try store.pool.read { db -> ([String], [String]) in
            var assets: [String] = [], files: [String] = []
            for id in ids {
                guard let asset = try String.fetchOne(db, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [id]) else { continue }
                let others = try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE media_asset_id = ? AND id NOT IN (SELECT value FROM json_each(?))",
                                              arguments: [asset, LJ(Array(ids)).jsonText]) ?? 0
                guard others == 0 else { continue }
                assets.append(asset)
                files += try String.fetchAll(db, sql: """
                    SELECT managed_path FROM media_location WHERE media_asset_id = ? AND managed_path IS NOT NULL
                    UNION ALL SELECT managed_path FROM media_companion WHERE media_asset_id = ? AND managed_path IS NOT NULL
                    """, arguments: [asset, asset])
            }
            return (assets, files)
        }
        for file in files { try? FileManager.default.removeItem(at: store.media.url(file)) }
        let afterTracks = try store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'report.afterTracks'")
        }
        try store.pool.write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM track WHERE id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM migration_state WHERE key LIKE ?", arguments: ["vote\u{1}%\u{1}\(id)"])
            }
            for asset in assets { try db.execute(sql: "DELETE FROM media_asset WHERE id = ?", arguments: [asset]) }
            let rerun = ["manifest", "artists", "albums", "reprocess"] + Self.stagesAfterTracks
            for stage in rerun { try db.execute(sql: "DELETE FROM migration_state WHERE key = ?", arguments: ["stage.\(stage)"]) }
            try db.execute(sql: "DELETE FROM migration_state WHERE key = 'phase'")
            // Pending until the reprocess stage has rebuilt them.
            let pending = Set((try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'reprocess.tracks'"))
                .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []).union(ids)
            try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('reprocess.tracks', ?)",
                           arguments: [String(decoding: try JSONEncoder().encode(pending.sorted()), as: UTF8.self)])
            // The report goes back to the end of the first track pass; later
            // stages add their part again.
            if let afterTracks { try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('report', ?)", arguments: [afterTracks]) }
        }
        if let afterTracks, let restored = try? JSONDecoder().decode(MigrationReport.self, from: Data(afterTracks.utf8)) {
            report = restored
        }
        report.reprocessedTracks += ids.count
        return nil
    }

    /// Other songs whose v1 membership names a path one of `ids` holds now.
    /// Rebuilt with it, the path goes to the same song as in a single run,
    /// also when its holder was removed.
    private func tracksSharingPaths(with ids: Set<String>) throws -> Set<String> {
        let (held, others) = try store.pool.read { db -> (Set<String>, [String]) in
            let json = LJ(Array(ids)).jsonText
            let held = try Row.fetchAll(db, sql: """
                SELECT l.source_id, l.relative_path FROM track t
                JOIN media_asset a ON a.id = t.media_asset_id AND a.kind = 'file'
                JOIN media_location l ON l.media_asset_id = a.id AND l.is_primary = 1
                WHERE t.id IN (SELECT value FROM json_each(?)) AND l.source_id IS NOT NULL AND l.relative_path IS NOT NULL
                """, arguments: [json]).map { "\($0["source_id"] as String)/\($0["relative_path"] as String)" }
            let others = try String.fetchAll(db, sql: """
                SELECT t.id FROM track t JOIN media_asset a ON a.id = t.media_asset_id AND a.kind = 'file'
                WHERE t.id NOT IN (SELECT value FROM json_each(?))
                """, arguments: [json])
            return (Set(held), others)
        }
        guard !held.isEmpty else { return [] }
        return Set(others.filter { id in
            autoreleasepool {
                guard let meta = try? LJ.load(url("Tracks/\(id)/meta.json")) else { return false }
                let ref = meta["mediaLocator"]["referenced"]
                guard let source = ref["primarySourceID"].string,
                      let path = ref["sourceMemberships"].array.first(where: { $0["sourceID"].string == source })?["relativePath"].string
                else { return false }
                return held.contains("\(source)/\(path)")
            }
        })
    }

    /// Rebuilds the tracks removed by `prepareReprocess` whose folders still
    /// exist; removed ones stay removed.
    func reprocessTracks() throws {
        var context = try trackContext()
        guard let text = try store.pool.read({ db in
            try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'reprocess.tracks'")
        }), let ids = try? JSONDecoder().decode([String].self, from: Data(text.utf8)), !ids.isEmpty else {
            try reassignAlbums(context)
            return
        }
        let dirs = ids.map { legacy.appendingPathComponent("Tracks/\($0)") }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("meta.json").path) }
        // Rows of a batch never exist yet, so a crash mid-way only repeats
        // the batches after the last commit.
        let done = try store.pool.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM track WHERE id IN (SELECT value FROM json_each(?))", arguments: [text]))
        }
        let remaining = dirs.filter { !done.contains($0.lastPathComponent) }
        try writeTracks(remaining, before: dirs.count - remaining.count, context: &context) { _ in [] }
        try reassignAlbums(context)
        try store.pool.write { db in try db.execute(sql: "DELETE FROM migration_state WHERE key = 'reprocess.tracks'") }
    }

    /// Discards the target and starts again (structural change, > 20 %).
    func restartTarget(reason: String, create: () throws -> LibraryStore) throws {
        try store.close()
        store = nil
        try FileManager.default.removeItem(at: target)
        report = MigrationReport()
        report.legacyRoot = legacy.path
        report.targetRoot = target.path
        report.restartedBecause = reason
        store = try create()
    }
}
