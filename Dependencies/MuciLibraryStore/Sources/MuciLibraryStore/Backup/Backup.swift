import Foundation
import GRDB

public struct BackupInfo: Sendable, Equatable {
    public var url: URL
    public var libraryID: String
    public var instanceID: String
    public var changeSeq: Int64
    public var schemaVersion: Int32
    public var bytes: Int64
    /// How long the source read transaction stayed open.
    public var snapshotMs: Double
    public var totalMs: Double
}

public enum BackupError: Error, Equatable {
    case verifyFailed(String)
    case wrongLibrary
    case newerSchema
}

/// design §15: Online Backup API from one read snapshot, single-file
/// copies in `Backups/`, verification, retention, restore into the open
/// database.
extension LibraryStore {
    static func fullFsync(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        if fcntl(fd, F_FULLFSYNC) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func backupStamp() -> String {
        ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }

    /// §15.1 steps 1–3 for any open pool: one read snapshot copied into a
    /// single durable file in `backupsURL`.
    static func writeBackup(of pool: DatabasePool, into backupsURL: URL, named stamp: String) throws -> (url: URL, changeSeq: Int64, snapshotMs: Double) {
        try FileManager.default.createDirectory(at: backupsURL, withIntermediateDirectories: true)
        // Two of one second, or of one name: an earlier backup is never
        // replaced, least of all the one being restored.
        var name = stamp, copy = 1
        while FileManager.default.fileExists(atPath: backupsURL.appendingPathComponent("\(name).sqlite").path) {
            copy += 1
            name = "\(stamp)-\(copy)"
        }
        let partial = backupsURL.appendingPathComponent("\(name).sqlite.partial")
        let final = backupsURL.appendingPathComponent("\(name).sqlite")
        try? FileManager.default.removeItem(at: partial)
        let destination = try DatabaseQueue(path: partial.path)
        var snapshotMs = 0.0
        // 1–2. One read transaction: its change_seq and a one-step copy.
        let seq = try pool.read { db -> Int64 in
            let opened = Date()
            let seq = try Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0
            try destination.writeWithoutTransaction { dest in try db.backup(to: dest) }
            snapshotMs = Date().timeIntervalSince(opened) * 1000
            return seq
        }
        // Single file: a WAL-flagged copy cannot be opened read-only later.
        try destination.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA journal_mode = DELETE") }
        try destination.close()
        // The copy carried the WAL flag; after switching back only an empty
        // -shm may remain. A non-empty -wal would mean the switch failed.
        let wal = URL(fileURLWithPath: partial.path + "-wal")
        if (((try? FileManager.default.attributesOfItem(atPath: wal.path)[.size]) as? NSNumber)?.int64Value ?? 0) > 0 {
            throw BackupError.verifyFailed("backup still has a WAL")
        }
        try? FileManager.default.removeItem(at: wal)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: partial.path + "-shm"))
        // 3. Durable, then into place.
        try fullFsync(partial)
        guard renamex_np(partial.path, final.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try fullFsync(backupsURL)
        return (final, seq, snapshotMs)
    }

    /// §15.1 steps 1–4.
    @discardableResult
    public func createBackup(named name: String? = nil) throws -> BackupInfo {
        let start = Date()
        let made = try Self.writeBackup(of: pool, into: backupsURL, named: name ?? Self.backupStamp())
        // 4. Verify the closed file.
        do {
            var info = try Self.inspectBackup(made.url)
            guard info.libraryID == (try pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM library") }) else { throw BackupError.wrongLibrary }
            guard info.changeSeq == made.changeSeq else { throw BackupError.verifyFailed("change_seq \(info.changeSeq) ≠ snapshot \(made.changeSeq)") }
            info.snapshotMs = made.snapshotMs
            info.totalMs = Date().timeIntervalSince(start) * 1000
            return info
        } catch {
            try? FileManager.default.removeItem(at: made.url)
            throw error
        }
    }

    /// Read-only checks shared by backup creation and restore (§15.1 step 4, §15.3 step 1).
    public static func inspectBackup(_ url: URL) throws -> BackupInfo {
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        return try queue.read { db in
            let check = try String.fetchAll(db, sql: "PRAGMA quick_check")
            guard check == ["ok"] else { throw BackupError.verifyFailed("quick_check: \(check.prefix(3))") }
            guard try Int32.fetchOne(db, sql: "PRAGMA application_id") == Schema.applicationID else { throw BackupError.verifyFailed("application_id") }
            guard let row = try Row.fetchOne(db, sql: "SELECT id, instance_id, change_seq FROM library") else { throw BackupError.verifyFailed("no library row") }
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
            return BackupInfo(url: url, libraryID: row["id"], instanceID: row["instance_id"], changeSeq: row["change_seq"],
                              schemaVersion: try Schema.version(db), bytes: bytes, snapshotMs: 0, totalMs: 0)
        }
    }

    /// One kept backup, as its file shows it; `inspectBackup` reads inside.
    public struct BackupFile: Sendable, Equatable, Identifiable {
        public var name: String
        public var url: URL
        public var createdAt: Date
        public var bytes: Int64
        public var id: String { name }
    }

    /// Newest first.
    public func backups() throws -> [BackupFile] { Self.backups(at: rootURL) }

    /// Also for a library that does not open.
    public static func backups(at root: URL) -> [BackupFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        return ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Backups"), includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "sqlite" }
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
                return BackupFile(name: url.deletingPathExtension().lastPathComponent, url: url, createdAt: values.contentModificationDate ?? .distantPast, bytes: Int64(values.fileSize ?? 0))
            }
            .sorted { ($0.createdAt, $0.name) > ($1.createdAt, $1.name) }
    }

    public func backup(named name: String) throws -> BackupFile {
        guard let backup = try backups().first(where: { $0.name == name }) else { throw CommandError.notFound(name) }
        return backup
    }

    public func deleteBackup(named name: String) throws {
        try FileManager.default.removeItem(at: backup(named: name).url)
    }

    static let recentBackupCount = 5
    static let weeklyBackupCount = 4
    /// All backups together, in multiples of the database's size.
    static let backupSizeFactor: Int64 = 10

    /// §15.2: the newest backups, then one for each of the latest weeks before
    /// them, within the size limit and never fewer than one. Takes and
    /// returns them newest first.
    static func retainedBackups(_ backups: [BackupFile], databaseBytes: Int64) -> [BackupFile] {
        var candidates = Array(backups.prefix(recentBackupCount))
        // The oldest of a week stays: it is still there once the week has
        // passed, and the four together reach back about a month.
        var weekly: [(week: Int, backup: BackupFile)] = []
        for backup in backups.dropFirst(recentBackupCount) {
            // Fixed weeks, so that a kept backup stays the one of its week.
            let week = Int((backup.createdAt.timeIntervalSince1970 / (7 * 24 * 3600)).rounded(.down))
            if weekly.last?.week == week { weekly.removeLast() }
            weekly.append((week, backup))
        }
        candidates += weekly.prefix(weeklyBackupCount).map(\.backup)
        var total: Int64 = 0, kept: [BackupFile] = []
        for backup in candidates where kept.isEmpty || total + backup.bytes <= databaseBytes * backupSizeFactor {
            total += backup.bytes
            kept.append(backup)
        }
        return kept
    }

    /// Deletes what `retainedBackups` leaves out, and leftover `.partial` files.
    public func pruneBackups() throws -> [String] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: backupsURL.path)) ?? []
        for name in names where name.contains(".partial") { try? fm.removeItem(at: backupsURL.appendingPathComponent(name)) }
        let all = try backups()
        // Its pages, not its file: what is still in the WAL counts as well.
        let databaseBytes = try pool.read { db in
            try (Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0) * (Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0)
        }
        let kept = Set(Self.retainedBackups(all, databaseBytes: databaseBytes).map(\.name))
        return try all.filter { !kept.contains($0.name) }.map { backup in
            try fm.removeItem(at: backup.url)
            return backup.url.lastPathComponent
        }
    }

    /// §15.3: verify, forced backup of the current state, then copy the
    /// backup *into* the open database in one durable write transaction.
    /// The caller has stopped background services; readers reopen after.
    public func restore(from url: URL) throws -> (forced: BackupInfo, restoredSeq: Int64, ms: Double) {
        let info = try Self.inspectBackup(url)
        let currentID = try pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM library") ?? "" }
        guard info.libraryID == currentID else { throw BackupError.wrongLibrary }
        if info.schemaVersion > Schema.currentVersion { throw BackupError.newerSchema }
        // The backup itself stays as it is; an older one is upgraded as a copy.
        let older = info.schemaVersion < Schema.currentVersion ? rootURL.appendingPathComponent("Library.sqlite.restoring") : nil
        defer { if let older { Self.removeDatabase(older) } }
        if let older { try Self.copyUpgraded(url, to: older) }
        let forced = try createBackup(named: "pre-restore-" + Self.backupStamp())
        let start = Date()
        var config = Configuration()
        config.readonly = true
        let source = try DatabaseQueue(path: (older ?? url).path, configuration: config)
        defer { try? source.close() }
        try pool.writeWithoutTransaction { dest in
            try dest.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
            defer { try? dest.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF") }
            try source.read { src in try src.backup(to: dest) }
            // A restored library is a new generation: search and caches rebuild.
            try dest.execute(sql: "UPDATE library SET generation = ?", arguments: [UUID().uuidString])
            _ = try dest.checkpoint(.truncate)
        }
        try pool.releaseMemory()
        return (forced, info.changeSeq, Date().timeIntervalSince(start) * 1000)
    }

    static func removeDatabase(_ url: URL) {
        for suffix in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// A copy of a backup, in the current version.
    static func copyUpgraded(_ backup: URL, to copy: URL) throws {
        removeDatabase(copy)
        try FileManager.default.copyItem(at: backup, to: copy)
        let queue = try DatabaseQueue(path: copy.path)
        defer { try? queue.close() }
        try SchemaUpgrade.run(queue)
    }

    // MARK: Backups on their own

    public enum AutomaticBackup: Sendable, Equatable {
        /// Switched off by the listener.
        case off
        /// Nothing changed since the newest backup, or it is less than a day old.
        case current
        case due
        /// Due, but the disk could not hold it. Older backups are not
        /// deleted to make room.
        case noSpace(required: Int64, available: Int64)
    }

    public static let automaticBackupKey = "automaticBackupEnabled"
    static let automaticBackupIntervalMs: Int64 = 24 * 3600 * 1000
    /// What stays free on the disk after a backup.
    static let backupReserveBytes: Int64 = 1 << 30

    /// §15.2: at most one a day, and only when the library changed since the
    /// newest backup, whoever made that one.
    public func automaticBackup(now: Int64 = LibraryStore.nowMs(), availableBytes: Int64? = nil) throws -> AutomaticBackup {
        if try setting(Self.automaticBackupKey) == .integer(0) { return .off }
        let seq = try changeSeq()
        guard seq > 0 else { return .current }
        if let newest = try backups().first, let info = try? Self.inspectBackup(newest.url) {
            if now - Int64(newest.createdAt.timeIntervalSince1970 * 1000) < Self.automaticBackupIntervalMs { return .current }
            // One that cannot be read is no backup.
            if info.changeSeq == seq { return .current }
        }
        let size = ["Library.sqlite", "Library.sqlite-wal"].reduce(into: Int64(0)) { $0 += Self.measure(rootURL.appendingPathComponent($1)).logical }
        let required = size + Self.backupReserveBytes, available = availableBytes ?? HashFileArea.availableBytes(rootURL)
        return available < required ? .noSpace(required: required, available: available) : .due
    }

    /// The newest backup, or the library when it has none, is a whole day
    /// past its due time: the next one no longer waits for a quiet moment.
    public func isAutomaticBackupOverdue(now: Int64 = LibraryStore.nowMs()) throws -> Bool {
        let last = try backups().first.map { Int64($0.createdAt.timeIntervalSince1970 * 1000) }
            ?? pool.read { db in try Int64.fetchOne(db, sql: "SELECT created_at FROM library") } ?? 0
        return now - last >= 2 * Self.automaticBackupIntervalMs
    }
}
