//
//  FullscreenOverlayForegroundProfile.swift
//  kmgccc_player
//
//  Ink for cards over the fullscreen player.
//

import AppKit
import SwiftUI

/// Unified text/icon palette for fullscreen overlay cards such as the queue
/// and Quick Panel. These surfaces intentionally use only two polarities:
/// near-white ink or one dark artwork-tinted ink, with hierarchy supplied by
/// alpha so every nested control stays visually coherent.
nonisolated struct FullscreenOverlayForegroundProfile: Equatable {
    let primary: NSColor
    let isDarkForeground: Bool

    var secondary: NSColor { primary.withAlphaComponent(0.76) }
    var tertiary: NSColor { primary.withAlphaComponent(0.58) }
    var disabled: NSColor { primary.withAlphaComponent(0.38) }
}
