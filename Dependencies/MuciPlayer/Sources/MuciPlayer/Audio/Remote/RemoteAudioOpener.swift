//
//  RemoteAudioOpener.swift
//  kmgccc_player
//
//  Opens a song on a server for playback. It is ready once its beginning can
//  be decoded; the rest arrives while it plays.
//

import Foundation
import MuciAudio
import MuciModels
import MusicSources
import PluginKit

public nonisolated enum RemoteAudioError: String, Error, LocalizedError, Equatable {
    /// The song's source has been removed or is switched off.
    case noSource
    case unreachable
    case signIn
    case notFound
    case notPermitted
    /// What arrived cannot be played.
    case unplayable

    public var errorDescription: String? {
        switch self {
        case .noSource: "这首歌的音乐源尚未连接"
        case .unreachable: "暂时无法连接音乐服务器"
        case .signIn: "音乐服务器的登录已失效"
        case .notFound: "服务器上找不到这首歌"
        case .notPermitted: "当前账号无法播放这首歌"
        case .unplayable: "无法播放服务器返回的内容"
        }
    }

    /// The whole source is out of reach, not this one song.
    var concernsSource: Bool { [.noSource, .unreachable, .signIn].contains(self) }

    public init(_ error: any Error) {
        self = switch error {
        case let error as RemoteAudioError: error
        case let error as SourceError: .init(source: error)
        case RemoteAudioFile.Failure.source(let error): .init(source: error)
        case RemoteAudioFile.Failure.unreachable: .unreachable
        case RemoteAudioFile.Failure.refused(status: 401): .signIn
        case RemoteAudioFile.Failure.refused(status: 403): .notPermitted
        case RemoteAudioFile.Failure.refused(status: 404), RemoteAudioFile.Failure.refused(status: 410): .notFound
        default: .unplayable
        }
    }

    private init(source error: SourceError) {
        self = switch error {
        case .timedOut, .unreachable: .unreachable
        case .signIn: .signIn
        case .notFound: .notFound
        case .notPermitted, .hostNotAllowed: .notPermitted
        case .setup, .needsSecureAddress, .stopped, .notOffered, .notSupported: .noSource
        case .failed: .unplayable
        }
    }
}

nonisolated extension RemoteAudioFile: AudioByteSource {}

/// Finds the audio of a song on a server.
public nonisolated protocol RemoteAudioLocating: Sendable {
    /// Starts fetching the song into `file`, which does not exist yet. Only a
    /// converted song can begin at a later second.
    func audio(of song: RemoteTrackID, quality: StreamQuality, from second: Int, into file: URL) throws -> any AudioByteSource
}

nonisolated extension RemoteAudioLocating {
    func audio(of song: RemoteTrackID, quality: StreamQuality, into file: URL) throws -> any AudioByteSource {
        try audio(of: song, quality: quality, from: 0, into: file)
    }
}

nonisolated enum RemoteAudioOpener {
    /// Cancelling ends the wait at once and drops what has arrived.
    static func open(_ song: RemoteTrackID, from sources: any RemoteAudioLocating, trackID: UUID,
                     quality: StreamQuality = .original, durationHint: Double = 0,
                     files: RemoteAudioFiles = .shared) async throws -> PreparedAudioResource {
        try Task.checkCancellation()
        let file: URL
        let source: any AudioByteSource
        let original: Bool
        var conversion: ConvertedAudio?
        if let arrived = files.complete(song), let bytes = try? StoredAudioBytes(arrived) {
            (file, source) = (arrived, bytes)
            original = true
        } else {
            // A conversion does not say how long it is before its end, an hour of
            // music later perhaps. A server that lists no length, or one this
            // short, could not read the file: the original tells at once, and
            // the library knows the next time.
            let quality = durationHint < 10 ? .original : quality
            original = quality == .original
            file = try files.newFile()
            do { source = try sources.audio(of: song, quality: quality, into: file) }
            catch {
                files.finished(song, at: file, isComplete: false)
                throw RemoteAudioError(error)
            }
            if original { files.opened(song, source, at: file) } else {
                // Encoders go a little over the rate asked for.
                conversion = !quality.startsLater ? nil : ConvertedAudio(bytesPerSecond: Double(quality.kilobitsPerSecond ?? 0) * 125 * 1.15) { second in
                    let file = try files.newFile()
                    // The open file is all that is read; its space is free again once it closes.
                    defer { files.finished(song, at: file, isComplete: false) }
                    return try sources.audio(of: song, quality: quality, from: second, into: file)
                }
            }
        }
        do {
            let provider = try await withTaskCancellationHandler { [conversion] in
                try await withCheckedThrowingContinuation { continuation in
                    // Waits for the network, so none of the shared threads.
                    Thread.detachNewThread {
                        continuation.resume(with: Result {
                            let stream = DecoderByteStream(source)
                            let decoder = try stream.openDecoder(streamDuration: original ? 0 : durationHint)
                            return BufferedPCMProvider(decoder: decoder, stream: stream, conversion: conversion,
                                                       unplayable: RemoteAudioError.unplayable)
                        })
                    }
                }
            } onCancel: { source.close() }
            let audio = RemoteAudio(song: song, fileURL: file, provider: provider, files: files, isOriginal: original)
            let resource = try AudioDecoderResource(info: provider.info, provider: provider, companion: audio)
            return PreparedAudioResource(
                trackID: trackID,
                file: resource,
                resolvedURL: nil,
                lease: SecurityScopedResourceLease { audio.close() },
                refreshedLocator: nil,
                newAvailability: .available,
                sampleRate: resource.sampleRate,
                frameLength: resource.length,
                duration: Double(resource.length) / resource.sampleRate,
                aacGaplessInfo: nil
            )
        } catch {
            let isComplete = original && source.isComplete
            source.close()
            files.finished(song, at: file, isComplete: isComplete)
            if Task.isCancelled { throw CancellationError() }
            let failure = RemoteAudioError(error)
            // A server may be unable to convert this song, or at all.
            if !original, failure == .unplayable {
                return try await open(song, from: sources, trackID: trackID, durationHint: durationHint, files: files)
            }
            throw failure
        }
    }
}
