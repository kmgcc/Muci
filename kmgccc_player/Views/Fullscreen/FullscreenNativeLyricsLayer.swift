import MotionKit
import MuciFoundation
import MuciInterface
import MuciLyrics
import MuciModels
import MuciSkins
import SwiftUI

struct FullscreenNativeLyricsLayoutSnapshot {
    let scale: CGFloat
    /// Resting frame in viewport points, before the hidden-panel translation.
    let visibleFrame: CGRect
    var surfaceWidth: CGFloat { max(0, visibleFrame.width - 2 * 10 * scale) }

    // The surface is top-leading aligned. Exclude the transparent top and
    // bottom overbleed, keeping the footprint stable when controls animate.
    func readabilityRect(topCrop: CGFloat) -> CGRect {
        let top = maskOffset(controlsVisible: false, topCrop: topCrop)
        return CGRect(x: visibleFrame.minX, y: top, width: surfaceWidth,
                      height: max(0, visibleFrame.height - topCrop * scale))
    }

    func maskOffset(controlsVisible: Bool, topCrop: CGFloat) -> CGFloat {
        ((controlsVisible ? 42 : 58) + topCrop) * scale
    }

    /// What the mask shows of the taller lyric surface, in the surface's own
    /// points. It covers the resting state with the bottom controls hidden, the
    /// larger of the two, so that showing or hiding them never resizes the canvas.
    func visibleCanvasRect(topLift: CGFloat, topCrop: CGFloat) -> CGRect {
        CGRect(x: 0, y: 0, width: surfaceWidth,
               height: topLift * scale + readabilityRect(topCrop: topCrop).maxY)
    }

    init(scale: CGFloat, screenWidth: CGFloat, usesCoverBlurBackdrop: Bool, isShowingRightPanel: Bool) {
        self.scale = scale
        let canvasWidth: CGFloat = 1470
        let leading: CGFloat
        let minimumWidth: CGFloat
        if usesCoverBlurBackdrop {
            // Preserve the panorama split and its widescreen artwork correction.
            let available = canvasWidth - 88
            minimumWidth = min(max(available * 0.30, 320), 560)
            let spacing: CGFloat = -58
            let artworkWidth = max(available - minimumWidth - spacing, 360)
            let offset: CGFloat = -44
            let center = offset + artworkWidth / 2
            let scaleX = screenWidth / canvasWidth
            let correction = scale.isFinite && scale > .leastNonzeroMagnitude && scaleX.isFinite
                ? (center - canvasWidth / 2) * (scaleX - scale) / scale : 0
            let leftNudge: CGFloat = 80
            let leftExpansion: CGFloat = 80
            let rightShift: CGFloat = 30
            leading = offset + correction + artworkWidth + spacing - leftNudge - leftExpansion + rightShift
        } else {
            let split = FullscreenHorizontalSplitLayout.resolve(showLyricsColumn: true)
            let bias = isShowingRightPanel ? FullscreenCoverHorizontalOffset.groupLeftBias : 0
            leading = split.lyricsLeadingX - bias
            minimumWidth = split.lyricsWidth
        }
        let x = leading * scale + max(0, (screenWidth - canvasWidth * scale) / 2)
        let rightPad = max(44 * scale, minimumWidth * scale * 0.08)
        let width = max(100, max(minimumWidth * scale, screenWidth - x - rightPad))
        visibleFrame = CGRect(x: x, y: 0, width: width, height: 923 * scale)
    }
}

struct FullscreenNativeLyricsPresentationSnapshot {
    let isShowingLyricsPanel: Bool
    let isShowingQueuePanel: Bool
    let shouldKeepFullscreenLyricsHostMounted: Bool
    let fullscreenLyricsHostOpacity: Double
    let isFullscreenLyricsHostVisible: Bool
    let fullscreenLyricsViewportOpacity: Double
    let isFullscreenBottomControlsVisible: Bool
    let fullscreenControlsBottomPadding: CGFloat
    let lyricsViewportTopLift: CGFloat
    let lyricsViewportTopCropDown: CGFloat
    let usesCoverBlurLyricsRenderingPath: Bool
    let coverBlurBaseBlendMode: BlendMode
    /// Resting y-scale for the system-fullscreen plus-blended lyric layer.
    /// See `FullscreenPlusBlendLayer.restingScaleY`.
    let plusBlendRestingScaleY: CGFloat
}

/// Resting transform kept on the system-fullscreen plus-blended lyric layer.
///
/// The masked lyric layer is an `NSViewBackingLayer` carrying
/// `compositingFilter=plusL hasMask`. In the system-fullscreen window the
/// layer tree shows a `transform` (the bottom-controls `scaleEffect`) while the
/// additive blend looks right. The snapshot taken after the controls hide has
/// lost that transform, and the non-highlighted ink reads as source-over until
/// the window is composited again. Keeping a sub-identity y-scale at rest
/// leaves the transform in place. 0.999 is visually indistinguishable from
/// 1.0: the 1646 pt lyric surface compresses by about 1.6 pt at its bottom
/// edge, anchored at the top.
enum FullscreenPlusBlendLayer {
    static let restingScaleY: CGFloat = 0.999
}

struct FullscreenNativeLyricsQueueSnapshot {
    let tracks: [Track]
    let currentQueueIndex: Int?
    let playbackMode: PlaybackOrderMode
    let glassStyle: FullscreenControlsGlassStyle
    let foregroundProfile: FullscreenOverlayForegroundProfile
}

struct FullscreenNativeLyricsActions {
    let showLyrics: () -> Void
    let queueTrackTap: (Int, UUID) -> Void
}

@MainActor
struct FullscreenNativeLyricsLayer: View {
    let layout: FullscreenNativeLyricsLayoutSnapshot
    let presentation: FullscreenNativeLyricsPresentationSnapshot
    let queue: FullscreenNativeLyricsQueueSnapshot
    let actions: FullscreenNativeLyricsActions

    // The snapshots keep the view's construction contract small while these
    // names keep the established mask and queue geometry easy to compare.
    private var scale: CGFloat { layout.scale }
    private var isShowingLyricsPanel: Bool { presentation.isShowingLyricsPanel }
    private var isShowingQueuePanel: Bool { presentation.isShowingQueuePanel }
    private var shouldKeepFullscreenLyricsHostMounted: Bool { presentation.shouldKeepFullscreenLyricsHostMounted }
    private var fullscreenLyricsHostOpacity: Double { presentation.fullscreenLyricsHostOpacity }
    private var isFullscreenLyricsHostVisible: Bool { presentation.isFullscreenLyricsHostVisible }
    private var fullscreenLyricsViewportOpacity: Double { presentation.fullscreenLyricsViewportOpacity }
    private var isFullscreenBottomControlsVisible: Bool { presentation.isFullscreenBottomControlsVisible }
    private var fullscreenControlsBottomPadding: CGFloat { presentation.fullscreenControlsBottomPadding }
    private var lyricsViewportTopLift: CGFloat { presentation.lyricsViewportTopLift }
    private var lyricsViewportTopCropDown: CGFloat { presentation.lyricsViewportTopCropDown }
    private var usesCoverBlurLyricsRenderingPath: Bool { presentation.usesCoverBlurLyricsRenderingPath }
    private var coverBlurBaseBlendMode: BlendMode { presentation.coverBlurBaseBlendMode }
    private var plusBlendRestingScaleY: CGFloat { presentation.plusBlendRestingScaleY }
    private var queueTracks: [Track] { queue.tracks }
    private var currentQueueIndex: Int? { queue.currentQueueIndex }
    private var currentPlaybackMode: PlaybackOrderMode { queue.playbackMode }
    private var fullscreenQueueGlassStyle: FullscreenControlsGlassStyle { queue.glassStyle }
    private var fullscreenQueueForegroundProfile: FullscreenOverlayForegroundProfile { queue.foregroundProfile }
    private var onShowLyrics: () -> Void { actions.showLyrics }
    private var onQueueTrackTap: (Int, UUID) -> Void { actions.queueTrackTap }

    var body: some View {
        let lyricsPanelVisible = isShowingLyricsPanel
        let keepLyricsHostMounted = shouldKeepFullscreenLyricsHostMounted
        let actualLyricsX = layout.visibleFrame.minX + (lyricsPanelVisible ? 0 : 92 * scale)
        let actualLyricsWidth = layout.visibleFrame.width
        let actualLyricsHeight = layout.visibleFrame.height

        // Visible clip boundary — Swift-only. Animates 851↔923*scale via bottomControlsAnimation.
        // Only the mask window changes; the lyrics content space stays stable.
        let visibleBottomReserve: CGFloat = isFullscreenBottomControlsVisible ? fullscreenControlsBottomPadding : 0
        let visibleClipHeight = actualLyricsHeight - visibleBottomReserve * scale

        // Debug logging for first layout
        let _ = {
            if keepLyricsHostMounted {
                Log.debug("fullscreenLyricsLayer: scale=\(scale), width=\(actualLyricsWidth), height=\(actualLyricsHeight), visible=\(lyricsPanelVisible)", category: .lyrics)
            }
        }()

        return ZStack(alignment: .topLeading) {
            if keepLyricsHostMounted {
                fullscreenLyricsCrispView(scale: scale, visibleClipHeight: visibleClipHeight)
                    .frame(width: actualLyricsWidth, height: actualLyricsHeight, alignment: .topLeading)
                    .offset(x: actualLyricsX)
                    .opacity(fullscreenLyricsHostOpacity)
                    .allowsHitTesting(isFullscreenLyricsHostVisible)
                    .accessibilityHidden(!isFullscreenLyricsHostVisible)
            }

            if isShowingQueuePanel {
                ZStack(alignment: .topTrailing) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onShowLyrics()
                        }

                    fullscreenQueuePanel(
                        scale: scale,
                        visibleHeight: visibleClipHeight
                    )
                    .padding(.trailing, 118 * scale)
                    .padding(.top, 72 * scale)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .allowsHitTesting(true)
                .accessibilityHidden(false)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .offset(x: 92 * scale)),
                    removal: .opacity.combined(with: .offset(x: 92 * scale))
                ))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // REMOVED: .animation(lyricsLayoutAnimation, value: lyricsVisible)
        // The container animation was causing the entire lyrics block to animate
        // in from above, making it look like a falling block. The native surface
        // handles line motion internally, keeping the current line fixed while
        // other lines converge.
        .motionAnimation(.layout, value: isFullscreenBottomControlsVisible)  // mask only
    }

    @ViewBuilder
    private func fullscreenLyricsCrispView(scale: CGFloat, visibleClipHeight: CGFloat) -> some View {
        GeometryReader { proxy in
            let topFade: CGFloat = 58 * scale
            // Bottom feather shape: controls where the fade-out starts within the visible clip region.
            // Does NOT affect expandedHeight — the lyrics surface is pinned to
            // 420pt overbleed always.
            // visible: larger fade → bottom fade starts higher, giving lyrics breathing room
            //          above the miniplayer bar.
            // hidden:  smaller fade → bottom fade starts lower, revealing more solid content
            //          in the expanded view before the edge softens.
            let baseBottomFadeVisible: CGFloat = 60
            let baseBottomFadeHidden: CGFloat = 380
            let bottomFade = (isFullscreenBottomControlsVisible ? baseBottomFadeVisible : baseBottomFadeHidden) * scale
            // Fixed expanded height: always allocate the maximum bottom overbleed
            // (420pt) so the native surface height never changes during
            // miniplayer hide/show. Previously this used the variable
            // `bottomFade`, which caused expandedHeight to jump from ~947 to
            // ~1407 and recompute the entire line layout on every state change.
            let expandedHeight = proxy.size.height + topFade + 420 * scale + 6 * scale
            ZStack {
                fullscreenMaskedLyricsSurface(
                    scale: scale,
                    width: layout.surfaceWidth,
                    height: expandedHeight,
                    visibleHeight: visibleClipHeight,
                    topFade: topFade,
                    bottomFade: bottomFade,
                    blendMode: usesCoverBlurLyricsRenderingPath ? coverBlurBaseBlendMode : .normal
                ) {
                    NativeLyricsViewRepresentable(
                        surface: NativeLyricsSurfaceManager.shared.surface(for: .fullscreen),
                        visibleCanvasRect: layout.visibleCanvasRect(
                            topLift: lyricsViewportTopLift, topCrop: lyricsViewportTopCropDown)
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // Motion feel: subtle y-scale anchored at top creates "pushing down" feel during expansion.
            // The resting value stays below 1.0 for the system-fullscreen plus
            // blend so the masked, filtered layer keeps a transform when the
            // bottom controls are hidden; see FullscreenPlusBlendLayer.
            .scaleEffect(
                y: isFullscreenBottomControlsVisible ? 0.97 : plusBlendRestingScaleY,
                anchor: .top
            )
            .motionAnimation(.layout, value: isFullscreenBottomControlsVisible)
        }
    }

    private func fullscreenQueuePanel(
        scale: CGFloat,
        visibleHeight: CGFloat
    ) -> some View {
        FullscreenQueueView(
            tracks: queueTracks,
            currentQueueIndex: currentQueueIndex,
            playbackMode: currentPlaybackMode,
            glassStyle: fullscreenQueueGlassStyle,
            foregroundProfile: fullscreenQueueForegroundProfile,
            scale: scale,
            visibleHeight: visibleHeight,
            onTrackTap: onQueueTrackTap
        )
    }

    @ViewBuilder
    private func fullscreenMaskedLyricsSurface<Content: View>(
        scale: CGFloat,
        width: CGFloat,
        height: CGFloat,
        visibleHeight: CGFloat,
        topFade: CGFloat,
        bottomFade: CGFloat,
        blendMode: BlendMode,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let maskedContent = content()
            .frame(width: width, height: height)
            .offset(y: -lyricsViewportTopLift * scale)
            .opacity(fullscreenLyricsViewportOpacity)
            .environment(\.colorScheme, .dark)
            .mask(
                ZStack(alignment: .top) {
                    fullscreenLyricsMask(
                        visibleHeight: visibleHeight - lyricsViewportTopCropDown * scale,
                        topFade: topFade,
                        bottomFade: bottomFade
                    )
                }
                .frame(height: height, alignment: .top)
                .offset(y: layout.maskOffset(
                    controlsVisible: isFullscreenBottomControlsVisible, topCrop: lyricsViewportTopCropDown
                ))
            )

        if blendMode == .normal {
            maskedContent
        } else {
            // Keep the masked lyric surface directly in the blend layer. The
            // fullscreen window now supplies an opaque layer-backed root and
            // scene base (see FullscreenWindowManager / fullscreenOpaqueBase);
            // an extra compositingGroup here did not restore the additive
            // blend and only added another offscreen pass.
            maskedContent
                .blendMode(blendMode)
        }
    }
}

func fullscreenLyricsMask(
    visibleHeight: CGFloat,
    topFade: CGFloat,
    bottomFade: CGFloat
) -> some View {
    let height = max(0, visibleHeight)
    let top = min(height, max(0, topFade))
    let bottom = min(height, max(top, height - max(0, bottomFade)))
    let denominator = max(height, 1)

    // Keep the two fade transitions in one rasterized mask.  Building this
    // from adjacent gradient/rectangle/gradient views leaves a fractional
    // boundary after fullscreen scaling; the mask then removes one row of
    // lyric pixels while the opaque background underneath remains intact.
    return LinearGradient(
        stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: top / denominator),
            .init(color: .black, location: bottom / denominator),
            .init(color: .clear, location: height / denominator),
        ],
        startPoint: .top,
        endPoint: .bottom
    )
    .frame(height: height)
}
