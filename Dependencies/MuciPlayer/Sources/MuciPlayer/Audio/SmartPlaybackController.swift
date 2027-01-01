//
//  SmartPlaybackController.swift
//  myPlayer2
//
//  Smart Shuffle - Playback Controller
//  Integrates shuffle session, playback tracking, and preference stats.
//  Manages the lifecycle of a playback session with smart shuffle behavior.
//

import AppKit
import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels
import PluginKit

/// Controller that manages smart playback with preference-based shuffle.
/// Coordinates between the shuffle session, playback tracking, and stats persistence.
@MainActor
final class SmartPlaybackController {

    // MARK: - Components

    private let playbackHistoryStore: PlaybackHistoryStore
    private let preferenceStatsService: PreferenceStatsService

    private let shuffleSession: ShuffleSession
    private let recommendationTracks: () -> [Track]

    /// Current playback session tracker.
    private var currentSessionTracker: PlaybackSessionTracker?
    /// How the current song came to play, taken when it started.
    private var currentSessionDetails = PlaybackEventDetails()

    /// Callbacks for playback control.
    var onPlayTrack: ((Track, Bool) -> Void)?
    var onQueueChanged: (() -> Void)?
    var onTrackChanged: ((Track?) -> Void)?

    /// Whether shuffle mode is enabled.
    private(set) var isShuffleEnabled: Bool = false

    private struct QueueEntry {
        var track: Track
        var placement: PlaybackQueueSnapshot.Placement = .context
    }

    /// The ordered collection used when starting or returning to sequence mode.
    private var sourceTracks: [Track] = []
    private var source: LibraryQueueSource?
    /// Shuffle draws from `sourceTracks` alone.
    private var staysInCollection = false
    /// Rounds already played when a song joined the list, so that it does
    /// not catch up on them.
    private var missedRounds: [UUID: Int] = [:]
    private var queue: [QueueEntry] = [] {
        didSet {
            queueTracks = queue.map(\.track)
            onQueueChanged?()
        }
    }
    private var queueTracks: [Track] = []
    private var currentIndex: Int? {
        didSet {
            if oldValue != currentIndex { onQueueChanged?() }
        }
    }
    private var recentTracks: [Track] = []
    private var unavailableTrackIDs: Set<UUID> = []
    /// Songs whose server let them down, passed over for a while.
    private var restingTracks: [UUID: ContinuousClock.Instant] = [:]
    private static let restTime: Duration = .seconds(60)
    /// Whether all a song could be played from is out of reach now.
    var isAway: (Track) -> Bool = { _ in false }
    /// Songs the queue went past because they are out of reach.
    var onPassedOver: (([Track]) -> Void)?
    private var removedTrackIDs: Set<UUID> = []
    private var shouldSampleContext = false
    private var continuationSuppressed = false
    private var recommendationTask: Task<Void, Never>?
    private static let recommendationLookahead = 20
    private static let recommendationRefillThreshold = 15

    /// The durable history write stays out
    /// of the track-switch frame while retaining every event in order.
    private var pendingHistoryRecords: [PlaybackHistoryEntry] = []
    private var historyWriteTask: Task<Void, Never>?

    init(
        playbackHistoryStore: PlaybackHistoryStore,
        preferenceStatsService: PreferenceStatsService,
        recommendationTracks: @escaping () -> [Track] = { [] }
    ) {
        self.playbackHistoryStore = playbackHistoryStore
        self.preferenceStatsService = preferenceStatsService
        self.recommendationTracks = recommendationTracks
        self.shuffleSession = ShuffleSession(preferenceStatsService: preferenceStatsService)
        setupNotifications()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Setup

    private func setupNotifications() {
        // Listen for app termination to save pending stats.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    // MARK: - Session Management

    func startPlayback(
        tracks: [Track],
        startingAt index: Int,
        shuffle: Bool,
        source: LibraryQueueSource? = nil,
        startReason: PlaybackSessionStartReason = .chosen,
        restoring snapshot: PlaybackQueueSnapshot? = nil
    ) {
        guard tracks.indices.contains(index) else { return }
        let selected = tracks[index]
        finalizeCurrentPlaybackSession(reason: .userJumpToTrack)

        resetQueue()
        isShuffleEnabled = shuffle
        if let snapshot, restoreQueue(snapshot, from: tracks, selected: selected) {
            isShuffleEnabled = snapshot.isShuffle
            setShuffle(shuffle)
        } else {
            sourceTracks = tracks
            self.source = source
            // A lone song is a starting point, not a list to stay in.
            staysInCollection = source.map { !$0.continuesInLibrary } ?? (tracks.count > 1 && startReason != .restored)
            queue = shuffle ? [QueueEntry(track: selected)] : tracks.map { QueueEntry(track: $0) }
            currentIndex = shuffle ? 0 : index
            shouldSampleContext = shuffle
        }

        startTrackSession(track: selected, reason: startReason)
        onPlayTrack?(selected, false)
        scheduleUpcomingTracks()
    }

    private func restoreQueue(_ snapshot: PlaybackQueueSnapshot, from tracks: [Track], selected: Track) -> Bool {
        guard snapshot.entries.indices.contains(snapshot.currentIndex),
              snapshot.entries[snapshot.currentIndex].trackID == selected.id else { return false }

        let tracksByID = Dictionary(tracks.map { ($0.id, $0) }) { first, _ in first }
        let restored = snapshot.entries.enumerated().compactMap { index, entry -> (Int, QueueEntry)? in
            guard let track = tracksByID[entry.trackID] else { return nil }
            return (index, QueueEntry(track: track, placement: entry.placement))
        }
        guard let restoredIndex = restored.firstIndex(where: { $0.0 == snapshot.currentIndex }) else { return false }

        sourceTracks = snapshot.sourceTrackIDs.compactMap { tracksByID[$0] }
        queue = restored.map { $0.1 }
        currentIndex = restoredIndex
        recentTracks = Array(queueTracks.prefix(restoredIndex).suffix(10))
        removedTrackIDs = snapshot.removedTrackIDs
        continuationSuppressed = snapshot.continuationSuppressed == true
        source = snapshot.queueSource.map(LibraryQueueSource.librarySelection)
        staysInCollection = snapshot.staysInCollection == true
        return true
    }

    /// An explicit queue edit supplies the visible order, including in shuffle mode.
    func updateQueue(tracks: [Track], excludingFromRecommendations excludedIDs: Set<UUID> = []) {
        let previousCurrent = currentTrack
        let previousOccurrence = currentIndex.map { index in
            queue[..<index].count { $0.track.id == previousCurrent?.id }
        } ?? 0
        let matchingIndices = tracks.indices.filter { tracks[$0].id == previousCurrent?.id }
        let retainedIndex = matchingIndices.dropFirst(previousOccurrence).first ?? matchingIndices.first

        if retainedIndex == nil, previousCurrent != nil {
            finalizeCurrentPlaybackSession(reason: .userJumpWithinQueue)
        }
        let listed = Dictionary(tracks.map { ($0.id, $0) }) { first, _ in first }
        if isShuffleEnabled, staysInCollection, sourceTracks.contains(where: { listed[$0.id] != nil }) {
            // The visible queue is a part of the list; shuffle still draws
            // from all of it.
            sourceTracks = sourceTracks.map { listed[$0.id] ?? $0 }
        } else {
            sourceTracks = tracks
        }
        removedTrackIDs.formUnion(excludedIDs)
        removedTrackIDs.subtract(tracks.map(\.id))
        shouldSampleContext = false
        continuationSuppressed = false
        missedRounds = [:]
        queue = tracks.map { QueueEntry(track: $0, placement: .manual) }
        currentIndex = retainedIndex

        if retainedIndex == nil, previousCurrent != nil,
           let firstIndex = queue.firstIndex(where: { isPlayable($0.track) }) {
            playQueuedTrack(at: firstIndex, reason: .automatic)
        }
    }

    /// Refresh the original library selection without rebuilding the shuffle queue.
    func refreshQueueContext(_ tracks: [Track]) {
        if isShuffleEnabled, staysInCollection {
            let rounds = queuedRounds()
            let before = Set(sourceTracks.map(\.id))
            let floor = before.map { rounds[$0, default: 0] }.min() ?? 0
            for track in tracks where !before.contains(track.id) {
                missedRounds[track.id] = floor - rounds[track.id, default: 0]
            }
            // Songs drawn ahead leave with the list.
            let listed = Set(tracks.map(\.id))
            if let currentIndex {
                let waiting = queue.dropFirst(currentIndex + 1).filter {
                    $0.placement != .recommendation || listed.contains($0.track.id)
                }
                queue = Array(queue.prefix(currentIndex + 1)) + waiting
            }
        }
        sourceTracks = tracks
        guard !isShuffleEnabled else { return scheduleUpcomingTracks() }
        let selected = currentTrack
        let following = queue.dropFirst((currentIndex ?? -1) + 1).map(\.track.id)
        queue = tracks.map { QueueEntry(track: $0) }
        currentIndex = selected.flatMap { current in tracks.firstIndex { $0.id == current.id } }
        if let selected, currentIndex == nil {
            // The playing song left the list: the one that came after it is next.
            let next = following.lazy.compactMap { id in tracks.firstIndex { $0.id == id } }.first ?? tracks.count
            queue.insert(QueueEntry(track: selected), at: next)
            currentIndex = next
        }
    }

    func setShuffle(_ enabled: Bool) {
        guard enabled != isShuffleEnabled else { return }
        isShuffleEnabled = enabled
        guard let currentIndex, let selected = currentTrack else { return }

        let manual = queue.dropFirst(currentIndex + 1).filter {
            $0.placement == .manual || $0.placement == .playNext
        }
        if enabled {
            missedRounds = [:]
            queue = [QueueEntry(track: selected)] + manual
            self.currentIndex = 0
            shouldSampleContext = manual.isEmpty
        } else {
            let manualIDs = Set(manual.map { $0.track.id })
            var ordered = sourceTracks.filter {
                $0.id == selected.id || !(manualIDs.contains($0.id) || removedTrackIDs.contains($0.id))
            }
            let position: Int
            if let selectedIndex = ordered.firstIndex(where: { $0.id == selected.id }) {
                position = selectedIndex
            } else {
                let anchor = recentTracks.reversed().compactMap { recent in
                    ordered.firstIndex { $0.id == recent.id }
                }.first
                position = anchor.map { $0 + 1 } ?? 0
                ordered.insert(selected, at: position)
            }
            queue = ordered.map { QueueEntry(track: $0) }
            queue.insert(contentsOf: manual, at: position + 1)
            self.currentIndex = position
        }
        if enabled {
            scheduleUpcomingTracks()
        } else {
            recommendationTask?.cancel()
            recommendationTask = nil
        }
    }

    func clearUpcomingTracks() {
        guard let selected = currentTrack else {
            resetQueue()
            return
        }
        sourceTracks = []
        source = nil
        staysInCollection = false
        queue = [QueueEntry(track: selected)]
        currentIndex = 0
        continuationSuppressed = true
    }

    func appendTracks(_ tracks: [Track]) {
        continuationSuppressed = false
        removedTrackIDs.subtract(tracks.map(\.id))
        unavailableTrackIDs.subtract(tracks.map(\.id))
        queue.append(contentsOf: tracks.map { QueueEntry(track: $0, placement: .manual) })
    }

    @discardableResult
    func insertTracksAfterCurrent(_ tracks: [Track]) -> Int {
        guard let currentIndex, let currentTrack else { return 0 }
        let inserted = WeightedPlaybackSampler.playableUniqueTracks(from: tracks)
            .filter { $0.id != currentTrack.id }
        guard !inserted.isEmpty else { return 0 }

        let ids = Set(inserted.map(\.id))
        continuationSuppressed = false
        removedTrackIDs.subtract(ids)
        unavailableTrackIDs.subtract(ids)
        var updated = Array(queue.prefix(currentIndex + 1))
        let upcoming = queue.dropFirst(currentIndex + 1).filter { !ids.contains($0.track.id) }
        let existingPlayNext = upcoming.prefix { $0.placement == .playNext }
        updated.append(contentsOf: existingPlayNext)
        updated.append(contentsOf: inserted.map { QueueEntry(track: $0, placement: .playNext) })
        updated.append(contentsOf: upcoming.dropFirst(existingPlayNext.count))
        queue = updated
        return inserted.count
    }

    func removeTracks(_ ids: Set<UUID>) {
        let removesCurrent = currentTrack.map { ids.contains($0.id) } ?? false
        if removesCurrent { finalizeCurrentPlaybackSession(reason: .systemInterrupt) }
        let removedBeforeCurrent = currentIndex.map { index in
            queue[..<index].count { ids.contains($0.track.id) }
        } ?? 0
        removedTrackIDs.formUnion(ids)
        sourceTracks.removeAll { ids.contains($0.id) }
        queue.removeAll { ids.contains($0.track.id) }
        if removesCurrent {
            currentIndex = nil
        } else if let currentIndex {
            self.currentIndex = currentIndex - removedBeforeCurrent
        }
        prepareUpcomingTracks()
    }

    func markUnavailable(_ trackID: UUID) {
        unavailableTrackIDs.insert(trackID)
        prepareUpcomingTracks()
    }

    func markPlayable(_ trackID: UUID) {
        unavailableTrackIDs.remove(trackID)
        restingTracks[trackID] = nil
    }

    /// The song may play again once its server is back.
    func rest(_ trackID: UUID) {
        restingTracks[trackID] = .now + Self.restTime
        prepareUpcomingTracks()
    }

    func skipFailedAdvance() -> Track? {
        advance(reason: .systemInterrupt)
    }

    func refreshTracks(_ tracks: [Track]) {
        let tracksByID = Dictionary(tracks.map { ($0.id, $0) }) { first, _ in first }
        sourceTracks = sourceTracks.map { tracksByID[$0.id] ?? $0 }
        queue = queue.map { entry in
            QueueEntry(track: tracksByID[entry.track.id] ?? entry.track, placement: entry.placement)
        }
        unavailableTrackIDs.subtract(tracks.lazy.filter { $0.availability != .missing }.map(\.id))
    }

    private func scheduleUpcomingTracks() {
        guard isShuffleEnabled, recommendationTask == nil else { return }
        recommendationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.recommendationTask = nil
            self.prepareUpcomingTracks()
        }
    }

    /// Materialize a rolling lookahead of 15–20 tracks once, fewer in a short
    /// list. Prefetch and both advance paths then see the same ordered
    /// candidates, even when the initial collection was one song.
    func prepareUpcomingTracks() {
        guard isShuffleEnabled, !continuationSuppressed, let currentIndex, let currentTrack else { return }
        let upcoming = queue.dropFirst(currentIndex + 1).lazy.filter { self.isPlayable($0.track) }
        let upcomingIDs = Array(upcoming.prefix(Self.recommendationLookahead).map { $0.track.id })
        guard upcomingIDs.count < Self.recommendationRefillThreshold else { return }
        let count = Self.recommendationLookahead - upcomingIDs.count
        let additions = staysInCollection
            ? collectionTracks(count, waiting: upcomingIDs, current: currentTrack.id)
            : libraryTracks(count, waiting: upcomingIDs, current: currentTrack.id)
        if !additions.isEmpty {
            queue.append(contentsOf: additions.map { QueueEntry(track: $0, placement: .recommendation) })
        }
    }

    /// The list in weighted order, every song once a round. The next round is
    /// drawn once half a round or less is waiting, so its order is new.
    private func collectionTracks(_ count: Int, waiting: [UUID], current: UUID) -> [Track] {
        let songs = playableCandidates(from: sourceTracks, excluding: [])
        let queued = queuedRounds()
        let rounds = songs.map { queued[$0.id, default: 0] }
        guard let round = rounds.min() else { return [] }
        if round == rounds.max(), waiting.count > songs.count / 2 { return [] }

        let excluded = Set(waiting + [current])
        let rest = zip(songs, rounds).filter { $1 == round && !excluded.contains($0.id) }.map(\.0)
        return shuffleSession.sample(from: rest, count: count, recent: recentTracks)
    }

    /// How many rounds each song has been in so far.
    private func queuedRounds() -> [UUID: Int] {
        queue.reduce(into: missedRounds) { $0[$1.track.id, default: 0] += 1 }
    }

    /// One song from where playback started, then the whole library.
    private func libraryTracks(_ count: Int, waiting upcomingIDs: [UUID], current: UUID) -> [Track] {
        var additions: [Track] = []
        if shouldSampleContext {
            shouldSampleContext = false
            let seed = playableCandidates(from: sourceTracks, excluding: [current])
            additions = shuffleSession.sample(from: seed, count: 1, recent: recentTracks)
        }

        let remaining = count - additions.count
        if remaining > 0 {
            let scheduledIDs = Set(upcomingIDs + additions.map(\.id))
            let excluded = scheduledIDs.union([current])
            let library = playableCandidates(from: recommendationTracks() + sourceTracks, excluding: excluded)
            let recentIDs = Set(recentTracks.suffix(5).map(\.id))
            let fresh = library.filter { !recentIDs.contains($0.id) }
            // Prefer fresh songs. Relax the history window once it is exhausted,
            // while still excluding the current item and the scheduled lookahead.
            let pool = fresh.isEmpty ? library : fresh
            additions += shuffleSession.sample(from: pool, count: remaining, recent: recentTracks)
        }
        return additions
    }

    private func playableCandidates(from tracks: [Track], excluding excluded: Set<UUID>) -> [Track] {
        var seen = excluded
        return tracks.filter { isPlayable($0) && seen.insert($0.id).inserted }
    }

    private func isPlayable(_ track: Track) -> Bool {
        track.availability != .missing
            && !unavailableTrackIDs.contains(track.id)
            && !removedTrackIDs.contains(track.id)
            && !isResting(track.id)
            && !isAway(track)
    }

    private func isResting(_ id: UUID) -> Bool { !restingTracks.isEmpty && restingTracks[id].map { $0 > .now } == true }

    /// Mark the currently active playback session so its already-started stats will be dropped once.
    func discardCurrentSessionStatsOnFinalizeOnce() {
        guard let tracker = currentSessionTracker else { return }
        tracker.discardStatsOnFinalizeOnce()
        Log.info(
            "[PlaybackSession] active session marked discard-on-finalize once trackID=\(currentTrack?.id.uuidString ?? "none")",
            category: .playback
        )
    }

    // MARK: - Navigation

    var currentTrack: Track? {
        guard let currentIndex else { return nil }
        return queue[currentIndex].track
    }

    @discardableResult
    func nextTrack() -> Track? {
        advance(reason: .userNext, wrap: !isShuffleEnabled)
    }

    func autoAdvance() -> Track? {
        advance(reason: .naturalCompletion)
    }

    func peekNextForGapless() -> Track? {
        nextIndex().map { queue[$0].track }
    }

    func commitGaplessAdvance() -> Track? {
        advance(reason: .naturalCompletion, audioAlreadyScheduled: true)
    }

    private func nextIndex(wrap: Bool = false) -> Int? {
        let start = (currentIndex ?? -1) + 1
        if let next = queue.indices.dropFirst(start).first(where: { isPlayable(queue[$0].track) }) {
            return next
        }
        guard wrap, !continuationSuppressed else { return nil }
        return queue.indices.prefix(start).first { isPlayable(queue[$0].track) }
    }

    private func advance(
        reason: PlaybackSessionEndReason,
        wrap: Bool = false,
        audioAlreadyScheduled: Bool = false
    ) -> Track? {
        if !audioAlreadyScheduled, peekNextForGapless() == nil { prepareUpcomingTracks() }
        guard let index = nextIndex(wrap: wrap) else {
            if reason == .naturalCompletion, !audioAlreadyScheduled {
                finalizeCurrentPlaybackSession(reason: reason)
            }
            return nil
        }
        if let currentIndex, index > currentIndex + 1 {
            let passed = queue[(currentIndex + 1)..<index].map(\.track).filter {
                ($0.availability != .missing || $0.playing.locator.isRemote) && !unavailableTrackIDs.contains($0.id) && !removedTrackIDs.contains($0.id) && !isResting($0.id)
            }
            if !passed.isEmpty { onPassedOver?(passed) }
        }
        finalizeCurrentPlaybackSession(reason: reason)
        return playQueuedTrack(at: index, reason: reason == .userNext ? .next : .automatic,
                               audioAlreadyScheduled: audioAlreadyScheduled, skipOnFailure: true)
    }

    func previousTrack() {
        guard let currentIndex else { return }
        let previous = queue.indices.prefix(currentIndex).last { isPlayable(queue[$0].track) }
        let wrapped = isShuffleEnabled || continuationSuppressed
            ? nil : queue.indices.last { isPlayable(queue[$0].track) }
        guard let index = previous ?? wrapped else { return }
        finalizeCurrentPlaybackSession(reason: .userPrevious)
        playQueuedTrack(at: index, reason: .previous)
    }

    @discardableResult
    private func playQueuedTrack(
        at index: Int,
        reason: PlaybackSessionStartReason,
        audioAlreadyScheduled: Bool = false,
        skipOnFailure: Bool = false
    ) -> Track {
        currentIndex = index
        let track = queue[index].track
        startTrackSession(track: track, reason: reason)
        if !audioAlreadyScheduled { onPlayTrack?(track, skipOnFailure) }
        scheduleUpcomingTracks()
        return track
    }

    // MARK: - Playback Session Tracking

    /// Start tracking a new playback session.
    private func startTrackSession(track: Track, reason: PlaybackSessionStartReason) {
        // End any existing session (safety net - should have been finalized already).
        if currentSessionTracker != nil {
            Log.warning("[PlaybackSession] startTrackSession called with existing tracker! Finalizing...", category: .playback)
            finalizeCurrentPlaybackSession(reason: .systemInterrupt)
        }

        // Create new tracker.
        currentSessionTracker = PlaybackSessionTracker(track: track)
        currentSessionDetails = PlaybackEventDetails()
        currentSessionDetails.startReason = reason.rawValue
        currentSessionDetails.orderMode = isShuffleEnabled ? "shuffle" : "sequence"
        currentSessionDetails.placement = currentIndex.map { queue[$0].placement.rawValue }
        currentSessionDetails.queueSource = source?.identity
        recentTracks.append(track)
        if recentTracks.count > 10 { recentTracks.removeFirst() }
        Log.debug("[PlaybackSession] Started new session for: \(track.title) (ID: \(track.id.uuidString.prefix(8)))", category: .playback)

        // Notify about track change.
        onTrackChanged?(track)
    }

    /// Update progress during playback.
    func updateProgress(currentTime: Double, duration: Double) {
        // Update tracker
        if let tracker = currentSessionTracker {
            tracker.updateProgress(currentTime: currentTime)
        } else {
            Log.warning("[PlaybackSession] updateProgress called but no active tracker!", category: .playback)
        }
    }

    /// Mark that a seek operation is starting.
    func beginSeek() {
        currentSessionTracker?.beginSeek()
    }

    /// Record a successful seek target so the tracker can exclude the position jump.
    func recordSeek(to currentTime: Double) {
        currentSessionTracker?.recordSeek(to: currentTime)
    }

    /// Mark that a seek operation has completed.
    func endSeek() {
        currentSessionTracker?.endSeek()
    }

    /// Unified entry point for finalizing playback sessions.
    /// ALL paths that end a song must go through here.
    private func finalizeCurrentPlaybackSession(
        reason: PlaybackSessionEndReason,
        source: String = #function
    ) {
        guard let tracker = currentSessionTracker else {
            return
        }

        guard let track = currentTrack else {
            Log.warning("[PlaybackSession] No current track to finalize (source: \(source))", category: .playback)
            currentSessionTracker = nil
            return
        }

        let trackID = track.id
        let trackTitle = track.title

        switch reason {
        case .naturalCompletion, .repeatOneReplay, .stopAfterTrack:
            tracker.markCompleted(reason: reason)
        case .userNext, .userPrevious, .userJumpToTrack, .userJumpWithinQueue, .systemInterrupt, .appTermination:
            tracker.markEnded(reason: reason)
        }

        // Finalize and get outcome
        let outcome = tracker.finalize()

        guard track.isInLibrary else {
            currentSessionTracker = nil
            return
        }

        if tracker.consumePendingStatsDiscardFlag() {
            Log.info(
                "[PlaybackSession] finalized without stats writeback due to one-shot discard trackID=\(trackID.uuidString)",
                category: .playback
            )
            currentSessionTracker = nil
            return
        }

        let accumulatedSeconds = tracker.totalPlayedSeconds
        let isValidPlay = tracker.isValidPlay
        let isCompleted = tracker.isCompleted

        // Songs passed over count as no play, but their rows are kept: they
        // tell what was turned down. A restored song never heard tells nothing.
        if accumulatedSeconds > 0 || currentSessionDetails.startReason != PlaybackSessionStartReason.restored.rawValue {
            let endedAt = Date()
            var details = currentSessionDetails
            details.endReason = reason.rawValue
            details.endedAt = Int64((endedAt.timeIntervalSince1970 * 1000).rounded())
            details.endPositionMs = Int64((tracker.lastProgressTime * 1000).rounded())
            details.furthestMs = Int64((tracker.maxProgressReached * 1000).rounded())
            details.seeked = tracker.hadSeekActivity
            details.utcOffsetSeconds = TimeZone.current.secondsFromGMT(for: endedAt)
            if accumulatedSeconds > 0, case .remote(let song) = track.playing.locator {
                details.remote = RemoteItem(serverID: song.source.rawValue, itemID: song.item)
            }
            enqueuePlaybackHistoryRecord(
                PlaybackHistoryEntry(
                    trackID: trackID,
                    playedAt: tracker.startedAt,
                    title: track.title,
                    artist: track.artist,
                    album: track.album,
                    duration: track.duration,
                    playedSeconds: accumulatedSeconds,
                    outcome: outcome.recordName,
                    details: details
                )
            )
        }

        // Apply to stats
        let didChangeStats = preferenceStatsService.applyPlaybackOutcome(
            trackID: trackID,
            outcome: outcome
        )

        // Get updated stats for logging
        let updatedStats = preferenceStatsService.getStats(for: trackID)

        // Single-line summary
        Log.info(
            "[PlaybackStats] finalized title=\(trackTitle) reason=\(reason) played=\(String(format: "%.1f", accumulatedSeconds))s completed=\(isCompleted) statsChanged=\(didChangeStats) playCount=\(updatedStats.playCount) skipCount=\(updatedStats.skipCount)",
            category: .playback
        )

        // Detailed verbose log
        if LogConfig.playbackStatsVerbose {
            print(String(repeating: "=", count: 60))
            print("🎵 [PlaybackSession] FINALIZED - \(trackTitle)")
            print("   Source: \(source)")
            print("   Track ID: \(trackID)")
            print("   End Reason: \(reason)")
            print("   Accumulated Played Seconds: \(String(format: "%.2f", accumulatedSeconds))")
            print("   Is Valid Play (>=2s): \(isValidPlay)")
            print("   Is Completed: \(isCompleted)")

            // Log outcome details
            switch outcome {
            case .tooShort:
                print("   ⏭️ Outcome: TOO SHORT (ignored)")
            case .completed:
                print("   ✅ Outcome: COMPLETED")
                print("      playCount: \(updatedStats.playCount)")
                print("      completePlayCount: \(updatedStats.completePlayCount)")
            case .skipped(_, let progress, let playedSeconds, let allowsQuickSkip):
                print("   ⏭️ Outcome: SKIPPED")
                print("      Progress: \(String(format: "%.1f", progress * 100))%")
                print("      Played: \(String(format: "%.1f", playedSeconds))s")
                print("      playCount: \(updatedStats.playCount)")
                print("      skipCount: \(updatedStats.skipCount)")
                if allowsQuickSkip && tracker.isQuickSkip() {
                    print("      ⚡ QUICK SKIP detected!")
                    print("      quickSkipCount: \(updatedStats.quickSkipCount)")
                }
            case .interrupted(_, let progress, _):
                print("   ⏸️ Outcome: INTERRUPTED")
                print("      Progress: \(String(format: "%.1f", progress * 100))%")
                print("      playCount: \(updatedStats.playCount)")
            }

            print("   Stats Changed: \(didChangeStats)")

            print(String(repeating: "=", count: 60))
        }

        currentSessionTracker = nil
    }

    private func enqueuePlaybackHistoryRecord(_ record: PlaybackHistoryEntry) {
        pendingHistoryRecords.append(record)
        guard historyWriteTask == nil else { return }

        historyWriteTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // The control relay animation is 580 ms. Leave a little room
                // after it before writing.
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, let self else { return }
                guard !self.pendingHistoryRecords.isEmpty else {
                    self.historyWriteTask = nil
                    return
                }

                let record = self.pendingHistoryRecords.removeFirst()
                await self.playbackHistoryStore.recordInBackground(record)

                if self.pendingHistoryRecords.isEmpty {
                    self.historyWriteTask = nil
                    return
                }
            }
        }
    }

    /// Application termination is the one boundary where the durable history
    /// write must complete before the process exits.
    private func flushPendingPlaybackHistory() {
        historyWriteTask?.cancel()
        historyWriteTask = nil
        // A record may already be on the background writer; let it land first.
        playbackHistoryStore.waitForPendingWrites()
        for record in pendingHistoryRecords {
            playbackHistoryStore.record(record)
        }
        pendingHistoryRecords.removeAll(keepingCapacity: false)
    }

    func finishCurrentTrackForStopAfterTrack() {
        finalizeCurrentPlaybackSession(reason: .stopAfterTrack)
    }

    func replayCurrentTrackAfterCompletion() {
        guard let track = currentTrack else { return }
        finalizeCurrentPlaybackSession(reason: .repeatOneReplay)
        startTrackSession(track: track, reason: .repeatOne)
        onPlayTrack?(track, false)
    }

    /// Stop playback completely.
    func stop() {
        finalizeCurrentPlaybackSession(reason: .systemInterrupt)
        currentSessionTracker = nil
        resetQueue()
    }

    private func resetQueue() {
        recommendationTask?.cancel()
        recommendationTask = nil
        queue.removeAll()
        sourceTracks.removeAll()
        source = nil
        staysInCollection = false
        missedRounds = [:]
        currentIndex = nil
        recentTracks.removeAll()
        unavailableTrackIDs.removeAll()
        restingTracks.removeAll()
        removedTrackIDs.removeAll()
        shouldSampleContext = false
        continuationSuppressed = false
    }

    // MARK: - Notifications

    @objc private func handleAppWillTerminate(_ notification: Notification) {
        prepareForTermination()
    }

    func prepareForTermination() {
        finalizeCurrentPlaybackSession(reason: .appTermination)
        flushPendingPlaybackHistory()
    }

    // MARK: - Queue Information

    func getCurrentQueue() -> [Track] { queueTracks }

    /// The list playback started from; shuffle queues only part of it.
    var contextTracks: [Track] { sourceTracks }

    func getCurrentQueueIndex() -> Int? { currentIndex }

    func queueSnapshot(temporaryMode: PlaybackOrderMode?) -> PlaybackQueueSnapshot? {
        guard let currentIndex else { return nil }
        return PlaybackQueueSnapshot(
            sourceTrackIDs: sourceTracks.map(\.id),
            entries: queue.map { .init(trackID: $0.track.id, placement: $0.placement) },
            currentIndex: currentIndex,
            isShuffle: isShuffleEnabled,
            temporaryMode: temporaryMode?.rawValue,
            removedTrackIDs: removedTrackIDs,
            continuationSuppressed: continuationSuppressed ? true : nil,
            queueSource: source?.identity,
            staysInCollection: staysInCollection ? true : nil
        )
    }

    func jumpToTrackInQueue(at index: Int, expectedTrackID: UUID) {
        guard queue.indices.contains(index), queue[index].track.id == expectedTrackID else { return }
        finalizeCurrentPlaybackSession(reason: .userJumpWithinQueue)
        playQueuedTrack(at: index, reason: .queueJump)
    }

    /// Songs that did not play get another chance, beginning with the first
    /// that is still queued.
    func playAgain(_ ids: [UUID]) -> Bool {
        for id in ids { markPlayable(id) }
        guard let index = ids.lazy.compactMap({ id in self.queue.firstIndex { $0.track.id == id } }).first else { return false }
        jumpToTrackInQueue(at: index, expectedTrackID: queue[index].track.id)
        return true
    }
}
