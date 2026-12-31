import MotionKit
import MuciInterface
import MuciPlayer
import MuciSkins
import SwiftUI

struct SkinNativeControlsContext {
    let presentation: FullscreenBottomBarPresentation
    let actions: FullscreenBottomBarActions
    let controls: FullscreenBottomControlsCoordinator
}

private struct SkinNativeControlsKey: EnvironmentKey {
    static let defaultValue: SkinNativeControlsContext? = nil
}

extension EnvironmentValues {
    /// Also gives the skins' own lyrics buttons what they show.
    var skinNativeControls: SkinNativeControlsContext? {
        get { self[SkinNativeControlsKey.self] }
        set {
            self[SkinNativeControlsKey.self] = newValue
            skinLyricsButton = newValue.map {
                SkinLyricsButton(
                    isShowingLyrics: $0.presentation.isShowingLyrics,
                    isMotionArtworkFullscreenActive: $0.presentation.isMotionArtworkFullscreenActive,
                    exitMotionArtworkFullscreen: $0.actions.exitMotionArtworkFullscreen
                )
            }
        }
    }
}

/// The centre capsule is deliberately not registered separately. The component measures
/// fonts and controls at the actual drawing size. `width` is the whole row's length at 1×
/// (the fullscreen host's length by default), and each part can be hidden.
struct SkinMiniPlayerComponent: View {
    let snapshot: SkinSceneSnapshot
    let configuration: SkinComponentConfiguration
    @Environment(\.skinNativeControls) private var native
    @Environment(\.skinSceneIsActive) private var isActive
    @Environment(\.skinBackdropReading) private var reading
    @Environment(\.skinPlaybackControlsAutoHideSeconds) private var autoHideSeconds
    @Environment(\.skinPlaybackControlsHasAutoHide) private var hasAutoHide
    @State private var capsuleControls = FullscreenBottomControlsCoordinator()

    private var sections: FullscreenMiniPlayerSections {
        var result = FullscreenMiniPlayerSections()
        if configuration.boolean("showsTrackInfo", fallback: true) { result.insert(.trackInfo) }
        if configuration.boolean("showsTransport", fallback: true) { result.insert(.transport) }
        if configuration.boolean("showsPlaybackMode", fallback: true) { result.insert(.playbackMode) }
        if configuration.boolean("showsProgress", fallback: true) { result.insert(.progress) }
        return result
    }

    var body: some View {
        if let autoHideSeconds, !hasAutoHide {
            SkinBehaviorComponent(kind: "autoHide",
                                  configuration: .init(values: ["delay": .number(autoHideSeconds)]),
                                  content: AnyView(capsules))
        } else {
            capsules
        }
    }

    private var capsules: some View {
        GeometryReader { proxy in
            if let native {
                let metrics = FullscreenBottomControlsGeometry.Configuration()
                let showsLeading = configuration.boolean("showsLeading", fallback: true)
                let showsVolume = configuration.boolean("showsVolume", fallback: true)
                let sections = self.sections
                let sides = (showsLeading ? metrics.leadingExpandedWidth + metrics.spacing : 0)
                    + (showsVolume ? metrics.volumeExpandedWidth + metrics.spacing : 0)
                let pillWidth = FullscreenMiniPlayerLayoutMetrics(scale: 1).containerWidth(for: sections)
                let hostWidth = FullscreenBottomControlsGeometry.make(isLeftActionsExpanded: false, isVolumeExpanded: false).fullGroupRect.width
                let stretches = sections.contains(.progress)
                // The widest the row gets: progress absorbs the side capsules' expansion,
                // otherwise the row hugs its content and grows with the capsules.
                // When the author asks for a width narrower than the 1× minimum, scale
                // the row down to fit that target width instead of clamping at ~1146 pt.
                let minUnscaledLength = pillWidth + sides
                let requestedWidth = configuration.values["width"] != nil ? max(120, configuration.number("width", fallback: hostWidth)) : nil
                let maximumLength = stretches ? max(minUnscaledLength, requestedWidth ?? hostWidth) : minUnscaledLength
                let targetWidth = requestedWidth.map { min(proxy.size.width, $0) } ?? proxy.size.width
                let scale = max(0.1, min(configuration.number("scale", fallback: 1), targetWidth / maximumLength,
                                         proxy.size.height / metrics.buttonSize))
                let leadingWidth = (capsuleControls.isLeftActionsExpanded ? metrics.leadingExpandedWidth : metrics.leadingCollapsedWidth) * scale
                let volumeWidth = (capsuleControls.isVolumeExpanded ? metrics.volumeExpandedWidth : metrics.volumeCollapsedWidth) * scale
                let rowWidth = stretches ? maximumLength * scale
                    : pillWidth * scale + (showsLeading ? leadingWidth + metrics.spacing * scale : 0)
                        + (showsVolume ? volumeWidth + metrics.spacing * scale : 0)
                let regions: [[CGRect]] = reading == nil ? [] : stableFrames(
                    bounds: proxy.frame(in: .named(RegionalBackdrop.space)), size: proxy.size,
                    scale: scale, pillWidth: pillWidth, maximumLength: maximumLength,
                    stretches: stretches, showsLeading: showsLeading, showsVolume: showsVolume
                )
                MiniPlayerCapsuleRowLayout(
                    leadingWidth: leadingWidth, volumeWidth: volumeWidth,
                    spacing: metrics.spacing * scale, height: metrics.buttonSize * scale,
                    showsLeading: showsLeading, showsVolume: showsVolume
                ) {
                    if showsLeading {
                        capsule(.leading, native: native, regions: regions) { _ in
                            SkinLeadingCapsule(
                                configuration: .init(values: ["scale": .number(scale),
                                    "showsLyricsButton": .boolean(configuration.boolean("showsLyricsButton", fallback: true))]),
                                controls: capsuleControls, usesContainerWidth: true
                            )
                        }
                    } else {
                        Color.clear
                    }
                    capsule(.player, native: native, regions: regions) { adapted in
                        FullscreenMiniPlayerView(
                            scale: scale, isSpectrumActive: isActive,
                            glassStyle: adapted.presentation.glassStyle,
                            playbackMode: native.presentation.playbackMode,
                            onPlaybackModeChange: native.actions.playbackModeChanged,
                            onCurrentPlaybackModeRetap: native.actions.currentPlaybackModeRetapped,
                            onInteraction: native.actions.interaction,
                            onProgressDraggingChanged: native.actions.progressDraggingChanged,
                            onEditTrackRequested: native.actions.editTrackRequested,
                            onEditExternalInfoRequested: native.actions.editExternalInfoRequested,
                            onShowDetailRequested: native.actions.showDetailRequested,
                            foregroundProfile: adapted.presentation.miniPlayerForegroundProfile,
                            sections: sections
                        )
                    }
                    if showsVolume {
                        capsule(.volume, native: native, regions: regions) { _ in
                            SkinVolumeCapsule(
                                configuration: .init(values: ["scale": .number(scale)]),
                                controls: capsuleControls, usesContainerWidth: true
                            )
                        }
                    } else {
                        Color.clear
                    }
                }
                .frame(width: rowWidth, height: metrics.buttonSize * scale)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: rowAlignment)
                .environment(\.colorScheme, native.presentation.glassStyle.colorScheme)
            }
        }
    }

    /// Resolve the same layout as the visible row for every possible hover
    /// state. The measurement is the parent slot, never its animated children.
    private func stableFrames(
        bounds: CGRect, size: CGSize, scale: CGFloat, pillWidth: CGFloat, maximumLength: CGFloat,
        stretches: Bool, showsLeading: Bool, showsVolume: Bool
    ) -> [[CGRect]] {
        guard size.width > 0, size.height > 0 else { return [] }
        let metrics = FullscreenBottomControlsGeometry.Configuration()
        let alignment = rowAlignment
        let anchor: CGFloat = alignment == .leading ? 0 : alignment == .trailing ? 1 : 0.5
        let sx = bounds.width / size.width, sy = bounds.height / size.height
        return FullscreenBottomControlsGeometry.InteractionLayout.allCases.map { layout in
            let left = layout.isLeftActionsExpanded ? metrics.leadingExpandedWidth : metrics.leadingCollapsedWidth
            let right = layout.isVolumeExpanded ? metrics.volumeExpandedWidth : metrics.volumeCollapsedWidth
            let length = stretches ? maximumLength : pillWidth
                + (showsLeading ? left + metrics.spacing : 0) + (showsVolume ? right + metrics.spacing : 0)
            let width = length * scale * sx
            let height = metrics.buttonSize * scale * sy
            let row = CGRect(x: bounds.minX + (bounds.width - width) * anchor, y: bounds.midY - height / 2,
                             width: width, height: height)
            return MiniPlayerCapsuleRowLayout.frames(
                in: row, leadingWidth: left * scale * sx, volumeWidth: right * scale * sx,
                spacing: metrics.spacing * scale * sx, showsLeading: showsLeading, showsVolume: showsVolume
            )
        }
    }

    private func capsule<Child: View>(
        _ capsule: FullscreenBottomControlsGeometry.Capsule, native: SkinNativeControlsContext,
        regions: [[CGRect]], @ViewBuilder content: @escaping (SkinNativeControlsContext) -> Child
    ) -> some View {
        var frames: [CGRect] = []
        for layout in regions {
            let frame = layout[capsule.rawValue]
            if !frames.contains(frame) { frames.append(frame) }
        }
        return RegionalForeground(fallback: native.presentation.miniPlayerForegroundProfile,
                                  enabled: !frames.isEmpty, stableFrames: frames) { profile in
            let adapted = native.using(profile)
            ControlCapsuleGlass(profile: profile) {
                content(adapted).environment(\.skinNativeControls, adapted)
            }
        }
    }

    private var rowAlignment: Alignment {
        switch configuration.text("align") {
        case "leading": .leading
        case "trailing": .trailing
        default: .center
        }
    }
}

struct SkinLeadingCapsule: View {
    let configuration: SkinComponentConfiguration
    var controls: FullscreenBottomControlsCoordinator? = nil
    var usesContainerWidth = false
    @Environment(\.skinNativeControls) private var native
    @Environment(\.skinSceneSurface) private var surface
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localControls = FullscreenBottomControlsCoordinator()
    private var model: FullscreenBottomControlsCoordinator { controls ?? localControls }

    var body: some View {
        if let native {
            FullscreenLeadingControlsPill(
                size: 60 * configuration.number("scale", fallback: 1),
                presentation: native.presentation, actions: native.actions, controls: model,
                isFullscreen: surface == .fullscreen,
                showsLyricsButton: configuration.boolean("showsLyricsButton", fallback: true),
                onHoverStateChanged: hoverChanged, usesContainerWidth: usesContainerWidth
            )
            .skinProvidesControls(configuration.boolean("showsLyricsButton", fallback: true)
                ? [.fullscreen, .lyricsToggle, .quickPanel] : [.fullscreen, .quickPanel])
            .onDisappear { model.cancelLeftCollapse() }
        }
    }

    private func hoverChanged(_ hovering: Bool) {
        model.isLeadingHovered = hovering
        if hovering {
            model.cancelLeftCollapse()
            setExpanded(true, reason: "skin-hover-enter")
        } else {
            model.scheduleLeftCollapse(
                reason: "skin-hover-exit", setLeftActionsExpanded: { expanded, reason in setExpanded(expanded, reason: reason) },
                scheduleAutoHide: {}
            )
        }
    }

    private func setExpanded(_ expanded: Bool, reason: String) {
        model.setLeftActionsExpanded(expanded, reason: reason) { updates in
            FullscreenBottomControlsAnimationPolicy.animateGeometry(
                with: configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion).animation(for: motionTokens.miniPlayerLayout), updates
            )
        }
    }

}

struct SkinVolumeCapsule: View {
    let configuration: SkinComponentConfiguration
    var controls: FullscreenBottomControlsCoordinator? = nil
    var usesContainerWidth = false
    @Environment(\.skinNativeControls) private var native
    @Environment(PlaybackCoordinator.self) private var playback
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localControls = FullscreenBottomControlsCoordinator()
    private var model: FullscreenBottomControlsCoordinator { controls ?? localControls }

    var body: some View {
        if let native {
            ExpandableVolumeControl(
                volume: Binding(get: { playback.stablePresentation.volume }, set: { playback.setVolume($0) }),
                isExpanded: Binding(get: { model.isVolumeExpanded }, set: { setExpanded($0, reason: "skin-volume") }),
                scale: configuration.number("scale", fallback: 1),
                onInteraction: native.actions.interaction, onHoverStateChanged: hoverChanged,
                onAdjustingChanged: { adjusting in
                    model.isVolumeAdjusting = adjusting
                    if adjusting { model.cancelVolumeCollapse(); setExpanded(true, reason: "skin-volume-adjust") }
                    else { scheduleCollapse() }
                },
                materialStyle: native.presentation.glassStyle.materialStyle,
                isEnabled: native.presentation.isVolumeControlEnabled,
                usesAdaptiveForeground: native.presentation.usesAdaptiveVolumeForeground,
                forceDarkForegroundProfile: false, usesInternalHoverExpansion: false,
                foregroundProfile: native.presentation.miniPlayerForegroundProfile,
                usesContainerWidth: usesContainerWidth
            )
            .environment(\.colorScheme, native.presentation.glassStyle.colorScheme)
            .onDisappear { model.cancelVolumeCollapse() }
        }
    }

    private func hoverChanged(_ hovering: Bool) {
        model.isTrailingHovered = hovering
        if hovering && playback.stablePresentation.isVolumeControlEnabled {
            model.cancelVolumeCollapse()
            setExpanded(true, reason: "skin-hover-enter")
        } else { scheduleCollapse() }
    }
    private func scheduleCollapse() {
        model.scheduleVolumeCollapse(
            reason: "skin-hover-exit", setVolumeExpanded: { expanded, reason in setExpanded(expanded, reason: reason) },
            scheduleAutoHide: {}
        )
    }

    private func setExpanded(_ expanded: Bool, reason: String) {
        model.setVolumeExpanded(
            expanded, reason: reason, volumeControlEnabled: playback.stablePresentation.isVolumeControlEnabled
        ) { updates in
            FullscreenBottomControlsAnimationPolicy.animateGeometry(
                with: configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion).animation(for: motionTokens.miniPlayerLayout), updates
            )
        }
    }

}
