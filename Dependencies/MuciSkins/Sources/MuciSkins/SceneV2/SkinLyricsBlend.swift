//
//  SkinLyricsBlend.swift
//  kmgccc_player
//
//  How the lyrics of a scene blend with what is behind them.
//

import MelismaKit
import MuciLyrics
import MuciModels
import SwiftUI

public enum SkinLyricsBlend {
    /// A scene's own mixBlendMode is authoritative and also supports the
    /// SwiftUI modes MelismaKit's configuration omits. Keep the resolved-config
    /// fallback for shorthand palettes and hosts. The scene renderer applies
    /// this at node level (after the frame, before `.position`): blending
    /// inside this slot leaves an extra single-child graphics layer around
    /// the filtered layer, so Core Animation has no backdrop to blend with.
    public static func resolvedBlend(declared: String, role: LyricsSurfaceRole) -> BlendMode {
        if !declared.isEmpty, declared != "automatic" {
            return SkinNodeStyle.blendMode(declared)
        }
        let manager = NativeLyricsSurfaceManager.shared
        _ = manager.documentPublication.revision
        let blend = manager.configurationForConsumers(role: role).appearance.compositing.surfaceBlendMode
        return SkinNodeStyle.blendMode(blend.rawValue)
    }
}
