//
//  AppSettings+App.swift
//  kmgccc_player
//
//  Connects the settings to the rest of the App.
//

import AppKit
import MuciLyrics
import MuciModels
import MuciSkins
import MuciTheme
import SwiftUI

extension AppSettingsSurroundings {
    static let app = AppSettingsSurroundings(
        skinDefaults: { skinID in
            SkinRegistry.registeredDescriptor(for: skinID).map {
                SkinDefaults(
                    typography: $0.fullscreenTypography,
                    dimming: $0.fullscreenDimming,
                    artworkScale: $0.artwork.scale,
                    maximumArtworkScale: $0.artwork.maximumScale,
                    entryBooleanKey: $0.legacy?.entryBooleanKey
                )
            }
        },
        fullscreenSkinIDs: { SkinRegistry.fullscreenSkins.map(\.id) },
        fullscreenSkinID: { FullscreenPresentationCoordinator.shared.skinID },
        lyricLineVisibilityChanged: { NativeLyricsSurfaceManager.shared.reapplyLineVisibility() },
        nowPlayingSkinChanged: {
            Task { @MainActor in
                TelemetryService.shared.updateSkinState()
            }
        },
        isMenuBarWindow: { AppDelegate.shared?.menuBarController.ownsWindow($0) == true },
        appearanceApplied: {
            ThemeStore.shared.updateColorScheme($0, reason: "applyAppearanceToAppAndWindows")
        }
    )
}

extension AppSettings {
    /// Access the fullscreen presentation coordinator for managing visualizer/skin state.
    /// This is the single entry point for all fullscreen presentation configuration.
    public var fullscreen: FullscreenPresentationCoordinator { FullscreenPresentationCoordinator.shared }

    /// Fullscreen skin selection - now managed by FullscreenPresentationCoordinator.
    /// This property is kept for backward compatibility but delegates to the coordinator.
    var selectedFullscreenSkinID: String {
        get { fullscreen.skinID }
        set { fullscreen.setSkinID(newValue) }
    }
}
