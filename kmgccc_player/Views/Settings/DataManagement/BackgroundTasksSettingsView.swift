//
//  BackgroundTasksSettingsView.swift
//  myPlayer2
//
//  kmgccc_player - The "background tasks" tab of the data settings: one switch
//  for idle preparation, the pace, and a card for each task the App prepares
//  while the computer is quiet.
//

import MuciAudio
import MuciBackgroundWork
import MuciColor
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciMetadata
import MuciModels
import MuciPlayer
import MuciTheme
import SwiftUI

struct BackgroundTasksSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryCacheServices.self) private var cacheServices
    @EnvironmentObject private var appSession: AppSessionHost
    @EnvironmentObject private var themeStore: ThemeStore
    @ObservedObject private var updateCoordinator = UpdateCoordinator.shared
    @State private var backupState: LibraryStore.AutomaticBackup?
    @State private var backupOverdue = false
    @State private var backupEnabled = true
    @State private var backupUpdating = false
    @State private var backupFailure: String?
    @State private var lastBackupAt: Date?

    private var work: StoreBackgroundWork? { appSession.storeSession?.work }
    private var scheduler: BackgroundWorkScheduler { appSession.backgroundWorkScheduler }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            generalSection
                .settingsSearchAnchor("background.general")
            taskSection
                .settingsSearchAnchor("background.tasks")
        }
        .task(id: appSession.storeSession?.generation) { await loadBackupState() }
        .onChange(of: work?.backupProgress) { Task { await loadBackupState() } }
    }

    // MARK: - General

    private var generalSection: some View {
        SettingsSection("后台任务") {
            VStack(alignment: .leading, spacing: 14) {
                SettingsSwitchRow(
                    title: "空闲时提前准备",
                    isOn: preparationBinding,
                    detail: "接通电源且空闲时提前分析响度、整理封面与歌词；使用电池时，仅准备即将播放的歌曲。"
                )

                Divider()

                CapsulePicker(
                    label: "处理节奏",
                    options: BackgroundPacingMode.allCases,
                    selection: pacingBinding,
                    displayName: { Self.pacingTitle($0) },
                    info: "轻缓计算更放松，且每项工作之间稍作停歇，电脑更安静、更凉爽。"
                )
            }
        }
    }

    private var preparationBinding: Binding<Bool> {
        Binding(
            get: { settings.backgroundPreparationEnabled },
            set: { settings.backgroundPreparationEnabled = $0 }
        )
    }

    private var pacingBinding: Binding<BackgroundPacingMode> {
        Binding(
            get: { settings.backgroundPacingMode },
            set: { settings.backgroundPacingMode = $0 }
        )
    }

    private static func pacingTitle(_ mode: BackgroundPacingMode) -> String {
        switch mode {
        case .gentle: "轻缓"
        case .fast: "尽快完成"
        }
    }

    // MARK: - Cards

    private var taskSection: some View {
        SettingsSection("任务") {
            // Progress comes from the domain services, which do not publish
            // every step; refresh on a slow clock while the page is open.
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                VStack(spacing: 10) {
                    ForEach(cards) { card in
                        BackgroundTaskCardView(
                            card: card,
                            isOn: card.controlledDomains.map(domainBinding)
                        )
                        .settingsSearchAnchor("background.task.\(card.id)")
                    }
                    if let session = appSession.storeSession {
                        BackgroundTaskCardView(card: backupCard, isOn: backupBinding(session: session))
                            .settingsSearchAnchor("background.task.backup")
                        if let backupFailure {
                            Text(backupFailure)
                                .settingsDescriptionStyle()
                        }
                    }
                }
            }
        }
    }

    private var cards: [BackgroundTaskCard] {
        var result: [BackgroundTaskCard] = []
        if let loudness = loudnessCard { result.append(loudness) }
        result.append(artworkAndColorsCard)
        result.append(thumbnailsCard)
        result.append(nextSongCard)
        result.append(lyricsIndexCard)
        result.append(metadataCompletionCard)
        result.append(motionAlignmentCard)
        result.append(audioPropertiesCard)
        if let source = work?.renovation, source.isVisible {
            result.append(BackgroundTaskCard(
                id: "artwork-renovation", title: "资料库封面翻新", systemImage: "photo.badge.arrow.down",
                status: "已检查 \(source.completed)/\(source.total) 首，已翻新 \(source.updated) 首",
                note: source.isPaused ? "已暂停，下次启动继续" : waitNote(.artworkRenovation, resources: [.network, .disk], hasWork: true),
                controlledDomains: nil
            ))
        }
        if let downloads = songDownloadsCard { result.append(downloads) }
        result.append(contentsOf: deviceSyncCards)
        if let update = appUpdateCard { result.append(update) }
        result.append(maintenanceCard)
        if let sources = sourceSyncCard { result.append(sources) }
        return result
    }

    private func domainBinding(_ domains: [BackgroundWorkDomain]) -> Binding<Bool> {
        Binding(
            get: { !domains.contains { settings.backgroundDisabledDomains.contains($0) } && !(domains.contains(.metadataCompletion) && work?.catalog.status.isPaused == true) },
            set: { enabled in
                var disabled = settings.backgroundDisabledDomains
                for domain in domains {
                    if enabled { disabled.remove(domain) } else { disabled.insert(domain) }
                }
                settings.backgroundDisabledDomains = disabled
                if domains.contains(.metadataCompletion) {
                    work?.catalog.setPaused(!enabled)
                }
            }
        )
    }

    /// The reason work in `domain` is waiting, when something is waiting.
    private func waitNote(
        _ domain: BackgroundWorkDomain,
        resources: BackgroundWorkResources,
        priority: BackgroundWorkPriority = .idleBatch,
        hasWork: Bool
    ) -> String? {
        guard hasWork else { return nil }
        if scheduler.activity(of: domain).running > 0 { return nil }
        return scheduler.waitReason(for: domain, resources: resources, priority: priority)?.message
    }

    private var loudnessCard: BackgroundTaskCard? {
        guard appSession.audioProcessingGlobalsController.configuration.loudness.enabled,
              let loudness = work?.loudness else { return nil }
        let progress = loudness.progress
        let status = progress.remaining > 0
            ? "已测量 \(progress.measured.formatted()) 首，剩余 \(progress.remaining.formatted()) 首"
            : "已测量 \(progress.measured.formatted()) 首"
        let reason = loudness.isPausedByListener && progress.remaining > 0
            ? "已暂停"
            : waitNote(.loudness, resources: [.compute, .disk], hasWork: progress.remaining > 0)
        return BackgroundTaskCard(
            id: "loudness", title: "响度测量", systemImage: "waveform",
            status: status, note: reason, controlledDomains: nil
        )
    }

    private var artworkAndColorsCard: BackgroundTaskCard {
        let colors = work?.artwork.colors.progress ?? .empty
        let covers = work?.artwork.covers.progress ?? .empty
        let remaining = colors.remaining + covers.remaining
        let status = remaining > 0
            ? "已准备 \(colors.completed.formatted()) 首，剩余 \(remaining.formatted()) 项"
            : "已准备 \(colors.completed.formatted()) 首"
        let reason = waitNote(.artworkColors, resources: [.compute, .disk], hasWork: remaining > 0)
        return BackgroundTaskCard(
            id: "covers", title: "封面与颜色", systemImage: "paintpalette",
            status: status, note: reason,
            controlledDomains: [.artworkColors, .missingArtwork]
        )
    }

    private var metadataCompletionCard: BackgroundTaskCard {
        let progress = work?.catalog.source.progress ?? .empty
        let paused = work?.catalog.status.isPaused == true
        let status = "已检查 \(progress.completed.formatted()) 首，剩余 \(progress.remaining.formatted()) 首"
        let failure = progress.failed > 0 ? "\(progress.failed.formatted()) 首联网失败，稍后自动重试" : nil
        return BackgroundTaskCard(
            id: "metadata-completion", title: "歌曲资料与动态封面", systemImage: "photo.on.rectangle.angled",
            status: status,
            note: paused ? "已暂停" : (waitNote(.metadataCompletion, resources: [.network, .disk], hasWork: progress.remaining > 0) ?? failure),
            controlledDomains: [.metadataCompletion]
        )
    }

    private var motionAlignmentCard: BackgroundTaskCard {
        let progress = work?.alignment.source.progress ?? .empty
        let status = "已检查 \(progress.completed.formatted()) 首，剩余 \(progress.remaining.formatted()) 首"
        return BackgroundTaskCard(
            id: "motion-alignment", title: "MV 时间对齐", systemImage: "waveform",
            status: status,
            note: waitNote(.motionAlignment, resources: [.compute, .disk], hasWork: progress.remaining > 0)
                ?? (progress.failed > 0 ? "\(progress.failed.formatted()) 首分析失败，稍后重试" : nil),
            controlledDomains: [.motionAlignment]
        )
    }

    private var audioPropertiesCard: BackgroundTaskCard {
        let progress = work?.audioProperties.source.progress ?? .empty
        return BackgroundTaskCard(
            id: "audio-properties", title: "音频信息", systemImage: "waveform.badge.magnifyingglass",
            status: "已读取 \(progress.completed.formatted()) 首，剩余 \(progress.remaining.formatted()) 首",
            note: waitNote(.audioProperties, resources: [.disk], hasWork: progress.remaining > 0)
                ?? (progress.failed > 0 ? "\(progress.failed.formatted()) 首读取失败" : nil),
            controlledDomains: [.audioProperties]
        )
    }

    // MARK: Backup

    /// The same choice as the backup section in Library settings. This page
    /// only offers the switch and says where the scheduled work stands.
    private var backupCard: BackgroundTaskCard {
        let status: String
        var note: String?
        if let backupState {
            switch backupState {
            case .off:
                status = "已关闭"
            case .current:
                status = "已是最新"
                if let lastBackupAt {
                    note = "上次备份：\(lastBackupAt.formatted(date: .abbreviated, time: .shortened))"
                }
            case .due where scheduler.activity(of: .libraryBackup).running > 0:
                status = "正在备份"
            case .due where backupOverdue:
                status = "即将备份"
                note = waitNote(.libraryBackup, resources: [.disk], priority: .upcoming, hasWork: true)
            case .due:
                status = "等待空闲时备份"
                let reason = scheduler.waitReason(for: .libraryBackup, resources: [.disk])
                note = [reason == .disabled ? "空闲准备已关闭。" : reason.map { "\($0.message)。" }, "满两天没有备份时会直接备份。"]
                    .compactMap { $0 }.joined()
            case .noSpace(let required, let available):
                status = "磁盘空间不足，自动备份已暂停"
                note = "备份需要 \(Self.byteSize(required)) 可用空间，现在有 \(Self.byteSize(available))。"
            }
        } else {
            status = "正在读取…"
        }
        return BackgroundTaskCard(
            id: "backup", title: "自动备份", systemImage: "clock.arrow.circlepath",
            status: status, note: note, controlledDomains: nil
        )
    }

    private func loadBackupState() async {
        guard let session = appSession.storeSession else {
            backupState = nil; backupOverdue = false; lastBackupAt = nil; return
        }
        do {
            let found = try await session.read { (try $0.automaticBackup(), try $0.backups().first?.createdAt, try $0.isAutomaticBackupOverdue()) }
            backupState = found.0
            lastBackupAt = found.1
            backupOverdue = found.2
            backupEnabled = found.0 != .off
        } catch {
            if !(error is StoreLibrarySessionError) {
                Log.error("[Background] backup state not read: \(error)", category: .library)
            }
        }
    }

    private func backupBinding(session: StoreLibrarySession) -> Binding<Bool> {
        Binding(
            get: { backupEnabled },
            set: { enabled in
                guard !backupUpdating else { return }
                backupEnabled = enabled
                backupUpdating = true
                backupFailure = nil
                Task {
                    do {
                        try await session.setBacksUpAutomatically(enabled)
                    } catch {
                        backupFailure = "未能更改自动备份。"
                        Log.error("[Background] automatic backup not changed: \(error)", category: .library)
                    }
                    backupUpdating = false
                    await loadBackupState()
                }
            }
        )
    }

    private static func byteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var thumbnailsCard: BackgroundTaskCard {
        let domains: [BackgroundWorkDomain] = [.homeArtwork, .listArtwork, .pageThumbnails]
        let prepared = work?.artwork.thumbnails.progress ?? .empty
        let activity = combinedActivity(domains)
        let status: String
        if prepared.remaining > 0 {
            status = "已准备 \(prepared.completed.formatted()) 张，剩余 \(prepared.remaining.formatted()) 张"
        } else if prepared.completed > 0 {
            status = "已准备 \(prepared.completed.formatted()) 张"
        } else if activity.running > 0 {
            status = "正在准备"
        } else {
            status = "打开首页后开始准备"
        }
        let pending = !activity.isIdle || prepared.remaining > 0
        return BackgroundTaskCard(
            id: "thumbnails", title: "常用页面缩略图", systemImage: "square.grid.2x2",
            status: status,
            note: waitNote(.pageThumbnails, resources: [.compute, .disk], hasWork: pending),
            controlledDomains: domains
        )
    }

    private var nextSongCard: BackgroundTaskCard {
        let domains: [BackgroundWorkDomain] = [.playbackArtwork, .nextSongLyrics]
        let activity = combinedActivity(domains)
        let status: String
        if activity.running > 0 {
            status = "正在为下一首准备"
        } else if !activity.isIdle {
            status = "等待准备"
        } else {
            status = "已为下一首准备好"
        }
        return BackgroundTaskCard(
            id: "next-song", title: "下一首预加载", systemImage: "forward.end",
            status: status,
            note: waitNote(.playbackArtwork, resources: [.compute, .disk], priority: .upcoming, hasWork: !activity.isIdle),
            controlledDomains: domains
        )
    }

    private var lyricsIndexCard: BackgroundTaskCard {
        let activity = scheduler.activity(of: .lyricsIndex)
        let status: String
        if activity.running > 0 {
            status = "正在更新"
        } else if !activity.isIdle {
            status = "等待更新"
        } else if cacheServices.amllDBRawIndexCache.hasLocalCache() {
            status = "已是最新"
        } else {
            status = "搜索歌词时自动获取"
        }
        return BackgroundTaskCard(
            id: "lyrics-index", title: "歌词库更新", systemImage: "text.quote",
            status: status,
            note: waitNote(.lyricsIndex, resources: [.network, .compute], hasWork: !activity.isIdle),
            controlledDomains: [.lyricsIndex]
        )
    }

    private var songDownloadsCard: BackgroundTaskCard? {
        guard let service = appSession.storeSession?.downloads, !service.downloads.songs.isEmpty else { return nil }
        let waiting = service.waiting.count, failed = service.failed.count
        let done = "已下载 \(service.arrivedCount.formatted()) 首"
        let note = service.needsSpace ? "磁盘空间不足，下载已暂停"
            : waitNote(.songDownloads, resources: [.network], priority: .upcoming, hasWork: waiting > 0)
                ?? (failed > 0 ? "\(failed.formatted()) 首未能下载" : nil)
        return BackgroundTaskCard(
            id: "song-downloads", title: "网络歌曲下载", systemImage: "arrow.down.circle",
            status: waiting > 0 ? "\(done)，剩余 \(waiting.formatted()) 首" : done, note: note, controlledDomains: nil
        )
    }

    private var deviceSyncCards: [BackgroundTaskCard] {
        let states = appSession.storeSession?.deviceSync?.states.filter(\.value.hasBegun) ?? [:]
        return states.sorted { $0.key < $1.key }.map { server, state in
            let status = if state.isSyncing { "正在同步" } else if state.filesLeft > 0 {
                "剩余 \(state.filesLeft.formatted()) 个歌词或封面，等待空闲时上传"
            } else if state.syncedAt != nil { "已同步" } else { "等待同步" }
            let waitsForIdle = state.filesLeft > 0
            return BackgroundTaskCard(
                id: "muci-sync.\(server)", title: states.count > 1 ? "Muci Sync（\(state.name ?? state.address.host() ?? "")）" : "Muci Sync",
                systemImage: "arrow.triangle.2.circlepath", status: status,
                note: state.message ?? waitNote(.deviceSync, resources: [.network], priority: waitsForIdle ? .idleBatch : .upcoming,
                                                hasWork: !scheduler.activity(of: .deviceSync).isIdle),
                controlledDomains: nil
            )
        }
    }

    private var appUpdateCard: BackgroundTaskCard? {
        let status: String
        var note: String?
        if updateCoordinator.readyUpdate != nil {
            status = "新版本已下载，退出时安装"
        } else if case .downloading = updateCoordinator.state {
            status = "正在下载新版本"
        } else if case .preparing = updateCoordinator.state {
            status = "正在准备新版本"
        } else if updateCoordinator.isDownloadDeferred {
            status = "发现新版本，等待空闲时下载"
            note = scheduler.waitReason(for: .appUpdate, resources: [.network])?.message
        } else {
            return nil
        }
        return BackgroundTaskCard(
            id: "app-update", title: "应用更新", systemImage: "arrow.down.circle",
            status: status, note: note, controlledDomains: nil
        )
    }

    private var maintenanceCard: BackgroundTaskCard {
        let domains: [BackgroundWorkDomain] = [.cacheMaintenance, .libraryMaintenance]
        let activity = combinedActivity(domains)
        let status: String
        if activity.running > 0 {
            status = "正在整理"
        } else if !activity.isIdle {
            status = "等待整理"
        } else if let date = domains.compactMap({ scheduler.lastCompletion(of: $0) }).max() {
            status = "\(Self.relativeTime(date))已整理"
        } else {
            status = "空闲时定期整理"
        }
        return BackgroundTaskCard(
            id: "maintenance", title: "缓存整理", systemImage: "externaldrive",
            status: status,
            note: waitNote(.cacheMaintenance, resources: [.disk], hasWork: !activity.isIdle),
            controlledDomains: nil
        )
    }

    private var sourceSyncCard: BackgroundTaskCard? {
        guard let session = appSession.storeSession, session.capabilities.followsFolders, let sync = session.sync else { return nil }
        let scanning = !sync.scanning.isEmpty
        let failed = sync.failed.count
        let status: String
        var note: String? = nil
        if scanning || scheduler.activity(of: .sourceSync).running > 0 {
            status = "正在同步"
        } else if failed > 0 {
            status = "已同步"
            note = "\(failed) 个来源未能读取"
        } else {
            status = "已与文件夹保持一致"
        }
        return BackgroundTaskCard(
            id: "source-sync", title: "来源同步", systemImage: "folder",
            status: status, note: note, controlledDomains: nil
        )
    }

    private func combinedActivity(_ domains: [BackgroundWorkDomain]) -> BackgroundDomainActivity {
        var total = BackgroundDomainActivity()
        for domain in domains {
            let activity = scheduler.activity(of: domain)
            total.running += activity.running
            total.paused += activity.paused
            total.waiting += activity.waiting
        }
        return total
    }

    private static func relativeTime(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "今天 \(time) " }
        if Calendar.current.isDateInYesterday(date) { return "昨天 \(time) " }
        return "\(date.formatted(.dateTime.month().day())) "
    }
}

/// One card's content, assembled from the scheduler and the domain services.
private struct BackgroundTaskCard: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let status: String
    /// Why the task is waiting, when it is.
    let note: String?
    /// Domains the card's switch turns on and off; nil when the task has no
    /// switch of its own.
    let controlledDomains: [BackgroundWorkDomain]?
}

private struct BackgroundTaskCardView: View {
    let card: BackgroundTaskCard
    let isOn: Binding<Bool>?

    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: card.systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(themeStore.accentColor)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 4) {
                Text(card.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(themeStore.appForegroundPalette.primaryColor)
                Text(card.status)
                    .settingsDescriptionStyle()
                if let note = card.note {
                    Text(note)
                        .settingsDescriptionStyle()
                }
            }

            Spacer(minLength: 12)

            if let isOn {
                Toggle("", isOn: isOn)
                    .toggleStyle(.switch)
                    .tint(themeStore.accentColor)
                    .labelsHidden()
                    .accessibilityLabel(Text(card.title))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}
