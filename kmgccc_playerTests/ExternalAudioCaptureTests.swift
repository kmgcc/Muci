@testable import MuciAudio
@testable import MuciModels
@testable import MuciPlayer
@testable import MuciSkins

#if DEBUG
import CoreAudio
import XCTest
@testable import kmgccc_player

final class ExternalAudioCaptureTests: XCTestCase {

    func testLockFreeRingBufferInterleavedStereoFloat32DownmixAndDrain() {
        let ring = LockFreeAudioRingBuffer(minimumCapacity: 1024)
        var stereo: [Float] = [0.2, 0.6, -0.4, 0.0, 0.8, 0.4, -1.0, -0.5]
        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let written = stereo.withUnsafeMutableBytes { raw -> Int in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            return withUnsafePointer(to: &abl) { ablPtr in
                ring.write(
                    bufferList: ablPtr,
                    format: format,
                    hostTimeMach: 1000,
                    inputSampleHostTimeMach: 900
                )
            }
        }

        XCTAssertEqual(written, 4)
        var out = [Float](repeating: 0, count: 16)
        let drained = out.withUnsafeMutableBufferPointer { dst in
            ring.drainLatest(into: dst.baseAddress!, maxFrames: 16)
        }
        XCTAssertEqual(drained.framesRead, 4)
        XCTAssertEqual(drained.skippedFrames, 0)
        XCTAssertEqual(drained.callbackHostTimeMach, 1000)
        XCTAssertEqual(drained.inputSampleHostTimeMach, 900)
        XCTAssertEqual(out[0], 0.4, accuracy: 1e-6)
        XCTAssertEqual(out[1], -0.2, accuracy: 1e-6)
        XCTAssertEqual(out[2], 0.6, accuracy: 1e-6)
        XCTAssertEqual(out[3], -0.75, accuracy: 1e-6)
        XCTAssertEqual(ring.telemetrySnapshot().nonZeroCallbacks, 1)
    }

    func testLockFreeRingBufferInt16InterleavedConversion() {
        let ring = LockFreeAudioRingBuffer(minimumCapacity: 1024)
        var pcm: [Int16] = [16_384, 16_384, -16_384, 0]
        let format = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let written = pcm.withUnsafeMutableBytes { raw -> Int in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            return withUnsafePointer(to: &abl) { ablPtr in
                ring.write(bufferList: ablPtr, format: format, hostTimeMach: 10, inputSampleHostTimeMach: 5)
            }
        }

        XCTAssertEqual(written, 2)
        var out = [Float](repeating: 0, count: 4)
        let drained = out.withUnsafeMutableBufferPointer { dst in
            ring.drainLatest(into: dst.baseAddress!, maxFrames: 4)
        }
        XCTAssertEqual(drained.framesRead, 2)
        XCTAssertEqual(out[0], 0.5, accuracy: 1e-4)
        XCTAssertEqual(out[1], -0.25, accuracy: 1e-4)
    }

    func testLockFreeRingBufferDropsStaleFramesToPreserveLowLatency() {
        let ring = LockFreeAudioRingBuffer(minimumCapacity: 1024)
        let samples: [Float] = (0..<600).map { Float($0) }
        samples.withUnsafeBufferPointer { ptr in
            ring.writeMonoFloat32(ptr.baseAddress!, count: samples.count, hostTimeMach: 42)
        }

        var out = [Float](repeating: 0, count: 128)
        let drained = out.withUnsafeMutableBufferPointer { dst in
            ring.drainLatest(into: dst.baseAddress!, maxFrames: 128)
        }
        XCTAssertEqual(drained.framesRead, 128)
        XCTAssertEqual(drained.skippedFrames, 472)
        XCTAssertEqual(out.first!, 472, accuracy: 1e-6)
        XCTAssertEqual(out.last!, 599, accuracy: 1e-6)
    }

    func testFFTWorkspaceMatchesReferenceMagnitudesBitForBit() {
        let fftSize = 2048
        let signal: [Float] = (0..<fftSize).map { i in
            0.6 * sin(2 * .pi * 440.0 * Float(i) / 48_000.0)
                + 0.3 * sin(2 * .pi * 2_000.0 * Float(i) / 48_000.0)
        }
        let reference = BandAnalyzer.magnitudes(samples: signal, fftSize: fftSize)
        let workspace = BandAnalyzer.FFTWorkspace(fftSize: fftSize)

        let first = workspace.magnitudes(fromTailOf: signal)
        let second = workspace.magnitudes(fromTailOf: signal)
        XCTAssertEqual(first, reference)
        XCTAssertEqual(second, reference)
    }

    func testHighRateSpectrumPreservesTheFirstTwoBands() {
        let engine = TunedSpectrumEngine()
        let counts = [7, 11]
        engine.setExtraBandCounts(Set(counts))

        func bands(at sampleRate: Double) -> [[Float]] {
            engine.reset()
            let count = TunedSpectrumInput.sampleCount(at: sampleRate)
            let samples = (0..<count).map { index -> Float in
                let time = Double(index - count + 1) / sampleRate
                return Float(0.06 * sin(2 * .pi * 70 * time) + 0.018 * sin(2 * .pi * 117 * time))
            }
            engine.ingest(pcm: samples, sampleRate: sampleRate)
            engine.advance(dt: 1.0 / 60)
            return counts.map { Array(engine.wave(bandCount: $0).prefix(2)) }
        }

        let reference = bands(at: 48_000)
        for sampleRate in [96_000.0, 192_000.0, 384_000.0] {
            let highRate = bands(at: sampleRate)
            for (expected, actual) in zip(reference, highRate) {
                XCTAssertEqual(expected.count, 2)
                XCTAssertEqual(actual.count, 2)
                for (goal, value) in zip(expected, actual) {
                    XCTAssertGreaterThan(goal, 0.15)
                    XCTAssertEqual(value, goal, accuracy: 0.01, "Sample rate: \(sampleRate)")
                }
            }
        }
    }

    func testSpectrumDecimationRejectsUltrasoundThatWouldAliasToBass() {
        let sampleRate = 192_000.0
        let count = TunedSpectrumInput.sampleCount(at: sampleRate)
        let samples = (0..<count).map { index in
            Float(sin(2 * .pi * (48_000 - 70) * Double(index) / sampleRate))
        }
        var input = TunedSpectrumInput(decimation: TunedSpectrumInput.decimation(for: sampleRate))
        let reduced = input.samples(from: samples)

        XCTAssertEqual(reduced.count, TunedSpectrumInput.windowSize)
        XCTAssertLessThan(reduced.map(abs).max() ?? 1, 0.001)
    }

    func testSignalClassifierDistinguishesRealSilenceFromPermissionDenial() {
        var classifier = ExternalAudioSignalClassifier()
        classifier.reset(startedAt: 100)

        // Initial silence while playing before timeout stays capturingSilent.
        XCTAssertEqual(
            classifier.evaluate(now: 102.0, isPlaying: true, totalCallbacks: 80, nonZeroCallbacks: 0, lastPeak: 0),
            .capturingSilent
        )

        // Sustained silence past timeout with no prior audio triggers permissionNeeded.
        XCTAssertEqual(
            classifier.evaluate(now: 106.8, isPlaying: true, totalCallbacks: 240, nonZeroCallbacks: 0, lastPeak: 0),
            .permissionNeeded
        )

        // Once real audio arrives, subsequent quiet musical passages stay capturingSilent (never permissionNeeded).
        XCTAssertEqual(
            classifier.evaluate(now: 107.0, isPlaying: true, totalCallbacks: 250, nonZeroCallbacks: 1, lastPeak: 0.25),
            .capturingLive
        )
        XCTAssertEqual(
            classifier.evaluate(now: 120.0, isPlaying: true, totalCallbacks: 900, nonZeroCallbacks: 1, lastPeak: 0),
            .capturingSilent
        )
    }

    func testSignalClassifierDoesNotFlagPermissionWhenPaused() {
        var classifier = ExternalAudioSignalClassifier()
        classifier.reset(startedAt: 10)

        XCTAssertEqual(
            classifier.evaluate(now: 25.0, isPlaying: false, totalCallbacks: 500, nonZeroCallbacks: 0, lastPeak: 0),
            .capturingSilent
        )
    }

    @MainActor
    func testSkinAudioFeedSupportsLiveExternalAudioAndRevertsCleanly() {
        let provider = LEDMeterServiceProvider(config: LEDMeterConfig())
        let feed = SkinAudioFeed()
        defer {
            feed.stop()
            provider.releaseNowPlayingResources()
        }

        let hubBaseline = AudioAnalysisHub.shared.skinDebugConsumerCount

        // Without live capture, external source reports externalAudioUnavailable.
        provider.playsExternally = true
        feed.update(provider: provider, source: .appleMusic, active: true, isPlaying: true)
        XCTAssertEqual(feed.availability, .externalAudioUnavailable)
        XCTAssertEqual(AudioAnalysisHub.shared.skinDebugConsumerCount, hubBaseline)

        // When live external capture activates, feed promotes to .externalAudio and subscribes to shared hub.
        provider.setExternalAudioRouting(usesLiveExternalAudio: true, usesSimulatedFallback: false)
        feed.update(provider: provider, source: .appleMusic, active: true, isPlaying: true)
        XCTAssertEqual(feed.availability, .externalAudio)
        XCTAssertEqual(AudioAnalysisHub.shared.skinDebugConsumerCount, hubBaseline + 2)

        // When live external capture stops / falls back, feed releases leases and clears real PCM frame.
        provider.setExternalAudioRouting(usesLiveExternalAudio: false, usesSimulatedFallback: true)
        feed.update(provider: provider, source: .appleMusic, active: true, isPlaying: true)
        XCTAssertEqual(feed.availability, .externalAudioUnavailable)
        XCTAssertNil(feed.frame)
        XCTAssertEqual(AudioAnalysisHub.shared.skinDebugConsumerCount, hubBaseline)
    }
}
#endif
