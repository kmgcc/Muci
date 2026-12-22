//
//  NativeLyricsConfigurationMapper.swift
//  myPlayer2
//
//  Translates Muci's user settings, OKLCH palettes, and v2 skin lyrics payloads
//  into MelismaKit's orthogonal 8-group `LyricsConfiguration`.
//

import AppKit
import Foundation
import MelismaKit
import SwiftUI

@MainActor
enum NativeLyricsConfigurationMapper {
    static func makeWindowConfiguration(
        settings: AppSettings,
        palette: ThemePalette?,
        playbackSource: PlaybackSource,
        currentTrack: Track?,
        lyricsTimeOffsetMs: Double? = nil,
        role: LyricsSurfaceRole = .main
    ) -> LyricsConfiguration {
        let isDark = ThemeStore.shared.colorScheme == .dark
        let weight = isDark ? settings.lyricsFontWeightDark : settings.lyricsFontWeightLight
        let translationWeight = isDark
            ? settings.lyricsTranslationFontWeightDark
            : settings.lyricsTranslationFontWeightLight
        let rawTrackOffset = max(-15000, min(15000, lyricsTimeOffsetMs
            ?? (playbackSource.isExternal ? 0 : (currentTrack?.lyricsTimeOffsetMs ?? 0))))
        let overlay = LyricsRuntimeOverlayResolver.overlay(
            context: .mainPanel,
            playbackSource: playbackSource
        )

        var config = base(role: role)
        config.typography.fontFamily = firstFontName(settings.lyricsFontNameEn, fallback: LyricsFontDefaults.english)
        config.typography.cjkFontFamily = firstFontName(settings.lyricsFontNameZh, fallback: LyricsFontDefaults.chinese)
        config.typography.fontSize = settings.lyricsFontSize
        config.typography.fontWeight = fontWeight(Double(weight))
        config.typography.secondaryFontFamily = firstFontName(
            settings.lyricsTranslationFontName,
            fallback: LyricsFontDefaults.translation
        )
        config.typography.secondaryFontSize = settings.lyricsTranslationFontSize
        config.typography.secondaryFontWeight = fontWeight(Double(translationWeight))
        config.effects.highlightMode = settings.lyricsDiscreteWordHighlightEnabled ? .discrete : .smooth
        // Match fullscreen and preview: clamp the combined advance, and never
        // apply the global or external listening advance to a line-click seek.
        let advance = max(-5000, min(5000, settings.lyricsGlobalAdvanceMs + overlay.globalAdvanceDeltaMs))
        config.behavior.timing.trackOffset = (rawTrackOffset - advance) / 1000
        config.behavior.timing.seekOffset = rawTrackOffset / 1000
        config.behavior.timing.leadIn = max(0, settings.lyricsLeadInMs) / 1000
        config.behavior.timing.nearSwitchGap = max(0, min(500, settings.lyricsNearSwitchGapMs)) / 1000
        let springSettings = settings.lyricSpringUserSettings
        if let palette {
            config.appearance.palette = paletteForWindow(palette)
        }
        config.motion.springDuration = springSettings.duration
        config.motion.springBounce = springSettings.bounce
        config.motion.dynamicSpringDuration = springSettings.dynamicDuration
        config.motion.isSpringEnabled = role.enableSpring && springSettings.enabled
        // MelismaKit rasterizes glyph atlases at the display backing scale.
        // Reuse the user-facing quality setting for every interactive surface
        // so a 5K display does not implicitly force the most expensive path.
        config.performance.renderScale = role.supportsLyricsRenderQuality
            ? settings.lyricsRenderQualityScale
            : role.renderScale
        return config
    }

    static func makeMenuBarPopoverConfiguration(
        settings: AppSettings,
        palette: ThemePalette?,
        semanticPalette: SemanticPalette? = nil,
        playbackSource: PlaybackSource,
        currentTrack: Track?,
        lyricsTimeOffsetMs: Double? = nil,
        isDarkAppearance: Bool = true
    ) -> LyricsConfiguration {
        var config = makeWindowConfiguration(
            settings: settings,
            palette: palette,
            playbackSource: playbackSource,
            currentTrack: currentTrack,
            lyricsTimeOffsetMs: lyricsTimeOffsetMs,
            role: .menuBar
        )
        config.typography.fontSize = 18.5
        config.typography.fontWeight = .bold
        config.typography.secondaryFontSize = 11.5
        config.typography.secondaryFontWeight = .medium
        config.typography.backgroundFontSize = 12
        config.typography.backgroundFontWeight = .semibold
        config.layout.focusPosition = 0.30
        config.layout.focusAnchor = .center
        config.layout.focusOffset = 0
        config.layout.horizontalPadding = 16
        config.layout.interludeDotScale = 1.85
        config.effects.isBlurEnabled = false
        config.effects.topEdgeFadeFraction = 0.14
        config.effects.bottomEdgeFadeFraction = 0.16
        config.appearance.compositing.surfaceBlendMode = isDarkAppearance ? .plusLighter : .plusDarker
        config.appearance.compositing.isOpaqueSurface = false
        config.appearance.contentOpacity = 1.0

        // Source from the app color system's calm, gently-tinted window lyric ink.
        let windowLyricNS = semanticPalette?.windowLyricActive
        let resolvedRGB = windowLyricNS?.usingColorSpace(.displayP3) ?? windowLyricNS?.usingColorSpace(.sRGB)
        let r = resolvedRGB.map { Double($0.redComponent) } ?? (isDarkAppearance ? 1.0 : 0.05)
        let g = resolvedRGB.map { Double($0.greenComponent) } ?? (isDarkAppearance ? 1.0 : 0.05)
        let b = resolvedRGB.map { Double($0.blueComponent) } ?? (isDarkAppearance ? 1.0 : 0.06)

        var popoverPalette = config.appearance.palette ?? LyricsPalette()
        if isDarkAppearance {
            let unlitInk = LyricsColor(r, g, b, alpha: 0.36, displayP3: true)
            popoverPalette.mainActive = LyricsColor(r, g, b, alpha: 0.96, displayP3: true)
            popoverPalette.mainInactive = unlitInk
            popoverPalette.lineTimingInactive = unlitInk
            // Match translation opacity (active and inactive rows alike) to unhighlighted main lyric ink.
            popoverPalette.secondary = unlitInk
            popoverPalette.lineTimingSecondary = unlitInk
            popoverPalette.backgroundActive = LyricsColor(r, g, b, alpha: 0.68, displayP3: true)
            popoverPalette.backgroundInactive = LyricsColor(r, g, b, alpha: 0.30, displayP3: true)
            popoverPalette.backgroundKaraoke = LyricsColor(r, g, b, alpha: 0.84, displayP3: true)
            popoverPalette.emphasisGlow = LyricsColor(r, g, b, alpha: 0.85, displayP3: true)
        } else {
            let unlitInk = LyricsColor(r, g, b, alpha: 0.36, displayP3: true)
            popoverPalette.mainActive = LyricsColor(r, g, b, alpha: 0.92, displayP3: true)
            popoverPalette.mainInactive = unlitInk
            popoverPalette.lineTimingInactive = unlitInk
            popoverPalette.secondary = unlitInk
            popoverPalette.lineTimingSecondary = unlitInk
            popoverPalette.backgroundActive = LyricsColor(r, g, b, alpha: 0.64, displayP3: true)
            popoverPalette.backgroundInactive = LyricsColor(r, g, b, alpha: 0.28, displayP3: true)
            popoverPalette.backgroundKaraoke = LyricsColor(r, g, b, alpha: 0.80, displayP3: true)
            popoverPalette.emphasisGlow = LyricsColor(r, g, b, alpha: 0.0, displayP3: true)
            config.effects.isGlowEnabled = false
        }
        config.appearance.palette = popoverPalette
        return config
    }

    static func lyricsColor(_ role: LyricSemanticRoleColor) -> LyricsColor {
        let resolved = ColorRenderingAdapter.resolve(role.oklch, target: .displayP3)
        return LyricsColor(
            resolved.red,
            resolved.green,
            resolved.blue,
            alpha: resolved.alpha,
            displayP3: true
        )
    }

    static func makeFullscreenLyricsPalette(
        semanticPalette: FullscreenLyricSemanticPalette,
        fallbackPalette: ThemePalette
    ) -> LyricsPalette {
        var palette = paletteForWindow(fallbackPalette)
        palette.mainActive = lyricsColor(semanticPalette.mainActive)
        palette.mainInactive = lyricsColor(semanticPalette.mainInactive)
        palette.lineTimingInactive = lyricsColor(semanticPalette.lineTimingMainInactive)
        palette.secondary = lyricsColor(semanticPalette.subColor)
        palette.lineTimingSecondary = lyricsColor(semanticPalette.lineTimingSubInactive)
        palette.backgroundActive = lyricsColor(semanticPalette.backgroundActive)
        palette.backgroundInactive = lyricsColor(semanticPalette.backgroundInactive)
        palette.backgroundKaraoke = lyricsColor(semanticPalette.backgroundKaraokeActive)
        // Keep the existing runtime precedence where fullscreen emphasis glow
        // and background opacity channels own the fullscreen presentation.
        palette.emphasisGlow = lyricsColor(semanticPalette.emphasisGlow)
        palette.backgroundBaseOpacity = Double(semanticPalette.alpha.backgroundBaseOpacity)
        palette.backgroundKaraokeOpacity = Double(semanticPalette.alpha.backgroundKaraokeOpacity)
        return palette
    }

    static func makeFullscreenConfiguration(
        settings: AppSettings,
        typography: FullscreenLyricsTypography,
        scale: Double,
        overlay: LyricsRuntimeOverlay,
        lyricsPalette: LyricsPalette,
        trackOffsetMs: Double,
        role: LyricsSurfaceRole = .fullscreen
    ) -> LyricsConfiguration {
        let clampedTrackOffsetMs = max(-15000, min(15000, trackOffsetMs))
        let effectiveGlobalAdvanceMs = max(
            -5000,
            min(5000, settings.lyricsGlobalAdvanceMs + overlay.globalAdvanceDeltaMs)
        )
        let combinedOffsetMs = max(-20000, min(20000, clampedTrackOffsetMs - effectiveGlobalAdvanceMs))
        let springSettings = settings.lyricSpringUserSettings

        var config = base(role: role)
        config.typography.fontFamily = firstFontName(typography.mainFontNameEn, fallback: LyricsFontDefaults.english)
        config.typography.cjkFontFamily = firstFontName(typography.mainFontNameZh, fallback: LyricsFontDefaults.chinese)
        config.typography.fontSize = max(10, typography.mainFontSize * scale + overlay.mainFontSizeDeltaPx)
        config.typography.fontWeight = fontWeight(Double(max(100, min(900, typography.mainFontWeight))))
        config.typography.secondaryFontFamily = firstFontName(
            typography.translationFontName,
            fallback: LyricsFontDefaults.translation
        )
        config.typography.secondaryFontSize = typography.translationFontSize * scale + overlay.translationFontSizeDeltaPx
        config.typography.secondaryFontWeight = fontWeight(
            Double(max(100, min(900, typography.translationFontWeight)))
        )

        config.layout.focusAnchor = .top
        config.layout.focusPosition = 0.18
        config.layout.focusOffset = 0

        config.appearance.palette = lyricsPalette
        config.appearance.contentOpacity = 1.0
        config.appearance.compositing.surfaceBlendMode = .normal
        config.appearance.compositing.isOpaqueSurface = true
        config.appearance.compositing.renderPass = .all

        config.effects.isBlurEnabled = role.enableBlur
        config.effects.wordFadeWidth = role.wordFadeWidth
        config.effects.highlightMode = settings.lyricsDiscreteWordHighlightEnabled ? .discrete : .smooth

        config.motion.isSpringEnabled = role.enableSpring && springSettings.enabled
        config.motion.springDuration = springSettings.duration
        config.motion.springBounce = springSettings.bounce
        config.motion.dynamicSpringDuration = springSettings.dynamicDuration
        config.motion.customPositionSpring = nil

        config.behavior.timing.trackOffset = combinedOffsetMs / 1000
        config.behavior.timing.seekOffset = clampedTrackOffsetMs / 1000
        config.behavior.timing.leadIn = max(0, settings.lyricsLeadInMs) / 1000
        config.behavior.timing.nearSwitchGap = max(0, min(500, settings.lyricsNearSwitchGapMs)) / 1000

        config.performance.renderScale = max(0.35, min(1, settings.lyricsRenderQualityScale))
        config.performance.fpsCap = max(0, role.fpsCap)
        config.performance.overscan = max(0, Double(role.overscanPx))
        return config
    }

    static func makeBatchPreviewConfiguration(
        settings: AppSettings,
        colorScheme: ColorScheme,
        palette: ThemePalette?,
        lyricsTimeOffsetMs: Double,
        role: LyricsSurfaceRole = .batchPreview
    ) -> LyricsConfiguration {
        let isDark = colorScheme == .dark
        let clampedWeight = max(
            100,
            min(900, isDark ? settings.lyricsFontWeightDark : settings.lyricsFontWeightLight)
        )
        let clampedTranslationWeight = max(
            100,
            min(
                900,
                isDark
                    ? settings.lyricsTranslationFontWeightDark
                    : settings.lyricsTranslationFontWeightLight
            )
        )
        let overlay = LyricsRuntimeOverlayResolver.overlay(
            context: .mainPanel,
            playbackSource: .local
        )
        let clampedTrackOffsetMs = max(-15000, min(15000, lyricsTimeOffsetMs))
        let effectiveGlobalAdvanceMs = max(
            -5000,
            min(5000, settings.lyricsGlobalAdvanceMs + overlay.globalAdvanceDeltaMs)
        )
        let combinedOffsetMs = max(-20000, min(20000, clampedTrackOffsetMs - effectiveGlobalAdvanceMs))
        let springSettings = settings.lyricSpringUserSettings

        var config = base(role: role)
        config.typography.fontFamily = firstFontName(settings.lyricsFontNameEn, fallback: LyricsFontDefaults.english)
        config.typography.cjkFontFamily = firstFontName(settings.lyricsFontNameZh, fallback: LyricsFontDefaults.chinese)
        config.typography.fontSize = max(10, settings.lyricsFontSize + overlay.mainFontSizeDeltaPx)
        config.typography.fontWeight = fontWeight(Double(clampedWeight))
        config.typography.secondaryFontFamily = firstFontName(
            settings.lyricsTranslationFontName,
            fallback: LyricsFontDefaults.translation
        )
        config.typography.secondaryFontSize = settings.lyricsTranslationFontSize + overlay.translationFontSizeDeltaPx
        config.typography.secondaryFontWeight = fontWeight(Double(clampedTranslationWeight))

        if let palette {
            config.appearance.palette = paletteForWindow(palette)
        }
        config.effects.isBlurEnabled = role.enableBlur
        config.effects.wordFadeWidth = role.wordFadeWidth
        config.effects.highlightMode = settings.lyricsDiscreteWordHighlightEnabled ? .discrete : .smooth

        config.motion.isSpringEnabled = role.enableSpring && springSettings.enabled
        config.motion.springDuration = springSettings.duration
        config.motion.springBounce = springSettings.bounce
        config.motion.dynamicSpringDuration = springSettings.dynamicDuration
        config.motion.customPositionSpring = nil

        config.behavior.timing.trackOffset = combinedOffsetMs / 1000
        config.behavior.timing.seekOffset = clampedTrackOffsetMs / 1000
        config.behavior.timing.leadIn = max(0, settings.lyricsLeadInMs) / 1000
        config.behavior.timing.nearSwitchGap = max(0, min(500, settings.lyricsNearSwitchGapMs)) / 1000

        config.performance.renderScale = max(0.35, min(1, role.renderScale))
        config.performance.fpsCap = max(0, role.fpsCap)
        config.performance.overscan = max(0, Double(role.overscanPx))
        return config
    }

    static func base(role: LyricsSurfaceRole) -> LyricsConfiguration {
        var configuration = LyricsConfiguration()

        // Muci's OKLCH palettes and skin hierarchies encode exact foreground/inactive
        // contrast. Keep MelismaKit's surface multipliers neutral and use normal
        // compositing by default; skins that want additive blending opt in explicitly.
        configuration.appearance.contentOpacity = 1.0
        configuration.appearance.inactiveRowOpacity = 1.0
        configuration.appearance.compositing.surfaceBlendMode = .normal
        // Window word ink varies alpha. Fullscreen uses separate opaque
        // active/inactive colors, including dedicated line-timed colors.
        configuration.appearance.compositing.isOpaqueSurface = role == .fullscreen
        configuration.appearance.compositing.renderPass = .all

        // Muci's FullscreenLyricsCoordinator owns end-of-lyrics auto-hide and cover
        // transitions; keep MelismaKit's internal outro fade disabled by default.
        configuration.behavior.outro.autoHide = false

        // Keep Muci's geometry and reading defaults. Kit's adaptive
        // top anchor + 64 pt would move the window focus down by another row.
        configuration.layout.focusPosition = role == .main ? 0.27 : 0.35
        configuration.layout.focusAnchor = .center
        configuration.layout.focusOffset = 0
        configuration.layout.alwaysPostpositionsBackground = false
        configuration.content.preferredTranslationLanguage = "zh-Hans"
        configuration.content.obscenityMaskCharacter = "*"
        configuration.behavior.interaction.pointerExitDelay = 0
        configuration.effects.blurRadius = 2.25
        configuration.effects.blurTransition = 0.45
        configuration.effects.isBlurEnabled = role.enableBlur
        configuration.effects.bakesSettledBlur = role.bakeSettledBlur
        configuration.effects.isGlowEnabled = true
        configuration.effects.isEmphasisEnabled = true
        configuration.effects.wordFadeWidth = role.wordFadeWidth

        // FullscreenNativeLyricsLayer and v2 fullscreen skins apply their own
        // animated SwiftUI edge masks; disable MelismaKit's internal shader fade
        // on fullscreen to avoid double-feathering at the viewport edges.
        if role == .fullscreen {
            configuration.effects.topEdgeFadeFraction = 0
            configuration.effects.bottomEdgeFadeFraction = 0
        }

        configuration.motion.isSpringEnabled = role.enableSpring
        configuration.motion.springDuration = AppSettings.defaultLyricSpringDuration
        configuration.motion.springBounce = AppSettings.defaultLyricSpringBounce
        configuration.motion.customPositionSpring = nil
        configuration.motion.dynamicSpringDuration = AppSettings.defaultLyricDynamicSpringDurationEnabled
        configuration.motion.focusesInterludeSlot = true

        switch role {
        case .fullscreen:
            configuration.layout.lineWrapping = .balanced
        case .main, .batchPreview, .standalone, .menuBar:
            configuration.layout.lineWrapping = .automatic
        }

        configuration.performance.renderScale = role.supportsLyricsRenderQuality
            ? AppSettings.shared.lyricsRenderQualityScale
            : role.renderScale
        configuration.performance.fpsCap = role.fpsCap
        configuration.performance.overscan = Double(role.overscanPx)
        configuration.performance.cacheBudgetBytes = role.glyphCacheBudgetBytes

        configuration.layout.interludeDotScale = {
            switch role {
            case .main: return 1.6
            case .fullscreen, .standalone: return 1.45
            case .batchPreview, .menuBar: return 1.25
            }
        }()

        // Surface baselines keep translation/romanization enabled by default;
        // NativeLyricsSurfaceManager resolves live user toggles on every apply
        // so turning a line off and back on never leaves a surface stuck false.
        configuration.content.showsTranslation = true
        configuration.content.showsRomanization = true
        configuration.content.showsRuby = true
        return configuration
    }

    /// Apply a fullscreen theme or v2 skin lyrics configuration payload.
    /// Keep skin keys independent from Kit's configuration names. Legacy
    /// effects without a Kit equivalent are diagnosed by the compositor.
    static func fromJSON(
        _ json: String,
        role: LyricsSurfaceRole,
        fallback: LyricsConfiguration? = nil
    ) -> LyricsConfiguration? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        var configuration = fallback ?? base(role: role)
        apply(object, to: &configuration, role: role)
        return configuration
    }

    /// Applies a pre-parsed custom skin override onto the App's host base and
    /// restores all host-owned guardrails (`performance`, user/track timing
    /// offsets, and system Reduce Motion) AFTER the patch runs so neither flat
    /// legacy keys nor structured `config` fields can bypass host policy.
    static func applySkinOverride(
        _ values: [String: Any],
        to hostBase: LyricsConfiguration,
        role: LyricsSurfaceRole,
        reduceMotion: Bool = false
    ) -> LyricsConfiguration {
        var configuration = hostBase
        apply(values, to: &configuration, role: role)
        configuration.performance = hostBase.performance
        configuration.performance.cacheBudgetBytes = min(
            configuration.performance.cacheBudgetBytes,
            role.glyphCacheBudgetBytes
        )
        configuration.behavior.timing.trackOffset = hostBase.behavior.timing.trackOffset
        configuration.behavior.timing.seekOffset = hostBase.behavior.timing.seekOffset
        configuration.behavior.timing.highlightAdvance = hostBase.behavior.timing.highlightAdvance
        if reduceMotion {
            configuration.motion.isSpringEnabled = false
        }
        return configuration
    }

    static func apply(_ values: [String: Any], to configuration: inout LyricsConfiguration, role: LyricsSurfaceRole) {
        if let allowed = allowedUserSettings(values["userSettings"]) {
            resetUserSettings(except: allowed, in: &configuration, role: role)
        }

        // MARK: Typography
        if let value = double(values["fontSize"]) { configuration.typography.fontSize = max(10, value) }
        if let value = double(values["fontWeight"]) { configuration.typography.fontWeight = fontWeight(value) }
        var mainFamilies: [String] = []
        if let value = string(values["fontFamilyMain"]) {
            mainFamilies = fontNames(value)
            configuration.typography.fontFamily = mainFamilies.first ?? configuration.typography.fontFamily
            // LyricsFontResolver appends a generic Latin fallback after the
            // script-specific choices. It must never become the CJK face.
            if mainFamilies.last == "Helvetica Neue", value.contains("-apple-system") {
                mainFamilies.removeLast()
            }
        }
        if let value = string(values["fontFamilyLatin"]) {
            configuration.typography.fontFamily = firstFontName(
                value,
                fallback: configuration.typography.fontFamily ?? LyricsFontDefaults.english
            )
        }
        if let value = string(values["fontFamilyCJK"]) {
            configuration.typography.cjkFontFamily = firstFontName(
                value,
                fallback: configuration.typography.cjkFontFamily ?? LyricsFontDefaults.chinese
            )
        } else if mainFamilies.count > 1, let fallbackCJK = mainFamilies.last {
            // Backward-compatible parsing for older JSON that only carried a
            // CSS family list: the last non-system candidate is the intended
            // CJK family in LyricsFontResolver's ordering.
            configuration.typography.cjkFontFamily = fallbackCJK
        }
        if let value = double(values["translationFontSize"]) { configuration.typography.secondaryFontSize = value }
        if let value = double(values["translationFontWeight"]) { configuration.typography.secondaryFontWeight = fontWeight(value) }
        if let value = string(values["fontFamilyTranslation"]) {
            configuration.typography.secondaryFontFamily = firstFontName(
                value,
                fallback: configuration.typography.secondaryFontFamily ?? LyricsFontDefaults.translation
            )
        }

        // MARK: Performance & Layout
        if let value = double(values["renderScale"]) { configuration.performance.renderScale = max(0.35, min(1, value)) }
        if let value = int(values["fpsCap"]) { configuration.performance.fpsCap = max(0, value) }
        if let value = int(values["cacheBudgetBytes"]) {
            configuration.performance.cacheBudgetBytes = min(max(1024 * 1024, value), role.glyphCacheBudgetBytes)
        }
        if let value = double(values["overscanPx"]) { configuration.performance.overscan = max(0, value) }
        if let value = double(values["horizontalPadding"]) { configuration.layout.horizontalPadding = max(0, value) }
        if let value = double(values["alignPosition"]) { configuration.layout.focusPosition = value }
        if let value = double(values["alignOffset"]) { configuration.layout.focusOffset = value }
        if let value = string(values["alignAnchor"]) {
            configuration.layout.focusAnchor = value == "bottom" ? .bottom : value == "top" ? .top : .center
        }
        if let value = string(values["lineWrapping"]), let wrapping = LyricsLineWrapping(rawValue: value) {
            configuration.layout.lineWrapping = wrapping
        }
        if let value = bool(values["hidePassedLines"]) { configuration.layout.hidesPassedLines = value }
        if let value = bool(values["alwaysPostpositionBackground"]) { configuration.layout.alwaysPostpositionsBackground = value }
        if let value = double(values["interludeDotScale"]) { configuration.layout.interludeDotScale = max(0.2, value) }

        // MARK: Effects & Highlight
        if let value = double(values["wordFadeWidth"]) { configuration.effects.wordFadeWidth = max(0.05, value) }
        if let value = string(values["wordHighlightMode"]) {
            configuration.effects.highlightMode = value == "discrete" ? .discrete : .smooth
        }
        if let value = string(values["highlight"]) {
            configuration.effects.highlightMode = value == "discrete" ? .discrete : .smooth
            configuration.effects.forcesLineTiming = value == "line"
        }
        if let value = bool(values["enableGlow"]) { configuration.effects.isGlowEnabled = value }
        if let value = bool(values["enableEmphasis"]) { configuration.effects.isEmphasisEnabled = value }
        if let value = bool(values["enableScale"]) { configuration.effects.isInactiveRowScaleEnabled = value }
        if let value = bool(values["lineTimingOnly"]) { configuration.effects.forcesLineTiming = value }
        if let value = bool(values["enableBlur"]) { configuration.effects.isBlurEnabled = value }
        if let value = bool(values["bakeSettledBlur"]) { configuration.effects.bakesSettledBlur = value }
        if let value = double(values["glowRadiusScale"]) { configuration.effects.glowRadiusScale = max(0, value) }

        // v2 has its own live-height SwiftUI mask even on window surfaces.
        if values["topFadeRange"] != nil || values["topEdgeOpacity"] != nil {
            configuration.effects.topEdgeFadeFraction = 0
        }
        if values["bottomFadeRange"] != nil || values["bottomEdgeOpacity"] != nil {
            configuration.effects.bottomEdgeFadeFraction = 0
        }

        // MARK: Timing & Interaction
        if let value = double(values["leadInMs"]) { configuration.behavior.timing.leadIn = max(0, value) / 1000 }
        if let value = double(values["nearSwitchGapMs"]) { configuration.behavior.timing.nearSwitchGap = max(0, value) / 1000 }
        if let value = double(values["timeOffsetMs"]) { configuration.behavior.timing.trackOffset = value / 1000 }
        if let value = double(values["seekTimeOffsetMs"]) { configuration.behavior.timing.seekOffset = value / 1000 }
        if let value = bool(values["preserveCompletedHighlight"]) {
            configuration.behavior.timing.preservesCompletedParallelHighlight = value
        }
        if let value = bool(values["hoverBackground"]) {
            configuration.behavior.interaction.showsHoverBackground = value
        }

        // MARK: Content
        if let value = bool(values["showTranslation"]) { configuration.content.showsTranslation = value }
        if let value = bool(values["showRomanization"]) { configuration.content.showsRomanization = value }
        if let value = bool(values["showRuby"]) { configuration.content.showsRuby = value }
        if let value = string(values["bottomText"]) {
            configuration.content.footerText = value.isEmpty ? nil : value
        }
        if let value = string(values["translationLanguage"]) {
            configuration.content.preferredTranslationLanguage = value.isEmpty ? nil : value
        }
        if let value = string(values["romanizationLanguage"]) {
            configuration.content.preferredRomanizationLanguage = value.isEmpty ? nil : value
        }
        if let value = string(values["obscenity"]), let filter = obscenityFilter(value) {
            configuration.content.obscenityFilter = filter
        }
        if let value = string(values["maskCharacter"]), !value.isEmpty {
            configuration.content.obscenityMaskCharacter = value
        }

        // MARK: Spring & Motion
        if let value = bool(values["enableSpring"]) { configuration.motion.isSpringEnabled = value }
        if double(values["springDuration"]) != nil || double(values["springBounce"]) != nil {
            if let duration = double(values["springDuration"]) {
                configuration.motion.springDuration = max(
                    AppSettings.lyricSpringDurationRange.lowerBound,
                    min(AppSettings.lyricSpringDurationRange.upperBound, duration)
                )
            }
            if let bounce = double(values["springBounce"]) {
                configuration.motion.springBounce = max(
                    AppSettings.lyricSpringBounceRange.lowerBound,
                    min(AppSettings.lyricSpringBounceRange.upperBound, bounce)
                )
            }
            configuration.motion.customPositionSpring = nil
        }
        if let value = bool(values["dynamicSpringDuration"]) {
            configuration.motion.dynamicSpringDuration = value
        }

        // MARK: Appearance & Compositing
        if let value = double(values["blendOpacity"]) { configuration.appearance.contentOpacity = value }
        if values["backdropColor"] != nil {
            configuration.appearance.backdropColor = color(values["backdropColor"], fallback: .black)
        }
        applyCompositing(values, role: role, to: &configuration)

        // MARK: Palette
        var palette = resolvedPalette(for: configuration)
        var paletteModified = false

        if values["textColor"] != nil {
            palette.mainActive = color(values["textColor"], fallback: .white)
            paletteModified = true
        }
        if let raw = values["fullscreenActiveColor"] ?? values["coverBlurMainActiveColor"] {
            palette.mainActive = color(raw, fallback: palette.mainActive)
            paletteModified = true
        }
        if let raw = values["fullscreenInactiveColor"] ?? values["coverBlurMainInactiveColor"] {
            palette.mainInactive = color(raw, fallback: palette.mainInactive)
            palette.lineTimingInactive = nil
            paletteModified = true
        }
        if let raw = values["fullscreenLineTimingInactiveColor"] ?? values["coverBlurLineTimingInactiveColor"] {
            palette.lineTimingInactive = color(raw, fallback: palette.mainInactive)
            paletteModified = true
        }
        if let raw = values["fullscreenSubColor"] ?? values["coverBlurSubColor"] {
            palette.secondary = color(raw, fallback: palette.secondary)
            palette.lineTimingSecondary = nil
            paletteModified = true
        }
        if let raw = values["fullscreenLineTimingSubInactiveColor"] ?? values["coverBlurLineTimingSubInactiveColor"] {
            palette.lineTimingSecondary = color(raw, fallback: palette.secondary)
            paletteModified = true
        }
        if let raw = values["fullscreenBackgroundColor"] ?? values["coverBlurBackgroundColor"] {
            palette.backgroundActive = color(raw, fallback: palette.backgroundActive)
            paletteModified = true
        }
        if let raw = values["fullscreenBackgroundInactiveColor"] ?? values["coverBlurBackgroundInactiveColor"] {
            palette.backgroundInactive = color(raw, fallback: palette.backgroundInactive)
            paletteModified = true
        }
        if let raw = values["fullscreenBackgroundKaraokeActiveColor"] ?? values["coverBlurBackgroundKaraokeActiveColor"] {
            palette.backgroundKaraoke = color(raw, fallback: palette.backgroundKaraoke)
            paletteModified = true
        }
        if let raw = values["fullscreenEmphasisGlowColor"] ?? values["coverBlurMainGlowColor"] {
            palette.emphasisGlow = color(raw, fallback: palette.emphasisGlow)
            paletteModified = true
        }
        if let value = double(values["fullscreenBackgroundBaseOpacity"] ?? values["coverBlurBackgroundBaseOpacity"]) {
            palette.backgroundBaseOpacity = value
            paletteModified = true
        }
        if let value = double(values["fullscreenBackgroundKaraokeOpacity"] ?? values["coverBlurBackgroundKaraokeOpacity"]) {
            palette.backgroundKaraokeOpacity = value
            paletteModified = true
        }
        if paletteModified {
            configuration.appearance.palette = palette
        }

        // MARK: Motion sub-object (v2 skin contract)
        if let motion = values["motion"] as? [String: Any] {
            if let value = double(motion["blurRadius"]) { configuration.effects.blurRadius = max(0, value) }
            if let value = double(motion["maximumBlurRadius"] ?? motion["maxBlurRadius"]) {
                configuration.effects.maxBlurRadius = max(0, value)
            }
            if let value = double(motion["blurTransition"]) { configuration.effects.blurTransition = max(0, value) }
            if let value = double(motion["pointerExitDelay"]) {
                configuration.behavior.interaction.pointerExitDelay = max(0, value)
            }
            if let value = double(motion["browseResumeDelay"]) {
                configuration.behavior.interaction.browseResumeDelay = max(0, value)
            }
            if let value = double(motion["clickStagger"]) { configuration.motion.clickStagger = max(0, value) }
            if let value = double(motion["backgroundTransition"]) { configuration.motion.backgroundTransition = max(0, value) }
            if let value = double(motion["exitFade"]) { configuration.motion.exitFade = max(0, value) }
            if let value = double(motion["catchUpMinimum"]) { configuration.motion.catchUpMinimum = max(0, value) }
            if let value = double(motion["catchUpMaximum"]) { configuration.motion.catchUpMaximum = max(0, value) }
            if let value = double(motion["highlightAnticipation"]) {
                configuration.behavior.timing.highlightAnticipation = max(0, value)
            }
            if let value = bool(motion["dynamicSpringDuration"]) { configuration.motion.dynamicSpringDuration = value }
            if let value = bool(motion["focusInterludeSlot"] ?? motion["focusesInterludeSlot"]) {
                configuration.motion.focusesInterludeSlot = value
            }
        }

        applyHierarchy(values, to: &configuration)

        if let paletteValues = values["palette"] as? [String: Any] {
            var explicit = resolvedPalette(for: configuration)
            let directFields: [(String, WritableKeyPath<LyricsPalette, LyricsColor>)] = [
                ("mainActive", \.mainActive),
                ("mainInactive", \.mainInactive),
                ("translation", \.secondary),
                ("secondary", \.secondary),
                ("backgroundActive", \.backgroundActive),
                ("backgroundInactive", \.backgroundInactive),
                ("backgroundKaraoke", \.backgroundKaraoke),
                ("emphasisGlow", \.emphasisGlow),
                ("footer", \.footer),
            ]
            for (name, keyPath) in directFields where paletteValues[name] != nil {
                explicit[keyPath: keyPath] = color(paletteValues[name], fallback: explicit[keyPath: keyPath])
            }
            if paletteValues["mainInactive"] != nil { explicit.lineTimingInactive = nil }
            if paletteValues["translation"] != nil || paletteValues["secondary"] != nil {
                explicit.lineTimingSecondary = nil
            }
            if paletteValues["lineTimingInactive"] != nil {
                explicit.lineTimingInactive = color(
                    paletteValues["lineTimingInactive"],
                    fallback: explicit.lineTimingInactive ?? explicit.mainInactive
                )
            }
            if let raw = paletteValues["lineTimingSecondary"] ?? paletteValues["lineTimingSubInactive"] {
                explicit.lineTimingSecondary = color(raw, fallback: explicit.lineTimingSecondary ?? explicit.secondary)
            }
            if let value = double(paletteValues["backgroundBaseOpacity"]) { explicit.backgroundBaseOpacity = value }
            if let value = double(paletteValues["backgroundKaraokeOpacity"]) { explicit.backgroundKaraokeOpacity = value }
            configuration.appearance.palette = explicit
        }

        if let configValues = values["config"] as? [String: Any] {
            applySkinConfigPatch(configValues, to: &configuration)
        }

        configuration.performance.cacheBudgetBytes = min(
            configuration.performance.cacheBudgetBytes,
            role.glyphCacheBudgetBytes
        )
    }

    /// Skin `userSettings`: the App lyrics settings groups a skin leaves to the user —
    /// "all" (default), "none", or a list of `font`, `highlight`, `spring`.
    nonisolated static let userSettingGroups: Set<String> = ["font", "highlight", "spring"]

    nonisolated static func allowedUserSettings(_ value: Any?) -> Set<String>? {
        if let text = value as? String { return text == "all" ? nil : text == "none" ? [] : [text] }
        if let list = value as? [Any] { return Set(list.compactMap { $0 as? String }) }
        return nil
    }

    /// Groups the skin keeps return to the App defaults before its own values apply,
    /// so the result never depends on what the user chose. Timing offsets always stay with the App.
    private static func resetUserSettings(
        except allowed: Set<String>,
        in configuration: inout LyricsConfiguration,
        role: LyricsSurfaceRole
    ) {
        if !allowed.contains("font") {
            let isDark = ThemeStore.shared.colorScheme == .dark
            configuration.typography.fontFamily = LyricsFontDefaults.english
            configuration.typography.cjkFontFamily = LyricsFontDefaults.chinese
            configuration.typography.fontSize = 32
            configuration.typography.fontWeight = fontWeight(isDark ? 100 : 600)
            configuration.typography.secondaryFontFamily = LyricsFontDefaults.translation
            configuration.typography.secondaryFontSize = nil
            configuration.typography.secondaryFontWeight = fontWeight(isDark ? 100 : 500)
        }
        if !allowed.contains("highlight") { configuration.effects.highlightMode = .smooth }
        if !allowed.contains("spring") {
            configuration.motion.isSpringEnabled = role.enableSpring
            configuration.motion.springDuration = AppSettings.defaultLyricSpringDuration
            configuration.motion.springBounce = AppSettings.defaultLyricSpringBounce
            configuration.motion.customPositionSpring = nil
            configuration.motion.dynamicSpringDuration = AppSettings.defaultLyricDynamicSpringDurationEnabled
        }
    }

    /// `hierarchy` derives the receding tones from the active colour: by alpha ("opacity")
    /// or opaquely toward the backdrop ("brightness"). An explicit `palette` still wins.
    private static func applyHierarchy(_ values: [String: Any], to configuration: inout LyricsConfiguration) {
        var palette = resolvedPalette(for: configuration)
        var modified = false

        if values["activeColor"] != nil {
            palette.mainActive = color(values["activeColor"], fallback: palette.mainActive)
            palette.emphasisGlow = palette.mainActive
            palette.backgroundKaraoke = palette.mainActive
            modified = true
        }

        guard let mode = string(values["hierarchy"]), mode == "opacity" || mode == "brightness" else {
            if modified { configuration.appearance.palette = palette }
            return
        }

        // The hierarchy already encodes contrast in each ink's color/alpha.
        configuration.appearance.compositing.isOpaqueSurface = true
        let active = palette.mainActive
        let level = max(0, min(1, double(values["inactiveLevel"]) ?? 0.45))
        let subLevel = max(0, min(1, double(values["translationLevel"]) ?? 0.62))
        let isLight = 0.2126 * active.red + 0.7152 * active.green + 0.0722 * active.blue > 0.5
        let base = values["hierarchyBase"] == nil ? (isLight ? LyricsColor.black : .white)
            : color(values["hierarchyBase"], fallback: isLight ? .black : .white)
        func tone(_ amount: Double) -> LyricsColor {
            if mode == "opacity" {
                var result = active
                result.alpha = active.alpha * amount
                return result
            }
            return LyricsColor(
                base.red + (active.red - base.red) * amount,
                base.green + (active.green - base.green) * amount,
                base.blue + (active.blue - base.blue) * amount,
                alpha: active.alpha,
                displayP3: active.usesDisplayP3
            )
        }
        palette.mainInactive = tone(level)
        palette.lineTimingInactive = tone(level)
        palette.secondary = tone(subLevel)
        palette.lineTimingSecondary = tone(subLevel)
        if mode == "opacity" {
            // Opacity-hierarchy skins dim background vocals through alpha so
            // highlighted backing lines stay clearly softer than the main line.
            palette.backgroundActive = tone(min(0.62, max(subLevel, 0.48)))
            palette.backgroundInactive = tone(level * 0.85)
            palette.backgroundKaraoke = active
            if values["fullscreenBackgroundBaseOpacity"] == nil && values["coverBlurBackgroundBaseOpacity"] == nil {
                palette.backgroundBaseOpacity = 0.72
            }
            if values["fullscreenBackgroundKaraokeOpacity"] == nil && values["coverBlurBackgroundKaraokeOpacity"] == nil {
                palette.backgroundKaraokeOpacity = 0.52
            }
        } else {
            // Brightness-hierarchy skins keep full opacity and step background
            // vocal lightness down through the app's OKColor / OKLCH color science.
            let mainInactive = palette.mainInactive
            palette.backgroundKaraoke = perceptualBrightnessMix(from: mainInactive, to: active, t: 0.54)
            palette.backgroundActive = perceptualBrightnessMix(from: mainInactive, to: active, t: 0.46)
            palette.backgroundInactive = perceptualBrightnessMix(from: base, to: mainInactive, t: 0.85)
            if values["fullscreenBackgroundBaseOpacity"] == nil && values["coverBlurBackgroundBaseOpacity"] == nil {
                palette.backgroundBaseOpacity = 1.0
            }
            if values["fullscreenBackgroundKaraokeOpacity"] == nil && values["coverBlurBackgroundKaraokeOpacity"] == nil {
                palette.backgroundKaraokeOpacity = 1.0
            }
        }
        configuration.appearance.palette = palette
    }

    private static func resolvedPalette(for configuration: LyricsConfiguration) -> LyricsPalette {
        if let existing = configuration.appearance.palette {
            return existing
        }
        return ThemeStore.shared.colorScheme == .dark ? .dark : .light
    }

    private static func perceptualBrightnessMix(
        from start: LyricsColor,
        to end: LyricsColor,
        t: Double
    ) -> LyricsColor {
        func toOKLCH(_ color: LyricsColor) -> OKColor.OKLCH {
            // The OKColor matrix expects linear sRGB, not P3 code values.
            let rgb = color.usesDisplayP3
                ? NSColor(displayP3Red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
                    .usingColorSpace(.extendedSRGB) : nil
            let lab = OKColor.linearSRGBToOKLab(
                r: OKColor.sRGBToLinear(rgb?.redComponent ?? CGFloat(color.red)),
                g: OKColor.sRGBToLinear(rgb?.greenComponent ?? CGFloat(color.green)),
                b: OKColor.sRGBToLinear(rgb?.blueComponent ?? CGFloat(color.blue))
            )
            return OKColor.okLabToOKLCH(lab)
        }
        let mixed = OKColor.oklabLerp(
            toOKLCH(start),
            toOKLCH(end),
            t: CGFloat(max(0, min(1, t)))
        )
        let nsColor = OKColor.okLCHToNSColor(mixed, alpha: CGFloat(end.alpha))
        guard let rgb = nsColor.usingColorSpace(end.usesDisplayP3 ? .displayP3 : .sRGB) else {
            return end
        }
        return LyricsColor(
            Double(rgb.redComponent),
            Double(rgb.greenComponent),
            Double(rgb.blueComponent),
            alpha: Double(rgb.alphaComponent),
            displayP3: end.usesDisplayP3
        )
    }

    static func paletteForWindow(_ palette: ThemePalette) -> LyricsPalette {
        var result = palette.scheme == .dark ? LyricsPalette.dark : LyricsPalette.light
        result.mainActive = color(palette.activeLine, fallback: result.mainActive)
        result.mainInactive = color(palette.inactiveLine, fallback: LyricsColor(0.42, 0.44, 0.49))
        result.lineTimingInactive = result.mainInactive
        result.secondary = result.mainInactive
        result.lineTimingSecondary = result.secondary
        result.backgroundKaraoke = result.mainActive
        result.emphasisGlow = result.mainActive
        result.footer = result.mainInactive
        return result
    }

    /// Muci's weight pickers offer the standard CSS steps. Hand those to
    /// MelismaKit as its semantic cases so its resolver chooses a concrete
    /// family face (for example `SFPro-Semibold`) through the family members.
    ///
    /// A numeric `.css` weight takes MelismaKit's `wght` variation-axis path
    /// first. On macOS the SF Pro family reports a weight axis, but CoreText's
    /// variation copy silently leaves the Regular face in place (the copied
    /// font has no `wght` variation and keeps the Regular metrics). The
    /// numeric path treats that non-nil copy as success, so the weight setting
    /// is dropped. Semantic weights skip that path for every family, which
    /// also keeps the light/dark window weights and the fullscreen weight on
    /// the same reliable resolver. In-between values supplied by skins keep
    /// their exact CSS value for fonts whose variable axis does work.
    private static func fontWeight(_ cssValue: Double) -> LyricsFontWeight {
        let clamped = max(100, min(900, cssValue))
        let step = clamped.rounded()
        if abs(clamped - step) < 0.001 {
            switch Int(step) {
            case 100: return .ultraLight
            case 200: return .thin
            case 300: return .light
            case 400: return .regular
            case 500: return .medium
            case 600: return .semibold
            case 700: return .bold
            case 800: return .heavy
            case 900: return .black
            default: break
            }
        }
        return .css(clamped)
    }

    private static func firstFontName(_ value: String, fallback: String) -> String {
        let candidate = fontNames(value).first
        return candidate ?? fallback
    }

    private static func fontNames(_ value: String) -> [String] {
        value
            .split(separator: ",")
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            .filter {
                guard !$0.isEmpty, !$0.hasPrefix("-") else { return false }
                let lower = $0.lowercased()
                return lower != "sans-serif"
                    && lower != "serif"
                    && lower != "system-ui"
                    && lower != "ui-sans-serif"
            }
    }

    private static func color(_ value: Any?, fallback: LyricsColor) -> LyricsColor {
        NativeLyricsSurfaceManager.color(value, fallback: fallback)
    }

    private static func blendMode(_ value: String) -> LyricsBlendMode {
        switch value.lowercased() {
        case "plus-lighter", "pluslighter": return .plusLighter
        case "plus-darker", "plusdarker": return .plusDarker
        case "screen": return .screen
        case "overlay": return .overlay
        case "lighten": return .lighten
        case "darken": return .darken
        case "multiply": return .multiply
        case "color-dodge", "colordodge": return .colorDodge
        case "saturation": return .saturation
        default: return .normal
        }
    }

    private static func renderPass(_ value: String) -> LyricsRenderPass? {
        switch value.lowercased() {
        case "all", "full": return .all
        case "base": return .base
        case "highlight": return .highlight
        default: return nil
        }
    }

    private static func obscenityFilter(_ value: String) -> LyricsObscenityFilter? {
        switch value.lowercased() {
        case "disabled", "none", "off": return .disabled
        case "full": return .full
        case "partial": return .partial
        default: return nil
        }
    }

    private static var reportedLimitations = Set<String>()

    private static func warnOnce(_ message: String) {
        if reportedLimitations.insert(message).inserted {
            Log.warning("[lyrics.native] " + message, category: .lyrics)
        }
    }

    private static func applyCompositing(
        _ values: [String: Any],
        role: LyricsSurfaceRole,
        to configuration: inout LyricsConfiguration
    ) {
        let profile = string(values["coverBlurFullscreenGenericProfile"])
        let surface = string(values["surface"])
        let generic = bool(values["coverBlurFullscreenGenericMode"])
        let cover = generic == true || profile != nil || surface == "coverBlurLight" || surface == "coverBlurDark"
        if let generic {
            configuration.appearance.compositing.isOpaqueSurface = generic || role == .fullscreen
            configuration.appearance.compositing.renderPass = .all
        }
        if let surface {
            switch surface {
            case "window", "coreReference": configuration.appearance.compositing.isOpaqueSurface = false
            case "appleStyle", "artisticFullscreen", "coverBlurLight", "coverBlurDark":
                configuration.appearance.compositing.isOpaqueSurface = true
            default: break
            }
        }
        if let dodge = bool(values["fullscreenLyricDodgeMode"]) {
            configuration.appearance.compositing.isOpaqueSurface = dodge
        }
        if cover { configuration.appearance.compositing.isOpaqueSurface = true }
        if let value = string(values["coverBlurRenderLayer"]), let pass = renderPass(value) {
            configuration.appearance.compositing.renderPass = pass
        }
        if let suppress = bool(values["coverBlurSuppressEmphasisGlow"]) {
            configuration.effects.isGlowEnabled = !suppress && (bool(values["enableGlow"]) ?? true)
        }
        if bool(values["coverBlurHideActiveMainLine"]) == true {
            warnOnce("MelismaKit cannot hide only the active main line; coverBlurHideActiveMainLine is unavailable.")
        }
        // The built-in cover host already applies its SwiftUI blend and sends
        // explicit normal. A v2 skin may request the old automatic profile.
        if let value = string(values["mixBlendMode"]), value != "automatic" {
            configuration.appearance.compositing.surfaceBlendMode = blendMode(value)
        } else if cover {
            configuration.appearance.compositing.surfaceBlendMode =
                profile == "darker" || surface == "coverBlurDark" ? .plusDarker : .plusLighter
        } else if values["mixBlendMode"] != nil || generic == false {
            configuration.appearance.compositing.surfaceBlendMode = .normal
        }
        // fullscreenAppleStyleMode / coverBlurFullscreenThemeColor were
        // metadata in the old renderer too. Ink comes from the semantic palette.
        var channel = configuration.appearance.compositing.channelBlend
        if let object = values["channelBlend"] as? [String: Any] {
            if let value = string(object["inactive"]) { channel.inactive = blendMode(value) }
            if let value = string(object["current"]) { channel.current = blendMode(value) }
            if let value = string(object["highlight"]) { channel.highlight = blendMode(value) }
        }
        if let value = string(values["inactiveBlendMode"]) { channel.inactive = blendMode(value) }
        if let value = string(values["currentBlendMode"]) { channel.current = blendMode(value) }
        if let value = string(values["highlightBlendMode"]) { channel.highlight = blendMode(value) }
        configuration.appearance.compositing.channelBlend = channel
        // The kit exposes the channel fields, but its Metal renderer only checks
        // whether any was set. A uniform request can be applied at the host;
        // differing inks cannot be represented by a single surface blend.
        if channel.inactive != nil || channel.current != nil || channel.highlight != nil {
            let mode = channel.inactive ?? .normal
            if mode == (channel.current ?? .normal) && mode == (channel.highlight ?? .normal) {
                configuration.appearance.compositing.surfaceBlendMode = mode
            } else {
                warnOnce("MelismaKit has no separate ink blending; using mixBlendMode for mixed channelBlend values.")
            }
        }
    }

    private static func string(_ value: Any?) -> String? { value as? String }
    private static func bool(_ value: Any?) -> Bool? { value as? Bool }
    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }
    private static func double(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    // MARK: - Versioned Structured Skin Config (`props.config`)

    /// Applies a typed, per-field fault-isolated patch targeting MelismaKit's
    /// `LyricsConfiguration` groups. Value types (`LyricsColor`, `LyricsFontWeight`,
    /// `SpringParameters`) are replaced as whole values rather than merged as raw
    /// dictionaries, and invalid fields log a path-scoped warning and are skipped
    /// without discarding other valid fields.
    private static func applySkinConfigPatch(
        _ patch: [String: Any],
        to configuration: inout LyricsConfiguration
    ) {
        let knownGroups: Set<String> = [
            "typography", "layout", "appearance", "motion", "effects", "content", "behavior", "performance",
        ]
        for key in patch.keys.sorted() where !knownGroups.contains(key) {
            Log.warning("[lyrics.native] config.\(key): unknown configuration group (ignored)", category: .lyrics)
        }
        if patch["performance"] != nil {
            Log.warning("[lyrics.native] config.performance: host-owned group (ignored)", category: .lyrics)
        }
        if let raw = patch["typography"] {
            if let dict = raw as? [String: Any] { applyConfigTypography(dict, to: &configuration.typography) }
            else { warnInvalidConfig("typography", expected: "object") }
        }
        if let raw = patch["layout"] {
            if let dict = raw as? [String: Any] { applyConfigLayout(dict, to: &configuration.layout) }
            else { warnInvalidConfig("layout", expected: "object") }
        }
        if let raw = patch["appearance"] {
            if let dict = raw as? [String: Any] { applyConfigAppearance(dict, to: &configuration) }
            else { warnInvalidConfig("appearance", expected: "object") }
        }
        if let raw = patch["motion"] {
            if let dict = raw as? [String: Any] { applyConfigMotion(dict, to: &configuration.motion) }
            else { warnInvalidConfig("motion", expected: "object") }
        }
        if let raw = patch["effects"] {
            if let dict = raw as? [String: Any] { applyConfigEffects(dict, to: &configuration.effects) }
            else { warnInvalidConfig("effects", expected: "object") }
        }
        if let raw = patch["content"] {
            if let dict = raw as? [String: Any] { applyConfigContent(dict, to: &configuration.content) }
            else { warnInvalidConfig("content", expected: "object") }
        }
        if let raw = patch["behavior"] {
            if let dict = raw as? [String: Any] { applyConfigBehavior(dict, to: &configuration.behavior) }
            else { warnInvalidConfig("behavior", expected: "object") }
        }
    }

    private static func applyConfigTypography(
        _ values: [String: Any],
        to typography: inout LyricsConfiguration.Typography
    ) {
        let known: Set<String> = [
            "fontFamily", "cjkFontFamily", "fontSize", "fontWeight",
            "secondaryFontFamily", "secondaryFontSize", "secondaryFontWeight",
            "backgroundFontFamily", "backgroundFontSize", "backgroundFontWeight",
        ]
        warnUnknownKeys(values, known: known, prefix: "typography")
        applyOptionalString(values, key: "fontFamily", prefix: "typography") { typography.fontFamily = $0 }
        applyOptionalString(values, key: "cjkFontFamily", prefix: "typography") { typography.cjkFontFamily = $0 }
        applyOptionalDouble(values, key: "fontSize", prefix: "typography", clamp: 10...160) { typography.fontSize = $0 }
        applyOptionalFontWeight(values, key: "fontWeight", prefix: "typography") { typography.fontWeight = $0 }
        applyOptionalString(values, key: "secondaryFontFamily", prefix: "typography") { typography.secondaryFontFamily = $0 }
        applyOptionalDouble(values, key: "secondaryFontSize", prefix: "typography", clamp: 8...120) { typography.secondaryFontSize = $0 }
        applyOptionalFontWeight(values, key: "secondaryFontWeight", prefix: "typography") { typography.secondaryFontWeight = $0 }
        applyOptionalString(values, key: "backgroundFontFamily", prefix: "typography") { typography.backgroundFontFamily = $0 }
        applyOptionalDouble(values, key: "backgroundFontSize", prefix: "typography", clamp: 8...120) { typography.backgroundFontSize = $0 }
        applyOptionalFontWeight(values, key: "backgroundFontWeight", prefix: "typography") { typography.backgroundFontWeight = $0 }
    }

    private static func applyConfigLayout(
        _ values: [String: Any],
        to layout: inout LyricsConfiguration.Layout
    ) {
        let known: Set<String> = [
            "focusPosition", "focusAnchor", "focusOffset", "horizontalPadding",
            "lineWrapping", "hidesPassedLines", "alwaysPostpositionsBackground", "interludeDotScale",
        ]
        warnUnknownKeys(values, known: known, prefix: "layout")
        applyOptionalDouble(values, key: "focusPosition", prefix: "layout", clamp: 0...1) { layout.focusPosition = $0 }
        if let raw = values["focusAnchor"] {
            if let text = string(raw) {
                switch text {
                case "top": layout.focusAnchor = .top
                case "center": layout.focusAnchor = .center
                case "bottom": layout.focusAnchor = .bottom
                default: warnInvalidConfig("layout.focusAnchor", expected: "'top' | 'center' | 'bottom'")
                }
            } else { warnInvalidConfig("layout.focusAnchor", expected: "string") }
        }
        applyDouble(values, key: "focusOffset", prefix: "layout") { layout.focusOffset = $0 }
        applyOptionalDouble(values, key: "horizontalPadding", prefix: "layout", clamp: 0...400) { layout.horizontalPadding = $0 }
        if let raw = values["lineWrapping"] {
            if let text = string(raw), let wrapping = LyricsLineWrapping(rawValue: text) {
                layout.lineWrapping = wrapping
            } else { warnInvalidConfig("layout.lineWrapping", expected: "LyricsLineWrapping rawValue") }
        }
        applyBool(values, key: "hidesPassedLines", prefix: "layout") { layout.hidesPassedLines = $0 }
        applyBool(values, key: "alwaysPostpositionsBackground", prefix: "layout") { layout.alwaysPostpositionsBackground = $0 }
        applyDouble(values, key: "interludeDotScale", prefix: "layout", clamp: 0.2...5) { layout.interludeDotScale = $0 }
    }

    private static func applyConfigAppearance(
        _ values: [String: Any],
        to configuration: inout LyricsConfiguration
    ) {
        let known: Set<String> = ["palette", "backdropColor", "contentOpacity", "inactiveRowOpacity", "compositing"]
        warnUnknownKeys(values, known: known, prefix: "appearance")
        applyDouble(values, key: "contentOpacity", prefix: "appearance", clamp: 0...1) { configuration.appearance.contentOpacity = $0 }
        applyDouble(values, key: "inactiveRowOpacity", prefix: "appearance", clamp: 0...1) { configuration.appearance.inactiveRowOpacity = $0 }
        if let raw = values["backdropColor"] {
            if raw is NSNull {
                configuration.appearance.backdropColor = nil
            } else if let parsed = parseConfigColor(raw) {
                configuration.appearance.backdropColor = parsed
            } else {
                warnInvalidConfig("appearance.backdropColor", expected: "color string, {red,green,blue,alpha}, or null")
            }
        }
        if let raw = values["palette"] {
            if raw is NSNull {
                configuration.appearance.palette = nil
            } else if let dict = raw as? [String: Any] {
                var palette = resolvedPalette(for: configuration)
                applyConfigPalette(dict, to: &palette)
                configuration.appearance.palette = palette
            } else {
                warnInvalidConfig("appearance.palette", expected: "object or null")
            }
        }
        if let raw = values["compositing"] {
            if let dict = raw as? [String: Any] {
                applyConfigCompositing(dict, to: &configuration.appearance.compositing)
            } else {
                warnInvalidConfig("appearance.compositing", expected: "object")
            }
        }
    }

    private static func applyConfigPalette(
        _ values: [String: Any],
        to palette: inout LyricsPalette
    ) {
        let known: Set<String> = [
            "mainActive", "mainInactive", "lineTimingInactive", "secondary", "lineTimingSecondary",
            "backgroundActive", "backgroundInactive", "backgroundKaraoke", "emphasisGlow", "footer",
            "backgroundBaseOpacity", "backgroundKaraokeOpacity",
        ]
        warnUnknownKeys(values, known: known, prefix: "appearance.palette")
        let requiredColorFields: [(String, WritableKeyPath<LyricsPalette, LyricsColor>)] = [
            ("mainActive", \.mainActive),
            ("mainInactive", \.mainInactive),
            ("secondary", \.secondary),
            ("backgroundActive", \.backgroundActive),
            ("backgroundInactive", \.backgroundInactive),
            ("backgroundKaraoke", \.backgroundKaraoke),
            ("emphasisGlow", \.emphasisGlow),
            ("footer", \.footer),
        ]
        for (key, path) in requiredColorFields where values[key] != nil {
            if let parsed = parseConfigColor(values[key]!) {
                palette[keyPath: path] = parsed
            } else {
                warnInvalidConfig("appearance.palette.\(key)", expected: "color")
            }
        }
        for (key, path) in [
            ("lineTimingInactive", \LyricsPalette.lineTimingInactive),
            ("lineTimingSecondary", \LyricsPalette.lineTimingSecondary),
        ] where values[key] != nil {
            let raw = values[key]!
            if raw is NSNull {
                palette[keyPath: path] = nil
            } else if let parsed = parseConfigColor(raw) {
                palette[keyPath: path] = parsed
            } else {
                warnInvalidConfig("appearance.palette.\(key)", expected: "color or null")
            }
        }
        applyDouble(values, key: "backgroundBaseOpacity", prefix: "appearance.palette", clamp: 0...1) {
            palette.backgroundBaseOpacity = $0
        }
        applyDouble(values, key: "backgroundKaraokeOpacity", prefix: "appearance.palette", clamp: 0...1) {
            palette.backgroundKaraokeOpacity = $0
        }
    }

    private static func applyConfigCompositing(
        _ values: [String: Any],
        to compositing: inout LyricsCompositing
    ) {
        let known: Set<String> = ["renderPass", "isOpaqueSurface", "surfaceBlendMode", "channelBlend"]
        warnUnknownKeys(values, known: known, prefix: "appearance.compositing")
        if let raw = values["renderPass"] {
            if let text = string(raw), let pass = renderPass(text) {
                compositing.renderPass = pass
            } else { warnInvalidConfig("appearance.compositing.renderPass", expected: "'all' | 'base' | 'highlight'") }
        }
        applyBool(values, key: "isOpaqueSurface", prefix: "appearance.compositing") { compositing.isOpaqueSurface = $0 }
        if let raw = values["surfaceBlendMode"] {
            if let text = string(raw), let mode = parseBlendMode(text) {
                compositing.surfaceBlendMode = mode
            } else { warnInvalidConfig("appearance.compositing.surfaceBlendMode", expected: "LyricsBlendMode") }
        }
        if let raw = values["channelBlend"] {
            if let dict = raw as? [String: Any] {
                warnUnknownKeys(dict, known: ["inactive", "current", "highlight"], prefix: "appearance.compositing.channelBlend")
                applyOptionalBlendMode(dict, key: "inactive", prefix: "appearance.compositing.channelBlend") { compositing.channelBlend.inactive = $0 }
                applyOptionalBlendMode(dict, key: "current", prefix: "appearance.compositing.channelBlend") { compositing.channelBlend.current = $0 }
                applyOptionalBlendMode(dict, key: "highlight", prefix: "appearance.compositing.channelBlend") { compositing.channelBlend.highlight = $0 }
            } else { warnInvalidConfig("appearance.compositing.channelBlend", expected: "object") }
        }
    }

    private static func applyConfigMotion(
        _ values: [String: Any],
        to motion: inout LyricsConfiguration.Motion
    ) {
        let known: Set<String> = [
            "isSpringEnabled", "springDuration", "springBounce", "dynamicSpringDuration",
            "customPositionSpring", "resizeSpring", "clickStagger", "backgroundTransition",
            "focusesInterludeSlot", "exitFade", "exitFadeDelay", "exitBlurDelay",
            "outroExitDuration", "catchUpMinimum", "catchUpMaximum",
        ]
        warnUnknownKeys(values, known: known, prefix: "motion")
        applyBool(values, key: "isSpringEnabled", prefix: "motion") { motion.isSpringEnabled = $0 }
        applyDouble(values, key: "springDuration", prefix: "motion", clamp: AppSettings.lyricSpringDurationRange) {
            motion.springDuration = $0
            motion.customPositionSpring = nil
        }
        applyDouble(values, key: "springBounce", prefix: "motion", clamp: AppSettings.lyricSpringBounceRange) {
            motion.springBounce = $0
            motion.customPositionSpring = nil
        }
        applyBool(values, key: "dynamicSpringDuration", prefix: "motion") { motion.dynamicSpringDuration = $0 }
        if let raw = values["customPositionSpring"] {
            if raw is NSNull {
                motion.customPositionSpring = nil
            } else if let spring = parseSpringParameters(raw) {
                motion.customPositionSpring = spring
            } else {
                warnInvalidConfig("motion.customPositionSpring", expected: "{mass,damping,stiffness,isSoft} or null")
            }
        }
        if let raw = values["resizeSpring"] {
            if let spring = parseSpringParameters(raw) {
                motion.resizeSpring = spring
            } else {
                warnInvalidConfig("motion.resizeSpring", expected: "{mass,damping,stiffness,isSoft}")
            }
        }
        applyDouble(values, key: "clickStagger", prefix: "motion", clamp: 0...1) { motion.clickStagger = $0 }
        applyDouble(values, key: "backgroundTransition", prefix: "motion", clamp: 0...5) { motion.backgroundTransition = $0 }
        applyBool(values, key: "focusesInterludeSlot", prefix: "motion") { motion.focusesInterludeSlot = $0 }
        applyDouble(values, key: "exitFade", prefix: "motion", clamp: 0...5) { motion.exitFade = $0 }
        applyDouble(values, key: "exitFadeDelay", prefix: "motion", clamp: 0...5) { motion.exitFadeDelay = $0 }
        applyDouble(values, key: "exitBlurDelay", prefix: "motion", clamp: 0...5) { motion.exitBlurDelay = $0 }
        applyDouble(values, key: "outroExitDuration", prefix: "motion", clamp: 0...10) { motion.outroExitDuration = $0 }
        applyDouble(values, key: "catchUpMinimum", prefix: "motion", clamp: 0...5) { motion.catchUpMinimum = $0 }
        applyDouble(values, key: "catchUpMaximum", prefix: "motion", clamp: 0...5) { motion.catchUpMaximum = $0 }
    }

    private static func applyConfigEffects(
        _ values: [String: Any],
        to effects: inout LyricsConfiguration.Effects
    ) {
        let known: Set<String> = [
            "highlightMode", "wordFadeWidth", "topEdgeFadeFraction", "bottomEdgeFadeFraction",
            "forcesLineTiming", "isBlurEnabled", "blurRadius", "blurRowStep", "maxBlurRadius",
            "blurTransition", "bakesSettledBlur", "isInactiveRowScaleEnabled", "inactiveRowScale",
            "isEmphasisEnabled", "groupsEmphasisByWord", "isGlowEnabled", "glowRadiusScale", "glowExposure",
        ]
        warnUnknownKeys(values, known: known, prefix: "effects")
        if let raw = values["highlightMode"] {
            if let text = string(raw) {
                switch text {
                case "smooth": effects.highlightMode = .smooth
                case "discrete": effects.highlightMode = .discrete
                default: warnInvalidConfig("effects.highlightMode", expected: "'smooth' | 'discrete'")
                }
            } else { warnInvalidConfig("effects.highlightMode", expected: "string") }
        }
        applyDouble(values, key: "wordFadeWidth", prefix: "effects", clamp: 0.05...10) { effects.wordFadeWidth = $0 }
        applyDouble(values, key: "topEdgeFadeFraction", prefix: "effects", clamp: 0...0.5) { effects.topEdgeFadeFraction = $0 }
        applyDouble(values, key: "bottomEdgeFadeFraction", prefix: "effects", clamp: 0...0.5) { effects.bottomEdgeFadeFraction = $0 }
        applyBool(values, key: "forcesLineTiming", prefix: "effects") { effects.forcesLineTiming = $0 }
        applyBool(values, key: "isBlurEnabled", prefix: "effects") { effects.isBlurEnabled = $0 }
        applyDouble(values, key: "blurRadius", prefix: "effects", clamp: 0...40) { effects.blurRadius = $0 }
        applyDouble(values, key: "blurRowStep", prefix: "effects", clamp: 0...20) { effects.blurRowStep = $0 }
        applyDouble(values, key: "maxBlurRadius", prefix: "effects", clamp: 0...60) { effects.maxBlurRadius = $0 }
        applyDouble(values, key: "blurTransition", prefix: "effects", clamp: 0...5) { effects.blurTransition = $0 }
        applyBool(values, key: "bakesSettledBlur", prefix: "effects") { effects.bakesSettledBlur = $0 }
        applyBool(values, key: "isInactiveRowScaleEnabled", prefix: "effects") { effects.isInactiveRowScaleEnabled = $0 }
        applyDouble(values, key: "inactiveRowScale", prefix: "effects", clamp: 0.5...1.2) { effects.inactiveRowScale = $0 }
        applyBool(values, key: "isEmphasisEnabled", prefix: "effects") { effects.isEmphasisEnabled = $0 }
        applyBool(values, key: "groupsEmphasisByWord", prefix: "effects") { effects.groupsEmphasisByWord = $0 }
        applyBool(values, key: "isGlowEnabled", prefix: "effects") { effects.isGlowEnabled = $0 }
        applyDouble(values, key: "glowRadiusScale", prefix: "effects", clamp: 0...5) { effects.glowRadiusScale = $0 }
        applyDouble(values, key: "glowExposure", prefix: "effects", clamp: 0...20) { effects.glowExposure = $0 }
    }

    private static func applyConfigContent(
        _ values: [String: Any],
        to content: inout LyricsConfiguration.Content
    ) {
        let known: Set<String> = [
            "showsTranslation", "showsRomanization", "showsRuby",
            "preferredTranslationLanguage", "preferredRomanizationLanguage",
            "obscenityFilter", "obscenityMaskCharacter", "footerText",
        ]
        warnUnknownKeys(values, known: known, prefix: "content")
        applyBool(values, key: "showsTranslation", prefix: "content") { content.showsTranslation = $0 }
        applyBool(values, key: "showsRomanization", prefix: "content") { content.showsRomanization = $0 }
        applyBool(values, key: "showsRuby", prefix: "content") { content.showsRuby = $0 }
        applyOptionalString(values, key: "preferredTranslationLanguage", prefix: "content") {
            content.preferredTranslationLanguage = $0
        }
        applyOptionalString(values, key: "preferredRomanizationLanguage", prefix: "content") {
            content.preferredRomanizationLanguage = $0
        }
        if let raw = values["obscenityFilter"] {
            if let text = string(raw), let filter = obscenityFilter(text) {
                content.obscenityFilter = filter
            } else { warnInvalidConfig("content.obscenityFilter", expected: "'disabled' | 'partial' | 'full'") }
        }
        if let raw = values["obscenityMaskCharacter"] {
            if let text = string(raw), !text.isEmpty {
                content.obscenityMaskCharacter = text
            } else { warnInvalidConfig("content.obscenityMaskCharacter", expected: "non-empty string") }
        }
        applyOptionalString(values, key: "footerText", prefix: "content") { content.footerText = $0 }
    }

    private static func applyConfigBehavior(
        _ values: [String: Any],
        to behavior: inout LyricsConfiguration.Behavior
    ) {
        warnUnknownKeys(values, known: ["timing", "interaction", "outro"], prefix: "behavior")
        if let raw = values["timing"] {
            if let dict = raw as? [String: Any] {
                let locked: Set<String> = ["trackOffset", "seekOffset", "highlightAdvance", "visualAdvance"]
                let known: Set<String> = Set([
                    "isLeadInEnabled", "advanceStrategy", "leadIn", "nearSwitchGap",
                    "bridgeShortGap", "backgroundYieldsToNextLine", "preservesCompletedParallelHighlight",
                    "highlightAnticipation",
                ]).union(locked)
                warnUnknownKeys(dict, known: known, prefix: "behavior.timing")
                for key in locked.sorted() where dict[key] != nil {
                    Log.warning("[lyrics.native] config.behavior.timing.\(key): host-owned timing offset (ignored)", category: .lyrics)
                }
                applyBool(dict, key: "isLeadInEnabled", prefix: "behavior.timing") { behavior.timing.isLeadInEnabled = $0 }
                if let strategyRaw = dict["advanceStrategy"] {
                    if let text = string(strategyRaw), let strategy = LyricsAdvanceStrategy(rawValue: text) {
                        behavior.timing.advanceStrategy = strategy
                    } else { warnInvalidConfig("behavior.timing.advanceStrategy", expected: "LyricsAdvanceStrategy rawValue") }
                }
                applyDouble(dict, key: "leadIn", prefix: "behavior.timing", clamp: 0...5) { behavior.timing.leadIn = $0 }
                applyDouble(dict, key: "nearSwitchGap", prefix: "behavior.timing", clamp: 0...2) { behavior.timing.nearSwitchGap = $0 }
                applyDouble(dict, key: "bridgeShortGap", prefix: "behavior.timing", clamp: 0...5) { behavior.timing.bridgeShortGap = $0 }
                applyBool(dict, key: "backgroundYieldsToNextLine", prefix: "behavior.timing") { behavior.timing.backgroundYieldsToNextLine = $0 }
                applyBool(dict, key: "preservesCompletedParallelHighlight", prefix: "behavior.timing") { behavior.timing.preservesCompletedParallelHighlight = $0 }
                applyDouble(dict, key: "highlightAnticipation", prefix: "behavior.timing", clamp: 0...2) { behavior.timing.highlightAnticipation = $0 }
            } else { warnInvalidConfig("behavior.timing", expected: "object") }
        }
        if let raw = values["interaction"] {
            if let dict = raw as? [String: Any] {
                warnUnknownKeys(
                    dict,
                    known: ["browseResumeDelay", "pointerExitDelay", "showsHoverBackground", "showsTapHighlight"],
                    prefix: "behavior.interaction"
                )
                applyOptionalDouble(dict, key: "browseResumeDelay", prefix: "behavior.interaction", clamp: 0...60) {
                    behavior.interaction.browseResumeDelay = $0
                }
                applyDouble(dict, key: "pointerExitDelay", prefix: "behavior.interaction", clamp: 0...5) {
                    behavior.interaction.pointerExitDelay = $0
                }
                applyBool(dict, key: "showsHoverBackground", prefix: "behavior.interaction") {
                    behavior.interaction.showsHoverBackground = $0
                }
                if let tapRaw = dict["showsTapHighlight"] {
                    if tapRaw is NSNull {
                        behavior.interaction.showsTapHighlight = nil
                    } else if let value = bool(tapRaw) {
                        behavior.interaction.showsTapHighlight = value
                    } else { warnInvalidConfig("behavior.interaction.showsTapHighlight", expected: "boolean or null") }
                }
            } else { warnInvalidConfig("behavior.interaction", expected: "object") }
        }
        if let raw = values["outro"] {
            if let dict = raw as? [String: Any] {
                warnUnknownKeys(
                    dict,
                    known: ["autoHide", "minimumDuration", "hideDelay", "fadeDuration"],
                    prefix: "behavior.outro"
                )
                applyBool(dict, key: "autoHide", prefix: "behavior.outro") { behavior.outro.autoHide = $0 }
                applyDouble(dict, key: "minimumDuration", prefix: "behavior.outro", clamp: 0...60) { behavior.outro.minimumDuration = $0 }
                applyDouble(dict, key: "hideDelay", prefix: "behavior.outro", clamp: 0...30) { behavior.outro.hideDelay = $0 }
                applyDouble(dict, key: "fadeDuration", prefix: "behavior.outro", clamp: 0...10) { behavior.outro.fadeDuration = $0 }
            } else { warnInvalidConfig("behavior.outro", expected: "object") }
        }
    }

    private static func warnInvalidConfig(_ path: String, expected: String) {
        Log.warning("[lyrics.native] config.\(path): expected \(expected) (ignored)", category: .lyrics)
    }

    private static func warnUnknownKeys(_ values: [String: Any], known: Set<String>, prefix: String) {
        for key in values.keys.sorted() where !known.contains(key) {
            Log.warning("[lyrics.native] config.\(prefix).\(key): unknown key (ignored)", category: .lyrics)
        }
    }

    private static func strictDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        return double(value)
    }

    private static func applyDouble(
        _ values: [String: Any],
        key: String,
        prefix: String,
        clamp range: ClosedRange<Double>? = nil,
        apply: (Double) -> Void
    ) {
        guard let raw = values[key] else { return }
        guard let value = strictDouble(raw), value.isFinite else {
            warnInvalidConfig("\(prefix).\(key)", expected: "number")
            return
        }
        if let range {
            apply(min(range.upperBound, max(range.lowerBound, value)))
        } else {
            apply(value)
        }
    }

    private static func applyOptionalDouble(
        _ values: [String: Any],
        key: String,
        prefix: String,
        clamp range: ClosedRange<Double>? = nil,
        apply: (Double?) -> Void
    ) {
        guard let raw = values[key] else { return }
        if raw is NSNull {
            apply(nil)
            return
        }
        guard let value = strictDouble(raw), value.isFinite else {
            warnInvalidConfig("\(prefix).\(key)", expected: "number or null")
            return
        }
        if let range {
            apply(min(range.upperBound, max(range.lowerBound, value)))
        } else {
            apply(value)
        }
    }

    private static func applyBool(
        _ values: [String: Any],
        key: String,
        prefix: String,
        apply: (Bool) -> Void
    ) {
        guard let raw = values[key] else { return }
        guard let value = bool(raw) else {
            warnInvalidConfig("\(prefix).\(key)", expected: "boolean")
            return
        }
        apply(value)
    }

    private static func applyOptionalString(
        _ values: [String: Any],
        key: String,
        prefix: String,
        apply: (String?) -> Void
    ) {
        guard let raw = values[key] else { return }
        if raw is NSNull {
            apply(nil)
            return
        }
        guard let text = string(raw) else {
            warnInvalidConfig("\(prefix).\(key)", expected: "string or null")
            return
        }
        apply(text.isEmpty ? nil : text)
    }

    private static func applyOptionalFontWeight(
        _ values: [String: Any],
        key: String,
        prefix: String,
        apply: (LyricsFontWeight?) -> Void
    ) {
        guard let raw = values[key] else { return }
        if raw is NSNull {
            apply(nil)
            return
        }
        if let number = double(raw), number.isFinite {
            apply(fontWeight(number))
            return
        }
        if let text = string(raw), let weight = parseNamedFontWeight(text) {
            apply(weight)
            return
        }
        warnInvalidConfig("\(prefix).\(key)", expected: "CSS weight number (100...900), weight name, or null")
    }

    private static func parseNamedFontWeight(_ name: String) -> LyricsFontWeight? {
        switch name.lowercased() {
        case "ultralight", "ultra-light": return .ultraLight
        case "thin": return .thin
        case "light": return .light
        case "regular", "normal": return .regular
        case "medium": return .medium
        case "semibold", "semi-bold": return .semibold
        case "bold": return .bold
        case "heavy": return .heavy
        case "black": return .black
        default: return nil
        }
    }

    private static func parseConfigColor(_ raw: Any) -> LyricsColor? {
        if let dict = raw as? [String: Any],
           let r = double(dict["red"]),
           let g = double(dict["green"]),
           let b = double(dict["blue"]) {
            let a = double(dict["alpha"]) ?? 1
            let p3 = bool(dict["usesDisplayP3"]) ?? false
            return LyricsColor(r, g, b, alpha: a, displayP3: p3)
        }
        let sentinel = LyricsColor(-1, -1, -1, alpha: -1)
        let parsed = color(raw, fallback: sentinel)
        return parsed == sentinel ? nil : parsed
    }

    private static func parseBlendMode(_ raw: String) -> LyricsBlendMode? {
        switch raw.lowercased() {
        case "normal": return .normal
        case "plus-lighter", "pluslighter": return .plusLighter
        case "plus-darker", "plusdarker": return .plusDarker
        case "screen": return .screen
        case "overlay": return .overlay
        case "lighten": return .lighten
        case "darken": return .darken
        case "multiply": return .multiply
        case "color-dodge", "colordodge": return .colorDodge
        case "saturation": return .saturation
        default: return nil
        }
    }

    private static func applyOptionalBlendMode(
        _ values: [String: Any],
        key: String,
        prefix: String,
        apply: (LyricsBlendMode?) -> Void
    ) {
        guard let raw = values[key] else { return }
        if raw is NSNull {
            apply(nil)
            return
        }
        if let text = string(raw), let mode = parseBlendMode(text) {
            apply(mode)
            return
        }
        warnInvalidConfig("\(prefix).\(key)", expected: "LyricsBlendMode or null")
    }

    private static func parseSpringParameters(_ raw: Any) -> SpringParameters? {
        guard let dict = raw as? [String: Any] else { return nil }
        let defaults = SpringParameters()
        let mass = double(dict["mass"]) ?? defaults.mass
        let damping = double(dict["damping"]) ?? defaults.damping
        let stiffness = double(dict["stiffness"]) ?? defaults.stiffness
        let isSoft = bool(dict["isSoft"]) ?? defaults.isSoft
        guard mass.isFinite, damping.isFinite, stiffness.isFinite else { return nil }
        return SpringParameters(
            mass: max(0.01, mass),
            damping: max(0.01, damping),
            stiffness: max(0.01, stiffness),
            isSoft: isSoft
        )
    }
}
