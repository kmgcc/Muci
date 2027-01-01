//
//  StorageUsageScanner.swift
//  kmgccc_player
//
//  Measures what the App occupies on disk, grouped by `StorageCategory`.
//

import Foundation
import MuciLibraryStore

public nonisolated struct StorageUsageReport: Sendable, Equatable {
    var bytes: [StorageCategory: Int64] = [:]
    /// Free space on the volume that holds the library.
    public var volumeAvailableBytes: Int64?
    /// What the files in the library folder add up to, by their sizes.
    public var libraryLogicalBytes: Int64 = 0
    /// What they take on the disk.
    public var libraryAllocatedBytes: Int64 = 0

    public func bytes(for category: StorageCategory) -> Int64 { bytes[category] ?? 0 }

    public var totalBytes: Int64 { bytes.values.reduce(0, +) }

    public var cleanableBytes: Int64 {
        StorageCategory.cacheCategories.reduce(0) { $0 + bytes(for: $1) }
    }
}

/// Where a library keeps its files.
public nonisolated struct LibraryFileAreas: Sendable, Equatable {
    let library: URL
    /// Search index and other data made from the library.
    let derived: URL
    let caches: LibraryStorageLocations
    /// Size of the audio a library plays from its source folders.
    var externalAudioBytes: Int64 = 0
}

/// Size of a library that is not open.
public nonisolated struct InactiveLibraryUsage: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let displayName: String
    public let areas: LibraryFileAreas
    public let totalBytes: Int64
    public let cleanableBytes: Int64
}

public nonisolated enum StorageUsageScanner {
    /// Measures the open library, its external audio and the App's own data.
    public static func measure(_ areas: LibraryFileAreas) -> StorageUsageReport {
        var report = StorageUsageReport()
        report.bytes = measureCaches(areas.caches)
        let music = ["Media", "Downloads"].reduce(0) { $0 + allocatedSize(of: areas.library.appendingPathComponent($1, isDirectory: true)) }
        report.bytes[.music, default: 0] += music
        let backups = allocatedSize(of: areas.library.appendingPathComponent("Backups", isDirectory: true))
        report.bytes[.backups] = backups
        let library = LibraryStore.measure(areas.library)
        report.libraryLogicalBytes = library.logical
        report.libraryAllocatedBytes = library.allocated
        report.bytes[.libraryContent, default: 0] += max(0, library.allocated - music - backups)
        report.bytes[.indexes, default: 0] += allocatedSize(of: areas.derived)
        report.bytes[.externalMusic] = areas.externalAudioBytes
        // The songs playing now are in use: cleaning leaves them, and they grow as they arrive.
        report.bytes[.onlineCache, default: 0] += max(0, sizeOutsideLibraries(of: AppStorageLocations.networkCacheURL) - allocatedSize(of: RemoteAudioFiles.shared.arriving))
        report.bytes[.appData] = AppStorageLocations.appDataURLs.reduce(0) { $0 + sizeOutsideLibraries(of: $1) }
        report.volumeAvailableBytes = volumeAvailableBytes(at: areas.library)
        return report
    }

    public static func measureInactiveLibrary(id: UUID, displayName: String, _ areas: LibraryFileAreas) -> InactiveLibraryUsage {
        let caches = measureCaches(areas.caches)
        return InactiveLibraryUsage(
            id: id,
            displayName: displayName,
            areas: areas,
            totalBytes: allocatedSize(of: areas.library) + allocatedSize(of: areas.derived) + caches.values.reduce(0, +),
            cleanableBytes: StorageCategory.cacheCategories.reduce(0) { $0 + (caches[$1] ?? 0) }
        )
    }

    /// What lies beside the registered areas counts as other cache.
    static func measureCaches(_ storage: LibraryStorageLocations) -> [StorageCategory: Int64] {
        var bytes: [StorageCategory: Int64] = [:]
        for area in LibraryCacheArea.allCases { bytes[area.category, default: 0] += allocatedSize(of: area.url(in: storage)) }
        let all = allocatedSize(of: storage.cacheRootURL)
        bytes[.otherCache, default: 0] += max(0, all - bytes.values.reduce(0, +))
        bytes[.libraryContent, default: 0] += max(0, allocatedSize(of: storage.rootURL) - all)
        return bytes
    }

    /// Every library keeps its caches and derived data in one folder here;
    /// those count with their library.
    private static func sizeOutsideLibraries(of url: URL) -> Int64 {
        max(0, allocatedSize(of: url) - allocatedSize(of: url.appendingPathComponent(AppStorageLocations.librariesDirectoryName, isDirectory: true)))
    }

    static func allocatedSize(of url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: sizeKeys,
            options: []
        ) else {
            return regularFileSize(url) ?? 0
        }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            total += regularFileSize(child) ?? 0
        }
        return total
    }

    private static func volumeAvailableBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private static let sizeKeys: [URLResourceKey] = [
        .isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey,
    ]

    private static func regularFileSize(_ url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: Set(sizeKeys)),
              values.isRegularFile == true else { return nil }
        return Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
    }
}
