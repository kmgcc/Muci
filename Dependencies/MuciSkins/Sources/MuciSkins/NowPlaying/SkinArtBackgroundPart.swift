//
//  SkinArtBackgroundPart.swift
//  kmgccc_player
//
//  The art background behind a skin.
//

import MotionKit
import SwiftUI

/// The host's art background, configured per surface the way the window and fullscreen hosts do.
public struct SkinArtBackgroundPart: View {
    let snapshot: SkinSceneSnapshot
    var surface: SkinSurface?
    var resourceProfile: SkinPresentationPolicy.ArtBackgroundResourceProfile = .standard
    var isArtworkLoading = false
    @StateObject private var controller = BKArtBackgroundController()
    @Environment(\.skinSceneIsActive) private var active
    @Environment(\.skinSceneSurface) private var sceneSurface

    public init(
        snapshot: SkinSceneSnapshot,
        surface: SkinSurface? = nil,
        resourceProfile: SkinPresentationPolicy.ArtBackgroundResourceProfile = .standard,
        isArtworkLoading: Bool = false
    ) {
        self.snapshot = snapshot
        self.surface = surface
        self.resourceProfile = resourceProfile
        self.isArtworkLoading = isArtworkLoading
    }
    public var body: some View {
        let fullscreen = (surface ?? sceneSurface) == .fullscreen
        BKArtBackgroundView(controller: controller, trackID: snapshot.track?.id, artworkData: snapshot.track?.artworkData,
                            isPlaying: active && snapshot.playback.isPlaying, artworkFileURL: snapshot.track?.artworkFileURL,
                            animationEnabled: active && snapshot.context.motionPolicy == .full,
                            resourceProfile: .init(skinProfile: resourceProfile),
                            dotRenderStyle: fullscreen ? .solidCircles : .dotGrid,
                            motionProfile: fullscreen ? .fullscreenBalanced : .window,
                            initialPalette: snapshot.theme.artworkPalette.isEmpty ? nil : snapshot.theme.artworkPalette,
                            isArtworkLoading: isArtworkLoading)
            .allowsHitTesting(false)
    }
}
