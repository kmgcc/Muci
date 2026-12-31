//
//  HomeLayoutMode.swift
//  kmgccc_player
//
//  The four widths Home is laid out for.
//

import CoreGraphics

public enum HomeLayoutMode: Hashable {
    case wide      // >= 980
    case medium    // 720..<980
    case compact   // 560..<720
    case narrow    // < 560

    static func mode(for width: CGFloat) -> HomeLayoutMode {
        if width >= 980 { return .wide }
        if width >= 720 { return .medium }
        if width >= 560 { return .compact }
        return .narrow
    }

    public static func from(_ bucket: HomeWindowLayoutState.DiscreteSnapshot.ModeBucket) -> HomeLayoutMode {
        switch bucket {
        case .wide:    return .wide
        case .medium:  return .medium
        case .compact: return .compact
        case .narrow:  return .narrow
        }
    }

    public var horizontalPadding: CGFloat {
        switch self {
        case .wide:    return 40
        case .medium:  return 32
        case .compact: return 24
        case .narrow:  return 18
        }
    }

    public var sectionSpacing: CGFloat {
        switch self {
        case .wide: return 36
        case .medium: return 32
        case .compact: return 26
        case .narrow: return 22
        }
    }

    public var sectionTitleFontSize: CGFloat {
        switch self {
        case .wide: return 26
        case .medium: return 24
        case .compact: return 22
        case .narrow: return 21
        }
    }

    // Per-mode pixel sizes for Home Artist / Album rail thumbnails. Each
    // bucket is ≥ cardSize × 2 (covers @2× Retina without scaling artifacts)
    // and 16-px aligned so cache keys land on a stable, finite set — total
    // of 8 derivative variants across both rails regardless of window size.
    public var homeArtistRailPixelSide: Int {
        switch self {
        case .wide:    return 288   // circleSize 136 × 2 → 272, rounded to 288
        case .medium:  return 256   // circleSize 120 × 2 → 240, rounded to 256
        case .compact: return 224   // circleSize 104 × 2 → 208, rounded to 224
        case .narrow:  return 192   // circleSize  90 × 2 → 180, rounded to 192
        }
    }

    public var homeAlbumRailPixelSide: Int {
        switch self {
        case .wide:    return 336   // cardSize 164 × 2 → 328, rounded to 336
        case .medium:  return 304   // cardSize 146 × 2 → 292, rounded to 304
        case .compact: return 256   // cardSize 124 × 2 → 248, rounded to 256
        case .narrow:  return 224   // cardSize 110 × 2 → 220, rounded to 224
        }
    }
}
