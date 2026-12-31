import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciLibraryPages
@testable import MuciPlayer

/// design §8.1 A: v2 Home shows the same cards as v1 from plain items.
@MainActor
final class StoreHomeTests: XCTestCase {
    func testFeaturedPlaylistHasTheMostTracksAndTheFirstWinsATie() {
        XCTAssertNil(HomePlaylistsSection.featuredIndex(in: []))
        XCTAssertEqual(HomePlaylistsSection.featuredIndex(in: [3, 9, 9, 1]), 1)
        XCTAssertEqual(HomePlaylistsSection.featuredIndex(in: [4]), 0)
    }

    func testTrackItemsCarrySecondsAndAnIdentityThatFollowsTheCover() throws {
        let id = UUID()
        let track = HomeTrack(id: id.uuidString, title: "T", artist: "A", album: "B", durationMs: 61_500,
                              playCount: 4, preferenceScore: 2.5, artworkHash: "h1")
        let item = try XCTUnwrap(StoreHomeModel.item(track, description: "D"))
        XCTAssertEqual(item.id, id)
        XCTAssertEqual(item.durationSeconds, 61.5)
        XCTAssertEqual(item.playCount, 4)
        XCTAssertEqual(item.preferenceScore, 2.5)
        XCTAssertEqual(item.description, "D")

        var recovered = track
        recovered.artworkHash = "h2"
        XCTAssertNotEqual(StoreHomeModel.item(recovered)?.artworkIdentity, item.artworkIdentity)

        var foreign = track
        foreign.id = "not-a-uuid"
        XCTAssertNil(StoreHomeModel.item(foreign))
    }

    func testCoverKeysSeparateSizesAndIdentities() {
        XCTAssertNotEqual(HomeArtworkMemoryStore.albumKey(identity: "x", pixelSide: 256),
                          HomeArtworkMemoryStore.albumKey(identity: "x", pixelSide: 336))
        XCTAssertNotEqual(HomeArtworkMemoryStore.albumKey(identity: "x", pixelSide: 256),
                          HomeArtworkMemoryStore.artistKey(identity: "x", pixelSide: 256))
        XCTAssertNotEqual(HomeArtworkMemoryStore.heroCoverKey(identity: "a"),
                          HomeArtworkMemoryStore.heroCoverKey(identity: "b"))
    }
}
