//
//  ExternalAudioCaptureCoordinator.swift
//  myPlayer2
//
//  App-owned coordinator for real-time external player audio capture via
//  Core Audio Process Tap. Manages lifecycle, pause grace window, route/process
//  recovery, silence-vs-permission classification, and explicit fallback to
//  the pre-recorded simulator without ever misrepresenting simulated data as
//  real captured audio.
//

import AppKit
import CoreAudio
import Foundation
import MuciAudio
import MuciFoundation
import MuciModels
import Observation

public nonisolated enum ExternalAudioCaptureState: Equatable, Sendable {
    /// User has not enabled real-time external audio capture.
    case disabled
    /// macOS version does not support Core Audio Process Tap (< 14.2).
    case unsupportedOS
    /// Enabled and idle (local playback, no visible visualizers, or paused beyond grace window).
    case standby
    /// External mode is active, but the target player is not currently running.
    case targetNotRunning
    /// Process Tap is initializing and awaiting its first audio callbacks.
    case starting
    /// Receiving real non-silent PCM from the target external player.
    case capturingLive
    /// Tap is active and firing, audio is currently silent (quiet musical passage).
    case capturingSilent
    /// Sustained zero-filled buffers while external player is playing (permission denied or protected audio).
    case permissionNeeded
    /// Core Audio tap/aggregate initialization failed.
    case failed(String)

    var isLiveTapActive: Bool {
        switch self {
        case .starting, .capturingLive, .capturingSilent:
            return true
        case .disabled, .unsupportedOS, .standby, .targetNotRunning, .permissionNeeded, .failed:
            return false
        }
    }

    public var statusTitle: String {
        switch self {
        case .disabled:
            return "未开启"
        case .unsupportedOS:
            return "系统不支持"
        case .standby:
            return "待机"
        case .targetNotRunning:
            return "播放器未运行"
        case .starting:
            return "连接中"
        case .capturingLive:
            return "实时捕获中"
        case .capturingSilent:
            return "静音中"
        case .permissionNeeded:
            return "需要权限"
        case .failed:
            return "捕获失败"
        }
    }
}

/// Pure, unit-testable state classifier distinguishing real quiet musical
/// passages from sustained zero-filled buffers (TCC denied or DRM silent output).
nonisolated struct ExternalAudioSignalClassifier: Sendable {
    static let silencePermissionTimeoutSeconds: TimeInterval = 4.5
    static let minimumCallbacksForSilenceVerdict: UInt64 = 60
    static let quietPassageHoldSeconds: TimeInterval = 0.6

    private(set) var hasObservedNonZeroAudio = false
    private(set) var tapStartedAt: TimeInterval = 0
    private(set) var playingSilenceStartAt: TimeInterval?
    private(set) var lastNonZeroAt: TimeInterval = 0

    mutating func reset(startedAt now: TimeInterval) {
        hasObservedNonZeroAudio = false
        tapStartedAt = now
        playingSilenceStartAt = nil
        lastNonZeroAt = 0
    }

    mutating func evaluate(
        now: TimeInterval,
        isPlaying: Bool,
        totalCallbacks: UInt64,
        nonZeroCallbacks: UInt64,
        lastPeak: Float
    ) -> ExternalAudioCaptureState {
        if nonZeroCallbacks > 0 || lastPeak > LockFreeAudioRingBuffer.nonZeroPeakThreshold {
            hasObservedNonZeroAudio = true
            playingSilenceStartAt = nil
            if lastPeak > LockFreeAudioRingBuffer.nonZeroPeakThreshold {
                lastNonZeroAt = now
                return .capturingLive
            }
            if now - lastNonZeroAt <= Self.quietPassageHoldSeconds {
                return .capturingLive
            }
            return .capturingSilent
        }

        // No non-zero audio has ever arrived on this tap yet.
        guard isPlaying else {
            playingSilenceStartAt = nil
            return totalCallbacks > 0 ? .capturingSilent : .starting
        }

        if playingSilenceStartAt == nil {
            playingSilenceStartAt = now
        }
        let silentPlayingDuration = now - (playingSilenceStartAt ?? now)
        if totalCallbacks >= Self.minimumCallbacksForSilenceVerdict
            && silentPlayingDuration >= Self.silencePermissionTimeoutSeconds
        {
            return .permissionNeeded
        }
        return totalCallbacks > 0 ? .capturingSilent : .starting
    }
}

@Observable
@MainActor
public final class ExternalAudioCaptureCoordinator {
    public static let shared = ExternalAudioCaptureCoordinator()

    private static let pauseGraceSeconds: TimeInterval = 4.0
    private static let routeRebuildDebounceSeconds: TimeInterval = 0.18
    private static let healthCheckIntervalSeconds: TimeInterval = 0.5
    private static let authorizationProbeDurationSeconds: TimeInterval = 1.2

    public private(set) var state: ExternalAudioCaptureState = .disabled
    private(set) var runtimeInfo: ProcessTapRuntimeInfo?
    private(set) var activeTarget: ExternalAudioTarget?
    public private(set) var isAuthorizationProbing = false

    @ObservationIgnored public var onStateChanged: (@MainActor (ExternalAudioCaptureState, Bool) -> Void)?

    /// True when consumers (`LEDMeterServiceProvider`, `AudioVisualizationService`,
    /// `SkinSceneAudio`, `SkinAudioFeed`) should read real captured PCM from
    /// `AudioAnalysisHub.shared` in external mode.
    public var usesLiveExternalAudio: Bool {
        playbackSource.isExternal && state.isLiveTapActive
    }

    /// True when the pre-recorded simulator drives external visualization.
    /// Simulator is used only when real-time capture is turned off; once enabled,
    /// an unavailable or failed capture stays silent rather than falling back.
    var usesSimulatedFallback: Bool {
        playbackSource.isExternal && !captureEnabled
    }

    @ObservationIgnored private var engine: CoreAudioProcessTapEngine?
    @ObservationIgnored private var playbackSource: PlaybackSource = .local
    @ObservationIgnored private var desiredTarget: ExternalAudioTarget?
    @ObservationIgnored private var isPlaying = false
    @ObservationIgnored private var hasVisibleConsumers = false
    @ObservationIgnored private var captureEnabled = false
    @ObservationIgnored private var isRunningTap = false
    @ObservationIgnored private var currentTapTarget: ExternalAudioTarget?
    @ObservationIgnored private var classifier = ExternalAudioSignalClassifier()

    @ObservationIgnored private var pauseGraceTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var healthCheckTask: Task<Void, Never>?
    @ObservationIgnored private var authProbeTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private weak var ledMeterProvider: LEDMeterServiceProvider?
    @ObservationIgnored private var isConfigured = false

    private init() {}

    /// Called once from `AppSessionHost.setupDependencies()`.
    public func configure(
        ledMeterProvider: LEDMeterServiceProvider,
        settings: AppSettings = .shared
    ) {
        self.ledMeterProvider = ledMeterProvider
        self.captureEnabled = settings.externalAudioCaptureEnabled

        if !isConfigured {
            isConfigured = true
            let engine = CoreAudioProcessTapEngine(
                onPCM: { samples, count, sampleRate, cbMach, inMach, _, overrunDrops, staleSkipped in
                    AudioAnalysisHub.shared.enqueueExternalTapMonoPCM(
                        samples,
                        count: count,
                        sampleRate: sampleRate,
                        callbackHostTimeMach: cbMach,
                        inputSampleHostTimeMach: inMach,
                        overrunDrops: overrunDrops,
                        staleSkippedFrames: staleSkipped
                    )
                },
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleEngineEvent(event)
                    }
                }
            )
            self.engine = engine

            AudioVisualizationVisibilityRegistry.shared.setDemandObserver { [weak self] visible in
                Task { @MainActor [weak self] in
                    self?.updateVisibleDemand(visible)
                }
            }

            let wsCenter = NSWorkspace.shared.notificationCenter
            let launchObs = wsCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                    .bundleIdentifier
                Task { @MainActor [weak self] in
                    self?.handleWorkspaceAppEvent(bundleIdentifier: bundleID, launched: true)
                }
            }
            let termObs = wsCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                    .bundleIdentifier
                Task { @MainActor [weak self] in
                    self?.handleWorkspaceAppEvent(bundleIdentifier: bundleID, launched: false)
                }
            }
            workspaceObservers = [launchObs, termObs]
        }

        reconcileState(reason: "configure")
    }

    // MARK: - Settings & Permission Triggers

    public func setCaptureEnabled(_ enabled: Bool) {
        guard captureEnabled != enabled else { return }
        captureEnabled = enabled
        if !enabled {
            cancelAuthorizationProbe()
        }
        reconcileState(reason: "setting_capture_enabled_\(enabled)")
        propagateRoutingToConsumers()
    }

    /// Invoked explicitly by user action (enabling live capture or clicking
    /// Authorize/Retry in Settings). Never called automatically at app launch.
    public func triggerAuthorizationOrRetry() {
        guard CoreAudioProcessTapEngine.isSupportedOS else {
            transitionState(to: .unsupportedOS)
            return
        }
        captureEnabled = true
        propagateRoutingToConsumers()
        cancelAuthorizationProbe()

        // If active external playback with visible visualizers is already running,
        // force a clean restart of the real tap right now. When paused or without
        // visible visualizers, fall through to the short probe tap so the system
        // permission flow still triggers on demand.
        if playbackSource.isExternal && hasVisibleConsumers && desiredTarget != nil && isPlaying {
            stopTapImmediately(clearState: false)
            reconcileState(reason: "manual_retry")
            return
        }

        // Otherwise run a short probe tap against Apple Music (or active target)
        // so macOS presents the System Audio Recording permission prompt on demand,
        // then immediately tears down the probe if nothing is currently displaying.
        let probeTarget = desiredTarget ?? Self.defaultProbeTarget()
        guard let probeTarget else {
            reconcileState(reason: "probe_no_target")
            return
        }

        isAuthorizationProbing = true
        transitionState(to: .starting)
        startTap(for: probeTarget)
        authProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.authorizationProbeDurationSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.isAuthorizationProbing = false
            self.authProbeTask = nil
            self.reconcileState(reason: "auth_probe_finished")
        }
    }

    // MARK: - Playback & Demand Updates

    func updatePlaybackContext(
        source: PlaybackSource,
        isPlaying: Bool,
        target: ExternalAudioTarget?
    ) {
        let sourceChanged = playbackSource != source
        let playingChanged = self.isPlaying != isPlaying
        let targetChanged = desiredTarget != target

        guard sourceChanged || playingChanged || targetChanged else { return }

        playbackSource = source
        self.isPlaying = isPlaying
        desiredTarget = source.isExternal ? target : nil

        if isRunningTap {
            AudioAnalysisHub.shared.setPlaying(isPlaying)
        }

        if sourceChanged && !source.isExternal {
            // Leaving external playback -> release tap immediately.
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
            reconcileState(reason: "switched_to_local")
            return
        }

        if playingChanged {
            if isPlaying {
                cancelPauseGrace()
            } else if isRunningTap {
                schedulePauseGrace()
            }
        }

        if targetChanged && isRunningTap && desiredTarget != currentTapTarget {
            scheduleDebouncedRebuild(reason: "target_changed")
        }

        reconcileState(reason: "playback_context_changed")
    }

    private func updateVisibleDemand(_ visible: Bool) {
        guard hasVisibleConsumers != visible else { return }
        hasVisibleConsumers = visible
        if !visible && !isAuthorizationProbing {
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
        }
        reconcileState(reason: "visibility_\(visible)")
    }

    /// Synchronously tears down capture during app termination.
    public func shutdownForTermination() {
        cancelPauseGrace()
        cancelRebuildDebounce()
        cancelHealthCheck()
        cancelAuthorizationProbe()
        if isRunningTap {
            AudioAnalysisHub.shared.setPlaying(false)
            AudioAnalysisHub.shared.disableExternalTapFeed()
        }
        engine?.stopSync()
        isRunningTap = false
        currentTapTarget = nil
        runtimeInfo = nil
        transitionState(to: captureEnabled ? .standby : .disabled)
    }

    // MARK: - Reconciliation

    private func reconcileState(reason: String) {
        guard CoreAudioProcessTapEngine.isSupportedOS else {
            stopTapImmediately(clearState: true)
            transitionState(to: .unsupportedOS)
            return
        }

        guard captureEnabled else {
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
            transitionState(to: .disabled)
            return
        }

        if isAuthorizationProbing {
            return
        }

        guard playbackSource.isExternal, hasVisibleConsumers else {
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
            transitionState(to: .standby)
            return
        }

        guard let target = desiredTarget else {
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
            transitionState(to: .targetNotRunning)
            return
        }

        // Check if target app is actually running when we have a bundle ID.
        if let bundleID = target.effectiveBundleID, !Self.isApplicationRunning(bundleIdentifier: bundleID) {
            cancelPauseGrace()
            stopTapImmediately(clearState: true)
            transitionState(to: .targetNotRunning)
            return
        }

        if !isPlaying {
            if isRunningTap {
                // Keep running through the pause grace window so rapid pause/resume is instant.
                if pauseGraceTask == nil {
                    schedulePauseGrace()
                }
                return
            }
            transitionState(to: .standby)
            return
        }

        // Active external playback + visible visualizers + enabled -> ensure tap is running!
        cancelPauseGrace()
        if !isRunningTap || currentTapTarget != target {
            startTap(for: target)
        }
    }

    private func startTap(for target: ExternalAudioTarget) {
        guard let engine else { return }
        cancelRebuildDebounce()

        let now = ProcessInfo.processInfo.systemUptime
        classifier.reset(startedAt: now)
        AudioPipelineLatencyTracker.shared.reset(sourceLabel: "external_tap(\(target.descriptionLabel))")

        activeTarget = target
        currentTapTarget = target
        isRunningTap = true

        AudioAnalysisHub.shared.enableExternalTapFeed()
        AudioAnalysisHub.shared.setPlaying(isPlaying || isAuthorizationProbing)

        transitionState(to: .starting)
        engine.start(target: target)
        startHealthCheck()
    }

    private func stopTapImmediately(clearState: Bool) {
        cancelRebuildDebounce()
        cancelHealthCheck()

        if isRunningTap {
            AudioAnalysisHub.shared.setPlaying(false)
            AudioAnalysisHub.shared.disableExternalTapFeed()
            engine?.stop()
        }
        isRunningTap = false
        currentTapTarget = nil
        runtimeInfo = nil
        if clearState {
            activeTarget = nil
        }
    }

    private func handleEngineEvent(_ event: CoreAudioProcessTapEngine.EngineEvent) {
        switch event {
        case .started(let info):
            runtimeInfo = info
            if state == .starting || state == .targetNotRunning || state == .permissionNeeded {
                transitionState(to: .capturingSilent)
            }
        case .stopped:
            runtimeInfo = nil
        case .routeOrFormatChanged(let reason):
            guard isRunningTap, !isAuthorizationProbing else { return }
            if runtimeInfo?.usesTapOnlyAggregate == false || reason == "tap_format_changed" || reason == "device_sample_rate_changed" {
                scheduleDebouncedRebuild(reason: reason)
            }
        case .processListChanged:
            guard captureEnabled, playbackSource.isExternal, hasVisibleConsumers else { return }
            if state == .targetNotRunning || (isRunningTap && (runtimeInfo?.matchedProcessObjectCount ?? 0) == 0) {
                scheduleDebouncedRebuild(reason: "process_list_changed")
            }
        case .failed(let error):
            isRunningTap = false
            currentTapTarget = nil
            runtimeInfo = nil
            AudioAnalysisHub.shared.setPlaying(false)
            AudioAnalysisHub.shared.disableExternalTapFeed()
            cancelHealthCheck()

            switch error {
            case .unsupportedOS:
                transitionState(to: .unsupportedOS)
            case .targetNotAvailable:
                transitionState(to: .targetNotRunning)
            default:
                transitionState(to: .failed(error.localizedDescription))
            }
        }
    }

    private func handleWorkspaceAppEvent(bundleIdentifier: String?, launched: Bool) {
        guard captureEnabled, playbackSource.isExternal, hasVisibleConsumers else { return }
        guard let targetBundle = desiredTarget?.effectiveBundleID?.lowercased(),
              let eventBundle = bundleIdentifier?.lowercased(),
              targetBundle == eventBundle else {
            return
        }
        if launched {
            scheduleDebouncedRebuild(reason: "target_app_launched")
        } else {
            stopTapImmediately(clearState: false)
            transitionState(to: .targetNotRunning)
        }
    }

    // MARK: - Timers & Health Evaluation

    private func schedulePauseGrace() {
        cancelPauseGrace()
        pauseGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pauseGraceSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pauseGraceTask = nil
            guard !self.isPlaying, self.isRunningTap else { return }
            Log.info("[ExternalAudioTap] pause grace elapsed; releasing capture resources", category: .audio)
            self.stopTapImmediately(clearState: false)
            self.transitionState(to: .standby)
        }
    }

    private func cancelPauseGrace() {
        pauseGraceTask?.cancel()
        pauseGraceTask = nil
    }

    private func scheduleDebouncedRebuild(reason: String) {
        cancelRebuildDebounce()
        rebuildDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.routeRebuildDebounceSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.rebuildDebounceTask = nil
            guard self.captureEnabled,
                  self.playbackSource.isExternal,
                  self.hasVisibleConsumers,
                  self.isPlaying,
                  let target = self.desiredTarget else {
                self.reconcileState(reason: "rebuild_cancelled_\(reason)")
                return
            }
            Log.info("[ExternalAudioTap] rebuilding tap reason=\(reason) target=\(target.descriptionLabel)", category: .audio)
            self.startTap(for: target)
        }
    }

    private func cancelRebuildDebounce() {
        rebuildDebounceTask?.cancel()
        rebuildDebounceTask = nil
    }

    private func startHealthCheck() {
        cancelHealthCheck()
        healthCheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.healthCheckIntervalSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }
                self.evaluateTapHealth()
            }
        }
    }

    private func cancelHealthCheck() {
        healthCheckTask?.cancel()
        healthCheckTask = nil
    }

    private func cancelAuthorizationProbe() {
        authProbeTask?.cancel()
        authProbeTask = nil
        isAuthorizationProbing = false
    }

    private func evaluateTapHealth() {
        guard isRunningTap, let engine else { return }
        let snap = engine.telemetrySnapshot()
        let now = ProcessInfo.processInfo.systemUptime
        let next = classifier.evaluate(
            now: now,
            isPlaying: isPlaying,
            totalCallbacks: snap.totalCallbacks,
            nonZeroCallbacks: snap.nonZeroCallbacks,
            lastPeak: snap.lastPeak
        )
        if next != state {
            if next == .permissionNeeded {
                let runningOut = currentTapTarget.map { engine.isTargetProcessRunningOutput($0) } ?? false
                Log.warning(
                    "[ExternalAudioTap] sustained silence while playing (callbacks=\(snap.totalCallbacks) targetRunningOut=\(runningOut) target=\(currentTapTarget?.descriptionLabel ?? "none")); likely missing System Audio Recording permission or protected audio stream",
                    category: .audio
                )
            } else if next == .capturingLive {
                Log.info(
                    "[ExternalAudioTap] live audio confirmed (callbacks=\(snap.totalCallbacks) nonZero=\(snap.nonZeroCallbacks) peak=\(String(format: "%.4f", snap.lastPeak)))",
                    category: .audio
                )
            }
            transitionState(to: next)
        }
    }

    // MARK: - Propagation to Visualization Consumers

    private func transitionState(to next: ExternalAudioCaptureState) {
        guard state != next else { return }
        state = next
        propagateRoutingToConsumers()
        onStateChanged?(next, isAuthorizationProbing)
    }

    public func syncRoutingToConsumers() {
        propagateRoutingToConsumers()
    }

    private func propagateRoutingToConsumers() {
        let live = usesLiveExternalAudio
        let simulated = usesSimulatedFallback

        AudioVisualizationVisibilityRegistry.shared.setExternalSimulatorAllowed(simulated)
        ledMeterProvider?.setExternalAudioRouting(
            usesLiveExternalAudio: live,
            usesSimulatedFallback: simulated
        )
        AudioVisualizationService.shared.setExternalAudioMode(
            isExternal: playbackSource.isExternal,
            usesLiveCapture: live,
            usesSimulatedFallback: simulated
        )
    }

    // MARK: - Helpers

    private static func isApplicationRunning(bundleIdentifier: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains { !$0.isTerminated }
    }

    private static func defaultProbeTarget() -> ExternalAudioTarget? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            .first(where: { !$0.isTerminated })
        {
            return ExternalAudioTarget(
                sourceName: PlaybackSource.appleMusic.rawValue,
                bundleIdentifier: "com.apple.Music",
                pid: app.processIdentifier,
                displayName: "Apple Music"
            )
        }
        return ExternalAudioTarget(
            sourceName: PlaybackSource.appleMusic.rawValue,
            bundleIdentifier: "com.apple.Music",
            pid: nil,
            displayName: "Apple Music"
        )
    }
}
