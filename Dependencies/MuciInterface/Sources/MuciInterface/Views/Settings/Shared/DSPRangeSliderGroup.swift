//
//  DSPRangeSliderGroup.swift
//  myPlayer2
//
//  Shared column layout for the parameter rows of one settings block. Every
//  settings row, with or without a slider, reports its natural title width and
//  slider rows also report their value width; the block applies the widest
//  widths so the middle tracks share one column.
//

import MuciModels
import SwiftUI

/// Natural width of one slider row's label, including its optional info mark.
struct DSPRangeSliderLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Natural title width of a row without a slider, such as a switch or picker.
struct SettingsRowLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Natural width of a row's trailing numeric field or read-only value badge.
public struct DSPRangeTrailingWidthKey: PreferenceKey {
    public static var defaultValue: CGFloat = 0

    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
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

private struct DSPRangeCompactLabelColumnWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct DSPRangeTrailingColumnWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// Width of the leading label column supplied by the nearest settings
    /// block. `nil` keeps the row's natural label width.
    public var dspRangeSliderLabelColumnWidth: CGFloat? {
        get { self[DSPRangeSliderLabelColumnWidthKey.self] }
        set { self[DSPRangeSliderLabelColumnWidthKey.self] = newValue }
    }

    /// Widest label among the block's slider rows alone. The label column
    /// falls back towards it when the block is too narrow.
    public var dspRangeCompactLabelColumnWidth: CGFloat? {
        get { self[DSPRangeCompactLabelColumnWidthKey.self] }
        set { self[DSPRangeCompactLabelColumnWidthKey.self] = newValue }
    }

    /// Width of the trailing value column supplied by the nearest settings
    /// block. `nil` keeps the row's natural value width.
    public var dspRangeTrailingColumnWidth: CGFloat? {
        get { self[DSPRangeTrailingColumnWidthKey.self] }
        set { self[DSPRangeTrailingColumnWidthKey.self] = newValue }
    }
}

/// Measures the rows of one settings block and hands the shared columns back
/// to them. Widths stop here, so a card nested in a section keeps its own.
private struct SettingsParameterColumnsModifier: ViewModifier {
    @State private var sliderLabelWidth: CGFloat = 0
    @State private var rowLabelWidth: CGFloat = 0
    @State private var trailingWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.dspRangeSliderLabelColumnWidth, column(max(sliderLabelWidth, rowLabelWidth)))
            .environment(\.dspRangeCompactLabelColumnWidth, column(sliderLabelWidth))
            .environment(\.dspRangeTrailingColumnWidth, column(trailingWidth))
            .onPreferenceChange(DSPRangeSliderLabelWidthKey.self) { update($sliderLabelWidth, to: $0) }
            .onPreferenceChange(SettingsRowLabelWidthKey.self) { update($rowLabelWidth, to: $0) }
            .onPreferenceChange(DSPRangeTrailingWidthKey.self) { update($trailingWidth, to: $0) }
            .transformPreference(DSPRangeSliderLabelWidthKey.self) { $0 = 0 }
            .transformPreference(SettingsRowLabelWidthKey.self) { $0 = 0 }
            .transformPreference(DSPRangeTrailingWidthKey.self) { $0 = 0 }
    }

    private func column(_ width: CGFloat) -> CGFloat? {
        width > 0 ? width : nil
    }

    private func update(_ stored: Binding<CGFloat>, to width: CGFloat) {
        let next = max(0, width)
        if abs(next - stored.wrappedValue) > 0.5 {
            stored.wrappedValue = next
        }
    }
}

extension View {
    /// Makes this view one settings block: slider tracks inside it start after
    /// the widest row title it contains. `SettingsSection` applies it already.
    func settingsParameterColumns() -> some View {
        modifier(SettingsParameterColumnsModifier())
    }

    /// Counts the title of a row without a slider towards the block's label
    /// column. Apply it to the title together with its info mark.
    public func settingsRowLabelColumn() -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SettingsRowLabelWidthKey.self,
                    value: proxy.size.width.rounded(.up)
                )
            }
        )
    }
}

/// A settings block outside `SettingsSection`, such as a card inside one.
public struct DSPRangeSliderGroup<Content: View>: View {
    private let spacing: CGFloat?
    private let content: () -> Content

    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle

    public init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing ?? presentationStyle.groupSpacing) {
            content()
        }
        .settingsParameterColumns()
    }
}

/// Lays out label, track and value in one row. The track keeps a wide gap from
/// the label; in a narrow block the gap closes first, then the label column
/// gives up the room only rows without a slider asked for.
public struct DSPRangeRowLayout: Layout {
    /// Width of the block's label column; `nil` uses the label's own width.
    let labelColumn: CGFloat?
    let compactLabelColumn: CGFloat?
    let labelGap: CGFloat
    let compactLabelGap: CGFloat
    let trailingGap: CGFloat
    /// The track stays at least this long while the gap and column can yield.
    let comfortableTrack: CGFloat
    let minimumTrack: CGFloat

    public init(
        labelColumn: CGFloat?,
        compactLabelColumn: CGFloat?,
        scale: CGFloat
    ) {
        self.labelColumn = labelColumn
        self.compactLabelColumn = compactLabelColumn
        labelGap = 28 * scale
        compactLabelGap = 12 * scale
        trailingGap = 12 * scale
        comfortableTrack = 180 * scale
        minimumTrack = 72 * scale
    }

    private struct Columns {
        var label: CGFloat
        var gap: CGFloat
        var track: CGFloat
        var trailing: CGFloat
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let columns = resolvedColumns(width: proposal.width, subviews: subviews)
        let width = columns.label + columns.gap + columns.track + trailingGap + columns.trailing
        let extent = verticalExtent(columns, subviews: subviews)
        return CGSize(width: width, height: extent.above + extent.below)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let columns = resolvedColumns(width: bounds.width, subviews: subviews)
        let center = bounds.minY + verticalExtent(columns, subviews: subviews).above
        let trackX = bounds.minX + columns.label + columns.gap
        let origins = [bounds.minX, trackX, trackX + columns.track + trailingGap]
        for (index, width) in widths(columns).enumerated() {
            let proposal = ProposedViewSize(width: width, height: nil)
            let dimensions = subviews[index].dimensions(in: proposal)
            subviews[index].place(
                at: CGPoint(x: origins[index], y: center - dimensions[VerticalAlignment.center]),
                anchor: .topLeading,
                proposal: proposal
            )
        }
    }

    private func resolvedColumns(width: CGFloat?, subviews: Subviews) -> Columns {
        let trailing = subviews[2].sizeThatFits(.unspecified).width
        let natural = labelColumn ?? subviews[0].sizeThatFits(.unspecified).width
        let compact = min(natural, compactLabelColumn ?? natural)
        guard let width else {
            return Columns(label: natural, gap: labelGap, track: comfortableTrack, trailing: trailing)
        }

        let available = width - trailing - trailingGap
        var label = natural
        var gap = labelGap
        gap -= min(max(0, comfortableTrack - (available - label - gap)), labelGap - compactLabelGap)
        label -= min(max(0, comfortableTrack - (available - label - gap)), natural - compact)
        // Below this the title truncates rather than the slider disappearing.
        label = min(label, max(0, available - gap - minimumTrack))
        return Columns(label: label, gap: gap, track: max(minimumTrack, available - label - gap), trailing: trailing)
    }

    private func widths(_ columns: Columns) -> [CGFloat] {
        [columns.label, columns.track, columns.trailing]
    }

    /// Rows align on each part's own center guide, which for the track column
    /// is the track itself and not the scale below it.
    private func verticalExtent(_ columns: Columns, subviews: Subviews) -> (above: CGFloat, below: CGFloat) {
        var above: CGFloat = 0
        var below: CGFloat = 0
        for (index, width) in widths(columns).enumerated() {
            let dimensions = subviews[index].dimensions(in: ProposedViewSize(width: width, height: nil))
            let center = dimensions[VerticalAlignment.center]
            above = max(above, center)
            below = max(below, dimensions.height - center)
        }
        return (above, below)
    }
}

/// Middle column of a slider or meter row. The scale below the track can grow
/// the row naturally, while the label and value remain centered on the track
/// itself instead of on the track-plus-scale block.
public struct DSPRangeTrackColumn<Track: View, Scale: View>: View {
    let track: Track
    let scale: Scale
    let spacing: CGFloat

    @State private var trackHeight: CGFloat = 0

    public init(track: Track, scale: Scale, spacing: CGFloat) {
        self.track = track
        self.scale = scale
        self.spacing = spacing
    }

    public var body: some View {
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
