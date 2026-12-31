//
//  SkinSurroundings+App.swift
//  kmgccc_player
//
//  Connects the skins to the App's components, usage reports and install history.
//

import Foundation
import MuciInterface
import MuciSkins

extension SkinSurroundings {
    static let app = SkinSurroundings(
        registerComponents: { NativeSkinComponents.register(in: $0) },
        selectionChanged: { TelemetryService.shared.updateSkinState() },
        isUpgradedInstall: { AppInstallHistory.shared.installBaselineBuild != .legacyBaseline }
    )
}
