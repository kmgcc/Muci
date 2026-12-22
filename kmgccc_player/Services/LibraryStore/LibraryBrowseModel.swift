//
//  LibraryBrowseModel.swift
//  kmgccc_player
//
//  What the main window shows from a v2 library and how its lists are
//  sorted (design §8): the selected page, the Home drill-down history,
//  the folder page's search scope and the saved sort choices. One per
//  library session; pages and the sidebar read it, nothing else owns it.
//

import Foundation
import MuciLibraryStore
import Observation

/// A page of the library. Playlists, artists and albums are named by ID.
enum BrowseSelection: Hashable, Sendable {
    case home
    case allSongs
    case folders
    case allPlaylists
    case allAlbums
    case allArtists
    case playlist(String)
    case artist(String)
    case album(String)

    /// The track list the page shows; `nil` for Home, folders and the
    /// collection pages.
    var trackScope: TrackScope? {
        switch self {
        case .allSongs: .all
        case .playlist(let id): .playlist(id)
        case .artist(let id): .artist(id)
        case .album(let id): .album(id)
        case .home, .folders, .allPlaylists, .allAlbums, .allArtists: nil
        }
    }

    /// Names the page a queue came from, in v1's format ("playlist-<id>"),
    /// which skins and the toolbar read.
    var queueIdentity: String {
        switch self {
        case .home: "home"
        case .allSongs: "allSongs"
        case .folders: "folders"
        case .allPlaylists: "allPlaylists"
        case .allAlbums: "allAlbums"
        case .allArtists: "allArtists"
        case .playlist(let id): "playlist-\(id)"
        case .artist(let id): "artist-\(id)"
        case .album(let id): "album-\(id)"
        }
    }
}

/// Sort choices of the three collection lists (All pages and sidebar).
struct CollectionOrders: Sendable, Hashable {
    var albums = AlbumSort.defaultOrder
    var artists = ArtistSort.defaultOrder
    var playlists = PlaylistSort.defaultOrder
}

/// The folder page's search, shared by the page and the toolbar field.
struct FolderSearchScope: Equatable, Sendable {
    /// `nil`: a grouping not backed by one source (single added files).
    var sourceID: String?
    var title: String
}

/// Where the saved sort choices live.
struct LibraryBrowseStorage: Sendable {
    var collectionOrders: @Sendable () async throws -> CollectionOrders
    var trackOrder: @Sendable (TrackScope) async throws -> TrackOrder
    var saveOrder: @Sendable (OrderScope, _ sortKey: String, _ ascending: Bool) async throws -> Void
}

@MainActor
@Observable
final class LibraryBrowseModel {
    private(set) var selection: BrowseSelection = .home
    /// Bumped on every pick, the page already shown included: pages clear
    /// their search field and focus.
    private(set) var searchResetToken = 0

    /// Home drill-down (Home → All Albums → an album): back and forward
    /// within it, most recent last. Picking from the sidebar leaves it.
    private(set) var backStack: [BrowseSelection] = []
    private(set) var forwardStack: [BrowseSelection] = []
    private(set) var isHomeDrilldown = false

    /// What the toolbar's field searches the shown page for; the folder
    /// page has its own text.
    var searchText = ""
    var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var folderSearchText = ""
    private(set) var folderSearchScope: FolderSearchScope?

    /// The track list page on screen, for the toolbar's play item.
    private(set) var activeTrackPage: StoreTrackListPage?
    /// The collection list on screen, for the toolbar's selection button.
    private(set) var activeCollectionPage: StoreCollectionPage?
    /// "Locate the playing song": the page scrolls to it once its list is
    /// read, then clears the request.
    private(set) var revealRequest: RevealRequest?

    struct RevealRequest: Equatable {
        let selection: BrowseSelection
        let trackID: String
        let token: Int
    }

    /// The shown detail page's cover, halo and colours; the page fills it
    /// and the window draws the halo.
    let header = DetailHeaderAppearance()

    private(set) var collectionOrders = CollectionOrders()
    /// The selected page's track order; `nil` while it is read and on
    /// pages without a track list.
    private(set) var trackOrder: TrackOrder?

    @ObservationIgnored private let storage: LibraryBrowseStorage
    @ObservationIgnored private var trackOrderRead: Task<Void, Never>?
    /// Saves run one after another so the last choice is the one stored.
    @ObservationIgnored private var lastSave: Task<Void, Never>?

    init(storage: LibraryBrowseStorage) {
        self.storage = storage
    }

    /// The toolbar's Home pill: on Home, or anywhere reached from it.
    var showsHomeNavigation: Bool { selection == .home || isHomeDrilldown }

    func loadOrders() async {
        do {
            collectionOrders = try await storage.collectionOrders()
        } catch {
            Log.error("[Browse] sort choices unreadable: \(error)", category: .library)
        }
    }

    // MARK: Selection

    /// Shows `target`; picking the page already shown resets its search.
    func select(_ target: BrowseSelection) {
        searchResetToken += 1
        searchText = ""
        guard target != selection else { return }
        let previous = selection
        selection = target
        // The source search belongs to the folder page.
        if !(previous == .folders && target == .folders) {
            folderSearchText = ""
            folderSearchScope = nil
        }
        readTrackOrder()
    }

    /// An artist or album merged into another: wherever the old one is
    /// shown or remembered, the one it became takes its place.
    func replace(_ old: BrowseSelection, with new: BrowseSelection) {
        guard old != new else { return }
        backStack = backStack.map { $0 == old ? new : $0 }
        forwardStack = forwardStack.map { $0 == old ? new : $0 }
        guard selection == old else { return }
        selection = new
        readTrackOrder()
    }

    /// Drills down within the Home context; Back returns to the page left.
    func push(_ target: BrowseSelection) {
        if selection != target {
            backStack.append(selection)
            forwardStack.removeAll()
        }
        isHomeDrilldown = target != .home
        select(target)
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(selection)
        isHomeDrilldown = previous != .home
        select(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(selection)
        isHomeDrilldown = next != .home
        select(next)
    }

    /// The sidebar leaves the Home context.
    func clearHistory() {
        backStack.removeAll()
        forwardStack.removeAll()
        isHomeDrilldown = false
    }

    // MARK: Toolbar

    func setActiveTrackPage(_ page: StoreTrackListPage) {
        activeTrackPage = page
    }

    func clearActiveTrackPage(_ page: StoreTrackListPage) {
        if activeTrackPage === page { activeTrackPage = nil }
    }

    func setActiveCollectionPage(_ page: StoreCollectionPage) {
        activeCollectionPage = page
    }

    func clearActiveCollectionPage(_ page: StoreCollectionPage) {
        if activeCollectionPage === page { activeCollectionPage = nil }
    }

    /// Shows `target` and scrolls it to `trackID`.
    func reveal(_ trackID: String, in target: BrowseSelection) {
        if target != selection {
            clearHistory()
            select(target)
        }
        revealRequest = RevealRequest(selection: target, trackID: trackID, token: (revealRequest?.token ?? 0) + 1)
    }

    func finishReveal(_ request: RevealRequest) {
        if revealRequest == request { revealRequest = nil }
    }

    // MARK: Folder search

    func setFolderSearchScope(sourceID: String?, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = FolderSearchScope(sourceID: sourceID, title: title)
        guard scope != folderSearchScope || !folderSearchText.isEmpty else { return }
        folderSearchScope = scope
        folderSearchText = ""
        searchResetToken += 1
    }

    func clearFolderSearch() {
        guard folderSearchScope != nil || !folderSearchText.isEmpty else { return }
        folderSearchText = ""
        folderSearchScope = nil
        searchResetToken += 1
    }

    // MARK: Sort choices

    func setAlbumOrder(_ order: CollectionOrder<AlbumSort>) {
        guard order != collectionOrders.albums else { return }
        collectionOrders.albums = order
        save(.allAlbums, order.sort.rawValue, order.ascending)
    }

    func setArtistOrder(_ order: CollectionOrder<ArtistSort>) {
        guard order != collectionOrders.artists else { return }
        collectionOrders.artists = order
        save(.allArtists, order.sort.rawValue, order.ascending)
    }

    func setPlaylistOrder(_ order: CollectionOrder<PlaylistSort>) {
        guard order != collectionOrders.playlists else { return }
        collectionOrders.playlists = order
        save(.allPlaylists, order.sort.rawValue, order.ascending)
    }

    /// The selected track list's order, saved for that list.
    func setTrackOrder(_ order: TrackOrder) {
        guard let scope = selection.trackScope?.orderScope, order != trackOrder else { return }
        trackOrderRead?.cancel()
        trackOrder = order
        save(scope, order.sort.rawValue, order.ascending)
    }

    /// A collection drag saved the list's custom order and made it the
    /// sort choice in the same command; only the shown choice follows.
    func adoptCustomCollectionOrder(_ selection: BrowseSelection) {
        switch selection {
        case .allPlaylists: collectionOrders.playlists = CollectionOrder(sort: .custom, ascending: true)
        case .allAlbums: collectionOrders.albums = CollectionOrder(sort: .custom, ascending: true)
        case .allArtists: collectionOrders.artists = CollectionOrder(sort: .custom, ascending: true)
        default: break
        }
    }

    /// A drag saved the list's custom order and made it the sort choice in
    /// the same command; only the shown choice follows.
    func adoptCustomTrackOrder() {
        trackOrderRead?.cancel()
        trackOrder = TrackOrder(sort: .custom, ascending: true)
    }

    /// Sort choices were changed outside the window.
    func ordersChanged() async {
        await loadOrders()
        readTrackOrder(keepsShown: true)
    }

    private func readTrackOrder(keepsShown: Bool = false) {
        trackOrderRead?.cancel()
        if !keepsShown { trackOrder = nil }
        guard let scope = selection.trackScope else { return }
        let target = selection
        trackOrderRead = Task { [storage] in
            do {
                let order = try await storage.trackOrder(scope)
                guard !Task.isCancelled, self.selection == target else { return }
                self.trackOrder = order
            } catch {
                guard !Task.isCancelled, self.selection == target else { return }
                Log.error("[Browse] track order unreadable: \(error)", category: .library)
                self.trackOrder = TrackOrder(sort: .importedAt, ascending: false)
            }
        }
    }

    private func save(_ scope: OrderScope, _ sortKey: String, _ ascending: Bool) {
        let previous = lastSave
        lastSave = Task { [storage] in
            await previous?.value
            do {
                try await storage.saveOrder(scope, sortKey, ascending)
            } catch {
                Log.error("[Browse] sort choice not saved for \(scope.type): \(error)", category: .library)
            }
        }
    }
}

extension LibraryBrowseStorage {
    /// The session's store: reads on its read queue, saves as commands.
    @MainActor
    static func session(_ session: StoreLibrarySession) -> LibraryBrowseStorage {
        LibraryBrowseStorage(
            collectionOrders: { [weak session] in
                guard let session else { throw StoreLibrarySessionError.closed }
                return try await session.read { store in
                    CollectionOrders(
                        albums: try store.collectionOrder(.allAlbums, as: AlbumSort.self) ?? AlbumSort.defaultOrder,
                        artists: try store.collectionOrder(.allArtists, as: ArtistSort.self) ?? ArtistSort.defaultOrder,
                        playlists: try store.collectionOrder(.allPlaylists, as: PlaylistSort.self) ?? PlaylistSort.defaultOrder)
                }
            },
            trackOrder: { [weak session] scope in
                guard let session else { throw StoreLibrarySessionError.closed }
                return try await session.read { try $0.trackOrder(for: scope) }
            },
            saveOrder: { [weak session] scope, sortKey, ascending in
                guard let session else { throw StoreLibrarySessionError.closed }
                _ = try await session.write { try await $0.setCollectionOrder(scope, sortKey: sortKey, ascending: ascending) }
            })
    }
}
