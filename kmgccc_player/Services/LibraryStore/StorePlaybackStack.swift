//
//  StorePlaybackStack.swift
//  kmgccc_player
//
//  The playback objects of a v2 library session: the same engine, player,
//  coordinator, meter and lyrics model a v1 session builds, fed by playback
//  snapshots instead of the library's full track list (design §8.5).
//
//  Phase 4a writes nothing: play counts, likes and history stay in memory
//  until 4b, and refreshed bookmarks are not saved until 4d.
//

import Foundation
import MuciLibraryStore

@MainActor
final class StorePlaybackStack {
    let cacheServices: LibraryCacheServices
    let preferenceStatsService: PreferenceStatsService
    let playbackHistoryStore: PlaybackHistoryStore
    let sourceRoots: AuthorizedSourceRootsProvider
    let playbackService: AVAudioPlaybackService
    let ledMeterProvider: LEDMeterServiceProvider
    let playerViewModel: PlayerViewModel
    let playbackCoordinator: PlaybackCoordinator
    let lyricsViewModel: LyricsViewModel
    let libraryRoot: URL

    /// Discardable per-library caches (design §2.2): never inside the library.
    static func cacheRoot(instanceID: String) -> URL {
        StorageLocations.bundleCachesURL
            .appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(instanceID, isDirectory: true)
    }

    init(libraryRoot: URL, instanceID: String, sourceAccess: StoreSourceAccess) {
        self.libraryRoot = libraryRoot
        let cacheServices = LibraryCacheServices(paths: LibraryPaths(rootURL: Self.cacheRoot(instanceID: instanceID)))
        let preferenceStatsService = PreferenceStatsService(persistsToLibrary: false)
        let playbackHistoryStore = PlaybackHistoryStore.inMemory()
        let sourceRoots = AuthorizedSourceRootsProvider()
        for (id, root) in sourceAccess.roots { sourceRoots.set(root, for: id) }

        let smartPlaybackController = SmartPlaybackController(
            playbackHistoryStore: playbackHistoryStore,
            preferenceStatsService: preferenceStatsService,
            libraryService: nil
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
        let playbackCoordinator = PlaybackCoordinator(
            localPlayback: playerViewModel,
            appleMusicAdapter: AppleMusicPlaybackAdapter(
                libraryTracksProvider: { [] },
                metadataStore: cacheServices.externalPlaybackMetadataStore,
                lyricsSearchCoordinator: cacheServices.lyricsSearchCoordinator,
                amllDBService: cacheServices.amllDBService
            ),
            systemNowPlayingProvider: SystemNowPlayingProvider(
                libraryTracksProvider: { [] },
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
        self.sourceRoots = sourceRoots
        self.playbackService = playbackService
        self.ledMeterProvider = ledMeterProvider
        self.playerViewModel = playerViewModel
        self.playbackCoordinator = playbackCoordinator
        self.lyricsViewModel = lyricsViewModel
    }

    /// Playback `Track`s for `ids`, in order; their stats seed shuffle weights.
    func tracks(_ ids: [String], session: StoreLibrarySession) async throws -> [Track] {
        let root = libraryRoot
        let built = try await session.read { store -> [(Track, TrackPreferenceStats)] in
            var result: [(Track, TrackPreferenceStats)] = []
            result.reserveCapacity(ids.count)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                for item in try store.playbackSnapshots(chunk).value {
                    guard let track = StorePlaybackTracks.track(item, libraryRoot: root) else { continue }
                    result.append((track, StorePlaybackTracks.stats(item.stats)))
                }
            }
            return result
        }
        for (track, stats) in built {
            preferenceStatsService.replaceStats(for: track.id, with: stats)
        }
        return built.map(\.0)
    }

    /// Ends playback and drops the source scopes (§11.4 step 1).
    func close() async {
        playbackCoordinator.stop()
        playerViewModel.stop()
        await cacheServices.detachBackgroundSources()
        sourceRoots.removeAll()
    }
}
