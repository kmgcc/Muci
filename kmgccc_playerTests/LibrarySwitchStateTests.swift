import Foundation
import XCTest
@testable import kmgccc_player

/// What carries over, and what is let go, when the open library changes.
@MainActor
final class LibrarySwitchStateTests: XCTestCase {
    func testPlaybackMemoryIsIsolatedPerLibrary() throws {
        let suiteName = "PlaybackMemoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PlaybackMemoryStore(defaults: defaults)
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

    func testPlaybackMemoryLegacyPayloadIsClaimedOnlyOnce() throws {
        let suiteName = "PlaybackMemoryLegacyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PlaybackMemoryStore(defaults: defaults)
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
