import Foundation
import MuciLibraryStore
import XCTest
@testable import kmgccc_player

/// design §8 browse state: the selected page, the Home drill-down, the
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

    func testHomeDrillDownGoesBackAndForward() {
        let model = LibraryBrowseModel(storage: FakeStorage().storage)
        XCTAssertTrue(model.showsHomeNavigation)
        model.push(.allAlbums)
        model.push(.album("a1"))
        XCTAssertEqual(model.backStack, [.home, .allAlbums])
        XCTAssertTrue(model.showsHomeNavigation)

        model.goBack()
        XCTAssertEqual(model.selection, .allAlbums)
        XCTAssertEqual(model.forwardStack, [.album("a1")])
        model.goForward()
        XCTAssertEqual(model.selection, .album("a1"))

        // A new drill-down drops the forward history.
        model.goBack()
        model.push(.album("a2"))
        XCTAssertTrue(model.forwardStack.isEmpty)

        model.clearHistory()
        model.select(.allSongs)
        XCTAssertFalse(model.showsHomeNavigation)
        XCTAssertTrue(model.backStack.isEmpty)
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
}
