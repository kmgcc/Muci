//
//  StoreBackgroundWork.swift
//  kmgccc_player
//
//  The deferrable work of a library (design §18): one place that starts
//  it with the session, tells it about changes, and ends it.
//

import Foundation
import MuciBackgroundWork
import MuciFoundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
public final class StoreBackgroundWork {
    public let enrichment: StoreImportEnrichment
    public let catalog: StoreCatalogCompletion
    public let completion: StoreLibraryCompletion
    public let loudness: StoreLoudnessService
    public let alignment: StoreMotionAlignment
    public let audioProperties: StoreAudioProperties
    public let artwork: StoreDerivedArtwork
    public let renovation: StoreArtworkRenovation
    @ObservationIgnored private let maintenance: StoreWorkSource
    @ObservationIgnored private let backup: StoreWorkSource
    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let playback: StorePlaybackStack
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false

    /// How often upkeep is looked at, and how long it rests after a failure.
    private static let upkeepIntervalMs: Int64 = 6 * 3600 * 1000
    private static let backupCheckIntervalMs: Int64 = 3600 * 1000

    private final class LastFailure { var at: Int64 = 0 }

    init(session: StoreLibrarySession, playback: StorePlaybackStack, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler,
         looksUpOnline: Bool) {
        self.session = session
        self.playback = playback
        let services = playback.cacheServices
        let id = session.context.id
        services.bindBackgroundWork(scheduler: scheduler, owner: owner)
        playback.playbackCoordinator.bindBackgroundWork(scheduler: scheduler, owner: owner)
        let lender = scheduler.lender(owner: owner)
        services.coverDownloadService.bindBackgroundWork(lender: lender)
        enrichment = StoreImportEnrichment(session: session, services: services, lender: lender, isOnline: looksUpOnline)
        catalog = StoreCatalogCompletion(session: session, service: services.musicEnrichmentService, libraryID: id, owner: owner, scheduler: scheduler)
        completion = StoreLibraryCompletion(session: session, services: services, enrichment: enrichment)
        loudness = StoreLoudnessService(session: session, playback: playback, libraryID: id, owner: owner, scheduler: scheduler)
        alignment = StoreMotionAlignment(session: session, playback: playback, libraryID: id, owner: owner, scheduler: scheduler)
        audioProperties = StoreAudioProperties(session: session, playback: playback, libraryID: id, owner: owner, scheduler: scheduler)
        artwork = StoreDerivedArtwork(session: session, libraryID: id, owner: owner, scheduler: scheduler)
        renovation = StoreArtworkRenovation(session: session, services: services, libraryID: id, owner: owner, scheduler: scheduler)
        func upkeep(_ name: String, domain: BackgroundWorkDomain = .libraryMaintenance, every interval: Int64 = Self.upkeepIntervalMs,
                    due: @escaping @Sendable (LibraryStore) throws -> Bool,
                    overdue: (@Sendable (LibraryStore) throws -> Bool)? = nil,
                    work: @escaping @MainActor () async -> BackgroundWorkOutcome) -> StoreWorkSource {
            let failure = LastFailure()
            var isOverdue: (@MainActor () async throws -> Bool)?
            if let overdue { isOverdue = { try await session.read(overdue) } }
            return StoreWorkSource(.init(
                name: name, domain: domain, resources: [.disk],
                load: {
                    guard LibraryStore.nowMs() - failure.at >= Self.upkeepIntervalMs, try await session.read(due) else { return Backlog() }
                    return Backlog(items: ["library"], remaining: 1)
                },
                nextRetry: { _ in LibraryStore.nowMs() + interval },
                isOverdue: isOverdue,
                follows: { _ in false },
                work: { _, _, _ in
                    let outcome = await work()
                    if case .failed = outcome { failure.at = LibraryStore.nowMs() }
                    return outcome
                }
            ), libraryID: id, owner: owner, scheduler: scheduler)
        }
        maintenance = upkeep("maintenance", due: { try $0.maintenanceDue() }, work: { await Self.maintain(session) })
        backup = upkeep("backup", domain: .libraryBackup, every: Self.backupCheckIntervalMs, due: { try $0.automaticBackup() == .due },
                        overdue: { try $0.isAutomaticBackupOverdue() }, work: { await Self.backUp(session) })

        playback.playbackService.onLoudnessEnabledChanged = { [weak loudness] in loudness?.setEnabled($0) }
        playback.playbackService.onListeningStarted = { [weak loudness] in loudness?.prepareUpcoming() }
        playback.playbackService.onAudioSupplyShortfall = { [weak scheduler] in scheduler?.noteAudioSupplyShortfall() }
        MotionArtworkSongClock.shared.alignment = alignment
    }

    func start(loudnessEnabled: Bool) async {
        let generation = session.jobGeneration
        do {
            let cutOff = try await session.read { try $0.recoverJobs(generation: generation) }
            if cutOff > 0 { Log.info("[StoreWork] \(cutOff) job(s) were cut off and run again", category: .library) }
        } catch {
            if error is StoreLibrarySessionError { return }
            Log.error("[StoreWork] jobs not recovered: \(error)", category: .library)
        }
        guard !isStopped, !Task.isCancelled, let store = session.store else { return }
        follow(store)
        for source in artwork.sources { source.start() }
        alignment.start()
        audioProperties.start()
        renovation.start()
        maintenance.start()
        backup.start()
        loudness.start(enabled: loudnessEnabled)
        await catalog.start()
        guard !isStopped, !Task.isCancelled else { return }
        await enrichment.start()
    }

    private func follow(_ store: LibraryStore) {
        let changes = store.changes.subscribe()
        following = Task { [weak self] in
            await withTaskCancellationHandler {
                while let event = await changes.next() {
                    guard let self else { break }
                    self.alignment.apply(event)
                    self.enrichment.apply(event)
                    if case .batch(let batch) = event, batch.resources.isEmpty {} else { self.session.thumbnails?.coversChanged() }
                    for source in [self.catalog.source!, self.loudness.source!, self.renovation.source!, self.audioProperties.source!] + self.artwork.sources { source.apply(event) }
                }
            } onCancel: { changes.cancel() }
            store.changes.unsubscribe(changes)
        }
    }

    func stop() async {
        isStopped = true
        let service = playback.playbackService
        service.onLoudnessEnabledChanged = nil
        service.onListeningStarted = nil
        service.onAudioSupplyShortfall = nil
        if MotionArtworkSongClock.shared.alignment === alignment { MotionArtworkSongClock.shared.alignment = nil }
        following?.cancel()
        for source in artwork.sources { source.close() }
        maintenance.close()
        backup.close()
        alignment.close()
        audioProperties.close()
        renovation.close()
        loudness.close()
        catalog.close()
        await completion.close()
        await enrichment.close()
        await following?.value
    }

    // MARK: Maintenance

    func backupSettingChanged() { backup.reload() }

    /// Changes when a backup falls due and when it is done.
    public var backupProgress: BackgroundWorkProgress { backup.progress }

    /// §15.2, while the library is idle, or once a backup is a day late. One
    /// made by hand, or the switch turned off, while this waited settles it.
    private static func backUp(_ session: StoreLibrarySession) async -> BackgroundWorkOutcome {
        do {
            let made = try await session.read { store -> BackupInfo? in
                guard try store.automaticBackup() == .due else { return nil }
                let made = try store.createBackup()
                _ = try store.pruneBackups()
                return made
            }
            guard let made else { return .completed }
            Log.info("[StoreWork] library backed up: \(made.bytes) bytes in \(Int(made.totalMs)) ms", category: .library)
            return .completed
        } catch {
            if error is StoreLibrarySessionError { return .cancelled }
            Log.error("[StoreWork] library not backed up: \(error)", category: .library)
            return .failed(error.localizedDescription)
        }
    }

    private static func maintain(_ session: StoreLibrarySession) async -> BackgroundWorkOutcome {
        do {
            let synced = session.search?.syncedSeq()
            let inUse = InUseRegistry()
            if let hash = session.playback?.currentTrack.track?.artwork?.hash { inUse.acquire(hash) }
            let report = try await session.read { try $0.runMaintenance(inUse: inUse, searchSyncedSeq: synced) }
            await session.search?.verify()
            // What an interrupted import left behind.
            try await session.read { _ = try $0.clearStaging(before: Date().addingTimeInterval(-24 * 3600)) }
            if let caches = session.playback?.cacheServices.storageLocations { await CacheManager.trimAllDiskCaches(storage: caches) }
            Log.info("[StoreWork] maintenance done: \(report)", category: .library)
            return .completed
        } catch {
            if error is StoreLibrarySessionError { return .cancelled }
            Log.error("[StoreWork] maintenance failed: \(error)", category: .library)
            return .failed(error.localizedDescription)
        }
    }
}
