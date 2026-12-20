import Foundation
import Observation

/// Only the Music.app Apple Event path requests macOS Automation access.
nonisolated enum AppleMusicAccessState: Equatable, Sendable {
    enum Problem: Equatable, Sendable {
        case missingUsageDescription
        case missingAppleEventsEntitlement
        case musicLaunchFailed
        case musicLaunchTimedOut
        case systemStatus(Int32)
    }

    enum Action: Equatable, Sendable {
        case connect
        case openAutomationSettings
        case recheck
    }

    case notChecked
    case musicNotRunning
    case needsConsent
    case denied
    case allowed
    case unavailable(Problem)

    var nextAction: Action? {
        switch self {
        case .notChecked, .musicNotRunning, .needsConsent,
             .unavailable(.musicLaunchFailed), .unavailable(.musicLaunchTimedOut):
            return .connect
        case .denied:
            return .openAutomationSettings
        case .unavailable(.systemStatus):
            return .recheck
        case .allowed, .unavailable(.missingUsageDescription), .unavailable(.missingAppleEventsEntitlement):
            return nil
        }
    }

    /// Only an affirmative silent preflight allows a background event.
    var permitsAppleEvents: Bool { self == .allowed }
}

@MainActor
@Observable
final class AppleMusicAccessCoordinator {
    nonisolated enum Activity: Equatable, Sendable {
        case idle
        case checking
        case connecting
        case requestingConsent
    }

    struct Environment {
        var check: @MainActor (_ mayPrompt: Bool) async -> AppleMusicAccessState
        var prepareMusic: @MainActor () async -> AppleMusicAccessState.Problem?
        var openAutomationSettings: @MainActor () -> Bool
    }

    private(set) var state: AppleMusicAccessState = .notChecked
    private(set) var activity: Activity = .idle
    private(set) var settingsOpenFailed = false
    @ObservationIgnored private(set) var revision: UInt64 = 0
    @ObservationIgnored private let environment: Environment

    init(environment: Environment) {
        self.environment = environment
    }

    var isBusy: Bool { activity != .idle }

    /// Called on appearance/reactivation, never via the prompt path.
    func refresh() async {
        guard !isBusy, !Task.isCancelled else { return }
        revision &+= 1
        activity = .checking
        defer { activity = .idle }
        let result = await environment.check(false)
        guard !Task.isCancelled else { return }
        state = result
        if result != .denied { settingsOpenFailed = false }
    }

    /// Shared by the Settings button and the onboarding button.
    func performPrimaryAction() async {
        guard !isBusy, !Task.isCancelled else { return }
        switch state.nextAction {
        case .openAutomationSettings:
            settingsOpenFailed = !environment.openAutomationSettings()
        case .recheck:
            await refresh()
        case .connect:
            revision &+= 1
            activity = .connecting
            settingsOpenFailed = false
            defer { activity = .idle }

            let preparationProblem = await environment.prepareMusic()
            guard !Task.isCancelled else { return }
            if let preparationProblem {
                state = .unavailable(preparationProblem)
                return
            }

            let preflight = await environment.check(false)
            guard !Task.isCancelled else { return }
            guard preflight == .needsConsent else {
                state = preflight
                return
            }
            activity = .requestingConsent
            let result = await environment.check(true)
            // Keep the system dialog's outcome if the triggering view disappeared after prompting.
            if result != .notChecked || !Task.isCancelled {
                state = result
            }
            // A denial leaves the explanation and explicit Settings button
            // visible. Do not take the user away from the app immediately.
        case nil:
            break
        }
    }

    /// Ignore a poll that predates a foreground check or request.
    func acceptRuntimeStatus(_ status: AppleMusicAccessState, revision originalRevision: UInt64) {
        guard !isBusy, revision == originalRevision else { return }
        if state != status { state = status }
        if status != .denied, settingsOpenFailed { settingsOpenFailed = false }
    }
}

nonisolated enum SystemNowPlayingAvailability: Equatable, Sendable {
    enum Diagnostic: Equatable, Sendable {
        case passed
        case adapterMissing
        case testClientMissing
        case launchFailed
        case timedOut
        case exited(Int32)
    }

    case notChecked
    case checking
    case receivingMetadata
    case waitingForMetadata
    case diagnostic(Diagnostic)

    /// Real stream data is stronger evidence than a synthetic self-test.
    static func resolve(isReceivingMetadata: Bool, diagnostic: Diagnostic) -> Self {
        isReceivingMetadata ? .receivingMetadata : .diagnostic(diagnostic)
    }

    func showingCurrentStream(isReceivingMetadata: Bool) -> Self {
        if isReceivingMetadata { return .receivingMetadata }
        // Do not keep saying data is live after the source or stream has stopped.
        return self == .receivingMetadata ? .waitingForMetadata : self
    }

    var canProceed: Bool {
        self == .receivingMetadata || self == .waitingForMetadata || self == .diagnostic(.passed)
    }
}
