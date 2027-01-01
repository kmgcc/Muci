//
//  AppSessionHost.swift
//  myPlayer2
//
//  kmgccc_player - App-wide shared dependency host
//  Keeps playback and queue state alive independently from window lifecycle.
//

import AppKit
import AVFoundation
import Combine
import MuciAudio
import MuciBackgroundWork
import MuciFoundation
import MuciInterface
import MuciLibraryPages
import MuciLibraryStore
import MuciLyrics
import MuciMetadata
import MuciModels
import MuciPlayer
import MuciSkins
import MuciTheme

@MainActor
final class AppSessionHost: ObservableObject {
    /// The libraries this Mac knows, and the one thing that opens, closes
    /// and changes them.
    let libraries: LibraryManager
    /// The open library, once its player and pages are in place.
    @Published private(set) var storeSession: StoreLibrarySession?
    /// The kind of the open library, to name it. What it can do is in
    /// `libraryCapabilities`.
    var activeLibraryMode: MusicLibraryMode? { storeSession?.mode }
    /// `nil` while no library is open.
    var libraryCapabilities: LibraryCapabilities? { storeSession?.capabilities }
    /// What the window's playing-track surfaces can do with the active
    /// library's tracks.
    @Published private(set) var trackActions = LibraryTrackActions.inert
    @Published private(set) var playerVM: PlayerViewModel?
    @Published private(set) var playbackCoordinator: PlaybackCoordinator?
    @Published private(set) var lyricsVM: LyricsViewModel?
    @Published private(set) var ledMeterProvider: LEDMeterServiceProvider?
    @Published private(set) var skinManager: SkinManager?
    /// True once the first `setupIfNeeded()` pass finished. Lets the window
    /// distinguish "still loading the initial library" from "no library
    /// configured" instead of showing an indefinite spinner.
    @Published private(set) var hasCompletedInitialSetup = false
    /// Whether the local App-owned automation listener is currently accepting
    /// MCP/CLI requests. The persisted preference and this live status are
    /// intentionally separate so Settings can explain a startup failure.
    @Published private(set) var isAutomationRunning = false
    /// True while a user-initiated retry is trying to establish the startup
    /// library after an exceptional open failure.
    @Published private(set) var isRetryingLibraryStartup = false
    @Published private(set) var libraryStartupFailureMessage: String?
    /// The open library's tasks, as its operation coordinator reports them.
    @Published private(set) var activeLibraryTasks: [LibraryOperationTaskDescriptor] = []
    /// Tasks the sidebar's task stack shows right now: those whose kind
    /// registered a rule that passes, after the anti-flicker delay.
    @Published private(set) var sidebarVisibleTaskIDs: Set<UUID> = []
    private var sidebarRevealTracker = SidebarTaskRevealTracker()
    private var sidebarRevealTask: Task<Void, Never>?
    private var didAutoPresentLibrarySetup = false
    /// True while the machine has no library at all (fresh install / full
    /// reset) and the setup wizard is to create the first one. Nothing exists
    /// on disk yet; closing the wizard creates the factory-default library.
    @Published private(set) var isAwaitingFirstRunLibrarySetup = false
    /// The one slot for prompts the App shows on its own initiative.
    let promptCoordinator = AppPromptCoordinator.shared
    private(set) lazy var onboarding = OnboardingController(appSession: self)
    private(set) lazy var whatsNew = WhatsNewController(appSession: self, coordinator: promptCoordinator)
    /// Upgrades libraries in the old JSON format, one at a time.
    private(set) lazy var libraryUpgrade = LibraryUpgradeFlow(libraries: libraries, coordinator: promptCoordinator)
    /// Feature discovery for this App process; created when launch setup
    /// records the install history, started once launch prompts are queued.
    private(set) var featureDiscovery: FeatureDiscoveryEngine?
    /// Contextual sidebar guide for external player audio capture.
    private(set) var externalAudioCaptureGuide: ExternalAudioCaptureGuideCoordinator?

    let uiState: UIStateViewModel
    let audioDSPController = AudioDSPController()
    lazy var audioDSPDeviceController = AudioDSPDeviceController(dsp: audioDSPController)
    let audioDSPScriptController = DSPScriptController()
    let audioProcessingGlobalsController = AudioProcessingGlobalsController()
    /// The one observer of power, heat, memory, network and system load.
    let systemConditions: SystemConditionMonitor
    /// App-level admission for deferrable work (loudness, artwork, indexes).
    let backgroundWorkScheduler: BackgroundWorkScheduler
    /// Routed-device system volume and per-device calibration for the
    /// equal-loudness node.
    let equalLoudnessController = EqualLoudnessController()
    let librarySetupFlow = LibrarySetupViewModel()

    var cacheServices: LibraryCacheServices? { storeSession?.playback?.cacheServices }

    var playbackHistoryStore: PlaybackHistoryStore {
        storeSession?.playback?.playbackHistoryStore ?? placeholderPlaybackHistoryStore
    }

    /// Shared by the history page and AppKit's main-window toolbar so search,
    /// range, multiselect, and destructive actions have one source of truth.
    /// Each library starts with its own.
    private(set) var playbackHistoryViewModel = PlaybackHistoryViewModel()

    private let placeholderPlaybackHistoryStore = PlaybackHistoryStore.inMemory()

    private var hasSetupDependencies = false
    private var pendingPlaybackCommands: [AppPlaybackCommand] = []
    private lazy var automationIPCServer: AutomationIPCServer? = {
        do {
            return try AutomationIPCServer(appSession: self)
        } catch {
            Log.error(
                "[Automation] failed to create IPC server: \(error.localizedDescription)",
                category: .library
            )
            return nil
        }
    }()

    /// Coalesces launch/reopen/menu callers while the first library session is
    /// being opened.
    private var setupTask: Task<Void, Never>?
    private var launchDiagnosticsTask: Task<Void, Never>?
    private var hasPreparedLaunchDiagnostics = false
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var playbackMemoryTimer: Timer?
    /// The last autosave or clear for the active library.
    private var lastPlaybackMemoryWrite: (libraryID: UUID, memory: PlaybackMemory?)?
    /// The queue as last written; the file is left alone until it changes.
    private var lastSavedQueue: SavedQueue?

    private struct SavedQueue: Equatable {
        let libraryID: UUID
        let revision: Int
        let playbackOrderMode: PlaybackOrderMode
    }
    private var memoryPressureObserverToken: UUID?
    private let mainThreadStallMonitor = MainThreadStallMonitor()
    private var firstUsePrewarmTask: Task<Void, Never>?
    private var lyricsPlaybackPipeline: LyricsPlaybackPipeline?
    private var didScheduleDeferredLaunchPrompts = false
    private var didPrepareTerminationSynchronously = false
    private var didFinishTerminationPreparation = false
    private var terminationPreparationStarted = false
    private var terminationPreparationGeneration = 0
    private let looksUpOnline: Bool
    private var terminationCompletions: [@MainActor @Sendable () -> Void] = []

    /// `looksUpOnline`: off in tests, so that nothing they import is searched for.
    init(libraries: LibraryManager = LibraryManager(choices: ExternalPlaybackChoices(rootURL: ExternalPlaybackChoices.defaultRootURL)), looksUpOnline: Bool = true) {
        self.libraries = libraries
        self.looksUpOnline = looksUpOnline
        uiState = UIStateViewModel()
        systemConditions = .shared
        backgroundWorkScheduler = BackgroundWorkScheduler(conditions: .shared)
        skinManager = SkinManager(catalog: SkinRegistry.catalog)
        libraries.willClose = { [weak self] in await self?.releaseLibrary() }
        libraries.didOpen = { [weak self] in await self?.publish($0) }
        libraries.didChooseMode = { [weak self] in self?.objectWillChange.send() }
        libraries.offerUpgrade = { [weak self] in self?.libraryUpgrade.request(at: $0) ?? false }
        libraries.onProblem = { [weak self] in self?.uiState.showSidebarNotice(LibraryManagerError.message(for: $0), style: .warning) }
    }

    // MARK: - Libraries

    /// Makes a library and opens it; its first music comes in the background.
    /// `servers` have been signed in to already.
    func createLibrary(mode: MusicLibraryMode, in parent: URL, name: String,
                       importing music: LibraryInitialImportSelection?, servers: [PendingServer] = []) async throws -> LibraryManager.Creation {
        let usesDefaultRoot = isAwaitingFirstRunLibrarySetup && LibraryLocationStore.usesFactoryDefaultRoot(forFirstLibraryIn: parent)
        let creation = try await libraries.create(mode: mode, in: parent, name: name, usesDefaultRoot: usesDefaultRoot)
        if case .created(let session) = creation {
            for server in servers { await add(server, to: session) }
            if let music, !music.urls.isEmpty { importInBackground(music.retainedCopy()) }
        }
        return creation
    }

    /// The library is there already, so a server that cannot be kept is only
    /// told of.
    private func add(_ server: PendingServer, to session: StoreLibrarySession) async {
        do {
            guard let servers = session.servers else { throw StoreLibrarySessionError.closed }
            try await servers.add(server)
        } catch {
            Log.error("[AppSession] server not added: \(error)", category: .library)
            uiState.showSidebarNotice("未能添加“\(server.record.displayName)”", detail: "可在音乐来源中重新添加。", style: .warning)
        }
    }

    /// Imports into the open library; takes over `selection`.
    func importInBackground(_ selection: LibraryInitialImportSelection) {
        let importer = storeSession?.importer
        Task {
            await importer?.importSelection(selection)
            selection.release()
        }
    }

    /// Opens what the launch could not, or makes a library when there is none.
    func retryLibraryStartup() async {
        guard storeSession == nil, !isRetryingLibraryStartup else { return }
        isRetryingLibraryStartup = true
        defer { isRetryingLibraryStartup = false }
        take(await libraries.retry())
    }

    private func take(_ launch: LibraryManager.Launch) {
        switch launch {
        case .opened: libraryStartupFailureMessage = nil
        case .noLibrary: isAwaitingFirstRunLibrarySetup = true
        case .needsMigration: libraryStartupFailureMessage = nil
        case .failed(let error): libraryStartupFailureMessage = LibraryManagerError.message(for: error)
        }
    }

    // MARK: - Tasks

    /// The sidebar's task cards and the hold on idle work follow the
    /// library's operations.
    private func followTasks(of session: StoreLibrarySession) {
        session.operations.onTasksDidChange = { [weak self, weak session] in
            guard let self, let session, self.storeSession === session else { return }
            self.activeLibraryTasks = session.operations.taskDescriptors
            self.updateLibraryWriteHold()
            self.refreshSidebarTaskVisibility()
        }
        session.operations.onSlowQuiescence = { [weak self] kinds in self?.noteSlowQuiescence(kinds) }
    }

    private func noteSlowQuiescence(_ kinds: [LibraryTaskKind]) {
        let labels = Set(kinds.map { kind in
            switch kind {
            case .importFiles, .ncmConversion: return "导入"
            case .sourceScan: return "来源扫描"
            case .enrichment: return "信息补全"
            case .indexUpdate: return "索引更新"
            case .libraryBundleExport: return "资料库导出"
            case .embeddedTagWrite: return "标签写入"
            case .loudnessAnalysis: return "响度分析"
            case .automation, .other: return "资料库任务"
            }
        }).sorted().joined(separator: "、")
        uiState.showSidebarNotice("正在等待\(labels)结束", style: .warning)
    }

    /// Decides which running tasks the sidebar shows. A task must pass its
    /// kind's rule for a few seconds before it appears, so short tasks never
    /// flash.
    private func refreshSidebarTaskVisibility() {
        let eligible = Set(
            activeLibraryTasks
                .filter { task in
                    guard !task.state.isTerminal else { return false }
                    if task.kind == .sourceScan {
                        return storeSession?.sync.map { !$0.scanning.isEmpty || $0.isScanningAll } == true
                    }
                    return task.kind.sidebarVisibility.shows(itemCount: task.totalCount)
                }
                .map(\.id)
        )
        let result = sidebarRevealTracker.update(
            eligible: eligible,
            now: ProcessInfo.processInfo.systemUptime
        )
        if sidebarVisibleTaskIDs != result.revealed { sidebarVisibleTaskIDs = result.revealed }
        sidebarRevealTask?.cancel()
        sidebarRevealTask = nil
        guard let delay = result.nextCheck else { return }
        sidebarRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay + 0.05))
            guard !Task.isCancelled else { return }
            self?.refreshSidebarTaskVisibility()
        }
    }

    /// While the library writes (import, enrichment, edits) idle background
    /// work steps aside. Loudness jobs and automation requests do not write.
    private func updateLibraryWriteHold() {
        let isWriting = activeLibraryTasks.contains { task in
            !task.state.isTerminal && task.kind != .loudnessAnalysis && task.kind != .automation
        }
        backgroundWorkScheduler.setHold(.libraryWrite, active: isWriting)
    }

    /// Said for as long as it lasts; idle work waits until the library can
    /// be written again.
    private func storageProblemChanged(_ problem: StoreLibrarySession.StorageProblem?) {
        backgroundWorkScheduler.setHold(.storage, active: problem != nil)
        switch problem {
        case .noSpace: uiState.showSidebarNotice("磁盘空间不足，资料库暂时无法保存改动。", detail: "腾出空间后会继续。", style: .warning, isSticky: true, noticeKey: StoreLibrarySession.storageNoticeKey)
        case .damaged: Task { await reportDamage() }
        case nil: uiState.dismissSidebarNotice(key: StoreLibrarySession.storageNoticeKey)
        }
    }

    /// The open library turned out damaged: says so, and offers its newest
    /// backup when there is one.
    private func reportDamage() async {
        guard let session = storeSession else { return }
        let (id, root) = (session.context.id, session.context.rootURL)
        let backup = await LibraryManager.offMainValue { LibraryStore.newestUsableBackup(at: root, of: id.uuidString) }
        guard storeSession === session, session.storageProblem == .damaged else { return }
        // It may still say that the disk is full.
        uiState.dismissSidebarNotice(key: StoreLibrarySession.storageNoticeKey)
        let damaged = LibraryManager.DamagedLibrary(id: id, root: root, backup: backup)
        uiState.showSidebarNotice(
            "资料库文件已损坏。",
            detail: backup == nil ? "没有可用的备份。" : "恢复备份后可以继续使用。",
            style: .warning, actionTitle: backup == nil ? nil : "恢复备份…", isSticky: true,
            noticeKey: StoreLibrarySession.storageNoticeKey,
            onAction: { [weak self] in Task { await self?.offerRecovery(of: damaged) } })
    }

    private func offerRecovery(of damaged: LibraryManager.DamagedLibrary) async {
        guard let id = damaged.id, let backup = damaged.backup else { return }
        let question = NSAlert()
        question.messageText = "恢复备份？"
        question.informativeText = LibraryManager.message(for: damaged) + "备份之后的编辑、歌单改动和播放记录会退回到当时的状态，播放将停止。"
        question.addButton(withTitle: "恢复")
        question.addButton(withTitle: "取消")
        guard await Self.answer(to: question) == .alertFirstButtonReturn else { return }
        do { _ = try await libraries.restore(id, backup: backup.name) } catch {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "未能恢复备份"
            failure.informativeText = LibraryManagerError.message(for: error)
            _ = await Self.answer(to: failure)
        }
    }

    private static func answer(to alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window = AppKitMainSplitWindowController.mainWindow else { return alert.runModal() }
        return await alert.beginSheetModal(for: window)
    }

    func automationAudioSettings() -> (
        gaplessSchedulingEnabled: Bool,
        aacGaplessTrimEnabled: Bool,
        outputDeviceUID: String?
    ) {
        let settings = AppSettings.shared
        return (
            settings.audioGaplessSchedulingEnabled,
            settings.audioAACGaplessTrimEnabled,
            settings.audioOutputDeviceUID
        )
    }

    func updateAutomationAudioSettings(
        gaplessSchedulingEnabled: Bool?,
        aacGaplessTrimEnabled: Bool?,
        outputDeviceUID: String?? = nil
    ) -> (
        gaplessSchedulingEnabled: Bool,
        aacGaplessTrimEnabled: Bool,
        outputDeviceUID: String?
    ) {
        let settings = AppSettings.shared
        if let gaplessSchedulingEnabled {
            settings.audioGaplessSchedulingEnabled = gaplessSchedulingEnabled
        }
        if let aacGaplessTrimEnabled {
            settings.audioAACGaplessTrimEnabled = aacGaplessTrimEnabled
        }
        if let outputDeviceUID, settings.audioOutputDeviceUID != outputDeviceUID {
            settings.audioOutputDeviceUID = outputDeviceUID
            NotificationCenter.default.post(name: .audioOutputDevicePreferenceDidChange, object: nil)
        }
        return automationAudioSettings()
    }

    // MARK: - Playback commands

    /// Routes menu and keyboard playback commands through the active session.
    /// During a library transaction there is a short interval in which the
    /// old coordinator has been released and the new one is not published yet;
    /// keep commands from disappearing in that interval.
    func performPlaybackCommand(_ command: AppPlaybackCommand) async {
        await setupIfNeeded()

        if let playbackCoordinator {
            applyPlaybackCommand(command, to: playbackCoordinator)
            return
        }

        guard libraries.isTransitioning else {
            Log.debug("[PlaybackCommands] ignored without active session command=\(String(describing: command))", category: .playback)
            return
        }
        pendingPlaybackCommands.append(command)
        Log.debug("[PlaybackCommands] queued during library transition command=\(String(describing: command))", category: .playback)
    }

    private func applyPlaybackCommand(_ command: AppPlaybackCommand, to coordinator: PlaybackCoordinator) {
        switch command {
        case .play:
            coordinator.resume()
        case .pause:
            coordinator.pause()
        case .playPause:
            coordinator.playPause()
        case .next:
            coordinator.next()
        case .previous:
            coordinator.previous()
        case .seekRelative(let offset):
            coordinator.seek(by: offset)
        case .seekTo(let position):
            coordinator.seek(to: position)
        }
    }

    private func flushPendingPlaybackCommands() {
        guard let playbackCoordinator, !pendingPlaybackCommands.isEmpty else { return }
        let commands = pendingPlaybackCommands
        pendingPlaybackCommands.removeAll(keepingCapacity: true)
        for command in commands {
            applyPlaybackCommand(command, to: playbackCoordinator)
        }
    }

    // MARK: - Launch

    func setupIfNeeded() async {
        if let setupTask {
            await setupTask.value
            return
        }
        if hasSetupDependencies { return }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performInitialSetup()
        }
        setupTask = task
        await task.value
        setupTask = nil
    }

    /// Applies the Settings switch to the live local automation endpoint.
    /// Existing library/playback setup is independent from this optional
    /// control plane, so a listener failure never prevents normal App use.
    @discardableResult
    func setAutomationEndpointEnabled(_ enabled: Bool) async -> Bool {
        AppSettings.shared.automationEndpointEnabled = enabled
        guard hasSetupDependencies else {
            isAutomationRunning = false
            return true
        }
        guard let automationIPCServer else {
            isAutomationRunning = false
            AppSettings.shared.automationEndpointEnabled = false
            return false
        }
        if enabled {
            do {
                try await automationIPCServer.start()
                isAutomationRunning = automationIPCServer.isRunning
                return isAutomationRunning
            } catch {
                isAutomationRunning = false
                AppSettings.shared.automationEndpointEnabled = false
                Log.error(
                    "[Automation] failed to enable IPC server: \(error.localizedDescription)",
                    category: .library
                )
                return false
            }
        }
        await automationIPCServer.stop()
        isAutomationRunning = false
        return true
    }

    /// Performs the one-time launch work. Callers must enter through
    /// `setupIfNeeded()` so concurrent launch/reopen events share one task.
    private func performInitialSetup() async {
        guard !hasSetupDependencies else { return }
        hasSetupDependencies = true
        recordInstallHistoryForLaunch()
        startLaunchDiagnosticsIfNeeded()
        await Task.yield()

        systemConditions.start()
        backgroundWorkScheduler.configurationProvider = {
            AppSettings.shared.backgroundWorkConfiguration
        }
        backgroundWorkScheduler.start()
        observe(.backgroundWorkSettingsDidChange) { $0.backgroundWorkScheduler.reevaluate() }
        TelemetryService.shared.backgroundSamplingProvider = { [weak self] in
            self?.backgroundWorkScheduler.samplingSnapshot()
        }
        TelemetryService.shared.backgroundSamplingStateDidChange = { [weak self] active, playback, foreground in
            self?.backgroundWorkScheduler.setSampling(active: active, playback: playback, foreground: foreground)
        }
        equalLoudnessController.onContextChange = { [weak self] context in
            self?.storeSession?.playback?.playbackService.setEqualLoudnessContext(context)
        }
        audioDSPDeviceController.onCurrentOutputDeviceChange = { [weak self] device in
            self?.equalLoudnessController.setRoutedDevice(device)
        }
        audioDSPDeviceController.start()
        await audioDSPDeviceController.ensureLoaded()
        equalLoudnessController.setRoutedDevice(audioDSPDeviceController.currentDevice)

        // Compile the optional fullscreen Bokeh pipelines once at launch so the
        // first lyrics/layout transition never pays that cost mid-animation.
        _ = BokehTransitionMetalContext.prewarm()
        Task.detached(priority: .utility) {
            let available = CoverProgressiveBlurRenderer.isAvailable
            Log.info("[Lifecycle] cover progressive blur available=\(available)", category: .perf)
        }

        Log.debug("[Lifecycle] AppSessionHost initial setup", category: .ui)
        mainThreadStallMonitor.start()
        startMemoryPressureMonitoring()
        installProcessLifecycleHandlers()
        var launch = await libraries.openAtLaunch()
        // Test mode shows no setup, so the library is created here.
        if case .noLibrary = launch, promptCoordinator.holdsBackUnsolicitedPrompts {
            launch = await libraries.createDefault()
        }
        take(launch)

        #if DEBUG
        DebugCrashTrigger.scheduleIfRequested()
        #endif
        hasCompletedInitialSetup = true
        scheduleDeferredLaunchPromptsIfNeeded()
        DebugUIActions.installIfEnabled(appSession: self)
        // Automation is an optional control plane. A stale socket or a
        // transient listener failure must not prevent normal playback and
        // library UI startup; the preference stays for the next launch.
        if AppSettings.shared.automationEndpointEnabled, let automationIPCServer {
            do {
                try await automationIPCServer.start()
                isAutomationRunning = automationIPCServer.isRunning
            } catch {
                Log.error("[Automation] failed to start IPC server: \(error.localizedDescription)", category: .library)
            }
        }
        ProcessMemory.trim()
        Task {
            try? await Task.sleep(for: .seconds(1))
            ProcessMemory.trim()
            try? await Task.sleep(for: .seconds(7))
            AppCaches.trimRoutinePlaybackMemory()
        }
    }

    /// Crash import and signed delivery do not depend on a readable library or
    /// hold the main window behind a network registration attempt.
    private func startLaunchDiagnosticsIfNeeded() {
        guard launchDiagnosticsTask == nil, !hasPreparedLaunchDiagnostics else { return }
        launchDiagnosticsTask = Task { @MainActor [weak self] in
            let installID = await TelemetryService.shared.prepareAnonymousInstallIDForSignedUpload()
            guard !Task.isCancelled else { return }
            MetricKitDiagnosticService.shared.start(anonymousInstallID: installID)
            await CrashReportService.shared.start(anonymousInstallID: installID)
            guard !Task.isCancelled, let self else { return }
            self.hasPreparedLaunchDiagnostics = true
            self.launchDiagnosticsTask = nil
            self.scheduleDeferredLaunchPromptsIfNeeded()
        }
    }

    /// Runs before the launch creates any library, so a fresh install still
    /// looks fresh to the cohort check.
    private func recordInstallHistoryForLaunch() {
        #if DEBUG
        PromptDebugLaunchOptions.current.prepareBeforeLaunchRecord(history: .shared)
        #endif
        let launch = AppInstallHistory.shared.recordLaunch()
        FeatureTipStore.shared.applyUpgrade(launch)
        let hasPriorInstallTraces = !launch.isFreshInstall
            || [LibraryManager.defaultRegistryURL, LegacyLibraryList.defaultURL].contains { FileManager.default.fileExists(atPath: $0.path) }
        featureDiscovery = FeatureDiscoveryEngine.makeLive(
            appSession: self,
            coordinator: promptCoordinator,
            hasPriorInstallTraces: hasPriorInstallTraces
        )
        externalAudioCaptureGuide = ExternalAudioCaptureGuideCoordinator.makeLive(
            uiState: uiState
        )
    }

    // MARK: - Old libraries

    /// Only old libraries are there, and none is open.
    var awaitsLibraryUpgrade: Bool {
        storeSession == nil && !isAwaitingFirstRunLibrarySetup && libraryStartupFailureMessage == nil
            && libraries.legacyLibraries.contains { !$0.isMigrated }
    }

    /// At each launch without a library, until one is upgraded, opened or made.
    func offerLibraryUpgradeIfNeeded() {
        if awaitsLibraryUpgrade { libraryUpgrade.request() }
    }

    // MARK: - First library

    /// When an established install has no library left, the setup wizard
    /// queues as a blocking prompt. A fresh install gets its library from the
    /// onboarding instead. The panel floats above the main window and never
    /// blocks its loading or rendering.
    func autoPresentLibrarySetupIfNeeded() {
        guard hasCompletedInitialSetup, didScheduleDeferredLaunchPrompts,
              isAwaitingFirstRunLibrarySetup, !onboarding.ownsFirstLaunch,
              !didAutoPresentLibrarySetup else { return }
        didAutoPresentLibrarySetup = true
        promptCoordinator.submit(AppPromptRequest(id: .firstRunLibrarySetup, tier: .blocking) { [weak self] in
            guard let self, self.isAwaitingFirstRunLibrarySetup,
                  self.librarySetupFlow.presentation == .none else { return false }
            Task { @MainActor in
                // Let the main window finish its first render before floating
                // the panel above it.
                try? await Task.sleep(nanoseconds: 350_000_000)
                self.presentFirstRunLibrarySetup { [weak self] in
                    self?.promptCoordinator.finish(.firstRunLibrarySetup)
                }
            }
            return true
        })
    }

    /// Opens the first-run wizard with the default location filled in, or
    /// brings the open one forward.
    func presentFirstRunLibrarySetup(onClose: @escaping @MainActor () -> Void = {}) {
        guard isAwaitingFirstRunLibrarySetup else {
            onClose()
            return
        }
        if librarySetupFlow.presentation == .none {
            librarySetupFlow.present(
                .setup(.referenced),
                storageParentURL: librarySetupFlow.defaultStorageParentURL
            )
        }
        LibrarySetupPanelPresenter.present(appSession: self, onClose: onClose)
    }

    /// Closing the first-run wizard without a library falls back to the
    /// factory-default one, so the App never stays without a library.
    func librarySetupPanelDidClose() {
        guard isAwaitingFirstRunLibrarySetup else { return }
        Task {
            // A creation or open started in the wizard continues after it
            // closes; only its absence or failure calls for the fallback.
            await waitForLibraryOperations()
            guard isAwaitingFirstRunLibrarySetup, storeSession == nil, librarySetupFlow.presentation == .none else { return }
            await makeFirstLibrary(handsOverOnFailure: true)
        }
    }

    /// Returns once a library is open, creating the factory-default one when
    /// the onboarding has not made its own.
    func ensureLibraryForOnboarding(handsOverOnFailure: Bool = false) async -> Bool {
        await waitForLibraryOperations()
        if storeSession != nil { return true }
        guard isAwaitingFirstRunLibrarySetup else { return false }
        await makeFirstLibrary(handsOverOnFailure: handsOverOnFailure)
        return storeSession != nil
    }

    private func waitForLibraryOperations() async {
        while libraries.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// `handsOverOnFailure`: the recovery surface says why there is none.
    private func makeFirstLibrary(handsOverOnFailure: Bool) async {
        let launch = await libraries.createDefault()
        if case .failed(let error) = launch {
            guard handsOverOnFailure else { return }
            libraryStartupFailureMessage = LibraryManagerError.message(for: error)
            isAwaitingFirstRunLibrarySetup = false
        }
    }

    /// Any activated library ends first-run setup, wherever it came from.
    private func concludeFirstRunLibrarySetup() {
        guard isAwaitingFirstRunLibrarySetup else { return }
        isAwaitingFirstRunLibrarySetup = false
        promptCoordinator.withdraw(.firstRunLibrarySetup)
        // The wizard closes itself when its own operation completes.
        guard librarySetupFlow.operation != .working else { return }
        librarySetupFlow.dismiss()
        LibrarySetupPanelPresenter.close()
    }

    /// Queues every launch prompt, then ends the coordinator's launch hold so
    /// tier decides the order: crash review and onboarding, release notes,
    /// then discovery and tips after the cooldown.
    private func scheduleDeferredLaunchPromptsIfNeeded() {
        guard hasCompletedInitialSetup, hasPreparedLaunchDiagnostics,
              !didScheduleDeferredLaunchPrompts else { return }
        didScheduleDeferredLaunchPrompts = true
        if onboarding.ownsFirstLaunch {
            onboarding.requestFirstLaunch()
        } else {
            whatsNew.requestIfNeeded()
            autoPresentLibrarySetupIfNeeded()
            offerLibraryUpgradeIfNeeded()
        }
        promptCoordinator.endLaunchSequence()
        if !promptCoordinator.holdsBackUnsolicitedPrompts {
            featureDiscovery?.start()
            externalAudioCaptureGuide?.start(currentSource: playbackCoordinator?.activeSource ?? .local)
        }
        Log.debug("[Lifecycle] launch prompts queued", category: .ui)

        UpdateCoordinator.shared.bindBackgroundWork(scheduler: backgroundWorkScheduler)
        UpdateCoordinator.shared.startAutomaticUpdatesIfNeeded()
    }

    // MARK: - Open library

    /// The library is open: its player and pages take their places.
    private func publish(_ session: StoreLibrarySession) async {
        guard let playback = session.playback else { return }
        let root = session.context.rootURL
        CrashReportService.shared.bindLibraryRoot(root)
        uiState.resetLibraryNotices()
        playbackHistoryViewModel = PlaybackHistoryViewModel()
        session.attach(uiState: uiState, scheduler: backgroundWorkScheduler,
                       loudnessEnabled: audioProcessingGlobalsController.configuration.loudness.enabled, looksUpOnline: looksUpOnline)
        followTasks(of: session)
        session.onStorageProblem = { [weak self] in self?.storageProblemChanged($0) }
        trackActions = .store(session, uiState: uiState)
        storeSession = session
        storageProblemChanged(session.storageProblem)
        libraryStartupFailureMessage = nil
        publishStorePlayback(playback)
        attachStoreWindow()
        await restorePlaybackMemory(session)
        concludeFirstRunLibrarySetup()
        whatsNew.libraryDidOpen()
        scheduleFirstUsePrewarm()
        if let scenario = DebugLaunchScenario.current {
            let runner = DebugLaunchRunner(scenario: scenario, session: session, uiState: uiState)
            Task { await runner.run() }
        }
    }

    /// The library is closing: nothing of the App holds on to it.
    private func releaseLibrary() async {
        savePlaybackMemory()
        storeSession?.operations.onTasksDidChange = nil
        storeSession?.operations.onSlowQuiescence = nil
        storeSession?.onStorageProblem = nil
        storageProblemChanged(nil)
        storeSession = nil
        trackActions = .inert
        audioDSPController.detachPlayback()
        audioProcessingGlobalsController.detachPlayback()
        playbackMemoryTimer?.invalidate()
        playbackMemoryTimer = nil
        lastPlaybackMemoryWrite = nil
        lastSavedQueue = nil
        firstUsePrewarmTask?.cancel()
        firstUsePrewarmTask = nil
        lyricsPlaybackPipeline = nil
        playbackCoordinator?.onPlaybackProgressChanged = nil
        AppDelegate.shared?.releaseMenuBarSession()
        await FullscreenWindowManager.shared.releaseLibrarySession()
        AppKitMainSplitWindowController.releaseActiveLibraryReferences()
        activeLibraryTasks = []
        updateLibraryWriteHold()
        refreshSidebarTaskVisibility()
        CrashReportService.shared.bindLibraryRoot(nil)
        playerVM = nil
        playbackCoordinator = nil
        lyricsVM = nil
        ledMeterProvider = nil
        mainThreadStallMonitor.playbackStateProvider = nil
    }

    /// Publishes the playback objects of the open library and connects
    /// lyrics, theme, meter and diagnostics to them.
    private func publishPlayback(
        playerVM: PlayerViewModel,
        playbackCoordinator: PlaybackCoordinator,
        lyricsVM: LyricsViewModel,
        ledMeterProvider: LEDMeterServiceProvider
    ) {
        self.playerVM = playerVM
        self.playbackCoordinator = playbackCoordinator
        flushPendingPlaybackCommands()
        self.lyricsVM = lyricsVM
        self.ledMeterProvider = ledMeterProvider

        let lyricsPlaybackPipeline = LyricsPlaybackPipeline(
            lyricsVM: lyricsVM,
            playbackCoordinator: playbackCoordinator
        )
        self.lyricsPlaybackPipeline = lyricsPlaybackPipeline

        // A local track switch resolves its artwork palette before publishing,
        // so the new colors and the new document land in the same render pass.
        playbackCoordinator.prepareSwitchAppearance = { presentation in
            guard ProcessInfo.processInfo.environment["KMGCCC_DEBUG_SKIP_SWITCH_THEME"] != "1" else { return }
            await ThemeStore.shared.updateTheme(for: presentation)
        }

        lyricsPlaybackPipeline.start()
        playbackCoordinator.onPlaybackProgressChanged = { [weak lyricsPlaybackPipeline] presentation in
            lyricsPlaybackPipeline?.syncProgressOnly(presentation)
            AppDelegate.shared?.menuBarController.handlePlaybackProgressChanged(presentation)
        }

        playbackCoordinator.onActiveSourceChanged = { [weak self, weak ledMeterProvider, weak lyricsVM, weak audioDSPController, weak audioProcessingGlobalsController] source in
            audioDSPController?.setSourceIsLocal(!source.isExternal)
            audioProcessingGlobalsController?.setSourceIsLocal(!source.isExternal)
            ledMeterProvider?.playsExternally = source.isExternal
            AudioVisualizationService.shared.setExternalMode(source.isExternal)
            ExternalAudioCaptureCoordinator.shared.syncRoutingToConsumers()
            lyricsVM?.refreshConfigFromSettings()
            self?.externalAudioCaptureGuide?.handlePlaybackSourceChanged(source)
        }
        TelemetryService.shared.configure(playbackCoordinator: playbackCoordinator)
        CrashBreadcrumbRecorder.shared.updateAppContext { context in
            context.playbackSourceCategory = TelemetryPlaybackMode(
                source: playbackCoordinator.activeSource
            ).rawValue
            context.isPlaying = playerVM.isPlaying
            context.lastOperationCategory = "library_session_active"
        }
        CrashBreadcrumbRecorder.shared.record(.dependenciesReady)
        ledMeterProvider.playsExternally = playbackCoordinator.activeSource.isExternal
        AudioVisualizationService.shared.setExternalMode(playbackCoordinator.activeSource.isExternal)
        ExternalAudioCaptureCoordinator.shared.onStateChanged = { [weak self] state, isProbing in
            self?.externalAudioCaptureGuide?.handleCaptureStateChanged(
                state,
                isAuthorizationProbing: isProbing
            )
        }
        ExternalAudioCaptureCoordinator.shared.configure(
            ledMeterProvider: ledMeterProvider,
            settings: AppSettings.shared
        )
        if externalAudioCaptureGuide?.isStarted == true {
            externalAudioCaptureGuide?.handlePlaybackSourceChanged(playbackCoordinator.activeSource)
        }

        mainThreadStallMonitor.playbackStateProvider = { [weak playerVM] in
            let isPlaying = playerVM?.isPlaying ?? false
            let trackPrefix = FirstUseHitchDiagnostics.trackIDPrefix(playerVM?.currentTrack?.id)
            let surface = LyricsSurfaceManager.shared.activeSurfaceDescription
            return (isPlaying, trackPrefix, surface)
        }
    }

    /// Playback, DSP and the meter.
    private func publishStorePlayback(_ playback: StorePlaybackStack) {
        let source = playback.playbackCoordinator.activeSource
        audioDSPController.setSourceIsLocal(!source.isExternal)
        audioProcessingGlobalsController.setSourceIsLocal(!source.isExternal)
        audioDSPScriptController.bind(dspController: audioDSPController)
        playback.playbackService.bindAudioDSP(audioDSPController)
        playback.playbackService.bindAudioDSPDevices(audioDSPDeviceController)
        playback.playbackService.bindAudioProcessingGlobals(audioProcessingGlobalsController)
        playback.playbackService.setEqualLoudnessContext(equalLoudnessController.context)
        publishPlayback(
            playerVM: playback.playerViewModel,
            playbackCoordinator: playback.playbackCoordinator,
            lyricsVM: playback.lyricsViewModel,
            ledMeterProvider: playback.ledMeterProvider
        )
        if let skinManager {
            FullscreenWindowManager.shared.configure(
                appSession: self,
                trackActions: trackActions,
                playerVM: playback.playerViewModel,
                playbackCoordinator: playback.playbackCoordinator,
                lyricsVM: playback.lyricsViewModel,
                ledMeterProvider: playback.ledMeterProvider,
                cacheServices: playback.cacheServices,
                thumbnails: storeSession?.thumbnails,
                skinManager: skinManager,
                uiState: uiState
            )
        }
        AppDelegate.shared?.configureDockPlayback(playbackCoordinator: playback.playbackCoordinator)
        AppDelegate.shared?.configureMenuBar(appSession: self)
        startPlaybackMemoryAutosave()
    }

    /// A window shown without a library holds no library observers; rebuild
    /// it the way a library switch does once the library is published.
    private func attachStoreWindow() {
        if !AppKitMainSplitWindowController.isRebuildingAfterLibrarySwitch {
            AppKitMainSplitWindowController.releaseActiveLibraryReferences()
        }
        AppKitMainSplitWindowController.rebuildAfterLibrarySwitchIfNeeded(appSession: self)
    }

    // MARK: - Process lifecycle

    private func observe(_ name: Notification.Name, in center: NotificationCenter = .default, _ body: @escaping @MainActor (AppSessionHost) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { body(self) } }
        }
        observers.append((center, token))
    }

    private func installProcessLifecycleHandlers() {
        observe(.playbackModeChanged) { $0.playerVM?.syncPlaybackOrderModeFromSettings() }
        // Libraries moved or thrown away in Finder; the sync service follows
        // the music itself.
        observe(NSApplication.didBecomeActiveNotification) { $0.reconcileLibraries() }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(NSWorkspace.didMountNotification, in: workspace) { $0.reconcileLibraries() }
        installTerminationHandlers()
    }

    private func reconcileLibraries() {
        guard hasCompletedInitialSetup, !libraries.isBusy else { return }
        Task { await libraries.reconcile() }
    }

    /// Quit and update-relaunch save playback memory and pending state
    /// first.
    private func installTerminationHandlers() {
        UpdateCoordinator.shared.terminationPreparationHandler = { [weak self] completion in
            guard let self else {
                completion()
                return
            }
            self.prepareForTermination(reason: "update-relaunch", completion: completion)
        }
        UpdateCoordinator.shared.installationDidAbortHandler = { [weak self] in
            self?.resetTerminationPreparationAfterAbortedUpdate()
        }
        AppDelegate.shouldCancelTerminationForPendingUpdateHandler = {
            UpdateCoordinator.shared.isInstallReplyPending
        }
        AppDelegate.applicationShouldTerminateHandler = { [weak self] completion in
            guard let self else {
                completion()
                return
            }
            self.prepareForTermination(reason: "normal-quit", completion: completion)
        }
        AppDelegate.applicationWillTerminateHandler = { [weak self] in
            ExternalAudioCaptureCoordinator.shared.shutdownForTermination()
            UpdateCoordinator.shared.handleApplicationWillTerminate()
            self?.prepareForTermination(reason: "app-termination")
        }
    }

    deinit {
        MainActor.assumeIsolated {
            for (center, token) in observers { center.removeObserver(token) }
            playbackMemoryTimer?.invalidate()
            if let memoryPressureObserverToken {
                systemConditions.removeObserver(memoryPressureObserverToken)
            }
            firstUsePrewarmTask?.cancel()
            launchDiagnosticsTask?.cancel()
            AppDelegate.applicationWillTerminateHandler = nil
            AppDelegate.shouldCancelTerminationForPendingUpdateHandler = nil
            UpdateCoordinator.shared.terminationPreparationHandler = nil
            UpdateCoordinator.shared.installationDidAbortHandler = nil
        }
    }

    /// Rebuildable memory caches are dropped on memory pressure events from the
    /// shared system monitor; the App has no second pressure source.
    private func startMemoryPressureMonitoring() {
        guard memoryPressureObserverToken == nil else { return }
        memoryPressureObserverToken = systemConditions.addObserver { [weak self] event in
            guard case .memoryPressure(let level) = event, level != .normal else { return }
            let reason = level == .critical ? "critical" : "warning"
            Task { @MainActor in
                await AppCaches.purgeRebuildableMemoryCaches(
                    reason: "system-memory-pressure-\(reason)",
                    cacheServices: self?.cacheServices
                )
            }
        }
    }

    private func prepareForTermination(
        reason: String,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if let completion {
            if didFinishTerminationPreparation {
                completion()
                return
            }
            terminationCompletions.append(completion)
        }

        if !didPrepareTerminationSynchronously {
            didPrepareTerminationSynchronously = true
            Log.info("[Lifecycle] Preparing for termination reason=\(reason)", category: .ui)
            TelemetryService.shared.endSession(reason: .appTerminated)
            playerVM?.prepareForTermination()
            storeSession?.playback?.settleExternalPlay()
            savePlaybackMemory()
            featureDiscovery?.flush()
        }

        guard !terminationPreparationStarted else { return }
        terminationPreparationStarted = true
        terminationPreparationGeneration += 1
        let generation = terminationPreparationGeneration

        let audioDSPController = self.audioDSPController
        let playback = storeSession?.playback
        let migration = libraryUpgrade.migration
        Task { [weak self] in
            async let migrationPause: Void = migration.suspendForTermination()
            async let helperTermination: Void = QQMusicHelperProcess.shared.terminate()
            async let dspPersistence: Void = audioDSPController.flushPendingPersistence()
            // The playing song's statistics were settled above.
            await playback?.drainRecords()
            await helperTermination
            await dspPersistence
            await migrationPause
            self?.finishTerminationPreparation(generation: generation)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.finishTerminationPreparation(generation: generation)
        }
    }

    private func finishTerminationPreparation(generation: Int) {
        guard generation == terminationPreparationGeneration,
              !didFinishTerminationPreparation else { return }
        didFinishTerminationPreparation = true
        let completions = terminationCompletions
        terminationCompletions.removeAll()
        completions.forEach { $0() }
    }

    private func resetTerminationPreparationAfterAbortedUpdate() {
        terminationPreparationGeneration += 1
        didPrepareTerminationSynchronously = false
        didFinishTerminationPreparation = false
        terminationPreparationStarted = false
        terminationCompletions.removeAll()
        Log.info("[Lifecycle] Reset termination preparation after aborted update", category: .ui)
    }

    private func scheduleFirstUsePrewarm() {
        firstUsePrewarmTask?.cancel()
        firstUsePrewarmTask = Task(priority: .background) { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            // The first text control to become first responder starts the
            // field editor, the input method session and AppleSpell, and
            // holds the main thread for hundreds of milliseconds. Paid here,
            // the first edit during playback opens without a hitch.
            TextInputSystemPrewarmer.prewarmOnce()

            try? await Task.sleep(for: .milliseconds(1_400))
            guard !Task.isCancelled, let self else { return }
            if self.playbackCoordinator?.presentation.isPlaying != true {
                CATransaction.flush()
                ProcessMemory.trim()
            }
            // The first library is loaded and the warm-up is over: idle
            // background work may start judging the machine's condition.
            self.systemConditions.markLaunchSettled()
        }
    }

    // MARK: - Playback memory

    private func startPlaybackMemoryAutosave() {
        playbackMemoryTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.savePlaybackMemory(onlyIfChanged: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackMemoryTimer = timer
    }

    private func savePlaybackMemory(onlyIfChanged: Bool = false) {
        // A migrated library keeps its ID and its songs' IDs, so the last
        // song survives the migration.
        guard let libraryID = storeSession?.context.id else { return }
        let lastWrite = lastPlaybackMemoryWrite?.libraryID == libraryID ? lastPlaybackMemoryWrite : nil
        guard playbackCoordinator?.activeSource == .local,
              let playerVM, let currentTrack = playerVM.currentTrack else {
            if onlyIfChanged, let lastWrite, lastWrite.memory == nil { return }
            PlaybackMemoryStore().clear(libraryID: libraryID)
            lastPlaybackMemoryWrite = (libraryID, nil)
            lastSavedQueue = nil
            return
        }

        // Songs that are not in the library cannot be brought back from it.
        guard playerVM.currentQueueTracks.allSatisfy(\.isInLibrary) else { return }

        let currentTime = playerVM.currentTime.isFinite ? max(0, playerVM.currentTime) : 0
        let duration = playerVM.duration.isFinite ? max(0, playerVM.duration) : 0
        let playbackOrderMode = playerVM.currentPlaybackOrderMode
        let queue = SavedQueue(libraryID: libraryID, revision: playerVM.queueRevision, playbackOrderMode: playbackOrderMode)
        if queue != lastSavedQueue {
            PlaybackMemoryStore().queueFile(for: libraryID).save(playerVM.playbackQueueSnapshot(), wait: !onlyIfChanged)
            lastSavedQueue = queue
        }

        let memory = PlaybackMemory(
            savedAt: Date(),
            trackID: currentTrack.id,
            currentTime: currentTime,
            duration: duration,
            playbackOrderMode: playbackOrderMode.rawValue
        )
        // Keep long-paused sessions recoverable after an unexpected exit.
        // Explicit saves always renew the timestamp.
        if onlyIfChanged, let last = lastWrite?.memory,
           memory.savedAt.timeIntervalSince(last.savedAt) < 60 * 60,
           last.trackID == memory.trackID,
           last.currentTime == memory.currentTime,
           last.duration == memory.duration,
           last.playbackOrderMode == memory.playbackOrderMode {
            return
        }
        PlaybackMemoryStore().save(memory, libraryID: libraryID)
        lastPlaybackMemoryWrite = (libraryID, memory)
    }

    /// Brings back the last song, its position and queue, paused: the audio
    /// is prepared at the saved position and waits for the listener. The
    /// saved memory stays, so repeated launches keep working.
    private func restorePlaybackMemory(_ session: StoreLibrarySession) async {
        let libraryID = session.context.id
        guard DebugLaunchScenario.current == nil, let playback = session.playback, let playerVM,
              let memory = await LibraryManager.offMainValue({ PlaybackMemoryStore().loadValid(libraryID: libraryID) }) else { return }
        let savedMode = memory.playbackOrderMode.flatMap(PlaybackOrderMode.init(rawValue:))
        let useWholeLibrary = savedMode == .shuffle || AppSettings.shared.playbackOrderMode == .shuffle
        let savedIDs = (memory.queueTrackIDs ?? []).map(\.uuidString)
        let restoredQueue: [Track]
        do {
            func wholeLibrary() async throws -> [Track] {
                try await playback.allTracks(session: session).filter { $0.availability != .missing }
            }
            if let snapshot = memory.queueSnapshot {
                // The snapshot names every song it needs; the rest of the library stays unread.
                var seen: Set<UUID> = []
                let ids = (snapshot.entries.map(\.trackID) + snapshot.sourceTrackIDs).filter { seen.insert($0).inserted }
                restoredQueue = try await playback.tracks(ids.map(\.uuidString), session: session).filter { $0.availability != .missing }
            } else if useWholeLibrary || savedIDs.isEmpty {
                restoredQueue = try await wholeLibrary()
            } else {
                let rebuilt = try await playback.tracks(savedIDs, session: session).filter { $0.availability != .missing }
                restoredQueue = rebuilt.isEmpty ? try await wholeLibrary() : rebuilt
            }
        } catch {
            Log.error("[PlaybackMemory] restore failed: \(error)", category: .playback)
            return
        }
        guard storeSession === session, !restoredQueue.isEmpty else { return }
        guard let startIndex = restoredQueue.firstIndex(where: { $0.id == memory.trackID }) else {
            PlaybackMemoryStore().clear(libraryID: libraryID)
            return
        }
        let restorableTime = PlaybackMemoryStore.restorableTime(from: memory)
        Log.info(
            "[PlaybackMemory] restoring paused session track=\(memory.trackID.uuidString) index=\(startIndex)/\(restoredQueue.count) savedTime=\(String(format: "%.1f", restorableTime))",
            category: .playback
        )
        playerVM.restorePausedPlayback(
            restoredQueue,
            startingAt: startIndex,
            positionSeconds: restorableTime,
            queueSnapshot: memory.queueSnapshot
        )
        playbackCoordinator?.refreshPresentation()
        lyricsPlaybackPipeline?.refreshCurrent(reason: "playback memory restored", forceLyricsReload: true)
    }
}
