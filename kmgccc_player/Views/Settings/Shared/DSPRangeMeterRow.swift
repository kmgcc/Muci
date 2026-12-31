//
//  DSPRangeMeterRow.swift
//  myPlayer2
//
//  Read-only companion row for a slider or meter. It shares the group's label
//  and trailing value columns so its bar occupies exactly the same middle
//  column as the adjustable rows above it.
//

import MuciInterface
import MuciModels
import SwiftUI

struct DSPRangeMeterRow<Track: View, Scale: View>: View {
    let title: String
    let valueText: String
    var info: String? = nil

    private let track: Track
    private let scale: Scale

    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.dspRangeSliderLabelColumnWidth) private var labelColumnWidth
    @Environment(\.dspRangeCompactLabelColumnWidth) private var compactLabelColumnWidth
    @Environment(\.dspRangeTrailingColumnWidth) private var trailingColumnWidth

    init(
        title: String,
        valueText: String,
        info: String? = nil,
        @ViewBuilder track: () -> Track,
        @ViewBuilder scale: () -> Scale
    ) {
        self.title = title
        self.valueText = valueText
        self.info = info
        self.track = track()
        self.scale = scale()
    }

    var body: some View {
        DSPRangeRowLayout(
            labelColumn: labelColumnWidth,
            compactLabelColumn: compactLabelColumnWidth,
            scale: presentationStyle.scaled(1)
        ) {
            label
            DSPRangeTrackColumn(
                track: track,
                scale: scale,
                spacing: presentationStyle.scaled(4)
            )
            valueBadge
        }
    }

    private var label: some View {
        DSPRangeSliderLabel(title: title, info: info)
            .background(DSPRangeSliderLabelWidthProbe(title: title, info: info))
    }

    private var naturalValueBadge: some View {
        DSPRangeValueBadge(text: valueText)
            .fixedSize(horizontal: true, vertical: false)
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
    private var valueBadge: some View {
        if let trailingColumnWidth {
            naturalValueBadge.frame(width: trailingColumnWidth, alignment: .trailing)
        } else {
            naturalValueBadge
        }
    }
}

/// Non-interactive badge matching the shared scrubbable field's display style.
struct DSPRangeValueBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .help(text)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
    }
}
