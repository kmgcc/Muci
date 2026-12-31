import Foundation
import MuciBackgroundWork
import MuciLyrics
import MuciMetadata
import Observation

@Observable
@MainActor
public final class LibraryCacheServices {
    static let preview = LibraryCacheServices(
        paths: LibraryPaths(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("kmgccc-player-preview-library", isDirectory: true)
        )
    )

    public nonisolated let storageLocations: LibraryStorageLocations
    public let trackArtworkCache: TrackArtworkCache
    public nonisolated let motionArtworkFirstFrameCache = MotionArtworkFirstFrameCache()
    public let headerColorExtractor: HeaderColorExtractor
    /// Shared provider services used by both the interactive cover editor and
    /// App-owned automation artwork search.
    public let coverDownloadService: CoverDownloadService
    public let netEaseCoverService: NetEaseCoverService
    public let qqMusicCoverService: QQMusicCoverService
    public let artistArtworkProviderCoordinator: ArtistArtworkProviderCoordinator
    public let amllDBRawIndexCache: AMLLDBRawIndexCache
    public let amllDBService: AMLLDBService
    public let lyricsSearchCoordinator: LyricsSearchCoordinator
    public let externalPlaybackMetadataStore: ExternalPlaybackMetadataStore
    public let musicEnrichmentService: MusicEnrichmentService
    public let artworkDerivativeStore: ArtworkDerivativeCacheStore
    public let playlistArtworkPipeline: PlaylistArtworkPipeline

    /// `enrichmentStore` takes the place of plain files for a library's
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
        amllDBRawIndexCache.bindBackgroundWork(scheduler: scheduler, owner: owner)
    }
}
