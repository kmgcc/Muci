//
//  AccentColorPolicy.swift
//  myPlayer2
//
//  kmgccc_player - Accent color decision policy.
//

import AppKit
import SwiftUI

public nonisolated enum AccentColorPolicy {
    enum Implementation: String, Sendable {
        case legacy
        case candidate
    }

    static let productionImplementation: Implementation = .candidate

    public static func productionAccents(analysis: ArtworkColorAnalysis) -> (dark: NSColor, light: NSColor) {
        switch productionImplementation {
        case .legacy:
            return (legacyOptimizedAccent(for: .dark, analysis: analysis),
                    legacyOptimizedAccent(for: .light, analysis: analysis))
        case .candidate:
            return candidateAccents(analysis: analysis)
        }
    }

    static func legacyOptimizedAccent(
        for scheme: ColorScheme,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        legacyOptimizedAccentImpl(for: scheme, analysis: analysis)
    }

    static func candidateOptimizedAccent(
        for scheme: ColorScheme,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        let pair = candidateAccents(analysis: analysis)
        return scheme == .dark ? pair.dark : pair.light
    }

    public static func productionMiniPlayerControlColor(
        base: NSColor,
        scheme: ColorScheme
    ) -> NSColor {
        miniPlayerControlColor(
            implementation: productionImplementation,
            base: base,
            scheme: scheme
        )
    }

    static func legacyMiniPlayerControlColor(
        base: NSColor,
        scheme: ColorScheme
    ) -> NSColor {
        miniPlayerControlColor(implementation: .legacy, base: base, scheme: scheme)
    }

    static func candidateMiniPlayerControlColor(
        base: NSColor,
        scheme: ColorScheme
    ) -> NSColor {
        miniPlayerControlColor(implementation: .candidate, base: base, scheme: scheme)
    }

    static func miniPlayerControlColor(
        implementation: Implementation,
        base: NSColor,
        scheme: ColorScheme
    ) -> NSColor {
        switch implementation {
        case .legacy:
            scheme == .dark
                ? legacyEnforceMinimumHslLightness(base, minimumLightness: 0.70)
                : legacyEnforceMaximumHslLightness(base, maximumLightness: 0.45)
        case .candidate:
            candidateMiniPlayerControlColorImpl(base: base, scheme: scheme)
        }
    }

    // MARK: - OKLCH candidate

    private static func candidateAccents(analysis: ArtworkColorAnalysis) -> (dark: NSColor, light: NSColor) {
        guard var seed = artworkSeed(analysis) else {
            return (candidateNearMonochromeAccent(for: .dark, analysis: analysis),
                    candidateNearMonochromeAccent(for: .light, analysis: analysis))
        }
        // Darkening lemon yellow on light surfaces otherwise yields olive.
        // Ease toward gold in both schemes, tapering to zero for muted paper.
        let yellow = max(0, 1 - abs(seed.h - 0.305) / 0.065)
        seed.h -= 0.04 * yellow * ColorMath.clamp((seed.c - 0.04) / 0.08, 0, 1)
        return (artworkTone(seed, for: .dark), artworkTone(seed, for: .light))
    }

    /// Score the artwork once so both appearances share a hue. As in Material
    /// Color Utilities' Score, nearby hues support each other. Our input is
    /// two overlapping shortlists, not a histogram of disjoint populations.
    private static func artworkSeed(_ analysis: ArtworkColorAnalysis) -> OKColor.OKLCH? {
        guard analysis.hasTrustedHueCandidate else { return nil }

        typealias Sample = (color: OKColor.OKLCH, share: CGFloat)
        func samples(_ colors: [NSColor], _ shares: [CGFloat]) -> [Sample] {
            zip(colors, shares).compactMap { color, share in
                guard share > 0, let lch = OKColor.nsColorToOKLCH(color),
                      lch.c >= ColorSystemTokens.NearMonochromeProfile.mutedTrustedHueChromaFloor
                else { return nil }
                return (lch, share)
            }
        }

        // Surface extraction also inserts the mean and dominant colour with
        // synthetic weights. Don't vote for the mean of unrelated hues.
        var surfaces = samples(analysis.surfacePalette, analysis.surfacePaletteAreaShares)
        let average = OKColor.nsColorToOKLCH(analysis.averageColor)
        let dominant = OKColor.nsColorToOKLCH(analysis.dominantColor)
        surfaces.removeAll { $0.color == average || $0.color == dominant }
        // Highlights and dominant share a histogram. Count each bucket once.
        var highlights = samples(analysis.salientHighlightPalette, analysis.salientHighlightAreaShares)
        if let dominant, dominant.c >= ColorSystemTokens.NearMonochromeProfile.mutedTrustedHueChromaFloor,
           !highlights.contains(where: { $0.color == dominant }) {
            highlights.append((dominant, analysis.dominantHueConfidence))
        }

        func support(_ hue: CGFloat, in palette: [Sample]) -> CGFloat {
            palette.reduce(CGFloat.zero) { sum, sample in
                let distance = ColorMath.circularHueDistance(hue, sample.color.h)
                let proximity = max(0, 1 - distance * 18) // tapered ±20°, including the red seam
                return sum + proximity * sample.share
            }
        }

        var winner: OKColor.OKLCH?
        var best: CGFloat = 0
        for (color, share) in surfaces + highlights {
            let area = max(support(color.h, in: surfaces), support(color.h, in: highlights))
            // Cap the advantage of large fields and of extreme chroma. A
            // tiny highlight may carry a grey cover, but shouldn't steal a
            // colourful one just because it shares a hue with a large field.
            let presence = sqrt(min(1, area / 0.40))
            let vividness = min(color.c, 0.16)
            let confidence = min(1, sqrt(share / 0.025))
            let score = vividness * confidence + 0.16 * presence * min(1, color.c / 0.08)
            if score > best {
                best = score
                winner = color
            }
        }
        return winner ?? analysis.primaryHueSourceColor.flatMap(OKColor.nsColorToOKLCH)
    }

    private static func artworkTone(_ seed: OKColor.OKLCH, for scheme: ColorScheme) -> NSColor {
        // Preserve a trace of the cover's brightness without tying the UI
        // to its exposure. Muted photos gain less chroma than vivid artwork.
        let dark = scheme == .dark
        let lightness = dark ? 0.75 + 0.09 * seed.l : 0.53 + 0.05 * seed.l
        let chroma = min(dark ? 0.175 : 0.205, seed.c * 1.25 + min(0.046, seed.c))
        let color = OKColor.okLCHToNSColor(.init(l: lightness, c: chroma, h: seed.h), alpha: 1)

        // Check luminance after gamut mapping. Leave room for 4.5:1 on
        // #383838 / #EEEEEE and for the foreground of filled controls.
        let y = ColorMath.relativeLuminance(of: color)
        let limit: CGFloat = dark ? 0.38 : 0.148
        guard (dark ? y < limit : y > limit),
              let mapped = OKColor.nsColorToOKLCH(color) else { return color }
        // Scaling OKLab by k scales linear RGB (and Y) by k³.
        let scale = cbrt(limit / y)
        return OKColor.okLCHToNSColor(
            .init(l: mapped.l * scale, c: mapped.c * scale, h: mapped.h), alpha: 1
        )
    }

    private static func candidateNearMonochromeAccent(
        for scheme: ColorScheme,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        let averageL = OKColor.nsColorToOKLCH(analysis.averageColor)?.l
            ?? CGFloat(analysis.avgHslLightness)
        let l: CGFloat
        if scheme == .dark {
            let toneLift = ColorMath.clamp((0.36 - averageL) / 0.28, 0, 1)
            l = ColorMath.clamp(0.760 + toneLift * 0.035, 0.760, 0.795)
        } else {
            let toneDrop = ColorMath.clamp((averageL - 0.68) / 0.24, 0, 1)
            l = ColorMath.clamp(0.510 - toneDrop * 0.105, 0.405, 0.510)
        }
        return OKColor.okLCHToNSColor(OKColor.OKLCH(l: l, c: 0, h: 0), alpha: 1.0)
    }

    private static func candidateMiniPlayerControlColorImpl(
        base: NSColor,
        scheme: ColorScheme
    ) -> NSColor {
        guard let lch = OKColor.nsColorToOKLCH(base) else { return base }
        if lch.c < 0.006 {
            let l = scheme == .dark ? max(lch.l, 0.805) : min(lch.l, 0.545)
            return OKColor.okLCHToNSColor(OKColor.OKLCH(l: l, c: 0, h: 0), alpha: 1.0)
        }

        let target: OKColor.OKLCH
        if scheme == .dark {
            let floorL: CGFloat = {
                if lch.c >= 0.100 {
                    switch lch.h {
                    case 0.18..<0.44: return 0.865
                    case 0.44..<0.88: return 0.710
                    default:          return 0.710
                    }
                }
                return lch.c >= 0.050 ? 0.745 : 0.765
            }()
            target = OKColor.OKLCH(
                l: ColorMath.clamp(max(lch.l, floorL), floorL, 0.910),
                c: min(lch.c, miniPlayerDarkChromaCap(for: lch.h)),
                h: lch.h
            )
        } else {
            let ceilingL = miniPlayerLightLightnessCeiling(for: lch.h, chroma: lch.c)
            target = OKColor.OKLCH(
                l: ColorMath.clamp(min(lch.l, ceilingL), 0.340, ceilingL),
                c: min(lch.c, miniPlayerLightChromaCap(for: lch.h)),
                h: lch.h
            )
        }
        return OKColor.okLCHToNSColor(target, alpha: 1.0)
    }

    private static func miniPlayerDarkChromaCap(for h: CGFloat) -> CGFloat {
        switch h {
        case 0.18..<0.44: return 0.155
        case 0.44..<0.72: return 0.140
        case 0.72..<0.88: return 0.140
        default:          return 0.150
        }
    }

    private static func miniPlayerLightLightnessCeiling(
        for h: CGFloat,
        chroma: CGFloat
    ) -> CGFloat {
        switch h {
        case 0.18..<0.34 where chroma >= 0.095: return 0.790
        case 0.34..<0.50 where chroma >= 0.120: return 0.660
        case 0.10..<0.18 where chroma >= 0.120: return 0.620
        default: return 0.545
        }
    }

    private static func miniPlayerLightChromaCap(for h: CGFloat) -> CGFloat {
        switch h {
        case 0.18..<0.34: return 0.170
        case 0.34..<0.50: return 0.140
        case 0.50..<0.72: return 0.150
        case 0.72..<0.88: return 0.165
        case 0.88..<1.00, 0.00..<0.10: return 0.175
        default:          return 0.130
        }
    }

    // MARK: - Legacy compare

    private static func legacyOptimizedAccentImpl(
        for scheme: ColorScheme,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        if analysis.isNearMonochrome && !analysis.hasTrustedHueCandidate {
            return legacyNearMonochromeAccent(for: scheme, analysis: analysis)
        }

        let raw = analysis.primaryHueSourceColor ?? analysis.dominantColor
        let comp = ColorMath.hsl(of: raw)
        var h = comp.h, s = comp.s, l = comp.l

        let avg = analysis.avgHue
        let isWarmAvg = avg >= ColorSystemTokens.Accent.warmGuardHueLo
            && avg <= ColorSystemTokens.Accent.warmGuardHueHi
        let isWarmConfident = analysis.dominantHueConfidence
            >= ColorSystemTokens.Accent.warmGuardHueConfidenceMin
        if isWarmAvg && isWarmConfident {
            let inWarmBand = h >= ColorSystemTokens.Accent.warmBandHueLo
                && h <= ColorSystemTokens.Accent.warmBandHueHi
            let drifted = ColorMath.circularHueDistance(h, avg)
                > ColorSystemTokens.Accent.warmGuardDriftThreshold
            if !inWarmBand || drifted {
                h = avg
            }
        }

        let darkMinL: CGFloat = {
            switch h {
            case 0.10..<0.18: return ColorSystemTokens.Accent.darkMinLByHueYellowOrange
            case 0.18..<0.42: return ColorSystemTokens.Accent.darkMinLByHueGreen
            case 0.42..<0.72: return ColorSystemTokens.Accent.darkMinLByHueCyanBlue
            case 0.72..<0.85: return ColorSystemTokens.Accent.darkMinLByHueViolet
            default:           return ColorSystemTokens.Accent.darkMinLByHueDefault
            }
        }()
        let darkMaxL: CGFloat = ColorSystemTokens.Accent.darkLightnessCeiling

        if scheme == .dark {
            s = ColorMath.clamp(
                max(s * ColorSystemTokens.Accent.darkSaturationLift,
                    ColorSystemTokens.Accent.darkSaturationFloor),
                ColorSystemTokens.Accent.darkSaturationFloor,
                ColorSystemTokens.Accent.darkSaturationCeiling
            )
            l = ColorMath.clamp(max(l, darkMinL), darkMinL, darkMaxL)
        } else {
            let lightSatCeiling: CGFloat = {
                switch h {
                case 0.83..<1.00, 0.00..<0.03:
                    return ColorSystemTokens.Accent.lightSatCeilingPinkMagenta
                case 0.72..<0.83:
                    return ColorSystemTokens.Accent.lightSatCeilingPurpleViolet
                case 0.30..<0.50:
                    return ColorSystemTokens.Accent.lightSatCeilingMedicalGreen
                case 0.50..<0.65:
                    return ColorSystemTokens.Accent.lightSatCeilingIndustrialBlue
                case 0.65..<0.72:
                    return ColorSystemTokens.Accent.lightSatCeilingDeepBlue
                case 0.03..<0.10:
                    return ColorSystemTokens.Accent.lightSatCeilingWarmRedOrange
                case 0.10..<0.20:
                    return ColorSystemTokens.Accent.lightSatCeilingYellowAmber
                case 0.20..<0.30:
                    return ColorSystemTokens.Accent.lightSatCeilingChartreuse
                default:
                    return ColorSystemTokens.Accent.lightSatCeilingDefault
                }
            }()
            let raised = max(
                s * ColorSystemTokens.Accent.lightSaturationLift,
                ColorSystemTokens.Accent.lightSaturationFloor
            )
            let softened = ColorMath.softShoulder(
                raised,
                ceiling: lightSatCeiling,
                softness: ColorSystemTokens.Accent.lightSatShoulderSoftness
            )
            s = ColorMath.clamp(
                softened,
                ColorSystemTokens.Accent.lightSaturationFloor,
                ColorSystemTokens.Accent.lightSaturationOuterCeiling
            )
            l = ColorMath.clamp(
                min(l * ColorSystemTokens.Accent.lightLightnessScale,
                    ColorSystemTokens.Accent.lightLightnessCeiling),
                ColorSystemTokens.Accent.lightLightnessFloor,
                ColorSystemTokens.Accent.lightLightnessCeiling
            )
        }

        if analysis.isMonochrome {
            s = min(s, scheme == .dark
                ? ColorSystemTokens.Accent.strictMonoSatCapDark
                : ColorSystemTokens.Accent.strictMonoSatCapLight)
        } else if analysis.colorfulness < ColorSystemTokens.Accent.nearMonoColorfulnessThreshold
                    || analysis.avgSaturation < ColorSystemTokens.Accent.nearMonoAvgSaturationThreshold {
            s = min(s, scheme == .dark
                ? ColorSystemTokens.Accent.nearMonoSatCapDark
                : ColorSystemTokens.Accent.nearMonoSatCapLight)
        } else if analysis.dominantHueConfidence
                    < ColorSystemTokens.Accent.lowConfidenceHueConfidenceThreshold {
            s = min(s, scheme == .dark
                ? ColorSystemTokens.Accent.lowConfidenceSatCapDark
                : ColorSystemTokens.Accent.lowConfidenceSatCapLight)
        }

        return ColorMath.color(h: h, s: s, l: l)
    }

    private static func legacyNearMonochromeAccent(
        for scheme: ColorScheme,
        analysis: ArtworkColorAnalysis
    ) -> NSColor {
        let lightness: CGFloat
        if scheme == .dark {
            let toneLift = ColorMath.clamp(
                (ColorSystemTokens.NearMonochrome.darkLiftPivot - analysis.avgHslLightness)
                    / ColorSystemTokens.NearMonochrome.darkLiftRange,
                0, 1
            )
            lightness = ColorMath.clamp(
                ColorSystemTokens.NearMonochrome.darkBaseLightness
                    + toneLift * ColorSystemTokens.NearMonochrome.darkLiftMax,
                ColorSystemTokens.NearMonochrome.darkBaseLightness,
                ColorSystemTokens.NearMonochrome.darkCeilingLightness
            )
        } else {
            let toneDrop = ColorMath.clamp(
                (analysis.avgHslLightness - ColorSystemTokens.NearMonochrome.lightDropPivot)
                    / ColorSystemTokens.NearMonochrome.lightDropRange,
                0, 1
            )
            lightness = ColorMath.clamp(
                ColorSystemTokens.NearMonochrome.lightBaseLightness
                    - toneDrop * ColorSystemTokens.NearMonochrome.lightDropMax,
                ColorSystemTokens.NearMonochrome.lightFloorLightness,
                ColorSystemTokens.NearMonochrome.lightCeilingLightness
            )
        }

        return ColorMath.color(h: 0, s: 0, l: lightness)
    }

    // Byte-faithful port of the former MiniPlayerView inline HSL clamp. It must
    // reproduce the exact prior production output, including the deviceRGB read,
    // the `s = delta / (1 - |2L-1|)` form, and the `calibratedRed` write — the
    // result is consumed by `ColorRenderingAdapter` via `usingColorSpace(.deviceRGB)`,
    // so the calibrated→device transform is part of the legacy pixel value.
    private static func legacyEnforceMinimumHslLightness(
        _ color: NSColor,
        minimumLightness: CGFloat
    ) -> NSColor {
        guard let hsl = legacyMiniHslComponents(from: color) else { return color }
        let targetL = max(hsl.l, minimumLightness)
        if targetL <= hsl.l + 0.000_001 { return color }
        return legacyMiniRGBColorFromHsl(h: hsl.h, s: hsl.s, l: targetL)
    }

    private static func legacyEnforceMaximumHslLightness(
        _ color: NSColor,
        maximumLightness: CGFloat
    ) -> NSColor {
        guard let hsl = legacyMiniHslComponents(from: color) else { return color }
        let targetL = min(hsl.l, maximumLightness)
        if targetL >= hsl.l - 0.000_001 { return color }
        return legacyMiniRGBColorFromHsl(h: hsl.h, s: hsl.s, l: targetL)
    }

    private static func legacyMiniHslComponents(
        from color: NSColor
    ) -> (h: CGFloat, s: CGFloat, l: CGFloat)? {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return nil }
        let r = legacyMiniClamp01(rgb.redComponent)
        let g = legacyMiniClamp01(rgb.greenComponent)
        let b = legacyMiniClamp01(rgb.blueComponent)
        let maxV = max(r, max(g, b))
        let minV = min(r, min(g, b))
        let delta = maxV - minV
        let l = (maxV + minV) * 0.5
        var h: CGFloat = 0
        if delta > 0.000_001 {
            if maxV == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxV == g {
                h = ((b - r) / delta) + 2
            } else {
                h = ((r - g) / delta) + 4
            }
            h /= 6
            if h < 0 { h += 1 }
        }
        var s: CGFloat = 0
        if delta > 0.000_001 {
            s = delta / (1 - abs(2 * l - 1))
        }
        return (h: h, s: s, l: l)
    }

    private static func legacyMiniRGBColorFromHsl(h: CGFloat, s: CGFloat, l: CGFloat) -> NSColor {
        let c = (1 - abs(2 * l - 1)) * s
        let hPrime = h * 6
        let x = c * (1 - abs(hPrime.truncatingRemainder(dividingBy: 2) - 1))
        var rp: CGFloat = 0
        var gp: CGFloat = 0
        var bp: CGFloat = 0
        switch hPrime {
        case 0..<1:
            rp = c; gp = x; bp = 0
        case 1..<2:
            rp = x; gp = c; bp = 0
        case 2..<3:
            rp = 0; gp = c; bp = x
        case 3..<4:
            rp = 0; gp = x; bp = c
        case 4..<5:
            rp = x; gp = 0; bp = c
        default:
            rp = c; gp = 0; bp = x
        }
        let m = l - c * 0.5
        return NSColor(
            calibratedRed: legacyMiniClamp01(rp + m),
            green: legacyMiniClamp01(gp + m),
            blue: legacyMiniClamp01(bp + m),
            alpha: 1.0
        )
    }

    private static func legacyMiniClamp01(_ value: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, 0), 1)
    }
}
