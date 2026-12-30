import Foundation
import GRDB

extension LibraryRegistryV2 {
    public func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// Replaces the entry with the same ID in place, or appends it.
    public mutating func upsert(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
    }

    public mutating func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        if activeLibraryID == id { activeLibraryID = nil }
    }
}

/// Where a library may live (design §16.5).
public enum LibraryLocation {
    public enum Problem: Error, Equatable, Sendable {
        /// SQLite's WAL needs shared memory that network volumes lack.
        case network(String)
        /// A sync service would replace the database file by file.
        case cloudSync(String)
    }

    public static func problems(at url: URL) -> [Problem] {
        var problems: [Problem] = []
        let path = resolved(url)
        if let isLocal = try? existing(url).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal, !isLocal {
            problems.append(.network(path))
        }
        let home = resolved(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        for synced in ["Library/Mobile Documents", "Library/CloudStorage"]
        where path == "\(home)/\(synced)" || path.hasPrefix("\(home)/\(synced)/") {
            problems.append(.cloudSync(path))
        }
        return problems
    }

    /// The nearest folder that exists: a new library's root does not yet.
    private static func existing(_ url: URL) -> URL {
        var url = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return url
    }

    private static func resolved(_ url: URL) -> String {
        let base = existing(url)
        let real = realpath(base.path, nil).map { defer { free($0) }; return String(cString: $0) } ?? base.path
        let rest = url.standardizedFileURL.path.dropFirst(base.path.count)
        return rest.isEmpty ? real : (real == "/" ? "" : real) + (rest.hasPrefix("/") ? "" : "/") + rest
    }
}

/// What a folder holds, read without opening a session.
public enum LibraryFolder: Equatable, Sendable {
    case library(LibraryInfo)
    /// A library in the old JSON format: it has to be migrated. Those from before
    /// 2.3 have no `library.json`; the assessment tells them apart.
    case legacy
    /// Missing, empty, or left over from a creation that never finished.
    case empty
    case other

    /// Throws `LibraryStoreError` for a file that is no library, is damaged
    /// or comes from a newer Muci.
    public static func inspect(_ root: URL) throws -> LibraryFolder {
        let files = FileManager.default
        let database = root.appendingPathComponent("Library.sqlite")
        if LibraryStore.hasLostItsDatabase(root) { throw LibraryStoreError.damaged }
        if files.fileExists(atPath: database.path) {
            let queue = try LibraryStore.queueForReading(database)
            defer { try? queue.close() }
            let info = try queue.read { db -> LibraryInfo? in
                guard try Schema.state(db) != .empty else { return nil }
                return try LibraryInfo.fetch(db)
            }
            return info.map(LibraryFolder.library) ?? .empty
        }
        if files.fileExists(atPath: root.appendingPathComponent("library.json").path) { return .legacy }
        if ["Tracks", "Playlists"].allSatisfy({ files.fileExists(atPath: root.appendingPathComponent($0).path) }) { return .legacy }
        guard files.fileExists(atPath: root.path) else { return .empty }
        let ignored: Set<String> = [".DS_Store", ".localized", "Library.lock"]
        return try files.contentsOfDirectory(atPath: root.path).allSatisfy(ignored.contains) ? .empty : .other
    }
}

extension LibraryInfo {
    static func fetch(_ db: Database) throws -> LibraryInfo? {
        try Row.fetchOne(db, sql: "SELECT id, instance_id, display_name, mode, migrated_from FROM library").map { row in
            LibraryInfo(id: row["id"], instanceID: row["instance_id"], displayName: row["display_name"],
                        mode: row["mode"], migratedFrom: row["migrated_from"])
        }
    }
}

extension LibraryStore {
    /// Only the name shown: the folder keeps its own (design §16.4).
    public func renameLibrary(_ name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CommandError.invalid("library name is empty") }
        try await pool.write { db in try db.execute(sql: "UPDATE library SET display_name = ?", arguments: [name]) }
    }

    /// How local songs are kept, settled once: before the first of them.
    public func chooseMode(_ mode: String) async throws {
        guard mode == "managed" || mode == "referenced" else { throw CommandError.invalid("unknown library mode") }
        let media = rootURL.appendingPathComponent("Media", isDirectory: true)
        try await pool.write { db in
            try db.execute(sql: "UPDATE library SET mode = ? WHERE mode = 'undecided'", arguments: [mode])
            guard try String.fetchOne(db, sql: "SELECT mode FROM library") == mode else { throw CommandError.invalid("library mode is settled") }
            if mode == "managed" { try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true) }
        }
    }
}
