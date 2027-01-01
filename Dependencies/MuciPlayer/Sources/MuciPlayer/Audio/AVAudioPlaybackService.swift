//
//  AVAudioPlaybackService.swift
//  myPlayer2
//
//  kmgccc_player - Renderer Playback Service
//  Local audio playback through AVSampleBufferAudioRenderer.
//  Integrated with Smart Shuffle for preference-based random playback.
//

import AVFoundation
import Foundation
import MuciAudio
import MuciFoundation
import MuciModels
import PluginKit
import SwiftUI

/// Local audio playback service using the sample-buffer renderer pipeline.
@Observable
@MainActor
public final class AVAudioPlaybackService: AudioPlaybackServiceProtocol {

    // MARK: - Published State

    /// Latest transport intent shared by every playback surface. The renderer
    /// can remain audible briefly while a pause fades out.
    public private(set) var isPlaying: Bool = false
    /// Non-nil when the last play request could not start audio. The request
    /// publishes its track immediately, so this is the only way a failed
    /// start can be told apart from a play that simply produced silence.
    public private(set) var lastPlaybackFailure: String?
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var currentTrack: Track? {
        didSet {
            guard oldValue?.id != currentTrack?.id else { return }
            NotificationCenter.default.post(name: .playbackTrackDidChange, object: nil)
        }
    }

    public var isReadyForSeek: Bool {
        audioFile != nil
    }

    public var isLyricsClockPlaying: Bool {
        isPlaying && audioFile != nil && pendingRendererStartSegmentID == nil
            && spatialPendingSeek == nil && !rendererIsBuffering && currentTime > audioOutputDelay
    }

    public var volume: Double {
        didSet {
            rendererPipeline.setVolume(Float(volume))
            if AppSettings.shared.volumeControlTarget != .system {
                AppSettings.shared.volume = volume
            }
            // Forward the output volume for spectrum diagnostics; analysis PCM
            // remains upstream of renderer master gain.
            AudioVisualizationService.shared.updateVolume(Float(volume * (transportState?.envelopeGain ?? 1)))
        }
    }

    /// Playback is wanted but waits for a server.
    public var isBuffering: Bool {
        guard isPlaying else { return false }
        return rendererIsBuffering || (audioFile == nil && prepTask != nil && currentTrack?.playing.locator.isRemote == true)
    }

    /// Seconds of the current song that play without waiting; `nil` for
    /// songs that are not fetched.
    public var playableRange: ClosedRange<Double>? { audioFile?.remote?.playable }

    var normalizesLoudness: Bool { processingGlobals.loudness.enabled }

    private var rendererIsBuffering = false
    /// Versions that let the current song down since the listener started it.
    private var brokenVersions: Set<UUID> = []
    /// The version the listener picked for a song, until the app quits.
    private var chosenVersions: [UUID: UUID] = [:]
    private var versionSwitch: Task<Void, Never>?
    /// How long a song waits for its server before another version takes over.
    private static let versionSwitchDelay: Duration = .seconds(5)
    private weak var globalsController: AudioProcessingGlobalsController?
    private weak var dspDeviceController: AudioDSPDeviceController?
    private var processingGlobals = AudioProcessingGlobals()
    private var transportState: AudioTransportTransitionState?
    private var pauseTransitionPending = false
    public private(set) var currentLoudnessGainDB = 0.0
    public private(set) var currentLoudnessSource = "unavailable"
    public private(set) var currentLoudnessPeakBasis = "unknown"
    public private(set) var currentLoudnessDiagnostics: [DSPDiagnostic] = []
    private var activeNormalizationGain = 1.0
    private var activeDecodedStartFrame: AVAudioFramePosition = 0
    private var activeDecodedFrameCount: AVAudioFrameCount?
    private var prefetchedDecodedRange: (start: AVAudioFramePosition, count: AVAudioFrameCount?)?
    /// The plan in use for the current song, and the song it was made for.
    public private(set) var currentLoudnessPlan: LoudnessPlaybackPlan?
    private var currentLoudnessContext: (track: Track, url: URL?)?
    /// Plans for gapless-queued next songs, keyed by renderer segment.
    private var queuedLoudness: [UUID: (track: Track, url: URL?, plan: LoudnessPlaybackPlan)] = [:]
    /// Albums whose shared gain has already replaced a provisional track gain
    /// mid-song; that slow transition happens once per album.
    private var albumTransitionsDone: Set<String> = []
    /// Gain the listener hears now, reported from the output clock.
    public private(set) var audibleLoudnessGainDB: Double?
    var loudnessPlanProvider: ((Track, URL?, AudioLoudnessConfiguration) -> LoudnessPlaybackPlan)?
    var onLoudnessEnabledChanged: ((Bool) -> Void)?
    var onListeningStarted: (() -> Void)?
    /// All of a song from a server is in this file. Repeated while it plays.
    var onRemoteAudioArrived: ((RemoteTrackID, URL) -> Void)?
    /// A server's song was opened and is this many seconds long.
    var onRemoteAudioOpened: ((UUID, Double) -> Void)?
    /// A server did not deliver a song; whoever keeps the connection asks it.
    var onSourceSilent: ((SourceInstanceID) -> Void)?
    var onSongsSkipped: ((SkippedSongs) -> Void)?
    var onAudioSupplyShortfall: (() -> Void)?
    private static let loudnessSwitchGlideSeconds = 0.25
    private static let albumReadyGlideSeconds = 4.0

    // MARK: - Renderer Components

    private var audioFile: AudioDecoderResource?
    private let rendererPipeline = RendererPlaybackPipeline()
    private var spatialCurrentSegmentID: UUID?
    private var pendingRendererStartSegmentID: UUID?
    /// Identity of the explicit load/seek timeline; gapless appends keep it.
    private var rendererLoadSegmentID: UUID?
    private var spatialCurrentLogicalStart: Double = 0
    private var spatialClockTime: Double = 0

    private struct SpatialPendingBoundary {
        let trackID: UUID
        let descriptor: RendererSegmentDescriptor
        let token: UUID
        let duration: Double
    }
    private var spatialPendingBoundary: SpatialPendingBoundary?

    /// A renderer load is asynchronous because decoding is serialized on its
    /// private queue. Keep the latest explicit seek alive until that queue has
    /// committed the new synchronizer anchor; progress callbacks from the old
    /// renderer must not overwrite the target in the meantime.
    private struct SpatialPendingSeek {
        let segmentID: UUID
        let position: Double
        /// The transport intent can change while the renderer is committing
        /// the asynchronous timeline replacement. A paused lyric-row seek is
        /// followed by `resume()` in the same main-actor turn, so this must
        /// remain mutable instead of being frozen to the seek's initial state.
        var wasPlaying: Bool
    }
    private var spatialPendingSeek: SpatialPendingSeek?

    // MARK: - Playback State

    private var sampleRate: Double = 44100
    private var activeTimelineToken = UUID()
    private var completionWorkItem: DispatchWorkItem?
    /// The lookahead state applied to the active renderer timeline.
    private var activeLookaheadEnabled = false
    /// Drain bookkeeping keeps the visible media clock moving through the
    /// renderer's configured presentation lead after the source reaches EOF.
    private var drainStartUptime: TimeInterval?
    private var drainStartTime: Double = 0
    private var lastKnownShuffleEnabled = AppSettings.shared.shuffleEnabled
    private var activePlaybackOrderModeOverride: PlaybackOrderMode?
    private static let fixedAudioOutputDelaySeconds: Double = 0.18
    /// Matches the lag of `CapsuleSpectrumDynamics.standard` (2ζ/ω ≈ 62 ms).
    private static let spectrumDisplayLeadSeconds: Double = 0.06
    private static let outputLatencyRefreshInterval: TimeInterval = 0.25
    private var outputLatencySnapshot = AudioOutputLatencySnapshot.zero
    private var lastOutputLatencyRefreshUptime: TimeInterval = 0
    private var routedOutputDeviceUID: String?

    public var audioOutputDelay: Double {
        // This value is intentionally limited to the application's own
        // visualization lookahead. Bluetooth/device latency is represented by
        // the AVSampleBufferAudioRenderer's output-device clock and must not be
        // added here, otherwise lyrics and analysis are delayed twice.
        lookaheadSeconds
    }

    /// URL exposed to the system media session. Keeping this tied to the
    /// resolved current resource gives macOS the same asset context that IINA
    /// publishes alongside its AVSampleBufferAudioRenderer output.
    public var nowPlayingAssetURL: URL? {
        currentFileURL
    }

    public var currentPlaybackOrderMode: PlaybackOrderMode {
        effectivePlaybackOrderMode
    }

    // MARK: - Off-Main Preparation

    /// Off-main file preparation (bookmark resolve + AVAudioFile open). See
    /// `AudioFilePreparationActor`.
    /// The servers songs can be played from.
    public let remoteSources: RemoteSourceRegistry
    private let prepActor: AudioFilePreparationActor
    private let authorizedSourceRootsProvider: AuthorizedSourceRootsProvider
    private let libraryPaths: LibraryPaths
    /// Monotonic id for the current play request. Bumped ONLY by
    /// `invalidatePreparation()` (called from `stopPlayback`). A prepared
    /// resource is consumed only if its captured generation still matches —
    /// this discards stale results from a track the user already switched away
    /// from. See `invalidatePreparation()` for why there is a single bump site.
    private var playGeneration: UInt64 = 0
    /// The in-flight preparation task, cancelled when a newer request starts.
    private var prepTask: Task<Void, Never>?
    /// Generation that already rebuilt the renderer graph after an open
    /// failure, so the recovery runs at most once per play request.
    private var openFailureRetryGeneration: UInt64?

    // MARK: - Paused Restore (Playback Memory)

    /// The `playGeneration` of an armed paused-restore load. The load owning this
    /// exact generation must finish in a paused state. Scoping to a generation (instead of a bare flag)
    /// ensures a superseding normal play request — which bumps the generation —
    /// is never mistaken for the restore. Used to restore the last session at
    /// launch without auto-playing. Consumed in `finishStart`.
    private var restorePausedGeneration: UInt64?
    /// Position (seconds) to load the restored track at while staying paused.
    /// The seek is applied in `finishStart` once the renderer is ready, so
    /// it is deferred (not discarded) until the off-main prepare completes.
    private var pendingRestorePositionSeconds: Double?
    /// Saved position used only when a stopped renderer is retried by resume().
    private var pendingRetryPositionSeconds: Double?

    // MARK: - Gapless Scheduling

    /// Bumped whenever the scheduled queue is invalidated (stop, seek, manual
    /// switch, lookahead/device rebuild, failure). Async prefetch results whose
    /// captured value no longer matches are discarded. Distinct from
    /// `playGeneration`, which guards the *current* track's prepare.
    private var scheduleGeneration: UInt64 = 0
    /// The in-flight gapless prefetch of the upcoming track.
    private var prefetchTask: Task<Void, Never>?
    private var prefetchedTrackID: UUID?
    private var skipUnavailableOnPrepare = false
    public private(set) var queueContentRevision = 0
    /// Whether the current next candidate has already been considered for prefetch.
    /// A queue edit or unavailable candidate can invalidate that choice.
    private var prefetchAttemptedForCurrentItem = false
    /// Security-scope owner for the prefetched-but-not-yet-current item. This is
    /// the ONLY scope owner besides `currentFileLease` (which owns the committed
    /// current item). Released on discard, or TRANSFERRED into the current-file
    /// bookkeeping at a gapless boundary commit — never double-released.
    private var prefetchedResource: PreparedAudioResource?
    /// Seconds of remaining current-track audio at/under which the next track is
    /// prefetched and gapless-scheduled.
    private static let gaplessPrefetchLeadSeconds: Double = 20
    /// The same for a next track on a server, which takes longer to open.
    private static let remotePrefetchLeadSeconds: Double = 40
    /// The current song comes first: the next one downloads while this many
    /// seconds are decoded ahead, and is held back below the second value.
    private static let comfortableSeconds: Double = 8
    /// A song that takes longer to begin has its server asked whether it is there.
    private static let sourceDoubtDelay: Duration = .milliseconds(1500)
    /// How long one that did not answer last time has to do so.
    private static let sourceReturnDelay: Duration = .seconds(1)
    private static let scarceSeconds: Double = 4

    /// Reasons a natural boundary could not (or chose not to) go gapless. Logged
    /// for field diagnosis.
    private enum GaplessFallbackReason: String {
        case disabled
        case noNext
        case prefetchFailed
        case generationMismatch
        case stopAfterTrack
        case repeatOne
        case predictionMismatch
        case stateChanged
        case notScheduledInTime

        /// Reasons that indicate an unexpected internal state (vs. a normal,
        /// expected fallback like end-of-queue or a superseded prefetch). Only
        /// these are logged unconditionally; the rest are gated behind
        /// `LogConfig.gaplessVerbose`.
        var isUnexpected: Bool {
            switch self {
            case .notScheduledInTime: return true
            default: return false
            }
        }
    }

    /// Gapless is allowed when the user hasn't disabled it. The renderer keeps
    /// adjacent source segments on one continuous presentation timeline.
    private var gaplessEnabled: Bool {
        AppSettings.shared.audioGaplessSchedulingEnabled
    }

    // MARK: - Smart Shuffle Integration

    private let smartController: SmartPlaybackController

    // MARK: - Timer

    private var progressTimer: Timer?

    // MARK: - Current File Access

    private var currentFileURL: URL?
    private var currentFileLease: SecurityScopedResourceLease?

    /// Persists refreshed locators and availability through the active repository.
    var onAudioLocatorResolved: ((UUID, TrackMediaLocator, TrackAvailability) -> Void)?

    init(
        smartController: SmartPlaybackController,
        libraryPaths: LibraryPaths,
        authorizedSourceRootsProvider: AuthorizedSourceRootsProvider = AuthorizedSourceRootsProvider(),
        remoteSources: RemoteSourceRegistry = RemoteSourceRegistry(),
        audioLocator: (any RemoteAudioLocating)? = nil
    ) {
        self.smartController = smartController
        self.remoteSources = remoteSources
        prepActor = AudioFilePreparationActor(remoteSources: audioLocator ?? remoteSources)
        self.libraryPaths = libraryPaths
        self.authorizedSourceRootsProvider = authorizedSourceRootsProvider
        if AppSettings.shared.volumeControlTarget == .system {
            self.volume = AppSettings.defaultVolume
        } else {
            self.volume = AppSettings.shared.volume
        }
        setupSmartController()
        setupRendererPipeline()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOutputDevicePreferenceChange),
            name: .audioOutputDevicePreferenceDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleVolumeControlTargetDidChange),
            name: .volumeControlTargetDidChange,
            object: nil
        )
        refreshOutputLatency(force: true)
        Log.info(
            "[PlaybackPipeline] AVAudioPlaybackService init id=\(ObjectIdentifier(self)) output=renderer",
            category: .audio
        )
    }

    deinit {
        Log.info(
            "[PlaybackPipeline] AVAudioPlaybackService deinit id=\(ObjectIdentifier(self))",
            category: .audio
        )
    }

    // MARK: - Setup

    private func setupSmartController() {
        smartController.onPlayTrack = { [weak self] track, skipOnFailure in
            self?.playInternal(track: track, skipOnFailure: skipOnFailure)
        }
        smartController.isAway = { [weak self] in self?.isOutOfReach($0) == true }
        smartController.onPassedOver = { [weak self] tracks in
            guard let self else { return }
            let songs = tracks.map {
                SkippedSongs.Song($0, reason: ($0.availability == .missing ? RemoteAudioError.notFound : .unreachable).localizedDescription)
            }
            if passedAfterFailure != nil { passedAfterFailure?.append(contentsOf: songs) } else { onSongsSkipped?(SkippedSongs(songs: songs, goesOn: true)) }
        }
        smartController.onQueueChanged = { [weak self] in
            self?.queueContentRevision &+= 1
        }
        smartController.onTrackChanged = { [weak self] track in
            self?.currentTrack = track
        }
    }

    private func setupRendererPipeline() {
        rendererPipeline.setVolume(Float(volume))
        AudioVisualizationService.shared.updateVolume(Float(volume))
        rendererPipeline.setAnalysisDeliveryLeadSeconds(lookaheadSeconds)
        rendererPipeline.setSpectrumLeadSeconds(spectrumLeadSeconds)
        rendererPipeline.onProgress = { [weak self] clock in
            guard let self, self.spatialPendingSeek == nil else { return }
            self.spatialClockTime = clock
        }
        rendererPipeline.onTimelineMutationCommitted = { [weak self] segmentID, clock, _ in
            guard let self else { return }
            if self.pendingRendererStartSegmentID == segmentID {
                self.pendingRendererStartSegmentID = nil
            }
            guard let pending = self.spatialPendingSeek,
                  pending.segmentID == segmentID else { return }
            // `load(... autoplay:)` is queued before a possible `resume()`.
            // The renderer can therefore commit with autoplay=false even
            // though the user resumed while that load was in flight. The
            // pending seek owns the final transport intent for this timeline.
            let shouldPlay = pending.wasPlaying
            self.spatialPendingSeek = nil
            self.spatialClockTime = clock
            self.currentTime = pending.position
            self.isPlaying = shouldPlay
            self.smartController.endSeek()
            AudioAnalysisHub.shared.setPlaying(shouldPlay)
            if shouldPlay {
                self.startProgressTimer()
            } else {
                self.stopProgressTimer()
                if self.duration > 0 {
                    self.smartController.updateProgress(
                        currentTime: self.currentTime,
                        duration: self.duration
                    )
                }
            }
            // The coordinator already publishes the target immediately from
            // seek(to:). Republish at the commit boundary so the system media
            // session follows the same one-shot timeline transaction.
            NowPlayingService.shared.syncLocalPlaybackState()
        }
        rendererPipeline.onAnalysisPCM = { pcm in
            // Feed only when the renderer clock reaches the application-owned
            // lookahead delivery point, avoiding the renderer's larger decode
            // pre-roll. The output device's Core Audio clock is selected on the
            // renderer; no route-specific delay estimate belongs in this path.
            AudioAnalysisHub.shared.enqueueRendererPCM(pcm)
        }
        rendererPipeline.onSpectrumPCM = { pcm in
            AudioAnalysisHub.shared.enqueueRendererSpectrumPCM(pcm)
        }
        rendererPipeline.needsVisualizationPCM = {
            AudioAnalysisHub.shared.hasRendererPCMConsumers
        }
        rendererPipeline.onSegmentTimingChange = { [weak self] descriptors in
            guard let self else { return }
            for descriptor in descriptors {
                if descriptor.id == self.spatialCurrentSegmentID {
                    self.duration = descriptor.duration
                } else if let pending = self.spatialPendingBoundary, descriptor.id == pending.descriptor.id {
                    self.spatialPendingBoundary = SpatialPendingBoundary(
                        trackID: pending.trackID, descriptor: descriptor, token: pending.token, duration: descriptor.duration
                    )
                }
            }
        }
        rendererPipeline.onSegmentExhausted = { [weak self] descriptor in
            // The source is fully queued, so give the existing prefetch owner
            // one more opportunity to prepare the next item. Progress-based
            // prefetch remains the normal early path.
            guard let self, descriptor.id == self.spatialCurrentSegmentID else { return }
            self.maybeTriggerGaplessPrefetch()
        }
        rendererPipeline.onSystemReconfigEvent = {
            Log.info(
                "[SpatialAudio] renderer output configuration changed; timeline recovery requested",
                category: .audio
            )
        }
        rendererPipeline.onAudibleLoudnessGain = { [weak self] segmentID, gainDB in
            guard let self, segmentID == self.spatialCurrentSegmentID else { return }
            self.audibleLoudnessGainDB = gainDB
        }
        rendererPipeline.onBufferingChange = { [weak self] isBuffering in
            self?.bufferingChanged(isBuffering)
        }
        rendererPipeline.onSupplyShortfall = { [weak self] in
            self?.onAudioSupplyShortfall?()
        }
        rendererPipeline.onFailure = { [weak self] segmentID, error in
            guard let self else { return }
            self.handleRendererFailure(segmentID: segmentID, error: error)
        }
    }

    /// The App controller survives library sessions; only the active service
    /// owns its renderer binding. Request IDs reject retired-session events.
    public func bindAudioDSP(_ controller: AudioDSPController) {
        rendererPipeline.onDSPApplyEvent = { [weak controller] event in
            Task { @MainActor [weak controller] in controller?.receive(event) }
        }
        let bindingID = controller.bindPlayback(monitorLoad: { [weak self] enabled, generation in
            self?.rendererPipeline.setDSPProcessingLoadMonitoring(enabled, generation: generation)
        }) { [weak self] configuration, revision, requestID in
            self?.rendererPipeline.applyDSP(configuration, revision: revision, requestID: requestID)
        }
        rendererPipeline.onDSPProcessingLoad = { [weak self, weak controller] update, timeline, transport in
            guard let self,
                  self.rendererPipeline.isTimelineCurrent(timeline),
                  self.rendererPipeline.isTransportCommandCurrent(transport) else { return }
            controller?.receiveProcessingLoad(update, bindingID: bindingID)
        }
    }

    public func bindAudioDSPDevices(_ controller: AudioDSPDeviceController) {
        dspDeviceController = controller
        controller.attachOutputRoute(owner: self) { [weak self] in self?.refreshOutputLatency(force: true) }
        rendererPipeline.onOutputDeviceChange = { [weak self] uid in
            guard let self, self.routedOutputDeviceUID == uid else { return }
            // Availability can change while the renderer commits its route.
            let availableUID = AudioOutputLatencyMonitor.currentSnapshot(forDeviceUID: uid).deviceUID
            self.dspDeviceController?.receiveOutputDeviceUID(availableUID, ownerID: ObjectIdentifier(self))
        }
        refreshOutputLatency(force: true)
    }

    func unbindAudioDSPDevices() {
        dspDeviceController?.detachOutputRoute(owner: self)
        dspDeviceController = nil
        rendererPipeline.onOutputDeviceChange = nil
    }

    public func bindAudioProcessingGlobals(_ controller: AudioProcessingGlobalsController) {
        globalsController = controller
        rendererPipeline.onTransportStateChange = { [weak self] state, generation, commandGeneration in
            Task { @MainActor [weak self] in
                guard let self,
                      self.rendererPipeline.isTimelineCurrent(generation),
                      self.rendererPipeline.isTransportCommandCurrent(commandGeneration) else { return }
                self.transportState = state
                AudioVisualizationService.shared.updateVolume(Float(self.volume * state.envelopeGain))
                guard self.audioFile != nil else { self.publishProcessingRuntime(); return }
                if state.actualPlaying && self.progressTimer == nil {
                    AudioAnalysisHub.shared.setPlaying(true)
                    self.startProgressTimer()
                } else if !state.actualPlaying && state.phase == "idle" {
                    self.updateSpatialRendererProgress()
                    self.pauseTransitionPending = false
                    AudioAnalysisHub.shared.setPlaying(false)
                    self.stopProgressTimer()
                    NowPlayingService.shared.syncLocalPlaybackState()
                }
                self.publishProcessingRuntime()
            }
        }
        controller.bindPlayback { [weak self] configuration, _, _ in
            guard let self else { return }
            let previous = self.processingGlobals.loudness
            self.processingGlobals = configuration
            self.rendererPipeline.setFadeConfiguration(configuration.fade)
            self.rendererPipeline.setLoudnessNormalizationActive(configuration.loudness.enabled)
            self.publishProcessingRuntime()
            if previous.enabled != configuration.loudness.enabled {
                self.onLoudnessEnabledChanged?(configuration.loudness.enabled)
            }
            if previous != configuration.loudness {
                // A listener's switch or target change applies to the song
                // that is playing now, with a short glide.
                self.reapplyLoudnessPlans(glideSeconds: Self.loudnessSwitchGlideSeconds)
            }
        }
    }

    func unbindAudioProcessingGlobals() {
        globalsController = nil
        rendererPipeline.onTransportStateChange = nil
        loudnessPlanProvider = nil
        onLoudnessEnabledChanged = nil
    }

    public func setEqualLoudnessContext(_ context: DSPEqualLoudnessContext) {
        rendererPipeline.setEqualLoudnessContext(context)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    private func publishProcessingRuntime() {
        globalsController?.publishRuntimeState(AudioProcessingRuntimeState(
            transport: transportState, outputDeviceUID: routedOutputDeviceUID
        ))
    }

    /// The loudness plan for a song about to be loaded or queued. Missing
    /// measurements are queued by the provider and do not delay playback.
    private func makeLoudnessPlan(track: Track, url: URL?) -> LoudnessPlaybackPlan {
        guard processingGlobals.loudness.enabled else { return .disabled }
        return loudnessPlanProvider?(track, url, processingGlobals.loudness) ?? .disabled
    }

    private func adoptCurrentLoudnessPlan(_ plan: LoudnessPlaybackPlan, track: Track, url: URL?) {
        currentLoudnessPlan = plan
        currentLoudnessContext = (track, url)
        activeNormalizationGain = plan.decision.linearGain
        publishLoudnessDecision(plan.decision)
    }

    private func publishLoudnessDecision(_ decision: LoudnessGainDecision?) {
        currentLoudnessGainDB = decision?.gainDB ?? 0
        currentLoudnessSource = decision?.source ?? (processingGlobals.loudness.enabled ? "unavailable" : "disabled")
        currentLoudnessPeakBasis = decision?.peakBasis ?? "unknown"
        currentLoudnessDiagnostics = decision?.diagnostics ?? []
    }

    /// Re-evaluates the current and gapless-queued songs after a listener
    /// changes a loudness setting, and glides the renderer to the new gains.
    func reapplyLoudnessPlans(glideSeconds: Double) {
        if let context = currentLoudnessContext, let segmentID = spatialCurrentSegmentID {
            let plan = makeLoudnessPlan(track: context.track, url: context.url)
            adoptCurrentLoudnessPlan(plan, track: context.track, url: context.url)
            if let albumKey = plan.albumKey, !plan.awaitingAlbum { albumTransitionsDone.insert(albumKey) }
            rendererPipeline.setNormalizationGain(plan.decision.linearGain, forSegment: segmentID, glideSeconds: glideSeconds)
        }
        for (segmentID, queued) in queuedLoudness {
            let plan = makeLoudnessPlan(track: queued.track, url: queued.url)
            queuedLoudness[segmentID] = (queued.track, queued.url, plan)
            rendererPipeline.setNormalizationGain(plan.decision.linearGain, forSegment: segmentID, glideSeconds: glideSeconds)
        }
    }

    /// A background measurement finished. It never changes the song that is
    /// playing, with one exception: the first time an album's shared gain
    /// becomes ready while one of its songs plays on a provisional gain, the
    /// song moves to the album gain over a few seconds, so a seamless album
    /// does not jump level at its next track boundary.
    func loudnessAlbumMeasurementsChanged(_ albumKey: String) {
        if let plan = currentLoudnessPlan, plan.awaitingAlbum, plan.albumKey == albumKey,
           !albumTransitionsDone.contains(albumKey),
           let context = currentLoudnessContext, let segmentID = spatialCurrentSegmentID {
            let updated = makeLoudnessPlan(track: context.track, url: context.url)
            if !updated.awaitingAlbum, updated.albumKey == albumKey {
                albumTransitionsDone.insert(albumKey)
                adoptCurrentLoudnessPlan(updated, track: context.track, url: context.url)
                rendererPipeline.setNormalizationGain(
                    updated.decision.linearGain, forSegment: segmentID, glideSeconds: Self.albumReadyGlideSeconds
                )
            }
        }
        for (segmentID, queued) in queuedLoudness where queued.plan.albumKey == albumKey && queued.plan.awaitingAlbum {
            let plan = makeLoudnessPlan(track: queued.track, url: queued.url)
            queuedLoudness[segmentID] = (queued.track, queued.url, plan)
            rendererPipeline.setNormalizationGain(plan.decision.linearGain, forSegment: segmentID,
                                                  glideSeconds: Self.loudnessSwitchGlideSeconds)
        }
    }

    /// A song from a server was measured. Like in the library, the song that
    /// is playing keeps its level; a queued one starts at the new one.
    func remoteLoudnessChanged(_ song: RemoteTrackID) {
        for (segmentID, queued) in queuedLoudness where queued.track.playing.locator == .remote(song) {
            let plan = makeLoudnessPlan(track: queued.track, url: queued.url)
            queuedLoudness[segmentID] = (queued.track, queued.url, plan)
            rendererPipeline.setNormalizationGain(plan.decision.linearGain, forSegment: segmentID,
                                                  glideSeconds: Self.loudnessSwitchGlideSeconds)
        }
    }

    /// Refresh the active Core Audio output route at the same cadence as the
    /// playback presentation timer. The renderer itself is bound to the
    /// reported device UID so its synchronizer follows the device clock. The
    /// latency fields are retained for diagnostics only; they never become a
    /// presentation offset.
    private func refreshOutputLatency(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastOutputLatencyRefreshUptime >= Self.outputLatencyRefreshInterval else {
            return
        }
        lastOutputLatencyRefreshUptime = now

        let snapshot = AudioOutputLatencyMonitor.currentSnapshot()
        let snapshotChanged = snapshot != outputLatencySnapshot
        let selectedOutputUID = AppSettings.shared.audioOutputDeviceUID ?? snapshot.deviceUID
        let outputDeviceChanged = selectedOutputUID != routedOutputDeviceUID
        outputLatencySnapshot = snapshot
        routedOutputDeviceUID = selectedOutputUID
        if snapshotChanged {
            Log.info(
                "[AudioClock] output=\(snapshot.deviceName) uid=\(snapshot.deviceUID ?? "default") transport=\(snapshot.transportType) deviceFrames=\(snapshot.deviceLatencyFrames) streamFrames=\(snapshot.streamLatencyFrames) reportedSeconds=\(String(format: "%.4f", snapshot.seconds)) presentationOffset=0",
                category: .audio
            )
        }
        if outputDeviceChanged {
            rendererPipeline.setAudioOutputDeviceUniqueID(selectedOutputUID)
            pauseTransitionPending = false
            publishProcessingRuntime()
        } else if force {
            rendererPipeline.setAudioOutputDeviceUniqueID(selectedOutputUID)
        }
    }

    @objc nonisolated private func handleOutputDevicePreferenceChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.refreshOutputLatency(force: true)
        }
    }

    @objc nonisolated private func handleVolumeControlTargetDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if AppSettings.shared.volumeControlTarget == .system {
                self.volume = AppSettings.defaultVolume
            } else {
                self.volume = AppSettings.shared.volume
            }
        }
    }

    // MARK: - Renderer Lookahead

    /// Whether the configured visualization lookahead is enabled for the next
    /// renderer timeline. The debug bypass preserves the existing user setting.
    private var desiredLookaheadEnabled: Bool {
        AppSettings.shared.audioLookaheadEnabled && !AppSettings.shared.audioDebugBypassDelayNode
    }

    /// Renderer PTS lead for the app-owned visualization delay. Device latency
    /// remains represented by the renderer's output clock.
    private var lookaheadSeconds: Double {
        activeLookaheadEnabled ? Self.fixedAudioOutputDelaySeconds : 0
    }

    /// How far spectrum PCM runs ahead of the audible sample.
    private var spectrumLeadSeconds: Double {
        activeLookaheadEnabled ? Self.spectrumDisplayLeadSeconds : 0
    }

    private func applyLookaheadPreferenceChangeIfNeeded(reason: String) {
        let desired = desiredLookaheadEnabled
        guard desired != activeLookaheadEnabled else { return }

        Log.info(
            "[PlaybackPipeline] audio lookahead preference change reason=\(reason) desired=\(desired) wasPlaying=\(isPlaying) currentTime=\(String(format: "%.3f", currentTime))",
            category: .audio
        )

        let wasPlaying = isPlaying && !pauseTransitionPending
        let resumeTime = currentTime
        cancelPendingCompletion()
        invalidateScheduleToken()
        guard let file = audioFile else {
            return
        }

        let targetFrame = AVAudioFramePosition(resumeTime * sampleRate)
        guard targetFrame >= 0, targetFrame < file.length else {
            Log.warning("[PlaybackPipeline] cannot reschedule after lookahead change: invalid frame=\(targetFrame) total=\(file.length)", category: .audio)
            return
        }

        activeLookaheadEnabled = desired
        currentTime = max(0, min(resumeTime, duration))
        let provider = file.makeProvider(startingFrame: activeDecodedStartFrame, frameCount: activeDecodedFrameCount)
        let segmentID = UUID()
        spatialCurrentSegmentID = segmentID
        rendererLoadSegmentID = segmentID
        pendingRendererStartSegmentID = nil
        spatialCurrentLogicalStart = 0
        spatialClockTime = resumeTime
        spatialPendingBoundary = nil
        spatialPendingSeek = SpatialPendingSeek(
            segmentID: segmentID,
            position: currentTime,
            wasPlaying: wasPlaying
        )
        rendererPipeline.setAnalysisLeadSeconds(lookaheadSeconds)
        refreshOutputLatency(force: true)
        rendererPipeline.setAnalysisDeliveryLeadSeconds(lookaheadSeconds)
        rendererPipeline.setSpectrumLeadSeconds(spectrumLeadSeconds)
        AudioAnalysisHub.shared.enableRendererFeed()
        AudioAnalysisHub.shared.setPlaying(false)
        stopProgressTimer()
        rendererPipeline.load(
            source: provider,
            sourcePosition: targetFrame,
            presentationStartSeconds: lookaheadSeconds,
            clockTimeSeconds: resumeTime,
            segmentID: segmentID,
            autoplay: wasPlaying,
            normalizationGain: activeNormalizationGain
        )
    }

    private func cancelPendingCompletion() {
        completionWorkItem?.cancel()
        completionWorkItem = nil
        drainStartUptime = nil
    }

    // MARK: - Scheduling Helpers

    private func invalidateScheduleToken() {
        activeTimelineToken = UUID()
        _ = resetGaplessSchedulingState(reason: "invalidateScheduleToken")
    }

    /// Invalidate the renderer's pending gapless source and release its scope
    /// after the pipeline has discarded that source. Does not touch the current
    /// file's scope.
    private func resetGaplessSchedulingState(
        reason: String,
        discardPendingRendererSegment: Bool = true
    ) -> PreparedAudioResource? {
        scheduleGeneration &+= 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchAttemptedForCurrentItem = false
        prefetchedTrackID = nil
        let discardedResource = prefetchedResource
        prefetchedResource = nil
        if let discardedResource {
            gaplessLog("[Gapless] detached prefetched resource track=\(discardedResource.trackID.uuidString.prefix(8)) reason=\(reason)")
            if discardPendingRendererSegment,
               let currentSegmentID = spatialCurrentSegmentID {
                rendererPipeline.discardSegments(after: currentSegmentID) {
                    discardedResource.lease.release()
                }
            } else if discardPendingRendererSegment {
                discardedResource.lease.release()
            }
        }
        if let id = spatialPendingBoundary?.descriptor.id { queuedLoudness.removeValue(forKey: id) }
        spatialPendingBoundary = nil
        prefetchedDecodedRange = nil
        return discardPendingRendererSegment ? nil : discardedResource
    }

    /// Release the prefetched item's security scope, if any. The single release
    /// path for `prefetchedResource` when it is discarded (not promoted).
    private func releasePrefetchedResource(reason: String) {
        guard let resource = prefetchedResource else { return }
        prefetchedResource = nil
        gaplessLog("[Gapless] released prefetched resource track=\(resource.trackID.uuidString.prefix(8)) lease=owned reason=\(reason)")
        guard let currentSegmentID = spatialCurrentSegmentID else {
            releaseSecurityScope(for: resource)
            return
        }
        rendererPipeline.discardSegments(after: currentSegmentID) {
            resource.lease.release()
        }
    }

    private func logGaplessFallback(_ reason: GaplessFallbackReason, context: String) {
        // Unexpected internal state is always surfaced (warning). Normal,
        // expected fallbacks (end-of-queue or superseded prefetch) are routine
        // diagnostics gated behind gaplessVerbose.
        if reason.isUnexpected {
            Log.warning("[Gapless] fallback reason=\(reason.rawValue) \(context)", category: .audio)
        } else {
            gaplessLog("[Gapless] fallback reason=\(reason.rawValue) \(context)")
        }
    }

    /// Routine gapless diagnostics. No-op unless `LogConfig.gaplessVerbose` is on,
    /// so normal Debug runs stay quiet; the `@autoclosure` keeps the string from
    /// being built when disabled. Use for expected prefetch/schedule/boundary/AAC
    /// trace; use `Log.warning`/`Log.error` directly for genuine problems.
    private func gaplessLog(_ message: @autoclosure () -> String) {
        if LogConfig.gaplessVerbose {
            Log.info(message(), category: .audio)
        }
    }

    /// Invalidate any in-flight file preparation: bump the generation so a
    /// returning `PreparedAudioResource` fails the guard in
    /// `finishStartIfCurrent`, and cancel the background task. This is the
    /// SINGLE generation-bump site. `stopPlayback` calls it, and every
    /// `playInternal` runs `stopPlayback` first — so a new play request
    /// naturally observes a freshly-bumped generation to adopt as its own. Do
    /// NOT add a second bump in `playInternal`; the single site is intentional.
    private func invalidatePreparation() {
        playGeneration &+= 1
        prepTask?.cancel()
        prepTask = nil
    }

    // MARK: - Playback Control

    public func playTracks(_ tracks: [Track], startingAt index: Int, source: LibraryQueueSource?, startPolicy: PlaybackStartPolicy) {
        guard index >= 0, index < tracks.count else { return }
        let mode = applyPlaybackStartPolicy(startPolicy)

        // Pass to smart controller
        smartController.startPlayback(
            tracks: tracks, startingAt: index, shuffle: mode == .shuffle, source: source,
            startReason: startPolicy == .forceShuffleTemporary ? .drawn : .chosen
        )
    }

    /// Restore a saved session into a paused state: rebuilds the queue and loads
    /// the current track at `positionSeconds`. The user must press play to begin from the
    /// restored position. This is the playback-memory restore path; it deliberately
    /// does not auto-play (the launch auto-play chain stays disabled).
    public func restorePausedPlayback(
        _ tracks: [Track], startingAt index: Int, positionSeconds: Double,
        queueSnapshot: PlaybackQueueSnapshot?
    ) {
        guard tracks.indices.contains(index) else { return }
        let policy: PlaybackStartPolicy
        switch queueSnapshot?.temporaryMode.flatMap(PlaybackOrderMode.init(rawValue:)) {
        case .sequence: policy = .forceSequentialTemporary
        case .shuffle: policy = .forceShuffleTemporary
        default: policy = .useSavedMode
        }
        let mode = applyPlaybackStartPolicy(policy)

        Log.info(
            "[PlaybackPipeline] restorePausedPlayback queueCount=\(tracks.count) startIndex=\(index) position=\(String(format: "%.1f", positionSeconds)) mode=\(mode.rawValue)",
            category: .audio
        )

        // startPlayback runs synchronously through playInternal (which calls
        // stopPlayback → clears the restore arm, bumps playGeneration, creates
        // the prep task), so once it returns, playGeneration identifies exactly
        // this load. Arm the restore intent AFTER it returns — arming before
        // would be wiped by stopPlayback. finishStart consumes these.
        smartController.startPlayback(
            tracks: tracks, startingAt: index, shuffle: mode == .shuffle, startReason: .restored, restoring: queueSnapshot
        )
        restorePausedGeneration = playGeneration
        pendingRestorePositionSeconds = max(0, positionSeconds)
    }

    private func applyPlaybackStartPolicy(_ policy: PlaybackStartPolicy) -> PlaybackOrderMode {
        let mode = policy.resolvedMode()
        activePlaybackOrderModeOverride = policy.isTemporaryOverride ? mode : nil
        lastKnownShuffleEnabled = AppSettings.shared.shuffleEnabled
        return mode
    }

    private var effectivePlaybackOrderMode: PlaybackOrderMode {
        activePlaybackOrderModeOverride ?? AppSettings.shared.playbackOrderMode
    }

    private func makePrepRequest(for track: Track, version: TrackAudioVersion) -> AudioPrepRequest {
        let root = track.libraryRootSnapshot.isEmpty
            ? libraryPaths.rootURL
            : URL(fileURLWithPath: track.libraryRootSnapshot, isDirectory: true)
        return AudioPrepRequest(
            trackID: track.id,
            locator: version.locator,
            libraryPaths: LibraryPaths(rootURL: root),
            authorizedSourceRoots: authorizedSourceRootsProvider.snapshot(),
            titleForLog: track.title,
            mediaSelection: version.mediaSelection,
            versionID: version.trackID,
            streamQuality: streamQuality(of: version),
            durationHint: version.duration > 0 ? version.duration : track.duration
        )
    }

    /// Everything the song can be played from, in the order to try; servers
    /// that did not answer last time wait until the end.
    private func playbackVersions(of track: Track) -> [TrackAudioVersion] {
        let versions = track.playbackVersions
        guard versions.count > 1 else { return versions }
        var ordered = AudioVersionOrder.forPlayback(versions, isConverted: { !streamQuality(of: $0).isOriginal },
                                                    isHere: RemoteAudioFiles.shared.isHere, isAnswering: remoteSources.isAnswering)
        if let chosen = chosenVersions[track.id], let index = ordered.firstIndex(where: { $0.trackID == chosen }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    private func streamQuality(of version: TrackAudioVersion) -> StreamQuality {
        remoteSources.quality(AppSettings.shared.serverSongStreamQuality, for: version)
    }

    public func playVersion(_ version: UUID, of id: UUID) -> Bool {
        chosenVersions[id] = version
        guard let track = currentTrack, track.id == id else { return false }
        if track.playing.trackID == version, audioFile != nil {
            if !isPlaying { resume() }
            return true
        }
        let position = max(0, min(spatialPendingSeek?.position ?? currentTime, duration))
        unloadCurrentSource()
        currentTime = position
        pauseTransitionPending = false
        track.play(version: version)
        retryCurrentTrackAtSavedPosition(track)
        return true
    }

    // MARK: Songs out of reach

    /// Everything the song could be played from is on servers that do not answer.
    private func isOutOfReach(_ track: Track) -> Bool {
        track.playbackVersions.allSatisfy {
            guard case .remote(let song) = $0.locator else { return false }
            return remoteSources.isAway(song.source) && !RemoteAudioFiles.shared.isHere(song)
        }
    }

    /// Remembers why a song did not play, for the queue and for its server.
    private func noteFailure(of track: Track, _ reason: RemoteAudioError) {
        guard reason.concernsSource else { return smartController.markUnavailable(track.id) }
        for case .remote(let song) in track.playbackVersions.map(\.locator) where !RemoteAudioFiles.shared.isHere(song) {
            remoteSources.setAnswering(false, song.source)
            onSourceSilent?(song.source)
        }
        smartController.rest(track.id)
    }

    /// Goes on with the next song that plays and says so. False: there is none.
    private func skip(_ track: Track, because reason: String) -> Bool {
        passedAfterFailure = []
        let next = smartController.skipFailedAdvance()
        let passed = passedAfterFailure ?? []
        passedAfterFailure = nil
        onSongsSkipped?(SkippedSongs(songs: [.init(track, reason: reason)] + passed, goesOn: next != nil))
        return next != nil
    }

    /// Songs passed over while one that failed is being left, to be reported
    /// after it and with it.
    private var passedAfterFailure: [SkippedSongs.Song]?

    /// A server turned out not to answer: a song still waiting for its first
    /// sound from there need not wait any longer.
    func sourceWentAway() {
        guard prepTask != nil, let track = currentTrack, isOutOfReach(track) else { return }
        prepTask?.cancel()
        handlePrepareFailureIfCurrent(RemoteAudioError.unreachable, trackID: track.id, generation: playGeneration)
    }

    /// Playback waits for a server, or soon might.
    var isLoadingRemoteAudio: Bool {
        guard isPlaying else { return false }
        if prepTask != nil, currentTrack?.playing.locator.isRemote == true { return true }
        return [audioFile?.remote, prefetchedResource?.file.remote].contains { $0?.isComplete == false }
    }

    private func makePrepRequests(for track: Track) -> [AudioPrepRequest] {
        playbackVersions(of: track).map { makePrepRequest(for: track, version: $0) }
    }

    private func playInternal(track: Track, skipOnFailure: Bool) {
        Log.info(
            "[PlaybackPipeline] load item requested track=\(track.id.uuidString) title=\(track.title)",
            category: .audio
        )

        // Stop current audio immediately (matches "switch track = stop now").
        // stopPlayback runs invalidatePreparation() — bumping playGeneration and
        // cancelling any in-flight prepare — and clears currentTrack/audioFile +
        // releases the old file's security scope.
        let stopStart = ProcessInfo.processInfo.systemUptime
        stopPlayback(clearQueue: false, keepPlayingState: true)
        lastPlaybackFailure = nil
        skipUnavailableOnPrepare = skipOnFailure
        openFailureRetryGeneration = nil
        brokenVersions = []
        DebugUIHooks.record(String(
            format: "switch-timing stop-playback=%.1fms",
            (ProcessInfo.processInfo.systemUptime - stopStart) * 1000
        ))

        // Every load plays. A restore is armed after this returns and settles
        // into pause in startSpatialRenderer.
        isPlaying = true

        // Adopt the generation stopPlayback just bumped. There is NO second bump
        // here on purpose (see invalidatePreparation()): this request owns the
        // current generation, so its own prepared resource passes the guard,
        // while any earlier in-flight prepare holds an older (cancelled) one.
        let generation = playGeneration

        // Presentation updates immediately; audio follows after the off-main
        // prepare. duration is a placeholder reconciled in finishStart.
        let requests = makePrepRequests(for: track)
        if let first = requests.first?.versionID { track.play(version: first) }
        currentTrack = track
        duration = track.duration
        currentTime = 0
        pendingRetryPositionSeconds = nil

        startPreparing(requests, for: track.id, generation: generation)
    }

    /// `requests` is a cheap MainActor snapshot of the fields the actor needs.
    /// Task {} (not detached) inherits this @MainActor context: the await
    /// suspends and the actor runs the heavy work off-main, then resumes on
    /// main. Only Sendable values cross; the Track is re-acquired from
    /// currentTrack on resume.
    private func startPreparing(_ requests: [AudioPrepRequest], for trackID: UUID, generation: UInt64) {
        if case .remote(let song)? = requests.last?.locator {
            // The listener should not wait long for a server that was away already.
            let wasAway = currentTrack.map { isOutOfReach($0) } == true
            if wasAway { onSourceSilent?(song.source) }
            Task { [weak self] in
                try? await Task.sleep(for: wasAway ? Self.sourceReturnDelay : Self.sourceDoubtDelay)
                guard let self, self.playGeneration == generation, self.prepTask != nil else { return }
                if wasAway { self.sourceWentAway() } else { self.onSourceSilent?(song.source) }
            }
        }
        prepTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resource = try await self.prepActor.prepare(firstOf: requests)
                self.finishStartIfCurrent(resource, generation: generation)
            } catch {
                self.handlePrepareFailureIfCurrent(
                    error,
                    trackID: trackID,
                    generation: generation
                )
            }
        }
    }

    /// MainActor: consume a prepared resource only if it is still the current
    /// generation AND the current track still matches; otherwise discard it and
    /// release its security scope.
    private func finishStartIfCurrent(_ resource: PreparedAudioResource, generation: UInt64) {
        guard generation == playGeneration else {
            // Superseded by a newer play request — release and drop.
            releaseSecurityScope(for: resource)
            Log.info(
                "[PlaybackPipeline] prepared resource discarded gen=\(generation) current=\(playGeneration) track=\(resource.trackID.uuidString)",
                category: .audio
            )
            return
        }
        guard let track = currentTrack, track.id == resource.trackID else {
            // currentTrack moved without a generation bump (e.g. cleared): drop.
            releaseSecurityScope(for: resource)
            Log.info(
                "[PlaybackPipeline] prepared resource dropped; currentTrack mismatch track=\(resource.trackID.uuidString)",
                category: .audio
            )
            return
        }
        prepTask = nil
        resource.silentSources.forEach { remoteSources.rest($0) }
        let restorePaused = (restorePausedGeneration == generation)
        finishStart(resource, track: track, restorePaused: restorePaused)
    }

    /// Release a prepared resource's security scope, but only if it actually
    /// started one (library-relative paths never do).
    private func releaseSecurityScope(for resource: PreparedAudioResource) {
        resource.lease.release()
    }

    /// Install a prepared source into the renderer's continuous timeline.
    private func finishStart(_ resource: PreparedAudioResource, track: Track, restorePaused: Bool) {
        let scheduleToken = FirstUseHitchDiagnostics.begin(
            "Renderer.load",
            detail: "track=\(resource.trackID.uuidString.prefix(8))"
        )
        defer { FirstUseHitchDiagnostics.end(scheduleToken) }

        lastPlaybackFailure = nil
        currentFileURL = resource.resolvedURL
        currentFileLease = resource.lease
        audioFile = resource.file
        sampleRate = resource.sampleRate
        duration = resource.duration
        currentTime = 0

        track.availability = resource.newAvailability
        smartController.markPlayable(track.id)
        track.play(version: resource.versionID ?? track.id, streamProperties: resource.streamProperties)
        if resource.file.remote != nil, resource.file.info.estimatedFrames != true { onRemoteAudioOpened?(track.playing.trackID, resource.duration) }
        if track.playing.trackID == track.id, let refreshed = resource.refreshedLocator {
            track.mediaLocator = refreshed
            onAudioLocatorResolved?(track.id, refreshed, resource.newAvailability)
        }

        startSpatialRenderer(
            resource: resource,
            track: track,
            restorePaused: restorePaused
        )
    }

    private func startSpatialRenderer(
        resource: PreparedAudioResource,
        track: Track,
        restorePaused: Bool
    ) {
        let requestedPosition: Double
        if restorePaused {
            requestedPosition = pendingRestorePositionSeconds ?? 0
        } else {
            requestedPosition = pendingRetryPositionSeconds ?? 0
        }
        restorePausedGeneration = nil
        pendingRestorePositionSeconds = nil
        pendingRetryPositionSeconds = nil

        let shouldAutoplay = !restorePaused && isPlaying && !pauseTransitionPending
        let trim = resolveAACTrim(resource)
        activeDecodedStartFrame = trim?.headTrimFrames ?? 0
        activeDecodedFrameCount = trim?.scheduledFrameCount
        if let trim { duration = trim.scheduledDuration }
        let upperBound = duration > 0.5 ? duration - 0.5 : 0
        let position = max(0, min(requestedPosition, upperBound))
        let frame = AVAudioFramePosition(position * sampleRate)
        let provider = resource.file.makeProvider(startingFrame: activeDecodedStartFrame, frameCount: activeDecodedFrameCount)
        adoptCurrentLoudnessPlan(makeLoudnessPlan(track: track, url: resource.resolvedURL),
                                 track: track, url: resource.resolvedURL)
        pauseTransitionPending = false
        let segmentID = UUID()

        activeLookaheadEnabled = desiredLookaheadEnabled
        spatialCurrentSegmentID = segmentID
        rendererLoadSegmentID = segmentID
        pendingRendererStartSegmentID = segmentID
        spatialCurrentLogicalStart = 0
        spatialClockTime = position
        spatialPendingSeek = nil
        spatialPendingBoundary = nil
        currentTime = position
        activeTimelineToken = UUID()

        let latencyStart = ProcessInfo.processInfo.systemUptime
        refreshOutputLatency(force: true)
        DebugUIHooks.record(String(
            format: "switch-timing output-latency=%.1fms",
            (ProcessInfo.processInfo.systemUptime - latencyStart) * 1000
        ))
        AudioAnalysisHub.shared.enableRendererFeed()
        AudioAnalysisHub.shared.setPlaying(shouldAutoplay)
        rendererPipeline.setVolume(Float(volume))
        rendererPipeline.setAnalysisLeadSeconds(lookaheadSeconds)
        rendererPipeline.setAnalysisDeliveryLeadSeconds(lookaheadSeconds)
        rendererPipeline.setSpectrumLeadSeconds(spectrumLeadSeconds)
        rendererPipeline.load(
            source: provider,
            sourcePosition: frame,
            // The descriptor anchor represents source time zero; the
            // pipeline adds `sourcePosition` to the first buffer PTS.
            presentationStartSeconds: lookaheadSeconds,
            clockTimeSeconds: position,
            segmentID: segmentID,
            autoplay: shouldAutoplay,
            normalizationGain: activeNormalizationGain,
            fadeOnStart: true
        )

        isPlaying = shouldAutoplay
        if isPlaying {
            startProgressTimer()
            onListeningStarted?()
        } else if duration > 0 {
            smartController.updateProgress(currentTime: currentTime, duration: duration)
        }

        // The preparation path can update Now Playing while the player is
        // still paused. Re-publish after the renderer actually starts so
        // macOS sees an active local media session before deciding which
        // AirPods spatial modes to offer.
        NowPlayingService.shared.syncLocalPlaybackState()

        Log.info(
            "[RendererAudio] loaded track=\(track.id.uuidString) position=\(String(format: "%.3f", position))s duration=\(String(format: "%.1f", duration))s outputDelay=\(String(format: "%.3f", audioOutputDelay))s autoplay=\(shouldAutoplay)",
            category: .audio
        )
    }

    /// MainActor: failure handling for a prepare that belongs to the current
    /// generation. Preserves the original behavior — mark availability, log,
    /// stop on explicitly selected tracks. A failed queue advance can continue
    /// to another candidate. Superseded prepares are dropped silently.
    private func handlePrepareFailureIfCurrent(
        _ error: Error,
        trackID: UUID,
        generation: UInt64
    ) {
        guard generation == playGeneration else { return }
        if error is CancellationError { return }
        if case AudioFilePreparationActor.PrepError.cancelled = error { return }

        // Re-acquire the current track (never captured in the Task).
        guard let track = currentTrack, track.id == trackID else { return }
        prepTask = nil

        switch error {
        case AudioFilePreparationActor.PrepError.missingFile,
             AudioFilePreparationActor.PrepError.bookmarkUnresolved:
            // Resolution failed: mark missing (matches old resolveFileURL path).
            track.availability = .missing
        case AudioFilePreparationActor.PrepError.openFailed:
            // Resolved but failed to open. A stale route can leave the live
            // graph unable to open files that are healthy on disk, so rebuild
            // the graph once before treating the track as unplayable.
            if retryAfterOpenFailure(track: track, generation: generation) {
                return
            }
        default:
            break
        }

        Log.error(
            "[PlaybackPipeline] prepare failed track=\(track.id.uuidString) title=\(track.title) error=\(error)",
            category: .audio
        )
        lastPlaybackFailure = error.localizedDescription
        stopAccessingCurrentFile()
        pendingRetryPositionSeconds = nil
        let isRestoring = restorePausedGeneration == generation
        if isRestoring {
            // The saved position stays for when the file is back.
            currentTime = max(0, min(pendingRestorePositionSeconds ?? 0, duration))
            restorePausedGeneration = nil
            pendingRestorePositionSeconds = nil
        }
        let remoteReason = error as? RemoteAudioError
        if let remoteReason { noteFailure(of: track, remoteReason) } else { smartController.markUnavailable(trackID) }
        // A chosen song on this Mac stays, so that its file can be looked for.
        let shouldContinue = isPlaying && !isRestoring && (skipUnavailableOnPrepare || remoteReason != nil)
        if shouldContinue, skip(track, because: Self.failureText(error)) { return }
        isPlaying = false
    }

    private static func failureText(_ error: any Error) -> String {
        switch error {
        case let error as RemoteAudioError: error.localizedDescription
        case AudioFilePreparationActor.PrepError.missingFile, AudioFilePreparationActor.PrepError.bookmarkUnresolved: "找不到音频文件"
        default: "音频文件无法打开"
        }
    }

    /// Stops the renderer so its next load builds a new engine, then repeats the
    /// same preparation once. Returns false when this request already retried or
    /// no longer owns the play generation.
    private func retryAfterOpenFailure(track: Track, generation: UInt64) -> Bool {
        guard generation == playGeneration,
              openFailureRetryGeneration != generation else { return false }
        openFailureRetryGeneration = generation
        Log.warning(
            "[PlaybackPipeline] rebuilding audio graph after open failure track=\(track.id.uuidString)",
            category: .audio
        )
        rendererPipeline.stop {}
        isPlaying = true
        startPreparing(makePrepRequests(for: track), for: track.id, generation: generation)
        return true
    }

    /// A terminal renderer failure stops this request without advancing the
    /// playback queue. Keep its identity and position so resume() can prepare
    /// the same track again from the saved time.
    private func handleRendererFailure(segmentID: UUID?, error: RendererPipelineError) {
        let isCurrentFailure: Bool
        if let segmentID {
            isCurrentFailure = segmentID == spatialCurrentSegmentID
                || segmentID == spatialPendingBoundary?.descriptor.id
                || segmentID == spatialPendingSeek?.segmentID
                || segmentID == pendingRendererStartSegmentID
        } else {
            isCurrentFailure = pendingRendererStartSegmentID != nil
        }
        guard isCurrentFailure else {
            Log.info(
                "[RendererAudio] discarded stale failure segment=\(segmentID?.uuidString ?? "unassociated") current=\(spatialCurrentSegmentID?.uuidString ?? "nil")",
                category: .audio
            )
            return
        }

        if case .sourceError(let cause) = error {
            if let boundary = spatialPendingBoundary, segmentID == boundary.descriptor.id {
                // The next song broke off: this one goes on, and another follows.
                if let next = queuedLoudness[boundary.descriptor.id]?.0, next.playing.locator.isRemote, isPlaying, !pauseTransitionPending {
                    noteFailure(of: next, RemoteAudioError(cause))
                    onSongsSkipped?(SkippedSongs(songs: [.init(next, reason: RemoteAudioError(cause).localizedDescription)], goesOn: true))
                    return reloadCurrentSource()
                }
            } else if playAnotherVersion() {
                return
            } else if let track = currentTrack, track.playing.locator.isRemote, isPlaying, !pauseTransitionPending {
                let reason = RemoteAudioError(cause)
                noteFailure(of: track, reason)
                if skip(track, because: reason.localizedDescription) { return }
            }
        }

        isPlaying = false
        currentTime = max(0, min(currentTime, duration))
        unloadCurrentSource()

        Log.error(
            "[RendererAudio] stopped track=\(currentTrack?.id.uuidString ?? "nil") position=\(String(format: "%.3f", currentTime))s segment=\(segmentID?.uuidString ?? "unassociated") error=\(error)",
            category: .audio
        )
        if case .sourceError(let reason) = error, currentTrack?.playing.locator.isRemote == true {
            lastPlaybackFailure = RemoteAudioError(reason).localizedDescription
        } else {
            lastPlaybackFailure = error.localizedDescription
        }
        NowPlayingService.shared.syncLocalPlaybackState()
    }

    private func bufferingChanged(_ isBuffering: Bool) {
        rendererIsBuffering = isBuffering
        versionSwitch?.cancel()
        versionSwitch = isBuffering ? Task { [weak self] in
            try? await Task.sleep(for: Self.versionSwitchDelay)
            // While the next song is due, it is the one that waits.
            guard !Task.isCancelled, let self, self.rendererIsBuffering, self.spatialPendingBoundary == nil else { return }
            self.playAnotherVersion()
        } : nil
    }

    /// Goes on from the same place with a version that has not failed yet.
    /// The one that broke off is tried again when none of the others opens.
    @discardableResult
    private func playAnotherVersion() -> Bool {
        guard isPlaying, !pauseTransitionPending, let track = currentTrack,
              case .remote(let song) = track.playing.locator else { return false }
        let broken = track.playing
        let others = playbackVersions(of: track).filter {
            guard $0.trackID != broken.trackID, $0.isAvailable, !brokenVersions.contains($0.trackID) else { return false }
            return if case .remote(let song) = $0.locator { remoteSources.canStandIn(song.source) } else { true }
        }
        guard let next = others.first else { return false }
        brokenVersions.insert(broken.trackID)
        remoteSources.rest(song.source)
        let position = max(0, min(spatialPendingSeek?.position ?? currentTime, duration))
        Log.info("[PlaybackPipeline] another version takes over track=\(track.id.uuidString) position=\(String(format: "%.3f", position))s", category: .audio)
        unloadCurrentSource()
        currentTime = position
        pendingRetryPositionSeconds = position
        skipUnavailableOnPrepare = false
        invalidatePreparation()
        track.play(version: next.trackID)
        startPreparing((others + [broken]).map { makePrepRequest(for: track, version: $0) }, for: track.id, generation: playGeneration)
        return true
    }

    /// Opens the current song once more, at the place it has reached.
    private func reloadCurrentSource() {
        guard let track = currentTrack else { return }
        let position = max(0, min(currentTime, duration)), version = track.playing
        unloadCurrentSource()
        currentTime = position
        pendingRetryPositionSeconds = position
        skipUnavailableOnPrepare = false
        invalidatePreparation()
        startPreparing([makePrepRequest(for: track, version: version)], for: track.id, generation: playGeneration)
    }

    /// Lets go of what plays and of the next song; the current song and its
    /// position stay.
    private func unloadCurrentSource() {
        let currentLeaseToRelease = currentFileLease
        let prefetchedLeaseToRelease = prefetchedResource?.lease
        currentFileLease = nil
        prefetchedResource = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        scheduleGeneration &+= 1
        prefetchAttemptedForCurrentItem = false
        prefetchedTrackID = nil

        cancelPendingCompletion()
        activeTimelineToken = UUID()
        pendingRendererStartSegmentID = nil
        rendererLoadSegmentID = nil
        spatialCurrentSegmentID = nil
        spatialPendingBoundary = nil
        spatialPendingSeek = nil
        currentFileURL = nil
        smartController.endSeek()
        stopProgressTimer()
        audioFile = nil
        AudioAnalysisHub.shared.setPlaying(false)
        AudioAnalysisHub.shared.disableRendererFeed()
        rendererPipeline.stop {
            currentLeaseToRelease?.release()
            prefetchedLeaseToRelease?.release()
        }
    }

    public func pause() {
        guard isPlaying else { return }
        pauseTransitionPending = audioFile != nil
        isPlaying = false

        if LogConfig.audioVerbose {
            Log.info(
                "[AudioDiagnostics] pause currentTime=\(String(format: "%.3f", currentTime)) operation=\(FirstUseHitchDiagnostics.currentOperationStack())",
                category: .audio
            )
        }
        cancelPendingCompletion()
        if spatialPendingSeek != nil {
            spatialPendingSeek = nil
            smartController.endSeek()
        }
        rendererPipeline.pause()
    }

    public func resume() {
        guard let currentTrack else { return }
        pauseTransitionPending = false
        if audioFile == nil {
            if prepTask != nil {
                if restorePausedGeneration == playGeneration {
                    pendingRetryPositionSeconds = pendingRestorePositionSeconds
                    pendingRestorePositionSeconds = nil
                    restorePausedGeneration = nil
                }
                isPlaying = true
            } else if !isPlaying {
                retryCurrentTrackAtSavedPosition(currentTrack)
            }
            return
        }
        guard !isPlaying else { return }

        if LogConfig.audioVerbose {
            Log.info(
                "[AudioDiagnostics] resume currentTime=\(String(format: "%.3f", currentTime)) operation=\(FirstUseHitchDiagnostics.currentOperationStack())",
                category: .audio
            )
        }
        applyLookaheadPreferenceChangeIfNeeded(reason: "resume")
        // A lyric-row tap can seek while paused and resume before the
        // asynchronous timeline load commits. Preserve that latest intent.
        if var pendingSeek = spatialPendingSeek {
            pendingSeek.wasPlaying = true
            spatialPendingSeek = pendingSeek
        }
        refreshOutputLatency(force: true)
        rendererPipeline.play()
        AudioAnalysisHub.shared.setPlaying(true)
        isPlaying = true
        startProgressTimer()
    }

    private func retryCurrentTrackAtSavedPosition(_ track: Track) {
        let position = max(0, min(currentTime, duration))
        pendingRetryPositionSeconds = position
        skipUnavailableOnPrepare = false
        brokenVersions = []
        isPlaying = true
        invalidatePreparation()
        let generation = playGeneration
        startPreparing(makePrepRequests(for: track), for: track.id, generation: generation)
    }

    public func stop() {
        stopPlayback(clearQueue: true, keepPlayingState: false)
    }

    private func stopPlayback(clearQueue: Bool, keepPlayingState: Bool = false) {
        Log.info(
            "[PlaybackPipeline] stopPlayback clearQueue=\(clearQueue) keepPlaying=\(keepPlayingState) currentTrack=\(currentTrack?.id.uuidString ?? "nil") operation=\(FirstUseHitchDiagnostics.currentOperationStack())",
            category: .audio
        )
        // Drop any armed paused-restore intent: a new load is taking over.
        // restorePausedPlayback re-arms this *after* startPlayback returns, so
        // clearing here only discards stale intent from a superseded load.
        restorePausedGeneration = nil
        pendingRestorePositionSeconds = nil
        pendingRetryPositionSeconds = nil

        invalidatePreparation()
        cancelPendingCompletion()
        pauseTransitionPending = false
        queuedLoudness.removeAll()
        activeTimelineToken = UUID()
        let prefetchedToRelease = resetGaplessSchedulingState(
            reason: "stopPlayback",
            discardPendingRendererSegment: false
        )
        pendingRendererStartSegmentID = nil
        rendererLoadSegmentID = nil
        spatialCurrentSegmentID = nil
        spatialCurrentLogicalStart = 0
        spatialClockTime = 0
        spatialPendingSeek = nil
        smartController.endSeek()
        AudioAnalysisHub.shared.setPlaying(false)
        AudioAnalysisHub.shared.disableRendererFeed()
        stopProgressTimer()
        let currentLeaseToRelease = currentFileLease
        currentFileLease = nil
        currentFileURL = nil
        audioFile = nil
        activeDecodedStartFrame = 0
        activeDecodedFrameCount = nil
        prefetchedDecodedRange = nil
        activeNormalizationGain = 1
        currentLoudnessPlan = nil
        currentLoudnessContext = nil
        audibleLoudnessGainDB = nil
        publishLoudnessDecision(nil)
        rendererPipeline.stop {
            currentLeaseToRelease?.release()
            prefetchedToRelease?.lease.release()
        }

        if !keepPlayingState {
            isPlaying = false
        }
        currentTime = 0
        duration = 0
        currentTrack = nil

        if clearQueue {
            smartController.stop()
        }
    }

    public func seek(to seconds: Double) {
        guard let audioFile = audioFile else {
            guard currentTrack != nil else { return }
            let position = max(0, min(seconds, duration))
            if restorePausedGeneration == playGeneration {
                pendingRestorePositionSeconds = position
            } else {
                pendingRetryPositionSeconds = position
            }
            currentTime = position
            smartController.beginSeek()
            smartController.recordSeek(to: position)
            smartController.endSeek()
            return
        }

        let wasPlaying = isPlaying && !pauseTransitionPending
        if LogConfig.audioVerbose {
            Log.info(
                "[AudioDiagnostics] seek target=\(String(format: "%.3f", seconds)) wasPlaying=\(wasPlaying) operation=\(FirstUseHitchDiagnostics.currentOperationStack())",
                category: .audio
            )
        }

        smartController.beginSeek()

        seekSpatialRenderer(to: seconds, file: audioFile, wasPlaying: wasPlaying)
    }

    private func seekSpatialRenderer(
        to seconds: Double,
        file: AudioDecoderResource,
        wasPlaying: Bool
    ) {
        cancelPendingCompletion()
        invalidateScheduleToken()
        let targetFrame = AVAudioFramePosition(seconds * sampleRate)
        guard targetFrame >= 0, targetFrame < file.length else {
            Log.warning("[SpatialAudio] seek target out of range frame=\(targetFrame)", category: .audio)
            smartController.endSeek()
            return
        }

        let position = max(0, min(seconds, duration))
        let provider = file.makeProvider(startingFrame: activeDecodedStartFrame, frameCount: activeDecodedFrameCount)
        let segmentID = UUID()
        spatialCurrentSegmentID = segmentID
        rendererLoadSegmentID = segmentID
        pendingRendererStartSegmentID = nil
        spatialCurrentLogicalStart = 0
        spatialClockTime = position
        spatialPendingSeek = SpatialPendingSeek(
            segmentID: segmentID,
            position: position,
            wasPlaying: wasPlaying
        )
        spatialPendingBoundary = nil
        currentTime = position
        smartController.recordSeek(to: currentTime)

        refreshOutputLatency(force: true)
        rendererPipeline.setAnalysisLeadSeconds(lookaheadSeconds)
        rendererPipeline.setAnalysisDeliveryLeadSeconds(lookaheadSeconds)
        rendererPipeline.setSpectrumLeadSeconds(spectrumLeadSeconds)
        // Drop the old analysis window and stop its processing timer before the
        // asynchronous renderer load can begin. The commit callback above
        // restarts it only after the new timeline wins.
        AudioAnalysisHub.shared.enableRendererFeed()
        AudioAnalysisHub.shared.setPlaying(false)
        stopProgressTimer()
        rendererPipeline.load(
            source: provider,
            sourcePosition: targetFrame,
            // The descriptor anchor represents source time zero; the
            // pipeline adds `sourcePosition` to the first buffer PTS.
            presentationStartSeconds: lookaheadSeconds,
            clockTimeSeconds: position,
            segmentID: segmentID,
            autoplay: wasPlaying,
            normalizationGain: activeNormalizationGain
        )
        isPlaying = wasPlaying
    }

    // MARK: - Queue Management

    public func updateQueueTracks(_ tracks: [Track], excludingFromRecommendations excludedIDs: Set<UUID>) {
        if tracks.isEmpty {
            smartController.clearUpcomingTracks()
        } else {
            smartController.updateQueue(tracks: tracks, excludingFromRecommendations: excludedIDs)
        }
        reconcileGaplessQueue()
    }

    public func appendTracksToQueue(_ tracks: [Track]) {
        smartController.appendTracks(tracks)
        reconcileGaplessQueue()
    }

    public func refreshQueueContext(_ tracks: [Track]) {
        smartController.refreshQueueContext(tracks)
        reconcileGaplessQueue()
    }

    public func removeTracksFromQueue(_ ids: Set<UUID>) {
        if let currentTrack, ids.contains(currentTrack.id) {
            stop()
            return
        }
        smartController.removeTracks(ids)
        reconcileGaplessQueue()
    }

    public func playbackQueueSnapshot() -> PlaybackQueueSnapshot? {
        smartController.queueSnapshot(temporaryMode: activePlaybackOrderModeOverride)
    }

    @discardableResult
    public func insertTracksAfterCurrent(_ tracks: [Track]) -> Int {
        let inserted = smartController.insertTracksAfterCurrent(tracks)
        if inserted > 0 { reconcileGaplessQueue() }
        return inserted
    }

    public func refreshTracks(_ tracks: [Track]) {
        let refreshedByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        guard !refreshedByID.isEmpty else { return }
        smartController.refreshTracks(tracks)
        reconcileGaplessQueue()

        // Update current track if it was refreshed
        if let currentID = currentTrack?.id, let refreshedTrack = refreshedByID[currentID] {
            currentTrack = refreshedTrack
            // An opened file says itself how long it is.
            if audioFile == nil { duration = refreshedTrack.duration }
            NotificationCenter.default.post(name: .playbackTrackDidChange, object: nil)
        }
    }

    public func next() {
        syncShuffleStateIfNeeded()
        smartController.nextTrack()
    }

    public func previous() {
        syncShuffleStateIfNeeded()

        // Standard behavior: if you're a few seconds in, restart.
        if currentTime > 3 {
            seek(to: 0)
            return
        }

        smartController.previousTrack()
    }

    private func syncShuffleStateIfNeeded() {
        guard activePlaybackOrderModeOverride == nil else { return }
        let enabled = AppSettings.shared.shuffleEnabled
        guard enabled != lastKnownShuffleEnabled else { return }

        lastKnownShuffleEnabled = enabled
        smartController.setShuffle(enabled)
        reconcileGaplessQueue()
    }

    // MARK: - Progress Timer

    private func startProgressTimer() {
        stopProgressTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateProgress()
            }
        }

        if let timer = progressTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func updateProgress() {
        applyLookaheadPreferenceChangeIfNeeded(reason: "progressTick")
        refreshOutputLatency()

        shareConnection()
        if let drainStartUptime {
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - drainStartUptime)
            currentTime = min(duration, drainStartTime + elapsed)
            if duration > 0 {
                smartController.updateProgress(currentTime: currentTime, duration: duration)
            }
            return
        }

        updateSpatialRendererProgress()
    }

    private func updateSpatialRendererProgress() {
        guard isPlaying || pauseTransitionPending, spatialPendingSeek == nil else { return }

        let mediaTime = spatialClockTime - spatialCurrentLogicalStart
        currentTime = max(0, min(mediaTime, duration))
        if duration > 0 {
            smartController.updateProgress(currentTime: currentTime, duration: duration)
        }

        // A pause fade still advances the audible clock, but cannot prefetch or
        // auto-advance into another track after the user's pause command.
        guard isPlaying else { return }
        maybeTriggerGaplessPrefetch()

        guard duration > 0, mediaTime >= duration - 0.02 else { return }
        if let pending = spatialPendingBoundary {
            if let reason = spatialGaplessBoundaryBlockReason(pending: pending) {
                logGaplessFallback(
                    reason,
                    context: "renderer boundary track=\(pending.descriptor.id.uuidString.prefix(8))"
                )
                abandonSpatialGaplessAndFinalize()
            } else {
                commitSpatialGaplessBoundary(pending)
            }
            return
        }

        let token = activeTimelineToken
        // The progress observer intentionally accepts a 20 ms boundary
        // tolerance. Include any not-yet-reached media tail in the drain so a
        // tick just before `duration` can never pause the renderer early.
        let drainDelay = lookaheadSeconds + max(0, duration - mediaTime)
        if drainDelay > 0 {
            beginDrain(delaySeconds: drainDelay, token: token)
        } else {
            finalizePlaybackCompletion(token: token)
        }
    }

    // MARK: - Gapless Prefetch

    /// Decide whether to prefetch the upcoming track for a seamless join. Called
    /// every progress tick; the guards make it fire at most once per current item.
    private func maybeTriggerGaplessPrefetch() {
        syncShuffleStateIfNeeded()
        guard gaplessEnabled else { return }
        guard isPlaying else { return }
        if prefetchedTrackID != nil { reconcileGaplessQueue() }
        guard !prefetchAttemptedForCurrentItem, prefetchTask == nil else { return }
        guard spatialPendingBoundary == nil else { return }
        guard duration > 0 else { return }

        guard canPrefetchNextTrack else { return }

        let remaining = duration - currentTime
        guard remaining <= max(Self.remotePrefetchLeadSeconds, Self.gaplessPrefetchLeadSeconds) else { return }
        let isNextRemote = nextQueuedTrack.map(playsFromServer) == true
        guard remaining <= (isNextRemote ? Self.remotePrefetchLeadSeconds : Self.gaplessPrefetchLeadSeconds) else { return }
        if isNextRemote, secondsAhead < Self.comfortableSeconds { return }

        triggerGaplessPrefetch()
    }

    private func playsFromServer(_ track: Track) -> Bool { playbackVersions(of: track).first?.locator.isRemote == true }

    /// How long the current song goes on without its server.
    private var secondsAhead: Double { audioFile?.remote?.secondsAhead(of: currentTime) ?? .infinity }

    /// Downloads for the next song give way to the current one, and songs
    /// that have arrived are reported.
    private func shareConnection() {
        let next = prefetchedResource?.file.remote
        for case let audio? in [audioFile?.remote, next] where audio.isOriginal && audio.isComplete {
            onRemoteAudioArrived?(audio.song, audio.fileURL)
        }
        guard audioFile?.remote != nil else { return }
        if secondsAhead < Self.scarceSeconds {
            next?.setPaused(true)
            if prefetchTask != nil, nextQueuedTrack.map(playsFromServer) == true {
                _ = resetGaplessSchedulingState(reason: "current song needs the connection")
            }
        } else if secondsAhead >= Self.comfortableSeconds {
            next?.setPaused(false)
        }
    }

    /// The next song follows without a gap.
    public var isNextTrackScheduled: Bool { spatialPendingBoundary != nil }

    private var canPrefetchNextTrack: Bool {
        effectivePlaybackOrderMode == .sequence || effectivePlaybackOrderMode == .shuffle
    }

    public var nextQueuedTrack: Track? {
        canPrefetchNextTrack ? smartController.peekNextForGapless() : nil
    }

    private func reconcileGaplessQueue() {
        guard prefetchAttemptedForCurrentItem else { return }
        let nextID = nextQueuedTrack?.id
        guard prefetchedTrackID != nextID else { return }
        _ = resetGaplessSchedulingState(reason: "queue changed")
    }

    private func triggerGaplessPrefetch() {
        prefetchAttemptedForCurrentItem = true
        if smartController.peekNextForGapless() == nil { smartController.prepareUpcomingTracks() }

        guard let nextTrack = nextQueuedTrack else {
            logGaplessFallback(.noNext, context: "prefetch")
            return
        }

        prefetchedTrackID = nextTrack.id
        let generation = scheduleGeneration
        let requests = makePrepRequests(for: nextTrack), trackID = nextTrack.id

        gaplessLog("[Gapless] prefetch started track=\(nextTrack.id.uuidString.prefix(8)) title=\(nextTrack.title) generation=\(generation)")

        // Task {} (not detached) inherits this @MainActor context: the heavy work
        // runs off-main inside the actor, then resumes on main. Captures only
        // Sendable values + self (never the Track).
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resource = try await self.prepActor.prepare(firstOf: requests)
                self.finishPrefetchIfCurrent(resource, generation: generation)
            } catch {
                self.handlePrefetchFailure(error, trackID: trackID, generation: generation)
            }
        }
    }

    /// MainActor: a prefetch finished preparing. Validate it is still wanted,
    /// then append it to the renderer's active timeline.
    private func finishPrefetchIfCurrent(_ resource: PreparedAudioResource, generation: UInt64) {
        guard generation == scheduleGeneration else {
            logGaplessFallback(.generationMismatch, context: "prepared track=\(resource.trackID.uuidString.prefix(8))")
            releaseSecurityScope(for: resource)
            return
        }
        prefetchTask = nil
        guard gaplessEnabled, isPlaying, spatialPendingBoundary == nil,
              nextQueuedTrack?.id == resource.trackID else {
            prefetchAttemptedForCurrentItem = false
            prefetchedTrackID = nil
            logGaplessFallback(.stateChanged, context: "prepared track=\(resource.trackID.uuidString.prefix(8))")
            releaseSecurityScope(for: resource)
            return
        }
        gaplessLog("[Gapless] prefetch prepared track=\(resource.trackID.uuidString.prefix(8)) duration=\(String(format: "%.1f", resource.duration)) generation=\(generation)")
        scheduleNextSpatial(resource)
    }

    // MARK: - AAC Gapless Trim (Phase 1.2)

    /// One resolved AAC trim: frames to skip at the head (encoder priming) and
    /// drop at the tail (encoder padding), plus the resulting scheduled segment.
    private struct AACTrimDecision {
        let headTrimFrames: AVAudioFramePosition
        let tailTrimFrames: AVAudioFramePosition
        let scheduledFrameCount: AVAudioFrameCount
        let scheduledDuration: Double
    }

    /// Initial playback and gapless continuation use the same decoded AAC crop
    /// as offline loudness. Reloads retain the range selected for this segment.
    private func resolveAACTrim(_ resource: PreparedAudioResource) -> AACTrimDecision? {
        let range = AACDecodedFrameRange.resolve(
            metadata: resource.aacGaplessInfo, decodedFrames: Int64(resource.frameLength),
            enabled: AppSettings.shared.audioAACGaplessTrimEnabled
        )
        guard range.isTrimmed else {
            if range.reason != "fullFile" {
                Log.warning("[AACGapless] skipped reason=\(range.reason) track=\(resource.trackID.uuidString.prefix(8))", category: .audio)
            }
            return nil
        }
        let tail = Int64(resource.frameLength) - range.startingFrame - range.frameCount
        gaplessLog("[AACGapless] applying headTrimFrames=\(range.startingFrame) tailTrimFrames=\(tail) track=\(resource.trackID.uuidString.prefix(8))")
        return AACTrimDecision(headTrimFrames: range.startingFrame, tailTrimFrames: tail,
            scheduledFrameCount: AVAudioFrameCount(range.frameCount),
            scheduledDuration: Double(range.frameCount) / resource.sampleRate)
    }

    /// MainActor: append the prepared next source to the renderer timeline.
    private func scheduleNextSpatial(_ resource: PreparedAudioResource) {
        let trim = resolveAACTrim(resource)
        let startFrame = trim?.headTrimFrames ?? 0
        let frameCount = trim?.scheduledFrameCount
        let provider = resource.file.makeProvider(
            startingFrame: startFrame,
            frameCount: frameCount
        )

        let nextTrack = smartController.peekNextForGapless()
        // The playing song keeps its version when it follows itself.
        if let nextTrack, nextTrack !== currentTrack {
            nextTrack.play(version: resource.versionID ?? nextTrack.id, streamProperties: resource.streamProperties)
        }
        let loudness = nextTrack.map { makeLoudnessPlan(track: $0, url: resource.resolvedURL) }
        guard let loadSegmentID = rendererLoadSegmentID,
              let descriptor = rendererPipeline.append(
                source: provider,
                expectedLoadSegmentID: loadSegmentID,
                normalizationGain: loudness?.decision.linearGain ?? 1
              ) else {
            logGaplessFallback(
                .notScheduledInTime,
                context: "renderer append failed track=\(resource.trackID.uuidString.prefix(8))"
            )
            releaseSecurityScope(for: resource)
            return
        }

        if let nextTrack, let loudness {
            queuedLoudness[descriptor.id] = (nextTrack, resource.resolvedURL, loudness)
        }
        let itemDuration = descriptor.duration
        let token = UUID()
        prefetchedResource = resource
        prefetchedDecodedRange = (startFrame, frameCount)
        spatialPendingBoundary = SpatialPendingBoundary(
            trackID: resource.trackID,
            descriptor: descriptor,
            token: token,
            duration: itemDuration
        )
        gaplessLog(
            "[SpatialGapless] queued next track=\(resource.trackID.uuidString.prefix(8)) ptsStart=\(String(format: "%.6f", descriptor.presentationStartSeconds)) duration=\(String(format: "%.3f", itemDuration)) headTrim=\(startFrame)"
        )
    }

    private func handlePrefetchFailure(_ error: Error, trackID: UUID, generation: UInt64) {
        guard generation == scheduleGeneration else { return }
        prefetchTask = nil
        if error is CancellationError { return }
        if case AudioFilePreparationActor.PrepError.cancelled = error { return }
        logGaplessFallback(.prefetchFailed, context: "track=\(trackID.uuidString.prefix(8)) error=\(error)")
        // A failed prepare never returns a resource. Let the next progress tick
        // prepare the replacement chosen by the same queue used at completion.
        if let reason = error as? RemoteAudioError, let track = nextQueuedTrack, track.id == trackID {
            noteFailure(of: track, reason)
            onSongsSkipped?(SkippedSongs(songs: [.init(track, reason: reason.localizedDescription)], goesOn: true))
        } else {
            smartController.markUnavailable(trackID)
        }
        prefetchAttemptedForCurrentItem = false
        prefetchedTrackID = nil
    }

    // MARK: - Playback Completion

    private func beginDrain(delaySeconds: Double, token: UUID) {
        cancelPendingCompletion()
        drainStartUptime = ProcessInfo.processInfo.systemUptime
        drainStartTime = duration
        currentTime = drainStartTime

        let audibleEnd = spatialCurrentLogicalStart + duration + lookaheadSeconds
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // The last moment of a song may still have to arrive.
            if self.audioFile?.remote != nil, token == self.activeTimelineToken,
               self.rendererIsBuffering || self.rendererClock < audibleEnd - 0.03 {
                self.beginDrain(delaySeconds: max(0.05, audibleEnd - self.rendererClock), token: token)
                return
            }
            self.finalizePlaybackCompletion(token: token)
        }
        completionWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0, delaySeconds),
            execute: work
        )
    }

    private var rendererClock: Double { rendererPipeline.synchronizer.currentTime().seconds }

    private func finalizePlaybackCompletion(token: UUID) {
        guard token == activeTimelineToken else { return }
        cancelPendingCompletion()
        stopProgressTimer()

        Log.info("[PlaybackPipeline] Playback completed: \(currentTrack?.title ?? "unknown")", category: .audio)

        rendererPipeline.pause()
        AudioAnalysisHub.shared.setPlaying(false)

        syncShuffleStateIfNeeded()
        let playbackOrderMode = effectivePlaybackOrderMode

        if playbackOrderMode == .stopAfterTrack {
            smartController.finishCurrentTrackForStopAfterTrack()
            isPlaying = false
            currentTime = duration
            return
        }

        if playbackOrderMode == .repeatOne, currentTrack != nil {
            smartController.replayCurrentTrackAfterCompletion()
            return
        }

        // Auto-advance via smart controller, or stop at queue end.
        if smartController.autoAdvance() == nil {
            isPlaying = false
            currentTime = duration
        }
    }

    // MARK: - Gapless Boundary

    private func spatialGaplessBoundaryBlockReason(
        pending: SpatialPendingBoundary
    ) -> GaplessFallbackReason? {
        if !AppSettings.shared.audioGaplessSchedulingEnabled { return .disabled }
        let playbackOrderMode = effectivePlaybackOrderMode
        if playbackOrderMode == .stopAfterTrack { return .stopAfterTrack }
        if playbackOrderMode == .repeatOne { return .repeatOne }
        guard let predicted = smartController.peekNextForGapless() else { return .noNext }
        guard predicted.id == pending.trackID else { return .predictionMismatch }
        return nil
    }

    private func commitSpatialGaplessBoundary(_ pending: SpatialPendingBoundary) {
        guard let resource = prefetchedResource,
              resource.trackID == pending.trackID else {
            logGaplessFallback(
                .notScheduledInTime,
                context: "renderer boundary missing prefetched resource"
            )
            abandonSpatialGaplessAndFinalize()
            return
        }

        // The logical/UI boundary intentionally leads the audible renderer PTS
        // by the configured delay. Keep the outgoing lease alive through that
        // tail so automatic renderer recovery can still re-read it.
        let outgoingLease = currentFileLease
        let outgoingSegmentID = spatialCurrentSegmentID
        let isOutgoingRemote = audioFile?.remote != nil
        resource.file.remote?.setPaused(false)
        prefetchedResource = nil
        currentFileURL = resource.resolvedURL
        currentFileLease = resource.lease
        audioFile = resource.file
        activeDecodedStartFrame = prefetchedDecodedRange?.start ?? 0
        activeDecodedFrameCount = prefetchedDecodedRange?.count
        prefetchedDecodedRange = nil
        sampleRate = resource.sampleRate
        duration = pending.duration
        spatialCurrentSegmentID = pending.descriptor.id
        if let queued = queuedLoudness.removeValue(forKey: pending.descriptor.id) {
            adoptCurrentLoudnessPlan(queued.plan, track: queued.track, url: queued.url)
        } else {
            currentLoudnessPlan = nil
            currentLoudnessContext = nil
            activeNormalizationGain = 1
            publishLoudnessDecision(nil)
        }
        spatialCurrentLogicalStart = pending.descriptor.presentationStartSeconds - lookaheadSeconds
        spatialPendingBoundary = nil
        activeTimelineToken = pending.token
        prefetchAttemptedForCurrentItem = false
        prefetchedTrackID = nil
        currentTime = max(0, min(spatialClockTime - spatialCurrentLogicalStart, duration))

        guard let advancedTrack = smartController.commitGaplessAdvance() else {
            Log.error(
                "[SpatialGapless] commit found no predicted next track; stopping renderer",
                category: .audio
            )
            stopProgressTimer()
            isPlaying = false
            AudioAnalysisHub.shared.setPlaying(false)
            AudioAnalysisHub.shared.disableRendererFeed()
            let currentLeaseToRelease = currentFileLease
            currentFileLease = nil
            audioFile = nil
            rendererPipeline.stop {
                outgoingLease?.release()
                currentLeaseToRelease?.release()
            }
            return
        }

        brokenVersions = []
        resource.silentSources.forEach { remoteSources.rest($0) }
        advancedTrack.availability = resource.newAvailability
        advancedTrack.play(version: resource.versionID ?? advancedTrack.id, streamProperties: resource.streamProperties)
        if resource.file.remote != nil, resource.file.info.estimatedFrames != true { onRemoteAudioOpened?(advancedTrack.playing.trackID, resource.duration) }
        if rendererIsBuffering { bufferingChanged(true) }
        if advancedTrack.playing.trackID == advancedTrack.id, let refreshed = resource.refreshedLocator {
            advancedTrack.mediaLocator = refreshed
            onAudioLocatorResolved?(advancedTrack.id, refreshed, resource.newAvailability)
        }
        releaseOutgoingSpatialScopeAfterAudibleBoundary(
            lease: outgoingLease,
            through: outgoingSegmentID,
            delay: lookaheadSeconds,
            notBefore: isOutgoingRemote ? pending.descriptor.presentationStartSeconds : nil
        )

        gaplessLog(
            "[SpatialGapless] boundary committed track=\(advancedTrack.id.uuidString) title=\(advancedTrack.title) logicalStart=\(String(format: "%.6f", spatialCurrentLogicalStart)) duration=\(String(format: "%.3f", duration))"
        )
        if duration > 0 {
            smartController.updateProgress(currentTime: currentTime, duration: duration)
        }
    }

    private func releaseOutgoingSpatialScopeAfterAudibleBoundary(
        lease: SecurityScopedResourceLease?,
        through segmentID: UUID?,
        delay: Double,
        notBefore audibleEnd: Double?
    ) {
        guard let lease, let segmentID else { return }
        let retireOutgoingSegment = { [rendererPipeline] in
            rendererPipeline.retireSegments(through: segmentID) {
                lease.release()
            }
        }
        if delay <= 0 {
            retireOutgoingSegment()
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // The clock stands still while the last moment is on its way.
                if let audibleEnd {
                    let timeline = self.rendererLoadSegmentID
                    while self.rendererLoadSegmentID == timeline, timeline != nil, self.rendererClock < audibleEnd {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
                retireOutgoingSegment()
            }
        }
    }

    private func abandonSpatialGaplessAndFinalize() {
        releasePrefetchedResource(reason: "rendererBoundaryFallback")
        spatialPendingBoundary = nil
        let token = activeTimelineToken
        let mediaTime = spatialClockTime - spatialCurrentLogicalStart
        let drainDelay = lookaheadSeconds + max(0, duration - mediaTime)
        if drainDelay > 0 {
            beginDrain(delaySeconds: drainDelay, token: token)
        } else {
            finalizePlaybackCompletion(token: token)
        }
    }

    // MARK: - File Access

    private func stopAccessingCurrentFile() {
        currentFileLease?.release()
        currentFileLease = nil
        currentFileURL = nil
    }

    // MARK: - Queue Access for Fullscreen Queue View

    public func currentQueueTracks() -> [Track] {
        return smartController.getCurrentQueue()
    }

    public func currentQueueDisplayIndex() -> Int? {
        return smartController.getCurrentQueueIndex()
    }

    public func playTrackFromQueue(at index: Int, expectedTrackID: UUID) {
        smartController.jumpToTrackInQueue(at: index, expectedTrackID: expectedTrackID)
    }

    /// Tries the first of these songs that is still queued. False: none is.
    public func playAgain(_ ids: [UUID]) -> Bool { smartController.playAgain(ids) }

    public func setShuffleEnabled(_ enabled: Bool) {
        activePlaybackOrderModeOverride = nil
        AppSettings.shared.shuffleEnabled = enabled
        lastKnownShuffleEnabled = enabled
        smartController.setShuffle(enabled)
        reconcileGaplessQueue()
    }

    public func discardCurrentPlaybackSessionStatsOnce() {
        smartController.discardCurrentSessionStatsOnFinalizeOnce()
    }

    public func prepareForTermination() {
        invalidatePreparation()
        restorePausedGeneration = nil
        pendingRestorePositionSeconds = nil
        pendingRetryPositionSeconds = nil
        smartController.endSeek()
        smartController.prepareForTermination()
        cancelPendingCompletion()
        activeTimelineToken = UUID()
        let prefetchedToRelease = resetGaplessSchedulingState(
            reason: "termination",
            discardPendingRendererSegment: false
        )
        pendingRendererStartSegmentID = nil
        rendererLoadSegmentID = nil
        spatialCurrentSegmentID = nil
        spatialPendingSeek = nil
        spatialCurrentLogicalStart = 0
        spatialClockTime = 0
        stopProgressTimer()
        isPlaying = false
        AudioAnalysisHub.shared.setPlaying(false)
        AudioAnalysisHub.shared.disableRendererFeed()
        let currentLeaseToRelease = currentFileLease
        currentFileLease = nil
        currentFileURL = nil
        audioFile = nil
        rendererPipeline.stop {
            currentLeaseToRelease?.release()
            prefetchedToRelease?.lease.release()
        }
    }

}
