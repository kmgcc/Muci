import Darwin
import Foundation
import GRDB

/// Identity of a file at intent time; destructive steps check it first (§9.6).
public struct FileIdentity: Codable, Sendable, Equatable {
    public var fileID: Int64
    public var size: Int64
    public var volumeUUID: String?

    static func of(_ url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return FileIdentity(fileID: Int64(bitPattern: UInt64(info.st_ino)), size: Int64(info.st_size), volumeUUID: volume)
    }

    /// Volume UUID may be unknown on either side; inode and size must match.
    func matches(_ other: FileIdentity?) -> Bool {
        guard let other else { return false }
        return fileID == other.fileID && size == other.size && (volumeUUID == nil || other.volumeUUID == nil || volumeUUID == other.volumeUUID)
    }
}

public enum FileOperationError: Error, Equatable {
    case notPrepared(String)
    case sourceChanged
}

/// What startup compensation did (design §10.2), one list per outcome.
public struct FileOperationRecovery: Sendable, Equatable {
    /// File and rows both present: the confirming transaction was written.
    public var completed: [String] = []
    /// Undone: staging or an unconfirmed managed copy removed; the single
    /// item reports failure and can be retried.
    public var failed: [String] = []
    /// Destructive step carried out now (identity still matched).
    public var executed: [String] = []
    /// Identity no longer matches: nothing touched, the user decides.
    public var conflicts: [String] = []
    /// Waiting for the user (trash) or for its business confirmation (NCM output).
    public var waiting: [String] = []
    public var stagingRemoved = 0
}

/// design §10: intent (short transaction) → file work outside the
/// database → confirming transaction, for managed audio, user-file trash
/// and NCM output. `asset_file_write` / `asset_file_gc` live in FileAreaGC,
/// `file_import` in Filing.
extension LibraryStore {
    struct ImportMediaPayload: Codable {
        var assetID: String
        var managedPath: String
        var staging: String
        /// Companions placed with the file (a WavPack correction, a CUE sheet).
        var companions: [String]?
    }

    struct DeletePayload: Codable {
        var path: String       // Media-relative for delete_media, absolute for trash_user_file
        var identity: FileIdentity
        var locationID: String?
    }

    struct NCMPayload: Codable {
        var output: String     // absolute
        var expectedSize: Int64?
        var digest: String?
    }

    func insertOperation(_ db: Database, id: String, kind: String, state: String = "prepared", payload: some Encodable, notBefore: Int64? = nil) throws {
        let text = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        try db.execute(sql: "INSERT INTO pending_file_operation (id, kind, state, payload, not_before, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                       arguments: [id, kind, state, text, notBefore, Self.nowMs(), Self.nowMs()])
    }

    // MARK: import_media

    /// A managed copy of `source` and its companions, in `Media/` and
    /// waiting for its rows: intent, then file work. The confirming
    /// transaction is `commitImport`'s; `abandonImport` undoes it.
    public func placeManagedMedia(_ source: URL, companions: [(role: String, url: URL)] = [], assetID: String = UUID().uuidString) throws -> PlacedMedia {
        let id = UUID().uuidString, staging = "import-\(id)"
        let path = ManagedMediaArea.relativePath(assetID: assetID, ext: source.pathExtension)
        let extras = companions.map { (role: $0.role, url: $0.url, path: ManagedMediaArea.relativePath(assetID: assetID, role: $0.role, ext: $0.url.pathExtension)) }
        try pool.write { db in
            try insertOperation(db, id: id, kind: "import_media", payload: ImportMediaPayload(
                assetID: assetID, managedPath: path, staging: staging, companions: extras.isEmpty ? nil : extras.map(\.path)))
        }
        let stagingURL = rootURL.appendingPathComponent("Staging").appendingPathComponent(staging)
        let area = ManagedMediaArea(root: rootURL.appendingPathComponent("Media"), staging: stagingURL)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        func place(_ url: URL, at path: String) throws -> PlacedMedia.File {
            let placed = try area.place(from: url, at: path)
            return PlacedMedia.File(managedPath: path, stat: ImportFileStat(volumeUUID: placed.volumeUUID, fileID: placed.fileID,
                                                                            size: placed.bytes, mtimeNs: placed.mtimeNs), digest: placed.digest)
        }
        do {
            let main = try place(source, at: path)
            var files: [String: PlacedMedia.File] = [:]
            for extra in extras { files[extra.role] = try place(extra.url, at: extra.path) }
            return PlacedMedia(operationID: id, assetID: assetID, main: main, companions: files)
        } catch {
            for path in [path] + extras.map(\.path) { try? FileManager.default.removeItem(at: area.url(path)) }
            try? finishOperation(id)
            throw error
        }
    }

    /// Removes an output this import wrote and nothing uses.
    public func abandonNCMOutput(_ operation: String) {
        guard let text = try? pool.read({ db in
            try String.fetchOne(db, sql: "SELECT payload FROM pending_file_operation WHERE id = ? AND kind = 'ncm_output'", arguments: [operation])
        }), let payload = try? JSONDecoder().decode(NCMPayload.self, from: Data(text.utf8)) else { return }
        try? FileManager.default.removeItem(atPath: payload.output)
        try? finishOperation(operation)
    }

    // MARK: Existing-asset companions

    /// Stages companions for an existing media asset (e.g. a CUE sheet when
    /// approving a split) so `commitImport` records them inside the same
    /// transaction as the track update. In managed mode, copies are placed
    /// into `Media/<aa>/<assetID>.<role>.<ext>`.
    public func stageExistingCompanions(assetID: String, companions: [(role: String, url: URL)]) throws {
        var staged: [PendingCompanion] = []
        var placedPaths: [String] = []
        let stagingURL = rootURL.appendingPathComponent("Staging").appendingPathComponent("companion-\(UUID().uuidString)")
        let area = ManagedMediaArea(root: rootURL.appendingPathComponent("Media"), staging: stagingURL)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        do {
            for companion in companions {
                let path = ManagedMediaArea.relativePath(assetID: assetID, role: companion.role, ext: companion.url.pathExtension)
                let placed = try area.place(from: companion.url, at: path, replaceExisting: true)
                placedPaths.append(path)
                staged.append(.managed(role: companion.role, file: PlacedMedia.File(
                    managedPath: path,
                    stat: ImportFileStat(volumeUUID: placed.volumeUUID, fileID: placed.fileID, size: placed.bytes, mtimeNs: placed.mtimeNs),
                    digest: placed.digest)))
            }
        } catch {
            for path in placedPaths {
                let referenced = (try? pool.read { db in
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM media_companion WHERE managed_path = ?", arguments: [path]) ?? 0
                }) ?? 1
                if referenced == 0 { try? FileManager.default.removeItem(at: area.url(path)) }
            }
            throw error
        }
        pendingCompanions.withLock { $0[assetID] = staged }
    }

    /// Stages referenced companions for an existing media asset.
    public func stageExistingCompanions(assetID: String, companions: [ImportedCompanion]) {
        pendingCompanions.withLock { $0[assetID] = companions.map(PendingCompanion.referenced) }
    }

    func clearPendingCompanions(for assetID: String) {
        _ = pendingCompanions.withLock { $0.removeValue(forKey: assetID) }
    }

    func abandonPendingCompanions(for assetID: String) {
        guard let staged = pendingCompanions.withLock({ $0.removeValue(forKey: assetID) }) else { return }
        for item in staged {
            guard case .managed(_, let file) = item else { continue }
            let referenced = (try? pool.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM media_companion WHERE media_asset_id = ? AND managed_path = ?",
                                 arguments: [assetID, file.managedPath]) ?? 0
            }) ?? 0
            if referenced == 0 { try? FileManager.default.removeItem(at: media.url(file.managedPath)) }
        }
    }

    /// Undoes file work whose rows will not be written: the managed copies
    /// and the decrypted NCM output this import made.
    public func abandonImport(_ item: ImportedMedia) {
        switch item.placement {
        case .managed(let placed):
            for file in [placed.main] + placed.companions.values { try? FileManager.default.removeItem(at: media.url(file.managedPath)) }
            try? finishOperation(placed.operationID)
        case .existing(let assetID):
            abandonPendingCompanions(for: assetID)
        case .referenced:
            break
        }
        if let operation = item.conversion?.operationID { abandonNCMOutput(operation) }
    }

    // MARK: delete_media

    /// Call inside the transaction that removes the asset's last track; the
    /// caller commits it durably (`durableWrite`). Records the file identity.
    package func queueMediaDeletion(_ db: Database, managedPath: String, notBefore: Int64? = nil) throws {
        guard let identity = FileIdentity.of(media.url(managedPath)) else { return }
        try insertOperation(db, id: UUID().uuidString, kind: "delete_media",
                            payload: DeletePayload(path: managedPath, identity: identity, locationID: nil), notBefore: notBefore)
    }

    // MARK: trash_user_file

    /// Intent after the user confirmed moving an in-place file to the Trash.
    public func queueTrash(locationID: String, path: URL) throws {
        _ = try durableWrite { db in try queueTrash(db, path: path, locationID: locationID) }
    }

    /// The same inside the transaction that removes the file's tracks.
    func queueTrash(_ db: Database, path: URL, locationID: String? = nil) throws {
        guard let identity = FileIdentity.of(path) else { throw FileOperationError.sourceChanged }
        try insertOperation(db, id: UUID().uuidString, kind: "trash_user_file",
                            payload: DeletePayload(path: path.path, identity: identity, locationID: locationID))
    }

    // MARK: ncm_output

    /// Intent: the decrypted output's path; it never replaces an existing file.
    public func beginNCMOutput(to output: URL) throws -> String {
        // Compensation removes an unconfirmed output: it must be ours alone.
        guard !FileManager.default.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
        let id = UUID().uuidString
        try pool.write { db in try insertOperation(db, id: id, kind: "ncm_output", payload: NCMPayload(output: output.path)) }
        return id
    }

    /// The output at `file` is complete: records its size and digest.
    public func markNCMOutputWritten(_ id: String, at file: URL) throws {
        guard let size = ImportFileStat.of(file)?.size, let digest = HashFileArea.hashFile(file) else { throw CocoaError(.fileReadNoSuchFile) }
        try markNCMOutputWritten(id, size: size, digest: digest)
    }

    /// The output is written and checked: records what a complete file is.
    public func markNCMOutputWritten(_ id: String, size: Int64, digest: String) throws {
        try pool.write { db in
            guard let text = try String.fetchOne(db, sql: "SELECT payload FROM pending_file_operation WHERE id = ?", arguments: [id]) else {
                throw FileOperationError.notPrepared(id)
            }
            var payload = try JSONDecoder().decode(NCMPayload.self, from: Data(text.utf8))
            payload.expectedSize = size
            payload.digest = digest
            try db.execute(sql: "UPDATE pending_file_operation SET payload = ?, state = 'written', updated_at = ? WHERE id = ?",
                           arguments: [String(decoding: try JSONEncoder().encode(payload), as: UTF8.self), Self.nowMs(), id])
        }
    }

    /// Confirmation: the caller's track rows and the operation row together.
    public func finishOperation(_ id: String, rows: (Database) throws -> Void = { _ in }) throws {
        try pool.write { db in
            try rows(db)
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [id])
        }
    }

    // MARK: Running and compensation

    /// Carries out due destructive operations (delete_media, trash_user_file):
    /// identity first, in-use files wait (§10.4; managed files register
    /// their `Media/`-relative path in `inUse`). One that cannot be carried
    /// out is reported and tried again next time. `includingTrash: false` at
    /// opening: moving the user's files is not repeated without them (§10.2).
    @discardableResult
    public func runFileOperations(now: Int64 = LibraryStore.nowMs(), inUse: InUseRegistry = InUseRegistry(),
                                  includingTrash: Bool = true) throws -> FileOperationRecovery {
        var result = FileOperationRecovery()
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, kind, payload FROM pending_file_operation
                WHERE (kind = 'delete_media' OR (kind = 'trash_user_file' AND ?)) AND state = 'prepared' AND (not_before IS NULL OR not_before <= ?)
                ORDER BY created_at
                """, arguments: [includingTrash, now])
        }
        for row in rows {
            let id: String = row["id"]
            let payload = try JSONDecoder().decode(DeletePayload.self, from: Data((row["payload"] as String).utf8))
            do {
                if row["kind"] == "delete_media" {
                    try executeDelete(id: id, payload: payload, now: now, inUse: inUse, into: &result)
                } else {
                    try executeTrash(id: id, payload: payload, into: &result)
                }
            } catch {
                try setState(id, "prepared", error: String(describing: error))
                result.failed.append(id)
            }
        }
        return result
    }

    private func executeDelete(id: String, payload: DeletePayload, now: Int64, inUse: InUseRegistry, into result: inout FileOperationRecovery) throws {
        let url = media.url(payload.path)
        guard let current = FileIdentity.of(url) else {
            try finishOperation(id); result.completed.append(id); return
        }
        guard payload.identity.matches(current) else {
            try setState(id, "conflict", error: "identity changed"); result.conflicts.append(id); return
        }
        // Still referenced again (re-import of the same asset path)? Keep it.
        let referenced = try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM media_location WHERE managed_path = ?1)
                     + (SELECT count(*) FROM media_companion WHERE managed_path = ?1)
                """, arguments: [payload.path]) ?? 0
        }
        if referenced > 0 { try finishOperation(id); result.completed.append(id); return }
        if inUse.contains(payload.path) {
            try pool.write { db in try db.execute(sql: "UPDATE pending_file_operation SET not_before = ? WHERE id = ?", arguments: [now + 60_000, id]) }
            result.waiting.append(id); return
        }
        try FileManager.default.removeItem(at: url)
        try finishOperation(id)
        result.executed.append(id)
    }

    private func executeTrash(id: String, payload: DeletePayload, into result: inout FileOperationRecovery) throws {
        let url = URL(fileURLWithPath: payload.path)
        let markRemoved: (Database) throws -> Void = { db in
            // Put back from the Trash, it is wanted again.
            try db.execute(sql: "DELETE FROM ignore_rule WHERE (volume_uuid = ? AND file_id = ?) OR last_known_path = ?",
                           arguments: [payload.identity.volumeUUID, payload.identity.fileID, payload.path])
            if let location = payload.locationID {
                try db.execute(sql: "UPDATE media_location SET availability = 'removed' WHERE id = ?", arguments: [location])
            }
        }
        guard let current = FileIdentity.of(url) else {
            try finishOperation(id, rows: markRemoved); result.completed.append(id); return
        }
        guard payload.identity.matches(current) else {
            try setState(id, "conflict", error: "identity changed"); result.conflicts.append(id); return
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        try finishOperation(id, rows: markRemoved)
        result.executed.append(id)
    }

    private func setState(_ id: String, _ state: String, error: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE pending_file_operation SET state = ?, last_error = ?, attempts = attempts + 1, updated_at = ? WHERE id = ?",
                           arguments: [state, error, Self.nowMs(), id])
        }
    }

    /// Startup (design §10.2 "崩溃后" column), before the session is published.
    /// Destructive kinds are not executed here when their file is in use or
    /// still waiting for `not_before`; `runFileOperations` does that later.
    /// Asset-area writes and staging leftovers are handled afterwards.
    public func compensateFileOperations(now: Int64 = LibraryStore.nowMs()) throws -> FileOperationRecovery {
        var result = FileOperationRecovery()
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, kind, state, payload FROM pending_file_operation WHERE kind IN ('import_media','delete_media','trash_user_file','ncm_output','file_import')")
        }
        let fm = FileManager.default
        for row in rows {
            let id: String = row["id"], kind: String = row["kind"], state: String = row["state"]
            let data = Data((row["payload"] as String).utf8)
            switch kind {
            case "import_media":
                guard state == "prepared" else { continue }
                let payload = try JSONDecoder().decode(ImportMediaPayload.self, from: data)
                let final = media.url(payload.managedPath)
                let confirmed = try pool.read { db in
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM media_location WHERE managed_path = ?", arguments: [payload.managedPath]) ?? 0
                } > 0
                try? fm.removeItem(at: rootURL.appendingPathComponent("Staging").appendingPathComponent(payload.staging))
                if confirmed {
                    try finishOperation(id); result.completed.append(id)
                } else {
                    // The original is still at its source; this copy has no rows.
                    for url in [final] + (payload.companions ?? []).map(media.url) { try? fm.removeItem(at: url) }
                    try setState(id, "failed", error: "interrupted before confirmation")
                    result.failed.append(id)
                }
            case "delete_media":
                guard state == "prepared" else { continue }
                let payload = try JSONDecoder().decode(DeletePayload.self, from: data)
                let current = FileIdentity.of(media.url(payload.path))
                if current == nil { try finishOperation(id); result.completed.append(id) }
                else if !payload.identity.matches(current) { try setState(id, "conflict", error: "identity changed"); result.conflicts.append(id) }
                else { result.waiting.append(id) }  // runFileOperations deletes it, honouring in-use and not_before
            case "trash_user_file":
                guard state == "prepared" else { continue }
                let payload = try JSONDecoder().decode(DeletePayload.self, from: data)
                let current = FileIdentity.of(URL(fileURLWithPath: payload.path))
                if current == nil {
                    try finishOperation(id) { db in
                        try db.execute(sql: "DELETE FROM ignore_rule WHERE (volume_uuid = ? AND file_id = ?) OR last_known_path = ?",
                                       arguments: [payload.identity.volumeUUID, payload.identity.fileID, payload.path])
                        if let location = payload.locationID {
                            try db.execute(sql: "UPDATE media_location SET availability = 'removed' WHERE id = ?", arguments: [location])
                        }
                    }
                    result.completed.append(id)
                } else if !payload.identity.matches(current) {
                    try setState(id, "conflict", error: "identity changed"); result.conflicts.append(id)
                } else {
                    // Not repeated without the user: the intent stays.
                    result.waiting.append(id)
                }
            case "ncm_output":
                let payload = try JSONDecoder().decode(NCMPayload.self, from: data)
                let output = URL(fileURLWithPath: payload.output)
                let identity = FileIdentity.of(output)
                let referenced = try pool.read { db in
                    try Int.fetchOne(db, sql: """
                        SELECT count(*) FROM media_location
                        WHERE last_known_path IN (?, ?)
                           OR (? IS NOT NULL AND ? IS NOT NULL AND volume_uuid = ? AND file_id = ?)
                        """, arguments: [payload.output, output.standardizedFileURL.path,
                                         identity?.volumeUUID, identity?.fileID, identity?.volumeUUID, identity?.fileID]) ?? 0
                } > 0
                if referenced {
                    try finishOperation(id)
                    result.completed.append(id)
                    continue
                }
                let complete = state == "written" && payload.digest != nil
                    && identity?.size == payload.expectedSize && HashFileArea.hashFile(output) == payload.digest
                if complete {
                    result.waiting.append(id)  // the importer confirms it (creates or links the track)
                } else if state == "prepared" || state == "written" {
                    try? fm.removeItem(at: output)
                    try finishOperation(id)
                    result.failed.append(id)
                }
            case Self.filingKind:
                try compensateFiling(id, payload: try JSONDecoder().decode(FilingPayload.self, from: data), into: &result)
            default:
                continue
            }
        }
        let recovered = try recoverFileOperations(now: now)
        result.stagingRemoved = recovered.staging
        return result
    }
}
