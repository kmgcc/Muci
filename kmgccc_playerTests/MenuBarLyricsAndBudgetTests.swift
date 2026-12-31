//
//  MenuBarLyricsAndBudgetTests.swift
//  kmgccc_playerTests
//
//  Unit tests for single-line menu bar lyric scheduling, duet overlap filtering,
//  smart lookahead horizontal scroll planning, emphasis envelope bounds,
//  wordmark vector geometry, and menu bar width budgets.
//

import CoreGraphics
import MelismaKit
import MelismaModel
import XCTest
@testable import kmgccc_player
@testable import MuciMenuBar
@testable import MuciModels

final class MenuBarLyricsAndBudgetTests: XCTestCase {

    // MARK: - Single-Line Scheduler & Duet Overlap Filtering

    func testSchedulerOmitsBackgroundVocals() {
        let mainLine = LyricLine(
            range: LyricRange(start: 1.0, end: 5.0),
            words: [
                LyricWord(text: "Hello ", range: LyricRange(start: 1.0, end: 2.5)),
                LyricWord(text: "world", range: LyricRange(start: 2.5, end: 5.0)),
            ],
            isWordTimed: true
        )
        let bgLine = LyricLine(
            range: LyricRange(start: 2.0, end: 4.0),
            text: "(ooh yeah)",
            isBackground: true
        )
        let doc = LyricsDocument(groups: [LyricGroup(main: mainLine, background: bgLine)])
        let cues = LyricsCueSheet(document: doc)

        let resolved = MenuBarLyricScheduler.resolveLine(in: cues, at: 3.0)
        XCTAssertEqual(resolved?.plainText, "Hello world")
        XCTAssertTrue(resolved?.isWordTimed == true)
    }

    func testSchedulerSkipsBriefNestedDuetInterjection() {
        let primary = LyricLine(
            range: LyricRange(start: 1.0, end: 6.0),
            words: [
                LyricWord(text: "Hold ", range: LyricRange(start: 1.0, end: 3.0)),
                LyricWord(text: "on", range: LyricRange(start: 3.0, end: 6.0)),
            ],
            isWordTimed: true
        )
        // Brief overlapping duet interjection completely nested inside the primary line.
        let briefDuet = LyricLine(
            range: LyricRange(start: 2.2, end: 3.1),
            text: "yeah",
            isDuet: true
        )
        let doc = LyricsDocument(groups: [
            LyricGroup(main: primary),
            LyricGroup(main: briefDuet),
        ])
        let cues = LyricsCueSheet(document: doc)

        let atStart = MenuBarLyricScheduler.resolveLine(in: cues, at: 1.5)
        XCTAssertEqual(atStart?.groupIndex, 0)

        let duringInterjection = MenuBarLyricScheduler.resolveLine(
            in: cues,
            at: 2.6,
            previousIndex: atStart?.groupIndex
        )
        XCTAssertEqual(duringInterjection?.groupIndex, 0)
        XCTAssertEqual(duringInterjection?.plainText, "Hold on")
    }

    func testSchedulerTransitionsToSubstantialOverlappingDuetWhenTimeAllows() {
        let first = LyricLine(
            range: LyricRange(start: 1.0, end: 5.0),
            words: [
                LyricWord(text: "First ", range: LyricRange(start: 1.0, end: 3.0)),
                LyricWord(text: "line", range: LyricRange(start: 3.0, end: 5.0)),
            ],
            isWordTimed: true
        )
        let duet = LyricLine(
            range: LyricRange(start: 3.5, end: 8.5),
            words: [
                LyricWord(text: "Second ", range: LyricRange(start: 3.5, end: 6.0)),
                LyricWord(text: "voice", range: LyricRange(start: 6.0, end: 8.5)),
            ],
            isWordTimed: true,
            isDuet: true
        )
        let doc = LyricsDocument(groups: [
            LyricGroup(main: first),
            LyricGroup(main: duet),
        ])
        let cues = LyricsCueSheet(document: doc)

        // Early in first line: stays on first line.
        let early = MenuBarLyricScheduler.resolveLine(in: cues, at: 2.0)
        XCTAssertEqual(early?.groupIndex, 0)

        // Late overlap (>72% through first line, substantial duet tail): yields smoothly to duet.
        let lateOverlap = MenuBarLyricScheduler.resolveLine(in: cues, at: 4.3, previousIndex: 0)
        XCTAssertEqual(lateOverlap?.groupIndex, 1)
        XCTAssertEqual(lateOverlap?.plainText, "Second voice")
    }

    func testEmptyCueSheetReportsNoDisplayableLyrics() {
        let empty = LyricsCueSheet(document: LyricsDocument(groups: []))
        XCTAssertFalse(MenuBarLyricScheduler.hasDisplayableLyrics(in: empty))
        XCTAssertNil(MenuBarLyricScheduler.resolveLine(in: empty, at: 2.0))
    }

    // MARK: - Smart Horizontal Scroll Planner

    func testShortLineDoesNotScrollOrShowEdgeFades() {
        let spans = [
            MenuBarWordSpan(minX: 0, maxX: 50, startTime: 0, endTime: 1),
            MenuBarWordSpan(minX: 50, maxX: 110, startTime: 1, endTime: 2),
        ]
        let plan = MenuBarSmartScrollPlanner.plan(
            spans: spans,
            totalWidth: 110,
            viewportWidth: 180,
            currentTime: 1.5,
            isWordTimed: true
        )
        XCTAssertEqual(plan.targetOffset, 0)
        XCTAssertEqual(plan.leadingFade, 0)
        XCTAssertEqual(plan.trailingFade, 0)
        XCTAssertFalse(plan.usesFallbackMarquee)
    }

    func testLongWordTimedLineScrollsEarlyWithLookahead() {
        let spans = [
            MenuBarWordSpan(minX: 0, maxX: 100, startTime: 0, endTime: 2),
            MenuBarWordSpan(minX: 100, maxX: 220, startTime: 2, endTime: 4),
            MenuBarWordSpan(minX: 220, maxX: 360, startTime: 4, endTime: 6),
        ]
        let viewport = 160.0
        // At t = 2.0, sungX = 100 (> 36% of 160 = 57.6), so scroll already began ahead of the edge.
        let midPlan = MenuBarSmartScrollPlanner.plan(
            spans: spans,
            totalWidth: 360,
            viewportWidth: viewport,
            currentTime: 2.0,
            isWordTimed: true
        )
        XCTAssertFalse(midPlan.usesFallbackMarquee)
        XCTAssertGreaterThan(midPlan.targetOffset, 30)
        XCTAssertLessThan(midPlan.targetOffset, 200)
        XCTAssertGreaterThan(midPlan.leadingFade, 0)
        XCTAssertGreaterThan(midPlan.trailingFade, 0)

        // At end of line, scroll clamps to maxScroll and trailing fade vanishes.
        let endPlan = MenuBarSmartScrollPlanner.plan(
            spans: spans,
            totalWidth: 360,
            viewportWidth: viewport,
            currentTime: 6.0,
            isWordTimed: true
        )
        XCTAssertEqual(endPlan.targetOffset, 200, accuracy: 0.01)
        XCTAssertEqual(endPlan.trailingFade, 0, accuracy: 0.01)
    }

    func testLongLineTimedLyricFallsBackToMarquee() {
        let spans = [
            MenuBarWordSpan(minX: 0, maxX: 320, startTime: 0, endTime: 4),
        ]
        let plan = MenuBarSmartScrollPlanner.plan(
            spans: spans,
            totalWidth: 320,
            viewportWidth: 160,
            currentTime: 1.0,
            isWordTimed: false
        )
        XCTAssertTrue(plan.usesFallbackMarquee)
    }

    func testContinuousSungXDoesNotStallOnOverlappingOrMalformedSpans() {
        let spans = [
            MenuBarWordSpan(minX: 0, maxX: 40, startTime: 1.0, endTime: 1.5),
            // Zero-duration whitespace span should be skipped without trapping sweep.
            MenuBarWordSpan(minX: 40, maxX: 46, startTime: 1.5, endTime: 1.5),
            MenuBarWordSpan(minX: 46, maxX: 110, startTime: 1.5, endTime: 2.2),
            MenuBarWordSpan(minX: 110, maxX: 260, startTime: 2.2, endTime: 3.4),
        ]
        let mid = MenuBarSmartScrollPlanner.continuousSungX(in: spans, at: 2.8)
        XCTAssertEqual(mid, 185, accuracy: 0.5)
        let end = MenuBarSmartScrollPlanner.continuousSungX(in: spans, at: 3.5)
        XCTAssertEqual(end, 260, accuracy: 0.1)
    }

    // MARK: - Emphasis, Width Budget & Wordmark Geometry

    func testEmphasisEnvelopeRejectsShortWordsAndBoundsLongWords() {
        XCTAssertNil(MenuBarEmphasisEnvelope.makeIfEligible(wordText: "hi", start: 0, duration: 0.4, isLast: false))
        XCTAssertNil(MenuBarEmphasisEnvelope.makeIfEligible(wordText: "   ", start: 0, duration: 2.0, isLast: false))

        let env = MenuBarEmphasisEnvelope.makeIfEligible(wordText: "shine", start: 1.0, duration: 2.0, isLast: true)
        XCTAssertNotNil(env)
        let peak = env!.sample(at: 2.1, fontSize: 12.5)
        XCTAssertGreaterThan(peak.scale, 1.0)
        XCTAssertLessThanOrEqual(peak.scale, 1.08)
        XCTAssertGreaterThan(peak.glowOpacity, 0)
        XCTAssertLessThanOrEqual(peak.glowRadius, 4.2)
    }

    func testMenuBarWidthBudgetRespectsNotchAndConfiguredMax() {
        let wide = MenuBarWidthBudget.effectiveMaxWidth(configuredMaxWidth: 220, screenWidth: 2560, hasNotch: false)
        XCTAssertEqual(wide, 220)

        let compactNotch = MenuBarWidthBudget.effectiveMaxWidth(configuredMaxWidth: 320, screenWidth: 1280, hasNotch: true)
        XCTAssertLessThan(compactNotch, 320)
        XCTAssertGreaterThan(compactNotch, 150)
    }

    // MARK: - Slot Motion

    /// Runs `motion` at 60 fps until it settles and returns every sampled extent and commit.
    private func runSlotMotion(
        _ motion: inout MenuBarSlotMotion,
        from start: TimeInterval
    ) -> (extents: [Double], commits: [Double], end: TimeInterval) {
        var extents: [Double] = []
        var commits: [Double] = []
        var time = start
        while motion.isMoving, time < start + 4 {
            time += 1.0 / 60
            if let length = motion.advance(to: time) { commits.append(length) }
            extents.append(motion.extent)
        }
        return (extents, commits, time)
    }

    func testSlotMotionShrinksContinuouslyAndSettlesExactly() {
        var motion = MenuBarSlotMotion(length: 200)
        motion.retarget(to: 110, at: 10)
        let run = runSlotMotion(&motion, from: 10)

        XCTAssertFalse(motion.isMoving)
        XCTAssertEqual(motion.extent, 110)
        XCTAssertEqual(motion.committedLength, 110)
        XCTAssertLessThan(run.end - 10, 1.4)
        // The capsule closes behind the slot: never narrower than its final width by more
        // than the system spring's own overshoot, and never moving in visible jumps.
        XCTAssertGreaterThan(run.extents.min() ?? 0, 108)
        for (previous, next) in zip([200] + run.extents, run.extents) {
            XCTAssertLessThan(abs(next - previous), 9)
        }
        // Each commit makes AppKit re-snapshot the item, so a transition makes exactly one.
        XCTAssertEqual(run.commits, [110])
    }

    func testSlotMotionKeepsMovingSmoothlyWhenInterrupted() {
        var motion = MenuBarSlotMotion(length: 100)
        motion.retarget(to: 220, at: 0)
        var time = 0.0
        while time < 0.2 {
            time += 1.0 / 60
            _ = motion.advance(to: time)
        }
        let interrupted = motion.extent
        motion.retarget(to: 120, at: time)
        XCTAssertEqual(motion.extent, interrupted)

        let run = runSlotMotion(&motion, from: time)
        XCTAssertEqual(motion.extent, 120)
        for (previous, next) in zip([interrupted] + run.extents, run.extents) {
            XCTAssertLessThan(abs(next - previous), 12)
        }
    }

    // MARK: - Identifier & Content Settings

    @MainActor
    func testHiddenIdentifierAndIdentifierOnlyNeverCombine() {
        let defaults = UserDefaults.standard
        let keys = [
            "menuBarIconStyle", "menuBarLastVisibleIconStyle",
            "menuBarDisplayMode", "menuBarLastTextDisplayMode",
        ]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { zip(keys, saved).forEach { defaults.set($1, forKey: $0) } }

        let settings = AppSettings.shared
        settings.menuBarIconStyle = .spectrum
        settings.menuBarDisplayMode = .songTitle

        settings.menuBarDisplayMode = .iconOnly
        settings.menuBarIconStyle = .hidden
        XCTAssertEqual(settings.menuBarDisplayMode, .songTitle)

        settings.menuBarDisplayMode = .iconOnly
        XCTAssertEqual(settings.menuBarIconStyle, .spectrum)
        XCTAssertEqual(settings.menuBarDisplayMode, .iconOnly)
    }

    func testWordmarkGeometryMatchesBoutiqueDotCount() {
        XCTAssertEqual(MuciMenuBarWordmarkGeometry.dots.count, 17)
        XCTAssertEqual(MuciMenuBarWordmarkGeometry.viewBoxWidth, 1562)
        XCTAssertEqual(MuciMenuBarWordmarkGeometry.viewBoxHeight, 832)
        let ledOrder = MuciMenuBarWordmarkGeometry.ledGroups.flatMap { $0 }
        XCTAssertEqual(ledOrder.sorted(), Array(0..<17))
        // First dot in stroke order is M bottom-left (89, 743); last dot is u right-stem top (1473, 307).
        let first = MuciMenuBarWordmarkGeometry.dots[ledOrder.first!]
        let last = MuciMenuBarWordmarkGeometry.dots[ledOrder.last!]
        XCTAssertEqual(first.cx, 89)
        XCTAssertEqual(first.cy, 743)
        XCTAssertEqual(last.cx, 1473)
        XCTAssertEqual(last.cy, 307)
        let path = MuciMenuBarWordmarkGeometry.buildPath(in: CGRect(x: 0, y: 0, width: 20, height: 10.65))
        XCTAssertFalse(path.isEmpty)
        XCTAssertFalse(MuciNymphaeaMarkGeometry.buildLeafPath().isEmpty)
    }

    func testSpectrumCoverColorsKeepADistanceFromTheBackground() {
        let steps = stride(from: CGFloat(0), through: 1, by: 0.05)
        let onDark = steps.map { MenuBarSpectrumArtwork.readableLightness($0, onDark: true) }
        let onLight = steps.map { MenuBarSpectrumArtwork.readableLightness($0, onDark: false) }
        XCTAssertGreaterThanOrEqual(onDark.min()!, 0.50)
        XCTAssertLessThanOrEqual(onLight.max()!, 0.76 + 0.0001)
        XCTAssertEqual(onDark, onDark.sorted())
        XCTAssertEqual(onLight, onLight.sorted())
    }

    func testBreathMovesOneStepAtATimeAndRepeats() {
        let steps = MenuBarDotLight.breath.map(\.step)
        XCTAssertEqual(steps, [4, 3, 2, 1, 0, 1, 2, 3])
        XCTAssertEqual(MenuBarDotLight.breath.map(\.duration).reduce(0, +), 4, accuracy: 0.001)
        XCTAssertTrue(MenuBarDotLight.breath.allSatisfy { $0.duration > 0.1 })
    }

    @MainActor
    func testMenuBarDefaults() {
        let defaults = UserDefaults.standard
        let keys = [
            "menuBarIconStyle", "menuBarWordmarkColorMode",
            "menuBarCapsuleBackgroundEnabled", "menuBarFixedWidthEnabled",
            "menuBarNymphaeaDotEffect",
            "menuBarWordmarkAudioReactiveEnabled", "menuBarSpectrumAudioReactiveEnabled",
        ]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { zip(keys, saved).forEach { defaults.set($1, forKey: $0) } }
        keys.forEach(defaults.removeObject(forKey:))

        let settings = AppSettings.shared
        XCTAssertEqual(settings.menuBarIconStyle, .wordmark)
        XCTAssertTrue(settings.menuBarWordmarkAudioReactiveEnabled)
        XCTAssertTrue(settings.menuBarSpectrumAudioReactiveEnabled)
        XCTAssertEqual(settings.menuBarWordmarkColorMode, .dualTone)
        XCTAssertTrue(settings.menuBarCapsuleBackgroundEnabled)
        XCTAssertFalse(settings.menuBarFixedWidthEnabled)
        XCTAssertEqual(settings.menuBarNymphaeaDotEffect, .breathing)
    }

    func testBeatLightUsesSeveralStepsAndNeverFlickers() {
        for loudness: Float in [0.35, 1] {
            var light = MenuBarBeatLight()
            var steps: Set<Int> = []
            var changes = 0
            for frame in 0..<1200 {
                // A beat every half second at 60 updates per second.
                let pulse = 0.35 + 0.65 * exp(-Float(frame % 30) / 9)
                let before = light.step
                light.update(levels: [pulse, pulse, pulse, 0, 0, 0].map { $0 * loudness }, dt: 1 / 60)
                if frame >= 600 {
                    steps.insert(light.step)
                    if light.step != before { changes += 1 }
                }
            }
            XCTAssertGreaterThanOrEqual(steps.count, 3)
            // Twenty beats, each up and down through the steps at most once.
            XCTAssertLessThanOrEqual(changes, 20 * 2 * MenuBarDotLight.opacities.count)
        }

        var silent = MenuBarBeatLight()
        for _ in 0..<600 { silent.update(levels: [0, 0, 0, 0, 0, 0], dt: 1 / 60) }
        XCTAssertEqual(silent.step, 0)
    }

    func testWordmarkMeterSweepsWithoutJumping() {
        typealias Mark = MuciMenuBarWordmarkGeometry
        let groups = Mark.ledGroups.indices
        XCTAssertTrue(groups.allSatisfy { Mark.ledBrightness(group: $0, level: 0) == 0 })
        XCTAssertTrue(groups.allSatisfy { Mark.ledBrightness(group: $0, level: 1) == 1 })

        // The M (dots 0...10) is complete before the u gets ahead of it.
        let lastOfM = Mark.ledGroups.lastIndex { $0.contains { $0 <= 10 } }
        let firstOfU = Mark.ledGroups.firstIndex { $0.contains { $0 > 10 } }
        XCTAssertEqual(lastOfM, firstOfU)

        for target: CGFloat in [1, 0] {
            var level = 1 - target
            for _ in 0..<120 {
                let next = Mark.ledLevel(after: level, target: target)
                for group in groups {
                    let change = Mark.ledBrightness(group: group, level: next)
                        - Mark.ledBrightness(group: group, level: level)
                    XCTAssertLessThan(abs(change), 0.7)
                }
                level = next
            }
            XCTAssertEqual(level, target)
        }
    }
}
