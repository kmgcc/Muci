//
//  LoudnessMeasurer.swift
//  kmgccc_player
//
//  Measures the loudness of one audio file, or one segment of it, by
//  decoding the range playback uses.
//

import AVFoundation
import CryptoKit
import Foundation
import MuciFoundation

public nonisolated enum LoudnessMeasurer {
    public struct Outcome: Sendable {
        public let record: LoudnessTrackRecord
        let failure: String?
    }

    private static let decodeChunkFrames: AVAudioFrameCount = 32_768
    /// A decode that ends before this share of the declared length is a
    /// failure rather than a short tail.
    public static let minimumDecodedShare = 0.9

    public static func fileIdentity(for url: URL, selection: AudioMediaSelection? = nil) throws -> LoudnessFileIdentity {
        let standardizedURL = url.standardizedFileURL
        let values = try standardizedURL.resourceValues(forKeys: [
            .fileSizeKey,
            .contentModificationDateKey,
            .fileResourceIdentifierKey,
        ])
        guard let fileSize = values.fileSize,
              let modificationDate = values.contentModificationDate else {
            throw CocoaError(.fileReadUnknown)
        }
        let time = modificationDate.timeIntervalSince1970 * 1_000_000_000
        guard time.isFinite, time >= Double(Int64.min), time <= Double(Int64.max) else {
            throw CocoaError(.fileReadUnknown)
        }
        let selectionKey = selection.map { "|\($0.logicalKey)|\($0.start)|\($0.length)|\($0.timeScale)" } ?? ""
        let digest = SHA256.hash(data: Data((standardizedURL.path + selectionKey).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return LoudnessFileIdentity(
            pathDigest: digest,
            resourceIdentifier: values.fileResourceIdentifier.map { String(describing: $0) },
            fileSize: Int64(fileSize),
            modificationTimeNanoseconds: Int64(time.rounded())
        )
    }

    /// One sequential decode of the playback frame range. Pause and cancel
    /// are honored between decode chunks; progress is reported at most four
    /// times a second.
    public static func measure(
        trackID: UUID,
        url: URL,
        identity: LoudnessFileIdentity,
        selection: AudioMediaSelection?,
        playbackAACGaplessTrimEnabled: Bool,
        checkpoint: @Sendable () async throws -> Void,
        progress: @escaping @Sendable (LoudnessAnalysisPhase, Double?) -> Void
    ) async throws -> Outcome {
        try await checkpoint()
        progress(.readingTags, nil)
        var metadata = await readMetadata(from: url)
        try await checkpoint()

        var measurement: LoudnessMeasurement?
        var failure: String?
        do {
            let audioFile = try AudioDecoderFactory.open(url, selection: selection)
            let dspFormat = audioFile.provider.sourceDSPFormat
            guard dspFormat.channelCount > 0, dspFormat.channelCount <= 64 else {
                throw LoudnessScanError.unsupportedChannelCount
            }
            let range = AACDecodedFrameRange.resolve(metadata: selection == nil ? AACGaplessMetadata.read(url: url) : nil,
                decodedFrames: audioFile.length, enabled: playbackAACGaplessTrimEnabled)
            audioFile.framePosition = range.startingFrame
            let endFrame = range.startingFrame + range.frameCount
            let analyzer = LoudnessAnalyzer(format: dspFormat)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: audioFile.processingFormat,
                frameCapacity: decodeChunkFrames
            ) else {
                throw LoudnessScanError.bufferAllocationFailed
            }

            progress(.analyzing, 0)
            var lastReport = ProcessInfo.processInfo.systemUptime
            var decoderStoppedEarly = false
            while audioFile.framePosition < endFrame {
                try await checkpoint()
                let remaining = endFrame - audioFile.framePosition
                let requestedFrames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), remaining))
                guard requestedFrames > 0 else { break }
                do {
                    try audioFile.read(into: buffer, frameCount: requestedFrames)
                } catch {
                    // A damaged tail ends decoding the same way it ends playback.
                    decoderStoppedEarly = true
                    break
                }
                let frameCount = Int(buffer.frameLength)
                guard frameCount > 0 else {
                    decoderStoppedEarly = true
                    break
                }
                guard let channelData = buffer.floatChannelData else {
                    throw LoudnessScanError.floatPCMUnavailable
                }
                analyzer.append(channelData: UnsafePointer(channelData), frameCount: frameCount)
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastReport >= 0.25, range.frameCount > 0 {
                    lastReport = now
                    progress(.analyzing, Double(analyzer.receivedFrames) / Double(range.frameCount))
                }
            }
            var result = analyzer.finish(playbackAACGaplessTrimEnabled: playbackAACGaplessTrimEnabled)
            let analyzedFrames = result.analyzedFrameCount
            // The declared length is an estimate for VBR MP3 and can overstate
            // files with a damaged tail; decoding usually ends a fraction of a
            // second early. What decodes is what plays, so it is measured,
            // unless most of the file is missing.
            if analyzedFrames < range.frameCount {
                guard Double(analyzedFrames) >= Double(range.frameCount) * Self.minimumDecodedShare else {
                    throw LoudnessScanError.incompleteDecodedRange
                }
                result.diagnostics.append(DSPDiagnostic(
                    code: "audio.loudnessDecodedShort",
                    message: "Decoding ended \(range.frameCount - analyzedFrames) frame(s) before the declared length"
                        + (decoderStoppedEarly ? " at end of stream." : "."),
                    fieldPath: "loudness.analysisFrameRange"
                ))
            }
            result.validStartFrame = range.startingFrame
            result.validEndFrame = range.startingFrame + analyzedFrames
            result.analysisFrameRange = "renderer-decoded-range-v2"
            if range.reason != "fullFile" && !range.isTrimmed {
                result.diagnostics.append(DSPDiagnostic(code: "audio.loudnessTrimFallback",
                    message: "AAC crop metadata did not match the decoded range; playback and analysis use the complete decoded file.",
                    fieldPath: "loudness.analysisFrameRange"))
            }
            measurement = result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            failure = "音频无法解码，未能测量响度。"
            Log.warning(
                "[Loudness] decode failed track=\(trackID) file=\(url.lastPathComponent) error=\(error.localizedDescription)",
                category: .audio
            )
            metadata.diagnostics.append(DSPDiagnostic(
                code: "audio.loudnessDecodeFailed",
                message: "Decoded PCM was unavailable for loudness measurement: \(error.localizedDescription)",
                fieldPath: "loudness.measurement",
                retryable: true
            ))
        }

        return Outcome(
            record: LoudnessTrackRecord(
                id: trackID,
                cacheRecordVersion: LoudnessTrackRecord.currentCacheRecordVersion,
                metadataParserVersion: LoudnessMetadata.currentParserVersion,
                playbackAACGaplessTrimEnabled: playbackAACGaplessTrimEnabled,
                fileIdentity: identity,
                measurement: measurement,
                metadata: metadata,
                analyzedAt: Date()
            ),
            failure: failure
        )
    }

    private static func readMetadata(from url: URL) async -> LoudnessMetadata {
        let asset = AVURLAsset(url: url)
        var tags: [LoudnessMetadataTag] = []
        var readFailed = false
        do {
            let formats = try await asset.load(.availableMetadataFormats)
            for format in formats {
                try Task.checkCancellation()
                let items = try await asset.loadMetadata(for: format)
                for item in items {
                    guard let key = item.identifier?.rawValue
                            ?? (item.key as? String)
                            ?? item.commonKey?.rawValue else { continue }
                    let stringValue = try? await item.load(.stringValue)
                    let value: String?
                    if let stringValue {
                        value = stringValue
                    } else {
                        value = (try? await item.load(.numberValue))?.stringValue
                    }
                    guard let value else { continue }
                    tags.append(LoudnessMetadataTag(key: key, value: value))
                }
            }
        } catch is CancellationError {
            return .empty
        } catch {
            readFailed = true
        }
        let metadata = LoudnessMetadataParser.parse(tags: tags, containerHint: containerHint(for: url))
        guard readFailed else { return metadata }
        var result = metadata
        result.diagnostics.append(DSPDiagnostic(
            code: "audio.loudnessMetadataReadFailed",
            message: "Container normalization metadata could not be read; the PCM scan remains authoritative.",
            fieldPath: "loudness.metadata",
            retryable: true
        ))
        return result
    }

    private static func containerHint(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "opus": return "opus"
        case "mp3", "flac", "wav", "wave", "aif", "aiff", "m4a", "mp4", "caf":
            return url.pathExtension.lowercased()
        default:
            return "unknown"
        }
    }
}

private nonisolated enum LoudnessScanError: LocalizedError {
    case incompleteDecodedRange
    case unsupportedChannelCount
    case bufferAllocationFailed
    case floatPCMUnavailable

    var errorDescription: String? {
        switch self {
        case .incompleteDecodedRange:
            "The decoder ended before the complete playback frame range was measured."
        case .unsupportedChannelCount:
            "The decoded source channel count is outside the supported bounded range."
        case .bufferAllocationFailed:
            "A bounded PCM analysis buffer could not be allocated."
        case .floatPCMUnavailable:
            "The decoder did not provide planar Float32 PCM."
        }
    }
}
