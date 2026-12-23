import AppKit
import XCTest
import MelismaKit
import MelismaModel
import MelismaTTML
import SwiftUI
import QuartzCore
@testable import kmgccc_player

final class NativeLyricsSurfaceManagerTests: XCTestCase {
    private let mainTTML = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='1s' end='5s'>Main</p></div></body></tt>"
    private let previewTTML = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='2s' end='8s'>Preview</p></div></body></tt>"
    private let legacyAbsoluteTTML = """
    <tt xmlns='http://www.w3.org/ns/ttml'>
      <body>
        <div begin='1s' end='8s'>
          <p begin='1s' end='4s'>
            <span begin='1s' end='2s'>First</span><span begin='2s' end='4s'> line</span>
          </p>
          <p begin='4s' end='8s'>
            <span begin='4s' end='6s'>Second</span><span begin='6s' end='8s'> line</span>
          </p>
        </div>
      </body>
    </tt>
    """
    private let legacyUnnamespacedTTML = """
    <tt>
      <body>
        <div begin='1s' end='4s'>
          <p begin='1s' end='4s'><span begin='1s' end='4s'>Unnamespaced</span></p>
        </div>
      </body>
    </tt>
    """
    private let strictRelativeNestedTTML = """
    <tt xmlns='http://www.w3.org/ns/ttml'>
      <body>
        <div begin='1s' end='7s'>
          <p begin='0s' end='2s'><span begin='0s' end='1s'>First</span><span begin='1s' end='2s'> line</span></p>
          <p begin='3s' end='6s'><span begin='0s' end='1s'>Second</span><span begin='1s' end='3s'> line</span></p>
        </div>
      </body>
    </tt>
    """

    @MainActor
    func testLyricsRemainAtStartWhileAudioIsPreparing() {
        let surface = NativeLyricsSurface(role: .main)
        let text = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='1s'>First</p><p begin='1s' end='3s'>Second</p></div></body></tt>"
        let host = CACurrentMediaTime()
        surface.applyTrack(trackID: UUID(), ttml: text, currentTime: 0, isPlaying: false)

        let whilePreparing = surface.view.render(at: host + 2)
        XCTAssertEqual(whilePreparing.timeline.focus, 0)
        XCTAssertEqual(whilePreparing.timeline.time, 0, accuracy: 0.001)
    }

    @MainActor
    func testCancelledDecodeDoesNotPoisonNextTrackAndNextSnapshotRetries() async {
        let surface = NativeLyricsSurface(role: .main)
        let previousID = UUID()
        let nextID = UUID()
        let next = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='1s' end='5s'>Next</p></div></body></tt>"
        surface.applyTrack(trackID: previousID, ttml: mainTTML, currentTime: 1, isPlaying: false)

        // A switch committed from a task that has since been cancelled must not
        // be recorded as a rejected TTML payload. TTMLDecoder observes
        // Task.isCancelled, so the decode throws CancellationError.
        let cancelled = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            surface.applyTrack(
                trackID: nextID,
                ttml: next,
                currentTime: 1,
                isPlaying: false,
                forceLyricsReload: true
            )
        }
        cancelled.cancel()
        await cancelled.value

        XCTAssertEqual(surface.lastTrackID, previousID)
        XCTAssertEqual(surface.lastTTML, mainTTML)
        XCTAssertNil(surface.lastError)

        // A later ordinary (non-forced) snapshot for the same next track must
        // still see a changed input and retry the install.
        surface.applyTrack(trackID: nextID, ttml: next, currentTime: 1, isPlaying: false)
        XCTAssertEqual(surface.lastTrackID, nextID)
        XCTAssertEqual(surface.lastTTML, next)
        XCTAssertNil(surface.lastError)
        XCTAssertEqual(surface.view.document?.groups.first?.main.words.first?.text, "Next")
    }

    @MainActor
    func testRejectedDifferentTrackClearsPreviousDocument() {
        let surface = NativeLyricsSurface(role: .main)
        let previousID = UUID()
        let nextID = UUID()
        let invalid = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='1s' end='2s'>Broken</div></body></tt>"

        surface.applyTrack(trackID: previousID, ttml: mainTTML, currentTime: 2, isPlaying: true)
        XCTAssertNotNil(surface.view.document)

        surface.applyTrack(
            trackID: nextID,
            ttml: invalid,
            currentTime: 0,
            isPlaying: true,
            forceLyricsReload: true
        )

        XCTAssertNotNil(surface.lastError)
        XCTAssertEqual(surface.lastTrackID, nextID)
        XCTAssertEqual(surface.lastTTML, "")
        XCTAssertNil(surface.view.document, "The previous track's lyrics must not stay on the new track.")
    }

    @MainActor
    func testCachedDocumentDoesNotReplaceEditedLyricsForSameTrack() throws {
        let surface = NativeLyricsSurface(role: .main)
        let trackID = UUID()
        let otherID = UUID()
        let original = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='4s'>Original</p></div></body></tt>"
        let edited = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='4s'>Edited</p></div></body></tt>"
        surface.applyTrack(trackID: trackID, ttml: original, currentTime: 0, isPlaying: false)
        surface.applyTrack(trackID: otherID, ttml: original, currentTime: 0, isPlaying: false)
        surface.applyTrack(trackID: trackID, ttml: original, currentTime: 0, isPlaying: false)
        surface.applyTrack(trackID: trackID, ttml: edited, currentTime: 0, isPlaying: false)

        let document = try XCTUnwrap(surface.view.document)
        XCTAssertEqual(document.groups.first?.main.words.first?.text, "Edited")
        XCTAssertEqual(surface.lastTTML, edited)
    }

    @MainActor
    func testAMLLTTMLIsPassedToDecoderWithoutTimingRewrite() throws {
        let surface = NativeLyricsSurface(role: .main)
        surface.applyTrack(
            trackID: UUID(),
            ttml: mainTTML,
            currentTime: 1,
            isPlaying: false
        )

        let groups = try XCTUnwrap(surface.view.document?.groups)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(surface.lastTTML, mainTTML)
        XCTAssertEqual(groups[0].main.range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[0].main.range.end), 5, accuracy: 0.0001)
    }

    @MainActor
    func testRepeatedForceRefreshDoesNotRestartAnActiveInterludeEntrance() throws {
        let surface = NativeLyricsSurface(role: .main)
        surface.view.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        surface.view.reduceMotionOverride = false
        surface.view.configuration.behavior.timing.isLeadInEnabled = false
        surface.view.configuration.motion.isSpringEnabled = false
        surface.view.configuration.effects.isBlurEnabled = false
        let data = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='8s' end='10s'>First</p><p begin='15s' end='17s'>Second</p></div></body></tt>"
        let trackID = UUID()
        let start = CACurrentMediaTime()

        surface.applyTrack(
            trackID: trackID,
            ttml: data,
            currentTime: 0,
            isPlaying: true
        )
        let progressed = try XCTUnwrap(surface.view.render(at: start + 2).interlude)

        // The fullscreen/presentation pipeline can issue a forced refresh with
        // the same valid TTML but a stale time sample. It must rebase playback
        // without replaying the already visible scale-in entrance.
        let refreshHost = CACurrentMediaTime()
        surface.applyTrack(
            trackID: trackID,
            ttml: data,
            currentTime: 0.1,
            isPlaying: true,
            forceLyricsReload: true
        )
        let afterRefresh = try XCTUnwrap(surface.view.render(at: refreshHost + 0.02).interlude)
        XCTAssertGreaterThanOrEqual(afterRefresh.opacity, progressed.opacity - 0.001)
        XCTAssertGreaterThanOrEqual(afterRefresh.walk[0], progressed.walk[0] - 0.001)
        XCTAssertGreaterThanOrEqual(afterRefresh.walk[1], progressed.walk[1] - 0.001)
        XCTAssertGreaterThanOrEqual(afterRefresh.walk[2], progressed.walk[2] - 0.001)
    }

    @MainActor
    func testSameTrackReplayRestartsTheNativeEntrySpring() throws {
        let surface = NativeLyricsSurface(role: .main)
        surface.view.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        surface.view.reduceMotionOverride = false
        surface.view.configuration.behavior.timing.isLeadInEnabled = false
        surface.view.configuration.motion.isSpringEnabled = true
        surface.view.configuration.effects.isBlurEnabled = false

        let trackID = UUID()
        let data = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='20s'>First</p><p begin='20s' end='40s'>Second</p></div></body></tt>"
        let initialHost = CACurrentMediaTime()
        surface.applyTrack(trackID: trackID, ttml: data, currentTime: 0, isPlaying: true)
        let settled = surface.view.render(at: initialHost + 3)
        let targetY = try XCTUnwrap(settled.groups.first).y

        // Advance the adapter's snapshot without changing the document, then
        // emulate pressing the same track's restart button. The force-refresh
        // path must reinstall the document so the first frame starts below the
        // viewport instead of synchronizing directly at the settled position.
        surface.applyTrack(trackID: trackID, ttml: data, currentTime: 3, isPlaying: true)
        let replayHost = CACurrentMediaTime()
        surface.applyTrack(
            trackID: trackID,
            ttml: data,
            currentTime: 0,
            isPlaying: true,
            forceLyricsReload: true
        )
        let replay = surface.view.render(at: replayHost + 0.02)

        XCTAssertGreaterThan(try XCTUnwrap(replay.groups.first).y, targetY + 0.1)
    }

    @MainActor
    func testLineClickCascadesThroughProgressPublicationAndRendererReadiness() throws {
        let sourceKey = "playback.activeSource"
        let defaults = UserDefaults.standard
        let savedSource = defaults.object(forKey: sourceKey)
        defaults.set(PlaybackSource.local.rawValue, forKey: sourceKey)
        defer { defaults.set(savedSource, forKey: sourceKey) }

        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        let track = Track(
            title: "Line click",
            duration: 12,
            ttmlLyricText: """
            <tt xmlns='http://www.w3.org/ns/ttml'><body><div>
              <p begin='1s' end='4s'>First</p>
              <p begin='4s' end='8s'>Second</p>
              <p begin='8s' end='12s'>Third</p>
            </div></body></tt>
            """
        )
        let player = PlayerViewModel(playbackService: StubAudioPlaybackService(), levelMeter: StubAudioLevelMeter())
        player.restorePausedPlayback([track], startingAt: 0, positionSeconds: 2)
        let coordinator = PlaybackCoordinator(
            localPlayback: player,
            appleMusicAdapter: AppleMusicPlaybackAdapter(previewLibraryTracksProvider: { [] }),
            systemNowPlayingProvider: SystemNowPlayingProvider(previewLibraryTracksProvider: { [] }),
            artworkCache: LibraryCacheServices.preview.trackArtworkCache
        )
        let lyrics = LyricsViewModel(settings: AppSettings.shared)
        defer {
            coordinator.close()
            lyrics.clearLyrics()
            manager.shutdownAll()
        }
        let pipeline = LyricsPlaybackPipeline(lyricsVM: lyrics, playbackCoordinator: coordinator)
        pipeline.start()
        coordinator.onPlaybackProgressChanged = { [weak pipeline] in pipeline?.syncProgressOnly($0) }
        lyrics.onSeekRequest = { [weak coordinator] in coordinator?.seek(to: $0) }

        manager.activate(role: .main)
        let surface = manager.surface(for: .main)
        surface.setRenderingActive(false)
        let view = surface.view
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 720)
        view.reduceMotionOverride = false
        view.configuration.behavior.timing.isLeadInEnabled = false
        view.configuration.behavior.timing.seekOffset = 0
        view.configuration.motion.isSpringEnabled = true
        view.configuration.effects.isBlurEnabled = false
        view.configuration.motion.clickStagger = 0.18
        let beforeClick = CACurrentMediaTime()
        // Let incremental layout, the load spring, and its handoff settle
        // on separate frames before exercising a click on visible lyrics.
        view.render(at: beforeClick - 8)
        view.render(at: beforeClick - 6)
        view.render(at: beforeClick - 4)
        let before = view.render(at: beforeClick - 1)
        XCTAssertEqual(before.timeline.focus, 0)

        let destination = try XCTUnwrap(view.document?.groups[1])
        let onLineTap = try XCTUnwrap(view.onLineTap)
        onLineTap(LyricsLineTapEvent(
            groupIndex: 1, sourceID: destination.main.sourceID, group: destination,
            seekTime: try XCTUnwrap(view.seekTime(forGroup: 1))
        ))
        let seekHost = CACurrentMediaTime()
        let firstFrame = view.render(at: seekHost)
        XCTAssertEqual(firstFrame.timeline.focus, 1)
        // 1.0 starts the cascade at the tapped destination, not the outgoing row.
        let secondY = try XCTUnwrap(before.groups.first { $0.index == 1 }).y
        let thirdY = try XCTUnwrap(before.groups.first { $0.index == 2 }).y
        XCTAssertEqual(try XCTUnwrap(firstFrame.groups.first { $0.index == 1 }).y, secondY, accuracy: 0.01)

        // Deliver the renderer handoff at the seek position while the row
        // springs are still running.
        var rendering = coordinator.presentation
        rendering.currentTime = 4
        rendering.isPlaying = true
        rendering.lyricsIsPlaying = false
        pipeline.syncProgressOnly(rendering)
        rendering.lyricsIsPlaying = true
        pipeline.syncProgressOnly(rendering)

        let leadingFrame = view.render(at: seekHost + 0.07)
        XCTAssertLessThan(try XCTUnwrap(leadingFrame.groups.first { $0.index == 1 }).y, secondY - 0.1)
        XCTAssertEqual(try XCTUnwrap(leadingFrame.groups.first { $0.index == 2 }).y, thirdY, accuracy: 0.01)

        let followingFrame = view.render(at: seekHost + 0.28)
        XCTAssertLessThan(try XCTUnwrap(followingFrame.groups.first { $0.index == 2 }).y, thirdY - 0.1)
    }

    func testW3CRelativeProfileRemainsExplicit() throws {
        let document = try TTMLDecoder(profile: .w3cRelative).decode(Data(strictRelativeNestedTTML.utf8))
        XCTAssertEqual(document.groups.count, 2)
        XCTAssertEqual(document.groups[0].main.range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(document.groups[0].main.words[0].range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(document.groups[1].main.range.start, 4, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(document.groups[1].main.words[1].range.end), 7, accuracy: 0.0001)
    }

    @MainActor
    func testAMLLAbsoluteTTMLIsDecodedWithoutNormalization() throws {
        let surface = NativeLyricsSurface(role: .main)
        surface.applyTrack(
            trackID: UUID(),
            ttml: legacyAbsoluteTTML,
            currentTime: 1,
            isPlaying: true
        )

        XCTAssertNil(surface.lastError)
        let groups = try XCTUnwrap(surface.view.document?.groups)
        XCTAssertEqual(groups.count, 2)

        // The source repeats absolute values (div/p/span: 1, 1, 1). The
        // native document must retain the authored media positions instead of
        // adding those values at every nesting level.
        XCTAssertEqual(groups[0].main.range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[0].main.range.end), 4, accuracy: 0.0001)
        XCTAssertEqual(groups[1].main.range.start, 4, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[1].main.range.end), 8, accuracy: 0.0001)
        XCTAssertEqual(groups[0].main.words[0].range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[0].main.words[0].range.end), 2, accuracy: 0.0001)
        XCTAssertEqual(groups[1].main.words[0].range.start, 4, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(groups[1].main.words[0].range.end), 6, accuracy: 0.0001)
    }

    @MainActor
    func testLegacyUnnamespacedTTMLIsAcceptedWithoutNamespaceRewrite() throws {
        let surface = NativeLyricsSurface(role: .main)
        surface.applyTrack(
            trackID: UUID(),
            ttml: legacyUnnamespacedTTML,
            currentTime: 1,
            isPlaying: false
        )

        XCTAssertNil(surface.lastError)
        let group = try XCTUnwrap(surface.view.document?.groups.first)
        XCTAssertEqual(group.main.text, "Unnamespaced")
        XCTAssertEqual(group.main.range.start, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(group.main.range.end), 4, accuracy: 0.0001)
    }

    @MainActor
    func testSharedPlaybackDoesNotOverwriteBatchPreview() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.activate(role: .batchPreview)
        let preview = manager.surface(for: .batchPreview)
        let previewID = UUID()
        preview.applyTrack(
            trackID: previewID,
            ttml: previewTTML,
            currentTime: 3,
            isPlaying: false
        )

        manager.updatePlaybackSnapshot(
            trackID: UUID(),
            lyricsTTML: mainTTML,
            currentTime: 12,
            isPlaying: true
        )

        XCTAssertEqual(preview.lastTrackID, previewID)
        XCTAssertEqual(preview.lastTTML, previewTTML)
        XCTAssertEqual(preview.currentTime, 3)
        XCTAssertFalse(preview.isPlaying)
    }

    @MainActor
    func testActivationOwnsAutomaticFrameDelivery() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        let originalTrackID = UUID()
        let latestTrackID = UUID()
        let latestTTML = mainTTML.replacingOccurrences(of: "Main", with: "Latest")
        manager.updatePlaybackSnapshot(
            trackID: originalTrackID,
            lyricsTTML: mainTTML,
            currentTime: 1,
            isPlaying: true
        )
        let surface = manager.surface(for: .main)
        XCTAssertFalse(surface.isRenderingActive)
        XCTAssertNil(surface.lastTrackID)

        manager.activate(role: .main)
        XCTAssertTrue(surface.isRenderingActive)
        XCTAssertEqual(surface.lastTrackID, originalTrackID)
        XCTAssertEqual(surface.lastTTML, mainTTML)

        manager.deactivate(role: .main)
        XCTAssertFalse(surface.isRenderingActive)
        XCTAssertIdentical(manager.existingSurface(for: .main), surface)

        manager.updatePlaybackSnapshot(
            trackID: latestTrackID,
            lyricsTTML: latestTTML,
            currentTime: 3,
            isPlaying: false
        )
        XCTAssertEqual(surface.lastTrackID, originalTrackID)
        XCTAssertEqual(surface.lastTTML, mainTTML)

        manager.activate(role: .main)
        XCTAssertTrue(surface.isRenderingActive)
        XCTAssertEqual(surface.lastTrackID, latestTrackID)
        XCTAssertEqual(surface.lastTTML, latestTTML)
        XCTAssertEqual(surface.currentTime, 3)
        XCTAssertFalse(surface.isPlaying)
    }

    @MainActor
    func testSceneOwnerCannotDeactivateFullscreenRoleAfterSuccessorClaim() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.updatePlaybackSnapshot(
            trackID: UUID(),
            lyricsTTML: mainTTML,
            currentTime: 1,
            isPlaying: false
        )
        let outgoingScene = UUID()
        let incomingScene = UUID()

        manager.activate(role: .fullscreen, sceneOwner: outgoingScene)
        XCTAssertTrue(manager.isActive(.fullscreen))
        XCTAssertEqual(manager.existingSurface(for: .fullscreen)?.isRenderingActive, true)

        // Skin switch: the fullscreen host reasserts the role (app ownership)
        // while the rebuilt scene's first frame still reports isVisible=false
        // because its lyrics slot configuration has not arrived yet.
        manager.activate(role: .fullscreen)
        manager.deactivate(role: .fullscreen, sceneOwner: incomingScene)
        XCTAssertTrue(manager.isActive(.fullscreen), "Incoming scene's initial false must not release the role")
        XCTAssertEqual(manager.existingSurface(for: .fullscreen)?.isRenderingActive, true)

        // The incoming scene claims the role; the outgoing scene's late
        // teardown can no longer release it.
        manager.activate(role: .fullscreen, sceneOwner: incomingScene)
        manager.deactivate(role: .fullscreen, sceneOwner: outgoingScene)
        XCTAssertTrue(manager.isActive(.fullscreen), "Outgoing scene's teardown must not release its successor")
        XCTAssertEqual(manager.existingSurface(for: .fullscreen)?.isRenderingActive, true)

        // The current owner's own visibility change still releases the role.
        manager.deactivate(role: .fullscreen, sceneOwner: incomingScene)
        XCTAssertFalse(manager.isActive(.fullscreen))
        XCTAssertEqual(manager.existingSurface(for: .fullscreen)?.isRenderingActive, false)
    }

    @MainActor
    func testActivationRestoresPausedSeekAfterDeferredResourceReleaseForPlaybackSurfaces() async throws {
        let manager = NativeLyricsSurfaceManager.shared
        defer { manager.shutdownAll() }

        for role in LyricsSurfaceRole.allCases.filter({ $0.receivesSharedPlaybackSnapshot }) {
            manager.shutdownAll()

            let trackID = UUID()
            manager.updatePlaybackSnapshot(
                trackID: trackID,
                lyricsTTML: legacyAbsoluteTTML,
                currentTime: 2,
                isPlaying: false
            )
            let surface = manager.surface(for: role)
            surface.view.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
            manager.activate(role: role)
            XCTAssertEqual(surface.view.lastFrame?.timeline.focus, 0, "Initial focus for \(role)")

            manager.deactivate(role: role)
            manager.updatePlaybackSnapshot(
                trackID: trackID,
                lyricsTTML: legacyAbsoluteTTML,
                currentTime: 6,
                isPlaying: false
            )
            try await Task.sleep(for: .milliseconds(650))

            XCTAssertFalse(surface.isRenderingActive, "Inactive state for \(role)")
            XCTAssertFalse(surface.view.isDisplayUpdateRunning, "Stopped display link for \(role)")
            XCTAssertEqual(manager.currentPlaybackTime, 6, accuracy: 0.0001)

            manager.activate(role: role)
            let restoredSurface = manager.surface(for: role)
            restoredSurface.view.frame = NSRect(x: 0, y: 0, width: 400, height: 600)

            XCTAssertEqual(restoredSurface.currentTime, 6, accuracy: 0.0001, "Restored time for \(role)")
            XCTAssertEqual(manager.currentPlaybackTime, 6, accuracy: 0.0001)
            let restoredFrame = restoredSurface.view.render(at: CACurrentMediaTime())
            XCTAssertEqual(restoredFrame.timeline.focus, 1, "Restored focus for \(role)")
            XCTAssertTrue(restoredFrame.groups.contains { $0.index == 1 && $0.height > 0 }, "Rebuilt rows for \(role)")
        }
    }

    @MainActor
    func testPendingSidecarLoadCannotReplaceExternalLyricsForTheSameTrack() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
        }

        let trackID = UUID()
        let libraryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-cancel-\(UUID().uuidString)", isDirectory: true)
        let paths = LibraryPaths(rootURL: libraryRoot)
        try FileManager.default.createDirectory(
            at: paths.trackFolderURL(for: trackID),
            withIntermediateDirectories: true
        )
        let lyricsURL = try XCTUnwrap(paths.trackAssetURL(for: trackID, fileName: "legacy.lrc"))
        try Data("[00:01.000]Local sidecar".utf8).write(to: lyricsURL)
        defer { try? FileManager.default.removeItem(at: libraryRoot) }

        let track = Track(
            id: trackID,
            title: "Matched local track",
            libraryRootSnapshot: libraryRoot.path,
            lyricsFileName: "legacy.lrc"
        )
        lyricsViewModel.ensureLyricsLoaded(
            track: track,
            currentTime: 1,
            isPlaying: false,
            reason: "test pending sidecar"
        )

        var external = NowPlayingPresentation.emptyAppleMusic
        external.localTrack = track
        external.title = "External playback"
        external.lyricsText = mainTTML
        external.lyricsIdentity = "test-external-lyrics"
        external.currentTime = 3
        external.lyricsCurrentTimeOverride = 3
        external.isPlaying = false
        external.lyricsIsPlaying = false
        lyricsViewModel.ensureExternalLyricsLoaded(
            presentation: external,
            reason: "test source switch"
        )

        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(nativeManager.currentTTML.contains("Main"))
        XCTAssertEqual(nativeManager.currentPlaybackTime, 3, accuracy: 0.0001)
        XCTAssertNil(track.lyricsText, "A cancelled track load must not start its legacy sidecar read")
    }

    @MainActor
    func testPendingLegacyLyricsMigrationCannotReplaceExternalLyricsForTheSameTrack() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
        }

        let track = Track(
            title: "Matched local track with legacy lyrics",
            lyricsText: "[00:01.000]Local line\n[00:03.000]Next local line"
        )
        lyricsViewModel.applyTrack(track, currentTime: 1, isPlaying: false)

        var external = NowPlayingPresentation.emptyAppleMusic
        external.localTrack = track
        external.title = "External playback"
        external.lyricsText = mainTTML
        external.lyricsIdentity = "test-external-legacy-race"
        external.currentTime = 3
        external.lyricsCurrentTimeOverride = 3
        external.isPlaying = false
        external.lyricsIsPlaying = false
        lyricsViewModel.ensureExternalLyricsLoaded(
            presentation: external,
            reason: "test legacy source switch"
        )

        try await Task.sleep(for: .milliseconds(500))

        XCTAssertTrue(nativeManager.currentTTML.contains("Main"))
        XCTAssertEqual(nativeManager.currentPlaybackTime, 3, accuracy: 0.0001)
        XCTAssertNil(track.ttmlLyricText)
    }

    @MainActor
    func testPendingSidecarLoadInstallsAtLatestSeekAndPlayingState() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
        }

        let track = Track(title: "Pending sidecar seek")
        lyricsViewModel.syncTime(1, force: true)
        lyricsViewModel.setPlaying(true)
        lyricsViewModel.ensureLyricsLoaded(
            track: track,
            currentTime: 1,
            isPlaying: true,
            reason: "test pending seek"
        )

        lyricsViewModel.syncTime(6, force: true)
        lyricsViewModel.setPlaying(false)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(nativeManager.currentPlaybackTime, 6, accuracy: 0.0001)
        XCTAssertEqual(LyricsSurfaceManager.shared.currentPlaybackTime, 6, accuracy: 0.0001)
        XCTAssertFalse(LyricsSurfaceManager.shared.currentPlaybackIsPlaying)
    }

    @MainActor
    func testSidecarTrackSwitchClearsPreviousNativeDocumentImmediately() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }

        let previous = Track(title: "Previous", duration: 10, ttmlLyricText: mainTTML)
        lyricsViewModel.applyTrack(previous, currentTime: 2, isPlaying: true)
        nativeManager.activate(role: .main)
        nativeManager.activate(role: .fullscreen)
        let mainSurface = nativeManager.surface(for: .main)
        let fullscreenSurface = nativeManager.surface(for: .fullscreen)
        XCTAssertNotNil(mainSurface.view.document)
        XCTAssertNotNil(fullscreenSurface.view.document)

        let nextTTML = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='1s' end='5s'>Next</p></div></body></tt>"
        let next = try makeSidecarTrack(in: root, title: "Next", ttml: nextTTML, duration: 24)
        let revision = nativeManager.documentPublication.revision

        lyricsViewModel.ensureLyricsLoaded(
            track: next,
            currentTime: 0.5,
            isPlaying: true,
            reason: "test sidecar isolation"
        )

        XCTAssertEqual(nativeManager.currentTrackID, next.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(mainSurface.view.document)
        XCTAssertNil(fullscreenSurface.view.document)
        XCTAssertEqual(mainSurface.lastTrackID, next.id)
        XCTAssertEqual(mainSurface.lastTTML, "")
        XCTAssertEqual(fullscreenSurface.lastTrackID, next.id)
        XCTAssertEqual(fullscreenSurface.lastTTML, "")
        XCTAssertFalse(LyricsSurfaceManager.shared.hasPlaybackLyrics)
        XCTAssertEqual(nativeManager.currentPlaybackTime, 0.5, accuracy: 0.0001)
        XCTAssertGreaterThan(nativeManager.documentPublication.revision, revision)

        let expected = try XCTUnwrap(LyricsFormatSupport.normalizedTTMLText(nextTTML))
        await waitForCurrentTTML(expected, in: nativeManager)

        XCTAssertEqual(nativeManager.currentTrackID, next.id)
        XCTAssertEqual(nativeManager.currentTTML, expected)
        XCTAssertEqual(mainSurface.lastTrackID, next.id)
        XCTAssertEqual(mainSurface.lastTTML, expected)
        XCTAssertNotNil(mainSurface.view.document)
        XCTAssertEqual(fullscreenSurface.lastTTML, expected)
        XCTAssertNotNil(fullscreenSurface.view.document)
    }

    @MainActor
    func testRapidSidecarTrackSwitchInstallsOnlyNewestLyrics() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        let ttmlA = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Alpha</p></div></body></tt>"
        let ttmlB = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Bravo</p></div></body></tt>"
        let ttmlC = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Charlie</p></div></body></tt>"
        let a = try makeSidecarTrack(in: root, title: "A", ttml: ttmlA)
        let b = try makeSidecarTrack(in: root, title: "B", ttml: ttmlB)
        let c = try makeSidecarTrack(in: root, title: "C", ttml: ttmlC)

        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: true, reason: "rapid a")
        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        lyricsViewModel.ensureLyricsLoaded(track: b, currentTime: 0, isPlaying: true, reason: "rapid b")
        XCTAssertEqual(nativeManager.currentTrackID, b.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        lyricsViewModel.ensureLyricsLoaded(track: c, currentTime: 0, isPlaying: true, reason: "rapid c")
        XCTAssertEqual(nativeManager.currentTrackID, c.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)

        let expected = try XCTUnwrap(LyricsFormatSupport.normalizedTTMLText(ttmlC))
        await waitForCurrentTTML(expected, in: nativeManager)

        XCTAssertEqual(nativeManager.currentTrackID, c.id)
        XCTAssertEqual(nativeManager.currentTTML, expected)
        XCTAssertEqual(surface.lastTrackID, c.id)
        XCTAssertEqual(surface.lastTTML, expected)
        XCTAssertNotNil(surface.view.document)
        XCTAssertNil(a.ttmlLyricText, "Cancelled reads must not cache the skipped track")
        XCTAssertNil(b.ttmlLyricText, "Cancelled reads must not cache the skipped track")
        XCTAssertNotNil(c.ttmlLyricText)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(nativeManager.currentTrackID, c.id)
        XCTAssertEqual(nativeManager.currentTTML, expected)
    }

    @MainActor
    func testSidecarTrackSwitchBackToFirstTrackInstallsItsOwnDocument() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        let ttmlA = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Alpha</p></div></body></tt>"
        let ttmlB = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Bravo</p></div></body></tt>"
        let a = try makeSidecarTrack(in: root, title: "A", ttml: ttmlA)
        let b = try makeSidecarTrack(in: root, title: "B", ttml: ttmlB)

        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: false, reason: "aba a")
        lyricsViewModel.ensureLyricsLoaded(track: b, currentTime: 0, isPlaying: false, reason: "aba b")
        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: false, reason: "aba a again")
        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)

        let expected = try XCTUnwrap(LyricsFormatSupport.normalizedTTMLText(ttmlA))
        await waitForCurrentTTML(expected, in: nativeManager)

        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, expected)
        XCTAssertEqual(surface.lastTrackID, a.id)
        XCTAssertEqual(surface.lastTTML, expected)
        XCTAssertNotNil(surface.view.document)
        XCTAssertNil(b.ttmlLyricText)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(nativeManager.currentTTML, expected)
    }

    @MainActor
    func testCancelledSidecarLoadCannotOverwriteCachedNextTrack() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        let ttmlA = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Alpha</p></div></body></tt>"
        let a = try makeSidecarTrack(in: root, title: "A", ttml: ttmlA)
        let cached = Track(title: "Cached", duration: 12, ttmlLyricText: previewTTML)

        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: false, reason: "cached a")
        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        await Task.yield()
        lyricsViewModel.ensureLyricsLoaded(track: cached, currentTime: 3, isPlaying: false, reason: "cached b")

        XCTAssertEqual(nativeManager.currentTrackID, cached.id)
        XCTAssertEqual(nativeManager.currentTTML, previewTTML)
        XCTAssertEqual(surface.lastTrackID, cached.id)
        XCTAssertNotNil(surface.view.document)
        XCTAssertEqual(nativeManager.currentPlaybackTime, 3, accuracy: 0.0001)

        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(nativeManager.currentTrackID, cached.id)
        XCTAssertEqual(nativeManager.currentTTML, previewTTML)
        XCTAssertEqual(surface.lastTrackID, cached.id)
        XCTAssertNil(a.ttmlLyricText, "A cancelled sidecar read must not populate its cache")
    }

    @MainActor
    func testSidecarTrackSwitchBackToCachedFirstTrackRestoresImmediately() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        let ttmlA = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Alpha</p></div></body></tt>"
        let ttmlB = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Bravo</p></div></body></tt>"
        let a = try makeSidecarTrack(in: root, title: "A", ttml: ttmlA)
        let b = try makeSidecarTrack(in: root, title: "B", ttml: ttmlB)
        let expectedA = try XCTUnwrap(LyricsFormatSupport.normalizedTTMLText(ttmlA))

        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: false, reason: "warm a")
        await waitForCurrentTTML(expectedA, in: nativeManager)
        XCTAssertEqual(nativeManager.currentTTML, expectedA)

        lyricsViewModel.ensureLyricsLoaded(track: b, currentTime: 0, isPlaying: false, reason: "aba b")
        XCTAssertEqual(nativeManager.currentTrackID, b.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)
        await Task.yield()

        lyricsViewModel.ensureLyricsLoaded(track: a, currentTime: 0, isPlaying: false, reason: "aba cached a")

        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, expectedA)
        XCTAssertEqual(surface.lastTrackID, a.id)
        XCTAssertEqual(surface.lastTTML, expectedA)
        XCTAssertNotNil(surface.view.document)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(nativeManager.currentTrackID, a.id)
        XCTAssertEqual(nativeManager.currentTTML, expectedA)
        XCTAssertNil(b.ttmlLyricText)
    }

    @MainActor
    func testLocalSidecarSwitchClearsMatchedExternalDocumentImmediately() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrics-switch-\(UUID().uuidString)", isDirectory: true)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
            try? FileManager.default.removeItem(at: root)
        }
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        let ttmlB = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='0s' end='2s'>Local sidecar</p></div></body></tt>"
        let track = try makeSidecarTrack(in: root, title: "Matched local", ttml: ttmlB)
        var external = NowPlayingPresentation.emptyAppleMusic
        external.localTrack = track
        external.title = "External playback"
        external.lyricsText = mainTTML
        external.lyricsIdentity = "test-external-local-sidecar"
        external.currentTime = 3
        external.lyricsCurrentTimeOverride = 3
        external.isPlaying = false
        external.lyricsIsPlaying = false
        lyricsViewModel.ensureExternalLyricsLoaded(presentation: external, reason: "test external source")
        XCTAssertEqual(nativeManager.currentTrackID, track.id)
        XCTAssertNotNil(surface.view.document)
        XCTAssertEqual(nativeManager.currentTTML, mainTTML)
        let revision = nativeManager.documentPublication.revision

        lyricsViewModel.ensureLyricsLoaded(track: track, currentTime: 0, isPlaying: false, reason: "test local source")

        XCTAssertEqual(nativeManager.currentTrackID, track.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)
        XCTAssertEqual(surface.lastTrackID, track.id)
        XCTAssertEqual(surface.lastTTML, "")
        XCTAssertGreaterThan(nativeManager.documentPublication.revision, revision)

        let expected = try XCTUnwrap(LyricsFormatSupport.normalizedTTMLText(ttmlB))
        await waitForCurrentTTML(expected, in: nativeManager)
        XCTAssertEqual(nativeManager.currentTrackID, track.id)
        XCTAssertEqual(nativeManager.currentTTML, expected)
        XCTAssertNotNil(surface.view.document)
    }

    @MainActor
    func testCachedTrackSwitchInstallsSynchronouslyWithoutPlaceholder() {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
        }

        let a = Track(title: "Cached A", duration: 10, ttmlLyricText: mainTTML)
        let b = Track(title: "Cached B", duration: 10, ttmlLyricText: previewTTML)
        lyricsViewModel.applyTrack(a, currentTime: 1, isPlaying: true)
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)
        let revision = nativeManager.documentPublication.revision

        lyricsViewModel.ensureLyricsLoaded(track: b, currentTime: 2, isPlaying: true, reason: "test cached switch")

        XCTAssertEqual(nativeManager.currentTrackID, b.id)
        XCTAssertEqual(nativeManager.currentTTML, previewTTML)
        XCTAssertEqual(surface.lastTrackID, b.id)
        XCTAssertEqual(surface.lastTTML, previewTTML)
        XCTAssertNotNil(surface.view.document)
        XCTAssertGreaterThan(nativeManager.documentPublication.revision, revision)

        lyricsViewModel.ensureLyricsLoaded(
            track: b,
            currentTime: 2.05,
            isPlaying: true,
            reason: "test cached force reload",
            forceLyricsReload: true
        )

        XCTAssertEqual(nativeManager.currentTrackID, b.id)
        XCTAssertEqual(nativeManager.currentTTML, previewTTML)
        XCTAssertNotNil(surface.view.document)
        XCTAssertEqual(nativeManager.currentPlaybackTime, 2.05, accuracy: 0.01)
    }

    @MainActor
    func testSwitchingToTrackWithoutLyricsClearsPreviousDocument() async throws {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        let lyricsViewModel = LyricsViewModel(settings: AppSettings.shared)
        defer {
            lyricsViewModel.clearLyrics()
            nativeManager.shutdownAll()
        }

        let previous = Track(title: "Previous", duration: 10, ttmlLyricText: mainTTML)
        lyricsViewModel.applyTrack(previous, currentTime: 1, isPlaying: false)
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)
        XCTAssertNotNil(surface.view.document)

        let empty = Track(title: "No lyrics", duration: 5)
        lyricsViewModel.ensureLyricsLoaded(track: empty, currentTime: 0, isPlaying: false, reason: "test no lyrics")

        XCTAssertEqual(nativeManager.currentTrackID, empty.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)
        XCTAssertEqual(surface.lastTrackID, empty.id)
        XCTAssertEqual(surface.lastTTML, "")
        XCTAssertFalse(LyricsSurfaceManager.shared.hasPlaybackLyrics)

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(nativeManager.currentTrackID, empty.id)
        XCTAssertEqual(nativeManager.currentTTML, "")
        XCTAssertNil(surface.view.document)
    }

    @MainActor
    func testPlaybackTimePreviewIsNotOverwrittenByTransportSamples() {
        let nativeManager = NativeLyricsSurfaceManager.shared
        nativeManager.shutdownAll()
        defer { nativeManager.shutdownAll() }

        let surfaceManager = LyricsSurfaceManager.shared
        surfaceManager.updatePlaybackSnapshot(
            trackID: UUID(),
            lyricsTTML: mainTTML,
            currentTime: 1,
            isPlaying: true
        )
        nativeManager.activate(role: .main)
        let surface = nativeManager.surface(for: .main)

        surfaceManager.beginPlaybackTimePreview(at: 7, isPlaying: true)
        XCTAssertEqual(surface.currentTime, 7, accuracy: 0.0001)
        XCTAssertFalse(surface.isPlaying)

        // The normal presentation clock continues to publish while audio is
        // playing, but must not pull the lyric preview back under the pointer.
        surfaceManager.updatePlaybackTime(2)
        XCTAssertEqual(surface.currentTime, 7, accuracy: 0.0001)

        surfaceManager.updatePlaybackTimePreview(8)
        XCTAssertEqual(surface.currentTime, 8, accuracy: 0.0001)

        surfaceManager.endPlaybackTimePreview(at: 8, isPlaying: true)
        XCTAssertEqual(surface.currentTime, 8, accuracy: 0.0001)
        XCTAssertTrue(surface.isPlaying)
    }

    @MainActor
    func testPauseUsesPredictedSurfaceTimeAndIgnoresStalePausedSamples() {
        let surface = NativeLyricsSurface(role: .main)
        surface.applyTrack(
            trackID: UUID(),
            ttml: mainTTML,
            currentTime: 1,
            isPlaying: true
        )

        let pauseHost = CACurrentMediaTime() + 0.25
        surface.setPlaying(false, hostTime: pauseHost)
        let pausedTime = surface.currentTime
        XCTAssertGreaterThan(pausedTime, 1.1)

        // A normal callback after the pause can still carry the old transport
        // sample. It must not move the already-frozen native clock backwards.
        surface.setCurrentTime(1)
        XCTAssertEqual(surface.currentTime, pausedTime, accuracy: 0.0001)

        surface.setPlaying(true, hostTime: pauseHost + 0.5)
        XCTAssertEqual(surface.currentTime, pausedTime, accuracy: 0.0001)
    }

    @MainActor
    func testPausedTransportSampleStopsASurfaceThatKeptItsOwnClock() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.applyTrack(
            trackID: UUID(),
            ttml: mainTTML,
            currentTime: 1,
            isPlaying: true
        )
        manager.activate(role: .main)
        let surface = manager.surface(for: .main)
        XCTAssertTrue(surface.isPlaying)

        // Another caller can leave the surface clock running after the
        // transport paused. The next transport sample must carry the paused
        // state and stop it, not just move its position.
        manager.updatePlayingState(false)
        surface.setPlaying(true)
        XCTAssertTrue(surface.isPlaying)

        manager.updatePlaybackTime(2, force: true, playing: false)
        XCTAssertFalse(surface.isPlaying, "A paused transport sample must stop the surface clock")
        XCTAssertEqual(surface.currentTime, 2, accuracy: 0.0001)
    }

    @MainActor
    func testPausedUpdatePlayingStateReachesInactivePlaybackSurfaces() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.applyTrack(
            trackID: UUID(),
            ttml: mainTTML,
            currentTime: 1,
            isPlaying: true
        )
        manager.activate(role: .main)
        let surface = manager.surface(for: .main)
        manager.deactivate(role: .main)
        XCTAssertTrue(surface.isPlaying)

        manager.updatePlayingState(false)
        XCTAssertFalse(
            surface.isPlaying,
            "A surface hidden during a pause must not keep a running clock"
        )
    }

    @MainActor
    func testPausedLateTransportSamplesDoNotAdvanceNativeClockUntilSeekOrResume() {
        let sourceKey = "playback.activeSource"
        let defaults = UserDefaults.standard
        let savedSource = defaults.object(forKey: sourceKey)
        defaults.set(PlaybackSource.local.rawValue, forKey: sourceKey)
        defer { defaults.set(savedSource, forKey: sourceKey) }

        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        let track = Track(
            title: "Paused late sample",
            duration: 30,
            ttmlLyricText: """
            <tt xmlns='http://www.w3.org/ns/ttml'><body><div>
              <p begin='0s' end='4s'>First</p>
              <p begin='4s' end='12s'>Second</p>
              <p begin='12s' end='20s'>Third</p>
            </div></body></tt>
            """
        )
        let player = PlayerViewModel(playbackService: StubAudioPlaybackService(), levelMeter: StubAudioLevelMeter())
        player.restorePausedPlayback([track], startingAt: 0, positionSeconds: 2)
        let coordinator = PlaybackCoordinator(
            localPlayback: player,
            appleMusicAdapter: AppleMusicPlaybackAdapter(previewLibraryTracksProvider: { [] }),
            systemNowPlayingProvider: SystemNowPlayingProvider(previewLibraryTracksProvider: { [] }),
            artworkCache: LibraryCacheServices.preview.trackArtworkCache
        )
        let lyrics = LyricsViewModel(settings: AppSettings.shared)
        defer {
            coordinator.close()
            lyrics.clearLyrics()
            manager.shutdownAll()
        }
        let pipeline = LyricsPlaybackPipeline(lyricsVM: lyrics, playbackCoordinator: coordinator)
        pipeline.start()
        coordinator.onPlaybackProgressChanged = { [weak pipeline] in pipeline?.syncProgressOnly($0) }
        manager.activate(role: .main)
        let surface = manager.surface(for: .main)
        XCTAssertEqual(surface.currentTime, 2, accuracy: 0.0001)
        XCTAssertFalse(surface.isPlaying)

        // The paused 1 Hz tick can deliver the tail of a pause fade: a later
        // sample whose play state is already false. It must not move the
        // frozen native clock, even after the old 0.5 s divergence threshold.
        var late = coordinator.presentation
        late.currentTime = 2.8
        late.isPlaying = false
        late.lyricsIsPlaying = false
        pipeline.syncProgressOnly(late)
        XCTAssertEqual(surface.currentTime, 2, accuracy: 0.0001)

        // An explicit paused seek still lands immediately.
        coordinator.seek(to: 5)
        XCTAssertEqual(surface.currentTime, 5, accuracy: 0.0001)
        XCTAssertFalse(surface.isPlaying)

        // A later paused sample after the seek must not drag the clock along.
        late.currentTime = 5.9
        pipeline.syncProgressOnly(late)
        XCTAssertEqual(surface.currentTime, 5, accuracy: 0.0001)

        // Resuming re-anchors to the transport and continues from there.
        coordinator.resume()
        XCTAssertTrue(surface.isPlaying)
        XCTAssertEqual(surface.currentTime, 5, accuracy: 0.1)
        coordinator.pause()
    }

    @MainActor
    func testPausedSameTrackLyricsReloadKeepsFrozenNativeTime() {
        let surface = NativeLyricsSurface(role: .main)
        let trackID = UUID()
        surface.applyTrack(trackID: trackID, ttml: mainTTML, currentTime: 1, isPlaying: false)
        surface.setCurrentTime(3, force: true, playing: false)
        XCTAssertEqual(surface.currentTime, 3, accuracy: 0.0001)

        // A same-track document refresh (sidecar arrival, lyric edit, theme
        // reload) can carry the live transport time from the presentation. The
        // paused surface keeps its own frozen position.
        let replacement = "<tt xmlns='http://www.w3.org/ns/ttml'><body><div><p begin='1s' end='5s'>Replacement</p></div></body></tt>"
        surface.applyTrack(
            trackID: trackID,
            ttml: replacement,
            currentTime: 4.2,
            isPlaying: false,
            forceLyricsReload: true
        )
        XCTAssertEqual(surface.currentTime, 3, accuracy: 0.0001)
        XCTAssertEqual(surface.view.document?.groups.first?.main.text, "Replacement")

        // The same reload with the unchanged document must not rebase either.
        surface.applyTrack(
            trackID: trackID,
            ttml: replacement,
            currentTime: 4.2,
            isPlaying: false,
            forceLyricsReload: true
        )
        XCTAssertEqual(surface.currentTime, 3, accuracy: 0.0001)

        // An explicit seek remains immediate while still paused.
        surface.setCurrentTime(4.2, force: true, playing: false)
        XCTAssertEqual(surface.currentTime, 4.2, accuracy: 0.0001)
    }

    @MainActor
    func testSeekHandlerSurvivesLazySurfaceCreation() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        var requestedTime: Double?
        manager.setSeekHandler({ requestedTime = $0 }, for: .fullscreen)
        manager.activate(role: .fullscreen)
        manager.surface(for: .fullscreen).onSeek?(17.25)

        XCTAssertEqual(requestedTime, 17.25)
    }

    @MainActor
    func testEmptyPayloadClearsThePreviouslyRenderedDocument() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.activate(role: .main)
        manager.updatePlaybackSnapshot(
            trackID: UUID(),
            lyricsTTML: mainTTML,
            currentTime: 2,
            isPlaying: true
        )
        let surface = manager.surface(for: .main)
        XCTAssertNotNil(surface.view.document)

        manager.updatePlaybackSnapshot(
            trackID: UUID(),
            lyricsTTML: "",
            currentTime: 0,
            isPlaying: false
        )

        XCTAssertNil(surface.view.document)
        XCTAssertEqual(surface.lastTTML, "")
        XCTAssertNil(surface.lastError)
    }

    @MainActor
    func testInvalidPayloadPreservesTheLastValidDocument() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.activate(role: .main)
        let surface = manager.surface(for: .main)
        let validID = UUID()
        surface.applyTrack(
            trackID: validID,
            ttml: mainTTML,
            currentTime: 2,
            isPlaying: true
        )
        let validDocument = surface.view.document

        // A same-track refresh with an invalid payload keeps the valid surface.
        surface.applyTrack(
            trackID: validID,
            ttml: "not TTML",
            currentTime: 3,
            isPlaying: true
        )

        XCTAssertEqual(surface.view.document, validDocument)
        XCTAssertEqual(surface.lastTrackID, validID)
        XCTAssertEqual(surface.lastTTML, mainTTML)
        XCTAssertNotNil(surface.lastError)
        XCTAssertEqual(surface.currentTime, 3)
    }

    @MainActor
    func testConfigurationIsInstalledBeforeLazySurfaceCreation() throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        let json = """
        {
          "timeOffsetMs": 275,
          "seekTimeOffsetMs": 425,
          "alignPosition": 0.72,
          "alignOffset": 18,
          "alignAnchor": "bottom",
          "springDuration": 0.50,
          "springBounce": 0.75,
          "enableSpring": true
        }
        """
        manager.applyConfigurationJSON(json, for: .fullscreen)
        XCTAssertNil(manager.existingSurface(for: .fullscreen))

        manager.activate(role: .fullscreen)
        let configuration = try XCTUnwrap(
            manager.existingSurface(for: .fullscreen)?.view.configuration
        )
        XCTAssertEqual(configuration.behavior.timing.trackOffset, 0.275, accuracy: 0.0001)
        XCTAssertEqual(configuration.behavior.timing.seekOffset, 0.425, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(configuration.layout.focusPosition), 0.72, accuracy: 0.0001)
        XCTAssertEqual(configuration.layout.focusOffset, 18, accuracy: 0.0001)
        XCTAssertEqual(configuration.layout.focusAnchor, .bottom)
        XCTAssertEqual(configuration.layout.interludeDotScale, 1.45, accuracy: 0.0001)
        XCTAssertEqual(
            configuration.performance.renderScale,
            AppSettings.shared.lyricsRenderQualityScale,
            accuracy: 0.0001
        )
        XCTAssertEqual(configuration.motion.springDuration, 0.50, accuracy: 0.0001)
        XCTAssertEqual(configuration.motion.springBounce, 0.75, accuracy: 0.0001)
        XCTAssertNil(configuration.motion.customPositionSpring)
        XCTAssertTrue(configuration.motion.dynamicSpringDuration)
        XCTAssertTrue(configuration.motion.focusesInterludeSlot)
        XCTAssertEqual(configuration.layout.lineWrapping, .balanced)
    }

    @MainActor
    func testLyricsRenderQualityMapsToExpectedNativeResolutionScale() {
        XCTAssertEqual(AppSettings.LyricsRenderQuality.low.renderScale, 0.5, accuracy: 0.0001)
        XCTAssertEqual(AppSettings.LyricsRenderQuality.medium.renderScale, 0.75, accuracy: 0.0001)
        XCTAssertEqual(AppSettings.LyricsRenderQuality.high.renderScale, 1.0, accuracy: 0.0001)
    }

    @MainActor
    func testSettingsDefaultsAndJSONInstallTheSameConcreteSpring() throws {
        let fromSettings = try XCTUnwrap(
            NativeLyricsSurfaceManager.springParameters(
                from: LyricSpringUserSettings(
                    enabled: true,
                    duration: AppSettings.defaultLyricSpringDuration,
                    bounce: AppSettings.defaultLyricSpringBounce
                )
            )
        )
        let fromJSONConfig = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                "{\"springDuration\":0.50,\"springBounce\":0.75,\"enableSpring\":true,\"dynamicSpringDuration\":true}",
                role: .fullscreen
            )
        )
        let fromJSON = SpringParameters.position(
            duration: fromJSONConfig.motion.springDuration,
            bounce: fromJSONConfig.motion.springBounce
        )

        XCTAssertNil(fromJSONConfig.motion.customPositionSpring)
        XCTAssertTrue(fromJSONConfig.motion.dynamicSpringDuration)
        XCTAssertEqual(fromSettings, fromJSON)
        XCTAssertLessThan(
            fromSettings.damping,
            2 * sqrt(fromSettings.mass * fromSettings.stiffness)
        )
    }

    @MainActor
    func testPreviousNativeSpringDefaultsAreNotTreatedAsCurrentDefault() throws {
        let configuration = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                "{\"springDuration\":0.65,\"springBounce\":0.25}",
                role: .fullscreen
            )
        )

        XCTAssertNil(configuration.motion.customPositionSpring)
        XCTAssertEqual(configuration.motion.springDuration, 0.65, accuracy: 0.0001)
        XCTAssertEqual(configuration.motion.springBounce, 0.25, accuracy: 0.0001)
    }

    @MainActor
    func testLineWrappingDefaultsByRoleAndAllowsJSONOverride() throws {
        XCTAssertEqual(NativeLyricsConfigurationMapper.base(role: .main).layout.lineWrapping, .automatic)
        XCTAssertEqual(NativeLyricsConfigurationMapper.base(role: .fullscreen).layout.lineWrapping, .balanced)
        XCTAssertEqual(NativeLyricsConfigurationMapper.base(role: .batchPreview).layout.lineWrapping, .automatic)

        let overridden = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                "{\"lineWrapping\":\"natural\"}",
                role: .fullscreen
            )
        )
        XCTAssertEqual(overridden.layout.lineWrapping, .natural)
    }

    @MainActor
    func testFullscreenDiscreteHighlightConfigurationReachesNativeSurface() throws {
        let configuration = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                "{\"wordHighlightMode\":\"discrete\"}",
                role: .fullscreen
            )
        )
        XCTAssertEqual(configuration.effects.highlightMode, .discrete)
    }

    @MainActor
    func testNativePointerSuppressionCannotBeReopenedByInsideEvents() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }

        manager.activate(role: .fullscreen)
        let surface = manager.surface(for: .fullscreen)
        surface.setMouseInteractionSuppressed(true)
        surface.setPointerInside(true)

        XCTAssertTrue(surface.view.isPointerInteractionSuppressed)
        surface.setMouseInteractionSuppressed(false)
        XCTAssertFalse(surface.view.isPointerInteractionSuppressed)
    }

    @MainActor
    func testGenericFullscreenCoverKeepsBothInkChannelsOnSingleSurface() throws {
        let json = "{\"coverBlurFullscreenGenericMode\":true,\"coverBlurFullscreenGenericProfile\":\"lighter\"}"
        let configuration = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(json, role: .fullscreen)
        )
        XCTAssertTrue(configuration.appearance.compositing.isOpaqueSurface)
        XCTAssertEqual(configuration.appearance.compositing.renderPass, .all)
        XCTAssertEqual(configuration.appearance.compositing.surfaceBlendMode, .plusLighter)

        let highlight = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                #"{"coverBlurFullscreenGenericProfile":"darker","coverBlurRenderLayer":"highlight"}"#,
                role: .fullscreen
            )
        )
        XCTAssertEqual(highlight.appearance.compositing.renderPass, .highlight)
        XCTAssertEqual(highlight.appearance.compositing.surfaceBlendMode, .plusDarker)
    }

    @MainActor
    func testLineTimingColorsReachNativePaletteForFullscreenAndCoverBlur() throws {
        let json = """
        {
          "fullscreenInactiveColor": "rgb(20, 30, 40)",
          "fullscreenSubColor": "rgb(50, 60, 70)",
          "fullscreenLineTimingInactiveColor": "rgb(80, 90, 100)",
          "fullscreenLineTimingSubInactiveColor": "rgb(110, 120, 130)",
          "coverBlurLineTimingInactiveColor": "rgb(140, 150, 160)",
          "coverBlurLineTimingSubInactiveColor": "rgb(170, 180, 190)"
        }
        """
        let fullscreen = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(json, role: .fullscreen)
        )
        XCTAssertEqual(try XCTUnwrap(fullscreen.appearance.palette?.lineTimingInactive?.red), 80.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(fullscreen.appearance.palette?.lineTimingSecondary?.blue), 130.0 / 255.0, accuracy: 0.0001)

        let cover = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(
                "{\"coverBlurFullscreenGenericMode\":true," +
                "\"coverBlurLineTimingInactiveColor\":\"rgb(140, 150, 160)\",\"coverBlurLineTimingSubInactiveColor\":\"rgb(170, 180, 190)\"}",
                role: .fullscreen
            )
        )
        XCTAssertEqual(try XCTUnwrap(cover.appearance.palette?.lineTimingInactive?.red), 140.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(cover.appearance.palette?.lineTimingSecondary?.green), 180.0 / 255.0, accuracy: 0.0001)
    }

    @MainActor
    func testGlobalThemeRefreshReplaysGuardedFullscreenPaletteAndConfig() throws {
        let native = NativeLyricsSurfaceManager.shared
        let surfaces = LyricsSurfaceManager.shared
        surfaces.shutdownAll()
        defer { surfaces.shutdownAll() }

        let trackID = UUID()
        let base = ThemePalette(
            scheme: .dark,
            background: "#000000",
            text: "#ffffff",
            activeLine: "#ffffff",
            inactiveLine: "#555555"
        )
        let override = ThemePalette(
            scheme: .dark,
            background: "#111111",
            text: "#fefefe",
            activeLine: "#f2c078",
            inactiveLine: "#6a402d"
        )
        surfaces.updatePlaybackSnapshot(
            trackID: trackID,
            lyricsTTML: "",
            currentTime: 0,
            isPlaying: false
        )
        surfaces.updateThemeOverrideSnapshot(
            override,
            for: .fullscreen,
            trackID: trackID,
            trackGuarded: true
        )
        surfaces.updateSurfaceConfigSnapshot(
            "{\"fullscreenLineTimingInactiveColor\":\"rgb(80, 90, 100)\"}",
            for: .fullscreen,
            trackID: trackID,
            trackGuarded: true
        )

        let revision = native.documentPublication.revision
        surfaces.applyTheme(base)
        XCTAssertEqual(native.documentPublication.revision, revision + 1)

        let configuration = try XCTUnwrap(native.configuration(for: .fullscreen))
        XCTAssertEqual(try XCTUnwrap(configuration.appearance.palette?.mainActive.red), 242.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(configuration.appearance.palette?.mainInactive.blue), 45.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(configuration.appearance.palette?.lineTimingInactive?.red), 80.0 / 255.0, accuracy: 0.0001)

        // An unchanged final skin configuration must not publish the
        // intermediate global palette or override-only palette.
        surfaces.applyTheme(base)
        XCTAssertEqual(native.documentPublication.revision, revision + 1)

        // An inactive surface must also lose the old track's override before
        // it can be reactivated for a different playback source or track.
        surfaces.deactivate(role: .fullscreen)
        surfaces.updatePlaybackSnapshot(
            trackID: UUID(), lyricsTTML: "", currentTime: 0, isPlaying: false
        )
        surfaces.applyTheme(base)
        let nextTrack = try XCTUnwrap(native.configuration(for: .fullscreen))
        XCTAssertEqual(nextTrack.appearance.palette, NativeLyricsConfigurationMapper.paletteForWindow(base))
    }

    @MainActor
    func testClearedFullscreenThemeDoesNotReplaySavedSkinColors() throws {
        let native = NativeLyricsSurfaceManager.shared
        let surfaces = LyricsSurfaceManager.shared
        surfaces.shutdownAll()
        defer { surfaces.shutdownAll() }
        let palette = ThemePalette(
            scheme: .dark, background: "#000000", text: "#ffffff",
            activeLine: "#ffffff", inactiveLine: "#555555"
        )
        surfaces.updateThemeOverrideSnapshot(palette, for: .fullscreen)
        surfaces.updateSurfaceConfigSnapshot(
            "{\"fontSize\":42,\"fullscreenActiveColor\":\"rgb(80, 90, 100)\"}",
            for: .fullscreen
        )
        surfaces.applyTheme(palette)
        surfaces.updateThemeOverrideSnapshot(nil, for: .fullscreen)
        surfaces.applyTheme(palette)
        let configuration = try XCTUnwrap(native.configuration(for: .fullscreen))
        XCTAssertEqual(configuration.appearance.palette, NativeLyricsConfigurationMapper.paletteForWindow(palette))
        XCTAssertEqual(try XCTUnwrap(configuration.typography.fontSize), 42)
    }

    @MainActor
    func testSurfaceCreatedAfterThemeRefreshInheritsLatestBasePalette() {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }
        let palette = ThemePalette(
            scheme: .dark, background: "#000000", text: "#ffffff",
            activeLine: "#f2c078", inactiveLine: "#6a402d"
        )
        native.applyTheme(palette)
        let surface = native.surface(for: .fullscreen)
        native.activate(role: .fullscreen)
        XCTAssertEqual(surface.view.configuration.appearance.palette, NativeLyricsConfigurationMapper.paletteForWindow(palette))
    }

    @MainActor
    func testGlobalThemeRefreshDoesNotRestoreStaleMainTextColor() throws {
        let native = NativeLyricsSurfaceManager.shared
        let surfaces = LyricsSurfaceManager.shared
        native.shutdownAll()
        defer {
            native.shutdownAll()
            surfaces.updateSurfaceConfigSnapshot("{}", for: .main)
        }

        // The main-panel snapshot contains the previous light-mode textColor,
        // while ThemeStore has just published the confirmed artwork palette.
        surfaces.updateSurfaceConfigSnapshot(
            "{\"textColor\":\"rgba(0,0,0,0.9)\"}",
            for: .main
        )
        let palette = ThemePalette(
            scheme: .dark,
            background: "#111111",
            text: "#f2c078",
            activeLine: "#f2c078",
            inactiveLine: "#6a402d"
        )

        surfaces.applyTheme(palette)

        let configuration = try XCTUnwrap(native.configuration(for: .main))
        XCTAssertEqual(try XCTUnwrap(configuration.appearance.palette?.mainActive.red), 242.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(configuration.appearance.palette?.mainActive.green), 192.0 / 255.0, accuracy: 0.0001)
    }

    @MainActor
    func testGlyphCacheBudgetIsStrictlyClampedToRoleBudget() throws {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }

        var largeConfig = LyricsConfiguration()
        largeConfig.performance.cacheBudgetBytes = 64 * 1024 * 1024
        native.applyConfiguration(largeConfig, for: .main)

        let resolved = try XCTUnwrap(native.configuration(for: .main))
        XCTAssertLessThanOrEqual(resolved.performance.cacheBudgetBytes, LyricsSurfaceRole.main.glyphCacheBudgetBytes)
        XCTAssertEqual(resolved.performance.cacheBudgetBytes, 3 * 1024 * 1024)

        let jsonMapped = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(
            "{\"cacheBudgetBytes\": 104857600}",
            role: .fullscreen
        ))
        XCTAssertLessThanOrEqual(jsonMapped.performance.cacheBudgetBytes, LyricsSurfaceRole.fullscreen.glyphCacheBudgetBytes)
        XCTAssertEqual(jsonMapped.performance.cacheBudgetBytes, 6 * 1024 * 1024)
    }

    @MainActor
    func testPurgeInactiveRenderingResourcesOnlyReleasesInactiveSurfaces() throws {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }

        native.activate(role: .main)
        let mainSurface = native.surface(for: .main)
        mainSurface.view.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
        mainSurface.applyTrack(trackID: UUID(), ttml: mainTTML, currentTime: 2, isPlaying: true)

        let standaloneSurface = native.surface(for: .standalone)
        standaloneSurface.view.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
        standaloneSurface.applyTrack(trackID: UUID(), ttml: previewTTML, currentTime: 3, isPlaying: false)

        XCTAssertNotNil(mainSurface.view.document)
        XCTAssertNotNil(standaloneSurface.view.document)

        native.purgeInactiveRenderingResources()

        XCTAssertNotNil(mainSurface.view.document)
        XCTAssertFalse(standaloneSurface.isRenderingActive)
    }

    @MainActor
    func testInvalidTTMLDoesNotDestroyExistingRenderedDocument() throws {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }

        native.activate(role: .main)
        let surface = native.surface(for: .main)
        surface.view.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
        let validID = UUID()
        surface.applyTrack(trackID: validID, ttml: mainTTML, currentTime: 2, isPlaying: true)

        let originalDoc = surface.view.document
        XCTAssertNotNil(originalDoc)

        // A same-track refresh with an invalid payload keeps the valid surface.
        surface.applyTrack(trackID: validID, ttml: "<<bad-ttml>>", currentTime: 2.5, isPlaying: true)

        XCTAssertEqual(surface.view.document, originalDoc)
        XCTAssertEqual(surface.lastTrackID, validID)
        XCTAssertEqual(surface.lastTTML, mainTTML)
        XCTAssertNotNil(surface.lastError)
    }

    /// Kit 1.0 renders into a single Metal surface, not one CALayer per row.
    /// Require a *new* paused frame after release, not a stale lastFrame.
    @MainActor
    func testReassertRenderingRebuildsReleasedMetalSceneInPlace() throws {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }
        native.activate(role: .fullscreen)
        let surface = native.surface(for: .fullscreen)
        surface.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        surface.view.layoutSubtreeIfNeeded()
        surface.applyTrack(trackID: UUID(), ttml: mainTTML, currentTime: 2, isPlaying: false)
        XCTAssertFalse(try XCTUnwrap(surface.view.lastFrame).groups.isEmpty)

        surface.releaseRenderingResources()
        XCTAssertFalse(surface.view.isDisplayUpdateRunning)
        XCTAssertNotNil(surface.view.document)
        var rebuilt: LyricsFrame?
        surface.view.onFrame = { rebuilt = $0 }
        surface.reassertRendering()
        let frame = try XCTUnwrap(rebuilt)
        XCTAssertEqual(frame.timeline.time, 2, accuracy: 0.001)
        XCTAssertTrue(frame.groups.contains { $0.index == 0 && $0.height > 0 })
        XCTAssertTrue(surface.isRenderingActive)
    }

    /// The mask shows part of a taller surface. The canvas covers that part whether the bottom
    /// controls are up or not, and the next host of the same view starts from its own rect.
    @MainActor
    func testFullscreenCanvasCoversTheMaskInBothStates() throws {
        let layout = FullscreenNativeLyricsLayoutSnapshot(
            scale: 1.3, screenWidth: 1920, usesCoverBlurBackdrop: false, isShowingRightPanel: false)
        let lift: CGFloat = 32, crop: CGFloat = 38, reserve: CGFloat = 72
        let rect = layout.visibleCanvasRect(topLift: lift, topCrop: crop)
        for controlsVisible in [true, false] {
            let visible = layout.visibleFrame.height - (controlsVisible ? reserve : 0) * layout.scale
            let maskBottom = layout.maskOffset(controlsVisible: controlsVisible, topCrop: crop) + visible - crop * layout.scale
            XCTAssertGreaterThanOrEqual(rect.maxY + 0.001, maskBottom + lift * layout.scale)
        }
        XCTAssertEqual(rect.width, layout.surfaceWidth)
        XCTAssertLessThan(rect.height, layout.visibleFrame.height + (58 + 420) * layout.scale)

        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        defer { native.shutdownAll() }
        let view = native.surface(for: .fullscreen).view
        XCTAssertTrue(view.prefersCompactDrawable)
        let first = NativeLyricsHostContainer(), second = NativeLyricsHostContainer()
        first.mount(view, visibleCanvasRect: rect)
        XCTAssertEqual(view.visibleCanvasRect, rect)
        second.mount(view)
        XCTAssertNil(view.visibleCanvasRect)
    }

    @MainActor
    func testFullscreenTranslationRestoresAfterTogglingBackOn() throws {
        let native = NativeLyricsSurfaceManager.shared
        native.shutdownAll()
        let settings = AppSettings.shared
        let originalTranslation = settings.lyricsShowTranslation
        let originalRomanization = settings.lyricsShowRomanization
        defer {
            settings.lyricsShowTranslation = originalTranslation
            settings.lyricsShowRomanization = originalRomanization
            native.shutdownAll()
        }

        // First fullscreen config arrives while translation & romanization are off
        settings.lyricsShowTranslation = false
        settings.lyricsShowRomanization = false
        native.applyConfigurationJSON(#"{"fontSize": 52}"#, for: .fullscreen)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsTranslation, false)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsRomanization, false)

        // Turning them back on must restore fullscreen visibility instead of staying stuck false
        settings.lyricsShowTranslation = true
        settings.lyricsShowRomanization = true
        native.reapplyLineVisibility()
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsTranslation, true)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsRomanization, true)

        // Subsequent fullscreen JSON updates without explicit showTranslation must stay true
        native.applyConfigurationJSON(#"{"fontSize": 56}"#, for: .fullscreen)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsTranslation, true)

        // A skin override can still explicitly hide translations on its own
        let owner = UUID()
        native.setSceneConfigurationOverride(#"{"showTranslation": false}"#, for: .fullscreen, owner: owner)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsTranslation, false)
        native.clearSceneConfigurationOverride(for: .fullscreen, owner: owner)
        XCTAssertEqual(native.configuration(for: .fullscreen)?.content.showsTranslation, true)
    }

    @MainActor
    func testWindowTypographyAdvanceAndSpringSurvivePaletteRefresh() throws {
        let settings = AppSettings.shared
        let surfaces = LyricsSurfaceManager.shared
        let native = NativeLyricsSurfaceManager.shared
        let oldScheme = ThemeStore.shared.colorScheme
        let oldAdvance = settings.lyricsGlobalAdvanceMs
        let oldSpring = settings.lyricsSpringEnabled
        surfaces.shutdownAll()
        defer {
            ThemeStore.shared.colorScheme = oldScheme
            settings.lyricsGlobalAdvanceMs = oldAdvance
            settings.lyricsSpringEnabled = oldSpring
            surfaces.shutdownAll()
        }
        settings.lyricsSpringEnabled = false
        settings.lyricsGlobalAdvanceMs = 4900
        let lyrics = LyricsViewModel(settings: settings)
        lyrics.setPlaybackSourceProvider { .appleMusic }
        for scheme in [ColorScheme.light, .dark] {
            ThemeStore.shared.colorScheme = scheme
            lyrics.refreshConfigFromSettings()
            let palette = ThemePalette(scheme: scheme, background: "#304050", text: "#ffffff",
                                       activeLine: "#eecc99", inactiveLine: "#aabbcc")
            surfaces.applyTheme(palette)
            let config = try XCTUnwrap(native.configuration(for: .main))
            XCTAssertEqual(config.typography.fontFamily, settings.lyricsFontNameEn)
            XCTAssertEqual(config.typography.cjkFontFamily, settings.lyricsFontNameZh)
            XCTAssertEqual(config.typography.secondaryFontFamily, settings.lyricsTranslationFontName)
            let weight = scheme == .dark ? settings.lyricsFontWeightDark : settings.lyricsFontWeightLight
            let subWeight = scheme == .dark
                ? settings.lyricsTranslationFontWeightDark : settings.lyricsTranslationFontWeightLight
            XCTAssertEqual(config.typography.fontWeight?.resolvedCSSWeight, Double(weight))
            XCTAssertEqual(config.typography.secondaryFontWeight?.resolvedCSSWeight, Double(subWeight))
            XCTAssertEqual(config.layout.focusPosition, 0.27)
            XCTAssertEqual(config.layout.focusAnchor, .center)
            XCTAssertEqual(config.layout.focusOffset, 0)
            XCTAssertFalse(config.appearance.compositing.isOpaqueSurface)
            XCTAssertEqual(config.appearance.palette, NativeLyricsConfigurationMapper.paletteForWindow(palette))
            XCTAssertFalse(config.motion.isSpringEnabled)
            XCTAssertEqual(config.behavior.timing.trackOffset, -5, accuracy: 0.0001)
            XCTAssertEqual(config.behavior.timing.seekOffset, 0, accuracy: 0.0001)
        }
    }

    /// SF Pro reports a `wght` variation axis on macOS, but CoreText's
    /// variation copy leaves the Regular face in place. Fullscreen settings
    /// must therefore hand MelismaKit the semantic weight so its resolver
    /// selects the concrete family member (SFPro-Semibold) instead of
    /// silently dropping the setting. The scaled size and the script-specific
    /// families travel in the same JSON payload.
    @MainActor
    func testFullscreenSFProTypographyKeepsScaledSizeAndSemanticWeight() throws {
        let typography = FullscreenLyricsTypography(
            mainFontNameZh: "PingFang SC",
            mainFontNameEn: "SF Pro",
            translationFontName: "PingFang SC",
            mainFontWeight: 600,
            translationFontWeight: 500,
            mainFontSize: 46,
            translationFontSize: 25
        )
        let scale = 1.17
        let payload: [String: Any] = [
            "fontSize": typography.mainFontSize * scale,
            "fontWeight": typography.mainFontWeight,
            "fontFamilyMain": LyricsFontResolver.cssMainFontFamily(
                english: typography.mainFontNameEn,
                chinese: typography.mainFontNameZh
            ),
            "fontFamilyLatin": typography.mainFontNameEn,
            "fontFamilyCJK": typography.mainFontNameZh,
            "fontFamilyTranslation": LyricsFontResolver.cssFontFamily([typography.translationFontName]),
            "translationFontSize": typography.translationFontSize * scale,
            "translationFontWeight": typography.translationFontWeight,
        ]
        let json = try XCTUnwrap(String(
            data: JSONSerialization.data(withJSONObject: payload),
            encoding: .utf8
        ))
        let configuration = try XCTUnwrap(
            NativeLyricsConfigurationMapper.fromJSON(json, role: .fullscreen)
        )
        XCTAssertEqual(configuration.typography.fontFamily, "SF Pro")
        XCTAssertEqual(configuration.typography.cjkFontFamily, "PingFang SC")
        XCTAssertEqual(configuration.typography.secondaryFontFamily, "PingFang SC")
        XCTAssertEqual(configuration.typography.fontWeight, .semibold)
        XCTAssertEqual(configuration.typography.secondaryFontWeight, .medium)
        XCTAssertEqual(
            try XCTUnwrap(configuration.typography.fontSize),
            46 * scale,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(configuration.typography.secondaryFontSize),
            25 * scale,
            accuracy: 0.0001
        )
    }

    @MainActor
    func testStandardLyricWeightsUseSemanticFacesWhileExactCSSWeightsRemainNumeric() throws {
        let semanticSteps: [(Int, LyricsFontWeight)] = [
            (100, .ultraLight), (200, .thin), (300, .light), (400, .regular),
            (500, .medium), (600, .semibold), (700, .bold), (800, .heavy), (900, .black),
        ]
        for (value, expected) in semanticSteps {
            let configuration = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(
                "{\"fontWeight\":\(value),\"translationFontWeight\":\(value)}",
                role: .fullscreen
            ))
            XCTAssertEqual(configuration.typography.fontWeight, expected, "fontWeight \(value)")
            XCTAssertEqual(
                configuration.typography.secondaryFontWeight,
                expected,
                "translationFontWeight \(value)"
            )
            XCTAssertEqual(configuration.typography.fontWeight?.resolvedCSSWeight, Double(value))
        }

        let exact = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(
            #"{"fontWeight":635,"translationFontWeight":370}"#,
            role: .fullscreen
        ))
        XCTAssertEqual(exact.typography.fontWeight, .css(635))
        XCTAssertEqual(exact.typography.secondaryFontWeight, .css(370))
    }

    @MainActor
    func testFullscreenTypographyKeepsEveryConfiguredFamilyAndSize() throws {
        let fontCases: [(english: String, chinese: String, translation: String)] = [
            ("SF Pro", "PingFang SC", "PingFang SC"),
            ("Avenir Next", "Songti SC", "HanziPen SC"),
            ("Inter", "Hiragino Sans GB", "PingFang SC"),
        ]
        for fonts in fontCases {
            for size in [24.0, 46, 65, 72] {
                let payload: [String: Any] = [
                    "fontSize": size,
                    "fontWeight": 600,
                    "fontFamilyMain": LyricsFontResolver.cssMainFontFamily(
                        english: fonts.english,
                        chinese: fonts.chinese
                    ),
                    "fontFamilyLatin": fonts.english,
                    "fontFamilyCJK": fonts.chinese,
                    "fontFamilyTranslation": LyricsFontResolver.cssFontFamily([fonts.translation]),
                    "translationFontSize": size * 0.5,
                    "translationFontWeight": 500,
                ]
                let json = try XCTUnwrap(String(
                    data: JSONSerialization.data(withJSONObject: payload),
                    encoding: .utf8
                ))
                let configuration = try XCTUnwrap(
                    NativeLyricsConfigurationMapper.fromJSON(json, role: .fullscreen)
                )
                XCTAssertEqual(configuration.typography.fontFamily, fonts.english)
                XCTAssertEqual(configuration.typography.cjkFontFamily, fonts.chinese)
                XCTAssertEqual(configuration.typography.secondaryFontFamily, fonts.translation)
                XCTAssertEqual(configuration.typography.fontWeight, .semibold)
                XCTAssertEqual(configuration.typography.secondaryFontWeight, .medium)
                XCTAssertEqual(
                    try XCTUnwrap(configuration.typography.fontSize),
                    size,
                    accuracy: 0.0001
                )
                XCTAssertEqual(
                    try XCTUnwrap(configuration.typography.secondaryFontSize),
                    size * 0.5,
                    accuracy: 0.0001
                )
            }
        }
    }

    @MainActor
    func testWindowLightAndDarkWeightsReachSFProAsSemanticWeights() throws {
        let settings = AppSettings.shared
        let oldScheme = ThemeStore.shared.colorScheme
        let oldEnglish = settings.lyricsFontNameEn
        let oldLight = settings.lyricsFontWeightLight
        let oldDark = settings.lyricsFontWeightDark
        defer {
            ThemeStore.shared.colorScheme = oldScheme
            settings.lyricsFontNameEn = oldEnglish
            settings.lyricsFontWeightLight = oldLight
            settings.lyricsFontWeightDark = oldDark
        }
        settings.lyricsFontNameEn = "SF Pro"
        settings.lyricsFontWeightLight = 600
        settings.lyricsFontWeightDark = 100
        for (scheme, expected) in [
            (ColorScheme.light, LyricsFontWeight.semibold),
            (.dark, .ultraLight),
        ] {
            ThemeStore.shared.colorScheme = scheme
            let configuration = NativeLyricsConfigurationMapper.makeWindowConfiguration(
                settings: settings,
                palette: nil,
                playbackSource: .local,
                currentTrack: nil
            )
            XCTAssertEqual(configuration.typography.fontFamily, "SF Pro")
            XCTAssertEqual(configuration.typography.fontWeight, expected)
        }
    }

    @MainActor
    func testFullscreenSkinOverrideKeepsUserTypographyAndTracksSettingChanges() throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }
        let owner = UUID()
        func typographyJSON(family: String, size: Double, weight: Int) throws -> String {
            let payload: [String: Any] = [
                "fontFamilyMain": LyricsFontResolver.cssMainFontFamily(
                    english: family,
                    chinese: "PingFang SC"
                ),
                "fontFamilyLatin": family,
                "fontFamilyCJK": "PingFang SC",
                "fontSize": size,
                "fontWeight": weight,
                "translationFontWeight": weight,
            ]
            return try XCTUnwrap(String(
                data: JSONSerialization.data(withJSONObject: payload),
                encoding: .utf8
            ))
        }

        manager.applyConfigurationJSON(
            try typographyJSON(family: "SF Pro", size: 53.82, weight: 600),
            for: .fullscreen
        )
        manager.setSceneConfigurationOverride(
            ##"{"userSettings":["font"],"hierarchy":"opacity","activeColor":"#FFFFFF","inactiveLevel":0.28}"##,
            for: .fullscreen,
            owner: owner
        )

        var configuration = try XCTUnwrap(manager.configuration(for: .fullscreen))
        XCTAssertEqual(configuration.typography.fontFamily, "SF Pro")
        XCTAssertEqual(configuration.typography.fontWeight, .semibold)
        XCTAssertEqual(
            try XCTUnwrap(configuration.typography.fontSize),
            53.82,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(configuration.appearance.palette?.mainInactive.alpha),
            0.28,
            accuracy: 0.001
        )

        // A live fullscreen typography change resolves through the active skin
        // override instead of being replaced by its old snapshot.
        manager.applyConfigurationJSON(
            try typographyJSON(family: "Avenir Next", size: 60, weight: 700),
            for: .fullscreen
        )
        configuration = try XCTUnwrap(manager.configuration(for: .fullscreen))
        XCTAssertEqual(configuration.typography.fontFamily, "Avenir Next")
        XCTAssertEqual(configuration.typography.fontWeight, .bold)
        XCTAssertEqual(try XCTUnwrap(configuration.typography.fontSize), 60, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(configuration.appearance.palette?.mainInactive.alpha),
            0.28,
            accuracy: 0.001
        )

        manager.clearSceneConfigurationOverride(for: .fullscreen, owner: owner)
        let restored = try XCTUnwrap(manager.configuration(for: .fullscreen))
        XCTAssertEqual(restored.typography.fontFamily, "Avenir Next")
        XCTAssertEqual(restored.typography.fontWeight, .bold)
        XCTAssertEqual(try XCTUnwrap(restored.typography.fontSize), 60, accuracy: 0.0001)
        XCTAssertNil(restored.appearance.palette)
    }

    @MainActor
    func testV2SkinMapsAllConfigurationGroupsAndRestoresLineTiming() throws {
        let json = """
        {
          "fontFamilyMain": "Inter, PingFang SC, -apple-system, Helvetica Neue, sans-serif",
          "fontFamilyLatin": "Avenir", "fontFamilyTranslation":"HanziPen SC",
          "fontWeight": 635, "translationFontWeight": 370,
          "alignAnchor":"top","alignPosition":0.18,"alignOffset":0,
          "blendOpacity":0.73, "mixBlendMode":"normal", "coverBlurFullscreenGenericMode":true,
          "fullscreenActiveColor":{"srgb":"#ffffff","displayP3":"color(display-p3 0.91 0.45 0.27 / 0.8)"},
          "showRuby":false, "obscenity":"partial", "highlight":"line",
          "enableBlur":true,"motion":{"blurRadius":1.7,"maximumBlurRadius":3.8,"clickStagger":0.09},
          "timeOffsetMs":-150,"seekTimeOffsetMs":200,"renderScale":0.75
        }
        """
        var config = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(json, role: .fullscreen))
        XCTAssertEqual(config.typography.fontFamily, "Avenir")
        XCTAssertEqual(config.typography.cjkFontFamily, "PingFang SC")
        XCTAssertEqual(config.typography.secondaryFontFamily, "HanziPen SC")
        XCTAssertEqual(config.typography.fontWeight, .css(635))
        XCTAssertEqual(config.typography.secondaryFontWeight, .css(370))
        XCTAssertEqual(config.layout.focusAnchor, .top)
        XCTAssertEqual(config.layout.focusPosition, 0.18)
        XCTAssertEqual(config.appearance.contentOpacity, 0.73)
        XCTAssertEqual(config.appearance.inactiveRowOpacity, 1)
        XCTAssertTrue(config.appearance.compositing.isOpaqueSurface)
        XCTAssertEqual(config.appearance.compositing.surfaceBlendMode, .normal)
        XCTAssertEqual(config.appearance.palette?.mainActive, LyricsColor(0.91, 0.45, 0.27, alpha: 0.8, displayP3: true))
        XCTAssertEqual(config.motion.clickStagger, 0.09)
        XCTAssertEqual(config.effects.blurRadius, 1.7)
        XCTAssertEqual(config.effects.maxBlurRadius, 3.8)
        XCTAssertEqual(config.effects.topEdgeFadeFraction, 0)
        XCTAssertEqual(config.effects.bottomEdgeFadeFraction, 0)
        XCTAssertTrue(config.effects.forcesLineTiming)
        XCTAssertFalse(config.content.showsRuby)
        XCTAssertEqual(config.content.obscenityFilter, .partial)
        XCTAssertFalse(config.behavior.outro.autoHide)
        XCTAssertEqual(config.behavior.timing.trackOffset, -0.15, accuracy: 0.0001)
        XCTAssertEqual(config.behavior.timing.seekOffset, 0.2, accuracy: 0.0001)
        XCTAssertEqual(config.performance.renderScale, 0.75)
        NativeLyricsConfigurationMapper.apply(["highlight": "discrete"], to: &config, role: .fullscreen)
        XCTAssertFalse(config.effects.forcesLineTiming)
        XCTAssertEqual(config.effects.highlightMode, .discrete)

        var window = NativeLyricsConfigurationMapper.base(role: .main)
        NativeLyricsConfigurationMapper.apply(["topFadeRange": 0.2], to: &window, role: .main)
        XCTAssertEqual(window.effects.topEdgeFadeFraction, 0)
        XCTAssertGreaterThan(window.effects.bottomEdgeFadeFraction, 0)
    }

    @MainActor
    func testUniformLegacyBlendUsesHostAndMixedChannelsKeepExplicitFallback() throws {
        let uniform = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(
            #"{"channelBlend":{"inactive":"plus-lighter","current":"plusLighter","highlight":"plus-lighter"}}"#,
            role: .fullscreen
        ))
        XCTAssertEqual(uniform.appearance.compositing.surfaceBlendMode, .plusLighter)
        let mixed = try XCTUnwrap(NativeLyricsConfigurationMapper.fromJSON(
            #"{"inactiveBlendMode":"normal","highlightBlendMode":"plusLighter","mixBlendMode":"screen"}"#,
            role: .fullscreen
        ))
        XCTAssertEqual(mixed.appearance.compositing.channelBlend.highlight, .plusLighter)
        XCTAssertEqual(mixed.appearance.compositing.surfaceBlendMode, .screen)
    }

    @MainActor
    func testMenuChangesOnePreferenceWithoutLeakingASkinMaskOrPublishingTwice() throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        let settings = AppSettings.shared
        let translation = settings.lyricsShowTranslation
        let romanization = settings.lyricsShowRomanization
        defer {
            manager.shutdownAll()
            settings.lyricsShowTranslation = translation
            settings.lyricsShowRomanization = romanization
        }
        settings.lyricsShowTranslation = true
        settings.lyricsShowRomanization = true
        let id = UUID()
        let text = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
        <body><div><p begin="1s" end="5s">星<span ttm:role="x-translation">Star</span>
        <span ttm:role="x-roman">hoshi</span></p></div></body></tt>
        """
        manager.updatePlaybackSnapshot(trackID: UUID(), lyricsTTML: text, currentTime: 2, isPlaying: false)
        manager.activate(role: .main)
        manager.activate(role: .fullscreen)
        manager.setSceneConfigurationOverride(#"{"showTranslation":false}"#, for: .fullscreen, owner: id)
        let view = manager.surface(for: .fullscreen).view
        XCTAssertFalse(view.showsRowVisibilityMenuItems)
        let menu = try XCTUnwrap(view.contextMenuProvider)
        let items = menu(LyricsMenuContext())
        XCTAssertEqual(items.count, 1, "The skin masks translation, so only pronunciation may be toggled")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.state, .on)
        let revision = manager.documentPublication.revision
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
        XCTAssertTrue(settings.lyricsShowTranslation)
        XCTAssertFalse(settings.lyricsShowRomanization)
        XCTAssertFalse(view.configuration.content.showsTranslation)
        XCTAssertFalse(view.configuration.content.showsRomanization)
        XCTAssertTrue(manager.surface(for: .main).view.configuration.content.showsTranslation)
        XCTAssertFalse(manager.surface(for: .main).view.configuration.content.showsRomanization)
        XCTAssertEqual(manager.documentPublication.revision, revision + 1)
        settings.lyricsShowRomanization = false
        XCTAssertEqual(manager.documentPublication.revision, revision + 1)
        manager.clearSceneConfigurationOverride(for: .fullscreen, owner: id)
        XCTAssertTrue(view.configuration.content.showsTranslation)
        XCTAssertEqual(menu(LyricsMenuContext()).count, 2)
    }

    @MainActor
    func testSelfDrawnSkinDecodesEditsWithoutCreatingOrReusingAStaleRenderer() async throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }
        let id = UUID()
        @MainActor func install(_ text: String) {
            manager.updatePlaybackSnapshot(trackID: id, lyricsTTML: text, currentTime: 1, isPlaying: false)
        }
        install(mainTTML)
        let first = await manager.documentForConsumers()
        XCTAssertEqual(first?.groups.first?.main.text, "Main")
        XCTAssertEqual(manager.cachedDocument(matching: mainTTML), first)
        install("<tt><body>")
        let rejected = await manager.documentForConsumers()
        XCTAssertNil(rejected)
        install(previewTTML)
        let cancelled = Task { @MainActor in await manager.documentForConsumers() }
        cancelled.cancel()
        let ignored = await cancelled.value
        XCTAssertNil(ignored, "A cancelled SwiftUI task cannot poison the cache")
        let edited = await manager.documentForConsumers()
        XCTAssertEqual(edited?.groups.first?.main.text, "Preview")
        XCTAssertNil(manager.existingSurface(for: .main))
        XCTAssertNil(manager.existingSurface(for: .fullscreen))
    }

    @MainActor
    func testDurationFollowsTrackIdentityAndSurvivesPausedReactivation() {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }
        let id = UUID()
        manager.updatePlaybackSnapshot(trackID: id, lyricsTTML: mainTTML, currentTime: 2,
                                       isPlaying: false, mediaDuration: 25)
        manager.activate(role: .main)
        let view = manager.surface(for: .main).view
        XCTAssertEqual(view.mediaDuration, 25)
        let revision = manager.documentPublication.revision
        manager.updateMediaDuration(30, for: UUID())
        manager.updateMediaDuration(.nan, for: id)
        manager.updateMediaDuration(25, for: id)
        XCTAssertEqual(manager.documentPublication.revision, revision)
        manager.updateMediaDuration(30, for: id)
        XCTAssertEqual(view.mediaDuration, 30)
        XCTAssertEqual(manager.currentPlaybackTime, 2)
        XCTAssertEqual(manager.documentPublication.revision, revision + 1)
        manager.deactivate(role: .main)
        manager.updatePlaybackSnapshot(trackID: id, lyricsTTML: mainTTML, currentTime: 2.025,
                                       isPlaying: false, mediaDuration: 35)
        manager.activate(role: .main)
        XCTAssertEqual(view.mediaDuration, 35)
        XCTAssertEqual(manager.surface(for: .main).currentTime, 2.025, accuracy: 0.0001)
        manager.updatePlaybackSnapshot(trackID: UUID(), lyricsTTML: previewTTML, currentTime: 1, isPlaying: false)
        XCTAssertNil(manager.currentMediaDuration)
        XCTAssertNotEqual(view.mediaDuration, 35)
        manager.deactivate(role: .main)
        manager.updatePlaybackTime(1.5, force: true, playing: true)
        manager.activate(role: .main)
        XCTAssertTrue(manager.surface(for: .main).isPlaying)
    }

    @MainActor
    func testSceneOverrideDoesNotBecomePendingArtworkBasePalette() throws {
        let manager = NativeLyricsSurfaceManager.shared
        manager.shutdownAll()
        defer { manager.shutdownAll() }
        let owner = UUID()
        let palette = ThemePalette(scheme: .dark, background: "#112233", text: "#ffffff",
                                   activeLine: "#eeddcc", inactiveLine: "#888888")
        manager.applyPalette(palette, for: .main)
        let base = try XCTUnwrap(manager.basePalette(for: .main))
        manager.setSceneConfigurationOverride(##"{"activeColor":"#ff0000"}"##, for: .main, owner: owner)
        XCTAssertNotEqual(manager.configuration(for: .main)?.appearance.palette, base)
        XCTAssertEqual(manager.basePalette(for: .main), base)
        manager.clearSceneConfigurationOverride(for: .main, owner: owner)
        XCTAssertEqual(manager.configuration(for: .main)?.appearance.palette, base)
    }

    @MainActor
    func testTypedFullscreenPaletteOverridePreservesSameTrackSettingEditsOnThemeCallback() throws {
        let native = NativeLyricsSurfaceManager.shared
        let surfaces = LyricsSurfaceManager.shared
        surfaces.shutdownAll()
        defer { surfaces.shutdownAll() }

        let trackA = UUID()
        let trackB = UUID()
        let globalBase = ThemePalette(
            scheme: .dark,
            background: "#101010",
            text: "#ffffff",
            activeLine: "#ffffff",
            inactiveLine: "#666666"
        )
        let customPalette = LyricsPalette(
            mainActive: LyricsColor(0.95, 0.80, 0.55, alpha: 1.0, displayP3: true),
            mainInactive: LyricsColor(0.45, 0.35, 0.30, alpha: 0.4, displayP3: true),
            lineTimingInactive: LyricsColor(0.32, 0.36, 0.40, alpha: 0.5, displayP3: true),
            secondary: LyricsColor(0.45, 0.35, 0.30, alpha: 0.4, displayP3: true),
            lineTimingSecondary: LyricsColor(0.32, 0.36, 0.40, alpha: 0.5, displayP3: true)
        )

        surfaces.updatePlaybackSnapshot(
            trackID: trackA,
            lyricsTTML: "",
            currentTime: 0,
            isPlaying: false
        )
        var initial = NativeLyricsConfigurationMapper.base(role: .fullscreen)
        initial.typography.fontSize = 48
        initial.behavior.timing.trackOffset = 0.25
        initial.performance.renderScale = 0.75
        initial.appearance.palette = customPalette
        native.applyConfiguration(initial, for: .fullscreen)
        surfaces.updateLyricsPaletteOverrideSnapshot(
            customPalette,
            for: .fullscreen,
            trackID: trackA,
            trackGuarded: true
        )

        // Same-track edits to font size, timing offset, and render scale must
        // survive a later global theme callback.
        var edited = initial
        edited.typography.fontSize = 62
        edited.behavior.timing.trackOffset = -0.45
        edited.performance.renderScale = 0.9
        native.applyConfiguration(edited, for: .fullscreen)

        surfaces.applyTheme(globalBase)
        let afterTheme = try XCTUnwrap(native.configuration(for: .fullscreen))
        XCTAssertEqual(afterTheme.appearance.palette, customPalette)
        XCTAssertEqual(try XCTUnwrap(afterTheme.typography.fontSize), 62, accuracy: 0.001)
        XCTAssertEqual(afterTheme.behavior.timing.trackOffset, -0.45, accuracy: 0.001)
        XCTAssertEqual(afterTheme.performance.renderScale, 0.9, accuracy: 0.001)

        // Switching tracks (A -> B) invalidates the track-guarded palette slice.
        surfaces.updatePlaybackSnapshot(
            trackID: trackB,
            lyricsTTML: "",
            currentTime: 0,
            isPlaying: false
        )
        surfaces.applyTheme(globalBase)
        let onTrackB = try XCTUnwrap(native.configuration(for: .fullscreen))
        XCTAssertEqual(onTrackB.appearance.palette, NativeLyricsConfigurationMapper.paletteForWindow(globalBase))
    }

    @MainActor
    func testSkinConfigPatchAppliesTypedFieldsAndIsolatesInvalidKeys() throws {
        let hostBase = NativeLyricsConfigurationMapper.base(role: .fullscreen)
        let payload: [String: Any] = [
            "hierarchy": "opacity",
            "activeColor": "#FFFFFF",
            "inactiveLevel": 0.28,
            "translationLevel": 0.28,
            "config": [
                "typography": [
                    "fontWeight": 650,
                    "secondaryFontSize": NSNull(),
                ],
                "appearance": [
                    "inactiveRowOpacity": 0.6,
                    "backdropColor": "#11223380",
                    "compositing": [
                        "isOpaqueSurface": false,
                        "surfaceBlendMode": "plus-lighter",
                    ],
                ],
                "effects": [
                    "blurRadius": true,
                    "unknownFutureField": 123,
                    "inactiveRowScale": 0.92,
                    "glowExposure": 3.5,
                ],
            ],
        ]

        let resolved = NativeLyricsConfigurationMapper.applySkinOverride(
            payload,
            to: hostBase,
            role: .fullscreen,
            reduceMotion: false
        )

        XCTAssertEqual(resolved.typography.fontWeight, .css(650))
        XCTAssertNil(resolved.typography.secondaryFontSize)
        XCTAssertEqual(resolved.appearance.inactiveRowOpacity, 0.6, accuracy: 0.0001)
        XCTAssertFalse(resolved.appearance.compositing.isOpaqueSurface)
        XCTAssertEqual(resolved.appearance.compositing.surfaceBlendMode, .plusLighter)
        let backdrop = try XCTUnwrap(resolved.appearance.backdropColor)
        XCTAssertEqual(backdrop.red, 0x11 / 255.0, accuracy: 0.001)
        XCTAssertEqual(backdrop.alpha, 0x80 / 255.0, accuracy: 0.001)
        // Invalid `blurRadius: true` is skipped; valid sibling fields still apply.
        XCTAssertEqual(resolved.effects.blurRadius, hostBase.effects.blurRadius, accuracy: 0.0001)
        XCTAssertEqual(resolved.effects.inactiveRowScale, 0.92, accuracy: 0.0001)
        XCTAssertEqual(resolved.effects.glowExposure, 3.5, accuracy: 0.0001)
    }

    @MainActor
    func testSkinOverrideRestoresHostGuardrailsAndReduceMotionAfterPatch() {
        var hostBase = NativeLyricsConfigurationMapper.base(role: .fullscreen)
        hostBase.performance.renderScale = 0.65
        hostBase.performance.fpsCap = 60
        hostBase.performance.overscan = 120
        hostBase.behavior.timing.trackOffset = 0.35
        hostBase.behavior.timing.seekOffset = 0.50
        hostBase.behavior.timing.highlightAdvance = 0.05

        let payload: [String: Any] = [
            "renderScale": 1.0,
            "fpsCap": 240,
            "timeOffsetMs": 8000,
            "seekTimeOffsetMs": 9000,
            "enableSpring": true,
            "config": [
                "performance": [
                    "renderScale": 1.0,
                    "fpsCap": 240,
                ],
                "behavior": [
                    "timing": [
                        "trackOffset": 9.0,
                        "seekOffset": 9.0,
                        "highlightAdvance": 2.0,
                        "visualAdvance": 4.0,
                    ],
                ],
                "motion": [
                    "isSpringEnabled": true,
                ],
            ],
        ]

        let resolved = NativeLyricsConfigurationMapper.applySkinOverride(
            payload,
            to: hostBase,
            role: .fullscreen,
            reduceMotion: true
        )

        XCTAssertEqual(resolved.performance.renderScale, 0.65, accuracy: 0.0001)
        XCTAssertEqual(resolved.performance.fpsCap, 60)
        XCTAssertEqual(resolved.performance.overscan, 120, accuracy: 0.0001)
        XCTAssertEqual(resolved.behavior.timing.trackOffset, 0.35, accuracy: 0.0001)
        XCTAssertEqual(resolved.behavior.timing.seekOffset, 0.50, accuracy: 0.0001)
        XCTAssertEqual(resolved.behavior.timing.highlightAdvance, 0.05, accuracy: 0.0001)
        XCTAssertFalse(resolved.motion.isSpringEnabled)
    }

    @MainActor
    func testSkinContentVisibilityCombinesWithUserPreferencesUsingLogicalAnd() throws {
        let manager = NativeLyricsSurfaceManager.shared
        let settings = AppSettings.shared
        let savedTranslation = settings.lyricsShowTranslation
        manager.shutdownAll()
        defer {
            settings.lyricsShowTranslation = savedTranslation
            manager.shutdownAll()
        }

        let owner = UUID()
        settings.lyricsShowTranslation = true
        manager.setSceneConfigurationOverride(
            #"{"config":{"content":{"showsTranslation":false}}}"#,
            for: .fullscreen,
            owner: owner
        )
        XCTAssertFalse(try XCTUnwrap(manager.configuration(for: .fullscreen)).content.showsTranslation)

        settings.lyricsShowTranslation = false
        manager.setSceneConfigurationOverride(
            #"{"config":{"content":{"showsTranslation":true}}}"#,
            for: .fullscreen,
            owner: owner
        )
        XCTAssertFalse(try XCTUnwrap(manager.configuration(for: .fullscreen)).content.showsTranslation)
    }

    @MainActor
    private func makeSidecarTrack(
        in root: URL,
        id: UUID = UUID(),
        title: String,
        ttml: String,
        duration: Double = 30
    ) throws -> Track {
        let paths = LibraryPaths(rootURL: root)
        try FileManager.default.createDirectory(
            at: paths.trackFolderURL(for: id),
            withIntermediateDirectories: true
        )
        let url = try XCTUnwrap(paths.trackAssetURL(for: id, fileName: "lyrics.ttml"))
        try Data(ttml.utf8).write(to: url)
        return Track(
            id: id,
            title: title,
            duration: duration,
            libraryRootSnapshot: root.path,
            ttmlLyricsFileName: "lyrics.ttml"
        )
    }

    @MainActor
    private func waitForCurrentTTML(
        _ expected: String,
        in manager: NativeLyricsSurfaceManager
    ) async {
        for _ in 0..<100 {
            if manager.currentTTML == expected { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
