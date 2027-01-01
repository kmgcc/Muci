import MuciLibraryStore
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

/// What counts as one play in another player, and how long it was heard.
@MainActor
final class ExternalPlayRecorderTests: XCTestCase {
    private nonisolated final class Written: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [ExternalPlay] = []
        var plays: [ExternalPlay] { lock.withLock { kept } }
        func add(_ play: ExternalPlay) { lock.withLock { kept.append(play) } }
    }

    private let written = Written()
    private var time = 0.0
    private var isOn = true
    private var recorder: ExternalPlayRecorder!

    override func setUp() async throws {
        let written = written
        recorder = ExternalPlayRecorder(
            libraryID: "L", isOn: { [unowned self] in self.isOn },
            now: { [unowned self] in Date(timeIntervalSince1970: 1_000 + self.time) }, uptime: { [unowned self] in self.time },
            write: { play in written.add(play) }
        )
    }

    private func song(_ key: String, at position: Double = 0, playing: Bool = true) -> NowPlayingPresentation {
        var song = NowPlayingPresentation.emptyAppleMusic
        (song.externalStableKey, song.externalRawTitle, song.title) = (key, key, key)
        (song.externalRawArtist, song.duration, song.currentTime, song.isPlaying) = ("Artist", 200, position, playing)
        return song
    }

    private func show(_ song: NowPlayingPresentation?, for seconds: Double = 0) {
        recorder.update(song, player: "com.example.player")
        time += seconds
    }

    private func plays() async -> [ExternalPlay] {
        await recorder.drain()
        return written.plays
    }

    func testOnlyTheTimeThatWasHeardCounts() async throws {
        var first = song("one")
        show(first, for: 30)
        let track = Track(title: "one", duration: 200)
        (first.localTrack, first.externalRawAlbum, first.currentTime) = (track, "Album", 30)
        first.externalMusicAttributes = ["trackNumber": .number(3)]
        show(first, for: 10)
        show(song("one", at: 40, playing: false), for: 500)
        show(song("one", at: 40), for: 5)
        show(song("two", at: 0), for: 20)
        show(nil)

        let plays = await plays()
        XCTAssertEqual(plays.map(\.songKey), ["one", "two"])
        let one = try XCTUnwrap(plays.first)
        XCTAssertEqual(one.player, "com.example.player")
        XCTAssertEqual(one.playedMs, 45_000)
        XCTAssertEqual(one.playedAt, 1_000_000)
        XCTAssertEqual(one.endedAt, 1_545_000)
        XCTAssertEqual(one.endPositionMs, 40_000)
        XCTAssertEqual(one.album, "Album")
        XCTAssertEqual(one.attributes, #"{"trackNumber":3}"#)
        XCTAssertEqual(one.match, ExternalPlay.Match(libraryID: "L", trackID: track.id.uuidString))
        XCTAssertNil(plays[1].match)
    }

    func testARepeatedSongIsAnotherPlayAndASeekIsNot() async {
        show(song("one", at: 0), for: 50)
        show(song("one", at: 100), for: 10)
        show(song("one", at: 20), for: 10)
        show(song("one", at: 198), for: 2)
        show(song("one", at: 1), for: 60)
        show(nil)
        let heard = await plays().map(\.playedMs)
        XCTAssertEqual(heard, [72_000, 60_000])
    }

    func testAShortGapKeepsThePlayAndTouchedSongsAreLeftOut() async {
        show(song("touched"), for: 1)
        show(song("one"), for: 20)
        show(.emptyAppleMusic, for: 5)
        show(song("one", at: 25), for: 20)
        show(.emptyAppleMusic, for: ExternalPlayRecorder.longestGap + 1)
        show(.emptyAppleMusic)
        let plays = await plays()
        XCTAssertEqual(plays.map(\.songKey), ["one"])
        XCTAssertEqual(plays.first?.playedMs, 40_000)
    }

    func testNothingIsKeptWhileItIsOff() async {
        isOn = false
        show(song("one"), for: 60)
        show(nil)
        let count = await plays().count
        XCTAssertEqual(count, 0)
    }
}
