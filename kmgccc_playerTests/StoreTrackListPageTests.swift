import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player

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
}
