//
//  UpdateReleaseNotesView.swift
//  kmgccc_player
//
//  The release notes of an update, laid out from their Markdown.
//

import MuciColor
import MuciInterface
import MuciTheme
import PopupKit
import SwiftUI

struct UpdateReleaseNotesView: View {
    let notice: UpdateReleaseNotesNotice

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppPopupFrame(
            title: "更新日志", subtitle: "版本 \(notice.version)", systemImage: "doc.text.magnifyingglass",
            onClose: { dismiss() }, showsFooter: false, showsCloseButton: false
        ) {
            AppPopupScrollRegion(height: AppPopupStyle().readerHeight) {
                UpdateReleaseNotesContent(document: UpdateReleaseNotesDocument(markdown: notice.markdown))
            } actions: {
                Button("关闭") { dismiss() }
                    .buttonStyle(AppDialogGlassButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        } footer: {
            EmptyView()
        }
        .frame(width: AppPopupStyle().width)
    }
}

private struct UpdateReleaseNotesContent: View {
    let document: UpdateReleaseNotesDocument

    @EnvironmentObject private var themeStore: ThemeStore

    private var primary: Color { themeStore.appForegroundPalette.primaryColor }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { index, block in
                view(for: block, isFirst: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(primary)
        .tint(themeStore.accentColor)
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(for block: UpdateReleaseNotesDocument.Block, isFirst: Bool) -> some View {
        switch block {
        case .heading(let text):
            VStack(alignment: .leading, spacing: 6) {
                Text(inline(text))
                    .font(.system(size: 18, weight: .semibold))
                Divider()
            }
            .padding(.top, isFirst ? 0 : 14)
            .accessibilityAddTraits(.isHeader)
        case .bullet(let text, let level):
            item(text) {
                Circle()
                    .fill(themeStore.accentColor)
                    .frame(width: 5, height: 5)
                    // Lifts the dot from the baseline to the middle of the line.
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
            }
            .padding(.leading, CGFloat(level) * 18)
        case .numbered(let number, let text):
            item(text) {
                Text("\(number).")
                    .monospacedDigit()
                    .foregroundStyle(themeStore.accentColor)
            }
        case .paragraph(let text):
            Text(inline(text))
                .foregroundStyle(primary.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func item<Marker: View>(_ text: String, @ViewBuilder marker: () -> Marker) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            marker()
            Text(inline(text))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Bold, italics, code and links.
    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
