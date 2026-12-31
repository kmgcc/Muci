import Foundation
import MuciModels

extension SkinPackageManifest {
    private enum CodingKeys: String, CodingKey { case formatVersion, hostAPIVersion, version, descriptor, nativePreset, scene, scenes, parameters, requires, uses, fonts, lets = "let", styles, author, sidebar, preview }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try keys.decode(Int.self, forKey: .formatVersion)
        hostAPIVersion = try keys.decode(Int.self, forKey: .hostAPIVersion)
        guard formatVersion == 2, hostAPIVersion == 2 else { throw SkinPackageError.unsupportedVersion }
        version = try keys.decodeIfPresent(String.self, forKey: .version) ?? "1.0.0"
        descriptor = try keys.decode(SkinDescriptor.self, forKey: .descriptor)
        nativePreset = try keys.decodeIfPresent(String.self, forKey: .nativePreset)
        scene = nil
        if let path = try? keys.decode(String.self, forKey: .scene) { scenePath = path }
        else { sceneV2 = try keys.decodeIfPresent(SkinSceneV2Document.self, forKey: .scene) }
        scenes = try keys.decodeIfPresent([String: SkinSceneV2Document].self, forKey: .scenes) ?? [:]
        parameters = try keys.decodeIfPresent([SkinParameterDefinition].self, forKey: .parameters) ?? []
        requires = try keys.decodeIfPresent([String].self, forKey: .requires) ?? []
        uses = try keys.decodeIfPresent([String].self, forKey: .uses) ?? []
        fonts = try keys.decodeIfPresent([String].self, forKey: .fonts) ?? []
        lets = try keys.decodeIfPresent([String: String].self, forKey: .lets) ?? [:]
        styles = try keys.decodeIfPresent([String: SkinParameterValue].self, forKey: .styles) ?? [:]
        author = try keys.decodeIfPresent(String.self, forKey: .author)
        sidebar = try keys.decodeIfPresent(SkinCardSidebar.self, forKey: .sidebar)
        preview = try keys.decodeIfPresent(SkinPackagePreview.self, forKey: .preview)
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(formatVersion, forKey: .formatVersion)
        try keys.encode(hostAPIVersion, forKey: .hostAPIVersion)
        try keys.encode(version, forKey: .version)
        try keys.encode(descriptor, forKey: .descriptor)
        try keys.encodeIfPresent(nativePreset, forKey: .nativePreset)
        if let scenePath { try keys.encode(scenePath, forKey: .scene) }
        else { try keys.encodeIfPresent(sceneV2 ?? scene?.v2Document, forKey: .scene) }
        if !scenes.isEmpty { try keys.encode(scenes, forKey: .scenes) }
        if !parameters.isEmpty { try keys.encode(parameters, forKey: .parameters) }
        if !requires.isEmpty { try keys.encode(requires, forKey: .requires) }
        if !uses.isEmpty { try keys.encode(uses, forKey: .uses) }
        if !fonts.isEmpty { try keys.encode(fonts, forKey: .fonts) }
        if !lets.isEmpty { try keys.encode(lets, forKey: .lets) }
        if !styles.isEmpty { try keys.encode(styles, forKey: .styles) }
        try keys.encodeIfPresent(author, forKey: .author)
        try keys.encodeIfPresent(sidebar, forKey: .sidebar)
        try keys.encodeIfPresent(preview, forKey: .preview)
    }
}

extension SkinDescriptor {
    private enum CodingKeys: String, CodingKey {
        case id, name, detail, systemImage, surfaces, presentation, audio, artwork
        case fullscreenTypography, fullscreenDimming, fullscreenOrder, windowContentBias, capabilities, legacy
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decode(String.self, forKey: .id)
        name = try keys.decode(String.self, forKey: .name)
        detail = try keys.decodeIfPresent(String.self, forKey: .detail) ?? ""
        systemImage = try keys.decodeIfPresent(String.self, forKey: .systemImage) ?? "paintpalette"
        surfaces = try keys.decodeIfPresent(Set<SkinSurface>.self, forKey: .surfaces) ?? [.window, .fullscreen]
        presentation = try keys.decodeIfPresent(SkinPresentationPolicy.self, forKey: .presentation) ?? .init()
        audio = try keys.decodeIfPresent(SkinAudioDefaults.self, forKey: .audio) ?? .init()
        artwork = try keys.decodeIfPresent(SkinArtworkDefaults.self, forKey: .artwork) ?? .init()
        fullscreenTypography = try keys.decodeIfPresent(FullscreenLyricsTypography.self, forKey: .fullscreenTypography) ?? .defaultValue
        fullscreenDimming = try keys.decodeIfPresent(Double.self, forKey: .fullscreenDimming) ?? AppSettings.FullscreenDefaults.dimmingIntensity
        fullscreenOrder = try keys.decodeIfPresent(Int.self, forKey: .fullscreenOrder) ?? 500
        windowContentBias = try keys.decodeIfPresent(CGFloat.self, forKey: .windowContentBias) ?? 0
        capabilities = try keys.decodeIfPresent(SkinFullscreenCapabilities.self, forKey: .capabilities)
        legacy = try keys.decodeIfPresent(SkinLegacySettings.self, forKey: .legacy)
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(id, forKey: .id)
        try keys.encode(name, forKey: .name)
        try keys.encode(detail, forKey: .detail)
        try keys.encode(systemImage, forKey: .systemImage)
        try keys.encode(surfaces, forKey: .surfaces)
        try keys.encode(presentation, forKey: .presentation)
        try keys.encode(audio, forKey: .audio)
        try keys.encode(artwork, forKey: .artwork)
        try keys.encode(fullscreenTypography, forKey: .fullscreenTypography)
        try keys.encode(fullscreenDimming, forKey: .fullscreenDimming)
        try keys.encode(fullscreenOrder, forKey: .fullscreenOrder)
        try keys.encode(windowContentBias, forKey: .windowContentBias)
        try keys.encodeIfPresent(capabilities, forKey: .capabilities)
        try keys.encodeIfPresent(legacy, forKey: .legacy)
    }
}

// Partial author overrides inherit current defaults for omitted fields.
extension SkinPresentationPolicy {
    private nonisolated enum CodingKeys: String, CodingKey { case windowBackgroundPlacement, backgroundOwner, backgroundDimming, artworkLayout, lyricsBackdrop, controlForeground, movesArtworkWithControls, artBackgroundResourceProfile, panelPlacement, scrollVolume, trackDetail, motionArtworkControls }

    public nonisolated init(from decoder: any Decoder) throws {
        self.init()
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        windowBackgroundPlacement = try keys.decodeIfPresent(WindowBackgroundPlacement.self, forKey: .windowBackgroundPlacement) ?? windowBackgroundPlacement
        backgroundOwner = try keys.decodeIfPresent(BackgroundOwner.self, forKey: .backgroundOwner) ?? backgroundOwner
        backgroundDimming = try keys.decodeIfPresent(BackgroundDimming.self, forKey: .backgroundDimming) ?? backgroundDimming
        artworkLayout = try keys.decodeIfPresent(ArtworkLayout.self, forKey: .artworkLayout) ?? artworkLayout
        lyricsBackdrop = try keys.decodeIfPresent(LyricsBackdrop.self, forKey: .lyricsBackdrop) ?? lyricsBackdrop
        controlForeground = try keys.decodeIfPresent(ControlForeground.self, forKey: .controlForeground) ?? controlForeground
        movesArtworkWithControls = try keys.decodeIfPresent(Bool.self, forKey: .movesArtworkWithControls) ?? movesArtworkWithControls
        artBackgroundResourceProfile = try keys.decodeIfPresent(ArtBackgroundResourceProfile.self, forKey: .artBackgroundResourceProfile) ?? artBackgroundResourceProfile
        panelPlacement = try keys.decodeIfPresent(PanelPlacement.self, forKey: .panelPlacement) ?? panelPlacement
        scrollVolume = try keys.decodeIfPresent(Bool.self, forKey: .scrollVolume) ?? scrollVolume
        trackDetail = try keys.decodeIfPresent(TrackDetailPresentation.self, forKey: .trackDetail) ?? trackDetail
        motionArtworkControls = try keys.decodeIfPresent(MotionArtworkControls.self, forKey: .motionArtworkControls) ?? motionArtworkControls
    }

    public nonisolated func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(windowBackgroundPlacement, forKey: .windowBackgroundPlacement)
        try keys.encode(backgroundOwner, forKey: .backgroundOwner)
        try keys.encode(backgroundDimming, forKey: .backgroundDimming)
        try keys.encode(artworkLayout, forKey: .artworkLayout)
        try keys.encode(lyricsBackdrop, forKey: .lyricsBackdrop)
        try keys.encode(controlForeground, forKey: .controlForeground)
        try keys.encode(movesArtworkWithControls, forKey: .movesArtworkWithControls)
        try keys.encode(artBackgroundResourceProfile, forKey: .artBackgroundResourceProfile)
        try keys.encode(panelPlacement, forKey: .panelPlacement)
        try keys.encode(scrollVolume, forKey: .scrollVolume)
        try keys.encode(trackDetail, forKey: .trackDetail)
        try keys.encode(motionArtworkControls, forKey: .motionArtworkControls)
    }
}

// Partial author overrides inherit current defaults for omitted fields.
extension SkinAudioDefaults {
    private enum CodingKeys: String, CodingKey { case window, fullscreen, supportsEmbeddedVisualizer, supportsMiniPlayerVisualization, hasLedMeter }

    public init(from decoder: any Decoder) throws {
        self.init()
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        window = try keys.decodeIfPresent(AudioVisualizationPlacement.self, forKey: .window) ?? window
        fullscreen = try keys.decodeIfPresent(AudioVisualizationPlacement.self, forKey: .fullscreen) ?? fullscreen
        supportsEmbeddedVisualizer = try keys.decodeIfPresent(Bool.self, forKey: .supportsEmbeddedVisualizer) ?? supportsEmbeddedVisualizer
        supportsMiniPlayerVisualization = try keys.decodeIfPresent(Bool.self, forKey: .supportsMiniPlayerVisualization) ?? supportsMiniPlayerVisualization
        hasLedMeter = try keys.decodeIfPresent(Bool.self, forKey: .hasLedMeter) ?? hasLedMeter
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(window, forKey: .window)
        try keys.encode(fullscreen, forKey: .fullscreen)
        try keys.encode(supportsEmbeddedVisualizer, forKey: .supportsEmbeddedVisualizer)
        try keys.encode(supportsMiniPlayerVisualization, forKey: .supportsMiniPlayerVisualization)
        try keys.encode(hasLedMeter, forKey: .hasLedMeter)
    }
}

// Partial author overrides inherit current defaults for omitted fields.
extension SkinArtworkDefaults {
    private enum CodingKeys: String, CodingKey { case scale, maximumScale }

    public init(from decoder: any Decoder) throws {
        self.init()
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        scale = try keys.decodeIfPresent(Double.self, forKey: .scale) ?? scale
        maximumScale = try keys.decodeIfPresent(Double.self, forKey: .maximumScale) ?? maximumScale
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(scale, forKey: .scale)
        try keys.encode(maximumScale, forKey: .maximumScale)
    }
}
