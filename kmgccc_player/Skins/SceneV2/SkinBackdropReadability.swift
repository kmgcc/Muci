import MuciColor
import MuciSkins
import MuciTheme
import SwiftUI

/// One coordinate space and source for the whole scene, including host overlays
/// outside the package renderer. Maps are requested lazily by visible readers.
struct SkinSceneBackdropRoot: ViewModifier {
    let snapshot: SkinSceneSnapshot
    let size: CGSize
    @State private var layers: [BackdropLayer] = []
    @State private var cache = ArtworkReadabilityCache()

    func body(content: Content) -> some View {
        let artwork = snapshot.track.map { track in
            ArtworkReadabilityCache.Artwork(
                key: "\(track.id)-\(track.artworkChecksum)-\(track.artworkImage != nil)-\(track.artworkData != nil)",
                image: track.artworkImage, data: track.artworkData
            )
        }
        let backdrop = RegionalBackdrop(
            viewport: CGRect(origin: .zero, size: size), checksum: snapshot.track?.artworkChecksum ?? 0,
            layers: layers, artwork: artwork, cache: cache
        )
        content
            .environment(\.regionalBackdrop, backdrop)
            .environment(\.publishesSkinBackdrop, true)
            .environment(\.publishesArtworkBounds, true)
            .onPreferenceChange(BackdropLayersKey.self) { layers = $0 }
            .coordinateSpace(.named(RegionalBackdrop.space))
    }
}

extension EnvironmentValues {
    @Entry var publishesSkinBackdrop = false
}

extension SkinNativeControlsContext {
    func using(_ profile: FullscreenMiniPlayerForegroundProfile) -> Self {
        var adapted = presentation
        adapted.glassStyle = presentation.glassStyle.withScheme(profile.complementaryGlassColorScheme)
        adapted.miniPlayerForegroundProfile = profile
        adapted.usesAdaptiveVolumeForeground = true
        return Self(presentation: adapted, actions: actions, controls: controls)
    }
}

/// Keep the package API independent of how a background obtains its pixels.
struct SkinAdaptiveBackdropProbe: ViewModifier {
    @Binding var reading: SkinBackdropReading?
    @Environment(\.skinNativeControls) private var native
    @EnvironmentObject private var theme: ThemeStore

    func body(content: Content) -> some View {
        let palette = theme.semanticPalette
        let candidates = FullscreenMiniPlayerForegroundProfile.candidates(palette)
        let fallback = palette.analysis.usesDarkForeground ? candidates.dark : candidates.light
        RegionalForeground(fallback: fallback) { profile in
            let ink = SkinBackdropReading(usesDarkForeground: profile.isDarkForeground,
                                          primaryColor: profile.primary, secondaryColor: profile.secondary)
            content
                .environment(\.skinBackdropReading, ink)
                .environment(\.skinNativeControls, native?.using(profile))
                .environment(\.colorScheme, profile.complementaryGlassColorScheme)
                .onChange(of: ink, initial: true) { _, value in
                    if reading != value { reading = value }
                }
        }
    }
}
