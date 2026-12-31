//
//  DebugRemotePlayback.swift
//  kmgccc_player
//
//  Plays songs from a server before there is any interface for it, in Debug
//  builds only. The password comes from the login keychain and is never part
//  of a request, an answer or the log.
//
//  remote.connect  server, account, service   signs in and names the server
//  remote.tracks   query, from                 songs of the server
//  remote.play     items, index, seconds       "library:<track id>" or a server's song ID
//  remote.state                                what plays and how much of it is here
//

import MuciModels
import MuciPlayer

#if DEBUG

import Foundation
import MusicSources
import PlayerAutomationProtocol
import PluginKit
import Security

@MainActor
enum DebugRemotePlayback {
    /// Stays the same, so a song keeps its identity between launches.
    private static let connectionID = SourceInstanceID("development")

    static func perform(_ action: String, params: [String: AutomationJSONValue],
                        appSession: AppSessionHost) async throws -> AutomationJSONValue {
        guard let playback = appSession.storeSession?.playback else { throw DebugActionError("The active library is not ready.") }
        let sources = playback.playbackService.remoteSources
        do {
            switch action {
            case "remote.connect":
                guard let typed = params["server"]?.stringValue, let route = SourceConnection.route(typed: typed),
                      let account = params["account"]?.stringValue, let service = params["service"]?.stringValue else {
                    throw DebugActionError("remote.connect needs server, account and service.")
                }
                try sources.connect(SourceConnection(id: connectionID, pluginID: "opensubsonic", account: account, routes: [route]),
                                    plugin: OpenSubsonicPlugin()) {
                    try await Task.detached { try password(service: service, account: account) }.value
                }
                let report = try await sources[connectionID]?.plugin.connect()
                return .object(["server": .string(report.map { "\($0.name) \($0.version)" } ?? "")])

            case "remote.tracks":
                let page = try await tracks(params["query"]?.stringValue, from: Int(params["from"]?.numberValue ?? 0), in: sources)
                return .object(["tracks": .array(page.items.map(describe)), "next": page.next.map { .number(Double($0)) } ?? .null])

            case "remote.play":
                guard let items = params["items"]?.arrayValue?.compactMap(\.stringValue), !items.isEmpty else {
                    throw DebugActionError("remote.play needs items.")
                }
                let queue = try await queue(items, sources: sources, appSession: appSession)
                let index = Int(params["index"]?.numberValue ?? 0)
                guard queue.indices.contains(index) else { throw DebugActionError("index is outside of items.") }
                playback.playbackCoordinator.setActiveSource(.local)
                playback.playbackCoordinator.playTracks(queue, startingAt: index, startPolicy: .forceSequentialTemporary)
                if let seconds = params["seconds"]?.numberValue { playback.playbackCoordinator.seek(to: seconds) }
                return state(playback)

            default: return state(playback)
            }
        } catch let error as SourceError {
            throw DebugActionError(RemoteAudioError(error).localizedDescription)
        }
    }

    private static func state(_ playback: StorePlaybackStack) -> AutomationJSONValue {
        let service = playback.playbackService
        let playable = service.playableRange
        return .object([
            "title": .string(service.currentTrack?.title ?? ""),
            "isPlaying": .boolean(service.isPlaying),
            "isBuffering": .boolean(service.isBuffering),
            "currentTime": .number(service.currentTime),
            "duration": .number(service.duration),
            "playableFrom": playable.map { .number($0.lowerBound) } ?? .null,
            "playableTo": playable.map { .number($0.upperBound) } ?? .null,
            "next": .string(service.nextQueuedTrack?.title ?? ""),
            "isNextQueued": .boolean(service.isNextTrackScheduled),
            "gainDB": .number(service.currentLoudnessGainDB),
            "gainSource": .string(service.currentLoudnessSource),
            "failure": service.lastPlaybackFailure.map { .string($0) } ?? .null,
        ])
    }

    private static func tracks(_ query: String?, from: Int, in sources: RemoteSourceRegistry) async throws -> SourcePage<SourceTrack> {
        guard let source = sources[connectionID] else { throw DebugActionError("Not connected.") }
        return try await source.plugin.run(.browse, with: \.catalog, timeout: .seconds(60)) { try await $0.tracks(matching: query, from: from) }
    }

    private static func queue(_ items: [String], sources: RemoteSourceRegistry, appSession: AppSessionHost) async throws -> [Track] {
        var known: [String: SourceTrack] = [:]
        var next: Int? = 0
        let wanted = Set(items.filter { !$0.hasPrefix("library:") })
        while let from = next, !wanted.isSubset(of: known.keys) {
            let page = try await tracks(nil, from: from, in: sources)
            for track in page.items where wanted.contains(track.id) { known[track.id] = track }
            next = page.next
        }
        var queue: [Track] = []
        for item in items {
            if item.hasPrefix("library:") {
                guard let id = UUID(uuidString: String(item.dropFirst(8))), let track = await appSession.trackActions.tracks([id]).first else {
                    throw DebugActionError("Unknown track id \(item).")
                }
                queue.append(track)
            } else {
                guard let song = known[item] else { throw DebugActionError("The server has no song \(item).") }
                queue.append(Track(
                    title: song.title, artist: song.artists.map(\.name).joined(separator: "、"), album: song.album?.title ?? "",
                    duration: Double(song.milliseconds ?? 0) / 1000,
                    mediaLocator: .remote(RemoteTrackID(source: connectionID, item: song.id)),
                    isInLibrary: false))
            }
        }
        return queue
    }

    private static func describe(_ track: SourceTrack) -> AutomationJSONValue {
        .object([
            "id": .string(track.id),
            "title": .string(track.title),
            "type": .string(track.file.type ?? ""),
            "sampleRate": .number(Double(track.file.sampleRate ?? 0)),
            "kbps": .number(Double(track.file.kilobitsPerSecond ?? 0)),
            "bytes": .number(Double(track.file.bytes ?? 0)),
            "seconds": .number(Double(track.milliseconds ?? 0) / 1000),
        ])
    }

    nonisolated static func password(service: String, account: String) throws -> String {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account, kSecReturnData: true,
        ]
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data,
              let password = String(data: data, encoding: .utf8) else { throw SourceError.signIn("no password in the keychain") }
        return password
    }
}

#endif
