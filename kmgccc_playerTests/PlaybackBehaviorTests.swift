import AVFoundation
import XCTest
@testable import kmgccc_player
@testable import MuciAudio
@testable import MuciModels
@testable import MuciPlayer

/// Phase 0 modularization baseline: end-to-end playback behavior tests covering
/// track switching, seeking, gapless transitions, output device changes, and
/// live DSP mutations during active playback.
@MainActor
final class PlaybackBehaviorTests: XCTestCase {
    private var changedGaplessDefault = false

    override func tearDown() {
        if changedGaplessDefault {
            AppSettings.shared.audioGaplessSchedulingEnabled = false
            changedGaplessDefault = false
        }
        super.tearDown()
    }

    // MARK: - Track Switching

    func testNextPreviousRewindThresholdAndQueueJump() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("a.wav"), seconds: 15)
        try writeSilenceWAV(at: root.appendingPathComponent("b.wav"), seconds: 15)
        try writeSilenceWAV(at: root.appendingPathComponent("c.wav"), seconds: 15)

        let trackA = makeTrack("a.wav", duration: 15, root: root)
        let trackB = makeTrack("b.wav", duration: 15, root: root)
        let trackC = makeTrack("c.wav", duration: 15, root: root)

        let service = makeService(root: root)
        defer { service.stop() }

        service.playTracks([trackA, trackB, trackC], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("track A starts playing") {
            service.currentTrack?.id == trackA.id && service.isPlaying && service.currentTime > 0.05
        }

        service.next()
        try await waitUntil("next advances to track B") {
            service.currentTrack?.id == trackB.id && service.isPlaying && service.currentTime > 0.05
        }

        // Past the 3 s rewind threshold, previous() rewinds the current track instead of jumping back.
        service.seek(to: 6.0)
        try await waitUntil("seek to 6 s commits") {
            service.currentTime >= 5.9 && service.isPlaying
        }
        service.previous()
        try await waitUntil("previous rewinds track B near 0 s") {
            service.currentTrack?.id == trackB.id && service.currentTime < 1.5 && service.isPlaying
        }

        // Within the 3 s threshold, previous() moves back to track A.
        service.previous()
        try await waitUntil("previous returns to track A") {
            service.currentTrack?.id == trackA.id && service.isPlaying && service.currentTime > 0.05
        }

        // Direct queue jump selects track C.
        service.playTrackFromQueue(at: 2, expectedTrackID: trackC.id)
        try await waitUntil("queue jump starts track C") {
            service.currentTrack?.id == trackC.id && service.isPlaying && service.currentTime > 0.05
        }
    }

    func testNextSkipsMissingMiddleTrackAndRapidSwitchSettlesOnFinalTrack() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("first.wav"), seconds: 15)
        try writeSilenceWAV(at: root.appendingPathComponent("third.wav"), seconds: 15)
        try writeSilenceWAV(at: root.appendingPathComponent("fourth.wav"), seconds: 15)

        let first = makeTrack("first.wav", duration: 15, root: root)
        let missing = makeTrack("missing.wav", duration: 15, root: root)
        let third = makeTrack("third.wav", duration: 15, root: root)
        let fourth = makeTrack("fourth.wav", duration: 15, root: root)

        let service = makeService(root: root)
        defer { service.stop() }

        service.playTracks([first, missing, third, fourth], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("first track plays") {
            service.currentTrack?.id == first.id && service.isPlaying && service.currentTime > 0.05
        }

        // Missing track is skipped automatically and playback continues on third.
        service.next()
        try await waitUntil("missing track is skipped to third") {
            service.currentTrack?.id == third.id && service.isPlaying && service.currentTime > 0.05
        }

        // Rapid switches settle cleanly on the final target without stale preparation winning.
        service.playTrackFromQueue(at: 0, expectedTrackID: first.id)
        service.playTrackFromQueue(at: 3, expectedTrackID: fourth.id)
        try await waitUntil("rapid switch settles on fourth") {
            service.currentTrack?.id == fourth.id && service.isPlaying && service.currentTime > 0.05
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(service.currentTrack?.id, fourth.id)
        XCTAssertTrue(service.isPlaying)
    }

    // MARK: - Seeking

    func testSeekWhilePlayingAndWhilePausedPreservesTransportState() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("long.wav"), seconds: 25)
        let track = makeTrack("long.wav", duration: 25, root: root)

        let service = makeService(root: root)
        defer { service.stop() }

        service.playTracks([track], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("playback begins") {
            service.isPlaying && service.currentTime > 0.05
        }

        // Seek forward while playing.
        service.seek(to: 8.0)
        try await waitUntil("seek while playing commits and advances") {
            service.isPlaying && service.currentTime > 8.1
        }

        // Rapid consecutive seeks while playing settle on the final position.
        service.seek(to: 2.0)
        service.seek(to: 14.0)
        service.seek(to: 10.0)
        try await waitUntil("rapid seeks settle around 10 s and keep playing") {
            service.isPlaying && service.currentTime >= 10.05 && service.currentTime < 13.0
        }

        // Pause, then seek while paused: position updates and stays paused.
        service.pause()
        try await waitUntil("service pauses") { !service.isPlaying }
        service.seek(to: 4.0)
        try await waitUntil("paused seek settles at 4 s") {
            abs(service.currentTime - 4.0) < 0.2
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(service.isPlaying)
        XCTAssertEqual(service.currentTime, 4.0, accuracy: 0.2)

        // Resume continues forward from the paused seek position.
        service.resume()
        try await waitUntil("resume advances from 4 s") {
            service.isPlaying && service.currentTime > 4.1
        }
    }

    // MARK: - Gapless Playback

    func testGaplessAutoAdvanceTransitionsNaturallyToSecondTrack() async throws {
        if !AppSettings.shared.audioGaplessSchedulingEnabled {
            AppSettings.shared.audioGaplessSchedulingEnabled = true
            changedGaplessDefault = true
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("short1.wav"), seconds: 2.0, sampleRate: 44_100)
        try writeSilenceWAV(at: root.appendingPathComponent("short2.wav"), seconds: 10.0, sampleRate: 48_000)

        let first = makeTrack("short1.wav", duration: 2.0, root: root)
        let second = makeTrack("short2.wav", duration: 10.0, root: root)

        let service = makeService(root: root)
        defer { service.stop() }

        service.playTracks([first, second], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("first track plays") {
            service.currentTrack?.id == first.id && service.isPlaying && service.currentTime > 0.05
        }

        // Wait for natural transition across sample rates (44.1 kHz -> 48 kHz).
        try await waitUntil("natural transition advances to second track", timeoutSeconds: 8) {
            service.currentTrack?.id == second.id && service.isPlaying && service.currentTime > 0.1
        }
    }

    func testQueueInsertionReplacesPendingGaplessNextTrack() async throws {
        if !AppSettings.shared.audioGaplessSchedulingEnabled {
            AppSettings.shared.audioGaplessSchedulingEnabled = true
            changedGaplessDefault = true
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("first.wav"), seconds: 3.0)
        try writeSilenceWAV(at: root.appendingPathComponent("original_next.wav"), seconds: 10.0)
        try writeSilenceWAV(at: root.appendingPathComponent("inserted_next.wav"), seconds: 10.0)

        let first = makeTrack("first.wav", duration: 3.0, root: root)
        let originalNext = makeTrack("original_next.wav", duration: 10.0, root: root)
        let insertedNext = makeTrack("inserted_next.wav", duration: 10.0, root: root)

        let service = makeService(root: root)
        defer { service.stop() }

        service.playTracks([first, originalNext], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("first track is playing (gapless prefetch active)") {
            service.currentTrack?.id == first.id && service.isPlaying && service.currentTime > 0.3
        }

        // Mutate the queue while prefetch for originalNext is already eligible/scheduled.
        let insertedCount = service.insertTracksAfterCurrent([insertedNext])
        XCTAssertEqual(insertedCount, 1)

        try await waitUntil("natural boundary transitions to inserted track", timeoutSeconds: 8) {
            service.currentTrack?.id == insertedNext.id && service.isPlaying && service.currentTime > 0.1
        }
    }

    // MARK: - Output Device Switching

    func testPipelineOutputDeviceSwitchPreservesPlaybackAndReturnsToDefault() async throws {
        let currentDefaultUID = AudioOutputLatencyMonitor.currentSnapshot(forDeviceUID: nil).deviceUID
        try XCTSkipIf(currentDefaultUID == nil || currentDefaultUID?.isEmpty == true, "No Core Audio default output device available")
        let deviceUID = try XCTUnwrap(currentDefaultUID)

        let pipeline = RendererPlaybackPipeline()
        pipeline.setVolume(0)
        defer { pipeline.stop() }

        let reported = LockedArray<String?>()
        let latestClock = LockedBox<Double>(0)
        pipeline.onOutputDeviceChange = { uid in reported.append(uid) }
        pipeline.onProgress = { clock in latestClock.set(clock) }

        // 1. Switching while unloaded commits both explicit device and default return.
        pipeline.setAudioOutputDevice(uniqueID: deviceUID, latencySeconds: 0)
        try await waitUntil("unloaded switch reports device UID") {
            reported.snapshot.contains(deviceUID)
        }
        pipeline.setAudioOutputDevice(uniqueID: nil, latencySeconds: 0)
        try await waitUntil("unloaded return to default reports nil") {
            reported.snapshot.last.flatMap { $0 } == nil && reported.snapshot.count >= 2
        }

        // 2. Load and play, then switch to explicit UID and back to default (nil)
        //    which exercises `replaceRendererForDefaultOutput()` while playing.
        let source = SilentMemoryPCMProvider(sampleRate: 48_000, channels: 2, frames: 20 * 48_000)
        let loaded = expectation(description: "pipeline loaded")
        pipeline.onTimelineMutationCommitted = { _, _, _ in loaded.fulfill() }
        pipeline.load(source: source, autoplay: true)
        await fulfillment(of: [loaded], timeout: 3)

        try await waitUntil("clock advances before device switch") {
            latestClock.value > 0.25
        }
        let clockBeforeExplicit = latestClock.value
        let countBeforeExplicit = reported.snapshot.count

        pipeline.setAudioOutputDevice(uniqueID: deviceUID, latencySeconds: 0)
        try await waitUntil("playing switch to explicit device publishes UID") {
            reported.snapshot.count > countBeforeExplicit && reported.snapshot.last == .some(deviceUID)
        }
        try await waitUntil("clock continues advancing after explicit device switch") {
            latestClock.value > clockBeforeExplicit + 0.25
        }

        let clockBeforeDefault = latestClock.value
        let countBeforeDefault = reported.snapshot.count
        pipeline.setAudioOutputDevice(uniqueID: nil, latencySeconds: 0)
        try await waitUntil("playing switch back to default publishes nil") {
            reported.snapshot.count > countBeforeDefault && reported.snapshot.last == .some(nil)
        }
        try await waitUntil("clock continues advancing after default renderer replacement") {
            latestClock.value > clockBeforeDefault + 0.25
        }

        // 3. Switching while paused keeps playback paused (clock stays still).
        pipeline.pause()
        try await Task.sleep(for: .milliseconds(350))
        let pausedClock = latestClock.value
        let countBeforePausedSwitch = reported.snapshot.count
        pipeline.setAudioOutputDevice(uniqueID: deviceUID, latencySeconds: 0)
        try await waitUntil("paused switch publishes device UID") {
            reported.snapshot.count > countBeforePausedSwitch && reported.snapshot.last == .some(deviceUID)
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(latestClock.value, pausedClock, accuracy: 0.15)
    }

    // MARK: - Live DSP Changes During Playback

    func testLiveDSPChangesWhilePlayingKeepPlaybackActiveWithoutErrors() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeSilenceWAV(at: root.appendingPathComponent("dsp.wav"), seconds: 20)
        let track = makeTrack("dsp.wav", duration: 20, root: root)

        let dspDir = root.appendingPathComponent("dsp-presets", isDirectory: true)
        let dsp = AudioDSPController(store: DSPPresetStore(rootURL: dspDir))
        await dsp.ensureLoaded()

        var warmBands = DSPParametricEQBand.defaultBands
        warmBands[1] = DSPParametricEQBand(enabled: true, type: .lowShelf, frequencyHz: 180, gainDB: 4.5)
        let warmPreset = try await dsp.savePreset(
            name: "Warm Test",
            configuration: AudioDSPConfiguration(enabled: true, inputTrimDB: -2, nodes: [.parametricEQ(bands: warmBands)])
        )
        let brightPreset = try await dsp.savePreset(
            name: "Bright Test",
            configuration: AudioDSPConfiguration(enabled: true, inputTrimDB: -1, nodes: [.stereoWidth()])
        )

        let service = makeService(root: root)
        defer { service.stop() }
        service.bindAudioDSP(dsp)

        service.playTracks([track], startingAt: 0, source: nil, startPolicy: .forceSequentialTemporary)
        try await waitUntil("playback starts before DSP changes") {
            service.isPlaying && service.currentTime > 0.1
        }

        // 1. Switch to Warm preset while actively playing.
        _ = try dsp.selectPreset(id: warmPreset.presetID, enableDSP: true)
        try await waitUntil("warm preset applies without error") {
            dsp.lastError == nil && dsp.configuration.enabled && dsp.configuration.inputTrimDB == -2
        }
        let timeAfterWarm = service.currentTime
        try await waitUntil("playback keeps advancing with warm preset") {
            service.isPlaying && service.currentTime > timeAfterWarm + 0.2
        }

        // 2. Live parameter edit mid-stream.
        dsp.updateConfiguration(commit: true) { $0.inputTrimDB = -5 }
        try await waitUntil("live trim edit applies without error") {
            dsp.lastError == nil && dsp.configuration.inputTrimDB == -5
        }
        let timeAfterEdit = service.currentTime
        try await waitUntil("playback keeps advancing after live edit") {
            service.isPlaying && service.currentTime > timeAfterEdit + 0.2
        }

        // 3. Switch topology to Bright preset mid-stream.
        _ = try dsp.selectPreset(id: brightPreset.presetID, enableDSP: true)
        try await waitUntil("bright preset applies without error") {
            dsp.lastError == nil && dsp.selectedPresetID == brightPreset.presetID
        }
        let timeAfterBright = service.currentTime
        try await waitUntil("playback keeps advancing with bright preset") {
            service.isPlaying && service.currentTime > timeAfterBright + 0.2
        }

        // 4. Disable DSP mid-stream and confirm clean bypass continuation.
        dsp.updateConfiguration(commit: true) { $0.enabled = false }
        try await waitUntil("DSP disable applies without error") {
            dsp.lastError == nil && !dsp.configuration.enabled
        }
        let timeAfterDisable = service.currentTime
        try await waitUntil("playback keeps advancing after disabling DSP") {
            service.isPlaying && service.currentTime > timeAfterDisable + 0.2
        }
        XCTAssertNil(dsp.lastError)
        await dsp.flushPendingPersistence()
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-behavior-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeService(root: URL) -> AVAudioPlaybackService {
        AVAudioPlaybackService(
            smartController: SmartPlaybackController(
                playbackHistoryStore: .inMemory(),
                preferenceStatsService: PreferenceStatsService()
            ),
            libraryPaths: LibraryPaths(rootURL: root)
        )
    }

    private func makeTrack(_ file: String, duration: Double, root: URL) -> Track {
        Track(
            title: file,
            duration: duration,
            mediaLocator: .managed(libraryRelativePath: file),
            libraryRootSnapshot: root.path
        )
    }

    private func writeSilenceWAV(at url: URL, seconds: Double, sampleRate: Double = 44_100) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let totalFrames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames)!
        buffer.frameLength = totalFrames
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private func waitUntil(
        _ description: String,
        timeoutSeconds: Double = 5,
        _ condition: () -> Bool
    ) async throws {
        let iterations = max(1, Int(timeoutSeconds / 0.025))
        for _ in 0..<iterations where !condition() {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Timed out waiting for: \(description)")
    }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    var snapshot: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Element) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Value) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

private nonisolated final class SilentMemoryPCMProvider: RendererPCMProvider, @unchecked Sendable {
    let sourceSampleRate: Double
    let sourceChannelCount: Int
    let totalFrames: AVAudioFramePosition
    private var position: AVAudioFramePosition = 0

    init(sampleRate: Double, channels: Int, frames: AVAudioFramePosition) {
        sourceSampleRate = sampleRate
        sourceChannelCount = channels
        totalFrames = frames
    }

    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        guard position < totalFrames else { return nil }
        let count = AVAudioFrameCount(min(AVAudioFramePosition(maxFrames), totalFrames - position))
        position += AVAudioFramePosition(count)
        return CanonicalPCM(
            frames: Int(count),
            channelCount: sourceChannelCount,
            sampleRate: sourceSampleRate,
            data: [Float](repeating: 0, count: Int(count) * sourceChannelCount)
        )
    }

    func seek(to position: AVAudioFramePosition) throws {
        self.position = max(0, min(position, totalFrames))
    }
}
