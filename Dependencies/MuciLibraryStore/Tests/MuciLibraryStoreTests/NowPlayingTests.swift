import Foundation
import Testing
@testable import MuciLibraryStore

/// design §8.2 "当前曲目": the playing track in one snapshot, and which
/// batches make it stale.
@Suite struct NowPlayingTests {
    typealias Fixture = CommandTests.Fixture

    @Test func oneSnapshotCarriesTextCoverLyricsMotionAndStats() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al", albumArtist: "AA")
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [id])!

        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 8, height: 8, seed: 1), ext: "png")
        try await f.store.setArtwork(.track(id), hash: cover, source: .user(at: 1))
        try await f.store.setLyrics(id, format: .lrc, text: "[00:01]hi", source: .localFile(path: "/m/T.lrc", at: 1))
        try await f.store.setLyrics(id, format: .ttml, text: "<tt/>", source: .user(at: 2))
        let video = f.root.appendingPathComponent("loop.mov")
        try Data("video".utf8).write(to: video)
        let motion = try f.store.storeMotionFile(at: video, width: 1080, height: 1080, durationMs: 8000)
        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: motion, source: .network(provider: "appleWeb", at: 1))
        try await f.store.setMotionArtwork(.album(album), variant: "tall", hash: motion, source: .network(provider: "appleWeb", at: 1))
        try await f.store.setMotionArtwork(.track(id), variant: "tall", hash: motion, loopStartMs: 500, source: .userFile(path: video.path, at: 3))
        try await f.store.setLike([id], .liked)

        let track = try #require(try f.store.nowPlayingTrack(id).value)
        #expect(track.title == "T" && track.artist == "A" && track.album == "Al" && track.albumArtist == "AA")
        #expect(track.albumID == album)
        #expect(track.credits.map(\.name) == ["A"])
        #expect(track.artwork?.hash == cover)
        #expect(track.artwork.map { FileManager.default.fileExists(atPath: $0.url.path) } == true)
        #expect(track.lyrics.map(\.format) == [.ttml, .lrc])
        #expect(track.motion.map(\.variant) == ["tall", "square"])
        #expect(track.motion.first { $0.variant == "tall" }?.fromAlbum == false)
        #expect(track.motion.first { $0.variant == "tall" }?.loopStartMs == 500)
        #expect(track.motion.first { $0.variant == "square" }?.fromAlbum == true)
        #expect(track.motion.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
        #expect(track.stats.like == .liked)
    }

    @Test func motionTheUserTurnedOffOnTheTrackHidesTheAlbums() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [id])!
        let video = f.root.appendingPathComponent("loop.mov")
        try Data("video".utf8).write(to: video)
        let motion = try f.store.storeMotionFile(at: video)
        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: motion, source: .network(provider: "appleWeb", at: 1))
        #expect(try f.store.nowPlayingTrack(id).value?.motion.map(\.variant) == ["square"])

        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: nil, source: .user(at: 2))
        #expect(try f.store.nowPlayingTrack(id).value?.motion.isEmpty == true)
        #expect(try f.store.trackRows([id]).first?.hasMotion == false)
    }

    @Test func batchesThatTouchTheTrackOrItsAlbum() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let other = try await f.track("U", artist: "B", album: "Bl")
        let track = try #require(try f.store.nowPlayingTrack(id).value)

        let renamed = try #require(try await f.store.setTrackMetadata([id], ["title": .text("T2")], source: .user(at: 1)))
        #expect(track.isAffected(by: renamed))
        let liked = try #require(try await f.store.setLike([id], .liked))
        #expect(track.isAffected(by: liked))
        let video = f.root.appendingPathComponent("loop.mov")
        try Data("video".utf8).write(to: video)
        let motion = try f.store.storeMotionFile(at: video)
        let albumMotion = try #require(try await f.store.setMotionArtwork(.album(track.albumID!), variant: "square", hash: motion,
                                                                         source: .network(provider: "appleWeb", at: 1)))
        #expect(track.isAffected(by: albumMotion))
        let elsewhere = try #require(try await f.store.setLike([other], .liked))
        #expect(!track.isAffected(by: elsewhere))

        let removed = try #require(try await f.store.removeTracks([id]))
        #expect(track.isAffected(by: removed))
        #expect(try f.store.nowPlayingTrack(id).value == nil)
    }

    /// v1 rule: the track's own description, else its album's, else its
    /// primary artist's; blank text counts as missing.
    @Test func descriptionFallsBackToAlbumThenPrimaryArtist() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let first = try #require(try f.store.nowPlayingTrack(id).value)
        let album = try #require(first.albumID)
        let artist = try #require(first.credits.first?.artistID)
        try await f.store.setTrackMetadata([id], [.description: .text("  Song text\n")], source: .user(at: 1))
        try await f.store.setAlbumMetadata([album], [.description: .text("Album text")], source: .user(at: 1))
        try await f.store.setArtistMetadata([artist], [.description: .text("Artist text")], source: .user(at: 1))
        func detail() throws -> TrackDescription { try #require(try f.store.nowPlayingTrack(id).value).detail }

        #expect(try detail() == TrackDescription(text: "Song text", origin: .track))
        try await f.store.setTrackMetadata([id], [.description: .text(" \n ")], source: .user(at: 2))
        #expect(try detail() == TrackDescription(text: "Album text", origin: .album(title: "Al")))
        try await f.store.setAlbumMetadata([album], [.description: nil], source: .user(at: 2))
        #expect(try detail() == TrackDescription(text: "Artist text", origin: .artist(name: "A")))
        try await f.store.setArtistMetadata([artist], [.description: nil], source: .user(at: 2))
        #expect(try detail() == TrackDescription())
    }

    @Test func clearedArtworkAndLyricsFlagsTrackUserDecisions() async throws {
        let f = try Fixture()
        let id = try await f.track("Cleared", artist: "A", album: "Al")
        #expect(try f.store.nowPlayingTrack(id).value?.artworkCleared == false)
        #expect(try f.store.nowPlayingTrack(id).value?.lyricsCleared == false)

        let cover = try f.store.storeArtwork(data: ResourceCommandTests.png(width: 4, height: 4, seed: 9), ext: "png")
        try await f.store.setArtwork(.track(id), hash: cover, source: .network(provider: "appleWeb", at: 1))
        try await f.store.setArtwork(.track(id), hash: nil, source: .user(at: 2))
        try await f.store.setLyrics(id, format: .ttml, text: nil, source: .user(at: 2))
        var track = try #require(try f.store.nowPlayingTrack(id).value)
        #expect(track.artwork == nil && track.artworkCleared)
        #expect(track.lyrics.isEmpty && track.lyricsCleared)

        try await f.store.resetArtwork(.track(id))
        try await f.store.resetLyrics(id)
        track = try #require(try f.store.nowPlayingTrack(id).value)
        #expect(!track.artworkCleared)
        #expect(!track.lyricsCleared)
    }
}
