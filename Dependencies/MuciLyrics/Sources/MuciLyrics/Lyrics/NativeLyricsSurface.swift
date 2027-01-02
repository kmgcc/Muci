//
//  NativeLyricsSurface.swift
//  myPlayer2
//
//  App adapter for the standalone MelismaKit package.
//
//  The package owns TTML parsing, layout and animation. This file only maps
//  player state/theme values to the package and owns one surface per visible
//  AppKit role. Keeping this boundary small lets MelismaKit remain usable
//  outside the player without importing Track, AppSettings or ThemeStore.
//

import AppKit
import Foundation
import MelismaKit
import MelismaModel
import MelismaTTML
import MuciFoundation
import MuciModels
import MuciTheme
import SwiftUI

@MainActor
public final class NativeLyricsSurface: NSObject {
    let role: LyricsSurfaceRole
    public let view: LyricsView

    var onSeek: ((Double) -> Void)?
    private(set) var lastError: Error?
    private(set) var lastTTML = ""
    private(set) var lastTrackID: UUID?
    // Keep the input identity separate from the last successfully decoded
    // document. This preserves the old failure boundary: a repeatedly
    // delivered invalid payload is reported once while the last valid view
    // remains on screen.
    private var lastInputTTML = ""
    private var lastInputTrackID: UUID?
    private(set) var currentTime = 0.0
    private(set) var isPlaying = false
    private(set) var pendingClickSeek = false
    private struct DecodedDocument {
        let trackID: UUID?
        let text: String
        let document: LyricsDocument
    }
    // Keep the current and previous documents for replay and adjacent-track
    // switches. Exact source text is part of the key so edits cannot reuse a
    // document decoded from older lyrics for the same track.
    private var decodedDocuments: [DecodedDocument] = []
    private struct EntryDiagnostics {
        let started: CFTimeInterval
        let initialLayouts: Int
        let initialGlyphMisses: Int
        var previousFrame: CFTimeInterval?
        var frames = 0
        var maxRenderMs = 0.0
        var maxGapMs = 0.0
        var over8ms = 0
        var over16ms = 0
    }
    private var entryDiagnostics: EntryDiagnostics?

    init(role: LyricsSurfaceRole) {
        self.role = role
        self.view = LyricsView(frame: .zero)
        super.init()

        // All of Muci's hosts draw the artwork outside the lyric Metal canvas.
        // Surface blending belongs to that outer host, not a transparent texture.
        view.defersSurfaceBlendToHost = true
        // The ink is SDR and the kit still blends, blurs and glows in 16-bit
        // float; only the dithered result on the layer is 8-bit, at half the size.
        view.prefersCompactDrawable = true
        view.configuration = NativeLyricsSurfaceManager.applyingLineVisibilityPreferences(
            NativeLyricsConfigurationMapper.base(role: role)
        )
        // A surface may be configured or receive a snapshot before a host is
        // visible. Activation is the only operation that starts frame delivery.
        view.automaticDisplayUpdates = false

        if DebugUIHooks.diagnosticsEnabled {
            view.onFrame = { [weak self] frame in self?.recordEntryFrame(frame) }
        }

        view.onLineTap = { [weak self] event in
            guard let self, let onSeek = self.onSeek else { return }
            self.pendingClickSeek = true
            onSeek(event.seekTime)
        }

        view.copyLyricsMenuTitle = NSLocalizedString("lyrics.menu.copy", comment: "Copy the clicked lyric line")
        // Kit's built-in toggles return both *effective* values after mutating
        // the view. One may be false only because of the skin. Keep the native
        // copy command, but send one preference change to the App at a time.
        view.showsRowVisibilityMenuItems = false
        view.contextMenuProvider = { [weak self] _ in self?.lineVisibilityMenuItems() ?? [] }
    }

    private func lineVisibilityMenuItems() -> [NSMenuItem] {
        guard let groups = view.document?.groups else { return [] }
        let allowed = NativeLyricsSurfaceManager.shared.contentBeforeUserVisibility(for: role)
        var translation = false
        var romanization = false
        for group in groups {
            for line in [group.main, group.background].compactMap({ $0 }) {
                translation = translation || line.translations.contains {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                romanization = romanization || line.romanizations.contains {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } || line.words.contains { !$0.romanization.isEmpty }
            }
            if translation && romanization { break }
        }
        var items: [NSMenuItem] = []
        func add(_ title: String, _ selector: Selector, isOn: Bool) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.state = isOn ? .on : .off
            items.append(item)
        }
        if translation && allowed.showsTranslation {
            add(NSLocalizedString("lyrics.menu.show_translation", comment: "Toggle the translation line"),
                #selector(toggleTranslationLine), isOn: AppSettings.shared.lyricsShowTranslation)
        }
        if romanization && allowed.showsRomanization {
            add(NSLocalizedString("lyrics.menu.show_romanization", comment: "Toggle the pronunciation line"),
                #selector(toggleRomanizationLine), isOn: AppSettings.shared.lyricsShowRomanization)
        }
        return items
    }

    @objc private func toggleTranslationLine() {
        AppSettings.shared.lyricsShowTranslation.toggle()
    }

    @objc private func toggleRomanizationLine() {
        AppSettings.shared.lyricsShowRomanization.toggle()
    }

    public var isReady: Bool { lastError == nil }

    public var isRenderingActive: Bool { view.automaticDisplayUpdates }

    public func setRenderingActive(_ active: Bool) {
        let wasActive = view.automaticDisplayUpdates
        if active {
            // A surface can be reattached to a fullscreen host without a
            // matching mouse-exit event. Reset the transient hover gate before
            // the first frame so inactive-row blur is not lost on re-entry.
            view.setPointerInside(false)
            if !wasActive { view.prepareWakeEntryAnimation() }
        }
        guard wasActive != active else { return }
        view.automaticDisplayUpdates = active
    }

    func apply(configuration: LyricsConfiguration) {
        var resolved = configuration
        if resolved.performance.cacheBudgetBytes > role.glyphCacheBudgetBytes {
            resolved.performance.cacheBudgetBytes = role.glyphCacheBudgetBytes
        }
        if view.configuration != resolved { view.configuration = resolved }
    }

    public func applyTrack(
        trackID: UUID?,
        ttml: String?,
        currentTime: Double,
        isPlaying: Bool,
        mediaDuration: Double? = nil,
        forceLyricsReload: Bool = false
    ) {
        let rawText = ttml ?? ""
        let rawChanged = trackID != lastInputTrackID || rawText != lastInputTTML
        let nextTime = currentTime.isFinite ? max(0, currentTime) : 0
        let sameValidDocument = !rawChanged
            && lastError == nil
            && view.document != nil
            && lastTrackID == trackID
            && lastTTML == rawText
        let isSameTrackReplay = forceLyricsReload
            && sameValidDocument
            && self.currentTime > 1.0
            && nextTime < 0.2
        // Once a paused surface is bound to a track, its own clock is the
        // authority for its position. A same-track document refresh (sidecar
        // arrival, lyric edit, theme/config reload) can carry a transport sample
        // from the pause fade, and must not replace that frozen position.
        // Explicit seeks use setCurrentTime(force:) / synchronize(seek:), track
        // changes install at the new track's time, and activation reconciles
        // its snapshot before calling applyTrack.
        let keepsPausedTime = !isPlaying
            && !self.isPlaying
            && lastError == nil
            && lastTrackID == trackID
            && lastInputTrackID == trackID
        let effectiveTime = keepsPausedTime ? self.currentTime : nextTime
        // A repeated playing snapshot is not a user seek. Marking it as one
        // resets Kit's progress through the current interlude. A paused reveal
        // on a different track or after activation still reconciles its time.
        let forcedSeek = forceLyricsReload && !isPlaying && !keepsPausedTime
            && nextTime != self.currentTime
        let shouldReload = rawChanged || isSameTrackReplay || (forceLyricsReload && !sameValidDocument)
        guard shouldReload else {
            if sameValidDocument { view.setMediaDuration(mediaDuration) }
            // Repeated force-refresh callbacks are common during a track/mode
            // transition. Keep the existing document (and its interlude
            // entrance state) and only rebase the clock when the requested
            // media position actually moved. This prevents a second forced
            // callback from replaying the intro dots halfway through.
            synchronize(time: effectiveTime, playing: isPlaying, seek: forcedSeek)
            return
        }

        if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.currentTime = effectiveTime
            self.isPlaying = isPlaying
            lastInputTTML = rawText
            lastInputTrackID = trackID
            entryDiagnostics = nil
            // `clear` queues an empty frame and already drops the glyph cache,
            // layout and groups. Releasing the renderer here immediately pauses
            // the queue and discards that pending frame, leaving the previous
            // track's last drawable on screen until something else renders.
            clearDocument(time: self.currentTime, playing: isPlaying)
            lastError = nil
            lastTTML = ""
            lastTrackID = trackID
            pendingClickSeek = false
            return
        }

        do {
            let installStart = CACurrentMediaTime()
            let decoded: LyricsDocument
            let cacheHit: Bool
            if let index = decodedDocuments.firstIndex(where: { $0.trackID == trackID && $0.text == rawText }) {
                let cached = decodedDocuments.remove(at: index)
                decodedDocuments.insert(cached, at: 0)
                decoded = cached.document
                cacheHit = true
            } else {
                decoded = try TTMLDecoder().decode(Data(rawText.utf8))
                decodedDocuments.insert(DecodedDocument(trackID: trackID, text: rawText, document: decoded), at: 0)
                if decodedDocuments.count > 2 { decodedDocuments.removeLast() }
                cacheHit = false
            }
            let decodeEnd = CACurrentMediaTime()
            let previousFrame = view.lastFrame
            // `install(document:)` already tears the previous document down
            // (groups, cache, layout) and re-arms the display link. Calling
            // `releaseRenderingResources()` first repeated that teardown and
            // invalidated the display link, so every track switch paid for the
            // layer tree twice and then rebuilt it. The document is swapped
            // atomically by `install`, so the old surface also stays intact if
            // the new document is rejected later.
            if DebugUIHooks.diagnosticsEnabled {
                entryDiagnostics = EntryDiagnostics(
                    started: decodeEnd,
                    initialLayouts: previousFrame?.layoutCount ?? 0,
                    initialGlyphMisses: previousFrame?.glyphCacheMisses ?? 0
                )
            }
            view.install(
                document: decoded,
                mediaDuration: mediaDuration,
                time: effectiveTime,
                playing: isPlaying
            )
            let installEnd = CACurrentMediaTime()
            DebugUIHooks.record(String(
                format: "lyrics-install role=%@ decode=%.1fms install=%.1fms cache=%@",
                role.rawValue,
                (decodeEnd - installStart) * 1000,
                (installEnd - decodeEnd) * 1000,
                cacheHit ? "hit" : "miss"
            ))
            self.currentTime = effectiveTime
            self.isPlaying = isPlaying
            lastInputTTML = rawText
            lastInputTrackID = trackID
            lastError = nil
            lastTTML = rawText
            lastTrackID = trackID
        } catch is CancellationError {
            // A cancelled caller is not a rejected document. Leave the input
            // identity untouched so the next snapshot or activation retries the
            // new track, instead of remembering it as a bad payload while the
            // previous track's lyrics remain on screen.
            return
        } catch {
            entryDiagnostics = nil
            self.currentTime = effectiveTime
            self.isPlaying = isPlaying
            lastInputTTML = rawText
            lastInputTrackID = trackID
            lastError = error
            Log.error(
                "Native lyrics TTML rejected role=\(role.rawValue): \(error.localizedDescription)",
                category: .lyrics
            )
            if lastTrackID != trackID {
                // The document on screen belongs to another track. Keeping it
                // would present the previous song's lyrics under the new track.
                clearDocument(time: effectiveTime, playing: isPlaying)
                lastTTML = ""
                lastTrackID = trackID
            } else {
                // Same-track refresh: keep the last valid document visible.
                view.synchronize(
                    time: self.currentTime,
                    playing: isPlaying,
                    seek: true,
                    motion: .immediate
                )
            }
        }
        pendingClickSeek = false
    }

    private func clearDocument(time: Double, playing: Bool) {
        let hadDocument = view.document != nil
        view.clear(time: time, playing: playing)
        // A view that left its window or was switched off has a paused queue,
        // which drops the empty frame, and only a document resumes it. Letting
        // go of the drawables clears the screen instead.
        guard hadDocument, !isRenderingActive || view.window == nil else { return }
        view.releaseRenderingResources()
    }

    private func recordEntryFrame(_ frame: LyricsFrame) {
        guard var metrics = entryDiagnostics else { return }
        let now = CACurrentMediaTime()
        metrics.frames += 1
        metrics.maxRenderMs = max(metrics.maxRenderMs, frame.renderMilliseconds)
        if let previous = metrics.previousFrame {
            metrics.maxGapMs = max(metrics.maxGapMs, (now - previous) * 1000)
        }
        metrics.previousFrame = now
        if frame.renderMilliseconds > 8.33 { metrics.over8ms += 1 }
        if frame.renderMilliseconds > 16.67 { metrics.over16ms += 1 }
        if now - metrics.started >= 2 {
            entryDiagnostics = nil
            DebugUIHooks.record(String(
                format: "lyrics-entry role=%@ frames=%d maxRender=%.1fms maxCallbackGap=%.1fms over8ms=%d over16ms=%d layouts=%d glyphMisses=%d",
                role.rawValue, metrics.frames, metrics.maxRenderMs, metrics.maxGapMs,
                metrics.over8ms, metrics.over16ms,
                max(0, frame.layoutCount - metrics.initialLayouts),
                max(0, frame.glyphCacheMisses - metrics.initialGlyphMisses)
            ))
        } else {
            entryDiagnostics = metrics
        }
    }

    func synchronize(
        time: Double,
        playing: Bool,
        seek: Bool = false,
        motion: LyricsSeekMotion = .immediate
    ) {
        guard time.isFinite else { return }
        let hostTime = CACurrentMediaTime()
        let requestedTime = max(0, time)
        let playbackTransition = self.isPlaying != playing
        let clickSeek = pendingClickSeek
        pendingClickSeek = false
        // While paused, ordinary transport callbacks are not seeks. They can
        // still contain the last pre-pause sample and must not rebase the
        // already-frozen lyric clock. Explicit seeks and a real pause/resume
        // transition remain allowed through the normal clock path.
        let effectiveRequestedTime = !playing && !playbackTransition && !seek && !clickSeek
            ? currentTime
            : requestedTime
        synchronizeClock(
            time: effectiveRequestedTime, playing: playing, seek: seek || clickSeek,
            motion: clickSeek ? .cascade : motion, hostTime: hostTime
        )
    }

    private func synchronizeClock(
        time: Double, playing: Bool, seek: Bool = false,
        motion: LyricsSeekMotion = .immediate, hostTime: Double
    ) {
        if playing && !isPlaying && !seek && time != currentTime {
            // The kit ignores near timestamps on a play-state edge, and small
            // backward samples while running. Accept the authoritative sample
            // while still paused, then start at the same host instant. Neither
            // call requests a visual seek; real discontinuities remain the
            // kit's decision. Both calls precede the next display tick.
            view.synchronize(time: time, playing: false, hostTime: hostTime)
        }
        currentTime = view.synchronize(time: time, playing: playing, seek: seek, motion: motion, hostTime: hostTime)
        isPlaying = playing
    }

    public func setCurrentTime(
        _ time: Double,
        force: Bool = false,
        playing: Bool? = nil,
        motion: LyricsSeekMotion = .immediate
    ) {
        guard time.isFinite else { return }
        // The transport owns the clock. Re-assert its play state before the
        // time guard so a surface cannot keep running on its own when the
        // sample that was supposed to pause it never arrived.
        if let playing, playing != isPlaying {
            setPlaying(playing, at: force ? nil : time)
        }
        guard force || abs(time - currentTime) >= 0.001 || pendingClickSeek else { return }
        // A forced update is used for an explicit seek/reveal (for example
        // when the fullscreen surface is brought back on screen). Preserve
        // that intent all the way through the native clock so a stale
        // low-frequency playback sample cannot be mistaken for the seek.
        synchronize(time: time, playing: playing ?? isPlaying, seek: force, motion: motion)
    }

    public func setPlaying(
        _ playing: Bool, at transportTime: Double? = nil,
        force: Bool = false, hostTime: Double = CACurrentMediaTime()
    ) {
        guard force || playing != isPlaying else { return }
        // A line tap owns the next time update (and its cascade).
        let time = !pendingClickSeek && playing != isPlaying
            ? transportTime.flatMap { $0.isFinite ? max(0, $0) : nil } : nil
        synchronizeClock(time: time ?? currentTime, playing: playing, hostTime: hostTime)
    }

    public func followCurrentLyrics() {
        view.followCurrentLyrics()
    }

    func setPointerInside(_ inside: Bool) {
        view.setPointerInside(inside)
    }

    public func setMouseInteractionSuppressed(_ suppressed: Bool) {
        // Keep the gate in the native view itself. Clearing hover once is not
        // sufficient: the next mouse-moved event would otherwise make a lyric
        // surface under the mini-player clear its blur again.
        view.setPointerInteractionSuppressed(suppressed)
    }

    public func releaseRenderingResources() {
        view.releaseRenderingResources()
    }

    /// At fullscreen size the drawables hold several times what the renderer
    /// does, and the kit frees both. A view on screen keeps them, since its last
    /// frame is what the host shows; a view that comes back draws itself again.
    func releaseRenderingResourcesIfOffscreen() {
        guard view.window == nil || view.isHiddenOrHasHiddenAncestor else { return }
        view.releaseRenderingResources()
    }

    func trimTransientResources() {
        decodedDocuments.removeAll()
        view.pruneTransientCaches()
    }

    /// Rebuild the Metal scene and re-arm frame delivery in place.
    /// `releaseRenderingResources()` drops drawing resources and invalidates the
    /// display link; while playback is idle nothing ticks afterwards, so a
    /// surface that lost its layers stays blank until the next transport
    /// update. Host-level changes (skin switch, host remount, memory reclaim)
    /// use this to bring a visible surface back without a fullscreen re-entry.
    public func reassertRendering() {
        guard isRenderingActive, view.document != nil else { return }
        view.render(at: CACurrentMediaTime())
        synchronize(time: currentTime, playing: isPlaying)
    }

    func shutdown() {
        decodedDocuments.removeAll()
        setRenderingActive(false)
        view.releaseRenderingResources()
        onSeek = nil
    }
}

@MainActor
public final class NativeLyricsSurfaceManager {
    public static let shared = NativeLyricsSurfaceManager()

    private struct PlaybackSnapshot {
        var trackID: UUID?
        var ttml = ""
        var time = 0.0
        var playing = false
        var mediaDuration: Double?
    }

    private var surfaces: [LyricsSurfaceRole: NativeLyricsSurface] = [:]
    private var configurations: [LyricsSurfaceRole: LyricsConfiguration] = [:]
    private var baseConfigurations: [LyricsSurfaceRole: LyricsConfiguration] = [:]
    private var baseThemePalette: ThemePalette?
    private struct ParsedSceneOverride {
        let rawJSON: String
        let values: [String: Any]
        let reduceMotion: Bool
    }
    private var sceneConfigurationOverrides: [LyricsSurfaceRole: ParsedSceneOverride] = [:]
    private var sceneConfigurationOwners: [LyricsSurfaceRole: UUID] = [:]
    private var seekHandlers: [LyricsSurfaceRole: (Double) -> Void] = [:]
    private var activeRoles: Set<LyricsSurfaceRole> = []
    // Scene hosts own a role only while their lyrics slot is visible. The
    // fullscreen host itself (appearance / skin-change reassert) takes
    // ownership without a scene token, so a teardown or initial visibility
    // callback from a replaced scene host cannot switch the shared surface
    // off after its successor has mounted.
    private var sceneRoleOwners: [LyricsSurfaceRole: UUID] = [:]
    private var renderingResourceReleaseTasks: [LyricsSurfaceRole: Task<Void, Never>] = [:]
    private var snapshot = PlaybackSnapshot()
    public let documentPublication = NativeLyricsDocumentPublication()
    private var consumerDocumentTTML: String?
    private var consumerDocument: LyricsDocument?

    private init() {}

    public func surface(for role: LyricsSurfaceRole) -> NativeLyricsSurface {
        if let surface = surfaces[role] { return surface }
        if configurations[role] == nil, let baseThemePalette {
            applyPalette(baseThemePalette, for: role)
        }
        let surface = NativeLyricsSurface(role: role)
        if let configuration = configurations[role], activeRoles.contains(role) {
            surface.apply(configuration: configuration)
        }
        if role.receivesSharedPlaybackSnapshot, activeRoles.contains(role) {
            surface.applyTrack(
                trackID: snapshot.trackID,
                ttml: snapshot.ttml,
                currentTime: snapshot.time,
                isPlaying: snapshot.playing,
                mediaDuration: snapshot.mediaDuration,
                forceLyricsReload: true
            )
        }
        surface.onSeek = seekHandlers[role]
        surface.setRenderingActive(activeRoles.contains(role))
        surfaces[role] = surface
        return surface
    }

    public func existingSurface(for role: LyricsSurfaceRole) -> NativeLyricsSurface? {
        surfaces[role]
    }

    var currentPlaybackTime: Double { snapshot.time }
    public var currentTrackID: UUID? { snapshot.trackID }
    public var currentTTML: String { snapshot.ttml }
    public var currentMediaDuration: Double? { snapshot.mediaDuration }

    /// Reuse the renderer's original source, not the presentation timeline.
    /// A rejected edit must not expose a valid but stale surface document.
    public func cachedDocument(matching ttml: String) -> LyricsDocument? {
        if consumerDocumentTTML == ttml { return consumerDocument }
        guard ttml == snapshot.ttml else { return nil }
        return surfaces.values.first(where: {
            $0.lastTTML == ttml && $0.lastTrackID == snapshot.trackID && $0.lastError == nil
        })?.view.document
    }

    /// A fully self-drawn skin may be the only reader. Do not parse XML from
    /// SwiftUI body or create a second LyricsView to obtain a document.
    public func documentForConsumers() async -> LyricsDocument? {
        let ttml = snapshot.ttml
        guard !ttml.isEmpty, !Task.isCancelled else { return nil }
        if let document = cachedDocument(matching: ttml) { return document }
        if consumerDocumentTTML == ttml { return nil } // Already rejected.
        let document: LyricsDocument?
        do {
            document = try await TTMLDecoder().decodeAsync(Data(ttml.utf8))
        } catch is CancellationError {
            return nil
        } catch {
            guard snapshot.ttml == ttml, !Task.isCancelled else { return nil }
            Log.error("Skin TTML rejected: \(error.localizedDescription)", category: .lyrics)
            document = nil
        }
        guard snapshot.ttml == ttml, !Task.isCancelled else { return nil }
        consumerDocumentTTML = ttml
        consumerDocument = document
        return document
    }

    public func configurationForConsumers(role: LyricsSurfaceRole) -> LyricsConfiguration {
        configurations[role] ?? Self.applyingLineVisibilityPreferences(
            NativeLyricsConfigurationMapper.base(role: role)
        )
    }

    static func applyingLineVisibilityPreferences(_ configuration: LyricsConfiguration) -> LyricsConfiguration {
        var resolved = configuration
        let settings = AppSettings.shared
        resolved.content.showsTranslation = resolved.content.showsTranslation && settings.lyricsShowTranslation
        resolved.content.showsRomanization = resolved.content.showsRomanization && settings.lyricsShowRomanization
        return resolved
    }

    /// `sceneOwner` is the scene host's identity token when a scene lyrics
    /// slot activates its role. `nil` is the app host's own activation
    /// (fullscreen appear/reassert, window panel); it takes ownership back.
    public func activate(role: LyricsSurfaceRole, sceneOwner: UUID? = nil) {
        sceneRoleOwners[role] = sceneOwner
        renderingResourceReleaseTasks.removeValue(forKey: role)?.cancel()
        if let surface = surfaces[role] {
            if let configuration = configurations[role] {
                surface.apply(configuration: configuration)
            }
            if role.receivesSharedPlaybackSnapshot {
                // Reactivation is an explicit reconciliation point: the transport
                // can move while the surface is hidden. Reconcile a paused
                // surface's time first so applyTrack sees the snapshot time as
                // its frozen position instead of ignoring it as a stale sample.
                if !snapshot.playing, snapshot.time != surface.currentTime {
                    surface.setCurrentTime(snapshot.time, force: true, playing: false)
                }
                surface.applyTrack(
                    trackID: snapshot.trackID,
                    ttml: snapshot.ttml,
                    currentTime: snapshot.time,
                    isPlaying: snapshot.playing,
                    mediaDuration: snapshot.mediaDuration,
                    // Reactivation must replay a paused seek too. Ordinary
                    // paused transport samples are intentionally ignored by
                    // NativeLyricsSurface, so mark this snapshot as an explicit
                    // time reconciliation after the surface was inactive.
                    forceLyricsReload: true
                )
            }
            activeRoles.insert(role)
            surface.setRenderingActive(true)
            return
        }
        activeRoles.insert(role)
        _ = surface(for: role)
    }

    public func deactivate(role: LyricsSurfaceRole) {
        sceneRoleOwners[role] = nil
        deactivateRole(role)
    }

    /// A scene host may release the role only while it is still the active
    /// owner. An outgoing host's teardown, or a freshly rebuilt scene whose
    /// lyrics configuration is still unknown on its first frame, must not
    /// switch off a surface that its successor or the fullscreen host already
    /// claimed (that stale deactivate left fullscreen without lyrics until the
    /// next fullscreen entry).
    public func deactivate(role: LyricsSurfaceRole, sceneOwner: UUID) {
        guard sceneRoleOwners[role] == sceneOwner else { return }
        sceneRoleOwners[role] = nil
        deactivateRole(role)
    }

    private func deactivateRole(_ role: LyricsSurfaceRole) {
        activeRoles.remove(role)
        renderingResourceReleaseTasks.removeValue(forKey: role)?.cancel()
        guard let surface = surfaces[role] else { return }
        surface.setRenderingActive(false)
        guard role.persistsState else {
            surfaces.removeValue(forKey: role)?.shutdown()
            return
        }
        renderingResourceReleaseTasks[role] = Task { [weak self, weak surface] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  let surface,
                  !self.activeRoles.contains(role) else { return }
            surface.releaseRenderingResources()
            self.renderingResourceReleaseTasks[role] = nil
        }
    }

    /// Called when a host gives a surface's view up. The role can stay active
    /// without a view on screen, as when a fullscreen skin draws its own lyrics,
    /// so this does not wait for `deactivate`. Hosts swap the view between
    /// containers within a frame; only one that stays away lets go.
    public func viewWasDetached(_ view: NSView) {
        guard let surface = surfaces.values.first(where: { $0.view === view }) else { return }
        Task { [weak surface] in
            try? await Task.sleep(for: .milliseconds(500))
            surface?.releaseRenderingResourcesIfOffscreen()
        }
    }

    public func purgeInactiveRenderingResources() {
        for (role, surface) in surfaces {
            guard !activeRoles.contains(role) else { continue }
            // A surface whose view is still on screen keeps its rendering resources.
            // Releasing it paints the visible host blank, and while playback is
            // idle nothing re-renders it afterwards.
            guard surface.view.window == nil || surface.view.isHiddenOrHasHiddenAncestor else { continue }
            renderingResourceReleaseTasks.removeValue(forKey: role)?.cancel()
            surface.releaseRenderingResources()
        }
    }

    public func trimRoutineMemory() {
        consumerDocument = nil
        consumerDocumentTTML = nil
        for (role, surface) in surfaces {
            // Pruning an on-screen surface throws away the glyphs and line
            // metrics its next frames need, so the entry and scroll animations
            // rebuild them mid-flight and drop frames. Its glyph cache stays
            // within the role budget, and installing a new document clears it.
            if activeRoles.contains(role),
               surface.view.window != nil,
               !surface.view.isHiddenOrHasHiddenAncestor {
                continue
            }
            surface.trimTransientResources()
        }
    }

    private var activePlaybackSurface: NativeLyricsSurface? {
        surfaces.first {
            activeRoles.contains($0.key) && $0.key.receivesSharedPlaybackSnapshot
        }?.value
    }

    public var hasPendingClickSeek: Bool {
        surfaces.contains { role, surface in
            activeRoles.contains(role) && role.receivesSharedPlaybackSnapshot && surface.pendingClickSeek
        }
    }

    public func isActive(_ role: LyricsSurfaceRole) -> Bool {
        activeRoles.contains(role)
    }

    func updatePlaybackSnapshot(
        trackID: UUID?,
        lyricsTTML: String,
        currentTime: Double,
        isPlaying: Bool,
        mediaDuration: Double? = nil,
        forceLyricsReload: Bool = false
    ) {
        let duration = Self.normalizedDuration(mediaDuration)
        let documentChanged = snapshot.trackID != trackID || snapshot.ttml != lyricsTTML
            || snapshot.mediaDuration != duration
        snapshot = PlaybackSnapshot(
            trackID: trackID,
            ttml: lyricsTTML,
            time: currentTime.isFinite ? max(0, currentTime) : 0,
            playing: isPlaying,
            mediaDuration: duration
        )
        for (role, surface) in surfaces where activeRoles.contains(role) && role.receivesSharedPlaybackSnapshot {
            surface.applyTrack(
                trackID: trackID,
                ttml: lyricsTTML,
                currentTime: snapshot.time,
                isPlaying: isPlaying,
                mediaDuration: duration,
                forceLyricsReload: forceLyricsReload
            )
        }
        snapshot.time = activePlaybackSurface?.currentTime ?? snapshot.time
        if documentChanged { documentPublication.changed() }
    }

    private static func normalizedDuration(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// Media metadata can arrive after an open-ended lyric has been installed.
    /// Correct only its timeline, never restart the entrance animation or seek.
    public func updateMediaDuration(_ duration: Double?, for trackID: UUID?) {
        guard snapshot.trackID == trackID,
              let duration = Self.normalizedDuration(duration),
              duration != snapshot.mediaDuration else { return }
        snapshot.mediaDuration = duration
        for (role, surface) in surfaces where activeRoles.contains(role) && role.receivesSharedPlaybackSnapshot {
            if surface.lastError == nil, surface.view.document != nil {
                surface.view.setMediaDuration(duration)
            }
        }
        documentPublication.changed()
    }

    func applyTrack(
        trackID: UUID?,
        ttml: String?,
        currentTime: Double,
        isPlaying: Bool,
        mediaDuration: Double? = nil,
        forceLyricsReload: Bool = false
    ) {
        updatePlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: ttml ?? "",
            currentTime: currentTime,
            isPlaying: isPlaying,
            mediaDuration: mediaDuration,
            forceLyricsReload: forceLyricsReload
        )
    }

    func updatePlaybackTime(
        _ time: Double,
        force: Bool = false,
        playing: Bool? = nil,
        motion: LyricsSeekMotion = .immediate
    ) {
        guard time.isFinite else { return }
        let normalized = max(0, time)
        let resolvedPlaying = playing ?? snapshot.playing
        snapshot.playing = resolvedPlaying
        snapshot.time = normalized
        for (role, surface) in surfaces where activeRoles.contains(role) && role.receivesSharedPlaybackSnapshot {
            surface.setCurrentTime(normalized, force: force, playing: resolvedPlaying, motion: motion)
        }
        snapshot.time = activePlaybackSurface?.currentTime ?? normalized
    }

    func updatePlayingState(_ playing: Bool, at transportTime: Double? = nil) {
        if playing != snapshot.playing, let transportTime, transportTime.isFinite {
            // There may be no active surface to publish its clock back.
            snapshot.time = max(0, transportTime)
        }
        snapshot.playing = playing
        // A surface that is hidden while the transport pauses still owns a
        // clock. Keep its play state authoritative even while it is inactive,
        // otherwise it can come back with a clock that kept running.
        let hostTime = CACurrentMediaTime()
        for (role, surface) in surfaces where role.receivesSharedPlaybackSnapshot {
            surface.setPlaying(playing, at: activeRoles.contains(role) ? transportTime : nil, hostTime: hostTime)
        }
        if let effectiveTime = activePlaybackSurface?.currentTime {
            snapshot.time = effectiveTime
        }
    }

    public func applyConfiguration(_ configuration: LyricsConfiguration, for role: LyricsSurfaceRole) {
        baseConfigurations[role] = configuration
        if resolveConfiguration(for: role) { documentPublication.changed() }
    }

    private func configurationWithSceneOverride(for role: LyricsSurfaceRole) -> LyricsConfiguration {
        let base = baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role)
        guard let override = sceneConfigurationOverrides[role] else { return base }
        return NativeLyricsConfigurationMapper.applySkinOverride(
            override.values,
            to: base,
            role: role,
            reduceMotion: override.reduceMotion
        )
    }

    /// A skin may suppress a row regardless of the user's global preference.
    /// Don't offer a switch that cannot take effect on the current surface.
    fileprivate func contentBeforeUserVisibility(for role: LyricsSurfaceRole) -> LyricsConfiguration.Content {
        configurationWithSceneOverride(for: role).content
    }

    private func resolveConfiguration(for role: LyricsSurfaceRole) -> Bool {
        var resolved = Self.applyingLineVisibilityPreferences(configurationWithSceneOverride(for: role))
        resolved.performance.cacheBudgetBytes = min(resolved.performance.cacheBudgetBytes, role.glyphCacheBudgetBytes)
        guard configurations[role] != resolved else { return false }
        configurations[role] = resolved
        if activeRoles.contains(role) { surfaces[role]?.apply(configuration: resolved) }
        return true
    }

    /// One setting change may affect several roles; publish only the final set.
    public func reapplyLineVisibility() {
        var changed = false
        for role in Set(baseConfigurations.keys).union(surfaces.keys).union(configurations.keys) {
            if resolveConfiguration(for: role) { changed = true }
        }
        if changed { documentPublication.changed() }
    }

    func applyConfigurationJSON(_ json: String, for role: LyricsSurfaceRole) {
        let current = baseConfigurations[role]
        guard let configuration = NativeLyricsConfigurationMapper.fromJSON(
            json,
            role: role,
            fallback: current
        ) else { return }
        applyConfiguration(configuration, for: role)
    }

    /// Scene styling is applied after every App-owned configuration update.
    /// Clearing it restores the latest App settings rather than the last skin's styling.
    /// The JSON payload is parsed once on update rather than re-parsed on every
    /// theme or visibility refresh.
    public func setSceneConfigurationOverride(
        _ json: String?,
        for role: LyricsSurfaceRole,
        owner: UUID,
        reduceMotion: Bool = false
    ) {
        sceneConfigurationOwners[role] = owner
        if let json {
            if let existing = sceneConfigurationOverrides[role],
               existing.rawJSON == json,
               existing.reduceMotion == reduceMotion {
                return
            }
            if let data = json.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                sceneConfigurationOverrides[role] = ParsedSceneOverride(
                    rawJSON: json,
                    values: object,
                    reduceMotion: reduceMotion
                )
            } else {
                Log.warning("[lyrics.native] ignored malformed scene override JSON", category: .lyrics)
                sceneConfigurationOverrides[role] = nil
            }
        } else {
            sceneConfigurationOverrides[role] = nil
        }
        applyConfiguration(baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role), for: role)
    }

    public func clearSceneConfigurationOverride(for role: LyricsSurfaceRole, owner: UUID) {
        guard sceneConfigurationOwners[role] == owner else { return }
        sceneConfigurationOwners[role] = nil
        sceneConfigurationOverrides[role] = nil
        applyConfiguration(baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role), for: role)
    }

    public func applyPalette(_ palette: ThemePalette, for role: LyricsSurfaceRole) {
        var configuration = baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role)
        configuration.appearance.palette = NativeLyricsConfigurationMapper.paletteForWindow(palette)
        applyConfiguration(configuration, for: role)
    }

    public func setRenderScale(_ scale: Double, for role: LyricsSurfaceRole) {
        var configuration = baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role)
        configuration.performance.renderScale = max(0.35, min(1, scale))
        applyConfiguration(configuration, for: role)
    }

    struct ThemeOverride {
        var palette: ThemePalette?
        var lyricsPalette: LyricsPalette?
        var configJSON: String?
    }

    func applyTheme(
        _ palette: ThemePalette,
        roleOverrides: [LyricsSurfaceRole: ThemeOverride] = [:]
    ) {
        baseThemePalette = palette
        let roles = Set(configurations.keys).union(surfaces.keys).union(roleOverrides.keys)
        for role in roles {
            var configuration = baseConfigurations[role] ?? NativeLyricsConfigurationMapper.base(role: role)
            let override = roleOverrides[role]
            if let lyricsPalette = override?.lyricsPalette {
                configuration.appearance.palette = lyricsPalette
            } else {
                configuration.appearance.palette = NativeLyricsConfigurationMapper.paletteForWindow(override?.palette ?? palette)
            }
            if let json = override?.configJSON {
                configuration = NativeLyricsConfigurationMapper.fromJSON(
                    json,
                    role: role,
                    fallback: configuration
                ) ?? configuration
                // Main-panel snapshots may still contain the previous theme's
                // textColor; the latest global palette owns these colors.
                if role == .main {
                    configuration.appearance.palette = NativeLyricsConfigurationMapper.paletteForWindow(palette)
                }
            }
            applyConfiguration(configuration, for: role)
        }
    }

    // Pending artwork refreshes must not promote a scene's temporary
    // color override into the permanent App-owned base configuration.
    public func basePalette(for role: LyricsSurfaceRole) -> LyricsPalette? {
        baseConfigurations[role]?.appearance.palette
    }

    func configuration(for role: LyricsSurfaceRole) -> LyricsConfiguration? {
        configurations[role]
    }

    public func followCurrentLyrics(for role: LyricsSurfaceRole) {
        surfaces[role]?.followCurrentLyrics()
    }

    public func setSeekHandler(_ handler: ((Double) -> Void)?, for role: LyricsSurfaceRole) {
        seekHandlers[role] = handler
        surfaces[role]?.onSeek = handler
    }

    func shutdownAll() {
        renderingResourceReleaseTasks.values.forEach { $0.cancel() }
        renderingResourceReleaseTasks.removeAll()
        surfaces.values.forEach { $0.shutdown() }
        surfaces.removeAll()
        configurations.removeAll()
        baseConfigurations.removeAll()
        baseThemePalette = nil
        sceneConfigurationOverrides.removeAll()
        sceneConfigurationOwners.removeAll()
        consumerDocumentTTML = nil
        consumerDocument = nil
        documentPublication.changed()
        seekHandlers.removeAll()
        activeRoles.removeAll()
        sceneRoleOwners.removeAll()
        snapshot = PlaybackSnapshot()
    }
}

/// SwiftUI/AppKit bridge for a package-owned layer-backed LyricsView.
///
/// A surface's repaintable `LyricsView` is shared by every host of its role.
/// Return an owned container instead of the shared view itself: SwiftUI then
/// removes only its own container when a host is replaced, instead of tearing
/// a reparented `LyricsView` out of the host that claimed it a moment earlier.
public struct NativeLyricsViewRepresentable: NSViewRepresentable {
    public let surface: NativeLyricsSurface
    /// The part of the view the host's mask can ever show, in the view's points.
    /// Only a host that lays the view out larger than that sets it.
    public var visibleCanvasRect: CGRect?

    public init(surface: NativeLyricsSurface, visibleCanvasRect: CGRect? = nil) {
        self.surface = surface
        self.visibleCanvasRect = visibleCanvasRect
    }

    public func makeNSView(context: Context) -> NativeLyricsHostContainer {
        let container = NativeLyricsHostContainer()
        container.mount(surface.view, visibleCanvasRect: visibleCanvasRect)
        return container
    }

    public func updateNSView(_ container: NativeLyricsHostContainer, context: Context) {
        container.mount(surface.view, visibleCanvasRect: visibleCanvasRect)
    }

    public static func dismantleNSView(_ container: NativeLyricsHostContainer, coordinator: ()) {
        container.dismantle()
    }
}

/// Owns only its layer-tree slot. The shared `LyricsView` may move to another
/// container during a SwiftUI host swap; this container must never remove it
/// from that newer host when the old representable is dismantled.
@MainActor
public final class NativeLyricsHostContainer: NSView {
    private weak var lyricsView: LyricsView?

    func mount(_ view: LyricsView, visibleCanvasRect: CGRect? = nil) {
        // Hosts of one role share the view, so each states its own rect.
        view.visibleCanvasRect = visibleCanvasRect
        if view.superview !== self {
            view.removeFromSuperview()
            addSubview(view)
        }
        lyricsView = view
        view.autoresizingMask = [.width, .height]
        view.frame = bounds
    }

    func dismantle() {
        guard let lyricsView, lyricsView.superview === self else { return }
        lyricsView.removeFromSuperview()
        self.lyricsView = nil
        NativeLyricsSurfaceManager.shared.viewWasDetached(lyricsView)
    }

    public override func layout() {
        super.layout()
        subviews.forEach { subview in
            if subview.frame != bounds { subview.frame = bounds }
        }
    }
}

extension NativeLyricsSurfaceManager {
    /// Converts the app's CSS color payload into package-native colors.
    /// ThemeStore uses both compact `rgb(...)` strings and the wide-gamut
    /// `{srgb, displayP3}` payload used by fullscreen skins.
    static func color(_ value: Any?, fallback: LyricsColor) -> LyricsColor {
        if let values = value as? [String: String] {
            if let p3 = values["displayP3"], let color = parseCSSColor(p3, preferDisplayP3: true) {
                return color
            }
            if let srgb = values["srgb"], let color = parseCSSColor(srgb, preferDisplayP3: false) {
                return color
            }
        }
        if let values = value as? [String: Any] {
            if let p3 = values["displayP3"] as? String,
               let color = parseCSSColor(p3, preferDisplayP3: true) {
                return color
            }
            if let srgb = values["srgb"] as? String,
               let color = parseCSSColor(srgb, preferDisplayP3: false) {
                return color
            }
        }
        if let string = value as? String, let color = parseCSSColor(string, preferDisplayP3: false) {
            return color
        }
        return fallback
    }

    private static func parseCSSColor(_ value: String, preferDisplayP3: Bool) -> LyricsColor? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("#") {
            let hex = String(lower.dropFirst())
            guard hex.count == 6 || hex.count == 8, let raw = UInt64(hex, radix: 16) else { return nil }
            let r = Double((raw >> (hex.count == 8 ? 24 : 16)) & 0xff) / 255
            let g = Double((raw >> (hex.count == 8 ? 16 : 8)) & 0xff) / 255
            let b = Double((raw >> (hex.count == 8 ? 8 : 0)) & 0xff) / 255
            let a = hex.count == 8 ? Double(raw & 0xff) / 255 : 1
            return LyricsColor(r, g, b, alpha: a, displayP3: preferDisplayP3)
        }

        let isP3 = lower.contains("display-p3")
        let isRGB = lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(") || isP3
        guard isRGB else { return nil }
        let body = trimmed
            .replacingOccurrences(of: "color(display-p3", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "rgba(", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "rgb(", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "/", with: " / ")
            .replacingOccurrences(of: ",", with: " ")
        let tokens = body.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        guard tokens.count >= 3,
              var r = cssComponent(tokens[0]),
              var g = cssComponent(tokens[1]),
              var b = cssComponent(tokens[2])
        else { return nil }
        if !isP3 && max(r, g, b) > 1 { r /= 255; g /= 255; b /= 255 }
        let alphaIndex = tokens.firstIndex(of: "/").map { $0 + 1 }
        let alpha = alphaIndex.flatMap { $0 < tokens.count ? cssComponent(tokens[$0]) : nil }
            ?? (tokens.count >= 4 ? cssComponent(tokens[3]) : nil)
            ?? 1
        return LyricsColor(
            max(0, min(1, r)), max(0, min(1, g)), max(0, min(1, b)),
            alpha: max(0, min(1, alpha)),
            displayP3: isP3 || preferDisplayP3
        )
    }

    private static func cssComponent(_ token: String) -> Double? {
        if token.hasSuffix("%"), let value = Double(token.dropLast()) { return value / 100 }
        return Double(token)
    }

    static func springParameters(from settings: LyricSpringUserSettings) -> SpringParameters? {
        guard settings.enabled else { return nil }
        let duration = max(
            AppSettings.lyricSpringDurationRange.lowerBound,
            min(AppSettings.lyricSpringDurationRange.upperBound, settings.duration)
        )
        let bounce = max(
            AppSettings.lyricSpringBounceRange.lowerBound,
            min(AppSettings.lyricSpringBounceRange.upperBound, settings.bounce)
        )
        return .position(
            duration: duration,
            bounce: bounce
        )
    }
}
