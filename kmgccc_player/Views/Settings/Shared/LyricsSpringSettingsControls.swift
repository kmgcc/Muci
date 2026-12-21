//
//  LyricsSpringSettingsControls.swift
//  myPlayer2
//
//  kmgccc_player - Shared AMLL lyric spring controls
//

import SwiftUI

struct LyricsSpringSettingsControls: View {
    @Binding var duration: Double
    @Binding var bounce: Double
    @Binding var dynamicDuration: Bool

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.settingsAppForegroundColors) private var appColors

    var body: some View {
        VStack(alignment: .leading, spacing: presentationStyle.groupSpacing) {
            SettingsSwitchRow(
                title: "动态切行时长",
                isOn: $dynamicDuration,
                titleFont: presentationStyle.rowLabelFont,
                titleColor: presentationStyle.settingsPrimaryTextColor(appColors: appColors),
                info: "按行间停顿自动调整切行时长与回弹。"
            )

            DSPRangeSliderGroup(spacing: presentationStyle.groupSpacing) {
                DSPRangeSliderRow(
                    title: "持续时间",
                    value: $duration,
                    range: AppSettings.lyricSpringDurationRange,
                    step: 0.01,
                    unit: "",
                    fractionDigits: 2,
                    defaultValue: AppSettings.defaultLyricSpringDuration,
                    defaultMarkerColor: markerColor,
                    sliderStep: 0,
                    defaultSnapDistance: .infinity,
                    snapsDefaultOnlyWhileEditing: false
                )

                DSPRangeSliderRow(
                    title: "反弹",
                    value: $bounce,
                    range: AppSettings.lyricSpringBounceRange,
                    step: 0.01,
                    unit: "",
                    fractionDigits: 2,
                    defaultValue: AppSettings.defaultLyricSpringBounce,
                    defaultMarkerColor: markerColor,
                    sliderStep: 0,
                    defaultSnapDistance: .infinity,
                    snapsDefaultOnlyWhileEditing: false
                )
            }
        }
    }

    private var markerColor: Color {
        presentationStyle.valueTextColor(accentColor: themeStore.accentColor).opacity(0.85)
    }
}
