//
//  PreferenceStatsService.swift
//  kmgccc_player
//
//  The statistics of songs in play: what shuffle weights and the like
//  button read. Each change goes to `write`, which applies it to the stored
//  value inside the library's transaction (design §9.4).
//

import Foundation
import MuciModels
import Observation

@MainActor
@Observable
public final class PreferenceStatsService {
    typealias Write = @MainActor (_ trackID: UUID, _ update: @escaping @Sendable (inout TrackPreferenceStats) -> Void) -> Void

    @ObservationIgnored private var statsCache: [UUID: TrackPreferenceStats] = [:]
    /// Views that show a like observe this; the counts of a play would
    /// redraw them for nothing.
    private var likesRevision = 0
    @ObservationIgnored private let write: Write?

    /// Without `write` the statistics stay in memory.
    init(write: Write? = nil) {
        self.write = write
    }

    // MARK: - Browsing-burst Detection

    /// Timestamps of recent skip settlements, used to detect rapid "browsing /
    /// finding a song" behavior so each individual skip carries less weight.
    @ObservationIgnored private var recentSkipTimestamps: [Date] = []

    /// Rolling window for browsing detection.
    private static let browsingWindowSeconds: TimeInterval = 25

    /// Number of skips within the window that flags a browsing burst.
    private static let browsingBurstThreshold: Int = 3

    /// Record a skip timestamp and report whether we are in a browsing burst.
    private func registerSkipAndDetectBrowsing(now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.browsingWindowSeconds)
        recentSkipTimestamps = recentSkipTimestamps.filter { $0 >= cutoff }
        recentSkipTimestamps.append(now)
        return recentSkipTimestamps.count >= Self.browsingBurstThreshold
    }

    // MARK: - Stats Access

    /// Get stats for a track (from cache or creates default).
    func getStats(for trackID: UUID) -> TrackPreferenceStats {
        if let cached = statsCache[trackID] {
            return cached
        }

        // Return default stats for new tracks.
        return TrackPreferenceStats()
    }

    /// The stats this session holds for a track, if any.
    func cachedStats(for trackID: UUID) -> TrackPreferenceStats? {
        statsCache[trackID]
    }

    /// The like this session holds for a track, if any; a view that reads it
    /// follows it.
    public func likeState(for trackID: UUID) -> ManualLikeState? {
        _ = likesRevision
        return statsCache[trackID]?.manualLikeState
    }

    // MARK: - Stats Updates

    @discardableResult
    func updateStats(for trackID: UUID, update: @escaping @Sendable (inout TrackPreferenceStats) -> Void) -> Bool {
        let originalStats = statsCache[trackID] ?? TrackPreferenceStats()
        var stats = originalStats
        update(&stats)
        guard stats != originalStats else { return false }
        keep(stats, for: trackID)
        write?(trackID, update)
        return true
    }

    /// Apply a playback session outcome to a track's stats.
    ///
    /// This is the single authoritative runtime mapping from playback outcome to stats:
    /// play counts, complete/skip/quick-skip counts, played seconds and timestamps
    /// all flow through this method.
    @discardableResult
    func applyPlaybackOutcome(trackID: UUID, outcome: PlaybackSessionOutcome) -> Bool {
        switch outcome {
        case .tooShort:
            return false
        default:
            break
        }

        let finalizedAt = Date()

        // Browsing-burst state is shared across tracks, so compute it before the
        // per-track update closure. Only actual skips participate.
        let isBrowsingBurst: Bool
        if case .skipped = outcome {
            isBrowsingBurst = registerSkipAndDetectBrowsing(now: finalizedAt)
        } else {
            isBrowsingBurst = false
        }

        return updateStats(for: trackID) { stats in
            stats.apply(outcome, at: finalizedAt, browsingBurst: isBrowsingBurst)
        }
    }

    /// Set manual like state for a track.
    public func setManualLikeState(trackID: UUID, state: ManualLikeState) {
        updateStats(for: trackID) { stats in
            stats.manualLikeState = state
        }
    }

    /// Takes the stored value as it is.
    func replaceStats(for trackID: UUID, with stats: TrackPreferenceStats) {
        keep(stats, for: trackID)
    }

    private func keep(_ stats: TrackPreferenceStats, for trackID: UUID) {
        let changesLike = statsCache[trackID]?.manualLikeState != stats.manualLikeState
        statsCache[trackID] = stats
        if changesLike { likesRevision &+= 1 }
    }
}

extension TrackPreferenceStats {
    /// The single mapping from a settled playback outcome to statistics:
    /// play counts, complete / skip / quick-skip counts, played seconds and
    /// timestamps. Pure, so it runs again on the stored value inside
    /// the transaction.
    nonisolated mutating func apply(_ outcome: PlaybackSessionOutcome, at finalizedAt: Date, browsingBurst: Bool) {
        switch outcome {
        case .completed(_, _, let playedSeconds):
            playCount += 1
            completePlayCount += 1
            totalPlayedSeconds += playedSeconds
            lastPlayedAt = finalizedAt
            lastCompletedAt = finalizedAt

        case .skipped(_, let progress, let playedSeconds, let allowsQuickSkip):
            // Every settled skip is at least a play.
            playCount += 1
            totalPlayedSeconds += playedSeconds
            lastPlayedAt = finalizedAt

            // Listened to most of the track before moving on: a normal play,
            // no skip / quick-skip penalty.
            guard progress < PlaybackSessionTracker.substantialPlayPercentage else { return }

            skipCount += 1
            lastSkippedAt = finalizedAt

            // Proportion-aware quick-skip detection (short songs are judged by
            // how much played, not a fixed second count).
            let isQuick = allowsQuickSkip && (
                progress < PlaybackSessionTracker.quickSkipPercentage ||
                (playedSeconds < PlaybackSessionTracker.quickSkipDuration &&
                 progress < PlaybackSessionTracker.quickSkipMaxProgress)
            )

            // Quick skips count as plain skips when browsing rapidly (likely
            // finding a song) or when the user liked the track.
            if isQuick && !browsingBurst && manualLikeState != .liked {
                quickSkipCount += 1
            }

        case .interrupted(_, _, let playedSeconds):
            // Interrupted plays count as plays but not skips.
            playCount += 1
            totalPlayedSeconds += playedSeconds
            lastPlayedAt = finalizedAt

        case .tooShort:
            break
        }
    }
}
