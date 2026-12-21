//
//  DSPRangeSliderGroup.swift
//  myPlayer2
//
//  Shared column layout for a group of parameter slider rows. Every row
//  reports its natural label width; the group applies the widest label as a
//  fixed leading column so the sliders start on the same vertical line.
//

import SwiftUI

/// Natural width of one slider row's label, including its optional info mark.
struct DSPRangeSliderLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DSPRangeSliderLabelColumnWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// Width of the leading label column supplied by the nearest
    /// `DSPRangeSliderGroup`. `nil` keeps the row's natural label width.
    var dspRangeSliderLabelColumnWidth: CGFloat? {
        get { self[DSPRangeSliderLabelColumnWidthKey.self] }
        set { self[DSPRangeSliderLabelColumnWidthKey.self] = newValue }
    }
}

/// Groups slider rows that belong to one settings group. Non-slider rows may
/// live inside the group; only `DSPRangeSliderRow` labels participate in the
/// width calculation.
struct DSPRangeSliderGroup<Content: View>: View {
    private let spacing: CGFloat?
    private let content: () -> Content

    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @State private var labelColumnWidth: CGFloat = 0

    init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing ?? presentationStyle.groupSpacing) {
            content()
        }
        .environment(
            \.dspRangeSliderLabelColumnWidth,
            labelColumnWidth > 0 ? labelColumnWidth : nil
        )
        .onPreferenceChange(DSPRangeSliderLabelWidthKey.self) { width in
            let next = max(0, width)
            if abs(next - labelColumnWidth) > 0.5 {
                labelColumnWidth = next
            }
        }
    }
}
