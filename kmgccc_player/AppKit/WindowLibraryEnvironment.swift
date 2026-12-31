//
//  WindowLibraryEnvironment.swift
//  kmgccc_player
//
//  Everything the main window's surfaces read from the active library and
//  its player. Each AppKit-hosted SwiftUI root applies it, since hosted
//  roots inherit no environment.
//

import MuciInterface
import MuciLibraryPages
import MuciPlayer
import MuciSkins
import MuciTheme
import SwiftUI

@MainActor
struct WindowLibraryEnvironment {
    let appSession: AppSessionHost
    let session: StoreLibrarySession
    let playback: StorePlaybackStack
    let browse: LibraryBrowseModel
    let skinManager: SkinManager

    /// Nil until a library session and its player are published.
    init?(_ appSession: AppSessionHost) {
        guard let session = appSession.storeSession, let playback = session.playback,
              let browse = session.browse, let skinManager = appSession.skinManager else { return nil }
        self.appSession = appSession
        self.session = session
        self.playback = playback
        self.browse = browse
        self.skinManager = skinManager
    }

    var uiState: UIStateViewModel { appSession.uiState }
}

extension View {
    func windowLibraryEnvironment(_ environment: WindowLibraryEnvironment) -> some View {
        let appSession = environment.appSession
        let playback = environment.playback
        let theme = ThemeStore.shared
        return storeLibraryEnvironment(environment.session)
            .environment(appSession.uiState)
            .environment(playback.lyricsViewModel)
            .environment(playback.ledMeterProvider)
            .environment(environment.skinManager)
            .environment(playback.cacheServices.coverDownloadService)
            .environment(playback.cacheServices.netEaseCoverService)
            .environment(appSession.playbackHistoryStore)
            .environment(appSession.playbackHistoryViewModel)
            .environment(\.libraryTrackActions, appSession.trackActions)
            .environmentObject(appSession)
            .environment(\.libraryPresentedAccentColor, theme.accentColor)
            .tint(theme.accentColor)
            .accentColor(theme.accentColor)
    }
}
