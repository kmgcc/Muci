//
//  LyricsSurfaceRole.swift
//  myPlayer2
//
//  kmgccc_player - Defines the role of a lyrics surface for lifecycle management
//

import Foundation

/// Identifies the role of a lyrics surface for lifecycle and configuration.
/// Each role may have different rendering requirements.
public enum LyricsSurfaceRole: String, CaseIterable, Sendable {
    static let lyricsMediumResolutionScale: Double = 0.75
    static let lyricsLowResolutionScale: Double = 0.5

    /// Main sidebar lyrics panel.
    case main = "main"

    /// Fullscreen-player UI lyrics surface, shared by both system fullscreen-space
    /// presentation and embedded-in-window presentation.
    case fullscreen = "fullscreen"

    /// Batch editing preview - low quality mode, separate instance.
    case batchPreview = "batchPreview"

    /// Standalone lyrics window (future use).
    case standalone = "standalone"

    /// Compact MelismaKit lyrics embedded inside the macOS menu bar popover.
    case menuBar = "menuBar"

    // MARK: - Configuration

    /// Whether this role owns an independent renderer surface.
    var requiresSeparateInstance: Bool {
        switch self {
        case .main:
            return false  // Canonical window playback surface
        case .fullscreen:
            return true   // Isolated for fullscreen
        case .batchPreview:
            return true   // Isolated for preview independence
        case .standalone:
            return true   // Always isolated
        case .menuBar:
            return true   // Isolated compact popover surface
        }
    }

    /// Whether the role follows the app-wide Now Playing snapshot. Editing
    /// previews own a deliberately independent clock/document and must never be
    /// overwritten by the currently playing track.
    public var receivesSharedPlaybackSnapshot: Bool {
        self != .batchPreview
    }

    /// The render scale for this role (1.0 = full quality).
    public var renderScale: Double {
        switch self {
        case .main:
            return 0.75
        case .fullscreen:
            return 0.75
        case .batchPreview:
            return 0.45
        case .standalone:
            return 0.75
        case .menuBar:
            return 0.75
        }
    }

    /// Whether the user-facing render quality setting should affect this role.
    public var supportsLyricsRenderQuality: Bool {
        switch self {
        case .main, .fullscreen, .standalone, .menuBar:
            return true
        case .batchPreview, .menuBar:
            return false
        }
    }

    /// Whether the renderer should keep blur enabled for this role.
    ///
    /// `KMGCCC_LYRICS_BLUR=0` disables it for A/B measurement.
    public var enableBlur: Bool {
        if ProcessInfo.processInfo.environment["KMGCCC_LYRICS_BLUR"] == "0" {
            return false
        }
        switch self {
        case .main, .fullscreen:
            return true
        case .batchPreview, .standalone, .menuBar:
            return false
        }
    }

    /// Whether the Metal renderer reuses settled-row blur textures.
    ///
    /// `KMGCCC_LYRICS_BAKE=0` disables settled blur texture reuse for A/B measurement.
    public var bakeSettledBlur: Bool {
        if ProcessInfo.processInfo.environment["KMGCCC_LYRICS_BAKE"] == "0" {
            return false
        }
        if let override = UserDefaults.standard.object(forKey: "debugLyricsBakeSettledBlur") as? Bool {
            return override
        }
        return true
    }

    /// Whether the renderer should use spring-based animation.
    public var enableSpring: Bool {
        switch self {
        case .main, .fullscreen, .batchPreview, .standalone, .menuBar:
            return true
        }
    }

    /// Target FPS cap for this role. `0` means uncapped (follows native display refresh rate).
    public var fpsCap: Int {
        switch self {
        case .main, .fullscreen, .batchPreview, .standalone, .menuBar:
            return 0
        }
    }

    /// Overscan budget in points. Lower values reduce work for small embedded surfaces.
    public var overscanPx: Int {
        switch self {
        case .batchPreview:
            return 96
        case .main:
            return 80
        case .fullscreen:
            return 180
        case .standalone:
            return 80
        case .menuBar:
            return 48
        }
    }

    /// Per-word fade width. Smaller values reduce mask work.
    public var wordFadeWidth: Double {
        switch self {
        case .batchPreview:
            return 0.3
        case .menuBar:
            return 0.5
        case .main, .fullscreen, .standalone:
            return 0.7
        }
    }

    /// Glyph cache budget in bytes for rasterized text in MelismaKit.
    public var glyphCacheBudgetBytes: Int {
        switch self {
        case .main:
            return 3 * 1024 * 1024
        case .fullscreen:
            return 6 * 1024 * 1024
        case .batchPreview:
            return 2 * 1024 * 1024
        case .standalone:
            return 3 * 1024 * 1024
        case .menuBar:
            return 2 * 1024 * 1024
        }
    }

    /// Whether this role should persist state when hidden.
    public var persistsState: Bool {
        switch self {
        case .main, .fullscreen, .standalone, .menuBar:
            return true
        case .batchPreview, .menuBar:
            return false
        }
    }

    /// Whether this role is a fullscreen role.
    var isFullscreen: Bool {
        self == .fullscreen
    }

    /// Whether this role supports user seek callbacks.
    var supportsSeekCallback: Bool {
        true
    }

    // MARK: - Display Names

    /// Human-readable display name for this role.
    var displayName: String {
        switch self {
        case .main:
            return "Main Lyrics"
        case .fullscreen:
            return "Fullscreen Lyrics"
        case .batchPreview:
            return "Preview Lyrics"
        case .standalone:
            return "Standalone Lyrics"
        case .menuBar:
            return "Menu Bar Lyrics"
        }
    }
}

// MARK: - Comparable

extension LyricsSurfaceRole: Comparable {
    public static func < (lhs: LyricsSurfaceRole, rhs: LyricsSurfaceRole) -> Bool {
        lhs.priority < rhs.priority
    }

    /// Priority for conflict resolution (higher = more important).
    private var priority: Int {
        switch self {
        case .main: return 3
        case .fullscreen: return 4
        case .batchPreview: return 1
        case .standalone: return 2
        case .menuBar: return 2
        }
    }
}

// MARK: - Collection Helpers

extension LyricsSurfaceRole {
    /// All roles that own an independent renderer surface.
    static var independentRoles: [LyricsSurfaceRole] {
        allCases.filter { $0.requiresSeparateInstance }
    }

    /// All roles that share the main renderer state.
    static var sharedRoles: [LyricsSurfaceRole] {
        allCases.filter { !$0.requiresSeparateInstance }
    }
}
