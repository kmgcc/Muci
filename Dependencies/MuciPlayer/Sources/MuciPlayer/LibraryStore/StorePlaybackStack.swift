//
//  StorePlaybackStack.swift
//  kmgccc_player
//
//  The playback objects of a library session: engine, player, coordinator,
//  meter and lyrics model, fed by playback snapshots instead of the
//  library's full track list (design §8.5).
//
//  Play counts, likes and history go to the library (`StorePlaybackRecords`).
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciLibraryStore
import MuciModels
import PlayerAutomationProtocol
import PluginKit

public nonisolated struct OpenedAudio: Sendable {
    public let url: URL
    public let lease: SecurityScopedResourceLease
    let duration: Double
    public let selection: AudioMediaSelection?
}

@MainActor
public final class StorePlaybackStack {
    public let cacheServices: LibraryCacheServices
    public let preferenceStatsService: PreferenceStatsService
    public let playbackHistoryStore: PlaybackHistoryStore
    private let playbackHistory: StorePlaybackHistory
    public let statsWriter: StoreStatsWriter
    private let externalPlays: ExternalPlayRecorder
    public let sourceRoots: AuthorizedSourceRootsProvider
    public let playbackService: AVAudioPlaybackService
    public let ledMeterProvider: LEDMeterServiceProvider
    public let playerViewModel: PlayerViewModel
    public let playbackCoordinator: PlaybackCoordinator
    public let lyricsViewModel: LyricsViewModel
    public let currentTrack: CurrentTrackModel
    let loudness = StoreLoudnessPlanner()
    private let remoteLoudness = RemoteLoudness()
    private let smartController: SmartPlaybackController
    private let recommendations = StoreRecommendations()
    private var queueFollower: StoreQueueFollower?
    let libraryRoot: URL
    /// All of a song from a server is in this file. Repeated while it plays.
    var onRemoteSongArrived: ((RemoteTrackID, URL) -> Void)?
    var onSongsAdded: (() -> Void)?
    /// Whether the library has any song to play.
    private var hasTracks = false

    /// Discardable per-library caches (design §2.2): never inside the library.
    /// `generation` rotates on restore so post-restore caches are isolated.
    public nonisolated static func cacheRoot(instanceID: String, generation: String? = nil) -> URL {
        let base = StorageLocations.bundleCachesURL
            .appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(instanceID, isDirectory: true)
        guard let generation, !generation.isEmpty else { return base }
        return base.appendingPathComponent(generation, isDirectory: true)
    }

    init(store: LibraryStore, libraryRoot: URL, libraryID: String, instanceID: String, sourceAccess: StoreSourceAccess,
         choices: ExternalPlaybackChoices, readCurrentTrack: @escaping CurrentTrackModel.Read) {
        self.libraryRoot = libraryRoot
        let cacheServices = LibraryCacheServices(
            paths: LibraryPaths(rootURL: Self.cacheRoot(instanceID: instanceID, generation: try? store.libraryGeneration())),
            choices: choices
        ) {
            LibraryMusicEnrichmentStore(library: store, cache: $0)
        }
        let statsWriter = StoreStatsWriter(store: store)
        let preferenceStatsService = PreferenceStatsService { [weak statsWriter] id, update in
            statsWriter?.write(id, update: update)
        }
        statsWriter.cache = preferenceStatsService
        let playbackHistory = StorePlaybackHistory(store: store)
        let playbackHistoryStore = PlaybackHistoryStore(backend: playbackHistory)
        // Beside the user's choices for other players, not in the library.
        let externalPlayStore = choices.rootURL.map(ExternalPlayStore.init(directory:))
        let externalPlays = ExternalPlayRecorder(libraryID: libraryID) { play in
            do { try await externalPlayStore?.record(play) } catch { Log.error("[ExternalPlays] write failed: \(error)", category: .library) }
        }
        let sourceRoots = AuthorizedSourceRootsProvider()
        for (id, root) in sourceAccess.roots { sourceRoots.set(root, for: id) }

        let smartPlaybackController = SmartPlaybackController(
            playbackHistoryStore: playbackHistoryStore,
            preferenceStatsService: preferenceStatsService,
            recommendationTracks: { [recommendations] in recommendations.take() }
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
        playbackCoordinator.externalPlays = externalPlays
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        lyricsViewModel.setPlaybackSourceProvider { [weak playbackCoordinator] in
            playbackCoordinator?.activeSource ?? .local
        }

        self.cacheServices = cacheServices
        self.preferenceStatsService = preferenceStatsService
        self.playbackHistoryStore = playbackHistoryStore
        self.playbackHistory = playbackHistory
        self.statsWriter = statsWriter
        self.externalPlays = externalPlays
        self.sourceRoots = sourceRoots
        self.smartController = smartPlaybackController
        self.playbackService = playbackService
        self.ledMeterProvider = ledMeterProvider
        self.playerViewModel = playerViewModel
        self.playbackCoordinator = playbackCoordinator
        self.lyricsViewModel = lyricsViewModel
        self.currentTrack = currentTrack

        playbackService.loudnessPlanProvider = { [weak loudness, weak remoteLoudness] track, _, configuration in
            if case .remote(let song) = track.playing.locator {
                return remoteLoudness?.plan(song, configuration: configuration) ?? .disabled
            }
            return loudness?.plan(track: track, configuration: configuration) ?? .disabled
        }
        playbackService.onRemoteAudioArrived = { [weak self] song, file in
            guard let self else { return }
            if self.playbackService.normalizesLoudness { self.remoteLoudness.measure(song, at: file) }
            self.onRemoteSongArrived?(song, file)
        }
        remoteLoudness.onMeasured = { [weak playbackService] in playbackService?.remoteLoudnessChanged($0) }
        MotionArtworkSongClock.shared.source = { [weak playbackCoordinator] in
            playbackCoordinator.map { (time: $0.audiblePlaybackTime, duration: $0.presentation.duration) }
        }
        MotionArtworkSongClock.shared.localTrack = { [weak playbackCoordinator, weak playerViewModel] in
            playbackCoordinator?.activeSource == .local ? playerViewModel?.currentTrack : nil
        }
    }

    /// The next songs in play order after the current one.
    func upcomingTrackIDs(limit: Int) -> [String] {
        let queue = playbackService.currentQueueTracks()
        let start = (playbackService.currentQueueDisplayIndex() ?? -1) + 1
        guard start < queue.count else { return [] }
        return queue[start..<min(queue.count, start + limit)].map(\.id.uuidString)
    }

    /// The file a song plays from, held open by its lease.
    public func openAudio(_ id: String, session: StoreLibrarySession) async throws -> OpenedAudio? {
        guard let item = try await session.read({ try $0.playbackSnapshots([id]).value.first }),
              let locator = StorePlaybackTracks.locator(item) else { return nil }
        let resolver = LocalAudioResourceResolver(paths: LibraryPaths(rootURL: libraryRoot), authorizedSourceRoots: sourceRoots.snapshot())
        guard let file = await Task.detached(operation: { try? resolver.resolve(locator) }).value else { return nil }
        return OpenedAudio(url: file.url, lease: file.lease, duration: Double(item.durationMs) / 1000,
                           selection: item.segment.map { StorePlaybackTracks.selection($0, assetID: item.assetID) })
    }

    /// Every track of the library, by title: the queue a shuffle restore
    /// starts from, as v1 restores shuffle over the whole library.
    public func allTracks(session: StoreLibrarySession) async throws -> [Track] {
        let ids = try await session.read { try $0.trackIDs(scope: .all, sort: .title).value }
        return try await tracks(ids, session: session)
    }

    /// Playback `Track`s for `ids`, in order; their stats seed shuffle
    /// weights and their loudness inputs are loaded with them.
    /// `keepsKnownStats`: for songs nobody asked for by name, a play that is
    /// still being written stays as playback counted it.
    public func tracks(_ ids: [String], session: StoreLibrarySession, keepsKnownStats: Bool = false) async throws -> [Track] {
        let root = libraryRoot
        let (built, loudnessInputs) = try await session.read { store -> ([(Track, TrackPreferenceStats)], StoreLoudnessPlanner.Loaded) in
            var result: [(Track, TrackPreferenceStats)] = []
            result.reserveCapacity(ids.count)
            // Any version of a song may be the one that is heard.
            var heard = ids
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                for item in try store.playbackSnapshots(chunk).value {
                    guard let track = StorePlaybackTracks.track(item, libraryRoot: root) else { continue }
                    heard += item.versions.map(\.id)
                    result.append((track, StorePlaybackTracks.stats(item.stats)))
                }
            }
            return (result, StoreLoudnessPlanner.decode(try store.loudnessInputs(heard).value))
        }
        for (track, stats) in built where !keepsKnownStats || preferenceStatsService.cachedStats(for: track.id) == nil {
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
        recommendations.load = { [weak self, weak session] in
            guard let self, let session else { return nil }
            return await self.drawRecommendations(session: session)
        }
        recommendations.onAvailable = { [weak smartController] in smartController?.prepareUpcomingTracks() }
        let follower = StoreQueueFollower(player: playerViewModel, listed: { [weak smartController] in smartController?.contextTracks ?? [] },
                                          tracks: { [weak self, weak session] ids in
            guard let self, let session else { throw StoreLibrarySessionError.closed }
            return try await self.tracks(ids, session: session, keepsKnownStats: true)
        })
        queueFollower = follower
        return Task { [weak self, weak session] in
            self?.recommendations.refresh()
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
                    switch event {
                    case .batch(let batch):
                        if !batch.stats.isEmpty { self.statsWriter.changed(batch.stats) }
                        if !batch.tracksInserted.isEmpty { self.onSongsAdded?() }
                        if !batch.tracksDeleted.isEmpty { self.remove(batch.tracksDeleted) }
                        if !batch.tracksInserted.isEmpty, self.recommendations.tracks.count < StoreRecommendations.size {
                            self.recommendations.refresh()
                        }
                    case .overflow:
                        self.onSongsAdded?()
                        self.recommendations.refresh()
                    }
                    follower.follow(event, in: session)
                    let queued = Set(self.playbackTracks.lazy.filter(\.isInLibrary).map(\.id.uuidString))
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

    /// Every song playback holds: the queue, the list it came from, the
    /// playing song and the ones shuffle can go on with.
    private var playbackTracks: [Track] {
        playerViewModel.currentQueueTracks + smartController.contextTracks
            + [playerViewModel.currentTrack].compactMap { $0 } + recommendations.tracks
    }

    /// Deleted songs leave playback; the playing one stops it.
    private func remove(_ ids: Set<String>) {
        let ids = Set(ids.compactMap(UUID.init(uuidString:)))
        loudness.forget(ids)
        recommendations.remove(ids)
        playerViewModel.removeTracksFromQueue(ids)
    }

    private func drawRecommendations(session: StoreLibrarySession) async -> [Track]? {
        guard let ids = try? await session.read({ try $0.randomTrackIDs(limit: StoreRecommendations.size) }),
              let drawn = try? await tracks(ids, session: session, keepsKnownStats: true) else { return nil }
        // Measurements stay only for songs playback still holds.
        let left = Set(recommendations.tracks.map(\.id)).subtracting(drawn.map(\.id))
        if !left.isEmpty {
            var held = Set(playerViewModel.currentQueueTracks.map(\.id)).union(smartController.contextTracks.map(\.id))
            if let current = playerViewModel.currentTrack?.id { held.insert(current) }
            loudness.forget(left.subtracting(held))
        }
        return drawn
    }

    private func apply(_ change: StoreQueueChange, session: StoreLibrarySession) async {
        let reread = Array(change.reread)
        guard let fresh = try? await tracks(reread, session: session) else { return }
        let freshByID = Dictionary(fresh.map { ($0.id, $0) }) { first, _ in first }
        // Re-read IDs that no longer exist were deleted in the meantime.
        let deleted = change.deleted.union(reread.filter { id in UUID(uuidString: id).map { freshByID[$0] == nil } ?? true })

        var refreshed: [Track] = []
        var adopted: Set<ObjectIdentifier> = [], listed: Set<UUID> = []
        for track in playbackTracks {
            guard let new = freshByID[track.id], adopted.insert(ObjectIdentifier(track)).inserted else { continue }
            StorePlaybackTracks.adopt(new, into: track)
            // A song queued twice is refreshed once.
            if listed.insert(track.id).inserted { refreshed.append(track) }
        }
        if !refreshed.isEmpty { playerViewModel.refreshTracks(refreshed) }

        if !deleted.isEmpty { remove(deleted) }
    }

    /// Before quitting: what plays elsewhere is written down as heard so far.
    public func settleExternalPlay() { externalPlays.finish() }

    /// Waits for everything playback still writes.
    public func drainRecords() async {
        await statsWriter.drain()
        await externalPlays.drain()
    }

    /// Ends playback and drops the source scopes (§11.4 step 1).
    /// v1's close order: stop playback, then the coordinator (timers, content
    /// reads, system Now Playing), then the caches.
    func close() async {
        recommendations.close()
        queueFollower?.close()
        // The controllers outlive the library; the next stack binds to them.
        playbackService.unbindAudioProcessingGlobals()
        playbackService.unbindAudioDSPDevices()
        playerViewModel.stop()
        playerViewModel.stopLevelMeter()
        // Stopping settles the playing song's statistics and queues its
        // history entry; flush history and drain in-flight writes before
        // closing the coordinator, caches, and database store.
        smartController.prepareForTermination()
        await playbackHistory.drain()
        await statsWriter.drain()
        await externalPlays.close()
        playbackCoordinator.close()
        await cacheServices.close()
        sourceRoots.removeAll()
    }
}
