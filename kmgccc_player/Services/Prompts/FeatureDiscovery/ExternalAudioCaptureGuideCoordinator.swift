//
//  ExternalAudioCaptureGuideCoordinator.swift
//  kmgccc_player
//
//  Contextual feature guide for external player audio capture & visualization.
//  Presents a lightweight actionable notice in the bottom-left sidebar notice
//  center without ever triggering audio capture or system permissions until
//  the user explicitly starts configuration.
//

import Foundation
import MuciAudio
import MuciFoundation
import MuciModels
import MuciPlayer

/// Persisted lifecycle state for a contextual feature guide.
enum ContextualFeatureGuideState: String, Codable, Equatable, Sendable {
    /// Feature has not yet been discovered by the user.
    case undiscovered
    /// Notice is currently on screen (runtime only; persisted as `.undiscovered`).
    case presented
    /// User explicitly closed the guide notice. Terminal.
    case dismissed
    /// User clicked the configuration action and entered settings.
    case configuring
    /// Feature has been configured successfully. Terminal.
    case configured

    var isTerminal: Bool {
        switch self {
        case .dismissed, .configured:
            return true
        case .undiscovered, .presented, .configuring:
            return false
        }
    }
}

/// Lightweight persistence store for contextual feature guides, sharing
/// `PromptDefaults.store` so debug prompt sandboxes apply automatically.
@MainActor
final class ContextualFeatureGuideStore {
    private static let keyPrefix = "kmgccc_player.featureGuide.state."

    private let defaults: UserDefaults

    init(defaults: UserDefaults = PromptDefaults.store) {
        self.defaults = defaults
    }

    func state(for guideID: String) -> ContextualFeatureGuideState {
        guard let rawValue = defaults.string(forKey: Self.keyPrefix + guideID),
              let stored = ContextualFeatureGuideState(rawValue: rawValue)
        else { return .undiscovered }
        // Only terminal states survive across launches; transient presentation
        // or interrupted configuration resets to `.undiscovered`.
        return stored.isTerminal ? stored : .undiscovered
    }

    func save(_ state: ContextualFeatureGuideState, for guideID: String) {
        let persisted: ContextualFeatureGuideState = state.isTerminal ? state : .undiscovered
        defaults.set(persisted.rawValue, forKey: Self.keyPrefix + guideID)
    }

    func remove(guideID: String) {
        defaults.removeObject(forKey: Self.keyPrefix + guideID)
    }
}

/// Drives the contextual sidebar notice guiding users to configure external
/// player audio capture when they use a supported external playback source.
@MainActor
final class ExternalAudioCaptureGuideCoordinator {
    static let guideID = "externalAudioCapture.v1"
    static let noticeKey = "featureGuide.externalAudioCapture"

    struct Copy {
        static let title = "新功能：外部音频支持可视化"
        static let detail = "现已支持捕获外部播放器的音频，在 Muci 中实现实时音频可视化。"
        static let actionTitle = "开始配置"
        static let systemImage = "waveform"
    }

    struct Environment {
        var isSupportedOS: () -> Bool
        var isCaptureEnabled: () -> Bool
        var isNoticeVisible: () -> Bool
        var isNoticeActiveOnScreen: () -> Bool = { true }
        var showNotice: (
            _ onAction: @escaping @MainActor () -> Void,
            _ onDismiss: @escaping @MainActor (_ userInitiated: Bool) -> Void
        ) -> Void
        var dismissNotice: (_ userInitiated: Bool) -> Void
        var openExternalAudioCaptureSettings: () -> Void
    }

    private(set) var state: ContextualFeatureGuideState
    private(set) var hasPresentedInCurrentLaunch = false
    private(set) var isStarted = false

    private let store: ContextualFeatureGuideStore
    private let environment: Environment
    private var currentSource: PlaybackSource = .local

    init(
        store: ContextualFeatureGuideStore = ContextualFeatureGuideStore(),
        environment: Environment
    ) {
        self.store = store
        self.environment = environment
        self.state = store.state(for: Self.guideID)
    }

    static func makeLive(
        uiState: UIStateViewModel,
        settings: AppSettings = .shared,
        store: ContextualFeatureGuideStore = ContextualFeatureGuideStore()
    ) -> ExternalAudioCaptureGuideCoordinator {
        ExternalAudioCaptureGuideCoordinator(
            store: store,
            environment: Environment(
                isSupportedOS: { CoreAudioProcessTapEngine.isSupportedOS },
                isCaptureEnabled: { settings.externalAudioCaptureEnabled },
                isNoticeVisible: { uiState.hasSidebarNotice(key: Self.noticeKey) },
                isNoticeActiveOnScreen: { uiState.sidebarNotice?.noticeKey == Self.noticeKey },
                showNotice: { onAction, onDismiss in
                    uiState.showSidebarNotice(
                        Copy.title,
                        detail: Copy.detail,
                        style: .feature,
                        systemImage: Copy.systemImage,
                        actionTitle: Copy.actionTitle,
                        isSticky: true,
                        noticeKey: Self.noticeKey,
                        onAction: onAction,
                        onDismiss: onDismiss
                    )
                },
                dismissNotice: { userInitiated in
                    uiState.dismissSidebarNotice(key: Self.noticeKey, userInitiated: userInitiated)
                },
                openExternalAudioCaptureSettings: {
                    uiState.requestSettingsNavigation(
                        category: .externalPlayback,
                        anchor: "external.audioCapture",
                        action: .startExternalAudioCaptureConfiguration
                    )
                }
            )
        )
    }

    /// Starts observing after initial app setup settles.
    /// Existing users who already enabled external audio capture are marked
    /// configured immediately and will never see this guide.
    func start(currentSource: PlaybackSource) {
        self.currentSource = currentSource
        isStarted = true
        if environment.isCaptureEnabled() {
            markConfigured(reason: "already_enabled_at_launch")
            return
        }
        evaluate(for: currentSource)
    }

    /// Called whenever `PlaybackCoordinator.activeSource` changes from any entry point.
    func handlePlaybackSourceChanged(_ source: PlaybackSource) {
        currentSource = source
        guard isStarted else { return }
        evaluate(for: source)
    }

    /// Called when the user toggles `externalAudioCaptureEnabled` in Settings
    /// or when the guided configuration enables it.
    func handleCaptureSettingChanged(
        enabled: Bool,
        captureState: ExternalAudioCaptureState,
        isAuthorizationProbing: Bool
    ) {
        if enabled {
            if environment.isNoticeVisible() {
                // Dismiss without marking as user-dismissed.
                if state == .presented {
                    state = .configuring
                }
                environment.dismissNotice(false)
            }
            confirmConfiguredIfEligible(
                captureState: captureState,
                isAuthorizationProbing: isAuthorizationProbing
            )
        } else {
            // If the user was already configured, turning the feature off later
            // keeps `.configured` so they are never re-guided like a new user.
            if state == .configuring {
                state = .undiscovered
                store.save(state, for: Self.guideID)
            }
        }
    }

    /// Called when `ExternalAudioCaptureCoordinator.state` transitions.
    func handleCaptureStateChanged(
        _ captureState: ExternalAudioCaptureState,
        isAuthorizationProbing: Bool
    ) {
        guard environment.isCaptureEnabled(), !state.isTerminal else { return }
        confirmConfiguredIfEligible(
            captureState: captureState,
            isAuthorizationProbing: isAuthorizationProbing
        )
    }

    /// Resets persisted and in-memory state. Debug tools only.
    func resetForDebugging() {
        if environment.isNoticeVisible() {
            state = .undiscovered
            environment.dismissNotice(false)
        }
        store.remove(guideID: Self.guideID)
        state = .undiscovered
        hasPresentedInCurrentLaunch = false
        if isStarted {
            evaluate(for: currentSource)
        }
    }

    // MARK: - Evaluation & Transitions

    private func evaluate(for source: PlaybackSource) {
        if environment.isCaptureEnabled() {
            markConfigured(reason: "capture_enabled")
            return
        }

        guard source.supportsExternalAudioCapture else {
            // Switching back to local playback dismisses an active guide notice
            // naturally without marking it as user-dismissed.
            if state == .presented || environment.isNoticeVisible() {
                if state == .presented {
                    state = .undiscovered
                }
                environment.dismissNotice(false)
                Log.debug("[ExternalAudioGuide] exited notice on switch to local playback", category: .ui)
            }
            return
        }

        guard environment.isSupportedOS(),
              !state.isTerminal,
              state != .presented,
              state != .configuring,
              !hasPresentedInCurrentLaunch,
              !environment.isNoticeVisible()
        else { return }

        state = .presented
        environment.showNotice(
            { [weak self] in self?.handleStartConfiguration() },
            { [weak self] userInitiated in self?.handleNoticeDismissed(userInitiated: userInitiated) }
        )
        if environment.isNoticeActiveOnScreen() {
            hasPresentedInCurrentLaunch = true
        }
        Log.info("[ExternalAudioGuide] presented notice for source=\(source.rawValue)", category: .ui)
    }

    private func handleStartConfiguration() {
        guard !state.isTerminal else { return }
        state = .configuring
        hasPresentedInCurrentLaunch = true
        environment.dismissNotice(false)
        environment.openExternalAudioCaptureSettings()
        Log.info("[ExternalAudioGuide] user started configuration", category: .ui)
    }

    private func handleNoticeDismissed(userInitiated: Bool) {
        guard state == .presented else { return }
        if userInitiated {
            state = .dismissed
            store.save(.dismissed, for: Self.guideID)
            Log.info("[ExternalAudioGuide] user dismissed notice", category: .ui)
        } else {
            state = .undiscovered
        }
    }

    private func confirmConfiguredIfEligible(
        captureState: ExternalAudioCaptureState,
        isAuthorizationProbing: Bool
    ) {
        guard !state.isTerminal else { return }
        switch captureState {
        case .capturingLive, .capturingSilent:
            markConfigured(reason: "capture_active_\(captureState.statusTitle)")
        case .standby, .targetNotRunning:
            if !isAuthorizationProbing {
                markConfigured(reason: "capture_ready_\(captureState.statusTitle)")
            }
        case .starting, .disabled, .permissionNeeded, .failed, .unsupportedOS:
            break
        }
    }

    private func markConfigured(reason: String) {
        guard state != .configured else { return }
        state = .configured
        store.save(.configured, for: Self.guideID)
        if environment.isNoticeVisible() {
            environment.dismissNotice(false)
        }
        Log.info("[ExternalAudioGuide] marked configured (\(reason))", category: .ui)
    }
}
