//
//  SkinSelectorRow.swift
//  myPlayer2
//
//  kmgccc_player - Horizontal scrolling skin card selector.
//

import MuciInterface
import MuciLibraryPages
import MuciSkins
import MuciTheme
import SwiftUI

/// Horizontal scrollable row of skin preview cards with edge fade masks.
struct SkinSelectorRow: View {
    let skins: [SkinOption]
    @Binding var selectedSkinID: String
    var cardSize: CGSize = CGSize(width: 104, height: 124)
    var cornerRadius: CGFloat = 12
    var titleFontSize: CGFloat = 11
    var itemSpacing: CGFloat = 10
    var edgePadding: CGFloat = 10
    var verticalPadding: CGFloat = 4
    var showsScrollButtons: Bool = true
    /// Adds per-card package menus and a trailing add card.
    var managesPackages: Bool = false
    /// Which scene a package preview outlines.
    var surface: SkinSurface = .window
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.settingsAppForegroundColors) private var appColors

    private var previewForeground: Color {
        if presentationStyle.usesUnifiedOverlayForeground { return presentationStyle.primaryTextColor }
        return appColors?.primary ?? .primary
    }
    @State private var packageActions = SkinPackageActionModel()

    var body: some View {
        if managesPackages {
            selector.modifier(SkinPackageActionDialogs(model: packageActions))
        } else {
            selector
        }
    }

    private var selector: some View {
        let selectionAccentColor = presentationStyle.skinSelectionAccent(themeStore)

        return HorizontalFadeScrollContainer(
            spacing: itemSpacing,
            fadeWidth: presentationStyle.scaled(12),
            verticalPadding: verticalPadding,
            leadingScrollPadding: edgePadding,
            trailingScrollPadding: edgePadding,
            showsEdgeFade: true,
            showsScrollButtons: showsScrollButtons,
            scrollButtonLeadingInset: max(
                presentationStyle.scaled(4),
                edgePadding - presentationStyle.scaled(4)
            ),
            scrollButtonTrailingInset: max(
                presentationStyle.scaled(4),
                edgePadding - presentationStyle.scaled(4)
            )
        ) {
            ForEach(skins) { skin in
                let selected = selectedSkinID == skin.id
                let card = SkinPreviewCard(
                    title: skin.name,
                    isSelected: selected,
                    sidebar: skin.sidebar,
                    cardSize: cardSize,
                    cornerRadius: cornerRadius,
                    titleFontSize: titleFontSize,
                    preview: {
                        SkinPreviewView(
                            skinID: skin.id,
                            surface: surface,
                            foreground: previewForeground,
                            accent: selectionAccentColor
                        )
                    },
                    action: { selectedSkinID = skin.id }
                )
                if managesPackages && skin.isCustomPackage {
                    card.contextMenuWithVisibleIcons {
                        SkinPackageCardMenu(skinID: skin.id, model: packageActions)
                    }
                } else {
                    card
                }
            }
            if managesPackages {
                SkinPackageAddCard(
                    model: packageActions,
                    cardWidth: cardSize.width,
                    cornerRadius: cornerRadius,
                    titleFontSize: titleFontSize
                )
            }
        }
    }
}
