//
//  FullscreenScaledArtworkContainer.swift
//  kmgccc_player
//
//  Places the artwork above the fullscreen controls.
//

import MotionKit
import SwiftUI

@MainActor
struct FullscreenScaledArtworkContainer<Content: View>: View {
    let movesArtworkWithControls: Bool
    let areControlsVisible: Bool
    let horizontalPadding: CGFloat
    let controlsBottomPadding: CGFloat
    let controlButtonSize: CGFloat
    let content: Content

    init(
        movesArtworkWithControls: Bool,
        areControlsVisible: Bool,
        horizontalPadding: CGFloat,
        controlsBottomPadding: CGFloat,
        controlButtonSize: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.movesArtworkWithControls = movesArtworkWithControls
        self.areControlsVisible = areControlsVisible
        self.horizontalPadding = horizontalPadding
        self.controlsBottomPadding = controlsBottomPadding
        self.controlButtonSize = controlButtonSize
        self.content = content()
    }

    var body: some View {
        let coverDropY: CGFloat = movesArtworkWithControls && !areControlsVisible ? 20 : 0

        ZStack {
            VStack(spacing: 0) {
                content
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                    .offset(y: coverDropY)
                    .motionAnimation(.navigation, value: areControlsVisible)

                Spacer(minLength: controlsBottomPadding + controlButtonSize)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
