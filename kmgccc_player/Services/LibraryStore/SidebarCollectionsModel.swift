//
//  SidebarCollectionsModel.swift
//  kmgccc_player
//
//  The sidebar's playlist, artist and album lists (design §8.1 F, G), in
//  the order of their All pages. A list runs only while its section is
//  open and restarts when its sort choice changes.
//

import Foundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
final class SidebarCollectionsModel {
    enum List: Hashable { case playlists, artists, albums }

    let playlists = LiveQueryModel<[PlaylistRow]>()
    let artists = LiveQueryModel<[ArtistRow]>()
    let albums = LiveQueryModel<[AlbumRow]>()

    @ObservationIgnored private weak var session: StoreLibrarySession?
    /// The order each running list was started with.
    @ObservationIgnored private var running: [List: AnyHashable] = [:]

    /// Renames and counts settle within a moment; a burst of writes costs one query.
    private static let debounce = Duration.milliseconds(300)

    init(session: StoreLibrarySession) {
        self.session = session
    }

    /// Starts `list` in `orders`, or restarts it when its order changed.
    func show(_ list: List, orders: CollectionOrders) {
        guard let session else { return }
        switch list {
        case .playlists:
            let order = orders.playlists
            guard running[list] != AnyHashable(order) else { return }
            running[list] = order
            let dependency = ChangeDependency(stats: Self.usesStats(order.sort.rawValue), collections: [.playlists], orders: [.allPlaylists])
            playlists.start(session: session, dependency: dependency, debounce: Self.debounce) { store in
                try store.playlists(sortedBy: order.sort, ascending: order.ascending)
            }
        case .artists:
            let order = orders.artists
            guard running[list] != AnyHashable(order) else { return }
            running[list] = order
            let dependency = ChangeDependency(stats: Self.usesStats(order.sort.rawValue), collections: [.artists], orders: [.allArtists])
            artists.start(session: session, dependency: dependency, debounce: Self.debounce) { store in
                try store.artists(sortedBy: order.sort, ascending: order.ascending)
            }
        case .albums:
            let order = orders.albums
            guard running[list] != AnyHashable(order) else { return }
            running[list] = order
            let dependency = ChangeDependency(stats: Self.usesStats(order.sort.rawValue), collections: [.albums], orders: [.allAlbums])
            // An album without its own artwork shows a track's.
            albums.start(session: session, debounce: Self.debounce, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
                try store.albums(sortedBy: order.sort, ascending: order.ascending)
            }
        }
    }

    func hide(_ list: List) {
        guard running.removeValue(forKey: list) != nil else { return }
        switch list {
        case .playlists: playlists.stop()
        case .artists: artists.stop()
        case .albums: albums.stop()
        }
    }

    /// Play and preference totals follow every play.
    private static func usesStats(_ sortKey: String) -> Bool {
        sortKey == "playCountTotal" || sortKey == "preferenceTotal"
    }
}
