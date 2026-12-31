//
//  WhatsNewConfig.swift
//  myPlayer2
//
//  kmgccc_player - Which build announces itself, and who has seen it
//

import Foundation
import MuciInterface

enum WhatsNewConfig {

    /// Kept at 2.6.0 (Build 30) for patch release 2.6.1 (Build 31): installs
    /// jumping from 2.5.2 or earlier still see 2.6.0's card, while 2.6.0 users
    /// skip it and get only the sidebar post-update notice.
    static let targetBuild = AppBuild(30)

    private static let lastSeenBuildKey = "kmgccc_player.lastSeenWhatsNewBuild"

    private static var defaults: UserDefaults { PromptDefaults.store }

    private static var lastSeenBuild: AppBuild? {
        guard defaults.object(forKey: lastSeenBuildKey) != nil else { return nil }
        return AppBuild(defaults.integer(forKey: lastSeenBuildKey))
    }

    /// The onboarding belongs to the first launch of a fresh install.
    @MainActor
    static var shouldShowWelcome: Bool {
        AppInstallHistory.shared.currentLaunch?.isFreshInstall == true && lastSeenBuild == nil
    }

    @MainActor
    static func shouldShowWhatsNew() -> Bool {
        guard AppInstallHistory.shared.currentLaunch?.isFreshInstall == false else { return false }
        guard let lastSeenBuild else { return true }
        return lastSeenBuild < targetBuild
    }

    static func markAsSeen() {
        defaults.set(targetBuild.rawValue, forKey: lastSeenBuildKey)
    }

    #if DEBUG
    /// Sets the build whose announcement the user last saw; nil forgets it.
    static func seedLastSeenForDebugging(_ build: AppBuild?) {
        if let build {
            defaults.set(build.rawValue, forKey: lastSeenBuildKey)
        } else {
            defaults.removeObject(forKey: lastSeenBuildKey)
        }
    }
    #endif
}
