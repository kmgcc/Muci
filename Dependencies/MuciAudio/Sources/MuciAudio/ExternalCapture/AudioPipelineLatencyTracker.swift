//
//  AudioPipelineLatencyTracker.swift
//  myPlayer2
//
//  Debug-mode latency and resource telemetry for the audio analysis pipeline
//  (Core Audio Process Tap -> SPSC Ring -> AudioAnalysisHub -> Renderer).
//  Never blocks or runs on the real-time Core Audio IOProc thread.
//

import Darwin
import Foundation
import MuciFoundation
import os

nonisolated struct LatencyStageStats: Equatable, Sendable {
    let sampleCount: Int
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double
    let meanMs: Double

    static let empty = LatencyStageStats(
        sampleCount: 0,
        p50Ms: 0,
        p95Ms: 0,
        maxMs: 0,
        meanMs: 0
    )
}

nonisolated struct AudioPipelineLatencySnapshot: Sendable {
    let sourceLabel: String
    let sampleRate: Double
    let callbackFrames: Int
    let tapToCallback: LatencyStageStats
    let transport: LatencyStageStats
    let analysis: LatencyStageStats
    let internalTotal: LatencyStageStats
    let renderWait: LatencyStageStats
    let endToEnd: LatencyStageStats
    let overrunDrops: UInt64
    let staleSkippedFrames: UInt64
    let coalescedFrames: UInt64
    let spikeCountOver10Ms: UInt64
    let residentMemoryMB: Double
    let outputDeviceName: String
    let outputHALRelayMs: Double
}

public nonisolated struct AudioFrameTimingStamp: Sendable {
    public let generation: UInt64
    let inputSampleHostTimeMach: UInt64
    let callbackHostTimeMach: UInt64
    let analysisEnteredMach: UInt64
    let analysisFinishedMach: UInt64

    public static let zero = AudioFrameTimingStamp(
        generation: 0,
        inputSampleHostTimeMach: 0,
        callbackHostTimeMach: 0,
        analysisEnteredMach: 0,
        analysisFinishedMach: 0
    )
}

/// Rolling fixed-capacity percentile tracker. Safe to call from analysis and
/// render threads; never called from the real-time Core Audio IOProc thread.
public nonisolated final class AudioPipelineLatencyTracker: @unchecked Sendable {
    public static let shared = AudioPipelineLatencyTracker()

    private static let windowCapacity = 512
    private static let summaryLogIntervalSeconds: TimeInterval = 5.0

    private struct RollingRing {
        private var values: [Double]
        private var writeIndex: Int = 0
        private var count: Int = 0

        init(capacity: Int) {
            self.values = [Double](repeating: 0, count: capacity)
        }

        mutating func append(_ value: Double) {
            guard value.isFinite, value >= 0, value < 5_000 else { return }
            values[writeIndex] = value
            writeIndex = (writeIndex + 1) % values.count
            if count < values.count { count += 1 }
        }

        mutating func reset() {
            writeIndex = 0
            count = 0
        }

        func stats() -> LatencyStageStats {
            guard count > 0 else { return .empty }
            var slice = Array(values[0..<count])
            slice.sort()
            let sum = slice.reduce(0, +)
            let p50Idx = min(count - 1, Int(Double(count - 1) * 0.50))
            let p95Idx = min(count - 1, Int(Double(count - 1) * 0.95))
            return LatencyStageStats(
                sampleCount: count,
                p50Ms: slice[p50Idx],
                p95Ms: slice[p95Idx],
                maxMs: slice[count - 1],
                meanMs: sum / Double(count)
            )
        }
    }

    private struct State {
        var sourceLabel: String = "idle"
        var sampleRate: Double = 0
        var callbackFrames: Int = 0
        var tapToCallback = RollingRing(capacity: windowCapacity)
        var transport = RollingRing(capacity: windowCapacity)
        var analysis = RollingRing(capacity: windowCapacity)
        var internalTotal = RollingRing(capacity: windowCapacity)
        var renderWait = RollingRing(capacity: windowCapacity)
        var endToEnd = RollingRing(capacity: windowCapacity)
        var overrunDrops: UInt64 = 0
        var staleSkippedFrames: UInt64 = 0
        var coalescedFrames: UInt64 = 0
        var spikeCountOver10Ms: UInt64 = 0
        var lastRenderedGeneration: UInt64 = 0
        var lastSummaryLogUptime: TimeInterval = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let machTicksToMs: Double

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let denom = max(UInt32(1), info.denom)
        self.machTicksToMs = (Double(info.numer) / Double(denom)) / 1_000_000.0
    }

    @inline(__always)
    func nowMach() -> UInt64 {
        mach_absolute_time()
    }

    @inline(__always)
    func deltaMs(from startMach: UInt64, to endMach: UInt64) -> Double? {
        guard startMach > 0, endMach >= startMach else { return nil }
        return Double(endMach - startMach) * machTicksToMs
    }

    public func reset(sourceLabel: String = "idle") {
        state.withLock { s in
            s.sourceLabel = sourceLabel
            s.sampleRate = 0
            s.callbackFrames = 0
            s.tapToCallback.reset()
            s.transport.reset()
            s.analysis.reset()
            s.internalTotal.reset()
            s.renderWait.reset()
            s.endToEnd.reset()
            s.overrunDrops = 0
            s.staleSkippedFrames = 0
            s.coalescedFrames = 0
            s.spikeCountOver10Ms = 0
            s.lastRenderedGeneration = 0
            s.lastSummaryLogUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    /// Records the pipeline stages completed up through analysis result generation.
    func recordAnalysis(
        sourceLabel: String,
        sampleRate: Double,
        callbackFrames: Int,
        stamp: AudioFrameTimingStamp,
        overrunDrops: UInt64 = 0,
        staleSkippedFrames: UInt64 = 0
    ) {
        #if DEBUG
        let tapToCb = deltaMs(from: stamp.inputSampleHostTimeMach, to: stamp.callbackHostTimeMach)
        let transport = deltaMs(from: stamp.callbackHostTimeMach, to: stamp.analysisEnteredMach)
        let analysis = deltaMs(from: stamp.analysisEnteredMach, to: stamp.analysisFinishedMach)
        let internalTotal = deltaMs(from: stamp.callbackHostTimeMach, to: stamp.analysisFinishedMach)
            ?? analysis

        let nowUptime = ProcessInfo.processInfo.systemUptime

        let shouldLogSummary = state.withLock { s -> Bool in
            s.sourceLabel = sourceLabel
            s.sampleRate = sampleRate
            if callbackFrames > 0 { s.callbackFrames = callbackFrames }
            if let tapToCb { s.tapToCallback.append(tapToCb) }
            if let transport { s.transport.append(transport) }
            if let analysis { s.analysis.append(analysis) }
            if let internalTotal {
                s.internalTotal.append(internalTotal)
                if internalTotal > 10.0 {
                    s.spikeCountOver10Ms &+= 1
                }
            }
            s.overrunDrops = overrunDrops
            s.staleSkippedFrames &+= staleSkippedFrames

            if nowUptime - s.lastSummaryLogUptime >= Self.summaryLogIntervalSeconds {
                s.lastSummaryLogUptime = nowUptime
                return true
            }
            return false
        }

        if shouldLogSummary {
            emitDebugSummaryLogIfEnabled()
        }
        #endif
    }

    /// Records when a visualization renderer (CapsuleSpectrumHostView, Metal shader,
    /// LED meter) consumes an analyzed frame for display.
    public func recordRenderConsumed(stamp: AudioFrameTimingStamp) {
        #if DEBUG
        guard stamp.generation > 0, stamp.analysisFinishedMach > 0 else { return }
        let renderMach = nowMach()
        let renderWait = deltaMs(from: stamp.analysisFinishedMach, to: renderMach)
        let endToEnd = deltaMs(from: stamp.callbackHostTimeMach, to: renderMach)
            ?? deltaMs(from: stamp.analysisEnteredMach, to: renderMach)

        state.withLock { s in
            // Only measure each analyzed generation once (first renderer to pick it up).
            guard stamp.generation > s.lastRenderedGeneration else { return }
            s.lastRenderedGeneration = stamp.generation
            if let renderWait { s.renderWait.append(renderWait) }
            if let endToEnd { s.endToEnd.append(endToEnd) }
        }
        #endif
    }

    public func recordCoalescedFrame() {
        #if DEBUG
        state.withLock { s in
            s.coalescedFrames &+= 1
        }
        #endif
    }

    func snapshot() -> AudioPipelineLatencySnapshot {
        let output = CoreAudioProcessTapEngine.defaultOutputDeviceSummary()
        let rssMB = Self.currentResidentMemoryMB()
        return state.withLock { s in
            AudioPipelineLatencySnapshot(
                sourceLabel: s.sourceLabel,
                sampleRate: s.sampleRate,
                callbackFrames: s.callbackFrames,
                tapToCallback: s.tapToCallback.stats(),
                transport: s.transport.stats(),
                analysis: s.analysis.stats(),
                internalTotal: s.internalTotal.stats(),
                renderWait: s.renderWait.stats(),
                endToEnd: s.endToEnd.stats(),
                overrunDrops: s.overrunDrops,
                staleSkippedFrames: s.staleSkippedFrames,
                coalescedFrames: s.coalescedFrames,
                spikeCountOver10Ms: s.spikeCountOver10Ms,
                residentMemoryMB: rssMB,
                outputDeviceName: output.name,
                outputHALRelayMs: output.latencyMs
            )
        }
    }

    #if DEBUG
    private func emitDebugSummaryLogIfEnabled() {
        let snap = snapshot()
        guard snap.internalTotal.sampleCount > 0 else { return }
        let verboseEnv = ProcessInfo.processInfo.environment["KMGCCC_AUDIO_LATENCY_DEBUG"] == "1"
        guard verboseEnv || LogConfig.perfDebugEnabled else { return }

        let message = String(
            format: "[AudioLatency] src=%@ fs=%.0fHz buf=%d dev=%@(hal=%.1fms) | transport P50=%.2f P95=%.2f max=%.2fms | dsp P50=%.2f P95=%.2f max=%.2fms | internal(cb->dsp) P50=%.2f P95=%.2f max=%.2fms spikes>10ms=%llu | renderWait P50=%.2f P95=%.2fms | e2e P50=%.2f P95=%.2fms | drops(overrun=%llu stale=%llu coal=%llu) rss=%.1fMB",
            snap.sourceLabel,
            snap.sampleRate,
            snap.callbackFrames,
            snap.outputDeviceName,
            snap.outputHALRelayMs,
            snap.transport.p50Ms, snap.transport.p95Ms, snap.transport.maxMs,
            snap.analysis.p50Ms, snap.analysis.p95Ms, snap.analysis.maxMs,
            snap.internalTotal.p50Ms, snap.internalTotal.p95Ms, snap.internalTotal.maxMs,
            snap.spikeCountOver10Ms,
            snap.renderWait.p50Ms, snap.renderWait.p95Ms,
            snap.endToEnd.p50Ms, snap.endToEnd.p95Ms,
            snap.overrunDrops, snap.staleSkippedFrames, snap.coalescedFrames,
            snap.residentMemoryMB
        )
        Log.info(message, category: .audio)
    }
    #endif

    static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
