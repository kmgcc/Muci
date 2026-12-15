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
        config.effects.highlightMode = settings.amllDiscreteWordHighlightEnabled ? .discrete : .smooth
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
        config.performance.renderScale = role.supportsAMLLRenderQuality
            ? settings.amllLyricsRenderQualityScale
            : role.renderScale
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
        case .main, .batchPreview, .standalone:
            configuration.layout.lineWrapping = .automatic
        }

        configuration.performance.renderScale = role.supportsAMLLRenderQuality
            ? AppSettings.shared.amllLyricsRenderQualityScale
            : role.renderScale
        configuration.performance.fpsCap = role.fpsCap
        configuration.performance.overscan = Double(role.overscanPx)
        configuration.performance.cacheBudgetBytes = role.glyphCacheBudgetBytes

        configuration.layout.interludeDotScale = {
            switch role {
            case .main: return 1.6
            case .fullscreen, .standalone: return 1.45
            case .batchPreview: return 1.3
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
            configuration.typography.secondaryFontSize = 18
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
}
