//
//  UIStateViewModel.swift
//  myPlayer2
//
//  kmgccc_player - UI State ViewModel
//  Manages UI layout state (navigation, content mode).
//  Sidebar can be collapsed and restored.
//

import AppKit
import Foundation
import MotionKit
import MuciInterface
import MuciModels
import SwiftUI

extension Notification.Name {
    public static let windowPlaybackQueueVisibilityDidChange = Notification.Name("windowPlaybackQueueVisibilityDidChange")
}

/// Content mode for main area
public enum ContentMode: Equatable {
    case library
    case playbackHistory
    case nowPlaying
}

public enum SidebarNoticeStyle: Sendable {
    case success
    case info
    case warning
    case feature
}

/// Identifies a notice so the App can clear it later without disturbing a
/// newer notice for something else.
public nonisolated enum SidebarNoticeTag: String, Sendable {
    case libraryMutation
    case librarySchemaMismatch
    case libraryScan
    case audioPrograms
    case audioProgramRecovery
    case albumOrdering
    case skippedSongs
    case failedDownloads
    case finishedDownloads
}

/// Where a sidebar notice's action should take the user. Kept independent of
/// view types so notices stay `Sendable`.
public nonisolated enum SidebarNoticeDestination: Equatable, Sendable {
    case libraryImportStatus
    case audioProgramExpansion
    case albumOrderingFailures
    case librarySettings(anchor: String?)
    case revealPath(String)
    case songProblems(SongProblems.Kind)
    case retrySkippedSongs
}

public struct SidebarNotice: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let message: String
    public var detail: String? = nil
    public let style: SidebarNoticeStyle
    public var systemImage: String? = nil
    public let actionTitle: String?
    public let destination: SidebarNoticeDestination?
    public let isSticky: Bool
    public let tag: SidebarNoticeTag?
    public let sourceID: UUID?
    public var noticeKey: String? = nil
    var visibleDuration: TimeInterval? = nil

    public nonisolated init(
        message: String,
        detail: String? = nil,
        style: SidebarNoticeStyle,
        systemImage: String? = nil,
        actionTitle: String?,
        destination: SidebarNoticeDestination?,
        isSticky: Bool,
        tag: SidebarNoticeTag?,
        sourceID: UUID?,
        noticeKey: String? = nil,
        visibleDuration: TimeInterval? = nil
    ) {
        self.message = message
        self.detail = detail
        self.style = style
        self.systemImage = systemImage
        self.actionTitle = actionTitle
        self.destination = destination
        self.isSticky = isSticky
        self.tag = tag
        self.sourceID = sourceID
        self.noticeKey = noticeKey
        self.visibleDuration = visibleDuration
    }
}

public enum SettingsNavigationAction: Equatable, Sendable {
    case startExternalAudioCaptureConfiguration
}

public struct PendingSettingsNavigationRequest: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let category: SettingsCategory
    public let anchor: String?
    let action: SettingsNavigationAction?
}

/// Observable ViewModel for UI layout state.
/// - Sidebar: Toggleable with width memory
/// - Lyrics: Toggleable
/// - Content: Switches between library and now playing
@Observable
@MainActor
public final class UIStateViewModel {

    private enum StorageKey {
        static let sidebarVisible = "ui.sidebarVisible"
        static let sidebarLastWidth = "ui.sidebarLastWidth"
        static let lyricsVisible = "ui.lyricsVisible"
        static let lyricsWidth = "ui.lyricsWidth"
        static let embeddedFullscreenTransientPaneState = "ui.embeddedFullscreenTransientPaneState"
        static let lastNonEmbeddedSidebarVisible = "ui.lastNonEmbedded.sidebarVisible"
        static let lastNonEmbeddedLyricsVisible = "ui.lastNonEmbedded.lyricsVisible"
        static let lastNonEmbeddedSidebarWidth = "ui.lastNonEmbedded.sidebarWidth"
        static let lastNonEmbeddedLyricsWidth = "ui.lastNonEmbedded.lyricsWidth"
        static let splitAutosaveFrames = "NSSplitView Subview Frames AppKitMainSplitView"
    }

    private let defaults = UserDefaults.standard
    private var isLoadingPersistedLayoutState = false
    @ObservationIgnored private var sidebarNoticeDismissTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarNoticeHandlers: [UUID: SidebarNoticeHandlers] = [:]

    private struct SidebarNoticeHandlers {
        let onAction: (@MainActor () -> Void)?
        let onDismiss: (@MainActor (_ userInitiated: Bool) -> Void)?
    }

    public enum PendingMenuBarTrackAction: Equatable {
        case editTrack(UUID)
        case showTrackDetails(UUID)
        case editExternalPlaybackInfo
        case showMusicEnrichment
    }

    public var pendingSettingsNavigation: PendingSettingsNavigationRequest?
    public internal(set) var pendingSettingsNavigationAction: (id: UUID, action: SettingsNavigationAction)?
    public var pendingMenuBarTrackAction: PendingMenuBarTrackAction?
    /// The sheet that makes a playlist.
    public var isCreatingPlaylist = false

    private var motionPolicy: MotionPolicy {
        MotionPolicy.system(
            accessibilityReduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    private func motionAnimation(for token: MotionToken) -> Animation? {
        motionPolicy.animation(for: MotionTokens.standard[token])
    }

    // MARK: - Layout Visibility

    /// Whether the sidebar is currently visible.
    public var sidebarVisible: Bool = true {
        didSet {
            traceLayoutWrite(
                property: "sidebarVisible",
                value: sidebarVisible,
                oldValue: oldValue
            )
            defaults.set(sidebarVisible, forKey: StorageKey.sidebarVisible)
        }
    }

    /// Last known visible sidebar width (used when restoring).
    public var sidebarLastWidth: CGFloat = Constants.Layout.sidebarDefaultWidth {
        didSet {
            traceLayoutWrite(
                property: "sidebarLastWidth",
                value: sidebarLastWidth,
                oldValue: oldValue
            )
            defaults.set(Double(sidebarLastWidth), forKey: StorageKey.sidebarLastWidth)
        }
    }

    /// Whether the lyrics panel is visible (toggleable).
    public var lyricsVisible: Bool = false {
        didSet {
            traceLayoutWrite(
                property: "lyricsVisible",
                value: lyricsVisible,
                oldValue: oldValue
            )
            if !lyricsVisible {
                isWindowPlaybackQueueVisible = false
            }
            defaults.set(lyricsVisible, forKey: StorageKey.lyricsVisible)
        }
    }

    /// Temporarily hide the main lyrics panel when another lyrics surface
    /// (e.g. batch editor preview) is actively displayed.
    public var lyricsPanelSuppressedByModal: Bool = false

    /// Replaces the window lyrics inspector content with the current playback queue.
    /// This is intentionally transient and not persisted across launches.
    public var isWindowPlaybackQueueVisible: Bool = false {
        didSet {
            guard oldValue != isWindowPlaybackQueueVisible else { return }
            NotificationCenter.default.post(name: .windowPlaybackQueueVisibilityDidChange, object: nil)
        }
    }

    /// Author scene visibility is transient; inspector preferences remain intact.
    public var skinSceneLyricsVisible = true
    public var usesSkinScene: Bool {
        contentMode == .nowPlaying && PlayerSurroundings.current.windowSkinHasScene()
    }

    /// Current lyrics panel width (user-resizable).
    public var lyricsWidth: CGFloat = Constants.Layout.lyricsPanelDefaultWidth {
        didSet {
            traceLayoutWrite(
                property: "lyricsWidth",
                value: lyricsWidth,
                oldValue: oldValue
            )
            defaults.set(Double(lyricsWidth), forKey: StorageKey.lyricsWidth)
        }
    }

    // MARK: - Content Mode

    /// Current content mode (library, playback history, or now playing)
    public var contentMode: ContentMode = .library

    /// Optional day filter used when Home's listening calendar opens History.
    public internal(set) var playbackHistoryDate: Date?

    /// Compact, transient notice shown in the sidebar bottom status area.
    public internal(set) var sidebarNotice: SidebarNotice?
    private var queuedSidebarNotices: [SidebarNotice] = []
    public var pendingAudioAreaChoice: AudioProgramAreaChoice?
    public var libraryPlaceChoice: LibraryPlaceChoice?
    public var versionChoice: TrackVersionChoice?
    private var queuedAudioChoices: [AudioProgramAreaChoice] = []
    public internal(set) var pendingAudioExpansions: [AudioProgramExpansionProposal] = []

    func recordAudioProgramProposals(_ proposals: [AudioProgramExpansionProposal]) {
        guard !proposals.isEmpty else { return }
        for proposal in proposals {
            if let index = pendingAudioExpansions.firstIndex(where: { $0.id == proposal.id }) {
                pendingAudioExpansions[index] = proposal
            } else {
                pendingAudioExpansions.append(proposal)
            }
        }
        showSidebarNotice("有分轨待处理", style: .warning, actionTitle: "查看分轨",
            destination: .audioProgramExpansion, isSticky: true, tag: .audioPrograms)
    }

    /// Import failures outlive the progress window so a background source
    /// scan can be reviewed from the sidebar instead of sending the user to a
    /// settings page that has no error details.
    public private(set) var libraryImportFailureReports: [LibraryImportFailureReport] = []

    /// Album-order failures from the most recent import or manual action.
    /// They stay available until the listener retries, opens the album, or
    /// dismisses the notice.
    public private(set) var albumOrderingFailures: [AlbumOrderingFailure] = []

    func recordLibraryImportFailures(
        _ failures: [ImportInputFailure],
        origin: LibraryImportOrigin
    ) {
        guard !failures.isEmpty else { return }
        // One file can fail twice in one scan: the importer explains why it
        // could not decode it, and the source scan separately reports that it
        // stayed unimported. That is one problem, not two. Keep a single entry
        // per file and prefer the longer, more concrete reason.
        var unique: [ImportInputFailure] = []
        for failure in failures {
            let key = Self.importFailureKey(failure)
            if let reportIndex = libraryImportFailureReports.firstIndex(where: { report in
                report.failures.contains { Self.importFailureKey($0) == key }
            }),
               let failureIndex = libraryImportFailureReports[reportIndex].failures.firstIndex(where: {
                   Self.importFailureKey($0) == key
               }) {
                let report = libraryImportFailureReports[reportIndex]
                let stored = report.failures[failureIndex]
                if failure.message.count > stored.message.count {
                    var updated = report.failures
                    updated[failureIndex] = failure
                    libraryImportFailureReports[reportIndex] = LibraryImportFailureReport(
                        id: report.id,
                        origin: report.origin,
                        failures: updated,
                        createdAt: report.createdAt
                    )
                }
                continue
            }
            guard !unique.contains(where: { Self.importFailureKey($0) == key }) else { continue }
            unique.append(failure)
        }
        guard !unique.isEmpty else { return }
        libraryImportFailureReports.append(
            LibraryImportFailureReport(origin: origin, failures: unique)
        )
        // Keep the status surface bounded even when a disconnected source is
        // retried repeatedly over a long-running session.
        if libraryImportFailureReports.count > 12 {
            libraryImportFailureReports.removeFirst(libraryImportFailureReports.count - 12)
        }
    }

    private static func importFailureKey(_ failure: ImportInputFailure) -> String {
        failure.url.standardizedFileURL.path
    }

    /// Files at `path` or below it are no longer the library's concern.
    func removeLibraryImportFailures(at path: String) {
        let root = URL(fileURLWithPath: path).standardizedFileURL.path
        func isBelow(_ failure: ImportInputFailure) -> Bool {
            let file = Self.importFailureKey(failure)
            return file == root || file.hasPrefix(root + "/")
        }
        libraryImportFailureReports = libraryImportFailureReports.compactMap { report in
            let left = report.failures.filter { !isBelow($0) }
            guard left.count != report.failures.count else { return report }
            guard !left.isEmpty else { return nil }
            return LibraryImportFailureReport(id: report.id, origin: report.origin, failures: left, createdAt: report.createdAt)
        }
    }

    /// Songs left out since the notice about them appeared.
    public private(set) var skippedSongs: SkippedSongs?
    private var lastSkip = Date.distantPast
    private(set) var failedDownloads: [SkippedSongs.Song] = []
    /// The list that is open.
    public var shownSongProblems: SongProblems?

    /// One notice for songs left out in a row.
    func noteSkippedSongs(_ skipped: SkippedSongs) {
        guard !skipped.songs.isEmpty else { return }
        var all = Date.now.timeIntervalSince(lastSkip) < 120 ? skippedSongs ?? .init(songs: [], goesOn: true) : .init(songs: [], goesOn: true)
        lastSkip = .now
        all.add(skipped)
        skippedSongs = all
        let only = all.songs.count == 1 ? all.songs[0] : nil
        // The earlier one names another place to go to.
        dismissSidebarNotice(tag: .skippedSongs)
        showSidebarNotice(
            only.map { "无法播放“\(Self.name(of: $0))”" } ?? (all.goesOn ? "已跳过 \(all.songs.count) 首无法播放的歌曲" : "没有可以播放的歌曲"),
            detail: all.commonReason, style: .warning, duration: 20,
            actionTitle: only == nil ? "查看原因" : "重试", destination: only == nil ? .songProblems(.playback) : .retrySkippedSongs,
            tag: .skippedSongs)
    }

    private static func name(of song: SkippedSongs.Song) -> String { song.title.isEmpty ? "未知歌曲" : song.title }

    /// The songs to try again; what is left out from now on is news.
    public func takeSkippedSongs() -> [UUID] {
        let ids = skippedSongs?.retryOrder ?? []
        skippedSongs = nil
        dismissSidebarNotice(tag: .skippedSongs)
        return ids
    }

    /// Downloads the listener asked for, once the last of them is here.
    func noteFinishedDownloads(_ songs: [SkippedSongs.Song]) {
        guard let first = songs.first else { return }
        showSidebarNotice(
            songs.count == 1 ? "已下载“\(Self.name(of: first))”" : "已下载 \(songs.count) 首歌曲",
            style: .success, duration: 5, tag: .finishedDownloads)
    }

    func noteFailedDownload(_ song: SkippedSongs.Song) {
        failedDownloads = failedDownloads.filter { $0.id != song.id } + [song]
        showSidebarNotice(
            "\(failedDownloads.count) 首歌曲未能下载", detail: failedDownloads.count == 1 ? song.title : nil, style: .warning, duration: 8,
            actionTitle: "查看原因", destination: .songProblems(.download), tag: .failedDownloads)
    }

    public func showSongProblems(_ kind: SongProblems.Kind) {
        let songs = kind == .playback ? skippedSongs?.songs ?? [] : failedDownloads
        guard !songs.isEmpty else { return }
        shownSongProblems = SongProblems(kind: kind, songs: songs)
        if kind == .download { failedDownloads = [] }
    }

    public func clearLibraryImportFailureReports() {
        libraryImportFailureReports.removeAll()
    }

    /// Applies one ordering pass. Successful albums clear older failures;
    /// current failures replace the same album's stale detail.
    public func applyAlbumOrderingOutcome(_ outcome: AlbumOrderingOutcome) {
        guard !outcome.updatedAlbumIDs.isEmpty || !outcome.failures.isEmpty else { return }
        let updated = Set(outcome.updatedAlbumIDs)
        if !updated.isEmpty {
            albumOrderingFailures.removeAll { updated.contains($0.albumID) }
        }
        for failure in outcome.failures {
            if let index = albumOrderingFailures.firstIndex(where: { $0.albumID == failure.albumID }) {
                albumOrderingFailures[index] = failure
            } else {
                albumOrderingFailures.append(failure)
            }
        }
        // A large import can leave many albums waiting for a retry.
        if albumOrderingFailures.count > 200 {
            albumOrderingFailures.removeFirst(albumOrderingFailures.count - 200)
        }
        updateAlbumOrderingNotice()
    }

    func removeAlbumOrderingFailure(albumID: String) {
        albumOrderingFailures.removeAll { $0.albumID == albumID }
        updateAlbumOrderingNotice()
    }

    public func clearAlbumOrderingFailures() {
        albumOrderingFailures.removeAll()
        updateAlbumOrderingNotice()
    }

    private func updateAlbumOrderingNotice() {
        guard !albumOrderingFailures.isEmpty else { dismissSidebarNotice(tag: .albumOrdering); return }
        showSidebarNotice("\(albumOrderingFailures.count) 张专辑的曲序待整理", style: .info,
            actionTitle: "查看详情", destination: .albumOrderingFailures, isSticky: true, tag: .albumOrdering)
    }

    public func showSidebarNotice(
        _ message: String,
        detail: String? = nil,
        style: SidebarNoticeStyle = .success,
        systemImage: String? = nil,
        duration: TimeInterval? = nil,
        actionTitle: String? = nil,
        sourceID: UUID? = nil,
        destination: SidebarNoticeDestination? = nil,
        isSticky: Bool = false,
        tag: SidebarNoticeTag? = nil,
        noticeKey: String? = nil,
        onAction: (@MainActor () -> Void)? = nil,
        onDismiss: (@MainActor (_ userInitiated: Bool) -> Void)? = nil
    ) {
        if let noticeKey, hasSidebarNotice(key: noticeKey) {
            return
        }

        let notice = SidebarNotice(
            message: message,
            detail: detail,
            style: style,
            systemImage: systemImage,
            actionTitle: actionTitle,
            destination: destination,
            isSticky: isSticky,
            tag: tag,
            sourceID: sourceID,
            noticeKey: noticeKey,
            visibleDuration: duration
        )
        if onAction != nil || onDismiss != nil {
            sidebarNoticeHandlers[notice.id] = SidebarNoticeHandlers(
                onAction: onAction,
                onDismiss: onDismiss
            )
        }

        let sameTask: (SidebarNotice) -> Bool = { existing in
            if let noticeKey {
                return existing.noticeKey == noticeKey
            }
            return existing.noticeKey == nil
                && existing.sourceID == sourceID
                && existing.tag == tag
                && existing.destination == destination
        }
        if let current = sidebarNotice, current.isSticky, !sameTask(current) {
            if let index = queuedSidebarNotices.firstIndex(where: sameTask) {
                let replaced = queuedSidebarNotices[index]
                sidebarNoticeHandlers.removeValue(forKey: replaced.id)
                queuedSidebarNotices[index] = notice
            } else {
                queuedSidebarNotices.append(notice)
            }
            return
        }
        for removed in queuedSidebarNotices where sameTask(removed) {
            sidebarNoticeHandlers.removeValue(forKey: removed.id)
        }
        queuedSidebarNotices.removeAll(where: sameTask)
        if let previous = sidebarNotice, previous.id != notice.id {
            let previousHandlers = sidebarNoticeHandlers.removeValue(forKey: previous.id)
            previousHandlers?.onDismiss?(false)
        }
        presentSidebarNotice(notice)
    }

    public func hasSidebarNotice(key: String) -> Bool {
        sidebarNotice?.noticeKey == key
            || queuedSidebarNotices.contains { $0.noticeKey == key }
    }

    @discardableResult
    public func triggerSidebarNoticeAction(_ notice: SidebarNotice) -> Bool {
        guard let handler = sidebarNoticeHandlers[notice.id]?.onAction else {
            return false
        }
        handler()
        return true
    }

    private func presentSidebarNotice(_ notice: SidebarNotice) {
        sidebarNoticeDismissTask?.cancel()
        sidebarNoticeDismissTask = nil
        sidebarNotice = notice
        guard !notice.isSticky else { return }
        let duration = notice.visibleDuration ?? (notice.style == .warning ? 8 : 1.8)
        sidebarNoticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0.1, duration)))
            guard !Task.isCancelled, self?.sidebarNotice?.id == notice.id else { return }
            self?.dismissSidebarNotice(userInitiated: false)
        }
    }

    public func dismissSidebarNotice(userInitiated: Bool = false) {
        sidebarNoticeDismissTask?.cancel()
        sidebarNoticeDismissTask = nil
        let dismissed = sidebarNotice
        sidebarNotice = nil
        if let dismissed, let handlers = sidebarNoticeHandlers.removeValue(forKey: dismissed.id) {
            handlers.onDismiss?(userInitiated)
        }
        if !queuedSidebarNotices.isEmpty { presentSidebarNotice(queuedSidebarNotices.removeFirst()) }
    }

    func dismissSidebarNotice(sourceID: UUID) {
        for removed in queuedSidebarNotices where removed.sourceID == sourceID {
            let handlers = sidebarNoticeHandlers.removeValue(forKey: removed.id)
            handlers?.onDismiss?(false)
        }
        queuedSidebarNotices.removeAll { $0.sourceID == sourceID }
        if sidebarNotice?.sourceID == sourceID { dismissSidebarNotice(userInitiated: false) }
    }

    func dismissSidebarNotice(tag: SidebarNoticeTag) {
        for removed in queuedSidebarNotices where removed.tag == tag {
            let handlers = sidebarNoticeHandlers.removeValue(forKey: removed.id)
            handlers?.onDismiss?(false)
        }
        queuedSidebarNotices.removeAll { $0.tag == tag }
        if sidebarNotice?.tag == tag { dismissSidebarNotice(userInitiated: false) }
    }

    public func dismissSidebarNotice(key: String, userInitiated: Bool = false) {
        for removed in queuedSidebarNotices where removed.noticeKey == key {
            let handlers = sidebarNoticeHandlers.removeValue(forKey: removed.id)
            handlers?.onDismiss?(userInitiated)
        }
        queuedSidebarNotices.removeAll { $0.noticeKey == key }
        if sidebarNotice?.noticeKey == key {
            dismissSidebarNotice(userInitiated: userInitiated)
        }
    }

    public func requestSettingsNavigation(
        category: SettingsCategory,
        anchor: String? = nil,
        action: SettingsNavigationAction? = nil
    ) {
        let request = PendingSettingsNavigationRequest(
            category: category,
            anchor: anchor,
            action: action
        )
        pendingSettingsNavigation = request
        if let action {
            pendingSettingsNavigationAction = (id: request.id, action: action)
        }
    }

    public func consumeSettingsNavigationAction(_ action: SettingsNavigationAction) -> Bool {
        guard pendingSettingsNavigationAction?.action == action else { return false }
        pendingSettingsNavigationAction = nil
        return true
    }

    public func resetLibraryNotices() {
        pendingAudioExpansions.removeAll()
        let queued = queuedSidebarNotices
        queuedSidebarNotices.removeAll()
        for removed in queued {
            let handlers = sidebarNoticeHandlers.removeValue(forKey: removed.id)
            handlers?.onDismiss?(false)
        }
        dismissSidebarNotice(userInitiated: false)
        let choices = queuedAudioChoices + (pendingAudioAreaChoice.map { [$0] } ?? [])
        queuedAudioChoices.removeAll()
        pendingAudioAreaChoice = nil
        libraryPlaceChoice = nil
        choices.forEach { $0.finish(nil) }
    }

    func chooseAudioProgram(title: String, fileName: String, labels: [String], selected: Int,
        trackTitles: [String] = [], actionTitle: String = "导入", systemImage: String = "opticaldisc") async -> Int? {
        let requestID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                let request = AudioProgramAreaChoice(id: requestID, title: title, labels: labels,
                    trackTitles: trackTitles, actionTitle: actionTitle, systemImage: systemImage,
                    fileName: fileName, areas: Array(labels.indices), selectedArea: selected) { [weak self] index in
                        self?.queuedAudioChoices.removeAll { $0.id == requestID }
                        if self?.pendingAudioAreaChoice?.id == requestID {
                            self?.pendingAudioAreaChoice = nil
                            if self?.queuedAudioChoices.isEmpty == false {
                                self?.pendingAudioAreaChoice = self?.queuedAudioChoices.removeFirst()
                            }
                        }
                        continuation.resume(returning: index)
                    }
                if pendingAudioAreaChoice == nil { pendingAudioAreaChoice = request }
                else { queuedAudioChoices.append(request) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.pendingAudioAreaChoice?.id == requestID { self?.pendingAudioAreaChoice?.finish(nil) }
                else { self?.queuedAudioChoices.first { $0.id == requestID }?.finish(nil) }
            }
        }
    }

    public func showWindowPlaybackQueue() {
        withAnimation(motionAnimation(for: .navigation)) {
            isWindowPlaybackQueueVisible = true
        }
    }

    public func hideWindowPlaybackQueue() {
        withAnimation(motionAnimation(for: .navigation)) {
            isWindowPlaybackQueueVisible = false
        }
    }

    public func toggleWindowPlaybackQueue() {
        withAnimation(motionAnimation(for: .navigation)) {
            isWindowPlaybackQueueVisible.toggle()
        }
    }

    public init() {
        isLoadingPersistedLayoutState = true
        defer { isLoadingPersistedLayoutState = false }

        PaneLayoutTrace.log(
            "UIState.init defaults sidebar=\(describeDefault(StorageKey.sidebarVisible)) lyrics=\(describeDefault(StorageKey.lyricsVisible)) sidebarWidth=\(describeDefault(StorageKey.sidebarLastWidth)) lyricsWidth=\(describeDefault(StorageKey.lyricsWidth)) transient=\(describeDefault(StorageKey.embeddedFullscreenTransientPaneState)) splitAutosave=\(describeDefault(StorageKey.splitAutosaveFrames))"
        )

        if consumeEmbeddedFullscreenTransientPaneStateIfNeeded(reason: "UIState.init") {
            return
        }

        if defaults.object(forKey: StorageKey.sidebarVisible) != nil {
            sidebarVisible = defaults.bool(forKey: StorageKey.sidebarVisible)
        }

        let savedWidth = defaults.double(forKey: StorageKey.sidebarLastWidth)
        if savedWidth >= Double(Constants.Layout.sidebarMinWidth)
            && savedWidth <= Double(Constants.Layout.sidebarMaxWidth)
        {
            sidebarLastWidth = CGFloat(savedWidth)
        }

        if defaults.object(forKey: StorageKey.lyricsVisible) != nil {
            lyricsVisible = defaults.bool(forKey: StorageKey.lyricsVisible)
        }

        let savedLyricsWidth = defaults.double(forKey: StorageKey.lyricsWidth)
        if savedLyricsWidth >= Double(Constants.Layout.lyricsPanelMinWidth)
            && savedLyricsWidth <= Double(Constants.Layout.lyricsPanelMaxWidth)
        {
            lyricsWidth = CGFloat(savedLyricsWidth)
        }

        PaneLayoutTrace.log(
            "UIState.init applied sidebar=\(sidebarVisible) lyrics=\(lyricsVisible) sidebarWidth=\(sidebarLastWidth) lyricsWidth=\(lyricsWidth)"
        )
    }

    public func beginEmbeddedFullscreenTransientPaneState(
        sidebarVisible liveSidebarVisible: Bool,
        lyricsVisible liveLyricsVisible: Bool,
        sidebarWidth liveSidebarWidth: CGFloat,
        lyricsWidth liveLyricsWidth: CGFloat,
        reason: String
    ) {
        let resolvedSidebarWidth = validSidebarWidth(liveSidebarWidth) ? liveSidebarWidth : sidebarLastWidth
        let resolvedLyricsWidth = validLyricsWidth(liveLyricsWidth) ? liveLyricsWidth : lyricsWidth

        defaults.set(liveSidebarVisible, forKey: StorageKey.lastNonEmbeddedSidebarVisible)
        defaults.set(liveLyricsVisible, forKey: StorageKey.lastNonEmbeddedLyricsVisible)
        defaults.set(Double(resolvedSidebarWidth), forKey: StorageKey.lastNonEmbeddedSidebarWidth)
        defaults.set(Double(resolvedLyricsWidth), forKey: StorageKey.lastNonEmbeddedLyricsWidth)
        defaults.set(true, forKey: StorageKey.embeddedFullscreenTransientPaneState)

        PaneLayoutTrace.log(
            "beginEmbeddedTransient reason=\(reason) sidebar=\(liveSidebarVisible) lyrics=\(liveLyricsVisible) sidebarWidth=\(resolvedSidebarWidth) lyricsWidth=\(resolvedLyricsWidth) caller=\(PaneLayoutTrace.callerSummary(skip: 3))"
        )
    }

    public func clearEmbeddedFullscreenTransientPaneState(reason: String) {
        let wasSet = defaults.object(forKey: StorageKey.embeddedFullscreenTransientPaneState) != nil
        defaults.removeObject(forKey: StorageKey.embeddedFullscreenTransientPaneState)
        PaneLayoutTrace.log("clearEmbeddedTransient reason=\(reason) wasSet=\(wasSet)")
    }

    @discardableResult
    public func consumeEmbeddedFullscreenTransientPaneStateIfNeeded(reason: String) -> Bool {
        guard defaults.bool(forKey: StorageKey.embeddedFullscreenTransientPaneState) else {
            PaneLayoutTrace.log("consumeEmbeddedTransient skipped reason=\(reason) marker=false")
            return false
        }

        let hasSavedSidebar = defaults.object(forKey: StorageKey.lastNonEmbeddedSidebarVisible) != nil
        let hasSavedLyrics = defaults.object(forKey: StorageKey.lastNonEmbeddedLyricsVisible) != nil

        sidebarVisible = hasSavedSidebar
            ? defaults.bool(forKey: StorageKey.lastNonEmbeddedSidebarVisible)
            : true
        lyricsVisible = hasSavedLyrics
            ? defaults.bool(forKey: StorageKey.lastNonEmbeddedLyricsVisible)
            : true

        let savedSidebarWidth = defaults.double(forKey: StorageKey.lastNonEmbeddedSidebarWidth)
        if validSidebarWidth(CGFloat(savedSidebarWidth)) {
            sidebarLastWidth = CGFloat(savedSidebarWidth)
        } else {
            sidebarLastWidth = Constants.Layout.sidebarDefaultWidth
        }

        let savedLyricsWidth = defaults.double(forKey: StorageKey.lastNonEmbeddedLyricsWidth)
        if validLyricsWidth(CGFloat(savedLyricsWidth)) {
            lyricsWidth = CGFloat(savedLyricsWidth)
        } else {
            lyricsWidth = Constants.Layout.lyricsPanelDefaultWidth
        }

        defaults.set(sidebarVisible, forKey: StorageKey.sidebarVisible)
        defaults.set(lyricsVisible, forKey: StorageKey.lyricsVisible)
        defaults.set(Double(sidebarLastWidth), forKey: StorageKey.sidebarLastWidth)
        defaults.set(Double(lyricsWidth), forKey: StorageKey.lyricsWidth)
        defaults.removeObject(forKey: StorageKey.splitAutosaveFrames)
        defaults.removeObject(forKey: StorageKey.embeddedFullscreenTransientPaneState)

        PaneLayoutTrace.log(
            "consumeEmbeddedTransient repaired reason=\(reason) savedSidebar=\(hasSavedSidebar) savedLyrics=\(hasSavedLyrics) final sidebar=\(sidebarVisible) lyrics=\(lyricsVisible) sidebarWidth=\(sidebarLastWidth) lyricsWidth=\(lyricsWidth) removedSplitAutosave=true"
        )
        return true
    }

    // MARK: - Actions

    func toggleSidebar() {
        withAnimation(motionAnimation(for: .layout)) {
            sidebarVisible.toggle()
        }
    }

    public func updateSidebarWidth(_ width: CGFloat) {
        let clamped = min(
            max(width, Constants.Layout.sidebarMinWidth),
            Constants.Layout.sidebarMaxWidth
        )
        if abs(clamped - sidebarLastWidth) > 0.5 {
            sidebarLastWidth = clamped
        }
    }

    public func toggleLyrics() {
        withAnimation(motionAnimation(for: .layout)) {
            if usesSkinScene { skinSceneLyricsVisible.toggle() }
            else { lyricsVisible.toggle() }
        }
    }

    public func showNowPlaying() {
        contentMode = .nowPlaying
    }

    public func showLibrary() {
        playbackHistoryDate = nil
        contentMode = .library
    }

    public func showPlaybackHistory(for date: Date? = nil) {
        playbackHistoryDate = date.map { Calendar.current.startOfDay(for: $0) }
        contentMode = .playbackHistory
    }

    /// Force the main window out of Now Playing before presenting fullscreen UI.
    /// This uses a non-animated transaction so the page unmounts immediately and
    /// does not briefly coexist with the fullscreen player.
    @discardableResult
    public func dismissNowPlayingForFullscreenPresentation() -> Bool {
        guard contentMode == .nowPlaying else { return false }

        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            contentMode = .library
        }
        return true
    }

    private func validSidebarWidth(_ width: CGFloat) -> Bool {
        width >= Constants.Layout.sidebarMinWidth
            && width <= Constants.Layout.sidebarMaxWidth
    }

    private func validLyricsWidth(_ width: CGFloat) -> Bool {
        width >= Constants.Layout.lyricsPanelMinWidth
            && width <= Constants.Layout.lyricsPanelMaxWidth
    }

    private func describeDefault(_ key: String) -> String {
        guard let value = defaults.object(forKey: key) else { return "nil" }
        return String(describing: value)
    }

    private func traceLayoutWrite<T>(
        property: String,
        value: T,
        oldValue: T
    ) {
        PaneLayoutTrace.log(
            "UIState.\(property) \(oldValue) -> \(value) loading=\(isLoadingPersistedLayoutState) \(PaneLayoutTrace.windowState()) caller=\(PaneLayoutTrace.callerSummary(skip: 4))"
        )
    }
}
