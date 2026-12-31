//
//  LibraryDerivedData.swift
//  kmgccc_player
//
//  What can be made again from a library lives outside it (design §2.2):
//  ~/Library/Application Support/<bundle>/Libraries/<library>/<instance>/.
//  A library copied or restored gets another instance, so it never reads
//  an index that belongs to the original.
//

import Foundation
import MuciLibraryStore

public nonisolated enum LibraryDerivedData {
    public static func root(libraryID: String, instanceID: String) -> URL {
        root(libraryID: libraryID).appendingPathComponent(instanceID, isDirectory: true)
    }

    /// Of every instance of a library.
    static func root(libraryID: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "kmgccc.player", isDirectory: true)
            .appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(libraryID, isDirectory: true)
    }

    /// Creates the folder, left out of Time Machine.
    static func prepare(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    static func searchIndexURL(in root: URL) -> URL { root.appendingPathComponent("Search.sqlite") }
}

extension LibraryRegistryV2.Entry {
    /// Where this library's files are, whether or not it is open.
    public nonisolated var fileAreas: LibraryFileAreas {
        LibraryFileAreas(
            library: rootURL, derived: LibraryDerivedData.root(libraryID: id, instanceID: instanceID),
            caches: StorageLocations.scoped(to: LibraryPaths(rootURL: StorePlaybackStack.cacheRoot(instanceID: instanceID))))
    }
}
