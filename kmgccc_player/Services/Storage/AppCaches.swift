//
//  AppCaches.swift
//  kmgccc_player
//
//  Releases the caches held across the App. Knows every one of them; what
//  only concerns files is in `CacheManager`.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciLyrics
import MuciMetadata
import MuciPlayer
import MuciSkins
import MuciTheme
import QuartzCore

nonisolated enum AppCaches {
    @MainActor private static var routineTrimTask: Task<Void, Never>?

    @MainActor
    static func purgeRebuildableMemoryCaches(
        reason: String,
        cacheServices: LibraryCacheServices? = nil
    ) async {
        HomeArtworkMemoryStore.shared.clearMemory()
        HomePlaylistCardCoverStore.shared.clearMemory()
        HomePlaylistPreviewArtworkStore.shared.clearMemory()
        FastArtworkMemoryCache.shared.removeAll()
        await SkinRegistry.releaseCachedResources()
        BKThemeAssets.shared.purgeTransientCaches()

        await ArtworkAssetStore.shared.purgeHydratedImages()
        if let cacheServices {
            cacheServices.motionArtworkFirstFrameCache.clearMemory()
            await cacheServices.trackArtworkCache.clearMemory()
            cacheServices.headerColorExtractor.clearMemory()
            await cacheServices.artworkDerivativeStore.clearMemory()
            await cacheServices.playlistArtworkPipeline.clearMemory()
        }
        await ArtworkLoader.clearMemoryCache()
        ThemeStore.shared.clearArtworkColorCache()
        ProcessMemory.trim()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            ProcessMemory.trim()
        }

        Log.info(
            "[CacheManager] Purged rebuildable memory caches reason=\(reason)",
            category: .perf
        )
    }

    /// Releases memory owned by the currently visible artwork/skin surfaces.
    ///
    /// Skin transitions and window dismissal can leave several independently
    /// bounded image caches alive at the same time. These values are all
    /// rebuildable from disk or the current track and are safe to drop without
    /// touching library/page caches that would make the next navigation cold.
    @MainActor
    static func purgePresentationMemoryCaches(
        reason: String,
        cacheServices: LibraryCacheServices? = nil
    ) async {
        if !HomeWindowLayoutState.shared.isHomeMode {
            purgeHomePresentationMemoryCaches()
        }
        BKThemeAssets.shared.purgeTransientCaches()
        ArtAssetLoader.shared.purgeCache()
        await ArtworkAssetStore.shared.purgeHydratedImages()
        if let cacheServices {
            cacheServices.motionArtworkFirstFrameCache.clearMemory()
            await cacheServices.trackArtworkCache.clearMemory()
            await cacheServices.artworkDerivativeStore.clearMemory()
            await cacheServices.playlistArtworkPipeline.clearMemory()
        }
        await ArtworkLoader.clearMemoryCache()
        FastArtworkMemoryCache.shared.removeAll()
        await SkinRegistry.releaseCachedResources()
        ThemeStore.shared.clearArtworkColorCache()
        NativeLyricsSurfaceManager.shared.purgeInactiveRenderingResources()
        URLCache.shared.removeAllCachedResponses()
        CATransaction.begin()
        CATransaction.flush()
        CATransaction.commit()
        ProcessMemory.trim()

        // CoreAnimation and layer deallocations cascade across several runloop turns.
        // Multiple scheduled trim passes ensure that once the layers and textures are
        // truly released by the graphics server, the dirty pages are returned to the OS kernel.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            CATransaction.flush()
            ProcessMemory.trim()
            try? await Task.sleep(for: .milliseconds(200))
            CATransaction.flush()
            ProcessMemory.trim()
            try? await Task.sleep(for: .milliseconds(300))
            CATransaction.flush()
            ProcessMemory.trim()
        }

        Log.info(
            "[CacheManager] Purged presentation memory caches reason=\(reason)",
            category: .perf
        )
    }

    /// Runs while music plays, so it must not cost the visible surfaces a
    /// frame. Art BK keeps its own copies of the shared assets it displays,
    /// and those caches are bounded, so purging them here freed nothing and
    /// only made its next phase decode on the main thread.
    @MainActor
    static func trimRoutinePlaybackMemory() {
        guard routineTrimTask == nil else { return }
        routineTrimTask = Task { @MainActor in
            defer { routineTrimTask = nil }
            NativeLyricsSurfaceManager.shared.purgeInactiveRenderingResources()
            NativeLyricsSurfaceManager.shared.trimRoutineMemory()
            FastArtworkMemoryCache.shared.removeAll()
            DSPMeterBus.shared.clear()
            ArtistArtworkGenerator.clearMemory()

            if !HomeWindowLayoutState.shared.isHomeMode {
                HomeArtworkMemoryStore.shared.clearMemory()
                clearHomeHeroArtworkMemoryCaches()
                HomePlaylistCardCoverStore.shared.clearMemory()
                HomePlaylistPreviewArtworkStore.shared.clearMemory()
                HomeAmbientShapesBackground.purgeCaches()

                await CoverGradientBlurMemory.clear()
                await SkinRegistry.releaseInactiveCachedResources()
            }

            await ArtworkLoader.clearMemoryCache()
            await ArtworkAssetStore.shared.trimCachedImages()
            CATransaction.begin()
            CATransaction.flush()
            CATransaction.commit()
            await ProcessMemory.trimInBackground()
        }
    }

    @MainActor
    static func purgeHomePresentationMemoryCaches() {
        HomeArtworkMemoryStore.shared.clearMemory()
        clearHomeHeroArtworkMemoryCaches()
        HomePlaylistCardCoverStore.shared.clearMemory()
        HomePlaylistPreviewArtworkStore.shared.clearMemory()
        HomeAmbientShapesBackground.purgeCaches()
        Task {
            await CoverGradientBlurMemory.clear()
        }
    }

    /// Cleans one cache category of the open library. In-memory copies go
    /// first so no producer writes a stale entry back afterwards.
    @MainActor
    static func clear(_ category: StorageCategory, services: LibraryCacheServices) async {
        guard category.clearance == .cache else { return }
        let storage = services.storageLocations
        switch category {
        case .artworkCache:
            services.motionArtworkFirstFrameCache.clearMemory()
            await ArtworkAssetStore.shared.clearCache()
            await services.trackArtworkCache.clearMemory()
            await services.artworkDerivativeStore.clearAll()
            await services.playlistArtworkPipeline.clearMemory()
            await ArtworkLoader.clearMemoryCache()
            FastArtworkMemoryCache.shared.removeAll()
        case .onlineCache:
            await services.externalPlaybackMetadataStore.clearAutomaticCaches()
            try? await services.amllDBService.clearIndex()
            URLCache.shared.removeAllCachedResponses()
            try? await offMain { RemoteAudioFiles.shared.clearCache() }
        case .otherCache:
            ThemeStore.shared.clearArtworkColorCache()
            services.headerColorExtractor.clearMemory()
            await CacheManager.removeUnregisteredCacheItems(in: storage)
        default:
            break
        }
        await CacheManager.removeItems(
            LibraryCacheArea.areas(in: category)
                .filter(\.isRemovedWhole)
                .map { $0.url(in: storage) }
        )
        Log.info("[CacheManager] Cleaned category=\(category.rawValue)", category: .perf)
    }
}
