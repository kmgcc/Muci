//
//  MenuBarSettingsView.swift
//  myPlayer2
//
//  Native macOS menu bar settings.
//

import MotionKit
import MuciInterface
import MuciLibraryPages
import MuciModels
import MuciTheme
import SwiftUI

struct MenuBarSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle

    var body: some View {
        @Bindable var settings = settings

        VStack(alignment: .leading, spacing: presentationStyle.containerSpacing) {
            SettingsHeaderLabel("菜单栏", systemImage: "menubar.rectangle")

            // Group 1: Standalone enable toggle without section title.
            SettingsSection {
                SettingsSwitchRow(
                    title: "启用菜单栏",
                    isOn: $settings.menuBarEnabled,
                    info: "左键打开播放面板，按住 Option 点击播放或暂停，右键打开歌曲与窗口菜单。"
                )
            }
            .settingsSearchAnchor("menubar.general")

            if settings.menuBarEnabled {
                // Group 2: Identifier style + derived options, separated from content display.
                SettingsSection("标识与内容") {
                    VStack(alignment: .leading, spacing: 14) {
                        CapsulePicker(
                            label: "标识样式",
                            options: AppSettings.MenuBarIconStyle.allCases,
                            selection: $settings.menuBarIconStyle,
                            displayName: { $0.title }
                        )

                        if settings.menuBarIconStyle == .nymphaea {
                            HStack(alignment: .center, spacing: 14) {
                                CapsulePicker(
                                    label: "形态",
                                    options: AppSettings.MenuBarNymphaeaStyle.allCases,
                                    selection: $settings.menuBarNymphaeaStyle,
                                    displayName: { $0.title }
                                )
                                .frame(maxWidth: .infinity)

                                Divider()
                                    .frame(height: 18)

                                CapsulePicker(
                                    label: "配色",
                                    options: AppSettings.MenuBarNymphaeaColorMode.allCases,
                                    selection: $settings.menuBarNymphaeaColorMode,
                                    displayName: { $0.title }
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .transition(.opacity)

                            CapsulePicker(
                                label: "红点动效",
                                options: AppSettings.MenuBarNymphaeaDotEffect.allCases,
                                selection: $settings.menuBarNymphaeaDotEffect,
                                displayName: { $0.title },
                                info: "播放时，音频随鼓点明暗，呼吸缓慢起伏。"
                            )
                            .transition(.opacity)
                        }

                        if settings.menuBarIconStyle == .wordmark {
                            HStack(alignment: .center, spacing: 14) {
                                SettingsSwitchRow(
                                    title: "音频可视化",
                                    isOn: $settings.menuBarWordmarkAudioReactiveEnabled
                                )
                                .frame(maxWidth: .infinity)

                                Divider()
                                    .frame(height: 18)

                                CapsulePicker(
                                    label: "配色",
                                    options: AppSettings.MenuBarNymphaeaColorMode.allCases,
                                    selection: $settings.menuBarWordmarkColorMode,
                                    displayName: { $0.title }
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .transition(.opacity)
                        }

                        if settings.menuBarIconStyle == .spectrum {
                            HStack(alignment: .center, spacing: 14) {
                                SettingsSwitchRow(
                                    title: "音频可视化",
                                    isOn: $settings.menuBarSpectrumAudioReactiveEnabled
                                )
                                .frame(maxWidth: .infinity)

                                Divider()
                                    .frame(height: 18)

                                CapsulePicker(
                                    label: "配色",
                                    options: AppSettings.MenuBarSpectrumColorMode.allCases,
                                    selection: $settings.menuBarSpectrumColorMode,
                                    displayName: { $0.title }
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .transition(.opacity)
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            CapsulePicker(
                                label: "内容显示",
                                options: AppSettings.MenuBarDisplayMode.allCases,
                                selection: $settings.menuBarDisplayMode,
                                displayName: { $0.title }
                            )

                            // Settings are open in a focused window, so the choice shows no
                            // effect yet. The note stays in view instead of behind an info mark.
                            if settings.menuBarDisplayMode == .lyrics {
                                Text("切换到其他 App 后显示歌词，使用 Muci 时显示歌曲名称。")
                                    .settingsDescriptionStyle()
                                    .transition(.opacity)
                            }
                        }

                        if settings.menuBarDisplayMode == .iconOnly {
                            SettingsSwitchRow(
                                title: "切歌动态提示",
                                isOn: $settings.menuBarTrackChangeBannerEnabled,
                                info: "切换歌曲时在标识旁短暂展开显示新歌曲名称，数秒后自动收起。"
                            )
                            .transition(.opacity)
                        }
                    }
                    .motionAnimation(.control, value: settings.menuBarIconStyle)
                    .motionAnimation(.control, value: settings.menuBarDisplayMode)
                }
                .transition(.opacity)

                // Group 3: Capsule backdrop, fixed width, and width slider.
                SettingsSection("样式与宽度") {
                    VStack(alignment: .leading, spacing: 14) {
                        SettingsSwitchRow(
                            title: "菜单栏胶囊背景",
                            isOn: $settings.menuBarCapsuleBackgroundEnabled,
                            info: "在菜单栏常驻柔和的毛玻璃胶囊底板，提升复杂壁纸下的可读性。"
                        )

                        if settings.menuBarDisplayMode != .iconOnly {
                            SettingsSwitchRow(
                                title: "固定宽度",
                                isOn: $settings.menuBarFixedWidthEnabled,
                                info: "开启后菜单栏文字区域保持恒定宽度，切换歌词或歌曲时位置保持稳定。"
                            )
                            .transition(.opacity)

                            maxTextWidthRow(
                                selection: $settings.menuBarMaxTextWidth,
                                isFixedWidth: settings.menuBarFixedWidthEnabled
                            )
                            .transition(.opacity)
                        }
                    }
                    .motionAnimation(.control, value: settings.menuBarDisplayMode)
                    .motionAnimation(.control, value: settings.menuBarFixedWidthEnabled)
                }
                .transition(.opacity)

                if settings.menuBarDisplayMode != .iconOnly && !settings.menuBarFixedWidthEnabled {
                    SettingsSection {
                        MenuBarPositionGuideCard(
                            displayMode: settings.menuBarDisplayMode,
                            iconStyle: settings.menuBarIconStyle,
                            nymphaeaStyle: settings.menuBarNymphaeaStyle,
                            nymphaeaColorMode: settings.menuBarNymphaeaColorMode,
                            wordmarkColorMode: settings.menuBarWordmarkColorMode,
                            capsuleBackgroundEnabled: settings.menuBarCapsuleBackgroundEnabled
                        )
                    }
                    .transition(.opacity)
                }
            }

            SettingsSection("系统集成") {
                DockIconSwitchRow()
            }
            .settingsSearchAnchor("menubar.dock")
        }
        .motionAnimation(.layout, value: settings.menuBarEnabled)
        .motionAnimation(.layout, value: settings.menuBarDisplayMode)
        .motionAnimation(.layout, value: settings.menuBarFixedWidthEnabled)
    }

    private func maxTextWidthRow(selection: Binding<Double>, isFixedWidth: Bool) -> some View {
        DSPRangeSliderRow(
            title: isFixedWidth ? "宽度" : "文字最大宽度",
            value: selection,
            range: AppSettings.menuBarMaxTextWidthRange,
            step: 2,
            unit: "pt",
            fractionDigits: 0,
            defaultValue: AppSettings.defaultMenuBarMaxTextWidth,
            defaultMarkerColor: themeStore.accentColor.opacity(0.8),
            info: isFixedWidth
                ? "设定菜单栏文字区域的固定显示宽度；超出部分平滑滚动。"
                : "限制菜单栏中歌曲名称与歌词占用的最大宽度；超出后平滑滚动。"
        )
        .tint(themeStore.accentColor)
    }
}
