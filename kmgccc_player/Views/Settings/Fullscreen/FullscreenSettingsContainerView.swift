//
//  FullscreenSettingsContainerView.swift
//  myPlayer2
//
//  kmgccc_player - Fullscreen Playback Settings with Tab Navigation
//

import MuciInterface
import MuciLibraryPages
import MuciPlayer
import MuciTheme
import PopupKit
import SwiftUI

private struct FullscreenSettingsGlassGroupBoxStyle: GroupBoxStyle {
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: presentationStyle.sectionLabelSpacing) {
            configuration.label
            configuration.content
        }
        .padding(presentationStyle.groupPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
            .fill(Color.clear)
        )
        .liquidGlassRect(
            cornerRadius: presentationStyle.sectionCornerRadius,
            colorScheme: colorScheme,
            accentColor: nil,
            prominence: .standard,
            materialStyle: presentationStyle.glassMaterialStyle,
            isFloating: false
        )
        .overlay(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
            .fill(presentationStyle.primaryTextColor.opacity(presentationStyle.usesUnifiedOverlayForeground ? 0.018 : 0.01))
            .allowsHitTesting(false)
        )
        .clipShape(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
        )
    }
}

private struct FullscreenSettingsMaterialGroupBoxStyle: GroupBoxStyle {
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: presentationStyle.sectionLabelSpacing) {
            configuration.label
            configuration.content
        }
        .padding(presentationStyle.groupPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
            .fill(.ultraThinMaterial)
            .overlay(
                // Keep the Ultra Thin Material, then add one polarity-aware
                // tint layer so every nested section follows the same ink mode.
                RoundedRectangle(
                    cornerRadius: presentationStyle.sectionCornerRadius,
                    style: .continuous
                )
                .fill(presentationStyle.surfaceTintColor.opacity(0.10))
            )
        )
        .overlay(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
            .strokeBorder(
                presentationStyle.primaryTextColor.opacity(0.10),
                lineWidth: presentationStyle.scaledHairlineWidth
            )
            .allowsHitTesting(false)
        )
        .clipShape(
            RoundedRectangle(
                cornerRadius: presentationStyle.sectionCornerRadius,
                style: .continuous
            )
        )
    }
}

/// Container view for Fullscreen settings with "皮肤" and "歌词" tabs.
struct FullscreenSettingsContainerView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.settingsAppForegroundColors) private var appColors
    @Environment(\.settingsSearchRequest) private var searchRequest

    let presentationStyle: FullscreenSettingsPresentationStyle
    let embedsScrollView: Bool

    @State private var selectedTab = 0
    private let tabs = ["皮肤", "歌词"]

    init(
        presentationStyle: FullscreenSettingsPresentationStyle = .settingsWindow,
        embedsScrollView: Bool = false
    ) {
        self.presentationStyle = presentationStyle
        self.embedsScrollView = embedsScrollView
    }

    var body: some View {
        Group {
            if presentationStyle.usesGlassSectionCards {
                containerBody
                    .groupBoxStyle(FullscreenSettingsGlassGroupBoxStyle())
            } else if presentationStyle.usesMaterialSectionCards {
                containerBody
                    .groupBoxStyle(FullscreenSettingsMaterialGroupBoxStyle())
            } else {
                containerBody
            }
        }
        .onChange(of: searchRequest, initial: true) { _, request in
            if request?.category == .fullscreen, let tab = request?.tab { selectedTab = tab }
        }
    }

    /// The scroller sits in the panel's own margin.
    private var scrollbarGutter: CGFloat {
        min(ScrollbarGutter.width, presentationStyle.panelContentPadding)
    }

    private var containerBody: some View {
        VStack(alignment: .leading, spacing: presentationStyle.containerSpacing) {
            SettingsHeaderLabel("全屏播放", systemImage: "arrow.up.left.and.arrow.down.right")

            SettingsTabSelector(tabs: tabs, selectedTab: $selectedTab, fillsWidth: true)

            if embedsScrollView {
                ScrollView(.vertical) {
                    tabContent
                        .padding(.bottom, presentationStyle.scrollContentBottomPadding)
                        .scrollbarContentInset(scrollbarGutter)
                }
                .scrollbarViewport(outset: scrollbarGutter)
            } else {
                tabContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(presentationStyle.settingsPrimaryTextColor(appColors: appColors))
        .tint(
            presentationStyle.usesUnifiedOverlayForeground
                ? presentationStyle.primaryTextColor
                : themeStore.accentColor
        )
        .controlSize(presentationStyle.controlSize)
        .environment(\.fullscreenSettingsPresentationStyle, presentationStyle)
        .environmentObject(themeStore)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case 0:
            FullscreenSkinTabView()
        case 1:
            FullscreenLyricsTabView()
        default:
            FullscreenSkinTabView()
        }
    }
}
