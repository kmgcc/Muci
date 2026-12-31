//
//  StoreCatalogCompletion.swift
//  kmgccc_player
//
//  Looks every song up in the music catalogs while the app is idle: one
//  album at a time, its motion artwork once, then each song's details. A
//  finished song is marked in the database with the name it was looked up
//  under, so a renamed one is looked up again.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import MuciModels
import Observation

@MainActor
@Observable
public final class StoreCatalogCompletion {
    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let service: MusicEnrichmentService
    public private(set) var source: StoreWorkSource!
    private(set) var currentTrack: (id: UUID, title: String)?
    private(set) var lastError: String?
    /// Songs whose stored answers are asked for again.
    @ObservationIgnored private var forced: Set<String> = []

    /// Bounds a unit so pausing stays quick on huge albums.
    private nonisolated static let albumLimit = 40
    private nonisolated static let pausedKey = "completion.isPaused"

    init(session: StoreLibrarySession, service: MusicEnrichmentService, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        self.service = service
        source = StoreWorkSource(.init(
            name: "music-completion", domain: .metadataCompletion, resources: [.network, .disk],
            load: { try await session.read { try $0.enrichmentBacklog(limit: 50) } },
            nextRetry: { time in try await session.read { try $0.nextJobRetry([.scanCatalog], after: time) } },
            follows: { !$0.tracksInserted.isEmpty || !$0.tracksUpdated.isEmpty || !$0.tracksDeleted.isEmpty },
            work: { [weak self] ids, _, context in await self?.complete(ids[0], context) ?? .cancelled }
        ), libraryID: libraryID, owner: owner, scheduler: scheduler)
    }

    func start() async {
        if case .integer(1)? = try? await session.read({ try $0.setting(Self.pausedKey) }) { source.setPaused(true) }
        source.start()
    }

    func close() { source.close() }

    public var status: MusicCompletionStatus {
        let progress = source.progress
        return MusicCompletionStatus(
            isLoading: !source.isLoaded, completed: progress.completed, failed: progress.failed, remaining: progress.remaining,
            isPaused: source.isPaused, currentTrackID: currentTrack?.id, currentTrackTitle: currentTrack?.title, lastError: lastError)
    }

    // MARK: Control

    public func setPaused(_ isPaused: Bool) {
        source.setPaused(isPaused)
        Task { [session] in
            do { _ = try await session.write { try await $0.setSetting(Self.pausedKey, .integer(isPaused ? 1 : 0)) } } catch {
                Log.error("[Catalog] pause not saved: \(error)", category: .library)
            }
        }
    }

    /// Puts songs (nil: all) at the front. `force`: asks the catalogs again
    /// for songs that were looked up before.
    public func enqueue(_ ids: [String]? = nil, force: Bool = false) async throws {
        if force {
            forced.formUnion(try await session.read { store -> [String] in
                try store.clearEnrichmentScans(ids)
                return try ids ?? store.trackIDs(scope: .all, sort: .title).value
            })
        }
        if let ids {
            try await session.read { store in
                let open = try store.enrichmentTracks(ids).filter { !$0.isScanned }
                try store.enqueueJobs(open.map { JobRequest(kind: .scanCatalog, target: .track($0.id), priority: JobRequest.userPriority) })
            }
        }
        source.reload()
    }

    public func retryFailures() async throws {
        _ = try await session.read { try $0.retryFailedJobs([.scanCatalog]) }
        lastError = nil
        source.reload()
    }

    // MARK: One album

    private enum TrackOutcome {
        case completed
        case failed(String)
        case skipped
    }

    private func complete(_ id: String, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        defer { currentTrack = nil }
        do {
            let tracks = try await session.read { store in
                try store.enrichmentTracks([id] + store.enrichmentSiblings(of: id, limit: Self.albumLimit - 1))
            }
            guard let target = tracks.first(where: { $0.id == id }), !target.isScanned else { return .completed }
            var motionError: Error?
            if AppSettings.isMotionArtworkFetchEnabled {
                do { try await service.completeAlbumMotion(queries: tracks.map(LibraryMusicEnrichmentStore.query), context: context) } catch {
                    if error is CancellationError || Task.isCancelled { return .cancelled }
                    motionError = error
                }
            }
            var failure: String?
            var succeeded = 0
            var failed = 0
            for (index, track) in tracks.enumerated() {
                try await context.checkpoint()
                // A failed album lookup is tried again with the album's first song.
                switch try await complete(track, motionError: index == 0 ? motionError : nil, context) {
                case .completed: succeeded += 1
                case .failed(let message): failed += 1; failure = message
                case .skipped: break
                }
            }
            guard let failure else { return .completed }
            lastError = failure
            return succeeded == 0 && failed > 0 ? .failed(failure) : .completed
        } catch is CancellationError {
            return .cancelled
        } catch StoreLibrarySessionError.closed {
            return .cancelled
        } catch {
            Log.error("[Catalog] lookup not finished: \(error)", category: .library)
            return .failed(error.localizedDescription)
        }
    }

    private func complete(_ track: EnrichmentTrack, motionError: Error?, _ context: BackgroundWorkContext) async throws -> TrackOutcome {
        let generation = session.jobGeneration
        guard let job = try await session.read({
            try $0.claimJob(.scanCatalog, for: .track(track.id), generation: generation, payload: track.scanKey)
        }) else { return .skipped }
        currentTrack = UUID(uuidString: track.id).map { ($0, track.title) }
        var failure = motionError
        do {
            _ = try await service.completeIndependently(query: LibraryMusicEnrichmentStore.query(track), force: forced.contains(track.id),
                                                        includeMotion: false, context: context)
            try await context.checkpoint()
        } catch {
            if error is CancellationError || Task.isCancelled {
                let session = self.session
                try? await Task { try await session.read { try $0.releaseJob(job.id, generation: generation) } }.value
                throw CancellationError()
            }
            failure = error
        }
        forced.remove(track.id)
        // Only trouble with the connection is worth another try; a catalog
        // that knows nothing of the song has answered.
        if let failure, MusicEnrichmentHelperError.isRetryable(failure) {
            let message = failure.localizedDescription
            _ = try await session.read { try $0.failJob(job.id, generation: generation, error: message) }
            return .failed(message)
        }
        try await session.read { store in
            try store.markEnrichmentScanned(track.id, scanKey: track.scanKey)
            try store.completeJob(job.id, generation: generation)
        }
        return .completed
    }
}

public nonisolated struct MusicCompletionStatus: Codable, Sendable {
    var isLoading: Bool
    var completed: Int
    var failed: Int
    var remaining: Int
    public var isPaused: Bool
    var currentTrackID: UUID?
    var currentTrackTitle: String?
    var lastError: String?
}
