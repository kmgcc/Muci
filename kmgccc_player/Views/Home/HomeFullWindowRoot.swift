//
//  HomeFullWindowRoot.swift
//  myPlayer2
//
//  SwiftUI root mounted in the AppKit window's full-window Home host (a
//  sibling layer between the art background and the split view). It only
//  renders Home (`StoreHomeView`) when
//  the active library selection is `.home` and content mode is
//  `.library`; otherwise it returns an empty
//  `Color.clear` that yields hit-testing entirely so clicks/scrolls fall
//  through to whatever lies beneath the host (the art background layer).
//
//  Environments injected here mirror the set provided by
//  `AppKitMainContentPaneRoot.contentView(...)` so `HomeView` and its
//  sections behave identically to when they were rendered inside the
//  center pane.
//

import MotionKit
import MuciLibraryPages
import MuciModels
import MuciPlayer
import MuciSkins
import SwiftUI

struct HomeFullWindowRoot: View {
    @ObservedObject var appSession: AppSessionHost
    @State private var settings = AppSettings.shared
    @State private var layout = HomeWindowLayoutState.shared

    var body: some View {
        Group {
            if shouldRenderHome {
                if let environment = WindowLibraryEnvironment(appSession), let home = environment.session.home,
                   let collections = environment.session.collections {
                    StoreHomeView(home: home, browse: environment.browse, collections: collections)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .windowLibraryEnvironment(environment)
                }
            } else {
                Color.clear
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .all)
        .opacity(shouldRenderHome ? 1 : 0)
        .allowsHitTesting(shouldRenderHome)
        .accessibilityHidden(!shouldRenderHome)
        .transaction { $0.animation = nil }
        .motionEnvironment()
    }

    private var shouldRenderHome: Bool {
        guard layout.allowsHomeInteraction, appSession.uiState.contentMode == .library else { return false }
        return appSession.storeSession?.browse?.selection == .home
    }
}
