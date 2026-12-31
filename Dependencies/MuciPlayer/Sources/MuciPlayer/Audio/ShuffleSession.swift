//
//  ShuffleSession.swift
//  myPlayer2
//

import Foundation
import MuciModels

/// Preference-aware sampling for the active playback context.
///
/// Stats are read on every call, so a finished play or a like made while
/// shuffling counts from the next batch on.
@MainActor
struct ShuffleSession {
    let preferenceStatsService: PreferenceStatsService

    /// Picks distinct songs in playing order. `recent` is ordered oldest first.
    func sample(from candidates: [Track], count: Int, recent: [Track]) -> [Track] {
        guard count > 0, !candidates.isEmpty else { return [] }
        let weights = ShuffleAffinity.weights(
            for: candidates.map {
                .init(stats: preferenceStatsService.getStats(for: $0.id), duration: $0.duration)
            },
            now: Date()
        )
        let recentKeys = recent.map(Self.spacingKey)
        var generator = SystemRandomNumberGenerator()
        return WeightedRandomSampler.sample(weights: weights, count: count, using: &generator) { index, picked in
            ShuffleAffinity.spacingFactor(
                for: Self.spacingKey(candidates[index]),
                after: recentKeys + picked.map { Self.spacingKey(candidates[$0]) }
            )
        }.map { candidates[$0] }
    }

    private static func spacingKey(_ track: Track) -> ShuffleAffinity.SpacingKey {
        .init(id: track.id, artist: track.artist, album: track.album)
    }
}
