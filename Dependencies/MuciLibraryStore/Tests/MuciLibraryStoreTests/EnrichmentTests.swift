import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// Look-ups fill gaps and never replace what is there (v1 rules; design §10).
@Suite struct EnrichmentTests {
    typealias Fixture = CommandTests.Fixture

    func found(_ values: [MetadataField: FieldValue]) -> EnrichmentValues {
        EnrichmentValues(values: values, source: .network(provider: "qqmusic", confidence: 0.9, at: 5))
    }

    @Test func onlyGapsAreFilled() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        try await f.store.setTrackMetadata([id], [.genreTags: .textList(["Mine"])], source: .user(at: 2))
        let track = try #require(try f.store.enrichmentTrack(id))
        #expect(!track.missing.contains(.genreTags) && track.missing.contains(.releaseDate))
        let outcome = try await f.store.fillTrackMetadata(id, found([.genreTags: .textList(["Pop"]), .releaseDate: .text("2020-01-02")]), scanKey: track.scanKey)
        #expect(outcome == .written)
        #expect(try f.column("SELECT genre FROM track WHERE id = ?", [id]) == "Mine")
        #expect(try f.column("SELECT release_date FROM track WHERE id = ?", [id]) == "2020-01-02")
        #expect(try await f.store.fillTrackMetadata(id, found([.releaseDate: .text("2021")]), scanKey: track.scanKey) == .unneeded)
    }

    @Test func anAnswerForAnotherSongIsDropped() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let key = try #require(try f.store.enrichmentTrack(id)).scanKey
        try await f.store.setTrackMetadata([id], [.title: .text("Renamed")], source: .user(at: 2))
        #expect(try await f.store.fillTrackMetadata(id, found([.releaseDate: .text("2020")]), scanKey: key) == .stale)
        #expect(try await f.store.fillLyrics(id, format: .lrc, text: "[00:01]x", source: .network(provider: "ldc", at: 5), scanKey: key) == .stale)
    }

    @Test func lyricsComeOnlyWhereThereAreNone() async throws {
        let f = try Fixture()
        let a = try await f.track("A"), b = try await f.track("B")
        let source = ValueSource.network(provider: "ldc", at: 5)
        #expect(try await f.store.fillLyrics(a, format: .lrc, text: "[00:01]x", source: source) == .written)
        #expect(try await f.store.fillLyrics(a, format: .ttml, text: "<tt/>", source: source) == .unneeded)
        // "No lyrics" chosen by the user stays.
        try await f.store.setLyrics(b, format: .ttml, text: nil, source: .user(at: 1))
        #expect(try await f.store.fillLyrics(b, format: .lrc, text: "[00:01]x", source: source) == .unneeded)
        #expect(try #require(try f.store.enrichmentTrack(b)).lyricsCleared)
    }

    @Test func aServerMayImproveItsOwnLyrics() async throws {
        let f = try Fixture()
        let id = try await f.track("A")
        func fill(_ text: String, from provider: String) async throws -> EnrichmentOutcome {
            try await f.store.fillLyrics(id, format: .ttml, text: text, source: .network(provider: provider, at: 5), replacingEarlier: true)
        }
        #expect(try await fill("lines", from: "NAS") == .written)
        #expect(try await fill("lines", from: "NAS") == .unneeded)
        #expect(try await fill("other", from: "ldc") == .unneeded)
        #expect(try await fill("words", from: "NAS") == .written)
        #expect(try f.store.nowPlayingTrack(id).value?.lyrics.map(\.text) == ["words"])
        try await f.store.setLyrics(id, format: .ttml, text: "mine", source: .user(at: 6))
        #expect(try await fill("more", from: "NAS") == .unneeded)
    }

    @Test func aScanIsDoneUntilTheSongIsRenamed() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let other = try await f.track("U", artist: "A", album: "Al")
        #expect(Set(try f.store.enrichmentBacklog(limit: 10).items) == [id, other])
        #expect(try f.store.enrichmentSiblings(of: id, limit: 10) == [other])
        try f.store.markEnrichmentScanned(id, scanKey: try #require(try f.store.enrichmentTrack(id)).scanKey)
        var backlog = try f.store.enrichmentBacklog(limit: 10)
        #expect(backlog.items == [other] && backlog.completed == 1 && backlog.remaining == 1)
        try await f.store.setTrackMetadata([id], [.title: .text("New")], source: .user(at: 2))
        #expect(try f.store.enrichmentBacklog(limit: 10).items.count == 2)
        try f.store.markEnrichmentScanned(id, scanKey: try #require(try f.store.enrichmentTrack(id)).scanKey)
        try f.store.clearEnrichmentScans()
        backlog = try f.store.enrichmentBacklog(limit: 10)
        #expect(backlog.items.count == 2 && backlog.completed == 0)
    }

    @Test func artistsAndAlbumsAreLookedUpByName() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A feat. B", album: "Al")
        let nameless = try await f.track("N")
        let targets = try f.store.enrichmentEntities(ofTracks: [id, nameless])
        #expect(targets.filter { $0.type == "artist" }.count == 2 && targets.filter { $0.type == "album" }.count == 1)
        let artist = try #require(targets.first { $0.type == "artist" })
        #expect(try await f.store.fillEntityMetadata(artist, found([.description: .text("Bio")])) == .written)
        #expect(try await f.store.fillEntityMetadata(artist, found([.description: .text("Other")])) == .unneeded)
        let hash = try f.store.storeArtwork(data: Data("cover".utf8), ext: "jpg")
        #expect(try await f.store.fillArtwork(.artist(artist.id), hash: hash, source: .network(provider: "qqmusic", at: 5)) == .written)
        #expect(try #require(try f.store.enrichmentEntity(artist)).artwork?.hash == hash)
    }

    @Test func recordsStayOutOfTheChangeFeed() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        let seq = try f.store.changeSeq()
        try f.store.saveEnrichmentRecord("track:\(id)", payload: #"{"a":1}"#, fetchedAt: 3)
        try f.store.markEnrichmentScanned(id, scanKey: "k")
        #expect(try f.store.enrichmentRecord("track:\(id)")?.payload == #"{"a":1}"#)
        #expect(try f.store.changeSeq() == seq)
        try await f.store.removeTracks([id])
        #expect(try f.store.enrichmentRecord("track:\(id)") == nil)
    }

    @Test func choosingMotionReplacesBothShapesAndResetGivesTheAlbumsBack() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        func video(_ name: String) throws -> String {
            let url = f.root.appendingPathComponent("\(name).mov")
            try Data(name.utf8).write(to: url)
            return try f.store.storeMotionFile(at: url)
        }
        let auto = try video("auto"), mine = try video("mine")
        for variant in ["square", "tall"] {
            try await f.store.setMotionArtwork(.track(id), variant: variant, hash: auto, source: .network(provider: "appleWeb", at: 1))
        }
        try await f.store.chooseMotionArtwork(.track(id), [MotionLinkWrite(variant: "square", hash: mine)], source: .userFile(path: nil, at: 2))
        let links = try f.store.motionLinks(.track(id))
        #expect(links.first { $0.variant == "square" }?.hash == mine)
        #expect(!links.contains { $0.hash == auto })
        try await f.store.resetMotionArtwork(.track(id))
        #expect(try f.store.motionLinks(.track(id)).isEmpty)
    }

    @Test func coloursAndCoversWaitingForWork() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        let hash = try f.store.storeArtwork(data: Data("cover".utf8), ext: "jpg")
        try await f.store.setArtwork(.track(id), hash: hash, source: .user(at: 1))
        #expect(try f.store.artworkColorBacklog(version: 1, limit: 5).items == [hash])
        try f.store.recordArtworkColors([hash: #"{"version":1}"#])
        #expect(try f.store.artworkColorBacklog(version: 1, limit: 5).items.isEmpty)
        #expect(try f.store.artworkColorBacklog(version: 2, limit: 5).items == [hash])

        let playlist = try #require(try await f.store.createPlaylist(name: "P", trackIDs: [id]))
        _ = try await f.store.createPlaylist(name: "Empty", trackIDs: [])
        #expect(try f.store.playlistsWithoutCover() == [playlist])
        let drawn = try f.store.storeArtwork(data: Data("drawn".utf8), ext: "png")
        try await f.store.setGeneratedPlaylistArtwork(playlist, hash: drawn, signature: "s")
        #expect(try f.store.playlistsWithoutCover().isEmpty)
    }
}
