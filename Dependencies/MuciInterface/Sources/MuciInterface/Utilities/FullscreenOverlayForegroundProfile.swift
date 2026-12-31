//
//  FullscreenOverlayForegroundProfile.swift
//  kmgccc_player
//
//  Ink for cards over the fullscreen player.
//

import AppKit
import MuciColor
import SwiftUI

/// Unified text/icon palette for fullscreen overlay cards such as the queue
/// and Quick Panel. These surfaces intentionally use only two polarities:
/// near-white ink or one dark artwork-tinted ink, with hierarchy supplied by
/// alpha so every nested control stays visually coherent.
public nonisolated struct FullscreenOverlayForegroundProfile: Equatable {
    public let primary: NSColor
    public let isDarkForeground: Bool

    public init(primary: NSColor, isDarkForeground: Bool) {
        self.primary = primary
        self.isDarkForeground = isDarkForeground
    }

    public var secondary: NSColor { primary.withAlphaComponent(0.76) }
    public var tertiary: NSColor { primary.withAlphaComponent(0.58) }
    public var disabled: NSColor { primary.withAlphaComponent(0.38) }
}

extension FullscreenOverlayForegroundProfile {
    public var primaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(primary).opacity(0.96) }
    public var secondaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(secondary) }
    public var tertiaryColor: Color { ColorRenderingAdapter.makeSwiftUIColor(tertiary) }
    public var disabledColor: Color { ColorRenderingAdapter.makeSwiftUIColor(disabled) }

    public var colorScheme: ColorScheme {
        isDarkForeground ? .light : .dark
    }
}
