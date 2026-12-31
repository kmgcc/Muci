import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// The library's own files: what they take, whether they are sound, and its
/// database backups.
@MainActor
struct AutomationStorageHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        if [AutomationMethod.storageBackupsList, AutomationMethod.storageRestore].contains(request.method),
           sessionAccess.activeSession(for: request) == nil, let damaged = sessionAccess.damagedLibrary(for: request) {
            return await sessionAccess.respondWithoutLibrary(request) { appSession, parameters in
                try await answer(request.method, damaged, appSession, parameters)
            }
        }
        return await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.diagnosticsHealth: try await health(call)
            case AutomationMethod.storageInspect: try await inspect(call)
            case AutomationMethod.storageValidate: try await validate(call)
            case AutomationMethod.storageRepair: try await repair(call)
            case AutomationMethod.storageOrphans: try await orphans(call)
            case AutomationMethod.storageBackup: try await backUp(call)
            case AutomationMethod.storageBackupsList: try await backups(call)
            case AutomationMethod.storageBackupsDelete: try await deleteBackup(call)
            case AutomationMethod.storageRestore: try await restore(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func page(_ call: AutomationCall) throws -> (offset: Int, limit: Int) {
        let offset = try call.parameters.integer("offset", default: 0), limit = try call.parameters.integer("limit", default: 100)
        guard offset >= 0, (1...100).contains(limit) else { throw AutomationParameterError.outOfRange("offset/limit") }
        return (offset, limit)
    }

    // MARK: Checks

    /// Something wrong inside the library folder.
    private nonisolated static func storageIssues(_ store: LibraryStore, searchState: LibrarySearch.State?, root: URL) throws -> [AutomationStorageIssue] {
        func issue(_ code: String, _ key: String = "", path: String? = nil, _ reason: String) -> AutomationStorageIssue {
            AutomationStorageIssue(id: key.isEmpty ? code : "\(code):\(key)", code: code, path: path, reason: reason)
        }
        var issues = try store.integrityProblems(full: true).enumerated().map { index, problem in
            issue(problem.hasPrefix("foreign key") ? "storage.database.reference" : "storage.database.damaged", "\(index)",
                  path: root.appendingPathComponent("Library.sqlite").path, problem)
        }
        issues += try store.missingFiles().map { issue("storage.artwork.missing", $0, "The original file of a cover or motion artwork is gone.") }
        if searchState == .closed { issues.append(issue("storage.search.unavailable", "", "The search index could not be opened. storage.repair rebuilds it.")) }
        return issues
    }

    /// Songs whose file cannot be read now. Files are only looked for.
    private nonisolated static func mediaIssues(_ tracks: [TrackRecord], _ access: AutomationFileAccess) -> [AutomationStorageIssue] {
        tracks.compactMap { track -> AutomationStorageIssue? in
            let url = access.url(of: track)
            if let url, FileManager.default.isReadableFile(atPath: url.path) { return nil }
            return AutomationStorageIssue(
                id: "media-path:\(track.id)", code: "media.path.missing-or-inaccessible", trackID: AutomationLibraryQueries.uuid(track.id), path: url?.path,
                reason: "The file cannot be read now. It may be deleted, on a disk that is not connected, or without access. Recorded availability is \(track.availability).")
        }
    }

    private nonisolated static func allTracks(_ store: LibraryStore) throws -> [TrackRecord] {
        try store.trackRecords(store.trackIDs(matching: .all([])).value).value
    }

    private func health(_ call: AutomationCall) async throws -> AutomationDiagnosticsResult {
        let (offset, limit) = try page(call), session = call.session, libraryID = call.libraryID
        let jobs = session.operations.knownTaskDescriptors, state = session.search?.state, access = AutomationFileAccess(session)
        let root = session.context.rootURL
        return try await session.read { store in
            func issue(_ id: String, _ code: String, track: TrackRecord? = nil, source: SourceRow? = nil, path: String? = nil, _ reason: String) -> AutomationDiagnosticIssue {
                AutomationDiagnosticIssue(id: id, code: code, trackID: track.map { AutomationLibraryQueries.uuid($0.id) },
                                          sourceID: source.map { AutomationLibraryQueries.uuid($0.id) }, path: path ?? track.flatMap { access.url(of: $0)?.path }, reason: reason)
            }
            let counts = try store.libraryCounts().value, sources = try store.sources().value, tracks = try Self.allTracks(store)
            let badSources = sources.filter { $0.status != ReferencedSourceStatus.available.rawValue }
            var issues = badSources.map { issue("source:\($0.id)", "source.\($0.status)", source: $0, path: $0.lastKnownPath, "Source status is \($0.status).") }
            var incomplete = 0
            for track in tracks {
                if track.availability != "available" {
                    issues.append(issue("track-availability:\(track.id)", "track.availability.\(track.availability)", track: track,
                                        "Track availability is \(track.availability)."))
                }
                if track.lyrics == nil { issues.append(issue("track-lyrics:\(track.id)", "track.lyrics.missing", track: track, "The Track has no lyrics.")) }
                if track.artworkHash == nil { issues.append(issue("track-artwork:\(track.id)", "track.artwork.missing", track: track, "The Track has no artwork.")) }
                let empty = [("album", track.album), ("artist", track.artist), ("title", track.title)]
                    .filter { $0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.0)
                if !empty.isEmpty {
                    incomplete += 1
                    issues.append(issue("track-metadata:\(track.id)", "track.metadata.incomplete", track: track, "Missing metadata fields: \(empty.joined(separator: ", "))."))
                }
            }
            let failedJobs = jobs.filter { [.failed, .partialFailure].contains($0.state) }
            let runningJobs = jobs.count { [.queued, .running, .checkpointed].contains($0.state) }
            func summaries(_ job: LibraryOperationTaskDescriptor) -> [String] { job.partialFailureSummaries.isEmpty ? [job.state.rawValue] : Array(job.partialFailureSummaries.prefix(3)) }
            issues += failedJobs.map { issue("job:\($0.id.uuidString)", "job.\($0.state.rawValue)", summaries($0).joined(separator: "; ")) }
            let storage = try Self.storageIssues(store, searchState: state, root: root)
            issues += storage.map { issue($0.id, $0.code, path: $0.path, $0.reason) }
            issues.sort { $0.id < $1.id }
            let media = Self.mediaIssues(tracks, access).map { AutomationDiagnosticIssue(id: $0.id, code: $0.code, trackID: $0.trackID, path: $0.path, reason: $0.reason) }
                .sorted { $0.id < $1.id }
            let missing = counts.states[TrackAvailability.missing.rawValue] ?? 0, unavailable = counts.tracks - (counts.states[TrackAvailability.available.rawValue] ?? 0)
            let checks = [
                "library": "ok", "sources": badSources.isEmpty ? "ok" : "attention", "missingTracks": missing == 0 ? "ok" : "attention",
                "unavailableTracks": unavailable == 0 ? "ok" : "attention", "lyricsCoverage": counts.withLyrics == counts.tracks ? "complete" : "partial",
                "artworkCoverage": counts.withArtwork == counts.tracks ? "complete" : "partial", "metadataCoverage": incomplete == 0 ? "complete" : "partial",
                "jobs": runningJobs > 0 ? "running" : failedJobs.isEmpty ? "idle" : "attention", "mediaPresence": media.isEmpty ? "ok" : "attention",
                "storage": storage.isEmpty ? "ok" : "attention", "search": state.map { "\($0)" } ?? "closed",
            ]
            return AutomationDiagnosticsResult(
                healthy: badSources.isEmpty && unavailable == 0 && failedJobs.isEmpty && media.isEmpty && storage.isEmpty, libraryID: libraryID,
                trackCount: counts.tracks, playlistCount: counts.playlists, missingTrackCount: missing, unavailableTrackCount: unavailable,
                missingLyricsTrackCount: counts.tracks - counts.withLyrics, missingArtworkTrackCount: counts.tracks - counts.withArtwork,
                incompleteMetadataTrackCount: incomplete, sourceCount: sources.count,
                sourceIssues: badSources.map { "\($0.displayName): \($0.status) (\($0.lastKnownPath))" }, runningJobCount: runningJobs, checks: checks,
                failedJobCount: failedJobs.count,
                failedJobSummaries: Array(failedJobs.flatMap { job in summaries(job).map { "\(job.id.uuidString): \($0)" } }.prefix(50)),
                storageValidation: storage.isEmpty ? "passed" : "failed", storageValidationMessage: storage.first?.reason,
                issues: Array(issues.dropFirst(offset).prefix(limit)), issueCount: issues.count, offset: offset, limit: limit, hasMore: offset + limit < issues.count,
                mediaIssues: Array(media.dropFirst(offset).prefix(limit)), mediaIssueCount: media.count, mediaHasMore: offset + limit < media.count)
        }
    }

    private nonisolated static func usage(_ store: LibraryStore, derived: URL, caches: URL) throws -> [String: AutomationStorageUsagePart] {
        let usage = try store.storageUsage()
        return ["database": usage.database, "managedAudio": usage.media, "artwork": usage.artwork, "motionArtwork": usage.motion, "backups": usage.backups,
                "searchIndex": LibraryStore.measure(derived), "caches": LibraryStore.measure(caches)]
            .mapValues { AutomationStorageUsagePart(fileCount: $0.count, bytes: $0.logical, allocatedBytes: $0.allocated) }
    }

    private func storage(_ call: AutomationCall, checks: Bool, offset: Int = 0, limit: Int = 100, message: String) async throws -> AutomationStorageResult {
        let session = call.session, context = session.context, mode = session.mode.rawValue, state = session.search?.state, access = AutomationFileAccess(session)
        guard let info = session.info else { throw StoreLibrarySessionError.closed }
        let derived = LibraryDerivedData.root(libraryID: info.id, instanceID: info.instanceID), caches = StorePlaybackStack.cacheRoot(instanceID: info.instanceID)
        return try await session.read { store in
            let issues = checks ? try Self.storageIssues(store, searchState: state, root: context.rootURL) : []
            let media = checks ? Self.mediaIssues(try Self.allTracks(store), access).sorted { $0.id < $1.id } : []
            return AutomationStorageResult(
                libraryID: context.id, mode: mode, rootPath: context.rootURL.path, schemaVersion: LibraryStore.schemaVersion,
                usage: try Self.usage(store, derived: derived, caches: caches), validation: !checks ? "notRun" : issues.isEmpty ? "passed" : "failed",
                issues: issues, mediaIssues: media, offset: offset, limit: limit,
                message: checks && !issues.isEmpty ? "Storage validation found issues; nothing was changed." : message)
        }
    }

    private func inspect(_ call: AutomationCall) async throws -> AutomationStorageResult {
        try await storage(call, checks: false, message: "Storage was measured; nothing was changed.")
    }

    private func validate(_ call: AutomationCall) async throws -> AutomationStorageResult {
        let (offset, limit) = try page(call)
        return try await storage(call, checks: true, offset: offset, limit: limit, message: "The Library's storage is consistent.")
    }

    private func orphans(_ call: AutomationCall) async throws -> AutomationStorageOrphansResult {
        let (offset, limit) = try page(call), libraryID = call.libraryID
        let files = try await call.session.read { try $0.orphanFiles() }
        return AutomationStorageOrphansResult(libraryID: libraryID, files: files, offset: offset, limit: limit,
                                              message: files.isEmpty ? "Every file in the Library folder has a record." : "These files have no record; nothing was deleted.")
    }

    private func repair(_ call: AutomationCall) async throws -> AutomationStorageResult {
        guard try !call.dryRun() else {
            return try await storage(call, checks: false, message: "Preview only. Repair rebuilds the search index and list thumbnails and removes files an interrupted import left behind.")
        }
        let session = call.session
        try await session.operations.run(as: .other) {
            // Imports run as operations too, so what is in Staging for an hour is nobody's.
            try await session.read { store in
                try store.clearStaging(before: Date().addingTimeInterval(-3600))
                try store.clearThumbnails()
            }
            await session.search?.rebuildNow()
        }
        return try await storage(call, checks: true, message: "The search index and list thumbnails were rebuilt.")
    }

    // MARK: Backups

    private nonisolated static func backup(_ file: LibraryStore.BackupFile) -> AutomationStorageBackup {
        AutomationStorageBackup(name: file.name, path: file.url.path, createdAt: file.createdAt, bytes: file.bytes)
    }

    private func namedBackup(_ call: AutomationCall) async throws -> LibraryStore.BackupFile {
        let name = try call.parameters.string("name", required: true)!
        guard let backup = try await call.session.read({ try $0.backups() }).first(where: { $0.name == name }) else {
            throw AutomationFailure(.invalidRequest, "No backup has this name. Use storage.backups.list.", details: .object(["name": .string(name)]))
        }
        return backup
    }

    private func backUp(_ call: AutomationCall) async throws -> AutomationStorageBackupResult {
        let libraryID = call.libraryID
        return try await call.session.read { store in
            let made = try store.createBackup(), removed = try store.pruneBackups()
            guard let file = try store.backups().first(where: { $0.url.lastPathComponent == made.url.lastPathComponent }) else { throw BackupError.verifyFailed("backup not kept") }
            return AutomationStorageBackupResult(
                libraryID: libraryID, backup: Self.backup(file), removedBackups: removed.map { ($0 as NSString).deletingPathExtension },
                message: "The Library database was copied and verified. Audio, covers and motion artwork are not part of a backup.")
        }
    }

    private func backups(_ call: AutomationCall) async throws -> AutomationStorageBackupsResult {
        let files = try await call.session.read { try $0.backups() }
        return AutomationStorageBackupsResult(libraryID: call.libraryID, backups: files.map(Self.backup), message: files.isEmpty ? "The Library has no backups." : "Newest first.")
    }

    private func deleteBackup(_ call: AutomationCall) async throws -> AutomationStorageBackupsResult {
        let backup = try await namedBackup(call), name = backup.name
        guard try !call.dryRun() else {
            return AutomationStorageBackupsResult(libraryID: call.libraryID, backups: [Self.backup(backup)], message: "Preview only. This backup would be deleted.")
        }
        try await call.confirmed(title: "删除这份备份？", text: "将删除 \(Self.day(backup.createdAt)) 的资料库备份。删除后无法恢复。")
        let left = try await call.session.read { store in
            try store.deleteBackup(named: name)
            return try store.backups()
        }
        return AutomationStorageBackupsResult(libraryID: call.libraryID, backups: left.map(Self.backup), message: "The backup \(name) was deleted.")
    }

    private func restore(_ call: AutomationCall) async throws -> AutomationStorageRestoreResult {
        let backup = try await namedBackup(call), libraryID = call.libraryID, appSession = call.appSession
        func result(previous: LibraryStore.BackupFile? = nil, applied: Bool, _ message: String) -> AutomationStorageRestoreResult {
            AutomationStorageRestoreResult(libraryID: libraryID, restored: Self.backup(backup), previous: previous.map(Self.backup), applied: applied, dryRun: !applied,
                                           message: message)
        }
        guard try !call.dryRun() else {
            return result(applied: false, "Preview only. Edits, playlists and history since the backup would be undone; the present state is backed up first.")
        }
        try await call.confirmed(
            title: "将资料库恢复到 \(Self.day(backup.createdAt))？",
            text: "此后的编辑、歌单改动和播放记录会退回到当时的状态。恢复前会先备份现在的资料库，播放将停止。")
        let previous = try await appSession.libraries.restore(libraryID, backup: backup.name)
        return result(previous: previous, applied: true, "The Library was restored and reopened.")
    }

    /// A library that does not open because its database is damaged: its
    /// backups can still be listed and put in its place.
    private func answer(_ method: String, _ library: LibraryManager.DamagedLibrary, _ appSession: AppSessionHost,
                        _ parameters: AutomationParameters) async throws -> any Encodable & Sendable {
        guard let id = library.id else { throw LibraryManagerError.damaged(library.root) }
        let root = library.root
        let files = await LibraryManager.offMainValue { LibraryStore.backups(at: root) }
        if method == AutomationMethod.storageBackupsList {
            return AutomationStorageBackupsResult(libraryID: id, backups: files.map(Self.backup), message: "The Library is damaged and does not open. storage.restore puts one of its backups in its place.")
        }
        let name = try parameters.string("name", required: true)!
        guard let backup = files.first(where: { $0.name == name }) else {
            throw AutomationFailure(.invalidRequest, "No backup has this name. Use storage.backups.list.", details: .object(["name": .string(name)]))
        }
        guard try !parameters.boolean("dryRun", default: false) else {
            return AutomationStorageRestoreResult(libraryID: id, restored: Self.backup(backup), previous: nil, applied: false, dryRun: true,
                                                  message: "Preview only. The backup would take the place of the damaged database, which is kept in the Library folder.")
        }
        guard try parameters.boolean("confirm", default: false) else { throw AutomationFailure.confirmationRequired(details: nil) }
        guard await AutomationInteraction.confirmDestructiveOperation(
            title: "将资料库恢复到 \(Self.day(backup.createdAt))？", message: "此后的编辑、歌单改动和播放记录会退回到当时的状态。损坏的文件会留在资料库文件夹里。"
        ) else { throw AutomationFailure.interactionCancelled }
        try await appSession.libraries.recoverDamaged(library, backup: name)
        return AutomationStorageRestoreResult(libraryID: id, restored: Self.backup(backup), previous: nil, applied: true, dryRun: false,
                                              message: "The Library was restored and opened. The damaged files are kept in its Damaged folder.")
    }

    private static func day(_ date: Date) -> String { date.formatted(date: .long, time: .shortened) }
}
