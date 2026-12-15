//
//  StorePlaybackStack.swift
//  kmgccc_player
//
//  The playback objects of a v2 library session: the same engine, player,
//  coordinator, meter and lyrics model a v1 session builds, fed by playback
//  snapshots instead of the library's full track list (design §8.5).
//
//  Play counts, likes and history go to the library (`StorePlaybackRecords`).
//

import Foundation
import MuciLibraryStore
import PlayerAutomationProtocol

nonisolated struct OpenedAudio: Sendable {
    let url: URL
    let lease: SecurityScopedResourceLease
    let duration: Double
    let selection: AudioMediaSelection?
}

@MainActor
final class StorePlaybackStack {
    let cacheServices: LibraryCacheServices
    let preferenceStatsService: PreferenceStatsService
    let playbackHistoryStore: PlaybackHistoryStore
    let statsWriter: StoreStatsWriter
    let sourceRoots: AuthorizedSourceRootsProvider
    let playbackService: AVAudioPlaybackService
    let ledMeterProvider: LEDMeterServiceProvider
    let playerViewModel: PlayerViewModel
    let playbackCoordinator: PlaybackCoordinator
    let lyricsViewModel: LyricsViewModel
    let currentTrack: CurrentTrackModel
    let loudness = StoreLoudnessPlanner()
    let libraryRoot: URL
    /// Whether the library has any song to play.
    private var hasTracks = false

    /// Discardable per-library caches (design §2.2): never inside the library.
    nonisolated static func cacheRoot(instanceID: String) -> URL {
        StorageLocations.bundleCachesURL
            .appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(instanceID, isDirectory: true)
    }

    init(store: LibraryStore, libraryRoot: URL, instanceID: String, sourceAccess: StoreSourceAccess,
         choices: ExternalPlaybackChoices, readCurrentTrack: @escaping CurrentTrackModel.Read) {
        self.libraryRoot = libraryRoot
        let cacheServices = LibraryCacheServices(paths: LibraryPaths(rootURL: Self.cacheRoot(instanceID: instanceID)), choices: choices) {
            LibraryMusicEnrichmentStore(library: store, cache: $0)
        }
        let statsWriter = StoreStatsWriter(store: store)
        let preferenceStatsService = PreferenceStatsService { [weak statsWriter] id, duration, update in
            statsWriter?.write(id, duration: duration, update: update)
        }
        statsWriter.cache = preferenceStatsService
        let playbackHistoryStore = PlaybackHistoryStore(backend: StorePlaybackHistory(store: store))
        let sourceRoots = AuthorizedSourceRootsProvider()
        for (id, root) in sourceAccess.roots { sourceRoots.set(root, for: id) }

        let smartPlaybackController = SmartPlaybackController(
            playbackHistoryStore: playbackHistoryStore,
            preferenceStatsService: preferenceStatsService
        )
        let playbackService = AVAudioPlaybackService(
            smartController: smartPlaybackController,
            libraryPaths: LibraryPaths(rootURL: libraryRoot),
            authorizedSourceRootsProvider: sourceRoots
        )
        let ledMeterProvider = LEDMeterServiceProvider(
            config: LEDMeterConfig(
                ledCount: AppSettings.shared.ledCount,
                levels: AppSettings.shared.ledBrightnessLevels,
                cutoffHz: Float(AppSettings.shared.ledCutoffHz),
                sensitivity: AppSettings.shared.ledSensitivity,
                speed: Float(AppSettings.shared.ledSpeed),
                targetHz: AppSettings.shared.ledTargetHz
            )
        )
        let playerViewModel = PlayerViewModel(playbackService: playbackService, levelMeter: ledMeterProvider)
        let currentTrack = CurrentTrackModel(read: readCurrentTrack)
        let matching = StoreExternalMatching(store: store, libraryRoot: libraryRoot)
        let playbackCoordinator = PlaybackCoordinator(
            localPlayback: playerViewModel,
            contentSource: currentTrack,
            appleMusicAdapter: AppleMusicPlaybackAdapter(
                library: matching,
                metadataStore: cacheServices.externalPlaybackMetadataStore,
                lyricsSearchCoordinator: cacheServices.lyricsSearchCoordinator,
                amllDBService: cacheServices.amllDBService
            ),
            systemNowPlayingProvider: SystemNowPlayingProvider(
                library: matching,
                metadataStore: cacheServices.externalPlaybackMetadataStore,
                lyricsSearchCoordinator: cacheServices.lyricsSearchCoordinator,
                amllDBService: cacheServices.amllDBService
            ),
            preferenceStatsService: preferenceStatsService,
            artworkCache: cacheServices.trackArtworkCache,
            meterProvider: ledMeterProvider,
            artworkWarmer: PlaybackArtworkWarmer(
                artworkCache: cacheServices.trackArtworkCache,
                motionArtworkCache: cacheServices.motionArtworkFirstFrameCache
            ),
            musicEnrichmentService: cacheServices.musicEnrichmentService,
            externalMetadataStore: cacheServices.externalPlaybackMetadataStore
        )
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        lyricsViewModel.setPlaybackSourceProvider { [weak playbackCoordinator] in
            playbackCoordinator?.activeSource ?? .local
        }

        self.cacheServices = cacheServices
        self.preferenceStatsService = preferenceStatsService
        self.playbackHistoryStore = playbackHistoryStore
        self.statsWriter = statsWriter
        self.sourceRoots = sourceRoots
        self.playbackService = playbackService
        self.ledMeterProvider = ledMeterProvider
        self.playerViewModel = playerViewModel
        self.playbackCoordinator = playbackCoordinator
        self.lyricsViewModel = lyricsViewModel
        self.currentTrack = currentTrack

        playbackService.loudnessPlanProvider = { [weak loudness] track, _, configuration in
            loudness?.plan(track: track, configuration: configuration) ?? .disabled
        }
        MotionArtworkSongClock.shared.source = { [weak playbackCoordinator] in
            playbackCoordinator.map { (time: $0.audiblePlaybackTime, duration: $0.presentation.duration) }
        }
        MotionArtworkSongClock.shared.localTrack = { [weak playbackCoordinator, weak playerViewModel] in
            playbackCoordinator?.activeSource == .local ? playerViewModel?.currentTrack : nil
        }
    }

    /// What normalization does to the song that plays, for clients.
    var audioNormalizationState: [String: AutomationJSONValue] {
        let plan = playbackService.currentLoudnessPlan
        var state: [String: AutomationJSONValue] = [
            "gainDB": .number(playbackService.currentLoudnessGainDB),
            "source": .string(playbackService.currentLoudnessSource),
            "peakBasis": .string(playbackService.currentLoudnessPeakBasis),
            "awaitingAlbum": .boolean(plan?.awaitingAlbum ?? false),
            "albumKey": plan?.albumKey.map(AutomationJSONValue.string) ?? .null,
            "audibleGainDB": playbackService.audibleLoudnessGainDB.map(AutomationJSONValue.number) ?? .null,
            "diagnostics": AutomationResponseSupport.jsonValue(for: playbackService.currentLoudnessDiagnostics) ?? .array([]),
        ]
        if let measured = plan?.decision.measuredLUFS { state["measuredLUFS"] = .number(measured) }
        return state
    }

    /// The next songs in play order after the current one.
    func upcomingTrackIDs(limit: Int) -> [String] {
        let queue = playbackService.currentQueueTracks()
        let start = (playbackService.currentQueueDisplayIndex() ?? -1) + 1
        guard start < queue.count else { return [] }
        return queue[start..<min(queue.count, start + limit)].map(\.id.uuidString)
    }

    /// The file a song plays from, held open by its lease.
    func openAudio(_ id: String, session: StoreLibrarySession) async throws -> OpenedAudio? {
        guard let item = try await session.read({ try $0.playbackSnapshots([id]).value.first }),
              let locator = StorePlaybackTracks.locator(item) else { return nil }
        let resolver = LocalAudioResourceResolver(paths: LibraryPaths(rootURL: libraryRoot), authorizedSourceRoots: sourceRoots.snapshot())
        guard let file = await Task.detached(operation: { try? resolver.resolve(locator) }).value else { return nil }
        return OpenedAudio(url: file.url, lease: file.lease, duration: Double(item.durationMs) / 1000,
                           selection: item.segment.map { StorePlaybackTracks.selection($0, assetID: item.assetID) })
    }

    /// Every track of the library, by title: the queue a shuffle restore
    /// starts from, as v1 restores shuffle over the whole library.
    func allTracks(session: StoreLibrarySession) async throws -> [Track] {
        let ids = try await session.read { try $0.trackIDs(scope: .all, sort: .title).value }
        return try await tracks(ids, session: session)
    }

    /// Playback `Track`s for `ids`, in order; their stats seed shuffle
    /// weights and their loudness inputs are loaded with them.
    func tracks(_ ids: [String], session: StoreLibrarySession) async throws -> [Track] {
        let root = libraryRoot
        let (built, loudnessInputs) = try await session.read { store -> ([(Track, TrackPreferenceStats)], StoreLoudnessPlanner.Loaded) in
            var result: [(Track, TrackPreferenceStats)] = []
            result.reserveCapacity(ids.count)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                for item in try store.playbackSnapshots(chunk).value {
                    guard let track = StorePlaybackTracks.track(item, libraryRoot: root) else { continue }
                    result.append((track, StorePlaybackTracks.stats(item.stats)))
                }
            }
            return (result, StoreLoudnessPlanner.decode(try store.loudnessInputs(ids).value))
        }
        for (track, stats) in built {
            preferenceStatsService.replaceStats(for: track.id, with: stats)
        }
        loudness.absorb(loudnessInputs)
        return built.map(\.0)
    }

    // MARK: Following the library (design §8.5)

    /// Keeps the queue in step with the library: deleted songs leave it
    /// (the current one stops playback, as in v1), and songs whose shown
    /// values, playability or stats changed are re-read in place.
    func followChanges(of store: LibraryStore, session: StoreLibrarySession) -> Task<Void, Never> {
        let subscription = store.changes.subscribe()
        playbackCoordinator.libraryPlayback = .init(hasTracks: { [weak self] in self?.hasTracks ?? false }, tracks: { [weak self, weak session] in
            guard let self, let session else { return [] }
            return (try? await self.allTracks(session: session)) ?? []
        })
        return Task { [weak self, weak session] in
            await self?.lookForTracks(in: session)
            await withTaskCancellationHandler {
                while let event = await subscription.next() {
                    guard let self, let session else { break }
                    self.currentTrack.apply(event)
                    if case .batch(let batch) = event, batch.history { self.playbackHistoryStore.noteChanged() }
                    if case .overflow = event { self.playbackHistoryStore.noteChanged() }
                    switch event {
                    case .batch(let batch) where batch.tracksInserted.isEmpty && batch.tracksDeleted.isEmpty: break
                    default: await self.lookForTracks(in: session)
                    }
                    let queued = Set(self.queuedIDs())
                    guard !queued.isEmpty else { continue }
                    var touched: StoreQueueChange
                    // An album's loudness switch or type changes no track
                    // row; its queued members are read again for the plan.
                    var albumMembers: Set<String> = []
                    switch event {
                    case .batch(let batch):
                        touched = StoreQueueChange(batch: batch, queued: queued)
                        albumMembers = self.loudness.knownTracks(inAlbums: batch.albums)
                            .intersection(queued).subtracting(touched.deleted)
                        touched.reread.formUnion(albumMembers)
                    case .overflow: touched = StoreQueueChange(reread: queued)
                    }
                    guard !touched.isEmpty else { continue }
                    await self.apply(touched, session: session)
                    if !albumMembers.isEmpty { self.playbackService.reapplyLoudnessPlans(glideSeconds: 0.25) }
                }
            } onCancel: {
                subscription.cancel()
            }
            store.changes.unsubscribe(subscription)
        }
    }

    private func lookForTracks(in session: StoreLibrarySession?) async {
        guard let found = try? await session?.read({ try $0.hasTracks() }), found != hasTracks else { return }
        hasTracks = found
        playbackCoordinator.refreshPresentation()
    }

    private func queuedIDs() -> [String] {
        var ids = playerViewModel.currentQueueTracks.map(\.id.uuidString)
        if let current = playerViewModel.currentTrack?.id.uuidString, !ids.contains(current) { ids.append(current) }
        return ids
    }

    private func apply(_ change: StoreQueueChange, session: StoreLibrarySession) async {
        let reread = Array(change.reread)
        guard let fresh = try? await tracks(reread, session: session) else { return }
        let freshByID = Dictionary(fresh.map { ($0.id, $0) }) { first, _ in first }
        // Re-read IDs that no longer exist were deleted in the meantime.
        var deleted = Set(change.deleted.compactMap(UUID.init(uuidString:)))
        for id in reread.compactMap(UUID.init(uuidString:)) where freshByID[id] == nil { deleted.insert(id) }

        var refreshed: [Track] = []
        for track in playerViewModel.currentQueueTracks + [playerViewModel.currentTrack].compactMap({ $0 }) {
            guard let new = freshByID[track.id], !refreshed.contains(where: { $0 === track }) else { continue }
            StorePlaybackTracks.adopt(new, into: track)
            refreshed.append(track)
        }
        if !refreshed.isEmpty { playerViewModel.refreshTracks(refreshed) }

        guard !deleted.isEmpty else { return }
        loudness.forget(deleted)
        if let current = playerViewModel.currentTrack?.id, deleted.contains(current) {
            playerViewModel.stop()
            return
        }
        let queue = playerViewModel.currentQueueTracks
        let remaining = queue.filter { !deleted.contains($0.id) }
        guard remaining.count != queue.count else { return }
        if remaining.isEmpty {
            playerViewModel.stop()
        } else {
            playerViewModel.updateQueueTracks(remaining)
        }
    }

    /// Ends playback and drops the source scopes (§11.4 step 1).
    /// v1's close order: stop playback, then the coordinator (timers, content
    /// reads, system Now Playing), then the caches.
    func close() async {
        playerViewModel.stop()
        playerViewModel.stopLevelMeter()
        // Stopping settles the playing song's statistics; they land first.
        await statsWriter.drain()
        playbackCoordinator.close()
        sourceRoots.removeAll()
    }
}
