//
//  ShuffleSession.swift
//  myPlayer2
//

import Foundation

/// Preference-aware sampling for the active playback context.
@MainActor
final class ShuffleSession {
    private let preferenceStatsService: PreferenceStatsService
    private var baseWeights: [UUID: Double] = [:]

    private static let explorationProbability = 0.2
    private static let rediscoveryBoostCount = 3
    private static let rediscoveryEligibilityThreshold = 0.5
    private static let rediscoveryRecentExclusion = 10

    init(preferenceStatsService: PreferenceStatsService) {
        self.preferenceStatsService = preferenceStatsService
    }

    func updateWeight(for trackID: UUID, weight: Double) {
        baseWeights[trackID] = weight
    }

    func reset() {
        baseWeights.removeAll()
    }

    func sample(from candidates: [Track], count: Int, recent: [Track]) -> [Track] {
        guard count > 0, !candidates.isEmpty else { return [] }
        let tracksByID = Dictionary(candidates.map { ($0.id, $0) }) { first, _ in first }
        let recentTracksByID = Dictionary(recent.map { ($0.id, $0) }) { _, last in last }
        let recentIDs = recent.map(\.id)
        let now = Date()
        var adjustedWeights: [UUID: Double] = [:]

        for track in candidates {
            let stats = preferenceStatsService.getStats(for: track.id)
            let baseWeight = baseWeights[track.id] ?? PreferenceScorerV2.calculateScore(
                stats: stats,
                duration: track.duration,
                manualLikeState: stats.manualLikeState
            ).baseWeight
            baseWeights[track.id] = baseWeight
            let runtimeWeight = PreferenceScorerV2.applyRuntimePenalties(
                baseWeight: baseWeight,
                track: track,
                recentHistory: recentIDs,
                tracks: recentTracksByID
            )
            adjustedWeights[track.id] = runtimeWeight * PreferenceScorerV2.freshnessMultiplier(
                stats: stats,
                duration: track.duration,
                now: now
            )
        }

        if Double.random(in: 0..<1) < Self.explorationProbability {
            applyRediscoveryBoost(to: &adjustedWeights, tracksByID: tracksByID, recentIDs: recentIDs, now: now)
        }
        return WeightedRandomSampler.sampleMultiple(
            from: candidates.map(\.id), weights: adjustedWeights, count: count
        ).compactMap { tracksByID[$0] }
    }

    /// Amplify the most rediscovery-eligible candidates (low exposure / long
    /// unplayed, not recently played, not disliked / frequently quick-skipped).
    private func applyRediscoveryBoost(to weights: inout [UUID: Double], tracksByID: [UUID: Track], recentIDs: [UUID], now: Date) {
        let recentSet = Set(recentIDs.suffix(Self.rediscoveryRecentExclusion))

        let eligible: [(id: UUID, score: Double)] = weights.keys.compactMap { id in
            guard !recentSet.contains(id), let track = tracksByID[id] else { return nil }
            let score = PreferenceScorerV2.rediscoveryEligibility(
                stats: preferenceStatsService.getStats(for: id),
                duration: track.duration,
                now: now
            )
            return score >= Self.rediscoveryEligibilityThreshold ? (id, score) : nil
        }

        guard !eligible.isEmpty else { return }

        let boostRange = PreferenceAlgorithmV2.rediscoveryMaxBoost - 1.0
        for entry in eligible.sorted(by: { $0.score > $1.score }).prefix(Self.rediscoveryBoostCount) {
            let factor = 1.0 + boostRange * entry.score
            weights[entry.id, default: 1.0] *= factor
        }
    }
}
