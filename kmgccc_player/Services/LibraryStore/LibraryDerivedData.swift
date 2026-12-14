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

nonisolated enum LibraryDerivedData {
    static func root(libraryID: String, instanceID: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "kmgccc.player", isDirectory: true)
            .appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(libraryID, isDirectory: true)
            .appendingPathComponent(instanceID, isDirectory: true)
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
