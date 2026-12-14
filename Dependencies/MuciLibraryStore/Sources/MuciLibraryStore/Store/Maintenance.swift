import Foundation
import GRDB

public struct MaintenanceReport: Sendable, Equatable {
    public var files = GCReport()
    public var jobs = 0
    public var tombstones = 0
}

/// What the library takes on disk (design §19 `storage.inspect`).
public struct StorageUsage: Sendable, Equatable {
    public struct Part: Sendable, Equatable {
        public var count = 0
        /// What the files say.
        public var logical: Int64 = 0
        /// What the disk holds: clones share blocks, so this can be less to free.
        public var allocated: Int64 = 0

        public init() {}

        mutating func add(_ other: Part) {
            count += other.count
            logical += other.logical
            allocated += other.allocated
        }
    }

    public var database = Part()
    public var media = Part()
    public var artwork = Part()
    public var motion = Part()
    public var backups = Part()
    /// Files waiting out their 24 hours before deletion.
    public var awaitingDeletion = Part()
}

/// Housekeeping that runs while the app is idle (design §7.3, §9.5, §13.3, §18).
extension LibraryStore {
    public static let maintenanceIntervalMs: Int64 = 24 * 3600 * 1000
    static let maintenanceKey = "maintenance.lastRun"

    /// Once a day, and only when something changed since: a library nobody
    /// touches is not read or written.
    public func maintenanceDue(now: Int64 = LibraryStore.nowMs()) throws -> Bool {
        try pool.read { db in
            let last = try String.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [Self.maintenanceKey])?
                .split(separator: ":").compactMap { Int64($0) } ?? []
            guard last.count == 2 else { return true }
            if now - last[0] < Self.maintenanceIntervalMs { return false }
            let waiting = try Bool.fetchOne(db, sql: "SELECT 1 FROM pending_file_operation WHERE kind = 'asset_file_gc' AND state = 'waiting' LIMIT 1") == true
            return try waiting || Int64.fetchOne(db, sql: "SELECT change_seq FROM library") != last[1]
        }
    }

    /// `searchSyncedSeq`: how far the search library has followed; deletions
    /// it has not seen keep their tombstones (§13.3). nil: none exists yet.
    public func runMaintenance(inUse: InUseRegistry = InUseRegistry(), searchSyncedSeq: Int64?, now: Int64 = LibraryStore.nowMs()) throws -> MaintenanceReport {
        var report = MaintenanceReport()
        report.files = try collectGarbage(now: now, inUse: inUse)
        report.jobs = try cleanUpJobs(now: now)
        if let searchSyncedSeq { report.tombstones = try removeTombstones(through: searchSyncedSeq) }
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) SELECT ?, ? || ':' || change_seq FROM library",
                           arguments: [Self.maintenanceKey, now])
        }
        try checkpoint()
        return report
    }

    @discardableResult
    public func removeTombstones(through seq: Int64) throws -> Int {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM change_tombstone WHERE seq <= ?", arguments: [seq])
            let removed = db.changesCount
            if removed > 0 { try db.execute(sql: "UPDATE library SET tombstone_floor_seq = max(tombstone_floor_seq, ?)", arguments: [seq]) }
            return removed
        }
    }

    /// Moves the WAL into the database without waiting for readers.
    public func checkpoint() throws {
        _ = try pool.writeWithoutTransaction { db in try db.checkpoint(.passive) }
    }

    // MARK: Checks

    /// Page and foreign key checks. Empty: sound.
    public func integrityProblems(full: Bool = false) throws -> [String] {
        try pool.read { db in
            let pages = try String.fetchAll(db, sql: full ? "PRAGMA integrity_check" : "PRAGMA quick_check").filter { $0 != "ok" }
            let keys = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").map { "foreign key: \($0["table"] as String? ?? "?")" }
            return pages + keys
        }
    }

    public func storageUsage() throws -> StorageUsage {
        var usage = StorageUsage()
        for suffix in ["", "-wal", "-shm"] { usage.database.add(Self.measure(rootURL.appendingPathComponent("Library.sqlite" + suffix))) }
        usage.media = Self.measure(rootURL.appendingPathComponent("Media"))
        usage.artwork = Self.measure(artwork.root)
        usage.motion = Self.measure(motion.root)
        usage.backups = Self.measure(backupsURL)
        for row in try pool.read({ db in
            try Row.fetchAll(db, sql: "SELECT json_extract(payload, '$.size') AS size FROM pending_file_operation WHERE kind = 'asset_file_gc'")
        }) {
            usage.awaitingDeletion.count += 1
            usage.awaitingDeletion.logical += row["size"] ?? 0
        }
        return usage
    }

    /// A file, or everything below a folder.
    public static func measure(_ url: URL) -> StorageUsage.Part {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        var part = StorageUsage.Part()
        func add(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return }
            part.count += 1
            part.logical += Int64(values.fileSize ?? 0)
            part.allocated += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return part }
        guard isFolder.boolValue else { add(url); return part }
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [])
        while let file = walker?.nextObject() as? URL { autoreleasepool { add(file) } }
        return part
    }
}
