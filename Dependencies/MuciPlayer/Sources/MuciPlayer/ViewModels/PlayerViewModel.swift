//
//  PlayerViewModel.swift
//  myPlayer2
//
//  kmgccc_player - Player ViewModel
//  Manages playback state and controls.
//

import Foundation
import MediaPlayer
import MuciAudio
import MuciModels

/// Origin of a playback queue handed over from the library UI. Kept at file
/// scope so playback-layer services can reference it without importing the
/// view model type (§16 inversion).
public nonisolated enum LibraryQueueSource: Equatable, Sendable {
    case librarySelection(String)

    var identity: String {
        switch self { case .librarySelection(let identity): identity }
    }

    /// Whether shuffle goes on through the whole library. A playlist, an
    /// album, an artist, a folder or any other list keeps to its own songs.
    var continuesInLibrary: Bool { Self.libraryWide.contains(identity) }

    private static let libraryWide: Set<String> = [
        "home", "allSongs", "allPlaylists", "allAlbums", "allArtists", "folders", "search"
    ]
}

/// Observable ViewModel for playback control.
/// Bridges UI with audio playback and level meter services.
@Observable
@MainActor
public final class PlayerViewModel {

    // MARK: - Dependencies

    private let playbackService: AudioPlaybackServiceProtocol
    private let levelMeter: AudioLevelMeterProtocol
    private let settings: AppSettings
    private let nowPlayingService: NowPlayingService
    private var isLevelMeterRunning = false
    private var queueMutationRevision = 0
    public var queueRevision: Int { queueMutationRevision &+ playbackService.queueContentRevision }
    public private(set) var activeLibraryQueueSource: LibraryQueueSource?

    // MARK: - Computed Properties (from playbackService)

    public var isPlaying: Bool {
        playbackService.isPlaying
    }

    var isBuffering: Bool { playbackService.isBuffering }
    var playableRange: ClosedRange<Double>? { playbackService.playableRange }

    public var isLyricsClockPlaying: Bool {
        playbackService.isLyricsClockPlaying
    }

    public var currentTime: Double {
        playbackService.currentTime
    }

    var audioOutputDelay: Double {
        playbackService.audioOutputDelay
    }

    public var lyricsCurrentTime: Double {
        max(0, currentTime - audioOutputDelay)
    }

    public var duration: Double {
        playbackService.duration
    }

    public var currentTrack: Track? {
        playbackService.currentTrack
    }

    var isReadyForSeek: Bool {
        playbackService.isReadyForSeek
    }

    var nowPlayingAssetURL: URL? {
        playbackService.nowPlayingAssetURL
    }

    public var currentPlaybackOrderMode: PlaybackOrderMode {
        playbackService.currentPlaybackOrderMode
    }

    var volume: Double {
        get { playbackService.volume }
        set {
            playbackService.volume = newValue
            // Volume is persisted by playbackService
        }
    }

    /// Normalized audio level for LED visualization (0.0 to 1.0)
    var level: Float {
        levelMeter.normalizedLevel
    }

    public init(
        playbackService: AudioPlaybackServiceProtocol,
        levelMeter: AudioLevelMeterProtocol,
        settings: AppSettings? = nil,
        nowPlayingService: NowPlayingService? = nil
    ) {
        self.playbackService = playbackService
        self.levelMeter = levelMeter
        self.settings = settings ?? AppSettings.shared
        self.nowPlayingService = nowPlayingService ?? .shared
        self.nowPlayingService.register(player: self)
        self.nowPlayingService.updateNowPlaying(force: true)
    }

    // MARK: - Queue Management

    /// Play tracks starting at a specific index.
    public func playTracks(
        _ tracks: [Track],
        startingAt index: Int = 0,
        libraryQueueSource: LibraryQueueSource? = nil,
        startPolicy: PlaybackStartPolicy = .useSavedMode
    ) {
        activeLibraryQueueSource = libraryQueueSource
        playbackService.playTracks(tracks, startingAt: index, source: libraryQueueSource, startPolicy: startPolicy)
        queueMutationRevision &+= 1
        startLevelMeterIfNeeded()
        nowPlayingService.updateNowPlaying(force: true)
    }

    /// Restore the last session in a paused state (playback memory at launch).
    /// Builds the queue, current track, position, and UI state without playing.
    /// The level meter is intentionally left off; it starts on the next resume.
    public func restorePausedPlayback(
        _ tracks: [Track],
        startingAt index: Int,
        positionSeconds: Double,
        queueSnapshot: PlaybackQueueSnapshot? = nil
    ) {
        activeLibraryQueueSource = queueSnapshot?.followsSource == true
            ? queueSnapshot?.queueSource.map(LibraryQueueSource.librarySelection) : nil
        playbackService.restorePausedPlayback(
            tracks,
            startingAt: index,
            positionSeconds: positionSeconds,
            queueSnapshot: queueSnapshot
        )
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func updateQueueTracks(_ tracks: [Track], excludingFromRecommendations excludedIDs: Set<UUID> = []) {
        activeLibraryQueueSource = nil
        playbackService.updateQueueTracks(tracks, excludingFromRecommendations: excludedIDs)
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func appendTracksToQueue(_ tracks: [Track]) {
        activeLibraryQueueSource = nil
        playbackService.appendTracksToQueue(tracks)
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
    }

    func refreshQueueContext(_ tracks: [Track]) {
        playbackService.refreshQueueContext(tracks)
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
    }

    func removeTracksFromQueue(_ ids: Set<UUID>) {
        if let currentTrack, ids.contains(currentTrack.id) {
            stop()
            return
        }
        playbackService.removeTracksFromQueue(ids)
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func playbackQueueSnapshot() -> PlaybackQueueSnapshot? {
        var snapshot = playbackService.playbackQueueSnapshot()
        if activeLibraryQueueSource != nil { snapshot?.followsSource = true }
        return snapshot
    }

    @discardableResult
    func insertTracksAfterCurrent(_ tracks: [Track]) -> Int {
        let insertedCount = playbackService.insertTracksAfterCurrent(tracks)
        guard insertedCount > 0 else { return 0 }

        activeLibraryQueueSource = nil
        queueMutationRevision &+= 1
        nowPlayingService.updateNowPlaying(force: true)
        return insertedCount
    }

    func refreshTracks(_ tracks: [Track]) {
        let ids = Set(tracks.map(\.id))
        let affectsCurrent = currentTrack.map { ids.contains($0.id) } ?? false
        guard affectsCurrent || playbackService.currentQueueTracks().contains(where: { ids.contains($0.id) }) else {
            return
        }
        playbackService.refreshTracks(tracks)
        // Newly attached motion assets must refresh the upcoming artwork work
        // even when the current song and queue order have not changed.
        queueMutationRevision &+= 1
        if affectsCurrent { nowPlayingService.updateNowPlaying(force: true) }
    }

    public var currentQueueTracks: [Track] {
        _ = queueRevision
        return playbackService.currentQueueTracks()
    }

    /// Opaque queue revision for external control planes. It is intentionally
    /// process-scoped; callers use it only to reject an intervening local
    /// queue edit between read and write. The queue fingerprint supplements
    /// the mutation counter because SmartPlaybackController can extend or
    /// reshuffle its internal sequence while servicing ordinary playback
    /// commands (for example next or a shuffle toggle).
    public var automationQueueRevision: String {
        var hasher = Hasher()
        hasher.combine(playbackService.currentQueueDisplayIndex())
        for track in playbackService.currentQueueTracks() {
            hasher.combine(track.id)
        }
        return "v2-\(queueRevision)-\(hasher.finalize())"
    }

    var nextQueuedTrack: Track? { playbackService.nextQueuedTrack }

    public var currentQueueDisplayIndex: Int? {
        _ = queueRevision
        return playbackService.currentQueueDisplayIndex()
    }

    // MARK: - Playback Control

    public func play(track: Track) {
        playTracks([track])
    }

    func pause() {
        playbackService.pause()
        // Keep level meter running but it will show low levels
        nowPlayingService.updateNowPlaying(force: true)
    }

    func resume() {
        playbackService.resume()
        startLevelMeterIfNeeded()
        nowPlayingService.updateNowPlaying(force: true)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
        nowPlayingService.updateNowPlaying(force: true)
    }

    func stop() {
        activeLibraryQueueSource = nil
        playbackService.stop()
        stopLevelMeterIfRunning()
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func next() {
        playbackService.next()
        nowPlayingService.updateNowPlaying(force: true)
    }

    func previous() {
        playbackService.previous()
        nowPlayingService.updateNowPlaying(force: true)
    }

    func seek(to seconds: Double) {
        playbackService.seek(to: seconds)
        nowPlayingService.updateNowPlaying(force: true)
    }

    func setVolume(_ newVolume: Double) {
        volume = newVolume
    }

    func playVersion(_ version: UUID, of track: UUID) -> Bool {
        guard playbackService.playVersion(version, of: track) else { return false }
        startLevelMeterIfNeeded()
        nowPlayingService.updateNowPlaying(force: true)
        return true
    }

    func playTrackFromQueue(at index: Int, expectedTrackID: UUID) {
        playbackService.playTrackFromQueue(at: index, expectedTrackID: expectedTrackID)
        startLevelMeterIfNeeded()
        nowPlayingService.updateNowPlaying(force: true)
    }

    func playAgain(_ ids: [UUID]) -> Bool {
        guard playbackService.playAgain(ids) else { return false }
        startLevelMeterIfNeeded()
        nowPlayingService.updateNowPlaying(force: true)
        return true
    }

    func setShuffleEnabled(_ enabled: Bool) {
        playbackService.setShuffleEnabled(enabled)
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func setPlaybackOrderMode(_ mode: PlaybackOrderMode, announceChange: Bool = true) {
        settings.setPlaybackOrderMode(mode, announceChange: announceChange)
        playbackService.setShuffleEnabled(mode == .shuffle)
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func syncPlaybackOrderModeFromSettings() {
        let mode = settings.playbackOrderMode
        playbackService.setShuffleEnabled(mode == .shuffle)
        nowPlayingService.updateNowPlaying(force: true)
    }

    public func discardCurrentPlaybackSessionStatsOnce() {
        playbackService.discardCurrentPlaybackSessionStatsOnce()
    }

    public func prepareForTermination() {
        playbackService.prepareForTermination()
    }

    // MARK: - Cleanup

    func stopLevelMeter() {
        stopLevelMeterIfRunning()
    }

    

    public func refreshLedMeterStateFromSettings() {
        if shouldRunLevelMeter, currentTrack != nil {
            startLevelMeterIfNeeded()
        } else {
            stopLevelMeterIfRunning()
        }
    }

    private func startLevelMeterIfNeeded() {
        guard shouldRunLevelMeter else {
            stopLevelMeterIfRunning()
            return
        }
        guard !isLevelMeterRunning else { return }
        levelMeter.start()
        isLevelMeterRunning = true
    }

    private func stopLevelMeterIfRunning() {
        guard isLevelMeterRunning else { return }
        levelMeter.stop()
        isLevelMeterRunning = false
    }

    private var shouldRunLevelMeter: Bool {
        isLedEnabledForCurrentSkin
    }

    private var isLedEnabledForCurrentSkin: Bool {
        PlayerSurroundings.current.windowSkinShowsLevelMeter()
    }
}
