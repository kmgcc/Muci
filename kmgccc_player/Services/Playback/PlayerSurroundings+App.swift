//
//  PlayerSurroundings+App.swift
//  kmgccc_player
//
//  Connects the player to the skins, crash reports and the caches.
//

import Foundation
import MuciModels
import MuciPlayer
import MuciSkins

extension PlayerSurroundings {
    static let app = PlayerSurroundings(
        commandHandler: { AppDelegate.playbackCommandHandler },
        recordCommand: { command, source in
            CrashBreadcrumbRecorder.shared.record(
                .playbackCommand(command),
                metadata: [.source: .string(TelemetryPlaybackMode(source: source).rawValue)]
            )
        },
        recordSourceChange: { source in
            CrashBreadcrumbRecorder.shared.record(
                .playbackSourceChanged,
                metadata: [.source: .string(TelemetryPlaybackMode(source: source).rawValue)]
            )
        },
        trimMemory: { AppCaches.trimRoutinePlaybackMemory() },
        windowSkinShowsLevelMeter: {
            AudioVisualizationPreferences.shared.isSkinLEDEnabled(
                for: AppSettings.shared.selectedNowPlayingSkinID, scope: .window
            )
        },
        windowSkinHasScene: {
            SkinRegistry.skin(for: AppSettings.shared.selectedNowPlayingSkinID).scene != nil
        }
    )
}
