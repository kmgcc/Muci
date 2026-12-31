//
//  AudioVisualizationSelectorRow.swift
//  myPlayer2
//

import MotionKit
import MuciInterface
import MuciTheme
import SwiftUI

public struct AudioVisualizationSelectorRow: View {
    let title: String
    @Binding var selection: AudioVisualizationKind
    /// Mini Player sizes its LED meter from the available width, so it has no
    /// meaningful count choice to offer.
    var showsLEDCount: Bool = true
    /// Mini Player spectrum width follows its available space, so only skin
    /// surfaces offer a capsule count.
    var showsSpectrumCount: Bool = true

    @AppStorage(SkinSpectrumBandCount.storageKey)
    private var spectrumBandCount = SkinSpectrumBandCount.defaultValue

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.settingsAppForegroundColors) private var appColors

    public init(
        title: String,
        selection: Binding<AudioVisualizationKind>,
        showsLEDCount: Bool = true,
        showsSpectrumCount: Bool = true
    ) {
        self.title = title
        self._selection = selection
        self.showsLEDCount = showsLEDCount
        self.showsSpectrumCount = showsSpectrumCount
    }

    private var knobColor: Color {
        if presentationStyle.usesMaterialSectionCards {
            return presentationStyle.primaryTextColor
        }
        return themeStore.accentColor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: presentationStyle.groupSpacing) {
            selectorRow

            // LED rows belong to the LED choice and appear only with it.
            if selection == .led {
                LEDMeterSettingsView(showsCount: showsLEDCount)
                    .transition(.opacity)
            }

            if selection == .spectrum && showsSpectrumCount {
                spectrumCountRow
                    .transition(.opacity)
            }
        }
        .motionAnimation(.microInteraction, value: selection == .led)
        .motionAnimation(.microInteraction, value: selection == .spectrum && showsSpectrumCount)
    }

    private var spectrumCountRow: some View {
        let range = SkinSpectrumBandCount.range
        return DSPRangeSliderRow(
            title: "段数",
            value: Binding(
                get: { Double(SkinSpectrumBandCount.clamped(spectrumBandCount)) },
                set: { spectrumBandCount = SkinSpectrumBandCount.clamped(Int($0.rounded())) }
            ),
            range: Double(range.lowerBound)...Double(range.upperBound),
            step: 1,
            unit: "",
            fractionDigits: 0
        )
        .tint(knobColor)
        .padding(.leading, presentationStyle.scaled(14))
    }

    private var selectorRow: some View {
        HStack(spacing: presentationStyle.compactInlineSpacing) {
            Text(title)
                .font(presentationStyle.rowLabelFont)
                .foregroundStyle(presentationStyle.settingsPrimaryTextColor(appColors: appColors))
                .settingsRowLabelColumn()
            Spacer()
            SettingsCapsuleSelector(
                options: AudioVisualizationKind.allCases,
                selection: $selection,
                title: \.displayName
            )
        }
    }
}
