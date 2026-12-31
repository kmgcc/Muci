import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// What is in the open library: songs, counts, imports, exports and saved
/// selections.
@MainActor
struct AutomationLibraryHandler {
    private typealias Queries = AutomationLibraryQueries

    private weak var appSession: AppSessionHost?
    private let selectionStore: AutomationSelectionStore
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?, selectionStore: AutomationSelectionStore) {
        self.appSession = appSession
        self.selectionStore = selectionStore
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest, grantedScopes: @escaping @MainActor () -> Set<AutomationScope>) async -> AutomationResponse {
        if AutomationLibraryLifecycleHandler.methods.contains(request.method) {
            return await AutomationLibraryLifecycleHandler(appSession: appSession).handle(request)
        }
        return await sessionAccess.respond(request, grantedScopes: grantedScopes) { call in
            switch request.method {
            case AutomationMethod.libraryImport: try await importFiles(call)
            case AutomationMethod.libraryTracks: try await tracks(call)
            case AutomationMethod.libraryStats: try await stats(call)
            case AutomationMethod.libraryReport: try await report(call)
            case AutomationMethod.libraryBundleExport: try await exportBundle(call)
            case AutomationMethod.libraryOrderGet: try await AutomationOrderHandler().get(call)
            case AutomationMethod.libraryOrderSet: try await AutomationOrderHandler().set(call)
            case AutomationMethod.librarySelectionList: try await listSelections(call)
            case AutomationMethod.librarySelectionCreate: try await createSelection(call)
            case AutomationMethod.librarySelectionGet: try await selection(call)
            case AutomationMethod.librarySelectionDelete: try await deleteSelection(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    // MARK: Import

    private func importFiles(_ call: AutomationCall) async throws -> AutomationLibraryImportResult {
        let parameters = call.parameters, session = call.session
        let urls = try call.importFiles()
        let playlistID = try parameters.uuid("targetPlaylistID")
        if let playlistID { _ = try await call.playlist(playlistID) }
        let rawPolicy = try parameters.string("enrichmentPolicy") ?? LibraryImportEnrichmentPolicy.standard.rawValue
        guard let policy = LibraryImportEnrichmentPolicy(rawValue: rawPolicy) else { throw AutomationParameterError.invalidValue("enrichmentPolicy") }

        func result(_ urls: [URL], dryRun: Bool = false, job: LibraryOperationTaskDescriptor? = nil, _ message: String) -> AutomationLibraryImportResult {
            AutomationLibraryImportResult(
                libraryID: call.libraryID, mode: session.mode.rawValue, filePaths: urls.map(\.path), targetPlaylistID: playlistID, dryRun: dryRun,
                job: job.map(AutomationJobProjection.makeJobSummary), enrichmentPolicy: policy.rawValue, message: message)
        }
        if try call.dryRun() { return result(urls, dryRun: true, "Preview only; no scan, conversion, authorization, import or enrichment has started.") }

        let chosen = try await call.readable(urls), selection = LibraryInitialImportSelection(urls: chosen)
        defer { selection.release() }
        guard session.mode != .undecided else {
            throw AutomationFailure(.invalidRequest, "This library holds no local songs yet. Add the first ones in the App, which asks how to keep their files.")
        }
        let placement = await session.importPlacement()
        guard let job = session.startImportJob(selection, playlistID: playlistID, placement: placement, policy: policy) else { throw AutomationFailure.jobNotAccepted }
        return result(chosen, job: job, "Import started. Use jobs.wait or jobs.get for counts and enrichment status, and jobs.items for the Tracks of each file.")
    }

    // MARK: Songs

    private func tracks(_ call: AutomationCall) async throws -> AutomationLibraryTracksResult {
        let parameters = call.parameters
        var parts: [TrackPredicate] = []
        let ids = try parameters.uuidArray("ids")
        if !ids.isEmpty { parts.append(.ids(ids.map(\.uuidString))) }
        if let playlistID = try parameters.uuid("playlistID") {
            _ = try await call.playlist(playlistID)
            parts.append(.playlist(playlistID.uuidString))
        }
        if let sourceID = try parameters.uuid("sourceID") { parts.append(.source(sourceID.uuidString)) }
        if let folder = try parameters.string("relativePathPrefix")?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty { parts.append(.folder(folder)) }
        if let query = try parameters.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty { parts.append(.text(query)) }
        let filter = try parameters.object("filter").map { AutomationJSONValue.object($0) }
        if let filter { parts.append(try Queries.predicate(filter)) }
        let sort = try parameters.array("sort"), ordering = try Queries.ordering(sort)
        let includesStats = try parameters.boolean("includePreferenceStats", default: false)
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        guard (1...500).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        let readsListening = includesStats || filter.map(AutomationTrackPreferenceQuery.requiresHistoryRead(in:)) == true
            || AutomationTrackPreferenceQuery.requiresHistoryRead(sort: sort)
        let includesPath = call.grantedScopes().contains(.filesRead), root = call.session.context.rootURL
        let expected = try parameters.string("expectedRevision")
        let predicate = TrackPredicate.all(parts)
        return try await call.session.read { store in
            let revision = try Queries.libraryRevision(store, includesListening: readsListening)
            try Queries.expect(expected, is: revision)
            let ids = try store.trackIDs(matching: predicate, orderedBy: ordering).value
            let page = try store.trackRecords(Array(ids.dropFirst(offset).prefix(limit))).value
            let end = min(offset, ids.count) + page.count
            let weights = includesStats ? try AutomationTrackPreferenceQuery.shuffleWeights(page, in: store) : nil
            return AutomationLibraryTracksResult(
                tracks: page.map { Queries.summary($0, root: root, includesPath: includesPath, shuffleWeights: weights) },
                total: ids.count, offset: offset, limit: limit, nextOffset: end < ids.count ? end : nil, revision: revision)
        }
    }

    private nonisolated static func stats(_ store: LibraryStore, libraryID: UUID, mode: String, revision: String) throws -> AutomationLibraryStatsResult {
        let counts = try store.libraryCounts().value
        func count(_ states: Set<String>) -> Int { counts.states.filter { states.contains($0.key) }.values.reduce(0, +) }
        let recoverable = Set(TrackAvailability.allCases.filter(\.isRecoverable).map(\.rawValue))
        return AutomationLibraryStatsResult(
            libraryID: libraryID, mode: mode, trackCount: counts.tracks, availableTrackCount: count([TrackAvailability.available.rawValue]),
            missingTrackCount: count([TrackAvailability.missing.rawValue]), recoverableTrackCount: count(recoverable), playlistCount: counts.playlists,
            linkedSourceCount: counts.sources, artistCount: counts.artists, albumCount: counts.albums, lyricsTrackCount: counts.withLyrics,
            artworkTrackCount: counts.withArtwork, totalDurationSeconds: Double(counts.durationMs) / 1000, revision: revision)
    }

    private func stats(_ call: AutomationCall) async throws -> AutomationLibraryStatsResult {
        guard AutomationResponseSupport.isEmptyParameters(call.request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
        let id = call.libraryID, mode = call.session.mode.rawValue
        return try await call.session.read { try Self.stats($0, libraryID: id, mode: mode, revision: try Queries.libraryRevision($0)) }
    }

    private func report(_ call: AutomationCall) async throws -> AutomationLibraryReportResult {
        let parameters = call.parameters
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        let playlistLimit = try parameters.integer("playlistLimit", default: 100), playlistOffset = try parameters.integer("playlistOffset", default: 0)
        let expected = try parameters.string("expectedRevision")
        let includesPath = try parameters.boolean("includeFilePaths", default: false)
        let includesStats = try parameters.boolean("includePreferenceStats", default: false)
        guard (1...100).contains(limit), offset >= 0, (1...100).contains(playlistLimit), playlistOffset >= 0 else {
            throw AutomationParameterError.outOfRange("limit/offset")
        }
        guard !includesPath || call.grantedScopes().contains(.filesRead) else {
            throw AutomationFailure(.authorizationRequired, "Including local file paths requires the files.read scope.",
                                    details: .object(["requiredScope": .string(AutomationScope.filesRead.rawValue)]))
        }
        let id = call.libraryID, mode = call.session.mode.rawValue, root = call.session.context.rootURL
        return try await call.session.read { store in
            let revision = try Queries.libraryRevision(store, includesListening: includesStats)
            try Queries.expect(expected, is: revision)
            let ids = try store.trackIDs(matching: .all([])).value
            let tracks = try store.trackRecords(Array(ids.dropFirst(offset).prefix(limit))).value
            let playlists = try store.playlistRecords().value
            let page = playlists.dropFirst(playlistOffset).prefix(playlistLimit)
            let end = min(offset, ids.count) + tracks.count, playlistEnd = min(playlistOffset, playlists.count) + page.count
            let weights = includesStats ? try AutomationTrackPreferenceQuery.shuffleWeights(tracks, in: store) : nil
            return AutomationLibraryReportResult(
                stats: try Self.stats(store, libraryID: id, mode: mode, revision: revision),
                tracks: tracks.map { Queries.summary($0, root: root, includesPath: includesPath, shuffleWeights: weights) },
                playlists: page.map(Queries.summary), offset: offset, limit: limit, nextOffset: end < ids.count ? end : nil,
                playlistOffset: playlistOffset, playlistLimit: playlistLimit, nextPlaylistOffset: playlistEnd < playlists.count ? playlistEnd : nil, revision: revision)
        }
    }

    // MARK: Export

    private func exportBundle(_ call: AutomationCall) async throws -> AutomationLibraryBundleExportResult {
        let session = call.session
        let includesAudio = try call.parameters.boolean("includeAudio", default: true)
        let (count, bytes) = try await session.read { (try $0.libraryCounts().value.tracks, try $0.openFormatSize(includesAudio: includesAudio)) }
        if try call.dryRun() {
            return AutomationLibraryBundleExportResult(
                libraryID: call.libraryID, dryRun: true, trackCount: count, estimatedBytes: bytes,
                message: "Preview only. The folder will hold library.json, tracks, albums, artists, playlists and listening history as JSON, with covers, lyrics and motion artwork\(includesAudio ? ", and the audio files" : "").")
        }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        try await call.confirmed(
            details: .object(["trackCount": .number(Double(count)), "estimatedBytes": .number(Double(bytes)), "requiresForegroundConfirmation": .boolean(true)]),
            title: "导出完整资料库？",
            text: includesAudio ? "将把 \(count) 首歌曲及封面、歌词和播放记录复制到新文件夹，约 \(size)。" : "将把 \(count) 首歌曲的信息及封面、歌词和播放记录写入新文件夹，约 \(size)。")
        guard let destination = await AutomationInteraction.requestExportDirectory() else { throw AutomationFailure.interactionCancelled }
        let path = destination.standardizedFileURL.path, root = session.context.rootURL.standardizedFileURL.path
        guard path != root, !path.hasPrefix(root + "/") else { throw AutomationParameterError.invalidValue("destination folder inside active Library") }
        guard let job = session.startBundleExportJob(into: destination, includesAudio: includesAudio) else { throw AutomationFailure.jobNotAccepted }
        return AutomationLibraryBundleExportResult(
            libraryID: call.libraryID, dryRun: false, applied: true, confirmed: true, trackCount: count, estimatedBytes: bytes, outputDirectory: path,
            job: AutomationJobProjection.makeJobSummary(job),
            message: "Library export started. Poll the returned Job for progress and the completed folder.")
    }

    // MARK: Selections

    private func snapshots(_ call: AutomationCall) throws -> [AutomationSelectionSnapshot] { try call.selections(selectionStore) }

    private func save(_ snapshots: [AutomationSelectionSnapshot], _ call: AutomationCall) throws {
        do {
            try selectionStore.save(snapshots, libraryID: call.libraryID)
        } catch {
            throw AutomationFailure.selectionsUnavailable(error)
        }
    }

    private func snapshot(_ call: AutomationCall) throws -> (all: [AutomationSelectionSnapshot], one: AutomationSelectionSnapshot) {
        let all = try snapshots(call)
        return (all, try call.selection(in: all))
    }

    private func listSelections(_ call: AutomationCall) async throws -> AutomationSelectionListResult {
        guard AutomationResponseSupport.isEmptyParameters(call.request.params) else { throw AutomationParameterError.unknown(Array(call.parameters.values.keys)) }
        let snapshots = try snapshots(call), id = call.libraryID
        let readsListening = snapshots.contains { $0.filter.map(AutomationTrackPreferenceQuery.requiresHistoryRead(in:)) == true }
        return try await call.session.read { store in
            AutomationSelectionListResult(libraryID: id, currentRevision: try Queries.libraryRevision(store, includesListening: readsListening),
                                          selections: try snapshots.map { try Queries.resolve($0, in: store).summary })
        }
    }

    private func createSelection(_ call: AutomationCall) async throws -> AutomationSelectionCreateResult {
        let parameters = call.parameters, libraryID = call.libraryID
        let filter = parameters.values["filter"]
        guard (parameters.values["trackIDs"] != nil) != (filter != nil) else { throw AutomationParameterError.invalidValue("trackIDs/filter") }
        let requested = try parameters.uuidArray("trackIDs", allowEmpty: true, maximumCount: Queries.maximumSelectionCount)
        guard Set(requested).count == requested.count else { throw AutomationParameterError.invalidValue("trackIDs") }
        let name = try parameters.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, name.isEmpty || name.count > 120 { throw AutomationParameterError.invalidValue("name") }
        let expected = try parameters.string("expectedRevision"), dryRun = try call.dryRun()
        let predicate = try filter.map(Queries.predicate)
        let readsListening = filter.map(AutomationTrackPreferenceQuery.requiresHistoryRead(in:)) == true
        let ids: [UUID] = try await call.session.read { store in
            try Queries.expect(expected, is: try Queries.libraryRevision(store, includesListening: readsListening))
            if let predicate {
                let ids = try store.trackIDs(matching: predicate).value
                guard ids.count <= Queries.maximumSelectionCount else { throw AutomationParameterError.outOfRange("filter.resultCount") }
                return ids.map(Queries.uuid)
            }
            let known = try store.existingTrackIDs(requested.map(\.uuidString))
            let missing = requested.filter { !known.contains($0.uuidString) }
            guard missing.isEmpty else {
                throw AutomationFailure(.invalidRequest, "A selection snapshot can contain only Tracks in the active Library.",
                                        details: .object(["missingTrackIDs": .array(missing.map { .string($0.uuidString) })]))
            }
            return requested
        }
        let now = Date()
        let summary = AutomationSelectionSummary(
            id: UUID(), name: name, trackCount: ids.count, revision: Queries.selectionRevision(libraryID: libraryID, trackIDs: ids),
            createdAt: now, expiresAt: now.addingTimeInterval(30 * 24 * 60 * 60), isDynamic: filter != nil)
        if !dryRun {
            try save(try snapshots(call) + [AutomationSelectionSnapshot(libraryID: libraryID, summary: summary, trackIDs: filter == nil ? ids : [], filter: filter)], call)
        }
        return AutomationSelectionCreateResult(libraryID: libraryID, selection: summary, trackIDs: ids, applied: !dryRun, dryRun: dryRun)
    }

    private func selection(_ call: AutomationCall) async throws -> AutomationSelectionDetailResult {
        let snapshot = try snapshot(call).one
        let resolved = try await call.session.read { try Queries.resolve(snapshot, in: $0) }
        return AutomationSelectionDetailResult(libraryID: call.libraryID, selection: resolved.summary, trackIDs: resolved.trackIDs, filter: snapshot.filter)
    }

    private func deleteSelection(_ call: AutomationCall) async throws -> AutomationSelectionDeleteResult {
        let (all, one) = try snapshot(call), dryRun = try call.dryRun()
        if !dryRun { try save(all.filter { $0.summary.id != one.summary.id }, call) }
        return AutomationSelectionDeleteResult(libraryID: call.libraryID, selectionID: one.summary.id, deleted: !dryRun, dryRun: dryRun)
    }
}
