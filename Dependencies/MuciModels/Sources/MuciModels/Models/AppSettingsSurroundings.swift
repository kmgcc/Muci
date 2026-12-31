//
//  AppSettingsSurroundings.swift
//  kmgccc_player
//
//  What the settings ask of the App around them.
//

import AppKit
import SwiftUI

/// Settings store values and know nothing of the parts that use them. The App
/// hands in what they need to know, and is told of a change at the moment it
/// is made: each call happens inside the setter, after the value is stored.
struct AppSettingsSurroundings {
    /// The values a skin ships with.
    struct SkinDefaults {
        var typography: FullscreenLyricsTypography?
        var dimming: Double?
        var artworkScale: Double
        var maximumArtworkScale: Double
        /// A preference turned on when the skin is chosen.
        var entryBooleanKey: String?
    }

    /// `nil` for a skin that is not registered.
    var skinDefaults: (String) -> SkinDefaults?
    var fullscreenSkinIDs: () -> [String]
    var fullscreenSkinID: () -> String
    var lyricLineVisibilityChanged: () -> Void
    var nowPlayingSkinChanged: () -> Void
    var isMenuBarWindow: (NSWindow) -> Bool
    var appearanceApplied: (ColorScheme) -> Void
}
