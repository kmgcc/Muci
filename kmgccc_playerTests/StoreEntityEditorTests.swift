import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciMetadata
@testable import MuciPlayer

/// design §5.3: the artist and album editors save only what changed, keep
/// the loudness switch on the automatic rule unless it differs, fill only
/// empty fields from a lookup, and feed the catalog order resolver.
@MainActor
final class StoreEntityEditorTests: XCTestCase {
    private func albumOriginal(_ draft: AlbumEditDraft, members: [LoudnessAlbumMember] = []) -> AlbumEditOriginal {
        AlbumEditOriginal(id: "B1", draft: draft, artist: "Amy", trackIDs: [], fallbackArtworkURL: nil, storedLoudnessUnified: nil,
                          loudnessMembers: members)
    }

    func testBlankOrPaddedNameIsNotAChange() {
        var stored = ArtistEditDraft()
        stored.name = "Amy"
        let original = ArtistEditOriginal(id: "A1", draft: stored)
        var draft = stored
        draft.name = "   "
        XCTAssertFalse(StoreEntityEditor.hasChanges(draft, from: original))
        draft.name = " Amy "
        XCTAssertFalse(StoreEntityEditor.hasChanges(draft, from: original))
        draft.name = "Amy B"
        XCTAssertTrue(StoreEntityEditor.hasChanges(draft, from: original))
        draft = stored
        draft.region = "UK"
        XCTAssertTrue(StoreEntityEditor.hasChanges(draft, from: original))
    }

    func testAlbumSwitchAndTitleCountAsChanges() {
        var stored = AlbumEditDraft()
        stored.title = "Beta"
        let original = albumOriginal(stored)
        var draft = stored
        draft.title = ""
        XCTAssertFalse(StoreEntityEditor.hasChanges(draft, from: original))
        draft.loudnessUnified = !stored.loudnessUnified
        XCTAssertTrue(StoreEntityEditor.hasChanges(draft, from: original))
    }

    func testAutomaticLoudnessFollowsTheAlbumType() {
        let id = UUID()
        let members = [
            LoudnessAlbumMember(trackID: id, album: "Beta", albumArtist: "Amy", artist: "Amy", codec: "flac", sampleRateHz: 44_100),
            LoudnessAlbumMember(trackID: UUID(), album: "Beta", albumArtist: "Amy", artist: "Amy", codec: "flac", sampleRateHz: 44_100),
        ]
        var draft = AlbumEditDraft()
        draft.title = "Beta"
        let original = albumOriginal(draft, members: members)
        let expected = LoudnessAlbumPolicy.automaticExclusion(albumType: nil, members: members) == nil
        XCTAssertEqual(StoreEntityEditor.automaticallyUnified(draft, original), expected)
        XCTAssertFalse(StoreEntityEditor.automaticallyUnified(draft, albumOriginal(draft, members: [])),
                       "an album without members is never unified automatically")
    }

    func testLookupFillsOnlyEmptyFieldsAndStampsTheRecord() {
        var draft = ArtistEditDraft()
        draft.name = "Amy"
        draft.region = "US"
        let fetched = Date(timeIntervalSince1970: 1_700_000_000)
        let detail = ArtistMetadataDetail(source: .qqmusic, artistName: "Amy", description: " Singer ", genreTags: ["Folk", "Pop"],
                                          region: "UK", foreignName: nil, qqMusicSingerMid: "mid1", imageURL: nil,
                                          fetchedAt: fetched, confidence: 0.9)
        XCTAssertTrue(draft.fillEmpty(from: detail))
        XCTAssertEqual(draft.description, "Singer")
        XCTAssertEqual(draft.genreTagsText, "Folk, Pop")
        XCTAssertEqual(draft.region, "US", "a value the listener has stays")
        XCTAssertEqual(draft.qqMusicSingerMid, "mid1")
        XCTAssertEqual(draft.metadataSource, "qqmusic")
        XCTAssertEqual(draft.metadataFetchedAt, fetched)
        XCTAssertEqual(draft.metadataConfidence, 0.9)
        XCTAssertFalse(draft.fillEmpty(from: detail), "nothing left to fill")
    }

    func testLowConfidenceLookupIsIgnored() {
        var draft = AlbumEditDraft()
        let detail = AlbumMetadataDetail(source: .musicbrainz, album: "Beta", artist: "Amy", description: "Notes", releaseYear: 2020,
                                         releaseDate: nil, albumType: "EP", genreTags: [], language: nil, labelOrCompany: nil,
                                         qqMusicAlbumMid: nil, imageURL: nil, fetchedAt: nil, confidence: 0.5)
        XCTAssertFalse(draft.fillEmpty(from: detail))
        XCTAssertEqual(draft, AlbumEditDraft())
        var confident = detail
        confident.confidence = 0.8
        XCTAssertTrue(draft.fillEmpty(from: confident))
        XCTAssertEqual(draft.releaseYearText, "2020")
        XCTAssertEqual(draft.albumType, "EP")
        XCTAssertEqual(draft.metadataSource, "musicbrainz")
    }

    func testOrderingSubjectMapsTheStoreInput() {
        let a = UUID(), b = UUID()
        func track(_ id: UUID, _ title: String, embedded: String?, user: String?) -> AlbumOrderingInput.Track {
            AlbumOrderingInput.Track(id: id.uuidString, title: title, durationMs: 181_500, qqMusicSongMid: nil, albumArtist: nil,
                                     artist: "Amy", compilation: false, embeddedTitle: embedded, embeddedAlbum: "Beta (Deluxe)",
                                     embeddedAlbumArtist: nil, embeddedArtist: "Amy", userTitle: user)
        }
        let input = AlbumOrderingInput(
            albumID: "B1", key: "k", title: "Beta", artist: "", albumType: "", qqMusicAlbumMid: " mid ",
            customOrder: [b.uuidString, "not-a-uuid", a.uuidString], sortKey: nil,
            catalogNumbers: [a.uuidString: 1, "junk": 9],
            tracks: [track(a, "One", embedded: "One (Live)", user: nil), track(b, "Two", embedded: "Two", user: nil)])
        let subject = AlbumOrderingSubject(input)
        XCTAssertEqual(subject.artist, "Amy", "falls back to the first track's artist")
        XCTAssertFalse(subject.isCompilation)
        XCTAssertEqual(subject.localAlbumTitles, ["Beta", "Beta (Deluxe)"])
        XCTAssertEqual(subject.customOrder, [b, a])
        XCTAssertEqual(subject.catalogNumbers, [a: 1])
        XCTAssertEqual(subject.qqMusicAlbumMid, "mid")
        XCTAssertEqual(subject.members.map(\.id), [a, b])
        XCTAssertEqual(subject.members[0].duration, 181.5)
        XCTAssertEqual(subject.members[0].alternativeTitles, ["One (Live)"])
        XCTAssertEqual(subject.members[1].alternativeTitles, [])
    }
}
