import Foundation
import XCTest
@testable import kmgccc_player
@testable import MuciPlayer

/// What carries over, and what is let go, when the open library changes.
@MainActor
final class LibrarySwitchStateTests: XCTestCase {
    func testPlaybackMemoryIsIsolatedPerLibrary() throws {
        let suiteName = "PlaybackMemoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PlaybackMemoryStore(defaults: defaults) { FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).\($0.uuidString)") }
        let now = Date()
        let libraryA = UUID()
        let libraryB = UUID()
        let memoryA = PlaybackMemory(
            savedAt: now,
            trackID: UUID(),
            currentTime: 12,
            duration: 120,
            queueTrackIDs: [UUID()],
            playbackOrderMode: "sequential"
        )
        let memoryB = PlaybackMemory(
            savedAt: now,
            trackID: UUID(),
            currentTime: 34,
            duration: 200,
            queueTrackIDs: nil,
            playbackOrderMode: "shuffle"
        )

        store.save(memoryA, libraryID: libraryA)
        store.save(memoryB, libraryID: libraryB)
        XCTAssertEqual(store.loadValid(libraryID: libraryA, now: now), memoryA)
        XCTAssertEqual(store.loadValid(libraryID: libraryB, now: now), memoryB)

        store.clear(libraryID: libraryB)
        XCTAssertEqual(store.loadValid(libraryID: libraryA, now: now), memoryA)
        XCTAssertNil(store.loadValid(libraryID: libraryB, now: now))
    }

    /// The queue has a file of its own; a memory that still holds it is read
    /// as before.
    func testTheQueueIsKeptBesideThePosition() throws {
        let suiteName = "PlaybackMemoryQueueTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = PlaybackMemoryStore(defaults: defaults) { folder.appendingPathComponent($0.uuidString) }
        let library = UUID(), now = Date()
        let songs = (0..<1_000).map { _ in UUID() }
        let snapshot = PlaybackQueueSnapshot(
            sourceTrackIDs: songs,
            entries: songs.enumerated().map { .init(trackID: $1, placement: [.context, .recommendation, .manual, .playNext][$0 % 4]) },
            currentIndex: 7, isShuffle: true, temporaryMode: "shuffle", removedTrackIDs: [UUID(), UUID()], continuationSuppressed: true,
            queueSource: "playlist-A", staysInCollection: true, followsSource: true
        )
        var memory = PlaybackMemory(savedAt: now, trackID: songs[7], currentTime: 3, duration: 90, playbackOrderMode: "shuffle")

        store.queueFile(for: library).save(snapshot, wait: false)
        store.save(memory, libraryID: library)
        XCTAssertEqual(store.loadValid(libraryID: library, now: now)?.queueSnapshot, snapshot)
        XCTAssertLessThan(try Data(contentsOf: folder.appendingPathComponent(library.uuidString)).count, 40_000)

        store.clear(libraryID: library)
        XCTAssertNil(store.queueFile(for: library).load())

        memory.queueSnapshot = snapshot
        store.save(memory, libraryID: library)
        XCTAssertEqual(store.loadValid(libraryID: library, now: now), memory)
    }

    func testPlaybackMemoryLegacyPayloadIsClaimedOnlyOnce() throws {
        let suiteName = "PlaybackMemoryLegacyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PlaybackMemoryStore(defaults: defaults) { FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).\($0.uuidString)") }
        let now = Date()
        let memory = PlaybackMemory(
            savedAt: now,
            trackID: UUID(),
            currentTime: 8,
            duration: 80,
            queueTrackIDs: nil,
            playbackOrderMode: nil
        )
        defaults.set(try JSONEncoder().encode(memory), forKey: PlaybackMemoryStore.legacyKey)
        let libraryA = UUID()
        let libraryB = UUID()

        XCTAssertEqual(store.loadValid(libraryID: libraryA, now: now), memory)
        XCTAssertNil(store.loadValid(libraryID: libraryB, now: now))
        XCTAssertEqual(
            defaults.string(forKey: PlaybackMemoryStore.legacyOwnerKey),
            libraryA.uuidString
        )
        XCTAssertNil(defaults.data(forKey: PlaybackMemoryStore.legacyKey))
    }

    func testFullscreenReleaseDefersCloseUntilTransitionEnds() {
        var state = FullscreenDeferredReleaseState()
        XCTAssertEqual(
            state.nextAction(isTransitioning: true, hasWindow: true),
            .waitForTransition
        )
        XCTAssertEqual(
            state.nextAction(isTransitioning: false, hasWindow: true),
            .requestWindowClose
        )
        XCTAssertEqual(
            state.nextAction(isTransitioning: true, hasWindow: true),
            .waitForTransition
        )
        XCTAssertEqual(
            state.nextAction(isTransitioning: false, hasWindow: false),
            .complete
        )
    }

    func testAppKitHostRebuildIsConsumedOnceAfterPublish() {
        var state = LibraryHostRebuildState()
        XCTAssertNil(state.consumeRebuildAfterPublish())
        let generation = state.recordRelease()
        XCTAssertEqual(state.consumeRebuildAfterPublish(), generation)
        XCTAssertNil(state.consumeRebuildAfterPublish())

        let nextGeneration = state.recordRelease()
        XCTAssertGreaterThan(nextGeneration, generation)
        XCTAssertEqual(state.consumeRebuildAfterPublish(), nextGeneration)
        XCTAssertNil(state.consumeRebuildAfterPublish())
    }
}
