//
//  StoreLoudnessService.swift
//  kmgccc_player
//
//  Measures the loudness of a library's songs (design §18, D11): what
//  the listener asks for, what plays soon, then the rest while the app is
//  idle. What is still to measure is a database query; each shared file, or
//  each song of a disc image, is measured once.
//

import Foundation
import MuciAudio
import MuciBackgroundWork
import MuciLibraryStore
import MuciModels
import Observation
import PlayerAutomationProtocol

@MainActor
@Observable
public final class StoreLoudnessService {
    private(set) var isEnabled = false
    public private(set) var failures: [AnalysisFailure] = []
    /// Idle measurement has run for a while; the sidebar shows a card.
    public private(set) var isBackgroundAnalysisVisible = false
    private(set) var source: StoreWorkSource!
    /// What this session saw, over what the pages have read.
    private var states: [UUID: LoudnessTrackMeasurementState] = [:]
    private var stored: [UUID: LoudnessTrackMeasurementState] = [:]
    private var settled: [UUID: Int] = [:]

    @ObservationIgnored private let session: StoreLibrarySession
    @ObservationIgnored private let playback: StorePlaybackStack
    @ObservationIgnored private var forced: Set<UUID> = []
    @ObservationIgnored private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var noticeReveal: Task<Void, Never>?
    @ObservationIgnored private var noticeEnd: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    private static let noticeDelay: Duration = .seconds(3)
    private static let noticeLinger: Duration = .seconds(60)

    init(session: StoreLibrarySession, playback: StorePlaybackStack, libraryID: UUID, owner: BackgroundWorkOwner, scheduler: BackgroundWorkScheduler) {
        self.session = session
        self.playback = playback
        source = StoreWorkSource(.init(
            name: "loudness", domain: .loudness, resources: [.compute, .disk],
            load: { [weak self] in try await self?.backlog() ?? Backlog() },
            nextRetry: { time in try await session.read { try $0.nextJobRetry([.analyzeLoudness], after: time) } },
            isEnabled: { [weak self] in self?.isEnabled == true },
            follows: { !$0.tracksInserted.isEmpty || !$0.tracksDeleted.isEmpty || !$0.media.isEmpty },
            work: { [weak self] ids, priority, context in await self?.measure(ids[0], priority, context) ?? .cancelled }
        ), libraryID: libraryID, owner: owner, scheduler: scheduler)
    }

    func start(enabled: Bool) {
        playback.loudness.onMissing = { [weak self] ids in self?.request(ids, priority: .upcoming) }
        source.start()
        setEnabled(enabled)
    }

    func close() {
        isClosed = true
        playback.loudness.onMissing = nil
        source.close()
        showNotice(false)
        for waiting in waiters.values { waiting.forEach { $0.resume() } }
        waiters.removeAll()
    }

    private static var trim: Bool { AppSettings.shared.audioAACGaplessTrimEnabled }

    private static var standard: AnalysisStandard {
        AnalysisStandard(
            kind: "loudness", version: LoudnessTrackRecord.currentCacheRecordVersion,
            expecting: [
                "$.playbackAACGaplessTrimEnabled": trim ? 1 : 0,
                "$.measurement.analyzerVersion": LoudnessMeasurement.currentAnalyzerVersion,
                "$.measurement.trimPolicyVersion": LoudnessMeasurement.currentTrimPolicyVersion,
                "$.measurement.decoderRuleVersion": LoudnessMeasurement.currentDecoderRuleVersion,
            ],
            requiring: ["$.measurement.integratedLUFS", "$.measurement.gatedBlockCount"])
    }

    private func backlog() async throws -> Backlog<String> {
        let standard = Self.standard
        let upcoming = playback.upcomingTrackIDs(limit: 20)
        let (backlog, failures) = try await session.read { store in
            let backlog = try store.analysisBacklog(standard, job: .analyzeLoudness, first: upcoming, limit: 50)
            return (backlog, backlog.failed > 0 ? try store.analysisFailures(standard, job: .analyzeLoudness) : [])
        }
        if self.failures != failures { self.failures = failures }
        return Backlog(items: backlog.items.map(\.trackID), completed: backlog.completed, remaining: backlog.remaining, failed: backlog.failed)
    }

    // MARK: Control

    /// Volume normalization was switched. On: the playing song is adjusted
    /// at once when it is measured, otherwise it is measured first and
    /// adjusted from its next play.
    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        guard enabled else {
            source.setPaused(false)
            source.cancelIdleWork()
            showNotice(false)
            return
        }
        prepareUpcoming()
        source.reload()
        guard let current = playback.playerViewModel.currentTrack?.id else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.records([current])
            if case .measured = self.state(of: current) { return }
            if case .failed = self.state(of: current) { return }
            self.request([current], priority: .userRequested)
        }
    }

    /// The next songs of the queue, when one starts to play.
    func prepareUpcoming() {
        guard isEnabled else { return }
        let upcoming = playback.upcomingTrackIDs(limit: 3).compactMap(UUID.init(uuidString:))
        Task { [weak self] in
            guard let self else { return }
            _ = await self.records(upcoming)
            self.request(upcoming.filter { self.state(of: $0) != .measured }, priority: .upcoming)
        }
    }

    public var isPausedByListener: Bool { source.isPaused }

    public func setPausedByListener(_ isPaused: Bool) {
        source.setPaused(isPaused)
        if isPaused {
            source.cancelIdleWork()
            showNotice(false)
        }
    }

    private func request(_ ids: [UUID], priority: BackgroundWorkPriority) {
        guard !isClosed else { return }
        let wanted = ids.filter {
            if case .measuring = states[$0] { return false }
            guard priority != .userRequested else { return true }
            if case .failed = states[$0] { return false }
            return states[$0] != .measured
        }
        if !wanted.isEmpty { source.request(wanted.map(\.uuidString), priority: priority) }
    }

    // MARK: Status

    public var progress: LoudnessLibraryProgress {
        LoudnessLibraryProgress(measured: source.progress.completed, failed: source.progress.failed, remaining: source.progress.remaining)
    }

    /// As known now; `records` reads what is stored.
    public func state(of id: UUID) -> LoudnessTrackMeasurementState {
        if let state = states[id] { return state }
        if let state = stored[id] { return state }
        if let priority = source.isRequested(id.uuidString) { return .waiting(priority) }
        return isEnabled ? .waiting(.idleBatch) : .unmeasured
    }

    /// Changes when a song gets a new result.
    public func revision(of id: UUID) -> Int { settled[id] ?? 0 }

    /// Stored measurements of these songs that still fit their files.
    public func records(_ ids: [UUID]) async -> [UUID: LoudnessTrackRecord] {
        guard !ids.isEmpty, !isClosed else { return [:] }
        let keys = ids.map(\.uuidString), standard = Self.standard, trim = Self.trim
        let found = try? await session.read { store in
            let decoder = JSONDecoder()
            return try store.analyses(keys, kind: standard.kind, currentVersion: standard.version).reduce(into: [UUID: LoudnessTrackRecord]()) { result, item in
                guard case .current(let analysis) = item.value, let id = UUID(uuidString: item.key),
                      var record = try? decoder.decode(LoudnessTrackRecord.self, from: analysis.values),
                      Self.isCurrent(record, trim: trim) else { return }
                record.id = id
                result[id] = record
            }
        }
        guard let found else { return [:] }
        for id in ids { stored[id] = found[id].map(Self.state) }
        return found
    }

    private nonisolated static func isCurrent(_ record: LoudnessTrackRecord, trim: Bool) -> Bool {
        guard record.cacheRecordVersion == LoudnessTrackRecord.currentCacheRecordVersion, record.playbackAACGaplessTrimEnabled == trim else { return false }
        guard let measurement = record.measurement else { return true }
        return measurement.analyzerVersion == LoudnessMeasurement.currentAnalyzerVersion
            && measurement.decoderRuleVersion == LoudnessMeasurement.currentDecoderRuleVersion
            && measurement.trimPolicyVersion == LoudnessMeasurement.currentTrimPolicyVersion
    }

    private static func state(_ record: LoudnessTrackRecord) -> LoudnessTrackMeasurementState {
        if record.measurement?.isUsable == true { return .measured }
        return .failed(record.measurement == nil ? "音频无法解码，未能测量响度。" : "这首歌曲没有可测量的声音。")
    }

    public func albumTrackIDs(of id: UUID) async -> [UUID] {
        let ids = try? await session.read { store -> [String] in
            guard let album = try store.trackAlbumID(id.uuidString) else { return [] }
            return try store.trackIDs(scope: .album(album), sort: .custom).value
        }
        return (ids ?? []).compactMap(UUID.init(uuidString:))
    }

    /// What the list of failures says about one song.
    public func failureMessage(_ failure: AnalysisFailure) -> String {
        if let id = UUID(uuidString: failure.trackID), case .failed(let message) = states[id] { return message }
        return failure.message ?? "这首歌曲没有可测量的声音。"
    }

    // MARK: Requests with a result

    /// A measurement the listener or a client asked for, as a job beside the
    /// library's writes. `force`: also songs that have a result.
    @discardableResult
    public func startMeasuring(_ ids: [UUID], force: Bool = false) -> LibraryOperationTaskDescriptor? {
        var seen = Set<UUID>()
        let ids = ids.filter { seen.insert($0).inserted }
        let operations = session.operations
        guard !isClosed, !ids.isEmpty else { return nil }
        let started = operations.startConcurrent({ [weak self] in
            await self?.measure(ids, force: force, reporter: LibraryAutomationJobReporter(operationCoordinator: operations))
        }, kind: .loudnessAnalysis, retrySpec: .loudnessAnalyze(trackIDs: ids))
        return started ? operations.taskDescriptors.last : nil
    }

    private func measure(_ ids: [UUID], force: Bool, reporter: LibraryAutomationJobReporter) async {
        for id in ids {
            if case .measuring = states[id] { continue }
            states[id] = .waiting(.userRequested)
        }
        if force { forced.formUnion(ids) }
        source.request(ids.map(\.uuidString), priority: .userRequested)
        reporter.recordProgress(completedCount: 0, totalCount: ids.count, phase: "Analyzing")
        var completed = 0, available = 0
        await withTaskCancellationHandler {
            for id in ids {
                if Task.isCancelled { break }
                await wait(for: id)
                completed += 1
                switch states[id] {
                case .measured: available += 1
                case .failed(let message): reporter.recordFailure(message, itemID: id)
                default: reporter.recordFailure("测量未完成。", itemID: id)
                }
                reporter.recordProgress(completedCount: completed, totalCount: ids.count, phase: "Analyzing")
                reporter.recordCheckpoint("Analyzed \(completed) item(s)")
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(ids) }
        }
        reporter.recordResult(.object([
            "operationType": .string(AutomationMethod.audioLoudnessAnalyze),
            "trackIDs": .array(ids.map { .string($0.uuidString) }),
            "processedCount": .number(Double(completed)),
            "availableMeasurementCount": .number(Double(available)),
            "unavailableMeasurementCount": .number(Double(completed - available)),
            "currentPlaybackUnchanged": .boolean(true),
        ]))
        reporter.recordProgress(completedCount: completed, totalCount: ids.count, phase: "Finished")
        source.reload()
    }

    private func wait(for id: UUID) async {
        switch states[id] {
        case .waiting, .measuring, .paused: await withCheckedContinuation { waiters[id, default: []].append($0) }
        default: return
        }
    }

    private func cancel(_ ids: [UUID]) {
        let open = ids.filter {
            switch states[$0] {
            case .waiting, .measuring, .paused: true
            default: false
            }
        }
        source.withdraw(open.map(\.uuidString))
        for id in open {
            states[id] = nil
            forced.remove(id)
            resume(id)
        }
    }

    private func resume(_ id: UUID) { waiters.removeValue(forKey: id)?.forEach { $0.resume() } }

    // MARK: One song

    private func measure(_ key: String, _ priority: BackgroundWorkPriority, _ context: BackgroundWorkContext) async -> BackgroundWorkOutcome {
        guard let id = UUID(uuidString: key), !isClosed else { return .cancelled }
        if priority == .idleBatch { noteIdleWork() }
        defer { if priority == .idleBatch { noteIdleWork() } }
        let isForced = forced.contains(id)
        if !isForced, let record = await records([id])[id] {
            settle(id, Self.state(record))
            return .completed
        }
        do {
            guard let target = try await session.read({ try $0.analysisTarget(trackID: key) }) else {
                return settle(id, .failed("这首歌曲已不在资料库中。"))
            }
            // `RemoteLoudness` measures these once they have arrived.
            guard !target.isRemote else { return settle(id, .failed("网络歌曲在播放时测量。")) }
            let generation = session.jobGeneration
            guard let job = try await session.read({
                try $0.claimJob(.analyzeLoudness, for: target.job, generation: generation, payload: target.inputKey)
            }) else {
                // Another song of the same file is being measured.
                try? await Task.sleep(for: .seconds(2))
                return .cancelled
            }
            states[id] = .measuring(phase: .readingTags, fraction: nil)
            do {
                let record = try await measured(id, target, context)
                let isSaved = try await session.read { store in
                    let isSaved = try store.recordAnalysis(target, kind: "loudness", algorithmVersion: record.cacheRecordVersion, values: JSONEncoder().encode(record))
                    if isSaved { try store.completeJob(job.id, generation: generation) }
                    return isSaved
                }
                guard isSaved else { throw Failure.changing }
                await tellPlayback(id)
                return settle(id, Self.state(record))
            } catch {
                let isStopped = isClosed || Task.isCancelled || context.isCancelled || error is CancellationError
                let message = (error as? Failure)?.message ?? "无法测量：\(error.localizedDescription)"
                let session = self.session
                try? await Task {
                    try await session.read { store in
                        if isStopped { try store.releaseJob(job.id, generation: generation) } else { try store.failJob(job.id, generation: generation, error: message) }
                    }
                }.value
                guard isStopped else { return settle(id, .failed(message)) }
                // Whoever waits for it keeps waiting: it is handed out again.
                if case .measuring = states[id] { states[id] = waiters[id] == nil ? nil : .waiting(.userRequested) }
                return .cancelled
            }
        } catch {
            return isClosed ? .cancelled : settle(id, .failed("无法测量：\(error.localizedDescription)"))
        }
    }

    private enum Failure: Error {
        case unreachable, changing

        var message: String {
            switch self {
            case .unreachable: "无法打开这首歌曲的音频文件。"
            case .changing: "音频文件正在变化，请稍后重试。"
            }
        }
    }

    private func measured(_ id: UUID, _ target: AnalysisTarget, _ context: BackgroundWorkContext) async throws -> LoudnessTrackRecord {
        guard let audio = try await playback.openAudio(id.uuidString, session: session) else { throw Failure.unreachable }
        defer { audio.lease.release() }
        let trim = Self.trim
        let progress: @Sendable (LoudnessAnalysisPhase, Double?) -> Void = { [weak self] phase, fraction in
            Task { @MainActor [weak self] in
                guard let self, case .measuring = self.states[id] else { return }
                self.states[id] = .measuring(phase: phase, fraction: fraction)
            }
        }
        let worker = Task.detached(priority: context.taskPriority) { () throws -> LoudnessTrackRecord in
            guard let identity = try? LoudnessMeasurer.fileIdentity(for: audio.url, selection: audio.selection) else { throw Failure.unreachable }
            // The library has not seen the file's change yet; its sync will.
            guard identity.fileSize == target.input.size,
                  abs(identity.modificationTimeNanoseconds - target.input.mtimeNs) < 2_000_000_000 else { throw Failure.changing }
            let outcome = try await LoudnessMeasurer.measure(
                trackID: id, url: audio.url, identity: identity, selection: audio.selection,
                playbackAACGaplessTrimEnabled: trim, checkpoint: context.checkpoint, progress: progress)
            guard (try? LoudnessMeasurer.fileIdentity(for: audio.url, selection: audio.selection)) == identity else { throw Failure.changing }
            return outcome.record
        }
        let record = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard trim == Self.trim else { throw Failure.changing }
        return record
    }

    /// The song or its album waits in the queue: its plan uses this now.
    private func tellPlayback(_ id: UUID) async {
        guard playback.loudness.knows(id), let inputs = try? await session.read({
            StoreLoudnessPlanner.decode(try $0.loudnessInputs([id.uuidString]).value)
        }) else { return }
        playback.loudness.absorb(inputs)
        if let album = playback.loudness.album(of: id) { playback.playbackService.loudnessAlbumMeasurementsChanged(album) }
    }

    @discardableResult
    private func settle(_ id: UUID, _ state: LoudnessTrackMeasurementState) -> BackgroundWorkOutcome {
        states[id] = state
        settled[id, default: 0] += 1
        forced.remove(id)
        resume(id)
        if case .failed(let message) = state { return .failed(message) }
        return .completed
    }

    // MARK: The sidebar's card

    /// Shown once the pass has run for a few seconds, so a short one never
    /// flashes it, and gone after a minute without progress.
    private func noteIdleWork() {
        guard isEnabled, source.hasIdleWork else { return showNotice(false) }
        if !isBackgroundAnalysisVisible, noticeReveal == nil {
            noticeReveal = Task { [weak self] in
                try? await Task.sleep(for: Self.noticeDelay)
                guard !Task.isCancelled, let self else { return }
                self.noticeReveal = nil
                self.isBackgroundAnalysisVisible = true
            }
        }
        noticeEnd?.cancel()
        noticeEnd = Task { [weak self] in
            try? await Task.sleep(for: Self.noticeLinger)
            guard !Task.isCancelled else { return }
            self?.showNotice(false)
        }
    }

    private func showNotice(_ isVisible: Bool) {
        if !isVisible {
            noticeEnd?.cancel()
            noticeEnd = nil
            noticeReveal?.cancel()
            noticeReveal = nil
        }
        if isBackgroundAnalysisVisible != isVisible { isBackgroundAnalysisVisible = isVisible }
    }
}
