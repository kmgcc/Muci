import Foundation
import GRDB

/// design §16.1 registry (`LibraryRegistry-v2.json`), written atomically
/// (temp + F_FULLFSYNC + rename + directory fsync, §9.6).
public struct LibraryRegistryV2: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var instanceID: String
        public var displayName: String
        /// Where it was last; `bookmark` finds it again after a move.
        public var path: String
        public var format: String
        /// "managed" or "referenced"; missing in lists of older versions.
        public var mode: String?
        public var bookmark: Data?
        /// Unix milliseconds; the next library after a removal is the most recent one.
        public var lastOpenedAt: Int64?

        public init(id: String, instanceID: String, displayName: String, path: String, format: String = "v2",
                    mode: String? = nil, bookmark: Data? = nil, lastOpenedAt: Int64? = nil) {
            self.id = id
            self.instanceID = instanceID
            self.displayName = displayName
            self.path = path
            self.format = format
            self.mode = mode
            self.bookmark = bookmark
            self.lastOpenedAt = lastOpenedAt
        }
    }

    public struct PendingMigration: Codable, Equatable, Sendable {
        public var legacyID: String
        public var migratingPath: String
        public var finalPath: String
        public var newLibraryID: String
        public var state: String
    }

    /// A migration that was begun and is neither enabled nor discarded.
    public struct StartedMigration: Codable, Equatable, Sendable {
        public var legacyID: String
        public var legacyPath: String
        public var migratingPath: String
        public var finalPath: String

        public init(legacyID: String, legacyPath: String, migratingPath: String, finalPath: String) {
            self.legacyID = legacyID
            self.legacyPath = legacyPath
            self.migratingPath = migratingPath
            self.finalPath = finalPath
        }
    }

    public var schemaVersion = 1
    public var activeLibraryID: String?
    public var entries: [Entry] = []
    public var pendingMigration: PendingMigration?
    public var startedMigrations: [StartedMigration]?

    public init() {}

    public static func load(_ url: URL) throws -> LibraryRegistryV2 {
        guard FileManager.default.fileExists(atPath: url.path) else { return LibraryRegistryV2() }
        return try JSONDecoder().decode(LibraryRegistryV2.self, from: Data(contentsOf: url))
    }

    public func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try LibraryRegistryV2.atomicWrite(try encoder.encode(self), to: url)
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        try data.write(to: temp)
        try LibraryStore.fullFsync(temp)
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try LibraryStore.fullFsync(directory)
    }
}

public enum MigrationCommitError: Error, Equatable {
    case notVerified
    case targetExists
    case wrongState(String)
}

/// design §14.6: the three-step enable with one commit point.
public enum MigrationCommit {
    public enum Outcome: Equatable, Sendable {
        case nothingPending
        /// Step 2 had not happened: renamed and registered now.
        case redidRenameAndRegistry
        /// Step 2 had happened: registry written now.
        case finishedRegistry
        /// Something else took the final name; migration directory kept.
        case nameTaken
        /// Neither directory exists; entry dropped, old library untouched.
        case artifactsLost
    }

    /// Test hook: stop after step 1 or 2 to simulate a crash.
    public static func commit(registryURL: URL, legacyID: String, migrating: URL, final: URL, crashAfterStep: Int? = nil) throws {
        let identity = try libraryIdentity(at: migrating)
        let id = identity.id
        guard identity.phase == "verified" else { throw MigrationCommitError.notVerified }
        var registry = try LibraryRegistryV2.load(registryURL)
        registry.pendingMigration = .init(legacyID: legacyID, migratingPath: migrating.path, finalPath: final.path, newLibraryID: id, state: "renaming")
        try registry.save(registryURL)
        if crashAfterStep == 1 { return }
        do {
            try renameExclusive(migrating, final)
        } catch MigrationCommitError.targetExists {
            registry.pendingMigration = nil
            try registry.save(registryURL)
            throw MigrationCommitError.targetExists
        }
        if crashAfterStep == 2 { return }
        try finishRegistry(registryURL, final: final, identity)
    }

    /// Enables a finished migration if the old library is still as it was
    /// read. Its lock is held meanwhile, so an older Muci cannot change it.
    /// Returns false when it changed: run the migration again.
    public static func enable(registryURL: URL, legacyRoot: URL, legacyID: String, migrating: URL, final: URL) throws -> Bool {
        let lock: LibraryLease?
        do { lock = try LibraryLease.holdLegacy(libraryRoot: legacyRoot) } catch LibraryLeaseError.inUse { throw MigrationError.legacyInUse }
        defer { lock?.release() }
        guard try LegacyMigrator.resumeDecision(legacyRoot: legacyRoot, target: migrating) == .unchanged else { return false }
        try commit(registryURL: registryURL, legacyID: legacyID, migrating: migrating, final: final)
        return true
    }

    /// Startup: resolve a pending migration per the §14.6 table.
    public static func recover(registryURL: URL) throws -> Outcome {
        var registry = try LibraryRegistryV2.load(registryURL)
        guard let pending = registry.pendingMigration else { return .nothingPending }
        let migrating = URL(fileURLWithPath: pending.migratingPath), final = URL(fileURLWithPath: pending.finalPath)
        let fm = FileManager.default
        let migratingExists = fm.fileExists(atPath: migrating.path), finalExists = fm.fileExists(atPath: final.path)
        if finalExists {
            if let identity = try? libraryIdentity(at: final), identity.id == pending.newLibraryID, identity.phase == "verified" || identity.phase == "committed" {
                try finishRegistry(registryURL, final: final, identity)
                return .finishedRegistry
            }
            if migratingExists { return .nameTaken }
        }
        if migratingExists {
            let identity = try libraryIdentity(at: migrating)
            try renameExclusive(migrating, final)
            try finishRegistry(registryURL, final: final, identity)
            return .redidRenameAndRegistry
        }
        if !finalExists {
            registry.pendingMigration = nil
            try registry.save(registryURL)
            return .artifactsLost
        }
        return .nameTaken
    }

    static func renameExclusive(_ from: URL, _ to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw MigrationCommitError.targetExists }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Step 3, the commit point, then `migration_state.phase = committed`.
    /// What the upgrade noted to resume from goes; its report stays.
    static func finishRegistry(_ registryURL: URL, final: URL, _ identity: Identity) throws {
        var registry = try LibraryRegistryV2.load(registryURL)
        registry.upsert(.init(id: identity.id, instanceID: identity.instance, displayName: identity.name, path: final.path,
                              mode: identity.mode))
        registry.activeLibraryID = identity.id
        if let legacyID = registry.pendingMigration?.legacyID { registry.startedMigrations?.removeAll { $0.legacyID == legacyID } }
        registry.pendingMigration = nil
        try registry.save(registryURL)
        let store = try LibraryStore(rootURL: final)
        defer { try? store.close() }
        _ = try store.durableWrite { db in
            try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES ('phase', 'committed')")
            try db.execute(sql: "DELETE FROM migration_state WHERE key NOT IN ('phase', 'report')")
            try db.execute(sql: "DELETE FROM migration_source_item")
        }
        try store.recordFileIdentity()
    }

    typealias Identity = (id: String, instance: String, name: String, mode: String, phase: String?)

    static func libraryIdentity(at root: URL) throws -> Identity {
        let queue = try LibraryStore.queueForReading(root.appendingPathComponent("Library.sqlite"))
        defer { try? queue.close() }
        return try queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, instance_id, display_name, mode FROM library") else {
                throw LibraryStoreError.damaged
            }
            let phase = try String.fetchOne(db, sql: "SELECT value FROM migration_state WHERE key = 'phase'")
            return (row["id"], row["instance_id"], row["display_name"], row["mode"], phase)
        }
    }
}

// MARK: - §14.4 resume after the old library changed

public enum LegacyResumeDecision: Equatable, Sendable {
    case unchanged
    /// Changed sidecars are re-processed by old ID (phase 3); the list is
    /// what changed.
    case reprocess([String])
    /// library.json, sources or mode changed, or more than 20 % of files:
    /// discard the migration directory and start again.
    case restart(String)
}

extension LegacyMigrator {
    /// Compares the old library with the manifest recorded at the start.
    public static func resumeDecision(legacyRoot: URL, target: URL) throws -> LegacyResumeDecision {
        let queue = try LibraryStore.queueForReading(target.appendingPathComponent("Library.sqlite"))
        defer { try? queue.close() }
        let manifest = try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT relative_path, size, mtime_ns, file_id FROM migration_source_item")
                .map { StatEntry(path: $0["relative_path"], size: $0["size"], mtimeNs: $0["mtime_ns"], fileID: $0["file_id"]) }
        }
        guard !manifest.isEmpty else { return .restart("no manifest") }
        let before = Dictionary(manifest.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let now = statTree(legacyRoot)
        var changed = now.filter { before[$0.path] != $0 }.map(\.path)
        changed += Set(before.keys).subtracting(now.map(\.path)).sorted()
        guard !changed.isEmpty else { return .unchanged }
        if let structural = changed.first(where: { $0 == "library.json" || $0.hasPrefix("Sources/") || $0.hasPrefix("Settings/library") }) {
            return .restart("structural change: \(structural)")
        }
        if Double(changed.count) > Double(manifest.count) * 0.2 { return .restart("\(changed.count) of \(manifest.count) files changed") }
        return .reprocess(changed.sorted())
    }
}

// MARK: - §16.3 copies and moves

public enum LibraryOpenIdentity: Equatable, Sendable {
    case firstOpen
    case same
    /// A Finder copy of a library still present at `original`.
    case copyOf(original: String)
    /// The database file moved (original location gone).
    case moved
}

extension LibraryStore {
    /// Volume UUID and file ID of `Library.sqlite`.
    public func currentFileIdentity() throws -> String {
        let url = rootURL.appendingPathComponent("Library.sqlite")
        let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey])
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return "\(values.volumeUUIDString ?? "?"):\(info.st_ino)"
    }

    public func recordFileIdentity() throws {
        let identity = try currentFileIdentity()
        try pool.write { db in try db.execute(sql: "UPDATE library SET db_file_identity = ?", arguments: [Data(identity.utf8)]) }
    }

    /// §16.3 decision; the caller asks the user for `.copyOf`.
    public func checkOpenIdentity(registry: LibraryRegistryV2) throws -> LibraryOpenIdentity {
        let (stored, id, instance) = try pool.read { db -> (Data?, String, String) in
            guard let row = try Row.fetchOne(db, sql: "SELECT db_file_identity, id, instance_id FROM library") else {
                throw LibraryStoreError.damaged
            }
            return (row["db_file_identity"], row["id"], row["instance_id"])
        }
        let current = try currentFileIdentity()
        guard let stored else { return .firstOpen }
        let selfPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        for entry in registry.entries where entry.id == id {
            let other = URL(fileURLWithPath: entry.path)
            guard other.resolvingSymlinksInPath().standardizedFileURL.path != selfPath else { continue }
            guard FileManager.default.fileExists(atPath: other.appendingPathComponent("Library.sqlite").path) else { continue }
            if let identity = try? MigrationCommit.libraryIdentity(at: other), identity.instance == instance {
                return .copyOf(original: entry.path)
            }
        }
        if String(decoding: stored, as: UTF8.self) == current { return .same }
        return .moved
    }

    /// "Open as a new library": new IDs; derived data keyed by them is not shared.
    public func becomeNewLibrary() throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE library SET id = ?, instance_id = ?, generation = ?",
                           arguments: [UUID().uuidString, UUID().uuidString, UUID().uuidString])
        }
        try recordFileIdentity()
    }
}
