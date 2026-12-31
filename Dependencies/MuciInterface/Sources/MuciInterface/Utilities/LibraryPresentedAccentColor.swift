//
//  LibraryPresentedAccentColor.swift
//  kmgccc_player
//
//  The accent colour a page is shown in, which can differ from the theme's.
//

import MuciTheme
import SwiftUI

private struct LibraryPresentedAccentColorKey: EnvironmentKey {
    static let defaultValue: Color = ThemeStore.shared.accentColor
}

extension EnvironmentValues {
    public var libraryPresentedAccentColor: Color {
        get { self[LibraryPresentedAccentColorKey.self] }
        set { self[LibraryPresentedAccentColorKey.self] = newValue }
    }
}
