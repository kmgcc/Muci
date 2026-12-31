//
//  OnboardingBackdrop.swift
//  kmgccc_player
//
//  The picture behind the onboarding card.
//

import AppKit
import MotionKit
import MuciColor
import MuciSkins
import SwiftUI

/// Covers the whole window. An image named `OnboardingBackdrop` in the asset
/// catalog replaces the drawn shapes.
struct OnboardingBackdrop: View {
    let model: OnboardingModel

    private static let imageName = "OnboardingBackdrop"

    var body: some View {
        Group {
            if let image = NSImage(named: Self.imageName) {
                GeometryReader { proxy in
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
            } else {
                OnboardingShapeField(scene: model.pageNumber)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The App's default yellow leads. Orange, red and green stay near it and
/// carry most of the area; purple and blue answer from across the wheel,
/// smaller and quieter.
enum OnboardingBackdropPalette {
    enum Tone {
        case yellow, orange, red, green, purple, blue
    }

    static func base(for scheme: ColorScheme) -> NSColor {
        color(scheme == .dark ? (0.20, 0.022, 78) : (0.955, 0.024, 84))
    }

    static func color(_ tone: Tone, for scheme: ColorScheme) -> NSColor {
        color(scheme == .dark ? dark(tone) : light(tone))
    }

    private static func dark(_ tone: Tone) -> (l: CGFloat, c: CGFloat, degrees: CGFloat) {
        switch tone {
        case .yellow: (0.70, 0.112, 80)
        case .orange: (0.60, 0.122, 56)
        case .red: (0.49, 0.122, 31)
        case .green: (0.50, 0.068, 128)
        case .purple: (0.41, 0.076, 312)
        case .blue: (0.45, 0.066, 244)
        }
    }

    private static func light(_ tone: Tone) -> (l: CGFloat, c: CGFloat, degrees: CGFloat) {
        switch tone {
        case .yellow: (0.87, 0.104, 84)
        case .orange: (0.80, 0.108, 62)
        case .red: (0.72, 0.114, 34)
        case .green: (0.79, 0.076, 130)
        case .purple: (0.73, 0.068, 312)
        case .blue: (0.77, 0.058, 244)
        }
    }

    private static func color(_ lch: (l: CGFloat, c: CGFloat, degrees: CGFloat)) -> NSColor {
        OKColor.okLCHToNSColor(OKColor.OKLCH(l: lch.l, c: lch.c, h: lch.degrees / 360), alpha: 1)
    }
}

/// One shape, placed in unit coordinates of its container. Centers near or
/// past 0 and 1 let a shape run over the edge.
///
/// Images: 0 starburst, 1 plus, 2 dry blob, 3 stippled dot, 4 cloud, 5 soft
/// dot, 6 spatter, 7 thick ring, 8 cross, 9 thin ring, 10 flower outline.
struct OnboardingShapePlacement {
    let imageIndex: Int
    let tone: OnboardingBackdropPalette.Tone
    let x: CGFloat
    let y: CGFloat
    /// Side length relative to the container's height.
    let size: CGFloat
    let rotation: Double

    /// Three masses hold the corners, a huge ring opens at the top left, and
    /// the small shapes step between them.
    static let backdrop: [OnboardingShapePlacement] = [
        shape(9, .orange, x: 0.04, y: 0.08, size: 1.36, rotation: 0),
        shape(4, .yellow, x: 0.05, y: 0.94, size: 0.78, rotation: -18),
        shape(0, .yellow, x: 0.97, y: 0.07, size: 0.66, rotation: 14),
        shape(7, .red, x: 0.95, y: 0.97, size: 0.84, rotation: 20),
        shape(6, .orange, x: 0.22, y: 0.80, size: 0.40, rotation: 30),
        shape(2, .green, x: 0.985, y: 0.50, size: 0.27, rotation: -12),
        shape(5, .purple, x: 0.23, y: 0.07, size: 0.21, rotation: 0),
        shape(8, .blue, x: 0.035, y: 0.45, size: 0.20, rotation: -10),
        shape(10, .red, x: 0.68, y: 0.05, size: 0.19, rotation: 24),
        shape(1, .green, x: 0.36, y: 0.965, size: 0.15, rotation: 16),
        shape(3, .blue, x: 0.63, y: 0.95, size: 0.17, rotation: 8),
        shape(5, .orange, x: 0.79, y: 0.12, size: 0.07, rotation: 0),
        shape(5, .purple, x: 0.88, y: 0.66, size: 0.06, rotation: 0),
    ]

    private static func shape(
        _ imageIndex: Int, _ tone: OnboardingBackdropPalette.Tone,
        x: CGFloat, y: CGFloat, size: CGFloat, rotation: Double
    ) -> OnboardingShapePlacement {
        OnboardingShapePlacement(imageIndex: imageIndex, tone: tone, x: x, y: y, size: size, rotation: rotation)
    }
}

/// Art background shapes over a base color. Each scene turns the shapes a
/// little and moves them along a small circle of their own, small shapes
/// farther than large ones; going back retraces the way.
struct OnboardingShapeField: View {
    let scene: Int

    @Environment(\.colorScheme) private var colorScheme
    @State private var images: [CGImage] = []

    /// The large ring spans more than the window's height.
    nonisolated private static let maxPixel = 1024

    var body: some View {
        let placements = OnboardingShapePlacement.backdrop
        GeometryReader { proxy in
            ZStack {
                Color(nsColor: OnboardingBackdropPalette.base(for: colorScheme))
                if !images.isEmpty {
                    ForEach(placements.indices, id: \.self) { index in
                        shape(placements[index], order: index, in: proxy.size)
                    }
                    .transition(.opacity)
                }
            }
        }
        .clipped()
        .motionAnimation(.backgroundTransition, value: scene)
        .motionAnimation(.contentReplacement, value: images.isEmpty)
        .task {
            let assets = BKThemeAssets.shared
            images = await Task.detached(priority: .userInitiated) {
                assets.shapes(maxPixel: Self.maxPixel)
            }.value.images
        }
    }

    private func shape(_ placement: OnboardingShapePlacement, order: Int, in size: CGSize) -> some View {
        let side = placement.size * size.height
        let angle = Double(scene) * 1.1 + Double(order) * 2.4
        let reach = size.height * 0.035 / (0.5 + placement.size)
        let turn = Double(scene) * (order.isMultiple(of: 2) ? 14 : -14)
        return Image(decorative: images[placement.imageIndex % images.count], scale: 1)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .foregroundStyle(Color(nsColor: OnboardingBackdropPalette.color(placement.tone, for: colorScheme)))
            .frame(width: side, height: side)
            .rotationEffect(.degrees(placement.rotation + turn))
            .position(
                x: placement.x * size.width + reach * cos(angle),
                y: placement.y * size.height + reach * sin(angle)
            )
    }
}
