import Foundation
import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciPlayer

/// design §8 browse state: the selected page, the browse history, the
/// folder search and the saved sort choices of a library.
@MainActor
final class LibraryBrowseModelTests: XCTestCase {
    /// Answers sort reads from a table and records saves in order.
    private final class FakeStorage: @unchecked Sendable {
        var orders = CollectionOrders()
        var trackOrders: [TrackScope: TrackOrder] = [:]
        var saves: [String] = []
        var gate: CheckedContinuation<Void, Never>?
        var holdsTrackReads = false

        func trackOrder(_ scope: TrackScope) async -> TrackOrder {
            if holdsTrackReads { await withCheckedContinuation { gate = $0 } }
            return trackOrders[scope] ?? TrackOrder(sort: .importedAt, ascending: false)
        }

        var storage: LibraryBrowseStorage {
            LibraryBrowseStorage(
                collectionOrders: { self.orders },
                trackOrder: { await self.trackOrder($0) },
                saveOrder: { scope, key, ascending in
                    await Task.yield()
                    self.saves.append("\(scope.type):\(scope.id)=\(key),\(ascending)")
                })
        }
    }

    private func settle() async {
        // Reads and saves run on other threads: yielding alone may be over first.
        try? await Task.sleep(for: .milliseconds(100))
    }

    func testPickingThePageShownResetsItsSearchOnly() async {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        model.select(.folders)
        model.setFolderSearchScope(sourceID: "s1", title: " Music ")
        model.folderSearchText = "abc"
        let token = model.searchResetToken

        model.select(.folders)
        XCTAssertEqual(model.searchResetToken, token + 1)
        XCTAssertEqual(model.folderSearchScope, FolderSearchScope(sourceID: "s1", title: "Music"))
        XCTAssertEqual(model.folderSearchText, "abc")

        // The source search belongs to the folder page.
        model.select(.allSongs)
        XCTAssertNil(model.folderSearchScope)
        XCTAssertEqual(model.folderSearchText, "")
    }

    func testBackAndForwardFollowEveryPagePicked() {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        model.push(.allAlbums)
        model.push(.album("a1"))
        XCTAssertEqual(model.backStack, [.home, .allAlbums])

        model.goBack()
        XCTAssertEqual(model.selection, .allAlbums)
        XCTAssertEqual(model.forwardStack, [.album("a1")])
        model.goForward()
        XCTAssertEqual(model.selection, .album("a1"))

        // A new drill-down drops the forward history.
        model.goBack()
        model.push(.album("a2"))
        XCTAssertTrue(model.forwardStack.isEmpty)

        // A sidebar pick is recorded the same way; the page shown is not.
        model.push(.playlist("p1"))
        model.push(.playlist("p1"))
        XCTAssertEqual(model.backStack, [.home, .allAlbums, .album("a2")])
        model.goBack()
        XCTAssertEqual(model.selection, .album("a2"))
        model.push(.album("a2"))
        XCTAssertEqual(model.forwardStack, [.playlist("p1")])

        model.clearHistory()
        XCTAssertTrue(model.backStack.isEmpty)
        XCTAssertTrue(model.forwardStack.isEmpty)
    }

    func testLocatingASongIsRecorded() {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        model.push(.playlist("p1"))
        model.reveal("t1", in: .allSongs)
        XCTAssertEqual(model.selection, .allSongs)
        XCTAssertEqual(model.backStack, [.home, .playlist("p1")])
        model.reveal("t2", in: .allSongs)
        XCTAssertEqual(model.backStack, [.home, .playlist("p1")])
    }

    func testDeletedPagesLeaveTheHistory() {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        for page in [BrowseSelection.allSongs, .playlist("p1"), .allSongs, .playlist("p2")] { model.push(page) }

        // All Songs was on both sides of it and stays once.
        model.forget([.playlist("p1")])
        XCTAssertEqual(model.selection, .playlist("p2"))
        XCTAssertEqual(model.backStack, [.home, .allSongs])

        // The page shown gives way to All Songs, which Back does not repeat.
        model.forget([.playlist("p2")])
        XCTAssertEqual(model.selection, .allSongs)
        XCTAssertEqual(model.backStack, [.home])

        model.push(.playlist("p3"))
        model.goBack()
        model.forget([.playlist("p3")])
        XCTAssertTrue(model.forwardStack.isEmpty)
    }

    func testAMergedPageIsNotRepeated() {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        model.push(.artist("a1"))
        model.push(.artist("a2"))
        model.replace(.artist("a2"), with: .artist("a1"))
        XCTAssertEqual(model.selection, .artist("a1"))
        XCTAssertEqual(model.backStack, [.home])
    }

    func testTrackOrderIsReadPerPageAndALateReadIsDropped() async {
        let fake = FakeStorage()
        fake.trackOrders[.playlist("p1")] = TrackOrder(sort: .custom, ascending: true)
        fake.trackOrders[.album("a1")] = TrackOrder(sort: .title, ascending: true)
        let model = LibraryBrowseModel(storage: fake.storage)

        fake.holdsTrackReads = true
        model.select(.playlist("p1"))
        await settle()
        XCTAssertNil(model.trackOrder)
        let held = fake.gate
        fake.holdsTrackReads = false
        model.select(.album("a1"))
        await settle()
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .title, ascending: true))

        // The playlist read finishes after the album was picked.
        held?.resume()
        await settle()
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .title, ascending: true))

        model.select(.allAlbums)
        XCTAssertNil(model.trackOrder)
    }

    func testSortChoicesApplyAtOnceAndSaveInOrder() async {
        let fake = FakeStorage()
        fake.orders.albums = CollectionOrder(sort: .title, ascending: true)
        let model = LibraryBrowseModel(storage: fake.storage)
        await model.loadOrders()
        XCTAssertEqual(model.collectionOrders.albums, CollectionOrder(sort: .title, ascending: true))

        model.setAlbumOrder(CollectionOrder(sort: .artist, ascending: true))
        model.setAlbumOrder(CollectionOrder(sort: .trackCount, ascending: false))
        model.setAlbumOrder(CollectionOrder(sort: .trackCount, ascending: false))
        XCTAssertEqual(model.collectionOrders.albums.sort, .trackCount)

        model.select(.artist("r1"))
        await settle()
        model.setTrackOrder(TrackOrder(sort: .duration, ascending: true))
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .duration, ascending: true))
        await settle()
        XCTAssertEqual(fake.saves, ["allAlbums:=artist,true", "allAlbums:=trackCount,false", "artist:r1=duration,true"])

        // Pages without a track list have no order to set.
        model.select(.home)
        model.setTrackOrder(TrackOrder(sort: .title, ascending: true))
        await settle()
        XCTAssertEqual(fake.saves.count, 3)
    }

    /// The store settles an arrangement with the choice of custom, so the
    /// page shows custom only after that; its direction applies at once.
    func testCustomOrderShowsOnceItIsSaved() async {
        let fake = FakeStorage()
        let model = LibraryBrowseModel(storage: fake.storage)
        model.select(.playlist("p1"))
        await settle()

        model.setTrackOrder(TrackOrder(sort: .custom, ascending: false))
        XCTAssertEqual(model.trackOrder?.sort, .importedAt)
        await settle()
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .custom, ascending: false))
        model.setTrackOrder(TrackOrder(sort: .custom, ascending: true))
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .custom, ascending: true))

        // A key picked before custom was shown wins.
        model.setTrackOrder(TrackOrder(sort: .title, ascending: true))
        model.setTrackOrder(TrackOrder(sort: .custom, ascending: true))
        model.setTrackOrder(TrackOrder(sort: .duration, ascending: true))
        await settle()
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .duration, ascending: true))
        XCTAssertEqual(fake.saves.last, "playlist:p1=duration,true")

        model.setPlaylistOrder(CollectionOrder(sort: .custom, ascending: false))
        XCTAssertEqual(model.collectionOrders.playlists, PlaylistSort.defaultOrder)
        await settle()
        XCTAssertEqual(model.collectionOrders.playlists, CollectionOrder(sort: .custom, ascending: false))
    }

    func testADragKeepsTheDirectionOfTheList() async {
        let fake = FakeStorage()
        let model = LibraryBrowseModel(storage: fake.storage)
        model.select(.album("a1"))
        await settle()
        XCTAssertFalse(model.isAscending(.album("a1")))
        model.adoptCustomOrder(ascending: false, for: .album("a1"))
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .custom, ascending: false))
        // Saved after the page was left.
        model.adoptCustomOrder(ascending: true, for: .album("a2"))
        XCTAssertEqual(model.trackOrder, TrackOrder(sort: .custom, ascending: false))
        model.adoptCustomOrder(ascending: true, for: .allAlbums)
        XCTAssertEqual(model.collectionOrders.albums, CollectionOrder(sort: .custom, ascending: true))
    }

    func testPlacesToGoLeaveOutThePageShown() {
        let a = LibraryNavigator.Place(page: .artist("a"), name: "A"), b = LibraryNavigator.Place(page: .artist("b"), name: "B")
        XCTAssertEqual(LibraryNavigator.choices([a, b], leaving: .allSongs), [a, b])
        XCTAssertEqual(LibraryNavigator.choices([a, b], leaving: .artist("a")), [b])
        XCTAssertEqual(LibraryNavigator.choices([a], leaving: .artist("a")), [a])
        let same = [LibraryNavigator.Place(page: .album("1"), name: "精选", detail: "甲"), .init(page: .album("2"), name: "精选", detail: "乙"),
                    .init(page: .album("3"), name: "单曲", detail: "甲")]
        XCTAssertEqual(LibraryNavigator.labels(same), ["精选（甲）", "精选（乙）", "单曲"])
    }
}
