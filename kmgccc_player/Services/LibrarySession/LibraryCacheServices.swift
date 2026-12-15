import Foundation
import Observation

@Observable
@MainActor
final class LibraryCacheServices {
    static let preview = LibraryCacheServices(
        paths: LibraryPaths(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("kmgccc-player-preview-library", isDirectory: true)
        )
    )

    nonisolated let storageLocations: LibraryStorageLocations
    let trackArtworkCache: TrackArtworkCache
    nonisolated let motionArtworkFirstFrameCache = MotionArtworkFirstFrameCache()
    let headerColorExtractor: HeaderColorExtractor
    /// Shared provider services used by both the interactive cover editor and
    /// App-owned automation artwork search.
    let coverDownloadService: CoverDownloadService
    let netEaseCoverService: NetEaseCoverService
    let qqMusicCoverService: QQMusicCoverService
    let artistArtworkProviderCoordinator: ArtistArtworkProviderCoordinator
    let amllDBRawIndexCache: AMLLDBRawIndexCache
    let amllDBService: AMLLDBService
    let lyricsSearchCoordinator: LyricsSearchCoordinator
    let externalPlaybackMetadataStore: ExternalPlaybackMetadataStore
    let musicEnrichmentService: MusicEnrichmentService
    let artworkDerivativeStore: ArtworkDerivativeCacheStore
    let playlistArtworkPipeline: PlaylistArtworkPipeline

    @ObservationIgnored
    private weak var backgroundScheduler: BackgroundWorkScheduler?
    @ObservationIgnored
    private var backgroundOwner: BackgroundWorkOwner = .app

    /// `enrichmentStore` takes the place of plain files for a v2 library's
    /// songs; it gets the file store for everything else.
    init(paths: LibraryPaths, choices: ExternalPlaybackChoices = ExternalPlaybackChoices(),
         enrichmentStore: (MusicEnrichmentStore) -> any MusicEnrichmentStoring = { $0 }) {
        let storage = StorageLocations.scoped(to: paths)
        self.storageLocations = storage
        self.trackArtworkCache = TrackArtworkCache(storage: storage)
        self.headerColorExtractor = HeaderColorExtractor(storage: storage)
        self.coverDownloadService = CoverDownloadService()
        self.netEaseCoverService = NetEaseCoverService()
        self.qqMusicCoverService = QQMusicCoverService(cacheRootURL: storage.qqMusicCoverCacheURL)
        self.artistArtworkProviderCoordinator = ArtistArtworkProviderCoordinator(
            qqMusicCoverService: qqMusicCoverService
        )
        self.amllDBRawIndexCache = AMLLDBRawIndexCache(cacheDirectory: storage.amllDBCacheURL)
        self.amllDBService = AMLLDBService(cache: amllDBRawIndexCache)
        self.lyricsSearchCoordinator = LyricsSearchCoordinator(amlldbService: amllDBService)
        self.externalPlaybackMetadataStore = ExternalPlaybackMetadataStore(storage: storage, choices: choices)
        self.musicEnrichmentService = MusicEnrichmentService(
            store: enrichmentStore(MusicEnrichmentStore(rootURL: paths.musicEnrichmentRootURL, choices: choices.store))
        )
        self.artworkDerivativeStore = ArtworkDerivativeCacheStore(diskRootURL: storage.playlistArtworkDerivativesURL)
        self.playlistArtworkPipeline = PlaylistArtworkPipeline(derivativeStore: artworkDerivativeStore)
    }

    func close() async {
        motionArtworkFirstFrameCache.clearMemory()
        await musicEnrichmentService.close()
        amllDBService.close()
        amllDBRawIndexCache.close()
        await trackArtworkCache.clearMemory()
        headerColorExtractor.clearMemory()
        await artworkDerivativeStore.clearMemory()
        await playlistArtworkPipeline.clearMemory()
    }

    /// Connects the library's caches to the App scheduler, so prefetches run as
    /// upcoming work owned by this library session.
    func bindBackgroundWork(scheduler: BackgroundWorkScheduler, owner: BackgroundWorkOwner) {
        backgroundScheduler = scheduler
        backgroundOwner = owner
        amllDBRawIndexCache.bindBackgroundWork(scheduler: scheduler, owner: owner)
    }

    /// Runs a cover prefetch as upcoming work. Nil when the library is not
    /// bound to a scheduler yet, in which case the cover loads when it is shown.
    @discardableResult
    func submitArtworkPrefetch(
        domain: BackgroundWorkDomain,
        resources: BackgroundWorkResources = [.compute],
        operation: @escaping @Sendable (BackgroundWorkContext) async -> Void
    ) -> BackgroundTaskHandle? {
        guard let scheduler = backgroundScheduler else { return nil }
        return scheduler.submitWork(
            owner: backgroundOwner,
            domain: domain,
            priority: .upcoming,
            resources: resources,
            operation: operation
        )
    }
}
