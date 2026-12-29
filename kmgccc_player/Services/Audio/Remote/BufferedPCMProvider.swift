//
//  BufferedPCMProvider.swift
//  kmgccc_player
//
//  Audio that is decoded ahead on a thread of its own, for songs that are
//  still arriving. The renderer's queue only ever takes what is ready.
//

import AVFoundation
import Foundation

/// The bytes of a song that may still be on their way. Reads wait for them.
nonisolated protocol AudioByteSource: AnyObject, Sendable {
    func length() throws -> Int64
    /// Up to `count` bytes at `offset`; 0 only at the end.
    func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count: Int) throws -> Int
    /// Ends the reads that are waiting, and every later one until `resumeReading`.
    func interruptReading()
    func resumeReading()
    /// Ends every read for good.
    func close()
    /// Every byte is here.
    var isComplete: Bool { get }
    var receivedBytes: Int64 { get }
    /// Holds the download back; what is here can still be read.
    func setPaused(_ paused: Bool)
}

/// A song the server converts while sending it. It comes in order from the
/// second asked for, so a place far ahead is asked for anew.
nonisolated struct ConvertedAudio: Sendable {
    /// At most; what arrived reaches at least as far as this tells.
    let bytesPerSecond: Double
    /// Starts another conversion at that second of the song.
    let from: @Sendable (_ second: Int) throws -> any AudioByteSource
}

/// What the decoder library reads from. Its own error codes do not say what
/// went wrong with the source, and some formats end quietly where reading
/// failed, so the failure is kept here. Used on the decoding thread alone.
nonisolated final class DecoderByteStream: @unchecked Sendable {
    let source: any AudioByteSource
    var failure: (any Error)?
    private(set) var usesDurationHint = false

    /// The first bytes, up to `count`, waiting for them.
    func beginning(_ count: Int) throws -> Data {
        var data = Data(count: count), got = 0
        while got < count {
            let read = try data.withUnsafeMutableBytes { try source.read(at: Int64(got), into: $0.baseAddress! + got, count: count - got) }
            guard read > 0 else { break }
            got += read
        }
        return data.prefix(got)
    }

    init(_ source: any AudioByteSource) { self.source = source }

    /// `kmg_audio_stream`.
    private struct Description {
        var context: UnsafeMutableRawPointer
        var read: @convention(c) (UnsafeMutableRawPointer?, Int64, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
        var size: Int64
    }

    /// Waits for the start of the song.
    func openDecoder(streamDuration: Double = 0) throws -> NativeAudioPCMProvider {
        do {
            // Live encoders may not know their final byte count. If the
            // library also lacks a duration, wait for the real length.
            // Below zero: a missing length may be counted, nothing has to arrive.
            let hint = streamDuration.isFinite && streamDuration > 0 ? streamDuration : source.isComplete ? -1 : 0
            usesDurationHint = hint > 0
            let size: Int64 = if usesDurationHint { -1 } else { try source.length() }
            return try NativeAudioPCMProvider(stream: self) { runtime in
                var description = Description(context: Unmanaged.passUnretained(self).toOpaque(), read: { context, offset, buffer, count in
                    guard let context, let buffer else { return -1 }
                    let stream = Unmanaged<DecoderByteStream>.fromOpaque(context).takeUnretainedValue()
                    do { return Int32(try stream.source.read(at: offset, into: buffer, count: Int(count))) }
                    catch {
                        stream.failure = error
                        return -1
                    }
                }, size: size)
                return runtime.openStream(&description, hint)
            }
        } catch { throw failure ?? error }
    }
}

/// Decodes ahead of the renderer and keeps a little of what was played, so
/// that changing an effect can read it again.
nonisolated final class BufferedPCMProvider: RendererPCMProvider, @unchecked Sendable {
    static let secondsAhead = 10.0
    static let secondsBehind = 5.0

    let info: AudioDecoderInfo
    let sourceChannelCount: Int
    let sourceSampleRate: Double
    let sourceDSPFormat: DSPAudioFormat
    var hasVariableLength: Bool { info.estimatedFrames == true }
    var totalFrames: AVAudioFramePosition { hasVariableLength ? buffer.frameCount : info.frames }
    let mayWait = true
    private let buffer: DecodeBuffer

    /// `decoder` stands at the start of the song and belongs to the decoding
    /// thread from here on.
    init(decoder: NativeAudioPCMProvider, stream: DecoderByteStream, conversion: ConvertedAudio? = nil) {
        info = decoder.info
        sourceChannelCount = decoder.sourceChannelCount
        sourceSampleRate = decoder.sourceSampleRate
        sourceDSPFormat = decoder.sourceDSPFormat
        buffer = DecodeBuffer(decoder: decoder, stream: stream, conversion: conversion)
        buffer.startDecoding()
    }

    deinit { buffer.close() }

    /// What can be taken without waiting.
    var bufferedFrames: Range<AVAudioFramePosition> { buffer.frames }

    /// What can be played without more from the server, or while the song is
    /// arriving, what has been decoded.
    var playableFrames: Range<AVAudioFramePosition> { buffer.playable }

    /// All that is needed from here on has arrived.
    var isComplete: Bool { buffer.isComplete }

    /// Holds the download back.
    func setPaused(_ paused: Bool) { buffer.setPaused(paused) }

    /// Stops decoding and lets go of the source.
    func close() { buffer.close() }

    func readiness(at position: AVAudioFramePosition, frames: AVAudioFramePosition) -> RendererPCMReadiness {
        buffer.readiness(at: position, frames: frames)
    }

    func nextChunk(maxFrames: AVAudioFrameCount) throws -> CanonicalPCM? {
        try buffer.take(at: nil, frames: Int(maxFrames))
    }

    func peekChunk(at position: AVAudioFramePosition, maxFrames: AVAudioFrameCount,
                   restoringTo restorePosition: AVAudioFramePosition) throws -> CanonicalPCM? {
        let pcm = try buffer.take(at: position, frames: Int(maxFrames))
        buffer.move(to: restorePosition)
        return pcm
    }

    func seek(to position: AVAudioFramePosition) throws {
        guard position >= 0, position <= totalFrames else { throw AudioDecodingError.invalidRange }
        buffer.move(to: position)
    }
}

/// `@unchecked Sendable`: `decoder`, `conversion`, `opening`, `isUnchecked` and
/// `stream.failure` belong to the decoding thread, which alone replaces `stream` and `origin`; every
/// other `var` is guarded by `condition`, and so are those two elsewhere.
private nonisolated final class DecodeBuffer: @unchecked Sendable {
    struct NotReady: Error {}

    private static let blockFrames = 8192

    /// The first part of a song, to tell whether a server starts over instead
    /// of beginning where it was asked to.
    private static let comparedBytes = 64 * 1024
    /// Waiting for this many bytes costs less than a new conversion.
    private static let awaitedBytes = 512.0 * 1024

    /// `nil` until what the last jump asked for can be decoded.
    private var decoder: NativeAudioPCMProvider?
    private var conversion: ConvertedAudio?
    private var stream: DecoderByteStream
    /// Where in the song `stream` begins.
    private var origin: Int64 = 0
    /// How the song begins, and whether `stream` still has to be told from it.
    private var opening: Data?
    private var isUnchecked = false
    private var paused = false
    private let channels: Int
    private let rate: Double
    private var total: Int64
    private let roundingAllowance: Int64
    private var endResolved: Bool
    var frameCount: Int64 { condition.withLock { total } }
    private let ahead: Int64
    private let behind: Int64
    /// Decoding on to a place this close costs less than jumping there.
    private let nearby: Int64

    private let condition = NSCondition()
    /// Without gaps, from `start` to `end`.
    private var blocks: [CanonicalPCM] = []
    private var start: Int64 = 0
    private var end: Int64 = 0
    /// Where the renderer reads next.
    private var cursor: Int64 = 0
    /// Counts the jumps the decoder has been asked to make.
    private var jumps = 0
    /// The jump it works on.
    private var done = 0
    private var failure: (any Error)?
    private var closed = false

    init(decoder: NativeAudioPCMProvider, stream: DecoderByteStream, conversion: ConvertedAudio?) {
        self.decoder = decoder
        self.stream = stream
        self.conversion = conversion
        total = decoder.totalFrames
        channels = decoder.sourceChannelCount
        rate = decoder.sourceSampleRate
        roundingAllowance = Int64(rate * 1.1)
        endResolved = decoder.info.estimatedFrames != true
        // Effects may look further ahead than ten seconds at very low rates.
        ahead = Int64(max(rate * BufferedPCMProvider.secondsAhead,
                          rate * 3 + Double(RendererDSPLookahead.maximumFrames(sampleRate: rate) + 4 * Self.blockFrames)))
        behind = Int64(rate * BufferedPCMProvider.secondsBehind)
        nearby = Int64(rate)
    }

    func startDecoding() {
        let thread = Thread { self.decode() }
        thread.name = "remote-audio-decode"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func close() {
        condition.withLock {
            closed = true
            blocks = []
            condition.broadcast()
            stream.source.close()
        }
    }

    func setPaused(_ paused: Bool) {
        condition.withLock {
            self.paused = paused
            stream.source.setPaused(paused)
        }
    }

    // MARK: Renderer's queue

    var frames: Range<Int64> { condition.withLock { start..<end } }
    var isComplete: Bool { condition.withLock { stream.source.isComplete } }
    var playable: Range<Int64> { condition.withLock { stream.source.isComplete ? min(origin, total)..<total : start..<end } }

    func readiness(at position: Int64, frames: Int64) -> RendererPCMReadiness {
        condition.withLock {
            guard position < total else { return .ended }
            if position >= start, min(position + frames, total) <= end { return .ready }
            return failure.map { .failed($0) } ?? .waiting
        }
    }

    /// Moves the cursor when no position is given.
    func take(at position: Int64?, frames: Int) throws -> CanonicalPCM? {
        try condition.withLock {
            let from = position ?? cursor
            let count = Int(min(Int64(frames), total - from))
            guard count > 0 else { return nil }
            guard from >= start, from < end else { throw failure ?? NotReady() }
            var parts: [CanonicalPCM] = []
            var missing = min(count, Int(end - from))
            let taken = missing
            var blockStart = start
            for block in blocks where missing > 0 {
                let offset = Int(max(0, from - blockStart))
                blockStart += Int64(block.frames)
                guard offset < block.frames else { continue }
                let part = offset == 0 && block.frames <= missing ? block : block.slice(frameOffset: offset, frameCount: missing)
                parts.append(part)
                missing -= part.frames
            }
            if position == nil {
                cursor = from + Int64(taken)
                forgetPlayed()
                condition.broadcast()
            }
            if parts.count == 1 { return parts[0] }
            return CanonicalPCM(frames: taken, channelCount: parts[0].channelCount, sampleRate: parts[0].sampleRate,
                                data: parts.flatMap(\.data))
        }
    }

    func move(to position: Int64) {
        condition.withLock {
            guard !closed else { return }
            cursor = position
            if position < start || position > end + nearby {
                blocks = []
                // Seeking into a rounded-up last second must still find the
                // real EOF, even if the requested position is already past it.
                start = endResolved ? position : min(position, max(0, total - roundingAllowance))
                end = start
                failure = nil
                jumps += 1
                // The decoder may be waiting for bytes nobody needs any more.
                // It lets reads through again under this same lock.
                stream.source.interruptReading()
            }
            condition.broadcast()
        }
    }

    private func forgetPlayed() {
        while let first = blocks.first, start + Int64(first.frames) < cursor - behind {
            blocks.removeFirst()
            start += Int64(first.frames)
        }
    }

    // MARK: Decoding thread

    private func decode() {
        while true {
            condition.lock()
            while !closed, jumps == done, failure != nil || end >= total || end - cursor >= ahead { condition.wait() }
            guard !closed else { return condition.unlock() }
            let jump = jumps != done, position = end
            done = jumps
            if jump { stream.source.resumeReading() }
            condition.unlock()

            let result = Result { try block(at: position, afterJump: jump) }
            condition.withLock {
                guard jumps == done, !closed else { return }
                switch result {
                case .success(let (block, songEnd)):
                    if let block {
                        blocks.append(block)
                        end += Int64(block.frames)
                    }
                    if let songEnd {
                        total = songEnd
                        endResolved = true
                    } else if !endResolved, end >= total {
                        // Longer than estimated, by how much is not known yet.
                        total = end + Int64(rate * BufferedPCMProvider.secondsAhead)
                    }
                case .failure(let error):
                    failure = error
                }
            }
        }
    }

    /// Moves on to another conversion when `position` lies before this one or
    /// far beyond what has arrived of it.
    private func findStream(for position: Int64) throws {
        let source = stream.source
        if let conversion {
            let bytes = Double(position - origin) / rate * conversion.bytesPerSecond
            if position < origin || !source.isComplete && bytes > Double(source.receivedBytes) + Self.awaitedBytes {
                // A second early, so that the decoder has settled at `position`.
                let second = max(0, Int(Double(position) / rate) - 1)
                if opening == nil { opening = try stream.beginning(Int(min(Int64(Self.comparedBytes), source.receivedBytes))) }
                try replaceStream(try conversion.from(second), from: Int64(Double(second) * rate))
                isUnchecked = second > 0
            }
        }
        if isUnchecked, let opening {
            if try stream.beginning(opening.count) == opening {
                // It began at the start again. All that is left is to wait.
                conversion = nil
                condition.withLock { origin = 0 }
            }
            isUnchecked = false
        }
        guard decoder == nil else { return }
        let opened = try stream.openDecoder(streamDuration: Double(total - origin) / rate)
        guard opened.sourceSampleRate == rate, opened.sourceChannelCount == channels else { throw RemoteAudioError.unplayable }
        decoder = opened
    }

    private func replaceStream(_ source: any AudioByteSource, from position: Int64) throws {
        try condition.withLock {
            // Another jump may have come meanwhile; its reads must not wait for this.
            guard !closed, jumps == done else {
                source.close()
                throw RemoteAudioError.unplayable
            }
            stream.source.close()
            stream = DecoderByteStream(source)
            origin = position
            decoder = nil
            source.setPaused(paused)
        }
    }

    /// With the end of the song when it turns out to be other than estimated.
    private func block(at position: Int64, afterJump: Bool) throws -> (CanonicalPCM?, Int64?) {
        guard position < total else { throw AudioDecodingError.invalidRange }
        do {
            if afterJump {
                try findStream(for: position)
                stream.failure = nil
            }
            guard let decoder else { throw stream.failure ?? RemoteAudioError.unplayable }
            if afterJump { try decoder.seek(to: position - origin) }
            // The renderer must never see an apparently complete last
            // block until the decoder has checked for a fractional tail.
            let remaining = total - position
            let wanted = !endResolved && remaining <= Self.blockFrames
                ? remaining + roundingAllowance + 1
                : min(Int64(Self.blockFrames), remaining)
            let pcm = try decoder.nextChunk(maxFrames: AVAudioFrameCount(wanted))
            // Audio cut short by a lost connection is not the end of the song.
            if let failure = stream.failure { throw failure }
            if !endResolved {
                let received = Int64(pcm?.frames ?? 0)
                // Half of a conversion looks like a short song. A whole file
                // of the announced size ends where its audio ends.
                let isWholeFile = !stream.usesDurationHint
                guard isWholeFile || received < wanted || received <= remaining else { throw RemoteAudioError.unplayable }
                if received < wanted {
                    let songEnd = isWholeFile ? decoder.reachedEnd.map { $0 + origin } ?? position + received : position + received
                    guard songEnd > 0, isWholeFile || remaining - received <= roundingAllowance else {
                        throw RemoteAudioError.unplayable
                    }
                    return (pcm, songEnd)
                }
            }
            if let pcm, pcm.frames > 0 { return (pcm, nil) }
            // A server may end a chunked response cleanly after an encoder
            // failure. Allow for a rounded library duration, not a silent tail.
            if stream.usesDurationHint, total - position > Int64(rate * 1.1) {
                throw RemoteAudioError.unplayable
            }
            // The announced length was an estimate and the song is shorter.
            return (CanonicalPCM(frames: Int(wanted), channelCount: channels, sampleRate: rate,
                                 data: [Float](repeating: 0, count: Int(wanted) * channels)), nil)
        } catch { throw stream.failure ?? error }
    }
}
