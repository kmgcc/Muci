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

    /// Links that keep a content row alive (§7.3 condition 1).
    static func linkCount(_ db: Database, area: Area, hash: String) throws -> Int {
        try Int.fetchOne(db, sql: area == .artwork
            ? "SELECT (SELECT count(*) FROM resource_link WHERE resource_hash = ?1) + (SELECT count(*) FROM conversion_record WHERE cover_resource = ?1)"
            : "SELECT count(*) FROM motion_link WHERE motion_hash = ?1", arguments: [hash]) ?? 0
    }

    /// A link to this hash was written: it is no longer a candidate.
    static func cancelCandidate(_ db: Database, _ hash: String) throws {
        try db.execute(sql: "DELETE FROM pending_file_operation WHERE kind = 'asset_file_gc' AND state IN ('waiting', 'deleting') AND json_extract(payload, '$.hash') = ?",
                       arguments: [hash])
    }

    static func releaseIfUnreferenced(_ db: Database, area: Area, hash: String, now: Int64) throws {
        guard try linkCount(db, area: area, hash: hash) == 0 else { return }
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

    /// Files on disk that no row or no link uses become candidates (their
    /// grace starts now); a file already queued keeps its date.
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
                    // No row, or a row no link uses (a crash between store and link).
                    let linked = try Self.linkCount(db, area: area, hash: file.hash)
                    if known == 0 || linked == 0 {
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
            // 1. Linked again (undo, same file chosen elsewhere)? A stored
            //    but never linked row does not count.
            let referenced = try pool.read { db in try Self.linkCount(db, area: area, hash: hash) }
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
            // Durable intent before touching the file; keep the resource or
            // motion_artwork row until the unlink transaction confirms 0 links.
            if state != "deleting" {
                let linked = try durableWrite { db -> Bool in
                    guard try Self.linkCount(db, area: area, hash: hash) == 0 else {
                        try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id])
                        return true
                    }
                    try db.execute(sql: "UPDATE pending_file_operation SET state = 'deleting', updated_at = ? WHERE id = ?", arguments: [now, id])
                    return false
                }
                if linked { report.cancelledReferenced.append(hash); continue }
            }
            if crashAfterIntent { continue }
            let file = self.area(area).url(hash: hash, ext: ext)
            let expectedSize = Int64(payload["size"].int ?? -2)
            let existsBeforeVerify = FileManager.default.fileExists(atPath: file.path)
            if existsBeforeVerify {
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard size == expectedSize, self.area(area).verify(hash: hash, ext: ext) else {
                    try pool.write { db in
                        try db.execute(sql: "UPDATE pending_file_operation SET state = 'quarantined', last_error = 'identity mismatch' WHERE id = ?", arguments: [id])
                    }
                    report.identityMismatch.append(hash); continue
                }
            }
            // Re-check queue state, links, and in-use right before unlinking so
            // a concurrent import cannot link a file as it is being deleted.
            enum UnlinkOutcome: Sendable { case deleted(Int64), cancelled, heldInUse, mismatch }
            let outcome = try durableWrite { db -> UnlinkOutcome in
                guard try Bool.fetchOne(db, sql: "SELECT 1 FROM pending_file_operation WHERE id = ?", arguments: [id]) == true else {
                    return .cancelled
                }
                guard try Self.linkCount(db, area: area, hash: hash) == 0 else {
                    try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id])
                    return .cancelled
                }
                if inUse.contains(hash) {
                    try db.execute(sql: "UPDATE pending_file_operation SET state = 'waiting', not_before = ? WHERE id = ?", arguments: [now + 600_000, id])
                    return .heldInUse
                }
                var freed: Int64 = 0
                if FileManager.default.fileExists(atPath: file.path) {
                    let currentSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
                    guard currentSize == expectedSize else {
                        try db.execute(sql: "UPDATE pending_file_operation SET state = 'quarantined', last_error = 'identity mismatch' WHERE id = ?", arguments: [id])
                        return .mismatch
                    }
                    try FileManager.default.removeItem(at: file)
                    freed = currentSize
                }
                try db.execute(sql: area == .artwork ? "DELETE FROM resource WHERE hash = ?" : "DELETE FROM motion_artwork WHERE hash = ?", arguments: [hash])
                try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id])
                return .deleted(freed)
            }
            switch outcome {
            case .deleted(let freed):
                report.freedBytes += freed
                report.deleted.append(hash)
            case .cancelled:
                report.cancelledReferenced.append(hash)
            case .heldInUse:
                report.heldInUse.append(hash)
            case .mismatch:
                report.identityMismatch.append(hash)
            }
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

    /// Files in the library folder that no row names, as paths from its root:
    /// covers and motion artwork (§7.4), and songs' files, which a restored
    /// backup can leave behind (§15.3).
    public func orphanFiles() throws -> [String] {
        let (resources, media) = try pool.read { db in
            (try String.fetchSet(db, sql: "SELECT hash FROM resource WHERE storage = 'file' UNION SELECT hash FROM motion_artwork"),
             try String.fetchSet(db, sql: """
                 SELECT managed_path FROM media_location WHERE managed_path IS NOT NULL
                 UNION
                 SELECT managed_path FROM media_companion WHERE managed_path IS NOT NULL
                 """))
        }
        let known = Set(media.map { $0.precomposedStringWithCanonicalMapping })
        var orphans: [String] = []
        for (folder, isKnown) in [
            ("Artwork", { (path: String) in resources.contains(String((path as NSString).lastPathComponent.prefix(64))) }),
            ("Motion", { (path: String) in resources.contains(String((path as NSString).lastPathComponent.prefix(64))) }),
            ("Media", { (path: String) in known.contains(path.precomposedStringWithCanonicalMapping) }),
        ] {
            guard let walker = FileManager.default.enumerator(atPath: rootURL.appendingPathComponent(folder).path) else { continue }
            while let path = walker.nextObject() as? String {
                guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular, !(path as NSString).lastPathComponent.hasPrefix("."), !isKnown(path) else { continue }
                orphans.append(folder + "/" + path)
            }
        }
        return orphans.sorted()
    }

    /// Staging files left since before `date`; anything newer may still be
    /// on its way into the library.
    @discardableResult
    public func clearStaging(before date: Date) throws -> Int {
        let staging = rootURL.appendingPathComponent("Staging"), keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var removed = 0
        for item in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: Array(keys))) ?? [] {
            guard let modified = try item.resourceValues(forKeys: keys).contentModificationDate, modified < date else { continue }
            try FileManager.default.removeItem(at: item)
            removed += 1
        }
        return removed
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
