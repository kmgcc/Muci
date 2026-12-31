//
//  ShuffleAffinity.swift
//  myPlayer2
//
//  How likely each song is to be picked by preference shuffle.
//

import Foundation
import MuciModels

/// Turns aggregate playback stats into shuffle weights.
///
/// A song is judged against the other candidates, never against a fixed idea of
/// a "good" completion rate: people skip a lot while looking for something to
/// play, so an absolute threshold marks almost the whole library as disliked.
/// Two signals are combined on a log scale:
///   - listen-through: the share of the song usually heard, shrunk toward a
///     prior so a few plays cannot swing it
///   - demand: how much of it has been heard in total, with diminishing returns
public nonisolated enum ShuffleAffinity {
    public nonisolated struct Candidate: Sendable {
        public let stats: TrackPreferenceStats
        public let duration: Double

        public init(stats: TrackPreferenceStats, duration: Double) {
            self.stats = stats
            self.duration = duration
        }
    }

    static let listenThroughWeight = 0.5
    static let demandWeight = 1.2
    /// Listen-through assumed before there is evidence, and the plays it is worth.
    static let priorListenThrough = 0.45
    static let priorPlays = 4.0
    /// Plays after which a song's own history counts for half of its score.
    static let confidencePlays = 2.0
    /// Head start for songs with little history, fading as evidence arrives.
    static let discoveryBonus = 0.5
    static let likedBonus = 0.5
    /// Scores stay within ±limit, so weights span exp(-2)...exp(2).
    static let scoreLimit = 2.0
    /// Explicitly disliked songs sit well below anything inferred from skips.
    static let dislikedScore = -4.0
    /// A song just heard starts at half weight and recovers within hours.
    static let recentPlayFactor = 0.5
    static let recentPlayHours = 3.0

    static func weights(for candidates: [Candidate], now: Date) -> [Double] {
        let average = averageScore(of: candidates)
        return candidates.map { weight(of: $0, average: average, now: now) }
    }

    /// The mean score of the played songs among `candidates`.
    public static func averageScore(of candidates: [Candidate]) -> Double {
        let scores = candidates.filter { $0.stats.playCount > 0 }.map(score)
        return scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count)
    }

    public static func weight(of candidate: Candidate, average: Double, now: Date) -> Double {
        let stats = candidate.stats
        guard stats.manualLikeState != .disliked else { return exp(dislikedScore) }

        let plays = Double(max(stats.playCount, 0))
        let confidence = plays / (plays + confidencePlays)
        var relative = (score(candidate) - average) * confidence + discoveryBonus * (1 - confidence)
        if stats.manualLikeState == .liked { relative += likedBonus }
        let weight = exp(min(scoreLimit, max(-scoreLimit, relative)))

        guard let lastPlayedAt = stats.lastPlayedAt else { return weight }
        let hours = max(0, now.timeIntervalSince(lastPlayedAt) / 3600)
        return weight * (1 - (1 - recentPlayFactor) * exp(-hours / recentPlayHours))
    }

    /// Chance of keeping a drawn song next to the ones around it, so the same
    /// song, artist or album does not cluster. `recent` is ordered oldest first.
    static func spacingFactor(for track: SpacingKey, after recent: [SpacingKey]) -> Double {
        var factor = 1.0
        if let index = recent.lastIndex(where: { $0.id == track.id }) {
            let distance = recent.count - index
            if distance <= 5 { factor *= 0.2 } else if distance <= 10 { factor *= 0.6 }
        }
        let neighbors = recent.suffix(2)
        if !track.artist.isEmpty, neighbors.contains(where: { $0.artist == track.artist }) { factor *= 0.7 }
        if !track.album.isEmpty, neighbors.contains(where: { $0.album == track.album }) { factor *= 0.8 }
        return factor
    }

    nonisolated struct SpacingKey: Sendable {
        let id: UUID
        let artist: String
        let album: String
    }

    private static func score(_ candidate: Candidate) -> Double {
        let plays = Double(max(candidate.stats.playCount, 0))
        let heard = songsHeard(candidate)
        let listenThrough = (heard + priorPlays * priorListenThrough) / (plays + priorPlays)
        // Repeated seeking can log slightly more than one full song per play.
        let bounded = min(0.98, max(0.02, listenThrough))
        return listenThroughWeight * log(bounded / (1 - bounded)) + demandWeight * log1p(heard)
    }

    /// Total listening expressed in whole songs, at most one per play.
    private static func songsHeard(_ candidate: Candidate) -> Double {
        let plays = Double(max(candidate.stats.playCount, 0))
        let heard = candidate.duration > 0
            ? candidate.stats.totalPlayedSeconds / candidate.duration
            : Double(candidate.stats.completePlayCount)
        return heard.isFinite ? min(plays, max(0, heard)) : 0
    }
}
