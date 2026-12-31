//
//  RemoteSourceRegistry.swift
//  kmgccc_player
//
//  The servers that are connected right now.
//

import Foundation
import MuciAudio
import MuciModels
import MusicSources
import PluginKit

/// `@unchecked Sendable`: `sources`, `offered`, `silent` and `resting` are guarded by `lock`.
public nonisolated final class RemoteSourceRegistry: RemoteAudioLocating, @unchecked Sendable {
    public struct Source: Sendable {
        public let plugin: PluginInstance
        let transport: SourceTransport
    }

    /// What this version of Muci does with a server.
    static let operations: Set<PluginOperation> = [
        .browse, .stream, .artwork, .lyrics, .readPlaylists, .editPlaylist, .readFavorites, .setFavorite, .reportPlay,
    ]

    private let lock = NSLock()
    private var sources: [SourceInstanceID: Source] = [:]
    /// How each can send its songs, once it said so.
    private var offered: [SourceInstanceID: [StreamQuality]] = [:]
    /// Connected ones that did not answer last time.
    private var silent: Set<SourceInstanceID> = []

    public subscript(id: SourceInstanceID) -> Source? { lock.withLock { sources[id] } }

    /// Let a song down just now, and is asked after others until then.
    private var resting: [SourceInstanceID: ContinuousClock.Instant] = [:]

    /// Whether a song there is worth trying before one elsewhere.
    func isAnswering(_ id: SourceInstanceID) -> Bool {
        lock.withLock { sources[id] != nil && !silent.contains(id) && (resting[id].map { $0 < .now } ?? true) }
    }

    /// Whether a song there can stand in for one that broke off elsewhere. A
    /// server that is only resting may be back.
    func canStandIn(_ id: SourceInstanceID) -> Bool { lock.withLock { sources[id] != nil && !silent.contains(id) } }

    /// Known not to answer.
    func isAway(_ id: SourceInstanceID) -> Bool { lock.withLock { silent.contains(id) } }

    func rest(_ id: SourceInstanceID, for time: Duration = .seconds(120)) { lock.withLock { resting[id] = .now + time } }

    func setAnswering(_ answers: Bool, _ id: SourceInstanceID) {
        lock.withLock {
            if answers {
                silent.remove(id)
                resting[id] = nil
            } else { silent.insert(id) }
        }
    }

    func setQualities(_ qualities: [StreamQuality], of id: SourceInstanceID) { lock.withLock { offered[id] = qualities } }

    /// All that the connected servers offer, the original first.
    var qualities: [StreamQuality] {
        let all = lock.withLock { sources.keys.flatMap { offered[$0] ?? StreamQuality.standard } }
        var known: Set<String> = []
        return (all.isEmpty ? StreamQuality.standard : all).filter { known.insert($0.id).inserted }
            .sorted { ($0.kilobitsPerSecond ?? .max, $0.id) > ($1.kilobitsPerSecond ?? .max, $1.id) }
    }

    /// How to ask for a song. Converting one that is already as small as asked
    /// for would only make it worse.
    func quality(_ wanted: StreamQuality, for version: TrackAudioVersion) -> StreamQuality {
        guard case .remote(let song) = version.locator else { return .original }
        let quality = wanted.closest(in: lock.withLock { offered[song.source] } ?? StreamQuality.standard)
        if let limit = quality.kilobitsPerSecond, let listed = version.audioProperties?.bitrateKbps, listed > 0, listed * 10 <= limit * 11 { return .original }
        return quality
    }

    /// Replaces an earlier connection with the same ID.
    public func connect(_ connection: SourceConnection, plugin: any MuciPlugin, password: @escaping SourceTransport.Password) throws {
        let transport = SourceTransport(connection, plugin: plugin, password: password)
        let source = Source(plugin: try PluginInstance(plugin, host: transport, client: Self.operations), transport: transport)
        lock.withLock {
            silent.remove(connection.id)
            return sources.updateValue(source, forKey: connection.id)
        }?.plugin.stop()
    }

    func disconnect(_ id: SourceInstanceID) {
        lock.withLock { sources.removeValue(forKey: id) }?.plugin.stop()
    }

    public func audio(of song: RemoteTrackID, quality: StreamQuality, from second: Int, into file: URL) throws -> any AudioByteSource {
        guard let source = self[song.source] else { throw RemoteAudioError.noSource }
        let item = song.item
        return try RemoteAudioFile(localURL: file, quality: quality, allows: { source.transport.allows($0) }) {
            // Asked again after every interruption, over the route then in use.
            let stream = try await source.plugin.run(.stream, on: .track(item), with: \.stream) {
                try await $0.stream(of: item, quality: quality, from: second)
            }
            return try await source.transport.urlRequest(for: stream.request)
        }
    }
}
