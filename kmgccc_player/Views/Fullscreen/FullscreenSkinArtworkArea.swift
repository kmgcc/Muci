import MotionKit
import MuciLibraryPages
import MuciModels
import MuciSkins
import SwiftUI

@MainActor
struct FullscreenSkinArtworkArea: View {
    let skin: any NowPlayingSkin
    let context: SkinContext
    let artworkScale: CGFloat
    let groupLeftShift: CGFloat
    let onShowDetails: () -> Void
    let onRefreshLyricsColors: () -> Void

    @Environment(\.motionArtworkFullscreenCoordinator) private var motionFullscreen
    @AppStorage(AppSettings.motionArtworkEnabledDefaultsKey) private var motionArtworkEnabled = true

    private var videoFullscreenAction: (() -> Void)? {
        guard let motionFullscreen,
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

    var body: some View {
        ZStack {
            skin.makeArtwork(context: context)
                .scaleEffect(artworkScale)

            if let overlay = skin.makeOverlay(context: context) {
                overlay
                    .scaleEffect(artworkScale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .offset(x: -groupLeftShift)
        .contentShape(Rectangle())
        .contextMenuWithVisibleIcons {
            FullscreenSkinContextMenu(
                onEnterVideoFullscreen: videoFullscreenAction,
                onShowDetails: onShowDetails,
                onRefreshLyricsColors: onRefreshLyricsColors
            )
        }
    }
}

struct FullscreenSkinContextMenu: View {
    var onEnterVideoFullscreen: (() -> Void)? = nil
    let onShowDetails: () -> Void
    let onRefreshLyricsColors: () -> Void

    var body: some View {
        Group {
            if let onEnterVideoFullscreen {
                Button(action: onEnterVideoFullscreen) {
                    Label("查看动态封面", systemImage: "play.rectangle")
                }
            }

            Button(action: onShowDetails) {
                Label("查看详情", systemImage: "doc.text")
            }

            Button(action: onRefreshLyricsColors) {
                Label(
                    NSLocalizedString(
                        "fullscreen.refresh_lyrics_colors",
                        comment: "Refresh fullscreen lyrics color sampling"
                    ),
                    systemImage: "arrow.clockwise"
                )
            }
        }
    }
}
