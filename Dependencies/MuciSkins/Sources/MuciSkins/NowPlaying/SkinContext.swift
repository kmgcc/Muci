//
//  SkinContext.swift
//  myPlayer2
//
//  kmgccc_player - Now Playing Skin Context
//  Read-only context provided to skins.
//

import AppKit
import Foundation
import MotionKit
import MuciModels
import SwiftUI

public struct SkinContext {
    public enum PresentationMode {
        case nowPlaying
        case fullscreenPlayer
    }

    public enum FullscreenHostMode {
        case none
        case systemFullscreen
        case embeddedWindow
    }

    public struct TrackMetadata {
        public let id: UUID
        public let title: String
        public let artist: String
        public let album: String
        public let duration: Double
        public let artworkChecksum: UInt64
        public let artworkData: Data?
        public let artworkFileURL: URL?
        public let artworkImage: NSImage?
        public let displayedArtworkID: UUID?
        public var motionArtwork: MotionArtworkResource? = nil
        public var tallMotionArtwork: MotionArtworkResource? = nil

        public nonisolated init(
            id: UUID,
            title: String,
            artist: String,
            album: String,
            duration: Double,
            artworkChecksum: UInt64,
            artworkData: Data?,
            artworkFileURL: URL?,
            artworkImage: NSImage?,
            displayedArtworkID: UUID?,
            motionArtwork: MotionArtworkResource? = nil,
            tallMotionArtwork: MotionArtworkResource? = nil
        ) {
            self.id = id
            self.title = title
            self.artist = artist
            self.album = album
            self.duration = duration
            self.artworkChecksum = artworkChecksum
            self.artworkData = artworkData
            self.artworkFileURL = artworkFileURL
            self.artworkImage = artworkImage
            self.displayedArtworkID = displayedArtworkID
            self.motionArtwork = motionArtwork
            self.tallMotionArtwork = tallMotionArtwork
        }

        public var preferredMotionArtwork: MotionArtworkResource? {
            motionArtwork ?? tallMotionArtwork
        }
    }

    public struct PlaybackState {
        public let isPlaying: Bool

        public nonisolated init(isPlaying: Bool) {
            self.isPlaying = isPlaying
        }
    }

    public struct ThemeTokens {
        public let accentColor: Color
        public let colorScheme: ColorScheme
        /// Accent derived from artwork for UI tint usage.
        public let artworkAccentColor: Color?
        public let artworkPalette: [NSColor]
        public let artworkAverageColor: NSColor?
        public let artBackgroundIsUltraDark: Bool
        /// Spectrum-specific prepared palette and foreground mode.
        /// Reuses the exact same inputs as MiniPlayerSpectrumView.
        public let spectrumArtworkColors: [NSColor]
        public let spectrumUsesDarkForeground: Bool
        /// Color paired with the displayed artwork snapshot, including while
        /// the global theme is still transitioning to another track.
        public var coverGradientDominant: NSColor? = nil

        public nonisolated init(
            accentColor: Color,
            colorScheme: ColorScheme,
            artworkAccentColor: Color?,
            artworkPalette: [NSColor],
            artworkAverageColor: NSColor?,
            artBackgroundIsUltraDark: Bool,
            spectrumArtworkColors: [NSColor],
            spectrumUsesDarkForeground: Bool,
            coverGradientDominant: NSColor? = nil
        ) {
            self.accentColor = accentColor
            self.colorScheme = colorScheme
            self.artworkAccentColor = artworkAccentColor
            self.artworkPalette = artworkPalette
            self.artworkAverageColor = artworkAverageColor
            self.artBackgroundIsUltraDark = artBackgroundIsUltraDark
            self.spectrumArtworkColors = spectrumArtworkColors
            self.spectrumUsesDarkForeground = spectrumUsesDarkForeground
            self.coverGradientDominant = coverGradientDominant
        }
    }

    public let track: TrackMetadata?
    public let playback: PlaybackState
    public let theme: ThemeTokens
    public let motionTokens: MotionTokens
    public let motionPolicy: MotionPolicy

    /// Full available window size for the detail column.
    public let windowSize: CGSize

    /// Content bounds for artwork/decoration (excludes lyrics + bottom bar).
    /// Coordinate space is local to the content container (origin at top-left).
    public let contentBounds: CGRect

    /// Scale factor for fullscreen responsive layout.
    /// Base size: 1470 x 923, scale = min(width/1470, height/923).
    /// For normal (non-fullscreen) mode, this is 1.0.
    public let fullscreenScale: CGFloat

    /// Whether lyrics column is visible (for artwork positioning decisions).
    /// When false, artwork should center itself; when true, artwork should leave room for lyrics.
    public let lyricsVisible: Bool

    /// UI layout semantics for the host surface.
    /// `fullscreenPlayer` means the fullscreen-player artwork/control layout,
    /// regardless of whether it lives in a system fullscreen space or inside the main window.
    public let presentationMode: PresentationMode

    /// Distinguishes system fullscreen space vs embedded-window fullscreen host.
    public let fullscreenHostMode: FullscreenHostMode

    public nonisolated init(
        track: TrackMetadata?,
        playback: PlaybackState,
        theme: ThemeTokens,
        motionTokens: MotionTokens,
        motionPolicy: MotionPolicy,
        windowSize: CGSize,
        contentBounds: CGRect,
        fullscreenScale: CGFloat,
        lyricsVisible: Bool,
        presentationMode: PresentationMode,
        fullscreenHostMode: FullscreenHostMode
    ) {
        self.track = track
        self.playback = playback
        self.theme = theme
        self.motionTokens = motionTokens
        self.motionPolicy = motionPolicy
        self.windowSize = windowSize
        self.contentBounds = contentBounds
        self.fullscreenScale = fullscreenScale
        self.lyricsVisible = lyricsVisible
        self.presentationMode = presentationMode
        self.fullscreenHostMode = fullscreenHostMode
    }

    var contentSize: CGSize {
        contentBounds.size
    }

    var usesFullscreenPlayerLayout: Bool {
        presentationMode == .fullscreenPlayer
    }
}

// MARK: - Fullscreen Fine-tuning Helpers
extension SkinContext {
    /// Returns a new SkinContext with adjusted content size for fullscreen scaling.
    /// Used by skins that need additional scale adjustments beyond the global fullscreenScale.
    func withContentSizeAdjustment(_ adjustment: CGFloat) -> SkinContext {
        SkinContext(
            track: track,
            playback: playback,
            theme: theme,
            motionTokens: motionTokens,
            motionPolicy: motionPolicy,
            windowSize: windowSize,
            contentBounds: CGRect(
                origin: contentBounds.origin,
                size: CGSize(
                    width: contentBounds.width * adjustment,
                    height: contentBounds.height * adjustment
                )
            ),
            fullscreenScale: fullscreenScale,
            lyricsVisible: lyricsVisible,
            presentationMode: presentationMode,
            fullscreenHostMode: fullscreenHostMode
        )
    }
}
