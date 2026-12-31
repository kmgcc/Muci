//
//  SkinBackgroundComponent.swift
//  kmgccc_player
//
//  The background a scene can place, with the menu of what is playing.
//

import MuciLibraryPages
import MuciSkins
import SwiftUI

struct SkinBackgroundComponent: View {
    let snapshot: SkinSceneSnapshot
    let configuration: SkinComponentConfiguration
    @Environment(\.skinSceneActions) private var actions

    var body: some View {
        GeometryReader { proxy in
            background(size: proxy.size)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .contentShape(Rectangle())
                .contextMenuWithVisibleIcons {
                    SkinMotionArtworkMenuItem(action: actions.viewMotionArtwork)
                    SkinSceneNowPlayingMenuItems()
                    if SkinRegistry.customizationEnabled {
                        Divider()
                        Button("刷新皮肤", action: actions.reload)
                        Button("恢复默认皮肤", action: actions.restore)
                    }
                }
        }
    }

    @ViewBuilder
    private func background(size: CGSize) -> some View {
        switch configuration.text("mode", fallback: "solid") {
        case "preset":
            SkinRegistry.skin(for: configuration.text("preset", fallback: SkinRegistry.defaultFullscreenSkinID))
                .makeBackground(context: snapshot.context.withComponentBounds(size))
        case "artwork":
            if let image = snapshot.track?.artworkImage {
                let radius = configuration.number("blur", fallback: 36)
                Image(nsImage: image).resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .blur(radius: radius)
                    .backdropLayer(.artwork(blur: radius))
            }
        case "gradient":
            LinearGradient(
                colors: snapshot.theme.artworkPalette.map { Color(nsColor: $0) }.isEmpty
                    ? [snapshot.theme.accentColor, Color(nsColor: .windowBackgroundColor)]
                    : snapshot.theme.artworkPalette.map { Color(nsColor: $0) },
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        default:
            configuration.color(fallback: Color(nsColor: .windowBackgroundColor))
        }
    }
}
