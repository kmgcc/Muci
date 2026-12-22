import Foundation

@main
@MainActor
struct ExternalPlaybackAccessRegressionTests {
    private final class Probe {
        var musicIsOpen = false
        var preparationProblem: AppleMusicAccessState.Problem?
        var pausePreparation = false
        var holdConsent = false
        var consentContinuation: CheckedContinuation<Void, Never>?
        var authorization: AppleMusicAccessState = .needsConsent
        var consentResult: AppleMusicAccessState = .allowed
        var canOpenSettings = true
        var events: [String] = []

        func coordinator() -> AppleMusicAccessCoordinator {
            AppleMusicAccessCoordinator(environment: .init(
                check: { mayPrompt in
                    self.events.append(mayPrompt ? "consent" : "preflight")
                    if !self.musicIsOpen { return .musicNotRunning }
                    if mayPrompt {
                        if self.holdConsent {
                            await withCheckedContinuation { continuation in
                                self.consentContinuation = continuation
                            }
                        }
                        self.authorization = self.consentResult
                    }
                    return self.authorization
                },
                prepareMusic: {
                    self.events.append("prepare")
                    if self.pausePreparation {
                        try? await Task.sleep(for: .seconds(30))
                    }
                    if let problem = self.preparationProblem { return problem }
                    self.musicIsOpen = true
                    return nil
                },
                openAutomationSettings: {
                    self.events.append("settings")
                    return self.canOpenSettings
                }
            ))
        }
    }

    static func main() async {
        await oneClickStartsClosedMusicAndRequestsConsent()
        await oneClickDoesNotRerequestAnExistingGrant()
        await refusalAndManualRecovery()
        await setupErrorsDoNotOpenSystemSettings()
        await cancellingWhileMusicStartsNeverRequestsConsent()
        await cancellingDuringConsentKeepsDialogResult()
        await olderRuntimeResultDoesNotOverwriteRecovery()
        await concurrentConnectsOnlyPresentOnePrompt()
        distinguishPlayerHealthFromAccess()
        runtimeTitleKeysMatchLocalizationContract()
        print("Passed 10 external playback access regressions.")
    }

    private static func oneClickStartsClosedMusicAndRequestsConsent() async {
        let probe = Probe()
        let access = probe.coordinator()
        await access.refresh()
        precondition(access.state == .musicNotRunning && probe.events == ["preflight"])
        await access.performPrimaryAction()
        precondition(access.state == .allowed)
        precondition(probe.events == ["preflight", "prepare", "preflight", "consent"])
        precondition(!access.isBusy)
    }

    private static func oneClickDoesNotRerequestAnExistingGrant() async {
        let probe = Probe()
        probe.authorization = .allowed
        let access = probe.coordinator()
        await access.performPrimaryAction()
        precondition(access.state == .allowed && probe.events == ["prepare", "preflight"])
    }

    private static func refusalAndManualRecovery() async {
        let probe = Probe()
        probe.consentResult = .denied
        let access = probe.coordinator()
        await access.performPrimaryAction()
        precondition(access.state == .denied && access.state.nextAction == .openAutomationSettings)
        precondition(probe.events == ["prepare", "preflight", "consent"])
        probe.canOpenSettings = false
        await access.performPrimaryAction()
        precondition(probe.events.last == "settings" && access.settingsOpenFailed)
        await access.refresh()
        precondition(access.state == .denied && probe.events.filter { $0 == "consent" }.count == 1)
        probe.canOpenSettings = true
        await access.performPrimaryAction()
        precondition(!access.settingsOpenFailed)
        probe.authorization = .allowed
        await access.refresh()
        precondition(access.state == .allowed)
        probe.authorization = .denied
        await access.refresh()
        precondition(access.state == .denied && !access.state.permitsAppleEvents)
    }

    private static func setupErrorsDoNotOpenSystemSettings() async {
        for problem: AppleMusicAccessState.Problem in [
            .missingUsageDescription, .missingAppleEventsEntitlement, .musicLaunchFailed, .musicLaunchTimedOut
        ] {
            let probe = Probe()
            probe.preparationProblem = problem
            let access = probe.coordinator()
            await access.performPrimaryAction()
            precondition(access.state == .unavailable(problem))
            precondition(probe.events == ["prepare"])
            precondition(access.state.nextAction != .openAutomationSettings)
        }

        let probe = Probe()
        probe.musicIsOpen = true
        probe.authorization = .unavailable(.systemStatus(-50))
        let access = probe.coordinator()
        await access.refresh()
        await access.performPrimaryAction()
        precondition(probe.events == ["preflight", "preflight"])
    }

    private static func cancellingWhileMusicStartsNeverRequestsConsent() async {
        let probe = Probe()
        probe.pausePreparation = true
        let access = probe.coordinator()
        let connect = Task { await access.performPrimaryAction() }
        while probe.events.isEmpty { await Task.yield() }
        connect.cancel()
        await connect.value
        precondition(probe.events == ["prepare"] && access.state == .notChecked && !access.isBusy)
    }

    private static func cancellingDuringConsentKeepsDialogResult() async {
        let probe = Probe()
        probe.musicIsOpen = true
        probe.holdConsent = true
        probe.consentResult = .allowed
        let access = probe.coordinator()
        let connect = Task { await access.performPrimaryAction() }
        while probe.consentContinuation == nil { await Task.yield() }
        precondition(access.activity == .requestingConsent)
        connect.cancel()
        probe.consentContinuation?.resume()
        probe.consentContinuation = nil
        await connect.value
        precondition(probe.events == ["prepare", "preflight", "consent"])
        precondition(access.state == .allowed && !access.isBusy)

        let cancelledPreflight = Probe()
        cancelledPreflight.musicIsOpen = true
        cancelledPreflight.holdConsent = true
        cancelledPreflight.consentResult = .notChecked
        let secondAccess = cancelledPreflight.coordinator()
        await secondAccess.refresh()
        precondition(secondAccess.state == .needsConsent)
        let secondConnect = Task { await secondAccess.performPrimaryAction() }
        while cancelledPreflight.consentContinuation == nil { await Task.yield() }
        secondConnect.cancel()
        cancelledPreflight.consentContinuation?.resume()
        cancelledPreflight.consentContinuation = nil
        await secondConnect.value
        precondition(secondAccess.state == .needsConsent && !secondAccess.isBusy)
    }

    private static func olderRuntimeResultDoesNotOverwriteRecovery() async {
        let probe = Probe()
        probe.musicIsOpen = true
        probe.authorization = .allowed
        let access = probe.coordinator()
        let oldRevision = access.revision
        await access.refresh()
        access.acceptRuntimeStatus(.denied, revision: oldRevision)
        precondition(access.state == .allowed)
        access.acceptRuntimeStatus(.denied, revision: access.revision)
        precondition(access.state == .denied)
        precondition(!AppleMusicAccessState.needsConsent.permitsAppleEvents)
        precondition(!AppleMusicAccessState.unavailable(.systemStatus(-50)).permitsAppleEvents)
        precondition(AppleMusicAccessState.allowed.permitsAppleEvents)
    }

    private static func concurrentConnectsOnlyPresentOnePrompt() async {
        let probe = Probe()
        probe.pausePreparation = true
        let access = probe.coordinator()
        let connect = Task { await access.performPrimaryAction() }
        while probe.events.isEmpty { await Task.yield() }
        await access.refresh()
        await access.performPrimaryAction()
        precondition(probe.events == ["prepare"])
        connect.cancel()
        await connect.value
        probe.pausePreparation = false
        await access.performPrimaryAction()
        precondition(probe.events == ["prepare", "prepare", "preflight", "consent"])
    }

    private static func distinguishPlayerHealthFromAccess() {
        let good = SystemNowPlayingAvailability.resolve(isReceivingMetadata: false, diagnostic: .passed)
        let slow = SystemNowPlayingAvailability.resolve(isReceivingMetadata: false, diagnostic: .timedOut)
        let missing = SystemNowPlayingAvailability.resolve(isReceivingMetadata: false, diagnostic: .adapterMissing)
        let streaming = SystemNowPlayingAvailability.resolve(isReceivingMetadata: true, diagnostic: .exited(1))
        precondition(good == .diagnostic(.passed) && good.canProceed && good != .receivingMetadata)
        precondition(slow == .diagnostic(.timedOut) && !slow.canProceed)
        precondition(missing == .diagnostic(.adapterMissing) && !missing.canProceed)
        precondition(streaming == .receivingMetadata && streaming.canProceed)
        precondition(streaming.showingCurrentStream(isReceivingMetadata: false) == .waitingForMetadata)
        precondition(good.showingCurrentStream(isReceivingMetadata: false) == good)
        precondition(slow.showingCurrentStream(isReceivingMetadata: true) == .receivingMetadata)
    }

    private static func runtimeTitleKeysMatchLocalizationContract() {
        precondition(ExternalPlaybackAccessCopy.runtimeTitleKey(.unavailable(.missingUsageDescription)) == "external.apple.runtime_package")
        precondition(ExternalPlaybackAccessCopy.runtimeTitleKey(.unavailable(.missingAppleEventsEntitlement)) == "external.apple.runtime_package")
        precondition(ExternalPlaybackAccessCopy.runtimeTitleKey(.denied) == "external.apple.runtime_settings")
        precondition(ExternalPlaybackAccessCopy.runtimeTitleKey(.needsConsent) == "external.apple.runtime_settings")
        precondition(ExternalPlaybackAccessCopy.runtimeTitleKey(.musicNotRunning) == "external.apple.runtime_settings")
    }
}
