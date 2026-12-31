//
//  MenuBarLyricScheduler.swift
//  myPlayer2
//
//  Deterministic single-line lyric scheduling, pre-indexed O(1) lookup,
//  duet overlap filtering, MelismaKit-aligned emphasis envelope, and
//  precomputed monotonic smart lookahead horizontal scroll planning for
//  the macOS menu bar lyrics renderer.
//

import Foundation
import MelismaKit
import MelismaModel

// MARK: - Pre-Indexed Cue Sheet (Zero Per-Frame Scanning / Trimming)

nonisolated struct MenuBarPreparedCueEntry: Sendable {
    let groupIndex: Int
    let line: LyricLine
    let plainText: String
    let isWordTimed: Bool
    let startTime: Double
    let endTime: Double
    let sungEndTime: Double
}

/// Precomputed immutable index of non-empty primary lyric lines sorted by start time.
/// Built once per cue sheet so per-frame lyric resolution performs zero string trimming
/// and zero full-song array allocations.
nonisolated struct MenuBarPreparedCueIndex: Sendable {
    let entries: [MenuBarPreparedCueEntry]
    let positionByGroup: [Int: Int]

    init(cues: LyricsCueSheet?) {
        guard let cues, !cues.groups.isEmpty else {
            self.entries = []
            self.positionByGroup = [:]
            return
        }

        var built: [MenuBarPreparedCueEntry] = []
        built.reserveCapacity(cues.groups.count)

        for (index, group) in cues.groups.enumerated() {
            let line = group.main
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let start = line.range.start
            let lineEnd = line.range.end ?? start
            var wordMax = lineEnd
            for word in line.words {
                let wEnd = word.range.end ?? word.range.start
                if wEnd > wordMax { wordMax = wEnd }
            }
            let end = max(start + 0.05, max(lineEnd, wordMax))

            var sungEnd = end
            if !line.words.isEmpty {
                var maxWordEnd = start
                for word in line.words {
                    let wEnd = max(word.range.start, word.range.end ?? end)
                    if wEnd > maxWordEnd { maxWordEnd = wEnd }
                }
                sungEnd = maxWordEnd
            }

            built.append(
                MenuBarPreparedCueEntry(
                    groupIndex: index,
                    line: line,
                    plainText: trimmed,
                    isWordTimed: line.isWordTimed && line.hasEffectiveWordTiming,
                    startTime: start,
                    endTime: end,
                    sungEndTime: sungEnd
                )
            )
        }

        built.sort { lhs, rhs in
            if abs(lhs.startTime - rhs.startTime) > 0.001 {
                return lhs.startTime < rhs.startTime
            }
            return lhs.groupIndex < rhs.groupIndex
        }

        var map: [Int: Int] = [:]
        map.reserveCapacity(built.count)
        for (pos, entry) in built.enumerated() {
            map[entry.groupIndex] = pos
        }

        self.entries = built
        self.positionByGroup = map
    }

    var isEmpty: Bool { entries.isEmpty }
}

// MARK: - Single-Line Scheduler

/// Resolved single-line display choice at a point in media time.
nonisolated struct MenuBarActiveLyric: Equatable, Sendable {
    let groupIndex: Int
    let line: LyricLine
    let plainText: String
    let isWordTimed: Bool
    let startTime: Double
    let endTime: Double
}

/// Schedules exactly one primary lyric line for the menu bar.
///
/// - Always omits background vocal lines (`group.background`).
/// - Handles duet / staggered / overlapping lines by checking whether an
///   incoming overlapping line has a meaningful independent window; short
///   overlapping interjections completely swallowed inside a primary line are
///   skipped so the menu bar never flickers or rapidly alternates.
nonisolated struct MenuBarLyricScheduler: Sendable {
    /// Minimum duration an overlapping duet line must have to overtake an active line.
    static let minimumDuetOverlapDuration: Double = 1.15
    /// Minimum independent tail after the earlier line ends for an overlapping duet line.
    static let minimumDuetIndependentTail: Double = 0.75
    /// Progress threshold after which the earlier line yields cleanly to an incoming duet line.
    static let yieldProgressThreshold: Double = 0.72
    /// Hold window after a line finishes when no upcoming line is ready to enter yet.
    static let trailingHoldSeconds: Double = 0.25
    /// Lead-in window before the next line begins singing so capsule width and
    /// vertical line-switch animations start early and settle before word 1.
    static let upcomingLeadInSeconds: Double = 0.72

    /// Returns whether the cue sheet has any renderable non-empty primary lyrics.
    static func hasDisplayableLyrics(in cues: LyricsCueSheet?) -> Bool {
        guard let cues else { return false }
        return cues.groups.contains { !$0.main.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Resolves the single line to display at `time` (in prepared media seconds).
    static func resolveLine(
        in cues: LyricsCueSheet?,
        at time: Double,
        previousIndex: Int? = nil,
        allowHysteresis: Bool = true
    ) -> MenuBarActiveLyric? {
        guard let cues, !cues.groups.isEmpty, time.isFinite else { return nil }
        let index = MenuBarPreparedCueIndex(cues: cues)
        return resolveLine(in: index, at: time, previousIndex: previousIndex, allowHysteresis: allowHysteresis)
    }

    /// Fast O(1)/O(log N) resolution against a pre-indexed cue sheet with zero
    /// per-frame string allocations.
    static func resolveLine(
        in index: MenuBarPreparedCueIndex,
        at time: Double,
        previousIndex: Int? = nil,
        allowHysteresis: Bool = true
    ) -> MenuBarActiveLyric? {
        let entries = index.entries
        guard !entries.isEmpty, time.isFinite else { return nil }

        // O(1) hot path: still inside the previously displayed line and no newer
        // overlapping or imminent next line is ready to enter.
        if allowHysteresis,
           let previousIndex,
           let prevPos = index.positionByGroup[previousIndex] {
            let prev = entries[prevPos]
            if time >= prev.startTime && time <= prev.endTime {
                let nextEntry = (prevPos + 1 < entries.count) ? entries[prevPos + 1] : nil
                let nextHasStarted = nextEntry.map { $0.startTime <= time } ?? false
                let readyForEarlyLeadIn: Bool = {
                    guard let next = nextEntry else { return false }
                    // Once all words of the current line have finished singing, yield
                    // early into the next line so width & slide animations lead word 1.
                    return time >= prev.sungEndTime - 0.04
                        && next.startTime >= prev.endTime - 0.25
                        && (next.startTime - time) <= upcomingLeadInSeconds
                }()
                if !nextHasStarted && !readyForEarlyLeadIn {
                    let earlierActive = prevPos > 0 && entries[prevPos - 1].endTime >= time
                    if !earlierActive {
                        return makeActiveLyric(from: prev)
                    }
                }
            }
        }

        // Binary search for the first entry with startTime > time.
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) >> 1
            if entries[mid].startTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let firstAfterTime = low // All entries in 0..<firstAfterTime have startTime <= time.

        // Gather active entries covering `time` (scan backward from firstAfterTime - 1).
        var activeIndices: [Int] = []
        if firstAfterTime > 0 {
            var i = firstAfterTime - 1
            while i >= 0 {
                let entry = entries[i]
                if entry.endTime >= time {
                    activeIndices.append(i)
                } else if time - entry.startTime > 30.0 {
                    // Lyric lines are well under 30s; safe early stop on long songs.
                    break
                }
                i -= 1
            }
        }

        if !activeIndices.isEmpty {
            activeIndices.reverse() // Restore sorted-by-startTime order.
            let chosenPos = selectAmongActive(
                activeIndices,
                in: entries,
                at: time,
                previousIndex: previousIndex,
                allowHysteresis: allowHysteresis
            )
            let chosen = entries[chosenPos]
            // If the chosen line has already finished singing its words and the next
            // sequential line begins shortly, start the transition early.
            if allowHysteresis,
               chosenPos + 1 < entries.count {
                let next = entries[chosenPos + 1]
                if time >= chosen.sungEndTime - 0.04,
                   next.startTime >= chosen.endTime - 0.25,
                   next.startTime > time,
                   (next.startTime - time) <= upcomingLeadInSeconds {
                    return makeActiveLyric(from: next)
                }
            }
            return makeActiveLyric(from: chosen)
        }

        // Before the first line (intro): show the first upcoming line if it starts soon,
        // or return nil so the host can gracefully show the song title during long intros.
        if firstAfterTime == 0 {
            let first = entries[0]
            if first.startTime - time <= 1.35 {
                return makeActiveLyric(from: first)
            }
            return nil
        }

        // Prioritize early lead-in for the upcoming line so capsule resizing and
        // vertical line switching begin well ahead of its first sung syllable.
        if firstAfterTime < entries.count {
            let upcoming = entries[firstAfterTime]
            if upcoming.startTime - time <= upcomingLeadInSeconds {
                return makeActiveLyric(from: upcoming)
            }
        }

        // Between lines: keep the immediately preceding line briefly if we are
        // still inside its short trailing hold and no upcoming line is entering yet.
        if allowHysteresis,
           let previousIndex,
           let prevPos = index.positionByGroup[previousIndex] {
            let previous = entries[prevPos]
            if time >= previous.startTime && time <= previous.endTime + trailingHoldSeconds {
                let nextStarted = (prevPos + 1 < entries.count) && (entries[prevPos + 1].startTime <= time)
                if !nextStarted {
                    return makeActiveLyric(from: previous)
                }
            }
        }

        var recentPos = firstAfterTime - 1
        var bestRecentEnd = entries[recentPos].endTime
        var scan = recentPos - 1
        while scan >= 0 && time - entries[scan].startTime <= 30.0 {
            if entries[scan].endTime > bestRecentEnd {
                bestRecentEnd = entries[scan].endTime
                recentPos = scan
            }
            scan -= 1
        }
        let upcomingGap = firstAfterTime < entries.count
            ? (entries[firstAfterTime].startTime - time)
            : .infinity
        if time - bestRecentEnd <= 2.8 || upcomingGap <= 6.5 {
            return makeActiveLyric(from: entries[recentPos])
        }

        return nil
    }

    /// Returns the next media timestamp at which the active line might change,
    /// allowing the renderer to sleep when a static line is displayed.
    static func nextBoundaryTime(
        in index: MenuBarPreparedCueIndex,
        after time: Double,
        currentGroupIndex: Int?
    ) -> Double? {
        let entries = index.entries
        guard !entries.isEmpty, time.isFinite else { return nil }

        var nextTime: Double?

        if let currentGroupIndex, let pos = index.positionByGroup[currentGroupIndex] {
            let current = entries[pos]
            if current.sungEndTime > time {
                nextTime = minOptional(nextTime, max(time + 0.02, current.sungEndTime - 0.04))
            }
            if current.endTime > time {
                nextTime = minOptional(nextTime, current.endTime + 0.02)
            } else if current.endTime + 2.8 > time {
                let hasNearUpcoming = (pos + 1 < entries.count)
                    && (entries[pos + 1].startTime - (current.endTime + 2.8) <= 6.5)
                if !hasNearUpcoming {
                    nextTime = minOptional(nextTime, current.endTime + 2.82)
                }
            }
            if pos + 1 < entries.count {
                let upcoming = entries[pos + 1]
                let prepareAt = max(time + 0.02, upcoming.startTime - upcomingLeadInSeconds)
                nextTime = minOptional(nextTime, prepareAt)
                if upcoming.startTime > time {
                    nextTime = minOptional(nextTime, upcoming.startTime)
                }
            }
            return nextTime
        }

        // No active line: wake when the next line enters its lead-in window.
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) >> 1
            if entries[mid].startTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low < entries.count {
            let upcoming = entries[low]
            let leadIn: Double = low == 0 ? 1.35 : upcomingLeadInSeconds
            return max(time + 0.02, upcoming.startTime - leadIn)
        }
        return nil
    }

    private static func minOptional(_ lhs: Double?, _ rhs: Double) -> Double {
        guard let lhs else { return rhs }
        return min(lhs, rhs)
    }

    private static func selectAmongActive(
        _ activePositions: [Int],
        in entries: [MenuBarPreparedCueEntry],
        at time: Double,
        previousIndex: Int?,
        allowHysteresis: Bool
    ) -> Int {
        if activePositions.count == 1 {
            return activePositions[0]
        }

        var currentPos = (allowHysteresis
            ? previousIndex.flatMap { id in activePositions.first { entries[$0].groupIndex == id } }
            : nil) ?? activePositions[0]
        var current = entries[currentPos]

        for candidatePos in activePositions where candidatePos != currentPos {
            let candidate = entries[candidatePos]
            guard candidate.startTime >= current.startTime - 0.001 else {
                continue
            }
            if shouldYield(from: current, to: candidate, at: time) {
                currentPos = candidatePos
                current = candidate
            }
        }

        return currentPos
    }

    private static func shouldYield(
        from current: MenuBarPreparedCueEntry,
        to incoming: MenuBarPreparedCueEntry,
        at time: Double
    ) -> Bool {
        let currentDuration = max(0.001, current.endTime - current.startTime)
        let currentProgress = (time - current.startTime) / currentDuration

        let incomingDuration = max(0, incoming.endTime - incoming.startTime)
        let independentTail = incoming.endTime - current.endTime

        if time >= current.sungEndTime - 0.12 {
            return true
        }

        let hasMeaningfulDuration = incomingDuration >= minimumDuetOverlapDuration
        let hasIndependentTail = independentTail >= minimumDuetIndependentTail

        if !hasMeaningfulDuration && !hasIndependentTail {
            return false
        }

        if currentProgress >= yieldProgressThreshold && hasIndependentTail {
            return true
        }

        if hasMeaningfulDuration && hasIndependentTail && (incoming.endTime - time) > (current.endTime - time) * 1.35 && currentProgress >= 0.48 {
            return true
        }

        return false
    }

    private static func makeActiveLyric(from entry: MenuBarPreparedCueEntry) -> MenuBarActiveLyric {
        MenuBarActiveLyric(
            groupIndex: entry.groupIndex,
            line: entry.line,
            plainText: entry.plainText,
            isWordTimed: entry.isWordTimed,
            startTime: entry.startTime,
            endTime: entry.endTime
        )
    }
}

// MARK: - Smart Horizontal Scroll Planner

/// Measured horizontal geometry for one word inside a single-line menu bar lyric.
nonisolated struct MenuBarWordSpan: Equatable, Sendable {
    let minX: Double
    let maxX: Double
    let startTime: Double
    let endTime: Double
}

/// Precomputed strictly monotonic `(time, x)` trajectory for a single word-timed line.
/// Built once when a line becomes active so per-frame sweep and scroll lookups are
/// O(log K) with zero heap allocations.
nonisolated struct MenuBarSweepTrajectory: Sendable {
    struct Point: Sendable {
        let t: Double
        let x: Double
    }

    let points: [Point]
    let fallbackX: Double
    let firstStart: Double
    let firstMinX: Double
    let firstDuration: Double
    let finalEnd: Double
    let lastMaxX: Double

    init(spans: [MenuBarWordSpan]) {
        var built: [Point] = []
        built.reserveCapacity(spans.count * 2)

        var maxEnd: Double = 0
        for span in spans {
            if span.endTime.isFinite && span.endTime > maxEnd {
                maxEnd = span.endTime
            }
            guard span.startTime.isFinite, span.endTime.isFinite,
                  span.endTime > span.startTime + 0.0005 else {
                continue
            }
            let s = span.startTime
            let e = span.endTime
            if let last = built.last {
                let clampedStart = max(last.t, s)
                let clampedEnd = max(clampedStart + 0.001, e)
                if clampedStart > last.t + 0.0005 {
                    built.append(Point(t: clampedStart, x: max(last.x, span.minX)))
                }
                built.append(Point(t: clampedEnd, x: max(last.x, span.maxX)))
            } else {
                built.append(Point(t: s, x: span.minX))
                built.append(Point(t: e, x: span.maxX))
            }
        }

        self.points = built
        self.fallbackX = spans.last?.maxX ?? 0
        self.firstStart = spans.first?.startTime ?? 0
        self.firstMinX = spans.first?.minX ?? 0
        self.firstDuration = max(0, (spans.first?.endTime ?? 0) - (spans.first?.startTime ?? 0))
        self.finalEnd = max(maxEnd, built.last?.t ?? 0)
        self.lastMaxX = spans.last?.maxX ?? (built.last?.x ?? 0)
    }

    var isEmpty: Bool { points.isEmpty }

    func sungX(at time: Double) -> Double {
        guard let first = points.first, let last = points.last else {
            return fallbackX
        }
        if time <= first.t {
            return first.x
        }
        if time >= last.t {
            return last.x
        }

        var low = 0
        var high = points.count - 1
        while low + 1 < high {
            let mid = (low + high) >> 1
            if points[mid].t <= time {
                low = mid
            } else {
                high = mid
            }
        }

        let p0 = points[low]
        let p1 = points[high]
        let dt = max(0.0001, p1.t - p0.t)
        let u = min(1, max(0, (time - p0.t) / dt))
        return p0.x + (p1.x - p0.x) * u
    }
}

/// Output of smart horizontal scroll planning for a single frame.
nonisolated struct MenuBarScrollPlan: Equatable, Sendable {
    /// Target horizontal scroll offset in points (`0...maxScroll`).
    let targetOffset: Double
    /// Leading edge gradient fade strength (`0...1`). Always `0` when short or at start.
    let leadingFade: Double
    /// Trailing edge gradient fade strength (`0...1`). Always `0` when short or at end.
    let trailingFade: Double
    /// True when the line overflows the viewport and has no word timing (use fallback marquee).
    let usesFallbackMarquee: Bool
}

nonisolated enum MenuBarSmartScrollPlanner {
    /// Fraction of viewport width kept behind the current sung position, leaving
    /// ~64% of the viewport ahead as lookahead for upcoming words.
    static let sungAnchorFraction: Double = 0.36
    /// Distance over which leading/trailing edge fades ramp between 0 and 1.
    static let fadeRampDistance: Double = 14.0

    /// Computes target horizontal scroll offset and edge-fade opacities.
    static func plan(
        spans: [MenuBarWordSpan],
        totalWidth: Double,
        viewportWidth: Double,
        currentTime: Double,
        isWordTimed: Bool
    ) -> MenuBarScrollPlan {
        let trajectory = MenuBarSweepTrajectory(spans: spans)
        return plan(
            trajectory: trajectory,
            totalWidth: totalWidth,
            viewportWidth: viewportWidth,
            currentTime: currentTime,
            isWordTimed: isWordTimed
        )
    }

    /// Zero-allocation variant using a precomputed `MenuBarSweepTrajectory`.
    static func plan(
        trajectory: MenuBarSweepTrajectory,
        totalWidth: Double,
        viewportWidth: Double,
        currentTime: Double,
        isWordTimed: Bool
    ) -> MenuBarScrollPlan {
        let maxScroll = totalWidth - viewportWidth
        guard viewportWidth > 1, maxScroll > 1.5 else {
            return MenuBarScrollPlan(
                targetOffset: 0,
                leadingFade: 0,
                trailingFade: 0,
                usesFallbackMarquee: false
            )
        }

        guard isWordTimed, !trajectory.isEmpty else {
            return MenuBarScrollPlan(
                targetOffset: 0,
                leadingFade: 0,
                trailingFade: 1,
                usesFallbackMarquee: true
            )
        }

        let sungX = trajectory.sungX(at: currentTime)
        let anchorX = viewportWidth * sungAnchorFraction
        let rawOffset = sungX - anchorX
        let clampedOffset = min(max(0, rawOffset), maxScroll)

        let sungScreenX = sungX - clampedOffset
        let safeLeadingFactor = sungScreenX > 18 ? 1.0 : max(0, (sungScreenX - 8) / 10.0)
        let leadingFade = min(1, max(0, clampedOffset / fadeRampDistance)) * safeLeadingFactor
        let trailingFade = min(1, max(0, (maxScroll - clampedOffset) / fadeRampDistance))

        return MenuBarScrollPlan(
            targetOffset: clampedOffset,
            leadingFade: leadingFade,
            trailingFade: trailingFade,
            usesFallbackMarquee: false
        )
    }

    /// Computes a continuous, monotonic horizontal X coordinate of the active singing position.
    static func continuousSungX(in spans: [MenuBarWordSpan], at time: Double) -> Double {
        MenuBarSweepTrajectory(spans: spans).sungX(at: time)
    }
}

// MARK: - MelismaKit-Aligned Emphasis Envelope

/// Lightweight port of MelismaKit's long-syllable emphasis envelope tuned for
/// compact macOS menu bar lyrics height.
nonisolated struct MenuBarEmphasisSample: Equatable, Sendable {
    var scale: Double = 1
    var liftY: Double = 0
    var glowOpacity: Double = 0
    var glowRadius: Double = 0
}

nonisolated struct MenuBarEmphasisEnvelope: Equatable, Sendable {
    let start: Double
    let duration: Double
    let isLast: Bool

    static func makeIfEligible(
        wordText: String,
        start: Double,
        duration: Double,
        isLast: Bool
    ) -> MenuBarEmphasisEnvelope? {
        let trimmed = wordText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard duration >= 1.0,
              !trimmed.isEmpty,
              trimmed.contains(where: { $0.isLetter || $0.isNumber }) else {
            return nil
        }
        return MenuBarEmphasisEnvelope(start: start, duration: duration, isLast: isLast)
    }

    var peakGlowRadius: Double {
        let du = max(1.0, duration.isFinite ? duration : 1.0)
        func shape(_ x: Double) -> Double { x > 1 ? sqrt(x) : pow(x, 3) }
        var blur = shape(du / 3.0) * 0.45
        if isLast {
            blur *= 1.35
        }
        blur = min(0.75, blur)
        return min(4.2, blur * 0.28 * 12.5)
    }

    var activeEndTime: Double {
        let du = max(1.0, duration.isFinite ? duration : 1.0)
        return start + (isLast ? du * 1.15 : du)
    }

    func sample(at time: Double, fontSize: Double) -> MenuBarEmphasisSample {
        let du = max(1.0, duration.isFinite ? duration : 1.0)
        func shape(_ x: Double) -> Double { x > 1 ? sqrt(x) : pow(x, 3) }

        var animatedDuration = du
        var amount = shape(du / 2.0) * 0.55
        var blur = shape(du / 3.0) * 0.45
        if isLast {
            amount *= 1.45
            blur *= 1.35
            animatedDuration *= 1.15
        }
        amount = min(1.0, amount)
        blur = min(0.75, blur)

        let elapsed = time - start
        guard elapsed > 0, elapsed < animatedDuration else { return MenuBarEmphasisSample() }

        let progress = elapsed / animatedDuration
        let pulse: Double
        if progress <= 0.5 {
            // Smooth rise matching MelismaKit emphasisIn
            let u = min(1, max(0, progress * 2.0))
            pulse = 1 - pow(1 - u, 2.2)
        } else {
            // Smooth release matching MelismaKit emphasisOut
            let u = min(1, max(0, (progress - 0.5) * 2.0))
            pulse = pow(1 - u, 1.8)
        }

        let scale = 1.0 + pulse * 0.065 * amount
        let liftY = pulse * 0.065 * amount * fontSize
        let glowOpacity = pulse * blur * 0.62
        let glowRadius = min(4.2, blur * 0.28 * fontSize)

        return MenuBarEmphasisSample(
            scale: scale,
            liftY: liftY,
            glowOpacity: glowOpacity,
            glowRadius: glowRadius
        )
    }
}
