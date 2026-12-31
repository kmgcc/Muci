import MelismaKit
import MotionKit
import MuciTheme
import SwiftUI

struct SkinLyricsSlotKey: PreferenceKey {
    static var defaultValue: SkinComponentConfiguration?
    static func reduce(value: inout SkinComponentConfiguration?, nextValue: () -> SkinComponentConfiguration?) {
        value = value ?? nextValue()
    }
}

struct SkinLyricsSlot: View {
    let configuration: SkinComponentConfiguration
    @Environment(\.skinSceneSurface) private var surface
    @Environment(\.skinSceneLyricsRenderingEnabled) private var isVisible
    @Environment(\.skinSceneNodeHidden) private var nodeHidden
    @Environment(\.skinSceneIsActive) private var isActive
    @Environment(\.skinSceneFullscreenHost) private var fullscreenHost

    private var role: LyricsSurfaceRole { surface == .window ? .main : .fullscreen }

    /// The scene's lyrics slot has no transform of its own. In the system
    /// fullscreen window the masked plus-blend layer needs one, as the crisp
    /// fullscreen layer does; see FullscreenPlusBlendLayer.
    private var plusBlendRestingScaleY: CGFloat {
        guard fullscreenHost == .systemFullscreen, lyricBlend == .plusLighter else { return 1 }
        return FullscreenPlusBlendLayer.restingScaleY
    }

    private var lyricBlend: BlendMode {
        Self.resolvedBlend(declared: configuration.text("mixBlendMode"), role: role)
    }

    /// A scene's own mixBlendMode is authoritative and also supports the
    /// SwiftUI modes MelismaKit's configuration omits. Keep the resolved-config
    /// fallback for shorthand palettes and hosts. The scene renderer applies
    /// this at node level (after the frame, before `.position`): blending
    /// inside this slot leaves an extra single-child graphics layer around
    /// the filtered layer, so Core Animation has no backdrop to blend with.
    static func resolvedBlend(declared: String, role: LyricsSurfaceRole) -> BlendMode {
        if !declared.isEmpty, declared != "automatic" {
            return SkinNodeStyle.blendMode(declared)
        }
        let manager = NativeLyricsSurfaceManager.shared
        _ = manager.documentPublication.revision
        let blend = manager.configurationForConsumers(role: role).appearance.compositing.surfaceBlendMode
        return SkinNodeStyle.blendMode(blend.rawValue)
    }

    var body: some View {
        Group {
            if isActive { SkinNativeLyricsMount(role: role) }
            else { Color.clear }
        }
            // SkinLyricsEdgeFade's mask already bounds the surface; an extra
            // `.clipped()` here only added another clip layer. The blend is
            // applied by SkinSceneNodeV2View after the node frame is laid out.
            .modifier(SkinLyricsEdgeFade(configuration: configuration))
            .scaleEffect(x: 1, y: plusBlendRestingScaleY)
            // While a node transition is fading this slot out, keep the content
            // at full opacity and let the transition own the exit. Otherwise
            // the rendering gate blanks the surface before the fade can run.
            .opacity(nodeHidden || isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .preference(key: SkinLyricsSlotKey.self, value: configuration)
    }
}

/// A switched-in scene cross-fades over the outgoing one on MotionKit's `backgroundTransition`.
/// The animation rides on the transition, so nothing else in the host animates with it; a scene's
/// root `enter` adds its own entrance on top.
struct SkinSceneSwitchTransition: ViewModifier {
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let policy = motionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
        content.transition(policy.animation(for: motionTokens[.backgroundTransition]).map { AnyTransition.opacity.animation($0) } ?? .identity)
    }
}

/// The play queue over a skin scene, styled as a glass card by default.
/// Authors can pass `card: false` to omit the card backdrop, or customize
/// `cornerRadius`, `glass` (`clear`/`regular`/`normal`), `background` and `color`.
struct SkinSceneQueuePanel: View {
    var configuration = SkinComponentConfiguration()
    @Environment(\.skinScenePresentation) private var presentation
    @Environment(\.skinNativeControls) private var native
    @Environment(\.skinResolvedFullscreenGlass) private var resolvedGlass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(UIStateViewModel.self) private var uiState
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        if uiState.isWindowPlaybackQueueVisible {
            let style = presentation.controlForeground
            let resolvedGlassStyle = native?.presentation.resolvedOverlayGlassStyle
            let effectiveColorScheme = resolvedGlassStyle?.colorScheme ?? colorScheme
            let foreground = style == .chrome ? nil : FullscreenMiniPlayerForegroundStrategy.resolveOverlaySurface(
                palette: themeStore.semanticPalette, localArtworkPolarity: nil,
                controlForeground: style, colorScheme: effectiveColorScheme
            )
            if style == .artworkAdaptive, let foreground {
                RegionalForeground(fallback: foreground) { profile in
                    queue(profile, resolvedGlassStyle: resolvedGlassStyle, fallbackColorScheme: effectiveColorScheme)
                }
            } else {
                queue(foreground, resolvedGlassStyle: resolvedGlassStyle, fallbackColorScheme: effectiveColorScheme)
            }
        }
    }

    @ViewBuilder
    private func queue(
        _ profile: FullscreenOverlayForegroundProfile?,
        resolvedGlassStyle: FullscreenControlsGlassStyle?,
        fallbackColorScheme: ColorScheme
    ) -> some View {
        let showsCard = configuration.boolean("card", fallback: configuration.boolean("showsBackground", fallback: true))
        let cornerRadius = configuration.number("cornerRadius", fallback: 22)
        let customBackground = configuration.values["background"] != nil ? configuration.color("background", fallback: .clear) : nil
        let effectiveColorScheme = profile?.colorScheme ?? fallbackColorScheme
        let materialStyle: LiquidGlassPillMaterialStyle = {
            switch configuration.text("glass") {
            case "clear": .clear
            case "normal": .normal
            case "regular": .regular
            default: resolvedGlassStyle?.materialStyle ?? resolvedGlass.overlays
            }
        }()
        let base = WindowPlaybackQueuePanelView(foreground: profile)
            .environment(\.colorScheme, effectiveColorScheme)
            .background { SkinScrollYieldRegion() }

        if let customBackground {
            base
                .background(customBackground, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else if showsCard {
            base
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .liquidGlassRect(
                    cornerRadius: cornerRadius,
                    colorScheme: effectiveColorScheme,
                    accentColor: resolvedGlassStyle?.accentColor ?? themeStore.accentColor,
                    prominence: .prominent,
                    materialStyle: materialStyle,
                    isFloating: true
                )
        } else {
            base
        }
    }
}

/// Authors own content; the host owns the single native surface and recovery affordances.
struct SkinSceneHost: View {
    let skin: any NowPlayingSkin
    let scene: SkinScene
    let context: SkinContext
    let session: SkinSession
    let viewport: SkinViewport
    var lyricsVisible = true
    var onExit: (() -> Void)?
    var onToggleLyrics: (() -> Void)?
    let onRestore: () -> Void

    @Environment(SkinManager.self) private var skinManager
    @Environment(AppSettings.self) private var settings
    @Environment(UIStateViewModel.self) private var uiState
    @Environment(\.motionArtworkFullscreenCoordinator) private var motionFullscreen
    @AppStorage(AppSettings.motionArtworkEnabledDefaultsKey) private var motionArtworkEnabled = true
    /// The render quality setting the lyrics share; it sets the scene's offscreen resolution.
    @AppStorage("amllLyricsRenderQuality") private var renderQuality: String = "medium"
    @ObservedObject private var fullscreen = FullscreenWindowManager.shared
    @State private var lyricsConfiguration: SkinComponentConfiguration?
    @State private var reloadError: String?
    @State private var sceneDrawsQueue = false

    private var role: LyricsSurfaceRole { viewport.surface == .window ? .main : .fullscreen }
    private var isActive: Bool {
        viewport.surface == .fullscreen || fullscreen.presentationMode == .none
    }
    /// The cover video's backdrop hides the whole scene. It stays mounted, so
    /// it resumes in place when the exit begins, but its clocks, renderers and
    /// lyrics pause meanwhile.
    private var isCoveredByMotionArtwork: Bool {
        viewport.surface == .fullscreen && motionFullscreen?.coversSkin == true
    }
    private var sceneRuns: Bool { isActive && !isCoveredByMotionArtwork }
    private var nativeLyricsVisible: Bool {
        lyricsConfiguration != nil && lyricsVisible && sceneRuns && !uiState.isWindowPlaybackQueueVisible
            && (viewport.surface != .window || uiState.skinSceneLyricsVisible)
    }

    var body: some View {
        let snapshot = SkinSceneSnapshot(context: context)
        let parameters = skinManager.catalog.parameters.values(
            skinID: skin.id, surface: viewport.surface, definitions: skin.parameterDefinitions
        )
        let components = SkinComponents(catalog: skinManager.catalog.components, snapshot: snapshot, parameters: parameters)
        SkinSceneControlHost(
            surface: viewport.surface, lyricsVisible: viewport.surface == .fullscreen ? lyricsVisible : uiState.skinSceneLyricsVisible,
            onExit: exit, onRestore: onRestore, onReload: reload,
            onToggleLyrics: toggleLyrics, controlForeground: skin.descriptor.presentation.controlForeground,
            panelPlacement: skin.descriptor.presentation.panelPlacement,
            trackDetailPresentation: skin.descriptor.presentation.trackDetail,
            scrollVolume: skin.descriptor.presentation.scrollVolume
        ) {
          ZStack(alignment: .topLeading) {
            if isActive {
                scene.makeContent(snapshot: snapshot, viewport: viewport, components: components)
                    .transformEnvironment(\.skinSceneActions) { actions in
                        actions.setParameter = { id, value in
                            guard let definition = skin.parameterDefinitions.first(where: { $0.id == id }) else { return }
                            skinManager.catalog.parameters.set(skinID: skin.id, surface: viewport.surface, definition: definition, value: value)
                        }
                    }
                    .environment(\.skinRenderScale, AppSettings.LyricsRenderQuality(rawValue: renderQuality)?.renderScale ?? 0.75)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .id(skin.id)
                    .onPreferenceChange(SkinSceneControlsKey.self) { sceneDrawsQueue = $0.contains(.queue) }
            } else {
                Color.clear
                    .frame(width: viewport.size.width, height: viewport.size.height)
            }

            SkinSceneNativeLyricsLifecycle(
                role: role, configuration: lyricsConfiguration,
                isVisible: nativeLyricsVisible
            )

            ZStack(alignment: .trailing) {
                if uiState.isWindowPlaybackQueueVisible && isActive && !sceneDrawsQueue {
                    let cardWidth = min(max(280, viewport.size.width - 48), 380)
                    let cardHeight = min(max(300, viewport.size.height - 140), 540)
                    SkinSceneQueuePanel()
                        .frame(width: cardWidth, height: cardHeight)
                        .padding(.trailing, 20)
                        .skinControlRegion()
                        .transition(.opacity.combined(with: .offset(x: 16)))
                }
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .trailing)
            .motionAnimation(.navigation, value: uiState.isWindowPlaybackQueueVisible)
          }
          .motionArtworkCovered(isCoveredByMotionArtwork)
          // Inside the control host, so the items reach its sheets and the scene's actions.
          .contentShape(Rectangle())
          .contextMenuWithVisibleIcons {
              SkinMotionArtworkMenuItem(action: videoFullscreenAction)
              SkinSceneNowPlayingMenuItems()
              if viewport.surface == .fullscreen {
                  Divider()
                  SkinSceneQuickAppearanceMenuItem()
              }
              if SkinRegistry.customizationEnabled {
                  Divider()
                  Button("刷新皮肤", action: reload)
                  Button("恢复默认皮肤", action: onRestore)
              }
          }
          // Menus the scene draws itself (`menu.player`, the background's) offer it too.
          .transformEnvironment(\.skinSceneActions) { $0.viewMotionArtwork = videoFullscreenAction }
        }
        .modifier(SkinSceneBackdropRoot(snapshot: snapshot, size: viewport.size))
        .environment(\.skinSceneSurface, viewport.surface)
        .environment(\.skinScenePresentation, skin.descriptor.presentation)
        .environment(\.skinSceneFullscreenHost, viewport.fullscreenHost)
        .environment(\.skinSceneLyricsRenderingEnabled, nativeLyricsVisible)
        .environment(\.skinSceneLyricsVisible, lyricsVisible && (viewport.surface == .fullscreen || uiState.skinSceneLyricsVisible))
        .environment(\.skinSceneIsActive, sceneRuns)
        .environment(\.skinSceneSession, session)
        .environment(\.skinSceneHost, SkinSceneAppHost())
        .environment(\.skinPlaybackControlsAutoHideSeconds, viewport.surface == .fullscreen
            && skin.supportsFullscreenPlaybackControlsAutoHide
            ? settings.fullscreen.playbackControlsAutoHideSeconds(for: skin.id) : nil)
        .environment(\.skinResolvedFullscreenGlass, skin.resolvedFullscreenGlass)
        .environment(\.skinPackageResources, resourceDirectory)
        .environment(\.skinPackageFonts, (skin as? PackagedSkin)?.manifest.fonts ?? [])
        .onPreferenceChange(SkinLyricsSlotKey.self) { configuration in
            lyricsConfiguration = configuration
        }
        .alert("皮肤包", isPresented: Binding(get: { reloadError != nil }, set: { if !$0 { reloadError = nil } })) {
            Button("好", role: .cancel) { reloadError = nil }
        } message: { Text(reloadError ?? "") }

    }

    private var videoFullscreenAction: (() -> Void)? {
        guard viewport.surface == .fullscreen,
              let motionFullscreen,
              !motionFullscreen.isActive,
              motionFullscreen.canEnter(
                for: context.track?.preferredMotionArtwork,
                motionArtworkEnabled: motionArtworkEnabled,
                motionPolicy: context.motionPolicy
              ) else {
            return nil
        }
        let resource = context.track?.preferredMotionArtwork
        let poster = context.track?.artworkImage
        let policy = context.motionPolicy
        let tokens = context.motionTokens
        let enabled = motionArtworkEnabled
        return { [weak coordinator = motionFullscreen] in
            coordinator?.enter(
                resource: resource,
                fallbackPoster: poster,
                motionArtworkEnabled: enabled,
                motionPolicy: policy,
                motionTokens: tokens
            )
        }
    }

    private var resourceDirectory: URL? {
        (skin as? PackagedSkin)?.origin.resourceRoot
    }

    private func reload() {
        do { try skinManager.catalog.reload(skin.id) }
        catch { reloadError = error.localizedDescription }
    }

    private func toggleLyrics() {
        if let onToggleLyrics { onToggleLyrics() }
        else { uiState.skinSceneLyricsVisible.toggle() }
    }

    private func exit() {
        if let onExit { onExit(); return }
        switch fullscreen.presentationMode {
        case .systemFullscreenSpace: fullscreen.closeFullscreenWindow()
        case .embeddedInWindow: fullscreen.closeFullscreenPlayerInWindow()
        case .none: break
        }
    }
}

private struct SkinSceneQuickAppearanceMenuItem: View {
    @Environment(\.skinSceneActions) private var actions
    var body: some View {
        Button(action: actions.openQuickPanel) {
            Label("快速外观", systemImage: "slider.horizontal.3")
        }
    }
}
