//
//  LibraryBrowseModel.swift
//  kmgccc_player
//
//  What the main window shows from a library and how its lists are
//  sorted (design §8): the selected page, the Home drill-down history,
//  the folder page's search scope and the saved sort choices. One per
//  library session; pages and the sidebar read it, nothing else owns it.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import Observation

/// A page of the library. Playlists, artists and albums are named by ID.
public enum BrowseSelection: Hashable, Sendable {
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
    public nonisolated var trackScope: TrackScope? {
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
    public var queueIdentity: String {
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
public struct CollectionOrders: Sendable, Hashable {
    public var albums = AlbumSort.defaultOrder
    public var artists = ArtistSort.defaultOrder
    public var playlists = PlaylistSort.defaultOrder
}

/// The folder page's search, shared by the page and the toolbar field.
public struct FolderSearchScope: Equatable, Sendable {
    /// `nil`: a grouping not backed by one source (single added files).
    var sourceID: String?
    public var title: String
}

/// Where the saved sort choices live.
struct LibraryBrowseStorage: Sendable {
    var collectionOrders: @Sendable () async throws -> CollectionOrders
    var trackOrder: @Sendable (TrackScope) async throws -> TrackOrder
    var saveOrder: @Sendable (OrderScope, _ sortKey: String, _ ascending: Bool) async throws -> Void
}

@MainActor
@Observable
public final class LibraryBrowseModel {
    public private(set) var selection: BrowseSelection = .home
    /// Bumped on every pick, the page already shown included: pages clear
    /// their search field and focus.
    public private(set) var searchResetToken = 0

    /// The pages gone through, from the sidebar or by drilling down: back
    /// and forward within them, most recent last.
    public private(set) var backStack: [BrowseSelection] = []
    public private(set) var forwardStack: [BrowseSelection] = []

    /// What the toolbar's field searches the shown page for; the folder
    /// page has its own text.
    public var searchText = ""
    public var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public var folderSearchText = ""
    /// Where the music sources page was left.
    @ObservationIgnored public var folderPlace: StoreFolderPage.Place?
    public private(set) var folderSearchScope: FolderSearchScope?

    /// The track list page on screen, for the toolbar's play item.
    public private(set) var activeTrackPage: StoreTrackListPage?
    /// The collection list on screen, for the toolbar's selection button.
    public private(set) var activeCollectionPage: StoreCollectionPage?
    /// "Locate the playing song": the page scrolls to it once its list is
    /// read, then clears the request.
    public private(set) var revealRequest: RevealRequest?

    public struct RevealRequest: Equatable {
        public let selection: BrowseSelection
        public let trackID: String
        let token: Int
    }

    /// The shown detail page's cover, halo and colours; the page fills it
    /// and the window draws the halo.
    public let header = DetailHeaderAppearance()

    public private(set) var collectionOrders = CollectionOrders()
    /// The selected page's track order; `nil` while it is read and on
    /// pages without a track list.
    public private(set) var trackOrder: TrackOrder?

    @ObservationIgnored private let storage: LibraryBrowseStorage
    @ObservationIgnored private var trackOrderRead: Task<Void, Never>?
    @ObservationIgnored private var pendingCustomTrackScope: OrderScope?
    /// Saves run one after another so the last choice is the one stored.
    @ObservationIgnored private var lastSave: Task<Bool, Never>?
    /// Lists about to show their custom order, by saved scope.
    @ObservationIgnored private var customEntries: [OrderScope: Task<Void, Never>] = [:]

    init(storage: LibraryBrowseStorage) {
        self.storage = storage
    }

    func loadOrders() async {
        do {
            collectionOrders = try await storage.collectionOrders()
        } catch {
            Log.error("[Browse] sort choices unreadable: \(error)", category: .library)
        }
    }

    // MARK: Selection

    /// Shows `target` without recording the page left; `push` records it.
    /// Picking the page already shown resets its search.
    public func select(_ target: BrowseSelection) {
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
        if selection == old {
            selection = new
            readTrackOrder()
        }
        rewriteHistory { $0 == old ? new : $0 }
    }

    /// Deleted pages: Back and Forward pass over them, and All Songs takes
    /// the place of the one shown.
    public func forget(_ pages: [BrowseSelection]) {
        if pages.contains(selection) { select(.allSongs) }
        rewriteHistory { pages.contains($0) ? nil : $0 }
    }

    /// No page may follow itself, or Back would seem to do nothing.
    private func rewriteHistory(_ change: (BrowseSelection) -> BrowseSelection?) {
        func trail(_ pages: [BrowseSelection]) -> [BrowseSelection] {
            var kept: [BrowseSelection] = []
            for page in pages.reversed().compactMap(change) where page != kept.last ?? selection { kept.append(page) }
            return kept.reversed()
        }
        backStack = trail(backStack)
        forwardStack = trail(forwardStack)
    }

    /// Goes to `target`; Back returns to the page left.
    public func push(_ target: BrowseSelection) {
        if selection != target {
            backStack.append(selection)
            forwardStack.removeAll()
        }
        select(target)
    }

    public func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(selection)
        select(previous)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(selection)
        select(next)
    }

    public func clearHistory() {
        backStack.removeAll()
        forwardStack.removeAll()
    }

    // MARK: Toolbar

    public func setActiveTrackPage(_ page: StoreTrackListPage) {
        activeTrackPage = page
    }

    public func clearActiveTrackPage(_ page: StoreTrackListPage) {
        if activeTrackPage === page { activeTrackPage = nil }
    }

    public func setActiveCollectionPage(_ page: StoreCollectionPage) {
        activeCollectionPage = page
    }

    public func clearActiveCollectionPage(_ page: StoreCollectionPage) {
        if activeCollectionPage === page { activeCollectionPage = nil }
    }

    /// Shows `target` and scrolls it to `trackID`.
    public func reveal(_ trackID: String, in target: BrowseSelection) {
        if target != selection { push(target) }
        revealRequest = RevealRequest(selection: target, trackID: trackID, token: (revealRequest?.token ?? 0) + 1)
    }

    public func finishReveal(_ request: RevealRequest) {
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

    public func setAlbumOrder(_ order: CollectionOrder<AlbumSort>) {
        choose(order, \.albums, for: .allAlbums)
    }

    public func setArtistOrder(_ order: CollectionOrder<ArtistSort>) {
        choose(order, \.artists, for: .allArtists)
    }

    public func setPlaylistOrder(_ order: CollectionOrder<PlaylistSort>) {
        choose(order, \.playlists, for: .allPlaylists)
    }

    private func choose<Sort>(_ order: CollectionOrder<Sort>, _ list: WritableKeyPath<CollectionOrders, CollectionOrder<Sort>>,
                              for scope: OrderScope) {
        let shown = collectionOrders[keyPath: list]
        let pending = customEntries.removeValue(forKey: scope)
        pending?.cancel()
        guard order != shown || pending != nil else { return }
        let saving = save(scope, order.sort.rawValue, order.ascending)
        // The arrangement is settled with the choice; reading it earlier
        // would show it the wrong way round for a moment.
        guard order.sort.rawValue == TrackSort.custom.rawValue, shown.sort.rawValue != TrackSort.custom.rawValue else {
            collectionOrders[keyPath: list] = order
            return
        }
        customEntries[scope] = Task {
            let saved = await saving.value
            guard !Task.isCancelled else { return }
            self.customEntries[scope] = nil
            guard saved else { return }
            self.collectionOrders[keyPath: list] = order
        }
    }

    /// The selected track list's order, saved for that list.
    public func setTrackOrder(_ order: TrackOrder) {
        guard let scope = selection.trackScope?.orderScope else { return }
        let revertingPendingCustom = pendingCustomTrackScope == scope
        guard order != trackOrder || revertingPendingCustom else { return }
        trackOrderRead?.cancel()
        trackOrderRead = nil
        pendingCustomTrackScope = nil
        let saving = save(scope, order.sort.rawValue, order.ascending)
        // As in `choose`.
        guard order.sort == .custom, trackOrder?.sort != .custom else {
            trackOrder = order
            return
        }
        let target = selection
        pendingCustomTrackScope = scope
        trackOrderRead = Task {
            let saved = await saving.value
            guard !Task.isCancelled, self.selection == target else { return }
            self.pendingCustomTrackScope = nil
            self.trackOrderRead = nil
            guard saved else { return }
            self.trackOrder = order
        }
    }

    /// The direction of the list shown, which a drag in it keeps.
    func isAscending(_ selection: BrowseSelection) -> Bool {
        switch selection {
        case .allPlaylists: collectionOrders.playlists.ascending
        case .allAlbums: collectionOrders.albums.ascending
        case .allArtists: collectionOrders.artists.ascending
        default: trackOrder?.ascending ?? true
        }
    }

    /// Choices made before a drag are stored before it is.
    func finishSaving() async {
        _ = await lastSave?.value
    }

    /// A drag saved the list's custom order and made it the sort choice in
    /// the same command; only the shown choice follows.
    func adoptCustomOrder(ascending: Bool, for selection: BrowseSelection) {
        switch selection {
        case .allPlaylists:
            customEntries.removeValue(forKey: .allPlaylists)?.cancel()
            collectionOrders.playlists = CollectionOrder(sort: .custom, ascending: ascending)
        case .allAlbums:
            customEntries.removeValue(forKey: .allAlbums)?.cancel()
            collectionOrders.albums = CollectionOrder(sort: .custom, ascending: ascending)
        case .allArtists:
            customEntries.removeValue(forKey: .allArtists)?.cancel()
            collectionOrders.artists = CollectionOrder(sort: .custom, ascending: ascending)
        default:
            guard self.selection == selection else { return }
            trackOrderRead?.cancel()
            trackOrderRead = nil
            pendingCustomTrackScope = nil
            trackOrder = TrackOrder(sort: .custom, ascending: ascending)
        }
    }

    /// Sort choices were changed outside the window.
    public func ordersChanged() async {
        await loadOrders()
        readTrackOrder(keepsShown: true)
    }

    private func readTrackOrder(keepsShown: Bool = false) {
        trackOrderRead?.cancel()
        trackOrderRead = nil
        pendingCustomTrackScope = nil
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

    @discardableResult
    private func save(_ scope: OrderScope, _ sortKey: String, _ ascending: Bool) -> Task<Bool, Never> {
        let previous = lastSave
        let saving = Task { [storage] in
            _ = await previous?.value
            do {
                try await storage.saveOrder(scope, sortKey, ascending)
                return true
            } catch {
                Log.error("[Browse] sort choice not saved for \(scope.type): \(error)", category: .library)
                return false
            }
        }
        lastSave = saving
        return saving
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
