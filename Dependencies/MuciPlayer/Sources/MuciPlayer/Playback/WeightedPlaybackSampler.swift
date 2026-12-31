//
//  WeightedPlaybackSampler.swift
//  myPlayer2
//
//  Preference-aware track selection for playback commands.
//

import Foundation
import MuciModels

/// Chooses the opening track of a random playback request, with the same
/// weighting `ShuffleSession` uses for the songs that follow.
@MainActor
struct WeightedPlaybackSampler {
    static func playableUniqueTracks(from tracks: [Track]) -> [Track] {
        var seenIDs = Set<UUID>()
        return tracks.filter { track in
            guard !seenIDs.contains(track.id) else { return false }
            seenIDs.insert(track.id)
            return track.availability != .missing
        }
    }

    static func pick(
        from tracks: [Track],
        preferenceStatsService: PreferenceStatsService
    ) -> Track? {
        ShuffleSession(preferenceStatsService: preferenceStatsService)
            .sample(from: playableUniqueTracks(from: tracks), count: 1, recent: [])
            .first
    }
}
