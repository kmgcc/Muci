//
//  StoreHomeView.swift
//  kmgccc_player
//
//  Home on a v2 library: the shared `HomePage` over `StoreHomeModel`.
//  Mounted by `HomeFullWindowRoot`; the content pane leaves a transparent
//  passthrough while Home shows.
//

import MuciLibraryStore
import SwiftUI

struct StoreHomeView: View {
    let home: StoreHomeModel
    let browse: LibraryBrowseModel
    let collections: LibraryCollectionsModel

    var body: some View {
        let content = home.content(collections: collections)
        HomePage(content: content, isPreparing: home.isPreparing)
            .environment(\.homeActions, .store(home, browse: browse))
            .onAppear { home.show() }
            .onDisappear { home.hide() }
            .onChange(of: browse.collectionOrders) { home.ordersChanged() }
            .onChange(of: content.playlists.map(\.id), initial: true) { _, ids in
                home.showPreviews(for: ids.map(\.uuidString))
            }
    }
}
