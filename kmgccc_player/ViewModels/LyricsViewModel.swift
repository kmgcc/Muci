//
//  LyricsViewModel.swift
//  myPlayer2
//
//  kmgccc_player - Lyrics ViewModel
//  Manages lyrics content, configuration and playback synchronization.
//

import Foundation
import MelismaKit
import SwiftUI

/// Observable ViewModel for the main lyrics display.
@Observable
@MainActor
final class LyricsViewModel {

    // MARK: - Dependencies

    private let settings: AppSettings
    private var playbackSourceProvider: (() -> PlaybackSource)?

    /// The lyric document on screen, as the presentation carried it.
    private var appliedLyricsText = ""
    private var lastAppliedLyricsSignature: String?
    /// Artwork source belonging to the lyric document currently on screen.
    /// ThemeStore holds the previous palette while a new cover is analysed;
    /// these fields let the native surface keep that confirmed palette without
    /// treating it as the new song's colour.
    private var expectedPaletteTrackID: UUID?
    private var expectedPaletteArtworkIdentity: String?
    private var expectedPaletteArtworkChecksum: UInt64 = 0
    /// Effective lyrics time offset of the presentation's source: the local
    /// track's stored offset, or the external override ?? matched-track offset.
    private var lyricsTimeOffsetMs: Double = 0
    private enum LyricsContentIdentity: Equatable {
        case empty
        case document(trackID: UUID?, identity: String, signature: String)
    }

    private var lyricsContentIdentity: LyricsContentIdentity = .empty

    /// Whether lyrics are available.
    var hasLyrics: Bool {
        !appliedLyricsText.isEmpty
    }

    /// Whether the native renderer can accept state.
    var isReady: Bool {
        NativeLyricsSurfaceManager.shared.existingSurface(for: .main)?.isReady ?? true
    }

    /// Callback for when user seeks via lyrics UI.
    var onSeekRequest: ((TimeInterval) -> Void)? {
        didSet {
            rebindSeekCallback()
        }
    }

    init(settings: AppSettings? = nil) {
        self.settings = settings ?? AppSettings.shared

        // Apply initial config
        refreshConfigFromSettings()
    }

    @discardableResult
    private func updateLyricsContentIdentity(
        _ identity: LyricsContentIdentity,
        force: Bool = false
    ) -> Bool {
        guard force || lyricsContentIdentity != identity else { return false }
        lyricsContentIdentity = identity
        return true
    }

    /// Bind a runtime playback source provider so config can apply source-specific overlays.
    /// Must not persist any overlay back to settings.
    func setPlaybackSourceProvider(_ provider: @escaping () -> PlaybackSource) {
        playbackSourceProvider = provider
        refreshConfigFromSettings()
    }

    // MARK: - Lyrics Document

    /// Installs the presentation's lyric document, local or external alike:
    /// the content source already read, converted and staged it.
    func ensureLyricsLoaded(
        presentation: NowPlayingPresentation,
        reason: String,
        forceLyricsReload: Bool = false
    ) {
        let identity = presentation.lyricsIdentity ?? "\(presentation.source.rawValue).empty"
        let lyricsText = LyricsFormatSupport.normalizedTTMLText(presentation.lyricsText) ?? ""
        let lyricsSignature = "\(identity):\(lyricsText.count):\(lyricsText.hashValue)"
        // Identity only: external documents carry no local track ID.
        let trackID = presentation.localTrack?.id
        _ = updateLyricsContentIdentity(
            presentation.hasTrack
                ? .document(trackID: trackID, identity: identity, signature: lyricsSignature)
                : .empty,
            force: forceLyricsReload
        )
        rebindSeekCallback()
        appliedLyricsText = lyricsText
        lyricsTimeOffsetMs = Self.lyricsTimeOffsetMs(of: presentation)
        expectedPaletteTrackID = presentation.artworkDisplayTrackID ?? presentation.localTrack?.id
        expectedPaletteArtworkIdentity = presentation.artworkIdentity
            ?? presentation.externalStableKey
            ?? presentation.lyricsIdentity
        expectedPaletteArtworkChecksum = presentation.artworkData.map(ColorMath.fnv1a) ?? 0
        // Use the lyrics-adjusted time/play state (respects audioOutputDelay and
        // the transitioning pause) so this reload path agrees with the per-tick
        // sync path in LyricsPlaybackPipeline instead of fighting it.
        let lyricsCurrentTime = presentation.lyricsCurrentTime
        let lyricsIsPlaying = presentation.effectiveLyricsIsPlaying

        // Configuration is part of the document-install contract. Apply its
        // final font/timing/motion values before the one native lyric load.
        refreshConfigFromSettings()
        LyricsSurfaceManager.shared.updatePlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: lyricsText,
            currentTime: lyricsCurrentTime,
            isPlaying: lyricsIsPlaying,
            forceLyricsReload: forceLyricsReload
        )
        let logKey = "ensureLyricsLoaded.\(reason).\(identity.prefix(16))"
        if LogStateTrackerSync.shared.checkStateChanged(key: logKey, value: lyricsSignature) {
            Log.debug(
                "[LyricsVM] ensureLyricsLoaded: reason=\(reason), source=\(presentation.source.rawValue), identity=\(identity.prefix(16)), lyricsLen=\(lyricsText.count), renderer=MelismaKit",
                category: .lyrics
            )
        }
        rebindSeekCallback()

        if forceLyricsReload || lastAppliedLyricsSignature != lyricsSignature {
            lastAppliedLyricsSignature = lyricsSignature
            rebindSeekCallback()
        } else {
            if let palette = ThemeStore.shared.palette, paletteIsReadyForCurrentDocument(palette) {
                LyricsSurfaceManager.shared.applyTheme(palette)
            }
            LyricsSurfaceManager.shared.updatePlayingState(lyricsIsPlaying)
            LyricsSurfaceManager.shared.updatePlaybackTime(lyricsCurrentTime)
        }
    }

    /// Reconciles the lyrics offset without a document reload. The playback
    /// pipeline calls this on every sync tick; it only re-pushes the renderer
    /// config when the offset actually changes (an edited track offset or
    /// external override), so offset edits take effect immediately.
    func applyLyricsOffset(of presentation: NowPlayingPresentation) {
        let offset = Self.lyricsTimeOffsetMs(of: presentation)
        guard abs(offset - lyricsTimeOffsetMs) > 0.001 else { return }
        lyricsTimeOffsetMs = offset
        refreshConfigFromSettings()
    }

    private static func lyricsTimeOffsetMs(of presentation: NowPlayingPresentation) -> Double {
        let raw = presentation.source.isExternal
            ? presentation.externalLyricsTimeOffsetMs ?? 0
            : presentation.localLyricsTimeOffsetMs
        return max(-15000, min(15000, raw))
    }

    /// Clear current lyrics.
    func clearLyrics() {
        _ = updateLyricsContentIdentity(.empty, force: true)
        rebindSeekCallback()
        appliedLyricsText = ""
        lastAppliedLyricsSignature = nil
        lyricsTimeOffsetMs = 0
        expectedPaletteTrackID = nil
        expectedPaletteArtworkIdentity = nil
        expectedPaletteArtworkChecksum = 0
        LyricsSurfaceManager.shared.updatePlaybackSnapshot(
            trackID: nil,
            lyricsTTML: "",
            currentTime: 0,
            isPlaying: false
        )
    }

    /// Retrieve current TTML (debug helper)
    func getCurrentTrackTTML() -> String? {
        appliedLyricsText
    }

    // MARK: - Sync

    /// Sync current playback time to lyrics.
    func syncTime(_ seconds: TimeInterval, force: Bool = false) {
        rebindSeekCallback()
        LyricsSurfaceManager.shared.updatePlaybackTime(seconds, force: force)
    }

    func revealExistingLyrics(reason: String) {
        rebindSeekCallback()
        NativeLyricsSurfaceManager.shared.followCurrentLyrics(for: .main)
    }

    /// Set playback state.
    func setPlaying(_ isPlaying: Bool) {
        rebindSeekCallback()
        LyricsSurfaceManager.shared.updatePlayingState(isPlaying)
    }

    private func rebindSeekCallback() {
        NativeLyricsSurfaceManager.shared.setSeekHandler(onSeekRequest, for: .main)
    }

    // MARK: - Configuration

    /// Update lyric-renderer configuration based on AppSettings.
    func refreshConfigFromSettings() {
        let surfaceRole = LyricsSurfaceRole.main
        let resolvedScheme = ThemeStore.shared.colorScheme
        let resolvedTheme = resolvedScheme == .dark ? "dark" : "light"
        let isDarkMode = resolvedScheme == .dark

        let palette = ThemeStore.shared.palette
        let paletteMatchesScheme = palette?.scheme == resolvedScheme
        let paletteIsReady = paletteMatchesScheme
            && palette.map(paletteIsReadyForCurrentDocument) == true

        let playbackSource = playbackSourceProvider?() ?? .local
        let overlay = LyricsRuntimeOverlayResolver.overlay(
            context: .mainPanel,
            playbackSource: playbackSource
        )

        // Each source carries its own effective offset on the presentation
        // (external: override ?? matched-track offset). Reading the local
        // track's offset for external playback dropped the user's override.
        let rawTrackOffsetMs = lyricsTimeOffsetMs
        let trackOffsetMs = rawTrackOffsetMs
        let effectiveGlobalAdvanceMs = max(
            -5000,
            min(5000, settings.lyricsGlobalAdvanceMs + overlay.globalAdvanceDeltaMs)
        )
        let combinedOffsetMs = max(-20000, min(20000, trackOffsetMs - effectiveGlobalAdvanceMs))
        let mainFontFamily = LyricsFontResolver.cssMainFontFamily(
            english: settings.lyricsFontNameEn,
            chinese: settings.lyricsFontNameZh
        )
        let translationFontFamily = LyricsFontResolver.cssFontFamily([
            settings.lyricsTranslationFontName
        ])
        let modeWeight = isDarkMode ? settings.lyricsFontWeightDark : settings.lyricsFontWeightLight
        let clampedWeight = max(100, min(900, modeWeight))
        let translationWeight =
            isDarkMode
            ? settings.lyricsTranslationFontWeightDark : settings.lyricsTranslationFontWeightLight
        let clampedTranslationWeight = max(100, min(900, translationWeight))
        let leadInMs = max(0, settings.lyricsLeadInMs)
        let nearSwitchGapMs = max(0, min(500, settings.lyricsNearSwitchGapMs))
        let springSettings = settings.lyricSpringUserSettings

        let config: [String: Any] = [
            "fontSize": settings.lyricsFontSize,
            "fontWeight": clampedWeight,
            "fontFamilyMain": mainFontFamily,
            // Expose script-specific families to MelismaKit. A single family
            // list cannot preserve independent CJK/Latin settings.
            "fontFamilyLatin": settings.lyricsFontNameEn,
            "fontFamilyCJK": settings.lyricsFontNameZh,
            "fontFamilyTranslation": translationFontFamily,
            "translationFontSize": settings.lyricsTranslationFontSize,
            "translationFontWeight": clampedTranslationWeight,
            "leadInMs": leadInMs,
            "nearSwitchGapMs": nearSwitchGapMs,
            "timeOffsetMs": combinedOffsetMs,
            "seekTimeOffsetMs": trackOffsetMs,
            "theme": resolvedTheme,
            "renderScale": settings.amllLyricsRenderQualityScale,
            "enableBlur": surfaceRole.enableBlur,
            "enableSpring": surfaceRole.enableSpring,
            "springDuration": springSettings.duration,
            "springBounce": springSettings.bounce,
            "fpsCap": surfaceRole.fpsCap,
            "overscanPx": surfaceRole.overscanPx,
            "wordFadeWidth": surfaceRole.wordFadeWidth,
            "wordHighlightMode": settings.amllDiscreteWordHighlightEnabled ? "discrete" : "smooth",
            "lineHeight": 1.5,
            "activeScale": surfaceRole.activeScale,
            "textColor": (paletteIsReady ? palette?.text : nil)
                ?? (isDarkMode ? "rgba(255,255,255,0.98)" : "rgba(0,0,0,0.9)"),
        ]

        if let data = try? JSONSerialization.data(withJSONObject: config),
            let json = String(data: data, encoding: .utf8)
        {
            LyricsSurfaceManager.shared.updateSurfaceConfigSnapshot(json, for: surfaceRole)
        }

        let nativeConfiguration = NativeLyricsConfigurationMapper.makeWindowConfiguration(
            settings: settings,
            palette: paletteIsReady ? palette : nil,
            playbackSource: playbackSource,
            lyricsTimeOffsetMs: rawTrackOffsetMs,
            role: .main
        )
        var resolvedNativeConfiguration = nativeConfiguration
        if !paletteIsReady,
           paletteMatchesScheme,
           let existing = NativeLyricsSurfaceManager.shared.configuration(for: .main) {
            // Preserve the last confirmed palette while artwork extraction is
            // pending. A scheme change intentionally uses fresh mapper
            // defaults until ThemeStore publishes the new scheme palette.
            resolvedNativeConfiguration.palette = existing.palette
        }
        NativeLyricsSurfaceManager.shared.applyConfiguration(resolvedNativeConfiguration, for: .main)
    }

    /// ThemeStore publishes palette metadata only after artwork extraction is
    /// complete. Match the current scheme and source identity before a palette
    /// is allowed to replace the lyric surface's confirmed colours.
    private func paletteIsReadyForCurrentDocument(_ palette: ThemePalette) -> Bool {
        guard palette.scheme == ThemeStore.shared.colorScheme else { return false }
        if expectedPaletteArtworkChecksum != 0 {
            return ThemeStore.shared.paletteMatches(
                trackID: expectedPaletteTrackID,
                artworkIdentity: expectedPaletteArtworkIdentity,
                artworkChecksum: expectedPaletteArtworkChecksum
            )
        }
        if let expectedPaletteTrackID {
            return ThemeStore.shared.paletteTrackID == expectedPaletteTrackID
        }
        if let expectedPaletteArtworkIdentity,
           !expectedPaletteArtworkIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ThemeStore.shared.paletteArtworkIdentity == expectedPaletteArtworkIdentity
        }
        return ThemeStore.shared.paletteMatches(
            trackID: nil,
            artworkIdentity: nil,
            artworkChecksum: 0
        )
    }

    // MARK: - Dynamic Color (Moved to ThemeStore)
}
