//
//  OnboardingCovers.swift
//  kmgccc_player
//
//  Sample covers: the App's own cover art in five colorings.
//

import AppKit
import MuciPlayer
import SwiftUI

struct OnboardingCoverView: View {
    let cover: OnboardingCover

    var body: some View {
        if let image = cover.image {
            Image(nsImage: image).resizable()
        } else {
            Color(nsColor: cover.accent)
        }
    }
}

/// Real artwork is absent before the first import, so these take its place.
struct OnboardingCover {
    let accent: NSColor
    /// Nil until the images have been colored.
    var image: NSImage?

    nonisolated private static let maxPixel = 360

    /// Base image, accent, and the colors its gray tones map to, dark to light.
    nonisolated private static let recipes: [(base: String, accent: UInt32, stops: [UInt32])] = [
        ("cov1", 0xE0694A, [0x1B2236, 0x7D3038, 0xE0694A, 0xFFD08A]),
        ("cov2", 0x3F7CC4, [0x16304F, 0x2F6FB4, 0x8DB6DE, 0xF4E8CF]),
        ("cov3", 0x5B9E6E, [0x0F2B24, 0x2F6E50, 0x6FB183, 0xF1EDD4]),
        ("cov4", 0x9A66C4, [0x1E1436, 0x54347F, 0xA274C8, 0xF6D3DC]),
        ("cov1", 0xE0A038, [0x2B1C13, 0x8C4C22, 0xE3A53A, 0xFFF1C8]),
    ]

    static let placeholders = recipes.map { OnboardingCover(accent: color($0.accent), image: nil) }

    static func load() async -> [OnboardingCover] {
        let images = await Task.detached(priority: .userInitiated) {
            recipes.map { recipe in
                PlaylistArtworkGenerator.cover(
                    baseName: recipe.base, stops: recipe.stops.map(color), maxPixel: maxPixel
                )
            }
        }.value
        return zip(placeholders, images).map { OnboardingCover(accent: $0.accent, image: $1) }
    }

    nonisolated private static func color(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
            green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
