//
//  ImportAudioFile.swift
//  kmgccc_player
//
//  What an audio file is before it enters a library: finished copying,
//  decodable, and of which format.
//

import Foundation

nonisolated enum ImportAudioFile {
    /// Size and modification date of a file. Two reads are compared to tell a
    /// finished copy from one that is still being written.
    static func fileState(_ url: URL) -> FileState? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64,
              let modifiedAt = attributes[.modificationDate] as? Date else {
            return nil
        }
        return FileState(size: size, modifiedAt: modifiedAt)
    }

    struct FileState: Equatable, Sendable {
        let size: Int64
        let modifiedAt: Date
    }

    /// Waits until two consecutive reads agree. Bounded, so a file that is
    /// genuinely unreadable is still reported instead of blocking the import.
    static func waitForFileToSettle(
        _ url: URL,
        timeout: TimeInterval = 3,
        pollInterval: UInt64 = 150_000_000
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var previous = fileState(url)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: pollInterval)
            let current = fileState(url)
            if let current, current == previous { return true }
            previous = current
        }
        return false
    }

    /// Probe the same decoder used by playback, including a small PCM read.
    /// AVAsset reporting a duration is not evidence that Core Audio can decode
    /// the media; video containers previously slipped through that shortcut.
    static func ensureAudioIsDecodable(
        _ url: URL,
        knownDuration: Double,
        selection: AudioMediaSelection? = nil
    ) throws {
        do {
            _ = try AudioDecoderFactory.probe(url, selection: selection)
        } catch {
            throw AudioImportError.undecodable(fileName: url.lastPathComponent)
        }
    }

    /// §9.2 per-location technical properties. Bit depth is only exposed for
    /// PCM streams (compressed containers report 0) and is skipped then;
    /// bitrate is estimated from file size and duration when both are known.
    static func readAudioProperties(
        for url: URL,
        durationSeconds: Double
    ) -> TrackAudioProperties? {
        guard let resource = try? AudioDecoderFactory.open(url),
              (try? resource.provider.nextChunk(maxFrames: 256)) != nil else { return nil }
        var properties = resource.info.audioProperties
        properties.format = url.pathExtension.uppercased()
        let duration = Double(resource.length) / resource.sampleRate
        if duration > 0, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            properties.bitrateKbps = Int((Double(size) * 8 / duration / 1000).rounded())
        }
        return properties
    }

    /// NCM containers expose bitrate/format/duration in their decrypted
    /// header, so the converted output's technical properties are free data.
    static func audioProperties(fromNCM metadata: NCMMetadata) -> TrackAudioProperties {
        let bitrateKbps: Int? = {
            guard metadata.bitrate > 0 else { return nil }
            return metadata.bitrate >= 1000 ? metadata.bitrate / 1000 : metadata.bitrate
        }()
        return TrackAudioProperties(
            format: metadata.format.isEmpty ? nil : metadata.format.uppercased(),
            codec: metadata.format.isEmpty ? nil : metadata.format.uppercased(),
            bitrateKbps: bitrateKbps,
            sampleRateHz: nil,
            bitDepth: nil,
            channelCount: nil
        )
    }
}

nonisolated enum AudioImportError: LocalizedError, Sendable {
    /// AVFoundation / Core Audio could not decode the file's audio.
    case undecodable(fileName: String)

    var errorDescription: String? {
        switch self {
        case .undecodable(let fileName):
            return "“\(fileName)”当前无法解码，文件可能已损坏或编码不受支持"
        }
    }
}
