//
//  MusicPreferenceResetDialog.swift
//  myPlayer2
//
//  Multi-step liquid-glass dialog for resetting library-wide music preference data.
//

import AppKit
import MuciColor
import MuciInterface
import MuciModels
import MuciPlayer
import MuciTheme
import Observation
import SwiftUI

@MainActor
enum MusicPreferenceResetDialogPresenter {
    private static var activeController: MusicPreferenceResetDialogController?

    static func present(playback: StorePlaybackStack, playerVM: PlayerViewModel) {
        if let activeController {
            activeController.bringToFront()
            return
        }

        let controller = MusicPreferenceResetDialogController(playback: playback, playerVM: playerVM)
        activeController = controller
        controller.onClose = {
            activeController = nil
        }
        controller.show()
    }
}

@MainActor
@Observable
private final class MusicPreferenceResetDialogViewModel {
    enum Stage {
        case selection
        case review
        case finalConfirmation
        case running
        case result
    }

    var stage: Stage = .selection
    var options = ResetMusicPreferenceOptions()
    var progress = MusicPreferenceResetProgress(
        processedCount: 0,
        totalCount: 0,
        currentTrackTitle: nil,
        detail: ""
    )
    var result: MusicPreferenceResetResult?
    var isRunning = false

    @ObservationIgnored private let playback: StorePlaybackStack
    @ObservationIgnored private let playerVM: PlayerViewModel

    init(playback: StorePlaybackStack, playerVM: PlayerViewModel) {
        self.playback = playback
        self.playerVM = playerVM
    }

    var canAdvanceFromSelection: Bool {
        options.hasSelection && !isRunning
    }

    var selectedItemTitles: [String] {
        options.selectedItemTitles
    }

    func goToReviewStep() {
        guard canAdvanceFromSelection else { return }
        stage = .review
    }

    func returnToSelection() {
        guard !isRunning else { return }
        stage = .selection
    }

    func goToFinalConfirmation() {
        guard options.hasSelection, !isRunning else { return }
        stage = .finalConfirmation
    }

    func startReset() {
        guard options.hasSelection, !isRunning else { return }

        isRunning = true
        result = nil
        stage = .running
        progress = MusicPreferenceResetProgress(
            processedCount: 0,
            totalCount: 0,
            currentTrackTitle: nil,
            detail: "正在重置整个音乐资料库的播放统计"
        )

        let playback = playback
        playerVM.discardCurrentPlaybackSessionStatsOnce()

        Task {
            // Counts and preference go back to zero in one transaction; likes
            // stay. The history timeline goes with them so no old play
            // contradicts the zeroed counts.
            let count = await playback.statsWriter.resetAll()
            let cleared = count != nil ? await playback.playbackHistoryStore.clearAll() : false
            guard !Task.isCancelled else { return }

            self.result = MusicPreferenceResetResult(
                totalCount: count ?? 0,
                successCount: count ?? 0,
                failureCount: count == nil ? 1 : 0,
                failures: count == nil
                    ? [MusicPreferenceResetFailure(trackID: UUID(), title: "整个音乐资料库", reason: "播放统计未能写入资料库，请重试。")]
                    : [],
                updatedTrackIDs: [],
                didClearPlaybackHistory: cleared
            )
            self.isRunning = false
            self.stage = .result
        }
    }
}

@MainActor
private final class MusicPreferenceResetDialogController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let viewModel: MusicPreferenceResetDialogViewModel
    var onClose: (() -> Void)?

    init(playback: StorePlaybackStack, playerVM: PlayerViewModel) {
        self.viewModel = MusicPreferenceResetDialogViewModel(playback: playback, playerVM: playerVM)
        super.init()
    }

    func show() {
        guard panel == nil else {
            bringToFront()
            return
        }

        let windowSize = NSSize(width: 540, height: 560)
        let (panel, visualEffect) = AppDialogTokens.makeInsetPanel(contentSize: windowSize)

        panel.title = ""
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true


        let rootView = MusicPreferenceResetDialogView(
            viewModel: viewModel,
            onCancel: { [weak self] in
                self?.dismiss()
            },
            onCloseResult: { [weak self] in
                self?.dismiss()
            }
        )
        .environment(AppSettings.shared)
        .environmentObject(ThemeStore.shared)
        .tint(ThemeStore.shared.accentColor)
        .accentColor(ThemeStore.shared.accentColor)
        .frame(width: windowSize.width, height: windowSize.height)
        .padding(AppDialogTokens.panelShadowInset)

        let hostingView = AppDialogTokens.makeHostingView(rootView: rootView)
        hostingView.frame = visualEffect.bounds
        hostingView.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hostingView)

        applyCurrentAppearance(to: panel)

        self.panel = panel
        AppDialogTokens.presentWithMotion(panel)
    }

    func bringToFront() {
        panel?.makeKeyAndOrderFront(nil)
        panel?.orderFrontRegardless()
    }

    func dismiss() {
        guard let panel, !viewModel.isRunning else { return }

        AppDialogTokens.animatePanelOpacity(panel, to: 0) { [weak self] in
            guard let self else { return }
            let onClose = self.onClose
            self.onClose = nil
            self.panel = nil
            panel.close()
            onClose?()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !viewModel.isRunning
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        let onClose = onClose
        self.onClose = nil
        onClose?()
    }

    private func applyCurrentAppearance(to window: NSWindow) {
        let settings = AppSettings.shared
        if settings.followSystemAppearance {
            window.appearance = nil
        } else {
            let appearanceName: NSAppearance.Name = settings.manualAppearance == .dark ? .darkAqua : .aqua
            window.appearance = NSAppearance(named: appearanceName)
        }
    }
}

private struct MusicPreferenceResetDialogView: View {
    @Bindable var viewModel: MusicPreferenceResetDialogViewModel
    let onCancel: () -> Void
    let onCloseResult: () -> Void

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        SettingsTaskDialog(
            title: headerTitle,
            subtitle: headerSubtitle,
            systemImage: headerIconName,
            iconColor: headerIconColor,
            floatsActions: viewModel.stage == .running || viewModel.stage == .result,
            onClose: viewModel.stage == .running ? nil : (viewModel.stage == .result ? onCloseResult : onCancel)
        ) {
            contentView
        } footer: {
            footerView
        }
    }

    private var headerTitle: String {
        switch viewModel.stage {
        case .selection:
            return "重置音乐偏好数据"
        case .review:
            return "请再次确认"
        case .finalConfirmation:
            return "最后确认重置"
        case .running:
            return "正在重置音乐偏好数据"
        case .result:
            return "音乐偏好数据重置完成"
        }
    }

    private var headerSubtitle: String {
        switch viewModel.stage {
        case .selection:
            return "全库批量操作，会重置所有歌曲的播放统计。"
        case .review:
            return "整个音乐资料库中的所选播放统计数据将被重置，此操作不可恢复。"
        case .finalConfirmation:
            return "最后确认：全库所选播放统计数据将被清空或重置，此操作不可撤销。"
        case .running:
            return "正在处理所选项目。"
        case .result:
            return "已完成全库处理，可在结果摘要中查看成功与失败数量。"
        }
    }

    private var headerIconName: String {
        switch viewModel.stage {
        case .selection, .review, .finalConfirmation:
            return "exclamationmark.triangle.fill"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .result:
            return "checkmark.circle.fill"
        }
    }

    private var headerIconColor: Color {
        switch viewModel.stage {
        case .selection, .review, .finalConfirmation:
            return .orange
        case .running:
            return themeStore.accentColor
        case .result:
            return viewModel.result?.failureCount == 0 ? .green : .orange
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch viewModel.stage {
        case .selection:
            selectionContent
        case .review:
            reviewContent
        case .finalConfirmation:
            finalConfirmationContent
        case .running:
            runningContent
        case .result:
            resultContent
        }
    }

    private var selectionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("选择要重置的播放统计数据类别")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)

            VStack(alignment: .leading, spacing: 12) {
                SettingsTaskOptionToggle(
                    title: "重置自动记录的播放统计与歌曲偏好",
                    detail: "包括播放次数、播放时长、完整播放计数、跳过计数、快速跳过计数、偏好分数与权重缓存",
                    isOn: $viewModel.options.resetPlaybackStatsAndPreference
                )
            }

            Text("至少勾选一项后才能继续。操作范围是整个音乐资料库，且不可恢复。")
                .font(.system(size: 12))
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var reviewContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("这将重置整个音乐资料库中所选的播放统计数据。此操作不可恢复。")
                .font(.system(size: 14))
                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                .fixedSize(horizontal: false, vertical: true)

            SettingsTaskSummaryCard(
                title: "本次将处理",
                items: viewModel.selectedItemTitles
            )

            Text("确认无误后继续进入最后确认。")
                .font(.system(size: 12))
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var finalConfirmationContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("最后确认：所选播放统计数据将被清空或重置；若勾选清理旧版残留与废弃缓存，也会一并清理。此操作不可撤销，不可恢复。")
                .font(.system(size: 14))
                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                .fixedSize(horizontal: false, vertical: true)

            SettingsTaskSummaryCard(
                title: "确认重置项目",
                items: viewModel.selectedItemTitles
            )

            Text("确认重置后会立即写入资料库，喜欢与不喜欢标记保持不变。")
                .font(.system(size: 12))
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var runningContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsTaskSummaryCard(
                title: "正在处理整个音乐资料库",
                items: viewModel.selectedItemTitles
            )

            SettingsTaskPanel(accentColor: themeStore.accentColor) {
                VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("已处理 \(viewModel.progress.processedCount) / \(viewModel.progress.totalCount)")
                        .font(.system(size: 14, weight: .medium))
                    Spacer()
                    Text("\(Int(viewModel.progress.fractionCompleted * 100))%")
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                }

                ProgressView(value: viewModel.progress.fractionCompleted)
                    .progressViewStyle(.linear)

                if let currentTrackTitle = viewModel.progress.currentTrackTitle,
                   !currentTrackTitle.isEmpty {
                    Text("当前：\(currentTrackTitle)")
                        .font(.system(size: 13))
                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                        .lineLimit(1)
                }

                Text(viewModel.progress.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var resultContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let result = viewModel.result {
                SettingsTaskPanel(accentColor: result.failureCount == 0 ? .green : .orange) {
                    VStack(alignment: .leading, spacing: 12) {
                    Text("已处理 \(result.successCount) 首，失败 \(result.failureCount) 首。")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)

                    if result.didClearPlaybackHistory {
                        Text("播放历史已同步清空。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                    }

                    }
                }

                if !result.failures.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("失败项")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)

                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(result.failures.prefix(8)) { failure in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(failure.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                                        Text(failure.reason)
                                            .font(.system(size: 12))
                                            .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footerView: some View {
        Group {
            switch viewModel.stage {
            case .selection:
                SettingsTaskDialogButton("取消", kind: .secondary, action: onCancel)
                SettingsTaskDialogButton(
                    "下一步",
                    kind: .primary,
                    disabled: !viewModel.canAdvanceFromSelection,
                    action: viewModel.goToReviewStep
                )

            case .review:
                SettingsTaskDialogButton("返回修改", kind: .secondary, action: viewModel.returnToSelection)
                SettingsTaskDialogButton("继续", kind: .primary, action: viewModel.goToFinalConfirmation)

            case .finalConfirmation:
                SettingsTaskDialogButton("取消", kind: .secondary, action: onCancel)
                SettingsTaskDialogButton("确认重置", kind: .destructive, action: viewModel.startReset)

            case .running:
                SettingsTaskDialogButton("处理中", kind: .secondary, disabled: true, action: {})

            case .result:
                SettingsTaskDialogButton("关闭", kind: .primary, action: onCloseResult)
            }
        }
    }
}

struct MusicPreferenceResetProgress: Sendable {
    let processedCount: Int
    let totalCount: Int
    let currentTrackTitle: String?
    let detail: String

    var fractionCompleted: Double {
        guard totalCount > 0 else { return 0 }
        return Double(processedCount) / Double(totalCount)
    }
}

struct MusicPreferenceResetFailure: Identifiable, Sendable {
    let id = UUID()
    let trackID: UUID
    let title: String
    let reason: String
}

struct MusicPreferenceResetResult: Sendable {
    let totalCount: Int
    let successCount: Int
    let failureCount: Int
    let failures: [MusicPreferenceResetFailure]
    let updatedTrackIDs: [UUID]
    let didClearPlaybackHistory: Bool

    static func empty(totalCount: Int) -> Self {
        Self(
            totalCount: totalCount,
            successCount: 0,
            failureCount: 0,
            failures: [],
            updatedTrackIDs: [],
            didClearPlaybackHistory: false
        )
    }
}

struct ResetMusicPreferenceOptions: Equatable, Sendable {
    /// 重置自动记录的播放统计与歌曲偏好（合并选项）
    var resetPlaybackStatsAndPreference: Bool = false
    /// 清理旧版残留与废弃缓存
    var cleanupLegacyResiduals: Bool = false

    var hasSelection: Bool {
        resetPlaybackStatsAndPreference || cleanupLegacyResiduals
    }

    var selectedItemTitles: [String] {
        var titles: [String] = []
        if resetPlaybackStatsAndPreference {
            titles.append("重置自动记录的播放统计与歌曲偏好")
        }
        if cleanupLegacyResiduals {
            titles.append("清理旧版残留与废弃缓存")
        }
        return titles
    }
}
