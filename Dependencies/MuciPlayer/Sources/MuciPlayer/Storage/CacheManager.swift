//
//  CacheManager.swift
//  myPlayer2
//
//  Budgets and cleaning of the caches on disk.
//

import Foundation
import MuciFoundation
import MuciMetadata
import MuciTheme

nonisolated struct DiskCacheTrimResult: Sendable, Equatable {
    let removedFileCount: Int
    let removedBytes: Int64

    static let empty = DiskCacheTrimResult(removedFileCount: 0, removedBytes: 0)
}

/// Centralized quota policies for rebuildable on-disk caches.
nonisolated struct DiskCacheBudget: Sendable, Equatable {
    let maxBytes: Int64
    let targetFraction: Double
    let maxAge: TimeInterval?

    init(maxBytes: Int64, targetFraction: Double = 0.80, maxAge: TimeInterval? = nil) {
        self.maxBytes = maxBytes
        self.targetFraction = targetFraction
        self.maxAge = maxAge
    }

    /// Track artwork originals cache: 64 MB.
    /// Only inline artwork (without a file of its own) is cached here.
    static let trackOriginals = DiskCacheBudget(
        maxBytes: 64 * 1024 * 1024,
        targetFraction: 0.80,
        maxAge: 30 * 24 * 3600
    )

    /// Track playback derivatives: 160 MB.
    /// With compact encoding, this holds ~800-1200 tracks of full playback artwork.
    static let trackDerivatives = DiskCacheBudget(
        maxBytes: 160 * 1024 * 1024,
        targetFraction: 0.80,
        maxAge: 30 * 24 * 3600
    )

    /// Playlist row and header artwork derivatives: 96 MB.
    static let playlistDerivatives = DiskCacheBudget(
        maxBytes: 96 * 1024 * 1024,
        targetFraction: 0.80,
        maxAge: 30 * 24 * 3600
    )

    /// QQMusic candidate cover images: 64 MB.
    /// Automatic candidate images expire after 14 days or when the 64 MB ceiling is reached.
    static let qqMusicImages = DiskCacheBudget(
        maxBytes: 64 * 1024 * 1024,
        targetFraction: 0.75,
        maxAge: 14 * 24 * 3600
    )

    /// QQMusic candidate search metadata: 8 MB.
    static let qqMusicMetadata = DiskCacheBudget(
        maxBytes: 8 * 1024 * 1024,
        targetFraction: 0.75,
        maxAge: 7 * 24 * 3600
    )

    /// External playback downloaded artwork: 48 MB.
    static let externalPlaybackArtwork = DiskCacheBudget(
        maxBytes: 48 * 1024 * 1024,
        targetFraction: 0.80,
        maxAge: 14 * 24 * 3600
    )

    /// Header color analysis cache: 4 MB.
    static let headerColors = DiskCacheBudget(
        maxBytes: 4 * 1024 * 1024,
        targetFraction: 0.80,
        maxAge: 30 * 24 * 3600
    )
}

/// Bounds rebuildable disk caches without making the cache format aware of the
/// individual image or metadata producers.
nonisolated enum DiskCacheRetention {
    static func trim(
        at rootURL: URL,
        maxBytes: Int64,
        targetFraction: Double = 0.80,
        maxAge: TimeInterval? = nil,
        recursive: Bool = false,
        fileManager: FileManager = .default
    ) -> DiskCacheTrimResult {
        guard maxBytes > 0 else { return .empty }
        let urls: [URL]
        if recursive {
            guard let enumerator = fileManager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .contentModificationDateKey,
                    .fileSizeKey,
                ],
                options: [.skipsHiddenFiles]
            ) else {
                return .empty
            }
            urls = enumerator.compactMap { $0 as? URL }
        } else {
            guard let immediate = try? fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .contentModificationDateKey,
                    .fileSizeKey,
                ],
                options: [.skipsHiddenFiles]
            ) else {
                return .empty
            }
            urls = immediate
        }

        var records: [(url: URL, size: Int64, modified: Date)] = []
        records.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0
        var removedFileCount = 0
        var removedBytes: Int64 = 0

        let now = Date()
        let cutoffDate = maxAge.map { now.addingTimeInterval(-$0) }

        for url in urls {
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            ), values.isRegularFile == true else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast

            if let cutoff = cutoffDate, modified < cutoff {
                do {
                    try fileManager.removeItem(at: url)
                    removedFileCount += 1
                    removedBytes += size
                } catch {
                    continue
                }
                continue
            }

            totalBytes += size
            records.append((url: url, size: size, modified: modified))
        }

        guard totalBytes > maxBytes else {
            return DiskCacheTrimResult(
                removedFileCount: removedFileCount,
                removedBytes: removedBytes
            )
        }

        let clampedFraction = min(1, max(0, targetFraction))
        let targetBytes = Int64(Double(maxBytes) * clampedFraction)
        var currentBytes = totalBytes

        for record in records.sorted(by: { $0.modified < $1.modified })
        where currentBytes > targetBytes {
            do {
                try fileManager.removeItem(at: record.url)
                currentBytes -= record.size
                removedFileCount += 1
                removedBytes += record.size
            } catch {
                continue
            }
        }

        return DiskCacheTrimResult(
            removedFileCount: removedFileCount,
            removedBytes: removedBytes
        )
    }

    static func directorySize(
        at rootURL: URL,
        recursive: Bool = false,
        fileManager: FileManager = .default
    ) -> (bytes: Int64, fileCount: Int) {
        guard fileManager.fileExists(atPath: rootURL.path) else {
            return (0, 0)
        }
        var totalBytes: Int64 = 0
        var fileCount = 0

        if recursive {
            guard let enumerator = fileManager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return (0, 0)
            }
            for case let url as URL in enumerator {
                if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true {
                    totalBytes += Int64(values.fileSize ?? 0)
                    fileCount += 1
                }
            }
        } else {
            guard let items = try? fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return (0, 0)
            }
            for url in items {
                if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true {
                    totalBytes += Int64(values.fileSize ?? 0)
                    fileCount += 1
                }
            }
        }

        return (totalBytes, fileCount)
    }
}

public nonisolated enum CacheManager {
    /// Cleans every cache category of a library that is not open. External
    /// playback results stay, since only the open store knows which artwork
    /// the listener chose.
    public static func clearInactiveLibraryCaches(_ areas: LibraryFileAreas) async {
        await removeItems(LibraryCacheArea.allCases.filter(\.isRemovedWhole).map { $0.url(in: areas.caches) })
        await removeUnregisteredCacheItems(in: areas.caches)
    }

    /// Entries under `Cache/` that belong to no registered area, such as a
    /// directory an earlier version created.
    nonisolated static func unregisteredCacheItems(in storage: LibraryStorageLocations) -> [URL] {
        let areaPaths = LibraryCacheArea.allCases.map { $0.url(in: storage).standardizedFileURL.path }
        let fileManager = FileManager.default
        var result: [URL] = []
        var pending = [storage.cacheRootURL.standardizedFileURL]
        while let directory = pending.popLast() {
            guard let children = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { continue }
            for child in children {
                let path = child.standardizedFileURL.path
                if areaPaths.contains(path) { continue }
                if areaPaths.contains(where: { $0.hasPrefix(path + "/") }) {
                    pending.append(child)
                } else {
                    result.append(child)
                }
            }
        }
        return result
    }

    /// Enforces every registered budget.
    @discardableResult
    static func trimAllDiskCaches(
        storage: LibraryStorageLocations
    ) async -> DiskCacheTrimResult {
        let result = await Task.detached(priority: .utility) { () -> DiskCacheTrimResult in
            var removedFiles = 0
            var removedBytes: Int64 = 0
            for area in LibraryCacheArea.allCases {
                let areaURL = area.url(in: storage)
                for rule in area.trimRules {
                    let url = rule.relativePath.map {
                        areaURL.appendingPathComponent($0, isDirectory: true)
                    } ?? areaURL
                    let trimmed = DiskCacheRetention.trim(
                        at: url,
                        maxBytes: rule.budget.maxBytes,
                        targetFraction: rule.budget.targetFraction,
                        maxAge: rule.budget.maxAge,
                        recursive: rule.recursive
                    )
                    removedFiles += trimmed.removedFileCount
                    removedBytes += trimmed.removedBytes
                }
            }

            return DiskCacheTrimResult(removedFileCount: removedFiles, removedBytes: removedBytes)
        }.value

        if result.removedFileCount > 0 {
            Log.info(
                "[CacheManager] Disk maintenance removed \(result.removedFileCount) items, freed \(ByteCountFormatter.string(fromByteCount: result.removedBytes, countStyle: .file))",
                category: .perf
            )
        }
        return result
    }

    public static func removeUnregisteredCacheItems(in storage: LibraryStorageLocations) async {
        let items = await Task.detached(priority: .utility) {
            unregisteredCacheItems(in: storage)
        }.value
        await removeItems(items)
    }

    public static func removeItems(_ urls: [URL]) async {
        let paths = uniqueURLs(urls).map(\.path)
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            for path in paths where fileManager.fileExists(atPath: path) {
                try? fileManager.removeItem(atPath: path)
            }
        }.value
    }

    private static func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized.path).inserted {
                result.append(standardized)
            }
        }
        return result
    }
}
