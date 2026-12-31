//
//  WhatsNewView.swift
//  kmgccc_player
//
//  The release announcement, on one card over the main window.
//

import MuciInterface
import MuciTheme
import PopupKit
import SwiftUI

struct WhatsNewView: View {
    let controller: WhatsNewController

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var covers = OnboardingCover.placeholders
    @State private var changelog: UpdateReleaseNotesNotice?
    @State private var shownChangelog: UpdateReleaseNotesNotice?

    private static let width: CGFloat = 480
    private static let maxHeight: CGFloat = 500
    /// Keeps the card clear of the toolbar, and as far from the bottom edge. A
    /// smaller window makes the card shorter; its content scrolls.
    private static let verticalMargin: CGFloat = 76

    var body: some View {
        AppPopupFrame(
            title: "Muci \(controller.announcement.version)", subtitle: controller.announcement.tagline,
            onClose: { controller.close() },
            showsFooter: false, showsCloseButton: false
        ) {
            AppPopupScrollRegion {
                let highlights = controller.announcement.highlights
                WhatsNewTrail(
                    lines: highlights.map(\.lineToNext), lineColor: themeStore.accentColor.opacity(0.5)
                ) { index in
                    view(for: highlights[index], at: index)
                }
            } actions: {
                HStack(spacing: 10) {
                    if let changelog {
                        Button("完整更新日志") { shownChangelog = changelog }
                            .buttonStyle(AppDialogGlassButtonStyle())
                    }
                    Button("完成") { controller.close() }
                        .buttonStyle(AppDialogGlassButtonStyle(kind: .primary))
                }
            }
        } footer: {
            EmptyView()
        }
        .frame(width: Self.width)
        .frame(maxHeight: Self.maxHeight)
        // With no scrim behind the card, covers on the page would show through
        // the glass and compete with the text.
        .background(
            Color(nsColor: .windowBackgroundColor).opacity(0.78),
            in: RoundedRectangle(cornerRadius: AppPopupStyle().cornerRadius, style: .continuous)
        )
        .padding(.vertical, Self.verticalMargin)
        .sheet(item: $shownChangelog) { notice in
            UpdateReleaseNotesView(notice: notice)
                .environmentObject(themeStore)
        }
        .task {
            changelog = BundledChangelog.notice(for: controller.announcement.version)
            covers = await OnboardingCover.load()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private func view(for highlight: WhatsNewAnnouncement.Highlight, at index: Int) -> some View {
        switch highlight.layout {
        case .text:
            description(highlight, at: index)
        case .pictureLeading:
            HStack(spacing: 18) {
                highlight.picture?(covers).whatsNewPart(.picture, of: index)
                description(highlight, at: index)
            }
        case .lead, .pictureBelow:
            VStack(alignment: .leading, spacing: 16) {
                description(highlight, at: index)
                highlight.picture?(covers).whatsNewPart(.picture, of: index)
            }
        }
    }

    private func description(_ highlight: WhatsNewAnnouncement.Highlight, at index: Int) -> some View {
        let isLead = highlight.layout == .lead
        return VStack(alignment: .leading, spacing: isLead ? 8 : 5) {
            Text(highlight.title)
                .font(.system(size: isLead ? 20 : 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .whatsNewPart(.title, of: index)
            highlight.text(themeStore.accentColor)
                .font(.system(size: isLead ? 14 : 13))
                .lineSpacing(isLead ? 5 : 3)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                // The larger text runs a little past its block, into the empty side.
                .padding(.trailing, isLead ? -36 : 0)
            if let action = highlight.action, controller.isAvailable(action) {
                Button(action.title) { controller.perform(action) }
                    .buttonStyle(AppPanelButtonStyle())
                    .whatsNewPart(.action, of: index)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
