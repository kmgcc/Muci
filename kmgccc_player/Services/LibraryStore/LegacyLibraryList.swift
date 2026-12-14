//
//  LegacyLibraryList.swift
//  kmgccc_player
//
//  The libraries an App before 2.5 listed. Only read: they wait to be
//  migrated, and the list stays theirs.
//

import Foundation

nonisolated enum LegacyLibraryList {
    struct Item: Sendable, Equatable {
        let id: UUID
        let name: String
        let url: URL
        let bookmark: Data?
        /// `managed`, `referenced`, or a mode that is gone.
        let mode: String?
        let isActive: Bool
    }

    static var defaultURL: URL {
        #if DEBUG
        if let root = DebugLibraryIsolation.rootURL { return root.appendingPathComponent("LibraryRegistry.json") }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "kmgccc.player", isDirectory: true)
            .appendingPathComponent("LibraryRegistry.json")
    }

    /// Empty when there is no list or it cannot be read.
    static func load(_ url: URL = defaultURL) -> [Item] {
        struct File: Decodable {
            struct Library: Decodable {
                let id: UUID
                let displayName: String?
                let rootBookmarkData: Data?
                let lastKnownPath: String
                let modeProjection: String?
            }
            let libraries: [Library]
            let activeLibraryID: UUID?
        }
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.libraries.map {
            let url = URL(fileURLWithPath: $0.lastKnownPath, isDirectory: true)
            return Item(id: $0.id, name: $0.displayName ?? url.lastPathComponent, url: url, bookmark: $0.rootBookmarkData,
                        mode: $0.modeProjection, isActive: $0.id == file.activeLibraryID)
        }
    }
}
