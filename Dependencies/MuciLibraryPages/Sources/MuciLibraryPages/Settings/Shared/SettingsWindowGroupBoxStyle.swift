//
//  SettingsWindowGroupBoxStyle.swift
//  kmgccc_player
//
//  The section cards of settings and of forms that look like them.
//

import MuciInterface
import SwiftUI

/// Ensures every GroupBox in the settings detail pane fills the available column width.
/// Fullscreen/NowPlaying containers override this with their own glass or material style.
/// Popups that edit settings-like forms (track info editor) reuse it for their section cards.
public struct SettingsWindowGroupBoxStyle: GroupBoxStyle {
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: presentationStyle.sectionLabelSpacing) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)

            configuration.content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(
                        cornerRadius: presentationStyle.sectionCornerRadius,
                        style: .continuous
                    )
                    .fill(settingsCardBackground)
                )
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: presentationStyle.sectionCornerRadius,
                        style: .continuous
                    )
                )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsCardBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.045)
            : Color.black.opacity(0.035)
    }
}
