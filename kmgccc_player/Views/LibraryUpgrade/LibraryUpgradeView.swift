//
//  LibraryUpgradeView.swift
//  kmgccc_player
//
//  The upgrade card: what will happen, how far it is, how it went. It is
//  built like the onboarding card, over the window as it is.
//

import AppKit
import MotionKit
import MuciLibraryStore
import PopupKit
import SwiftUI

struct LibraryUpgradeView: View {
    let migration: LibraryMigrationController
    let onClose: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore
    @State private var asksToDiscard = false
    @State private var asksToRemoveLegacy = false

    private static let olderRelease = URL(string: "https://github.com/kmgcc/Muci/releases")!

    private static var style: PopupStyle {
        var style = PopupStyle()
        style.cornerRadius = Double(OnboardingView.cornerRadius)
        return style
    }

    var body: some View {
        PopupSurface {
            HStack(spacing: 0) {
                OnboardingSidePanel(scene: .libraryUpgrade, covers: OnboardingCover.placeholders, cornerRadius: OnboardingView.innerCornerRadius)
                    .frame(width: OnboardingView.panelWidth)
                    .padding([.leading, .vertical], OnboardingView.inset)
                VStack(spacing: 0) {
                    page
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .motionAnimation(.contentReplacement, value: pageIdentity)
                    footer
                }
            }
            .frame(width: OnboardingView.width, height: OnboardingView.height)
        }
        .appPopupAppearance(style: Self.style)
        .contentShape(RoundedRectangle(cornerRadius: OnboardingView.cornerRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .confirmationDialog("取消升级？", isPresented: $asksToDiscard) {
            Button("取消升级", role: .destructive) { Task { await migration.discard() } }
            Button("返回", role: .cancel) { migration.release() }
        } message: {
            Text("已完成的部分会删除，旧资料库保持原样。")
        }
        .onChange(of: pageIdentity) { _, page in
            if page == Self.finishedPage { asksToDiscard = false }
        }
        .onChange(of: isOpening) { _, isOpening in
            if isOpening { asksToDiscard = false }
        }
        .confirmationDialog("将旧资料库移到废纸篓？", isPresented: $asksToRemoveLegacy) {
            Button("移到废纸篓", role: .destructive) { Task { await migration.removeLegacy() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("位置：\(migration.library?.root.path ?? "")\n此后旧版 Muci 无法再打开它。")
        }
    }

    // MARK: - Pages

    private static let finishedPage = 3

    private var isOpening: Bool {
        if case .opening = migration.phase { true } else { false }
    }

    private var pageIdentity: Int {
        switch migration.phase {
        case .checking, .ready: 0
        case .running, .stopping, .opening, .paused: 1
        case .failed: 2
        case .finished: Self.finishedPage
        }
    }

    @ViewBuilder private var page: some View {
        switch migration.phase {
        case .checking: introduction(nil)
        case .ready(let assessment): introduction(assessment)
        case .running, .stopping, .opening, .paused: running
        case .failed(let failure): failed(failure)
        case .finished(let report): finished(report)
        }
    }

    private func introduction(_ assessment: MigrationAssessment?) -> some View {
        OnboardingPage(subtitle: introductionText(assessment)) {
            VStack(alignment: .leading, spacing: 10) {
                libraryRow(assessment)
                if let assessment, assessment.compatibility == .compatible {
                    targetRow(assessment)
                    ForEach(assessment.blockers, id: \.code) { issue in
                        note(LibraryUpgradeText.blocker(issue, space: assessment.space), symbol: "exclamationmark.triangle.fill", tint: .red)
                    }
                    ForEach(LibraryUpgradeText.warnings(assessment.warnings), id: \.self) { text in
                        note(text, symbol: "info.circle", tint: .secondary)
                    }
                }
            }
        }
    }

    private func introductionText(_ assessment: MigrationAssessment?) -> String {
        if let reason = assessment.flatMap({ LibraryUpgradeText.incompatibility($0.compatibility) }) { return reason }
        if migration.isResuming { return "上次的升级停在中途，可以接着完成，也可以取消并删除已完成的部分。旧资料库保持原样。" }
        return "新的资料库打开与搜索更快，改动随时保存。升级会另建一个资料库，旧资料库保持原样，途中可以暂停或取消。"
    }

    private func libraryRow(_ assessment: MigrationAssessment?) -> some View {
        row(symbol: "externaldrive.fill", title: migration.library?.name ?? "",
            detail: migration.library?.root.path ?? "") {
            if let assessment, assessment.trackCount > 0 {
                Text("\(assessment.trackCount.formatted()) 首歌曲")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if migration.waiting.count > 1 {
                Menu("更换") {
                    ForEach(migration.waiting) { library in
                        Button(library.name) { migration.select(library) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private func targetRow(_ assessment: MigrationAssessment) -> some View {
        row(symbol: "sparkles.rectangle.stack", title: targetTitle(assessment),
            detail: migration.plan?.finalPath ?? "") {
            if !migration.isResuming {
                Button("更改位置…", action: chooseLocation)
                    .buttonStyle(AppPanelButtonStyle())
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
            }
        }
    }

    /// Midway, most of it is there already and what is left is not worth a number.
    private func targetTitle(_ assessment: MigrationAssessment) -> String {
        guard !migration.isResuming, let space = assessment.space else { return "新资料库" }
        return LibraryUpgradeText.space(space)
    }

    private var running: some View {
        OnboardingPage(subtitle: runningText) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(LibraryMigrationController.Step.allCases, id: \.self) { step in
                    stepRow(step)
                }
            }
            .padding(.top, 6)
        }
    }

    private var runningText: String {
        switch migration.phase {
        case .stopping: "正在停下…"
        case .opening: "正在打开新的资料库…"
        case .paused: "升级已暂停，已完成的部分会保留。"
        default: "正在升级“\(migration.library?.name ?? "")”。"
        }
    }

    private func stepRow(_ step: LibraryMigrationController.Step) -> some View {
        let current = migration.progress.step
        let isCurrent = step == current
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: step.rawValue < current.rawValue ? "checkmark.circle.fill" : isCurrent ? "circle.dotted" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(step.rawValue <= current.rawValue ? themeStore.accentColor : Color.secondary.opacity(0.5))
                    .frame(width: 18)
                Text(LibraryUpgradeText.title(step, isManaged: migration.library?.mode == .managed))
                    .font(.system(size: 14, weight: isCurrent ? .medium : .regular))
                    .foregroundStyle(step.rawValue <= current.rawValue ? .primary : .secondary)
                Spacer(minLength: 8)
                if isCurrent, migration.progress.total > 0 {
                    Text("\(migration.progress.done.formatted()) / \(migration.progress.total.formatted())")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if isCurrent, migration.isRunning {
                Group {
                    if migration.progress.total > 0 {
                        ProgressView(value: Double(migration.progress.done), total: Double(migration.progress.total))
                    } else {
                        ProgressView()
                    }
                }
                .progressViewStyle(.linear)
                .tint(themeStore.accentColor)
                .padding(.leading, 28)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func failed(_ failure: LibraryMigrationController.Failure) -> some View {
        OnboardingPage(subtitle: LibraryUpgradeText.failure(failure)) {
            VStack(alignment: .leading, spacing: 10) {
                libraryRow(nil)
                reportButton
            }
        }
    }

    private func finished(_ report: MigrationReport) -> some View {
        OnboardingPage(subtitle: "升级完成，逐项核对无误。\n\(LibraryUpgradeText.summary(report))。") {
            VStack(alignment: .leading, spacing: 12) {
                legacyRow
                if let error = migration.legacyRemovalError {
                    note(error, symbol: "exclamationmark.triangle.fill", tint: .red)
                }
                let notes = LibraryUpgradeText.notes(report)
                if !notes.isEmpty {
                    Text("旧资料库中原有的问题")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(notes, id: \.self) { note($0, symbol: "info.circle", tint: .secondary) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    /// The choice about the old library: what it takes, and what deleting it
    /// gives back.
    @ViewBuilder private var legacyRow: some View {
        if migration.isLegacyRemoved {
            note("旧资料库已移到废纸篓。", symbol: "checkmark.circle.fill", tint: themeStore.accentColor)
        } else if let library = migration.library {
            row(symbol: "externaldrive.fill", title: "旧资料库" + (migration.legacySize.map { "，" + Self.size($0) } ?? ""),
                detail: library.root.path) {
                if migration.isRemovingLegacy {
                    ProgressView().controlSize(.small)
                } else {
                    Button("移到废纸篓…") { asksToRemoveLegacy = true }
                        .buttonStyle(AppPanelButtonStyle())
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize()
                        .disabled(!migration.canRemoveLegacy)
                }
            }
        }
    }

    private static func size(_ size: LegacyLibrarySize) -> String {
        "共 \(LibraryUpgradeText.bytes(size.totalBytes))，删除可腾出 \(LibraryUpgradeText.bytes(size.freeableBytes))"
    }

    // MARK: - Pieces

    private func row<Trailing: View>(symbol: String, title: String, detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(detail)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .appPopupContentBackground(cornerRadius: 10)
    }

    private func note(_ text: String, symbol: String, tint: Color) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(.system(size: 12))
    }

    @ViewBuilder private var reportButton: some View {
        if let url = migration.reportURL {
            Button("显示报告") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .buttonStyle(AppDialogGlassButtonStyle(kind: .secondary))
        }
    }

    private func chooseLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = migration.targetParent
        panel.prompt = "选择"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            migration.choose(parent: url)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        let style = PopupStyle()
        return HStack(spacing: style.buttonSpacing) {
            switch migration.phase {
            case .checking:
                button("稍后升级", action: onClose)
                Spacer()
                ProgressView().controlSize(.small)
            case .ready(let assessment):
                button("稍后升级", action: onClose)
                Spacer()
                if migration.isResuming { button("取消升级…") { asksToDiscard = true } }
                if assessment.canStart {
                    button(migration.isResuming ? "继续升级" : "升级资料库", .primary) { migration.start() }
                } else if assessment.compatibility == .needsIntermediateUpgrade {
                    button("下载 Muci 2.5.1", .primary) { NSWorkspace.shared.open(Self.olderRelease) }
                } else {
                    button("重新检查", .primary) { migration.check() }
                }
            case .running:
                button("取消升级…") {
                    migration.hold()
                    asksToDiscard = true
                }
                Spacer()
                button("暂停") { migration.pause() }
            case .stopping, .opening:
                Spacer()
                ProgressView().controlSize(.small)
            case .paused:
                button("稍后升级", action: onClose)
                Spacer()
                button("取消升级…") { asksToDiscard = true }
                button("继续升级", .primary) { migration.start() }
            case .failed(let failure):
                button("关闭", action: onClose)
                Spacer()
                button(failure.canGoOn ? "取消升级…" : "从头开始…") { asksToDiscard = true }
                if failure.canGoOn { button("继续升级", .primary) { migration.start() } }
            case .finished:
                reportButton
                Spacer()
                button("完成", .primary, action: onClose)
            }
        }
        .padding(EdgeInsets(
            top: style.buttonMarginTop,
            leading: style.buttonMarginLeading,
            bottom: style.buttonMarginBottom,
            trailing: style.buttonMarginTrailing
        ))
    }

    private func button(_ title: String, _ kind: AppDialogGlassButtonStyle.Kind = .secondary, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(AppDialogGlassButtonStyle(kind: kind))
    }
}
