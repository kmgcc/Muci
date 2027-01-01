import Foundation
import MelismaFormats
import MelismaModel
import MelismaTTML
@testable import kmgccc_player
@testable import MuciLyrics
@testable import MuciModels
@testable import MuciPlayer
import PluginKit
import XCTest

/// Lyric conversion through `LyricsTTMLConverter`: what each source keeps,
/// drops and rejects, and the import-time lookup order.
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

    // MARK: - Word-timed formats

    func testYRCKeepsWordsAndBackgroundParentheses() async throws {
        let lines = try await convertedGroups(
            #"{"t":0,"c":[{"tx":"作词: "}]}"# + "\n"
                + "[1000,1000](1000,500,0)Hello(1500,500,0)World\r\n"
                + "[3000,1000](3000,500,0)(Ooh (3500,500,0)yeah)"
        )
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].main.words.map(\.text), ["Hello", "World"])
        XCTAssertEqual(lines[0].main.words[1].range, LyricRange(start: 1.5, end: 2))
        XCTAssertEqual(lines[0].background?.text, "Ooh yeah")
    }

    func testQRCReadsPlainTextAndXMLContainer() async throws {
        let plain = try await convertedGroups("[190871,1984]For (190871,361)the (191232,172)first(191404,376)")
        XCTAssertEqual(plain.first?.main.text, "For the first")
        XCTAssertEqual(plain.first?.main.words.last?.range.end, 191.780)

        let wrapped = try await convertedGroups(
            #"<?xml version="1.0"?><QrcInfos><LyricInfo LyricCount="1">"#
                + #"<Lyric_1 LyricType="1" LyricContent="[ti:Song]&#10;[0,500]Rock &amp; roll(0,500)"/>"#
                + "</LyricInfo></QrcInfos>"
        )
        XCTAssertEqual(wrapped.map(\.main.text), ["Rock & roll"])
    }

    func testLYSPropertiesMarkBackgroundAndDuet() async throws {
        let lines = try await convertedGroups(
            "no prop\n[4]Hello(1000,500) World(1500,500)\n[8](Echo(1200,300))\n[5]Reply(3000,500)\n[0]Bad(a,b)"
        )
        XCTAssertEqual(lines.map(\.main.text), ["Hello World", "Reply"])
        XCTAssertEqual(lines.map(\.main.isDuet), [false, true])
        XCTAssertEqual(lines[0].background?.text, "Echo")
    }

    func testLQEAttachesTranslationAndPronunciation() async throws {
        let lines = try await convertedGroups(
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
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].main.translations.map(\.text), ["不生亦不灭"])
        XCTAssertTrue(lines[0].main.romanizations.isEmpty)
        XCTAssertEqual(lines[1].main.romanizations.map(\.text), ["ro"])
    }

    /// A last word held into the next line keeps its stated length.
    func testWordTimedFormatsKeepNotesHeldIntoTheNextLine() async throws {
        for text in [
            "[1000,3000](1000,500,0)Hold (1500,2500,0)on\n[2000,1000](2000,1000,0)Next",
            "[1000,3000]Hold (1000,500)on(1500,2500)\n[2000,1000]Next(2000,1000)",
            "[4]Hold (1000,500)on(1500,2500)\n[4]Next(2000,1000)",
            "[00:01.000]<00:01.000>Hold <00:01.500>on<00:04.000>\n[00:02.000]<00:02.000>Next<00:03.000>",
        ] {
            let lines = try await convertedGroups(text)
            XCTAssertEqual(lines.first?.main.words.last?.range.end, 4, text)
            XCTAssertEqual(lines.first?.main.range.end, 4, text)
        }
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

    func testPairedTimestampsBecomeTranslation() async throws {
        let lines = try await convertedGroups(
            "[offset:200]\n[00:01.00]Hello\n[00:01.00]你好\n[00:04.00]World\n[00:04.00]世界\n[00:08.00]Outro"
        )
        XCTAssertEqual(lines.map(\.main.text), ["Hello", "World", "Outro"])
        XCTAssertEqual(lines.map { $0.main.translations.first?.text }, ["你好", "世界", nil])
        XCTAssertEqual(lines.first?.main.range.start, 0.8)
    }

    func testOccasionalSharedTimestampIsNotATranslation() async throws {
        let lines = try await convertedGroups("[00:01.00]A\n[00:01.00]B\n[00:02.00]C\n[00:03.00]D\n[00:04.00]E")
        XCTAssertEqual(lines.map(\.main.text), ["A", "B", "C", "D", "E"])
        XCTAssertTrue(lines.allSatisfy(\.main.translations.isEmpty))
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
        let translations = try TTMLDecoder().decode(ttml).groups.flatMap(\.main.translations)
        XCTAssertEqual(translations.map(\.text), ["你好世界", "第二行"])
        XCTAssertEqual(Set(translations.map(\.language)), ["zh-CN"])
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
        XCTAssertEqual(try TTMLDecoder().decode(ttml).groups.first?.main.range.start, 1.5)
    }

    func testWordTimedFormatWritesBackgroundAndDuet() async throws {
        let yrc = try await LyricsTTMLConverter.ttml(
            from: "[1000,1000](1000,500,0)Hello (1500,500,0)world\n[1200,800](1200,400,0)(Ooh (1600,400,0)yeah)"
        )
        XCTAssertTrue(LyricsFormatSupport.validateTTML(yrc).isValid)
        XCTAssertEqual(occurrences(of: "<p ", in: yrc), 1)
        XCTAssertTrue(yrc.contains(#"<p begin="00:01.000" end="00:02.000" ttm:agent="v1" itunes:key="L1">"#), yrc)
        XCTAssertTrue(yrc.contains(#"<span begin="00:01.200" end="00:01.600">Ooh </span>"#), yrc)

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

    // MARK: - Online lyrics

    private static let inferring = LyricsConversionOptions(
        inferBackgroundVocals: true, inferDuetVocals: true, applyOffsetTag: false
    )

    func testLRCFiltersIntroTitleAndExtendedCreditsWithoutFalseDuet() async throws {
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
        let ttml = try await LyricsTTMLConverter.ttml(from: lrc, options: Self.inferring)
        XCTAssertFalse(ttml.contains("Animal Soul"))
        XCTAssertFalse(ttml.contains("陈柏州"))
        XCTAssertFalse(ttml.contains("魏百谦"))
        XCTAssertFalse(ttml.contains("Leon Ndugu"))
        XCTAssertTrue(ttml.contains("I can remember times when it used to be"))
        XCTAssertFalse(ttml.contains(#"ttm:agent="v2""#))

        // Even when stripMetadata is off, credit labels must never trigger duet role switching
        var keepingCredits = Self.inferring
        keepingCredits.stripMetadata = false
        let unstripped = try await LyricsTTMLConverter.ttml(from: lrc, options: keepingCredits)
        XCTAssertFalse(unstripped.contains(#"ttm:agent="v2""#))
    }

    func testLRCInfersBackgroundAndDuetFromRoundBracketsWithGuards() async throws {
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
        let ttml = try await LyricsTTMLConverter.ttml(from: orig, translation: trans, options: Self.inferring)
        XCTAssertTrue(ttml.contains(#"<ttm:agent type="other" xml:id="v2"/>"#))
        XCTAssertTrue(ttml.contains(#"<span begin="00:12.000" end="00:12.800">taste</span></span>"#), ttml)
        XCTAssertTrue(ttml.contains(#"ttm:agent="v2""#))
        XCTAssertTrue(ttml.contains("Well, I run the office"))
        // Single CJK character gloss stays in main line
        XCTAssertTrue(ttml.contains("青色"))
        XCTAssertTrue(ttml.contains("涩"))
        // Japanese quotation brackets are not converted to duet
        XCTAssertEqual(occurrences(of: #"ttm:agent="v2""#, in: ttml), 1)
        // Disabled switches keep all lines as v1 with no x-bg
        let plain = try await LyricsTTMLConverter.ttml(from: orig)
        XCTAssertFalse(plain.contains(#"ttm:role="x-bg""#))
        XCTAssertFalse(plain.contains(#"ttm:agent="v2""#))
    }

    func testLRCInfersSpeakerRolesForStandaloneAndInlinePrefixes() async throws {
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
        let ttml = try await LyricsTTMLConverter.ttml(from: lrc, options: Self.inferring)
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

    func testMaskedWordsAndNearbyTranslationsAreKept() async throws {
        let masked = """
        [00:32.330]But [00:32.480]if [00:32.600]I [00:32.750]could [00:32.930]ask [00:33.320]you [00:33.440]one [00:33.890]thing[00:34.580], [00:34.580]one [00:35.720]thing[00:36.710]?[00:36.710]
        [00:36.710]"[00:37.100]Why [00:37.280]can't [00:37.580]we [00:37.760]*[00:37.830]*[00:37.900]*[00:37.970]*[00:38.040]*[00:38.110]*[00:38.180]* [00:38.300]get [00:38.630]along[00:40.220]?[00:40.220]"[00:40.250]
        [00:40.640]Forget [00:41.360]everything [00:41.990]we [00:42.230]did [00:42.500]wrong[00:43.880]
        """
        let maskedTranslation = """
        [00:32.180]但我能否请求你一件事 就一件事
        [00:36.930]为什么我们不能融洽相处？
        [00:40.350]忘记我们做过的一切错事
        """
        let maskedLines = try await onlineGroups(masked, translation: maskedTranslation)
        XCTAssertEqual(maskedLines.count, 3)
        XCTAssertTrue(maskedLines[1].main.text.contains("******* get along"))
        XCTAssertEqual(maskedLines[1].main.translations.first?.text, "为什么我们不能融洽相处？")

        let nearby = """
        [00:15.598]I'll [00:15.798]say [00:15.973]the [00:16.165]wrong [00:16.357]thing[00:16.759]
        [00:18.805]My [00:19.021]apartment's [00:19.403]been [00:19.714]shaking[00:20.378]
        [00:21.029]From [00:21.237]the [00:21.413]weight [00:21.589]of [00:21.782]a [00:21.957]heart [00:22.245]that's [00:22.453]breaking[00:23.060]
        """
        let nearbyTranslation = """
        [00:15.590]我怕说错什么话
        [00:18.800]感觉整个房间都在摇晃
        [00:21.020]因为心里承受了太多压力 几乎要崩溃
        """
        let nearbyLines = try await onlineGroups(nearby, translation: nearbyTranslation)
        XCTAssertEqual(nearbyLines[1].main.text, "My apartment's been shaking")
        XCTAssertEqual(nearbyLines[1].main.translations.first?.text, "感觉整个房间都在摇晃")
    }

    func testTranslationsAheadOfAnInterludeStillMatch() async throws {
        let original = """
        [01:26.700]Rush [01:27.990]over[01:28.650], [01:28.650]rush [01:29.820]over [01:30.240]me[01:31.530]
        [01:31.560]Cause [01:32.160]I [01:32.520]will [01:32.970]miss [01:33.480]you[01:35.400]
        [01:38.790]Cause [01:39.570]I [01:39.930]will [01:40.350]miss [01:40.830]you[01:42.690]
        [02:03.450]Hold [02:04.560]on[02:05.880]
        [02:08.280]Cause [02:09.150]I [02:09.840]will [02:09.930]miss [02:10.410]you[02:14.610]
        """
        let translation = """
        [01:26.572]就请奔向我吧 奔我而来
        [01:32.071]因为我会对你思念成疾
        [01:39.316]因为我难以将你忘怀
        [01:57.821]坚守此刻
        [02:01.071]因为我会对你深深思念
        """
        let lines = try await onlineGroups(original, translation: translation)
        XCTAssertEqual(lines.suffix(2).map { $0.main.translations.first?.text }, ["坚守此刻", "因为我会对你深深思念"])
    }

    func testWordTimedCreditsAreStripped() async throws {
        let original = """
        [ti:天空天空]
        [ar:刘思鉴]
        [00:00.000]天[00:01.322]空[00:01.825]天[00:01.862]空 [00:01.885]- [00:01.920]刘[00:01.943]思[00:01.991]鉴[00:02.026]
        [00:02.030]词 [00:02.054]Lyrics：[00:02.089]刘[00:02.112]思[00:02.152]鉴[00:02.187]
        [00:02.191]曲 [00:02.215]Composer：[00:02.262]刘[00:02.275]思[00:02.322]鉴[00:02.345]
        [00:02.774]钢[00:02.821]弦[00:02.845]吉[00:02.881]他 [00:02.904]Steel [00:02.939]Guitar：[00:02.986]John [00:02.998]Liu[00:03.046]
        [00:13.862]天[00:14.163]空[00:14.591]天[00:15.032]空[00:15.325]你[00:15.619]在[00:15.938]哪[00:16.619]
        """
        let lines = try await onlineGroups(original)
        XCTAssertEqual(lines.map(\.main.text), ["天空天空你在哪"])
    }

    func testHyphenatedIntroAdlibsDoNotShiftTranslations() async throws {
        let original = """
        [00:02.190]Noo[00:02.310]-[00:02.340]nah[00:02.670]-[00:02.730]nah[00:04.740]
        [00:06.360]Yeah[00:07.260]-[00:07.320]yeah[00:08.850]
        [00:08.850]Noo[00:10.470]-[00:10.560]nah[00:12.720]-[00:12.810]nah[00:13.200]
        [00:14.130]Yeah[00:15.780]
        [00:15.810]My [00:16.080]mama [00:16.500]called[00:17.760], [00:17.760]seen [00:18.180]you [00:18.330]on [00:18.480]TV[00:19.440], [00:19.440]son[00:19.740]
        [00:19.740]Said [00:20.070]*[00:20.070]*[00:20.070]*[00:20.070]*[00:20.070]*[00:20.070]*[00:20.070]*[00:20.070]t [00:20.220]done [00:20.460]changed [00:22.080]ever [00:22.290]since [00:22.740]we [00:22.920]was [00:23.520]on[00:23.730]
        [00:23.730]I [00:23.880]dreamed [00:24.270]it [00:24.480]all [00:25.920]ever [00:26.220]since [00:26.670]I [00:26.850]was [00:27.360]young[00:27.600]
        """
        let translation = """
        [00:02.560]孬 呐呐
        [00:06.750]耶耶
        [00:10.400]孬 呐呐
        [00:14.550]耶
        [00:16.260]老妈来电话说在电视上看见你了儿子
        [00:20.110]她说在电视上看见你们觉得你们变了许多
        [00:24.010]我小时候就梦想着这一切
        """
        let lines = try await onlineGroups(original, translation: translation)
        XCTAssertEqual(lines.map { $0.main.translations.first?.text }, [
            "孬 呐呐", "耶耶", "孬 呐呐", "耶",
            "老妈来电话说在电视上看见你了儿子", "她说在电视上看见你们觉得你们变了许多", "我小时候就梦想着这一切",
        ])
    }

    func testSingleWordLinesSweepOnlyInWordTimedSongs() async throws {
        let wordTimed = try await onlineGroups(
            "[00:01.00]Say [00:01.50]it (yeah)[00:02.00]\n[00:03.00]Yeah[00:04.00]\n[00:05.00]Stay",
            options: .init(inferBackgroundVocals: true, applyOffsetTag: false)
        )
        XCTAssertEqual(wordTimed.map(\.main.isWordTimed), [true, true, false])
        XCTAssertEqual(wordTimed[0].background?.isWordTimed, true)

        let lineTimed = try await onlineGroups("[00:01.00]Say it[00:02.00]\n[00:03.00]Yeah[00:04.00]")
        XCTAssertEqual(lineTimed.map(\.main.isWordTimed), [false, false])
    }

    func testInterludeEndsTheLineOnlyWhenTimingIsFixed() async throws {
        let lrc = """
        [00:35.08]没想过 这么累人
        [00:38.62]想的不一样就被定罪了
        [01:19.44]阖上眼我就是 自由灵魂
        [01:40.85]没想过 这么累人
        """
        let fixed = try await onlineGroups(lrc)
        XCTAssertEqual(fixed[2].main.range.start, 79.44)
        XCTAssertLessThan(try XCTUnwrap(fixed[2].main.range.end), 90)
        let original = try await onlineGroups(lrc, options: .init(fixTimingIssues: false, applyOffsetTag: false))
        XCTAssertEqual(original[2].main.range.end, 100.85)
    }

    func testOnlineOffsetTagIsNotAppliedAgain() async throws {
        let lines = try await onlineGroups("[offset:500]\n[00:02.00]Hello\n[00:05.00]World", translation: "[offset:500]\n[00:02.00]你好")
        XCTAssertEqual(lines.first?.main.range.start, 2)
        XCTAssertEqual(lines.first?.main.translations.first?.text, "你好")
    }

    func testUnreadableTranslationDoesNotCostTheLyrics() async throws {
        for translation in ["", "没有时间轴的译文"] {
            let lines = try await onlineGroups("[00:01.00]Hello\n[00:03.00]World", translation: translation)
            XCTAssertEqual(lines.map(\.main.text), ["Hello", "World"])
        }
    }

    func testInstrumentalPlaceholderAndCreditsOnlyAreRejected() async {
        await assertConversionFails("[00:00.00]作曲：甲\n[00:05.00]纯音乐，请欣赏", with: .instrumentalPlaceholder)
        await assertConversionFails("[00:00.00]作词：甲\n[00:01.00]作曲：乙", with: .noLyricLines)
    }

    // MARK: - Helpers

    private func convertedGroups(_ text: String) async throws -> [LyricGroup] {
        try TTMLDecoder().decode(try await LyricsTTMLConverter.ttml(from: text)).groups
    }

    // MARK: - Music servers

    func testServerLyricsKeepWordsBackgroundAndSecondSinger() async throws {
        var first = SourceLyrics.Line(start: 1000, text: "Hello world")
        first.end = 3000
        first.words = [.init(start: 1000, end: 1400, text: "Hello "), .init(start: 1500, end: 2000, text: "world")]
        first.background = [.init(start: 2000, end: 2300, text: "(ah "), .init(start: 2300, end: 2900, text: "ah)")]
        var other = SourceLyrics.Line(start: 5000, text: "you too")
        other.words = [.init(start: 5000, end: nil, text: "you "), .init(start: 5500, end: nil, text: "too")]
        other.isOtherSinger = true
        let lyrics = SourceLyrics(lines: [first, .init(start: 3000, text: "plain line"), other])

        let found = try await lyrics.ttml()
        let groups = try TTMLDecoder().decode(try XCTUnwrap(found)).groups
        XCTAssertEqual(groups.map { $0.main.text.trimmingCharacters(in: .whitespaces) }, ["Hello world", "plain line", "you too"])
        XCTAssertEqual(groups.map(\.main.hasEffectiveWordTiming), [true, false, true])
        XCTAssertEqual(groups[0].main.words.filter { !$0.text.allSatisfy(\.isWhitespace) }.map(\.range.start), [1, 1.5])
        XCTAssertEqual(groups[0].background?.hasEffectiveWordTiming, true)
        XCTAssertEqual(groups.map(\.main.isDuet), [false, false, true])
        XCTAssertEqual(groups[2].main.words.first?.range.end, 5.5)
    }

    func testServerLyricsWithLineTimesOnlyStayLineTimed() async throws {
        let found = try await SourceLyrics(lines: [.init(start: 1000, text: "Hello"), .init(start: 2000, text: "World")]).ttml()
        let groups = try TTMLDecoder().decode(try XCTUnwrap(found)).groups
        XCTAssertEqual(groups.map(\.main.text), ["Hello", "World"])
        XCTAssertFalse(groups.contains { $0.main.hasEffectiveWordTiming })
        let untimed = try await SourceLyrics(lines: [.init(start: nil, text: "Hello")]).ttml()
        XCTAssertNil(untimed)
    }

    private func onlineGroups(
        _ text: String,
        translation: String? = nil,
        options: LyricsConversionOptions = .init(applyOffsetTag: false)
    ) async throws -> [LyricGroup] {
        let ttml = try await LyricsTTMLConverter.ttml(from: text, translation: translation, options: options)
        return try TTMLDecoder().decode(ttml).groups
    }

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
