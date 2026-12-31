//
//  ServerOverviewQuery.swift
//  kmgccc_player
//
//  The servers of a library and how many songs each has.
//

import Foundation
import MuciLibraryStore

extension LiveQueryModel where Value == [ServerOverview] {
    /// Songs come in by the page: their count follows a moment later.
    public func startServers(in session: StoreLibrarySession) {
        start(session: session, dependency: ChangeDependency(collections: [.sources]), debounce: .milliseconds(300)) {
            try $0.serverOverviews()
        }
    }
}
