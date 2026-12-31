//
//  SemanticPalette.swift
//  myPlayer2
//
//  Per-role colours derived from a single ArtworkColorAnalysis. UI surfaces
//  read these instead of running their own extraction.
//

import AppKit
import MuciFoundation
import SwiftUI

public struct SemanticPalette: Equatable, Sendable {
    public nonisolated let scheme: ColorScheme
    public nonisolated let analysis: ArtworkColorAnalysis

    public nonisolated let globalAccent: NSColor
    public nonisolated let uiAccentOnDark: NSColor
    public nonisolated let uiAccentOnLight: NSColor

    public nonisolated let ambientSurface: NSColor
    public nonisolated let artBackgroundPrimary: NSColor
    public nonisolated let artBackgroundSecondary: NSColor

    public nonisolated let readableTextOnArtwork: NSColor
    public nonisolated let secondaryTextOnArtwork: NSColor

    public nonisolated let windowLyricActive: NSColor
    public nonisolated let windowLyricInactive: NSColor

    public nonisolated let fullscreenLyricBase: NSColor
    public nonisolated let fullscreenLyricInactiveBase: NSColor

    public nonisolated let coverGradientDominant: NSColor
    public nonisolated let coverGradientText: NSColor

    /// Unified "compress UI on top of artwork" semantic. Owned by the palette
    /// so HomeHero / Library header / Fullscreen MiniPlayer / Cover Gradient
    /// Blur overlays can share one near-mono-aware foreground decision instead
    /// of each reinventing usesDarkForeground.
    public nonisolated let readabilityProfile: ArtworkReadabilityProfile

    /// Both polarity variants of the readability profile. Surfaces with a
    /// local contrast pass (Home Hero, Cover Blur fullscreen) pick the variant
    /// for their locally-resolved polarity; `readabilityProfile` above stays
    /// the global-polarity variant for existing consumers.
    public nonisolated let readabilityCandidates: ArtworkReadabilityCandidates

    /// Both polarity variants of the Cover Gradient Blur text colour. The
    /// light variant is what Cover Blur actually renders for light foreground,
    /// so a local contrast pass scores the real on-screen colour.
    public nonisolated let coverGradientTextCandidates: CoverGradientTextCandidates

    /// Control colour for the fullscreen mini player on chrome surfaces
    /// (default liquid-glass pill). When the mini player sits directly on
    /// artwork (Cover Gradient Blur "clear" material), the view consumes
    /// `readabilityProfile.foregroundPrimary` instead. The palette is
    /// OKLCH-lifted and crushes near-mono hue so the controls never read as
    /// faint pastels under grey covers.
    public nonisolated let miniPlayerControl: MiniPlayerControlPalette

    /// Three luminance-mapped stops for the dark cassette assets. The skin
    /// applies this only to `tapedark` and `darkhole`; all other cassette
    /// artwork remains source-authored.
    public nonisolated let cassetteTint: CassetteTintPalette

    /// Neutralized source colours for text rendered with Plus Lighter / Plus
    /// Darker. Both polarities are generated up front so a surface can choose
    /// its locally-correct foreground without doing colour math in the view.
    public nonisolated let plusBlendText: PlusBlendTextPalette

    /// Tinted-neutral foreground palette for ordinary App UI (sidebar text,
    /// library lists, settings labels, Home captions). Each role is derived
    /// from `globalAccent` hue at very low OKLCH chroma, crushing to
    /// achromatic on near-mono artwork.
    public nonisolated let appForeground: AppForegroundPalette

    /// Centralized lyric colour decisions. Swift owns the artwork-driven hue /
    /// lightness / near-mono policy; the Web layer only receives concrete
    /// colours and keeps rendering mechanics (opacity, blend mode, masks,
    /// shadows).
    public nonisolated let lyrics: LyricsColorPalette

    public nonisolated init(
        scheme: ColorScheme,
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor,
        uiAccentOnDark: NSColor,
        uiAccentOnLight: NSColor,
        ambientSurface: NSColor,
        artBackgroundPrimary: NSColor,
        artBackgroundSecondary: NSColor,
        readableTextOnArtwork: NSColor,
        secondaryTextOnArtwork: NSColor,
        windowLyricActive: NSColor,
        windowLyricInactive: NSColor,
        fullscreenLyricBase: NSColor,
        fullscreenLyricInactiveBase: NSColor,
        coverGradientDominant: NSColor,
        coverGradientText: NSColor,
        readabilityProfile: ArtworkReadabilityProfile,
        readabilityCandidates: ArtworkReadabilityCandidates,
        coverGradientTextCandidates: CoverGradientTextCandidates,
        miniPlayerControl: MiniPlayerControlPalette,
        cassetteTint: CassetteTintPalette,
        plusBlendText: PlusBlendTextPalette,
        appForeground: AppForegroundPalette,
        lyrics: LyricsColorPalette
    ) {
        self.scheme = scheme
        self.analysis = analysis
        self.globalAccent = globalAccent
        self.uiAccentOnDark = uiAccentOnDark
        self.uiAccentOnLight = uiAccentOnLight
        self.ambientSurface = ambientSurface
        self.artBackgroundPrimary = artBackgroundPrimary
        self.artBackgroundSecondary = artBackgroundSecondary
        self.readableTextOnArtwork = readableTextOnArtwork
        self.secondaryTextOnArtwork = secondaryTextOnArtwork
        self.windowLyricActive = windowLyricActive
        self.windowLyricInactive = windowLyricInactive
        self.fullscreenLyricBase = fullscreenLyricBase
        self.fullscreenLyricInactiveBase = fullscreenLyricInactiveBase
        self.coverGradientDominant = coverGradientDominant
        self.coverGradientText = coverGradientText
        self.readabilityProfile = readabilityProfile
        self.readabilityCandidates = readabilityCandidates
        self.coverGradientTextCandidates = coverGradientTextCandidates
        self.miniPlayerControl = miniPlayerControl
        self.cassetteTint = cassetteTint
        self.plusBlendText = plusBlendText
        self.appForeground = appForeground
        self.lyrics = lyrics
    }
}

public nonisolated enum LyricsCoverBlurBlendProfile: String, Equatable, Sendable {
    case lighter
    case darker

    public static func resolve(local: ArtworkForegroundPolarity?, fallbackLightness: CGFloat) -> Self {
        if let local { return local.usesDarkForeground ? .darker : .lighter }
        return fallbackLightness > 0.72 ? .darker : .lighter
    }

    public var paletteScheme: ColorScheme {
        switch self {
        case .lighter:
            return .dark
        case .darker:
            return .light
        }
    }
}

public nonisolated struct LyricsSurfaceColorSet: Equatable, Sendable {
    public let mainActive: NSColor
    public let mainInactive: NSColor
    public let lineTimingMainInactive: NSColor
    public let subActive: NSColor
    public let subInactive: NSColor
    public let lineTimingSubInactive: NSColor
}

public nonisolated struct LyricsColorPalette: Equatable, Sendable {
    public let windowActive: NSColor
    public let windowInactive: NSColor
    public let fullscreenBase: NSColor
    public let fullscreenInactiveBase: NSColor
    public let fullscreen: LyricsSurfaceColorSet
}

public nonisolated enum LyricSurfaceMode: String, Equatable, Sendable {
    case standard
    case artistic
    case coverBlur
    case appleStyle
}

public nonisolated enum LyricSurfaceBackgroundType: String, Equatable, Sendable {
    case standardSkin
    case artisticBackground
    case coverBlur
    case appleStyle
    case fallbackSkin
}

nonisolated enum LyricSeedState: String, Equatable, Sendable {
    case resolved
    case fallback
}

nonisolated struct LyricSurfaceContext: Equatable, Sendable {
    let mode: LyricSurfaceMode
    let scheme: ColorScheme
    let skinID: String
    let backgroundType: LyricSurfaceBackgroundType
    let coverBlurProfile: LyricsCoverBlurBlendProfile?
    let nearMonochrome: Bool
    let isUltraDark: Bool
    let hasTrustedHue: Bool
    let outputTarget: ColorRenderTarget
    let seedState: LyricSeedState
}

public nonisolated struct LyricSemanticRoleColor: Equatable, Sendable {
    public let oklch: OKLCHColor

    var nsColor: NSColor {
        ColorRenderingAdapter.makeNSColor(oklch, target: .displayP3)
    }

    func withAlpha(_ alpha: CGFloat) -> LyricSemanticRoleColor {
        LyricSemanticRoleColor(
            oklch: OKLCHColor(
                lightness: oklch.lightness,
                chroma: oklch.chroma,
                hue: oklch.hue,
                alpha: Double(alpha)
            )
        )
    }
}

public nonisolated struct LyricAlphaPolicy: Equatable, Sendable {
    let foregroundAlpha: CGFloat
    public let backgroundBaseOpacity: CGFloat
    public let backgroundKaraokeOpacity: CGFloat
    let dedicatedCoverBlurBackgroundBaseOpacity: CGFloat
    let dedicatedCoverBlurBackgroundKaraokeOpacity: CGFloat
    let emphasisGlowAlpha: CGFloat

    static func make(context: LyricSurfaceContext) -> LyricAlphaPolicy {
        switch context.mode {
        case .standard:
            return LyricAlphaPolicy(
                foregroundAlpha: 1,
                backgroundBaseOpacity: 0.38,
                backgroundKaraokeOpacity: 0.58,
                dedicatedCoverBlurBackgroundBaseOpacity: 0.34,
                dedicatedCoverBlurBackgroundKaraokeOpacity: 0.56,
                emphasisGlowAlpha: context.scheme == .light ? 0.36 : 0.50
            )
        case .artistic:
            return LyricAlphaPolicy(
                foregroundAlpha: 1,
                backgroundBaseOpacity: 1.0,
                backgroundKaraokeOpacity: 1.0,
                dedicatedCoverBlurBackgroundBaseOpacity: 0.34,
                dedicatedCoverBlurBackgroundKaraokeOpacity: 0.56,
                emphasisGlowAlpha: context.scheme == .light ? 0.30 : 0.45
            )
        case .coverBlur:
            switch context.coverBlurProfile {
            case .darker:
                return LyricAlphaPolicy(
                    foregroundAlpha: 1,
                    backgroundBaseOpacity: 0.40,
                    backgroundKaraokeOpacity: 0.60,
                    dedicatedCoverBlurBackgroundBaseOpacity: 0.36,
                    dedicatedCoverBlurBackgroundKaraokeOpacity: 0.58,
                    emphasisGlowAlpha: 0.16
                )
            case .lighter, .none:
                return LyricAlphaPolicy(
                    foregroundAlpha: 1,
                    backgroundBaseOpacity: 0.34,
                    backgroundKaraokeOpacity: 0.58,
                    dedicatedCoverBlurBackgroundBaseOpacity: 0.32,
                    dedicatedCoverBlurBackgroundKaraokeOpacity: 0.56,
                    emphasisGlowAlpha: 0.12
                )
            }
        case .appleStyle:
            return LyricAlphaPolicy(
                foregroundAlpha: 1,
                backgroundBaseOpacity: 0.34,
                backgroundKaraokeOpacity: 0.56,
                dedicatedCoverBlurBackgroundBaseOpacity: 0.32,
                dedicatedCoverBlurBackgroundKaraokeOpacity: 0.56,
                emphasisGlowAlpha: 0.14
            )
        }
    }
}

public nonisolated struct FullscreenLyricSemanticPalette: Equatable, Sendable {
    let context: LyricSurfaceContext
    public let alpha: LyricAlphaPolicy
    public let mainActive: LyricSemanticRoleColor
    public let mainInactive: LyricSemanticRoleColor
    public let lineTimingMainInactive: LyricSemanticRoleColor
    let subActive: LyricSemanticRoleColor
    let subInactive: LyricSemanticRoleColor
    public let lineTimingSubInactive: LyricSemanticRoleColor
    public let subColor: LyricSemanticRoleColor
    public let backgroundInactive: LyricSemanticRoleColor
    public let backgroundActive: LyricSemanticRoleColor
    public let backgroundKaraokeActive: LyricSemanticRoleColor
    public let emphasisGlow: LyricSemanticRoleColor
    let coverBlurMainGlow: LyricSemanticRoleColor
    let coverBlurSubGlow: LyricSemanticRoleColor

    public var foregroundColorSet: LyricsSurfaceColorSet {
        LyricsSurfaceColorSet(
            mainActive: mainActive.nsColor,
            mainInactive: mainInactive.nsColor,
            lineTimingMainInactive: lineTimingMainInactive.nsColor,
            subActive: subActive.nsColor,
            subInactive: subInactive.nsColor,
            lineTimingSubInactive: lineTimingSubInactive.nsColor
        )
    }
}

nonisolated struct LyricSeedResult: Equatable, Sendable {
    let seed: OKColor.OKLCH
    let state: LyricSeedState
}

nonisolated enum LyricSeedPolicy {
    static func standardSeed(
        preferred: NSColor,
        inactiveBaseColor: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> LyricSeedResult {
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            let l = OKColor.nsColorToOKLCH(inactiveBaseColor)?.l
                ?? OKColor.nsColorToOKLCH(preferred)?.l
                ?? 0.72
            return LyricSeedResult(seed: OKColor.OKLCH(l: l, c: 0, h: 0), state: .fallback)
        }

        let candidates: [NSColor?] = [
            preferred,
            analysis.primaryHueSourceColor,
            inactiveBaseColor,
            analysis.dominantColor,
            analysis.bestTextSourceColor,
            analysis.topPalette.first,
        ]
        return strongestSeed(in: candidates.compactMap { $0 }, fallbackLightness: 0.72)
    }

    static func artisticSeed(
        preferred: NSColor,
        inactiveBaseColor: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> LyricSeedResult {
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            let l = OKColor.nsColorToOKLCH(inactiveBaseColor)?.l
                ?? OKColor.nsColorToOKLCH(preferred)?.l
                ?? 0.72
            return LyricSeedResult(seed: OKColor.OKLCH(l: l, c: 0, h: 0), state: .fallback)
        }

        if let seed = SemanticPaletteFactory.artisticLyricsSingleSeed(
            preferred: preferred,
            averageBaseColor: inactiveBaseColor,
            analysis: analysis
        ) {
            return LyricSeedResult(seed: seed, state: .resolved)
        }
        return standardSeed(
            preferred: preferred,
            inactiveBaseColor: inactiveBaseColor,
            analysis: analysis
        )
    }

    static func coverBlurSeed(
        themeColor: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> LyricSeedResult {
        let themeLCH = OKColor.nsColorToOKLCH(themeColor)
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            return LyricSeedResult(
                seed: OKColor.OKLCH(l: themeLCH?.l ?? 0.48, c: 0, h: 0),
                state: .fallback
            )
        }
        if let themeLCH, themeLCH.c >= 0.018 {
            return LyricSeedResult(seed: themeLCH, state: .resolved)
        }
        let candidates: [NSColor?] = [
            themeColor,
            analysis.averageColor,
            analysis.dominantColor,
            analysis.primaryHueSourceColor,
            analysis.bestTextSourceColor,
        ]
        return strongestSeed(in: candidates.compactMap { $0 }, fallbackLightness: themeLCH?.l ?? 0.48)
    }

    static func appleStyleSeed(
        themeColor: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> LyricSeedResult {
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            let l = OKColor.nsColorToOKLCH(themeColor)?.l ?? 0.62
            return LyricSeedResult(seed: OKColor.OKLCH(l: l, c: 0, h: 0), state: .fallback)
        }
        let candidates: [NSColor?] = [
            themeColor,
            analysis.primaryHueSourceColor,
            analysis.averageColor,
            analysis.bestTextSourceColor,
        ]
        return strongestSeed(
            in: candidates.compactMap { $0 },
            fallbackLightness: OKColor.nsColorToOKLCH(themeColor)?.l ?? 0.62
        )
    }

    private static func strongestSeed(
        in colors: [NSColor],
        fallbackLightness: CGFloat
    ) -> LyricSeedResult {
        var best: OKColor.OKLCH?
        for color in colors {
            guard let lch = OKColor.nsColorToOKLCH(color) else { continue }
            if best == nil || lch.c > (best?.c ?? 0) {
                best = lch
            }
            if lch.c >= ColorSystemTokens.ToneLadder.lyricsSeedChromaPreferred {
                return LyricSeedResult(seed: lch, state: .resolved)
            }
        }
        if let best {
            return LyricSeedResult(
                seed: best.c >= 0.012 ? best : OKColor.OKLCH(l: best.l, c: best.c, h: best.h),
                state: best.c >= 0.018 ? .resolved : .fallback
            )
        }
        return LyricSeedResult(seed: OKColor.OKLCH(l: fallbackLightness, c: 0, h: 0), state: .fallback)
    }
}

nonisolated enum LyricPerceptualPolicy {
    static func makePalette(
        context: LyricSurfaceContext,
        seed: OKColor.OKLCH
    ) -> FullscreenLyricSemanticPalette {
        let alpha = LyricAlphaPolicy.make(context: context)
        let foreground = foregroundRoles(context: context, seed: seed)
        let background = backgroundRoles(context: context, seed: seed, foreground: foreground)
        let glow = glowRoles(context: context, seed: seed, foreground: foreground)
        // Cover Gradient Blur uses plus-lighter. Lift its ultra-dark inactive
        // text after deriving the background and glow roles from the base palette.
        let renderedForeground = foregroundRolesForRendering(foreground, context: context)

        return FullscreenLyricSemanticPalette(
            context: context,
            alpha: alpha,
            mainActive: renderedForeground.mainActive,
            mainInactive: renderedForeground.mainInactive,
            lineTimingMainInactive: renderedForeground.lineTimingMainInactive,
            subActive: renderedForeground.subActive,
            subInactive: renderedForeground.subInactive,
            lineTimingSubInactive: renderedForeground.lineTimingSubInactive,
            subColor: renderedForeground.subInactive,
            backgroundInactive: background.inactive,
            backgroundActive: background.active,
            backgroundKaraokeActive: background.karaokeActive,
            emphasisGlow: glow.emphasis.withAlpha(alpha.emphasisGlowAlpha),
            coverBlurMainGlow: glow.coverBlurMain,
            coverBlurSubGlow: glow.coverBlurSub
        )
    }

    private struct ForegroundRoles {
        let mainActive: LyricSemanticRoleColor
        let mainInactive: LyricSemanticRoleColor
        let lineTimingMainInactive: LyricSemanticRoleColor
        let subActive: LyricSemanticRoleColor
        let subInactive: LyricSemanticRoleColor
        let lineTimingSubInactive: LyricSemanticRoleColor
    }

    private struct BackgroundRoles {
        let inactive: LyricSemanticRoleColor
        let active: LyricSemanticRoleColor
        let karaokeActive: LyricSemanticRoleColor
    }

    private struct GlowRoles {
        let emphasis: LyricSemanticRoleColor
        let coverBlurMain: LyricSemanticRoleColor
        let coverBlurSub: LyricSemanticRoleColor
    }

    private static func foregroundRolesForRendering(
        _ foreground: ForegroundRoles,
        context: LyricSurfaceContext
    ) -> ForegroundRoles {
        guard context.mode == .coverBlur,
              context.skinID == "fullscreen.coverGradientBlur",
              context.coverBlurProfile == .lighter,
              context.isUltraDark else {
            return foreground
        }

        return ForegroundRoles(
            mainActive: foreground.mainActive,
            mainInactive: lightnessFloor(0.44, for: foreground.mainInactive),
            lineTimingMainInactive: lightnessFloor(0.39, for: foreground.lineTimingMainInactive),
            subActive: foreground.subActive,
            subInactive: lightnessFloor(0.365, for: foreground.subInactive),
            lineTimingSubInactive: lightnessFloor(0.335, for: foreground.lineTimingSubInactive)
        )
    }

    private static func lightnessFloor(
        _ floor: CGFloat,
        for color: LyricSemanticRoleColor
    ) -> LyricSemanticRoleColor {
        let current = color.oklch
        guard current.lightness < Double(floor) else { return color }
        return LyricSemanticRoleColor(
            oklch: OKLCHColor(
                lightness: Double(floor),
                chroma: current.chroma,
                hue: current.hue,
                alpha: current.alpha
            )
        )
    }

    private static func foregroundRoles(
        context: LyricSurfaceContext,
        seed: OKColor.OKLCH
    ) -> ForegroundRoles {
        if context.mode == .artistic {
            return ForegroundRoles(
                mainActive: artisticRole(.mainActive, seed: seed, context: context),
                mainInactive: artisticRole(.mainInactive, seed: seed, context: context),
                lineTimingMainInactive: artisticRole(.lineTimingMainInactive, seed: seed, context: context),
                subActive: artisticRole(.subActive, seed: seed, context: context),
                subInactive: artisticRole(.subInactive, seed: seed, context: context),
                lineTimingSubInactive: artisticRole(.lineTimingSubInactive, seed: seed, context: context)
            )
        }

        switch context.mode {
        case .standard:
            return context.scheme == .light
                ? lightStandardRoles(seed: seed, context: context)
                : darkStandardRoles(seed: seed, context: context)
        case .coverBlur:
            return context.coverBlurProfile == .darker
                ? coverBlurDarkerRoles(seed: seed, context: context)
                : coverBlurLighterRoles(seed: seed, context: context, appleStyle: false)
        case .appleStyle:
            return coverBlurLighterRoles(seed: seed, context: context, appleStyle: true)
        case .artistic:
            return darkStandardRoles(seed: seed, context: context)
        }
    }

    private static func darkStandardRoles(
        seed: OKColor.OKLCH,
        context: LyricSurfaceContext
    ) -> ForegroundRoles {
        let inactiveTrim: CGFloat = context.isUltraDark ? 0.10 : 0
        return ForegroundRoles(
            mainActive: role(seed, l: context.isUltraDark ? 0.905 : 0.930, cScale: 0.96, cFloor: 0.046, cCap: 0.132, context: context, hueShift: 0.002),
            mainInactive: role(seed, l: 0.560 - inactiveTrim, cScale: 0.70, cFloor: 0.032, cCap: 0.086, context: context, hueShift: -0.004),
            lineTimingMainInactive: role(seed, l: 0.530 - inactiveTrim, cScale: 0.62, cFloor: 0.026, cCap: 0.074, context: context, hueShift: -0.006),
            subActive: role(seed, l: context.isUltraDark ? 0.815 : 0.850, cScale: 0.86, cFloor: 0.040, cCap: 0.108, context: context, hueShift: 0.001),
            subInactive: role(seed, l: 0.505 - inactiveTrim, cScale: 0.58, cFloor: 0.024, cCap: 0.068, context: context, hueShift: -0.008),
            lineTimingSubInactive: role(seed, l: 0.475 - inactiveTrim, cScale: 0.50, cFloor: 0.020, cCap: 0.058, context: context, hueShift: -0.010)
        )
    }

    private static func lightStandardRoles(
        seed: OKColor.OKLCH,
        context: LyricSurfaceContext
    ) -> ForegroundRoles {
        return ForegroundRoles(
            mainActive: role(seed, l: 0.305, cScale: 0.72, cFloor: 0.024, cCap: 0.076, context: context, hueShift: -0.002),
            mainInactive: role(seed, l: 0.600, cScale: 0.58, cFloor: 0.020, cCap: 0.062, context: context, hueShift: 0.005),
            lineTimingMainInactive: role(seed, l: 0.635, cScale: 0.52, cFloor: 0.018, cCap: 0.056, context: context, hueShift: 0.007),
            subActive: role(seed, l: 0.415, cScale: 0.66, cFloor: 0.022, cCap: 0.070, context: context, hueShift: -0.001),
            subInactive: role(seed, l: 0.625, cScale: 0.50, cFloor: 0.018, cCap: 0.054, context: context, hueShift: 0.008),
            lineTimingSubInactive: role(seed, l: 0.660, cScale: 0.44, cFloor: 0.016, cCap: 0.048, context: context, hueShift: 0.010)
        )
    }

    private static func coverBlurLighterRoles(
        seed: OKColor.OKLCH,
        context: LyricSurfaceContext,
        appleStyle: Bool
    ) -> ForegroundRoles {
        let activeL: CGFloat = appleStyle ? 0.900 : 0.880
        let inactiveL: CGFloat = appleStyle ? 0.360 : (context.isUltraDark ? 0.340 : 0.320)
        return ForegroundRoles(
            mainActive: role(seed, l: activeL, cScale: 0.86, cFloor: 0.040, cCap: appleStyle ? 0.102 : 0.112, context: context, hueShift: 0.002),
            mainInactive: role(seed, l: inactiveL, cScale: 0.42, cFloor: 0.020, cCap: 0.060, context: context, hueShift: -0.006),
            lineTimingMainInactive: role(seed, l: inactiveL - 0.030, cScale: 0.36, cFloor: 0.016, cCap: 0.050, context: context, hueShift: -0.008),
            subActive: role(seed, l: appleStyle ? 0.470 : 0.405, cScale: 0.44, cFloor: 0.020, cCap: 0.058, context: context, hueShift: -0.002),
            subInactive: role(seed, l: inactiveL - 0.035, cScale: 0.30, cFloor: 0.014, cCap: 0.040, context: context, hueShift: -0.010),
            lineTimingSubInactive: role(seed, l: inactiveL - 0.060, cScale: 0.26, cFloor: 0.012, cCap: 0.034, context: context, hueShift: -0.012)
        )
    }

    private static func coverBlurDarkerRoles(
        seed: OKColor.OKLCH,
        context: LyricSurfaceContext
    ) -> ForegroundRoles {
        return ForegroundRoles(
            mainActive: role(seed, l: 0.385, cScale: 0.64, cFloor: 0.022, cCap: 0.070, context: context, hueShift: -0.003),
            mainInactive: role(seed, l: 0.815, cScale: 0.32, cFloor: 0.014, cCap: 0.044, context: context, hueShift: 0.006),
            lineTimingMainInactive: role(seed, l: 0.765, cScale: 0.28, cFloor: 0.012, cCap: 0.038, context: context, hueShift: 0.008),
            subActive: role(seed, l: 0.650, cScale: 0.34, cFloor: 0.014, cCap: 0.044, context: context, hueShift: 0.004),
            subInactive: role(seed, l: 0.790, cScale: 0.24, cFloor: 0.010, cCap: 0.034, context: context, hueShift: 0.010),
            lineTimingSubInactive: role(seed, l: 0.735, cScale: 0.20, cFloor: 0.008, cCap: 0.030, context: context, hueShift: 0.012)
        )
    }

    private static func artisticRole(
        _ role: PerceptualToneLadder.LyricsRole,
        seed: OKColor.OKLCH,
        context: LyricSurfaceContext
    ) -> LyricSemanticRoleColor {
        let tone = PerceptualToneLadder.artisticLyricsTone(
            base: seed,
            role: role,
            isUltraDark: context.scheme == .dark && context.isUltraDark,
            isNearMonochrome: context.nearMonochrome && !context.hasTrustedHue,
            scheme: context.scheme
        )
        return semanticColor(tone)
    }

    private static func backgroundRoles(
        context: LyricSurfaceContext,
        seed: OKColor.OKLCH,
        foreground: ForegroundRoles
    ) -> BackgroundRoles {
        let activeTone = okLCH(foreground.mainActive)
        let inactiveTone = okLCH(foreground.mainInactive)
        let karaokeWeight: CGFloat = {
            switch context.mode {
            case .coverBlur:
                return context.coverBlurProfile == .darker ? 0.56 : 0.60
            case .appleStyle:
                return 0.58
            case .artistic:
                return 0.46
            case .standard:
                return 0.56
            }
        }()
        let karaoke = OKColor.oklabLerp(inactiveTone, activeTone, t: karaokeWeight)
        let darkPolarity = expectsLightText(context)
        // Artistic background lyrics remain fully opaque (see LyricAlphaPolicy)
        // and convey hierarchy purely through OKLCH lightness: anchor the unlit
        // base slightly above `mainInactive` and let `karaokeActive` rise to a
        // clearly softer lightness tier below `mainActive`. Other modes keep the
        // `mainInactive`-anchored offset alongside renderer opacity dimming.
        let inactiveL = context.mode == .artistic
            ? inactiveTone.l + (darkPolarity ? 0.030 : -0.030)
            : inactiveTone.l + (darkPolarity ? -0.070 : 0.070)
        let activeL = foreground.subActive.oklch.lightness + (darkPolarity ? -0.040 : 0.040)
        return BackgroundRoles(
            inactive: role(seed, l: CGFloat(inactiveL), cScale: 0.46, cFloor: 0.012, cCap: 0.052, context: context, hueShift: darkPolarity ? -0.010 : 0.010),
            active: role(seed, l: CGFloat(activeL), cScale: 0.52, cFloor: 0.016, cCap: 0.060, context: context, hueShift: darkPolarity ? -0.004 : 0.004),
            karaokeActive: semanticColor(
                OKColor.OKLCH(
                    l: karaoke.l,
                    c: resolvedChroma(karaoke.c, floor: 0.018, cap: 0.070, context: context),
                    h: karaoke.h
                )
            )
        )
    }

    private static func glowRoles(
        context: LyricSurfaceContext,
        seed: OKColor.OKLCH,
        foreground: ForegroundRoles
    ) -> GlowRoles {
        let darkPolarity = expectsLightText(context)
        let emphasisL = darkPolarity
            ? min(0.96, CGFloat(foreground.mainActive.oklch.lightness) + 0.015)
            : max(0.18, CGFloat(foreground.mainActive.oklch.lightness) - 0.040)
        let emphasis = role(seed, l: emphasisL, cScale: 0.58, cFloor: 0.014, cCap: 0.064, context: context, hueShift: 0)
        let mainGlow = semanticColor(
            OKColor.OKLCH(
                l: darkPolarity ? 0.96 : 0.10,
                c: context.nearMonochrome && !context.hasTrustedHue ? 0 : 0.010,
                h: seed.h
            )
        ).withAlpha(context.coverBlurProfile == .darker ? 0.16 : 0.12)
        let subGlow = semanticColor(
            OKColor.OKLCH(
                l: darkPolarity ? 0.84 : 0.20,
                c: context.nearMonochrome && !context.hasTrustedHue ? 0 : 0.008,
                h: seed.h
            )
        ).withAlpha(context.coverBlurProfile == .darker ? 0.16 : 0.12)
        return GlowRoles(emphasis: emphasis, coverBlurMain: mainGlow, coverBlurSub: subGlow)
    }

    private static func role(
        _ seed: OKColor.OKLCH,
        l: CGFloat,
        cScale: CGFloat,
        cFloor: CGFloat,
        cCap: CGFloat,
        context: LyricSurfaceContext,
        hueShift: CGFloat
    ) -> LyricSemanticRoleColor {
        let c = resolvedChroma(seed.c * cScale, floor: cFloor, cap: cCap, context: context)
        let h = OKColor.normalizedHue(seed.h + hueShift)
        return semanticColor(OKColor.OKLCH(l: ColorMath.clamp(l, 0.02, 0.98), c: c, h: h))
    }

    private static func resolvedChroma(
        _ chroma: CGFloat,
        floor: CGFloat,
        cap: CGFloat,
        context: LyricSurfaceContext
    ) -> CGFloat {
        if context.nearMonochrome && !context.hasTrustedHue {
            return 0
        }
        let safeCap = max(0, cap)
        let safeFloor = min(max(0, floor), safeCap)
        return ColorMath.clamp(chroma, safeFloor, safeCap)
    }

    private static func semanticColor(_ lch: OKColor.OKLCH) -> LyricSemanticRoleColor {
        LyricSemanticRoleColor(oklch: OKLCHColor(lch, alpha: 1))
    }

    private static func okLCH(_ color: LyricSemanticRoleColor) -> OKColor.OKLCH {
        OKColor.OKLCH(
            l: CGFloat(color.oklch.lightness),
            c: CGFloat(color.oklch.chroma),
            h: CGFloat(color.oklch.hue ?? 0)
        )
    }

    private static func expectsLightText(_ context: LyricSurfaceContext) -> Bool {
        switch context.mode {
        case .coverBlur:
            return context.coverBlurProfile != .darker
        case .appleStyle:
            return true
        case .standard, .artistic:
            return context.scheme == .dark
        }
    }
}

/// "Compress UI on top of artwork" readability decision. One profile
/// per artwork — consumed by HomeHero overlay text, Fullscreen MiniPlayer
/// (when surface is artwork), and any future surface that draws over a
/// cover or its blur. The profile bakes in near-mono neutralisation so
/// downstream views never see a tinted output on a grey artwork.
///
/// Invariant: when `analysis.isNearMonochrome == true`, every foreground
/// colour exposed here has OKLCH chroma ≤
/// `ColorSystemTokens.ReadabilityProfile.nearMonoChromaCeiling`.
/// `ColorSystemSelfCheck.checkReadabilityProfileNearMonoNeutral`
/// asserts this with a small numerical slack.
public struct ArtworkReadabilityProfile: Equatable, Sendable {
    /// True when the artwork is bright enough that dark text is more
    /// readable than light text. Passes through `analysis.usesDarkForeground`;
    /// callers that need a stricter gate (e.g. blurred-cover surfaces)
    /// must layer their own check on top.
    public nonisolated let usesDarkForeground: Bool

    /// Mirrors `analysis.isNearMonochrome`. Surfaced here so consumers
    /// can react without coupling to ArtworkColorAnalysis directly.
    let isNearMonochrome: Bool

    /// Primary foreground for text and icons on artwork. Already
    /// near-mono-neutralised; alpha 1.0.
    public nonisolated let foregroundPrimary: NSColor

    /// Secondary foreground (artist row, captions, time labels). Same
    /// hue/L as primary, alpha `ReadabilityProfile.secondaryAlpha`.
    public nonisolated let foregroundSecondary: NSColor

    /// Tertiary foreground (small metadata, separators). Same hue/L,
    /// alpha `ReadabilityProfile.tertiaryAlpha`.
    public nonisolated let foregroundTertiary: NSColor

    /// Quaternary foreground (faint separators, watermarks). Same hue/L,
    /// alpha `ReadabilityProfile.quaternaryAlpha`.
    public nonisolated let foregroundQuaternary: NSColor

    /// Icon-tier foreground. Same as primary today; named distinctly so
    /// a future refactor can dial in a different chroma cap for SF Symbol
    /// rendering without touching text consumers.
    public nonisolated let iconForeground: NSColor
}

/// Both foreground-polarity variants of the artwork readability profile,
/// produced from one `ArtworkColorAnalysis`. Surfaces that perform their own
/// local contrast pass (Home Hero, Cover Gradient Blur fullscreen controls)
/// fetch the variant that matches their locally-resolved polarity instead of
/// re-reading the global `usesDarkForeground`. The global
/// `SemanticPalette.readabilityProfile` is still the global-polarity variant,
/// so existing consumers are unaffected.
public struct ArtworkReadabilityCandidates: Equatable, Sendable {
    public nonisolated let darkOnLightBackground: ArtworkReadabilityProfile
    public nonisolated let lightOnDarkBackground: ArtworkReadabilityProfile

    /// Selects the variant for a polarity. View-layer callers (Home Hero,
    /// Cover Blur fullscreen) are MainActor. Nonisolated callers must read the
    /// stored properties directly rather than through this accessor.
    public func profile(for polarity: ArtworkForegroundPolarity) -> ArtworkReadabilityProfile {
        switch polarity {
        case .darkOnLightBackground: return darkOnLightBackground
        case .lightOnDarkBackground: return lightOnDarkBackground
        }
    }
}

/// Both foreground-polarity variants of the Cover Gradient Blur text colour.
/// The light variant uses `coverGradientText`'s light branch (its target L and
/// chroma cap differ from the direct-on-artwork `readableTextOnArtwork`
/// profile), so a local contrast pass scores the exact colour that will be
/// rendered. The global `SemanticPalette.coverGradientText` remains the
/// global-polarity variant.
public struct CoverGradientTextCandidates: Equatable, Sendable {
    public nonisolated let darkOnLightBackground: NSColor
    public nonisolated let lightOnDarkBackground: NSColor

    /// Selects the colour for a polarity (view-layer / MainActor callers).
    func color(for polarity: ArtworkForegroundPolarity) -> NSColor {
        switch polarity {
        case .darkOnLightBackground: return darkOnLightBackground
        case .lightOnDarkBackground: return lightOnDarkBackground
        }
    }
}

/// Tinted-neutral foreground palette for ordinary App UI — sidebar
/// navigation, library lists, settings labels, Home section captions,
/// and empty-state copy. NOT for use over artwork; that is the domain
/// of `ArtworkReadabilityProfile`.
///
/// Each role sits at a fixed OKLCH lightness target tuned for dark and
/// light colour schemes. Chroma is extremely low (≤0.012) and scales
/// with the current artwork's colorfulness — so the foreground reads as
/// normal grey/white/black at a glance yet carries a barely-perceptible
/// theme tint on close inspection.
///
/// Invariant: when `analysis.isNearMonochrome == true`, all roles have
/// OKLCH chroma = 0 (fully achromatic). When artwork is
/// colourful, primary chroma ≤
/// `ColorSystemTokens.AppForeground.chromaCeiling`.
public struct AppForegroundPalette: Equatable, Sendable {
    /// Strongest foreground — main titles, primary list text, prominent
    /// icons. OKLCH L≈0.96 dark / L≈0.14 light.
    public nonisolated let primary: NSColor

    /// Second-tier foreground — artist rows, secondary metadata,
    /// captions. Hierarchy is primarily alpha-driven.
    public nonisolated let secondary: NSColor

    /// Third-tier foreground — timestamps, hints, small metadata.
    public nonisolated let tertiary: NSColor

    /// Fourth-tier foreground — faint hints, placeholder text.
    public nonisolated let quaternary: NSColor

    /// Disabled state — always achromatic regardless of artwork (chroma = 0).
    public nonisolated let disabled: NSColor

    public nonisolated init(primary: NSColor, secondary: NSColor, tertiary: NSColor, quaternary: NSColor, disabled: NSColor) {
        self.primary = primary
        self.secondary = secondary
        self.tertiary = tertiary
        self.quaternary = quaternary
        self.disabled = disabled
    }
}

/// Control palette for the fullscreen mini player when the surface is
/// chrome (default liquid-glass pill). Sourced from `globalAccent` via
/// OKLCH lifting; on near-mono covers it collapses to a perceptually
/// achromatic warm white so transport controls do not appear faintly
/// tinted on grey artwork.
///
/// Invariant: when `analysis.isNearMonochrome == true`, `primary` has OKLCH
/// chroma ≤ `ColorSystemTokens.MiniPlayerControl.nearMonoChromaAssertion`.
public struct MiniPlayerControlPalette: Equatable, Sendable {
    /// Primary control colour for icons, transport buttons, and the
    /// playback-mode capsule on chrome surfaces. Alpha 1.0; views apply
    /// their own opacity stack.
    public nonisolated let primary: NSColor

    /// Secondary control colour for unselected segmented buttons,
    /// disabled-but-hinting transport controls. Same source as
    /// `primary` with reduced alpha.
    public nonisolated let secondary: NSColor

    /// Progress bar fill source (the view multiplies by its own opacity).
    public nonisolated let progressFill: NSColor

    /// Progress bar track source.
    public nonisolated let progressTrack: NSColor

    public nonisolated init(primary: NSColor, secondary: NSColor, progressFill: NSColor, progressTrack: NSColor) {
        self.primary = primary
        self.secondary = secondary
        self.progressFill = progressFill
        self.progressTrack = progressTrack
    }
}

/// Colour stops used to map the luminance of the dark cassette body and reels.
/// The stops are semantic output from `SemanticPaletteFactory`; rasterisation
/// remains a skin-local rendering concern.
public struct CassetteTintPalette: Equatable, Sendable {
    public nonisolated let shadow: NSColor
    public nonisolated let midtone: NSColor
    public nonisolated let highlight: NSColor

    public var colors: [NSColor] {
        [shadow, midtone, highlight]
    }

    /// Stable enough for in-process image caches and AppKit representable
    /// refreshes. Components are quantised because the cache does not need
    /// sub-1/1000 colour precision.
    public var signature: Int {
        var hasher = Hasher()
        for color in colors {
            let resolved = color.usingColorSpace(.deviceRGB) ?? color
            hasher.combine(Int(resolved.redComponent * 1_000))
            hasher.combine(Int(resolved.greenComponent * 1_000))
            hasher.combine(Int(resolved.blueComponent * 1_000))
            hasher.combine(Int(resolved.alphaComponent * 1_000))
        }
        return hasher.finalize()
    }
}

/// One title/metadata hierarchy prepared for a specific Plus blend polarity.
/// These are intentionally pre-blend colours rather than final display inks:
/// their middle-band lightness prevents `.plusLighter` from clipping near
/// white and `.plusDarker` from crushing near black.
public struct PlusBlendTextColorSet: Equatable, Sendable {
    public nonisolated let primary: NSColor
    public nonisolated let secondary: NSColor
    public nonisolated let tertiary: NSColor
    public nonisolated let quaternary: NSColor
}

/// Both candidates for Plus-blended text. This is a reusable colour-system
/// primitive; current consumers are Mini Player title/artist text and the
/// Home Hero text hierarchy.
public struct PlusBlendTextPalette: Equatable, Sendable {
    public nonisolated let lightOnDarkBackground: PlusBlendTextColorSet
    public nonisolated let darkOnLightBackground: PlusBlendTextColorSet

    public func profile(for polarity: ArtworkForegroundPolarity) -> PlusBlendTextForegroundProfile {
        switch polarity {
        case .lightOnDarkBackground:
            return PlusBlendTextForegroundProfile(
                polarity: polarity,
                colors: lightOnDarkBackground
            )
        case .darkOnLightBackground:
            return PlusBlendTextForegroundProfile(
                polarity: polarity,
                colors: darkOnLightBackground
            )
        }
    }
}

public struct PlusBlendTextForegroundProfile: Equatable, Sendable {
    let polarity: ArtworkForegroundPolarity
    public nonisolated let colors: PlusBlendTextColorSet
}

/// The colour that sits beside the lyric accent: backing vocals, and the other voice of a duet.
///
/// The artwork's own colours come first. A colour opposite the accent (its complement), a split
/// complement or a triad, or failing those a near neighbour that still reads apart, is taken
/// from the cover when it carries enough chroma. With none, a split complement of the accent is
/// built, on the side nearer the cover's average hue. Lightness and chroma follow the accent, so
/// tints made from either colour read at the same weight; yellows and olives are lifted, since a
/// dark yellow turns muddy.
nonisolated enum LyricHarmonyColor {
    static func resolve(accent: NSColor, analysis: ArtworkColorAnalysis) -> NSColor {
        guard let source = OKColor.nsColorToOKLCH(accent) else { return accent }
        let candidates = (analysis.salientHighlightPalette + analysis.displayPalette + analysis.richPalette + analysis.topPalette)
            .compactMap(OKColor.nsColorToOKLCH)
            .filter { $0.l > 0.25 && $0.l < 0.97 }

        // An achromatic accent has no opposite: the most colourful cover colour, else a soft warm tint.
        guard source.c >= 0.03 else {
            if let vivid = candidates.filter({ $0.c >= 0.05 }).max(by: { $0.c < $1.c }) {
                return make(lightness: source.l, chroma: min(vivid.c, 0.12), hue: vivid.h)
            }
            return make(lightness: source.l, chroma: 0.06, hue: 75 / 360)
        }

        let chroma = { (raw: CGFloat) -> CGFloat in
            let low = max(0.05, source.c * 0.6), high = max(low, source.c * 1.2)
            return min(high, max(low, raw))
        }
        var best: (score: CGFloat, color: OKColor.OKLCH)?
        for candidate in candidates where candidate.c >= max(0.045, source.c * 0.35) {
            let weight: CGFloat
            switch hueDistance(candidate.h, source.h) * 360 {
            case 165...180: weight = 1        // complement
            case 130..<165: weight = 0.9      // split complement
            case 105..<130: weight = 0.75     // triad
            case 40..<75: weight = 0.55       // neighbour
            default: continue
            }
            let score = weight + 0.25 * min(1.2, candidate.c / source.c)
            if best.map({ score > $0.score }) ?? true { best = (score, candidate) }
        }
        if let best { return make(lightness: source.l, chroma: chroma(best.color.c), hue: best.color.h) }

        let sides = [(source.h + 150 / 360), (source.h + 210 / 360)].map { $0.truncatingRemainder(dividingBy: 1) }
        var hue = sides[0]
        if let average = OKColor.nsColorToOKLCH(analysis.averageColor), average.c > 0.015 {
            hue = sides.min { hueDistance($0, average.h) < hueDistance($1, average.h) } ?? hue
        }
        return make(lightness: source.l, chroma: chroma(source.c * 0.8), hue: hue)
    }

    /// Circular distance between two hues in turns, 0…0.5.
    private static func hueDistance(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let d = abs(a - b).truncatingRemainder(dividingBy: 1)
        return min(d, 1 - d)
    }

    private static func make(lightness: CGFloat, chroma: CGFloat, hue: CGFloat) -> NSColor {
        let degrees = hue * 360
        let floor: CGFloat = degrees >= 50 && degrees <= 130 ? 0.75 : 0.62
        return OKColor.okLCHToNSColor(OKColor.OKLCH(l: min(0.86, max(floor, lightness)), c: chroma, h: hue), alpha: 1)
    }
}

extension SemanticPalette {
    /// The accent's complement: the opposite OKLCH hue at the accent's
    /// lightness and chroma, gamut-mapped. For a second element that must
    /// read apart from accent-coloured ones beside it. An achromatic accent
    /// has no opposite hue and returns itself.
    public var complementaryAccent: NSColor {
        guard let source = OKColor.nsColorToOKLCH(globalAccent), source.c > 0.02 else { return globalAccent }
        let hue = (source.h + 0.5).truncatingRemainder(dividingBy: 1)
        return OKColor.okLCHToNSColor(OKColor.OKLCH(l: source.l, c: source.c, h: hue), alpha: 1)
    }

    /// A second lyric colour beside the accent, for backing vocals and the other voice of a
    /// duet. See `LyricHarmonyColor`.
    public var lyricHarmony: NSColor {
        LyricHarmonyColor.resolve(accent: globalAccent, analysis: analysis)
    }

    public var complementaryAccentColor: Color { ColorRenderingAdapter.makeSwiftUIColor(complementaryAccent) }
    var globalAccentColor: Color { ColorRenderingAdapter.makeSwiftUIColor(globalAccent) }
    var globalAccentDisplayP3NSColor: NSColor { ColorRenderingAdapter.makeNSColor(globalAccent) }
    public var uiAccentOnDarkColor: Color { ColorRenderingAdapter.makeSwiftUIColor(uiAccentOnDark) }
    public var uiAccentOnLightColor: Color { ColorRenderingAdapter.makeSwiftUIColor(uiAccentOnLight) }
    public var ambientSurfaceColor: Color { ColorRenderingAdapter.makeSwiftUIColor(ambientSurface) }
    var ambientSurfaceCGColor: CGColor { ColorRenderingAdapter.makeCGColor(ambientSurface) }
    var artBackgroundPrimaryDisplayP3NSColor: NSColor { ColorRenderingAdapter.makeNSColor(artBackgroundPrimary) }
    var artBackgroundSecondaryDisplayP3NSColor: NSColor { ColorRenderingAdapter.makeNSColor(artBackgroundSecondary) }
    var coverGradientDominantDisplayP3NSColor: NSColor { ColorRenderingAdapter.makeNSColor(coverGradientDominant) }
    var coverGradientTextColor: Color { ColorRenderingAdapter.makeSwiftUIColor(coverGradientText) }

    /// Behind a cover video viewed on its own: the cover's dominant hue sunk
    /// close to black, so the margins recede and the controls stay legible.
    public var motionArtworkBackdrop: NSColor {
        let base = coverGradientDominantDisplayP3NSColor
        return (base.blended(withFraction: 0.86, of: .black) ?? .black).withAlphaComponent(1)
    }
}

extension LyricsSurfaceColorSet {
    var mainActiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(mainActive) }
    var mainInactiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(mainInactive) }
    var lineTimingMainInactiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(lineTimingMainInactive) }
    var subActiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(subActive) }
    var subInactiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(subInactive) }
    var lineTimingSubInactiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(lineTimingSubInactive) }
}

extension LyricsColorPalette {
    var windowActiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(windowActive) }
    var windowInactiveColor: Color { ColorRenderingAdapter.makeSwiftUIColor(windowInactive) }
    var fullscreenBaseColor: Color { ColorRenderingAdapter.makeSwiftUIColor(fullscreenBase) }
    var fullscreenInactiveBaseColor: Color { ColorRenderingAdapter.makeSwiftUIColor(fullscreenInactiveBase) }
}

extension ArtworkReadabilityProfile {
    var foregroundPrimaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(foregroundPrimary) }
    var foregroundSecondaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(foregroundSecondary) }
    var foregroundTertiaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(foregroundTertiary) }
    var foregroundQuaternaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(foregroundQuaternary) }
    public var iconForegroundColor: Color { ColorRenderingAdapter.makeSwiftUIColor(iconForeground) }
}

extension AppForegroundPalette {
    public var primaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(primary) }
    public var secondaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(secondary) }
    public var tertiaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(tertiary) }
    public var quaternaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(quaternary) }
    public var disabledColor: Color { ColorRenderingAdapter.makeSwiftUIColor(disabled) }
}

extension MiniPlayerControlPalette {
    var primaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(primary) }
    var secondaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(secondary) }
    var progressFillColor: Color { ColorRenderingAdapter.makeSwiftUIColor(progressFill) }
    var progressTrackColor: Color { ColorRenderingAdapter.makeSwiftUIColor(progressTrack) }
}

extension PlusBlendTextForegroundProfile {
    public var primaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(colors.primary) }
    public var secondaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(colors.secondary) }
    public var tertiaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(colors.tertiary) }
    var quaternaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(colors.quaternary) }

    public var blendMode: BlendMode {
        switch polarity {
        case .lightOnDarkBackground: return .plusLighter
        case .darkOnLightBackground: return .plusDarker
        }
    }
}

public nonisolated enum SemanticPaletteFactory {
    private static var shouldUseLegacyFullscreenLyricsPolicy: Bool {
        ProcessInfo.processInfo.environment["COLOR_SYSTEM_LEGACY_FULLSCREEN_LYRICS"] == "1"
    }

    public static func make(
        from analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        userFallbackAccent: NSColor,
        useArtworkTint: Bool
    ) -> SemanticPalette {
        let isDark = scheme == .dark
        let (artworkAccentOnDark, artworkAccentOnLight) = AccentColorPolicy.productionAccents(analysis: analysis)
        let globalAccent: NSColor
        if useArtworkTint {
            globalAccent = isDark ? artworkAccentOnDark : artworkAccentOnLight
        } else {
            let T = ColorSystemTokens.FallbackAccentOKLCH.self
            globalAccent = isDark
                ? clampLightnessOKLCH(userFallbackAccent, lo: T.darkMinL, hi: T.darkMaxL)
                : clampLightnessOKLCH(userFallbackAccent, lo: T.lightMinL, hi: T.lightMaxL)
            // Debug: log resolved accent RGB so we can confirm the runtime colour.
            let inC = ColorMath.hsl(of: userFallbackAccent)
            let outC = ColorMath.hsl(of: globalAccent)
            let outNS = globalAccent.usingColorSpace(.deviceRGB) ?? globalAccent
            let r8 = Int((outNS.redComponent * 255).rounded())
            let g8 = Int((outNS.greenComponent * 255).rounded())
            let b8 = Int((outNS.blueComponent * 255).rounded())
            Log.debug(
                "Palette fallback accent: \(isDark ? "dark" : "light") "
                + "in hsl(\(f3(inC.h)),\(f3(inC.s)),\(f3(inC.l))) "
                + "→ rgb(\(r8),\(g8),\(b8)) hsl(\(f3(outC.h)),\(f3(outC.s)),\(f3(outC.l)))",
                category: .theme
            )
        }

        let readability = readabilityProfile(analysis: analysis)
        let readabilityCandidatePair = readabilityCandidates(analysis: analysis)
        let coverGradientTextCandidatePair = coverGradientTextCandidates(analysis: analysis)
        let control = miniPlayerControl(
            analysis: analysis,
            globalAccent: globalAccent
        )
        let cassetteTint = makeCassetteTintPalette(
            analysis: analysis,
            globalAccent: globalAccent,
            scheme: scheme,
            useArtworkTint: useArtworkTint
        )
        let plusBlendText = plusBlendText(
            analysis: analysis,
            globalAccent: globalAccent
        )
        let appFg = appForeground(
            analysis: analysis,
            globalAccent: globalAccent,
            isDark: isDark
        )
        let lyrics = lyricsPalette(
            analysis: analysis,
            scheme: scheme,
            isFullscreenUltraDark: false
        )

        return SemanticPalette(
            scheme: scheme,
            analysis: analysis,
            globalAccent: globalAccent,
            uiAccentOnDark: artworkAccentOnDark,
            uiAccentOnLight: artworkAccentOnLight,
            ambientSurface: ambientSurface(analysis: analysis, isDark: isDark),
            artBackgroundPrimary: artBackgroundPrimary(analysis: analysis, isDark: isDark),
            artBackgroundSecondary: artBackgroundSecondary(analysis: analysis, isDark: isDark),
            readableTextOnArtwork: readability.foregroundPrimary,
            secondaryTextOnArtwork: readability.foregroundSecondary,
            windowLyricActive: lyrics.windowActive,
            windowLyricInactive: lyrics.windowInactive,
            fullscreenLyricBase: lyrics.fullscreenBase,
            fullscreenLyricInactiveBase: lyrics.fullscreenInactiveBase,
            coverGradientDominant: coverGradientDominant(analysis: analysis, isDark: isDark),
            coverGradientText: coverGradientText(analysis: analysis),
            readabilityProfile: readability,
            readabilityCandidates: readabilityCandidatePair,
            coverGradientTextCandidates: coverGradientTextCandidatePair,
            miniPlayerControl: control,
            cassetteTint: cassetteTint,
            plusBlendText: plusBlendText,
            appForeground: appFg,
            lyrics: lyrics
        )
    }

    // MARK: - Readability and MiniPlayer control

    /// Builds the night cassette luminance map from the same resolved accent
    /// that drives the rest of the theme. Artwork-derived near-monochrome
    /// palettes stay achromatic; when artwork tinting is disabled, the user's
    /// resolved accent remains the source of the cassette hue.
    public nonisolated static func makeCassetteTintPalette(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor,
        scheme: ColorScheme,
        useArtworkTint: Bool
    ) -> CassetteTintPalette {
        let T = ColorSystemTokens.Cassette.self
        let source = OKColor.nsColorToOKLCH(globalAccent)
            ?? OKColor.OKLCH(l: 0.72, c: 0, h: 0)
        let artworkHasNoTrustedHue = useArtworkTint
            && analysis.isNearMonochrome
            && !analysis.hasTrustedHueCandidate
        let hue = artworkHasNoTrustedHue ? 0 : source.h
        let sourceChroma = artworkHasNoTrustedHue ? 0 : source.c
        let chroma = ColorMath.clamp(
            sourceChroma * T.sourceChromaScale,
            artworkHasNoTrustedHue ? 0 : T.chromaFloor,
            T.chromaCeiling
        )

        func make(lightness: CGFloat, chromaScale: CGFloat) -> NSColor {
            OKColor.okLCHToNSColor(
                OKColor.OKLCH(
                    l: lightness,
                    c: chroma * chromaScale,
                    h: chroma > 0.0005 ? hue : 0
                ),
                alpha: 1
            )
        }

        // Keep a valid neutral palette in light mode as well. The cassette
        // renderer deliberately ignores it there, making the dark-only scope
        // explicit at both the semantic and asset layers.
        let lightnessScale: CGFloat = scheme == .dark ? 1 : 0.92
        return CassetteTintPalette(
            shadow: make(lightness: T.shadowLightness * lightnessScale, chromaScale: T.shadowChromaScale),
            midtone: make(lightness: T.midtoneLightness * lightnessScale, chromaScale: T.midtoneChromaScale),
            highlight: make(lightness: T.highlightLightness * lightnessScale, chromaScale: T.highlightChromaScale)
        )
    }

    /// Owner of the "compress UI on top of artwork" readability decision.
    /// Wraps the legacy `readableTextOnArtwork` HSL derivation in an OKLCH
    /// near-mono neutraliser so downstream consumers (HomeHero overlay,
    /// FullscreenMiniPlayer over artwork, future Library header overlay)
    /// never receive a tinted output on a grey artwork.
    ///
    /// `polarity` is explicit so the candidate builder can produce both
    /// variants from one analysis; the backward-compatible overload below
    /// selects the global-polarity variant for existing callers.
    nonisolated fileprivate static func readabilityProfile(
        analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> ArtworkReadabilityProfile {
        let basePrimary = readableTextOnArtworkOKLCH(analysis: analysis, polarity: polarity)
        let primary = neutraliseIfNearMono(basePrimary, analysis: analysis)
        let secondary = primary.withAlphaComponent(
            ColorSystemTokens.ReadabilityProfile.secondaryAlpha
        )
        let tertiary = primary.withAlphaComponent(
            ColorSystemTokens.ReadabilityProfile.tertiaryAlpha
        )
        let quaternary = primary.withAlphaComponent(
            ColorSystemTokens.ReadabilityProfile.quaternaryAlpha
        )
        return ArtworkReadabilityProfile(
            usesDarkForeground: polarity.usesDarkForeground,
            isNearMonochrome: analysis.isNearMonochrome,
            foregroundPrimary: primary,
            foregroundSecondary: secondary,
            foregroundTertiary: tertiary,
            foregroundQuaternary: quaternary,
            iconForeground: primary
        )
    }

    /// Backward-compatible overload: selects polarity from the global gate.
    nonisolated fileprivate static func readabilityProfile(
        analysis: ArtworkColorAnalysis
    ) -> ArtworkReadabilityProfile {
        readabilityProfile(
            analysis: analysis,
            polarity: analysis.usesDarkForeground ? .darkOnLightBackground : .lightOnDarkBackground
        )
    }

    /// Both polarity variants of the readability profile, for surfaces that
    /// resolve their own local polarity (Home Hero, Cover Blur fullscreen).
    nonisolated fileprivate static func readabilityCandidates(
        analysis: ArtworkColorAnalysis
    ) -> ArtworkReadabilityCandidates {
        ArtworkReadabilityCandidates(
            darkOnLightBackground: readabilityProfile(analysis: analysis, polarity: .darkOnLightBackground),
            lightOnDarkBackground: readabilityProfile(analysis: analysis, polarity: .lightOnDarkBackground)
        )
    }

    /// Both polarity variants of the Cover Gradient Blur text colour.
    fileprivate static func coverGradientTextCandidates(
        analysis: ArtworkColorAnalysis
    ) -> CoverGradientTextCandidates {
        CoverGradientTextCandidates(
            darkOnLightBackground: coverGradientTextOKLCH(analysis: analysis, polarity: .darkOnLightBackground),
            lightOnDarkBackground: coverGradientTextOKLCH(analysis: analysis, polarity: .lightOnDarkBackground)
        )
    }

    /// Owner of the mini-player control colour on chrome surfaces. The
    /// view layer chooses between this and `readabilityProfile.foregroundPrimary`
    /// based on whether its surface is the artwork itself.
    ///
    /// On near-mono artworks the colour collapses to a perceptually
    /// achromatic warm white (OKLCH L≈0.94, C=0), preventing the legacy HSL
    /// control lift from amplifying residual hue into a visible pastel.
    nonisolated fileprivate static func miniPlayerControl(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor
    ) -> MiniPlayerControlPalette {
        let hasNoTrustedHue = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate
        let primary: NSColor
        if hasNoTrustedHue {
            primary = neutralAchromaticControl()
        } else {
            primary = liftedAccentControl(globalAccent)
        }
        let secondary = primary.withAlphaComponent(
            ColorSystemTokens.ReadabilityProfile.secondaryAlpha
        )
        let progressFill = primary
        let progressTrack = primary.withAlphaComponent(
            ColorSystemTokens.ReadabilityProfile.tertiaryAlpha
        )
        return MiniPlayerControlPalette(
            primary: primary,
            secondary: secondary,
            progressFill: progressFill,
            progressTrack: progressTrack
        )
    }

    /// Tinted-neutral foreground palette for ordinary App UI.
    ///
    /// Hue is taken from `globalAccent` in OKLCH; chroma scales linearly
    /// with artwork `colorfulness` up to `colorfulnessSaturationPoint`
    /// then caps at the per-tier limit. On `isNearMonochrome` artwork the
    /// chroma collapses to 0 so all tiers are perceptually achromatic —
    /// preventing any visible tint on grey/black/white covers.
    nonisolated fileprivate static func appForeground(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor,
        isDark: Bool
    ) -> AppForegroundPalette {
        let T = ColorSystemTokens.AppForeground.self
        let hue = OKColor.nsColorToOKLCH(globalAccent)?.h ?? 0.0

        // Chroma scale: 0 only when no trustworthy hue survived analysis;
        // muted-but-real color stays on the chromatic ramp.
        let hasNoTrustedHue = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate
        let chromaScale: CGFloat = hasNoTrustedHue ? 0 :
            Swift.min(analysis.colorfulness / T.colorfulnessSaturationPoint, 1.0)

        // Dark-mode hue-aware reduction. Cool/violet hues produce a visually
        // heavier or unnatural tint at the same chroma as warm hues because
        // human vision adapts to warm neutral in dark UI contexts. Apply a
        // moderate reduction factor so the temperature impression is kept but
        // the colour impression is suppressed.
        let hueChromaFactor: CGFloat
        if isDark {
            switch hue {
            case T.darkHueCoolRangeLo..<T.darkHueCoolRangeHi:
                hueChromaFactor = T.darkHueCoolScaleFactor
            case T.darkHueVioletRangeLo..<T.darkHueVioletRangeHi:
                hueChromaFactor = T.darkHueVioletScaleFactor
            default:
                hueChromaFactor = 1.0
            }
        } else {
            hueChromaFactor = 1.0
        }

        let ceiling = isDark ? T.chromaCeiling : T.lightChromaCeiling

        func make(targetL: CGFloat, chromaCap: CGFloat, alpha: CGFloat) -> NSColor {
            let c = Swift.min(chromaScale * chromaCap * hueChromaFactor, ceiling)
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: targetL, c: c, h: hue), alpha: alpha)
        }

        if isDark {
            return AppForegroundPalette(
                primary:    make(targetL: T.darkPrimaryL,    chromaCap: T.primaryChromaCap,    alpha: T.primaryAlpha),
                secondary:  make(targetL: T.darkSecondaryL,  chromaCap: T.secondaryChromaCap,  alpha: T.secondaryAlpha),
                tertiary:   make(targetL: T.darkTertiaryL,   chromaCap: T.tertiaryChromaCap,   alpha: T.tertiaryAlpha),
                quaternary: make(targetL: T.darkQuaternaryL, chromaCap: T.quaternaryChromaCap, alpha: T.quaternaryAlpha),
                disabled:   make(targetL: T.darkDisabledL,   chromaCap: T.disabledChromaCap,   alpha: T.disabledAlpha)
            )
        } else {
            return AppForegroundPalette(
                primary:    make(targetL: T.lightPrimaryL,    chromaCap: T.lightPrimaryChromaCap,    alpha: T.primaryAlpha),
                secondary:  make(targetL: T.lightSecondaryL,  chromaCap: T.lightSecondaryChromaCap,  alpha: T.secondaryAlpha),
                tertiary:   make(targetL: T.lightTertiaryL,   chromaCap: T.lightTertiaryChromaCap,   alpha: T.tertiaryAlpha),
                quaternary: make(targetL: T.lightQuaternaryL, chromaCap: T.lightQuaternaryChromaCap, alpha: T.quaternaryAlpha),
                disabled:   make(targetL: T.lightDisabledL,   chromaCap: T.disabledChromaCap,        alpha: T.disabledAlpha)
            )
        }
    }

    /// OKLCH-lift the resolved accent into the mini-player chrome band.
    /// On covers with usable hue this preserves the artwork's character
    /// while ensuring the control reads bright on the darkened liquid-
    /// glass pill (the mini player's chrome surface is darkened in both
    /// colour schemes, hence the consistent L≥0.88 target).
    nonisolated fileprivate static func liftedAccentControl(_ color: NSColor) -> NSColor {
        guard let lch = OKColor.nsColorToOKLCH(color) else {
            return NSColor(deviceRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        }
        let lifted = OKColor.OKLCH(
            l: ColorMath.clamp(
                Swift.max(lch.l, ColorSystemTokens.MiniPlayerControl.liftedMinL),
                ColorSystemTokens.MiniPlayerControl.liftedMinL,
                ColorSystemTokens.MiniPlayerControl.liftedMaxL
            ),
            c: Swift.min(lch.c, ColorSystemTokens.MiniPlayerControl.liftedChromaCap),
            h: lch.h
        )
        return OKColor.okLCHToNSColor(lifted, alpha: 1)
    }

    /// Perceptually achromatic warm white. Used as the near-mono fallback
    /// for the mini-player control colour. OKLCH(L=0.94, C=0) renders as
    /// a clean off-white that carries no hue regardless of which neutral
    /// the OKLCH→sRGB conversion lands on.
    nonisolated fileprivate static func neutralAchromaticControl() -> NSColor {
        let lch = OKColor.OKLCH(
            l: ColorSystemTokens.MiniPlayerControl.neutralL,
            c: 0,
            h: 0
        )
        return OKColor.okLCHToNSColor(lch, alpha: 1)
    }

    /// Builds middle-band source colours for Plus blending. Hue follows the
    /// resolved theme accent only as a very low-chroma temperature cue; when
    /// artwork has no trustworthy hue the candidates become fully achromatic.
    nonisolated fileprivate static func plusBlendText(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor
    ) -> PlusBlendTextPalette {
        let T = ColorSystemTokens.PlusBlendText.self
        let hue = OKColor.nsColorToOKLCH(globalAccent)?.h ?? 0
        let hasNoTrustedHue = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate
        let chromaScale: CGFloat = hasNoTrustedHue
            ? 0
            : Swift.min(analysis.colorfulness / T.colorfulnessSaturationPoint, 1)
        let chroma = Swift.min(T.chromaCap * chromaScale, T.chromaCap)

        func make(lightness: CGFloat, alpha: CGFloat) -> NSColor {
            OKColor.okLCHToNSColor(
                OKColor.OKLCH(l: lightness, c: chroma, h: hue),
                alpha: alpha
            )
        }

        return PlusBlendTextPalette(
            lightOnDarkBackground: PlusBlendTextColorSet(
                primary: make(
                    lightness: T.plusLighterPrimaryL,
                    alpha: T.primaryAlpha
                ),
                secondary: make(
                    lightness: T.plusLighterSecondaryL,
                    alpha: T.secondaryAlpha
                ),
                tertiary: make(
                    lightness: T.plusLighterTertiaryL,
                    alpha: T.tertiaryAlpha
                ),
                quaternary: make(
                    lightness: T.plusLighterQuaternaryL,
                    alpha: T.quaternaryAlpha
                )
            ),
            darkOnLightBackground: PlusBlendTextColorSet(
                primary: make(
                    lightness: T.plusDarkerPrimaryL,
                    alpha: T.primaryAlpha
                ),
                secondary: make(
                    lightness: T.plusDarkerSecondaryL,
                    alpha: T.secondaryAlpha
                ),
                tertiary: make(
                    lightness: T.plusDarkerTertiaryL,
                    alpha: T.tertiaryAlpha
                ),
                quaternary: make(
                    lightness: T.plusDarkerQuaternaryL,
                    alpha: T.quaternaryAlpha
                )
            )
        )
    }

    /// Crush OKLCH chroma below the perceptual threshold when the cover
    /// is near-monochrome. Hue/L are preserved; only chroma collapses so
    /// the foreground shifts from "off-white with faint hue" to "honest
    /// off-white". Identity outside the near-mono regime.
    nonisolated private static func neutraliseIfNearMono(
        _ color: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        guard analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate else { return color }
        guard let lch = OKColor.nsColorToOKLCH(color) else { return color }
        let crushed = OKColor.OKLCH(
            l: lch.l,
            c: 0,
            h: 0
        )
        return OKColor.okLCHToNSColor(crushed, alpha: color.alphaComponent)
    }

    /// Text and icons on a control filled with `accent`.
    public nonisolated static func accentForeground(on accent: NSColor) -> NSColor {
        let T = ColorSystemTokens.OnAccent.self
        guard let lch = OKColor.nsColorToOKLCH(accent), lch.l >= T.brightAccentMinL else { return .white }
        let isYellow = (T.yellowHueLo...T.yellowHueHi).contains(lch.h)
        return OKColor.okLCHToNSColor(
            OKColor.OKLCH(
                l: T.deepL,
                c: Swift.min(lch.c * T.chromaScale, T.chromaCap),
                h: isYellow ? lch.h - T.yellowHueShift : lch.h
            ),
            alpha: 1
        )
    }

    nonisolated private static func clampLightnessOKLCH(
        _ color: NSColor,
        lo: CGFloat,
        hi: CGFloat
    ) -> NSColor {
        guard let lch = OKColor.nsColorToOKLCH(color) else { return color }
        let clampedL = ColorMath.clamp(lch.l, lo, hi)
        let targetLCH = OKColor.OKLCH(l: clampedL, c: lch.c, h: lch.h)
        return OKColor.okLCHToNSColor(targetLCH, alpha: color.alphaComponent)
    }

    // MARK: - Lyric colour palette

    nonisolated static func lyricsPalette(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        isFullscreenUltraDark: Bool
    ) -> LyricsColorPalette {
        let isDark = scheme == .dark
        let windowActive = windowLyricActive(analysis: analysis, isDark: isDark)
        let windowInactive = windowLyricInactive(analysis: analysis, isDark: isDark)
        let fullscreenBase = fullscreenLyricBase(analysis: analysis)
        let fullscreenInactiveBase = fullscreenLyricInactiveBase(analysis: analysis)
        let fullscreen = fullscreenLyricsColorSet(
            analysis: analysis,
            scheme: scheme,
            highlightBaseColor: fullscreenBase,
            inactiveBaseColor: fullscreenInactiveBase,
            isUltraDark: isFullscreenUltraDark
        )
        return LyricsColorPalette(
            windowActive: windowActive,
            windowInactive: windowInactive,
            fullscreenBase: fullscreenBase,
            fullscreenInactiveBase: fullscreenInactiveBase,
            fullscreen: fullscreen
        )
    }

    public nonisolated static func fullscreenLyricSemanticPalette(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        highlightBaseColor: NSColor,
        inactiveBaseColor: NSColor,
        isUltraDark: Bool,
        usesArtisticBackground: Bool = false,
        skinID: String = "fullscreen.standard",
        backgroundType: LyricSurfaceBackgroundType? = nil
    ) -> FullscreenLyricSemanticPalette {
        let seed = usesArtisticBackground
            ? LyricSeedPolicy.artisticSeed(
                preferred: highlightBaseColor,
                inactiveBaseColor: inactiveBaseColor,
                analysis: analysis
            )
            : LyricSeedPolicy.standardSeed(
                preferred: highlightBaseColor,
                inactiveBaseColor: inactiveBaseColor,
                analysis: analysis
            )
        let mode: LyricSurfaceMode = usesArtisticBackground && seed.state == .resolved
            ? .artistic
            : .standard
        let context = LyricSurfaceContext(
            mode: mode,
            scheme: scheme,
            skinID: skinID,
            backgroundType: backgroundType ?? (mode == .artistic ? .artisticBackground : .standardSkin),
            coverBlurProfile: nil,
            nearMonochrome: analysis.isNearMonochrome,
            isUltraDark: isUltraDark || analysis.isUltraDark,
            hasTrustedHue: analysis.hasTrustedHueCandidate,
            outputTarget: .displayP3,
            seedState: seed.state
        )
        return LyricPerceptualPolicy.makePalette(context: context, seed: seed.seed)
    }

    nonisolated static func fullscreenLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        highlightBaseColor: NSColor,
        inactiveBaseColor: NSColor,
        isUltraDark: Bool,
        usesArtisticBackground: Bool = false
    ) -> LyricsSurfaceColorSet {
        if shouldUseLegacyFullscreenLyricsPolicy {
            return legacyFullscreenLyricsColorSet(
                analysis: analysis,
                scheme: scheme,
                highlightBaseColor: highlightBaseColor,
                inactiveBaseColor: inactiveBaseColor,
                isUltraDark: isUltraDark,
                usesArtisticBackground: usesArtisticBackground
            )
        }

        return fullscreenLyricSemanticPalette(
            analysis: analysis,
            scheme: scheme,
            highlightBaseColor: highlightBaseColor,
            inactiveBaseColor: inactiveBaseColor,
            isUltraDark: isUltraDark,
            usesArtisticBackground: usesArtisticBackground
        ).foregroundColorSet
    }

    nonisolated static func legacyFullscreenLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        highlightBaseColor: NSColor,
        inactiveBaseColor: NSColor,
        isUltraDark: Bool,
        usesArtisticBackground: Bool = false
    ) -> LyricsSurfaceColorSet {
        if usesArtisticBackground,
           let artistic = artisticFullscreenLyricsColorSet(
                analysis: analysis,
                highlightBaseColor: highlightBaseColor,
                inactiveBaseColor: inactiveBaseColor,
                isUltraDark: isUltraDark,
                scheme: scheme
           ) {
            return artistic
        }

        let T = ColorSystemTokens.Lyrics.self
        let highlightHSL = ColorMath.hsl(of: highlightBaseColor)
        let inactiveHSL = ColorMath.hsl(of: inactiveBaseColor)
        let isDark = scheme == .dark
        let inactiveDarkModeShift: CGFloat = isDark ? T.fullscreenInactiveDarkModeShift : 0
        let inactiveUltraDarkShift: CGFloat = isUltraDark
            ? (isDark ? T.fullscreenInactiveUltraDarkShiftDark : T.fullscreenInactiveUltraDarkShiftLight)
            : 0
        let totalInactiveShift = inactiveDarkModeShift + inactiveUltraDarkShift
        let activeLightnessShift: CGFloat = isUltraDark
            ? (isDark ? T.fullscreenActiveUltraDarkShiftDark : T.fullscreenActiveUltraDarkShiftLight)
            : (isDark ? T.fullscreenActiveDarkModeShift : 0)
        let inactiveSaturationScale: CGFloat = isUltraDark
            ? (isDark ? T.fullscreenInactiveUltraDarkSaturationScaleDark : T.fullscreenInactiveUltraDarkSaturationScaleLight)
            : (isDark ? T.fullscreenInactiveSaturationScaleDark : T.fullscreenInactiveSaturationScaleLight)
        let inactiveSaturationBias: CGFloat = isDark
            ? T.fullscreenInactiveSaturationBiasDark
            : T.fullscreenInactiveSaturationBiasLight
        let tunedSaturation = ColorMath.clamp(
            highlightHSL.s * T.fullscreenActiveSaturationScale + T.fullscreenActiveSaturationBias,
            T.fullscreenSaturationFloor,
            T.fullscreenSaturationCeiling
        )
        let baseLightness = ColorMath.clamp(
            max(
                inactiveHSL.l - T.fullscreenInactiveLightnessTrim - totalInactiveShift,
                T.fullscreenMinimumBaseLightness - totalInactiveShift * T.fullscreenMinimumBaseShiftScale
            ),
            max(T.fullscreenBaseLightnessFloor, T.fullscreenMinimumBaseLightness - totalInactiveShift),
            max(T.fullscreenBaseLightnessFallbackCeiling, T.fullscreenMaximumBaseLightness - totalInactiveShift * T.fullscreenMaximumBaseShiftScale)
        )
        let subActiveLightness = ColorMath.clamp(
            max(
                highlightHSL.l + T.fullscreenSubActiveLightnessLift - activeLightnessShift * T.fullscreenSubActiveShiftScale,
                baseLightness + T.fullscreenSubActiveMinimumGap
            ),
            max(T.fullscreenSubActiveFloor, T.fullscreenMinimumSubActiveLightness - T.fullscreenSubActiveOffset - activeLightnessShift * T.fullscreenSubActiveMinimumShiftScale),
            max(T.fullscreenSubActiveFallbackCeiling, T.fullscreenMaximumSubActiveLightness - T.fullscreenSubActiveOffset - activeLightnessShift * T.fullscreenSubActiveMaximumShiftScale)
        )
        let activeLightness = ColorMath.clamp(
            max(
                highlightHSL.l + T.fullscreenActiveLightnessLift - activeLightnessShift * T.fullscreenActiveShiftScale,
                subActiveLightness + T.fullscreenActiveMinimumGap
            ),
            max(T.fullscreenActiveFloor, T.fullscreenMinimumMainActiveLightness - activeLightnessShift * T.fullscreenActiveMinimumShiftScale),
            max(T.fullscreenActiveFallbackCeiling, T.fullscreenMaximumMainActiveLightness - activeLightnessShift * T.fullscreenActiveMaximumShiftScale)
        )
        let mainInactiveColor = ColorMath.color(
            h: inactiveHSL.h,
            s: ColorMath.clamp(inactiveHSL.s * inactiveSaturationScale + inactiveSaturationBias, 0, 1),
            l: baseLightness
        )
        let lineTimingMainInactiveColor = ColorMath.color(
            h: inactiveHSL.h,
            s: ColorMath.clamp(
                inactiveHSL.s * max(T.fullscreenLineTimingSaturationScaleFloor, inactiveSaturationScale - T.fullscreenLineTimingSaturationScaleTrim)
                    + max(T.fullscreenLineTimingSaturationBiasFloor, inactiveSaturationBias - T.fullscreenLineTimingSaturationBiasTrim),
                0,
                1
            ),
            l: baseLightness
        )
        let subActiveColor = ColorMath.color(
            h: highlightHSL.h,
            s: ColorMath.clamp(tunedSaturation * T.fullscreenSubActiveSaturationScale, 0, 1),
            l: subActiveLightness
        )
        let subInactiveColor = ColorMath.color(
            h: inactiveHSL.h,
            s: ColorMath.clamp(
                inactiveHSL.s * max(T.fullscreenSubInactiveSaturationScaleFloor, inactiveSaturationScale - T.fullscreenSubInactiveSaturationScaleTrim)
                    + max(T.fullscreenSubInactiveSaturationBiasFloor, inactiveSaturationBias - T.fullscreenSubInactiveSaturationBiasTrim),
                0,
                1
            ),
            l: baseLightness
        )
        let lineTimingSubInactiveColor = ColorMath.color(
            h: inactiveHSL.h,
            s: ColorMath.clamp(
                inactiveHSL.s * max(T.fullscreenLineTimingSubSaturationScaleFloor, inactiveSaturationScale - T.fullscreenLineTimingSubSaturationScaleTrim)
                    + max(T.fullscreenLineTimingSubSaturationBiasFloor, inactiveSaturationBias - T.fullscreenLineTimingSubSaturationBiasTrim),
                0,
                1
            ),
            l: baseLightness
        )
        let set = LyricsSurfaceColorSet(
            mainActive: ColorMath.color(
                h: highlightHSL.h,
                s: ColorMath.clamp(tunedSaturation * T.fullscreenMainActiveSaturationScale + T.fullscreenMainActiveSaturationBias, 0, 1),
                l: activeLightness
            ),
            mainInactive: mainInactiveColor,
            lineTimingMainInactive: lineTimingMainInactiveColor,
            subActive: subActiveColor,
            subInactive: subInactiveColor,
            lineTimingSubInactive: lineTimingSubInactiveColor
        )
        return neutraliseLyricsSurfaceIfNearMono(set, analysis: analysis)
    }

    /// Single-seed artistic fullscreen lyrics ladder.
    ///
    /// All six roles derive from ONE seed (the active highlight). The
    /// inactive parameter carries the average-derived lyrics base used by
    /// the non-artistic fullscreen/window paths; it is only consulted as a
    /// small-highlight fallback before dominant can win.
    ///
    /// Seed selection:
    ///   1. nearMono → keep the preferred neutralised seed (no fabrication).
    ///   2. Conservative salient override: if the cover field is uniform
    ///      AND a salient highlight clears chroma + hue-gap thresholds,
    ///      use the salient as the seed. This is the "黑底 + 黄色重点 → 黄"
    ///      path; it must NOT fire on ordinary multi-colour artwork.
    ///   3. Default: area-dominant color (`analysis.dominantColor`) when
    ///      its chroma clears `lyricsDominantSeedMinChroma`.
    ///   4. Fall through to `topPalette.first` then `bestTextSourceColor`
    ///      only when the dominant is too desaturated to anchor a hue.
    ///
    /// The chromatically-trusted seed (`.c >= lyricsSeedChromaPreferred`)
    /// bypasses the post-hoc `neutraliseLyricsSurfaceIfNearMono` — that
    /// double-clamp was the v2 grey-wash bug on `.neutralFallback`.
    nonisolated private static func artisticFullscreenLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        highlightBaseColor: NSColor,
        inactiveBaseColor: NSColor,
        isUltraDark: Bool,
        scheme: ColorScheme
    ) -> LyricsSurfaceColorSet? {
        guard let seed = artisticLyricsSingleSeed(
            preferred: highlightBaseColor,
            averageBaseColor: inactiveBaseColor,
            analysis: analysis
        ) else {
            return nil
        }

        func color(_ role: PerceptualToneLadder.LyricsRole) -> NSColor {
            let effectiveUltraDark = scheme == .dark && (isUltraDark || analysis.isUltraDark)
            let effectiveNearMono = analysis.isNearMonochrome
                && !analysis.hasTrustedHueCandidate
            let tone = PerceptualToneLadder.artisticLyricsTone(
                base: seed,
                role: role,
                isUltraDark: effectiveUltraDark,
                isNearMonochrome: effectiveNearMono,
                scheme: scheme
            )
            return OKColor.okLCHToNSColor(tone, alpha: 1.0)
        }

        let set = LyricsSurfaceColorSet(
            mainActive: color(.mainActive),
            mainInactive: color(.mainInactive),
            lineTimingMainInactive: color(.lineTimingMainInactive),
            subActive: color(.subActive),
            subInactive: color(.subInactive),
            lineTimingSubInactive: color(.lineTimingSubInactive)
        )
        if seed.c >= ColorSystemTokens.ToneLadder.lyricsSeedChromaPreferred {
            return set
        }
        if analysis.hasTrustedHueCandidate {
            return set
        }
        return neutraliseLyricsSurfaceIfNearMono(set, analysis: analysis)
    }

    /// Artistic lyric seed selection. Public for SelfCheck regression coverage.
    nonisolated static func artisticLyricsSingleSeed(
        preferred: NSColor,
        averageBaseColor: NSColor? = nil,
        analysis: ArtworkColorAnalysis
    ) -> OKColor.OKLCH? {
        let T = ColorSystemTokens.ToneLadder.self

        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            guard let preferredLCH = OKColor.nsColorToOKLCH(preferred) else { return nil }
            let fallbackChromaCap = T.lyricsChromaShoulderCeiling
                + T.lyricsChromaShoulderSoftness
            return OKColor.OKLCH(
                l: preferredLCH.l,
                c: Swift.min(preferredLCH.c, fallbackChromaCap),
                h: preferredLCH.h
            )
        }

        // Subjective salient override. Dominant is still the default;
        // a highlight only wins when it looks like an intentional focal mark.
        if let salient = pickSalientLyricSeed(analysis: analysis) {
            return salient
        }

        // Reuse the analyser's display palette ordering before
        // falling back to area-dominant. This preserves the existing
        // window / cover-blur "black field + tiny yellow mark reads yellow"
        // behaviour without letting ordinary multi-colour artwork jump to
        // arbitrary small regions.
        if let displayHighlight = pickDisplayHighlightLyricSeed(analysis: analysis) {
            return displayHighlight
        }
        if let sourceColor = analysis.primaryHueSourceColor,
           let sourceLCH = OKColor.nsColorToOKLCH(sourceColor),
           sourceLCH.c >= T.lyricsDominantSeedMinChroma {
            return sourceLCH
        }
        if let averageSeed = averageDerivedLyricSeed(
            averageBaseColor: averageBaseColor,
            analysis: analysis
        ) {
            return averageSeed
        }

        // Area-dominant fallback.
        if let dominantLCH = OKColor.nsColorToOKLCH(analysis.dominantColor),
           dominantLCH.c >= T.lyricsDominantSeedMinChroma {
            return dominantLCH
        }

        // Final fallthrough. Prefer the chromatically-strongest candidate
        // from {topPalette.first, bestTextSourceColor, preferred}; this is the
        // safety net for covers whose dominant bucket is genuinely grey.
        var candidates: [NSColor] = []
        if let top = analysis.topPalette.first { candidates.append(top) }
        candidates.append(analysis.bestTextSourceColor)
        candidates.append(preferred)
        var best: OKColor.OKLCH?
        for candidate in candidates {
            guard let lch = OKColor.nsColorToOKLCH(candidate) else { continue }
            if best == nil { best = lch }
            if lch.c >= T.lyricsSeedChromaPreferred { return lch }
            if let current = best, lch.c > current.c + 0.010 { best = lch }
        }
        return best
    }

    /// Subjective focus score for the salient-vs-dominant decision. Returns
    /// 0..1; salient wins when score >= threshold.
    ///
    /// This models the human read of "mostly one field, one strong accent"
    /// rather than treating total high-saturation area as the accent size.
    nonisolated private static func focusScore(
        salient: OKColor.OKLCH,
        salientAreaShare: CGFloat,
        dominant: OKColor.OKLCH,
        analysis: ArtworkColorAnalysis
    ) -> CGFloat {
        let T = ColorSystemTokens.ToneLadder.self

        guard salientAreaShare >= T.lyricsSeedFocusNoiseAreaShareFloor else {
            return 0
        }
        guard salientAreaShare <= T.lyricsSeedFocusDesignAreaShareHardCeiling else {
            return 0
        }

        let salientLab = OKColor.okLCHToOKLab(salient)
        let dominantLab = OKColor.okLCHToOKLab(dominant)
        let labDistance = sqrt(
            pow(salientLab.l - dominantLab.l, 2)
            + pow(salientLab.a - dominantLab.a, 2)
            + pow(salientLab.b - dominantLab.b, 2)
        )
        let perceptualDistance = ColorMath.clamp(labDistance / 0.34, 0, 1)
        let dC = abs(salient.c - dominant.c) / 0.20
        let dL = abs(salient.l - dominant.l) / 0.50
        let dominantHasUsableHue =
            dominant.c >= ColorSystemTokens.NearMonochromeProfile.trustedHueChromaFloor
        let dH: CGFloat
        if dominantHasUsableHue {
            dH = circularHueDistance(salient.h, dominant.h) / 0.50
        } else {
            // Achromatic dominant — hue distance is meaningless. Treat as
            // max contrast so dC + dL carry the decision.
            dH = 1.0
        }
        let visualContrast = ColorMath.clamp(
            perceptualDistance * 0.34
          + dC * T.lyricsSeedFocusChromaContrastWeight
          + dL * T.lyricsSeedFocusLightnessContrastWeight
          + dH * T.lyricsSeedFocusHueDistanceWeight,
            0, 1)

        let salience = ColorMath.clamp(
            salient.c / T.lyricsSeedFocusSalientChromaSaturationPoint, 0, 1)

        let dominantWeight = ColorMath.clamp(
            analysis.dominantHueConfidence / T.lyricsSeedFocusUniformityDominantConfidenceTarget,
            0, 1)

        let largestAccentArea = max(analysis.largestHighSaturationAreaShare, salientAreaShare)
        let competingHighSatArea = max(0, analysis.highSaturationAreaShare - largestAccentArea)
        let lowCompetingArea = 1 - ColorMath.clamp(
            competingHighSatArea / T.lyricsSeedFocusUniformityColorfulnessTarget, 0, 1)
        let fieldUniformity = ColorMath.clamp(
            dominantWeight * 0.62 + lowCompetingArea * 0.38,
            0, 1
        )

        let designFocus: CGFloat
        if salientAreaShare <= T.lyricsSeedFocusDesignAreaShareCeiling {
            designFocus = 1
        } else {
            let span = max(
                0.001,
                T.lyricsSeedFocusDesignAreaShareHardCeiling
                    - T.lyricsSeedFocusDesignAreaShareCeiling
            )
            let t = ColorMath.clamp(
                (salientAreaShare - T.lyricsSeedFocusDesignAreaShareCeiling) / span,
                0,
                1
            )
            designFocus = 1 - pow(t, 0.70)
        }

        var score =
            visualContrast * 0.42
            + salience * 0.22
            + fieldUniformity * 0.24
            + designFocus * 0.12
        score *= designFocus

        // Competing salient penalty.
        if hasCompetingSalients(analysis: analysis) {
            score -= T.lyricsSeedFocusCompetingPenalty
        }

        return ColorMath.clamp(score, 0, 1)
    }

    nonisolated private static func hasCompetingSalients(
        analysis: ArtworkColorAnalysis
    ) -> Bool {
        let lchs = analysis.salientHighlightPalette
            .compactMap { OKColor.nsColorToOKLCH($0) }
            .filter { $0.c >= 0.06 }
        guard lchs.count >= 2 else { return false }
        let primary = lchs[0]
        for other in lchs.dropFirst() {
            let hueGap = circularHueDistance(primary.h, other.h)
            if hueGap >= 0.10 && other.c >= primary.c * 0.75 {
                return true
            }
        }
        return false
    }

    /// Focus-score gate. Returns a salient seed only when its score clears
    /// `lyricsSeedFocusScoreThreshold`. Dominant remains the default; salient
    /// only wins on designed-focal covers.
    nonisolated private static func pickSalientLyricSeed(
        analysis: ArtworkColorAnalysis
    ) -> OKColor.OKLCH? {
        let T = ColorSystemTokens.ToneLadder.self
        guard let salientColor = analysis.salientHighlightPalette.first,
              let salientLCH = OKColor.nsColorToOKLCH(salientColor) else {
            return nil
        }
        guard salientLCH.c >= T.lyricsSalientSeedMinChroma else { return nil }
        guard let dominantLCH = OKColor.nsColorToOKLCH(analysis.dominantColor) else {
            return nil
        }
        let salientAreaShare = analysis.salientHighlightAreaShares.first
            ?? analysis.largestHighSaturationAreaShare
        let score = focusScore(
            salient: salientLCH,
            salientAreaShare: salientAreaShare,
            dominant: dominantLCH,
            analysis: analysis
        )
        guard score >= T.lyricsSeedFocusScoreThreshold else { return nil }
        return salientLCH
    }

    /// DisplayPalette is already the quality-controlled merge of
    /// top.first -> salient -> top tail -> rich. For lyrics we only inspect
    /// entries after the dominant slot, and only on "mostly one field plus a
    /// small high-sat mark" covers.
    nonisolated private static func pickDisplayHighlightLyricSeed(
        analysis: ArtworkColorAnalysis
    ) -> OKColor.OKLCH? {
        let T = ColorSystemTokens.ToneLadder.self
        guard analysis.hasTrustedHueCandidate else { return nil }
        guard analysis.displayPalette.count >= 2 else { return nil }
        guard !hasCompetingSalients(analysis: analysis) else { return nil }
        guard analysis.largestHighSaturationAreaShare <= T.lyricsSalientSeedMaxLargestHighSatArea else {
            return nil
        }
        guard let dominantLCH = OKColor.nsColorToOKLCH(analysis.dominantColor) else {
            return nil
        }

        for color in analysis.displayPalette.dropFirst() {
            guard let candidate = OKColor.nsColorToOKLCH(color) else { continue }
            guard candidate.c >= T.lyricsSalientSeedMinChroma else { continue }
            let hueGap = dominantLCH.c >= ColorSystemTokens.NearMonochromeProfile.trustedHueChromaFloor
                ? circularHueDistance(candidate.h, dominantLCH.h)
                : T.lyricsSalientSeedMinHueGapFromDominant
            let chromaGap = candidate.c - dominantLCH.c
            let lightnessGap = candidate.l - dominantLCH.l
            if hueGap >= T.lyricsSalientSeedMinHueGapFromDominant
                || chromaGap >= 0.055
                || lightnessGap >= 0.18 {
                return candidate
            }
        }
        return nil
    }

    /// Average-derived seed mirrors the successful window / Cover Blur hue
    /// source. It only participates when the dominant field itself has no
    /// useful chroma, so background stability remains dominant-owned.
    nonisolated private static func averageDerivedLyricSeed(
        averageBaseColor: NSColor?,
        analysis: ArtworkColorAnalysis
    ) -> OKColor.OKLCH? {
        let T = ColorSystemTokens.ToneLadder.self
        guard analysis.hasTrustedHueCandidate else { return nil }
        guard analysis.largestHighSaturationAreaShare <= T.lyricsSalientSeedMaxLargestHighSatArea else {
            return nil
        }
        guard let averageBaseColor,
              let averageLCH = OKColor.nsColorToOKLCH(averageBaseColor),
              let dominantLCH = OKColor.nsColorToOKLCH(analysis.dominantColor) else {
            return nil
        }
        guard dominantLCH.c < T.lyricsDominantSeedMinChroma else { return nil }

        let carriesHue = averageLCH.c >= 0.024
            || averageLCH.c >= ColorSystemTokens.NearMonochromeProfile.mutedTrustedHueChromaFloor
        return carriesHue ? averageLCH : nil
    }

    nonisolated private static func circularHueDistance(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let raw = abs(a - b).truncatingRemainder(dividingBy: 1)
        return min(raw, 1 - raw)
    }

    public nonisolated static func coverBlurLyricSemanticPalette(
        analysis: ArtworkColorAnalysis,
        themeColor: NSColor,
        profile: LyricsCoverBlurBlendProfile,
        mode: LyricSurfaceMode = .coverBlur,
        skinID: String = "fullscreen.coverGradientBlur"
    ) -> FullscreenLyricSemanticPalette {
        let seed = mode == .appleStyle
            ? LyricSeedPolicy.appleStyleSeed(themeColor: themeColor, analysis: analysis)
            : LyricSeedPolicy.coverBlurSeed(themeColor: themeColor, analysis: analysis)
        let context = LyricSurfaceContext(
            mode: mode,
            scheme: profile.paletteScheme,
            skinID: skinID,
            backgroundType: mode == .appleStyle ? .appleStyle : .coverBlur,
            coverBlurProfile: profile,
            nearMonochrome: analysis.isNearMonochrome,
            isUltraDark: analysis.isUltraDark,
            hasTrustedHue: analysis.hasTrustedHueCandidate,
            outputTarget: .displayP3,
            seedState: seed.state
        )
        return LyricPerceptualPolicy.makePalette(context: context, seed: seed.seed)
    }

    nonisolated static func coverBlurLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        themeColor: NSColor,
        profile: LyricsCoverBlurBlendProfile
    ) -> LyricsSurfaceColorSet {
        if shouldUseLegacyFullscreenLyricsPolicy {
            return legacyCoverBlurLyricsColorSet(
                analysis: analysis,
                themeColor: themeColor,
                profile: profile
            )
        }
        return coverBlurLyricSemanticPalette(
            analysis: analysis,
            themeColor: themeColor,
            profile: profile
        ).foregroundColorSet
    }

    nonisolated static func legacyCoverBlurLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        themeColor: NSColor,
        profile: LyricsCoverBlurBlendProfile
    ) -> LyricsSurfaceColorSet {
        let T = ColorSystemTokens.Lyrics.self
        let themeHSL = ColorMath.hsl(of: themeColor)
        let set: LyricsSurfaceColorSet

        switch profile {
        case .lighter:
            let inputLightness = themeHSL.l
            let isVeryDarkTheme = inputLightness < T.coverBlurLighterVeryDarkThreshold
            let isVeryBrightButStillLighter = inputLightness > T.coverBlurLighterBrightThreshold
            let activeSaturation: CGFloat
            let activeLightness: CGFloat

            if inputLightness >= T.coverBlurLighterBrightInputMin {
                activeLightness = ColorMath.clamp(
                    max(inputLightness + T.coverBlurLighterBrightActiveLift, T.coverBlurLighterBrightActiveMin),
                    T.coverBlurLighterBrightActiveMin,
                    T.coverBlurLighterBrightActiveMax
                )
                activeSaturation = ColorMath.clamp(
                    themeHSL.s * T.coverBlurLighterBrightSaturationScale + T.coverBlurLighterBrightSaturationBias,
                    T.coverBlurLighterBrightSaturationMin,
                    T.coverBlurLighterBrightSaturationMax
                )
            } else if inputLightness >= T.coverBlurLighterMidInputMin {
                activeLightness = ColorMath.clamp(
                    max(inputLightness + T.coverBlurLighterMidActiveLift, T.coverBlurLighterMidActiveMin),
                    T.coverBlurLighterMidActiveMin,
                    T.coverBlurLighterMidActiveMax
                )
                activeSaturation = ColorMath.clamp(
                    themeHSL.s * T.coverBlurLighterMidSaturationScale + T.coverBlurLighterMidSaturationBias,
                    T.coverBlurLighterMidSaturationMin,
                    T.coverBlurLighterMidSaturationMax
                )
            } else if inputLightness >= T.coverBlurLighterNeutralInputMin {
                activeLightness = ColorMath.clamp(
                    max(inputLightness + T.coverBlurLighterNeutralActiveLift, T.coverBlurLighterNeutralActiveMin),
                    T.coverBlurLighterNeutralActiveMin,
                    T.coverBlurLighterNeutralActiveMax
                )
                activeSaturation = ColorMath.clamp(
                    themeHSL.s * T.coverBlurLighterNeutralSaturationScale + T.coverBlurLighterNeutralSaturationBias,
                    T.coverBlurLighterNeutralSaturationMin,
                    T.coverBlurLighterNeutralSaturationMax
                )
            } else {
                activeLightness = ColorMath.clamp(
                    max(inputLightness + T.coverBlurLighterDarkActiveLift, T.coverBlurLighterDarkActiveMin),
                    T.coverBlurLighterDarkActiveMin,
                    T.coverBlurLighterDarkActiveMax
                )
                activeSaturation = ColorMath.clamp(
                    themeHSL.s * T.coverBlurLighterDarkSaturationScale + T.coverBlurLighterDarkSaturationBias,
                    T.coverBlurLighterDarkSaturationMin,
                    T.coverBlurLighterDarkSaturationMax
                )
            }

            let veryDarkInactiveBoost: CGFloat = isVeryDarkTheme ? T.coverBlurLighterVeryDarkInactiveBoost : 0
            let brightInactiveTrim: CGFloat = isVeryBrightButStillLighter ? T.coverBlurLighterBrightInactiveTrim : 0
            let inactiveSaturation = ColorMath.clamp(
                themeHSL.s * T.coverBlurLighterInactiveSaturationScale + T.coverBlurLighterInactiveSaturationBias,
                T.coverBlurLighterInactiveSaturationMin,
                T.coverBlurLighterInactiveSaturationMax
            )
            let subInactiveSaturation = ColorMath.clamp(
                themeHSL.s * T.coverBlurLighterSubInactiveSaturationScale + T.coverBlurLighterSubInactiveSaturationBias,
                T.coverBlurLighterSubInactiveSaturationMin,
                T.coverBlurLighterSubInactiveSaturationMax
            )
            let baseLightness = ColorMath.clamp(
                inputLightness * T.coverBlurLighterBaseInputScale
                    + T.coverBlurLighterBaseBias
                    + veryDarkInactiveBoost
                    - brightInactiveTrim,
                isVeryDarkTheme ? T.coverBlurLighterVeryDarkBaseMin : T.coverBlurLighterBaseMin,
                T.coverBlurLighterBaseMax
            )
            let lineTimingBaseLightness = ColorMath.clamp(
                baseLightness - (isVeryDarkTheme ? T.coverBlurLighterVeryDarkLineTimingTrim : T.coverBlurLighterLineTimingTrim),
                isVeryDarkTheme ? T.coverBlurLighterVeryDarkLineTimingMin : T.coverBlurLighterLineTimingMin,
                T.coverBlurLighterBaseMax
            )
            let subActiveLightness = ColorMath.clamp(
                baseLightness + (isVeryDarkTheme ? T.coverBlurLighterVeryDarkSubActiveLift : T.coverBlurLighterSubActiveLift),
                isVeryDarkTheme ? T.coverBlurLighterVeryDarkSubActiveMin : T.coverBlurLighterSubActiveMin,
                T.coverBlurLighterSubActiveMax
            )
            set = LyricsSurfaceColorSet(
                mainActive: ColorMath.color(h: themeHSL.h, s: activeSaturation, l: activeLightness),
                mainInactive: ColorMath.color(h: themeHSL.h, s: inactiveSaturation, l: baseLightness),
                lineTimingMainInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(inactiveSaturation * T.coverBlurLighterLineTimingSaturationScale, 0.02, 0.24),
                    l: lineTimingBaseLightness
                ),
                subActive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(activeSaturation * T.coverBlurLighterSubActiveSaturationScale, 0.08, 0.52),
                    l: subActiveLightness
                ),
                subInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: subInactiveSaturation,
                    l: ColorMath.clamp(baseLightness - T.coverBlurLighterSubInactiveLightnessTrim, isVeryDarkTheme ? 0.09 : 0.07, 0.18)
                ),
                lineTimingSubInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(subInactiveSaturation * T.coverBlurLighterLineTimingSubSaturationScale, 0.02, 0.12),
                    l: ColorMath.clamp(lineTimingBaseLightness - T.coverBlurLighterLineTimingSubLightnessTrim, isVeryDarkTheme ? 0.07 : 0.04, 0.14)
                )
            )
        case .darker:
            let highlightSaturation = ColorMath.clamp(
                themeHSL.s * T.coverBlurDarkerHighlightSaturationScale + T.coverBlurDarkerHighlightSaturationBias,
                T.coverBlurDarkerHighlightSaturationMin,
                T.coverBlurDarkerHighlightSaturationMax
            )
            let inactiveSaturation = ColorMath.clamp(
                themeHSL.s * T.coverBlurDarkerInactiveSaturationScale + T.coverBlurDarkerInactiveSaturationBias,
                T.coverBlurDarkerInactiveSaturationMin,
                T.coverBlurDarkerInactiveSaturationMax
            )
            let subInactiveSaturation = ColorMath.clamp(
                inactiveSaturation * T.coverBlurDarkerSubInactiveSaturationScale,
                T.coverBlurDarkerSubInactiveSaturationMin,
                T.coverBlurDarkerSubInactiveSaturationMax
            )
            let baseLightness = ColorMath.clamp(
                T.coverBlurDarkerBaseLightnessAnchor - (1 - themeHSL.l) * T.coverBlurDarkerBaseLightnessScale,
                T.coverBlurDarkerBaseLightnessMin,
                T.coverBlurDarkerBaseLightnessMax
            )
            let lineTimingBaseLightness = ColorMath.clamp(
                baseLightness - T.coverBlurDarkerLineTimingTrim,
                T.coverBlurDarkerLineTimingMin,
                T.coverBlurDarkerLineTimingMax
            )
            let subActiveLightness = ColorMath.clamp(
                baseLightness - T.coverBlurDarkerSubActiveTrim,
                T.coverBlurDarkerSubActiveMin,
                T.coverBlurDarkerSubActiveMax
            )
            let highlightLightness = ColorMath.clamp(
                themeHSL.l * T.coverBlurDarkerHighlightLightnessScale + T.coverBlurDarkerHighlightLightnessBias,
                T.coverBlurDarkerHighlightLightnessMin,
                T.coverBlurDarkerHighlightLightnessMax
            )
            set = LyricsSurfaceColorSet(
                mainActive: ColorMath.color(h: themeHSL.h, s: highlightSaturation, l: highlightLightness),
                mainInactive: ColorMath.color(h: themeHSL.h, s: inactiveSaturation, l: baseLightness),
                lineTimingMainInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(inactiveSaturation * T.coverBlurDarkerLineTimingSaturationScale, 0.06, 0.30),
                    l: lineTimingBaseLightness
                ),
                subActive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(highlightSaturation * T.coverBlurDarkerSubActiveSaturationScale, 0.04, 0.18),
                    l: subActiveLightness
                ),
                subInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: subInactiveSaturation,
                    l: ColorMath.clamp(baseLightness - T.coverBlurDarkerSubInactiveLightnessTrim, 0.74, 0.88)
                ),
                lineTimingSubInactive: ColorMath.color(
                    h: themeHSL.h,
                    s: ColorMath.clamp(subInactiveSaturation * T.coverBlurDarkerLineTimingSubSaturationScale, 0.01, 0.08),
                    l: ColorMath.clamp(lineTimingBaseLightness - T.coverBlurDarkerLineTimingSubLightnessTrim, 0.68, 0.82)
                )
            )
        }

        return neutraliseLyricsSurfaceIfNearMono(set, analysis: analysis)
    }

    nonisolated private static func neutraliseLyricsSurfaceIfNearMono(
        _ set: LyricsSurfaceColorSet,
        analysis: ArtworkColorAnalysis
    ) -> LyricsSurfaceColorSet {
        guard analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate else { return set }
        return LyricsSurfaceColorSet(
            mainActive: neutraliseLyricIfNearMono(set.mainActive, analysis: analysis),
            mainInactive: neutraliseLyricIfNearMono(set.mainInactive, analysis: analysis),
            lineTimingMainInactive: neutraliseLyricIfNearMono(set.lineTimingMainInactive, analysis: analysis),
            subActive: neutraliseLyricIfNearMono(set.subActive, analysis: analysis),
            subInactive: neutraliseLyricIfNearMono(set.subInactive, analysis: analysis),
            lineTimingSubInactive: neutraliseLyricIfNearMono(set.lineTimingSubInactive, analysis: analysis)
        )
    }

    nonisolated private static func neutraliseLyricIfNearMono(
        _ color: NSColor,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        guard analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate else { return color }
        guard let lch = OKColor.nsColorToOKLCH(color) else { return color }
        return OKColor.okLCHToNSColor(
            OKColor.OKLCH(
                l: lch.l,
                c: 0,
                h: 0
            ),
            alpha: color.alphaComponent
        )
    }

    // MARK: - Role derivations

    fileprivate static func ambientSurface(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        analysis.averageColor
    }

    fileprivate static func artBackgroundPrimary(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        analysis.topPalette.first ?? analysis.dominantColor
    }

    fileprivate static func artBackgroundSecondary(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        analysis.topPalette.dropFirst().first ?? analysis.dominantColor
    }

    nonisolated fileprivate static func legacyReadableTextOnArtwork(analysis: ArtworkColorAnalysis) -> NSColor {
        let hsl = ColorMath.hsl(of: analysis.bestTextSourceColor)
        if analysis.usesDarkForeground {
            return ColorMath.color(
                h: hsl.h,
                s: ColorMath.clamp(
                    hsl.s + ColorSystemTokens.ReadableText.darkForegroundSaturationLift,
                    ColorSystemTokens.ReadableText.darkForegroundSatLo,
                    ColorSystemTokens.ReadableText.darkForegroundSatHi
                ),
                l: ColorSystemTokens.ReadableText.darkForegroundLightness
            )
        } else {
            return ColorMath.color(
                h: hsl.h,
                s: ColorMath.clamp(
                    hsl.s,
                    ColorSystemTokens.ReadableText.lightForegroundSatLo,
                    ColorSystemTokens.ReadableText.lightForegroundSatHi
                ),
                l: ColorSystemTokens.ReadableText.lightForegroundLightness
            )
        }
    }

    nonisolated fileprivate static func readableTextOnArtworkOKLCH(
        analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> NSColor {
        let T = ColorSystemTokens.ReadableTextOKLCH.self
        let sourceColor = analysis.bestTextSourceColor
        guard let lch = OKColor.nsColorToOKLCH(sourceColor) else {
            return sourceColor
        }

        let targetL: CGFloat
        let h = lch.h

        if polarity == .darkOnLightBackground {
            targetL = T.darkForegroundL
            let cap: CGFloat
            switch h {
            case 0.04..<0.14: cap = T.darkChromaCapWarm
            case 0.14..<0.20: cap = T.darkChromaCapYellow
            case 0.20..<0.42: cap = T.darkChromaCapGreen
            case 0.42..<0.72: cap = T.darkChromaCapCool
            case 0.72..<0.88: cap = T.darkChromaCapViolet
            default:          cap = T.darkChromaCapDefault
            }

            let clampedC = ColorMath.clamp(lch.c, T.darkForegroundChromaLo, T.darkForegroundChromaHi)
            let capC = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate ? 0 : cap
            let finalC: CGFloat
            if capC > 0 {
                let shouldered = OKColor.chromaSoftShoulder(
                    OKColor.OKLCH(l: targetL, c: clampedC, h: h),
                    ceiling: capC,
                    softness: T.chromaShoulderSoftness
                ).c
                finalC = ColorMath.clamp(shouldered, T.darkForegroundChromaLo, capC)
            } else {
                finalC = 0
            }
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: targetL, c: finalC, h: h), alpha: 1.0)
        } else {
            targetL = T.lightForegroundL
            let cap: CGFloat
            switch h {
            case 0.04..<0.14: cap = T.lightChromaCapWarm
            case 0.14..<0.20: cap = T.lightChromaCapYellow
            case 0.20..<0.42: cap = T.lightChromaCapGreen
            case 0.42..<0.72: cap = T.lightChromaCapCool
            case 0.72..<0.88: cap = T.lightChromaCapViolet
            default:          cap = T.lightChromaCapDefault
            }

            let clampedC = ColorMath.clamp(lch.c, T.lightForegroundChromaLo, T.lightForegroundChromaHi)
            let capC = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate ? 0 : cap
            let finalC: CGFloat
            if capC > 0 {
                let shouldered = OKColor.chromaSoftShoulder(
                    OKColor.OKLCH(l: targetL, c: clampedC, h: h),
                    ceiling: capC,
                    softness: T.chromaShoulderSoftness
                ).c
                finalC = ColorMath.clamp(shouldered, T.lightForegroundChromaLo, capC)
            } else {
                finalC = 0
            }
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: targetL, c: finalC, h: h), alpha: 1.0)
        }
    }

    /// Backward-compatible overload: selects polarity from the global gate
    /// baked into `analysis.usesDarkForeground`.
    nonisolated fileprivate static func readableTextOnArtworkOKLCH(analysis: ArtworkColorAnalysis) -> NSColor {
        readableTextOnArtworkOKLCH(
            analysis: analysis,
            polarity: analysis.usesDarkForeground ? .darkOnLightBackground : .lightOnDarkBackground
        )
    }

    nonisolated fileprivate static func readableTextOnArtwork(analysis: ArtworkColorAnalysis) -> NSColor {
        return readableTextOnArtworkOKLCH(analysis: analysis)
    }

    fileprivate static func secondaryTextOnArtwork(analysis: ArtworkColorAnalysis) -> NSColor {
        analysis.bestTextSourceColor.withAlphaComponent(
            ColorSystemTokens.ReadableText.secondaryAlpha
        )
    }

    nonisolated fileprivate static func windowLyricActive(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        neutraliseLyricIfNearMono(
            ArtworkColorExtractor.adjustedAccent(from: analysis.averageColor, isDarkMode: isDark),
            analysis: analysis
        )
    }

    nonisolated fileprivate static func windowLyricInactive(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        windowLyricActive(analysis: analysis, isDark: isDark)
            .withAlphaComponent(ColorSystemTokens.WindowLyric.inactiveAlpha)
    }

    nonisolated fileprivate static func fullscreenLyricBase(analysis: ArtworkColorAnalysis) -> NSColor {
        // Dominant-first when the dominant centroid carries a trustworthy hue;
        // fall through to topPalette → bestTextSource only when the dominant
        // is genuinely grey.
        let T = ColorSystemTokens.ToneLadder.self
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            return neutraliseLyricIfNearMono(analysis.bestTextSourceColor, analysis: analysis)
        }
        if let source = analysis.primaryHueSourceColor {
            return source
        }
        if let dominantLCH = OKColor.nsColorToOKLCH(analysis.dominantColor),
           dominantLCH.c >= T.lyricsDominantSeedMinChroma {
            return analysis.dominantColor
        }
        if let top = analysis.topPalette.first,
           let topLCH = OKColor.nsColorToOKLCH(top),
           topLCH.c >= T.lyricsDominantSeedMinChroma {
            return top
        }
        return analysis.bestTextSourceColor
    }

    nonisolated fileprivate static func fullscreenLyricInactiveBase(analysis: ArtworkColorAnalysis) -> NSColor {
        // Inactive uses the average colour — more stable than dominantColor on
        // covers with strong but small high-saturation regions.
        neutraliseLyricIfNearMono(analysis.averageColor, analysis: analysis)
    }

    fileprivate static func legacyCoverGradientDominant(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        // Drive cover-overlay tint from dominant hue. Keep moderate saturation
        // and never push past the cover's own brightness band.
        let hsl = ColorMath.hsl(of: analysis.dominantColor)
        let s = ColorMath.clamp(
            hsl.s * ColorSystemTokens.CoverGradient.dominantSaturationScale,
            ColorSystemTokens.CoverGradient.dominantSaturationLo,
            ColorSystemTokens.CoverGradient.dominantSaturationHi
        )
        let l = ColorMath.clamp(
            hsl.l,
            ColorSystemTokens.CoverGradient.dominantLightnessLo,
            ColorSystemTokens.CoverGradient.dominantLightnessHi
        )
        return ColorMath.color(h: hsl.h, s: s, l: l)
    }

    fileprivate static func coverGradientDominantOKLCH(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        let T = ColorSystemTokens.CoverGradientOKLCH.self
        guard let lch = OKColor.nsColorToOKLCH(analysis.dominantColor) else {
            return analysis.dominantColor
        }
        let scaledC = lch.c * T.dominantChromaScale
        let clampedC = ColorMath.clamp(scaledC, T.dominantChromaLo, T.dominantChromaHi)
        let capC = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate ? 0 : clampedC
        let clampedL = ColorMath.clamp(lch.l, T.dominantLLo, T.dominantLHi)
        return OKColor.okLCHToNSColor(OKColor.OKLCH(l: clampedL, c: capC, h: lch.h), alpha: 1.0)
    }

    public static func coverGradientDominant(
        analysis: ArtworkColorAnalysis,
        isDark: Bool
    ) -> NSColor {
        return coverGradientDominantOKLCH(analysis: analysis, isDark: isDark)
    }

    fileprivate static func legacyCoverGradientText(analysis: ArtworkColorAnalysis) -> NSColor {
        // Stronger contrast bias than readableTextOnArtwork — used over a blurred
        // cover, not a solid surface.
        let hsl = ColorMath.hsl(of: analysis.bestTextSourceColor)
        if analysis.usesDarkForeground {
            return ColorMath.color(
                h: hsl.h,
                s: ColorMath.clamp(
                    hsl.s,
                    ColorSystemTokens.CoverGradient.darkTextSatLo,
                    ColorSystemTokens.CoverGradient.darkTextSatHi
                ),
                l: ColorSystemTokens.CoverGradient.darkTextLightness
            )
        } else {
            return ColorMath.color(
                h: hsl.h,
                s: ColorMath.clamp(
                    hsl.s,
                    ColorSystemTokens.CoverGradient.lightTextSatLo,
                    ColorSystemTokens.CoverGradient.lightTextSatHi
                ),
                l: ColorSystemTokens.CoverGradient.lightTextLightness
            )
        }
    }

    fileprivate static func coverGradientTextOKLCH(
        analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> NSColor {
        let T = ColorSystemTokens.CoverGradientOKLCH.self
        let sourceColor = analysis.bestTextSourceColor
        guard let lch = OKColor.nsColorToOKLCH(sourceColor) else {
            return sourceColor
        }

        let targetL: CGFloat
        let h = lch.h

        if polarity == .darkOnLightBackground {
            targetL = T.darkTextL
            let clampedC = ColorMath.clamp(lch.c, T.darkTextChromaLo, T.darkTextChromaHi)
            let capC = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate ? 0 : T.darkTextChromaHi
            let finalC: CGFloat
            if capC > 0 {
                let shouldered = OKColor.chromaSoftShoulder(
                    OKColor.OKLCH(l: targetL, c: clampedC, h: h),
                    ceiling: capC,
                    softness: T.chromaShoulderSoftness
                ).c
                finalC = ColorMath.clamp(shouldered, T.darkTextChromaLo, capC)
            } else {
                finalC = 0
            }
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: targetL, c: finalC, h: h), alpha: 1.0)
        } else {
            targetL = T.lightTextL
            let clampedC = ColorMath.clamp(lch.c, T.lightTextChromaLo, T.lightTextChromaHi)
            let capC = analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate ? 0 : T.lightTextChromaHi
            let finalC: CGFloat
            if capC > 0 {
                let shouldered = OKColor.chromaSoftShoulder(
                    OKColor.OKLCH(l: targetL, c: clampedC, h: h),
                    ceiling: capC,
                    softness: T.chromaShoulderSoftness
                ).c
                finalC = ColorMath.clamp(shouldered, T.lightTextChromaLo, capC)
            } else {
                finalC = 0
            }
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: targetL, c: finalC, h: h), alpha: 1.0)
        }
    }

    /// Backward-compatible overload: selects polarity from the global gate.
    fileprivate static func coverGradientTextOKLCH(analysis: ArtworkColorAnalysis) -> NSColor {
        coverGradientTextOKLCH(
            analysis: analysis,
            polarity: analysis.usesDarkForeground ? .darkOnLightBackground : .lightOnDarkBackground
        )
    }

    fileprivate static func coverGradientText(analysis: ArtworkColorAnalysis) -> NSColor {
        return coverGradientTextOKLCH(analysis: analysis)
    }
}

/// Format a CGFloat to 3 decimal places for debug logging.
nonisolated private func f3(_ value: CGFloat) -> String {
    String(format: "%.3f", Double(value))
}

#if DEBUG
/// Debug-only bridge that exposes nonisolated factory helpers to
/// `ColorSystemSelfCheck` without requiring a full palette construction.
public nonisolated enum SemanticPaletteSelfCheck {
    public nonisolated static func readabilityProfile(
        _ analysis: ArtworkColorAnalysis
    ) -> ArtworkReadabilityProfile {
        SemanticPaletteFactory.readabilityProfile(analysis: analysis)
    }

    nonisolated static func readabilityProfile(
        _ analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> ArtworkReadabilityProfile {
        SemanticPaletteFactory.readabilityProfile(analysis: analysis, polarity: polarity)
    }

    public nonisolated static func readabilityCandidates(
        _ analysis: ArtworkColorAnalysis
    ) -> ArtworkReadabilityCandidates {
        SemanticPaletteFactory.readabilityCandidates(analysis: analysis)
    }

    public nonisolated static func coverGradientTextCandidates(
        _ analysis: ArtworkColorAnalysis
    ) -> CoverGradientTextCandidates {
        SemanticPaletteFactory.coverGradientTextCandidates(analysis: analysis)
    }

    nonisolated static func readableTextOnArtworkOKLCH(
        _ analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> NSColor {
        SemanticPaletteFactory.readableTextOnArtworkOKLCH(analysis: analysis, polarity: polarity)
    }

    nonisolated static func coverGradientTextOKLCH(
        _ analysis: ArtworkColorAnalysis,
        polarity: ArtworkForegroundPolarity
    ) -> NSColor {
        SemanticPaletteFactory.coverGradientTextOKLCH(analysis: analysis, polarity: polarity)
    }

    public nonisolated static func neutralAchromaticControl() -> NSColor {
        SemanticPaletteFactory.neutralAchromaticControl()
    }

    public nonisolated static func liftedAccentControl(_ color: NSColor) -> NSColor {
        SemanticPaletteFactory.liftedAccentControl(color)
    }

    public nonisolated static func appForeground(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor,
        isDark: Bool
    ) -> AppForegroundPalette {
        SemanticPaletteFactory.appForeground(
            analysis: analysis,
            globalAccent: globalAccent,
            isDark: isDark
        )
    }

    public nonisolated static func plusBlendText(
        analysis: ArtworkColorAnalysis,
        globalAccent: NSColor
    ) -> PlusBlendTextPalette {
        SemanticPaletteFactory.plusBlendText(
            analysis: analysis,
            globalAccent: globalAccent
        )
    }

    nonisolated static func legacyReadableTextOnArtwork(
        _ analysis: ArtworkColorAnalysis
    ) -> NSColor {
        SemanticPaletteFactory.legacyReadableTextOnArtwork(analysis: analysis)
    }

    nonisolated static func legacyCoverGradientText(
        _ analysis: ArtworkColorAnalysis
    ) -> NSColor {
        SemanticPaletteFactory.legacyCoverGradientText(analysis: analysis)
    }

    nonisolated static func readableTextOnArtworkOKLCH(
        _ analysis: ArtworkColorAnalysis
    ) -> NSColor {
        SemanticPaletteFactory.readableTextOnArtworkOKLCH(analysis: analysis)
    }

    nonisolated static func coverGradientTextOKLCH(
        _ analysis: ArtworkColorAnalysis
    ) -> NSColor {
        SemanticPaletteFactory.coverGradientTextOKLCH(analysis: analysis)
    }

    public nonisolated static func lyricsPalette(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        isFullscreenUltraDark: Bool = false
    ) -> LyricsColorPalette {
        SemanticPaletteFactory.lyricsPalette(
            analysis: analysis,
            scheme: scheme,
            isFullscreenUltraDark: isFullscreenUltraDark
        )
    }

    public nonisolated static func fullscreenLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        scheme: ColorScheme,
        highlightBaseColor: NSColor,
        inactiveBaseColor: NSColor,
        isUltraDark: Bool = false,
        usesArtisticBackground: Bool = false
    ) -> LyricsSurfaceColorSet {
        SemanticPaletteFactory.fullscreenLyricsColorSet(
            analysis: analysis,
            scheme: scheme,
            highlightBaseColor: highlightBaseColor,
            inactiveBaseColor: inactiveBaseColor,
            isUltraDark: isUltraDark,
            usesArtisticBackground: usesArtisticBackground
        )
    }

    public nonisolated static func coverBlurLyricsColorSet(
        analysis: ArtworkColorAnalysis,
        themeColor: NSColor,
        profile: LyricsCoverBlurBlendProfile
    ) -> LyricsSurfaceColorSet {
        SemanticPaletteFactory.coverBlurLyricsColorSet(
            analysis: analysis,
            themeColor: themeColor,
            profile: profile
        )
    }

    /// Surfaces the seed-selection decision so regression checks can verify
    /// the dominant-first + conservative-salient gate behaviour without having
    /// to build a full surface set.
    public nonisolated static func artisticLyricsSingleSeed(
        preferred: NSColor,
        averageBaseColor: NSColor? = nil,
        analysis: ArtworkColorAnalysis
    ) -> OKColor.OKLCH? {
        SemanticPaletteFactory.artisticLyricsSingleSeed(
            preferred: preferred,
            averageBaseColor: averageBaseColor,
            analysis: analysis
        )
    }
}
#endif
