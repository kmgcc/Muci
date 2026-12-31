import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciLibraryPages
@testable import MuciModels
@testable import MuciPlayer

/// design §8.1 B: a v2 track list shows the shared row view; rows name
/// their cover by hash and a queue names the page in v1's format.
@MainActor
final class StoreTrackListPageTests: XCTestCase {
    private func row(id: String, durationMs: Int64 = 185_400, available: Bool = true, artworkHash: String? = "h1") -> TrackRow {
        TrackRow(id: id, title: "Song", artist: "Singer", album: "Album", durationMs: durationMs, available: available,
                 hasArtwork: artworkHash != nil, hasLyrics: false, hasMotion: false, playCount: 0, likeState: "none",
                 artworkHash: artworkHash)
    }

    func testRowModelNamesItsCoverByHash() throws {
        let id = UUID()
        let model = try XCTUnwrap(StoreTrackListPage.rowModel(row(id: id.uuidString)))
        XCTAssertEqual(model.id, id)
        XCTAssertEqual(model.title, "Song")
        XCTAssertEqual(model.artist, "Singer")
        XCTAssertEqual(model.durationText, "3:05")
        XCTAssertEqual(model.artworkHash, "h1")
        XCTAssertEqual(model.artworkIdentity, "thumb:h1")
        XCTAssertNil(model.artworkData)
        XCTAssertNil(model.artworkFileURL)
        XCTAssertFalse(model.isMissing)
    }

    func testUnavailableRowShowsAsMissingWithoutCover() throws {
        let id = UUID().uuidString
        let model = try XCTUnwrap(StoreTrackListPage.rowModel(row(id: id, durationMs: 0, available: false, artworkHash: nil)))
        XCTAssertTrue(model.isMissing)
        XCTAssertNil(model.artworkHash)
        XCTAssertEqual(model.artworkIdentity, "none:\(id)")
        XCTAssertEqual(model.durationText, "0:00")
    }

    func testRowWithoutAUUIDIsNotShown() {
        XCTAssertNil(StoreTrackListPage.rowModel(row(id: "not-a-uuid")))
    }

    func testQueueSourceNamesThePageLikeV1() {
        XCTAssertEqual(BrowseSelection.allSongs.queueIdentity, "allSongs")
        XCTAssertEqual(BrowseSelection.playlist("P1").queueIdentity, "playlist-P1")
        XCTAssertEqual(BrowseSelection.artist("A1").queueIdentity, "artist-A1")
        XCTAssertEqual(BrowseSelection.album("B1").queueIdentity, "album-B1")
    }

    func testQueueSourceLeadsBackToItsList() {
        for list in [BrowseSelection.allSongs, .playlist("P1"), .artist("A1"), .album("B1")] {
            let whole = LibraryQueueSource.librarySelection(list.queueIdentity), part = LibraryQueueSource.part(of: list)
            XCTAssertEqual(whole.list, list)
            XCTAssertFalse(whole.isPart)
            XCTAssertEqual(part.list, list)
            XCTAssertTrue(part.isPart)
            XCTAssertFalse(part.continuesInLibrary)
        }
        for identity in ["sidebar-playlist-P1", "all-playlists-P1"] { XCTAssertEqual(LibraryQueueSource.librarySelection(identity).list, .playlist("P1")) }
        XCTAssertEqual(LibraryQueueSource.playlistInOwnOrder("P1").list, .playlist("P1"))
        for identity in ["playback-history", "search", "allPlaylists", "folders"] { XCTAssertNil(LibraryQueueSource.librarySelection(identity).list, identity) }
    }

    func testALikeRedrawsItsViewsAndAPlayDoesNot() {
        let service = PreferenceStatsService(), id = UUID()
        func redraws(_ change: () -> Void) -> Bool {
            let redrawn = expectation(description: "redrawn")
            withObservationTracking { _ = service.likeState(for: id) } onChange: { redrawn.fulfill() }
            change()
            return XCTWaiter.wait(for: [redrawn], timeout: 0.05) == .completed
        }
        XCTAssertTrue(redraws { service.setManualLikeState(trackID: id, state: .liked) })
        XCTAssertEqual(service.likeState(for: id), .liked)
        XCTAssertFalse(redraws { service.updateStats(for: id) { $0.playCount += 1 } })
        XCTAssertTrue(redraws { service.replaceStats(for: id, with: TrackPreferenceStats()) })
    }

    func testDeletionSaysWhatHappensToTheFile() {
        let one = TrackDeletionConfirmationRequest(trackIDs: [UUID()], title: "Song")
        XCTAssertEqual(Set(DeletedSongFiles.allCases.map(one.message)).count, 3)
        XCTAssertTrue(one.message(.recycled).contains("废纸篓"))
        XCTAssertFalse(one.message(.kept).contains("不可恢复"))
        // Without a file here, nothing is said about one.
        XCTAssertFalse(one.message(nil).contains("文件"))
        let album = StoreCollectionDeletion(kind: .album, id: "B", name: "Record", trackCount: 3)
        XCTAssertTrue(album.message(.recycled).contains("废纸篓"))
    }
}
