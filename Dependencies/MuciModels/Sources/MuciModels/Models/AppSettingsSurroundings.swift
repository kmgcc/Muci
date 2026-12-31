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
public struct AppSettingsSurroundings {
    /// The values a skin ships with.
    public struct SkinDefaults {
        var typography: FullscreenLyricsTypography?
        var dimming: Double?
        var artworkScale: Double
        var maximumArtworkScale: Double
        /// A preference turned on when the skin is chosen.
        var entryBooleanKey: String?

        public init(
            typography: FullscreenLyricsTypography? = nil,
            dimming: Double? = nil,
            artworkScale: Double,
            maximumArtworkScale: Double,
            entryBooleanKey: String?
        ) {
            self.typography = typography
            self.dimming = dimming
            self.artworkScale = artworkScale
            self.maximumArtworkScale = maximumArtworkScale
            self.entryBooleanKey = entryBooleanKey
        }
    }

    /// `nil` for a skin that is not registered.
    var skinDefaults: (String) -> SkinDefaults?
    var fullscreenSkinIDs: () -> [String]
    var fullscreenSkinID: () -> String
    var lyricLineVisibilityChanged: () -> Void
    var nowPlayingSkinChanged: () -> Void
    var isMenuBarWindow: (NSWindow) -> Bool
    var appearanceApplied: (ColorScheme) -> Void

    public init(
        skinDefaults: @escaping (String) -> SkinDefaults?,
        fullscreenSkinIDs: @escaping () -> [String],
        fullscreenSkinID: @escaping () -> String,
        lyricLineVisibilityChanged: @escaping () -> Void,
        nowPlayingSkinChanged: @escaping () -> Void,
        isMenuBarWindow: @escaping (NSWindow) -> Bool,
        appearanceApplied: @escaping (ColorScheme) -> Void
    ) {
        self.skinDefaults = skinDefaults
        self.fullscreenSkinIDs = fullscreenSkinIDs
        self.fullscreenSkinID = fullscreenSkinID
        self.lyricLineVisibilityChanged = lyricLineVisibilityChanged
        self.nowPlayingSkinChanged = nowPlayingSkinChanged
        self.isMenuBarWindow = isMenuBarWindow
        self.appearanceApplied = appearanceApplied
    }
}
