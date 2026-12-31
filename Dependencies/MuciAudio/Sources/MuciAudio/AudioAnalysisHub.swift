//
//  AudioAnalysisHub.swift
//  myPlayer2
//
//  kmgccc_player - Audio Analysis Hub
//  Centralized renderer PCM and FFT processing.
//  Provides raw FFT magnitudes to consumers (LED Meter, Waveform, etc.).
//

import Accelerate
import Foundation
import MuciFoundation
import os
import Synchronization

/// Raw FFT data provided to consumers.
nonisolated public struct AudioAnalysisData: Sendable {
    /// Latest unwindowed mono PCM analysis window, oldest sample first. This is
    /// a visualisation feed, not a lossless recording stream.
    public let pcmSamples: [Float]
    public let hostTime: Double
    public let magnitudes: [Float]  // Frequency domain (0...Nyquist)
    public let sampleRate: Float
    public let fftSize: Int
    // Pre-calculated metrics over the full FFT window (~46ms). Cheap; kept for
    // spectrum / dB consumers that want a stable averaged level.
    public let rms: Float
    public let peak: Float
    // Low-latency time-domain envelope over only the most recent `fastWindow`
    // samples (~12ms). LED / volume / bass-pulse consumers read these so a
    // transient lights up without waiting for the full 2048-sample average.
    public let fastRMS: Float
    public let fastPeak: Float
    public let fastWindow: Int
    /// Monotonic Mach timestamps for Debug end-to-end latency instrumentation.
    public let timingStamp: AudioFrameTimingStamp

    init(
        pcmSamples: [Float],
        hostTime: Double,
        magnitudes: [Float],
        sampleRate: Float,
        fftSize: Int,
        rms: Float,
        peak: Float,
        fastRMS: Float,
        fastPeak: Float,
        fastWindow: Int,
        timingStamp: AudioFrameTimingStamp = .zero
    ) {
        self.pcmSamples = pcmSamples
        self.hostTime = hostTime
        self.magnitudes = magnitudes
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.rms = rms
        self.peak = peak
        self.fastRMS = fastRMS
        self.fastPeak = fastPeak
        self.fastWindow = fastWindow
        self.timingStamp = timingStamp
    }
}

nonisolated public final class AudioAnalysisHub: @unchecked Sendable {

    private let processingQueue = DispatchQueue(
        label: "AudioAnalysisHub.processing",
        qos: .userInitiated
    )
    private let processingQueueKey = DispatchSpecificKey<Void>()

    private let fftSize: Int = 2048
    // Window (in samples) for the low-latency time-domain envelope (fastRMS /
    // fastPeak). 512 @ 44.1kHz ≈ 11.6ms — short enough that a kick/snare
    // transient drives the LED meter almost immediately instead of being
    // diluted across the 46ms FFT window.
    private let fastEnvelopeWindow: Int = 512
    private nonisolated(unsafe) var window: [Float]
    private nonisolated(unsafe) var fftSetup: FFTSetup?
    private nonisolated(unsafe) var log2n: vDSP_Length = 0
    // Ring buffer for input samples
    private nonisolated(unsafe) var ringBuffer: [Float]
    private nonisolated(unsafe) var writeIndex: Int = 0
    private let ringLock = NSLock()

    /// Renderer PCM for the sample tap. It arrives ahead of the audible sample to
    /// cancel the spectrum's display lag, so it stays apart from `ringBuffer`,
    /// which feeds the LED meter at the audible time. Guarded by `spectrumLock`.
    private nonisolated(unsafe) var spectrumRing: [Float]
    private nonisolated(unsafe) var spectrumWriteIndex: Int = 0
    private nonisolated(unsafe) var spectrumSampleRate: Float = 44100
    private let spectrumLock = NSLock()

    // Processing state
    private nonisolated(unsafe) var fftInput: [Float]
    private nonisolated(unsafe) var fftReal: [Float]
    private nonisolated(unsafe) var fftImag: [Float]
    private nonisolated(unsafe) var fftMagnitudes: [Float]
    private nonisolated(unsafe) var sampleRate: Float = 44100

    // Consumers
    private nonisolated(unsafe) var consumers: [UUID: @Sendable (AudioAnalysisData) -> Void] = [:]
    // Immutable between registrations. Copying the snapshot at each FFT tick
    // shares its storage instead of allocating Array(consumers.values) at 30 Hz.
    private nonisolated(unsafe) var consumerSnapshot: [@Sendable (AudioAnalysisData) -> Void] = []
    private let consumerLock = NSLock()
#if DEBUG
    /// Read-only runtime acceptance telemetry; includes all App consumers.
    public var skinDebugConsumerCount: Int {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        return consumers.count
    }
#endif
    private nonisolated(unsafe) var timer: DispatchSourceTimer?
    private nonisolated(unsafe) var activeClients: Int = 0
    private nonisolated(unsafe) var droppedRendererBuffers: UInt64 = 0

    /// Renderer-clock sample tap. The 30Hz `process()` publish is a *display*
    /// cadence inherited from the LED meter; a spectrum that wants to follow the
    /// music at the renderer's own 60Hz rate should not be throttled to half of
    /// it. This snapshots the newest samples straight from the ring buffer,
    /// without touching the FFT cadence above.
    private nonisolated(unsafe) var sampleTap: (@Sendable ([Float], Float) -> Void)?
    private nonisolated(unsafe) var timedSampleTap: (@Sendable ([Float], Float, AudioFrameTimingStamp) -> Void)?
    private let sampleTapLock = NSLock()
    private nonisolated(unsafe) var lastSampleTapUptime: TimeInterval = 0
    private nonisolated(unsafe) var skippedProcessReads: UInt64 = 0
    private nonisolated(unsafe) var processedFrames: UInt64 = 0
    private nonisolated(unsafe) var lastDiagnosticsDumpUptime: TimeInterval = 0
    private nonisolated(unsafe) var lastSampleBusWarningUptime: TimeInterval = 0
    private nonisolated(unsafe) var consecutiveDroppedDiagnosticWindows: Int = 0
    private nonisolated(unsafe) var consecutiveSkippedDiagnosticWindows: Int = 0
    private nonisolated(unsafe) var consecutiveNoProcessedFrameWindows: Int = 0

    // Latest published analysis snapshot for direct pull by Metal / GPU skins
    // without waiting for an extra MainActor Task hop.
    private let latestDataLock = OSAllocatedUnfairLock<AudioAnalysisData?>(initialState: nil)

    // Event-driven coalescing so fresh PCM triggers analysis immediately (capped
    // around 60Hz) instead of waiting up to 33ms for the 30Hz fallback timer.
    private let eventProcessScheduled = Atomic<Bool>(false)
    private let analysisGeneration = Atomic<UInt64>(0)
    private nonisolated(unsafe) var lastEventProcessUptime: TimeInterval = 0
    private nonisolated(unsafe) var latestCallbackHostTimeMach: UInt64 = 0
    private nonisolated(unsafe) var latestInputSampleHostTimeMach: UInt64 = 0
    private nonisolated(unsafe) var latestCallbackFrameCount: Int = 0
    private nonisolated(unsafe) var latestOverrunDrops: UInt64 = 0
    private nonisolated(unsafe) var latestStaleSkippedFrames: UInt64 = 0
    private nonisolated(unsafe) var activeFeedLabel: String = "local"

    // Serializes renderer/external feed enablement with PCM enqueueing and timer state.
    private let stateLock = NSLock()

    // Config
    nonisolated(unsafe) var targetHz: Int = 30

    // Idle-CPU gating: the FFT `process()` timer only runs while playback is
    // active (plus a short linger so meters can settle to silence). All fields
    // are mutated only under `stateLock`.
    private nonisolated(unsafe) var isPlaying = false
    private nonisolated(unsafe) var pauseLingerActive = false
    private nonisolated(unsafe) var pauseLingerGeneration: UInt64 = 0
    /// The active renderer timeline supplies PCM directly to this hub.
    private nonisolated(unsafe) var isRendererFeedEnabled = false
    /// An active Core Audio Process Tap supplies real-time external PCM to this hub.
    private nonisolated(unsafe) var isExternalTapFeedEnabled = false
    private static let minEventDrivenAnalysisInterval: TimeInterval = 1.0 / 60.0
    private static let minExternalSampleTapInterval: TimeInterval = 1.0 / 75.0
    private static let pauseLingerSeconds: TimeInterval = 0.45
    private static let sampleBusDiagnosticsInterval: TimeInterval = 2.0
    private static let sampleBusWarningThrottle: TimeInterval = 10.0
    private static let minorDroppedRendererBufferThreshold: UInt64 = 4
    private static let minorSkippedProcessReadThreshold: UInt64 = 10
    private static let sustainedDroppedRendererBufferThreshold: UInt64 = 12
    private static let sustainedDroppedRendererBufferWindows = 2
    private static let skippedProcessReadWindowThreshold: UInt64 = 20
    private static let skippedProcessReadWarningWindows = 3
    private static let skippedProcessReadBurstThreshold: UInt64 = 60
    private static let noProcessedFrameWarningWindows = 3

    public static let shared = AudioAnalysisHub()

    init() {
        self.window = [Float](repeating: 0, count: fftSize)
        self.ringBuffer = [Float](repeating: 0, count: TunedSpectrumInput.maximumSampleCount)
        self.spectrumRing = [Float](repeating: 0, count: TunedSpectrumInput.maximumSampleCount)
        self.fftInput = [Float](repeating: 0, count: fftSize)
        self.fftReal = [Float](repeating: 0, count: fftSize / 2)
        self.fftImag = [Float](repeating: 0, count: fftSize / 2)
        self.fftMagnitudes = [Float](repeating: 0, count: fftSize / 2)

        processingQueue.setSpecific(key: processingQueueKey, value: ())
        rebuildFFT()
    }

    deinit {
        timer?.cancel()
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func start() {
        stateLock.lock()
        activeClients += 1
        stateLock.unlock()
        updateTimerState()
    }

    func stop() {
        stateLock.lock()
        activeClients = max(0, activeClients - 1)
        let shouldPurge = !hasActiveSamplingDemandLocked()
        stateLock.unlock()
        updateTimerState()
        if shouldPurge {
            purgeInactiveState()
        }
    }

    // MARK: - Consumer API

    /// Registers the renderer-clock sample tap (one at a time). Called on the
    /// renderer's analysis queue with the newest `fftSize` mono samples, oldest
    /// first, and the current sample rate.
    nonisolated func setSampleTap(_ tap: (@Sendable ([Float], Float) -> Void)?) {
        sampleTapLock.lock()
        sampleTap = tap
        timedSampleTap = nil
        sampleTapLock.unlock()
    }

    /// Registers a spectrum tap with enough source-rate PCM for its analysis window.
    nonisolated func setTimedSampleTap(_ tap: (@Sendable ([Float], Float, AudioFrameTimingStamp) -> Void)?) {
        sampleTapLock.lock()
        timedSampleTap = tap
        sampleTap = nil
        sampleTapLock.unlock()
    }

    /// Returns the most recent analyzed frame without awaiting a MainActor hop.
    /// Ideal for Metal / CADisplayLink renderers that already tick on display vsync.
    public nonisolated func latestAnalysisData() -> AudioAnalysisData? {
        latestDataLock.withLock { $0 }
    }

    public func addConsumer(_ callback: @escaping @Sendable (AudioAnalysisData) -> Void) -> UUID {
        let id = UUID()
        consumerLock.lock()
        consumers[id] = callback
        consumerSnapshot = Array(consumers.values)
        consumerLock.unlock()
        updateTimerState()
        return id
    }

    public func removeConsumer(_ id: UUID) {
        consumerLock.lock()
        consumers.removeValue(forKey: id)
        consumerSnapshot = Array(consumers.values)
        consumerLock.unlock()
        updateTimerState()
    }

    /// Mirrors `enqueueRendererPCM`'s admission check so producers can skip
    /// work upstream instead of preparing PCM that would be dropped here.
    public nonisolated var hasRendererPCMConsumers: Bool {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        return !consumers.isEmpty
    }

    // MARK: - Internal Processing

    /// Feed renderer-timed canonical PCM into the existing FFT/ring-buffer
    /// owner. RendererPlaybackPipeline schedules these calls against its output
    /// clock, so eagerly decoded buffers do not make visualizers run ahead by
    /// the renderer's entire prebuffer window.
    public nonisolated func enqueueRendererPCM(_ pcm: CanonicalPCM) {
        guard pcm.frames > 0,
              pcm.channelCount > 0,
              pcm.data.count >= pcm.frames * pcm.channelCount else { return }

        stateLock.lock()
        guard isRendererFeedEnabled else {
            stateLock.unlock()
            return
        }

        // The renderer still schedules analysis callbacks when the visualizer
        // is disabled. Skip the copy when no consumer can observe the samples.
        consumerLock.lock()
        let hasConsumers = !consumers.isEmpty
        consumerLock.unlock()
        guard hasConsumers else {
            stateLock.unlock()
            return
        }

        guard ringLock.try() else {
            droppedRendererBuffers &+= 1
            stateLock.unlock()
            return
        }
        updateInputSampleRateLocked(Float(pcm.sampleRate))

        Self.append(pcm, to: &ringBuffer, writeIndex: &writeIndex)
        let callbackMach = AudioPipelineLatencyTracker.shared.nowMach()
        latestCallbackHostTimeMach = callbackMach
        latestInputSampleHostTimeMach = callbackMach
        latestCallbackFrameCount = pcm.frames
        latestOverrunDrops = 0
        latestStaleSkippedFrames = 0
        activeFeedLabel = "local"
        ringLock.unlock()
        stateLock.unlock()

        scheduleEventDrivenProcessIfNeeded()
    }

    /// Feeds renderer PCM to the sample tap only. The pipeline releases it ahead
    /// of `enqueueRendererPCM` by the spectrum's display lag.
    public nonisolated func enqueueRendererSpectrumPCM(_ pcm: CanonicalPCM) {
        guard pcm.frames > 0,
              pcm.channelCount > 0,
              pcm.data.count >= pcm.frames * pcm.channelCount else { return }

        stateLock.lock()
        let isEnabled = isRendererFeedEnabled
        stateLock.unlock()
        sampleTapLock.lock()
        let hasSampleTap = sampleTap != nil || timedSampleTap != nil
        sampleTapLock.unlock()
        guard isEnabled, hasSampleTap else { return }

        spectrumLock.lock()
        let rate = Float(pcm.sampleRate)
        if abs(spectrumSampleRate - rate) > 0.5 {
            spectrumSampleRate = rate
            clearSpectrumRingLocked()
        }
        Self.append(pcm, to: &spectrumRing, writeIndex: &spectrumWriteIndex)
        spectrumLock.unlock()

        let mach = AudioPipelineLatencyTracker.shared.nowMach()
        deliverSampleTap(
            stamp: AudioFrameTimingStamp(
                generation: 0,
                inputSampleHostTimeMach: mach,
                callbackHostTimeMach: mach,
                analysisEnteredMach: 0,
                analysisFinishedMach: 0
            ),
            isExternal: false
        )
    }

    /// Downmixes interleaved PCM to mono and appends it to a ring.
    private static func append(_ pcm: CanonicalPCM, to ring: inout [Float], writeIndex: inout Int) {
        let capacity = ring.count
        ring.withUnsafeMutableBufferPointer { destination in
            guard let destinationBase = destination.baseAddress else { return }
            pcm.data.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress else { return }

                if pcm.channelCount == 1 {
                    if pcm.frames > capacity {
                        let sourceOffset = pcm.frames - capacity
                        let finalWriteIndex = (writeIndex + pcm.frames) % capacity
                        let firstCount = min(capacity - finalWriteIndex, capacity)
                        destinationBase
                            .advanced(by: finalWriteIndex)
                            .update(
                                from: sourceBase.advanced(by: sourceOffset),
                                count: firstCount
                            )
                        if firstCount < capacity {
                            destinationBase.update(
                                from: sourceBase.advanced(by: sourceOffset + firstCount),
                                count: capacity - firstCount
                            )
                        }
                        writeIndex = finalWriteIndex
                        return
                    }

                    let firstCount = min(pcm.frames, capacity - writeIndex)
                    destinationBase
                        .advanced(by: writeIndex)
                        .update(from: sourceBase, count: firstCount)
                    if firstCount < pcm.frames {
                        destinationBase.update(
                            from: sourceBase.advanced(by: firstCount),
                            count: pcm.frames - firstCount
                        )
                    }
                    writeIndex = (writeIndex + pcm.frames) % capacity
                    return
                }

                if pcm.channelCount == 2 {
                    var sourcePointer = sourceBase
                    var destinationIndex = writeIndex
                    for _ in 0..<pcm.frames {
                        destination[destinationIndex] = (sourcePointer[0] + sourcePointer[1]) * 0.5
                        sourcePointer = sourcePointer.advanced(by: 2)
                        destinationIndex += 1
                        if destinationIndex >= capacity {
                            destinationIndex = 0
                        }
                    }
                    writeIndex = destinationIndex
                    return
                }

                var sourcePointer = sourceBase
                var destinationIndex = writeIndex
                for _ in 0..<pcm.frames {
                    let sample: Float
                    if pcm.channelCount >= 2 {
                        sample = (sourcePointer[0] + sourcePointer[1]) * 0.5
                    } else {
                        sample = sourcePointer.pointee
                    }
                    destination[destinationIndex] = sample
                    sourcePointer = sourcePointer.advanced(by: pcm.channelCount)
                    destinationIndex += 1
                    if destinationIndex >= capacity {
                        destinationIndex = 0
                    }
                }
                writeIndex = destinationIndex
            }
        }
    }

    /// Streaming players level songs to a quieter target than most local files are mastered
    /// at. This brings captured audio up to the levels the visualizers see in local playback
    /// (+6 dB). It affects analysis only, never what is heard.
    private nonisolated static let externalTapGain: Float = 2

    /// Feeds mono Float32 PCM captured by `CoreAudioProcessTapEngine` directly
    /// into the shared ring buffer without intermediate `CanonicalPCM` allocation.
    public nonisolated func enqueueExternalTapMonoPCM(
        _ samples: UnsafePointer<Float>,
        count: Int,
        sampleRate incomingRate: Float,
        callbackHostTimeMach: UInt64,
        inputSampleHostTimeMach: UInt64,
        overrunDrops: UInt64,
        staleSkippedFrames: UInt64
    ) {
        guard count > 0, incomingRate > 0 else { return }

        stateLock.lock()
        guard isExternalTapFeedEnabled else {
            stateLock.unlock()
            return
        }

        consumerLock.lock()
        let hasConsumers = !consumers.isEmpty
        consumerLock.unlock()
        sampleTapLock.lock()
        let hasSampleTap = (sampleTap != nil || timedSampleTap != nil)
        sampleTapLock.unlock()
        guard hasConsumers || hasSampleTap else {
            stateLock.unlock()
            return
        }

        guard ringLock.try() else {
            droppedRendererBuffers &+= 1
            stateLock.unlock()
            return
        }

        updateInputSampleRateLocked(incomingRate)
        let capacity = ringBuffer.count
        var gain = Self.externalTapGain
        ringBuffer.withUnsafeMutableBufferPointer { destination in
            guard let destinationBase = destination.baseAddress else { return }
            if count > capacity {
                let sourceOffset = count - capacity
                let finalWriteIndex = (writeIndex + count) % capacity
                let firstCount = min(capacity - finalWriteIndex, capacity)
                vDSP_vsmul(
                    samples + sourceOffset, 1, &gain,
                    destinationBase + finalWriteIndex, 1, vDSP_Length(firstCount)
                )
                if firstCount < capacity {
                    vDSP_vsmul(
                        samples + sourceOffset + firstCount, 1, &gain,
                        destinationBase, 1, vDSP_Length(capacity - firstCount)
                    )
                }
                writeIndex = finalWriteIndex
            } else {
                let firstCount = min(count, capacity - writeIndex)
                vDSP_vsmul(
                    samples, 1, &gain,
                    destinationBase + writeIndex, 1, vDSP_Length(firstCount)
                )
                if firstCount < count {
                    vDSP_vsmul(
                        samples + firstCount, 1, &gain,
                        destinationBase, 1, vDSP_Length(count - firstCount)
                    )
                }
                writeIndex = (writeIndex + count) % capacity
            }
        }
        latestCallbackHostTimeMach = callbackHostTimeMach
        latestInputSampleHostTimeMach = inputSampleHostTimeMach
        latestCallbackFrameCount = count
        latestOverrunDrops = overrunDrops
        latestStaleSkippedFrames &+= staleSkippedFrames
        activeFeedLabel = "external_tap"
        ringLock.unlock()
        stateLock.unlock()

        let tapStamp = AudioFrameTimingStamp(
            generation: 0,
            inputSampleHostTimeMach: inputSampleHostTimeMach,
            callbackHostTimeMach: callbackHostTimeMach,
            analysisEnteredMach: 0,
            analysisFinishedMach: 0
        )
        deliverSampleTap(stamp: tapStamp, isExternal: true)
        scheduleEventDrivenProcessIfNeeded()
    }

    /// Snapshots the newest samples for the tap: captured audio from the shared
    /// ring, renderer audio from its own early ring. A contended lock drops this frame.
    private func deliverSampleTap(stamp: AudioFrameTimingStamp, isExternal: Bool) {
        sampleTapLock.lock()
        let tap = sampleTap
        let timedTap = timedSampleTap
        if isExternal {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastSampleTapUptime < Self.minExternalSampleTapInterval {
                sampleTapLock.unlock()
                return
            }
            lastSampleTapUptime = now
        }
        sampleTapLock.unlock()
        guard tap != nil || timedTap != nil else { return }

        let lock = isExternal ? ringLock : spectrumLock
        guard lock.try() else { return }
        let rate = isExternal ? sampleRate : spectrumSampleRate
        let count = timedTap != nil ? TunedSpectrumInput.sampleCount(at: Double(rate)) : fftSize
        let samples = isExternal
            ? Self.newestSamples(count, in: ringBuffer, writeIndex: writeIndex)
            : Self.newestSamples(count, in: spectrumRing, writeIndex: spectrumWriteIndex)
        lock.unlock()

        if let timedTap {
            timedTap(samples, rate, stamp)
        } else if let tap {
            tap(samples, rate)
        }
    }

    /// The tap's mailbox can retain the previous window, so each snapshot is
    /// copied straight into its own storage.
    private static func newestSamples(_ count: Int, in ring: [Float], writeIndex: Int) -> [Float] {
        let capacity = ring.count
        let readIndex = (writeIndex + capacity - count) % capacity
        let firstChunk = min(count, capacity - readIndex)
        return ring.withUnsafeBufferPointer { ring in
            [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
                let input = ring.baseAddress!
                let output = out.baseAddress!
                output.initialize(from: input.advanced(by: readIndex), count: firstChunk)
                if firstChunk < count {
                    output.advanced(by: firstChunk).initialize(from: input, count: count - firstChunk)
                }
                initializedCount = count
            }
        }
    }

    /// Coalesced event-driven analysis trigger so consumers (LED meter, Metal
    /// skins) get fresh FFT/fastRMS results immediately upon PCM arrival instead
    /// of waiting up to 33ms for the 30Hz fallback timer.
    private func scheduleEventDrivenProcessIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let canRun = (isRendererFeedEnabled || isExternalTapFeedEnabled) && (isPlaying || pauseLingerActive)
        let elapsed = now - lastEventProcessUptime
        guard canRun, elapsed >= Self.minEventDrivenAnalysisInterval else {
            stateLock.unlock()
            return
        }
        lastEventProcessUptime = now
        stateLock.unlock()

        guard !eventProcessScheduled.exchange(true, ordering: .acquiringAndReleasing) else {
            AudioPipelineLatencyTracker.shared.recordCoalescedFrame()
            return
        }
        processingQueue.async { [weak self] in
            guard let self else { return }
            self.eventProcessScheduled.store(false, ordering: .releasing)
            self.process()
        }
    }

    /// Clears the PCM history. `inputSampleRate` resets the rate in the same
    /// critical section, because the sample tap sizes its read from that rate.
    private func resetBuffer(inputSampleRate: Float? = nil) {
        ringLock.lock()
        if let inputSampleRate {
            sampleRate = inputSampleRate
        }
        clearRingLocked()
        ringLock.unlock()

        spectrumLock.lock()
        if let inputSampleRate {
            spectrumSampleRate = inputSampleRate
        }
        clearSpectrumRingLocked()
        spectrumLock.unlock()
    }

    private func updateInputSampleRateLocked(_ rate: Float) {
        // Devices report an exact format rate; a capture source can drift by a
        // fraction of a hertz. Drop the history only for a real format change,
        // or the ring is cleared on every buffer and the window stays half empty.
        guard abs(sampleRate - rate) > 0.5 else { return }
        sampleRate = rate
        clearRingLocked()
    }

    private func clearRingLocked() {
        writeIndex = 0
        ringBuffer.withUnsafeMutableBufferPointer { ptr in
            ptr.baseAddress!.update(repeating: 0, count: ptr.count)
        }
    }

    private func clearSpectrumRingLocked() {
        spectrumWriteIndex = 0
        spectrumRing.withUnsafeMutableBufferPointer { ptr in
            ptr.baseAddress!.update(repeating: 0, count: ptr.count)
        }
    }

    // MARK: - Playback-state gating

    /// Enables renderer PCM input and clears samples from the previous timeline.
    public func enableRendererFeed() {
        stateLock.lock()
        isRendererFeedEnabled = false
        isExternalTapFeedEnabled = false
        stateLock.unlock()
        syncOnProcessingQueue {
            resetBuffer()
        }
        stateLock.lock()
        isRendererFeedEnabled = true
        activeFeedLabel = "local"
        stateLock.unlock()
        updateTimerState()
    }

    /// Disables renderer input and clears the previous timeline's samples.
    public func disableRendererFeed() {
        stateLock.lock()
        isRendererFeedEnabled = false
        stateLock.unlock()
        syncOnProcessingQueue {
            resetBuffer()
        }
        latestDataLock.withLock { $0 = nil }
        updateTimerState()
    }

    /// Enables external Core Audio Process Tap PCM input and clears stale samples.
    public func enableExternalTapFeed() {
        stateLock.lock()
        isExternalTapFeedEnabled = false
        isRendererFeedEnabled = false
        stateLock.unlock()
        syncOnProcessingQueue {
            resetBuffer()
        }
        stateLock.lock()
        isExternalTapFeedEnabled = true
        activeFeedLabel = "external_tap"
        lastEventProcessUptime = 0
        stateLock.unlock()
        sampleTapLock.lock()
        lastSampleTapUptime = 0
        sampleTapLock.unlock()
        updateTimerState()
    }

    /// Disables external tap input and clears captured samples from memory.
    public func disableExternalTapFeed() {
        stateLock.lock()
        isExternalTapFeedEnabled = false
        stateLock.unlock()
        syncOnProcessingQueue {
            resetBuffer()
        }
        latestDataLock.withLock { $0 = nil }
        updateTimerState()
    }

    /// Drives whether the FFT `process()` timer runs. When playback pauses, the
    /// timer keeps running for a short linger (so meters fade to silence), then
    /// suspends — no FFT on silent buffers while paused. Resume restarts it
    /// immediately. Safe to call repeatedly and from any thread.
    public func setPlaying(_ playing: Bool) {
        stateLock.lock()
        if playing {
            // Always re-evaluate the timer on a play signal, even when already
            // marked playing. `updateTimerState()` is idempotent — it starts the
            // timer only if it should run and isn't already — so a redundant
            // `setPlaying(true)` self-heals a chain whose timer was left stopped
            // by a teardown / feed-change / resume race.
            isPlaying = true
            pauseLingerActive = false
            pauseLingerGeneration &+= 1
            stateLock.unlock()
            updateTimerState()
        } else {
            if !isPlaying {
                stateLock.unlock()
                return
            }
            isPlaying = false
            pauseLingerActive = true
            pauseLingerGeneration &+= 1
            let generation = pauseLingerGeneration
            stateLock.unlock()
            updateTimerState()  // keep running through the linger window
            processingQueue.asyncAfter(deadline: .now() + Self.pauseLingerSeconds) { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                guard generation == self.pauseLingerGeneration, self.isPlaying == false else {
                    self.stateLock.unlock()
                    return
                }
                self.pauseLingerActive = false
                self.stateLock.unlock()
                self.updateTimerState()
            }
        }
    }

    /// Helper to check if any consumers or active clients exist.
    /// Caller MUST hold `stateLock`.
    private func hasActiveSamplingDemandLocked() -> Bool {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        return !consumers.isEmpty || activeClients > 0
    }

    /// Starts/stops the process timer to match the desired run state. Acquires
    /// `stateLock`; never call while already holding it.
    private func updateTimerState() {
        stateLock.lock()
        let hasConsumers = hasActiveSamplingDemandLocked()
        let inputAvailable = isRendererFeedEnabled || isExternalTapFeedEnabled
        let shouldRun = inputAvailable && hasConsumers && (isPlaying || pauseLingerActive)
        if shouldRun {
            if timer == nil { startTimer() }
        } else if timer != nil {
            stopTimer()
        }
        stateLock.unlock()
    }

    private func startTimer() {
        stopTimer()
        let interval = 1.0 / Double(targetHz)
        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.process()
        }
        timer.resume()
        self.timer = timer
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func purgeInactiveState() {
        // `stop()` can be called from the main actor (LEDMeterService) or from
        // another visualization queue. Cancelling the timer does not wait for a
        // `process()` invocation that is already running, so replacing FFT
        // storage here would race that invocation and can crash in libswiftCore.
        syncOnProcessingQueue {
            stateLock.lock()
            guard !hasActiveSamplingDemandLocked() else {
                stateLock.unlock()
                return
            }
            resetBuffer(inputSampleRate: 44_100)
            fftInput = [Float](repeating: 0, count: fftSize)
            fftReal = [Float](repeating: 0, count: fftSize / 2)
            fftImag = [Float](repeating: 0, count: fftSize / 2)
            fftMagnitudes = [Float](repeating: 0, count: fftSize / 2)
            latestDataLock.withLock { $0 = nil }
            stateLock.unlock()
        }
    }

    private func syncOnProcessingQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: processingQueueKey) != nil {
            work()
        } else {
            processingQueue.sync(execute: work)
        }
    }

    nonisolated private func process() {
        let tracker = AudioPipelineLatencyTracker.shared
        let analysisEnteredMach = tracker.nowMach()

        // 1. Read latest window from ring buffer
        guard ringLock.try() else {
            skippedProcessReads &+= 1
            dumpDiagnosticsIfNeeded()
            return
        }
        let capacity = ringBuffer.count
        // Read backward from writeIndex using two bulk memcpys instead of scalar loop.
        var readIdx = writeIndex - fftSize
        if readIdx < 0 { readIdx += capacity }
        let firstChunk = min(fftSize, capacity - readIdx)
        fftInput.withUnsafeMutableBufferPointer { dst in
            ringBuffer.withUnsafeBufferPointer { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: readIdx), count: firstChunk)
                if firstChunk < fftSize {
                    dstBase.advanced(by: firstChunk).update(from: srcBase, count: fftSize - firstChunk)
                }
            }
        }
        let currentSampleRate = sampleRate
        let cbHostMach = latestCallbackHostTimeMach
        let inHostMach = latestInputSampleHostTimeMach
        let cbFrames = latestCallbackFrameCount
        let overruns = latestOverrunDrops
        let staleSkipped = latestStaleSkippedFrames
        latestStaleSkippedFrames = 0
        let feedLabel = activeFeedLabel
        ringLock.unlock()  // Release lock ASAP

        let pcmSamples = fftInput

        // 1b. Remove DC offset BEFORE metrics and windowing. Decoded music usually
        // has negligible DC, but any residual offset would concentrate in bin 0
        // and leak into the Sub band (20-60Hz), spuriously energizing the lowest
        // capsule. vDSP mean + subtract over 2048 floats is a few microseconds.
        var dcMean: Float = 0
        vDSP_meanv(fftInput, 1, &dcMean, vDSP_Length(fftSize))
        if dcMean != 0 {
            var negDc = Float(-dcMean)
            vDSP_vsadd(fftInput, 1, &negDc, &fftInput, 1, vDSP_Length(fftSize))
        }

        // 2. Pre-calculate metrics (Time Domain).
        // Done BEFORE windowing so the envelope reflects the raw signal level.
        var rms: Float = 0
        vDSP_rmsqv(fftInput, 1, &rms, vDSP_Length(fftSize))
        var peak: Float = 0
        vDSP_maxmgv(fftInput, 1, &peak, vDSP_Length(fftSize))

        // 2b. Low-latency envelope over only the most recent samples. fftInput is
        // ordered oldest→newest (fftInput[fftSize-1] is the freshest sample), so
        // the tail slice is the newest ~12ms. Two vDSP passes over 512 floats is
        // a few microseconds — effectively free.
        let fastWindow = min(fastEnvelopeWindow, fftSize)
        var fastRMS: Float = rms
        var fastPeak: Float = peak
        fftInput.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let tail = base + (fftSize - fastWindow)
            vDSP_rmsqv(tail, 1, &fastRMS, vDSP_Length(fastWindow))
            vDSP_maxmgv(tail, 1, &fastPeak, vDSP_Length(fastWindow))
        }

        // 3. Windowing
        vDSP_vmul(fftInput, 1, window, 1, &fftInput, 1, vDSP_Length(fftSize))

        // 4. FFT
        guard let fftSetup else { return }
        fftReal.withUnsafeMutableBufferPointer { realPtr in
            fftImag.withUnsafeMutableBufferPointer { imagPtr in
                guard let realBase = realPtr.baseAddress, let imagBase = imagPtr.baseAddress else {
                    return
                }

                var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                fftInput.withUnsafeBufferPointer { inPtr in
                    inPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2)
                    { ptrComplex in
                        vDSP_ctoz(ptrComplex, 2, &split, 1, vDSP_Length(fftSize / 2))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &fftMagnitudes, 1, vDSP_Length(fftSize / 2))
            }
        }

        let analysisFinishedMach = tracker.nowMach()
        let generation = analysisGeneration.wrappingAdd(1, ordering: .relaxed).newValue
        let stamp = AudioFrameTimingStamp(
            generation: generation,
            inputSampleHostTimeMach: inHostMach,
            callbackHostTimeMach: cbHostMach,
            analysisEnteredMach: analysisEnteredMach,
            analysisFinishedMach: analysisFinishedMach
        )
        tracker.recordAnalysis(
            sourceLabel: feedLabel,
            sampleRate: Double(currentSampleRate),
            callbackFrames: cbFrames,
            stamp: stamp,
            overrunDrops: overruns,
            staleSkippedFrames: staleSkipped
        )

        // 5. Publish latest snapshot (for direct Metal/GPU reads) & notify consumers
        let data = AudioAnalysisData(
            pcmSamples: pcmSamples,
            hostTime: ProcessInfo.processInfo.systemUptime,
            magnitudes: fftMagnitudes,
            sampleRate: currentSampleRate,
            fftSize: fftSize,
            rms: rms,
            peak: peak,
            fastRMS: fastRMS,
            fastPeak: fastPeak,
            fastWindow: fastWindow,
            timingStamp: stamp
        )
        latestDataLock.withLock { $0 = data }

        consumerLock.lock()
        let currentConsumers = consumerSnapshot
        consumerLock.unlock()

        for consumer in currentConsumers {
            consumer(data)
        }

        processedFrames &+= 1
        dumpDiagnosticsIfNeeded()
    }

    private nonisolated func dumpDiagnosticsIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDiagnosticsDumpUptime >= Self.sampleBusDiagnosticsInterval else { return }
        lastDiagnosticsDumpUptime = now

        stateLock.lock()
        let dropped = droppedRendererBuffers
        droppedRendererBuffers = 0
        stateLock.unlock()
        let skipped = skippedProcessReads
        let processed = processedFrames

        skippedProcessReads = 0
        processedFrames = 0

        let isActive = isPlaybackActiveForDiagnostics()
        updateSampleBusDiagnosticStreaks(
            dropped: dropped,
            skipped: skipped,
            processed: processed,
            isActive: isActive
        )

        guard dropped > 0 || skipped > 0 || (isActive && processed == 0) else { return }

        let operation = AudioHostActivity.operations
        let message = "[AudioDiagnostics] sampleBus droppedRendererBuffers=\(dropped) skippedProcessReads=\(skipped) processedFrames=\(processed) active=\(isActive) operation=\(operation)"
        let severity = sampleBusDiagnosticSeverity(
            dropped: dropped,
            skipped: skipped,
            processed: processed,
            isActive: isActive
        )

        switch severity {
        case .warning(let reason):
            guard now - lastSampleBusWarningUptime >= Self.sampleBusWarningThrottle else { return }
            lastSampleBusWarningUptime = now
            Log.warning("\(message) reason=\(reason)", category: .audio)
        case .debug:
            Log.sampleBusDebug(message)
        case .silent:
            return
        }
    }

    private enum SampleBusDiagnosticSeverity {
        case silent
        case debug
        case warning(reason: String)
    }

    private nonisolated func isPlaybackActiveForDiagnostics() -> Bool {
        stateLock.lock()
        let hasConsumers = hasActiveSamplingDemandLocked()
        let inputAvailable = isRendererFeedEnabled || isExternalTapFeedEnabled
        let active = inputAvailable && hasConsumers && (isPlaying || pauseLingerActive)
        stateLock.unlock()
        return active
    }

    private nonisolated func updateSampleBusDiagnosticStreaks(
        dropped: UInt64,
        skipped: UInt64,
        processed: UInt64,
        isActive: Bool
    ) {
        if dropped >= Self.sustainedDroppedRendererBufferThreshold {
            consecutiveDroppedDiagnosticWindows += 1
        } else {
            consecutiveDroppedDiagnosticWindows = 0
        }

        if skipped >= Self.skippedProcessReadWindowThreshold {
            consecutiveSkippedDiagnosticWindows += 1
        } else {
            consecutiveSkippedDiagnosticWindows = 0
        }

        if isActive && processed == 0 {
            consecutiveNoProcessedFrameWindows += 1
        } else {
            consecutiveNoProcessedFrameWindows = 0
        }
    }

    private nonisolated func sampleBusDiagnosticSeverity(
        dropped: UInt64,
        skipped: UInt64,
        processed: UInt64,
        isActive: Bool
    ) -> SampleBusDiagnosticSeverity {
        if isActive,
           processed == 0,
           consecutiveNoProcessedFrameWindows >= Self.noProcessedFrameWarningWindows
        {
            return .warning(reason: "noProcessedFrames")
        }

        if consecutiveDroppedDiagnosticWindows >= Self.sustainedDroppedRendererBufferWindows {
            return .warning(reason: "sustainedDroppedRendererBuffers")
        }

        if skipped >= Self.skippedProcessReadBurstThreshold
            || consecutiveSkippedDiagnosticWindows >= Self.skippedProcessReadWarningWindows
        {
            return .warning(reason: "repeatedSkippedProcessReads")
        }

        if dropped < Self.minorDroppedRendererBufferThreshold
            && skipped < Self.minorSkippedProcessReadThreshold
        {
            return .silent
        }

        return .debug
    }

    private nonisolated func rebuildFFT() {
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
        log2n = vDSP_Length(log2(Float(fftSize)))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }
}
