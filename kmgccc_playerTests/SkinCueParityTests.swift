import MelismaKit
import MelismaModel
import XCTest
@testable import kmgccc_player
@testable import MuciLyrics
@testable import MuciModels
@testable import MuciSkins

/// Compare both hosted projections with the public package, not an injected
/// @testable copy of its internal preparation algorithm.
@MainActor
final class SkinCueParityTests: XCTestCase {
    func testPreparedLinesWordsBackingAndGapsMatchRenderer() async throws {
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
                        let expected = LyricsCueSheet(document: document, configuration: configuration, mediaDuration: 38)
                        let input = SkinLyricsCueInput(ttml: "matrix", configuration: configuration, mediaDuration: 38)
                        let fetched = await input.prepare(document)
                        let cues = try XCTUnwrap(fetched)
                        XCTAssertEqual(cues, expected)
                        let timeline = SkinLyricsTimeline()
                        timeline.load(cues, document: document, input: input)
                        try checkProjection(timeline, sheet: expected, offset: min(20, max(-20, offset)))
                    }
                }
            }
        }
    }

    func testMissingEndsAndMalformedInputsFollowRendererRepair() async throws {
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
            let expected = LyricsCueSheet(document: document, configuration: config, mediaDuration: duration)
            let input = SkinLyricsCueInput(ttml: "malformed", configuration: config, mediaDuration: duration)
            let fetched = await input.prepare(document)
            let cues = try XCTUnwrap(fetched)
            // Source groups deliberately preserve NaN; compare only repaired data.
            XCTAssertEqual(cues.groups, expected.groups)
            XCTAssertEqual(cues.interludes, expected.interludes)
            let timeline = SkinLyricsTimeline()
            timeline.load(cues, document: document, input: input)
            XCTAssertEqual(timeline.mediaDuration, duration == 35 ? 35 : nil)
            XCTAssertNil(timeline.reliableEnd)
            try checkProjection(timeline, sheet: expected, offset: 0)
        }
    }

    private func checkProjection(_ timeline: SkinLyricsTimeline, sheet: LyricsCueSheet, offset: Double) throws {
        XCTAssertEqual(timeline.lines.count, sheet.groups.count)
        XCTAssertEqual(timeline.mediaDuration, sheet.mediaDuration)
        for (index, line) in timeline.lines.enumerated() {
            let group = sheet.groups[index]
            XCTAssertEqual(timeline.seekTime(index: index), sheet.seekTime(forGroup: index))
            // Source text preserves authored whitespace; the visible line uses
            // the renderer’s normalized words. Only identity is common to both.
            XCTAssertEqual(line[member: "id"].textValue, sheet.sourceGroups[index].main.sourceID ?? "")
            if group.main.sourceID == "words" {
                XCTAssertEqual(sheet.sourceGroups[index].main.text, "Hello  world")
                XCTAssertEqual(line[member: "text"].textValue, "Hello world")
            }
            try checkVoice(line, group.main, offset: offset)
            if let backing = group.background {
                try checkVoice(line[member: "background"], backing, offset: offset)
            } else {
                XCTAssertEqual(line[member: "background"], .null)
            }
        }
        for gap in sheet.interludes {
            let media = gap.range.start + (try XCTUnwrap(gap.range.duration)) / 2
            let singing = sheet.groups.contains { $0.main.range.contains(media) }
            XCTAssertEqual(timeline.value("lyrics.isInterlude", time: media - offset).isTruthy, !singing)
        }
        for sample in [34.0, 0, 1, 6, 7, 8, 9, 10, 11, 12, 21, 26, 3] {
            let expected = sheet.groups.lastIndex { $0.main.range.start - offset <= sample }
            XCTAssertEqual(timeline.currentIndex(at: sample), expected ?? -1)
        }
    }

    private func checkVoice(_ row: SkinValue, _ line: LyricLine, offset: Double) throws {
        XCTAssertEqual(row[member: "start"].numberValue, line.range.start - offset)
        XCTAssertEqual(row[member: "end"].numberValue, try XCTUnwrap(line.range.end) - offset)
        XCTAssertEqual(row[member: "text"].textValue, line.text)
        XCTAssertEqual(row[member: "isDuet"].isTruthy, line.isDuet)
        XCTAssertEqual(row[member: "isBackground"].isTruthy, line.isBackground)
        XCTAssertEqual(row[member: "translation"].textValue, line.translations.first?.text ?? "")
        XCTAssertEqual(row[member: "romanization"].textValue, line.romanizations.first?.text ?? "")
        let words = row[member: "words"].listValue
        XCTAssertEqual(words.count, line.words.count)
        for (record, word) in zip(words, line.words) {
            XCTAssertEqual(record[member: "text"].textValue, word.text)
            // A blank separator takes the gap between words in the scene, not a sung beat.
            guard !word.text.allSatisfy(\.isWhitespace) else { continue }
            XCTAssertEqual(record[member: "start"].numberValue, word.range.start - offset)
            XCTAssertEqual(record[member: "end"].numberValue, (word.range.end ?? word.range.start) - offset)
            if let ruby = word.ruby.first {
                XCTAssertEqual(record[member: "ruby"][index: 0][member: "start"].numberValue,
                               ruby.range.start - offset)
            }
        }
    }

    func testInputRebuildsForTimingOutroDocumentAndDurationNotStyle() async throws {
        let doc = LyricsDocument(groups: [
            .init(main: .init(range: .init(5, 8), text: "vocal"))
        ], mediaDuration: 25)
        var config = LyricsConfiguration()
        let input = SkinLyricsCueInput(ttml: "one", configuration: config, mediaDuration: nil)
        config.typography.fontSize = 60
        config.content.showsTranslation.toggle()
        config.motion.isSpringEnabled.toggle()
        XCTAssertEqual(input, .init(ttml: "one", configuration: config, mediaDuration: .nan))
        XCTAssertNotEqual(input, .init(ttml: "two", configuration: config, mediaDuration: nil))
        XCTAssertNotEqual(input, .init(ttml: "one", configuration: config, mediaDuration: 14))
        XCTAssertNotEqual(input, .init(ttml: "one", configuration: config, mediaDuration: nil, ownsLead: true))
        let original = await input.prepare(doc)
        XCTAssertEqual(original?.mediaDuration, 25)
        XCTAssertEqual(original?.outroRange, LyricRange(8, 25))
        config.behavior.outro.autoHide = false
        let disabled = SkinLyricsCueInput(ttml: "one", configuration: config, mediaDuration: .infinity)
        XCTAssertNotEqual(input, disabled)
        let changed = await disabled.prepare(doc)
        XCTAssertNil(changed?.outroRange)
        let timeline = SkinLyricsTimeline()
        timeline.load(changed, document: doc, input: disabled)
        XCTAssertEqual(timeline.mediaDuration, 25)
        XCTAssertEqual(timeline.reliableEnd, 8, "skin delay is independent of native auto-hide")
        config.behavior.timing.seekOffset = 0.5
        XCTAssertNotEqual(disabled, .init(ttml: "one", configuration: config, mediaDuration: nil))
        let scene = SkinLyricsCueInput(ttml: "one", configuration: config, mediaDuration: 40, ownsLead: true)
        let updated = await scene.prepare(doc)
        timeline.load(updated, document: doc, input: scene)
        XCTAssertEqual(timeline.loadedInput, scene)
        XCTAssertEqual(timeline.mediaDuration, 40)
        XCTAssertEqual(timeline.seekTime(index: 0), 5.5)
        XCTAssertEqual(timeline.currentIndex(at: 4.9), -1)
    }

    func testDuplicateIDsStayAlignedAndInvalidTargetsDoNotSeekToZero() throws {
        let doc = LyricsDocument(groups: [
            .init(main: .init(sourceID: "dup", range: .init(10, 12), text: "late")),
            .init(main: .init(sourceID: "dup", range: .init(3, 5), text: "early")),
            .init(main: .init(sourceID: "dup", range: .init(.nan), text: "bad"))
        ])
        var config = LyricsConfiguration()
        config.behavior.timing = .init(trackOffset: 0.15, seekOffset: 0.4)
        let input = SkinLyricsCueInput(ttml: "duplicate", configuration: config, mediaDuration: nil)
        let sheet = LyricsCueSheet(document: doc, configuration: config)
        let data = SkinSceneData()
        data.lyricsTimeline.load(sheet, document: doc, input: input)
        data.set(.lyrics, ["lyrics.lines": .list(data.lyricsTimeline.lines)])
        data.set(.playback, ["playback.canSeek": .boolean(true)])
        XCTAssertEqual(sheet.sourceGroups.map { $0.main.text }, ["bad", "early", "late"])
        XCTAssertNil(data.lyricsTimeline.seekTime(index: -1))
        XCTAssertNil(data.lyricsTimeline.seekTime(index: 0))
        XCTAssertEqual(data.lyricsTimeline.seekTime(index: 1), 3.4)
        XCTAssertEqual(data.lyricsTimeline.seekTime(index: 2), 10.4)

        var targets: [Double] = []
        var actions = SkinSceneActions()
        actions.seek = { targets.append($0) }
        actions.seekAndResume = { targets.append($0) }
        for name in ["seek", "seekAndResume", "seekToLyric"] {
            for index in ["-1", "-0.5", "0", "1.5", "8", "2"] {
                let source = name == "seekToLyric" ? index : "lyricTime(\(index))"
                let expression = try SkinExpressionCompiler.compile(
                    source: source, expected: .number, environment: SkinCompileEnvironment()
                )
                let command = SkinCompiledAction(name: name, value: .expression(expression))
                SkinSceneActionRunner.run([command], context: SkinEvaluationContext(data: data), actions: actions)
            }
        }
        XCTAssertEqual(targets, [10.4, 10.4, 10.4])
    }

    func testTrackHandoffClearsOldTargetsBeforeEventsAndKeepsLegitimateZero() throws {
        let data = SkinSceneData()
        let a = UUID(), b = UUID()
        let config = LyricsConfiguration()
        data.set(.playback, ["playback.canSeek": .boolean(true)])
        var targets: [Double] = []
        var actions = SkinSceneActions()
        actions.seek = { targets.append($0) }
        @MainActor func run(_ name: String, _ source: String) throws {
            let expression = try SkinExpressionCompiler.compile(
                source: source, expected: .number, environment: SkinCompileEnvironment()
            )
            let command = SkinCompiledAction(name: name, value: .expression(expression))
            SkinSceneActionRunner.run([command], context: SkinEvaluationContext(data: data), actions: actions)
        }
        @MainActor func publish(_ owner: UUID, _ start: Double) {
            let document = LyricsDocument(groups: [
                .init(main: .init(range: .init(start, start + 3), text: "same title"))
            ])
            let input = SkinLyricsCueInput(ttml: "fixture", configuration: config, mediaDuration: 25, trackID: owner)
            let sheet = LyricsCueSheet(document: document, configuration: config, mediaDuration: 25)
            data.lyricsTimeline.load(sheet, document: document, input: input)
            data.publishLyrics(["lyrics.lines": .list(data.lyricsTimeline.lines)], sourceRevision: 2)
        }

        let originalA = data.bindLyrics(to: a)
        publish(a, 10)
        XCTAssertEqual(data.lyricsTimeline.currentIndex(at: 0), -1)
        try run("seek", "lyricTime(lyrics.currentIndex)")
        try run("seekToLyric", "lyrics.currentIndex")
        XCTAssertTrue(targets.isEmpty, "pre-roll -1 must not use the list's last element")
        try run("seek", "lyricTime(0)")
        XCTAssertEqual(targets, [10])
        XCTAssertTrue(originalA === data.bindLyrics(to: a))
        let oldRevision = data.lyrics["lyrics.cueRevision"]
        data.publishLyrics(["lyrics.lines": .list(data.lyricsTimeline.lines), "lyrics.prefs.fontSize": .number(45)],
                           sourceRevision: 3)
        XCTAssertEqual(data.lyrics["lyrics.cueRevision"], oldRevision)
        XCTAssertEqual(data.seekRevision, 0)

        let pendingB = data.bindLyrics(to: b)
        data.set(.track, ["track.id": .text(b.uuidString)])
        try run("seekToLyric", "0")
        try run("seek", "lyricTime(0)")
        XCTAssertEqual(targets, [10], "the new track has no seek targets until its sidecar arrives")
        XCTAssertNil(data.lyrics["lyrics.lines"])
        XCTAssertNil(pendingB.loadedInput)
        publish(b, 0)
        try run("seek", "lyricTime(0)")
        try run("seekToLyric", "0")
        XCTAssertEqual(targets, [10, 0, 0], "zero seconds is a real authored target")
        let newA = data.bindLyrics(to: a)
        XCTAssertFalse(newA === originalA)
        XCTAssertFalse(newA === pendingB)
        XCTAssertNil(newA.seekTime(index: 0))
        publish(a, 8)
        XCTAssertEqual(newA.seekTime(index: 0), 8)
        XCTAssertNil(SkinValue.number(.nan).lyricGroupIndex)
        XCTAssertNil(SkinValue.number(.infinity).lyricGroupIndex)
        XCTAssertNil(SkinValue.number(.greatestFiniteMagnitude).lyricGroupIndex)
        XCTAssertEqual(SkinValue.list([.number(4)])[index: -1], .number(4))
    }

    func testEmptyHandoffPlaceholderClearsCueSheetBeforeSidecarArrives() throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }
        let a = UUID(), b = UUID()
        let config = manager.configurationForConsumers(role: .main)

        let data = SkinSceneData()
        let oldTimeline = data.bindLyrics(to: a)
        let oldDocument = LyricsDocument(groups: [.init(main: .init(range: .init(1, 3), text: "old"))])
        let oldInput = SkinLyricsCueInput(ttml: "old-document", configuration: config, mediaDuration: 20, trackID: a)
        oldTimeline.load(
            LyricsCueSheet(document: oldDocument, configuration: config, mediaDuration: 20),
            document: oldDocument,
            input: oldInput
        )
        data.publishLyrics(
            ["lyrics.lines": .list(oldTimeline.lines), "lyrics.available": .boolean(true)],
            sourceRevision: 1
        )
        XCTAssertNotNil(data.lyrics["lyrics.lines"])

        manager.updatePlaybackSnapshot(trackID: a, lyricsTTML: "old-document", currentTime: 1, isPlaying: false)
        let revision = manager.documentPublication.revision

        // The sidecar switch publishes the next track with an empty document
        // before its prepared lyrics arrive. The v2 feed observes the revision
        // and bindLyrics clears the previous track's published cue sheet.
        manager.updatePlaybackSnapshot(trackID: b, lyricsTTML: "", currentTime: 0, isPlaying: false, mediaDuration: 20)
        XCTAssertEqual(manager.currentTrackID, b)
        XCTAssertEqual(manager.currentTTML, "")
        XCTAssertGreaterThan(manager.documentPublication.revision, revision)

        let freshTimeline = data.bindLyrics(to: b)
        XCTAssertFalse(freshTimeline === oldTimeline)
        XCTAssertTrue(freshTimeline.lines.isEmpty)
        XCTAssertNil(data.lyrics["lyrics.lines"])

        let placeholderInput = SkinLyricsCueInput(
            ttml: manager.currentTTML,
            configuration: config,
            mediaDuration: manager.currentMediaDuration,
            trackID: b
        )
        XCTAssertNotEqual(placeholderInput, oldInput)
        freshTimeline.load(nil, document: nil, input: placeholderInput)
        XCTAssertTrue(freshTimeline.lines.isEmpty)
        XCTAssertEqual(freshTimeline.loadedInput?.trackID, b)
        XCTAssertEqual(freshTimeline.loadedInput?.ttml, "")

        let newDocument = LyricsDocument(groups: [.init(main: .init(range: .init(1, 3), text: "new"))])
        let newInput = SkinLyricsCueInput(ttml: "new-document", configuration: config, mediaDuration: 20, trackID: b)
        manager.updatePlaybackSnapshot(trackID: b, lyricsTTML: "new-document", currentTime: 1, isPlaying: false, mediaDuration: 20)
        freshTimeline.load(
            LyricsCueSheet(document: newDocument, configuration: config, mediaDuration: 20),
            document: newDocument,
            input: newInput
        )
        data.publishLyrics(
            ["lyrics.lines": .list(freshTimeline.lines), "lyrics.available": .boolean(true)],
            sourceRevision: manager.documentPublication.revision
        )
        XCTAssertEqual(freshTimeline.lines.count, 1)
        XCTAssertEqual(freshTimeline.loadedInput, newInput)
        XCTAssertNotNil(data.lyrics["lyrics.lines"])
    }
}
