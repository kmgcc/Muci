//
//  DSPRangeSliderRow.swift
//  myPlayer2
//
//  Shared parameter row. The slider fills the space between the label and value.
//

import Foundation
import MuciModels
import SwiftUI

/// Shared parameter row. The slider fills the space between the label and value.
/// Rows in one `SettingsSection` share a label column; a card inside a section
/// wraps its rows in `DSPRangeSliderGroup` to keep a column of its own.
public struct DSPRangeSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var unit: String = "dB"
    var fractionDigits: Int = 1
    var freeRange: ClosedRange<Double>? = nil
    var defaultValue: Double? = nil
    var defaultMarkerColor: Color = .secondary
    /// Supplementary note shown from an info mark beside the title.
    var info: String? = nil
    var onCommit: (() -> Void)? = nil
    /// Optional display formatter for signed or otherwise specialized numbers.
    var numberFormatter: ((Double) -> String)? = nil
    /// Overrides the slider's coarse step without changing the number field's
    /// fine step. `nil` derives a coarse step from the range; pass 0 to keep
    /// the slider continuous.
    var sliderStep: Double? = nil
    /// Replaces the row's clamped slider binding, for custom detents or haptics.
    var customSliderBinding: Binding<Double>? = nil
    /// `nil` keeps the existing default of `step * 0.75`.
    var defaultSnapDistance: Double? = nil
    var snapsDefaultOnlyWhileEditing: Bool = true
    /// Optional marks or scale drawn directly below the slider track.
    var sliderDecoration: AnyView? = nil

    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.dspRangeSliderLabelColumnWidth) private var labelColumnWidth
    @Environment(\.dspRangeCompactLabelColumnWidth) private var compactLabelColumnWidth
    @Environment(\.dspRangeTrailingColumnWidth) private var trailingColumnWidth

    public init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        unit: String = "dB",
        fractionDigits: Int = 1,
        freeRange: ClosedRange<Double>? = nil,
        defaultValue: Double? = nil,
        defaultMarkerColor: Color = .secondary,
        info: String? = nil,
        onCommit: (() -> Void)? = nil,
        numberFormatter: ((Double) -> String)? = nil,
        sliderStep: Double? = nil,
        customSliderBinding: Binding<Double>? = nil,
        defaultSnapDistance: Double? = nil,
        snapsDefaultOnlyWhileEditing: Bool = true,
        sliderDecoration: AnyView? = nil
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.unit = unit
        self.fractionDigits = fractionDigits
        self.freeRange = freeRange
        self.defaultValue = defaultValue
        self.defaultMarkerColor = defaultMarkerColor
        self.info = info
        self.onCommit = onCommit
        self.numberFormatter = numberFormatter
        self.sliderStep = sliderStep
        self.customSliderBinding = customSliderBinding
        self.defaultSnapDistance = defaultSnapDistance
        self.snapsDefaultOnlyWhileEditing = snapsDefaultOnlyWhileEditing
        self.sliderDecoration = sliderDecoration
    }

    public var body: some View {
        DSPRangeRowLayout(
            labelColumn: labelColumnWidth,
            compactLabelColumn: compactLabelColumnWidth,
            scale: presentationStyle.scaled(1)
        ) {
            label

            DSPRangeTrackColumn(
                track: slider
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(title)
                    .accessibilityValue(Text(accessibilityValue)),
                scale: sliderDecoration ?? AnyView(EmptyView()),
                spacing: presentationStyle.scaled(3)
            )

            trailingField
        }
    }

    private var naturalTrailingField: some View {
        ScrubbableNumberField(
            value: $value,
            range: range,
            step: step,
            unit: unit,
            fractionDigits: fractionDigits,
            alignment: .trailing,
            freeRange: freeRange,
            onCommit: onCommit,
            numberFormatter: numberFormatter
        )
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .accessibilityLabel(title)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: DSPRangeTrailingWidthKey.self,
                    value: proxy.size.width.rounded(.up)
                )
            }
        )
    }

    @ViewBuilder
    private var trailingField: some View {
        if let trailingColumnWidth {
            naturalTrailingField.frame(width: trailingColumnWidth, alignment: .trailing)
        } else {
            naturalTrailingField
        }
    }

    private var label: some View {
        DSPRangeSliderLabel(title: title, info: info)
            .background(DSPRangeSliderLabelWidthProbe(title: title, info: info))
    }

    @ViewBuilder
    private var slider: some View {
        if let defaultValue {
            DefaultSnappingSlider(
                value: effectiveSliderBinding,
                range: range,
                defaultValue: defaultValue,
                markerColor: defaultMarkerColor,
                // Keep the neighboring steps reachable when dragging slowly past the default.
                maxSnapDistance: defaultSnapDistance ?? step * 0.75,
                snapsOnlyWhileEditing: snapsDefaultOnlyWhileEditing,
                editingChanged: sliderEditingChanged,
                step: resolvedSliderStep > 0 ? resolvedSliderStep : nil
            )
        } else if resolvedSliderStep > 0 {
            Slider(
                value: effectiveSliderBinding,
                in: range,
                step: resolvedSliderStep,
                onEditingChanged: sliderEditingChanged
            )
        } else {
            Slider(value: effectiveSliderBinding, in: range, onEditingChanged: sliderEditingChanged)
        }
    }

    private var resolvedSliderStep: Double {
        sliderStep ?? Self.defaultSliderStep(for: range, fieldStep: step)
    }

    /// Parameter sliders are coarse controls; the scrubbable number field keeps
    /// the caller's fine step. Aim for roughly two dozen positions and round to
    /// a familiar 1/2/5 × 10ⁿ step so the ticks stay readable.
    private static func defaultSliderStep(
        for range: ClosedRange<Double>,
        fieldStep: Double
    ) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span.isFinite, span > 0,
              fieldStep.isFinite, fieldStep > 0 else { return fieldStep }

        let target = span / 24
        let magnitude = pow(10, floor(log10(target)))
        let normalized = target / magnitude
        let multiplier: Double
        if normalized <= 1 {
            multiplier = 1
        } else if normalized <= 2 {
            multiplier = 2
        } else if normalized <= 5 {
            multiplier = 5
        } else {
            multiplier = 10
        }
        return max(multiplier * magnitude, fieldStep)
    }

    private var effectiveSliderBinding: Binding<Double> {
        customSliderBinding ?? sliderBinding
    }

    private var accessibilityValue: String {
        // A custom slider may count in other units than the value.
        let bounds = customSliderBinding == nil ? range : freeRange ?? range
        let displayed = min(max(value, bounds.lowerBound), bounds.upperBound)
        let number = numberFormatter?(displayed) ?? displayed.formatted(
            .number.grouping(.never).precision(.fractionLength(fractionDigits))
        )
        return unit.isEmpty ? number : "\(number) \(unit)"
    }

    private func sliderEditingChanged(_ isEditing: Bool) {
        if !isEditing { onCommit?() }
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { min(max(value, range.lowerBound), range.upperBound) },
            set: { raw in
                let next: Double
                if raw == defaultValue {
                    // A declared default can fall between regular steps.
                    next = raw
                } else if resolvedSliderStep == 0 {
                    next = min(max(raw, range.lowerBound), range.upperBound)
                } else {
                    next = ScrubbableNumberField.quantize(
                        raw,
                        range: range,
                        step: resolvedSliderStep,
                        fractionDigits: fractionDigits
                    )
                }
                if next != value { value = next }
            }
        )
    }
}

/// Title and optional info mark rendered together so the group measures the
/// exact leading block that the row lays out.
public struct DSPRangeSliderLabel: View {
    public let title: String
    public let info: String?

    public init(title: String, info: String?) {
        self.title = title
        self.info = info
    }

    public var body: some View {
        Text(title)
            .settingsRowLabelStyle()
            .lineLimit(1)
            .truncationMode(.tail)
            .help(title)
            .settingsInfoHint(info)
    }
}

/// Hidden copy used only for measuring the label's natural, unconstrained
/// width. It sits in the row label's background, so it never occupies layout
/// space or receives input.
public struct DSPRangeSliderLabelWidthProbe: View {
    public let title: String
    public let info: String?

    public init(title: String, info: String?) {
        self.title = title
        self.info = info
    }

    public var body: some View {
        DSPRangeSliderLabel(title: title, info: info)
            .fixedSize(horizontal: true, vertical: false)
            .hidden()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: DSPRangeSliderLabelWidthKey.self,
                        value: proxy.size.width.rounded(.up)
                    )
                }
            )
    }
}
