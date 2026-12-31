import Foundation
import MuciLibraryStore
import MuciModels
import MuciPlayer
import PlayerAutomationProtocol

/// Playback and the queue, through the same coordinator the window uses.
@MainActor
struct AutomationPlaybackHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.playbackState: return state(try call.playback.playbackCoordinator)
            case AutomationMethod.playbackPlay, AutomationMethod.playbackPlayPlaylist, AutomationMethod.playbackToggle, AutomationMethod.playbackPause,
                 AutomationMethod.playbackNext, AutomationMethod.playbackPrevious, AutomationMethod.playbackSeek, AutomationMethod.playbackSetVolume,
                 AutomationMethod.playbackSetMode:
                try await control(call)
                return state(try call.playback.playbackCoordinator)
            case AutomationMethod.queueGet: return queue(try call.playback)
            case AutomationMethod.queueUpcoming: return try upcoming(call)
            case AutomationMethod.queueReplace, AutomationMethod.queueEnqueue, AutomationMethod.queueEnqueueNext, AutomationMethod.queueRemove,
                 AutomationMethod.queueReorder, AutomationMethod.queueClear:
                return try await changeQueue(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    /// The songs as the player takes them, in this order, repeats included.
    private func tracks(_ ids: [UUID], _ call: AutomationCall) async throws -> [Track] {
        var seen: Set<UUID> = []
        let found = try await call.playback.tracks(ids.filter { seen.insert($0).inserted }.map(\.uuidString), session: call.session)
        let byID = Dictionary(found.map { ($0.id, $0) }) { first, _ in first }
        guard byID.count == seen.count else { throw AutomationParameterError.invalidValue("trackIDs") }
        return ids.compactMap { byID[$0] }
    }

    // MARK: Control

    private func control(_ call: AutomationCall) async throws {
        let parameters = call.parameters, coordinator = try call.playback.playbackCoordinator
        func number(_ key: String, in range: ClosedRange<Double>) throws -> Double {
            guard let value = try parameters.double(key) else { throw AutomationParameterError.missing(key) }
            guard range.contains(value) else { throw AutomationParameterError.outOfRange(key) }
            return value
        }
        switch call.request.method {
        case AutomationMethod.playbackPlay:
            let one = try parameters.uuid("trackID"), ids = try parameters.uuidArray("trackIDs", allowEmpty: true), start = try parameters.integer("startIndex", default: 0)
            if let one {
                guard let track = try await tracks([one], call).first else { throw AutomationParameterError.missingResource("trackID") }
                coordinator.play(track: track)
            } else if !ids.isEmpty {
                guard ids.indices.contains(start) else { throw AutomationParameterError.outOfRange("startIndex") }
                coordinator.playTracks(try await tracks(ids, call), startingAt: start)
            } else {
                coordinator.resume()
            }
        case AutomationMethod.playbackPlayPlaylist:
            let playlist = try await call.playlist(try parameters.uuid("playlistID", required: true)!), start = try parameters.integer("startIndex", default: 0)
            let ids = try await call.session.read { try $0.playlistTrackIDs(playlist.id) }
            // `startIndex` counts the playlist's own order, whatever its page is sorted by.
            guard ids.indices.contains(start) else { throw AutomationParameterError.outOfRange("startIndex") }
            coordinator.playTracks(try await tracks(ids.map(AutomationLibraryQueries.uuid), call), startingAt: start,
                                   libraryQueueSource: .playlistInOwnOrder(playlist.id))
        case AutomationMethod.playbackToggle: coordinator.playPause()
        case AutomationMethod.playbackPause: coordinator.pause()
        case AutomationMethod.playbackNext: coordinator.next()
        case AutomationMethod.playbackPrevious: coordinator.previous()
        case AutomationMethod.playbackSeek: coordinator.seek(to: try number("seconds", in: 0...Double.greatestFiniteMagnitude))
        case AutomationMethod.playbackSetVolume: coordinator.setVolume(try number("volume", in: 0...1))
        default:
            guard let mode = PlaybackOrderMode(rawValue: try parameters.string("mode", required: true)!) else { throw AutomationParameterError.invalidValue("mode") }
            coordinator.setPlaybackOrderMode(mode, announceChange: false)
        }
    }

    private func state(_ coordinator: PlaybackCoordinator) -> AutomationPlaybackState {
        let presentation = coordinator.presentation
        return AutomationPlaybackState(
            source: coordinator.activeSource.rawValue, isPlaying: presentation.isPlaying, currentTrackID: presentation.localTrack?.id,
            currentTitle: presentation.title.isEmpty ? nil : presentation.title, currentArtist: presentation.artist.isEmpty ? nil : presentation.artist,
            position: max(0, coordinator.playbackProgress.currentTime), duration: max(0, presentation.duration), volume: min(max(presentation.volume, 0), 1),
            playbackMode: (presentation.localPlaybackOrderMode ?? AppSettings.shared.playbackOrderMode).rawValue, externalStableKey: presentation.externalStableKey,
            enrichmentKey: presentation.musicEnrichment?.record.query.key, metadataSources: presentation.metadataSources)
    }

    // MARK: Queue

    private func queue(_ playback: StorePlaybackStack, _ ids: [UUID]? = nil) -> AutomationQueueResult {
        AutomationQueueResult(trackIDs: ids ?? playback.playerViewModel.currentQueueTracks.map(\.id), currentTrackID: playback.playbackCoordinator.presentation.localTrack?.id,
                              revision: playback.playerViewModel.automationQueueRevision)
    }

    private func expectQueue(_ call: AutomationCall) throws {
        try call.expect(try call.parameters.string("expectedRevision"), is: try call.playback.playerViewModel.automationQueueRevision,
                        message: "The queue changed since it was queried.")
    }

    private func upcoming(_ call: AutomationCall) throws -> AutomationQueueUpcomingResult {
        let playback = try call.playback
        let limit = try call.parameters.integer("limit", default: 100), offset = try call.parameters.integer("offset", default: 0)
        guard (1...500).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        try expectQueue(call)
        let ids = playback.playerViewModel.currentQueueTracks.map(\.id)
        return AutomationQueueUpcomingResult(currentTrackID: playback.playbackCoordinator.presentation.localTrack?.id, trackIDs: Array(ids.dropFirst(offset).prefix(limit)),
                                             offset: offset, total: ids.count, revision: playback.playerViewModel.automationQueueRevision)
    }

    private func changeQueue(_ call: AutomationCall) async throws -> AutomationQueueResult {
        let method = call.request.method, playback = try call.playback, player = playback.playerViewModel, dryRun = try call.dryRun()
        try expectQueue(call)
        let ids = method == AutomationMethod.queueClear ? []
            : try call.parameters.uuidArray("trackIDs", required: true, allowEmpty: method == AutomationMethod.queueReplace || method == AutomationMethod.queueReorder)
        let added = [AutomationMethod.queueReplace, AutomationMethod.queueEnqueue, AutomationMethod.queueEnqueueNext].contains(method) ? try await tracks(ids, call) : []
        // Reading the songs took a moment; the queue may be another one now.
        try expectQueue(call)
        let current = player.currentQueueTracks, next: [Track]
        func counts(_ ids: [UUID]) -> [UUID: Int] { ids.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
        switch method {
        case AutomationMethod.queueClear: next = []
        case AutomationMethod.queueReplace: next = added
        case AutomationMethod.queueEnqueue: next = current + added
        case AutomationMethod.queueEnqueueNext:
            if dryRun { return queue(playback, Self.afterEnqueueNext(current.map(\.id), current: playback.playbackCoordinator.presentation.localTrack?.id, ids)) }
            if playback.playbackCoordinator.insertTracksAfterCurrent(added) == 0 { player.appendTracksToQueue(added) }
            return queue(playback)
        case AutomationMethod.queueRemove:
            var left = counts(ids)
            next = current.filter { track in
                guard let count = left[track.id], count > 0 else { return true }
                left[track.id] = count - 1
                return false
            }
            guard left.values.allSatisfy({ $0 == 0 }) else { throw AutomationParameterError.missingResource("trackIDs") }
        default:
            guard counts(ids) == counts(current.map(\.id)) else { throw AutomationParameterError.invalidValue("trackIDs") }
            let byID = Dictionary(current.map { ($0.id, $0) }) { first, _ in first }
            next = ids.compactMap { byID[$0] }
        }
        if dryRun { return queue(playback, next.map(\.id)) }
        switch method {
        case AutomationMethod.queueEnqueue: player.appendTracksToQueue(added)
        case AutomationMethod.queueRemove:
            // A removed song does not come back as a recommendation.
            player.updateQueueTracks(next, excludingFromRecommendations: Set(current.map(\.id)).subtracting(next.map(\.id)))
        default: player.updateQueueTracks(next)
        }
        return queue(playback)
    }

    /// What inserting after the current song leaves, without shuffle: songs
    /// already queued move. The player decides for the real change.
    private static func afterEnqueueNext(_ queue: [UUID], current: UUID?, _ inserted: [UUID]) -> [UUID] {
        var seen: Set<UUID> = []
        let inserted = inserted.filter { seen.insert($0).inserted }
        guard let current, queue.contains(current) else { return queue + inserted }
        let moved = inserted.filter { $0 != current }, isMoved = Set(moved)
        var queue = queue.filter { !isMoved.contains($0) }
        queue.insert(contentsOf: moved, at: queue.firstIndex(of: current)! + 1)
        return queue
    }
}
