//
//  StorageUsageModel.swift
//  kmgccc_player
//
//  State behind the Storage settings page: measurement and cleaning.
//

import Foundation
import MuciLibraryStore
import MuciPlayer
import Observation

@Observable
@MainActor
final class StorageUsageModel {
    private(set) var report: StorageUsageReport?
    private(set) var activeLibraryName: String?
    private(set) var otherLibraries: [InactiveLibraryUsage] = []
    private(set) var isMeasuring = false
    private(set) var busyCategories: Set<StorageCategory> = []
    private(set) var busyLibraryIDs: Set<UUID> = []

    /// Measures the open library, its external audio, the App's own data and
    /// every other registered library whose folder is reachable.
    func refresh(areas: LibraryFileAreas, libraries: [LibraryManager.Entry], openLibraryID: UUID) async {
        guard !isMeasuring else { return }
        isMeasuring = true
        defer { isMeasuring = false }
        activeLibraryName = libraries.first { $0.uuid == openLibraryID }?.displayName
        let others = libraries.filter { $0.uuid != openLibraryID }
        let result = await Task.detached(priority: .utility) {
            let report = StorageUsageScanner.measure(areas)
            let fileManager = FileManager.default
            let usages = others.compactMap { library -> InactiveLibraryUsage? in
                guard let id = library.uuid, fileManager.fileExists(atPath: library.path) else { return nil }
                return StorageUsageScanner.measureInactiveLibrary(id: id, displayName: library.displayName, library.fileAreas)
            }
            return (report, usages)
        }.value
        report = result.0
        otherLibraries = result.1
    }

    func clear(_ categories: [StorageCategory], services: LibraryCacheServices) async {
        let pending = categories.filter { !busyCategories.contains($0) }
        guard !pending.isEmpty else { return }
        busyCategories.formUnion(pending)
        defer { busyCategories.subtract(pending) }
        for category in pending {
            await AppCaches.clear(category, services: services)
        }
    }

    func clearCaches(of library: InactiveLibraryUsage) async {
        guard busyLibraryIDs.insert(library.id).inserted else { return }
        defer { busyLibraryIDs.remove(library.id) }
        await CacheManager.clearInactiveLibraryCaches(library.areas)
    }
}
