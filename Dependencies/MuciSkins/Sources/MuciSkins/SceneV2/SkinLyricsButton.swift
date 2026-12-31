//
//  SkinLyricsButton.swift
//  kmgccc_player
//
//  What a skin's lyrics button shows and does besides turning lyrics on and off.
//

import Foundation

public struct SkinLyricsButton {
    let isShowingLyrics: Bool
    /// The button leaves the motion artwork first.
    let isMotionArtworkFullscreenActive: Bool
    let exitMotionArtworkFullscreen: () -> Void

    public init(
        isShowingLyrics: Bool,
        isMotionArtworkFullscreenActive: Bool,
        exitMotionArtworkFullscreen: @escaping () -> Void
    ) {
        self.isShowingLyrics = isShowingLyrics
        self.isMotionArtworkFullscreenActive = isMotionArtworkFullscreenActive
        self.exitMotionArtworkFullscreen = exitMotionArtworkFullscreen
    }
}
