//
//  ThemeStore+App.swift
//  kmgccc_player
//
//  Connects the theme to the settings, the lyrics and what is playing.
//

import Foundation
import MuciLyrics
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

extension ThemeSurroundings {
    static let app = ThemeSurroundings(
        colorScheme: { AppSettings.shared.resolvedColorScheme },
        accentColor: { AppSettings.shared.accentColor },
        usesArtworkTint: { AppSettings.shared.globalArtworkTintEnabled },
        paletteChanged: { LyricsSurfaceManager.shared.applyTheme($0) }
    )
}

extension ThemeStore {
    func updateTheme(for presentation: NowPlayingPresentation) async {
        await updateTheme(for: ThemeArtwork(presentation))
    }
}

extension ThemeArtwork {
    init(_ presentation: NowPlayingPresentation) {
        guard presentation.source != .local else {
            self = .song(
                data: presentation.artworkData,
                file: presentation.localArtworkSource?.artworkFileURL,
                trackID: presentation.artworkDisplayTrackID
            )
            return
        }
        self = .external(
            data: presentation.artworkData,
            identity: presentation.artworkIdentity
                ?? presentation.externalStableKey
                ?? presentation.lyricsIdentity,
            trackID: presentation.artworkDisplayTrackID ?? presentation.localTrack?.id,
            isLoading: presentation.hasTrack
                && presentation.isArtworkLoading
                && presentation.artworkData?.isEmpty != false
        )
    }
}
