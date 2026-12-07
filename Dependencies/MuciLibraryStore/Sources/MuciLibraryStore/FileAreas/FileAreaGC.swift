import Foundation
import GRDB

/// Hashes in use by playback, skins, import, backup or migration (§10.4).
public final class InUseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    public init() {}
    public func acquire(_ hash: String) { lock.lock(); counts[hash, default: 0] += 1; lock.unlock() }
    public func release(_ hash: String) {
        lock.lock(); defer { lock.unlock() }
        if let n = counts[hash] { counts[hash] = n > 1 ? n - 1 : nil }
    }
    public func contains(_ hash: String) -> Bool { lock.lock(); defer { lock.unlock() }; return counts[hash] != nil }
}

public struct GCReport: Sendable, Equatable {
    public var deleted: [String] = []
    public var cancelledReferenced: [String] = []
    public var heldByBackup: [String] = []
    public var heldInUse: [String] = []
    public var notDue: Int = 0
    /// Size or content no longer matches the name: left in place (§7.3).
    public var identityMismatch: [String] = []
    public var freedBytes: Int64 = 0
}

/// §7: `Artwork/` and `Motion/` file areas — links, grace-period GC,
/// identity checks, recovery and missing-file checks.
extension LibraryStore {
    public static let gcGraceMs: Int64 = 24 * 3600 * 1000

    public enum Area: String, Sendable { case artwork = "Artwork", motion = "Motion" }

    func area(_ area: Area) -> HashFileArea { area == .artwork ? artwork : motion }

    // MARK: Durable commits (§9.6)

    /// Commits `body` with `synchronous = FULL` and `fullfsync = ON`, then
    /// returns the writer to `NORMAL`. Destructive file work starts only
    /// after this returns.
    package func durableWrite<T: Sendable>(_ body: @Sendable (Database) throws -> T) throws -> T {
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
            defer { try? db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF") }
            var result: T?
            try db.inTransaction(.immediate) {
                result = try body(db)
                return .commit
            }
            return result!
        }
    }

    // MARK: Storing and linking

    /// §7.2 write order: intent, staging copy + rename, then rows and link.
    public func storeArtworkFile(at file: URL) throws -> String {
        let opID = UUID().uuidString
        let ext = file.pathExtension.isEmpty ? "img" : file.pathExtension.lowercased()
        try pool.write { db in
            try db.execute(sql: "INSERT INTO pending_file_operation (id, kind, state, payload, created_at) VALUES (?, 'asset_file_write', 'prepared', ?, ?)",
                           arguments: [opID, "{\"area\":\"Artwork\",\"source\":\"\(file.lastPathComponent)\"}", Self.nowMs()])
        }
        let stored = try artwork.storeFile(at: file, ext: ext)
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'image', 'file', ?, ?)",
                           arguments: [stored.hash, ext, stored.byteSize])
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [opID])
            // A file brought back within its grace period is no longer a candidate.
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE kind = 'asset_file_gc' AND state = 'waiting' AND json_extract(payload, '$.hash') = ?",
                           arguments: [stored.hash])
        }
        return stored.hash
    }

    /// Replaces an owner's artwork link. A resource row left with no link
    /// is deleted in the same transaction and its file queued for GC.
    public func linkArtwork(ownerType: String, ownerID: String, hash: String?, now: Int64 = LibraryStore.nowMs()) throws -> LibraryChangeBatch {
        try command { db, batch in
            let old = try String.fetchOne(db, sql: "SELECT resource_hash FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork'",
                                          arguments: [ownerType, ownerID])
            if let hash {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO resource_link (owner_type, owner_id, role, resource_hash, origin, selected_by, provider, recorded_at)
                    VALUES (?, ?, 'artwork', ?, 'user_file', 'user', '', ?)
                    """, arguments: [ownerType, ownerID, hash, now])
                try db.execute(sql: "DELETE FROM pending_file_operation WHERE kind = 'asset_file_gc' AND state = 'waiting' AND json_extract(payload, '$.hash') = ?",
                               arguments: [hash])
            } else {
                try db.execute(sql: "DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = 'artwork'", arguments: [ownerType, ownerID])
            }
            if let old, old != hash { try Self.releaseIfUnreferenced(db, area: .artwork, hash: old, now: now) }
            batch.resources.insert(ownerID)
        }
    }

    static func releaseIfUnreferenced(_ db: Database, area: Area, hash: String, now: Int64) throws {
        let links = area == .artwork
            ? try Int.fetchOne(db, sql: "SELECT count(*) FROM resource_link WHERE resource_hash = ?", arguments: [hash]) ?? 0
            : try Int.fetchOne(db, sql: "SELECT count(*) FROM motion_link WHERE motion_hash = ?", arguments: [hash]) ?? 0
        guard links == 0 else { return }
        let row = area == .artwork
            ? try Row.fetchOne(db, sql: "SELECT ext, byte_size FROM resource WHERE hash = ? AND storage = 'file'", arguments: [hash])
            : try Row.fetchOne(db, sql: "SELECT ext, byte_size FROM motion_artwork WHERE hash = ?", arguments: [hash])
        guard let row else { return }
        try db.execute(sql: area == .artwork ? "DELETE FROM resource WHERE hash = ?" : "DELETE FROM motion_artwork WHERE hash = ?", arguments: [hash])
        try queueCandidate(db, area: area, hash: hash, ext: row["ext"], size: row["byte_size"], now: now)
    }

    static func queueCandidate(_ db: Database, area: Area, hash: String, ext: String, size: Int64, now: Int64) throws {
        let exists = try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_gc' AND json_extract(payload, '$.hash') = ?",
                                      arguments: [hash]) ?? 0
        guard exists == 0 else { return }
        let payload = "{\"area\":\"\(area.rawValue)\",\"hash\":\"\(hash)\",\"ext\":\"\(ext)\",\"size\":\(size)}"
        try db.execute(sql: "INSERT INTO pending_file_operation (id, kind, state, payload, not_before, created_at) VALUES (?, 'asset_file_gc', 'waiting', ?, ?, ?)",
                       arguments: [UUID().uuidString, payload, now + gcGraceMs, now])
    }

    // MARK: Backups referencing hashes

    public var backupsURL: URL { rootURL.appendingPathComponent("Backups") }

    /// Hashes referenced by any kept backup (each opened read-only).
    public func backupReferencedHashes() throws -> Set<String> {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: backupsURL.path)) ?? []).filter { $0.hasSuffix(".sqlite") }
        var hashes: Set<String> = []
        for name in files {
            var config = Configuration()
            config.readonly = true
            let queue = try DatabaseQueue(path: backupsURL.appendingPathComponent(name).path, configuration: config)
            try queue.read { db in
                hashes.formUnion(try String.fetchAll(db, sql: "SELECT hash FROM resource WHERE storage = 'file' UNION SELECT hash FROM motion_artwork"))
            }
        }
        return hashes
    }

    // MARK: GC (§7.3)

    /// Files on disk that neither the database nor a pending operation
    /// knows become candidates (their grace starts now).
    public func scanOrphans(now: Int64 = LibraryStore.nowMs()) throws -> Int {
        var found = 0
        for area in [Area.artwork, .motion] {
            let root = self.area(area).root
            guard let walker = FileManager.default.enumerator(atPath: root.path) else { continue }
            var files: [(hash: String, ext: String, size: Int64)] = []
            while let next = walker.nextObject() as? String {
                let name = (next as NSString).lastPathComponent
                guard name.count > 64, !name.hasPrefix(".") else { continue }
                let size = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(next).path)[.size] as? NSNumber)?.int64Value ?? 0
                files.append((String(name.prefix(64)), (name as NSString).pathExtension, size))
            }
            try pool.write { db in
                for file in files {
                    let known = area == .artwork
                        ? try Int.fetchOne(db, sql: "SELECT count(*) FROM resource WHERE hash = ?", arguments: [file.hash]) ?? 0
                        : try Int.fetchOne(db, sql: "SELECT count(*) FROM motion_artwork WHERE hash = ?", arguments: [file.hash]) ?? 0
                    if known == 0 {
                        let before = try Int.fetchOne(db, sql: "SELECT total_changes()") ?? 0
                        try Self.queueCandidate(db, area: area, hash: file.hash, ext: file.ext, size: file.size, now: now)
                        if (try Int.fetchOne(db, sql: "SELECT total_changes()") ?? 0) > before { found += 1 }
                    }
                }
            }
        }
        return found
    }

    /// Deletes due candidates after re-checking every §7.3 condition and the
    /// file's identity. `crashAfterIntent` simulates a crash between the
    /// durable intent and the file deletion (tests).
    public func collectGarbage(now: Int64 = LibraryStore.nowMs(), inUse: InUseRegistry = InUseRegistry(), crashAfterIntent: Bool = false) throws -> GCReport {
        var report = GCReport()
        let backupHashes = try backupReferencedHashes()
        let candidates = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, state, payload, not_before FROM pending_file_operation WHERE kind = 'asset_file_gc' AND state IN ('waiting','deleting')")
        }
        for candidate in candidates {
            let id: String = candidate["id"]
            let payload = LJ((try? JSONSerialization.jsonObject(with: Data((candidate["payload"] as String).utf8))))
            guard let hash = payload["hash"].string, let ext = payload["ext"].string, let areaName = payload["area"].string,
                  let area = Area(rawValue: areaName) else { continue }
            let state: String = candidate["state"]
            if state == "waiting", let notBefore = candidate["not_before"] as Int64?, notBefore > now { report.notDue += 1; continue }
            // 1. Referenced again (undo, same file chosen elsewhere)?
            let referenced = try pool.read { db in
                area == .artwork
                    ? try Int.fetchOne(db, sql: "SELECT count(*) FROM resource WHERE hash = ?", arguments: [hash]) ?? 0
                    : try Int.fetchOne(db, sql: "SELECT count(*) FROM motion_artwork WHERE hash = ?", arguments: [hash]) ?? 0
            }
            if referenced > 0 {
                try pool.write { db in try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id]) }
                report.cancelledReferenced.append(hash); continue
            }
            // 2. A kept backup still needs it; 3. in use right now.
            if backupHashes.contains(hash) {
                try pool.write { db in try db.execute(sql: "UPDATE pending_file_operation SET state = 'waiting', not_before = ? WHERE id = ?", arguments: [now + Self.gcGraceMs, id]) }
                report.heldByBackup.append(hash); continue
            }
            if inUse.contains(hash) {
                try pool.write { db in try db.execute(sql: "UPDATE pending_file_operation SET state = 'waiting', not_before = ? WHERE id = ?", arguments: [now + 600_000, id]) }
                report.heldInUse.append(hash); continue
            }
            // Durable intent before touching the file.
            if state != "deleting" {
                try durableWrite { db in
                    try db.execute(sql: "UPDATE pending_file_operation SET state = 'deleting', updated_at = ? WHERE id = ?", arguments: [now, id])
                }
            }
            if crashAfterIntent { continue }
            let file = self.area(area).url(hash: hash, ext: ext)
            if FileManager.default.fileExists(atPath: file.path) {
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard size == Int64(payload["size"].int ?? -2), self.area(area).verify(hash: hash, ext: ext) else {
                    try pool.write { db in
                        try db.execute(sql: "UPDATE pending_file_operation SET state = 'quarantined', last_error = 'identity mismatch' WHERE id = ?", arguments: [id])
                    }
                    report.identityMismatch.append(hash); continue
                }
                try FileManager.default.removeItem(at: file)
                report.freedBytes += size
            }
            try pool.write { db in try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id]) }
            report.deleted.append(hash)
        }
        return report
    }

    // MARK: Recovery and consistency (§7.2, §7.4)

    /// Startup: finish or undo file operations a crash interrupted.
    public func recoverFileOperations(now: Int64 = LibraryStore.nowMs()) throws -> (writes: Int, staging: Int) {
        let writes = try pool.write { db -> Int in
            // The file either made it (then it is an orphan or already a row)
            // or it did not; the scan below and GC handle both.
            let n = try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_write'") ?? 0
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE kind = 'asset_file_write'")
            return n
        }
        let staging = rootURL.appendingPathComponent("Staging")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
        for name in leftovers { try? FileManager.default.removeItem(at: staging.appendingPathComponent(name)) }
        _ = try scanOrphans(now: now)
        return (writes, leftovers.count)
    }

    /// Referenced files missing on disk.
    public func missingFiles() throws -> [String] {
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT 'Artwork' AS area, hash, ext FROM resource WHERE storage = 'file' UNION ALL SELECT 'Motion', hash, ext FROM motion_artwork")
        }
        return rows.compactMap { row in
            let area = Area(rawValue: row["area"])!
            return FileManager.default.fileExists(atPath: self.area(area).url(hash: row["hash"], ext: row["ext"]).path) ? nil : row["hash"]
        }
    }

}

extension LibraryStore {
    /// Re-hashes every referenced file (§7.4 periodic check).
    public func verifyAllFiles() throws -> (files: Int, bytes: Int64, mismatched: Int) {
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT 'Artwork' AS area, hash, ext, byte_size FROM resource WHERE storage = 'file' UNION ALL SELECT 'Motion', hash, ext, byte_size FROM motion_artwork")
        }
        var bytes: Int64 = 0, bad = 0
        for row in rows {
            let area = self.area(Area(rawValue: row["area"])!)
            if !area.verify(hash: row["hash"], ext: row["ext"]) { bad += 1 }
            bytes += row["byte_size"] as Int64
        }
        return (rows.count, bytes, bad)
    }
}
