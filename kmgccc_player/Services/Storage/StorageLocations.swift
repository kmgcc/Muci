//
//  StorageLocations.swift
//  myPlayer2
//
//  Central paths for app-managed storage and cache locations.
//

import Foundation

/// The caches of one library, in its own folder outside the library.
nonisolated struct LibraryStorageLocations: Sendable, Equatable {
    let paths: LibraryPaths

    var rootURL: URL { paths.rootURL }
    var cacheRootURL: URL { paths.cacheRootURL }

    private func cache(_ area: String, _ name: String? = nil) -> URL {
        let url = cacheRootURL.appendingPathComponent(area, isDirectory: true)
        return name.map { url.appendingPathComponent($0, isDirectory: true) } ?? url
    }

    var playlistArtworkDerivativesURL: URL { cache("Artwork", "PlaylistDerivatives") }
    var trackArtworkOriginalsURL: URL { cache("Artwork", "Tracks") }
    var trackArtworkDerivativesURL: URL { cache("Artwork", "Derivatives") }
    var qqMusicCoverCacheURL: URL { cache("Artwork", "QQMusic") }
    var externalPlaybackMetadataURL: URL { cache("ExternalPlayback") }
    var externalPlaybackArtworkURL: URL { cache("ExternalPlayback", "Artwork") }
    var externalPlaybackLyricsURL: URL { cache("ExternalPlayback", "Lyrics") }
    var lyricsCacheRootURL: URL { cache("Lyrics") }
    var amllDBCacheURL: URL { cache("Lyrics", "AMLLDB") }
    var colorsCacheURL: URL { cache("Colors") }
    var headerColorCacheURL: URL { cache("Colors", "Header") }
}

nonisolated enum StorageLocations {
    static func scoped(to paths: LibraryPaths) -> LibraryStorageLocations {
        LibraryStorageLocations(paths: paths)
    }

    static var bundleCachesURL: URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent(Bundle.main.bundleIdentifier ?? "kmgccc.player", isDirectory: true)
    }

    static var httpStoragesRootURL: URL {
        let root = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library", isDirectory: true)
        return root.appendingPathComponent("HTTPStorages", isDirectory: true)
    }
}
