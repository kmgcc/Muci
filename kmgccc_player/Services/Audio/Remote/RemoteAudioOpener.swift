//
//  RemoteAudioOpener.swift
//  kmgccc_player
//
//  Opens a song on a server for playback. It is ready once its beginning can
//  be decoded; the rest arrives while it plays.
//

import Foundation
import MusicSources
import PluginKit

nonisolated enum RemoteAudioError: Error, LocalizedError, Equatable {
    /// The song's source has been removed or is switched off.
    case noSource
    case unreachable
    case signIn
    case notFound
    case notPermitted
    /// What arrived cannot be played.
    case unplayable

    var errorDescription: String? {
        switch self {
        case .noSource: "这首歌的音乐源尚未连接"
        case .unreachable: "暂时无法连接音乐服务器"
        case .signIn: "音乐服务器的登录已失效"
        case .notFound: "服务器上找不到这首歌"
        case .notPermitted: "当前账号无法播放这首歌"
        case .unplayable: "无法播放服务器返回的内容"
        }
    }

    init(_ error: any Error) {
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
        case .setup, .stopped, .notOffered, .notSupported: .noSource
        case .failed: .unplayable
        }
    }
}

nonisolated extension RemoteAudioFile: AudioByteSource {}

/// Finds the audio of a song on a server.
nonisolated protocol RemoteAudioLocating: Sendable {
    /// Starts fetching the song into `file`, which does not exist yet.
    func audio(of song: RemoteTrackID, into file: URL) throws -> any AudioByteSource
}

nonisolated enum RemoteAudioOpener {
    /// Cancelling ends the wait at once and drops what has arrived.
    static func open(_ song: RemoteTrackID, from sources: any RemoteAudioLocating, trackID: UUID) async throws -> PreparedAudioResource {
        try Task.checkCancellation()
        let file = try RemoteAudioFiles.newFile()
        let source: any AudioByteSource
        do { source = try sources.audio(of: song, into: file) }
        catch {
            RemoteAudioFiles.remove(file)
            throw RemoteAudioError(error)
        }
        do {
            let provider = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Waits for the network, so none of the shared threads.
                    Thread.detachNewThread {
                        continuation.resume(with: Result {
                            let stream = DecoderByteStream(source)
                            return BufferedPCMProvider(decoder: try stream.openDecoder(), stream: stream)
                        })
                    }
                }
            } onCancel: { source.close() }
            let resource = try AudioDecoderResource(info: provider.info, provider: provider)
            return PreparedAudioResource(
                trackID: trackID,
                file: resource,
                resolvedURL: nil,
                lease: SecurityScopedResourceLease {
                    provider.close()
                    RemoteAudioFiles.remove(file)
                },
                refreshedLocator: nil,
                newAvailability: .available,
                sampleRate: resource.sampleRate,
                frameLength: resource.length,
                duration: Double(resource.length) / resource.sampleRate,
                aacGaplessInfo: nil
            )
        } catch {
            source.close()
            RemoteAudioFiles.remove(file)
            if Task.isCancelled { throw CancellationError() }
            throw RemoteAudioError(error)
        }
    }
}

/// Songs being fetched. Nothing here outlives its playback, so whatever an
/// earlier run left behind is removed first.
nonisolated enum RemoteAudioFiles {
    private static let folder: Result<URL, any Error> = Result {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "kmgccc.player", isDirectory: true)
            .appendingPathComponent("RemoteAudio", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func newFile() throws -> URL { try folder.get().appendingPathComponent(UUID().uuidString) }
    static func remove(_ file: URL) { try? FileManager.default.removeItem(at: file) }
}
