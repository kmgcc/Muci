import AppKit
import MelismaKit
import MelismaModel
import MotionKit
import MuciAudio
import MuciFoundation
import Observation
import SwiftUI

/// The live data a v2 scene reads. Each domain is one observed dictionary, so a node that
/// reads `track.title` re-renders when the track changes and never when the theme changes.
/// Per-frame sources (clock, audio, lyric position, pointer idle time) are not observed: only
/// nodes inside a display timeline read them, with the frame's own timestamp.
@Observable
@MainActor
public final class SkinSceneData {
    static let placeholder = SkinSceneData()

    private(set) var track: [String: SkinValue] = [:]
    private(set) var artwork: [String: SkinValue] = [:]
    public private(set) var playback: [String: SkinValue] = [:]
    public private(set) var lyrics: [String: SkinValue] = [:]
    private(set) var theme: [String: SkinValue] = [:]
    private(set) var viewport: [String: SkinValue] = [:]
    private(set) var host: [String: SkinValue] = [:]
    private(set) var prefs: [String: SkinValue] = [:]
    private(set) var like: [String: SkinValue] = [:]
    private(set) var queue: [String: SkinValue] = [:]
    private(set) var library: [String: SkinValue] = [:]
    private(set) var output: [String: SkinValue] = [:]
    private(set) var parameters: [String: SkinValue] = [:]
    private(set) var state: [String: SkinValue] = [:]
    @ObservationIgnored var initialState: [String: SkinValue] = [:]
    public internal(set) var audioReaders: Set<String> = []
    public var audioAvailability = "inactive"
    public var seekRevision: UInt64 = 0
    // The sampled clock itself is deliberately not observable. Only transitions
    // arm/cancel a pending end-of-lyrics task, not every playback tick.
    public var lyricsRunning = false

    /// The package's own scripts, read by `script()`.
    @ObservationIgnored var scripts: SkinScripts?
    @ObservationIgnored public var clock = SkinPlaybackClock()
    @ObservationIgnored public let audio = SkinSceneAudio()
    @ObservationIgnored public private(set) var lyricsTimeline = SkinLyricsTimeline()
    @ObservationIgnored private var lyricsTrackID: UUID?
    @ObservationIgnored private var cueRevision: UInt64 = 0
    @ObservationIgnored private(set) var startTime = Date.timeIntervalSinceReferenceDate
    @ObservationIgnored var pointerMovedAt = Date.timeIntervalSinceReferenceDate
    /// Reduced motion freezes the scene clock, so `spin()` and friends hold still.
    @ObservationIgnored public var freezesTime = false
    /// The scene's own motion settings and the MotionKit tokens in effect at its root.
    @ObservationIgnored public var motion = SkinSceneMotion()
    @ObservationIgnored public var motionTokens = MotionTokens.standard
    /// Scene-wide named springs (`followShared()`), shared in lockstep across all GPU and SwiftUI nodes.
    @ObservationIgnored let sharedFollowers = SkinFollowers()
    /// True while the playback flow eases between paused and playing, so nodes that read
    /// `time` stay on their timeline until it settles.
    private(set) var flowMoving = false
    @ObservationIgnored private var flow = SkinPlaybackFlow()
    @ObservationIgnored private var flowTimer: Timer?
    @ObservationIgnored private(set) var viewportSize = CGSize(width: 1, height: 1)
    @ObservationIgnored private var hostFacts: [String: SkinValue] = [
        "host.pointerIdle": .boolean(false), "host.playbackControlsIdle": .boolean(false),
    ]
    @ObservationIgnored private var viewportFacts: [String: SkinValue] = [:]
    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var playbackControlsIdleDelay: Double?
    @ObservationIgnored private var playbackControlsIdleTimer: Timer?

    public init() { pointerMoved() }

    /// `host.pointerIdle` changes only when the pointer stops or starts again, so a layer that
    /// hides with it stays off the display timeline; on the timeline it would rebuild its whole
    /// subtree every frame.
    public func pointerMoved(restartsPlaybackControlsIdle: Bool = false) {
        pointerMovedAt = Date.timeIntervalSinceReferenceDate
        updateHostFacts(["host.pointerIdle": .boolean(false)])
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHostFacts(["host.pointerIdle": .boolean(true)]) }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
        if restartsPlaybackControlsIdle { schedulePlaybackControlsIdle() }
    }

    /// Re-arms on every call with a delay, not only when the stored value changes:
    /// a scene rebuilt for another surface or after a reload must start its idle
    /// timer even though the persisted setting never changed.
    public func setPlaybackControlsIdleDelay(_ delay: Double?) {
        if delay != playbackControlsIdleDelay { playbackControlsIdleDelay = delay }
        schedulePlaybackControlsIdle()
    }

    private func schedulePlaybackControlsIdle() {
        playbackControlsIdleTimer?.invalidate()
        playbackControlsIdleTimer = nil
        updateHostFacts(["host.playbackControlsIdle": .boolean(false)])
        guard let delay = playbackControlsIdleDelay, delay > 0 else {
            DebugUIHooks.record("scene-idle cleared delay=nil-or-zero")
            return
        }
        DebugUIHooks.record("scene-idle armed delay=\(delay)")
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                DebugUIHooks.record("scene-idle fired")
                self?.updateHostFacts(["host.playbackControlsIdle": .boolean(true)])
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackControlsIdleTimer = timer
    }

    // MARK: Writes from the feeds

    /// Bumped on every observable write, so a node can keep values that did not change
    /// between display frames. Clock, lyric timing and audio are read live and never cached.
    @ObservationIgnored private(set) var revision: UInt64 = 0
    func invalidate() { revision &+= 1 }

    /// Clear both expression records and direct seek targets before a track
    /// event can run. A new instance also invalidates a late A → B → A load.
    @discardableResult
    public func bindLyrics(to trackID: UUID?) -> SkinLyricsTimeline {
        if lyricsTrackID != trackID {
            lyricsTrackID = trackID
            lyricsTimeline = SkinLyricsTimeline()
            set(.lyrics, [:])
        }
        return lyricsTimeline
    }

    /// A scene can watch cue changes separately from font and layout preferences.
    /// Neither feeds back into the transport clock or the renderer.
    public func publishLyrics(_ fields: [String: SkinValue], sourceRevision: UInt64) {
        var values = fields
        var previous = lyrics
        let revision = previous.removeValue(forKey: "lyrics.revision")
        if previous["lyrics.lines"] != fields["lyrics.lines"]
            || previous["lyrics.duration"] != fields["lyrics.duration"]
            || previous["lyrics.prefs.showTranslation"] != fields["lyrics.prefs.showTranslation"] {
            cueRevision &+= 1
        }
        values["lyrics.cueRevision"] = .number(Double(cueRevision))
        values["lyrics.revision"] = previous == values && revision != nil
            ? revision : .number(max(Double(sourceRevision), (revision?.number() ?? -1) + 1))
        set(.lyrics, values)
    }

    public func set(_ domain: SkinDataDomain, _ values: [String: SkinValue]) {
        switch domain {
        case .track: replace(\.track, values)
        case .artwork: replace(\.artwork, values)
        case .playback: replace(\.playback, values)
        case .lyrics: replace(\.lyrics, values)
        case .theme: replace(\.theme, values)
        case .viewport:
            replace(\.viewport, values.merging(viewportFacts) { _, new in new })
            viewportSize = CGSize(width: values["viewport.width"]?.number(1) ?? 1, height: values["viewport.height"]?.number(1) ?? 1)
        case .host: replace(\.host, values.merging(hostFacts) { _, new in new })
        case .prefs: replace(\.prefs, values)
        case .like: replace(\.like, values)
        case .queue: replace(\.queue, values)
        case .library: replace(\.library, values)
        case .output: replace(\.output, values)
        case .params: replace(\.parameters, values)
        case .state: replace(\.state, values)
        case .clock, .lyricsTimeline, .audio, .time, .local, .follow, .wallTime: break
        }
    }

    /// Writes only a changed domain, so readers and cached node values stay put otherwise.
    private func replace(_ field: ReferenceWritableKeyPath<SkinSceneData, [String: SkinValue]>, _ values: [String: SkinValue]) {
        guard self[keyPath: field] != values else { return }
        revision &+= 1
        self[keyPath: field] = values
    }

    // Unchanged facts are not written, so a host probe update does not re-render every reader.
    func updateHostFacts(_ values: [String: SkinValue]) {
        hostFacts.merge(values) { _, new in new }
        guard values.contains(where: { host[$0.key] != $0.value }) else { return }
        revision &+= 1
        host.merge(values) { _, new in new }
        if DebugUIHooks.diagnosticsEnabled {
            let watched = values.keys.filter {
                ["host.playbackControlsIdle", "host.pointerInside", "host.popoutOpen", "host.quickPanelVisible", "host.queueVisible"].contains($0)
            }
            if !watched.isEmpty {
                let detail = watched.sorted().map { "\($0)=\(values[$0].map { String(describing: $0) } ?? "nil")" }.joined(separator: " ")
                DebugUIHooks.record("scene-host \(detail)")
            }
        }
    }
    func updateViewportFacts(_ values: [String: SkinValue]) {
        viewportFacts.merge(values) { _, new in new }
        guard values.contains(where: { viewport[$0.key] != $0.value }) else { return }
        revision &+= 1
        viewport.merge(values) { _, new in new }
    }

    func setState(_ name: String, _ value: SkinValue) {
        guard state[name] != value else { return }
        revision &+= 1
        state[name] = value
    }

    func resetState(_ defaults: [String: SkinValue]) {
        replace(\.state, defaults)
    }

    // MARK: Reads from expressions

    func parameter(_ name: String) -> SkinValue { parameters[name] ?? .null }
    func stateValue(_ name: String) -> SkinValue { state[name] ?? .null }

    /// Scene time: wall seconds weighted by the playback flow, so motion slows to a stop on
    /// pause and gathers pace on play. A scene that continues while paused runs on the wall clock.
    func time(at now: Double) -> Double {
        if freezesTime { return 0 }
        return motion.pause == .continue ? freeTime(at: now) : flow.time(at: now)
    }

    func freeTime(at now: Double) -> Double { freezesTime ? 0 : max(0, now - startTime) }

    /// Whether `time` can still advance; a paused scene whose flow has settled stands still.
    func timeMoves(playing: Bool) -> Bool { playing || flowMoving || motion.pause == .continue }

    /// Retargets the flow when playback starts or pauses. The first call places it without easing.
    public func updateFlow(playing: Bool, now: Double = Date.timeIntervalSinceReferenceDate) {
        let spec = freezesTime || motion.pause == .stop ? nil : SkinMotion.spec(motion.flow, tokens: motionTokens, custom: motion.tokens)
        guard let delay = flow.set(playing: playing, spec: spec, now: now) else { return }
        flowTimer?.invalidate()
        flowMoving = true
        let timer = Timer(timeInterval: delay + 0.05, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flowMoving = false }
        }
        RunLoop.main.add(timer, forMode: .common)
        flowTimer = timer
    }

    func value(forKey key: String, domain: SkinDataDomain, now: Double) -> SkinValue {
        switch domain {
        case .track: return track[key] ?? .null
        case .artwork: return artwork[key] ?? .null
        case .playback: return playback[key] ?? .null
        case .lyrics: return lyrics[key] ?? .null
        case .theme: return theme[key] ?? .null
        case .viewport: return viewport[key] ?? .null
        case .prefs: return prefs[key] ?? .null
        case .like: return like[key] ?? .null
        case .queue: return queue[key] ?? .null
        case .library: return library[key] ?? .null
        case .output: return output[key] ?? .null
        case .params: return parameters[key] ?? .null
        case .state: return state[key] ?? .null
        case .time: return .number(key == "playback.flow" ? (freezesTime ? 0 : flow.value(at: now)) : time(at: now))
        case .wallTime: return .number(freeTime(at: now))
        case .follow: return .null
        case .host:
            switch key {
            case "host.pointerIdleTime": return .number(max(0, now - pointerMovedAt))
            default: return host[key] ?? .null
            }
        case .clock:
            let position = clock.position(at: now)
            switch key {
            case "clock.position": return .number(position)
            case "clock.progress": return .number(clock.duration > 0 ? (position / clock.duration).clamped01 : 0)
            case "clock.remaining": return .number(max(0, clock.duration - position))
            case "clock.rate": return .number(clock.isPlaying ? clock.rate : 0)
            case "clock.lyrics": return .number(clock.lyricsTime(at: now))
            default: return .null
            }
        case .lyricsTimeline:
            return lyricsTimeline.value(key, time: clock.lyricsTime(at: now))
        case .audio:
            return audio.value(key, now: now)
        case .local:
            return .null
        }
    }

    func spectrum(count: Int, lowHz: Double, highHz: Double, now: Double) -> [Double] {
        audio.spectrum(count: count, lowHz: lowHz, highHz: highHz, now: now)
    }

    func waveform(count: Int) -> [Double] { audio.waveform(count: count) }

    func band(lowHz: Double, highHz: Double, now: Double) -> Double {
        audio.band(lowHz: lowHz, highHz: highHz, now: now)
    }

    func lyricLine(relative offset: Int, now: Double) -> SkinValue {
        lyricsTimeline.line(relative: offset, time: clock.lyricsTime(at: now))
    }

    func lyricProgress(index: Int, now: Double) -> Double {
        lyricsTimeline.progress(index: index, time: clock.lyricsTime(at: now))
    }
}

/// Playback position extrapolated from the coordinator's presentation updates.
public struct SkinPlaybackClock {
    var isPlaying = false
    public var duration: Double = 0
    public var rate: Double = 1
    /// Seconds to subtract from the playback position to reach lyric document time.
    public var lyricsOffset: Double = 0
    private var documentShift = 0.0
    private var playback = SkinSmoothedTime()
    private var lyrics: LyricsClock?

    public func position(at now: Double) -> Double {
        let raw = playback.value(at: now, rate: rate)
        return duration > 0 ? min(duration, max(0, raw)) : max(0, raw)
    }

    public func lyricsTime(at now: Double) -> Double {
        guard let lyrics else { return position(at: now) - lyricsOffset }
        return lyrics.time(at: now) + documentShift
    }

    /// `jump` lands on `position` at once: a seek, or a change of the skin's lyric lead.
    /// `transportPlaying` is the app's play/pause intent. It defaults to the last
    /// transport sample passed to `update`; an un-paused transport can still have
    /// a paused lyric clock (external lyrics delay or track resolution), and must
    /// keep following it.
    public mutating func updateLyrics(position: Double, isPlaying: Bool, now: Double, jump: Bool = false,
                               documentShift: Double = 0, transportPlaying: Bool? = nil) {
        guard position.isFinite, now.isFinite, documentShift.isFinite else { return }
        let transportIsPlaying = transportPlaying ?? self.isPlaying
        // After the pause transition and an explicit jump (seek, offset,
        // duration, track), a later paused sample is a leftover from the pause
        // fade or a delayed tick. Keep the frozen lyric clock until the
        // transport resumes.
        if !jump, let current = lyrics, !transportIsPlaying, !isPlaying, !current.isPlaying {
            self.documentShift = documentShift
            return
        }
        // Extrapolate the same source sample as LyricsView. Apply the skin's signed
        // document offset after synchronization so negative pre-roll survives.
        var lyrics = self.lyrics ?? LyricsClock()
        lyrics.rate = rate
        lyrics.synchronize(time: position, playing: isPlaying, host: now, force: jump)
        self.lyrics = lyrics
        self.documentShift = documentShift
    }

    public mutating func update(position newPosition: Double, isPlaying playing: Bool, duration newDuration: Double, now: Double, jump: Bool = false) {
        playback.sample(newPosition, playing: playing, rate: rate, now: now, jump: jump || newDuration != duration)
        isPlaying = playing
        duration = newDuration
    }
}

/// A media position that follows sparse samples without stepping. Samples come from a 10 Hz
/// timer and reach the scene a little late, so each one is a slightly stale reading. Between
/// samples the time runs at the playback rate; a sample that disagrees is caught up by running
/// up to a quarter faster or slower until the next one, so the time never jumps or runs backwards
/// while playing. A seek, a change of play state or a gap over a second lands at once.
struct SkinSmoothedTime {
    private var base = 0.0
    private var anchor = 0.0
    private var speed = 1.0
    private var playing = false
    private var started = false

    func value(at now: Double, rate: Double) -> Double {
        playing ? base + max(0, now - anchor) * rate * speed : base
    }

    mutating func sample(_ position: Double, playing isPlaying: Bool, rate: Double, now: Double, jump: Bool = false) {
        let current = value(at: now, rate: rate)
        let error = position - current
        // Already paused: late pause-fade or delayed transport samples are not
        // seeks. Keep the frozen position until a jump or the play transition.
        if started, !jump, isPlaying == playing, !playing { return }
        if !started || jump || isPlaying != playing || abs(error) > 1 {
            base = position; anchor = now; speed = 1; playing = isPlaying; started = true
            return
        }
        guard isPlaying else { return }
        base = current; anchor = now
        // A sample is never newer than now, so a small lag is expected and left alone.
        let drift = error < 0 ? min(0, error + 0.05) : max(0, error - 0.01)
        speed = 1 + min(0.25, max(-0.25, drift / 0.6))
    }
}

// MARK: - Lyrics

extension SkinValue {
    /// Absolute lyric targets are not generic list subscripts: -1 means
    /// pre-roll, not the last lyric, and a fraction is not a group index.
    var lyricGroupIndex: Int? {
        guard case .number(let value) = self, let index = Int(exactly: value), index >= 0 else { return nil }
        return index
    }
}

/// The whole lyric document, converted once per revision, plus binary-searched position.
@MainActor
public final class SkinLyricsTimeline {
    public private(set) var lines: [SkinValue] = []
    private var starts: [Double] = []
    private var ranges: [(start: Double, end: Double)] = []
    private var words: [[(start: Double, end: Double, blank: Bool)]] = []
    private var songParts: [String] = []
    private var cacheTime: Double = .nan
    private var cacheIndex = -1

    private var interludes: [LyricInterlude] = []
    private var probeOffset = 0.0
    private var vocalCoverage: [(start: Double, end: Double)] = []
    public private(set) var reliableEnd: Double?
    public private(set) var mediaDuration: Double?
    public private(set) var loadedInput: SkinLyricsCueInput?

    /// V2 readers compare all cue times to clock.lyrics (source time). Kit's
    /// prepared times include trackOffset; remove it once here, not at every
    /// consumer. Keep authored starts separately for seekToLyric.
    public func load(_ sheet: LyricsCueSheet?, document: LyricsDocument?, input: SkinLyricsCueInput) {
        loadedInput = input
        mediaDuration = sheet?.mediaDuration ?? input.mediaDuration
        let timing = input.configuration.behavior.timing
        let offset = timing.skinTrackOffset
        let groups = (sheet?.groups ?? []).map { group in
            var group = group
            group.main = Self.timingSpaces(group.main)
            group.background = group.background.map { Self.timingSpaces($0) }
            return group
        }
        // lyricsEndAutoHide is a skin-defined delay after the last authored
        // vocal, even if the native view's long-outro fade is disabled.
        reliableEnd = sheet?.outroRange?.start ?? document?.reliableLyricEndTime
        interludes = sheet?.interludes ?? []
        probeOffset = offset + (timing.advanceStrategy == .adaptive ? 0.02 : 0)
        // Publish the authored seek time with the same revision as the line.
        // Otherwise a change-only lyricTime() expression can retain an old
        // offset from the previous clock feed or accidentally seek to lead-in.
        lines = groups.enumerated().map { index, group in
            Self.record(for: group, index: index, offset: offset, seekTime: sheet?.seekTime(forGroup: index))
        }
        ranges = groups.map { ($0.main.range.start - offset, ($0.main.range.end ?? $0.main.range.start) - offset) }
        starts = ranges.map(\.start)
        // A later cue can begin first via a backing vocal. A suffix minimum
        // preserves the last started group in source order, unlike a prefix
        // maximum which would delay the earlier voice until a silent cue.
        for i in starts.indices.dropLast().reversed() where starts[i] > starts[i + 1] {
            starts[i] = starts[i + 1]
        }
        // A marker can overlap a later group's early backing. Search the
        // union of prepared active intervals, not the marker or latest row
        // alone. Build once, so anomalous documents never scan all rows per tick.
        vocalCoverage.removeAll(keepingCapacity: true)
        if !interludes.isEmpty {
            for range in ranges.sorted(by: { $0.start < $1.start }) where range.start < range.end {
                if let last = vocalCoverage.last, range.start <= last.end {
                    vocalCoverage[vocalCoverage.count - 1].end = max(last.end, range.end)
                } else {
                    vocalCoverage.append(range)
                }
            }
        }
        words = groups.map { $0.main.words.map {
            ($0.range.start - offset, ($0.range.end ?? $0.range.start) - offset, Self.isBlank($0.text))
        } }
        songParts = groups.map { $0.main.songPart ?? "" }
        cacheTime = .nan
        cacheIndex = -1
    }

    func seekTime(index: Int) -> Double? {
        guard lines.indices.contains(index) else { return nil }
        return lines[index][member: "seekTime"].numberValue
    }

    /// Text between two timed spans (often a single space) arrives as a word carrying the whole
    /// line's time, so it would count as sung from the line's first moment. It takes the gap
    /// between its neighbours instead.
    static func timingSpaces(_ line: LyricLine) -> LyricLine {
        guard line.words.count > 1, line.words.contains(where: { isBlank($0.text) }) else { return line }
        var timed = line
        for index in timed.words.indices where isBlank(timed.words[index].text) {
            let start = index > 0
                ? (timed.words[index - 1].range.end ?? timed.words[index - 1].range.start)
                : line.range.start
            let next = timed.words[(index + 1)...].first { !isBlank($0.text) }?.range.start
                ?? (line.range.end ?? line.range.start)
            timed.words[index].range = LyricRange(start, max(start, next))
        }
        return timed
    }

    static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private static func record(for group: LyricGroup, index: Int, offset: Double, seekTime: Double?) -> SkinValue {
        var fields = lineFields(group.main, offset: offset)
        fields["index"] = .number(Double(index))
        fields["seekTime"] = seekTime.map(SkinValue.number) ?? .null
        fields["background"] = group.background.map { .record(lineFields($0, offset: offset)) } ?? .null
        return .record(fields)
    }

    private static func lineFields(_ line: LyricLine, offset: Double) -> [String: SkinValue] {
        [
            "id": .text(line.sourceID ?? ""),
            "start": .number(line.range.start - offset),
            "end": .number((line.range.end ?? line.range.start) - offset),
            "duration": .number(line.range.duration ?? 0),
            "text": .text(line.text),
            "words": .list(line.words.map { word($0, offset: offset) }),
            "translation": .text(line.translations.first?.text ?? ""),
            "translations": .list(line.translations.map { layer($0, offset: offset) }),
            "romanization": .text(line.romanizations.first?.text ?? ""),
            "romanizations": .list(line.romanizations.map { layer($0, offset: offset) }),
            "isWordTimed": .boolean(line.hasEffectiveWordTiming),
            "isBackground": .boolean(line.isBackground), "isDuet": .boolean(line.isDuet),
            "agent": .text(line.agent), "language": .text(line.language),
            "songPart": .text(line.songPart ?? ""), "blockIndex": line.blockIndex.map { .number(Double($0)) } ?? .null,
        ]
    }

    private static func word(_ word: LyricWord, offset: Double) -> SkinValue {
        .record([
            "id": .text(word.sourceID ?? ""), "text": .text(word.text),
            "start": .number(word.range.start - offset), "end": .number((word.range.end ?? word.range.start) - offset),
            "romanization": .text(word.romanization), "obscene": .boolean(word.isObscene),
            "emptyBeat": word.emptyBeat.map { .number(Double($0)) } ?? .null,
            "ruby": .list(word.ruby.map {
                .record(["text": .text($0.text), "start": .number($0.range.start - offset), "end": .number(($0.range.end ?? $0.range.start) - offset)])
            }),
        ])
    }

    private static func layer(_ layer: LyricTextLayer, offset: Double) -> SkinValue {
        .record(["language": .text(layer.language), "text": .text(layer.text), "words": .list(layer.words.map { word($0, offset: offset) })])
    }

    /// Index of the last line that has started, or -1 before the first line.
    func currentIndex(at time: Double) -> Int {
        guard time.isFinite else { return -1 }
        if time == cacheTime { return cacheIndex }
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= time { low = middle + 1 } else { high = middle }
        }
        cacheTime = time
        cacheIndex = low - 1
        return cacheIndex
    }

    func line(relative offset: Int, time: Double) -> SkinValue {
        let index = currentIndex(at: time) + offset
        return lines.indices.contains(index) ? lines[index] : .null
    }

    func progress(index: Int, time: Double) -> Double {
        guard ranges.indices.contains(index) else { return 0 }
        let range = ranges[index]
        return range.end > range.start ? ((time - range.start) / (range.end - range.start)).clamped01 : (time >= range.start ? 1 : 0)
    }

    /// How much of a line has been sung, weighted by characters so a fill follows the voice.
    func sungFraction(index: Int, time: Double) -> Double {
        guard lines.indices.contains(index) else { return 0 }
        let texts = lines[index][member: "words"].listValue
        guard words.indices.contains(index), words[index].count == texts.count, !texts.isEmpty else {
            return progress(index: index, time: time)
        }
        var total = 0.0, sung = 0.0
        for (word, text) in zip(words[index], texts) {
            let weight = Double(max(1, text[member: "text"].textValue.count))
            total += weight
            sung += weight * (word.end > word.start ? ((time - word.start) / (word.end - word.start)).clamped01 : (time >= word.start ? 1 : 0))
        }
        return sung / total
    }

    /// Each word of a word-timed line with how far it has been sung; nil for line-timed lines.
    func wordProgress(index: Int, time: Double) -> [(text: String, progress: Double)]? {
        // A source may wrap a whole sentence in one span in a word-timed
        // document. Preserve that span in the public record. Character-level
        // effects can still interpolate via glyphTimes, but these are not words.
        guard lines.indices.contains(index), words.indices.contains(index),
              lines[index][member: "isWordTimed"].isTruthy else { return nil }
        let texts = lines[index][member: "words"].listValue
        guard !texts.isEmpty, texts.count == words[index].count else { return nil }
        return zip(words[index], texts).map { word, text in
            (text[member: "text"].textValue,
             word.end > word.start ? ((time - word.start) / (word.end - word.start)).clamped01 : (time >= word.start ? 1 : 0))
        }
    }

    /// When each character of a line is sung: a word's time is shared evenly among its
    /// characters; a line-timed line, or a translation, spreads the whole line.
    func glyphTimes(index: Int, text: String) -> [(start: Double, end: Double, word: Int)] {
        guard ranges.indices.contains(index) else { return [] }
        let texts = lines[index][member: "words"].listValue
        if words.indices.contains(index), words[index].count == texts.count, !texts.isEmpty,
           texts.map({ $0[member: "text"].textValue }).joined() == text {
            var result: [(start: Double, end: Double, word: Int)] = []
            for (number, (word, entry)) in zip(words[index], texts).enumerated() {
                let count = entry[member: "text"].textValue.count
                let step = (word.end - word.start) / Double(max(1, count))
                for k in 0..<count { result.append((word.start + step * Double(k), word.start + step * Double(k + 1), number)) }
            }
            return result
        }
        let range = ranges[index], count = text.count
        let step = (range.end - range.start) / Double(max(1, count))
        return (0..<count).map { index in
            let start = range.start + step * Double(index)
            return (start, start + step, 0)
        }
    }

    func value(_ key: String, time: Double) -> SkinValue {
        let index = currentIndex(at: time)
        switch key {
        case "lyrics.currentIndex": return .number(Double(index))
        case "lyrics.current": return lines.indices.contains(index) ? lines[index] : .null
        case "lyrics.previous": return lines.indices.contains(index - 1) ? lines[index - 1] : .null
        case "lyrics.next": return lines.indices.contains(index + 1) ? lines[index + 1] : .null
        case "lyrics.upcoming": return .list(Array(lines.dropFirst(max(0, index + 1)).prefix(3)))
        case "lyrics.recent": return .list(index > 0 ? Array(lines[max(0, index - 3)..<index]) : [])
        case "lyrics.lineProgress": return .number(progress(index: index, time: time))
        case "lyrics.wordIndex", "lyrics.wordProgress":
            guard words.indices.contains(index) else { return .number(key == "lyrics.wordIndex" ? -1 : 0) }
            let lineWords = words[index]
            // Spaces are never sung, so the current word is the last sung word before them.
            let wordIndex = (lineWords.lastIndex { !$0.blank && $0.start <= time }) ?? -1
            if key == "lyrics.wordIndex" { return .number(Double(wordIndex)) }
            guard lineWords.indices.contains(wordIndex) else { return .number(0) }
            let word = lineWords[wordIndex]
            return .number(word.end > word.start ? ((time - word.start) / (word.end - word.start)).clamped01 : 1)
        case "lyrics.isInterlude", "lyrics.interludeProgress":
            let gap = interlude(time: time)
            if key == "lyrics.isInterlude" { return .boolean(gap != nil) }
            return .number(gap ?? 0)
        case "lyrics.songPart": return .text(songParts.indices.contains(index) ? songParts[index] : "")
        default: return .null
        }
    }

    /// A gap starts at the union of all prior voices, not at the end
    /// of the most recently started line. Never synthesize an outro gap.
    private func interlude(time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let probe = time + probeOffset
        var low = 0, high = interludes.count
        while low < high {
            let mid = (low + high) / 2
            if interludes[mid].range.start <= probe { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let gap = interludes[low - 1].range
        guard gap.contains(probe), let duration = gap.duration, duration > 0 else { return nil }
        // Probe markers slightly ahead in adaptive mode, but test voices at
        // the actual time: an active vocal is never an interlude.
        low = 0
        high = vocalCoverage.count
        while low < high {
            let mid = (low + high) / 2
            if vocalCoverage[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        if low > 0, time < vocalCoverage[low - 1].end { return nil }
        return ((probe - gap.start) / duration).clamped01
    }
}

// MARK: - Audio

/// The scene's latest analysis frame. The host feeds it while a visible node reads audio and
/// live audio (local or captured external) is running; otherwise external sources report unavailable.
@MainActor
public final class SkinSceneAudio {
    public enum Availability: String {
        case inactive
        case localAudio
        case externalAudio
        case externalAudioUnavailable

        public var isLiveAudio: Bool {
            self == .localAudio || self == .externalAudio
        }
    }

    public var availability = Availability.inactive

    private var magnitudes: [Float] = []
    private var pcm: [Float] = []
    private var sampleRate: Double = 44_100
    private var fftSize = 2048
    private var timestamp: Double = 0
    private var rms: Double = 0, peak: Double = 0, fastRMS: Double = 0, fastPeak: Double = 0
    private var ledLevel: Double = 0
    private var leds: [Double] = []
    private var lastPulledGeneration: UInt64 = 0

    private var smoothed: [String: [Double]] = [:]
    private var smoothedAt: [String: Double] = [:]
    private var bassAverage: Double = 0
    private var lastBeat: Double = -10
    private var lastBeatCheck: Double = 0

    static let bands: [String: (low: Double, high: Double)] = [
        "audio.bass": (20, 150), "audio.lowMid": (150, 400), "audio.mid": (400, 1200),
        "audio.vocal": (1000, 3500), "audio.treble": (3500, 16_000),
    ]

    public func clear() {
        magnitudes = []; pcm = []
        rms = 0; peak = 0; fastRMS = 0; fastPeak = 0; ledLevel = 0; leds = []
        lastPulledGeneration = 0
    }

    /// Direct zero-backlog pull from `AudioAnalysisHub` on display/Metal render ticks.
    public func pullLatestFromHubIfNeeded() {
        guard availability.isLiveAudio,
              let frame = AudioAnalysisHub.shared.latestAnalysisData() else {
            return
        }
        let gen = frame.timingStamp.generation
        if gen > 0 && gen == lastPulledGeneration {
            return
        }
        if gen > 0 {
            lastPulledGeneration = gen
        }
        receive(
            magnitudes: frame.magnitudes,
            pcm: frame.pcmSamples,
            sampleRate: Double(frame.sampleRate),
            fftSize: frame.fftSize,
            rms: Double(frame.rms),
            peak: Double(frame.peak),
            fastRMS: Double(frame.fastRMS),
            fastPeak: Double(frame.fastPeak)
        )
        if gen > 0 {
            AudioPipelineLatencyTracker.shared.recordRenderConsumed(stamp: frame.timingStamp)
        }
    }

    /// `magnitudes` are FFT power bins of `fftSize`, `pcm` the analysis window in −1…1.
    func receive(magnitudes: [Float], pcm: [Float], sampleRate: Double, fftSize: Int,
                 rms: Double, peak: Double, fastRMS: Double, fastPeak: Double) {
        timestamp = Date.timeIntervalSinceReferenceDate
        self.magnitudes = magnitudes
        self.pcm = pcm
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.rms = rms; self.peak = peak
        self.fastRMS = fastRMS; self.fastPeak = fastPeak
    }

    public func receiveMeter(level: Double, leds: [Double]) {
        ledLevel = level
        self.leds = leds
    }

    func receiveSynthetic(magnitudes: [Float], pcm: [Float], level: Double) {
        availability = .localAudio
        self.magnitudes = magnitudes
        self.pcm = pcm
        rms = level * 0.3; peak = level * 0.6; fastRMS = rms; fastPeak = peak
        ledLevel = level
        leds = (0..<12).map { Double($0) / 12 < level ? 1 : 0 }
    }

    func value(_ key: String, now: Double) -> SkinValue {
        pullLatestFromHubIfNeeded()
        switch key {
        case "audio.available": return .boolean(availability.isLiveAudio)
        case "audio.availability": return .text(availability.rawValue)
        case "audio.rms": return .number(rms)
        case "audio.peak": return .number(peak)
        case "audio.fastRMS": return .number(fastRMS)
        case "audio.fastPeak": return .number(fastPeak)
        case "audio.level": return .number(smooth(key, [Self.loudness(fastRMS)], now: now)[0])
        case "audio.sampleRate": return .number(sampleRate)
        case "audio.pcm": return .list(pcm.map { .number(Double($0)) })
        case "audio.fft": return .list(magnitudes.map { .number(Double($0)) })
        case "audio.windowLength": return .number(Double(pcm.count))
        case "audio.timestamp": return .number(timestamp)
        case "audio.fftSize": return .number(Double(fftSize))
        case "audio.ledLevel": return .number(ledLevel)
        case "audio.leds": return .list(leds.map { .number($0) })
        case "audio.beat": return .number(beat(now: now))
        default:
            guard let range = Self.bands[key] else { return .null }
            return .number(band(lowHz: range.low, highHz: range.high, now: now))
        }
    }

    func band(lowHz: Double, highHz: Double, now: Double) -> Double {
        pullLatestFromHubIfNeeded()
        let key = "band.\(lowHz).\(highHz)"
        return smooth(key, [energy(lowHz, highHz)], now: now)[0]
    }

    func spectrum(count: Int, lowHz: Double, highHz: Double, now: Double) -> [Double] {
        pullLatestFromHubIfNeeded()
        let low = max(10, min(lowHz, highHz - 1)), high = max(low + 1, highHz)
        let ratio = high / low
        let targets = (0..<count).map { index -> Double in
            let start = low * pow(ratio, Double(index) / Double(count))
            let end = low * pow(ratio, Double(index + 1) / Double(count))
            return energy(start, end)
        }
        return smooth("spectrum.\(count).\(low).\(high)", targets, now: now)
    }

    func waveform(count: Int) -> [Double] {
        pullLatestFromHubIfNeeded()
        guard !pcm.isEmpty else { return Array(repeating: 0, count: count) }
        let chunk = max(1, pcm.count / count)
        return (0..<count).map { index in
            let start = index * chunk
            guard start < pcm.count else { return 0 }
            let slice = pcm[start..<min(pcm.count, start + chunk)]
            let extreme = slice.max { abs($0) < abs($1) } ?? 0
            return Double(max(-1, min(1, extreme)))
        }
    }

    /// Band energy in dBFS mapped from -72...-12 to 0...1, as the DSP spectrum card does.
    private func energy(_ lowHz: Double, _ highHz: Double) -> Double {
        guard !magnitudes.isEmpty, sampleRate > 0 else { return 0 }
        let binWidth = sampleRate / Double(fftSize)
        guard binWidth > 0, binWidth.isFinite else { return 0 }
        let first = max(1, Int(min(sampleRate / 2, max(0, lowHz)) / binWidth))
        let last = min(magnitudes.count - 1, max(first, Int(min(sampleRate / 2, max(0, highHz)) / binWidth)))
        guard first <= last else { return 0 }
        var sum: Float = 0
        for index in first...last { sum += magnitudes[index] }
        let decibels = 10 * log10(Double(max(sum, 1e-12))) - 20 * log10(Double(fftSize) / 2)
        return ((decibels + 72) / 60).clamped01
    }

    private static func loudness(_ linear: Double) -> Double {
        let decibels = 20 * log10(max(linear, 1e-6))
        return ((decibels + 54) / 48).clamped01
    }

    /// Fast attack, slower release, advanced once per display frame for each requested shape.
    private func smooth(_ key: String, _ targets: [Double], now: Double) -> [Double] {
        var values = smoothed[key] ?? targets
        if values.count != targets.count { values = targets }
        let last = smoothedAt[key] ?? now
        guard now != last || smoothed[key] == nil else { return values }
        let dt = min(0.1, max(0, now - last))
        for index in values.indices {
            let rate = targets[index] > values[index] ? 28.0 : 9.0
            values[index] += (targets[index] - values[index]) * (1 - exp(-dt * rate))
        }
        smoothed[key] = values
        smoothedAt[key] = now
        return values
    }

    private func beat(now: Double) -> Double {
        if now - lastBeatCheck > 1.0 / 120 {
            let bass = energy(20, 150)
            if bass > bassAverage * 1.25 + 0.06, now - lastBeat > 0.2 { lastBeat = now }
            bassAverage += (bass - bassAverage) * 0.04
            lastBeatCheck = now
        }
        return exp(-(now - lastBeat) * 6)
    }
}

/// Every capability string the host implements, for `has()` and manifest `requires`.
public enum SkinHostCapabilities {
    static let nodes: Set<String> = [
        "scene@2", "layout@1", "scroll@1", "text@1", "image@1", "shape@1", "gradient@1", "symbol@1", "repeat@1",
        "visualizer.spectrum@1", "visualizer.waveform@1", "visualizer.meter@1", "lyricLine@1",
        "material@1", "glass@1", "blend@1", "mask@1", "filters@1", "effects@1",
        "shader@1", "particles@1", "video@1", "fonts@1", "animation@1", "keyframes@1",
        "state@1", "events@1", "gestures@1", "actions@1", "components@1", "templates@1", "styles@1",
        "audio.spectrum@1", "lyrics.native@1", "glyphMotion@1", "fog@1", "camera@1", "stroke@1",
        "scripts@1", "comet@1", "render.gpu@1", "filters.lut@1", "filters.bokeh@1", "filters.fov@1",
        "filters.heat@1", "render.gpu.shader@1",
    ]

    public static var all: Set<String> {
        SkinDataSchema.capabilities.union(nodes).union(SkinComponentContract.capabilities).union(["params@1", "state@1"])
    }
}
