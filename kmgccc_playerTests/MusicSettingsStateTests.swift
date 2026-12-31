import XCTest
import MuciLibraryStore
import PluginKit
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer

@MainActor
final class MusicSettingsStateTests: XCTestCase {
    func testPresentationsAreMutuallyExclusive() {
        let id = UUID()
        let viewModel = LibrarySetupViewModel()
        viewModel.present(.setup(.managed))
        viewModel.present(.reconnectRequired(libraryID: id, mode: .referenced))

        XCTAssertEqual(viewModel.presentation, .reconnectRequired(libraryID: id, mode: .referenced))
    }

    func testStorageLocationIsImplicitUntilPickerSelection() {
        let viewModel = LibrarySetupViewModel(mode: .managed)
        XCTAssertFalse(viewModel.isStorageLocationExplicitlyChosen)

        viewModel.storageParentURL = temporaryLibraryRoot()

        XCTAssertTrue(viewModel.isStorageLocationExplicitlyChosen)
    }

    func testFirstRunSetupFillsInTheDefaultLocationOnce() {
        let viewModel = LibrarySetupViewModel()
        let parent = temporaryLibraryRoot()

        viewModel.present(.setup(.referenced), storageParentURL: parent)
        XCTAssertEqual(viewModel.storageParentURL, parent)

        viewModel.dismiss()
        viewModel.present(.setup(.referenced))
        XCTAssertFalse(viewModel.isStorageLocationExplicitlyChosen)
    }

    func testNewSetupDefaultsToReferencedAndDismissInvalidatesWork() {
        let viewModel = LibrarySetupViewModel()
        XCTAssertEqual(viewModel.mode, .referenced)

        viewModel.present(.setup(.referenced))
        viewModel.storageParentURL = temporaryLibraryRoot()
        viewModel.selectedMusicURLs = [URL(fileURLWithPath: "/tmp/song.mp3")]
        let operation = viewModel.beginOperation()

        viewModel.dismiss()

        XCTAssertFalse(viewModel.isCurrentOperation(operation))
        XCTAssertEqual(viewModel.presentation, .none)
        XCTAssertEqual(viewModel.operation, .idle)
        XCTAssertTrue(viewModel.selectedMusicURLs.isEmpty)
        XCTAssertNil(viewModel.initialImportSelection)
        XCTAssertFalse(viewModel.isStorageLocationExplicitlyChosen)
    }

    /// Each source comes back to the library; how local files are kept only counts with them.
    func testANewLibraryCollectsItsSourcesBeforeItIsMade() throws {
        let viewModel = LibrarySetupViewModel(offersServers: true)
        viewModel.present(.setup(.managed))
        XCTAssertEqual(viewModel.step, .library)
        XCTAssertFalse(viewModel.hasSources)

        viewModel.choose(MusicSourceType(id: "opensubsonic", name: "", description: .init(place: .cloud, symbol: "", summary: "")))
        XCTAssertEqual(viewModel.step, .server)
        let route = try XCTUnwrap(URL(string: "https://music.example.com"))
        viewModel.accept(PendingServer(record: .init(id: "1", pluginID: "opensubsonic", displayName: "Home", account: "me", routes: [route]), password: "p"))
        XCTAssertEqual(viewModel.step, .library)
        XCTAssertNil(viewModel.serverDraft)
        XCTAssertEqual(viewModel.libraryMode, .undecided)

        viewModel.choose(.localFiles)
        XCTAssertEqual(viewModel.step, .music)
        viewModel.acceptLocalFiles()
        XCTAssertEqual(viewModel.libraryMode, .managed)
        viewModel.removeLocalFiles()
        XCTAssertEqual(viewModel.libraryMode, .undecided)
        XCTAssertTrue(viewModel.hasSources)

        viewModel.dismiss()
        XCTAssertTrue(viewModel.servers.isEmpty)
        XCTAssertFalse(viewModel.hasSources)
    }

    func testWithoutServersANewLibraryAsksForStorageMusicAndPlace() {
        let viewModel = LibrarySetupViewModel(offersServers: false)
        viewModel.present(.setup(.managed))
        XCTAssertEqual(viewModel.step, .storage)
        XCTAssertNil(viewModel.previousStep)
        viewModel.step = .music
        XCTAssertEqual(viewModel.previousStep, .storage)
        viewModel.acceptLocalFiles()
        XCTAssertEqual(viewModel.step, .library)
        XCTAssertEqual(viewModel.previousStep, .music)
        XCTAssertTrue(viewModel.hasSources)
        XCTAssertEqual(viewModel.libraryMode, .managed)
        viewModel.dismiss()
        viewModel.present(.setup(.referenced))
        XCTAssertEqual(viewModel.step, .storage)
    }

    func testOnlyARefusedPlainAddressAsksForHTTPS() {
        XCTAssertEqual(ServerProblem(SourceError.needsSecureAddress), .needsSecureAddress)
        XCTAssertEqual(ServerProblem(SourceError.setup("not a Subsonic server")), .address)
        XCTAssertFalse(ServerProblem.address.localizedDescription.contains("https"))
    }

    func testAServerDraftChecksItsAddresses() throws {
        let draft = ServerDraft(pluginID: "opensubsonic")
        draft.address = "https://music.example.com"
        draft.account = " me "
        XCTAssertFalse(draft.isComplete)
        draft.password = "p"
        XCTAssertTrue(draft.isComplete)
        XCTAssertEqual(try draft.record().account, "me")
        draft.otherAddress = "://"
        XCTAssertThrowsError(try draft.record()) { XCTAssertEqual($0 as? ServerProblem, .otherAddress) }
        draft.address = ""
        XCTAssertThrowsError(try draft.record()) { XCTAssertEqual($0 as? ServerProblem, .incompleteAddress) }
    }

    func testLibraryOperationCoordinatorCancelsAndWaitsForBackgroundWork() async {
        let coordinator = LibraryOperationCoordinator()
        let started = expectation(description: "background work started")
        let cancelled = expectation(description: "background work cancelled")

        coordinator.start {
            started.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            cancelled.fulfill()
        }

        await fulfillment(of: [started], timeout: 1)
        await coordinator.quiesceAndWait()
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testSlowQuiescenceReportsPendingTaskWithoutReleasingIt() async {
        let coordinator = LibraryOperationCoordinator(slowQuiescenceDelay: .milliseconds(20))
        let started = expectation(description: "operation started")
        let warned = expectation(description: "slow operation reported")
        warned.assertForOverFulfill = false
        var continuation: CheckedContinuation<Void, Never>?
        coordinator.onSlowQuiescence = { kinds in
            XCTAssertTrue(kinds.contains(.sourceScan))
            warned.fulfill()
        }
        coordinator.start({
            await withCheckedContinuation { value in
                continuation = value
                started.fulfill()
            }
        }, kind: .sourceScan)
        await fulfillment(of: [started], timeout: 1)
        let drain = Task { await coordinator.quiesceAndWait() }
        await fulfillment(of: [warned], timeout: 1)
        XCTAssertFalse(coordinator.taskDescriptors.isEmpty)
        coordinator.onSlowQuiescence = nil
        continuation?.resume()
        await drain.value
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    // MARK: - §14 Observable Task State

    @MainActor
    private final class LibraryTaskSnapshotLog {
        private(set) var snapshots: [[LibraryOperationTaskDescriptor]] = []

        func record(_ descriptors: [LibraryOperationTaskDescriptor]) {
            snapshots.append(descriptors)
        }

        func states(ofID id: UUID) -> [LibraryTaskState] {
            snapshots.compactMap { snapshot in
                snapshot.first { $0.id == id }?.state
            }
        }

        /// Same as `states(ofID:)` but collapses consecutive repeats caused by
        /// sibling tasks mutating the shared snapshot list.
        func distinctStates(ofID id: UUID) -> [LibraryTaskState] {
            var result: [LibraryTaskState] = []
            for snapshot in snapshots {
                guard let state = snapshot.first(where: { $0.id == id })?.state else { continue }
                if result.last != state {
                    result.append(state)
                }
            }
            return result
        }

        func lastDescriptor(withID id: UUID) -> LibraryOperationTaskDescriptor? {
            snapshots.reversed().compactMap { $0.first { $0.id == id } }.first
        }

        var maxLiveCount: Int {
            snapshots.map(\.count).max() ?? 0
        }
    }

    @MainActor
    private final class FlagBox {
        var value = false
    }

    func testLibraryTaskLifecycleOrdersQueuedRunningCompleted() async throws {
        let libraryID = UUID()
        let coordinator = LibraryOperationCoordinator(libraryID: libraryID, sessionGeneration: 42)
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        let started = expectation(description: "operation started")
        let runner = Task {
            try await coordinator.run {
                started.fulfill()
                try await Task.sleep(for: .milliseconds(100))
                return true
            }
        }

        await fulfillment(of: [started], timeout: 2)
        let operationID = try XCTUnwrap(log.snapshots.first?.first?.id)
        XCTAssertEqual(log.distinctStates(ofID: operationID), [.queued, .running])

        let value = try await runner.value
        XCTAssertTrue(value)

        XCTAssertEqual(log.distinctStates(ofID: operationID), [.queued, .running, .completed])
        let final = try XCTUnwrap(log.lastDescriptor(withID: operationID))
        XCTAssertEqual(final.kind, .other)
        XCTAssertEqual(final.libraryID, libraryID)
        XCTAssertEqual(final.sessionGeneration, 42)
        XCTAssertNotNil(final.startedAt)
        XCTAssertNotNil(final.finishedAt)
        XCTAssertNil(final.lastCheckpointLabel)
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testLibraryTaskFailsOnThrownError() async throws {
        struct ImportExplosion: Error {}
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        do {
            _ = try await coordinator.run { throw ImportExplosion() }
            XCTFail("expected the operation error to propagate")
        } catch {}

        XCTAssertEqual(
            log.snapshots.compactMap(\.first?.state),
            [.queued, .running, .failed]
        )
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testLibraryTaskRecordsPartialFailureBeforeCompleting() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        let result = try await coordinator.run { () -> Int in
            coordinator.recordPartialFailure("封面下载失败")
            coordinator.recordPartialFailure("歌词匹配失败")
            return 2
        }
        XCTAssertEqual(result, 2)

        let operationID = try XCTUnwrap(log.snapshots.first?.first?.id)
        XCTAssertEqual(
            log.states(ofID: operationID),
            [.queued, .running, .running, .running, .partialFailure]
        )
        let final = try XCTUnwrap(log.lastDescriptor(withID: operationID))
        XCTAssertEqual(final.partialFailureSummaries, ["封面下载失败", "歌词匹配失败"])
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testLibraryTaskCheckpointTransitionsWithLabelAndKind() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        _ = try await coordinator.run(as: .sourceScan) {
            coordinator.recordCheckpoint("来源扫描中")
        }

        let operationID = try XCTUnwrap(log.snapshots.first?.first?.id)
        XCTAssertEqual(
            log.distinctStates(ofID: operationID),
            [.queued, .running, .checkpointed, .completed]
        )
        let checkpointed = try XCTUnwrap(
            log.snapshots.lazy.compactMap { $0.first { $0.state == .checkpointed } }.first
        )
        XCTAssertEqual(checkpointed.lastCheckpointLabel, "来源扫描中")
        XCTAssertNotNil(checkpointed.lastCheckpointAt)
        let final = try XCTUnwrap(log.lastDescriptor(withID: operationID))
        XCTAssertEqual(final.kind, .sourceScan)
        XCTAssertEqual(final.lastCheckpointLabel, "来源扫描中")
    }

    func testQuiesceCancelsMidRunTaskAfterThrowPropagates() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        let started = expectation(description: "mid-run operation started")
        let runner = Task {
            try await coordinator.run {
                started.fulfill()
                try await Task.sleep(for: .seconds(5))
            }
        }
        await fulfillment(of: [started], timeout: 2)

        await coordinator.quiesceAndWait()
        _ = try? await runner.value

        XCTAssertEqual(
            log.snapshots.compactMap(\.first?.state),
            [.queued, .running, .cancelled]
        )
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testQuiesceCancelsQueuedTaskWithoutStartingIt() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        let registered = FlagBox()
        let queuedRegistered = expectation(description: "queued operation registered")
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
            if coordinator.taskDescriptors.count == 2, !registered.value {
                registered.value = true
                queuedRegistered.fulfill()
            }
        }

        let headStarted = expectation(description: "head operation started")
        let head = Task {
            try await coordinator.run {
                headStarted.fulfill()
                try await Task.sleep(for: .seconds(5))
            }
        }
        await fulfillment(of: [headStarted], timeout: 2)

        let flag = FlagBox()
        let queued = Task {
            try await coordinator.run {
                flag.value = true
            }
        }
        await fulfillment(of: [queuedRegistered], timeout: 2)

        let headID = try XCTUnwrap(log.snapshots.first?.first?.id)
        let queuedID = try XCTUnwrap(coordinator.taskDescriptors.last?.id)

        await coordinator.quiesceAndWait()
        _ = try? await head.value
        _ = try? await queued.value

        XCTAssertEqual(log.distinctStates(ofID: headID), [.queued, .running, .cancelled])
        XCTAssertEqual(log.distinctStates(ofID: queuedID), [.queued, .cancelled])
        XCTAssertFalse(flag.value)
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testReEntrantInlineCallRecordsOntoEnclosingOperation() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        let innerResult = try await coordinator.run { () -> Bool in
            try await coordinator.run {
                coordinator.recordCheckpoint("inner-checkpoint")
                return true
            }
        }
        XCTAssertTrue(innerResult)

        XCTAssertEqual(log.maxLiveCount, 1)
        let operationID = try XCTUnwrap(log.snapshots.first?.first?.id)
        XCTAssertEqual(
            log.distinctStates(ofID: operationID),
            [.queued, .running, .checkpointed, .completed]
        )
        let final = try XCTUnwrap(log.lastDescriptor(withID: operationID))
        XCTAssertEqual(final.lastCheckpointLabel, "inner-checkpoint")
    }

    func testSessionQuiescingRejectsOperationsWithoutCreatingDescriptors() async throws {
        let coordinator = LibraryOperationCoordinator()
        let log = LibraryTaskSnapshotLog()
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
        }

        await coordinator.quiesceAndWait()

        do {
            _ = try await coordinator.run { true }
            XCTFail("expected sessionQuiescing rejection")
        } catch let error as LibraryOperationError {
            XCTAssertEqual(error, .sessionQuiescing)
        }
        XCTAssertFalse(coordinator.start {})
        XCTAssertTrue(log.snapshots.isEmpty)
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    func testStartCapturesKindLibraryIDAndGeneration() async throws {
        let libraryID = UUID()
        let coordinator = LibraryOperationCoordinator(libraryID: libraryID, sessionGeneration: 9)
        let log = LibraryTaskSnapshotLog()
        let terminal = expectation(description: "terminal state observed")
        coordinator.onTasksDidChange = { [weak log] in
            log?.record(coordinator.taskDescriptors)
            if log?.snapshots.last?.first?.state.isTerminal == true {
                terminal.fulfill()
            }
        }

        let finished = expectation(description: "started work finished")
        coordinator.start({
            finished.fulfill()
        }, kind: .indexUpdate)

        await fulfillment(of: [finished], timeout: 2)
        await fulfillment(of: [terminal], timeout: 2)

        let descriptor = try XCTUnwrap(
            log.snapshots
                .compactMap { snapshot in
                    snapshot.first { $0.kind == .indexUpdate && $0.state == .completed }
                }
                .last
        )
        XCTAssertEqual(descriptor.kind, .indexUpdate)
        XCTAssertEqual(descriptor.libraryID, libraryID)
        XCTAssertEqual(descriptor.sessionGeneration, 9)
        XCTAssertEqual(descriptor.state, .completed)
        XCTAssertNotNil(descriptor.startedAt)
        XCTAssertNotNil(descriptor.finishedAt)
        XCTAssertTrue(coordinator.taskDescriptors.isEmpty)
    }

    private func makeStore() throws -> LibraryStore {
        let root = temporaryLibraryRoot()
        let store = try LibraryStore.create(at: root, name: "Jobs", mode: "referenced")
        addTeardownBlock {
            try? store.close()
            try? FileManager.default.removeItem(at: root)
        }
        return store
    }

    func testJobsSurviveARestartAndUnfinishedOnesAreOver() async throws {
        let store = try makeStore(), libraryID = UUID()
        let coordinator = LibraryOperationCoordinator(libraryID: libraryID, sessionGeneration: 7)
        await coordinator.keepRecords(in: store)
        let started = expectation(description: "started")
        coordinator.start({
            started.fulfill()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        }, kind: .enrichment, retrySpec: .lyricsRefresh(trackIDs: [UUID()], force: false))
        await fulfillment(of: [started], timeout: 2)
        let cancelledID = try XCTUnwrap(coordinator.taskDescriptors.first?.id)
        await coordinator.cancelAndWait()

        // The App quits while this one runs.
        coordinator.start({
            coordinator.recordProgress(completedCount: 3, totalCount: 9)
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        }, kind: .sourceScan, retrySpec: .sourceRefresh(sourceID: UUID()))
        let runningID = try XCTUnwrap(coordinator.taskDescriptors.first?.id)
        for _ in 0..<200 where coordinator.taskDescriptors.first?.completedCount != 3 { try await Task.sleep(for: .milliseconds(10)) }
        await coordinator.flushPersistence()

        let reopened = LibraryOperationCoordinator(libraryID: libraryID, sessionGeneration: 8)
        await reopened.keepRecords(in: store)
        let cancelled = try XCTUnwrap(reopened.taskDescriptor(operationID: cancelledID))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.retrySpec?.kind, .lyricsRefresh)
        let interrupted = try XCTUnwrap(reopened.taskDescriptor(operationID: runningID))
        XCTAssertEqual(interrupted.state, .failed)
        XCTAssertNotNil(interrupted.finishedAt)
        XCTAssertEqual(interrupted.completedCount, 3)
        XCTAssertTrue(interrupted.partialFailureSummaries.contains { $0.contains("restarted before this Job") })
        XCTAssertEqual(interrupted.retrySpec?.kind, .sourceRefresh)
        XCTAssertTrue(reopened.taskDescriptors.isEmpty)
        await coordinator.cancelAndWait()
    }

    func testJobsStartedBeforeTheLibraryOpensAreKept() async throws {
        let store = try makeStore()
        let coordinator = LibraryOperationCoordinator()
        try await coordinator.run(as: .importFiles) {}
        let id = try XCTUnwrap(coordinator.recentTaskDescriptors.first?.id)
        await coordinator.keepRecords(in: store)
        await coordinator.flushPersistence()
        let reopened = LibraryOperationCoordinator()
        await reopened.keepRecords(in: store)
        XCTAssertEqual(reopened.taskDescriptor(operationID: id)?.state, .completed)
    }

    func testRetrySpecRoundTripKeepsThePlaylistAndNoPaths() throws {
        let playlist = UUID()
        let data = try JSONEncoder().encode(LibraryOperationRetrySpec.libraryImport(targetPlaylistID: playlist))
        let decoded = try JSONDecoder().decode(LibraryOperationRetrySpec.self, from: data)
        XCTAssertEqual(decoded.kind, .libraryImport)
        XCTAssertEqual(decoded.targetPlaylistID, playlist)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("filePaths"))
    }

    func testDiskCacheRetentionRemovesOldestFilesToReachTarget() throws {
        let root = temporaryLibraryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let files = ["old", "middle", "newest"].map { root.appendingPathComponent("\($0).bin") }
        for (index, file) in files.enumerated() {
            try Data(repeating: UInt8(index), count: 100).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(index))],
                ofItemAtPath: file.path
            )
        }

        let result = DiskCacheRetention.trim(at: root, maxBytes: 200, targetFraction: 0.75)

        XCTAssertEqual(result.removedFileCount, 2)
        XCTAssertEqual(result.removedBytes, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
    }

    private func temporaryLibraryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
}
