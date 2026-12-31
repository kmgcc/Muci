import AppKit
import ApplicationServices
import Foundation
import Security

public enum ExternalPlaybackPermissions {
    nonisolated private static let musicBundleID = "com.apple.Music"
    nonisolated private static let appleEventsEntitlement = "com.apple.security.automation.apple-events"

    public static let appleMusicAccess = AppleMusicAccessCoordinator(environment: .init(
        check: { mayPrompt in
            let check = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return AppleMusicAccessState.notChecked }
                return appleMusicAutomationStatus(prompt: mayPrompt)
            }
            return await withTaskCancellationHandler {
                await check.value
            } onCancel: {
                check.cancel()
            }
        },
        prepareMusic: { await prepareMusicForAuthorization() },
        openAutomationSettings: { openAutomationSettings() }
    ))

    @MainActor
    private final class LaunchOutcome {
        var failed = false
    }

    @MainActor
    private static func prepareMusicForAuthorization() async -> AppleMusicAccessState.Problem? {
        if let problem = automationBundleProblem { return problem }
        guard !Task.isCancelled, !isMusicReady else { return nil }

        let launch = LaunchOutcome()
        if !runningMusicApps.contains(where: { !$0.isTerminated }) {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: musicBundleID) else {
                return .musicLaunchFailed
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { application, error in
                let failed = application == nil || error != nil
                Task { @MainActor in launch.failed = failed }
            }
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !isMusicReady {
            if launch.failed { return .musicLaunchFailed }
            if clock.now >= deadline { return .musicLaunchTimedOut }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return nil
            }
        }
        return nil
    }

    nonisolated private static var runningMusicApps: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID)
    }

    nonisolated private static var isMusicReady: Bool {
        runningMusicApps.contains { !$0.isTerminated && $0.isFinishedLaunching }
    }

    nonisolated private static let automationBundleProblem: AppleMusicAccessState.Problem? = {
        guard let reason = Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") as? String,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .missingUsageDescription
        }
        #if !DEBUG
        // Check the capability in the actual signed process. A packaging
        // problem is not the same thing as a choice the user can change.
        guard let task = SecTaskCreateFromSelf(nil),
              (SecTaskCopyValueForEntitlement(task, appleEventsEntitlement as CFString, nil) as? Bool) == true else {
            return .missingAppleEventsEntitlement
        }
        #endif
        return nil
    }()

    /// Only the explicit connection flow may enable the macOS dialog.
    nonisolated static func appleMusicAutomationStatus(prompt: Bool = false) -> AppleMusicAccessState {
        if let problem = automationBundleProblem { return .unavailable(problem) }
        guard isMusicReady else { return .musicNotRunning }
        let descriptor = NSAppleEventDescriptor(bundleIdentifier: musicBundleID)
        guard let aeDesc = descriptor.aeDesc else {
            return .unavailable(.systemStatus(Int32(paramErr)))
        }
        let status = aeDesc.withMemoryRebound(to: AEAddressDesc.self, capacity: 1) { target in
            AEDeterminePermissionToAutomateTarget(target, typeWildCard, typeWildCard, prompt)
        }
        switch status {
        case OSStatus(noErr): return .allowed
        case OSStatus(errAEEventWouldRequireUserConsent): return .needsConsent
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(procNotFound): return .musicNotRunning
        default: return .unavailable(.systemStatus(status))
        }
    }

    @MainActor
    private static func openAutomationSettings() -> Bool {
        openSystemSettings(path: "Privacy_Automation") || openSystemSettings(path: nil)
    }

    @MainActor
    public static func openSystemAudioCaptureSettings() {
        _ = openSystemSettings(path: "Privacy_ScreenCapture")
    }

    @MainActor
    private static func openSystemSettings(path: String?) -> Bool {
        let base = "x-apple.systempreferences:com.apple.preference.security"
        let urlString = path.map { "\(base)?\($0)" } ?? base
        guard let url = URL(string: urlString) else { return false }
        return NSWorkspace.shared.open(url)
    }
}
