import AVFoundation
import XCTest
@testable import kmgccc_player
@testable import MuciAudio

/// A source whose audio arrives when the test says so. Reading anything it has
/// not released is recorded as a violation: on the renderer queue that read
/// would be a wait on the network.
final class RendererBufferingTests: XCTestCase {
    func testStarvationHoldsTheClockAndResumesWhereItStopped() throws {
        let source = GatedPCMProvider(seconds: 20, available: 2.5)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.load(source: source, autoplay: true)

        wait(for: [run.expectBuffering(true)], timeout: 8)
        let heldAt = try XCTUnwrap(run.blocks.last).end
        XCTAssertGreaterThan(heldAt, 2.2, "what has arrived is played before waiting")
        XCTAssertLessThanOrEqual(heldAt, 2.5)
        XCTAssertEqual(try XCTUnwrap(run.blocks.last).last, 0, accuracy: 1e-6, "the queue ends in silence")

        // Longer than stall detection plus its recovery delay: a held clock is
        // not a broken renderer.
        let renderer = ObjectIdentifier(run.pipeline.renderer)
        let count = run.blocks.count
        settle(3.5)
        XCTAssertEqual(ObjectIdentifier(run.pipeline.renderer), renderer)
        XCTAssertEqual(run.blocks.count, count)
        XCTAssertEqual(run.pipeline.synchronizer.currentTime().seconds, heldAt, accuracy: 0.001)
        XCTAssertLessThanOrEqual(run.progress.max() ?? 0, heldAt + 0.000_01)

        let resumed = run.expectBuffering(false)
        source.release(seconds: 20)
        wait(for: [resumed], timeout: 3)
        settle(0.5)
        let next = run.blocks[count]
        XCTAssertEqual(next.start, heldAt, accuracy: 0.000_03, "no audio is skipped or repeated")
        XCTAssertLessThan(abs(next.first), 0.01, "sound returns from silence")
        XCTAssertEqual(next.last, GatedPCMProvider.level, accuracy: 0.001)
        XCTAssertGreaterThan(run.pipeline.synchronizer.currentTime().seconds, heldAt + 0.2)
        run.assertContinuous()
        XCTAssertEqual(source.violations, 0)
    }

    func testStartWaitsForTwoSecondsOfAudio() {
        let source = GatedPCMProvider(seconds: 20, available: 1)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        let started = run.expectBuffering(false)
        run.pipeline.load(source: source, autoplay: true)
        wait(for: [run.expectBuffering(true)], timeout: 2)
        settle(0.5)
        XCTAssertTrue(run.isBuffering)
        XCTAssertEqual(run.pipeline.synchronizer.currentTime().seconds, 0, accuracy: 0.001)
        source.release(seconds: 2.5)
        wait(for: [started], timeout: 2)
        XCTAssertEqual(source.violations, 0)
    }

    func testTailShorterThanTheResumeAmountStillPlaysToTheEnd() {
        let source = GatedPCMProvider(seconds: 1, available: 0)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        let exhausted = expectation(description: "source is fully queued")
        run.pipeline.onSegmentExhausted = { _ in exhausted.fulfill() }
        run.pipeline.load(source: source, autoplay: true)
        wait(for: [run.expectBuffering(true)], timeout: 2)
        source.release(seconds: 1)
        wait(for: [exhausted], timeout: 3)
        XCTAssertEqual(run.blocks.last?.end ?? 0, 1, accuracy: 0.000_03)
        XCTAssertEqual(run.blocks.last?.last ?? 0, GatedPCMProvider.level, accuracy: 0.001,
                       "a real ending is not faded")
        // An output that has just been connected starts its clock late.
        for _ in 0..<40 where (run.progress.max() ?? 0) <= 0.95 { settle(0.1) }
        XCTAssertFalse(run.isBuffering)
        XCTAssertGreaterThan(run.progress.max() ?? 0, 0.95)
        XCTAssertEqual(source.violations, 0)
    }

    func testPauseWhileBufferingIsImmediateAndStaysPaused() {
        let source = GatedPCMProvider(seconds: 20, available: 0.2)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.setFadeConfiguration(AudioFadeConfiguration(enabled: true))
        run.pipeline.load(source: source, autoplay: true)
        wait(for: [run.expectBuffering(true)], timeout: 2)

        let ended = run.expectBuffering(false)
        run.pipeline.pause()
        wait(for: [ended], timeout: 0.3)
        source.release(seconds: 20)
        settle(0.8)
        XCTAssertEqual(run.pipeline.synchronizer.rate, 0, "arriving audio does not undo a pause")
        XCTAssertEqual(run.pipeline.synchronizer.currentTime().seconds, 0, accuracy: 0.001)

        run.pipeline.play()
        settle(0.8)
        XCTAssertEqual(run.pipeline.synchronizer.rate, 1)
        XCTAssertFalse(run.isBuffering)
        XCTAssertEqual(source.violations, 0)
    }

    func testPlayWithoutAudioBuffersInsteadOfRunningTheClock() {
        let source = GatedPCMProvider(seconds: 20, available: 0)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.load(source: source, autoplay: false)
        settle(0.2)
        XCTAssertFalse(run.isBuffering, "a paused song is not buffering")
        run.pipeline.play()
        wait(for: [run.expectBuffering(true)], timeout: 1)
        XCTAssertEqual(run.pipeline.synchronizer.currentTime().seconds, 0, accuracy: 0.001)
    }

    func testAnotherSongStartsAtOnceWhileBuffering() {
        let stuck = GatedPCMProvider(seconds: 20, available: 0)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.load(source: stuck, autoplay: true)
        wait(for: [run.expectBuffering(true)], timeout: 2)

        let ended = run.expectBuffering(false)
        let committed = expectation(description: "the new song is committed")
        run.pipeline.onTimelineMutationCommitted = { _, _, _ in committed.fulfill() }
        run.pipeline.load(source: GatedPCMProvider(seconds: 10, available: 10), autoplay: true)
        wait(for: [committed, ended], timeout: 0.5)
        settle(0.5)
        XCTAssertGreaterThan(run.pipeline.synchronizer.currentTime().seconds, 0.2)
    }

    func testFailurePlaysQueuedAudioBeforeItIsReported() {
        let source = GatedPCMProvider(seconds: 20, available: 2.5)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        let segmentID = UUID()
        let failed = expectation(description: "the source failure is reported")
        run.pipeline.onFailure = { id, error in
            XCTAssertEqual(id, segmentID)
            guard case .sourceError = error else { return XCTFail("unexpected \(error)") }
            failed.fulfill()
        }
        run.pipeline.load(source: source, segmentID: segmentID, autoplay: true)
        settle(0.5)
        source.fail()
        XCTAssertTrue(run.failures.isEmpty)
        wait(for: [failed], timeout: 5)
        XCTAssertGreaterThan(run.progress.max() ?? 0, 2)
        XCTAssertEqual(source.violations, 0)
    }

    func testNextSongThatHasNotArrivedDoesNotCutTheCurrentOne() throws {
        let first = GatedPCMProvider(seconds: 2, available: 2)
        let second = GatedPCMProvider(seconds: 10, available: 0)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        // Lookahead makes the end of the first song want the second one.
        run.pipeline.applyDSP(Self.limiter, revision: "limiter", requestID: UUID())
        run.pipeline.load(source: first, autoplay: true)
        let descriptor = try XCTUnwrap(run.pipeline.append(source: second))
        XCTAssertEqual(descriptor.presentationStartSeconds, 2, accuracy: 0.000_01)

        wait(for: [run.expectBuffering(true)], timeout: 5)
        XCTAssertEqual(run.blocks.last?.end ?? 0, 2, accuracy: 0.000_03, "the first song played out")
        XCTAssertEqual(run.pipeline.synchronizer.currentTime().seconds, 2, accuracy: 0.001)
        let count = run.blocks.count
        let resumed = run.expectBuffering(false)
        second.release(seconds: 10)
        wait(for: [resumed], timeout: 2)
        XCTAssertEqual(run.blocks[count].start, 2, accuracy: 0.000_03)
        run.assertContinuous()
        XCTAssertEqual(first.violations + second.violations, 0)
    }

    func testDSPChangesNeverReadAudioThatIsNotThere() {
        let source = GatedPCMProvider(seconds: 20, available: 2.5)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.load(source: source, autoplay: true)
        settle(0.4)
        run.pipeline.applyDSP(Self.limiter, revision: "playing", requestID: UUID())
        wait(for: [run.expectBuffering(true)], timeout: 8)
        run.pipeline.applyDSP(
            AudioDSPConfiguration(enabled: true, nodes: [], limiter: DSPLimiterConfiguration(enabled: false)),
            revision: "buffering", requestID: UUID()
        )
        run.pipeline.applyDSP(Self.limiter, revision: "buffering again", requestID: UUID())
        settle(0.5)
        XCTAssertTrue(run.isBuffering)
        let resumed = run.expectBuffering(false)
        source.release(seconds: 20)
        wait(for: [resumed], timeout: 3)
        settle(0.5)
        XCTAssertTrue(run.failures.isEmpty)
        XCTAssertTrue(run.pipeline.dspOutputHistoryIsNonoverlappingForTesting)
        XCTAssertEqual(source.violations, 0)
    }

    func testRendererRecoveryWhileAudioIsMissingKeepsWaiting() {
        let source = GatedPCMProvider(seconds: 20, available: 2.5)
        let run = PipelineRun()
        defer { run.pipeline.stop() }
        run.pipeline.applyDSP(Self.limiter, revision: "limiter", requestID: UUID())
        run.pipeline.load(source: source, autoplay: true)
        wait(for: [run.expectBuffering(true)], timeout: 8)
        // The provider has let go of everything already played.
        source.forget(before: 2.4)
        XCTAssertTrue(run.pipeline.recoverSourcesForTesting(
            atTimelineSeconds: run.pipeline.synchronizer.currentTime().seconds
        ))
        settle(0.3)
        let count = run.blocks.count
        XCTAssertTrue(run.isBuffering)
        let resumed = run.expectBuffering(false)
        source.release(seconds: 20)
        wait(for: [resumed], timeout: 3)
        XCTAssertLessThan(abs(run.blocks[count].first), 0.01, "a new output does not cut the fade short")
        XCTAssertTrue(run.failures.isEmpty)
        XCTAssertEqual(source.violations, 0)
    }

    private static let limiter = AudioDSPConfiguration(
        enabled: true,
        headroom: DSPHeadroomConfiguration(mode: .off),
        nodes: [],
        limiter: DSPLimiterConfiguration(enabled: true)
    )

    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }
}

/// A muted pipeline with everything it reported.
private final class PipelineRun {
    struct Block: Sendable {
        let start: Double
        let end: Double
        let first: Float
        let last: Float
    }

    let pipeline = RendererPlaybackPipeline()
    private(set) var progress: [Double] = []
    private(set) var failures: [RendererPipelineError] = []
    private(set) var isBuffering = false
    private var waiting: [(state: Bool, expectation: XCTestExpectation)] = []
    private let recorder = BlockRecorder()

    var blocks: [Block] { recorder.blocks }

    init() {
        pipeline.setVolume(0)
        pipeline.onProgress = { [weak self] in self?.progress.append($0) }
        pipeline.onFailure = { [weak self] _, error in self?.failures.append(error) }
        pipeline.onEnqueue = { [recorder] pcm, pts in
            recorder.append(Block(start: pts, end: pts + pcm.seconds,
                                  first: pcm.data.first ?? 0, last: pcm.data.last ?? 0))
        }
        pipeline.onBufferingChange = { [weak self] state in
            guard let self else { return }
            self.isBuffering = state
            self.waiting.removeAll { item in
                guard item.state == state else { return false }
                item.expectation.fulfill()
                return true
            }
        }
    }

    func expectBuffering(_ state: Bool) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "buffering becomes \(state)")
        if state, isBuffering {
            expectation.fulfill()
        } else {
            waiting.append((state, expectation))
        }
        return expectation
    }

    func assertContinuous(file: StaticString = #filePath, line: UInt = #line) {
        let blocks = blocks
        for (previous, next) in zip(blocks, blocks.dropFirst()) {
            XCTAssertEqual(previous.end, next.start, accuracy: 0.000_03, file: file, line: line)
        }
    }
}

private nonisolated final class BlockRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PipelineRun.Block] = []
    var blocks: [PipelineRun.Block] { lock.withLock { stored } }
    func append(_ block: PipelineRun.Block) { lock.withLock { stored.append(block) } }
}

private nonisolated final class GatedPCMProvider: RendererPCMProvider, @unchecked Sendable {
    static let level: Float = 0.5
    let sourceSampleRate = 48_000.0
    let sourceChannelCount = 2
    let totalFrames: AVAudioFramePosition

    private struct Gone: Error {}
    private let lock = NSLock()
    private var earliest: AVAudioFramePosition = 0
    private var available: AVAudioFramePosition
    private var hasFailed = false
    private var position: AVAudioFramePosition = 0
    private var violationCount = 0

    init(seconds: Double, available: Double) {
        totalFrames = AVAudioFramePosition(seconds * 48_000)
        self.available = AVAudioFramePosition(available * 48_000)
    }

    var violations: Int { lock.withLock { violationCount } }

    func release(seconds: Double) {
        lock.withLock { available = min(totalFrames, AVAudioFramePosition(seconds * 48_000)) }
    }

    func forget(before seconds: Double) {
        lock.withLock { earliest = AVAudioFramePosition(seconds * 48_000) }
    }

    func fail() { lock.withLock { hasFailed = true } }

    func readiness(at position: AVAudioFramePosition, frames: AVAudioFramePosition) -> RendererPCMReadiness {
        lock.withLock {
            if position >= totalFrames { return .ended }
            if position >= earliest, min(position + frames, totalFrames) <= available { return .ready }
            return hasFailed ? .failed(Gone()) : .waiting
        }
    }

    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        try lock.withLock {
            guard position < totalFrames else { return nil }
            let count = min(AVAudioFramePosition(maxFrames), totalFrames - position)
            guard position >= earliest, position + count <= available else {
                violationCount += 1
                throw Gone()
            }
            position += count
            return CanonicalPCM(
                frames: Int(count), channelCount: 2, sampleRate: sourceSampleRate,
                data: [Float](repeating: Self.level, count: Int(count) * 2)
            )
        }
    }

    func seek(to position: AVAudioFramePosition) throws {
        lock.withLock { self.position = max(0, min(position, totalFrames)) }
    }
}
