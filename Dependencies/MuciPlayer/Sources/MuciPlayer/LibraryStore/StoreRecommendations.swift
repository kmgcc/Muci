//
//  StoreRecommendations.swift
//  kmgccc_player
//
//  What shuffle goes on with once the played list runs out: a random part
//  of the library, drawn anew each time some of it was taken. The queue
//  weighs it by preference; the whole library is never loaded for it.
//

import Foundation
import MuciModels

@MainActor
final class StoreRecommendations {
    nonisolated static let size = 400

    private(set) var tracks: [Track] = []
    var load: (() async -> [Track]?)?
    /// Songs arrived where there were none.
    var onAvailable: (() -> Void)?
    private var task: Task<Void, Never>?

    /// The songs drawn last; the next ones are being read when it returns.
    func take() -> [Track] {
        refresh()
        return tracks
    }

    func refresh() {
        guard task == nil, let load else { return }
        task = Task { [weak self] in
            let found = await load()
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            guard let found else { return }
            let wasEmpty = self.tracks.isEmpty
            self.tracks = found
            if wasEmpty, !found.isEmpty { self.onAvailable?() }
        }
    }

    func remove(_ ids: Set<UUID>) {
        tracks.removeAll { ids.contains($0.id) }
    }

    func close() {
        task?.cancel()
        task = nil
        load = nil
        tracks = []
    }
}
