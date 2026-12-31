//
//  LegacyLibraryList.swift
//  kmgccc_player
//
//  The libraries an older Muci kept as JSON files. Only read: they wait to be upgraded,
//  and the list stays theirs.
//

import Foundation
import MuciLibraryStore
import MuciModels

/// A library in the old JSON format that is still where it was.
public nonisolated struct LegacyLibrary: Identifiable, Equatable, Sendable {
    /// Its own ID, which the upgraded library keeps; its path when it is too
    /// old to have one.
    public let id: String
    public let name: String
    public let root: URL
    public let mode: MusicLibraryMode?
    /// An upgrade that was begun and stopped.
    public var started: LibraryRegistryV2.StartedMigration?
    /// The library made from it is in the list.
    public var isMigrated = false
}

public nonisolated enum LegacyLibraryList {
    struct Item: Sendable, Equatable {
        let id: UUID
        let name: String
        let url: URL
        let bookmark: Data?
        /// `managed`, `referenced`, or a mode that is gone.
        let mode: String?
        let isActive: Bool
    }

    public static var defaultURL: URL {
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

    /// The old library in a folder, as the folder tells it.
    static func library(at root: URL) -> LegacyLibrary? {
        struct Manifest: Decodable {
            let libraryID: String?
            let displayName: String?
            let mode: String?
        }
        guard !LibraryManager.isInTrash(root), (try? LibraryFolder.inspect(root)) == .legacy else { return nil }
        let root = root.standardizedFileURL
        let manifest = (try? Data(contentsOf: root.appendingPathComponent("library.json"))).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
        return LegacyLibrary(id: manifest?.libraryID ?? root.path, name: manifest?.displayName ?? root.lastPathComponent, root: root,
                             mode: manifest?.mode.flatMap(MusicLibraryMode.init(rawValue:)))
    }

    /// Those in the list, the active one first, then those begun from
    /// elsewhere and those in a standard place.
    static func find(list: URL, roots: [URL], registry: LibraryRegistryV2) -> [LegacyLibrary] {
        let items = load(list)
        let listed = (items.filter(\.isActive) + items.filter { !$0.isActive }).compactMap { item in
            library(at: item.url)
                ?? item.bookmark.flatMap { try? SystemBookmarkResolver().resolve($0).url }.flatMap(library(at:))
        }
        let begun = registry.startedMigrations ?? []
        let others = (begun.map { URL(fileURLWithPath: $0.legacyPath, isDirectory: true) } + roots).compactMap(library(at:))
        var seen: Set<String> = []
        return (listed + others).filter { seen.insert($0.id.uppercased()).inserted }.map { described($0, by: registry) }
    }

    static func described(_ library: LegacyLibrary, by registry: LibraryRegistryV2) -> LegacyLibrary {
        var library = library
        library.isMigrated = registry.entries.contains { $0.id.caseInsensitiveCompare(library.id) == .orderedSame }
        library.started = registry.startedMigrations?.first {
            $0.legacyID.caseInsensitiveCompare(library.id) == .orderedSame && FileManager.default.fileExists(atPath: $0.migratingPath)
        }
        return library
    }
}
