import MelismaKit
import MelismaModel
import XCTest
@testable import kmgccc_player
@testable import MuciSkins

@MainActor
final class SkinLyricsTimelineTests: XCTestCase {
    private func present(_ document: LyricsDocument, timing: LyricsConfiguration.TimingBehavior = .init(),
                         duration: Double? = nil) -> (SkinLyricsTimeline, SkinLyricsData) {
        var config = LyricsConfiguration()
        config.behavior.timing = timing
        let input = SkinLyricsCueInput(ttml: "fixture", configuration: config, mediaDuration: duration)
        let cues = LyricsCueSheet(document: document, configuration: config, mediaDuration: duration)
        let timeline = SkinLyricsTimeline()
        timeline.load(cues, document: document, input: input)
        let data = SkinLyricsData(revision: 5, document: document, cues: cues,
                                  currentTime: 7, isPlaying: true, configuration: config, originalTTML: "")
        return (timeline, data)
    }

    func testNativeReaderAndV2ShareAdvanceWithoutMovingSeekTarget() throws {
        let document = LyricsDocument(groups: [
            .init(main: .init(sourceID: "last", range: .init(9), text: "next")),
            .init(main: .init(sourceID: "first", range: .init(4, 6), text: "intro"))
        ])
        let (timeline, reader) = present(document, timing: .init(trackOffset: 0.4, seekOffset: 0.7), duration: 18)
        let groups = try XCTUnwrap(reader.timedGroups)
        XCTAssertEqual(groups.map(\.sourceID), ["first", "last"])
        XCTAssertEqual(groups[0].main.range.start, 3.4, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[1].main.range.end), 18, accuracy: 0.0001)
        XCTAssertNil(reader.document?.groups.first?.main.range.end)
        XCTAssertEqual(reader.rawDocumentTime, 6.6, accuracy: 0.0001)
        XCTAssertEqual(timeline.currentIndex(at: 2.9), -1)
        XCTAssertEqual(timeline.currentIndex(at: 3.1), 0)
        XCTAssertEqual(timeline.currentIndex(at: 8.2), 1)
        XCTAssertEqual(timeline.currentIndex(at: 3.5), 0, "backwards seek must invalidate the cached lookup")
        XCTAssertEqual(try XCTUnwrap(timeline.seekTime(index: 0)), 4.7, accuracy: 0.0001)
        let (early, _) = present(document, timing: .init(seekOffset: -20))
        XCTAssertEqual(early.seekTime(index: 1), 0)
        XCTAssertNil(timeline.seekTime(index: 2))
        XCTAssertNil(timeline.reliableEnd, "open tails must not trigger lyricsEndAutoHide")
    }

    func testV2WordsCloseAtNextWordOrNextCueAndSceneOwnsLead() throws {
        let document = LyricsDocument(groups: [
            .init(main: .init(range: .init(4), words: [
                .init(text: "字", range: .init(4)), .init(text: "潮", range: .init(5))
            ], translations: [.init(language: "en", text: "wave")],
               romanizations: [.init(text: "zi chao")], isWordTimed: true)),
            .init(main: .init(range: .init(7, 9), text: "next"))
        ])
        let (timeline, reader) = present(document, timing: .init(isLeadInEnabled: false, trackOffset: -0.25))
        XCTAssertEqual(timeline.currentIndex(at: 3.9), -1)
        XCTAssertEqual(timeline.currentIndex(at: 4.1), 0)
        let line = timeline.value("lyrics.current", time: 4.1)
        XCTAssertEqual(line[member: "translation"].textValue, "wave")
        XCTAssertEqual(line[member: "romanization"].textValue, "zi chao")
        XCTAssertEqual(line[member: "words"][index: 1][member: "end"].number(), 7)
        XCTAssertEqual(timeline.value("lyrics.wordIndex", time: 6).number(), 1)
        XCTAssertEqual(timeline.value("lyrics.wordProgress", time: 6).number(), 0.5, accuracy: 0.0001)
        XCTAssertEqual(timeline.value("lyrics.wordIndex", time: 4.5).number(), 0)
        XCTAssertEqual(try XCTUnwrap(reader.timedGroups?.first?.main.words.first?.range.end), 4.75)
        XCTAssertEqual(timeline.glyphTimes(index: 0, text: "字潮").map(\.end), [5, 7])
    }

    func testSingleSpanInMixedDocumentKeepsRealBoundariesOnly() {
        let doc = LyricsDocument(groups: [
            .init(main: .init(range: .init(0, 2), words: [
                .init(text: "one ", range: .init(0, 1)), .init(text: "two", range: .init(1, 2))
            ], isWordTimed: true)),
            .init(main: .init(range: .init(3, 5), words: [
                .init(text: "good night", range: .init(3, 5))
            ], isWordTimed: true),
            background: .init(range: .init(3, 5), words: [
                .init(text: "晚安世界", range: .init(3, 5))
            ], isWordTimed: true, isBackground: true))
        ])
        let (timeline, _) = present(doc, timing: .init(isLeadInEnabled: false))
        XCTAssertNotNil(timeline.wordProgress(index: 0, time: 1))
        let line = timeline.lines[1]
        for voice in [line, line[member: "background"]] {
            XCTAssertFalse(voice[member: "isWordTimed"].isTruthy)
            XCTAssertEqual(voice[member: "words"].listValue.count, 1)
        }
        XCTAssertNil(timeline.wordProgress(index: 1, time: 4))
        XCTAssertEqual(timeline.glyphTimes(index: 1, text: "good night").count, 10)
        XCTAssertEqual(timeline.sungFraction(index: 1, time: 4), 0.5, accuracy: 0.001)
    }

    /// Exercise the shipped JavaScriptCore consumer, not a copy of its layout math.
    /// The skin owns the spread of a whole-line span; the shared model does not.
    func testShippedZichaoConsumesPreparedCuesAndBackwardsSeek() throws {
        let root = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("BundledSkins/zichao")
        let scripts = try XCTUnwrap(SkinScripts.load(from: root))
        let doc = LyricsDocument(groups: [
            .init(main: .init(range: .init(4, 6), words: [
                .init(text: "字", range: .init(4, 5)), .init(text: "潮", range: .init(5, 6))
            ], translations: [.init(language: "en", text: "wave")], isWordTimed: true)),
            .init(main: .init(range: .init(7, 11), words: [
                .init(text: "晚安世界", range: .init(7, 11))
            ], isWordTimed: true),
            background: .init(range: .init(7.5, 10), text: "啊", isBackground: true))
        ])
        let (timeline, _) = present(doc, timing: .init(isLeadInEnabled: false, trackOffset: 0.15, seekOffset: 0.4))
        @MainActor func advance(_ time: Double, from previous: SkinValue, source: SkinLyricsTimeline? = nil,
                                revision: Double = 1) -> SkinValue {
            let current = source ?? timeline
            return scripts.call("nextLine", [previous, .record([
                "revision": .number(revision),
                "track": .text("zichao"), "index": .number(Double(current.currentIndex(at: time))),
                "now": .number(time), "width": .number(1280), "height": .number(720), "min": .number(720),
                "line": current.value("lyrics.current", time: time),
                "before": current.value("lyrics.previous", time: time),
                "next": current.value("lyrics.next", time: time)
            ])])
        }
        let first = advance(4.1, from: .null)
        XCTAssertEqual(first[member: "translation"].textValue, "wave")
        XCTAssertEqual(first[member: "n"].integer(), 2)
        XCTAssertEqual(first[member: "items"][index: 1][member: "start"].number(), 5, accuracy: 0.0001)
        let next = advance(7.2, from: first)
        XCTAssertEqual(next[member: "spread"].integer(), 1)
        XCTAssertEqual(next[member: "n"].integer(), 4)
        XCTAssertEqual(next[member: "nb"].integer(), 1)
        XCTAssertEqual(next[member: "items"][index: 4][member: "start"].number(), 7.5, accuracy: 0.0001)
        let seek = advance(5, from: next)
        XCTAssertEqual(seek[member: "text"].textValue, "字潮")
        XCTAssertEqual(seek[member: "hero"], first[member: "hero"])

        // Same track, index and main text; a timing/translation edit must
        // replace both the live record and old precomposed slots.
        var edited = doc
        edited.groups[0].main.words[1].range = .init(5.5, 6)
        edited.groups[0].main.translations = [.init(language: "en", text: "new wave")]
        let (updated, _) = present(edited, timing: .init(isLeadInEnabled: false))
        let refreshed = advance(4.1, from: first, source: updated, revision: 2)
        XCTAssertEqual(refreshed[member: "translation"].textValue, "new wave")
        XCTAssertEqual(refreshed[member: "items"][index: 1][member: "start"].number(), 5.5, accuracy: 0.0001)
        XCTAssertEqual(refreshed[member: "upcoming"][member: "revision"].numberValue, 2)
        let slots = scripts.call("placeSlots", [.record([
            "slots": .list([first, next, first]), "line": refreshed
        ])]).listValue
        XCTAssertEqual(slots.count, 3)
        XCTAssertTrue(slots.allSatisfy { !$0.isTruthy || $0[member: "revision"].numberValue == 2 })
        let tick = advance(4.4, from: refreshed, source: updated, revision: 2)
        XCTAssertEqual(tick[member: "t0"], refreshed[member: "t0"])
        XCTAssertFalse(scripts.isStopped)
    }

    func testParallelVoiceUnionAndInterludeDoNotMistakeOutroForGap() {
        let document = LyricsDocument(groups: [
            .init(main: .init(range: .init(1, 8), text: "lead")),
            .init(main: .init(range: .init(2, 3), text: "reply", isDuet: true)),
            .init(main: .init(range: .init(15, 17), text: "final"),
                  background: .init(range: .init(15, 19), text: "backing", isBackground: true))
        ])
        let (timeline, _) = present(document, timing: .init(isLeadInEnabled: false))
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 6).isTruthy)
        XCTAssertTrue(timeline.value("lyrics.isInterlude", time: 11).isTruthy)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 14.8).isTruthy)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 30).isTruthy)
        XCTAssertEqual(timeline.reliableEnd, 19)
        XCTAssertEqual(timeline.lines[2][member: "background"][member: "text"].textValue, "backing")
    }

    func testV2LongIntroKeepsTheInstrumentalMarkerWithoutInventingALine() {
        let document = LyricsDocument(groups: [.init(main: .init(range: .init(10, 12), text: "first"))])
        let (timeline, _) = present(document, timing: .init(isLeadInEnabled: false))
        XCTAssertEqual(timeline.currentIndex(at: 5), -1)
        XCTAssertTrue(timeline.value("lyrics.isInterlude", time: 5).isTruthy)
        XCTAssertEqual(timeline.value("lyrics.interludeProgress", time: 5).number(), 5.02 / 9.75, accuracy: 0.0001)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 9.8).isTruthy)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 15).isTruthy)
    }

    func testBackgroundTailYieldsToPreparedNextCueAndShortGapBridges() throws {
        let document = LyricsDocument(groups: [
            .init(main: .init(range: .init(1, 3), text: "lead"),
                  background: .init(range: .init(1.2, 6), text: "late", isBackground: true)),
            .init(main: .init(range: .init(3.3, 5), text: "next"))
        ])
        let (timeline, reader) = present(document)
        let groups = try XCTUnwrap(reader.timedGroups)
        XCTAssertEqual(try XCTUnwrap(groups[0].background?.range.end), groups[1].main.range.start, accuracy: 0.0001)
        XCTAssertEqual(timeline.currentIndex(at: 2.8), 1)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 2.9).isTruthy)
    }

    func testEarlyBackingDoesNotDisappearInsideAnApparentInterlude() {
        let document = LyricsDocument(groups: [
            .init(main: .init(range: .init(0, 1), text: "A")),
            .init(main: .init(range: .init(8, 10), text: "B")),
            .init(main: .init(range: .init(14, 20), text: "C"),
                  background: .init(range: .init(2, 17), text: "counterpoint", isBackground: true))
        ])
        let (timeline, _) = present(document)
        XCTAssertEqual(timeline.currentIndex(at: 3), 2)
        XCTAssertFalse(timeline.value("lyrics.isInterlude", time: 3).isTruthy)
        XCTAssertEqual(timeline.currentIndex(at: 0.8), 0)
    }

    func testMalformedTimesProduceFiniteDataAndClearResetsCursor() {
        let doc = LyricsDocument(groups: [.init(main: .init(range: .init(.nan, .infinity), text: "bad"))])
        let (timeline, _) = present(doc)
        XCTAssertNotNil(timeline.lines[0][member: "start"].numberValue)
        XCTAssertNotNil(timeline.lines[0][member: "end"].numberValue)
        XCTAssertNil(timeline.seekTime(index: 0))
        XCTAssertEqual(timeline.currentIndex(at: .nan), -1)
        XCTAssertEqual(timeline.currentIndex(at: 1), 0)
        timeline.load(nil, document: nil, input: .init(ttml: "", configuration: .init(), mediaDuration: nil))
        XCTAssertEqual(timeline.currentIndex(at: 1), -1)
        XCTAssertTrue(timeline.lines.isEmpty)
        XCTAssertNil(timeline.seekTime(index: 0))
    }

    func testClockKeepsNegativePrerollAndLandsOnSmallSeek() {
        var clock = SkinPlaybackClock()
        clock.updateLyrics(position: 0, isPlaying: true, now: 100, documentShift: -0.5)
        XCTAssertEqual(clock.lyricsTime(at: 100), -0.5)
        XCTAssertEqual(clock.lyricsTime(at: 101), 0.5)
        clock.updateLyrics(position: 0.9, isPlaying: true, now: 101, jump: true, documentShift: -0.5)
        XCTAssertEqual(clock.lyricsTime(at: 101), 0.4, accuracy: 0.0001)
        clock.updateLyrics(position: 0.9, isPlaying: false, now: 101, jump: true, documentShift: 0.2)
        XCTAssertEqual(clock.lyricsTime(at: 112), 1.1, accuracy: 0.0001)
    }

    func testPausedSkinClockIgnoresLateSamplesUntilSeekOrResume() {
        var clock = SkinPlaybackClock()
        clock.updateLyrics(position: 4, isPlaying: true, now: 100)
        clock.update(position: 4, isPlaying: true, duration: 60, now: 100)
        XCTAssertEqual(clock.lyricsTime(at: 101), 5, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: 101), 5, accuracy: 0.0001)

        // Pause: the last transport sample freezes both clocks.
        clock.updateLyrics(position: 5, isPlaying: false, now: 101, transportPlaying: false)
        clock.update(position: 5, isPlaying: false, duration: 60, now: 101)
        XCTAssertEqual(clock.lyricsTime(at: 106), 5, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: 106), 5, accuracy: 0.0001)

        // A late pause-fade or delayed tick with a later position is an
        // ordinary transport sample, not a seek.
        clock.updateLyrics(position: 5.8, isPlaying: false, now: 106, transportPlaying: false)
        clock.update(position: 5.8, isPlaying: false, duration: 60, now: 106)
        XCTAssertEqual(clock.lyricsTime(at: 107), 5, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: 107), 5, accuracy: 0.0001)

        // An explicit paused seek still lands immediately.
        clock.updateLyrics(position: 20, isPlaying: false, now: 107, jump: true, transportPlaying: false)
        clock.update(position: 20, isPlaying: false, duration: 60, now: 107, jump: true)
        XCTAssertEqual(clock.lyricsTime(at: 108), 20, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: 108), 20, accuracy: 0.0001)

        // Resuming follows the transport again.
        clock.updateLyrics(position: 20, isPlaying: true, now: 108, transportPlaying: true)
        clock.update(position: 20, isPlaying: true, duration: 60, now: 108)
        XCTAssertEqual(clock.lyricsTime(at: 109), 21, accuracy: 0.0001)
        XCTAssertEqual(clock.position(at: 108.5), 20.5, accuracy: 0.0001)
    }

    func testUnpausedTransportStillAnchorsAPausedSkinLyricClock() {
        var clock = SkinPlaybackClock()
        clock.update(position: 2, isPlaying: true, duration: 60, now: 0)
        // External lyrics delay or track resolution can pause only the lyric
        // clock while the transport keeps moving; it must keep following.
        clock.updateLyrics(position: 0, isPlaying: false, now: 0, transportPlaying: true)
        clock.updateLyrics(position: 1.5, isPlaying: false, now: 0.5, transportPlaying: true)
        XCTAssertEqual(clock.lyricsTime(at: 0.5), 1.5, accuracy: 0.0001)
    }
}
