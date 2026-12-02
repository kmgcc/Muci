//
//  OnboardingModel.swift
//  kmgccc_player
//
//  State and steps of the first-launch onboarding.
//

import AppKit
import Foundation
import Observation

enum OnboardingSource: String, CaseIterable, Identifiable {
    case local
    case appleMusic
    case otherPlayers

    var id: String { rawValue }
}

/// Settings the chosen sources lead to. Several sources add up.
struct OnboardingPlaybackSettings: Equatable {
    var showsSourceSwitcher: Bool
    var enablesOtherPlayers: Bool

    init(sources: Set<OnboardingSource>) {
        enablesOtherPlayers = sources.contains(.otherPlayers)
        showsSourceSwitcher = enablesOtherPlayers || sources.contains(.appleMusic)
    }
}

/// Outlives library switches: the window rebuilds its views around it.
@MainActor
@Observable
final class OnboardingModel {
    enum Step: Hashable {
        case features
        case sources
        case localMusic
        case appleMusic
        case otherPlayers
        case firstTrack
    }

    static let featureCount = 3
    static let featureDuration: Duration = .seconds(5)
    /// How long the last page waits before it offers the way into the App.
    static let enterButtonDelay: TimeInterval = 5
    static let visibleTrackCount = 5

    private(set) var step: Step = .features
    private(set) var featureIndex = 0
    var selectedSources: Set<OnboardingSource>

    // Local music
    private(set) var musicURLs: [URL] = []
    var libraryMode: MusicLibraryMode = .referenced
    var displayName = "音乐资料库"
    var storageParentURL: URL
    /// Set on entering the local step: an open library receives the music,
    /// otherwise the step creates one.
    private(set) var importsIntoOpenLibrary = false
    private(set) var isWorking = false
    private(set) var errorMessage: String?
    /// Music was handed to the library here, or an existing library was opened.
    private(set) var expectsLocalTracks = false

    // Permissions
    private(set) var appleMusicPermission: ExternalPlaybackPermissionState = .unknown
    private(set) var otherPlayersAvailability: ExternalPlaybackPermissionState = .unknown

    // First track
    private(set) var readyTracks: [Track] = []
    private(set) var chosenTrackID: UUID?
    private(set) var isPlaying = false
    private(set) var showsEnterButton = false

    @ObservationIgnored private weak var appSession: AppSessionHost?
    @ObservationIgnored private let onFinish: @MainActor (_ entersFullscreen: Bool) -> Void
    @ObservationIgnored private var firstTrackTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var didFinish = false

    /// A first launch starts from local music; a later visit starts from the
    /// sources in use.
    init(
        appSession: AppSessionHost,
        isFirstLaunch: Bool,
        onFinish: @escaping @MainActor (_ entersFullscreen: Bool) -> Void
    ) {
        self.appSession = appSession
        self.onFinish = onFinish
        storageParentURL = LibraryLocationStore.defaultLibraryRootURL
            .deletingLastPathComponent()
            .standardizedFileURL

        var sources: Set<OnboardingSource> = [.local]
        if !isFirstLaunch {
            let settings = AppSettings.shared
            if settings.enableSystemNowPlayingMode { sources.insert(.otherPlayers) }
            if settings.showPlaybackSourceSwitcher, !settings.enableSystemNowPlayingMode {
                sources.insert(.appleMusic)
            }
        }
        selectedSources = sources
    }

    var openLibraryMode: MusicLibraryMode? { appSession?.activeLibraryBinding.context?.mode }
    var artworkCache: TrackArtworkCache? { appSession?.cacheServices?.trackArtworkCache }

    /// Whether the first track comes from the library rather than from another player.
    var usesLocalFirstTrack: Bool {
        selectedSources.contains(.local)
            && (expectsLocalTracks || appSession?.libraryVM?.allTracks.isEmpty == false)
    }

    // MARK: - Navigation

    func skip() {
        guard !isWorking else { return }
        switch step {
        case .features, .firstTrack:
            finish(entersFullscreen: false)
        case .sources:
            // Nothing was chosen, so nothing changes.
            selectedSources = []
            advance(from: .sources)
        case .localMusic:
            advance(from: .localMusic)
        case .appleMusic:
            permissionTask?.cancel()
            selectedSources.remove(.appleMusic)
            advance(from: .appleMusic)
        case .otherPlayers:
            permissionTask?.cancel()
            selectedSources.remove(.otherPlayers)
            advance(from: .otherPlayers)
        }
    }

    /// Return, and the trailing button.
    func performPrimaryAction() {
        guard !isWorking else { return }
        switch step {
        case .features:
            advanceFeature()
        case .sources:
            guard !selectedSources.isEmpty else { return }
            applySourceSettings()
            advance(from: .sources)
        case .localMusic:
            if !musicURLs.isEmpty {
                startLocalMusic()
            } else if expectsLocalTracks {
                advance(from: .localMusic)
            } else {
                chooseMusic()
            }
        case .appleMusic:
            switch appleMusicPermission {
            case .allowed: advance(from: .appleMusic)
            case .manual: ExternalPlaybackPermissions.openAutomationSettings()
            case .checking: break
            case .notAllowed, .unknown: requestAppleMusicAccess()
            }
        case .otherPlayers:
            switch otherPlayersAvailability {
            case .allowed: advance(from: .otherPlayers)
            case .checking: break
            case .manual, .notAllowed, .unknown: checkOtherPlayers()
            }
        case .firstTrack:
            if isPlaying {
                finish(entersFullscreen: true)
            } else if showsEnterButton {
                finish(entersFullscreen: false)
            }
        }
    }

    func advanceFeature() {
        guard step == .features else { return }
        if featureIndex < Self.featureCount - 1 {
            featureIndex += 1
        } else {
            step = .sources
        }
    }

    func showFeature(_ index: Int) {
        guard step == .features, (0..<Self.featureCount).contains(index) else { return }
        featureIndex = index
    }

    var canGoBack: Bool { step != .features && !isWorking }

    func goBack() {
        guard canGoBack else { return }
        firstTrackTask?.cancel()
        permissionTask?.cancel()
        errorMessage = nil
        guard step != .sources else {
            step = .features
            return
        }
        let position = Self.stepOrder.firstIndex(of: step) ?? Self.stepOrder.count
        enter(Self.stepOrder.prefix(position).last(where: includes) ?? .sources)
    }

    /// How far along the pages are, counting each feature.
    var pageNumber: Int {
        switch step {
        case .features: featureIndex
        case .sources: Self.featureCount
        case .localMusic: Self.featureCount + 1
        case .appleMusic: Self.featureCount + 2
        case .otherPlayers: Self.featureCount + 3
        case .firstTrack: Self.featureCount + 4
        }
    }

    func finish(entersFullscreen: Bool) {
        guard !didFinish else { return }
        didFinish = true
        firstTrackTask?.cancel()
        permissionTask?.cancel()
        onFinish(entersFullscreen)
    }

    /// The pages between the features and the first track.
    private static let stepOrder: [Step] = [.sources, .localMusic, .appleMusic, .otherPlayers]

    private func includes(_ step: Step) -> Bool {
        switch step {
        case .localMusic: selectedSources.contains(.local)
        case .appleMusic: selectedSources.contains(.appleMusic)
        case .otherPlayers: selectedSources.contains(.otherPlayers)
        case .features, .sources, .firstTrack: true
        }
    }

    private func advance(from current: Step) {
        errorMessage = nil
        let position = Self.stepOrder.firstIndex(of: current) ?? 0
        if let next = Self.stepOrder.dropFirst(position + 1).first(where: includes) {
            enter(next)
        } else {
            showFirstTrackOrFinish()
        }
    }

    private func enter(_ target: Step) {
        switch target {
        case .localMusic:
            importsIntoOpenLibrary = appSession?.activeLibraryBinding.activeSession != nil
            step = .localMusic
        case .appleMusic:
            withOpenLibrary { [self] in
                step = .appleMusic
                refreshAppleMusicPermission()
            }
        case .otherPlayers:
            withOpenLibrary { [self] in
                step = .otherPlayers
                checkOtherPlayers()
            }
        case .features, .sources, .firstTrack:
            step = target
        }
    }

    private func showFirstTrackOrFinish() {
        let hasExternal = !selectedSources.isDisjoint(with: [.appleMusic, .otherPlayers])
        guard usesLocalFirstTrack || hasExternal else {
            finish(entersFullscreen: false)
            return
        }
        withOpenLibrary { [self] in
            step = .firstTrack
            startFirstTrackWatch()
        }
    }

    /// External pages and playback need an open library.
    private func withOpenLibrary(_ action: @escaping @MainActor () -> Void) {
        guard let appSession else { return }
        guard appSession.activeLibraryBinding.activeSession == nil else {
            action()
            return
        }
        isWorking = true
        Task { @MainActor in
            let opened = await appSession.ensureLibraryForOnboarding()
            isWorking = false
            if opened {
                action()
            } else {
                // The recovery surface behind the onboarding takes over.
                finish(entersFullscreen: false)
            }
        }
    }

    // MARK: - Sources

    func toggle(_ source: OnboardingSource) {
        if selectedSources.contains(source) {
            selectedSources.remove(source)
        } else {
            selectedSources.insert(source)
        }
    }

    private func applySourceSettings() {
        let target = OnboardingPlaybackSettings(sources: selectedSources)
        let settings = AppSettings.shared
        settings.showPlaybackSourceSwitcher = target.showsSourceSwitcher
        settings.enableSystemNowPlayingMode = target.enablesOtherPlayers
        guard let coordinator = appSession?.playbackCoordinator else { return }
        let isDisabled = (coordinator.activeSource.isExternal && !target.showsSourceSwitcher)
            || (coordinator.activeSource == .systemNowPlaying && !target.enablesOtherPlayers)
        if isDisabled { coordinator.setActiveSource(.local) }
    }

    // MARK: - Local music

    /// The mode of the library that receives the music.
    var importMode: MusicLibraryMode {
        importsIntoOpenLibrary ? openLibraryMode ?? libraryMode : libraryMode
    }

    /// A library that keeps songs in place follows folders; one that copies
    /// them takes single files as well.
    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = importMode == .managed
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = FileImportService.importSelectionContentTypes
        panel.resolvesAliases = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "添加"
        present(panel) { [weak self] in self?.addMusicURLs(panel.urls) }
    }

    func removeMusicURL(_ url: URL) {
        musicURLs.removeAll { $0 == url }
    }

    func chooseStorageLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择资料库的存储目录"
        panel.directoryURL = storageParentURL
        present(panel) { [weak self] in
            if let url = panel.url { self?.storageParentURL = url }
        }
    }

    func openExistingLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "打开"
        present(panel) { [weak self] in
            guard let self, let url = panel.url, let appSession = self.appSession else { return }
            let access = LibraryInitialImportSelection(urls: [url])
            self.run { [weak self] in
                defer { access.release() }
                _ = try await appSession.openMusicLibrary(at: url)
                self?.expectsLocalTracks = true
            } failure: {
                LibraryOpenFailure.message(for: $0)
            }
        }
    }

    private func addMusicURLs(_ urls: [URL]) {
        var known = Set(musicURLs.map { $0.standardizedFileURL.path })
        for url in urls where known.insert(url.standardizedFileURL.path).inserted {
            musicURLs.append(url)
        }
        errorMessage = nil
    }

    private func startLocalMusic() {
        guard let appSession else { return }
        let selection = LibraryInitialImportSelection(
            urls: musicURLs,
            playlistSourceEntries: LibraryImportSourceEntry.makeEntries(from: musicURLs)
        )
        if importsIntoOpenLibrary {
            appSession.importInBackgroundForOnboarding(selection.retainedCopy())
            selection.release()
            expectsLocalTracks = true
            musicURLs = []
            advance(from: .localMusic)
            return
        }

        let parent = storageParentURL
        let name = displayName
        let parentAccess = LibraryInitialImportSelection(urls: [parent])
        run { [weak self] in
            defer {
                selection.release()
                parentAccess.release()
            }
            let result = try await appSession.createMusicLibrary(
                mode: self?.libraryMode ?? .referenced,
                parentURL: parent,
                displayName: name,
                initialImportSelection: selection,
                initialImportPolicy: .background,
                allowAlternateDestinationWhenOccupied: true
            )
            switch result {
            case .created:
                break
            case .existingLibrary(let context), .existingLibraryModeMismatch(let context, _):
                _ = try await appSession.openInspectedMusicLibrary(context)
                appSession.importInBackgroundForOnboarding(selection.retainedCopy())
            }
            self?.expectsLocalTracks = true
            self?.musicURLs = []
        } failure: { error in
            Self.creationFailureMessage(error, parent: parent, displayName: name)
        }
    }

    /// Runs one library operation of the local step, then moves on.
    private func run(
        _ work: @escaping @MainActor () async throws -> Void,
        failure: @escaping @MainActor (Error) -> String
    ) {
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            do {
                try await work()
                isWorking = false
                advance(from: .localMusic)
            } catch is CancellationError {
                isWorking = false
            } catch {
                isWorking = false
                errorMessage = failure(error)
            }
        }
    }

    private static func creationFailureMessage(_ error: Error, parent: URL, displayName: String) -> String {
        switch error as? LibraryCreationError {
        case .destinationContainsUnknownItems:
            let path = parent
                .appendingPathComponent(LibraryPaths.newLibraryDirectoryName(for: displayName), isDirectory: true)
                .standardizedFileURL.path
            return "该位置已有其他内容：\(path)。请选择另一个存储目录，或清理后重试。"
        case .invalidDisplayName:
            return "资料库名称不能为空。"
        default:
            return "创建资料库失败，请检查存储目录权限后重试。"
        }
    }

    private func present(_ panel: NSOpenPanel, onSelect: @escaping @MainActor () -> Void) {
        if let window = AppKitMainSplitWindowController.mainWindow {
            panel.beginSheetModal(for: window) { response in
                if response == .OK { onSelect() }
            }
        } else {
            panel.begin { response in
                if response == .OK { onSelect() }
            }
        }
    }

    // MARK: - Permissions

    /// Re-reads the permission after the user returns from System Settings.
    func refreshPermissionsOnActivation() {
        switch step {
        case .appleMusic where appleMusicPermission != .checking:
            refreshAppleMusicPermission()
        case .otherPlayers where otherPlayersAvailability != .checking:
            checkOtherPlayers()
        default:
            break
        }
    }

    private func refreshAppleMusicPermission() {
        guard ExternalPlaybackPermissions.isAppleMusicRunning else {
            appleMusicPermission = .unknown
            return
        }
        appleMusicPermission = .checking
        permissionTask?.cancel()
        permissionTask = Task { @MainActor in
            let state = await Self.appleMusicStatus(prompt: false)
            guard !Task.isCancelled else { return }
            appleMusicPermission = state
        }
    }

    /// macOS only asks while Music is running, so Music opens first.
    private func requestAppleMusicAccess() {
        appleMusicPermission = .checking
        permissionTask?.cancel()
        permissionTask = Task { @MainActor in
            if !ExternalPlaybackPermissions.isAppleMusicRunning {
                ExternalPlaybackPermissions.launchAppleMusic()
                for _ in 0..<40 where !ExternalPlaybackPermissions.isAppleMusicRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            let state = await Self.appleMusicStatus(prompt: true)
            guard !Task.isCancelled else { return }
            appleMusicPermission = state
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private static func appleMusicStatus(prompt: Bool) async -> ExternalPlaybackPermissionState {
        await Task.detached(priority: .userInitiated) {
            ExternalPlaybackPermissions.appleMusicAutomationStatus(prompt: prompt)
        }.value
    }

    private func checkOtherPlayers() {
        guard let coordinator = appSession?.playbackCoordinator else { return }
        otherPlayersAvailability = .checking
        permissionTask?.cancel()
        permissionTask = Task { @MainActor in
            let state = await coordinator.checkSystemNowPlayingAvailability()
            guard !Task.isCancelled else { return }
            otherPlayersAvailability = state
        }
    }

    // MARK: - First track

    func play(_ track: Track) {
        guard let coordinator = appSession?.playbackCoordinator,
              let index = readyTracks.firstIndex(where: { $0.id == track.id }) else { return }
        chosenTrackID = track.id
        coordinator.playTracks(readyTracks, startingAt: index)
    }

    private func startFirstTrackWatch() {
        if !usesLocalFirstTrack, let coordinator = appSession?.playbackCoordinator {
            coordinator.setActiveSource(selectedSources.contains(.appleMusic) ? .appleMusic : .systemNowPlaying)
        }
        firstTrackTask?.cancel()
        firstTrackTask = Task { @MainActor [weak self] in
            let start = Date()
            while !Task.isCancelled, let self {
                self.refreshFirstTrack(elapsed: Date().timeIntervalSince(start))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refreshFirstTrack(elapsed: TimeInterval) {
        guard let appSession else { return }
        if elapsed >= Self.enterButtonDelay { showsEnterButton = true }
        if let presentation = appSession.playbackCoordinator?.presentation {
            isPlaying = presentation.hasTrack && presentation.isPlaying
        }
        // Once a song is chosen the list holds still under the pointer.
        guard usesLocalFirstTrack, chosenTrackID == nil,
              readyTracks.count < Self.visibleTrackCount,
              let libraryVM = appSession.libraryVM else { return }
        let found = Self.readyTracks(
            in: libraryVM.allTracks,
            includesTracksWithoutLyrics: elapsed >= Self.enterButtonDelay
        )
        // Songs already listed keep their place.
        let listed = Set(readyTracks.map(\.id))
        readyTracks = Array((readyTracks + found.filter { !listed.contains($0.id) }).prefix(Self.visibleTrackCount))
    }

    static func readyTracks(in tracks: [Track], includesTracksWithoutLyrics: Bool) -> [Track] {
        let playable = tracks.filter(\.isPlayable).sorted { $0.addedAt > $1.addedAt }
        let withLyrics = playable.filter(\.hasStoredLyrics).prefix(visibleTrackCount)
        guard includesTracksWithoutLyrics, withLyrics.count < visibleTrackCount else { return Array(withLyrics) }
        let remainder = playable.lazy.filter { !$0.hasStoredLyrics }
            .prefix(visibleTrackCount - withLyrics.count)
        return Array(withLyrics) + Array(remainder)
    }
}

extension Track {
    /// Lyrics saved with the track, read without touching the disk.
    var hasStoredLyrics: Bool {
        ttmlLyricsFileName != nil || lyricsFileName != nil
            || ttmlLyricText?.isEmpty == false || lyricsText?.isEmpty == false
    }
}
