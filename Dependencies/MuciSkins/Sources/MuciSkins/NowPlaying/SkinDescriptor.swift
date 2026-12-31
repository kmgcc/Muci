import MuciModels
import SwiftUI

public enum SkinSurface: String, Codable, Hashable {
    case window
    case fullscreen
}

/// The host consumes behavior, never the identity of a particular built-in skin.
public nonisolated struct SkinPresentationPolicy: Codable, Sendable {
    public enum WindowBackgroundPlacement: String, Codable, Sendable { case content, parent }
    public enum BackgroundOwner: String, Codable, Sendable { case host, skin }
    public enum BackgroundDimming: String, Codable, Sendable { case host, renderer }
    public enum ArtworkLayout: String, Codable, Sendable { case foreground, backdrop }
    public enum LyricsBackdrop: String, Codable, Sendable { case standard, coverBlur, mesh }
    public enum ControlForeground: String, Codable, Sendable { case chrome, artworkAdaptive, fixedLight, artistic }
    public enum ArtBackgroundResourceProfile: String, Codable, Sendable { case standard, foreground }
    /// Where a scene skin's Quick Panel opens.
    public enum PanelPlacement: String, Codable, Sendable { case center, leading, trailing }
    /// Who draws the track detail: the host's glass card, or the scene from `host.detail`.
    public enum TrackDetailPresentation: String, Codable, Sendable { case host, scene }
    /// Controls over the cover video viewed on its own: the App's mini player, or none.
    public enum MotionArtworkControls: String, Codable, Sendable { case host, hidden }

    public var windowBackgroundPlacement: WindowBackgroundPlacement = .content
    public var backgroundOwner: BackgroundOwner = .host
    public var backgroundDimming: BackgroundDimming = .host
    public var artworkLayout: ArtworkLayout = .foreground
    public var lyricsBackdrop: LyricsBackdrop = .standard
    public var controlForeground: ControlForeground = .chrome
    public var movesArtworkWithControls: Bool = true
    public var artBackgroundResourceProfile: ArtBackgroundResourceProfile = .standard
    public var panelPlacement: PanelPlacement = .center
    /// The scroll wheel sets the volume anywhere over the scene that has nothing else to scroll.
    public var scrollVolume: Bool = false
    public var trackDetail: TrackDetailPresentation = .host
    public var motionArtworkControls: MotionArtworkControls = .host
}

public struct SkinAudioDefaults: Codable {
    var window: AudioVisualizationPlacement = .miniPlayerSpectrum
    var fullscreen: AudioVisualizationPlacement = .off
    var supportsEmbeddedVisualizer: Bool = true
    var supportsMiniPlayerVisualization: Bool = true
    public var hasLedMeter: Bool = true
}

public struct SkinArtworkDefaults: Codable {
    public var scale: Double = 1.1
    public var maximumScale: Double = 1.6
}

/// Historic keys and generated values remain separate from current capabilities.
public struct SkinLegacySettings: Codable {
    let visualizerNamespace: String
    var previousFullscreenVisualization: AudioVisualizationPlacement = .skinLED
    var defaultsMiniPlayerSpectrumOn: Bool = true
    var visualizerActivationKind: AudioVisualizationKind?
    public var entryBooleanKey: String?

    public func visualizerKey(scope: AudioVisualizationScope) -> String {
        let suffix = scope == .fullscreen ? ".fullscreen.visualizerMode" : ".visualizerMode"
        return visualizerNamespace + suffix
    }
}

public struct SkinDescriptor: Codable, Identifiable {
    public let id: String
    public let name: String
    let detail: String
    let systemImage: String
    public var surfaces: Set<SkinSurface> = [.window, .fullscreen]
    public var presentation = SkinPresentationPolicy()
    public var audio = SkinAudioDefaults()
    public var artwork = SkinArtworkDefaults()
    public var fullscreenTypography: FullscreenLyricsTypography = .defaultValue
    public var fullscreenDimming: Double = AppSettings.FullscreenDefaults.dimmingIntensity
    var fullscreenOrder: Int = 500
    /// Window Now Playing only: optical adjustment in points at a 1000 pt content
    /// height, positive moves the skin's artwork down. Fullscreen ignores it.
    var windowContentBias: CGFloat = 0
    /// Fullscreen host integration declared by a package author. Nil for built-in
    /// renderers and for packages that predate the declaration; runtime resolution
    /// stays conservative for those.
    var capabilities: SkinFullscreenCapabilities?
    public var legacy: SkinLegacySettings?

    public nonisolated init(
        id: String,
        name: String,
        detail: String,
        systemImage: String,
        surfaces: Set<SkinSurface> = [.window, .fullscreen],
        presentation: SkinPresentationPolicy = SkinPresentationPolicy(),
        audio: SkinAudioDefaults = SkinAudioDefaults(),
        artwork: SkinArtworkDefaults = SkinArtworkDefaults(),
        fullscreenTypography: FullscreenLyricsTypography = .defaultValue,
        fullscreenDimming: Double = AppSettings.FullscreenDefaults.dimmingIntensity,
        fullscreenOrder: Int = 500,
        windowContentBias: CGFloat = 0,
        capabilities: SkinFullscreenCapabilities? = nil,
        legacy: SkinLegacySettings? = nil
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.systemImage = systemImage
        self.surfaces = surfaces
        self.presentation = presentation
        self.audio = audio
        self.artwork = artwork
        self.fullscreenTypography = fullscreenTypography
        self.fullscreenDimming = fullscreenDimming
        self.fullscreenOrder = fullscreenOrder
        self.windowContentBias = windowContentBias
        self.capabilities = capabilities
        self.legacy = legacy
    }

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
