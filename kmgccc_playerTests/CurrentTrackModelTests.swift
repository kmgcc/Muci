import Foundation
@testable import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

/// design §8.2 "当前曲目": the model reads the playing track once, again only
/// for batches that touch it or its album, never applies an older snapshot,
/// and shows LRC converted when there is no TTML.
@MainActor
final class CurrentTrackModelTests: XCTestCase {
    /// Hands out queued snapshots and counts reads.
    private final class FakeLibrary: @unchecked Sendable {
        var snapshots: [Snapshot<NowPlayingTrack?>] = []
        var reads = 0
        var conversions = 0
        var gate: CheckedContinuation<Void, Never>?
        var holdsReads = false

        func read(_ id: String) async -> Snapshot<NowPlayingTrack?> {
            reads += 1
            if holdsReads { await withCheckedContinuation { gate = $0 } }
            return snapshots.removeFirst()
        }
    }

    private let trackID = UUID()
    private let albumID = "album-1"

    private func track(title: String = "T", lyrics: [(LyricsFormat, String)] = [], artworkHash: String? = nil) -> NowPlayingTrack {
        NowPlayingTrack(
            id: trackID.uuidString, title: title, artist: "A", credits: [], album: "Al", albumArtist: nil, albumID: albumID,
            durationMs: 1000, lyricsOffsetMs: 250, available: true,
            artwork: artworkHash.map { ArtworkFile(hash: $0, url: URL(fileURLWithPath: "/a/\($0).jpg"), byteSize: 10) },
            lyrics: lyrics.map { Lyrics(format: $0.0, text: $0.1, provenance: RecordedSource(origin: "user", userSelected: true)) },
            motion: [MotionFile(variant: "square", hash: "m", url: URL(fileURLWithPath: "/m/m.mov"),
                                loopStartMs: 500, loopDurationMs: 4000, fromAlbum: true)],
            stats: TrackStats())
    }

    private func model(_ library: FakeLibrary) -> CurrentTrackModel {
        CurrentTrackModel(
            read: { id in await library.read(id) },
            convertLRC: { lrc in
                library.conversions += 1
                return "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"0s\" end=\"1s\">\(lrc)</p></div></body></tt>"
            })
    }

    private func settle(_ model: CurrentTrackModel) async {
        // Reads and saves run on other threads: yielding alone may be over first.
        try? await Task.sleep(for: .milliseconds(100))
    }

    private var queueTrack: Track {
        let track = Track(title: "Queued", artist: "Q", album: "QA", duration: 1)
        track.id = trackID
        return track
    }

    func testContentComesFromTheSnapshotOnceRead() async {
        let library = FakeLibrary()
        library.snapshots = [Snapshot(value: track(artworkHash: "h1"), seq: 3)]
        let model = model(library)
        var changed: [UUID] = []
        model.onContentChanged = { changed.append($0) }

        let before = model.content(for: queueTrack, startsReads: true)
        XCTAssertEqual(before.title, "Queued")
        XCTAssertTrue(before.isArtworkLoading)

        await settle(model)
        let content = model.content(for: queueTrack, startsReads: true)
        XCTAssertEqual(changed, [trackID])
        XCTAssertEqual(content.title, "T")
        XCTAssertEqual(content.artworkSource?.artworkFileURL?.lastPathComponent, "h1.jpg")
        XCTAssertEqual(content.artworkIdentity, "\(trackID.uuidString):h1")
        XCTAssertFalse(content.isArtworkLoading)
        XCTAssertEqual(content.lyricsTimeOffsetMs, 250)
        XCTAssertEqual(content.motionArtwork?.startTime, 0.5)
        XCTAssertEqual(content.motionArtwork?.duration, 4)
        XCTAssertEqual(library.reads, 1)
    }

    func testOnlyNewerBatchesThatTouchTheTrackOrAlbumReadAgain() async {
        let library = FakeLibrary()
        library.snapshots = [Snapshot(value: track(), seq: 5)]
        let model = model(library)
        _ = model.content(for: queueTrack, startsReads: true)
        await settle(model)

        var old = LibraryChangeBatch(seq: 5)
        old.stats = [trackID.uuidString]
        model.apply(.batch(old))
        var elsewhere = LibraryChangeBatch(seq: 6)
        elsewhere.stats = ["other"]
        model.apply(.batch(elsewhere))
        await settle(model)
        XCTAssertEqual(library.reads, 1)

        library.snapshots = [Snapshot(value: track(title: "T2"), seq: 7)]
        var albumMotion = LibraryChangeBatch(seq: 7)
        albumMotion.resources = [albumID]
        model.apply(.batch(albumMotion))
        await settle(model)
        XCTAssertEqual(library.reads, 2)
        XCTAssertEqual(model.track?.title, "T2")

        library.snapshots = [Snapshot(value: nil, seq: 8)]
        model.apply(.overflow(seq: 8))
        await settle(model)
        XCTAssertNil(model.track)
        XCTAssertFalse(model.content(for: queueTrack, startsReads: true).isArtworkLoading)
    }

    func testABatchDuringAReadReadsAgainAfterIt() async {
        let library = FakeLibrary()
        library.holdsReads = true
        library.snapshots = [Snapshot(value: track(title: "Old"), seq: 4), Snapshot(value: track(title: "New"), seq: 9)]
        let model = model(library)
        _ = model.content(for: queueTrack, startsReads: true)
        await settle(model)

        var renamed = LibraryChangeBatch(seq: 9)
        renamed.tracksUpdated = [trackID.uuidString: [.display]]
        model.apply(.batch(renamed))
        library.holdsReads = false
        library.gate?.resume()
        await settle(model)

        XCTAssertEqual(library.reads, 2)
        XCTAssertEqual(model.track?.title, "New")
    }

    func testLRCIsConvertedOnceWhenThereIsNoTTML() async {
        let library = FakeLibrary()
        library.snapshots = [
            Snapshot(value: track(lyrics: [(.lrc, "[00:01.00]hi")]), seq: 1),
            Snapshot(value: track(title: "T2", lyrics: [(.lrc, "[00:01.00]hi")]), seq: 2),
        ]
        let model = model(library)
        _ = model.content(for: queueTrack, startsReads: true)
        await settle(model)
        XCTAssertEqual(library.conversions, 1)
        XCTAssertNotNil(model.content(for: queueTrack, startsReads: true).lyricsText)

        var renamed = LibraryChangeBatch(seq: 2)
        renamed.tracksUpdated = [trackID.uuidString: [.display]]
        model.apply(.batch(renamed))
        await settle(model)
        XCTAssertEqual(model.track?.title, "T2")
        XCTAssertEqual(library.conversions, 1)
    }
}
