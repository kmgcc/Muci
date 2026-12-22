import Foundation
import MelismaFormats
import MelismaModel
import MelismaTTML
@testable import kmgccc_player
import XCTest

/// Local lyric import: MelismaFormats detection and parsing, Muci TTML
/// output and the import-time lookup order.
@MainActor
final class LocalLyricsFormatTests: XCTestCase {
    // MARK: - Detection

    func testDetectsEachFormatFromContent() {
        let samples: [(String, LyricsFormat)] = [
            (#"<tt xmlns="http://www.w3.org/ns/ttml"><body></body></tt>"#, .ttml),
            ("[00:01.00]Hello\n[00:02.00]World", .lrc),
            ("[00:01.00]Hel[00:01.30]lo[00:02.00]", .lrc),
            ("[00:01.000]<00:01.000>Hello <00:01.500>World<00:02.000>", .lrcA2),
            ("[1000,1000](1000,500,0)Hello(1500,500,0)World", .yrc),
            ("[1000,1000]Hello(1000,500)World(1500,500)", .qrc),
            (#"<QrcInfos><LyricInfo><Lyric_1 LyricType="1" LyricContent="[0,500]Hi(0,500)"/></LyricInfo></QrcInfos>"#, .qrc),
            ("[4]Hello(1000,500)World(1500,500)", .lys),
            ("[type:LyricifyLines]\n[1000,2000]Hello", .lyl),
            ("[Lyricify Quick Export]\n[version:1.0]\n[lyrics: format@Lyricify Syllable]\n[4]A(0,100)", .lqe),
        ]
        for (text, expected) in samples {
            XCTAssertEqual(LyricsFormatDetector.detect(in: text), expected, text)
        }
    }

    func testUntimedTextIsReportedAsMissingTimeline() async {
        await assertConversionFails("Just some words\nAnother line", with: .missingTimeline)
        await assertConversionFails("<00:01.00>Hello", with: .unrecognizedFormat)
        await assertConversionFails("   \n", with: .emptyText)
    }

    func testMusicAppCacheRequiresWordTimingWithinTheLine() {
        let line = #"""
            <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" itunes:timing="Line">
                <body><div><p begin="00:01.000" end="00:02.000">Hello world</p></div></body>
            </tt>
            """#
        let singleSpan = line
            .replacingOccurrences(of: #"itunes:timing="Line""#, with: #"itunes:timing="Word""#)
            .replacingOccurrences(of: "Hello world", with: #"<span begin="00:01.000" end="00:02.000">Hello world</span>"#)
        let untimed = line.replacingOccurrences(of: #"itunes:timing="Line""#, with: #"itunes:timing="None""#)
        let words = singleSpan.replacingOccurrences(
            of: #"<span begin="00:01.000" end="00:02.000">Hello world</span>"#,
            with: #"<span begin="00:01.000" end="00:01.500">Hello</span> <span begin="00:01.500" end="00:02.000">world</span>"#
        )

        XCTAssertEqual(MusicAppLyricsCache.preferredLyrics(in: [line]), .lineTimed)
        XCTAssertEqual(MusicAppLyricsCache.preferredLyrics(in: [singleSpan]), .lineTimed)
        XCTAssertEqual(MusicAppLyricsCache.preferredLyrics(in: ["invalid", untimed]), .missing)
        XCTAssertEqual(MusicAppLyricsCache.preferredLyrics(in: [line, words]), .wordTimed(words))
    }

    // MARK: - Parsers

    func testYRCParsesWordsAndBackgroundParentheses() throws {
        let lyrics = try ParsedLyrics.parse(.yrc,
            #"{"t":0,"c":[{"tx":"作词: "}]}"# + "\n"
                + "[1000,1000](1000,500,0)Hello(1500,500,0)World\r\n"
                + "[3000,1000](3000,500,0)(Ooh (3500,500,0)yeah)"
        )

        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].startMs, 1000)
        XCTAssertEqual(lyrics.lines[0].endMs, 2000)
        XCTAssertEqual(lyrics.lines[0].words.map(\.text), ["Hello", "World"])
        XCTAssertEqual(lyrics.lines[0].words[1].startMs, 1500)
        XCTAssertEqual(lyrics.lines[0].words[1].endMs, 2000)
        XCTAssertTrue(lyrics.lines[1].isBackground)
        XCTAssertEqual(lyrics.lines[1].text, "Ooh yeah")
    }

    func testQRCParsesPlainAndXMLContainer() throws {
        let plain = try ParsedLyrics.parse(.qrc, "[190871,1984]For (190871,361)the (191232,172)first(191404,376)")
        XCTAssertEqual(plain.lines.first?.words.map(\.text), ["For ", "the ", "first"])
        XCTAssertEqual(plain.lines.first?.words.last?.endMs, 191_780)

        let wrapped = try ParsedLyrics.parse(.qrc,
            #"<?xml version="1.0"?><QrcInfos><LyricInfo LyricCount="1">"#
                + #"<Lyric_1 LyricType="1" LyricContent="[ti:Song]&#10;[0,500]Rock &amp; roll(0,500)"/>"#
                + "</LyricInfo></QrcInfos>"
        )
        XCTAssertEqual(wrapped.lines.map(\.text), ["Rock & roll"])
    }

    func testLYSPropertiesMarkBackgroundAndDuet() throws {
        let lyrics = try ParsedLyrics.parse(.lys,
            "no prop\n[4]Hello(1000,500) World(1500,500)\n[8](Echo(1200,300))\n[5]Reply(3000,500)\n[0]Bad(a,b)"
        )

        XCTAssertEqual(lyrics.lines.count, 3)
        XCTAssertEqual(lyrics.lines[0].words.map(\.text), ["Hello", " World"])
        XCTAssertFalse(lyrics.lines[0].isDuet)
        XCTAssertTrue(lyrics.lines[1].isBackground)
        XCTAssertTrue(lyrics.lines[1].isDuet)
        XCTAssertEqual(lyrics.lines[1].text, "Echo")
        XCTAssertTrue(lyrics.lines[2].isDuet)
        XCTAssertFalse(lyrics.lines[2].isBackground)
    }

    func testLQEAttachesTranslationAndPronunciation() throws {
        let lyrics = try ParsedLyrics.parse(.lqe,
            """
            [Lyricify Quick Export]
            [version:1.0]

            [lyrics: format@Lyricify Syllable]
            [4]A(365,350)ni(715,307)
            [4]Ro(2000,300)

            [translation: format@LRC]
            [00:00.365]不生亦不灭

            [pronunciation: format@LRC, language@romaji]
            [00:02.000]ro
            """
        )

        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].translation, "不生亦不灭")
        XCTAssertNil(lyrics.lines[0].romanization)
        XCTAssertEqual(lyrics.lines[1].romanization, "ro")
    }

    func testLRCA2ParsesWordTagsAndSpacing() throws {
        let lyrics = try ParsedLyrics.parse(.lrcA2, "[ar: Artist]\n[00:01.000]<00:01.000>Hello <00:01.500>World<00:02.000>")

        XCTAssertEqual(lyrics.lines.count, 1)
        XCTAssertEqual(lyrics.lines[0].endMs, 2000)
        XCTAssertEqual(lyrics.lines[0].words.map(\.text), ["Hello", " ", "World"])
        XCTAssertEqual(lyrics.lines[0].words[2].startMs, 1500)
        XCTAssertEqual(lyrics.lines[0].words[2].endMs, 2000)
    }

    func testNormalizationEndsLineTimedLinesAtTheNextLine() throws {
        let lyrics = try ParsedLyrics.parse(.lrcA2, "[00:01.00]Line one\n[00:03.00]Line two").normalized()

        XCTAssertEqual(lyrics.lines[0].endMs, 3000)
        XCTAssertEqual(lyrics.lines[0].words[0].endMs, 3000)
        XCTAssertEqual(lyrics.lines[1].endMs, 3000 + ParsedLyrics.fallbackLastLineDurationMs)
    }

    func testRangeProjectionRejectsOverflowAndDropsWhitespaceWithoutTrapping() {
        XCTAssertThrowsError(try ParsedLyrics.parse(.yrc, "[9223372036854775807,100](0,100,0)bad"))
        let line = ParsedLyrics.Line(words: [.init(text: " ", startMs: 1, endMs: 2)], startMs: 1, endMs: 2)
        XCTAssertTrue(ParsedLyrics(lines: [line]).normalized().lines.isEmpty)
    }

    func testA2InlineWordsAndBilingualOffsetAreAppliedExactlyOnce() async throws {
        let input = """
        [offset:250]
        [00:01.000]<00:01.000>Hel<00:01.500>lo<00:02.000>
        [00:01.000]你好
        [00:03.000]<00:03.000>Wor<00:03.500>ld<00:04.000>
        [00:03.000]世界
        """
        let ttml = try await LyricsTTMLConverter.ttml(from: input)
        let document = try TTMLDecoder().decode(ttml)
        XCTAssertEqual(document.groups.count, 2)
        XCTAssertEqual(document.groups.first?.main.range.start, 0.75)
        XCTAssertEqual(document.groups.last?.main.translations.first?.text, "世界")
    }

    // MARK: - Same-timestamp translations

    func testSplitsPairedTimestampsIntoTranslation() {
        let split = LRCTranslationSplitter.split(
            "[offset:200]\n[00:01.00]Hello\n[00:01.00]你好\n[00:04.00]World\n[00:04.00]世界\n[00:08.00]Outro"
        )

        XCTAssertEqual(split.original, "[offset:200]\n[00:01.00]Hello\n[00:04.00]World\n[00:08.00]Outro")
        XCTAssertEqual(split.translation, "[offset:200]\n[00:01.00]你好\n[00:04.00]世界")
    }

    func testOccasionalSharedTimestampIsNotATranslation() {
        let lrc = "[00:01.00]A\n[00:01.00]B\n[00:02.00]C\n[00:03.00]D\n[00:04.00]E"
        XCTAssertNil(LRCTranslationSplitter.split(lrc).translation)
    }

    // MARK: - TTML output

    func testFullscreenLyricsResolutionTracksExactPayloadChanges() {
        let coordinator = FullscreenLyricsCoordinator()
        let trackID = UUID()
        let first = #"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="00:01.000" end="00:02.000">First</p></div></body></tt>"#
        let replacement = first.replacingOccurrences(of: "First", with: "Second")

        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: trackID, rawText: "\n\(first)\n"), first)
        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: trackID, rawText: "\n\(first)\n"), first)
        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: trackID, rawText: replacement), replacement)
        XCTAssertNil(coordinator.normalizedLyricsText(trackID: trackID, rawText: "<tt></tt>"))
        XCTAssertNil(coordinator.normalizedLyricsText(trackID: trackID, rawText: "<tt></tt>"))
        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: trackID, rawText: first), first)
        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: UUID(), rawText: replacement), replacement)
        XCTAssertNil(coordinator.normalizedLyricsText(trackID: nil, rawText: nil))
        coordinator.resetForDisappear()
        XCTAssertEqual(coordinator.normalizedLyricsText(trackID: trackID, rawText: first), first)
    }

    func testFullscreenDoesNotHideOverAnOpenTailOrAnExtendedBackingVoice() {
        let id = UUID()
        let coordinator = FullscreenLyricsCoordinator()
        func sample(_ body: String, at time: Double) -> FullscreenLyricsAutoHideEvent? {
            let text = """
            <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
              <body><div>\(body)</div></body>
            </tt>
            """
            let snapshot = FullscreenLyricsAutoHideSnapshot(
                trackID: id, displayTrackID: id, hasDisplayableLyrics: true,
                ttml: text, currentTime: time, duration: 60, isPlaying: true,
                isLyricsPanelVisible: true, isRightPanelHidden: false, displayHasTrack: true,
                visualOffsetSeconds: 0.5
            )
            return coordinator.updateAutoHide(snapshot, trailingGapThreshold: 15, delayAfterFinalLine: 2).autoHide
        }
        XCTAssertNil(sample(#"<p begin="1s" end="2s">intro</p><p begin="4s">open</p>"#, at: 25))
        let extended = #"<p begin="1s" end="4s">one<span ttm:role="x-bg" begin="2s" end="9s">(echo)</span></p>"#
        XCTAssertNil(sample(extended, at: 8))
        XCTAssertEqual(coordinator.lastEndTime, 9)
        XCTAssertNil(sample(extended, at: 11.4))
        XCTAssertEqual(sample(extended, at: 11.5)?.visualLastEnd, 9.5)
        XCTAssertNil(sample(extended, at: 12), "Once per ending")
    }

    func testLRCWithSameTimestampTranslationProducesTranslationSpans() async throws {
        let ttml = try await LyricsTTMLConverter.ttml(
            from: "[00:01.00]Hello world\n[00:01.00]你好世界\n[00:04.00]Second line\n[00:04.00]第二行\n[00:08.00]Third line"
        )

        XCTAssertTrue(LyricsFormatSupport.validateTTML(ttml).isValid)
        XCTAssertEqual(occurrences(of: "<p ", in: ttml), 3)
        XCTAssertTrue(ttml.contains(#"<span ttm:role="x-translation" xml:lang="zh-CN">你好世界</span>"#))
        XCTAssertTrue(ttml.contains(#"<span ttm:role="x-translation" xml:lang="zh-CN">第二行</span>"#))
    }

    func testLineTimedMajorityDoesNotDiscardAnInlineTimedVerse() async throws {
        let ttml = try await LyricsTTMLConverter.ttml(from:
            "[00:00.00]Intro\n[00:03.00]Keep [00:03.50]every [00:04.00]word[00:05.00]\n[00:06.00]Final")
        let document = try TTMLDecoder().decode(ttml)
        let verse = try XCTUnwrap(document.groups.first { $0.main.text.contains("Keep") })
        XCTAssertEqual(verse.main.text, "Keep every word")
        XCTAssertEqual(verse.main.words.last?.range.end, 5)
    }

    func testLRCOffsetTagShiftsLyricsEarlier() async throws {
        let ttml = try await LyricsTTMLConverter.ttml(from: "[offset:500]\n[00:02.00]Hello\n[00:05.00]World")
        XCTAssertTrue(ttml.contains(#"<p ttm:agent="v1" itunes:key="L1" begin="00:01.500""#), ttml)
    }

    func testWordTimedFormatWritesBackgroundAndDuet() async throws {
        let yrc = try await LyricsTTMLConverter.ttml(
            from: "[1000,1000](1000,500,0)Hello (1500,500,0)world\n[1200,800](1200,400,0)(Ooh (1600,400,0)yeah)"
        )
        XCTAssertTrue(LyricsFormatSupport.validateTTML(yrc).isValid)
        XCTAssertEqual(occurrences(of: "<p ", in: yrc), 1)
        XCTAssertTrue(yrc.contains(#"<p begin="00:01.000" end="00:02.000" ttm:agent="v1" itunes:key="L1">"#), yrc)
        XCTAssertTrue(yrc.contains(#"<span ttm:role="x-bg"><span begin="00:01.200" end="00:01.600">Ooh </span>"#), yrc)

        let lys = try await LyricsTTMLConverter.ttml(from: "[4]Hi(0,500)\n[5]Yo(1000,500)")
        XCTAssertTrue(lys.contains(#"ttm:agent="v2" itunes:key="L2""#), lys)
    }

    func testTTMLIsPassedThroughAndValidated() async throws {
        let source = #"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="00:01.000" end="00:02.000">Hi</p></div></body></tt>"#
        let ttml = try await LyricsTTMLConverter.ttml(from: "\n\(source)\n")
        XCTAssertEqual(ttml, source)

        await assertConversionFails(#"<tt xmlns="http://www.w3.org/ns/ttml"></tt>"#, with: .invalidTTML("TTML 缺少 <body> 节点"))
    }

    func testTTMLValidationScansPrefixedAndCaseInsensitiveTags() {
        let prefixed = #"<tt:tt xmlns:tt="http://www.w3.org/ns/ttml"><tt:body><tt:div><tt:p begin="00:01.000">Hi</tt:p></tt:div></tt:body></tt:tt>"#
        XCTAssertTrue(LyricsFormatSupport.validateTTML(prefixed).isValid)

        let uppercase = #"<TT><BODY><DIV><P>Hi</P></DIV></BODY></TT>"#
        XCTAssertTrue(LyricsFormatSupport.validateTTML(uppercase).isValid)

        XCTAssertFalse(LyricsFormatSupport.validateTTML(#"<tt><div>Hi</div></tt>"#).isValid)
        XCTAssertFalse(LyricsFormatSupport.validateTTML(#"<body><p>Hi</p></body>"#).isValid)
        XCTAssertFalse(LyricsFormatSupport.validateTTML(#"<ttm:agent type="person">A</ttm:agent>"#).isValid)
    }

    // MARK: - Files

    func testDecodesLegacyEncodingsAndByteOrderMarks() throws {
        let gb18030 = Data("[00:01.00]".utf8) + Data([0xC4, 0xE3, 0xBA, 0xC3]) + Data("\r\n".utf8)
        XCTAssertEqual(LyricsTextDecoder.decode(gb18030), "[00:01.00]你好\n")

        let utf16 = try Data([0xFF, 0xFE]) + XCTUnwrap("[00:01.00]Hi".data(using: .utf16LittleEndian))
        XCTAssertEqual(LyricsTextDecoder.decode(utf16), "[00:01.00]Hi")

        let utf8WithBOM = Data([0xEF, 0xBB, 0xBF]) + Data("[00:01.00]歌".utf8)
        XCTAssertEqual(LyricsTextDecoder.decode(utf8WithBOM), "[00:01.00]歌")
    }

    func testSameNameLyricFileWinsOverEmbeddedLyrics() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-lyrics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioURL = directory.appendingPathComponent("Song.flac")
        let embedded = "[1000,1000](1000,1000,0)Embedded"

        let fromTags = await LocalLyricsImporter.ttmlForImportedAudio(at: audioURL, embeddedLyrics: embedded)
        XCTAssertTrue(fromTags?.contains("Embedded") == true)

        try Data("[00:01.00]From LRC\n[00:03.00]Next".utf8).write(to: directory.appendingPathComponent("Song.lrc"))
        let fromLRC = await LocalLyricsImporter.ttmlForImportedAudio(at: audioURL, embeddedLyrics: embedded)
        XCTAssertTrue(fromLRC?.contains("From LRC") == true)

        try Data("[1000,1000](1000,1000,0)From YRC".utf8).write(to: directory.appendingPathComponent("Song.yrc"))
        let fromYRC = await LocalLyricsImporter.ttmlForImportedAudio(at: audioURL, embeddedLyrics: embedded)
        XCTAssertTrue(fromYRC?.contains("From YRC") == true)
    }

    func testNormalizationStripsLeadingWhitespaceFromWords() {
        let rawWords = [
            ParsedLyrics.Word(text: "  Hello", startMs: 1000, endMs: 1500),
            ParsedLyrics.Word(text: " World", startMs: 1500, endMs: 2000),
            ParsedLyrics.Word(text: " End  ", startMs: 2000, endMs: 2500)
        ]
        let line = ParsedLyrics.Line(words: rawWords, startMs: 1000, endMs: 2500)
        let normalized = ParsedLyrics(lines: [line]).normalized()
        guard let normalizedLine = normalized.lines.first else {
            return XCTFail("Expected normalized line")
        }
        XCTAssertEqual(normalizedLine.words[0].text, "Hello ")
        // The space before a word moves to the previous word so the joined
        // text keeps its original spacing.
        XCTAssertEqual(normalizedLine.words[1].text, "World ")
        XCTAssertEqual(normalizedLine.words[2].text, "End")
        XCTAssertEqual(normalizedLine.words.map(\.text).joined(), "Hello World End")
    }

    func testLRCConverterFiltersIntroTitleAndExtendedCreditsWithoutFalseDuet() async throws {
        let lrc = """
        [00:00.00]Animal Soul - AURORA
        [00:01.00]作词：Aurora Aksnes
        [00:02.00]鼓：陈柏州
        [00:03.00]Programmer：魏百谦
        [00:04.00]Drums : Leon Ndugu Chancler
        [00:05.00]Bass : Louis Johnson
        [00:10.00]I can remember times when it used to be
        [00:15.00]Everything was bright
        """
        let ttml = try await LRCConverterService.shared.convertToTTML(
            lrcContent: lrc,
            stripMetadata: true,
            inferBackgroundVocals: true,
            inferDuetVocals: true
        )
        XCTAssertFalse(ttml.contains("Animal Soul"))
        XCTAssertFalse(ttml.contains("陈柏州"))
        XCTAssertFalse(ttml.contains("魏百谦"))
        XCTAssertFalse(ttml.contains("Leon Ndugu"))
        XCTAssertTrue(ttml.contains("I can remember times when it used to be"))
        XCTAssertFalse(ttml.contains(#"ttm:agent="v2""#))

        // Even when stripMetadata is off, credit labels must never trigger duet role switching
        let unstripped = try await LRCConverterService.shared.convertToTTML(
            lrcContent: lrc,
            stripMetadata: false,
            inferBackgroundVocals: true,
            inferDuetVocals: true
        )
        XCTAssertFalse(unstripped.contains(#"ttm:agent="v2""#))
    }

    func testLRCConverterInfersBackgroundAndDuetFromRoundBracketsWithGuards() async throws {
        let orig = """
        [00:10.00]When [00:10.50]I [00:11.00]feel [00:11.50]lost [00:12.00](taste) [00:12.80]I [00:13.20]feel [00:13.60]empty[00:14.20]
        [00:15.00](Well, I run the office)[00:18.00]
        [00:20.00]青色(涩)的誓言[00:23.00]
        [00:24.00]「誰かを好きになることなんて」[00:27.00]
        [00:28.00](间奏)[00:30.00]
        """
        let trans = """
        [00:10.00]当我感到迷茫 (品味) 我感到空虚
        [00:15.00](嗯，我打理着办公室)
        """
        let ttml = try await LRCConverterService.shared.convertToTTMLWithTranslation(
            origContent: orig,
            transContent: trans,
            inferBackgroundVocals: true,
            inferDuetVocals: true
        )
        XCTAssertTrue(ttml.contains(#"<ttm:agent type="other" xml:id="v2" />"#))
        XCTAssertTrue(ttml.contains(#"<span ttm:role="x-bg"><span begin="00:12.000" end="00:12.800">taste</span></span>"#))
        XCTAssertTrue(ttml.contains(#"ttm:agent="v2""#))
        XCTAssertTrue(ttml.contains("Well, I run the office"))
        // Single CJK character gloss stays in main line
        XCTAssertTrue(ttml.contains("青色"))
        XCTAssertTrue(ttml.contains("涩"))
        // Japanese quotation brackets are not converted to duet
        XCTAssertEqual(occurrences(of: #"ttm:agent="v2""#, in: ttml), 1)
        // Disabled switches keep all lines as v1 with no x-bg
        let plain = try await LRCConverterService.shared.convertToTTML(
            lrcContent: orig,
            inferBackgroundVocals: false,
            inferDuetVocals: false
        )
        XCTAssertFalse(plain.contains(#"ttm:role="x-bg""#))
        XCTAssertFalse(plain.contains(#"ttm:agent="v2""#))
    }

    func testLRCConverterInfersSpeakerRolesForStandaloneAndInlinePrefixes() async throws {
        let lrc = """
        [00:10.00]Jay：
        [00:11.00]假装我们还在一块
        [00:15.00]我真的演不出来
        [00:20.00]aMEI：
        [00:21.00]画面里不需要旁白
        [00:25.00]合：
        [00:26.00]但爱的状态
        [00:30.00]GuestA：第三位歌手
        [00:34.00]GuestB：第四位歌手
        """
        let ttml = try await LRCConverterService.shared.convertToTTML(
            lrcContent: lrc,
            inferBackgroundVocals: true,
            inferDuetVocals: true
        )
        // Standalone headers removed, inline prefixes stripped
        XCTAssertFalse(ttml.contains("Jay："))
        XCTAssertFalse(ttml.contains("aMEI："))
        XCTAssertFalse(ttml.contains("GuestA："))
        XCTAssertFalse(ttml.contains("GuestB："))
        // v1: Jay (2 lines) + 合 (1 line) + GuestA (1 line) = 4 lines
        // v2: aMEI (1 line) + GuestB (1 line) = 2 lines
        XCTAssertEqual(occurrences(of: #"ttm:agent="v1""#, in: ttml), 4)
        XCTAssertEqual(occurrences(of: #"ttm:agent="v2""#, in: ttml), 2)
    }

    // MARK: - Helpers

    private func assertConversionFails(
        _ text: String,
        with expected: LyricsConversionError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let ttml = try await LyricsTTMLConverter.ttml(from: text)
            XCTFail("Expected \(expected), got \(ttml)", file: file, line: line)
        } catch let error as LyricsConversionError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }
}
