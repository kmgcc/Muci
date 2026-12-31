//
//  LockFreeAudioRingBuffer.swift
//  myPlayer2
//
//  Wait-free single-producer / single-consumer ring buffer for real-time
//  Core Audio Process Tap callbacks. Performs zero heap allocations, zero
//  locks, and zero Objective-C/Swift runtime messaging on the audio thread.
//

import CoreAudio
import Foundation
import Synchronization

nonisolated struct TapRingDrainResult: Sendable {
    let framesRead: Int
    let skippedFrames: UInt64
    let callbackHostTimeMach: UInt64
    let inputSampleHostTimeMach: UInt64
    let peak: Float
}

public nonisolated struct TapRingTelemetrySnapshot: Sendable {
    public let totalCallbacks: UInt64
    let totalFramesWritten: UInt64
    let overrunDrops: UInt64
    public let nonZeroCallbacks: UInt64
    let lastCallbackFrames: Int
    public let lastPeak: Float
    let lastCallbackHostTimeMach: UInt64
    let lastInputSampleHostTimeMach: UInt64
}

/// Pre-allocated power-of-two SPSC ring buffer storing mono Float32 PCM.
///
/// Producer (Core Audio real-time IOProc thread):
/// - Calls `write(bufferList:format:hostTimeMach:inputSampleHostTimeMach:)`
///   or `writeMonoFloat32(_:count:hostTimeMach:inputSampleHostTimeMach:)`.
/// - Never blocks or allocates. If the consumer lags behind, older unread
///   frames are overwritten cleanly and counted in `overrunDrops`.
///
/// Consumer (dedicated audio analysis drain thread):
/// - Calls `drainLatest(into:maxFrames:)`.
/// - If more than `maxFrames` are queued, drops stale older samples and
///   copies only the newest `maxFrames` so latency never accumulates.
public nonisolated final class LockFreeAudioRingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>

    private let writeCursor = Atomic<Int>(0)
    private let readCursor = Atomic<Int>(0)

    // Lock-free RT callback metadata read by the analysis & diagnostics threads.
    private let lastCallbackHostTimeMach = Atomic<UInt64>(0)
    private let lastInputSampleHostTimeMach = Atomic<UInt64>(0)
    private let lastCallbackFrames = Atomic<Int>(0)
    private let totalCallbacks = Atomic<UInt64>(0)
    private let totalFramesWritten = Atomic<UInt64>(0)
    private let overrunDrops = Atomic<UInt64>(0)
    private let nonZeroCallbacks = Atomic<UInt64>(0)
    private let lastPeakBits = Atomic<UInt32>(0)

    /// Threshold above which a callback is considered non-silent real audio.
    /// `-114 dBFS` is well below audible music noise floor while ignoring exact 0.0.
    public static let nonZeroPeakThreshold: Float = 2e-6

    init(minimumCapacity: Int = 16_384) {
        let clamped = max(1024, minimumCapacity)
        var pow2 = 1
        while pow2 < clamped {
            pow2 <<= 1
        }
        self.capacity = pow2
        self.mask = pow2 - 1
        let ptr = UnsafeMutablePointer<Float>.allocate(capacity: pow2)
        ptr.initialize(repeating: 0, count: pow2)
        self.storage = ptr
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    /// Resets cursors and telemetry when the tap is stopped (not concurrent with RT writes).
    func reset() {
        writeCursor.store(0, ordering: .releasing)
        readCursor.store(0, ordering: .releasing)
        lastCallbackHostTimeMach.store(0, ordering: .relaxed)
        lastInputSampleHostTimeMach.store(0, ordering: .relaxed)
        lastCallbackFrames.store(0, ordering: .relaxed)
        totalCallbacks.store(0, ordering: .relaxed)
        totalFramesWritten.store(0, ordering: .relaxed)
        overrunDrops.store(0, ordering: .relaxed)
        nonZeroCallbacks.store(0, ordering: .relaxed)
        lastPeakBits.store(0, ordering: .relaxed)
        storage.initialize(repeating: 0, count: capacity)
    }

    func telemetrySnapshot() -> TapRingTelemetrySnapshot {
        TapRingTelemetrySnapshot(
            totalCallbacks: totalCallbacks.load(ordering: .relaxed),
            totalFramesWritten: totalFramesWritten.load(ordering: .relaxed),
            overrunDrops: overrunDrops.load(ordering: .relaxed),
            nonZeroCallbacks: nonZeroCallbacks.load(ordering: .relaxed),
            lastCallbackFrames: lastCallbackFrames.load(ordering: .relaxed),
            lastPeak: Float(bitPattern: lastPeakBits.load(ordering: .relaxed)),
            lastCallbackHostTimeMach: lastCallbackHostTimeMach.load(ordering: .acquiring),
            lastInputSampleHostTimeMach: lastInputSampleHostTimeMach.load(ordering: .acquiring)
        )
    }

    // MARK: - Producer (Real-Time Audio Thread Safe)

    /// Extracts mono Float32 PCM directly from a Core Audio `AudioBufferList`
    /// without allocating or blocking. Handles Float32, Float64, Int16, Int32,
    /// interleaved or non-interleaved, and arbitrary channel counts.
    @discardableResult
    func write(
        bufferList: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription,
        hostTimeMach: UInt64,
        inputSampleHostTimeMach: UInt64
    ) -> Int {
        let bufferCount = Int(bufferList.pointee.mNumberBuffers)
        guard bufferCount > 0 else { return 0 }

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bitsPerChannel = Int(format.mBitsPerChannel)

        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard let firstBuffer = buffers.first,
              let firstData = firstBuffer.mData,
              firstBuffer.mDataByteSize > 0 else {
            return 0
        }

        let bytesPerSample = max(1, bitsPerChannel / 8)
        let channelsPerBuffer = max(1, Int(firstBuffer.mNumberChannels))
        let frameCount: Int
        if isNonInterleaved {
            frameCount = Int(firstBuffer.mDataByteSize) / bytesPerSample
        } else {
            let bytesPerFrame = max(bytesPerSample * channelsPerBuffer, Int(format.mBytesPerFrame))
            frameCount = bytesPerFrame > 0 ? Int(firstBuffer.mDataByteSize) / bytesPerFrame : 0
        }
        guard frameCount > 0 else { return 0 }

        // If an unusually huge callback exceeds ring capacity, keep only the newest tail.
        let startFrame = frameCount > capacity ? (frameCount - capacity) : 0
        let framesToWrite = frameCount - startFrame

        var cursor = writeCursor.load(ordering: .relaxed)
        let currentRead = readCursor.load(ordering: .acquiring)
        let used = cursor &- currentRead
        if used + framesToWrite > capacity {
            let overflow = (used + framesToWrite) - capacity
            _ = overrunDrops.wrappingAdd(UInt64(overflow), ordering: .relaxed)
            // Advance read cursor past overwritten region so consumer sees coherent newest data.
            _ = readCursor.compareExchange(
                expected: currentRead,
                desired: currentRead &+ overflow,
                ordering: .acquiringAndReleasing
            )
        }

        var peak: Float = 0

        if isFloat && bitsPerChannel == 32 {
            if isNonInterleaved || bufferCount > 1 {
                peak = writeNonInterleavedFloat32(
                    buffers: buffers,
                    bufferCount: bufferCount,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            } else {
                let src = firstData.assumingMemoryBound(to: Float.self)
                peak = writeInterleavedFloat32(
                    src: src,
                    channels: channelsPerBuffer,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            }
        } else if isFloat && bitsPerChannel == 64 {
            if isNonInterleaved || bufferCount > 1 {
                peak = writeNonInterleavedFloat64(
                    buffers: buffers,
                    bufferCount: bufferCount,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            } else {
                let src = firstData.assumingMemoryBound(to: Double.self)
                peak = writeInterleavedFloat64(
                    src: src,
                    channels: channelsPerBuffer,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            }
        } else if isSignedInt && bitsPerChannel == 16 {
            if isNonInterleaved || bufferCount > 1 {
                peak = writeNonInterleavedInt16(
                    buffers: buffers,
                    bufferCount: bufferCount,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            } else {
                let src = firstData.assumingMemoryBound(to: Int16.self)
                peak = writeInterleavedInt16(
                    src: src,
                    channels: channelsPerBuffer,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            }
        } else if isSignedInt && bitsPerChannel == 32 {
            if isNonInterleaved || bufferCount > 1 {
                peak = writeNonInterleavedInt32(
                    buffers: buffers,
                    bufferCount: bufferCount,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            } else {
                let src = firstData.assumingMemoryBound(to: Int32.self)
                peak = writeInterleavedInt32(
                    src: src,
                    channels: channelsPerBuffer,
                    startFrame: startFrame,
                    framesToWrite: framesToWrite,
                    cursor: &cursor
                )
            }
        } else {
            return 0
        }

        // Publish timestamps & telemetry BEFORE releasing writeCursor so consumer sees matching metadata.
        lastCallbackHostTimeMach.store(hostTimeMach, ordering: .relaxed)
        lastInputSampleHostTimeMach.store(inputSampleHostTimeMach, ordering: .relaxed)
        lastCallbackFrames.store(framesToWrite, ordering: .relaxed)
        lastPeakBits.store(peak.bitPattern, ordering: .relaxed)
        _ = totalCallbacks.wrappingAdd(1, ordering: .relaxed)
        _ = totalFramesWritten.wrappingAdd(UInt64(framesToWrite), ordering: .relaxed)
        if peak > Self.nonZeroPeakThreshold {
            _ = nonZeroCallbacks.wrappingAdd(1, ordering: .relaxed)
        }

        writeCursor.store(cursor, ordering: .releasing)
        return framesToWrite
    }

    /// Direct mono Float32 write helper (useful for tests and mono sources).
    @discardableResult
    func writeMonoFloat32(
        _ samples: UnsafePointer<Float>,
        count: Int,
        hostTimeMach: UInt64,
        inputSampleHostTimeMach: UInt64 = 0
    ) -> Int {
        guard count > 0 else { return 0 }
        let startFrame = count > capacity ? (count - capacity) : 0
        let framesToWrite = count - startFrame

        var cursor = writeCursor.load(ordering: .relaxed)
        let currentRead = readCursor.load(ordering: .acquiring)
        let used = cursor &- currentRead
        if used + framesToWrite > capacity {
            let overflow = (used + framesToWrite) - capacity
            _ = overrunDrops.wrappingAdd(UInt64(overflow), ordering: .relaxed)
            _ = readCursor.compareExchange(
                expected: currentRead,
                desired: currentRead &+ overflow,
                ordering: .acquiringAndReleasing
            )
        }

        let peak = writeInterleavedFloat32(
            src: samples,
            channels: 1,
            startFrame: startFrame,
            framesToWrite: framesToWrite,
            cursor: &cursor
        )

        lastCallbackHostTimeMach.store(hostTimeMach, ordering: .relaxed)
        lastInputSampleHostTimeMach.store(inputSampleHostTimeMach, ordering: .relaxed)
        lastCallbackFrames.store(framesToWrite, ordering: .relaxed)
        lastPeakBits.store(peak.bitPattern, ordering: .relaxed)
        _ = totalCallbacks.wrappingAdd(1, ordering: .relaxed)
        _ = totalFramesWritten.wrappingAdd(UInt64(framesToWrite), ordering: .relaxed)
        if peak > Self.nonZeroPeakThreshold {
            _ = nonZeroCallbacks.wrappingAdd(1, ordering: .relaxed)
        }

        writeCursor.store(cursor, ordering: .releasing)
        return framesToWrite
    }

    // MARK: - Consumer (Analysis Drain Thread)

    /// Drains newly arrived samples into `destination`. If more than `maxFrames`
    /// have accumulated, drops stale older samples and returns only the newest
    /// `maxFrames` to prevent latency accumulation.
    func drainLatest(
        into destination: UnsafeMutablePointer<Float>,
        maxFrames: Int
    ) -> TapRingDrainResult {
        guard maxFrames > 0 else {
            return TapRingDrainResult(
                framesRead: 0,
                skippedFrames: 0,
                callbackHostTimeMach: 0,
                inputSampleHostTimeMach: 0,
                peak: 0
            )
        }

        let currentWrite = writeCursor.load(ordering: .acquiring)
        var currentRead = readCursor.load(ordering: .relaxed)
        var available = currentWrite &- currentRead
        if available <= 0 {
            return TapRingDrainResult(
                framesRead: 0,
                skippedFrames: 0,
                callbackHostTimeMach: lastCallbackHostTimeMach.load(ordering: .relaxed),
                inputSampleHostTimeMach: lastInputSampleHostTimeMach.load(ordering: .relaxed),
                peak: 0
            )
        }

        // Guard against an overrun that wrapped past full capacity.
        var skipped: UInt64 = 0
        if available > capacity {
            skipped &+= UInt64(available - capacity)
            currentRead = currentWrite &- capacity
            available = capacity
        }

        if available > maxFrames {
            skipped &+= UInt64(available - maxFrames)
            currentRead = currentWrite &- maxFrames
            available = maxFrames
        }

        let startIndex = currentRead & mask
        let firstChunk = min(available, capacity - startIndex)
        destination.update(from: storage.advanced(by: startIndex), count: firstChunk)
        if firstChunk < available {
            destination.advanced(by: firstChunk).update(from: storage, count: available - firstChunk)
        }

        let cbHostTime = lastCallbackHostTimeMach.load(ordering: .relaxed)
        let inHostTime = lastInputSampleHostTimeMach.load(ordering: .relaxed)
        let peak = Float(bitPattern: lastPeakBits.load(ordering: .relaxed))

        readCursor.store(currentWrite, ordering: .releasing)

        return TapRingDrainResult(
            framesRead: available,
            skippedFrames: skipped,
            callbackHostTimeMach: cbHostTime,
            inputSampleHostTimeMach: inHostTime,
            peak: peak
        )
    }

    // MARK: - Format Conversion Loops (Zero Alloc, RT Safe)

    @inline(__always)
    private func writeInterleavedFloat32(
        src: UnsafePointer<Float>,
        channels: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        if channels == 1 {
            var idx = startFrame
            for _ in 0..<framesToWrite {
                let s = src[idx]
                storage[cursor & mask] = s
                let a = s < 0 ? -s : s
                if a > peak { peak = a }
                cursor &+= 1
                idx += 1
            }
        } else if channels == 2 {
            var idx = startFrame * 2
            for _ in 0..<framesToWrite {
                let s = (src[idx] + src[idx + 1]) * 0.5
                storage[cursor & mask] = s
                let a = s < 0 ? -s : s
                if a > peak { peak = a }
                cursor &+= 1
                idx += 2
            }
        } else {
            let invChannels = 1.0 / Float(channels)
            var base = startFrame * channels
            for _ in 0..<framesToWrite {
                var sum: Float = 0
                for ch in 0..<channels {
                    sum += src[base + ch]
                }
                let s = sum * invChannels
                storage[cursor & mask] = s
                let a = s < 0 ? -s : s
                if a > peak { peak = a }
                cursor &+= 1
                base += channels
            }
        }
        return peak
    }

    @inline(__always)
    private func writeNonInterleavedFloat32(
        buffers: UnsafeMutableAudioBufferListPointer,
        bufferCount: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        if bufferCount == 1, let p0 = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
            return writeInterleavedFloat32(
                src: p0,
                channels: max(1, Int(buffers[0].mNumberChannels)),
                startFrame: startFrame,
                framesToWrite: framesToWrite,
                cursor: &cursor
            )
        }
        if bufferCount == 2,
           let p0 = buffers[0].mData?.assumingMemoryBound(to: Float.self),
           let p1 = buffers[1].mData?.assumingMemoryBound(to: Float.self)
        {
            var idx = startFrame
            for _ in 0..<framesToWrite {
                let s = (p0[idx] + p1[idx]) * 0.5
                storage[cursor & mask] = s
                let a = s < 0 ? -s : s
                if a > peak { peak = a }
                cursor &+= 1
                idx += 1
            }
            return peak
        }

        let invCount = 1.0 / Float(bufferCount)
        var idx = startFrame
        for _ in 0..<framesToWrite {
            var sum: Float = 0
            for b in 0..<bufferCount {
                if let p = buffers[b].mData?.assumingMemoryBound(to: Float.self) {
                    sum += p[idx]
                }
            }
            let s = sum * invCount
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            idx += 1
        }
        return peak
    }

    @inline(__always)
    private func writeInterleavedFloat64(
        src: UnsafePointer<Double>,
        channels: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let invChannels = 1.0 / Double(channels)
        var base = startFrame * channels
        for _ in 0..<framesToWrite {
            var sum: Double = 0
            for ch in 0..<channels {
                sum += src[base + ch]
            }
            let s = Float(sum * invChannels)
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            base += channels
        }
        return peak
    }

    @inline(__always)
    private func writeNonInterleavedFloat64(
        buffers: UnsafeMutableAudioBufferListPointer,
        bufferCount: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let invCount = 1.0 / Double(bufferCount)
        var idx = startFrame
        for _ in 0..<framesToWrite {
            var sum: Double = 0
            for b in 0..<bufferCount {
                if let p = buffers[b].mData?.assumingMemoryBound(to: Double.self) {
                    sum += p[idx]
                }
            }
            let s = Float(sum * invCount)
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            idx += 1
        }
        return peak
    }

    @inline(__always)
    private func writeInterleavedInt16(
        src: UnsafePointer<Int16>,
        channels: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let scale: Float = 1.0 / (32_768.0 * Float(channels))
        var base = startFrame * channels
        for _ in 0..<framesToWrite {
            var sum: Float = 0
            for ch in 0..<channels {
                sum += Float(src[base + ch])
            }
            let s = sum * scale
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            base += channels
        }
        return peak
    }

    @inline(__always)
    private func writeNonInterleavedInt16(
        buffers: UnsafeMutableAudioBufferListPointer,
        bufferCount: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let scale: Float = 1.0 / (32_768.0 * Float(bufferCount))
        var idx = startFrame
        for _ in 0..<framesToWrite {
            var sum: Float = 0
            for b in 0..<bufferCount {
                if let p = buffers[b].mData?.assumingMemoryBound(to: Int16.self) {
                    sum += Float(p[idx])
                }
            }
            let s = sum * scale
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            idx += 1
        }
        return peak
    }

    @inline(__always)
    private func writeInterleavedInt32(
        src: UnsafePointer<Int32>,
        channels: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let scale: Float = 1.0 / (2_147_483_648.0 * Float(channels))
        var base = startFrame * channels
        for _ in 0..<framesToWrite {
            var sum: Float = 0
            for ch in 0..<channels {
                sum += Float(src[base + ch])
            }
            let s = sum * scale
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            base += channels
        }
        return peak
    }

    @inline(__always)
    private func writeNonInterleavedInt32(
        buffers: UnsafeMutableAudioBufferListPointer,
        bufferCount: Int,
        startFrame: Int,
        framesToWrite: Int,
        cursor: inout Int
    ) -> Float {
        var peak: Float = 0
        let scale: Float = 1.0 / (2_147_483_648.0 * Float(bufferCount))
        var idx = startFrame
        for _ in 0..<framesToWrite {
            var sum: Float = 0
            for b in 0..<bufferCount {
                if let p = buffers[b].mData?.assumingMemoryBound(to: Int32.self) {
                    sum += Float(p[idx])
                }
            }
            let s = sum * scale
            storage[cursor & mask] = s
            let a = s < 0 ? -s : s
            if a > peak { peak = a }
            cursor &+= 1
            idx += 1
        }
        return peak
    }
}
