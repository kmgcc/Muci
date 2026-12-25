import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MuciLibraryStore

/// design §5.1, §5.5, §6, §7: artwork, lyrics and motion links with their
/// sources, user locks, embedded fallback, flags and release of content.
@Suite struct ResourceCommandTests {
    typealias Fixture = CommandTests.Fixture

    static func png(width: Int, height: Int, seed: UInt8) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: CGFloat(seed) / 255, green: 0.5, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test func embeddedCoverSurvivesReplacementAndUserLocks() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        let embedded = try f.store.storeArtwork(data: Self.png(width: 3, height: 2, seed: 1), ext: "PNG")
        #expect(try f.column("SELECT width || 'x' || height FROM resource WHERE hash = ?", [embedded]) == "3x2")
        try await f.store.setArtwork(.track(id), hash: embedded, source: .embedded(at: 1))
        #expect(try f.count("SELECT has_artwork FROM track WHERE id = ?", [id]) == 1)

        let network = try f.store.storeArtwork(data: Self.png(width: 8, height: 8, seed: 2), ext: "png")
        let batch = try await f.store.setArtwork(.track(id), hash: network,
                                                 source: .network(provider: "appleWeb", itemID: "42", confidence: 0.9, at: 2))
        #expect(batch?.resources == [id])
        #expect(batch?.tracksUpdated[id]?.contains(.display) == true)
        var links = try f.store.resourceLinks(.track(id))
        #expect(links.map(\.role) == ["artwork", "artwork.embedded"])
        #expect(links[0].hash == network && links[0].provenance.provider == "appleWeb" && links[0].provenance.providerItemID == "42")
        #expect(links[1].hash == embedded && links[1].provenance.origin == "embedded")
        // Same write again: nothing changes, no seq.
        #expect(try await f.store.setArtwork(.track(id), hash: network,
                                             source: .network(provider: "appleWeb", itemID: "42", confidence: 0.9, at: 3)) == nil)

        // The user says "no artwork": automatic writes are refused.
        try await f.store.setArtwork(.track(id), hash: nil, source: .user(at: 4))
        #expect(try f.count("SELECT has_artwork FROM track WHERE id = ?", [id]) == 0)
        // The network cover lost its last link: GC candidate.
        let candidates = "SELECT count(*) FROM pending_file_operation WHERE kind = 'asset_file_gc' AND json_extract(payload, '$.hash') = ?"
        #expect(try f.count(candidates, [network]) == 1)
        // Downloaded again and refused: still a candidate, not left behind.
        #expect(try f.store.storeArtwork(data: Self.png(width: 8, height: 8, seed: 2), ext: "png") == network)
        #expect(try await f.store.setArtwork(.track(id), hash: network, source: .network(provider: "qqmusic", at: 5)) == nil)
        #expect(try f.count(candidates, [network]) == 1)
        let gc = try f.store.collectGarbage(now: LibraryStore.nowMs() + LibraryStore.gcGraceMs + 1)
        #expect(gc.deleted == [network])
        #expect(try f.count("SELECT count(*) FROM resource WHERE hash = ?", [network]) == 0)

        // Reset brings the embedded cover back as the automatic choice.
        try await f.store.resetArtwork(.track(id))
        links = try f.store.resourceLinks(.track(id))
        #expect(links.map(\.role) == ["artwork"] && links[0].hash == embedded && !links[0].provenance.userSelected)
        #expect(try f.count("SELECT has_artwork FROM track WHERE id = ?", [id]) == 1)
        #expect(try f.store.artworkFileURL(hash: embedded)?.pathExtension == "png")
    }

    @Test func lyricsFollowTheUsersChoice() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        try await f.store.setLyrics(id, format: .lrc, text: "[00:01]hi", source: .localFile(path: "/m/T.lrc", at: 1))
        #expect(try f.count("SELECT has_lyrics FROM track WHERE id = ?", [id]) == 1)
        // The user clears lyrics: automatic lyrics are refused from now on.
        try await f.store.setLyrics(id, format: .ttml, text: nil, source: .user(at: 2))
        #expect(try await f.store.setLyrics(id, format: .text, text: "x", source: .network(provider: "lddc.QM", at: 3)) == nil)
        // The user types TTML: the "no lyrics" choice goes, TTML reads first.
        try await f.store.setLyrics(id, format: .ttml, text: "<tt/>", source: .user(at: 4))
        #expect(try f.store.lyrics(id).map(\.format) == [.ttml, .lrc])
        #expect(try f.count("SELECT count(*) FROM resource_link WHERE owner_id = ? AND resource_hash IS NULL", [id]) == 0)
        // Reset drops the user's text; its inline resource goes with it.
        let typed = HashFileArea.sha256(Data("<tt/>".utf8))
        try await f.store.resetLyrics(id)
        #expect(try f.store.lyrics(id).map(\.text) == ["[00:01]hi"])
        #expect(try f.count("SELECT count(*) FROM resource WHERE hash = ?", [typed]) == 0)
        #expect(try f.count("SELECT count(*) FROM resource_data WHERE hash = ?", [typed]) == 0)
    }

    @Test func motionLinksAndAlbumMotionInRows() async throws {
        let f = try Fixture()
        let id = try await f.track("T", artist: "A", album: "Al")
        let album: String = try f.column("SELECT album_id FROM track WHERE id = ?", [id])!
        let video = f.root.appendingPathComponent("loop.mov")
        try Data("video".utf8).write(to: video)
        let hash = try f.store.storeMotionFile(at: video, width: 1080, height: 1080, durationMs: 8000)
        #expect(try f.store.motionFileURL(hash: hash)?.pathExtension == "mov")

        try await f.store.setMotionArtwork(.album(album), variant: "square", hash: hash, source: .network(provider: "appleWeb", at: 1))
        #expect(try f.count("SELECT has_motion FROM track WHERE id = ?", [id]) == 0)
        #expect(try f.store.trackRows([id]).first?.hasMotion == true)

        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: nil, source: .user(at: 2))
        #expect(try await f.store.setMotionArtwork(.track(id), variant: "square", hash: hash, source: .network(provider: "appleWeb", at: 3)) == nil)
        try await f.store.setMotionArtwork(.track(id), variant: "square", hash: hash, loopStartMs: 500, loopDurationMs: 4000,
                                           source: .userFile(path: video.path, at: 4))
        #expect(try f.count("SELECT has_motion FROM track WHERE id = ?", [id]) == 1)
        #expect(try f.store.motionLinks(.track(id)).first?.loopStartMs == 500)
        await #expect(throws: CommandError.self) {
            try await f.store.setMotionArtwork(.artist("x"), variant: "square", hash: hash, source: .user(at: 5))
        }
    }

    @Test func playlistCoverModeFollowsLinks() async throws {
        let f = try Fixture()
        let playlist = try await f.store.createPlaylist(name: "P")
        let generated = try f.store.storeArtwork(data: Self.png(width: 4, height: 4, seed: 3), ext: "png")
        let custom = try f.store.storeArtwork(data: Self.png(width: 4, height: 4, seed: 4), ext: "png")
        try await f.store.setArtwork(.playlist(playlist), hash: generated, source: .generated(at: 1))
        #expect(try f.column("SELECT artwork_mode FROM playlist WHERE id = ?", [playlist]) == "generated")
        let batch = try await f.store.setArtwork(.playlist(playlist), hash: custom, source: .userFile(path: nil, at: 2))
        #expect(batch?.playlists == [playlist])
        #expect(try f.column("SELECT artwork_mode FROM playlist WHERE id = ?", [playlist]) == "custom")
        try await f.store.resetArtwork(.playlist(playlist))
        #expect(try f.column("SELECT artwork_mode FROM playlist WHERE id = ?", [playlist]) == "generated")
    }

    @Test func regeneratingPlaylistCoverKeepsValidProvenance() async throws {
        let f = try Fixture()
        let playlist = try await f.store.createPlaylist(name: "Regen")
        let custom = try f.store.storeArtwork(data: Self.png(width: 4, height: 4, seed: 5), ext: "png")
        let generated = try f.store.storeArtwork(data: Self.png(width: 4, height: 4, seed: 6), ext: "png")
        try await f.store.setArtwork(.playlist(playlist), hash: custom, source: .userFile(path: nil, at: 1))
        try await f.store.setGeneratedPlaylistArtwork(playlist, hash: generated, signature: "sig-1", replacing: true)
        #expect(try f.column("SELECT artwork_mode FROM playlist WHERE id = ?", [playlist]) == "generated")
        let links = try f.store.resourceLinks(.playlist(playlist))
        #expect(links.count == 1)
        #expect(links[0].role == "playlist.generated")
        #expect(links[0].provenance.origin == "generated")
        #expect(!links[0].provenance.userSelected)
        #expect(try await f.store.pool.read { db in try LibraryStore.provenanceProblems(db) }.isEmpty)
    }

    @Test func sourcesMustMatchTheOriginTable() async throws {
        let f = try Fixture()
        let id = try await f.track("T")
        let forged = ValueSource(origin: .user, userSelected: false, recordedAt: 1)
        await #expect(throws: CommandError.self) { try await f.store.setTrackMetadata([id], ["title": .text("x")], source: forged) }
        let pickedInference = ValueSource(origin: .inferred, userSelected: true, recordedAt: 1)
        await #expect(throws: CommandError.self) { try await f.store.setLyrics(id, format: .text, text: "x", source: pickedInference) }
        #expect(try await f.store.pool.read { db in try LibraryStore.provenanceProblems(db) }.isEmpty)
        await #expect(throws: CommandError.notFound("nope")) { try await f.store.setArtwork(.track(id), hash: "nope", source: .user(at: 1)) }
    }
}
