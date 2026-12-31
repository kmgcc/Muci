//
//  LibraryManager+Legacy.swift
//  kmgccc_player
//
//  What upgrading an old library asks of the list (design §14, §16).
//

import Foundation
import MuciFoundation
import MuciLibraryStore

extension LibraryManager {
    /// Lists the old libraries again; part of every change to the list.
    public func findLegacyLibraries() async {
        let (list, roots, registry) = (legacyRegistryURL, defaultRoots, registry)
        let found = await Self.offMainValue { LegacyLibraryList.find(list: list, roots: roots, registry: registry) }
        if legacyLibraries != found { legacyLibraries = found }
    }

    /// The old library of a folder: one holding it, or the unfinished result
    /// of its upgrade.
    public func legacyLibrary(at url: URL) async -> LegacyLibrary? {
        let registry = registry
        return await Self.offMainValue {
            let path = url.standardizedFileURL.path
            let begun = registry.startedMigrations?.first { $0.migratingPath == path }
            let root = begun.map { URL(fileURLWithPath: $0.legacyPath, isDirectory: true) } ?? url
            return LegacyLibraryList.library(at: root).map { LegacyLibraryList.described($0, by: registry) }
        }
    }

    /// Where an upgraded library goes: beside the old one unless the user
    /// chose another folder, under a name nothing has yet.
    func planMigration(of library: LegacyLibrary, in parent: URL) async -> LibraryRegistryV2.StartedMigration {
        await Self.offMainValue {
            let base = LibraryPaths.newLibraryDirectoryName(for: library.name)
            var name = base, number = 1
            func path(_ name: String) -> String { parent.appendingPathComponent(name, isDirectory: true).standardizedFileURL.path }
            func migrating(_ name: String) -> String { path(name) + Self.migratingSuffix }
            while [path(name), migrating(name)].contains(where: FileManager.default.fileExists(atPath:)) {
                number += 1
                name = "\(base) \(number)"
            }
            return .init(legacyID: library.id, legacyPath: library.root.path, migratingPath: migrating(name), finalPath: path(name))
        }
    }

    nonisolated static let migratingSuffix = ".muci-migrating"

    /// Remembered before the first file is written, so that a stopped
    /// upgrade is found again.
    func beginMigration(_ migration: LibraryRegistryV2.StartedMigration) async throws {
        try await exclusively { [self] in
            try await save { registry in
                var begun = registry.startedMigrations ?? []
                begun.removeAll { $0.legacyID == migration.legacyID }
                registry.startedMigrations = begun + [migration]
            }
        }
    }

    /// Deletes what an upgrade wrote so far. The old library is not touched.
    func discardMigration(_ migration: LibraryRegistryV2.StartedMigration) async throws {
        try await exclusively { [self] in
            try await offMain {
                guard migration.migratingPath.hasSuffix(Self.migratingSuffix), FileManager.default.fileExists(atPath: migration.migratingPath) else { return }
                try FileManager.default.removeItem(atPath: migration.migratingPath)
            }
            try await save { registry in
                registry.startedMigrations?.removeAll { $0.legacyID == migration.legacyID }
                if registry.pendingMigration?.legacyID == migration.legacyID
                    || registry.pendingMigration?.migratingPath == migration.migratingPath {
                    registry.pendingMigration = nil
                }
            }
        }
    }

    /// The finished library takes its name and its place in the list, and
    /// opens. An enabled library that does not open is in the list like any
    /// other, with the reason on the window. False when the old one changed meanwhile: run it again.
    func finishMigration(_ migration: LibraryRegistryV2.StartedMigration) async throws -> Bool {
        try await exclusively { [self] in
            let url = registryURL
            let isEnabled = try await offMain {
                try MigrationCommit.enable(
                    registryURL: url, legacyRoot: URL(fileURLWithPath: migration.legacyPath, isDirectory: true), legacyID: migration.legacyID,
                    migrating: URL(fileURLWithPath: migration.migratingPath, isDirectory: true), final: URL(fileURLWithPath: migration.finalPath, isDirectory: true))
            }
            guard isEnabled else { return false }
            try await loadRegistry()
            await choices.reload()
            do {
                try await performOpen(at: URL(fileURLWithPath: migration.finalPath, isDirectory: true), expecting: nil)
            } catch {
                Log.error("[LibraryManager] upgraded library not opened: \(error)", category: .library)
                onProblem?(error as? LibraryManagerError ?? .unreadable)
            }
            return true
        }
    }

    /// Puts an old library that was upgraded into the Trash.
    public func removeLegacyLibrary(_ library: LegacyLibrary) async throws {
        try await exclusively { [self] in
            do {
                try await offMain {
                    guard !Self.holdsSources(library.root) else { throw LibraryManagerError.holdsMusic }
                    try LibraryLease.holdLegacy(libraryRoot: library.root)?.release()
                }
                try await recycle(library.root)
            } catch LibraryLeaseError.inUse {
                throw LibraryManagerError.inUse
            } catch let error as LibraryManagerError {
                throw error
            } catch {
                throw LibraryManagerError.notRecycled(error.localizedDescription)
            }
            await findLegacyLibraries()
        }
    }

    /// A music folder inside the old library is still played from there.
    nonisolated private static func holdsSources(_ root: URL) -> Bool {
        struct Source: Decodable { let lastKnownPath: String? }
        let folder = root.appendingPathComponent("Sources", isDirectory: true)
        let path = root.resolvingSymlinksInPath().path + "/"
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).contains { source in
            guard let data = try? Data(contentsOf: source.appendingPathComponent("source.json")),
                  let place = (try? JSONDecoder().decode(Source.self, from: data))?.lastKnownPath else { return false }
            return (URL(fileURLWithPath: place).resolvingSymlinksInPath().path + "/").hasPrefix(path)
        }
    }
}
