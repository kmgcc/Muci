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
import SwiftData

/// Controller that manages smart playback with preference-based shuffle.
/// Coordinates between the shuffle session, playback tracking, and stats persistence.
@MainActor
final class SmartPlaybackController {

    private struct PendingHistoryRecord: Sendable {
        let trackID: UUID
        let playedAt: Date
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let playedSeconds: Double
    }

    // MARK: - Components

    private let playbackHistoryStore: PlaybackHistoryStore
    private let preferenceStatsService: PreferenceStatsService
    private let libraryService: LocalLibraryService

    private let shuffleSession: ShuffleSession
    private let recommendationTracks: () -> [Track]

    /// Current playback session tracker.
    private var currentSessionTracker: PlaybackSessionTracker?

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
    private var removedTrackIDs: Set<UUID> = []
    private var shouldSampleContext = false
    private var continuationSuppressed = false
    private var recommendationTask: Task<Void, Never>?
    private static let recommendationLookahead = 20
    private static let recommendationRefillThreshold = 15

    /// History uses a main-actor SwiftData context. Keep its durable write out
    /// of the track-switch frame while retaining every event in order.
    private var pendingHistoryRecords: [PendingHistoryRecord] = []
    private var historyWriteTask: Task<Void, Never>?

    init(
        playbackHistoryStore: PlaybackHistoryStore,
        preferenceStatsService: PreferenceStatsService,
        libraryService: LocalLibraryService,
        recommendationTracks: @escaping () -> [Track] = { [] }
    ) {
        self.playbackHistoryStore = playbackHistoryStore
        self.preferenceStatsService = preferenceStatsService
        self.libraryService = libraryService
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

        // Listen for save requests.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSaveRequest),
            name: .preferenceStatsShouldSave,
            object: nil
        )
    }

    // MARK: - Session Management

    func startPlayback(
        tracks: [Track],
        startingAt index: Int,
        shuffle: Bool,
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
            queue = shuffle ? [QueueEntry(track: selected)] : tracks.map { QueueEntry(track: $0) }
            currentIndex = shuffle ? 0 : index
            shouldSampleContext = shuffle
        }

        startTrackSession(track: selected)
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
        sourceTracks = tracks
        removedTrackIDs.formUnion(excludedIDs)
        removedTrackIDs.subtract(tracks.map(\.id))
        shouldSampleContext = false
        continuationSuppressed = false
        queue = tracks.map { QueueEntry(track: $0, placement: .manual) }
        currentIndex = retainedIndex

        if retainedIndex == nil, previousCurrent != nil,
           let firstIndex = queue.firstIndex(where: { isPlayable($0.track) }) {
            playQueuedTrack(at: firstIndex)
        }
    }

    /// Refresh the original library selection without rebuilding the shuffle queue.
    func refreshQueueContext(_ tracks: [Track]) {
        sourceTracks = tracks
        guard !isShuffleEnabled else { return }
        let selected = currentTrack
        queue = tracks.map { QueueEntry(track: $0) }
        currentIndex = selected.flatMap { current in tracks.firstIndex { $0.id == current.id } }
        if let selected, currentIndex == nil {
            // Playlist membership may change while this song is still playing.
            queue.insert(QueueEntry(track: selected), at: 0)
            currentIndex = 0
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
            queue = [QueueEntry(track: selected)] + manual
            self.currentIndex = 0
            shouldSampleContext = manual.isEmpty
        } else {
            let manualIDs = Set(manual.map { $0.track.id })
            var ordered = sourceTracks.filter { $0.id == selected.id || !manualIDs.contains($0.id) }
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

    /// Materialize a rolling lookahead of 15–20 tracks once. Prefetch and both
    /// advance paths then see the same ordered candidates, even when the initial
    /// collection was one song.
    func prepareUpcomingTracks() {
        guard isShuffleEnabled, !continuationSuppressed, let currentIndex, let currentTrack else { return }
        let upcoming = queue.dropFirst(currentIndex + 1).lazy.filter { self.isPlayable($0.track) }
        let upcomingIDs = upcoming.prefix(Self.recommendationLookahead).map { $0.track.id }
        guard upcomingIDs.count < Self.recommendationRefillThreshold else { return }
        let count = Self.recommendationLookahead - upcomingIDs.count
        var additions: [Track] = []

        if shouldSampleContext {
            shouldSampleContext = false
            let seed = playableCandidates(from: sourceTracks, excluding: [currentTrack.id])
            additions = shuffleSession.sample(from: seed, count: 1, recent: recentTracks)
        }

        let remaining = count - additions.count
        if remaining > 0 {
            let scheduledIDs = Set(upcomingIDs + additions.map(\.id))
            let excluded = scheduledIDs.union([currentTrack.id])
            let library = playableCandidates(from: recommendationTracks() + sourceTracks, excluding: excluded)
            let recentIDs = Set(recentTracks.suffix(5).map(\.id))
            let fresh = library.filter { !recentIDs.contains($0.id) }
            // Prefer fresh songs. Relax the history window once it is exhausted,
            // while still excluding the current item and the scheduled lookahead.
            let pool = fresh.isEmpty ? library : fresh
            additions += shuffleSession.sample(from: pool, count: remaining, recent: recentTracks)
        }

        if !additions.isEmpty {
            queue.append(contentsOf: additions.map { QueueEntry(track: $0, placement: .recommendation) })
        }
    }

    private func playableCandidates(from tracks: [Track], excluding excluded: Set<UUID>) -> [Track] {
        var seen = excluded
        return tracks.filter { isPlayable($0) && seen.insert($0.id).inserted }
    }

    private func isPlayable(_ track: Track) -> Bool {
        track.availability != .missing
            && !unavailableTrackIDs.contains(track.id)
            && !removedTrackIDs.contains(track.id)
    }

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
        finalizeCurrentPlaybackSession(reason: reason)
        return playQueuedTrack(at: index, audioAlreadyScheduled: audioAlreadyScheduled, skipOnFailure: true)
    }

    func previousTrack() {
        guard let currentIndex else { return }
        let previous = queue.indices.prefix(currentIndex).last { isPlayable(queue[$0].track) }
        let wrapped = isShuffleEnabled || continuationSuppressed
            ? nil : queue.indices.last { isPlayable(queue[$0].track) }
        guard let index = previous ?? wrapped else { return }
        finalizeCurrentPlaybackSession(reason: .userPrevious)
        playQueuedTrack(at: index)
    }

    @discardableResult
    private func playQueuedTrack(
        at index: Int,
        audioAlreadyScheduled: Bool = false,
        skipOnFailure: Bool = false
    ) -> Track {
        currentIndex = index
        let track = queue[index].track
        startTrackSession(track: track)
        if !audioAlreadyScheduled { onPlayTrack?(track, skipOnFailure) }
        scheduleUpcomingTracks()
        return track
    }

    // MARK: - Playback Session Tracking

    /// Start tracking a new playback session.
    private func startTrackSession(track: Track) {
        // End any existing session (safety net - should have been finalized already).
        if currentSessionTracker != nil {
            Log.warning("[PlaybackSession] startTrackSession called with existing tracker! Finalizing...", category: .playback)
            finalizeCurrentPlaybackSession(reason: .systemInterrupt)
        }

        // Create new tracker.
        currentSessionTracker = PlaybackSessionTracker(track: track)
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

        if case .tooShort = outcome {
            // Keep the history timeline aligned with the existing effective-play
            // threshold. Merely opening a track or scrubbing briefly is not a
            // playback-history event.
        } else {
            let startedAt = tracker.startedAt
            let title = track.title
            let artist = track.artist
            let album = track.album
            let duration = track.duration
            enqueuePlaybackHistoryRecord(
                PendingHistoryRecord(
                    trackID: trackID,
                    playedAt: startedAt,
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    playedSeconds: accumulatedSeconds
                )
            )
        }

        // Apply to stats
        let didChangeStats = preferenceStatsService.applyPlaybackOutcome(
            trackID: trackID,
            outcome: outcome,
            trackDuration: track.duration
        )

        // Get updated stats for logging
        let updatedStats = preferenceStatsService.getStats(for: trackID)

        if didChangeStats {
            // Write to disk
            preferenceStatsService.saveStats(for: track)
        }

        if didChangeStats {
            shuffleSession.updateWeight(for: trackID, weight: updatedStats.effectiveWeightCache)
        }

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

            // Calculate V2 preference score for debugging
            let scoreResult = PreferenceScorerV2.calculateScore(
                stats: updatedStats,
                duration: track.duration,
                manualLikeState: updatedStats.manualLikeState
            )
            print("   📊 V2 Score: conf=\(String(format: "%.2f", scoreResult.features.confidence))")
            print("               raw=\(String(format: "%.3f", scoreResult.rawPreference))")
            print("               bounded=\(String(format: "%.3f", scoreResult.boundedPreference))")
            print("               baseWeight=\(String(format: "%.3f", scoreResult.baseWeight))")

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

            if didChangeStats {
                print("   💾 Queueing meta-only sidecar write on background writer...")
                print("   ✅ Meta write delegated to LocalLibraryService background pipeline")
            } else {
                print("   ⏭️ No stats delta, skipping disk write")
            }

            print(String(repeating: "=", count: 60))
        }

        currentSessionTracker = nil
    }

    private func enqueuePlaybackHistoryRecord(_ record: PendingHistoryRecord) {
        pendingHistoryRecords.append(record)
        guard historyWriteTask == nil else { return }

        historyWriteTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // The control relay animation is 580 ms. Leave a little room
                // after it before touching the main-actor SwiftData context.
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, let self else { return }
                guard !self.pendingHistoryRecords.isEmpty else {
                    self.historyWriteTask = nil
                    return
                }

                let record = self.pendingHistoryRecords.removeFirst()
                await self.playbackHistoryStore.recordInBackground(
                    trackID: record.trackID,
                    playedAt: record.playedAt,
                    title: record.title,
                    artist: record.artist,
                    album: record.album,
                    duration: record.duration,
                    playedSeconds: record.playedSeconds
                )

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
            playbackHistoryStore.record(
                trackID: record.trackID,
                playedAt: record.playedAt,
                title: record.title,
                artist: record.artist,
                album: record.album,
                duration: record.duration,
                playedSeconds: record.playedSeconds
            )
        }
        pendingHistoryRecords.removeAll(keepingCapacity: false)
    }

    func finishCurrentTrackForStopAfterTrack() {
        finalizeCurrentPlaybackSession(reason: .stopAfterTrack)
    }

    func replayCurrentTrackAfterCompletion() {
        guard let track = currentTrack else { return }
        finalizeCurrentPlaybackSession(reason: .repeatOneReplay)
        startTrackSession(track: track)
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
        shuffleSession.reset()
        queue.removeAll()
        sourceTracks.removeAll()
        currentIndex = nil
        recentTracks.removeAll()
        unavailableTrackIDs.removeAll()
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
        // Capture the latest in-memory values before the process termination
        // deadline. The bound library session will retry the sidecar writes on
        // its next lifecycle opportunity.
        preferenceStatsService.checkpointPendingStats()
    }

    @objc private func handleSaveRequest(_ notification: Notification) {
        // Handle save request from stats service.
        if let trackIDs = notification.userInfo?["trackIDs"] as? [UUID] {
            for trackID in trackIDs {
                if let track = queueTracks.first(where: { $0.id == trackID }) {
                    libraryService.writeMetaOnlyInBackground(for: track, reason: "playbackStats")
                }
            }
        }
    }

    // MARK: - Queue Information

    func getCurrentQueue() -> [Track] { queueTracks }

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
            continuationSuppressed: continuationSuppressed ? true : nil
        )
    }

    func jumpToTrackInQueue(at index: Int, expectedTrackID: UUID) {
        guard queue.indices.contains(index), queue[index].track.id == expectedTrackID else { return }
        finalizeCurrentPlaybackSession(reason: .userJumpWithinQueue)
        playQueuedTrack(at: index)
    }
}
