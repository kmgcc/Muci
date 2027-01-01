//
//  AudioPlaybackServiceProtocol.swift
//  myPlayer2
//
//  kmgccc_player - Audio Playback Service Protocol
//  Defines the local playback control interface.
//

import Foundation
import MuciModels

/// Protocol for audio playback control.
/// Implemented by AVAudioPlaybackService (real) and StubAudioPlaybackService (preview).
@MainActor
public protocol AudioPlaybackServiceProtocol: AnyObject {

    /// Whether audio is currently playing.
    var isPlaying: Bool { get }

    /// Why the last play request produced no audio, if it did not. A play
    /// request publishes its track before the file is prepared, so a failure
    /// that only arrives later would otherwise look like a play that
    /// succeeded and silently did nothing.
    var lastPlaybackFailure: String? { get }

    /// Whether the renderer's current timeline can advance the lyric clock.
    var isLyricsClockPlaying: Bool { get }

    /// Playback is wanted but waits for a server.
    var isBuffering: Bool { get }

    /// Seconds of the current song that play without waiting, for songs that
    /// are fetched.
    var playableRange: ClosedRange<Double>? { get }

    /// Playback volume (0.0 to 1.0).
    var volume: Double { get set }

    /// Current playback position in seconds.
    var currentTime: Double { get }

    /// App-owned renderer timeline lead used to align visualization. Physical
    /// output-device latency is tracked separately by the renderer clock.
    var audioOutputDelay: Double { get }

    /// Total duration of current track in seconds.
    var duration: Double { get }

    /// Currently playing track (nil if nothing playing).
    var currentTrack: Track? { get }

    /// Whether the decoded audio resource is installed and can accept a seek.
    /// A playback request publishes the track and playing state before the
    /// background file preparation finishes, so `currentTrack != nil` alone
    /// is not a sufficient readiness signal.
    var isReadyForSeek: Bool { get }

    /// Resolved local file URL for the active item, when one is available. This
    /// is published to the system media session so macOS can classify the
    /// renderer as an audio player for spatial-mode eligibility.
    var nowPlayingAssetURL: URL? { get }

    /// Effective playback order mode for the active local playback session.
    var currentPlaybackOrderMode: PlaybackOrderMode { get }

    // MARK: - Playback Control

    /// Play multiple tracks starting at an index. `source` tells how far
    /// shuffle may go beyond them.
    func playTracks(_ tracks: [Track], startingAt index: Int, source: LibraryQueueSource?, startPolicy: PlaybackStartPolicy)

    /// Restore a saved session into a paused state: rebuilds the queue and loads
    /// the current track at `positionSeconds` without auto-playing. Used to
    /// restore playback memory at launch. Ends paused; never starts audio.
    func restorePausedPlayback(
        _ tracks: [Track], startingAt index: Int, positionSeconds: Double,
        queueSnapshot: PlaybackQueueSnapshot?
    )

    /// Replace the displayed order after an explicit queue edit.
    func updateQueueTracks(_ tracks: [Track], excludingFromRecommendations excludedIDs: Set<UUID>)

    func appendTracksToQueue(_ tracks: [Track])
    func refreshQueueContext(_ tracks: [Track])
    func removeTracksFromQueue(_ ids: Set<UUID>)
    func playbackQueueSnapshot() -> PlaybackQueueSnapshot?
    var queueContentRevision: Int { get }
    var nextQueuedTrack: Track? { get }

    /// Insert tracks into the current queue after the active play-next block.
    /// Returns the number of tracks accepted into the queue.
    @discardableResult
    func insertTracksAfterCurrent(_ tracks: [Track]) -> Int

    /// Replace queue/current-track metadata for already-known track IDs without rebuilding playback state.
    func refreshTracks(_ tracks: [Track])

    /// Return the current queue in the active playback order.
    func currentQueueTracks() -> [Track]

    /// Return the current track index in the displayed queue order.
    func currentQueueDisplayIndex() -> Int?

    /// Jump to a specific track within the current queue without rebuilding it.
    func playTrackFromQueue(at index: Int, expectedTrackID: UUID)

    /// Immediately sync shuffle behavior for the active playback session.
    func setShuffleEnabled(_ enabled: Bool)

    /// Discard the currently active playback session's pending stats writeback once.
    /// Only affects the session that is already in progress when this is called.
    func discardCurrentPlaybackSessionStatsOnce()

    /// Finalize the active session before asynchronous termination persistence begins.
    func prepareForTermination()

    /// Pause playback.
    func pause()

    /// Resume playback.
    func resume()

    /// Stop playback completely.
    func stop()

    /// Skip to the next track.
    func next()

    /// Go back to the previous track.
    func previous()

    /// Seek to a specific time position.
    func seek(to seconds: Double)

    /// Plays the song `track` from this version from now on. The current song
    /// goes on from its place; `false` when it is another one.
    func playVersion(_ version: UUID, of track: UUID) -> Bool

    /// Tries the first of these songs that is still queued once more. False:
    /// none is.
    func playAgain(_ ids: [UUID]) -> Bool
}

extension AudioPlaybackServiceProtocol {
    public var isLyricsClockPlaying: Bool { isPlaying }
    public var isBuffering: Bool { false }
    public var playableRange: ClosedRange<Double>? { nil }

    public var lastPlaybackFailure: String? { nil }
    public var queueContentRevision: Int { 0 }
    public var nextQueuedTrack: Track? { nil }
    public func playVersion(_ version: UUID, of track: UUID) -> Bool { false }
    public func playAgain(_ ids: [UUID]) -> Bool { false }
    public func playbackQueueSnapshot() -> PlaybackQueueSnapshot? { nil }
}

// MARK: - Convenience Extension

extension AudioPlaybackServiceProtocol {

    public var nowPlayingAssetURL: URL? { nil }

    public var isReadyForSeek: Bool { currentTrack != nil }

    /// Toggle between play and pause.
    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }
}
