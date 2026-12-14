import XCTest
@testable import MelismaKit

/// Installed into a scratch copy of 1.0.0 by scripts/test-melisma-cues.sh.
final class SkinCueParityTests: XCTestCase {
    func testPreparedLinesWordsBackingAndGapsMatchRenderer() {
        let timed = LyricLine(sourceID: "words", range: .init(0, 12), words: [
            .init(text: "Hello", range: .init(7, 7.4), ruby: [.init(text: "he", range: .init(7, 7.1))]),
            .init(text: "  ", range: .init(7.4, 7.5)),
            .init(text: "world", range: .init(7.5, 8))
        ], translations: [.init(words: [.init(text: "你好", range: .init(7, 8))])],
           romanizations: [.init(words: [.init(text: "hello", range: .init(7, 8))])], isWordTimed: true)
        let chorus = LyricLine(range: .init(6.7, 11), text: "ooh", isBackground: true)
        let document = LyricsDocument(groups: [
            .init(main: .init(sourceID: "tail", range: .init(25), text: "tail")),
            .init(main: timed, background: chorus),
            .init(main: .init(range: .init(8.08, 10), text: "near")),
            .init(main: .init(range: .init(8.08, 10.5), text: "duet", isDuet: true)),
            .init(main: .init(range: .init(10.46, 12), text: "brief overlap")),
            .init(main: .init(range: .init(18, 19), text: "gap"))
        ], mediaDuration: 34)
        for strategy in [LyricsAdvanceStrategy.adaptive, .conservative] {
            for lead in [false, true] {
                for yields in [false, true] {
                    for offset in [-25.0, -0.4, 0, 0.8, 30] {
                        var configuration = LyricsConfiguration()
                        configuration.behavior.timing = .init(
                            isLeadInEnabled: lead, advanceStrategy: strategy, trackOffset: offset,
                            seekOffset: 0.6, leadIn: 0.37, nearSwitchGap: 0.11,
                            bridgeShortGap: lead ? 0 : 1, backgroundYieldsToNextLine: yields)
                        let expected = TimingPolicy.prepare(document, configuration, mediaDurationOverride: 38)
                        let native = LyricsTimeline(bounds: expected.map(\.range), advanceStrategy: strategy)
                        let actual = SkinLyricsCueSheet(document: document, configuration: configuration, mediaDuration: 38)
                        XCTAssertEqual(actual.groups, expected.map { LyricGroup(main: $0.main, background: $0.background) })
                        XCTAssertEqual(actual.sourceGroups, expected.map(\.source))
                        XCTAssertEqual(actual.interludes, native.interludes)
                    }
                }
            }
        }
    }

    func testMissingEndsAndMalformedInputsFollowRendererRepair() {
        let document = LyricsDocument(groups: [
            .init(main: .init(range: .init(.nan, -.infinity), text: "bad")),
            .init(main: .init(range: .init(1, 1), text: "zero")),
            .init(main: .init(range: .init(4), words: [
                .init(text: "a", range: .init(4)), .init(text: "b", range: .init(5))
            ])),
            .init(main: .init(range: .init(9), text: "open"))
        ])
        let config = LyricsConfiguration()
        for duration in [nil, 0.0, .infinity, 35.0] as [Double?] {
            let expected = TimingPolicy.prepare(document, config, mediaDurationOverride: duration)
            let actual = SkinLyricsCueSheet(document: document, configuration: config, mediaDuration: duration)
            XCTAssertEqual(actual.groups, expected.map { LyricGroup(main: $0.main, background: $0.background) })
        }
    }
}
