import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// The folders and files an in-place library reads its songs from.
@MainActor
struct AutomationSourceHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            if request.method == AutomationMethod.sourceList {
                guard AutomationResponseSupport.isEmptyParameters(request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
                return AutomationSourceListResult(sources: try await sources(call).map(Self.summary))
            }
            guard call.session.mode == .referenced else {
                throw AutomationFailure(.invalidRequest, "Sources belong to referenced libraries; the active library keeps its own copies of its files.")
            }
            return switch request.method {
            case AutomationMethod.sourceGet: AutomationSourceGetResult(source: Self.summary(try await source(call)))
            case AutomationMethod.sourceConfigExport: try await exportConfiguration(call)
            case AutomationMethod.sourceConfigImport: try await importConfiguration(call)
            case AutomationMethod.sourceRename: try await rename(call)
            case AutomationMethod.sourceRefresh: try await refresh(call)
            case AutomationMethod.sourceCreate: try await create(call)
            case AutomationMethod.sourceBindPlaylist: try await bind(call)
            case AutomationMethod.sourceUnbindPlaylist: try await unbind(call)
            case AutomationMethod.sourceReconnect: try await reconnect(call)
            case AutomationMethod.sourceSetExcludedPath: try await exclude(call)
            case AutomationMethod.sourceSetMonitorPolicy: try await monitor(call)
            case AutomationMethod.sourceRemove: try await remove(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func sources(_ call: AutomationCall) async throws -> [SourceRow] { try await call.session.read { try $0.sources().value } }

    private func source(_ call: AutomationCall, key: String = "sourceID") async throws -> SourceRow {
        let id = try call.parameters.uuid(key, required: true)!
        guard let source = try await sources(call).first(where: { $0.id == id.uuidString }) else {
            throw AutomationFailure(.invalidRequest, "The requested Source does not exist.", details: .object(["sourceID": .string(id.uuidString)]))
        }
        return source
    }

    private nonisolated static func summary(_ source: SourceRow) -> AutomationSourceSummary {
        AutomationSourceSummary(
            id: AutomationLibraryQueries.uuid(source.id), mode: source.kind.rawValue, displayName: source.displayName, path: source.lastKnownPath,
            status: source.status, lastScan: source.lastCheckedAt.map(AutomationLibraryQueries.date),
            playlistIDs: source.bindings.map { AutomationLibraryQueries.uuid($0.playlistID) }, excludedRelativePaths: source.excludedPaths,
            monitorPolicy: source.monitorPolicy, bindings: AutomationLibraryQueries.bindings(source))
    }

    /// What a change left, as `source.*` writes answer.
    private func changed(_ source: SourceRow, _ call: AutomationCall, _ message: String) async throws -> AutomationSourceCreateResult {
        AutomationSourceCreateResult(applied: true, source: try await sources(call).first { $0.id == source.id }.map(Self.summary), message: message)
    }

    // MARK: Policy documents

    private nonisolated static func configuration(_ source: SourceRow) -> AutomationSourceConfiguration {
        AutomationSourceConfiguration(sourceID: AutomationLibraryQueries.uuid(source.id), displayName: source.displayName, monitorPolicy: source.monitorPolicy,
                                      excludedRelativePaths: source.excludedPaths)
    }

    private static func revision(_ libraryID: UUID, _ configurations: [AutomationSourceConfiguration]) throws -> String {
        let document = AutomationSourceConfigurationDocument(originLibraryID: libraryID, sources: configurations)
        return AutomationLibraryQueries.digest("source-config-v1-", try AutomationWireCoding.encoder().encode(document))
    }

    private func exportConfiguration(_ call: AutomationCall) async throws -> AutomationSourceConfigurationExportResult {
        guard AutomationResponseSupport.isEmptyParameters(call.request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
        let configurations = try await sources(call).map(Self.configuration)
        return AutomationSourceConfigurationExportResult(
            libraryID: call.libraryID, revision: try Self.revision(call.libraryID, configurations),
            document: AutomationSourceConfigurationDocument(originLibraryID: call.libraryID, sources: configurations))
    }

    private func importConfiguration(_ call: AutomationCall) async throws -> AutomationSourceConfigurationImportResult {
        let parameters = call.parameters, libraryID = call.libraryID
        guard let raw = parameters.values["document"] else { throw AutomationParameterError.missing("document") }
        let document: AutomationSourceConfigurationDocument
        do {
            document = try AutomationWireCoding.decoder().decode(AutomationSourceConfigurationDocument.self, from: AutomationWireCoding.encoder().encode(raw))
        } catch {
            throw AutomationParameterError.invalidValue("document")
        }
        let exported = Set(document.sources.map(\.sourceID))
        guard document.schemaVersion == 1, document.sources.count <= 100, exported.count == document.sources.count else { throw AutomationParameterError.invalidValue("document") }

        let rawMap = try parameters.object("sourceIDMap") ?? [:]
        guard rawMap.count <= 100 else { throw AutomationParameterError.outOfRange("sourceIDMap") }
        var map: [UUID: UUID] = [:]
        for (key, value) in rawMap {
            guard let from = UUID(uuidString: key), exported.contains(from), case .string(let text) = value, let to = UUID(uuidString: text) else {
                throw AutomationParameterError.invalidValue("sourceIDMap")
            }
            map[from] = to
        }
        guard document.originLibraryID == libraryID || Set(map.keys) == exported else { throw AutomationParameterError.invalidValue("sourceIDMap.crossLibraryRequired") }

        let current = try await sources(call)
        let byID = Dictionary(uniqueKeysWithValues: current.map { (AutomationLibraryQueries.uuid($0.id), $0) })
        let configurations = current.map(Self.configuration), revision = try Self.revision(libraryID, configurations)
        try call.expect(try parameters.string("expectedRevision"), is: revision, message: "The Source configuration changed since it was exported.")

        var targets: [AutomationSourceConfiguration] = [], used: Set<UUID> = [], excludedCount = 0
        for configuration in document.sources {
            let name = configuration.displayName.trimmingCharacters(in: .whitespacesAndNewlines), paths = configuration.excludedRelativePaths
            let id = map[configuration.sourceID] ?? configuration.sourceID
            excludedCount += paths.count
            guard !name.isEmpty, name.count <= 120, ReferencedSourceMonitorPolicy(rawValue: configuration.monitorPolicy) != nil, used.insert(id).inserted,
                  let source = byID[id], excludedCount <= 1_000, source.kind == .directory || paths.isEmpty else {
                throw AutomationParameterError.invalidValue("document.sources")
            }
            guard Set(paths).count == paths.count, paths.allSatisfy({ TrackMediaLocator.isSafeRelativePath($0) && $0.count <= 1024 }) else {
                throw AutomationParameterError.invalidValue("document.sources.excludedRelativePaths")
            }
            targets.append(AutomationSourceConfiguration(sourceID: id, displayName: name, monitorPolicy: configuration.monitorPolicy, excludedRelativePaths: paths))
        }
        let changes = targets.filter { target in byID[target.sourceID].map(Self.configuration) != target }
        let unchanged = targets.map(\.sourceID).filter { id in !changes.contains { $0.sourceID == id } }
        let dryRun = try call.dryRun()
        guard !dryRun, !changes.isEmpty else {
            let preview = Dictionary((configurations + targets).map { ($0.sourceID, $0) }) { _, new in new }
            return AutomationSourceConfigurationImportResult(libraryID: libraryID, applied: false, dryRun: dryRun, revision: revision,
                                                             configurations: Array(preview.values), unchangedSourceIDs: unchanged)
        }
        guard try parameters.boolean("confirm", default: false) else {
            throw AutomationFailure.confirmationRequired("Apply the Source policy changes from this configuration?", details: .object([
                "sourceCount": .number(Double(changes.count)), "expectedRevision": .string(revision), "requiresForegroundConfirmation": .boolean(true),
            ]))
        }
        try await call.confirmed(title: "导入来源配置？", text: "这会更新 \(changes.count) 个来源的名称、自动扫描方式和排除的文件夹。")

        var updated: [UUID] = [], failures: [AutomationSourceConfigurationFailure] = []
        for change in changes {
            guard let source = byID[change.sourceID] else { continue }
            do {
                try await call.session.write { store in
                    _ = try await store.updateSource(source.id, displayName: change.displayName, monitorPolicy: change.monitorPolicy)
                    _ = try await store.setExcludedPaths(source.id, Set(change.excludedRelativePaths))
                }
                updated.append(change.sourceID)
                // Folders taken back in have songs to find.
                if !Set(source.excludedPaths).isSubset(of: change.excludedRelativePaths) { _ = call.session.startSourceRefreshJob(change.sourceID) }
            } catch {
                Log.error("[AutomationSource] configuration of \(source.id) not applied: \(error)", category: .library)
                failures.append(AutomationSourceConfigurationFailure(sourceID: change.sourceID, message: "The Source update stopped after an App persistence error."))
            }
        }
        let final = try await sources(call).map(Self.configuration)
        return AutomationSourceConfigurationImportResult(
            libraryID: libraryID, applied: !updated.isEmpty, dryRun: false, revision: try Self.revision(libraryID, final), configurations: final,
            updatedSourceIDs: updated, unchangedSourceIDs: unchanged, failures: failures)
    }

    // MARK: One source

    private func rename(_ call: AutomationCall) async throws -> AutomationSourceRenameResult {
        let name = try call.parameters.string("displayName", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120 else { throw AutomationParameterError.invalidValue("displayName") }
        var source = try await source(call)
        let dryRun = try call.dryRun(), id = source.id
        if !dryRun { _ = try await call.session.write { try await $0.updateSource(id, displayName: name) } }
        source.displayName = name
        return AutomationSourceRenameResult(source: Self.summary(source), applied: !dryRun, dryRun: dryRun)
    }

    private func refresh(_ call: AutomationCall) async throws -> AutomationSourceRefreshResult {
        let source = try await source(call), id = AutomationLibraryQueries.uuid(source.id), dryRun = try call.dryRun()
        let count = try await call.session.read { try $0.libraryCounts().value.tracks }
        var job: LibraryOperationTaskDescriptor?
        if !dryRun {
            job = call.session.startSourceRefreshJob(id)
            guard job != nil else { throw AutomationFailure.jobNotAccepted }
        }
        return AutomationSourceRefreshResult(
            sourceID: id, applied: false, dryRun: dryRun, source: Self.summary(source), libraryTrackCount: count, completed: dryRun,
            job: job.map(AutomationJobProjection.makeJobSummary),
            message: dryRun ? "Preview only. Set dryRun=false to scan and import new files." : "Source refresh started as a Job; existing Tracks will be reused.")
    }

    private func create(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let parameters = call.parameters, session = call.session
        guard let mode = ReferencedSourceMode(rawValue: try parameters.string("mode") ?? ReferencedSourceMode.directory.rawValue) else {
            throw AutomationParameterError.invalidValue("mode")
        }
        let path = try parameters.string("path").map { AutomationInteraction.expandPath($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let playlistID = try parameters.uuid("playlistID")
        if let playlistID { _ = try await call.playlist(playlistID) }
        if try call.dryRun() {
            return AutomationSourceCreateResult(applied: false, selectedPath: path,
                                                message: "Preview only. The App will request a security-scoped folder/file selection when needed.")
        }
        if let path, let existing = try await sources(call).first(where: { $0.kind.rawValue == mode.rawValue && $0.lastKnownPath == path }) {
            if let playlistID { _ = try await session.write { try await $0.bindPlaylist(playlistID.uuidString, toSource: existing.id) } }
            let source = try await sources(call).first { $0.id == existing.id } ?? existing
            return AutomationSourceCreateResult(
                applied: false, playlistBindingApplied: playlistID != nil, source: Self.summary(source), selectedPath: source.lastKnownPath,
                message: "The requested Source already exists; no duplicate Source was created" + (playlistID == nil ? "." : " and the Playlist binding was applied."))
        }

        let selected = try await call.place(path, mode)
        let selection = LibraryInitialImportSelection(urls: [selected])
        defer { selection.release() }
        guard selection.hasUsableAccess else { throw AutomationFailure.sourceNotAuthorized(path: selected.path) }
        guard let job = session.startImportJob(selection, playlistID: playlistID, placement: .inPlace, policy: .standard) else { throw AutomationFailure.jobNotAccepted }
        return AutomationSourceCreateResult(
            applied: false, completed: false, selectedPath: selected.path, job: AutomationJobProjection.makeJobSummary(job),
            message: "Source authorization accepted; import started as a Job" + (playlistID == nil ? "." : ", and the Playlist will follow the Source."))
    }

    /// A moved folder keeps its songs, their information and its playlists.
    private func reconnect(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let source = try await source(call), session = call.session
        let path = AutomationInteraction.expandPath(try call.parameters.string("path", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines))
        guard source.kind == .directory else {
            throw AutomationFailure(.invalidRequest, "Only folder Sources can be reconnected; use files.relocate for a song's own file.", details: .object(["sourceID": .string(source.id)]))
        }
        guard !path.isEmpty, let sync = session.sync else { throw AutomationParameterError.invalidValue("path") }
        if try call.dryRun() {
            return AutomationSourceCreateResult(applied: false, source: Self.summary(source), selectedPath: path,
                                                message: "Preview only. The Source would read its files from this folder; the App asks for access when it has none.")
        }
        let url = try await call.place(path, .directory)
        do {
            if try await sync.lacksSongs(of: source.id, at: url) {
                try await call.confirmed(
                    details: .object(["sourceID": .string(source.id), "path": .string(url.path), "foundTrackCount": .number(0)]),
                    title: "这个文件夹里没有“\(source.displayName)”的歌曲", text: StoreSyncService.emptyFolderMessage)
            }
            try await sync.reconnect(source.id, to: url)
        } catch StoreSyncService.ReconnectError.overlaps(let name) {
            throw AutomationFailure(.invalidRequest, "This folder overlaps the Source \(name).", details: .object(["path": .string(url.path)]))
        }
        return try await changed(source, call, "Source reconnected and scanned.")
    }

    private func bind(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let playlistID = try call.parameters.uuid("playlistID", required: true)!
        let folder = try call.parameters.string("relativePath")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        _ = try await call.playlist(playlistID)
        let source = try await source(call)
        guard folder.isEmpty || TrackMediaLocator.isSafeRelativePath(folder) else { throw AutomationParameterError.invalidValue("relativePath") }
        let joining = try await call.session.read { try $0.tracksJoining(playlist: playlistID.uuidString, source: source.id, folder: folder) }
        if try call.dryRun() {
            return AutomationSourceCreateResult(applied: false, source: Self.summary(source), message: "Preview only. \(joining) Track(s) would join the Playlist now, and later ones as scans find them.")
        }
        _ = try await call.session.write { try await $0.bindPlaylist(playlistID.uuidString, toSource: source.id, folder: folder) }
        return try await changed(source, call, "Source-to-Playlist binding updated; \(joining) Track(s) joined the Playlist.")
    }

    private func unbind(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let parameters = call.parameters, keeps = try parameters.boolean("keepTracks", default: false), all = try await sources(call)
        let match: (SourceRow, SourceBinding)?
        if let id = try parameters.uuid("bindingID") {
            guard parameters.values.keys.allSatisfy({ !["sourceID", "playlistID", "relativePath"].contains($0) }) else { throw AutomationParameterError.invalidValue("bindingID") }
            match = all.lazy.compactMap { source in source.bindings.first { $0.id == id.uuidString }.map { (source, $0) } }.first
        } else {
            let source = try await source(call), playlistID = try parameters.uuid("playlistID", required: true)!
            let folder = try parameters.string("relativePath")?.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines)) ?? ""
            match = source.bindings.first { $0.playlistID == playlistID.uuidString && $0.relativePath == folder }.map { (source, $0) }
        }
        guard let (source, binding) = match else { throw AutomationParameterError.missingResource("bindingID, or sourceID with playlistID and relativePath") }
        if try call.dryRun() {
            let held = try await call.session.read { try $0.tracksOnlyHeld(byBinding: binding.id) }
            return AutomationSourceCreateResult(applied: false, source: Self.summary(source), message: keeps
                ? "Preview only. The Playlist would stop following the Source and keep its Tracks."
                : "Preview only. \(held) Track(s) only this binding holds would leave the Playlist; they stay in the Library.")
        }
        let left = try await call.session.write { try await $0.unbindPlaylist(binding.id, keepingTracks: keeps) }
        return try await changed(source, call, "The Playlist no longer follows the Source; \(left) Track(s) left the Playlist.")
    }

    private func exclude(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let folder = try call.parameters.string("relativePath", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
        let isExcluded = try call.parameters.boolean("excluded", default: true)
        guard !folder.isEmpty, TrackMediaLocator.isSafeRelativePath(folder) else { throw AutomationParameterError.invalidValue("relativePath") }
        let source = try await source(call)
        guard source.kind == .directory else { throw AutomationParameterError.invalidValue("sourceID") }
        if try call.dryRun() {
            return AutomationSourceCreateResult(applied: false, source: Self.summary(source), message: isExcluded
                ? "Preview only. The folder will be left out of scans; its Tracks stay in the Library as missing unless another Source holds them."
                : "Preview only. The relative path will be included in future scans.")
        }
        var paths = Set(source.excludedPaths)
        if isExcluded { paths.insert(folder) } else { paths.remove(folder) }
        _ = try await call.session.write { [paths] in try await $0.setExcludedPaths(source.id, paths) }
        if !isExcluded { _ = await call.session.sync?.scan(source.id, folder: folder) }
        return try await changed(source, call, isExcluded ? "Source path excluded." : "Source path included and its songs were looked up.")
    }

    private func monitor(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        guard let policy = ReferencedSourceMonitorPolicy(rawValue: try call.parameters.string("policy", required: true)!), policy != .inherit else {
            throw AutomationParameterError.invalidValue("policy")
        }
        let source = try await source(call)
        if try call.dryRun() {
            return AutomationSourceCreateResult(applied: false, source: Self.summary(source),
                                                message: "Preview only. Automatic monitoring will be \(policy == .on ? "enabled" : "disabled"); explicit source.refresh remains available.")
        }
        _ = try await call.session.write { try await $0.updateSource(source.id, monitorPolicy: policy.rawValue) }
        return try await changed(source, call, policy == .on ? "Automatic Source monitoring enabled." : "Automatic Source monitoring disabled; manual refresh remains available.")
    }

    private func remove(_ call: AutomationCall) async throws -> AutomationSourceCreateResult {
        let session = call.session, source = try await source(call, key: "id")
        let leaving = try await session.read { try $0.tracksOnlyInSource(source.id) }
        if try call.dryRun() {
            return AutomationSourceCreateResult(
                applied: false, source: Self.summary(source),
                message: "Preview only. Files stay on disk; \(leaving) Track(s) that no other Source holds leave the Library with their play history and Playlist membership.")
        }
        // Songs leave the library, so this asks even inside the trusted folder.
        try await call.confirmed(
            details: .object(["sourceID": .string(source.id), "trackCount": .number(Double(leaving))]), title: "移除来源？",
            text: "要从资料库移除“\(source.displayName)”和其中的 \(leaving) 首歌曲吗？磁盘上的文件会保留。")
        try await session.removeSource(source.id)
        return AutomationSourceCreateResult(applied: true, selectedPath: source.lastKnownPath, message: "Source removed; physical files were retained.")
    }
}

extension AutomationCall {
    /// The folder or file a client names. A place the library may read
    /// already needs no picker.
    func place(_ path: String?, _ mode: ReferencedSourceMode) async throws -> URL {
        if let path {
            let url = URL(fileURLWithPath: path, isDirectory: mode == .directory), roots = Array(AutomationFileAccess(session).sourceRoots.values)
            let trusted = await session.trustedAudioRoot()
            let isOpen = try await offMain {
                FileManager.default.fileExists(atPath: path) && AutomationFileAccess.isDirectory(url) == (mode == .directory)
                    && (roots.filter(AutomationFileAccess.isDirectory) + [trusted].compactMap { $0 }).contains { AutomationFileAccess.isAuthorized(url, inside: $0) }
            }
            if isOpen { return url }
        }
        guard let url = try await AutomationInteraction.requestSourceURL(mode: mode, requestedPath: path) else { throw AutomationFailure.interactionCancelled }
        return url
    }
}
