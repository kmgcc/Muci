import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player

/// design §8.1 C: v2 album and artist pages word their header as v1 does,
/// number album rows as v1 does and play albums in order.
@MainActor
final class StoreDetailHeaderTests: XCTestCase {
    private let cover = ArtworkFile(hash: "c1", url: URL(fileURLWithPath: "/tmp/c1.png"), byteSize: 1)

    func testAlbumHeaderListsYearTypeGenresAndCount() {
        let detail = AlbumDetail(id: "B1", title: "Beta", artist: "Zed", artistID: "A1", year: 2020, albumType: "EP",
                                 genres: ["Pop", "Rock", "Jazz", "Folk"], description: "  Notes \n", trackCount: 2,
                                 durationMs: 1000, artwork: cover)
        let header = StoreDetailHeader.album(detail)
        XCTAssertEqual(header.kind, .album)
        XCTAssertEqual(header.title, "Beta")
        XCTAssertEqual(header.subtitle, "Zed")
        XCTAssertEqual(header.subtitleArtistID, "A1")
        XCTAssertEqual(header.metadata, ["2020", "EP", "Pop", "Rock", "Jazz", "2 首歌曲"])
        XCTAssertEqual(header.description, "Notes")
        XCTAssertEqual(header.artwork, cover)
        XCTAssertEqual(header.readerSubtitle, "Beta - Zed")
    }

    func testAlbumWithoutArtistLinksNowhere() {
        let detail = AlbumDetail(id: "B1", title: "Beta", artist: "", artistID: "A1", year: nil, albumType: " ",
                                 genres: [], description: "", trackCount: 1, durationMs: 0, artwork: nil)
        let header = StoreDetailHeader.album(detail)
        XCTAssertNil(header.subtitleArtistID)
        XCTAssertEqual(header.metadata, ["1 首歌曲"])
        XCTAssertEqual(header.readerSubtitle, "Beta")
    }

    func testArtistHeaderCountsSongsAndAlbums() {
        let detail = ArtistDetail(id: "A1", name: "Amy", genres: ["Folk"], region: "UK", foreignName: " ",
                                  description: "", trackCount: 3, albumCount: 2, durationMs: 0,
                                  artwork: nil, placeholderArtwork: cover)
        let header = StoreDetailHeader.artist(detail)
        XCTAssertEqual(header.kind, .artist)
        XCTAssertEqual(header.subtitle, "3 首歌曲，2 张专辑")
        XCTAssertNil(header.subtitleArtistID)
        XCTAssertEqual(header.metadata, ["Folk", "UK"])
        XCTAssertEqual(header.placeholderArtwork, cover)
        XCTAssertEqual(header.readerSubtitle, "Amy")
    }

    func testAlbumRowsShowCatalogNumbersOnlyInTheAlbumsOwnOrder() {
        let custom = TrackOrder(sort: .custom, ascending: true)
        let byTitle = TrackOrder(sort: .title, ascending: true)
        let catalog = ["t1": 4]
        XCTAssertEqual(StoreTrackListPage.albumNumberText(id: "t1", index: 0, order: custom, catalog: catalog), "4")
        XCTAssertEqual(StoreTrackListPage.albumNumberText(id: "t2", index: 1, order: custom, catalog: catalog), "–")
        XCTAssertEqual(StoreTrackListPage.albumNumberText(id: "t1", index: 0, order: byTitle, catalog: catalog), "1")
        XCTAssertEqual(StoreTrackListPage.albumNumberText(id: "t2", index: 1, order: custom, catalog: [:]), "2")
        XCTAssertEqual(StoreTrackListPage.albumNumberText(id: "t2", index: 2, order: custom, catalog: nil), "3")
    }

    func testAlbumPagesPlayInOrderAndHideRowCovers() throws {
        // Never opened: the pages only read their selection here.
        let session = StoreLibrarySession(context: LibraryContext(
            id: UUID(), mode: .referenced, rootURL: URL(fileURLWithPath: "/nonexistent", isDirectory: true),
            rootBookmarkData: Data(), generation: 1, format: .v2))
        let playback = StoreTrackListPage.Playback(tracks: { _ in [] }, play: { _, _, _ in })
        let album = try XCTUnwrap(StoreTrackListPage(session: session, selection: .album("B1"), playback: playback))
        XCTAssertTrue(album.playsInOrder)
        XCTAssertFalse(album.showsArtwork)
        XCTAssertNotNil(album.trackNumbers)
        let artist = try XCTUnwrap(StoreTrackListPage(session: session, selection: .artist("A1"), playback: playback))
        XCTAssertFalse(artist.playsInOrder)
        XCTAssertTrue(artist.showsArtwork)
        XCTAssertNil(artist.trackNumbers)
        XCTAssertNil(artist.leadingIndexText(for: "t1", at: 0))
    }
}
