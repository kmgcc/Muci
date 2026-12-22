import SwiftUI

enum SkinSurface: String, Codable, Hashable {
    case window
    case fullscreen
}

/// The host consumes behavior, never the identity of a particular built-in skin.
nonisolated struct SkinPresentationPolicy: Codable, Sendable {
    enum WindowBackgroundPlacement: String, Codable, Sendable { case content, parent }
    enum BackgroundOwner: String, Codable, Sendable { case host, skin }
    enum BackgroundDimming: String, Codable, Sendable { case host, renderer }
    enum ArtworkLayout: String, Codable, Sendable { case foreground, backdrop }
    enum LyricsBackdrop: String, Codable, Sendable { case standard, coverBlur, mesh }
    enum ControlForeground: String, Codable, Sendable { case chrome, artworkAdaptive, fixedLight, artistic }
    enum ArtBackgroundResourceProfile: String, Codable, Sendable { case standard, foreground }
    /// Where a scene skin's Quick Panel opens.
    enum PanelPlacement: String, Codable, Sendable { case center, leading, trailing }
    /// Who draws the track detail: the host's glass card, or the scene from `host.detail`.
    enum TrackDetailPresentation: String, Codable, Sendable { case host, scene }
    /// Controls over the cover video viewed on its own: the App's mini player, or none.
    enum MotionArtworkControls: String, Codable, Sendable { case host, hidden }

    var windowBackgroundPlacement: WindowBackgroundPlacement = .content
    var backgroundOwner: BackgroundOwner = .host
    var backgroundDimming: BackgroundDimming = .host
    var artworkLayout: ArtworkLayout = .foreground
    var lyricsBackdrop: LyricsBackdrop = .standard
    var controlForeground: ControlForeground = .chrome
    var movesArtworkWithControls: Bool = true
    var artBackgroundResourceProfile: ArtBackgroundResourceProfile = .standard
    var panelPlacement: PanelPlacement = .center
    /// The scroll wheel sets the volume anywhere over the scene that has nothing else to scroll.
    var scrollVolume: Bool = false
    var trackDetail: TrackDetailPresentation = .host
    var motionArtworkControls: MotionArtworkControls = .host
}

struct SkinAudioDefaults: Codable {
    var window: AudioVisualizationPlacement = .miniPlayerSpectrum
    var fullscreen: AudioVisualizationPlacement = .off
    var supportsEmbeddedVisualizer: Bool = true
    var supportsMiniPlayerVisualization: Bool = true
    var hasLedMeter: Bool = true
}

struct SkinArtworkDefaults: Codable {
    var scale: Double = 1.1
    var maximumScale: Double = 1.6
}

/// Historic keys and generated values remain separate from current capabilities.
struct SkinLegacySettings: Codable {
    let visualizerNamespace: String
    var previousFullscreenVisualization: AudioVisualizationPlacement = .skinLED
    var defaultsMiniPlayerSpectrumOn: Bool = true
    var visualizerActivationKind: AudioVisualizationKind?
    var entryBooleanKey: String?

    func visualizerKey(scope: AudioVisualizationScope) -> String {
        let suffix = scope == .fullscreen ? ".fullscreen.visualizerMode" : ".visualizerMode"
        return visualizerNamespace + suffix
    }
}

struct SkinDescriptor: Codable, Identifiable {
    let id: String
    let name: String
    let detail: String
    let systemImage: String
    var surfaces: Set<SkinSurface> = [.window, .fullscreen]
    var presentation = SkinPresentationPolicy()
    var audio = SkinAudioDefaults()
    var artwork = SkinArtworkDefaults()
    var fullscreenTypography: FullscreenLyricsTypography = .defaultValue
    var fullscreenDimming: Double = AppSettings.FullscreenDefaults.dimmingIntensity
    var fullscreenOrder: Int = 500
    /// Window Now Playing only: optical adjustment in points at a 1000 pt content
    /// height, positive moves the skin's artwork down. Fullscreen ignores it.
    var windowContentBias: CGFloat = 0
    /// Fullscreen host integration declared by a package author. Nil for built-in
    /// renderers and for packages that predate the declaration; runtime resolution
    /// stays conservative for those.
    var capabilities: SkinFullscreenCapabilities?
    var legacy: SkinLegacySettings?

    func withIdentity(id: String, name: String) -> Self {
        Self(id: id, name: name, detail: detail, systemImage: systemImage,
             surfaces: surfaces, presentation: presentation, audio: audio,
             artwork: artwork, fullscreenTypography: fullscreenTypography,
             fullscreenDimming: fullscreenDimming, fullscreenOrder: fullscreenOrder,
             windowContentBias: windowContentBias, capabilities: capabilities, legacy: legacy)
    }

    static var coverTypography: FullscreenLyricsTypography {
        FullscreenLyricsTypography(
            mainFontNameZh: LyricsFontDefaults.skinChinese,
            mainFontNameEn: LyricsFontDefaults.skinEnglish,
            translationFontName: LyricsFontDefaults.skinTranslation,
            mainFontWeight: 600,
            translationFontWeight: 600,
            mainFontSize: 46,
            translationFontSize: 19
        )
    }

    static var backdropTypography: FullscreenLyricsTypography {
        var typography = FullscreenLyricsTypography.defaultValue
        typography.mainFontWeight = 100
        typography.translationFontWeight = 100
        typography.mainFontSize = 45
        typography.translationFontSize = 22
        return typography
    }
}
