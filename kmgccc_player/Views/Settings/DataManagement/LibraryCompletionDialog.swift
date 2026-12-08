//
//  LibraryCompletionDialog.swift
//  myPlayer2
//
//  Manual library-wide missing metadata and lyrics completion dialog.
//

import AppKit
import MotionKit
import PopupKit
import SwiftData
import SwiftUI

@MainActor
enum LibraryCompletionDialogPresenter {
    private static var activeController: LibraryCompletionDialogController?

    static func present(
        session: LibrarySession,
        uiState: UIStateViewModel,
        onBackgrounded: (() -> Void)? = nil
    ) {
        let service = session.libraryCompletionService
        guard !service.isClosed else { return }
        if let activeController, activeController.service === service {
            if let onBackgrounded { activeController.onBackgrounded = onBackgrounded }
            activeController.bringToFront()
            return
        }

        activeController?.closeImmediately()
        let controller = LibraryCompletionDialogController(service: service)
        controller.onBackgrounded = onBackgrounded
        activeController = controller
        controller.onClose = { [weak controller] in
            if activeController === controller { activeController = nil }
        }
        controller.show(session: session, uiState: uiState)
    }
}

@MainActor
private final class LibraryCompletionDialogController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var dismissalID: UUID?
    let service: LibraryCompletionService
    var onBackgrounded: (() -> Void)?
    var onClose: (() -> Void)?

    init(service: LibraryCompletionService) {
        self.service = service
        super.init()
    }

    func show(session: LibrarySession, uiState: UIStateViewModel) {
        guard panel == nil else {
            bringToFront()
            return
        }

        let windowSize = NSSize(width: 560, height: 580)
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

        let rootView = LibraryCompletionDialogView(
            service: service,
            onClose: { [weak self] in self?.dismissForUser() },
            onContinueInBackground: { [weak self] in self?.continueInBackground() },
            onSessionClosed: { [weak self] in self?.closeImmediately() }
        )
        .environment(AppSettings.shared)
        .environment(uiState)
        .environment(session.libraryViewModel)
        .environment(session.playerViewModel)
        .environment(session.playbackCoordinator)
        .environment(session.lyricsViewModel)
        .environment(session.cacheServices)
        .environment(session.cacheServices.coverDownloadService)
        .environment(session.cacheServices.netEaseCoverService)
        .environmentObject(ThemeStore.shared)
        .modelContainer(session.modelContainer)
        .tint(ThemeStore.shared.accentColor)
        .accentColor(ThemeStore.shared.accentColor)
        .motionEnvironment()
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
        guard let panel else { return }
        if dismissalID != nil {
            dismissalID = nil
            AppDialogTokens.animatePanelOpacity(panel, to: 1)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private func continueInBackground() {
        service.continueInBackground()
        let onBackgrounded = onBackgrounded
        self.onBackgrounded = nil
        onBackgrounded?()
        dismiss(discardingResult: false)
    }

    private func dismissForUser() {
        if service.stage == .running {
            continueInBackground()
        } else {
            dismiss(discardingResult: true)
        }
    }

    private func dismiss(discardingResult: Bool) {
        guard let panel, dismissalID == nil else { return }
        let id = UUID()
        dismissalID = id
        AppDialogTokens.animatePanelOpacity(panel, to: 0) { [weak self] in
            guard let self, self.dismissalID == id else { return }
            if discardingResult { self.service.dismissResult() }
            self.closeImmediately()
        }
    }

    func closeImmediately() {
        panel?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismissForUser()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        dismissalID = nil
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

private struct LibraryCompletionDialogView: View {
    private struct BatchEditRequest: Identifiable {
        let id = UUID()
        let tracks: [Track]
    }

    let service: LibraryCompletionService
    let onClose: () -> Void
    let onContinueInBackground: () -> Void
    let onSessionClosed: () -> Void

    @State private var options = LibraryCompletionOptions()
    @State private var batchEditRequest: BatchEditRequest?

    @Environment(LibraryViewModel.self) private var libraryVM
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        SettingsTaskDialog(
            title: headerTitle,
            subtitle: headerSubtitle,
            systemImage: headerIconName,
            iconColor: headerIconColor,
            floatsActions: service.stage == .running,
            onClose: service.stage == .running ? nil : onClose
        ) {
            contentView
        } footer: {
            footerView
        }
        .sheet(item: $batchEditRequest) { request in
            BatchTrackEditSheet(tracks: request.tracks)
        }
        .onChange(of: service.isClosed) { _, isClosed in
            if isClosed { onSessionClosed() }
        }
    }

    private var headerTitle: String {
        switch service.stage {
        case .selection:
            return "补全所有歌曲信息"
        case .running:
            return "正在补全本地曲库"
        case .result:
            return service.result?.cancelled == true ? "补全已取消" : "补全完成"
        }
    }

    private var headerSubtitle: String {
        switch service.stage {
        case .selection:
            return "选择补全范围。"
        case .running:
            return service.isStopping ? "正在保存已处理的内容" : service.progress.phase.title
        case .result:
            return service.result?.cancelled == true ? "已找到的内容均已保存。" : "本次补全结果。"
        }
    }

    private var headerIconName: String {
        switch service.stage {
        case .selection:
            return "wand.and.sparkles"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .result:
            return service.result?.cancelled == true ? "stop.circle.fill" : "checkmark.circle.fill"
        }
    }

    private var headerIconColor: Color {
        switch service.stage {
        case .selection, .running:
            return themeStore.accentColor
        case .result:
            guard let result = service.result else { return themeStore.accentColor }
            if result.cancelled { return .orange }
            return result.failureCount == 0 ? .green : .orange
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch service.stage {
        case .selection:
            selectionContent
        case .running:
            runningContent
        case .result:
            AppPopupScrollRegion {
                resultContent
            }
        }
    }

    private var selectionContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("扫描本地曲库，补全缺失内容。已有歌曲信息、封面和歌词会保留。")
                .font(.system(size: 14))
                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                SettingsTaskOptionToggle(
                    title: "补全歌曲信息",
                    detail: "补全歌曲资料、封面、专辑和艺人信息。",
                    isOn: $options.fillMetadata
                )

                SettingsTaskOptionToggle(
                    title: "补全动态封面",
                    detail: "按专辑查找，同一专辑的歌曲共用一份。",
                    isOn: $options.fillMotionArtwork
                )

                SettingsTaskOptionToggle(
                    title: "补全歌词",
                    detail: "为没有歌词的歌曲查找并保存歌词。",
                    isOn: $options.fillLyrics
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var runningContent: some View {
        let progress = service.progress
        return VStack(alignment: .leading, spacing: 16) {
            SettingsTaskPanel(accentColor: themeStore.accentColor) {
                VStack(alignment: .leading, spacing: 12) {
                    if progress.totalCount > 0 {
                        HStack {
                            Text("已处理 \(progress.processedCount) / \(progress.totalCount)")
                                .font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text("\(Int(progress.fractionCompleted * 100))%")
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                        }
                    }

                    ProgressView(value: progress.totalCount > 0 ? progress.fractionCompleted : nil)
                        .progressViewStyle(.linear)

                    HStack(spacing: 8) {
                        if let currentTaskLabel = service.progress.currentTaskLabel,
                           !currentTaskLabel.isEmpty {
                            Text(currentTaskLabel)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(themeStore.accentColor.opacity(0.88)))
                        }

                        Spacer()
                    }

                    if let currentTrackTitle = service.progress.currentTrackTitle,
                       !currentTrackTitle.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(currentTrackTitle)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                                .lineLimit(1)

                            if !currentTrackSubtitle.isEmpty {
                                Text(currentTrackSubtitle)
                                    .font(.system(size: 12))
                                    .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }

            if !service.progress.recentEvents.isEmpty {
                SettingsTaskPanel(accentColor: nil) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("已找到内容")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)

                        ForEach(service.progress.recentEvents) { event in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "sparkle.magnifyingglass")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(themeStore.accentColor)
                                    .frame(width: 18, height: 18)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(event.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                                    Text(event.detail)
                                        .font(.system(size: 12))
                                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var resultContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let result = service.result {
                SettingsTaskPanel(accentColor: result.failureCount == 0 ? .green : .orange) {
                    VStack(alignment: .leading, spacing: 10) {
                        let options = service.options
                        resultRow("已检查", value: "\(result.processedTrackCount) 首")
                        if options.fillMetadata {
                            resultRow("补全歌曲信息", value: "\(result.metadataItemsFilledCount) 项")
                        }
                        if options.fillMotionArtwork {
                            resultRow("补全动态封面", value: "\(result.motionArtworkAlbumCount) 张专辑，\(result.motionArtworkTrackCount) 首")
                        }
                        if options.fillLyrics {
                            resultRow("补全歌词", value: "\(result.lyricsFilledTrackCount) 首")
                        }
                        if options.fillMetadata || options.fillLyrics {
                            resultRow("保留已有内容", value: "\(result.skippedExistingDataCount) 项")
                        }
                        resultRow("未补全", value: "\(result.failureCount) 项")
                    }
                }

                if !result.failures.isEmpty {
                    let failedTrackIDs = Set(result.failures.flatMap(\.trackIDs))
                    let failedTracks = libraryVM.allTracks.filter { failedTrackIDs.contains($0.id) }

                    LazyVStack(alignment: .leading, spacing: 4) {
                        Text("未补全项目")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(themeStore.appForegroundPalette.primaryColor)

                        ForEach(result.failures) { failure in
                            failureRow(failure, tracks: failedTracks)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func failureRow(_ failure: LibraryCompletionFailure, tracks: [Track]) -> some View {
        Button {
            guard !tracks.isEmpty, !service.isClosed else { return }
            batchEditRequest = BatchEditRequest(tracks: tracks)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(failure.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                        .lineLimit(1)
                    Text(failure.reason)
                        .font(.system(size: 12))
                        .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                if !tracks.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(themeStore.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("批量编辑未补全歌曲")
        .disabled(tracks.isEmpty)
    }

    private var footerView: some View {
        Group {
            switch service.stage {
            case .selection:
                SettingsTaskDialogButton("取消", kind: .secondary, action: onClose)
                SettingsTaskDialogButton(
                    "开始补全",
                    kind: .primary,
                    disabled: !options.hasSelection
                ) {
                    service.start(options: options)
                }
            case .running:
                SettingsTaskDialogButton(
                    service.isStopping ? "正在停止" : "停止",
                    kind: .secondary,
                    disabled: service.isStopping,
                    action: service.requestStop
                )
                SettingsTaskDialogButton(
                    "在后台继续",
                    kind: .secondary,
                    action: onContinueInBackground
                )
            case .result:
                SettingsTaskDialogButton("关闭", kind: .primary, action: onClose)
            }
        }
    }

    private func resultRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(themeStore.appForegroundPalette.secondaryColor)
            Spacer()
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                .monospacedDigit()
        }
    }

    private var currentTrackSubtitle: String {
        [
            service.progress.currentArtist,
            service.progress.currentAlbum
        ]
        .compactMap { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        .joined(separator: " - ")
    }
}
