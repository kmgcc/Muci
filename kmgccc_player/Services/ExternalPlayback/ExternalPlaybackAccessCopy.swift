import Foundation

/// Shared copy for Settings and the first-run wizard.
nonisolated enum ExternalPlaybackAccessCopy {
    static func title(_ state: AppleMusicAccessState) -> String {
        switch state {
        case .notChecked, .needsConsent: text("external.apple.needs_consent", "Not connected")
        case .musicNotRunning: text("external.apple.music_closed", "Music is not running")
        case .denied: text("external.apple.denied", "Access is off")
        case .allowed: text("external.apple.allowed", "Access allowed")
        case .unavailable: text("external.apple.unavailable", "Could not connect")
        }
    }

    static func title(_ activity: AppleMusicAccessCoordinator.Activity) -> String {
        switch activity {
        case .idle, .checking: text("external.access.checking", "Checking")
        case .connecting: text("external.apple.connecting", "Connecting to Music")
        case .requestingConsent: text("external.apple.confirming", "Waiting for your choice")
        }
    }

    static func detail(_ state: AppleMusicAccessState) -> String {
        switch state {
        case .notChecked, .musicNotRunning, .needsConsent:
            text("external.apple.connect_detail", "Connect to let Muci follow songs and control playback in Music. Muci opens Music if needed, then macOS asks for your permission.")
        case .denied:
            text("external.apple.denied_detail", "In System Settings → Privacy & Security → Automation, expand Muci and turn on Music. If Muci isn't listed, check that you're running the latest official copy.")
        case .allowed:
            text("external.apple.allowed_detail", "Muci can follow songs and control playback in Music.")
        case .unavailable(.missingUsageDescription), .unavailable(.missingAppleEventsEntitlement):
            text("external.apple.package_detail", "This copy of Muci can't request Automation access. Install a current official build; there is no switch to turn on for this error.")
        case .unavailable(.musicLaunchFailed), .unavailable(.musicLaunchTimedOut):
            text("external.apple.launch_detail", "Open Music yourself and finish any setup Music shows, then try connecting again.")
        case .unavailable(.systemStatus(let status)):
            String(format: text("external.apple.error_detail", "macOS could not check Automation access (error %d). Keep Music open and check again."), status)
        }
    }

    static func actionTitle(_ action: AppleMusicAccessState.Action) -> String {
        switch action {
        case .connect: text("external.apple.connect", "Connect to Apple Music")
        case .openAutomationSettings: text("external.apple.open_automation", "Open Automation Settings")
        case .recheck: recheck
        }
    }

    static func runtimeTitle(_ state: AppleMusicAccessState) -> String {
        switch state {
        case .unavailable(.missingUsageDescription), .unavailable(.missingAppleEventsEntitlement):
            text("external.apple.runtime_package", "This Muci installation can't connect to Apple Music")
        default:
            text("external.apple.runtime_settings", "Open Settings → External Playback to connect Apple Music")
        }
    }

    static func title(_ state: SystemNowPlayingAvailability) -> String {
        switch state {
        case .notChecked: text("external.other.not_checked", "Not checked")
        case .checking: text("external.access.checking", "Checking")
        case .receivingMetadata: text("external.other.receiving", "Receiving playback information")
        case .waitingForMetadata: text("external.other.waiting", "Waiting for playback information")
        case .diagnostic(.passed): text("external.other.ready", "Ready for playback")
        case .diagnostic(.adapterMissing): text("external.other.missing_adapter", "Playback component missing")
        case .diagnostic(.testClientMissing): text("external.other.missing_test", "Diagnostic component missing")
        case .diagnostic(.timedOut): text("external.other.timeout", "Check timed out")
        case .diagnostic(.launchFailed), .diagnostic(.exited): text("external.other.check_failed", "Check failed")
        }
    }

    static func detail(_ state: SystemNowPlayingAvailability) -> String {
        switch state {
        case .notChecked, .checking:
            text("external.other.check_detail", "This checks whether Muci can read system playback information, not whether a privacy permission is enabled.")
        case .receivingMetadata:
            text("external.other.receiving_detail", "Muci is reading playback information from another player.")
        case .waitingForMetadata, .diagnostic(.passed):
            text("external.other.ready_detail", "Play a song in another app and select Other Players in Muci. No Automation access is needed.")
        case .diagnostic(.adapterMissing), .diagnostic(.testClientMissing):
            text("external.other.install_detail", "This copy of Muci is missing a playback component. Reinstall the official build if the problem continues.")
        case .diagnostic(.launchFailed), .diagnostic(.timedOut), .diagnostic(.exited):
            text("external.other.failure_detail", "Play a song in another app and check again. There is no corresponding switch in Privacy & Security.")
        }
    }

    static var automationTitle: String { text("external.apple.automation", "Automation access") }
    static var connectionTitle: String { text("external.other.connection", "Playback information") }
    static var recheck: String { text("external.access.retry", "Check again") }
    static var waitingForConsent: String { text("external.apple.confirm_detail", "Choose Allow in the macOS dialog to connect to Music.") }
    static var settingsOpenFailed: String { text("external.apple.settings_open_failed", "Couldn't open System Settings. Open it from the Apple menu and follow the path above.") }

    private static func text(_ key: String, _ english: String) -> String {
        NSLocalizedString(key, value: english, comment: "")
    }
}
