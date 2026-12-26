//
//  RemoteSourceRegistry.swift
//  kmgccc_player
//
//  The servers that are connected right now.
//

import Foundation
import MusicSources
import PluginKit

/// `@unchecked Sendable`: `sources` is guarded by `lock`.
nonisolated final class RemoteSourceRegistry: RemoteAudioLocating, @unchecked Sendable {
    struct Source: Sendable {
        let plugin: PluginInstance
        let transport: SourceTransport
    }

    /// What this version of Muci does with a server.
    static let operations: Set<PluginOperation> = [.browse, .stream]

    private let lock = NSLock()
    private var sources: [SourceInstanceID: Source] = [:]

    subscript(id: SourceInstanceID) -> Source? { lock.withLock { sources[id] } }

    /// Replaces an earlier connection with the same ID.
    func connect(_ connection: SourceConnection, plugin: any MuciPlugin, password: @escaping SourceTransport.Password) throws {
        let transport = SourceTransport(connection, plugin: plugin, password: password)
        let source = Source(plugin: try PluginInstance(plugin, host: transport, client: Self.operations), transport: transport)
        lock.withLock { sources.updateValue(source, forKey: connection.id) }?.plugin.stop()
    }

    func disconnect(_ id: SourceInstanceID) {
        lock.withLock { sources.removeValue(forKey: id) }?.plugin.stop()
    }

    func audio(of song: RemoteTrackID, into file: URL) throws -> any AudioByteSource {
        guard let source = self[song.source] else { throw RemoteAudioError.noSource }
        let item = song.item
        return try RemoteAudioFile(localURL: file, allows: { source.transport.allows($0) }) {
            // Asked again after every interruption, over the route then in use.
            let stream = try await source.plugin.run(.stream, on: .track(item), with: \.stream) {
                try await $0.stream(of: item, quality: .original)
            }
            return try await source.transport.urlRequest(for: stream.request)
        }
    }
}
