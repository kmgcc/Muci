import Foundation
import GRDB

extension LibraryStoreError {
    /// The disk is full, whether the database or a file copy found out.
    public static func isOutOfSpace(_ error: any Error) -> Bool {
        if let error = error as? DatabaseError { return error.resultCode == .SQLITE_FULL }
        // A copy is refused while the library's reserve would not be left.
        if case ManagedMediaError.insufficientSpace = error { return true }
        if case HashFileAreaError.insufficientSpace = error { return true }
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? any Error).map(isOutOfSpace) ?? false
    }

    /// The database file itself is broken (design §11.2): only a backup
    /// brings the library back.
    public static func isDamage(_ error: any Error) -> Bool {
        if let error = error as? DatabaseError { return [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode.primaryResultCode) }
        return error as? LibraryStoreError == .damaged
    }
}

extension LibraryStoreError {
    /// Nothing else can be written either, so going on is pointless.
    static func stopsWriting(_ error: any Error) -> Bool {
        switch error {
        case FilingError.folderUnavailable, FilingError.insufficientSpace: true
        default: isOutOfSpace(error) || isDamage(error)
        }
    }
}

extension LibraryStore {
    public static func availableBytes(at root: URL) -> Int64 { HashFileArea.availableBytes(root) }

    /// The database is gone or empty although its backups are there.
    static func hasLostItsDatabase(_ root: URL) -> Bool {
        !backups(at: root).isEmpty && measure(root.appendingPathComponent("Library.sqlite")).logical == 0
    }

    /// The newest backup that can be read, of the library `id` if given.
    public static func newestUsableBackup(at root: URL, of id: String? = nil) -> BackupFile? {
        backups(at: root).first { file in
            guard let info = try? inspectBackup(file.url) else { return false }
            return info.schemaVersion == Schema.currentVersion && (id == nil || info.libraryID == id)
        }
    }

    /// Puts a backup in the place of a damaged database, which `restore`
    /// cannot copy into. The damaged files are kept in `Damaged/`. Backups
    /// stay as they are, so stopping half-way leaves the same way back.
    @discardableResult
    public static func replaceDamagedDatabase(at root: URL, with backup: URL, of id: String? = nil) throws -> URL {
        let lease = try LibraryLease.acquire(libraryRoot: root)
        defer { lease.release() }
        let info = try inspectBackup(backup)
        guard id == nil || info.libraryID == id else { throw BackupError.wrongLibrary }
        if info.schemaVersion > Schema.currentVersion { throw BackupError.newerSchema }
        if info.schemaVersion < Schema.currentVersion { throw BackupError.olderSchema }

        let files = FileManager.default
        let database = root.appendingPathComponent("Library.sqlite"), incoming = root.appendingPathComponent("Library.sqlite.restoring")
        for suffix in ["", "-journal", "-wal", "-shm"] { try? files.removeItem(atPath: incoming.path + suffix) }
        try files.copyItem(at: backup, to: incoming)
        let queue = try DatabaseQueue(path: incoming.path)
        // A new generation: search and caches rebuild.
        try queue.write { db in try db.execute(sql: "UPDATE library SET generation = ?", arguments: [UUID().uuidString]) }
        try queue.close()
        try fullFsync(incoming)

        var damaged = root.appendingPathComponent("Damaged", isDirectory: true).appendingPathComponent(backupStamp(), isDirectory: true)
        if files.fileExists(atPath: damaged.path) { damaged.appendPathExtension(UUID().uuidString) }
        try files.createDirectory(at: damaged, withIntermediateDirectories: true)
        // The log goes first: it must never be read with the new database.
        for name in ["Library.sqlite-wal", "Library.sqlite-shm", "Library.sqlite"] where files.fileExists(atPath: root.appendingPathComponent(name).path) {
            try files.moveItem(at: root.appendingPathComponent(name), to: damaged.appendingPathComponent(name))
        }
        try files.moveItem(at: incoming, to: database)
        try fullFsync(root)
        return damaged
    }
}
