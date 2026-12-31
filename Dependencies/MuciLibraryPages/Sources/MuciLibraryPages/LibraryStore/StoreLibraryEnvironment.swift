//
//  StoreLibraryEnvironment.swift
//  kmgccc_player
//
//  The library session a window shows, for views that run its
//  queries or play its lists.
//

import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

extension EnvironmentValues {
    @Entry public var storeLibrarySession: StoreLibrarySession? = nil
}

extension View {
    /// Everything a library page reads from its session: the browse state, the
    /// thumbnails and the session's player. Hosted AppKit cells do not
    /// inherit SwiftUI's environment, so each hosting root applies this.
    public func storeLibraryEnvironment(_ session: StoreLibrarySession) -> some View {
        environment(\.storeLibrarySession, session)
            .environment(session.browse)
            .environment(session.collections)
            .environment(session.thumbnails)
            .environment(session.playback?.playerViewModel)
            .environment(session.playback?.playbackCoordinator)
            .environment(session.playback?.cacheServices)
            .environment(AppSettings.shared)
            .environmentObject(ThemeStore.shared)
    }
}
