import MuciTheme
import SwiftUI

public struct SettingsCapsuleStyle {
    public let presentation: FullscreenSettingsPresentationStyle
    public let appColors: SettingsAppForegroundColors?
    public let accentColor: Color

    public nonisolated init(
        presentation: FullscreenSettingsPresentationStyle,
        appColors: SettingsAppForegroundColors?,
        accentColor: Color
    ) {
        self.presentation = presentation
        self.appColors = appColors
        self.accentColor = accentColor
    }

    public var labelFont: Font { .system(size: presentation.scaled(12)) }
    public var segmentHeight: CGFloat { presentation.scaled(24) }
    public var trackInset: CGFloat { presentation.scaled(3) }

    public var selectedColor: Color {
        presentation.settingsSelectedTextColor(accentColor: accentColor, appColors: appColors)
    }

    public var unselectedColor: Color {
        presentation.settingsSecondaryTextColor(appColors: appColors)
    }

    public var trackColor: Color {
        presentation.settingsSegmentedTrackColor(appColors: appColors)
    }

    public var knobColor: Color { selectedColor.opacity(0.18) }
}

/// A borderless segmented control for settings rows.
public struct SettingsCapsuleSelector<Selection: Hashable>: View {
    let options: [Selection]
    @Binding var selection: Selection
    var accentColor: Color? = nil
    let title: (Selection) -> String

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentation
    @Environment(\.settingsAppForegroundColors) private var appColors

    public init(
        options: [Selection],
        selection: Binding<Selection>,
        accentColor: Color? = nil,
        title: @escaping (Selection) -> String
    ) {
        self.options = options
        self._selection = selection
        self.accentColor = accentColor
        self.title = title
    }

    public var body: some View {
        let style = SettingsCapsuleStyle(
            presentation: presentation,
            appColors: appColors,
            accentColor: accentColor ?? themeStore.accentColor
        )

        SlidingSelector(
            segments: options,
            selection: $selection,
            hSpacing: 0,
            background: { Color.clear },
            knob: { Capsule().fill(style.knobColor) },
            content: { option, isSelected in
                Text(title(option))
                    .font(style.labelFont)
                    .foregroundStyle(isSelected ? style.selectedColor : style.unselectedColor)
                    .lineLimit(1)
                    .padding(.horizontal, presentation.scaled(10))
                    .frame(minWidth: presentation.scaled(44))
                    .frame(height: style.segmentHeight)
                    .accessibilityValue(Text(isSelected ? "已选择" : "未选择"))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        )
        .padding(style.trackInset)
        .background(Capsule().fill(style.trackColor))
        .fixedSize(horizontal: true, vertical: false)
    }
}
