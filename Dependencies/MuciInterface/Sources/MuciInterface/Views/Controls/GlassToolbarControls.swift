//
//  GlassToolbarControls.swift
//  myPlayer2
//
//  Liquid Glass toolbar controls (macOS 26)
//  - Glass is background only; content stays crisp above it.
//

import MotionKit
import MuciTheme
import SwiftUI

/// Base icon button with Liquid Glass background and crisp foreground content.
public struct GlassIconButtonLabel: View {
    public enum SurfaceVariant: Equatable {
        case defaultToolbar
        case sidebarBottom
        case systemToolbar
    }

    let systemImage: String
    let size: CGFloat
    let iconSize: CGFloat
    let isPrimary: Bool
    let surfaceVariant: SurfaceVariant
    let iconBlendMode: BlendMode?
    let iconColorOverride: Color?

    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    init(
        systemImage: String,
        size: CGFloat,
        iconSize: CGFloat,
        isPrimary: Bool,
        surfaceVariant: SurfaceVariant,
        iconBlendMode: BlendMode? = nil,
        iconColorOverride: Color? = nil
    ) {
        self.systemImage = systemImage
        self.size = size
        self.iconSize = iconSize
        self.isPrimary = isPrimary
        self.surfaceVariant = surfaceVariant
        self.iconBlendMode = iconBlendMode
        self.iconColorOverride = iconColorOverride
    }

    public var body: some View {
        Group {
            if surfaceVariant == .sidebarBottom {
                // SidebarSetBar owns the capsule shared by adjacent button segments.
                iconContent
                    .frame(width: size, height: size)
                    .contentShape(Rectangle())
            } else if surfaceVariant == .systemToolbar {
                iconContent
                    .frame(width: size, height: size)
                    .contentShape(Circle())
                    .background(systemToolbarCircleBackground)
            } else {
                iconContent
                    .frame(width: size, height: size)
                    .contentShape(Circle())
                    .liquidGlassCircle(
                        colorScheme: colorScheme,
                        accentColor: nil as Color?
                    )
            }
        }
    }

    private var iconForeground: Color {
        if isPrimary {
            return themeStore.accentColor
        }
        return themeStore.accentColor.opacity(colorScheme == .dark ? 0.88 : 0.80)
    }

    @ViewBuilder
    private var iconContent: some View {
        if let iconBlendMode {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(iconColorOverride ?? iconForeground)
                .compositingGroup()
                .blendMode(iconBlendMode)
        } else {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(iconColorOverride ?? iconForeground)
        }
    }

    private var systemToolbarCircleBackground: some View {
        Circle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.045))
            .overlay {
                Circle()
                    .strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
    }
}

/// Base icon button with Liquid Glass background and crisp foreground content.
public struct GlassIconButton: View {
    let systemImage: String
    let size: CGFloat
    let iconSize: CGFloat
    let isPrimary: Bool
    let iconBlendMode: BlendMode?
    let iconColorOverride: Color?
    let help: LocalizedStringKey?
    let surfaceVariant: GlassIconButtonLabel.SurfaceVariant
    let action: () -> Void

    public init(
        systemImage: String,
        size: CGFloat,
        iconSize: CGFloat,
        isPrimary: Bool,
        iconBlendMode: BlendMode? = nil,
        iconColorOverride: Color? = nil,
        help: LocalizedStringKey? = nil,
        surfaceVariant: GlassIconButtonLabel.SurfaceVariant = .defaultToolbar,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.size = size
        self.iconSize = iconSize
        self.isPrimary = isPrimary
        self.iconBlendMode = iconBlendMode
        self.iconColorOverride = iconColorOverride
        self.help = help
        self.surfaceVariant = surfaceVariant
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            GlassIconButtonLabel(
                systemImage: systemImage,
                size: size,
                iconSize: iconSize,
                isPrimary: isPrimary,
                surfaceVariant: surfaceVariant,
                iconBlendMode: iconBlendMode,
                iconColorOverride: iconColorOverride
            )
        }
        .buttonStyle(.plain)
        .help(help ?? "")
        .accessibilityLabel(help != nil ? Text(help!) : Text(systemImage))
    }
}
