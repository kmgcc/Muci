//
//  DSPRangeSliderGroup.swift
//  myPlayer2
//
//  Shared column layout for a group of parameter slider or meter rows. Every
//  row reports its natural leading label and trailing value widths; the group
//  applies the widest widths so the middle tracks share one column.
//

import SwiftUI

/// Natural width of one slider row's label, including its optional info mark.
struct DSPRangeSliderLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Natural width of a row's trailing numeric field or read-only value badge.
struct DSPRangeTrailingWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Measured height of the track/bar in a row's middle column.
struct DSPRangeTrackHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DSPRangeSliderLabelColumnWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct DSPRangeTrailingColumnWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// Width of the leading label column supplied by the nearest
    /// `DSPRangeSliderGroup`. `nil` keeps the row's natural label width.
    var dspRangeSliderLabelColumnWidth: CGFloat? {
        get { self[DSPRangeSliderLabelColumnWidthKey.self] }
        set { self[DSPRangeSliderLabelColumnWidthKey.self] = newValue }
    }

    /// Width of the trailing value column supplied by the nearest
    /// `DSPRangeSliderGroup`. `nil` keeps the row's natural value width.
    var dspRangeTrailingColumnWidth: CGFloat? {
        get { self[DSPRangeTrailingColumnWidthKey.self] }
        set { self[DSPRangeTrailingColumnWidthKey.self] = newValue }
    }
}

/// Groups parameter rows that belong to one settings group. Non-row content
/// may live inside the group; only rows that report label/value widths
/// participate in the shared columns.
struct DSPRangeSliderGroup<Content: View>: View {
    private let spacing: CGFloat?
    private let content: () -> Content

    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @State private var labelColumnWidth: CGFloat = 0
    @State private var trailingColumnWidth: CGFloat = 0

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
        .environment(
            \.dspRangeTrailingColumnWidth,
            trailingColumnWidth > 0 ? trailingColumnWidth : nil
        )
        .onPreferenceChange(DSPRangeSliderLabelWidthKey.self) { width in
            let next = max(0, width)
            if abs(next - labelColumnWidth) > 0.5 {
                labelColumnWidth = next
            }
        }
        .onPreferenceChange(DSPRangeTrailingWidthKey.self) { width in
            let next = max(0, width)
            if abs(next - trailingColumnWidth) > 0.5 {
                trailingColumnWidth = next
            }
        }
    }
}

/// Middle column of a slider or meter row. The scale below the track can grow
/// the row naturally, while the label and value remain centered on the track
/// itself instead of on the track-plus-scale block.
struct DSPRangeTrackColumn<Track: View, Scale: View>: View {
    let track: Track
    let scale: Scale
    let spacing: CGFloat

    @State private var trackHeight: CGFloat = 0

    init(track: Track, scale: Scale, spacing: CGFloat) {
        self.track = track
        self.scale = scale
        self.spacing = spacing
    }

    var body: some View {
        VStack(spacing: spacing) {
            track
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: DSPRangeTrackHeightKey.self,
                            value: proxy.size.height.rounded(.up)
                        )
                    }
                )

            scale
        }
        .frame(maxWidth: .infinity)
        .alignmentGuide(VerticalAlignment.center) { _ in trackHeight / 2 }
        .onPreferenceChange(DSPRangeTrackHeightKey.self) { height in
            let next = max(0, height)
            if abs(next - trackHeight) > 0.5 {
                trackHeight = next
            }
        }
    }
}
