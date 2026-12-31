//
//  ThemeSurroundings.swift
//  kmgccc_player
//
//  What the theme asks of the App around it.
//

import Foundation
import SwiftUI

/// The listener's choices the theme follows, and who is told of a new palette.
/// `paletteChanged` is called while the palette is published, so the lyrics
/// change colour in the same pass as the rest of the interface.
public struct ThemeSurroundings {
    var colorScheme: () -> ColorScheme
    var accentColor: () -> Color
    var usesArtworkTint: () -> Bool
    var paletteChanged: (ThemePalette) -> Void

    public init(
        colorScheme: @escaping () -> ColorScheme,
        accentColor: @escaping () -> Color,
        usesArtworkTint: @escaping () -> Bool,
        paletteChanged: @escaping (ThemePalette) -> Void
    ) {
        self.colorScheme = colorScheme
        self.accentColor = accentColor
        self.usesArtworkTint = usesArtworkTint
        self.paletteChanged = paletteChanged
    }
}

/// The artwork the theme takes its colours from.
public enum ThemeArtwork {
    /// A song of the library: the bytes on screen, else its cover file.
    case song(data: Data?, file: URL?, trackID: UUID?)
    /// What another App plays. `isLoading` keeps the current theme until the
    /// artwork arrives.
    case external(data: Data?, identity: String?, trackID: UUID?, isLoading: Bool)
}
