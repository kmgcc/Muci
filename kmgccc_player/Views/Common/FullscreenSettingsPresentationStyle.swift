//
//  FullscreenSettingsPresentationStyle.swift
//  kmgccc_player
//
//  Sizes and colours settings take in the window and over the fullscreen player.
//

import MuciTheme
import SwiftUI

struct FullscreenSettingsPresentationStyle: Equatable {
    let fullscreenScale: CGFloat
    let isCompact: Bool
    let overlayForegroundProfile: FullscreenOverlayForegroundProfile?
    let usesGlassSectionCards: Bool
    let usesMaterialSectionCards: Bool
    let glassMaterialStyle: LiquidGlassPillMaterialStyle
    let controlSize: ControlSize
    let panelSize: CGSize
    let panelCornerRadius: CGFloat
    let panelContentPadding: CGFloat
    let panelBottomPadding: CGFloat
    let closeButtonSize: CGFloat
    let containerSpacing: CGFloat
    let contentSpacing: CGFloat
    let groupPadding: CGFloat
    let groupSpacing: CGFloat
    let sectionSpacing: CGFloat
    let sectionCornerRadius: CGFloat
    let sectionLabelSpacing: CGFloat
    let scrollContentBottomPadding: CGFloat
    let headerIconSize: CGFloat
    let headerTitleFontSize: CGFloat
    let headerBottomPadding: CGFloat
    let tabHeight: CGFloat
    let sectionTitleFontSize: CGFloat
    let rowFontSize: CGFloat
    let rowValueFontSize: CGFloat
    let captionFontSize: CGFloat
    let compactInlineSpacing: CGFloat
    let rowSpacing: CGFloat
    let sliderBlockSpacing: CGFloat
    let sliderCaptionSpacing: CGFloat
    let dividerVerticalPadding: CGFloat
    let pickerWidth: CGFloat
    let compactPickerWidth: CGFloat
    let skinCardSize: CGSize
    let skinCornerRadius: CGFloat
    let skinTitleFontSize: CGFloat
    let skinItemSpacing: CGFloat
    let skinEdgePadding: CGFloat
    let skinVerticalPadding: CGFloat
    let skinContentInset: CGFloat
    let skinContentHorizontalPadding: CGFloat
    let skinContentVerticalPadding: CGFloat
    let skinContentSpacing: CGFloat
    let skinTitleMinHeight: CGFloat

    static let settingsWindow = FullscreenSettingsPresentationStyle(
        fullscreenScale: 1,
        isCompact: false,
        overlayForegroundProfile: nil,
        usesGlassSectionCards: false,
        usesMaterialSectionCards: false,
        glassMaterialStyle: .clear,
        controlSize: .regular,
        panelSize: CGSize(width: 660, height: 760),
        panelCornerRadius: 28,
        panelContentPadding: 20,
        panelBottomPadding: 16,
        closeButtonSize: 28,
        containerSpacing: 20,
        contentSpacing: 20,
        groupPadding: SettingsStyleTokens.groupPadding,
        groupSpacing: SettingsStyleTokens.groupSpacing,
        sectionSpacing: SettingsStyleTokens.sectionSpacing,
        sectionCornerRadius: SettingsStyleTokens.sectionCornerRadius,
        sectionLabelSpacing: 10,
        scrollContentBottomPadding: 0,
        headerIconSize: 20,
        headerTitleFontSize: 30,
        headerBottomPadding: 4,
        tabHeight: 26,
        sectionTitleFontSize: SettingsStyleTokens.sectionTitleFontSize,
        rowFontSize: SettingsStyleTokens.rowFontSize,
        rowValueFontSize: SettingsStyleTokens.rowValueFontSize,
        captionFontSize: SettingsStyleTokens.descriptionFontSize,
        compactInlineSpacing: SettingsStyleTokens.inlineSpacing,
        rowSpacing: 8,
        sliderBlockSpacing: 8,
        sliderCaptionSpacing: 6,
        dividerVerticalPadding: 4,
        pickerWidth: 220,
        compactPickerWidth: 140,
        skinCardSize: CGSize(width: 104, height: 124),
        skinCornerRadius: 12,
        skinTitleFontSize: 11,
        skinItemSpacing: 10,
        skinEdgePadding: 10,
        skinVerticalPadding: 4,
        skinContentInset: 4,
        skinContentHorizontalPadding: 8,
        skinContentVerticalPadding: 10,
        skinContentSpacing: 8,
        skinTitleMinHeight: 16
    )

    static func fullscreenOverlay(
        scale: CGFloat,
        foregroundProfile: FullscreenOverlayForegroundProfile
    ) -> FullscreenSettingsPresentationStyle {
        FullscreenSettingsPresentationStyle(
            fullscreenScale: scale,
            isCompact: true,
            overlayForegroundProfile: foregroundProfile,
            usesGlassSectionCards: false,
            usesMaterialSectionCards: true,
            glassMaterialStyle: .clear,
            controlSize: adaptiveControlSize(for: scale),
            // Narrower + slightly shorter to stay out of the Mini Player's way.
            panelSize: CGSize(width: 560 * scale, height: 690 * scale),
            panelCornerRadius: 30 * scale,
            panelContentPadding: 20 * scale,
            panelBottomPadding: 16 * scale,
            closeButtonSize: 30 * scale,
            containerSpacing: 12 * scale,
            contentSpacing: 12 * scale,
            // Slightly larger horizontal padding inside each section for stability.
            groupPadding: 14 * scale,
            groupSpacing: 10 * scale,
            sectionSpacing: 10 * scale,
            sectionCornerRadius: 18 * scale,
            sectionLabelSpacing: 8 * scale,
            scrollContentBottomPadding: 12 * scale,
            headerIconSize: 18 * scale,
            headerTitleFontSize: 22 * scale,
            headerBottomPadding: 2 * scale,
            tabHeight: 30 * scale,
            sectionTitleFontSize: 14 * scale,
            rowFontSize: 13.5 * scale,
            rowValueFontSize: 13 * scale,
            captionFontSize: 11.5 * scale,
            compactInlineSpacing: 10 * scale,
            rowSpacing: 8 * scale,
            sliderBlockSpacing: 7 * scale,
            sliderCaptionSpacing: 4 * scale,
            dividerVerticalPadding: 3 * scale,
            pickerWidth: 250 * scale,
            compactPickerWidth: 158 * scale,
            skinCardSize: CGSize(width: 122 * scale, height: 136 * scale),
            skinCornerRadius: 14 * scale,
            skinTitleFontSize: 12 * scale,
            skinItemSpacing: 10 * scale,
            skinEdgePadding: 8 * scale,
            skinVerticalPadding: 2 * scale,
            skinContentInset: 5 * scale,
            skinContentHorizontalPadding: 10 * scale,
            skinContentVerticalPadding: 11 * scale,
            skinContentSpacing: 8 * scale,
            skinTitleMinHeight: 18 * scale
        )
    }

    var sectionTitleFont: Font {
        .system(size: sectionTitleFontSize, weight: .semibold)
    }

    var rowLabelFont: Font {
        .system(size: rowFontSize, weight: .medium)
    }

    var rowValueFont: Font {
        .system(size: rowValueFontSize, weight: .medium, design: .monospaced)
    }

    var captionFont: Font {
        .system(size: captionFontSize)
    }

    var usesCustomSectionCards: Bool {
        usesGlassSectionCards || usesMaterialSectionCards
    }

    var scaledHairlineWidth: CGFloat {
        scaled(0.5)
    }

    func scaled(_ value: CGFloat) -> CGFloat {
        isCompact ? value * fullscreenScale : value
    }

    var primaryTextColor: Color {
        overlayForegroundProfile?.primaryColor ?? .primary
    }

    var secondaryTextColor: Color {
        overlayForegroundProfile?.secondaryColor ?? .secondary
    }

    var tertiaryTextColor: Color {
        overlayForegroundProfile?.tertiaryColor ?? Color.secondary.opacity(0.78)
    }

    var usesUnifiedOverlayForeground: Bool {
        overlayForegroundProfile != nil
    }

    var overlayColorScheme: ColorScheme? {
        overlayForegroundProfile?.colorScheme
    }

    var surfaceTintColor: Color {
        guard let overlayForegroundProfile else { return .clear }
        return overlayForegroundProfile.isDarkForeground ? .white : .black
    }

    func selectedTextColor(accentColor: Color) -> Color {
        usesUnifiedOverlayForeground ? primaryTextColor : accentColor
    }

    func valueTextColor(accentColor: Color) -> Color {
        usesUnifiedOverlayForeground ? primaryTextColor : accentColor
    }

    func skinTitleColor(selected: Bool, accentColor: Color, colorScheme: ColorScheme) -> Color {
        if usesUnifiedOverlayForeground {
            return selected ? primaryTextColor : secondaryTextColor
        }
        return selected ? accentColor : Color.primary.opacity(colorScheme == .dark ? 0.72 : 0.70)
    }

    private static func adaptiveControlSize(for scale: CGFloat) -> ControlSize {
        switch scale {
        case ..<0.78:
            return .mini
        case ..<0.98:
            return .small
        case ..<1.28:
            return .regular
        case ..<1.62:
            return .large
        default:
            return .extraLarge
        }
    }
}

private struct FullscreenSettingsPresentationStyleKey: EnvironmentKey {
    static let defaultValue = FullscreenSettingsPresentationStyle.settingsWindow
}

extension EnvironmentValues {
    var fullscreenSettingsPresentationStyle: FullscreenSettingsPresentationStyle {
        get { self[FullscreenSettingsPresentationStyleKey.self] }
        set { self[FullscreenSettingsPresentationStyleKey.self] = newValue }
    }
}
