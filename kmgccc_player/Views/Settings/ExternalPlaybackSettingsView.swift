//
//  ExternalPlaybackSettingsView.swift
//  myPlayer2
//
//  External playback source management and cache settings.
//

import AppKit
import MotionKit
import MuciInterface
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

@MainActor
func clearExternalPlaybackCachesAction(
    isClearing: Binding<Bool>,
    playbackCoordinator: PlaybackCoordinator,
    metadataStore: ExternalPlaybackMetadataStore
) {
    guard !isClearing.wrappedValue else { return }
    isClearing.wrappedValue = true
    Task {
        await metadataStore.clearAutomaticCaches()
        playbackCoordinator.clearExternalPlaybackRuntimeCaches()
        isClearing.wrappedValue = false
    }
}

@MainActor
struct ExternalPlaybackSettingsView: View {
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(LibraryCacheServices.self) private var cacheServices
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.settingsAppForegroundColors) private var appColors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionTokens) private var motionTokens
    @Environment(\.motionPolicy) private var configuredMotionPolicy

    @State private var sourceStore = ExternalPlaybackSourceStore.shared
    @State private var captureCoordinator = ExternalAudioCaptureCoordinator.shared
    @State private var showClearCacheAlert = false
    @State private var isClearingCaches = false
    @State private var showPlaybackSourceSwitcher: Bool = AppSettings.shared.showPlaybackSourceSwitcher
    @State private var enableSystemNowPlaying: Bool = AppSettings.shared.enableSystemNowPlayingMode
    @State private var externalAudioCaptureEnabled: Bool = AppSettings.shared.externalAudioCaptureEnabled
    private let appleMusicAccess = ExternalPlaybackPermissions.appleMusicAccess
    @State private var appleMusicAction: Task<Void, Never>?
    @State private var appleMusicActionID: UUID?
    @State private var otherPlayersCheck: Task<Void, Never>?
    @State private var otherPlayersAvailability: SystemNowPlayingAvailability = .notChecked
    @State private var isRecheckingOtherPlayersFailure = false

    private var displayedOtherPlayersAvailability: SystemNowPlayingAvailability {
        otherPlayersAvailability.showingCurrentStream(
            isReceivingMetadata: playbackCoordinator.isReceivingSystemNowPlayingMetadata
        )
    }

    private var appleMusicStatusTitle: String? {
        if appleMusicAccess.isBusy {
            return ExternalPlaybackAccessCopy.title(appleMusicAccess.activity)
        }
        switch appleMusicAccess.state {
        case .notChecked, .musicNotRunning:
            return nil
        case .needsConsent, .denied, .allowed, .unavailable:
            return ExternalPlaybackAccessCopy.title(appleMusicAccess.state)
        }
    }

    private var appleMusicStatusDetail: String? {
        if appleMusicAccess.activity == .requestingConsent {
            return ExternalPlaybackAccessCopy.waitingForConsent
        }
        switch appleMusicAccess.state {
        case .denied, .unavailable:
            return ExternalPlaybackAccessCopy.detail(appleMusicAccess.state)
        case .notChecked, .musicNotRunning, .needsConsent, .allowed:
            return nil
        }
    }

    private var shouldShowOtherPlayersStatus: Bool {
        guard enableSystemNowPlaying else { return false }
        if isRecheckingOtherPlayersFailure && otherPlayersAvailability == .checking {
            return true
        }
        if case .diagnostic(let diagnostic) = displayedOtherPlayersAvailability {
            return diagnostic != .passed
        }
        return false
    }

    private enum SourceSection: Equatable {
        case pinned
        case active
        case disabled
    }

    @State private var pinnedSourceID: String?
    @State private var activeSourceIDs: [String] = []
    @State private var disabledSourceIDs: [String] = []

    @State private var draggingSourceID: String?
    @State private var dragStartSection: SourceSection = .active
    @State private var dragStartIndex = 0
    @State private var dragLastTargetSection: SourceSection = .active
    @State private var dragLastTargetIndex = 0
    @State private var dragFloatingX: CGFloat = 0
    @State private var dragFloatingY: CGFloat = 0
    @State private var dragContainerWidth: CGFloat = 0
    @State private var dragActiveCount = 0
    @State private var dragDisabledCount = 0
    @State private var isFinishingDrag = false

    private let sourceRowHeight: CGFloat = 40
    private let sourceRowSpacing: CGFloat = 6
    private let sourceSectionTitleHeight: CGFloat = 18
    private let sourceSectionTitleSpacing: CGFloat = 7
    private let sourceSectionSpacing: CGFloat = 10
    private let sourceReorderSpace = "externalPlaybackSourceReorderSpace"
    private let dragHorizontalDamping: CGFloat = 0.45
    private let dragHorizontalLimit: CGFloat = 28

    private var sourceRowStride: CGFloat { sourceRowHeight + sourceRowSpacing }

    private func reorderAnimation(initialVelocity: Double = 0) -> Animation? {
        let policy = configuredMotionPolicy.resolving(
            accessibilityReduceMotion: reduceMotion
        )
        return policy.animation(
            for: motionTokens[.microInteraction],
            initialVelocity: initialVelocity
        )
    }

    private var motionPolicy: MotionPolicy {
        configuredMotionPolicy.resolving(accessibilityReduceMotion: reduceMotion)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsHeaderLabel("外部播放", systemImage: "music.note.tv")

            SettingsSection {
                SettingsSwitchRow(title: "从外部播放", isOn: $showPlaybackSourceSwitcher)
            }
            .settingsSearchAnchor("external.main")

            externalAudioCaptureSection

            SettingsSection("Apple Music") {
                VStack(alignment: .leading, spacing: 8) {
                    accessRow(
                        title: ExternalPlaybackAccessCopy.automationTitle,
                        status: appleMusicStatusTitle,
                        isReady: appleMusicAccess.state == .allowed,
                        buttonTitle: appleMusicAccess.isBusy ? nil : appleMusicAccess.state.nextAction.map {
                            ExternalPlaybackAccessCopy.actionTitle($0)
                        }
                    ) {
                        startAppleMusicAction { await appleMusicAccess.performPrimaryAction() }
                    }
                    if let detail = appleMusicStatusDetail {
                        Text(detail)
                            .settingsDescriptionStyle()
                    }
                    if appleMusicAccess.settingsOpenFailed {
                        Text(ExternalPlaybackAccessCopy.settingsOpenFailed)
                            .settingsDescriptionStyle()
                    }
                }
            }
            .settingsSearchAnchor("external.apple")

            SettingsSection("其他播放器") {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsSwitchRow(title: "启用其他播放器（beta）", isOn: $enableSystemNowPlaying)

                    if shouldShowOtherPlayersStatus {
                        let availability = displayedOtherPlayersAvailability
                        VStack(alignment: .leading, spacing: 8) {
                            accessRow(
                                title: ExternalPlaybackAccessCopy.connectionTitle,
                                status: ExternalPlaybackAccessCopy.title(availability),
                                isReady: availability.canProceed,
                                buttonTitle: otherPlayersAvailability == .checking ? nil : ExternalPlaybackAccessCopy.recheck
                            ) {
                                refreshOtherPlayersAvailability(triggeredFromError: true)
                            }
                            if otherPlayersAvailability != .checking {
                                Text(ExternalPlaybackAccessCopy.detail(availability))
                                    .settingsDescriptionStyle()
                            }
                        }
                    }
                    sourcePriorityEditor
                }
            }
            .settingsSearchAnchor("external.other")

            lyricsTimingSection

            SettingsSection {
                VStack(alignment: .leading, spacing: 12) {
                    Button(role: .destructive) {
                        showClearCacheAlert = true
                    } label: {
                        if isClearingCaches {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("清理外部播放匹配与媒体缓存")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .disabled(isClearingCaches)

                    Text("清除自动匹配结果、自动封面和自动歌词缓存；保留手动匹配、手动歌词和播放源规则。")
                        .settingsDescriptionStyle()
                }
            }
            .settingsSearchAnchor("external.cache")
        }
        .onAppear {
            showPlaybackSourceSwitcher = settings.showPlaybackSourceSwitcher
            enableSystemNowPlaying = settings.enableSystemNowPlayingMode
            externalAudioCaptureEnabled = settings.externalAudioCaptureEnabled
            syncSourceSections()
            handlePendingAudioCaptureConfigurationIfNeeded()
        }
        .onChange(of: appSession.uiState.pendingSettingsNavigationAction?.id) { _, _ in
            handlePendingAudioCaptureConfigurationIfNeeded()
        }
        .task {
            refreshOtherPlayersAvailability()
            await appleMusicAccess.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            startAppleMusicAction { await appleMusicAccess.refresh() }
        }
        .onDisappear {
            if appleMusicAccess.activity != .requestingConsent {
                appleMusicAction?.cancel()
                appleMusicAction = nil
                appleMusicActionID = nil
            }
            otherPlayersCheck?.cancel()
            otherPlayersCheck = nil
            isRecheckingOtherPlayersFailure = false
            if otherPlayersAvailability == .checking { otherPlayersAvailability = .notChecked }
        }
        .onChange(of: showPlaybackSourceSwitcher) { _, newValue in
            settings.showPlaybackSourceSwitcher = newValue
        }
        .onChange(of: enableSystemNowPlaying) { _, newValue in
            settings.enableSystemNowPlayingMode = newValue
            if !newValue, playbackCoordinator.activeSource == .systemNowPlaying {
                playbackCoordinator.setActiveSource(.local)
            }
        }
        .onChange(of: externalAudioCaptureEnabled) { _, newValue in
            guard settings.externalAudioCaptureEnabled != newValue else { return }
            applyExternalAudioCaptureEnabled(newValue)
        }
        .onChange(of: sourceStore.snapshots) { _, _ in
            syncSourceSections()
        }
        .alert("清理外部播放缓存？", isPresented: $showClearCacheAlert) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) {
                clearExternalPlaybackCaches()
            }
        } message: {
            Text("将清除外部播放自动匹配结果、自动下载封面、自动歌词和相关解析缓存。不会删除手动匹配、手动歌词、播放源规则或本地资料库歌曲。")
        }
    }

    private var externalAudioCaptureSection: some View {
        SettingsSection("实时音频可视化") {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSwitchRow(
                    title: "捕获外部播放器音频",
                    isOn: $externalAudioCaptureEnabled,
                    info: "外部播放时仅采集当前接入播放源的实时音频以驱动频谱与可视化，音频仅在内存中实时分析、不落盘存储。开启后由系统请求录制权限，菜单栏可能显示紫色录制提示；关闭时改用模拟频谱。"
                )

                HStack(spacing: 10) {
                    Text("捕获状态")
                        .settingsRowLabelStyle()

                    Spacer()

                    Text(captureCoordinator.state.statusTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            captureCoordinator.state == .capturingLive
                                ? themeStore.accentColor
                                : (appColors?.secondary ?? .secondary)
                        )
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(
                                    captureCoordinator.state == .capturingLive
                                        ? themeStore.accentColor.opacity(0.12)
                                        : (appColors?.secondary ?? .secondary).opacity(0.08)
                                )
                        )

                    if captureCoordinator.state == .permissionNeeded {
                        Button("系统设置") {
                            ExternalPlaybackPermissions.openSystemAudioCaptureSettings()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12, weight: .medium))
                    }

                    if externalAudioCaptureEnabled,
                       captureCoordinator.state == .permissionNeeded || isFailedCaptureState
                    {
                        Button("重试") {
                            captureCoordinator.triggerAuthorizationOrRetry()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12, weight: .medium))
                    }
                }

                if let detail = externalAudioCaptureStatusDetail {
                    Text(detail)
                        .settingsDescriptionStyle()
                }
            }
        }
        .settingsSearchAnchor("external.audioCapture")
    }

    private var isFailedCaptureState: Bool {
        if case .failed = captureCoordinator.state {
            return true
        }
        return false
    }

    private func handlePendingAudioCaptureConfigurationIfNeeded() {
        guard appSession.uiState.consumeSettingsNavigationAction(.startExternalAudioCaptureConfiguration) else {
            return
        }
        if !settings.externalAudioCaptureEnabled {
            externalAudioCaptureEnabled = true
            applyExternalAudioCaptureEnabled(true)
        } else if captureCoordinator.state == .permissionNeeded || isFailedCaptureState {
            captureCoordinator.triggerAuthorizationOrRetry()
        }
    }

    private func applyExternalAudioCaptureEnabled(_ enabled: Bool) {
        settings.externalAudioCaptureEnabled = enabled
        if enabled {
            captureCoordinator.triggerAuthorizationOrRetry()
        } else {
            captureCoordinator.setCaptureEnabled(false)
        }
        appSession.externalAudioCaptureGuide?.handleCaptureSettingChanged(
            enabled: enabled,
            captureState: captureCoordinator.state,
            isAuthorizationProbing: captureCoordinator.isAuthorizationProbing
        )
    }

    private var externalAudioCaptureStatusDetail: String? {
        switch captureCoordinator.state {
        case .permissionNeeded:
            return "请在系统设置的「屏幕与系统音频录制」中允许 Muci 录制系统音频。部分受版权保护的音频流可能输出静音。"
        case .unsupportedOS:
            return "实时音频捕获需要 macOS 14.2 或更高版本。"
        default:
            return nil
        }
    }

    private var lyricsTimingSection: some View {
        ExternalLyricsTimingSection(sources: [.appleMusic, .systemNowPlaying])
            .settingsSearchAnchor("external.lyricsTiming")
    }

    private var pinnedSourceIDs: [String] {
        pinnedSourceID.map { [$0] } ?? []
    }

    private var isPinnedDropHighlighted: Bool {
        draggingSourceID != nil
            && dragStartSection != .pinned
            && dragLastTargetSection == .pinned
    }

    private var sourcePriorityEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("播放源优先级")
                    .settingsRowLabelStyle()
                Text("拖动排序")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(appColors?.secondary ?? .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill((appColors?.secondary ?? .secondary).opacity(0.08)))
            }

            VStack(alignment: .leading, spacing: 0) {
                sourceSectionTitle("固定")
                Spacer().frame(height: sourceSectionTitleSpacing)
                sourceRows(ids: pinnedSourceIDs, section: .pinned)

                Spacer().frame(height: sourceSectionSpacing)

                sourceSectionTitle("启用")
                Spacer().frame(height: sourceSectionTitleSpacing)
                sourceRows(ids: activeSourceIDs, section: .active)

                Spacer().frame(height: sourceSectionSpacing)

                sourceSectionTitle("禁用")
                Spacer().frame(height: sourceSectionTitleSpacing)
                sourceRows(ids: disabledSourceIDs, section: .disabled)
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { dragContainerWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, newValue in
                            dragContainerWidth = newValue
                        }
                }
            )
            .coordinateSpace(name: sourceReorderSpace)
            .overlay(alignment: .top) {
                if let draggingSourceID,
                   let snapshot = snapshot(for: draggingSourceID) {
                    sourceFloatingPill(snapshot)
                        .frame(width: dragContainerWidth, height: sourceRowHeight)
                        .offset(x: dragFloatingX, y: dragFloatingY)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func sourceSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(appColors?.secondary ?? .secondary)
            .frame(height: sourceSectionTitleHeight, alignment: .center)
    }

    private func sourceRows(ids: [String], section: SourceSection) -> some View {
        VStack(spacing: sourceRowSpacing) {
            if ids.isEmpty {
                sourceEmptyPill(section: section)
            } else {
                ForEach(ids, id: \.self) { id in
                    if let snapshot = snapshot(for: id) {
                        sourceRow(snapshot, section: section)
                    }
                }
            }
        }
    }

    private func sourceRow(
        _ source: ExternalPlaybackSourceSnapshot,
        section: SourceSection
    ) -> some View {
        let isDragging = draggingSourceID == source.id
        return ZStack {
            sourcePlaceholderPill()
                .opacity(isDragging ? 1 : 0)
            sourcePill(source, section: section, isFloating: false)
                .opacity(isDragging ? 0 : 1)
        }
        .frame(height: sourceRowHeight)
        .contentShape(Capsule())
        .highPriorityGesture(reorderGesture(for: source, section: section))
    }

    private func sourceEmptyPill(section: SourceSection) -> some View {
        let isHighlighted = section == .pinned && isPinnedDropHighlighted
        let title: String
        switch section {
        case .pinned:
            title = "拖入此处锁定播放源"
        case .active:
            title = "尚未检测到播放源"
        case .disabled:
            title = "没有禁用的播放源"
        }
        return Text(title)
            .font(.system(size: 12))
            .foregroundStyle(
                isHighlighted
                    ? themeStore.accentColor
                    : (appColors?.tertiary ?? Color.secondary)
            )
            .frame(maxWidth: .infinity, minHeight: sourceRowHeight)
            .background(
                Capsule().fill(
                    isHighlighted
                        ? themeStore.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10)
                        : (appColors?.secondary ?? .secondary).opacity(0.045)
                )
            )
            .contentShape(Capsule())
    }

    private func sourcePlaceholderPill() -> some View {
        Capsule()
            .fill((appColors?.secondary ?? .secondary).opacity(0.035))
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
    }

    private func sourceFloatingPill(_ source: ExternalPlaybackSourceSnapshot) -> some View {
        sourcePill(
            source,
            section: dragLastTargetSection == .pinned ? .pinned : .active,
            isFloating: true
        )
    }

    private func sourcePill(
        _ source: ExternalPlaybackSourceSnapshot,
        section: SourceSection,
        isFloating: Bool
    ) -> some View {
        let isDisabledSection = section == .disabled
        let isPinnedSection = section == .pinned
        let isBeingReplaced = isPinnedSection && !isFloating && isPinnedDropHighlighted
        return HStack(spacing: 10) {
            if isPinnedSection {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(themeStore.accentColor)
                    .frame(width: 10, height: 10)
            } else {
                Circle()
                    .fill(
                        source.isCurrent && !isDisabledSection
                            ? themeStore.accentColor
                            : (appColors?.secondary ?? .secondary).opacity(0.38)
                    )
                    .frame(width: 7, height: 7)
            }

            Text(source.displayName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    isDisabledSection
                        ? (appColors?.secondary ?? .secondary)
                        : (appColors?.primary ?? .primary)
                )
                .lineLimit(1)

            Spacer(minLength: 10)

            if source.isCurrent && !isDisabledSection {
                Text("当前")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(themeStore.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(themeStore.accentColor.opacity(0.12)))
            }

            Image(systemName: "line.3.horizontal")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(appColors?.tertiary ?? Color.secondary)
                .frame(width: 20)
                .help("拖动排序")
        }
        .padding(.horizontal, 14)
        .frame(height: sourceRowHeight)
        .glassEffect(isDisabledSection ? .clear : .regular, in: Capsule())
        .background(
            Capsule()
                .fill(sourceFillColor(source, section: section, isFloating: isFloating))
        )
        .opacity(isDisabledSection ? 0.62 : (isBeingReplaced ? 0.55 : 1))
        .shadow(
            color: isFloating ? GlassStyleTokens.subtleShadowColor : .clear,
            radius: isFloating ? GlassStyleTokens.subtleShadowRadius : 0,
            x: 0,
            y: isFloating ? 2 : 0
        )
        .contentShape(Capsule())
    }

    private func sourceFillColor(
        _ source: ExternalPlaybackSourceSnapshot,
        section: SourceSection,
        isFloating: Bool
    ) -> Color {
        if section == .disabled {
            return (appColors?.secondary ?? .secondary).opacity(0.045)
        }
        if section == .pinned || source.isCurrent || isFloating {
            return themeStore.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.11)
        }
        return (appColors?.primary ?? .primary).opacity(colorScheme == .dark ? 0.05 : 0.035)
    }

    private func reorderGesture(
        for source: ExternalPlaybackSourceSnapshot,
        section: SourceSection
    ) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(sourceReorderSpace))
            .onChanged { value in
                if draggingSourceID != source.id {
                    beginSourceDrag(source.id, section: section)
                }

                let metrics = sourceSectionMetrics(
                    activeCount: dragActiveCount,
                    disabledCount: dragDisabledCount
                )
                let startY: CGFloat
                switch dragStartSection {
                case .pinned:
                    startY = metrics.pinnedRowsStart
                case .active:
                    startY = metrics.activeRowsStart + CGFloat(dragStartIndex) * sourceRowStride
                case .disabled:
                    startY = metrics.disabledRowsStart + CGFloat(dragStartIndex) * sourceRowStride
                }
                dragFloatingY = startY + value.translation.height
                dragFloatingX = max(
                    -dragHorizontalLimit,
                    min(dragHorizontalLimit, value.translation.width * dragHorizontalDamping)
                )

                let target = targetSectionAndIndex(forCenterY: dragFloatingY + sourceRowHeight / 2)
                guard target.section != dragLastTargetSection
                        || target.index != dragLastTargetIndex else { return }
                dragLastTargetSection = target.section
                dragLastTargetIndex = target.index
                if target.section == dragStartSection, target.section != .pinned {
                    moveSource(source.id, to: target.section, index: target.index)
                }
            }
            .onEnded { value in
                moveSource(
                    source.id,
                    to: dragLastTargetSection,
                    index: dragLastTargetIndex
                )
                saveSourceSections()
                settleSourceDrag(source.id, releaseVelocity: value.velocity.height)
            }
    }

    private func beginSourceDrag(_ id: String, section: SourceSection) {
        draggingSourceID = id
        dragStartSection = section
        dragActiveCount = max(activeSourceIDs.count, 1)
        dragDisabledCount = max(disabledSourceIDs.count, 1)
        switch section {
        case .pinned:
            dragStartIndex = 0
        case .active:
            dragStartIndex = activeSourceIDs.firstIndex(of: id) ?? 0
        case .disabled:
            dragStartIndex = disabledSourceIDs.firstIndex(of: id) ?? 0
        }
        dragLastTargetSection = section
        dragLastTargetIndex = dragStartIndex
        isFinishingDrag = false
    }

    private func targetSectionAndIndex(forCenterY centerY: CGFloat) -> (section: SourceSection, index: Int) {
        let metrics = sourceSectionMetrics(activeCount: dragActiveCount, disabledCount: dragDisabledCount)
        if centerY < metrics.activeTitleStart {
            return (.pinned, 0)
        }
        if centerY >= metrics.disabledTitleStart {
            let baseCount = disabledSourceIDs.filter { $0 != draggingSourceID }.count
            let rawIndex = Int(((centerY - metrics.disabledRowsStart) / sourceRowStride).rounded(.down))
            return (.disabled, max(0, min(baseCount, rawIndex)))
        }
        let baseCount = activeSourceIDs.filter { $0 != draggingSourceID }.count
        let rawIndex = Int(((centerY - metrics.activeRowsStart) / sourceRowStride).rounded(.down))
        return (.active, max(0, min(baseCount, rawIndex)))
    }

    private func moveSource(_ id: String, to section: SourceSection, index: Int) {
        var pinned = pinnedSourceID == id ? nil : pinnedSourceID
        var active = activeSourceIDs.filter { $0 != id }
        var disabled = disabledSourceIDs.filter { $0 != id }
        switch section {
        case .pinned:
            if let previousPinned = pinned, previousPinned != id {
                active.insert(previousPinned, at: 0)
            }
            pinned = id
        case .active:
            active.insert(id, at: max(0, min(active.count, index)))
        case .disabled:
            disabled.insert(id, at: max(0, min(disabled.count, index)))
        }
        guard pinned != pinnedSourceID
                || active != activeSourceIDs
                || disabled != disabledSourceIDs else { return }
        withAnimation(reorderAnimation()) {
            pinnedSourceID = pinned
            activeSourceIDs = active
            disabledSourceIDs = disabled
        }
    }

    private func settleSourceDrag(_ id: String, releaseVelocity: CGFloat = 0) {
        let section: SourceSection
        let index: Int
        if pinnedSourceID == id {
            section = .pinned
            index = 0
        } else if let disabledIndex = disabledSourceIDs.firstIndex(of: id) {
            section = .disabled
            index = disabledIndex
        } else {
            section = .active
            index = activeSourceIDs.firstIndex(of: id) ?? dragStartIndex
        }
        let metrics = sourceSectionMetrics(
            activeCount: max(activeSourceIDs.count, 1),
            disabledCount: max(disabledSourceIDs.count, 1)
        )
        let finalY: CGFloat
        switch section {
        case .pinned:
            finalY = metrics.pinnedRowsStart
        case .active:
            finalY = metrics.activeRowsStart + CGFloat(index) * sourceRowStride
        case .disabled:
            finalY = metrics.disabledRowsStart + CGFloat(index) * sourceRowStride
        }
        let initialVelocity = MotionSpec.clampedInitialVelocity(
            MotionSpec.normalizedInitialVelocity(
                from: dragFloatingY,
                to: finalY,
                velocity: Double(releaseVelocity)
            )
        )
        isFinishingDrag = true
        withAnimation(reorderAnimation(initialVelocity: initialVelocity)) {
            dragFloatingX = 0
            dragFloatingY = finalY
        }
        let cleanupDelay = motionPolicy.visualCompletionDelay(
            for: motionTokens[.microInteraction],
            initialVelocity: initialVelocity
        )
        let clearDrag: @MainActor @Sendable () -> Void = {
            guard isFinishingDrag, draggingSourceID == id else { return }
            draggingSourceID = nil
            isFinishingDrag = false
        }
        if cleanupDelay <= .leastNonzeroMagnitude {
            clearDrag()
        } else {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + cleanupDelay,
                execute: clearDrag
            )
        }
    }

    private func sourceSectionMetrics(
        activeCount: Int,
        disabledCount: Int
    ) -> (
        pinnedRowsStart: CGFloat,
        activeTitleStart: CGFloat,
        activeRowsStart: CGFloat,
        disabledTitleStart: CGFloat,
        disabledRowsStart: CGFloat
    ) {
        let pinnedRowsStart = sourceSectionTitleHeight + sourceSectionTitleSpacing
        let pinnedHeight = sourceListHeight(count: 1)
        let activeTitleStart = pinnedRowsStart + pinnedHeight + sourceSectionSpacing
        let activeRowsStart = activeTitleStart + sourceSectionTitleHeight + sourceSectionTitleSpacing
        let activeHeight = sourceListHeight(count: activeCount)
        let disabledTitleStart = activeRowsStart + activeHeight + sourceSectionSpacing
        let disabledRowsStart = disabledTitleStart + sourceSectionTitleHeight + sourceSectionTitleSpacing
        return (pinnedRowsStart, activeTitleStart, activeRowsStart, disabledTitleStart, disabledRowsStart)
    }

    private func sourceListHeight(count: Int) -> CGFloat {
        let normalized = max(count, 1)
        return CGFloat(normalized) * sourceRowHeight + CGFloat(normalized - 1) * sourceRowSpacing
    }

    private func accessRow(
        title: String,
        status: String?,
        isReady: Bool,
        buttonTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .settingsRowLabelStyle()

            Spacer()

            if let status {
                Text(status)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        isReady ? themeStore.accentColor : (appColors?.secondary ?? .secondary)
                    )
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(
                                isReady
                                    ? themeStore.accentColor.opacity(0.12)
                                    : (appColors?.secondary ?? .secondary).opacity(0.08)
                            )
                    )
            }

            if let buttonTitle {
                Button(buttonTitle, action: action)
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .medium))
            }
        }
    }

    private func snapshot(for id: String) -> ExternalPlaybackSourceSnapshot? {
        sourceStore.snapshots.first { $0.id == id }
    }

    private func syncSourceSections() {
        guard draggingSourceID == nil else { return }
        let pinned = sourceStore.snapshots.first(where: { $0.isPinned && !$0.isDisabled })?.id
        let active = sourceStore.snapshots.filter { !$0.isDisabled && !$0.isPinned }.map(\.id)
        let disabled = sourceStore.snapshots.filter(\.isDisabled).map(\.id)
        if pinnedSourceID != pinned {
            pinnedSourceID = pinned
        }
        if activeSourceIDs != active {
            activeSourceIDs = active
        }
        if disabledSourceIDs != disabled {
            disabledSourceIDs = disabled
        }
    }

    private func saveSourceSections() {
        sourceStore.updateSourceSections(
            pinnedID: pinnedSourceID,
            activeIDs: activeSourceIDs,
            disabledIDs: disabledSourceIDs
        )
    }

    private func startAppleMusicAction(_ operation: @escaping @MainActor () async -> Void) {
        guard !appleMusicAccess.isBusy else { return }
        appleMusicAction?.cancel()
        let token = UUID()
        appleMusicActionID = token
        appleMusicAction = Task { @MainActor in
            await operation()
            if appleMusicActionID == token {
                appleMusicAction = nil
                appleMusicActionID = nil
            }
        }
    }

    private func refreshOtherPlayersAvailability(triggeredFromError: Bool = false) {
        guard otherPlayersAvailability != .checking else { return }
        isRecheckingOtherPlayersFailure = triggeredFromError
        otherPlayersAvailability = .checking
        otherPlayersCheck = Task {
            let result = await playbackCoordinator.checkSystemNowPlayingAvailability()
            guard !Task.isCancelled else { return }
            otherPlayersAvailability = result
            isRecheckingOtherPlayersFailure = false
        }
    }

    private func clearExternalPlaybackCaches() {
        clearExternalPlaybackCachesAction(
            isClearing: $isClearingCaches,
            playbackCoordinator: playbackCoordinator,
            metadataStore: cacheServices.externalPlaybackMetadataStore
        )
    }
}

struct ExternalLyricsTimingSection: View {
    let sources: [PlaybackSource]

    @Environment(AppSettings.self) private var settings
    @Environment(PlaybackCoordinator.self) private var playbackCoordinator
    @Environment(\.fullscreenSettingsPresentationStyle) private var presentationStyle

    var body: some View {
        SettingsSection("时间对齐", info: "正值延后歌词，负值提前。数值框可输入 ±60 秒。") {
            VStack(alignment: .leading, spacing: presentationStyle.groupSpacing) {
                ForEach(sources) { source in
                    if let config = rowConfig(for: source) {
                        DSPRangeSliderRow(
                            title: config.title,
                            value: Binding(
                                get: { settings[keyPath: config.adjustment] },
                                set: { value in
                                    settings[keyPath: config.adjustment] = value
                                    if playbackCoordinator.activeSource == source {
                                        playbackCoordinator.refreshPresentation()
                                    }
                                }
                            ),
                            range: -3...3,
                            step: 0.1,
                            unit: "s",
                            fractionDigits: 2,
                            freeRange: AppSettings.externalLyricsAdjustmentRange,
                            defaultValue: 0,
                            defaultMarkerColor: presentationStyle.usesUnifiedOverlayForeground
                                ? presentationStyle.secondaryTextColor
                                : .secondary
                        )
                    }
                }
            }
        }
    }

    private func rowConfig(
        for source: PlaybackSource
    ) -> (title: String, adjustment: ReferenceWritableKeyPath<AppSettings, Double>)? {
        switch source {
        case .appleMusic:
            return ("Apple Music", \.appleMusicLyricsAdjustment)
        case .systemNowPlaying:
            return ("其他播放器", \.systemNowPlayingLyricsAdjustment)
        case .local:
            return nil
        }
    }
}
