//
//  StoreArtworkRenovation.swift
//  kmgccc_player
//
//  v1 could lower the quality of automatic covers. Migration queues the
//  songs its repair had not reached yet; they are looked up again while the
//  app is idle. A new library has none.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciInterface
import MuciLibraryStore
import MuciMetadata
import Observation

@MainActor
@Observable
public final class StoreArtworkRenovation {
    private(set) var source: StoreWorkSource!
    public private(set) var updated = 0
    public private(set) var currentTitle: String?
    public private(set) var isDeclined = false
    public private(set) var isClosed = false
    /// Paused until the next launch, per library.
    private static var pausedLibraries: Set<UUID> = []

    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let services: LibraryCacheServices
    @ObservationIgnored private let libraryID: UUID

    private nonisolated static let kinds: [JobKind] = [.renovateArtwork]

    init(session: StoreLibrarySession, services: LibraryCacheServices, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        self.services = services
        self.libraryID = libraryID
        source = StoreWorkSource(.init(
            name: "artwork-renovation", domain: .artworkRenovation, resources: [.network, .disk],
            load: { [weak self] in try await self?.backlog() ?? Backlog() },
            nextRetry: { time in try await session.read { try $0.nextJobRetry(Self.kinds, after: time) } },
            follows: { !$0.tracksDeleted.isEmpty },
            work: { [weak self] ids, _, context in await self?.renovate(ids[0], context) ?? .cancelled }
        ), libraryID: libraryID, owner: owner, scheduler: scheduler)
        if Self.pausedLibraries.contains(libraryID) { source.setPaused(true) }
    }

    func start() { source.start() }

    func close() {
        isClosed = true
        source.close()
    }

    public var isReady: Bool { source.isLoaded }
    public var isPaused: Bool { source.isPaused }
    public var completed: Int { source.progress.completed + failed }
    public var failed: Int { source.progress.failed }
    public var total: Int { completed + source.progress.remaining }
    public var isVisible: Bool { !isClosed && !isDeclined && isReady && completed < total }

    private func backlog() async throws -> Backlog<String> {
        let (backlog, updated) = try await session.read { store in
            let jobs = try store.jobs(Self.kinds, limit: 100_000)
            let now = LibraryStore.nowMs()
            let due = jobs.filter { $0.state == .queued && ($0.nextAttemptAt ?? 0) <= now }.compactMap { $0.target?.id }
            return (Backlog(items: Array(due.prefix(50)), completed: jobs.count { $0.state == .succeeded || $0.state == .skipped },
                            remaining: jobs.count { !$0.state.isFinal }, failed: jobs.count { $0.state == .failed }),
                    jobs.count { $0.result == "updated" })
        }
        self.updated = updated
        return backlog
    }

    public func setPaused(_ isPaused: Bool) {
        if isPaused { Self.pausedLibraries.insert(libraryID) } else { Self.pausedLibraries.remove(libraryID) }
        source.setPaused(isPaused)
        if isPaused { source.cancelIdleWork() }
    }

    public func decline() {
        isDeclined = true
        source.setPaused(true)
        source.cancelIdleWork()
        Task { [session] in
            do { _ = try await session.read { try $0.cancelJobs(Self.kinds) } } catch {
                Log.error("[ArtworkRenovation] not ended: \(error)", category: .library)
            }
        }
    }

    private func renovate(_ id: String, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        defer { currentTitle = nil }
        let generation = session.jobGeneration
        guard let job = try? await session.read({ try $0.claimJob(.renovateArtwork, for: .track(id), generation: generation) }) else { return .completed }
        do {
            guard let track = try await session.read({ try $0.enrichmentTrack(id) }), let artwork = track.artwork, !artwork.userSelected else {
                _ = try await session.read { try $0.finishJob(job.id, generation: generation, as: .skipped) }
                return .completed
            }
            currentTitle = track.title
            let qqMusic = services.qqMusicCoverService
            // Nothing takes the place of a cover that cannot be compared.
            let current = await StoreEnrichmentLookups.likeness(artwork, in: session)
            let found = current == nil ? nil : try await AutomaticCoverLookup.search(
                title: track.title, artist: track.artist, album: track.album,
                duration: Double(track.durationMs) / 1000, current: current, qqMusic: qqMusic)
            try await context.checkpoint()
            var isUpdated = false
            if let data = found.flatMap({ ArtworkDataNormalizer.originalData(from: $0.imageData) }) {
                let ext = TrackEditValues.imageExtension(data)
                let hash = try await session.read { try $0.storeArtwork(data: data, ext: ext) }
                let source = ValueSource.network(provider: "coverSearch", at: LibraryStore.nowMs())
                let scanKey = track.scanKey
                isUpdated = try await session.write {
                    try await $0.fillArtwork(.track(id), hash: hash, source: source, scanKey: scanKey, orSameSize: true)
                } == .written
            }
            let result = isUpdated ? "updated" : "kept"
            _ = try await session.read { try $0.finishJob(job.id, generation: generation, result: result) }
            if isUpdated { updated += 1 }
            return .completed
        } catch {
            let isStopped = Task.isCancelled || context.isCancelled || error is CancellationError || error is StoreLibrarySessionError
            let message = error.localizedDescription
            let session = self.session
            try? await Task {
                try await session.read { store in
                    if isStopped { try store.releaseJob(job.id, generation: generation) } else { try store.failJob(job.id, generation: generation, error: message) }
                }
            }.value
            return isStopped ? .cancelled : .failed(message)
        }
    }
}
