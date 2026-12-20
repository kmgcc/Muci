//
//  AppleMusicPlaybackAdapter.swift
//  myPlayer2
//
//  Presents Music.app playback through the source-neutral now-playing model.
//

import AppKit
import Foundation
import Observation

@Observable
@MainActor
final class AppleMusicPlaybackAdapter {
    private enum PollFailureReason: Equatable {
        case processNotRunning
        case scriptExecutionFailed(String)
        case emptyResponse
        case busy(String)
        case timeout(String)
        case noNowPlayingData

        var logDescription: String {
            switch self {
            case .processNotRunning:
                return "process_not_running"
            case .scriptExecutionFailed(let detail):
                return "script_execution_failed(\(detail))"
            case .emptyResponse:
                return "empty_response"
            case .busy(let detail):
                return "apple_music_busy(\(detail))"
            case .timeout(let detail):
                return "script_timeout(\(detail))"
            case .noNowPlayingData:
                return "no_now_playing_data"
            }
        }

        var diagnosticCode: String {
            switch self {
            case .processNotRunning:
                return "process_not_running"
            case .scriptExecutionFailed:
                return "script_execution_failed"
            case .emptyResponse:
                return "empty_response"
            case .busy:
                return "apple_music_busy"
            case .timeout:
                return "script_timeout"
            case .noNowPlayingData:
                return "no_now_playing_data"
            }
        }

        var temporaryTitleKey: String {
            switch self {
            case .noNowPlayingData:
                return "apple_music.not_playing"
            case .processNotRunning, .scriptExecutionFailed, .emptyResponse, .busy, .timeout:
                return "apple_music.temporarily_unavailable"
            }
        }

        var disconnectedTitleKey: String {
            switch self {
            case .processNotRunning:
                return "apple_music.not_running"
            case .scriptExecutionFailed, .emptyResponse, .busy, .timeout, .noNowPlayingData:
                return "apple_music.disconnected"
            }
        }
    }

    private enum ControlAction: Sendable {
        var isPlayStateIntent: Bool {
            switch self {
            case .play, .pause: return true
            default: return false
            }
        }

        var isSeekIntent: Bool {
            if case .seek = self { return true }
            return false
        }

        case play
        case pause
        case next
        case previous
        case seek(Double)
        case volume(Double)
        case playbackMode(AppleMusicPlaybackMode)

        var diagnosticCode: String {
            switch self {
            case .play: return "play"
            case .pause: return "pause"
            case .next: return "next"
            case .previous: return "previous"
            case .seek: return "seek"
            case .volume: return "volume"
            case .playbackMode: return "playback_mode"
            }
        }
    }

    private struct ResolvedArtwork {
        enum Source: Int, Sendable {
            case none = 0
            case network = 1
            case localLibrary = 2
            case appleMusic = 3
            case manualOverride = 4

            var logSource: String {
                switch self {
                case .none:
                    return "failed/noArtwork"
                case .network:
                    return "onlineFallback"
                case .localLibrary:
                    return "localMatchedArtwork"
                case .appleMusic:
                    return "appleMusicArtwork"
                case .manualOverride:
                    return "metadataOverride"
                }
            }
        }

        let identity: String?
        let source: Source
        let data: Data?
        let displayTrackID: UUID?
        /// Hashed once here: every poll rebuilds the presentation from this value,
        /// and hashing the full cover each time showed up in idle profiles.
        let checksum: UInt64

        init(identity: String?, source: Source, data: Data?, displayTrackID: UUID?) {
            self.identity = identity
            self.source = source
            self.data = data
            self.displayTrackID = displayTrackID
            self.checksum = ArtworkAssetStore.checksum(for: data)
        }

        static let none = ResolvedArtwork(
            identity: nil,
            source: .none,
            data: nil,
            displayTrackID: nil
        )

        func presentationIdentity(checksum: UInt64?) -> String? {
            guard let identity, let data, !data.isEmpty, let checksum else { return nil }
            return "\(identity):\(source):\(checksum)"
        }

        var logSource: String { source.logSource }
    }

    private enum AutoLyricsLookupState: Equatable {
        case idle
        case noResults
        case thresholdRejected(bestScore: Double, threshold: Double)
        case allCandidatesFailed
    }

    private let bridge: AppleMusicBridge
    private let libraryTracksProvider: @MainActor () -> [Track]
    private let artworkResolver: AppleMusicArtworkResolver
    private let metadataStore: ExternalPlaybackMetadataStore
    private let lyricsSearchCoordinator: LyricsSearchCoordinator
    private let amllDBService: AMLLDBService
    private let pollQueue = DispatchQueue(label: "kmgccc_player.applemusic.poll", qos: .utility)
    /// Music.app answers Apple Events one at a time and may take seconds, so
    /// every command waits here, never on the main thread.
    private let controlQueue = DispatchQueue(label: "kmgccc_player.applemusic.control", qos: .userInitiated)
    private let temporaryUnavailableThreshold = 2
    private let disconnectedFailureThreshold = 8
    private let processMissingDisconnectThreshold = 3
    private let repeatedPollFailureWarningInterval: TimeInterval = 30

    private let automationAccess = ExternalPlaybackPermissions.appleMusicAccess
    private var pollTimer: Timer?
    private var isPollInFlight = false
    private var pollGeneration: UInt64 = 0
    private var nextBlockedPermissionCheck: ContinuousClock.Instant?
    @ObservationIgnored nonisolated(unsafe) private var activationObserver: (any NSObjectProtocol)?
    private var controlTask: Task<Void, Never>?
    private var volumeWriteTask: Task<Void, Never>?
    private var modeWriteTask: Task<Void, Never>?
    private var isTransportControlInFlight = false
    /// Transport intents waiting for the command in flight. A newer play or
    /// pause replaces an older one; a newer seek replaces an older seek.
    private var queuedTransport: [ControlAction] = []
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var resolutionTask: Task<Void, Never>?
    private var lyricsSearchTimestamps: [String: Date] = [:]
    private var latestIdentity: String?
    private var latestInfo: AppleMusicBridge.NowPlayingInfo?
    private var latestRawMetadata: ExternalPlaybackRawMetadata?
    private var resolvedRawMetadata: ExternalPlaybackRawMetadata?
    private var latestEffectiveMetadata: ExternalPlaybackEffectiveMetadata?
    private var latestMatchResult: ExternalPlaybackMatchResult?
    private var latestMatchedTrack: Track?
    private var resolvedLyricsSource: String?
    private var resolvedLyricsText: String?
    private var autoLyricsLookupState: AutoLyricsLookupState = .idle
    private var displayedArtwork: ResolvedArtwork = .none
    private var pendingArtworkIdentity: String?
    private var pendingPlaybackMode: AppleMusicPlaybackMode?
    private var pendingPlaybackModeStartedAt: Date?
    private var pendingVolume: Double?
    private var pendingVolumeStartedAt: Date?
    /// Shown at once when the user plays, pauses or seeks; cleared when Music
    /// reports the same state or after a few seconds.
    private var pendingIsPlaying: Bool?
    private var pendingIsPlayingStartedAt: Date?
    private var pendingSeekPosition: Double?
    private var pendingSeekStartedAt: Date?
    private var lastControlFailureLogAt: Date = .distantPast
    private var connectionState: ExternalPlaybackConnectionState = .disconnected
    private var consecutiveFailureCount = 0
    private var consecutiveProcessMissingCount = 0
    private var lastPollFailureReason: PollFailureReason?
    private var lastPollFailureWarningAt: Date = .distantPast
    private var lastPollFailureWarningSignature: String?

    private(set) var presentation: NowPlayingPresentation = .emptyAppleMusic

    init(
        bridge: AppleMusicBridge? = nil,
        libraryTracksProvider: @escaping @MainActor () -> [Track],
        artworkResolver: AppleMusicArtworkResolver = AppleMusicArtworkResolver(),
        metadataStore: ExternalPlaybackMetadataStore,
        lyricsSearchCoordinator: LyricsSearchCoordinator,
        amllDBService: AMLLDBService
    ) {
        self.bridge = bridge ?? AppleMusicBridge()
        self.libraryTracksProvider = libraryTracksProvider
        self.artworkResolver = artworkResolver
        self.metadataStore = metadataStore
        self.lyricsSearchCoordinator = lyricsSearchCoordinator
        self.amllDBService = amllDBService
    }

    convenience init(previewLibraryTracksProvider provider: @escaping @MainActor () -> [Track]) {
        let cacheServices = LibraryCacheServices.preview
        self.init(
            libraryTracksProvider: provider,
            metadataStore: cacheServices.externalPlaybackMetadataStore,
            lyricsSearchCoordinator: cacheServices.lyricsSearchCoordinator,
            amllDBService: cacheServices.amllDBService
        )
    }

    deinit {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    func start() {
        nextBlockedPermissionCheck = nil
        guard pollTimer == nil else {
            schedulePoll()
            return
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.pollTimer != nil else { return }
                self.nextBlockedPermissionCheck = nil
                self.schedulePoll()
            }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.schedulePoll()
            }
        }
        if let pollTimer {
            RunLoop.main.add(pollTimer, forMode: .common)
        }
        schedulePoll()
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollGeneration &+= 1
        isPollInFlight = false
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        lyricsTask?.cancel()
        lyricsTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        resolutionTask?.cancel()
        resolutionTask = nil
        controlTask?.cancel()
        controlTask = nil
        volumeWriteTask?.cancel()
        volumeWriteTask = nil
        modeWriteTask?.cancel()
        modeWriteTask = nil
        isTransportControlInFlight = false
        queuedTransport.removeAll()
        clearPendingTransport()
    }

    func refresh() {
        schedulePoll()
    }

    func invalidateCurrentResolution() {
        let invalidatedIdentity = latestIdentity
        cancelPerTrackTasks()
        resolutionTask?.cancel()
        resolutionTask = nil
        if let invalidatedIdentity {
            lyricsSearchTimestamps.removeValue(forKey: invalidatedIdentity)
            Task {
                await artworkResolver.removeCachedArtwork(for: invalidatedIdentity)
            }
        }
        latestIdentity = nil
        latestRawMetadata = nil
        resolvedRawMetadata = nil
        latestEffectiveMetadata = nil
        latestMatchResult = nil
        latestMatchedTrack = nil
        resolvedLyricsText = nil
        autoLyricsLookupState = .idle
        displayedArtwork = .none
        schedulePoll()
    }

    func updateLyricsOffsetOnly() {
        updatePresentationFromLatestInfo()
    }

    func clearRuntimeResolutionCaches() {
        lyricsSearchTimestamps.removeAll()
        Task {
            await artworkResolver.clearCache()
        }
        invalidateCurrentResolution()
    }

    func playPause() {
        let isPlaying = pendingIsPlaying ?? (latestInfo?.state == .playing)
        isPlaying ? pause() : play()
    }

    func play() {
        guard presentation.isControlEnabled else { return }
        setPendingIsPlaying(true)
        enqueueTransport(.play)
    }

    func pause() {
        guard presentation.isControlEnabled else { return }
        setPendingIsPlaying(false)
        enqueueTransport(.pause)
    }

    func next() {
        guard presentation.isControlEnabled else { return }
        clearPendingTransport()
        enqueueTransport(.next)
    }

    func previous() {
        guard presentation.isControlEnabled else { return }
        clearPendingTransport()
        enqueueTransport(.previous)
    }

    func seek(to seconds: Double) {
        guard presentation.isControlEnabled else { return }
        guard seconds.isFinite else { return }
        pendingSeekPosition = max(0, seconds)
        pendingSeekStartedAt = Date()
        updatePresentationFromLatestInfo()
        enqueueTransport(.seek(seconds))
    }

    func setVolume(_ volume: Double) {
        guard presentation.isControlEnabled else { return }
        let clamped = max(0, min(1, volume))
        pendingVolume = clamped
        pendingVolumeStartedAt = Date()
        updatePresentationFromLatestInfo()

        volumeWriteTask?.cancel()
        let bridge = self.bridge
        let queue = controlQueue
        volumeWriteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let success = await Self.performControl(.volume(clamped), bridge: bridge, on: queue)
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                if !success {
                    self.pendingVolume = nil
                    self.pendingVolumeStartedAt = nil
                    self.logControlFailureIfNeeded(.volume(clamped))
                }
                self.schedulePoll()
            }
        }
    }

    func setPlaybackOrderMode(_ mode: PlaybackOrderMode) {
        setAppleMusicPlaybackMode(AppleMusicPlaybackMode(localMode: mode))
    }

    func setAppleMusicPlaybackMode(_ mode: AppleMusicPlaybackMode) {
        guard presentation.isControlEnabled else { return }
        guard pendingPlaybackMode != mode else { return }
        let actualMode = latestInfo.map {
            AppleMusicPlaybackMode(shuffleEnabled: $0.shuffleEnabled, repeatMode: $0.songRepeat)
        }
        guard actualMode != mode || pendingPlaybackMode != nil else { return }

        pendingPlaybackMode = mode
        pendingPlaybackModeStartedAt = Date()
        updatePresentationFromLatestInfo()

        modeWriteTask?.cancel()
        let bridge = self.bridge
        let queue = controlQueue
        modeWriteTask = Task { [weak self] in
            let success = await Self.performControl(.playbackMode(mode), bridge: bridge, on: queue)
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                if !success {
                    self.pendingPlaybackMode = nil
                    self.pendingPlaybackModeStartedAt = nil
                    self.logControlFailureIfNeeded(.playbackMode(mode))
                }
                self.schedulePoll()
            }
        }
    }

    // MARK: - Polling (background AppleScript + main-thread state update)

    private func schedulePoll() {
        guard pollTimer != nil, !isPollInFlight, !automationAccess.isBusy else { return }
        if let nextBlockedPermissionCheck, !automationAccess.state.permitsAppleEvents,
           ContinuousClock().now < nextBlockedPermissionCheck {
            return
        }
        isPollInFlight = true

        let bridge = self.bridge
        let generation = pollGeneration
        let revision = automationAccess.revision
        pollQueue.async { [weak self] in
            let result = bridge.fetchFullInfoResult()
            Task { @MainActor [weak self] in
                guard let self, self.pollGeneration == generation else { return }
                self.isPollInFlight = false
                guard self.automationAccess.revision == revision else { return }
                self.handlePollResult(result, permissionRevision: revision)
            }
        }
    }

    private func handlePollResult(_ result: AppleMusicBridge.FetchResult, permissionRevision: UInt64) {
        switch result {
        case .success(let info):
            automationAccess.acceptRuntimeStatus(.allowed, revision: permissionRevision)
            nextBlockedPermissionCheck = nil
            if let title = info.title, !title.isEmpty {
                consecutiveFailureCount = 0
                consecutiveProcessMissingCount = 0
                lastPollFailureReason = nil
                lastPollFailureWarningSignature = nil
                transitionConnectionState(to: .runningHasData, reason: "valid now playing data")
                handlePolledInfo(info)
            } else {
                handleTransientPollFailure(.noNowPlayingData, snapshot: info)
            }
        case .failure(let issue):
            switch issue {
            case .appNotRunning:
                nextBlockedPermissionCheck = nil
                handleTransientPollFailure(.processNotRunning, snapshot: nil)
            case .automationUnavailable(let state):
                automationAccess.acceptRuntimeStatus(state, revision: permissionRevision)
                // Back off while blocked; the probe is silent, with no AppleScript send.
                nextBlockedPermissionCheck = ContinuousClock().now.advanced(by: .seconds(5))
                presentAutomationUnavailable(state)
            case .emptyResponse, .invalidResponse:
                handleTransientPollFailure(.emptyResponse, snapshot: nil)
            case .noNowPlayingData(let snapshot):
                automationAccess.acceptRuntimeStatus(.allowed, revision: permissionRevision)
                nextBlockedPermissionCheck = nil
                handleTransientPollFailure(.noNowPlayingData, snapshot: snapshot)
            case .busy(let message):
                handleTransientPollFailure(.busy(message), snapshot: nil)
            case .timeout(let message):
                handleTransientPollFailure(.timeout(message), snapshot: nil)
            case .scriptError(let message):
                handleTransientPollFailure(.scriptExecutionFailed(message), snapshot: nil)
            }
        }
    }

    private func handleTransientPollFailure(
        _ reason: PollFailureReason,
        snapshot: AppleMusicBridge.NowPlayingInfo?
    ) {
        consecutiveFailureCount += 1
        if reason == .processNotRunning {
            consecutiveProcessMissingCount += 1
        } else {
            consecutiveProcessMissingCount = 0
        }
        lastPollFailureReason = reason

        logPollFailure(reason)

        if shouldTransitionToDisconnected(for: reason) {
            handleDisconnectedPoll(reason: reason)
            return
        }

        if shouldTransitionToTemporaryUnavailable() {
            transitionConnectionState(to: .runningTemporarilyUnavailable, reason: reason.logDescription)
        }
        preserveLastKnownPresentationDuringFailure(reason: reason, snapshot: snapshot)
    }

    private func logPollFailure(_ reason: PollFailureReason) {
        let message = "[AMAdapter] poll failure reason=\(reason.logDescription) consecutiveFailures=\(consecutiveFailureCount) consecutiveProcessMissing=\(consecutiveProcessMissingCount)"

        if reason == .noNowPlayingData {
            // Music.app can be running with no active item on launch or after playback stops.
            // Treat that as an idle state; per-second warnings drown out real failures.
            if LogConfig.playbackStatsVerbose {
                Log.debug(message, category: .playback)
            }
            return
        }

        let now = Date()
        let signature = reason.diagnosticCode
        let reasonChanged = lastPollFailureWarningSignature != signature
        let reachedTemporaryThreshold = consecutiveFailureCount == temporaryUnavailableThreshold
        let reachedDisconnectedThreshold: Bool
        if reason == .processNotRunning {
            reachedDisconnectedThreshold = consecutiveProcessMissingCount == processMissingDisconnectThreshold
        } else {
            reachedDisconnectedThreshold = consecutiveFailureCount == disconnectedFailureThreshold
        }
        let repeatWindowElapsed = now.timeIntervalSince(lastPollFailureWarningAt) >= repeatedPollFailureWarningInterval

        if reasonChanged || reachedTemporaryThreshold || reachedDisconnectedThreshold || repeatWindowElapsed {
            lastPollFailureWarningAt = now
            lastPollFailureWarningSignature = signature
            Log.warning(message, category: .playback)
        } else if LogConfig.playbackStatsVerbose {
            Log.debug(message, category: .playback)
        }
    }

    private func shouldTransitionToTemporaryUnavailable() -> Bool {
        latestInfo == nil || consecutiveFailureCount >= temporaryUnavailableThreshold
    }

    private func shouldTransitionToDisconnected(for reason: PollFailureReason) -> Bool {
        if reason == .processNotRunning {
            return connectionState == .disconnected
                || consecutiveProcessMissingCount >= processMissingDisconnectThreshold
        }
        return consecutiveFailureCount >= disconnectedFailureThreshold
    }

    private func preserveLastKnownPresentationDuringFailure(
        reason: PollFailureReason,
        snapshot: AppleMusicBridge.NowPlayingInfo?
    ) {
        if latestInfo != nil, presentation.source == .appleMusic, presentation.hasTrack {
            var stalePresentation = presentation
            stalePresentation.externalConnectionState = .runningTemporarilyUnavailable
            updatePresentationIfNeeded(stalePresentation)
            return
        }

        let fallbackInfo = snapshot ?? AppleMusicBridge.NowPlayingInfo(state: .unknown)
        updateUnavailablePresentation(
            from: fallbackInfo,
            titleKey: reason.temporaryTitleKey,
            connectionState: .runningTemporarilyUnavailable
        )
    }

    private func presentAutomationUnavailable(_ state: AppleMusicAccessState) {
        let titleKey = ExternalPlaybackAccessCopy.runtimeTitleKey(state)
        guard presentation.emptyTitleKey != titleKey
            || presentation.isControlEnabled
            || presentation.isVolumeControlEnabled
            || presentation.isPlaybackModeControlEnabled
        else { return }
        resetDisconnectedPlayback()
        controlTask?.cancel()
        controlTask = nil
        volumeWriteTask?.cancel()
        volumeWriteTask = nil
        modeWriteTask?.cancel()
        modeWriteTask = nil
        queuedTransport.removeAll()
        isTransportControlInFlight = false
        pendingVolume = nil
        pendingVolumeStartedAt = nil
        pendingPlaybackMode = nil
        pendingPlaybackModeStartedAt = nil
        var empty = NowPlayingPresentation.emptyAppleMusic
        empty.externalConnectionState = .disconnected
        empty.emptyTitleKey = titleKey
        empty.isControlEnabled = false
        empty.isVolumeControlEnabled = false
        empty.isPlaybackModeControlEnabled = false
        transitionConnectionState(to: .disconnected, reason: "automation unavailable")
        updatePresentationIfNeeded(empty)
    }

    private func resetDisconnectedPlayback() {
        latestInfo = nil
        latestRawMetadata = nil
        resolvedRawMetadata = nil
        latestEffectiveMetadata = nil
        latestMatchResult = nil
        latestMatchedTrack = nil
        resolvedLyricsText = nil
        autoLyricsLookupState = .idle
        latestIdentity = nil
        displayedArtwork = .none
        pendingArtworkIdentity = nil
        resolutionTask?.cancel()
        resolutionTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        clearPendingTransport()
    }

    private func handleDisconnectedPoll(reason: PollFailureReason) {
        resetDisconnectedPlayback()
        var empty = NowPlayingPresentation.emptyAppleMusic
        empty.externalConnectionState = .disconnected
        empty.emptyTitleKey = reason.disconnectedTitleKey
        empty.isControlEnabled = true
        empty.isVolumeControlEnabled = false
        empty.isPlaybackModeControlEnabled = false
        transitionConnectionState(to: .disconnected, reason: reason.logDescription)
        updatePresentationIfNeeded(empty)
    }

    private func handlePolledInfo(_ info: AppleMusicBridge.NowPlayingInfo) {
        latestInfo = info

        guard let title = info.title, !title.isEmpty else { return }

        let raw = ExternalPlaybackRawMetadata(
            source: .appleMusic,
            persistentID: info.persistentID,
            title: title,
            artist: info.artist ?? "",
            album: info.album,
            duration: info.duration
        )
        let identity = raw.stableKey
        let didChangeTrack = latestIdentity != identity
        if didChangeTrack {
            cancelPerTrackTasks()
            resolutionTask?.cancel()
            resolutionTask = nil
            Log.info("[AMAdapter] event=track identity=\(identity) title=\(raw.title) artist=\(raw.artist) album=\(raw.album ?? "") duration=\(raw.duration)", category: .playback)
            latestIdentity = identity
            // Do NOT immediately clear resolvedRawMetadata and resolvedLyricsText
            latestEffectiveMetadata = nil
            latestMatchResult = nil
            latestMatchedTrack = nil
            autoLyricsLookupState = .idle
            pendingArtworkIdentity = identity
            displayedArtwork = .none
        }

        latestRawMetadata = raw
        reconcilePendingExternalState(with: info)
        updatePresentationFromLatestInfo()
        startResolutionIfNeeded(for: info, raw: raw, identity: identity)
    }

    private func startResolutionIfNeeded(
        for info: AppleMusicBridge.NowPlayingInfo,
        raw: ExternalPlaybackRawMetadata,
        identity: String
    ) {
        let needsArtwork = displayedArtwork.identity != identity
        guard resolvedRawMetadata != raw || needsArtwork else { return }
        guard resolutionTask == nil, lyricsTask == nil else { return }

        let metadataStore = self.metadataStore
        let libraryTracks = libraryTracksProvider()
        resolutionTask = Task { [weak self] in
            let resolution = await metadataStore.resolve(raw: raw, libraryTracks: libraryTracks)
            let preferredLyrics: (text: String, source: String)?
            if metadataStore.hasManualLyricsDecision(for: identity) {
                preferredLyrics = nil
            } else {
                switch await MusicAppLyricsCache.shared.lookup(title: raw.title, artist: raw.artist, duration: raw.duration) {
                case .wordTimed(let ttml):
                    preferredLyrics = (ttml, "musicAppCache")
                case .lineTimed:
                    preferredLyrics = nil
                    Log.debug("[AMAdapter] skipping line-timed Music.app lyrics", category: .lyrics)
                case .missing:
                    let text = await resolution.matchedTrack?.loadTTMLLyricsOffMainIfNeeded()
                    preferredLyrics = LyricsFormatSupport.normalizedTTMLText(text).map { ($0, "localLibrary") }
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.resolutionTask = nil
                guard self.latestIdentity == identity, self.latestRawMetadata == raw else { return }
                self.applyResolution(
                    resolution,
                    info: info,
                    identity: identity,
                    preferredLyrics: preferredLyrics
                )
            }
        }
    }

    private func applyResolution(
        _ resolution: ExternalPlaybackResolution,
        info: AppleMusicBridge.NowPlayingInfo,
        identity: String,
        preferredLyrics: (text: String, source: String)?
    ) {
        let didResolveDifferentRaw = resolvedRawMetadata != resolution.raw
        latestEffectiveMetadata = resolution.effective
        latestMatchResult = resolution.matchResult
        latestMatchedTrack = resolution.matchedTrack

        let manualLyrics = metadataStore.manualLyrics(for: identity)
        let hasManualDecision = metadataStore.hasManualLyricsDecision(for: identity)
        let autoLyrics = (!hasManualDecision && preferredLyrics == nil && resolution.cacheRecord.lyricsSource == "networkOriginalV2")
            ? metadataStore.cachedAutoLyrics(for: identity)
            : nil
        let newLyricsText = hasManualDecision
            ? manualLyrics
            : (preferredLyrics?.text ?? autoLyrics)

        if hasManualDecision || newLyricsText != nil {
            resolvedRawMetadata = resolution.raw
            resolvedLyricsSource = hasManualDecision ? "userLyrics" : (preferredLyrics?.source ?? "automaticLyricsCache")
            resolvedLyricsText = newLyricsText
            autoLyricsLookupState = .idle
            updatePresentationFromLatestInfo()
        } else {
            // Check if we can search online
            let canSearch = !resolution.effective.title.isEmpty
                && (lyricsSearchTimestamps[identity] == nil || Date().timeIntervalSince(lyricsSearchTimestamps[identity]!) >= 30)
            if !canSearch {
                resolvedRawMetadata = resolution.raw
                resolvedLyricsText = nil
                autoLyricsLookupState = .noResults
                updatePresentationFromLatestInfo()
            } else {
                resolveLyricsIfNeeded(
                    for: info,
                    identity: identity,
                    effective: resolution.effective,
                    localLyrics: nil,
                    localLyricsSource: nil,
                    matchedTrack: resolution.matchedTrack
                )
            }
        }

        logLocalMatchResolution(
            resolution,
            identity: identity,
            localLyricsSource: preferredLyrics?.source == "localLibrary" ? "ttmlLyricsFile" : nil,
            manualLyricsAvailable: manualLyrics != nil,
            cachedAutoLyricsAvailable: autoLyrics != nil
        )

        if didResolveDifferentRaw {
            startArtworkResolution(
                for: info,
                identity: identity,
                effective: resolution.effective,
                matchedTrack: resolution.matchedTrack,
                manualOverrideArtwork: metadataStore.cachedArtwork(for: identity, source: "manualOverride"),
                cachedNetworkArtwork: metadataStore.cachedNetworkArtwork(for: identity)
            )
        }
    }

    private func cancelPerTrackTasks() {
        lyricsTask?.cancel()
        lyricsTask = nil
        artworkTask?.cancel()
        artworkTask = nil
    }

    private func updateEmptyPlayingPresentation(from info: AppleMusicBridge.NowPlayingInfo) {
        updateUnavailablePresentation(
            from: info,
            titleKey: "apple_music.not_playing",
            connectionState: .runningTemporarilyUnavailable
        )
    }

    private func updateUnavailablePresentation(
        from info: AppleMusicBridge.NowPlayingInfo,
        titleKey: String,
        connectionState: ExternalPlaybackConnectionState
    ) {
        lyricsTask?.cancel()
        lyricsTask = nil
        var empty = NowPlayingPresentation.emptyAppleMusic
        empty.externalConnectionState = connectionState
        empty.emptyTitleKey = titleKey
        empty.volume = visibleVolume(actual: Double(info.volume) / 100)
        empty.isPlaying = visibleIsPlaying(actual: info.state == .playing)
        empty.currentTime = visiblePosition(actual: info.position)
        empty.isControlEnabled = true
        empty.appleMusicPlaybackMode = visiblePlaybackMode(actual: AppleMusicPlaybackMode(
            shuffleEnabled: info.shuffleEnabled,
            repeatMode: info.songRepeat
        ))
        updatePresentationIfNeeded(empty)
    }

    private func updatePresentationFromLatestInfo() {
        guard let info = latestInfo,
              let title = info.title,
              !title.isEmpty,
              let identity = latestIdentity else {
            return
        }

        let resolvedTrackIdentity = resolvedRawMetadata?.stableKey
        let isTransitioning = latestIdentity != nil
            && resolvedTrackIdentity != nil
            && latestIdentity != resolvedTrackIdentity

        let finalLyricsText = isTransitioning ? nil : resolvedLyricsText
        let finalLyricsIdentity = isTransitioning ? resolvedTrackIdentity : (resolvedTrackIdentity ?? identity)
        // While the new track's lyrics/offset are still resolving, keep the
        // renderer paused so stale (previous-track) lyrics don't animate - but do
        // NOT freeze the time at the previous track's last position. Letting the
        // time follow the new track means the lyrics land on the correct line the
        // instant the new lyrics arrive, instead of staying stuck at the position
        // the user switched away from.
        let finalLyricsIsPlaying = isTransitioning ? false : nil
        let finalLyricsCurrentTimeOverride: Double? = nil

        let actualMode = AppleMusicPlaybackMode(
            shuffleEnabled: info.shuffleEnabled,
            repeatMode: info.songRepeat
        )
        let mode = visiblePlaybackMode(actual: actualMode)
        let volume = visibleVolume(actual: Double(info.volume) / 100)
        let raw = latestRawMetadata
        let effective = latestEffectiveMetadata
        let override = metadataStore.override(for: identity)
        let matchedTrack = latestMatchedTrack

        let displayTitle = nonEmpty(override?.title)
            ?? matchedTrack?.title
            ?? effective?.title
            ?? raw?.title
            ?? title
        let displayArtist = nonEmpty(override?.artist)
            ?? matchedTrack?.artist
            ?? effective?.artist
            ?? raw?.artist
            ?? (info.artist ?? "")
        let displayAlbum = nonEmpty(override?.album)
            ?? nonEmpty(matchedTrack?.album)
            ?? effective?.album
            ?? raw?.album
            ?? info.album
        let displayedArtworkForPresentation = displayedArtwork
        let isArtworkLoading = pendingArtworkIdentity == identity
        let artworkDataChecksum = displayedArtworkForPresentation.data?.isEmpty == false
            ? displayedArtworkForPresentation.checksum
            : nil

        let externalLyricsTimeOffsetMs = override?.lyricsTimeOffsetMs ?? matchedTrack?.lyricsTimeOffsetMs
        var newPresentation = NowPlayingPresentation(
            source: .appleMusic,
            localTrack: matchedTrack,
            title: displayTitle,
            artist: displayArtist,
            album: displayAlbum,
            artworkData: displayedArtworkForPresentation.data,
            artworkDataChecksum: artworkDataChecksum,
            artworkIdentity: displayedArtworkForPresentation.presentationIdentity(checksum: artworkDataChecksum),
            artworkDisplayTrackID: displayedArtworkForPresentation.displayTrackID,
            isArtworkLoading: isArtworkLoading,
            duration: info.duration,
            currentTime: visiblePosition(actual: info.position),
            isPlaying: visibleIsPlaying(actual: info.state == .playing),
            volume: volume,
            lyricsText: finalLyricsText,
            lyricsIdentity: finalLyricsIdentity,
            appleMusicPlaybackMode: mode,
            externalStableKey: identity,
            externalRawTitle: raw?.title ?? title,
            externalRawArtist: raw?.artist ?? info.artist,
            externalRawAlbum: raw?.album ?? info.album,
            externalEffectiveTitle: effective?.title,
            externalEffectiveArtist: effective?.artist,
            externalEffectiveAlbum: effective?.album,
            externalUsesOverride: effective?.usesOverride ?? false,
            externalMatchConfidence: latestMatchResult?.confidence,
            externalLyricsStatusMessage: externalLyricsStatusMessage(for: finalLyricsText),
            externalConnectionState: connectionState,
            externalLyricsTimeOffsetMs: externalLyricsTimeOffsetMs,
            lyricsIsPlaying: finalLyricsIsPlaying,
            lyricsCurrentTimeOverride: finalLyricsCurrentTimeOverride,
            isControlEnabled: true,
            isSeekEnabled: info.duration > 0,
            isVolumeControlEnabled: true,
            isPlaybackModeControlEnabled: true,
            emptyTitleKey: "apple_music.not_playing"
        )

        var musicAttributes: [String: MusicMetadataValue] = [:]
        if let value = info.albumArtist, !value.isEmpty { musicAttributes["albumArtistName"] = .string(value) }
        if let value = info.genre, !value.isEmpty { musicAttributes["genreNames"] = .array([.string(value)]) }
        if let value = info.composer, !value.isEmpty { musicAttributes["composerName"] = .string(value) }
        if info.trackNumber > 0 { musicAttributes["trackNumber"] = .number(Double(info.trackNumber)) }
        if info.year > 0 { musicAttributes["releaseYear"] = .number(Double(info.year)) }
        if let value = info.discNumber, value > 0 { musicAttributes["discNumber"] = .number(Double(value)) }
        newPresentation.metadataSources = [
            "title": nonEmpty(override?.title) != nil ? "userMetadata" : (matchedTrack != nil ? "localLibrary" : "appleMusicBridge"),
            "artist": nonEmpty(override?.artist) != nil ? "userMetadata" : (matchedTrack != nil ? "localLibrary" : "appleMusicBridge"),
            "album": nonEmpty(override?.album) != nil ? "userMetadata" : (matchedTrack != nil ? "localLibrary" : "appleMusicBridge"),
            "artwork": displayedArtworkForPresentation.logSource,
            "lyrics": metadataStore.hasManualLyricsDecision(for: identity) ? "userLyrics" : (isTransitioning || finalLyricsText == nil ? "none" : (resolvedLyricsSource ?? "automaticLyrics")),
            "metadata": "appleMusicBridge"
        ]
        newPresentation.externalMusicAttributes = musicAttributes
        updatePresentationIfNeeded(newPresentation)
    }

    private func reconcilePendingExternalState(with info: AppleMusicBridge.NowPlayingInfo) {
        let actualMode = AppleMusicPlaybackMode(
            shuffleEnabled: info.shuffleEnabled,
            repeatMode: info.songRepeat
        )
        if let pendingPlaybackMode {
            if pendingPlaybackMode == actualMode || isExpired(pendingPlaybackModeStartedAt, seconds: 5) {
                self.pendingPlaybackMode = nil
                pendingPlaybackModeStartedAt = nil
            }
        }

        if let pendingIsPlaying {
            if pendingIsPlaying == (info.state == .playing) || isExpired(pendingIsPlayingStartedAt, seconds: 4) {
                self.pendingIsPlaying = nil
                pendingIsPlayingStartedAt = nil
            }
        }

        if pendingSeekPosition != nil {
            let expected = visiblePosition(actual: info.position)
            if abs(info.position - expected) < 1.5 || isExpired(pendingSeekStartedAt, seconds: 4) {
                pendingSeekPosition = nil
                pendingSeekStartedAt = nil
            }
        }

        if let pendingVolume {
            let actualVolume = Double(info.volume) / 100
            if abs(pendingVolume - actualVolume) < 0.015 || isExpired(pendingVolumeStartedAt, seconds: 5) {
                self.pendingVolume = nil
                pendingVolumeStartedAt = nil
            }
        }
    }

    private func visiblePlaybackMode(actual: AppleMusicPlaybackMode) -> AppleMusicPlaybackMode {
        pendingPlaybackMode ?? actual
    }

    private func visibleVolume(actual: Double) -> Double {
        pendingVolume ?? actual
    }

    private func visibleIsPlaying(actual: Bool) -> Bool {
        pendingIsPlaying ?? actual
    }

    /// The seek target, advanced by the time since the seek while playing.
    private func visiblePosition(actual: Double) -> Double {
        guard let pendingSeekPosition, let pendingSeekStartedAt else { return actual }
        let isPlaying = visibleIsPlaying(actual: latestInfo?.state == .playing)
        return pendingSeekPosition + (isPlaying ? Date().timeIntervalSince(pendingSeekStartedAt) : 0)
    }

    private func setPendingIsPlaying(_ isPlaying: Bool) {
        pendingIsPlaying = isPlaying
        pendingIsPlayingStartedAt = Date()
        updatePresentationFromLatestInfo()
    }

    private func clearPendingTransport() {
        pendingIsPlaying = nil
        pendingIsPlayingStartedAt = nil
        pendingSeekPosition = nil
        pendingSeekStartedAt = nil
    }

    private func isExpired(_ date: Date?, seconds: TimeInterval) -> Bool {
        guard let date else { return true }
        return Date().timeIntervalSince(date) > seconds
    }

    private func updatePresentationIfNeeded(_ newPresentation: NowPlayingPresentation) {
        guard !newPresentation.isEffectivelyEqual(to: presentation) else { return }
        presentation = newPresentation
    }

    // MARK: - Artwork

    private func startArtworkResolution(
        for info: AppleMusicBridge.NowPlayingInfo,
        identity: String,
        effective: ExternalPlaybackEffectiveMetadata,
        matchedTrack: Track?,
        manualOverrideArtwork: Data?,
        cachedNetworkArtwork: Data?
    ) {
        let bridge = self.bridge
        let resolver = self.artworkResolver
        let metadataStore = self.metadataStore
        let matchedTrackID = matchedTrack?.id
        let localMatchedTrackID = matchedTrack?.id

        if manualOverrideArtwork == nil,
           displayedArtwork.identity == identity,
           displayedArtwork.source == .appleMusic,
           displayedArtwork.data?.isEmpty == false {
            pendingArtworkIdentity = nil
            Log.info(
                "[AMAdapter] artwork finalSource=appleMusicArtwork identity=\(identity.prefix(16)) action=keep-existing",
                category: .playback
            )
            updatePresentationFromLatestInfo()
            return
        }

        pendingArtworkIdentity = identity
        updatePresentationFromLatestInfo()

        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let self else { return }

            if let manualOverrideArtwork, !manualOverrideArtwork.isEmpty {
                let displayTrackID = NowPlayingPresentation.externalArtworkDisplayUUID(for: identity)
                let didCommit = await self.prepareAndCommitArtwork(
                    manualOverrideArtwork,
                    source: .manualOverride,
                    identity: identity,
                    displayTrackID: displayTrackID
                )
                if didCommit {
                    await MainActor.run {
                        metadataStore.updateArtworkSource("manualOverride", for: identity)
                    }
                }
                return
            }

            let directSnapshot = await Task.detached(priority: .utility) {
                bridge.fetchCurrentArtworkSnapshot()
            }.value
            guard !Task.isCancelled else { return }
            var directArtworkCommitted = false
            
            if let directSnapshot, !directSnapshot.data.isEmpty {
                if self.artworkSnapshot(directSnapshot.info, matchesExpectedInfo: info, identity: identity) {
                    let displayTrackID = NowPlayingPresentation.externalArtworkDisplayUUID(for: identity)
                    let didCommit = await self.prepareAndCommitArtwork(
                        directSnapshot.data,
                        source: .appleMusic,
                        identity: identity,
                        displayTrackID: displayTrackID
                    )
                    if didCommit {
                        await MainActor.run {
                            metadataStore.updateArtworkSource("appleMusicArtwork", for: identity)
                        }
                    }
                    directArtworkCommitted = true
                } else {
                    Log.info(
                        "[AMAdapter] artwork source=appleMusicArtwork identity=\(identity.prefix(16)) result=stale actual=\(self.artworkSnapshotDebugIdentity(for: directSnapshot.info).prefix(32)) - continuing to fallbacks",
                        category: .playback
                    )
                }
            }

            if directArtworkCommitted {
                return
            }
            Log.info(
                "[AMAdapter] artwork source=appleMusicArtwork identity=\(identity.prefix(16)) result=unavailable fallback=enabled",
                category: .playback
            )

            let localArtwork = await matchedTrack?.loadArtworkDataOffMainIfNeeded()
            guard !Task.isCancelled else { return }
            if let localArtwork, !localArtwork.isEmpty {
                let displayTrackID = matchedTrackID ?? NowPlayingPresentation.externalArtworkDisplayUUID(for: identity)
                let didCommit = await self.prepareAndCommitArtwork(
                    localArtwork,
                    source: .localLibrary,
                    identity: identity,
                    displayTrackID: displayTrackID
                )
                if didCommit {
                    await MainActor.run {
                        metadataStore.updateArtworkSource("localMatchedArtwork", for: identity)
                        Log.info(
                            "[AMAdapter] artwork fallbackSource=localMatchedArtwork identity=\(identity.prefix(16)) trackID=\(localMatchedTrackID?.uuidString ?? "nil") skipOnlineFallback=true",
                            category: .playback
                        )
                    }
                }
                return
            } else if let localMatchedTrackID {
                Log.info(
                    "[AMAdapter] artwork local match trackID=\(localMatchedTrackID) identity=\(identity.prefix(16)) missing=artwork fallback=enabled",
                    category: .playback
                )
            }

            if let cachedNetworkArtwork, !cachedNetworkArtwork.isEmpty,
               metadataStore.cachedArtwork(for: identity, source: "onlineFallbackV2") != nil {
                let displayTrackID = NowPlayingPresentation.externalArtworkDisplayUUID(for: identity)
                let didCommit = await self.prepareAndCommitArtwork(
                    cachedNetworkArtwork,
                    source: .network,
                    identity: identity,
                    displayTrackID: displayTrackID
                )
                if didCommit {
                    await MainActor.run {
                        metadataStore.updateArtworkSource("onlineFallbackV2", for: identity)
                    }
                }
                return
            }

            let networkArtwork = await resolver.resolveNetworkArtwork(
                identity: identity,
                title: info.title ?? effective.title,
                artist: info.artist ?? effective.artist,
                album: info.album ?? effective.album
            )
            guard !Task.isCancelled else { return }
            if let networkArtwork, !networkArtwork.isEmpty {
                let displayTrackID = NowPlayingPresentation.externalArtworkDisplayUUID(for: identity)
                let didCommit = await self.prepareAndCommitArtwork(
                    networkArtwork,
                    source: .network,
                    identity: identity,
                    displayTrackID: displayTrackID
                )
                if didCommit {
                    await MainActor.run {
                        _ = metadataStore.storeNetworkArtwork(networkArtwork, for: identity, source: "onlineFallbackV2")
                    }
                }
                return
            }

            await MainActor.run {
                self.commitArtworkResolutionFinishedWithoutArtwork(identity: identity)
            }
        }
    }

    private nonisolated func artworkSnapshot(
        _ actual: AppleMusicBridge.NowPlayingInfo,
        matchesExpectedInfo expected: AppleMusicBridge.NowPlayingInfo,
        identity: String
    ) -> Bool {
        guard let actualTitle = actual.title, !actualTitle.isEmpty else { return false }
        let actualStableKey = externalStableKey(
            source: .appleMusic,
            persistentID: actual.persistentID,
            title: actualTitle,
            artist: actual.artist ?? "",
            duration: actual.duration
        )
        guard actualStableKey == identity else { return false }

        let expectedTitle = ExternalPlaybackTextNormalizer.normalizedKey(expected.title ?? "")
        let actualTitleKey = ExternalPlaybackTextNormalizer.normalizedKey(actualTitle)
        let expectedArtist = ExternalPlaybackTextNormalizer.normalizedKey(expected.artist ?? "")
        let actualArtist = ExternalPlaybackTextNormalizer.normalizedKey(actual.artist ?? "")
        let durationMatches = expected.duration <= 0
            || actual.duration <= 0
            || abs(expected.duration - actual.duration) <= 2
        return !expectedTitle.isEmpty
            && expectedTitle == actualTitleKey
            && expectedArtist == actualArtist
            && durationMatches
    }

    private nonisolated func artworkSnapshotDebugIdentity(
        for info: AppleMusicBridge.NowPlayingInfo
    ) -> String {
        guard let title = info.title, !title.isEmpty else { return "missing-title" }
        return externalStableKey(
            source: .appleMusic,
            persistentID: info.persistentID,
            title: title,
            artist: info.artist ?? "",
            duration: info.duration
        )
    }

    private nonisolated func externalStableKey(
        source: PlaybackSource,
        persistentID: String?,
        title: String,
        artist: String,
        duration: Double
    ) -> String {
        if let persistentID, !persistentID.isEmpty {
            return "\(source.rawValue):pid:\(persistentID)"
        }
        let normalizedTitle = ExternalPlaybackTextNormalizer.normalizedKey(title)
        let normalizedArtist = ExternalPlaybackTextNormalizer.normalizedKey(artist)
        let durationBucket = Int((duration / 2).rounded()) * 2
        return "\(source.rawValue):meta:\(normalizedTitle)|\(normalizedArtist)|\(durationBucket)"
    }

    private func prepareAndCommitArtwork(
        _ data: Data,
        source: ResolvedArtwork.Source,
        identity: String,
        displayTrackID: UUID
    ) async -> Bool {
        guard !data.isEmpty else {
            await MainActor.run {
                self.commitArtworkResolutionFinishedWithoutArtwork(identity: identity)
            }
            return false
        }

        _ = await ArtworkAssetStore.shared.snapshot(
            trackID: displayTrackID,
            artworkData: data,
            fullImageMaxPixelSize: 1_024
        )
        guard !Task.isCancelled else { return false }
        return await MainActor.run {
            self.commitArtwork(
                data,
                source: source,
                identity: identity,
                displayTrackID: displayTrackID
            )
        }
    }

    private func commitArtwork(
        _ data: Data,
        source: ResolvedArtwork.Source,
        identity: String,
        displayTrackID: UUID
    ) -> Bool {
        guard latestIdentity == identity else {
            let skippedLatest = latestIdentity.map { String($0.prefix(16)) } ?? "nil"
            Log.info(
                "[AMAdapter] artwork source=\(source.logSource) identity=\(identity.prefix(16)) result=stale skippedLatest=\(skippedLatest)",
                category: .playback
            )
            return false
        }
        pendingArtworkIdentity = nil
        displayedArtwork = ResolvedArtwork(
            identity: identity,
            source: source,
            data: data,
            displayTrackID: displayTrackID
        )
        Log.info(
            "[AMAdapter] artwork finalSource=\(source.logSource) identity=\(identity.prefix(16)) bytes=\(data.count) checksum=\(displayedArtwork.checksum)",
            category: .playback
        )
        updatePresentationFromLatestInfo()
        return true
    }

    private func commitArtworkResolutionFinishedWithoutArtwork(identity: String) {
        guard latestIdentity == identity else { return }
        pendingArtworkIdentity = nil
        displayedArtwork = ResolvedArtwork(identity: identity, source: .none, data: nil, displayTrackID: nil)
        Log.info(
            "[AMAdapter] artwork finalSource=failed/noArtwork identity=\(identity.prefix(16))",
            category: .playback
        )
        updatePresentationFromLatestInfo()
    }

    // MARK: - Lyrics

    private func resolveLyricsIfNeeded(
        for info: AppleMusicBridge.NowPlayingInfo,
        identity: String,
        effective: ExternalPlaybackEffectiveMetadata,
        localLyrics: String?,
        localLyricsSource: String?,
        matchedTrack: Track?
    ) {
        guard !effective.title.isEmpty else { return }
        guard lyricsTask == nil else { return }

        // Throttle re-search to avoid hammering the server on every poll
        if let lastSearch = lyricsSearchTimestamps[identity],
           Date().timeIntervalSince(lastSearch) < 30 {
            return
        }
        lyricsSearchTimestamps[identity] = Date()

        Log.info("[AMAdapter] resolveLyrics: starting auto search for '\(effective.title)' identity=\(identity.prefix(16))", category: .lyrics)

        let metadataStore = self.metadataStore
        let lyricsSearchCoordinator = self.lyricsSearchCoordinator
        let amllDBService = self.amllDBService
        lyricsTask = Task { [weak self] in
            let result = await LyricsSearchHelper.searchAndFetchAutomaticallyMatchedLyrics(
                title: info.title ?? effective.title,
                artist: info.artist ?? effective.artist,
                album: info.album ?? effective.album,
                duration: info.duration > 0 ? info.duration : nil,
                searchCoordinator: lyricsSearchCoordinator,
                amllDBService: amllDBService
            )
            guard !Task.isCancelled else {
                Log.debug("[AMAdapter] resolveLyrics: task cancelled", category: .lyrics)
                return
            }
            await MainActor.run {
                guard let self else { return }
                self.lyricsTask = nil
                guard self.latestIdentity == identity else { return }

                self.resolvedRawMetadata = self.latestRawMetadata

                if let ttml = result.ttml, !ttml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    metadataStore.storeNetworkLyrics(ttml, for: identity, source: "networkOriginalV2")
                    self.resolvedLyricsSource = result.fetchedCandidate?.source ?? "automaticLyrics"
                    self.resolvedLyricsText = ttml
                    self.autoLyricsLookupState = .idle
                    Log.info(
                        "[AMAdapter] resolveLyrics: auto search succeeded, length=\(ttml.count), candidate='\(result.fetchedCandidate?.title ?? "unknown")', source=\(result.fetchedCandidate?.source ?? "unknown")",
                        category: .lyrics
                    )
                } else {
                    switch result.status {
                    case .noLyrics:
                        self.autoLyricsLookupState = .noResults
                    case .noCandidates:
                        self.autoLyricsLookupState = .noResults
                    case .thresholdRejected:
                        let bestScore = result.topCandidate?.normalizedScore ?? 0
                        let threshold = result.threshold ?? LyricsSearchHelper.automaticMatchMinimumScore
                        self.autoLyricsLookupState = .thresholdRejected(bestScore: bestScore, threshold: threshold)
                    case .allCandidatesFailed:
                        self.autoLyricsLookupState = .allCandidatesFailed
                    case .matched:
                        self.autoLyricsLookupState = .idle
                    }
                    self.resolvedLyricsText = nil
                }

                self.updatePresentationFromLatestInfo()
            }
        }
    }

    private func externalLyricsStatusMessage(for lyricsText: String?) -> String? {
        guard lyricsText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return nil }
        switch autoLyricsLookupState {
        case .idle:
            return nil
        case .noResults:
            return "未搜到任何歌词候选"
        case .thresholdRejected(let bestScore, let threshold):
            return "已搜到候选，但最高匹配分 \(Int(bestScore.rounded())) 不超过 \(Int(threshold.rounded()))，已阻止自动应用"
        case .allCandidatesFailed:
            return "已搜到候选，但未取回可用歌词"
        }
    }

    // MARK: - Controls

    /// Transport commands run one at a time. Intents that arrive meanwhile
    /// wait, and only the newest play/pause and the newest seek are kept.
    private func enqueueTransport(_ action: ControlAction) {
        if isTransportControlInFlight {
            switch action {
            case .play, .pause:
                queuedTransport.removeAll { $0.isPlayStateIntent }
            case .seek:
                queuedTransport.removeAll { $0.isSeekIntent }
            default:
                break
            }
            queuedTransport.append(action)
            return
        }
        runTransport(action)
    }

    private func runTransport(_ action: ControlAction) {
        isTransportControlInFlight = true
        // Launching Music goes through NSWorkspace on the main thread; the
        // wait for it to come up happens on the control queue.
        if case .play = action, !self.bridge.isMusicAppRunning() {
            _ = self.bridge.launchMusicApp()
        }
        let bridge = self.bridge
        let queue = controlQueue
        controlTask = Task { [weak self] in
            let success = await Self.performControl(action, bridge: bridge, on: queue)
            guard let self, !Task.isCancelled else { return }
            self.isTransportControlInFlight = false
            if !success {
                self.logControlFailureIfNeeded(action)
                if action.isPlayStateIntent || action.isSeekIntent {
                    self.clearPendingTransport()
                    self.updatePresentationFromLatestInfo()
                }
            }
            if !self.queuedTransport.isEmpty {
                self.runTransport(self.queuedTransport.removeFirst())
            } else {
                self.schedulePoll()
            }
        }
    }

    /// Hands the blocking Apple Event work to `queue`. Only the hand-off runs
    /// on the caller's actor.
    private nonisolated static func performControl(
        _ action: ControlAction,
        bridge: AppleMusicBridge,
        on queue: DispatchQueue
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: performControlBlocking(action, bridge: bridge))
            }
        }
    }

    private nonisolated static func performControlBlocking(
        _ action: ControlAction,
        bridge: AppleMusicBridge
    ) -> Bool {
        switch action {
        case .play:
            return performPlayBlocking(bridge: bridge)
        case .pause:
            return bridge.pause()
        case .next:
            return bridge.nextTrack()
        case .previous:
            return bridge.previousTrack()
        case .seek(let seconds):
            return bridge.seek(to: seconds)
        case .volume(let volume):
            return bridge.setVolume(volume)
        case .playbackMode(let mode):
            return bridge.setPlaybackMode(
                shuffleEnabled: mode.shuffleEnabled,
                repeatMode: mode.repeatMode
            )
        }
    }

    /// `play` on a playing Music is harmless, so no state read comes first.
    private nonisolated static func performPlayBlocking(bridge: AppleMusicBridge) -> Bool {
        let deadline = Date().addingTimeInterval(6)
        while !bridge.isMusicAppRunning() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return bridge.play()
    }

    private func logControlFailureIfNeeded(_ action: ControlAction) {
        let now = Date()
        guard now.timeIntervalSince(lastControlFailureLogAt) > 5 else { return }
        lastControlFailureLogAt = now
        Log.warning("[AppleMusic] control failed: \(String(describing: action))", category: .playback)
    }

    private func transitionConnectionState(
        to newState: ExternalPlaybackConnectionState,
        reason: String
    ) {
        guard connectionState != newState else { return }
        let oldState = connectionState
        connectionState = newState
        Log.info(
            "[AMAdapter] connection state \(oldState.rawValue) -> \(newState.rawValue) reason=\(reason)",
            category: .playback
        )
    }

    // MARK: - Track Metadata

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }

    private func logLocalMatchResolution(
        _ resolution: ExternalPlaybackResolution,
        identity: String,
        localLyricsSource: String?,
        manualLyricsAvailable: Bool,
        cachedAutoLyricsAvailable: Bool
    ) {
        guard let track = resolution.matchedTrack else {
            Log.info(
                "[AMAdapter] local match identity=\(identity.prefix(16)) hit=false fallback=enabled reason=\(resolution.matchResult.reason)",
                category: .playback
            )
            return
        }

        let hasArtwork = track.hasArtwork
        let resourceSummary = [
            "metadata",
            hasArtwork ? "artwork" : nil,
            localLyricsSource
        ].compactMap { $0 }.joined(separator: ",")
        let missing = [
            hasArtwork ? nil : "artwork",
            localLyricsSource == nil ? "lyrics" : nil
        ].compactMap { $0 }.joined(separator: ",")
        Log.info(
            "[AMAdapter] local match identity=\(identity.prefix(16)) hit=true trackID=\(track.id) confidence=\(String(format: "%.2f", resolution.matchResult.confidence)) resources=\(resourceSummary) missing=\(missing.isEmpty ? "none" : missing) manualLyrics=\(manualLyricsAvailable) cachedAutoLyrics=\(cachedAutoLyricsAvailable)",
            category: .playback
        )
    }
}
