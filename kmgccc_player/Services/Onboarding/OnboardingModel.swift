//
//  OnboardingModel.swift
//  kmgccc_player
//
//  State and steps of the first-launch onboarding.
//

import AppKit
import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import Observation
import PluginKit

enum OnboardingSource: String, CaseIterable, Identifiable {
    /// Muci's own library, from this Mac or from the cloud.
    case muci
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

    /// Skipped sources stay as they were.
    init(chosen: Set<OnboardingSource>, skipped: Set<OnboardingSource>, enabled: Set<OnboardingSource>) {
        self.init(sources: chosen.union(skipped.intersection(enabled)))
    }
}

/// Outlives library switches: the window rebuilds its views around it.
@MainActor
@Observable
final class OnboardingModel {
    enum Step: Hashable {
        case features
        case sources
        /// The sources of Muci's own library. Each one that is added has its
        /// page and comes back here.
        case library
        case localMusic
        case server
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
    /// In use before; a page that is skipped leaves them as they were.
    @ObservationIgnored private let enabledSources: Set<OnboardingSource>
    private var skippedSources: Set<OnboardingSource> = []

    // Muci's library
    var isChoosingSource = false

    // Local music
    /// Chosen and not handed to the library yet.
    private(set) var musicURLs: [URL] = []
    /// Handed to the library here. They stay listed when the user comes back.
    private(set) var importedMusicURLs: [URL] = []
    var libraryMode: MusicLibraryMode = .referenced
    var displayName = "音乐资料库"
    var storageParentURL: URL
    /// Set on entering the local step: an open library receives the music,
    /// otherwise the step creates one.
    private(set) var importsIntoOpenLibrary = false
    private(set) var isWorking = false
    private(set) var errorMessage: String?
    /// Music or a server was handed to the library here, or an existing library
    /// was opened.
    private(set) var expectsLibraryTracks = false

    // Server
    private(set) var serverDraft: ServerDraft?
    struct AddedServer {
        let name: String
        let kind: String
        let symbol: String
    }
    private(set) var addedServers: [AddedServer] = []

    // External playback access
    var appleMusicAccess: AppleMusicAccessCoordinator { ExternalPlaybackPermissions.appleMusicAccess }
    private var otherPlayersCheckResult: SystemNowPlayingAvailability = .notChecked
    var otherPlayersAvailability: SystemNowPlayingAvailability {
        otherPlayersCheckResult.showingCurrentStream(
            isReceivingMetadata: appSession?.playbackCoordinator?.isReceivingSystemNowPlayingMetadata == true
        )
    }

    // First track
    private(set) var readyTracks: [Track] = []
    private(set) var chosenTrackID: UUID?
    private(set) var isPlaying = false
    private(set) var showsEnterButton = false

    private var openLibraryHasTracks = false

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

        let settings = AppSettings.shared
        var enabled: Set<OnboardingSource> = []
        if settings.enableSystemNowPlayingMode {
            enabled.insert(.otherPlayers)
        } else if settings.showPlaybackSourceSwitcher {
            enabled.insert(.appleMusic)
        }
        enabledSources = enabled
        selectedSources = isFirstLaunch ? [.muci] : enabled.union([.muci])
        Task { [weak self] in
            let hasTracks = try? await appSession.storeSession?.read { try $0.hasTracks() }
            self?.openLibraryHasTracks = hasTracks ?? false
        }
    }

    var openLibraryMode: MusicLibraryMode? { appSession?.activeLibraryMode }
    var thumbnails: LibraryThumbnails? { appSession?.storeSession?.thumbnails }

    /// Whether the first track comes from the library rather than from another player.
    var usesLocalFirstTrack: Bool {
        selectedSources.contains(.muci)
            && (expectsLibraryTracks || openLibraryHasTracks)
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
        case .library:
            advance(from: .library)
        case .localMusic, .server:
            leaveSourcePage()
        case .appleMusic:
            permissionTask?.cancel()
            skip(.appleMusic)
            advance(from: .appleMusic)
        case .otherPlayers:
            permissionTask?.cancel()
            skip(.otherPlayers)
            advance(from: .otherPlayers)
        }
    }

    private func skip(_ source: OnboardingSource) {
        selectedSources.remove(source)
        skippedSources.insert(source)
    }

    /// Return, and the trailing button.
    func performPrimaryAction() {
        guard !isWorking else { return }
        switch step {
        case .features:
            advanceFeature()
        case .sources:
            guard !selectedSources.isEmpty else { return }
            advance(from: .sources)
        case .library:
            if hasLibrarySources { advance(from: .library) } else { isChoosingSource = true }
        case .localMusic:
            if !musicURLs.isEmpty {
                startLocalMusic()
            } else if hasLocalMusic {
                leaveSourcePage()
            } else {
                chooseMusic()
            }
        case .server:
            if serverDraft?.isComplete == true { connectServer() }
        case .appleMusic:
            if appleMusicAccess.state == .allowed, !appleMusicAccess.isBusy {
                advance(from: .appleMusic)
            } else if !appleMusicAccess.isBusy {
                permissionTask?.cancel()
                permissionTask = Task { await appleMusicAccess.performPrimaryAction() }
            }
        case .otherPlayers:
            if otherPlayersAvailability.canProceed {
                advance(from: .otherPlayers)
            } else if otherPlayersAvailability != .checking {
                checkOtherPlayers()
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
        if MusicServers.areOffered, step == .localMusic || step == .server {
            returnToLibrary()
            return
        }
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
        case .library: Self.featureCount + 1
        case .localMusic, .server: Self.featureCount + 2
        case .appleMusic: Self.featureCount + 3
        case .otherPlayers: Self.featureCount + 4
        case .firstTrack: Self.featureCount + 5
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
    /// Without servers, local music is all there is to add to the library.
    private static let stepOrder: [Step] = [.sources, MusicServers.areOffered ? .library : .localMusic, .appleMusic, .otherPlayers]

    private func includes(_ step: Step) -> Bool {
        switch step {
        case .library, .localMusic: selectedSources.contains(.muci)
        case .appleMusic: selectedSources.contains(.appleMusic)
        case .otherPlayers: selectedSources.contains(.otherPlayers)
        case .features, .sources, .server, .firstTrack: true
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
            importsIntoOpenLibrary = appSession?.storeSession != nil
            step = .localMusic
        case .server:
            importsIntoOpenLibrary = appSession?.storeSession != nil
            step = .server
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
        case .features, .sources, .library, .firstTrack:
            step = target
        }
    }

    /// The pages about other players have been seen by now: what was connected
    /// there is switched on, and looking at one changes nothing.
    private func showFirstTrackOrFinish() {
        applySourceSettings()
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
        guard appSession.storeSession == nil else {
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
        skippedSources.remove(source)
    }

    /// Something was added here, or an existing library was opened.
    var hasLibrarySources: Bool { expectsLibraryTracks }

    func choose(_ type: MusicSourceType) {
        errorMessage = nil
        if type.isLocalFiles {
            enter(.localMusic)
        } else {
            serverDraft = ServerDraft(pluginID: type.id)
            enter(.server)
        }
    }

    /// Local files were added on their page, so it can be left.
    var hasLocalMusic: Bool { MusicServers.areOffered ? !importedMusicURLs.isEmpty : expectsLibraryTracks }

    /// To the list of sources, or on to the next page where there is none.
    private func leaveSourcePage() {
        if MusicServers.areOffered { returnToLibrary() } else { advance(from: .localMusic) }
    }

    /// Passwords typed for a server that was not added go away.
    private func returnToLibrary() {
        errorMessage = nil
        serverDraft = nil
        enter(.library)
    }

    private func applySourceSettings() {
        // Nothing was chosen at all.
        guard !(selectedSources.isEmpty && skippedSources.isEmpty) else { return }
        let target = OnboardingPlaybackSettings(chosen: selectedSources, skipped: skippedSources, enabled: enabledSources)
        let settings = AppSettings.shared
        settings.showPlaybackSourceSwitcher = target.showsSourceSwitcher
        settings.enableSystemNowPlayingMode = target.enablesOtherPlayers
        guard let coordinator = appSession?.playbackCoordinator else { return }
        let isDisabled = (coordinator.activeSource.isExternal && !target.showsSourceSwitcher)
            || (coordinator.activeSource == .systemNowPlaying && !target.enablesOtherPlayers)
        if isDisabled { coordinator.setActiveSource(.local) }
    }

    // MARK: - Local music

    /// The library that receives the music is new, or has had no local song.
    var asksForMode: Bool {
        !importsIntoOpenLibrary || openLibraryMode == .undecided
    }

    /// The mode of the library that receives the music.
    var importMode: MusicLibraryMode {
        asksForMode ? libraryMode : openLibraryMode ?? libraryMode
    }

    /// A library that keeps songs in place follows folders; one that copies
    /// them takes single files as well.
    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = importMode == .managed
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = LibraryInitialImportSelection.contentTypes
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
            self.run(then: { $0.advance(from: MusicServers.areOffered ? .library : .localMusic) }) { [weak self] in
                guard try await appSession.libraries.openChosen(at: url) else { throw CancellationError() }
                self?.expectsLibraryTracks = true
            }
        }
    }

    private func addMusicURLs(_ urls: [URL]) {
        var known = Set((importedMusicURLs + musicURLs).map { $0.standardizedFileURL.path })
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
        if importsIntoOpenLibrary, asksForMode, let session = appSession.storeSession {
            let mode = libraryMode
            run { [weak self] in
                defer { selection.release() }
                try await session.chooseMode(mode)
                appSession.importInBackground(selection.retainedCopy())
                self?.markMusicImported()
            }
            return
        }
        if importsIntoOpenLibrary {
            appSession.importInBackground(selection)
            markMusicImported()
            leaveSourcePage()
            return
        }

        let parent = storageParentURL
        let name = displayName
        run { [weak self] in
            defer { selection.release() }
            let creation = try await appSession.createLibrary(mode: self?.libraryMode ?? .referenced, in: parent, name: name, importing: selection)
            if case .existing(_, let root) = creation {
                guard try await appSession.libraries.openChosen(at: root) else { throw CancellationError() }
                appSession.importInBackground(selection.retainedCopy())
            }
            self?.markMusicImported()
        }
    }

    private func markMusicImported() {
        expectsLibraryTracks = true
        importedMusicURLs += musicURLs
        musicURLs = []
    }

    // MARK: - Server

    /// Clears what the last failed attempt said once the fields change.
    func clearServerError() {
        guard !isWorking else { return }
        errorMessage = nil
    }

    /// Signs in first, so a wrong password leaves no library behind.
    private func connectServer() {
        guard let appSession, let draft = serverDraft else { return }
        let password = draft.password, parent = storageParentURL, name = displayName
        run { [weak self] in
            let server: PendingServer
            do { server = try await StoreServerService.verify(draft.record(), password: password) } catch { throw ServerProblem(error) }
            if let session = appSession.storeSession {
                guard let servers = session.servers else { throw StoreLibrarySessionError.closed }
                try await servers.add(server)
            } else {
                let creation = try await appSession.createLibrary(mode: .undecided, in: parent, name: name, importing: nil, servers: [server])
                if case .existing(_, let root) = creation {
                    guard try await appSession.libraries.openChosen(at: root) else { throw CancellationError() }
                    guard let servers = appSession.storeSession?.servers else { throw StoreLibrarySessionError.closed }
                    try await servers.add(server)
                }
            }
            let plugin = MusicPlugins.shared.descriptor(server.record.pluginID)
            self?.addedServers.append(AddedServer(
                name: server.record.displayName, kind: plugin?.name ?? "", symbol: plugin?.source?.symbol ?? "server.rack"))
            self?.expectsLibraryTracks = true
        }
    }

    /// Runs one library operation of a step, then moves on.
    private func run(then next: @escaping @MainActor (OnboardingModel) -> Void = { $0.leaveSourcePage() }, _ work: @escaping @MainActor () async throws -> Void) {
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            do {
                try await work()
                isWorking = false
                next(self)
            } catch is CancellationError {
                isWorking = false
            } catch {
                isWorking = false
                errorMessage = (error as? ServerProblem)?.formDescription ?? LibraryManagerError.message(for: error)
            }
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

    // MARK: - External playback access

    func refreshPermissionsOnActivation() {
        switch step {
        case .appleMusic where !appleMusicAccess.isBusy:
            refreshAppleMusicPermission()
        case .otherPlayers where otherPlayersAvailability != .checking:
            checkOtherPlayers()
        default:
            break
        }
    }

    private func refreshAppleMusicPermission() {
        guard !appleMusicAccess.isBusy else { return }
        permissionTask?.cancel()
        permissionTask = Task { await appleMusicAccess.refresh() }
    }

    private func checkOtherPlayers() {
        guard let coordinator = appSession?.playbackCoordinator else { return }
        otherPlayersCheckResult = .checking
        permissionTask?.cancel()
        permissionTask = Task { @MainActor in
            let state = await coordinator.checkSystemNowPlayingAvailability()
            guard !Task.isCancelled else { return }
            otherPlayersCheckResult = state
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
                await self.refreshFirstTrack(elapsed: Date().timeIntervalSince(start))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refreshFirstTrack(elapsed: TimeInterval) async {
        guard let appSession else { return }
        if elapsed >= Self.enterButtonDelay { showsEnterButton = true }
        if let presentation = appSession.playbackCoordinator?.presentation {
            isPlaying = presentation.hasTrack && presentation.isPlaying
        }
        // Once a song is chosen the list holds still under the pointer.
        guard usesLocalFirstTrack, chosenTrackID == nil,
              readyTracks.count < Self.visibleTrackCount,
              let session = appSession.storeSession else { return }
        let found = await Self.readyTracks(in: session, includesTracksWithoutLyrics: elapsed >= Self.enterButtonDelay)
        guard chosenTrackID == nil else { return }
        // Songs already listed keep their place.
        let listed = Set(readyTracks.map(\.id))
        readyTracks = Array((readyTracks + found.filter { !listed.contains($0.id) }).prefix(Self.visibleTrackCount))
    }

    /// The newest songs that can play, those with lyrics first.
    static func readyTracks(in session: StoreLibrarySession, includesTracksWithoutLyrics: Bool) async -> [Track] {
        let limit = visibleTrackCount
        let ids = try? await session.read { try $0.newestPlayableTracks(limit: limit, includesTracksWithoutLyrics: includesTracksWithoutLyrics) }
        guard let ids, !ids.isEmpty else { return [] }
        return (try? await session.playback?.tracks(ids, session: session)) ?? []
    }
}
