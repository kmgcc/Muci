import AppKit
import MuciInterface
import MuciModels
import SwiftUI

public struct SkinArtworkComponent: View {
    public let snapshot: SkinSceneSnapshot
    public var configuration = SkinComponentConfiguration()
    @Environment(\.displayScale) private var displayScale

    public init(snapshot: SkinSceneSnapshot, configuration: SkinComponentConfiguration = SkinComponentConfiguration()) {
        self.snapshot = snapshot
        self.configuration = configuration
    }

    public var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            Group {
                if configuration.boolean("artisticEdge", fallback: false) {
                    ClassicArtworkCoverContainer(
                        context: snapshot.context, size: size, displayScale: displayScale, rasterScale: 1,
                        frameMaskOverride: true,
                        cornerRadius: configuration.number("cornerRadius", fallback: 12)
                    )
                } else if let image = snapshot.track?.artworkImage {
                    let fills = configuration.text("fit", fallback: "fit") == "fill"
                    let ratio = image.size.width / max(1, image.size.height)
                    let width = min(proxy.size.width, proxy.size.height * ratio)
                    let height = width / max(0.01, ratio)
                    MotionArtworkView(
                        resource: motionArtwork(for: proxy.size),
                        isPlaying: snapshot.playback.isPlaying
                    ) {
                        Image(nsImage: image).resizable().interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                        .frame(width: fills ? proxy.size.width : width, height: fills ? proxy.size.height : height)
                        .clipShape(RoundedRectangle(cornerRadius: configuration.number("cornerRadius", fallback: 12)))
                } else {
                    MotionArtworkView(
                        resource: motionArtwork(for: proxy.size),
                        isPlaying: snapshot.playback.isPlaying
                    ) {
                        ArtworkPlaceholderView.nowPlaying(size: size, cornerRadius: configuration.number("cornerRadius", fallback: 12))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: configuration.number("cornerRadius", fallback: 12)))
                }
            }
            .blur(radius: configuration.number("blur", fallback: 0))
            .opacity(configuration.number("opacity", fallback: 1))
            .frame(width: proxy.size.width, height: proxy.size.height)
            .motionArtworkFullscreenSource(
                context: snapshot.context,
                cornerRadius: configuration.number("cornerRadius", fallback: 12),
                handoffStyle: (
                    configuration.boolean("artisticEdge", fallback: false)
                        || configuration.number("blur", fallback: 0) > 0
                        || configuration.number("opacity", fallback: 1) < 0.999
                ) ? .maskedCrossfade : .directLiftOff
            )
        }
    }

    private func motionArtwork(for size: CGSize) -> MotionArtworkResource? {
        if size.height > size.width * 1.2 {
            return snapshot.track?.tallMotionArtwork ?? snapshot.track?.motionArtwork
        }
        return snapshot.track?.preferredMotionArtwork
    }
}

extension SkinContext {
    /// Reuse a built-in effect as a leaf without inheriting its former page layout.
    public func withComponentBounds(_ size: CGSize) -> Self {
        .init(track: track, playback: playback, theme: theme, motionTokens: motionTokens, motionPolicy: motionPolicy,
              windowSize: size, contentBounds: CGRect(origin: .zero, size: size), fullscreenScale: 1,
              lyricsVisible: false, presentationMode: presentationMode, fullscreenHostMode: fullscreenHostMode)
    }
}
