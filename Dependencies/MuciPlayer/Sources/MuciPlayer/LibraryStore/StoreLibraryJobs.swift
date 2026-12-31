//
//  StoreLibraryJobs.swift
//  kmgccc_player
//
//  Work a client asked for that outlives its request: the library owns it,
//  shows it with its other tasks, and ends it with the session.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciLyrics
import MuciMetadata
import MuciModels
import PlayerAutomationProtocol

/// How a job tells its library about itself.
@MainActor
public struct LibraryAutomationJobReporter {
    private let operationCoordinator: LibraryOperationCoordinator

    init(operationCoordinator: LibraryOperationCoordinator) {
        self.operationCoordinator = operationCoordinator
    }

    public func recordProgress(completedCount: Int, totalCount: Int, phase: String) {
        operationCoordinator.recordProgress(completedCount: completedCount, totalCount: totalCount, phase: phase)
    }

    func recordCheckpoint(_ label: String) { operationCoordinator.recordCheckpoint(label) }
    public func recordFailure(_ summary: String, itemID: UUID? = nil) { operationCoordinator.recordPartialFailure(summary, itemID: itemID) }
    public func recordResult(_ result: AutomationJSONValue) { operationCoordinator.recordResult(result) }
}

public struct LibraryAutomationLyricsApplyOutcome: Sendable {
    public let applied: Bool
    public let conflicted: Bool
    public let currentQuality: Int
    public let candidateQuality: Int
    public let message: String

    public nonisolated init(applied: Bool, conflicted: Bool, currentQuality: Int, candidateQuality: Int, message: String) {
        self.applied = applied
        self.conflicted = conflicted
        self.currentQuality = currentQuality
        self.candidateQuality = candidateQuality
        self.message = message
    }
}

extension StoreLibrarySession {
    public typealias JobWork = @MainActor (LibraryAutomationJobReporter) async -> Void

    /// Takes its turn among the library's operations; `isConcurrent`: runs
    /// beside them, for work that only reads. nil: the library is closing.
    public func startJob(_ kind: LibraryTaskKind = .automation, totalCount: Int? = nil, retrySpec: LibraryOperationRetrySpec? = nil, isConcurrent: Bool = false,
                  _ work: @escaping JobWork) -> LibraryOperationTaskDescriptor? {
        guard isOpen, totalCount != 0 else { return nil }
        let operations = operations
        let body: @MainActor () async -> Void = {
            let reporter = LibraryAutomationJobReporter(operationCoordinator: operations)
            if let totalCount { reporter.recordProgress(completedCount: 0, totalCount: totalCount, phase: "Starting") }
            await work(reporter)
        }
        let started = isConcurrent ? operations.startConcurrent(body, kind: kind, retrySpec: retrySpec) : operations.start(body, kind: kind, retrySpec: retrySpec)
        return started ? operations.taskDescriptors.last : nil
    }

    /// Runs a stopped or failed job again, when what it did is known well
    /// enough. `selection`: the files of an import, which are not kept.
    public func retryJob(_ id: UUID, selection: LibraryInitialImportSelection? = nil) async -> LibraryOperationTaskDescriptor? {
        guard let job = operations.taskDescriptor(operationID: id), [.failed, .partialFailure, .cancelled].contains(job.state), let spec = job.retrySpec else { return nil }
        let ids = job.failedItemIDs.isEmpty ? spec.trackIDs : job.failedItemIDs
        switch spec.kind {
        case .lyricsRefresh: return startLyricsRefreshJob(ids, force: spec.force)
        case .sourceRefresh: return spec.sourceID.flatMap(startSourceRefreshJob)
        case .loudnessAnalyze: return work?.loudness.startMeasuring(ids)
        case .libraryImport:
            guard let selection, let policy = LibraryImportEnrichmentPolicy(rawValue: spec.enrichmentPolicy) else { return nil }
            if let playlist = spec.targetPlaylistID?.uuidString {
                guard let found = try? await read({ try $0.playlistRecords([playlist]).value }), !found.isEmpty else { return nil }
            }
            let placement = spec.filePlacement.flatMap(ImportFilePlacement.init) ?? .inPlace
            return startImportJob(selection, playlistID: spec.targetPlaylistID, placement: placement, policy: policy, looksUpKnownSongs: policy == .standard)
        // App-owned scripts are tested again by their own handler.
        case .dspScriptTest: return nil
        }
    }

    // MARK: Import

    /// The same import a window makes; its result counts, and `jobs.items`
    /// names the songs of each file. `looksUpKnownSongs`: a retry also
    /// completes the songs that were there already.
    public func startImportJob(_ selection: LibraryInitialImportSelection, playlistID: UUID?, placement: ImportFilePlacement,
                        policy: LibraryImportEnrichmentPolicy, looksUpKnownSongs: Bool = false) -> LibraryOperationTaskDescriptor? {
        let selection = selection.retainedCopy()
        let retrySpec = LibraryOperationRetrySpec.libraryImport(targetPlaylistID: playlistID, enrichmentPolicy: policy.rawValue, filePlacement: placement.rawValue)
        let job = startJob(.importFiles, retrySpec: retrySpec) { [weak self] reporter in
            defer { selection.release() }
            await self?.runImport(selection.urls, playlistID: playlistID, placement: placement, policy: policy, looksUpKnownSongs: looksUpKnownSongs, reporter)
        }
        if job == nil { selection.release() }
        return job
    }

    private func runImport(_ urls: [URL], playlistID: UUID?, placement: ImportFilePlacement, policy: LibraryImportEnrichmentPolicy,
                           looksUpKnownSongs: Bool, _ reporter: LibraryAutomationJobReporter) async {
        guard let importer else { return reporter.recordFailure("Import rejected: library session changed") }
        let outcome: StoreImportService.UnattendedResult
        do {
            outcome = try await importer.importUnattended(urls, playlistID: playlistID?.uuidString, placement: placement, looksUp: policy == .standard)
        } catch is CancellationError {
            return
        } catch {
            return reporter.recordFailure("Import failed: \((error as? StoreFilingError)?.localizedDescription ?? "\(error)")")
        }
        let summary = outcome.summary
        var values: [String: AutomationJSONValue] = [
            "libraryID": .string(context.id.uuidString),
            "mode": .string(mode.rawValue),
            "importID": .string(summary.jobID),
            "fileCount": .number(Double(summary.scanned)),
            "importedTrackCount": .number(Double(summary.newTracks)),
            "reusedTrackCount": .number(Double(summary.reusedTracks)),
            "playlistMembershipAdditions": .number(Double(summary.playlistAdditions)),
            "alreadyInPlaylistCount": .number(Double(playlistID == nil ? 0 : max(0, summary.playlistMembers - summary.playlistAdditions))),
            "skippedFileCount": .number(Double(summary.skipped)),
            "failedFileCount": .number(Double(summary.failed + outcome.failures.count - summary.failures.count)),
            "failures": .array(outcome.failures.prefix(50).map { .object(["path": .string($0.url.path), "message": .string($0.message)]) }),
            "enrichmentPolicy": .string(policy.rawValue),
            "enrichmentCompleted": .boolean(policy == .migration),
            "enrichmentWarnings": .array([]),
        ]
        if let playlistID { values["targetPlaylistID"] = .string(playlistID.uuidString) }
        reporter.recordResult(.object(values))
        reporter.recordProgress(completedCount: summary.imported + summary.duplicates, totalCount: max(summary.scanned, summary.imported + summary.duplicates),
                                phase: policy == .migration ? "import complete" : "import enrichment")
        StoreImportService.recordFailures(outcome.failures, of: summary, in: operations)
        guard !Task.isCancelled, summary.isComplete else { return }
        guard policy == .standard, let enrichment = work?.enrichment else { return reporter.recordCheckpoint("Import complete without online enrichment") }

        var ids = outcome.newTrackIDs
        if looksUpKnownSongs, summary.reusedTracks > 0, let known = try? await importedTracks(of: summary.jobID) {
            let new = Set(ids), reused = known.filter { !new.contains($0) }
            try? await enrichment.request(reused)
            ids += reused
        }
        let warnings = await enrichment.wait(for: ids)
        guard !Task.isCancelled else { return }
        // Removing a source ends the wait while other songs are looked up.
        let isDone = !ids.contains { id in UUID(uuidString: id).map { enrichment.isWorking(on: $0) } ?? false }
        values["enrichmentCompleted"] = .boolean(isDone)
        values["enrichmentWarnings"] = .array(warnings.prefix(50).map(AutomationJSONValue.string))
        reporter.recordResult(.object(values))
        for warning in warnings.prefix(50) { reporter.recordFailure(warning) }
        reporter.recordCheckpoint(isDone && warnings.isEmpty ? "Import and enrichment complete" : "Import complete with enrichment items pending")
    }

    private func importedTracks(of job: String) async throws -> [String] {
        try await read { store in
            var ids: [String] = [], offset = 0
            while let page = try store.jobItems(job, offset: offset, limit: 1000), !page.items.isEmpty {
                ids += page.items.flatMap(\.trackIDs)
                offset += page.items.count
            }
            return ids
        }
    }

    // MARK: Sources

    /// Looks through a whole source. Songs it finds come in as their own
    /// import, so this does not hold the library's operations meanwhile.
    public func startSourceRefreshJob(_ sourceID: UUID) -> LibraryOperationTaskDescriptor? {
        guard !isManaged, sync != nil else { return nil }
        return startJob(.sourceScan, totalCount: 1, retrySpec: .sourceRefresh(sourceID: sourceID), isConcurrent: true) { [weak self] reporter in
            guard let outcome = await self?.sync?.scan(sourceID.uuidString) else { return }
            guard !Task.isCancelled else { return }
            reporter.recordProgress(completedCount: 1, totalCount: 1, phase: "source scan")
            reporter.recordResult(.object([
                "sourceID": .string(sourceID.uuidString), "newTrackCount": .number(Double(outcome.newTracks)), "missingTrackCount": .number(Double(outcome.missing)),
            ]))
            if outcome.failed { reporter.recordFailure("\(sourceID.uuidString): the Source could not be read") } else { reporter.recordCheckpoint("Source scan complete") }
        }
    }

    // MARK: Export

    /// The library as plain files in a new folder inside `destination`.
    public func startBundleExportJob(into destination: URL, includesAudio: Bool) -> LibraryOperationTaskDescriptor? {
        guard let store else { return nil }
        let isScoped = destination.startAccessingSecurityScopedResource()
        let stamp = Date().formatted(.iso8601.timeSeparator(.omitted).dateSeparator(.dash))
        let name = "PlayerLibrary-\(context.id.uuidString)-\(stamp)"
        let roots = (playback?.sourceRoots.snapshot() ?? [:]).reduce(into: [String: URL]()) { $0[$1.key.uuidString] = $1.value.url }
        let id = context.id.uuidString
        let job = startJob(.libraryBundleExport) { reporter in
            defer { if isScoped { destination.stopAccessingSecurityScopedResource() } }
            do {
                let folder = try await offMain { Self.unusedName(name, in: destination) }
                let result = try await store.exportOpenFormat(to: folder, includesAudio: includesAudio, sources: roots) { done, total, phase in
                    await MainActor.run { reporter.recordProgress(completedCount: done, totalCount: total, phase: phase) }
                }
                reporter.recordResult(.object([
                    "libraryID": .string(id), "outputDirectory": .string(folder.path), "trackCount": .number(Double(result.tracks)),
                    "playlistCount": .number(Double(result.playlists)), "copiedFileCount": .number(Double(result.files)),
                    "copiedBytes": .number(Double(result.bytes)), "failureCount": .number(Double(result.failures.count)),
                    "failures": .array(result.failures.prefix(50).map(AutomationJSONValue.string)),
                ]))
                for failure in result.failures.prefix(50) { reporter.recordFailure("\(failure) could not be copied") }
                reporter.recordCheckpoint("Library export complete")
            } catch is CancellationError {
                reporter.recordCheckpoint("Library export cancelled")
            } catch {
                Log.error("[StoreJobs] library not exported: \(error)", category: .library)
                reporter.recordFailure("Library export failed: \(error.localizedDescription)")
            }
        }
        if job == nil, isScoped { destination.stopAccessingSecurityScopedResource() }
        return job
    }

    nonisolated static func unusedName(_ name: String, in parent: URL) -> URL {
        let file = URL(fileURLWithPath: name), ext = file.pathExtension, base = file.deletingPathExtension().lastPathComponent
        var candidate = parent.appendingPathComponent(name), suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent(ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)")
            suffix += 1
        }
        return candidate
    }

    // MARK: Embedded tags

    /// Writes ID3 tags on checked copies that then replace the files; a song
    /// changed since the request is left alone.
    public func startEmbeddedTagJob(_ requests: [MP3EmbeddedTagService.WriteRequest]) -> LibraryOperationTaskDescriptor? {
        startJob(.embeddedTagWrite, totalCount: requests.count) { [weak self] reporter in
            var updated: [UUID] = [], conflicted: [UUID] = [], failed: [UUID] = []
            for (index, request) in requests.enumerated() {
                guard let self, !Task.isCancelled else { break }
                let id = request.trackID
                let revision = try? await self.read { try $0.trackRecords([id.uuidString]).value.first?.revision }
                if revision.map(AutomationRevision.token) == request.expectedTrackRevision {
                    do {
                        try await self.writeTags(request)
                        updated.append(id)
                        reporter.recordCheckpoint("wrote embedded tags \(id.uuidString)")
                    } catch {
                        failed.append(id)
                        reporter.recordFailure("\(id.uuidString): \(MP3EmbeddedTagService.publicMessage(for: error))", itemID: id)
                    }
                } else {
                    conflicted.append(id)
                    reporter.recordFailure("\(id.uuidString): metadata changed before embedded-tag write", itemID: id)
                }
                reporter.recordProgress(completedCount: index + 1, totalCount: requests.count, phase: "writing embedded tags")
            }
            func list(_ ids: [UUID]) -> AutomationJSONValue { .array(ids.map { .string($0.uuidString) }) }
            reporter.recordResult(.object([
                "updatedTrackIDs": list(updated), "conflictedTrackIDs": list(conflicted), "failedTrackIDs": list(failed), "cancelled": .boolean(Task.isCancelled),
                "completedCount": .number(Double(updated.count + conflicted.count + failed.count)), "totalCount": .number(Double(requests.count)),
            ]))
            reporter.recordCheckpoint(Task.isCancelled ? "embedded-tag write cancelled" : "embedded-tag write complete")
        }
    }

    /// Holds a disk slot, so idle disk work steps aside while a file changes.
    private func writeTags(_ request: MP3EmbeddedTagService.WriteRequest) async throws {
        guard let lender else { throw StoreLibrarySessionError.closed }
        try await lender.withLease(domain: .fileWork, priority: .userRequested, resources: [.disk]) {
            let writing = Task.detached(priority: .utility) { _ = try MP3EmbeddedTagService.patch(at: request.fileURL, fields: request.fields) }
            try await withTaskCancellationHandler { try await writing.value } onCancel: { writing.cancel() }
        }
    }

    // MARK: Lyrics

    /// Looks every song's lyrics up again and takes those that are better
    /// than what it has; `force` takes whatever is found.
    public func startLyricsRefreshJob(_ ids: [UUID], force: Bool) -> LibraryOperationTaskDescriptor? {
        let ids = Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
        return startJob(.enrichment, totalCount: ids.count, retrySpec: .lyricsRefresh(trackIDs: ids, force: force)) { [weak self] reporter in
            for (index, id) in ids.enumerated() {
                guard let self, !Task.isCancelled else { return }
                await self.refreshLyrics(id, force: force, reporter)
                reporter.recordProgress(completedCount: index + 1, totalCount: ids.count, phase: "lyrics")
            }
        }
    }

    private func refreshLyrics(_ id: UUID, force: Bool, _ reporter: LibraryAutomationJobReporter) async {
        guard let track = try? await read({ try $0.trackRecords([id.uuidString]).value.first }) else {
            return reporter.recordFailure("\(id.uuidString): Track not found", itemID: id)
        }
        guard !track.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reporter.recordFailure("\(id.uuidString): missing title", itemID: id)
        }
        let word = await searchLyrics(for: track, mode: .verbatim)
        guard !Task.isCancelled else { return }
        let found = if let word, Self.lyricsQuality(word) >= 2 { word } else { await searchLyrics(for: track, mode: .line) ?? word }
        guard let found, !found.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reporter.recordFailure("\(id.uuidString): no usable lyrics candidate", itemID: id)
        }
        let outcome = await applyLyrics(found, to: id, force: force, expectedRevision: AutomationRevision.token(track.revision))
        if outcome.conflicted {
            reporter.recordFailure("\(id.uuidString): lyrics changed while the candidate was fetched", itemID: id)
        } else if outcome.applied {
            reporter.recordCheckpoint("applied lyrics \(id.uuidString)")
        } else if outcome.candidateQuality <= outcome.currentQuality {
            reporter.recordCheckpoint("kept current lyrics \(id.uuidString)")
        } else {
            reporter.recordFailure("\(id.uuidString): \(outcome.message)", itemID: id)
        }
    }

    private func searchLyrics(for track: TrackRecord, mode: LDDCMode) async -> String? {
        guard let services = playback?.cacheServices else { return nil }
        return await LyricsSearchHelper.searchAndFetchBestLyrics(
            title: track.title, artist: track.artist.isEmpty ? nil : track.artist, album: track.album.isEmpty ? nil : track.album,
            duration: track.durationMs > 0 ? Double(track.durationMs) / 1000 : nil, mode: mode,
            searchCoordinator: services.lyricsSearchCoordinator, amllDBService: services.amllDBService)
    }

    public nonisolated static func lyricsQuality(_ ttml: String) -> Int { LyricsFormatSupport.isWordSyncedTTML(ttml) ? 2 : 1 }

    /// Makes `ttml` the song's lyrics, as the listener's own choice. Without
    /// `force` they must be better than the present ones.
    public func applyLyrics(_ ttml: String, to id: UUID, force: Bool, expectedRevision: String?) async -> LibraryAutomationLyricsApplyOutcome {
        let quality = Self.lyricsQuality(ttml)
        func outcome(_ message: String, applied: Bool = false, conflicted: Bool = false, current: Int = 0) -> LibraryAutomationLyricsApplyOutcome {
            LibraryAutomationLyricsApplyOutcome(applied: applied, conflicted: conflicted, currentQuality: current, candidateQuality: quality, message: message)
        }
        let key = id.uuidString
        guard let found = try? await read({ store in try store.trackRecords([key]).value.first.map { ($0, try store.lyrics(key).map(\.format)) } }) else {
            return outcome("Track not found")
        }
        let (track, formats) = found
        let current = LyricsKindOrder.quality(track.lyrics)
        guard force || quality > current else {
            return outcome("Kept the current lyrics: candidate quality \(quality) does not beat the current \(current). Pass force=true to replace them anyway.", current: current)
        }
        do {
            let revision = try AutomationRevision.expectation(.track, key, expectedRevision, read: track.revision)
            var edit = TrackEdit(lyrics: [.ttml: ttml])
            for format in formats where format != .ttml { edit.lyrics[format] = .some(nil) }
            _ = try await write { [edit] store in try await store.expecting([revision]) { try await store.applyTrackEdit([key], edit) } }
            return outcome(force ? "lyrics applied with force" : "lyrics applied", applied: true, current: current)
        } catch is AutomationFailure {
            return outcome("Track metadata changed after the lyrics query", conflicted: true, current: current)
        } catch CommandError.changed {
            return outcome("Track metadata changed after the lyrics query", conflicted: true, current: current)
        } catch {
            return outcome("persistence failed", current: current)
        }
    }

    // MARK: Covers

    /// The covers every provider has for a song, an album or an artist.
    public func searchCovers(artist: String, album: String, title: String? = nil, duration: Double? = nil, limit: Int) async -> [CoverCandidate] {
        guard let services = playback?.cacheServices else { return [] }
        let search = CoverSearchCoordinator(coverDownloadService: services.coverDownloadService, netEaseCoverService: services.netEaseCoverService,
                                            qqMusicCoverService: services.qqMusicCoverService)
        await search.search(artist: artist, album: album, title: title, duration: duration)
        return Array(search.candidates.prefix(max(1, min(limit, 5))))
    }

    public func searchArtistCovers(_ artist: String, limit: Int) async -> [CoverCandidate] {
        let limit = max(1, min(limit, 5))
        guard let services = playback?.cacheServices else { return [] }
        return Array((try? await services.artistArtworkProviderCoordinator.searchCandidates(artist: artist, limit: limit))?.prefix(limit) ?? [])
    }
}
