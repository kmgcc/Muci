//
//  LibraryMigrationController.swift
//  kmgccc_player
//
//  Upgrades one library in the old JSON format at a time (design §14): checks it,
//  writes a new library beside it, verifies and opens that one. The old
//  library is only read. What was done survives a pause, a quit and a crash.
//

import AppKit
import Foundation
import MuciFoundation
import MuciLibraryStore
import Observation
import Synchronization

@MainActor
@Observable
public final class LibraryMigrationController {
    public enum Step: Int, CaseIterable, Sendable {
        case reading, songs, rest, verifying

        nonisolated init(stage: String) {
            switch stage {
            case "manifest", "library": self = .reading
            case "artists", "albums", "tracks", "reprocess": self = .songs
            case "verify": self = .verifying
            default: self = .rest
            }
        }
    }

    public struct Progress: Equatable, Sendable {
        public var step = Step.reading
        public var done = 0
        /// 0: not countable.
        public var total = 0
    }

    public enum Failure: Equatable {
        /// Checked after it was written, and something is not as it was.
        case notVerified(MigrationReport)
        case legacyInUse
        case noSpace
        /// The old library changed on every attempt.
        case keepsChanging
        case other(String)

        public static func == (a: Failure, b: Failure) -> Bool {
            switch (a, b) {
            case (.notVerified(let a), .notVerified(let b)): a.failures == b.failures
            case (.legacyInUse, .legacyInUse), (.noSpace, .noSpace), (.keepsChanging, .keepsChanging): true
            case (.other(let a), .other(let b)): a == b
            default: false
            }
        }
    }

    public enum Phase {
        case checking
        case ready(MigrationAssessment)
        case running
        /// On its way to `paused`, or to being discarded.
        case stopping
        /// Verified; the new library takes its place and opens. Too late to
        /// cancel.
        case opening
        case paused
        case failed(Failure)
        case finished(MigrationReport)
    }

    /// The library that is being upgraded, or was last.
    public private(set) var library: LegacyLibrary?
    public private(set) var phase = Phase.checking
    public private(set) var progress = Progress()
    public private(set) var plan: LibraryRegistryV2.StartedMigration?
    /// How much the old library takes; measured once the new one is open.
    public private(set) var legacySize: LegacyLibrarySize?
    public private(set) var isRemovingLegacy = false
    public private(set) var legacyRemovalError: String?
    public private(set) var isLegacyRemoved = false

    @ObservationIgnored private let libraries: LibraryManager
    @ObservationIgnored private var control: MigrationControl?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var checkID = 0
    /// Stopped only while the listener is asked about cancelling.
    @ObservationIgnored private var isHeld = false

    public init(libraries: LibraryManager) {
        self.libraries = libraries
    }

    public var isRunning: Bool {
        switch phase {
        case .running, .stopping, .opening: true
        default: false
        }
    }

    /// The new library is in use, so the old one can go.
    public var canRemoveLegacy: Bool {
        guard let library, library.isMigrated else { return false }
        return libraries.session?.context.id.uuidString.caseInsensitiveCompare(library.id) == .orderedSame
    }

    /// Old libraries that wait to be upgraded.
    public var waiting: [LegacyLibrary] { libraries.legacyLibraries.filter { !$0.isMigrated } }

    /// The one to offer: whose upgrade stopped midway, else the first.
    public var nextWaiting: LegacyLibrary? { waiting.first { $0.started != nil } ?? waiting.first }

    /// Where the new library goes.
    public var targetParent: URL? { plan.map { URL(fileURLWithPath: $0.finalPath, isDirectory: true).deletingLastPathComponent() } }
    public var isResuming: Bool { library?.started != nil }

    // MARK: Checking

    /// Takes a library up; one that is running stays.
    public func select(_ library: LegacyLibrary) {
        guard !isRunning else { return }
        self.library = library
        plan = library.started
        progress = Progress()
        legacySize = nil
        legacyRemovalError = nil
        isLegacyRemoved = false
        check()
    }

    /// Another folder for the new library; only before anything is written.
    public func choose(parent: URL) {
        guard !isRunning, library?.started == nil else { return }
        plan = nil
        check(in: parent)
    }

    public func check(in parent: URL? = nil) {
        guard let library, !isRunning else { return }
        phase = .checking
        checkID += 1
        let id = checkID
        Task {
            let plan: LibraryRegistryV2.StartedMigration
            if let started = library.started { plan = started } else {
                plan = await libraries.planMigration(of: library, in: parent ?? targetParent ?? library.root.deletingLastPathComponent())
            }
            let resuming = library.started.map { URL(fileURLWithPath: $0.migratingPath, isDirectory: true) }
            let assessment = await LibraryManager.offMainValue {
                MigrationAssessment.assess(
                    legacyRoot: library.root, targetParent: URL(fileURLWithPath: plan.finalPath, isDirectory: true).deletingLastPathComponent(),
                    resuming: resuming)
            }
            guard checkID == id, !isRunning else { return }
            self.plan = plan
            phase = .ready(assessment)
        }
    }

    // MARK: Running

    /// Starts, or goes on from where it stopped.
    public func start() {
        guard !isRunning, let library, let plan else { return }
        if case .ready(let assessment) = phase, !assessment.canStart { return }
        phase = .running
        progress = Progress()
        task = Task {
            let outcome = await run(library, plan)
            // What was written now shows as an unfinished upgrade.
            await libraries.findLegacyLibraries()
            self.library = libraries.legacyLibraries.first { $0.id == library.id } ?? self.library
            phase = outcome
            task = nil
            control = nil
        }
    }

    public func pause() {
        guard case .running = phase else { return }
        phase = .stopping
        control?.cancel()
    }

    /// Stands still while the listener is asked about cancelling.
    public func hold() {
        guard case .running = phase else { return }
        isHeld = true
        pause()
    }

    /// The answer was no: goes on if the question is what stopped it.
    public func release() {
        guard isHeld else { return }
        isHeld = false
        Task {
            await task?.value
            if case .paused = phase { start() }
        }
    }

    /// Stops and deletes what was written.
    public func discard() async {
        isHeld = false
        guard let library, let plan else { return }
        // It was faster than the question.
        if case .finished = phase { return }
        if isRunning {
            if case .running = phase { phase = .stopping }
            control?.cancel()
            await task?.value
            // It was faster than the button.
            if case .finished = phase { return }
        }
        phase = .stopping
        do {
            try await libraries.discardMigration(plan)
            phase = .checking
            select(await libraries.legacyLibrary(at: library.root) ?? library)
        } catch {
            Log.error("[Migration] not discarded: \(error)", category: .library)
            phase = .failed(.other(error.localizedDescription))
        }
    }

    /// Quitting stops it at the next song; it goes on when asked again.
    public func suspendForTermination() async {
        guard let task else { return }
        pause()
        await task.value
    }

    private func run(_ library: LegacyLibrary, _ plan: LibraryRegistryV2.StartedMigration) async -> Phase {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Upgrading the music library")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do {
            try await libraries.beginMigration(plan)
            self.library = await libraries.legacyLibrary(at: library.root) ?? library
            for _ in 0..<3 {
                let report = try await migrate(library, plan)
                guard report.failures.isEmpty else {
                    Log.error("[Migration] not verified: \(report.checks.filter { $0.value != "ok" })", category: .library)
                    return .failed(.notVerified(report))
                }
                // Asked to stop while the last songs were checked: the new
                // library waits, and going on opens it.
                if case .stopping = phase { return .paused }
                phase = .opening
                if try await libraries.finishMigration(plan) {
                    Log.info("[Migration] finished in \(Int(report.totalSeconds)) s", category: .library)
                    self.library = await libraries.legacyLibrary(at: library.root) ?? library
                    measureLegacy()
                    return .finished(report)
                }
                phase = .running
            }
            return .failed(.keepsChanging)
        } catch MigrationError.cancelled {
            return .paused
        } catch {
            Log.error("[Migration] stopped: \(error)", category: .library)
            return .failed(Self.failure(error))
        }
    }

    private func migrate(_ library: LegacyLibrary, _ plan: LibraryRegistryV2.StartedMigration) async throws -> MigrationReport {
        let control = MigrationControl()
        // Paused before this attempt began.
        if case .stopping = phase { control.cancel() }
        self.control = control
        let latest = ProgressBox()
        // The engine reports every song; the window looks ten times a second.
        let watch = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.progress != latest.value { self.progress = latest.value }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { watch.cancel() }
        let globalRoot = libraries.choices.rootURL
        return try await offMain {
            try LegacyMigrator(
                legacyRoot: library.root, targetRoot: URL(fileURLWithPath: plan.migratingPath, isDirectory: true), globalRoot: globalRoot,
                control: control) { latest.value = Progress(step: Step(stage: $0.stage), done: $0.done, total: $0.total) }
                .run()
        }
    }

    private final class ProgressBox: Sendable {
        private let storage = Mutex(Progress())
        nonisolated init() {}
        nonisolated var value: Progress {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }

    private static func failure(_ error: any Error) -> Failure {
        if case MigrationError.legacyInUse = error { return .legacyInUse }
        if LibraryStoreError.isOutOfSpace(error) { return .noSpace }
        if error is LibraryManagerError { return .other(LibraryManagerError.message(for: error)) }
        return .other((error as? LocalizedError)?.errorDescription ?? String(describing: error))
    }

    // MARK: The old library

    private func measureLegacy() {
        guard let root = library?.root else { return }
        Task {
            let size = await LibraryManager.offMainValue { LegacyLibrarySize.measure(root) }
            if library?.root == root { legacySize = size }
        }
    }

    public func removeLegacy() async {
        guard let library, canRemoveLegacy, !isRemovingLegacy else { return }
        isRemovingLegacy = true
        defer { isRemovingLegacy = false }
        do {
            try await libraries.removeLegacyLibrary(library)
            isLegacyRemoved = true
            legacyRemovalError = nil
        } catch {
            legacyRemovalError = LibraryManagerError.message(for: error)
        }
    }

    // MARK: Report

    /// Titles of songs in the new library, by ID.
    public func songTitles(_ ids: [String]) async -> [String: String] {
        guard !ids.isEmpty, let session = libraries.session, let library,
              session.context.id.uuidString.caseInsensitiveCompare(library.id) == .orderedSame else { return [:] }
        let songs = (try? await session.read { try $0.playbackSnapshots(ids).value }) ?? []
        return Dictionary(songs.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    /// Written into the new library, finished or not.
    public var reportURL: URL? {
        guard let plan else { return nil }
        return [plan.finalPath, plan.migratingPath].map { URL(fileURLWithPath: $0).appendingPathComponent(Self.reportName) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public nonisolated static let reportName = "migration-report.json"
}
