import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciPlayer
@testable import MuciTheme

@MainActor
final class NowPlayingPresentationTests: XCTestCase {
    /// Screens ask the presentation; the answers are those of each source.
    func testAnswersFollowWhoPlaysTheSong() {
        for source in PlaybackSource.allCases {
            var song = NowPlayingPresentation.emptyLocal
            song.source = source
            song.externalStableKey = "key"
            song.externalLyricsTimeOffsetMs = 400
            song.localLyricsTimeOffsetMs = -20_000
            song.externalLyricsStatusMessage = "searching"
            let isExternal = source != .local

            XCTAssertEqual(song.source.usesMuciQueue, !isExternal)
            XCTAssertEqual(song.canEditExternalInfo, isExternal)
            XCTAssertEqual(song.lyricsTimeOffsetMs, isExternal ? 400 : -15_000)
            XCTAssertEqual(song.missingLyricsMessage, isExternal ? "searching" : nil)
            song.lyricsText = " \n"
            XCTAssertEqual(song.missingLyricsMessage, isExternal ? "searching" : nil)
            song.lyricsText = "words"
            XCTAssertNil(song.missingLyricsMessage)
            song.externalStableKey = nil
            XCTAssertFalse(song.canEditExternalInfo)
        }
    }

    func testLibraryAbilitiesFollowItsKind() {
        let managed = LibraryCapabilities(.managed), referenced = LibraryCapabilities(.referenced)
        XCTAssertTrue(managed.storesAudio)
        XCTAssertFalse(managed.followsFolders)
        XCTAssertFalse(referenced.storesAudio)
        XCTAssertTrue(referenced.followsFolders)
    }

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

    func testShuffleStaysInTheCollectionAndPlaysEachSongOnceARound() {
        for size in [2, 3, 12, 40] {
            let album = (0..<size).map { Track(title: "Album \($0)") }
            let elsewhere = (0..<30).map { Track(title: "Elsewhere \($0)") }
            let controller = makeController(recommendations: { album + elsewhere })
            controller.startPlayback(tracks: album, startingAt: 0, shuffle: true, source: .librarySelection("album-A"))

            var played = [album[0].id]
            for step in 1..<(size * 3) {
                controller.prepareUpcomingTracks()
                let expected = controller.peekNextForGapless()?.id
                let next = step.isMultiple(of: 2) ? controller.nextTrack() : controller.autoAdvance()
                XCTAssertEqual(next?.id, expected)
                if let next { played.append(next.id) }
            }
            XCTAssertEqual(played.count, size * 3)
            for round in 0..<3 {
                XCTAssertEqual(Set(played[(round * size)..<((round + 1) * size)]), Set(album.map(\.id)), "size \(size) round \(round)")
            }
            controller.stop()
        }
    }

    func testShuffleFromHomeGoesOnThroughTheLibrary() {
        let ranking = [Track(title: "First"), Track(title: "Second")]
        let rest = (0..<30).map { Track(title: "Elsewhere \($0)") }
        let controller = makeController(recommendations: { ranking + rest })
        controller.startPlayback(tracks: ranking, startingAt: 0, shuffle: true, source: .librarySelection("home"))
        controller.prepareUpcomingTracks()
        XCTAssertEqual(controller.getCurrentQueue().count, 21)
        XCTAssertEqual(controller.peekNextForGapless()?.id, ranking[1].id)
        controller.stop()
    }

    func testEditingTheQueueAndRestoringItKeepShuffleInTheCollection() throws {
        let album = (0..<30).map { Track(title: "Album \($0)") }
        let elsewhere = (0..<30).map { Track(title: "Elsewhere \($0)") }
        let controller = makeController(recommendations: { elsewhere })
        controller.startPlayback(tracks: album, startingAt: 0, shuffle: true, source: .librarySelection("playlist-P"))
        controller.prepareUpcomingTracks()
        let visible = controller.getCurrentQueue()
        let removed = visible[3]
        controller.updateQueue(tracks: [visible[0], visible[2], visible[1]], excludingFromRecommendations: [removed.id])
        controller.prepareUpcomingTracks()
        XCTAssertEqual(controller.getCurrentQueue().count, 21)

        let snapshot = try XCTUnwrap(controller.queueSnapshot(temporaryMode: .shuffle))
        let restored = makeController(recommendations: { elsewhere })
        restored.startPlayback(tracks: album, startingAt: 0, shuffle: true, startReason: .restored,
                               restoring: try XCTUnwrap(PlaybackQueueFile.decode(PlaybackQueueFile.encode(snapshot))))
        let allowed = Set(album.map(\.id)).subtracting([removed.id])
        for _ in 0..<60 {
            restored.prepareUpcomingTracks()
            XCTAssertTrue(allowed.contains(try XCTUnwrap(restored.nextTrack()).id))
        }
        controller.stop()
        restored.stop()
    }

    func testEditingAPlayingListChangesWhatShuffleDrawsFrom() throws {
        let songs = (0..<6).map { Track(title: "Song \($0)") }
        let added = Track(title: "Added")
        let controller = makeController(recommendations: { [Track(title: "Elsewhere")] })
        controller.startPlayback(tracks: songs, startingAt: 0, shuffle: true, source: .librarySelection("playlist-P"))
        for _ in 0..<15 {
            controller.prepareUpcomingTracks()
            controller.nextTrack()
        }
        let removed = try XCTUnwrap(controller.peekNextForGapless())
        let edited = songs.filter { $0.id != removed.id } + [added]
        controller.refreshQueueContext(edited)
        var played: [UUID] = []
        for _ in 0..<24 {
            controller.prepareUpcomingTracks()
            played.append(try XCTUnwrap(controller.nextTrack()).id)
        }
        XCTAssertEqual(Set(played), Set(edited.map(\.id)))
        // The song that joined late is heard as often as the others.
        XCTAssertLessThanOrEqual(played.count { $0 == added.id }, 5)
        controller.stop()
    }

    func testEveryPlayIsRecordedWithHowItCameAboutAndEnded() throws {
        let songs = [Track(title: "A", duration: 100), Track(title: "B", duration: 100), Track(title: "C", duration: 100)]
        let history = MemoryPlaybackHistory()
        let controller = SmartPlaybackController(playbackHistoryStore: PlaybackHistoryStore(backend: history),
                                                 preferenceStatsService: PreferenceStatsService())
        func listen(to end: Double) { for second in stride(from: 1.0, through: end, by: 1) { controller.updateProgress(currentTime: second, duration: 100) } }
        controller.startPlayback(tracks: songs, startingAt: 0, shuffle: false, source: .librarySelection("album-A"))
        listen(to: 30)
        controller.nextTrack()
        listen(to: 1)
        controller.jumpToTrackInQueue(at: 2, expectedTrackID: songs[2].id)
        listen(to: 100)
        controller.prepareForTermination()

        let entries = history.entries
        XCTAssertEqual(entries.map(\.title), ["A", "B", "C"])
        XCTAssertEqual(entries.map(\.outcome), ["skipped", "too_short", "completed"])
        XCTAssertEqual(entries.map(\.details.startReason), ["chosen", "next", "queue_jump"])
        XCTAssertEqual(entries.map(\.details.endReason), ["next", "queue_jump", "app_quit"])
        XCTAssertEqual(entries.map(\.details.endPositionMs), [30_000, 1_000, 100_000])
        XCTAssertTrue(entries.allSatisfy { $0.details.queueSource == "album-A" && $0.details.orderMode == "sequence" && $0.details.placement == "context" })
        // The history page leaves the touched song out.
        XCTAssertEqual(history.items(from: nil, to: nil, limit: nil).count, 2)
    }

    func testOnlyListsKeepShuffleToThemselves() {
        for identity in ["playlist-1", "album-1", "artist-1", "home-playlist-1", "home-album-1", "home-artist-1", "sidebar-playlist-1",
                         "all-playlists-1", "folders/1/root", "allSongs-selection", "playback-history"] {
            XCTAssertFalse(LibraryQueueSource.librarySelection(identity).continuesInLibrary, identity)
        }
        for identity in ["home", "allSongs", "allPlaylists", "allAlbums", "allArtists", "folders", "search"] {
            XCTAssertTrue(LibraryQueueSource.librarySelection(identity).continuesInLibrary, identity)
        }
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
        SmartPlaybackController(playbackHistoryStore: .inMemory(), preferenceStatsService: PreferenceStatsService(),
                                recommendationTracks: recommendations)
    }
}
