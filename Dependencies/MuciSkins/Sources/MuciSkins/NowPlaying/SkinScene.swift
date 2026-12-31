import SwiftUI

/// A native author chooses the view hierarchy and responds to the actual viewport.
/// This App-internal rendering interface is independent of the JSON package vocabulary.
public struct SkinScene {
    private let render: (SkinSceneSnapshot, SkinViewport, SkinComponents) -> AnyView

    init<Content: View>(
        @ViewBuilder content: @escaping (SkinSceneSnapshot, SkinViewport, SkinComponents) -> Content
    ) {
        render = { snapshot, viewport, components in
            AnyView(content(snapshot, viewport, components))
        }
    }

    public func makeContent(
        snapshot: SkinSceneSnapshot,
        viewport: SkinViewport,
        components: SkinComponents
    ) -> AnyView {
        render(snapshot, viewport, components)
    }
}

/// Stable content only. Progress, lyrics time and analysis remain in their leaf components.
public struct SkinSceneSnapshot {
    public let context: SkinContext
    public let track: SkinContext.TrackMetadata?
    public let playback: SkinContext.PlaybackState
    public let theme: SkinContext.ThemeTokens

    public init(context: SkinContext) {
        self.context = context
        track = context.track
        playback = context.playback
        theme = context.theme
    }
}

public struct SkinViewport {
    public let size: CGSize
    public let surface: SkinSurface
    public let fullscreenHost: SkinContext.FullscreenHostMode

    public nonisolated init(size: CGSize, surface: SkinSurface, fullscreenHost: SkinContext.FullscreenHostMode) {
        self.size = size
        self.surface = surface
        self.fullscreenHost = fullscreenHost
    }
}
