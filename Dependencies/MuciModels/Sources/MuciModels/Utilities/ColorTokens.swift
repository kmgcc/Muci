//
//  ColorTokens.swift
//  myPlayer2
//
//  kmgccc_player - Color Design Tokens
//  Lightweight SwiftUI color tokens still used by library rows.
//

import MuciColor
import SwiftUI

/// Color design tokens for kmgccc_player.
public enum ColorTokens {

    public static let textPrimary = Color.primary
    public static let textSecondary = Color.secondary
    public static let textTertiary = Color.secondary.opacity(0.7)

    // MARK: - Accent

    static let accent = Color.accentColor

    // MARK: - Backgrounds

    static let backgroundPrimary = Color(nsColor: .windowBackgroundColor)
    static let backgroundSecondary = Color(nsColor: .controlBackgroundColor)

    // MARK: - Player Controls

    static let controlActive = Color.primary
    static let controlInactive = Color.secondary.opacity(0.6)

    // MARK: - Audio Quality

    /// Text and capsule of a quality badge: gold, green, blue and grey from the
    /// best class down, as saturated as sRGB allows at a lightness that stays
    /// bright on light rows; darker gold there would turn brown.
    public static func audioQualityBadge(_ tier: AudioQuality.Tier, in scheme: ColorScheme) -> (text: Color, fill: Color) {
        let isDark = scheme == .dark
        let color: OKColor.OKLCH = switch tier {
        case .hiRes: .init(l: isDark ? 0.84 : 0.70, c: 0.24, h: isDark ? 0.235 : 0.195)
        case .lossless: .init(l: isDark ? 0.80 : 0.64, c: 0.24, h: 0.41)
        case .high: .init(l: isDark ? 0.72 : 0.60, c: 0.24, h: 0.71)
        case .standard: .init(l: isDark ? 0.74 : 0.58, c: 0, h: 0)
        }
        let resolved = ColorRenderingAdapter.makeSwiftUIColor(OKColor.okLCHToNSColor(color, alpha: 1))
        return (resolved, resolved.opacity(isDark ? 0.2 : 0.15))
    }

    // MARK: - Progress Bar

    static let progressTrack = Color.white.opacity(0.2)
    static let progressFill = Color.accentColor
    static let progressKnob = Color.white
}
