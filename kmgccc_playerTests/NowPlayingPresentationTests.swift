import XCTest
@testable import kmgccc_player

@MainActor
final class NowPlayingPresentationTests: XCTestCase {
    func testLyricsClockStateParticipatesInPresentationEquality() {
        var preparing = NowPlayingPresentation.emptyLocal
        preparing.isPlaying = true
        preparing.lyricsIsPlaying = false
        var ready = preparing
        ready.lyricsIsPlaying = true

        XCTAssertFalse(preparing.effectiveLyricsIsPlaying)
        XCTAssertTrue(ready.effectiveLyricsIsPlaying)
        XCTAssertFalse(preparing.isEffectivelyEqualIgnoringCurrentTime(to: ready))
    }

    func testExternalLyricsDelayAdjustsTheDisplayClockAndSeekPreviews() {
        var presentation = NowPlayingPresentation.emptySystemNowPlaying
        presentation.currentTime = 30
        presentation.externalLyricsTimeOffsetMs = 400
        var advanced = presentation
        advanced.externalLyricsDelay = -60

        XCTAssertEqual(advanced.lyricsCurrentTime, 90)
        XCTAssertEqual(advanced.lyricsTime(at: 40), 100)
        XCTAssertEqual(advanced.currentTime, 30)
        XCTAssertEqual(advanced.externalLyricsTimeOffsetMs, 400)
        XCTAssertFalse(advanced.isEffectivelyEqualIgnoringCurrentTime(to: presentation))
    }

    func testExternalLyricsClockWaitsForDelayedStartAndRespectsPause() {
        var waiting = NowPlayingPresentation.emptyAppleMusic
        waiting.currentTime = 10
        waiting.isPlaying = true
        waiting.externalLyricsDelay = 60

        XCTAssertEqual(waiting.lyricsCurrentTime, 0)
        XCTAssertFalse(waiting.effectiveLyricsIsPlaying)
        XCTAssertTrue(waiting.lyricsPlaying(at: 60))

        var started = waiting
        started.currentTime = 61
        XCTAssertEqual(started.lyricsCurrentTime, 1)
        XCTAssertTrue(started.effectiveLyricsIsPlaying)
        XCTAssertFalse(started.isEffectivelyEqualIgnoringCurrentTime(to: waiting))

        started.isPlaying = false
        XCTAssertFalse(started.effectiveLyricsIsPlaying)
    }

    func testExternalLyricsBuiltInCalibrationAndUserAdjustment() {
        let settings = AppSettings.shared
        let previousAppleMusic = settings.appleMusicLyricsAdjustment
        let previousSystemNowPlaying = settings.systemNowPlayingLyricsAdjustment
        defer {
            settings.appleMusicLyricsAdjustment = previousAppleMusic
            settings.systemNowPlayingLyricsAdjustment = previousSystemNowPlaying
        }

        settings.appleMusicLyricsAdjustment = 0
        settings.systemNowPlayingLyricsAdjustment = 0

        XCTAssertEqual(settings.externalLyricsDelay(for: .local), 0, accuracy: 0.0001)
        XCTAssertEqual(settings.externalLyricsDelay(for: .appleMusic), 0.15, accuracy: 0.0001)
        XCTAssertEqual(settings.externalLyricsDelay(for: .systemNowPlaying), -0.65, accuracy: 0.0001)

        settings.appleMusicLyricsAdjustment = 0.5
        settings.systemNowPlayingLyricsAdjustment = -0.35
        XCTAssertEqual(settings.externalLyricsDelay(for: .appleMusic), 0.65, accuracy: 0.0001)
        XCTAssertEqual(settings.externalLyricsDelay(for: .systemNowPlaying), -1.0, accuracy: 0.0001)

        settings.systemNowPlayingLyricsAdjustment = 120
        XCTAssertEqual(settings.externalLyricsDelay(for: .systemNowPlaying), 59.35, accuracy: 0.0001)
    }

    func testLocalArtworkFileTakesPrecedenceOverEnrichmentArtwork() {
        var presentation = NowPlayingPresentation.emptyLocal
        presentation.localArtworkFileURL = URL(fileURLWithPath: "/tmp/local-cover.jpg")

        XCTAssertFalse(presentation.canUseEnrichmentArtwork)

        presentation.localArtworkFileURL = nil
        XCTAssertTrue(presentation.canUseEnrichmentArtwork)

        presentation.artworkData = Data([1])
        XCTAssertFalse(presentation.canUseEnrichmentArtwork)

        presentation.source = .appleMusic
        presentation.artworkData = nil
        XCTAssertTrue(presentation.canUseEnrichmentArtwork)
    }

    func testPlaybackLyricsCacheKeyTracksEveryInputValue() {
        let trackID = UUID()
        let original = PlaybackLyricsCacheKey(
            trackID: trackID,
            lyricsText: "line lyrics",
            ttmlLyricText: "<tt>word lyrics</tt>",
            lyricsFileName: "lyrics.lrc",
            ttmlLyricsFileName: "lyrics.ttml"
        )

        XCTAssertEqual(
            original,
            PlaybackLyricsCacheKey(
                trackID: trackID,
                lyricsText: "line lyrics",
                ttmlLyricText: "<tt>word lyrics</tt>",
                lyricsFileName: "lyrics.lrc",
                ttmlLyricsFileName: "lyrics.ttml"
            )
        )
        XCTAssertNotEqual(original, PlaybackLyricsCacheKey(
            trackID: UUID(),
            lyricsText: "line lyrics",
            ttmlLyricText: "<tt>word lyrics</tt>",
            lyricsFileName: "lyrics.lrc",
            ttmlLyricsFileName: "lyrics.ttml"
        ))
        XCTAssertNotEqual(original, PlaybackLyricsCacheKey(
            trackID: trackID,
            lyricsText: "changed line lyrics",
            ttmlLyricText: "<tt>word lyrics</tt>",
            lyricsFileName: "lyrics.lrc",
            ttmlLyricsFileName: "lyrics.ttml"
        ))
        XCTAssertNotEqual(original, PlaybackLyricsCacheKey(
            trackID: trackID,
            lyricsText: "line lyrics",
            ttmlLyricText: "<tt>changed word lyrics</tt>",
            lyricsFileName: "lyrics.lrc",
            ttmlLyricsFileName: "lyrics.ttml"
        ))
        XCTAssertNotEqual(original, PlaybackLyricsCacheKey(
            trackID: trackID,
            lyricsText: "line lyrics",
            ttmlLyricText: "<tt>word lyrics</tt>",
            lyricsFileName: "new-lyrics.lrc",
            ttmlLyricsFileName: "lyrics.ttml"
        ))
        XCTAssertNotEqual(original, PlaybackLyricsCacheKey(
            trackID: trackID,
            lyricsText: "line lyrics",
            ttmlLyricText: "<tt>word lyrics</tt>",
            lyricsFileName: "lyrics.lrc",
            ttmlLyricsFileName: "new-lyrics.ttml"
        ))
    }

    func testTrackArtworkSourceKeyParticipatesInStableEquality() {
        var original = NowPlayingPresentation.emptyLocal
        original.artworkIdentity = "same-artwork"
        original.localArtworkSourceKey = "source-a"

        var updated = original
        updated.localArtworkSourceKey = "source-b"

        XCTAssertFalse(original.isEffectivelyEqualIgnoringCurrentTime(to: updated))
    }

    func testLocalArtworkFileURLParticipatesInStableEquality() {
        var original = NowPlayingPresentation.emptyLocal
        original.artworkIdentity = "same-artwork"
        original.localArtworkFileURL = URL(fileURLWithPath: "/tmp/cover-a.jpg")

        var updated = original
        updated.localArtworkFileURL = URL(fileURLWithPath: "/tmp/cover-b.jpg")

        XCTAssertFalse(original.isEffectivelyEqualIgnoringCurrentTime(to: updated))
    }

    func testArtworkDataChecksumFlowsIntoDisplayContextAndStableEquality() {
        var original = NowPlayingPresentation.emptyLocal
        original.artworkDataChecksum = 42

        XCTAssertEqual(original.displayContext.artworkDataChecksum, 42)

        var updated = original
        updated.artworkDataChecksum = 43
        XCTAssertFalse(original.isEffectivelyEqualIgnoringCurrentTime(to: updated))
    }

    func testSystemNowPlayingUsesReportedPositionWhilePausedAtNonzeroRate() throws {
        let json = """
        {
          "bundleIdentifier": "com.tencent.QQMusicMac",
          "playing": false, "playbackRate": 1, "elapsedTime": 21,
          "elapsedTimeNow": 378.4, "duration": 231, "timestamp": "2026-12-03T07:43:30Z"
        }
        """
        var payload = try JSONDecoder().decode(SystemNowPlayingProvider.Payload.self, from: Data(json.utf8))

        XCTAssertFalse(payload.isPlaying)
        XCTAssertEqual(payload.currentElapsedTime(), 21)

        payload.elapsedTimeNow = 379.5
        XCTAssertEqual(payload.currentElapsedTime(), 21)

        payload.elapsedTime = 48
        XCTAssertEqual(payload.currentElapsedTime(), 48)

        payload.elapsedTime = nil
        XCTAssertNil(payload.currentElapsedTime())
    }

    func testSystemNowPlayingEstimatesPositionWhilePlaying() throws {
        let json = """
        {
          "playing": true, "playbackRate": 1.5, "elapsedTime": 21,
          "duration": 231, "timestamp": "1970-01-01T00:00:00Z"
        }
        """
        var payload = try JSONDecoder().decode(SystemNowPlayingProvider.Payload.self, from: Data(json.utf8))
        let now = Date(timeIntervalSince1970: 2)

        XCTAssertTrue(payload.isPlaying)
        XCTAssertEqual(payload.currentElapsedTime(at: now), 24)

        payload.elapsedTimeNow = 24.5
        XCTAssertEqual(payload.currentElapsedTime(at: now), 24.5)
    }

    func testSystemNowPlayingArtworkPayloadCacheReusesAndInvalidatesByEncoding() {
        var cache = SystemNowPlayingArtworkPayloadCache()
        let firstData = Data([1, 4, 9, 16])
        let firstEncoded = firstData.base64EncodedString()

        let first = cache.resolve(encoded: firstEncoded)
        XCTAssertEqual(first?.data, firstData)
        XCTAssertEqual(first?.checksum, ArtworkAssetStore.checksum(for: firstData))
        XCTAssertEqual(cache.resolve(encoded: firstEncoded), first)

        let secondData = Data([2, 4, 8, 16])
        let second = cache.resolve(encoded: secondData.base64EncodedString())
        XCTAssertEqual(second?.data, secondData)
        XCTAssertEqual(second?.checksum, ArtworkAssetStore.checksum(for: secondData))
        XCTAssertNotEqual(second?.checksum, first?.checksum)

        XCTAssertNil(cache.resolve(encoded: nil))
        XCTAssertNil(cache.resolve(encoded: ""))
    }

    func testSystemNowPlayingArtworkPayloadCacheInvalidBase64CanRecover() {
        var cache = SystemNowPlayingArtworkPayloadCache()

        let invalid = cache.resolve(encoded: "!!!")
        XCTAssertNotNil(invalid)
        XCTAssertNil(invalid?.data)
        XCTAssertNil(invalid?.checksum)
        XCTAssertEqual(cache.resolve(encoded: "!!!"), invalid)

        let validData = Data([3, 1, 4])
        let recovered = cache.resolve(encoded: validData.base64EncodedString())
        XCTAssertEqual(recovered?.data, validData)
        XCTAssertEqual(recovered?.checksum, ArtworkAssetStore.checksum(for: validData))
    }

    func testArtworkRenderingFallbackChecksumMatchesItsData() {
        let trackID = UUID()
        let data = ArtworkRenderingFallback.data(for: trackID)

        XCTAssertNotNil(data)
        XCTAssertEqual(
            ArtworkRenderingFallback.checksum(for: trackID),
            ArtworkAssetStore.checksum(for: data)
        )
    }

    func testMissingSidecarRetriesAreSpacedBetweenProgressTicks() {
        var retry = PlaybackSidecarRetryState()
        let key = PlaybackSidecarHydrationKey(
            trackID: UUID(), libraryRoot: "/tmp/library", ttmlURL: URL(fileURLWithPath: "/tmp/lyrics.ttml"), fallbackURL: nil
        )
        XCTAssertTrue(retry.begin(key, uptime: 100))
        for time in stride(from: 100.25, to: 105.0, by: 0.25) {
            XCTAssertFalse(retry.begin(key, uptime: time))
        }
        XCTAssertTrue(retry.begin(key, uptime: 105))
    }

    func testSidecarInputChangesCanRetryImmediately() {
        var retry = PlaybackSidecarRetryState()
        let trackID = UUID()
        let original = PlaybackSidecarHydrationKey(
            trackID: trackID, libraryRoot: "/tmp/first", ttmlURL: URL(fileURLWithPath: "/tmp/first/lyrics.ttml"), fallbackURL: nil
        )
        let replaced = PlaybackSidecarHydrationKey(
            trackID: trackID, libraryRoot: "/tmp/first", ttmlURL: URL(fileURLWithPath: "/tmp/first/replacement.ttml"), fallbackURL: nil
        )
        let otherLibrary = PlaybackSidecarHydrationKey(
            trackID: trackID, libraryRoot: "/tmp/second", ttmlURL: original.ttmlURL, fallbackURL: nil
        )
        XCTAssertTrue(retry.begin(original, uptime: 100))
        XCTAssertTrue(retry.begin(replaced, uptime: 100.25))
        XCTAssertTrue(retry.begin(otherLibrary, uptime: 100.5))
    }
}

@MainActor
final class SmartPlaybackQueueLookupTests: XCTestCase {
    func testShuffleCanBeEnabledAfterQueueBecomesEmpty() {
        let controller = makeController()
        controller.startPlayback(tracks: [Track(title: "Song")], startingAt: 0, shuffle: false)
        controller.updateQueue(tracks: [])
        controller.setShuffle(true)
        XCTAssertNil(controller.currentTrack)
        XCTAssertTrue(controller.getCurrentQueue().isEmpty)
        controller.stop()
    }

    func testShuffleLookupUsesRefreshedQueueObjects() {
        let controller = makeController()
        let original = Track(title: "Original")
        let other = Track(title: "Other")
        controller.startPlayback(tracks: [original, other], startingAt: 0, shuffle: true)
        let replacement = Track(id: original.id, title: "Updated")
        controller.updateQueue(tracks: [replacement, other])
        XCTAssertTrue(controller.currentTrack === replacement)
        XCTAssertTrue(controller.getCurrentQueue().first === replacement)
        controller.stop()
    }

    func testShuffleLookupRetainsFirstDuplicateObject() {
        let controller = makeController()
        let first = Track(title: "First")
        let duplicate = Track(id: first.id, title: "Duplicate")
        controller.startPlayback(tracks: [first, duplicate], startingAt: 0, shuffle: true)
        XCTAssertTrue(controller.currentTrack === first)
        XCTAssertTrue(controller.getCurrentQueue().allSatisfy { $0 === first })
        controller.stop()
    }

    func testSingleTrackContextContinuesWithTheSameCandidateForBothAdvancePaths() {
        let selected = Track(title: "One search result")
        let library = [selected, Track(title: "Recommendation")]
        let controller = makeController(recommendations: { library })
        controller.startPlayback(tracks: [selected], startingAt: 0, shuffle: true)

        for index in 0..<8 {
            controller.prepareUpcomingTracks()
            let expectedID = library[(index + 1) % 2].id
            XCTAssertEqual(controller.peekNextForGapless()?.id, expectedID)
            let next = index.isMultiple(of: 2) ? controller.nextTrack() : controller.autoAdvance()
            XCTAssertEqual(next?.id, expectedID)
        }
        controller.stop()
    }

    func testCollectionSeedCanBeHeardBeforeRecommendationsLeaveTheCollection() {
        let seed = [Track(title: "Selected"), Track(title: "Same album")]
        let rest = [Track(title: "Elsewhere A"), Track(title: "Elsewhere B")]
        let controller = makeController(recommendations: { seed + rest })
        controller.startPlayback(tracks: seed, startingAt: 0, shuffle: true)
        controller.prepareUpcomingTracks()

        XCTAssertEqual(controller.peekNextForGapless()?.id, seed[1].id)
        XCTAssertEqual(controller.commitGaplessAdvance()?.id, seed[1].id)
        let next = controller.autoAdvance()
        XCTAssertTrue(rest.contains { $0.id == next?.id })
        controller.stop()
    }

    func testReorderedAndPlayNextItemsKeepPriorityAcrossModeChanges() {
        let selected = Track(title: "Selected")
        let first = Track(title: "First")
        let second = Track(title: "Second")
        let third = Track(title: "Third")
        let outside = Track(title: "Library recommendation")
        let controller = makeController(recommendations: { [selected, first, second, third, outside] })
        controller.startPlayback(tracks: [selected], startingAt: 0, shuffle: true)
        controller.prepareUpcomingTracks()

        controller.updateQueue(tracks: [selected, third, second])
        controller.appendTracks([outside])
        XCTAssertEqual(controller.insertTracksAfterCurrent([first]), 1)
        controller.setShuffle(false)
        controller.setShuffle(true)

        for expected in [first, third, second, outside] {
            XCTAssertEqual(controller.peekNextForGapless()?.id, expected.id)
            XCTAssertEqual(controller.nextTrack()?.id, expected.id)
        }
        controller.stop()
    }

    func testDeletedAndUnpreparableCandidatesAreSkipped() {
        let selected = Track(title: "Selected")
        let deleted = Track(title: "Deleted")
        let corrupt = Track(title: "Corrupt")
        let available = Track(title: "Available")
        let controller = makeController(recommendations: { [selected, deleted, corrupt, available] })
        controller.startPlayback(tracks: [selected], startingAt: 0, shuffle: true)
        controller.insertTracksAfterCurrent([deleted, corrupt, available])
        XCTAssertEqual(controller.peekNextForGapless()?.id, deleted.id)

        controller.removeTracks([deleted.id])
        XCTAssertEqual(controller.peekNextForGapless()?.id, corrupt.id)
        controller.markUnavailable(corrupt.id)
        XCTAssertEqual(controller.peekNextForGapless()?.id, available.id)
        XCTAssertEqual(controller.commitGaplessAdvance()?.id, available.id)
        XCTAssertEqual(controller.getCurrentQueue().filter { $0.id == deleted.id }.count, 0)
        controller.stop()
    }

    func testSnapshotRestoresTheSelectedOccurrenceAndManualPriority() throws {
        let a = Track(title: "A")
        let b = Track(title: "B")
        let c = Track(title: "C")
        let library = [a, b, c]
        let original = makeController(recommendations: { library })
        original.startPlayback(tracks: [a], startingAt: 0, shuffle: true)
        original.updateQueue(tracks: [a, b, a, c])
        original.jumpToTrackInQueue(at: 2, expectedTrackID: a.id)
        let snapshot = try XCTUnwrap(original.queueSnapshot(temporaryMode: .shuffle))
        let restoredSnapshot = try JSONDecoder().decode(
            PlaybackQueueSnapshot.self, from: JSONEncoder().encode(snapshot)
        )

        let restored = makeController(recommendations: { library })
        restored.startPlayback(tracks: [a, c], startingAt: 0, shuffle: true, restoring: restoredSnapshot)
        XCTAssertEqual(restored.getCurrentQueueIndex(), 1)
        XCTAssertEqual(restored.peekNextForGapless()?.id, c.id)
        XCTAssertEqual(restoredSnapshot.temporaryMode, PlaybackOrderMode.shuffle.rawValue)
        original.stop()
        restored.stop()
    }

    func testSequenceFiltersMissingTracksAndPreservesItsEndBehavior() {
        let first = Track(title: "First")
        let missing = Track(title: "Missing")
        missing.availability = .missing
        let last = Track(title: "Last")
        let libraryOnly = Track(title: "Library recommendation")
        let controller = makeController(recommendations: { [libraryOnly] })
        controller.startPlayback(tracks: [first, missing, last], startingAt: 0, shuffle: false)
        XCTAssertEqual(controller.peekNextForGapless()?.id, last.id)
        XCTAssertEqual(controller.autoAdvance()?.id, last.id)
        XCTAssertNil(controller.autoAdvance())
        XCTAssertEqual(controller.nextTrack()?.id, first.id)
        controller.stop()
    }

    func testClearUpcomingKeepsCurrentAndSuspendsContinuationUntilAnEdit() {
        let current = Track(title: "Current")
        let next = Track(title: "Next")
        let controller = makeController(recommendations: { [current, next] })
        controller.startPlayback(tracks: [current], startingAt: 0, shuffle: true)
        controller.prepareUpcomingTracks()
        controller.clearUpcomingTracks()
        XCTAssertEqual(controller.currentTrack?.id, current.id)
        XCTAssertNil(controller.peekNextForGapless())
        XCTAssertNil(controller.nextTrack())

        controller.appendTracks([next])
        XCTAssertEqual(controller.nextTrack()?.id, next.id)
        controller.stop()
    }

    func testOnePlayableTrackDoesNotRecommendItself() {
        let only = Track(title: "Only")
        let controller = makeController(recommendations: { [only] })
        controller.startPlayback(tracks: [only], startingAt: 0, shuffle: true)
        XCTAssertNil(controller.nextTrack())
        XCTAssertNil(controller.autoAdvance())
        controller.stop()
    }

    func testShuffleLookaheadKeepsAtLeastFifteenUpcomingTracksAndRefills() {
        let library = (0..<40).map { Track(title: "Track \($0)") }
        let controller = makeController(recommendations: { library })
        controller.startPlayback(tracks: [library[0]], startingAt: 0, shuffle: true)
        controller.prepareUpcomingTracks()

        func upcomingCount() -> Int {
            guard let index = controller.getCurrentQueueIndex() else { return 0 }
            return controller.getCurrentQueue().count - index - 1
        }

        XCTAssertEqual(upcomingCount(), 20)
        for step in 1...6 {
            XCTAssertNotNil(controller.nextTrack())
            controller.prepareUpcomingTracks()
            let remaining = upcomingCount()
            if step <= 5 {
                XCTAssertEqual(remaining, 20 - step)
            } else {
                XCTAssertEqual(remaining, 20)
            }
            XCTAssertGreaterThanOrEqual(remaining, 15)
        }
        controller.stop()
    }

    private func makeController(recommendations: @escaping () -> [Track] = { [] }) -> SmartPlaybackController {
        let preferences = PreferenceStatsService()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = LocalLibraryService(paths: LibraryPaths(rootURL: root), preferenceStatsService: preferences)
        return SmartPlaybackController(
            playbackHistoryStore: .inMemory(),
            preferenceStatsService: preferences,
            libraryService: library,
            recommendationTracks: recommendations
        )
    }
}
