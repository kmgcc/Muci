//
//  LibraryCollectionsModel.swift
//  kmgccc_player
//
//  The library's playlist, artist and album lists (design §8.1 F, G), in
//  the order of their All pages. The sidebar and the All pages read the
//  same lists: a list runs while either shows it and restarts when its
//  sort choice changes.
//

import Foundation
import MuciLibraryStore
import Observation

@MainActor
@Observable
public final class LibraryCollectionsModel {
    public enum List: Hashable { case playlists, artists, albums }
    /// Who shows a list; it stops when none does.
    public enum Viewer: Hashable { case sidebar, page, home }

    public let playlists = LiveQueryModel<[PlaylistRow]>()
    public let artists = LiveQueryModel<[ArtistRow]>()
    public let albums = LiveQueryModel<[AlbumRow]>()

    @ObservationIgnored private weak var session: StoreLibrarySession?
    /// The order each running list was started with.
    @ObservationIgnored private var running: [List: AnyHashable] = [:]
    @ObservationIgnored private var viewers: [List: Set<Viewer>] = [:]

    /// Renames and counts settle within a moment; a burst of writes costs one query.
    private static let debounce = Duration.milliseconds(300)

    init(session: StoreLibrarySession) {
        self.session = session
    }

    /// `viewer` shows `list` in `orders`: starts it, or restarts it when
    /// its order changed.
    public func show(_ list: List, for viewer: Viewer, orders: CollectionOrders) {
        viewers[list, default: []].insert(viewer)
        start(list, orders: orders)
    }

    public func hide(_ list: List, for viewer: Viewer) {
        viewers[list]?.remove(viewer)
        guard viewers[list]?.isEmpty ?? true, running.removeValue(forKey: list) != nil else { return }
        switch list {
        case .playlists: playlists.stop()
        case .artists: artists.stop()
        case .albums: albums.stop()
        }
    }

    private func start(_ list: List, orders: CollectionOrders) {
        guard let session else { return }
        switch list {
        case .playlists:
            let order = orders.playlists
            guard running[list] != AnyHashable(order) else { return }
            running[list] = order
            let dependency = ChangeDependency(stats: Self.usesStats(order.sort.rawValue), collections: [.playlists], orders: [.allPlaylists])
            // A playlist's cover is its own or a generated one.
            playlists.start(session: session, debounce: Self.debounce, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
                try store.playlists(sortedBy: order.sort, ascending: order.ascending)
            }
        case .artists:
            let order = orders.artists
            guard running[list] != AnyHashable(order) else { return }
            running[list] = order
            let dependency = ChangeDependency(stats: Self.usesStats(order.sort.rawValue), collections: [.artists], orders: [.allArtists])
            // An artist without its own artwork is drawn from a track's.
            artists.start(session: session, debounce: Self.debounce, classify: { batch in
                batch.resources.isEmpty ? dependency.invalidation(by: batch) : .all
            }) { store in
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

    /// Play and preference totals follow every play.
    private static func usesStats(_ sortKey: String) -> Bool {
        sortKey == "playCountTotal" || sortKey == "preferenceTotal"
    }
}
