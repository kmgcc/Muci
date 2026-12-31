import Foundation
import MuciLibraryStore
import MuciMetadata
import MuciPlayer
import PlayerAutomationProtocol

/// What was played, and when.
@MainActor
struct AutomationHistoryHandler {
    private let sessionAccess: AutomationSessionAccess

    init(appSession: AppSessionHost?) {
        sessionAccess = AutomationSessionAccess(appSession: appSession)
    }

    func handle(_ request: AutomationRequest) async -> AutomationResponse {
        await sessionAccess.respond(request) { call in
            switch request.method {
            case AutomationMethod.historyList: try await list(call)
            case AutomationMethod.historyStats: try await stats(call)
            case AutomationMethod.historyClear: try await clear(call)
            default: throw AutomationFailure(.methodNotFound, "Unsupported automation method: \(request.method).")
            }
        }
    }

    private func range(_ call: AutomationCall) throws -> (from: Date?, to: Date?) {
        let from = try call.parameters.date("from"), to = try call.parameters.date("to")
        if let from, let to, from > to { throw AutomationParameterError.invalidValue("from/to") }
        return (from, to)
    }

    private nonisolated static func items(_ store: LibraryStore, _ from: Date?, _ to: Date?) throws -> [PlaybackHistoryItem] {
        try store.playbackHistory(from: from.map(StorePlaybackHistory.ms), to: to.map(StorePlaybackHistory.ms), limit: nil).map(StorePlaybackHistory.item)
    }

    private func list(_ call: AutomationCall) async throws -> AutomationHistoryListResult {
        let parameters = call.parameters, (from, to) = try range(call)
        let limit = try parameters.integer("limit", default: 100), offset = try parameters.integer("offset", default: 0)
        guard (1...500).contains(limit), offset >= 0 else { throw AutomationParameterError.outOfRange("limit/offset") }
        func text(_ key: String) throws -> String? {
            try parameters.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        let track = try parameters.uuid("trackID"), query = try text("query"), artist = try text("artistContains"), album = try text("albumContains")
        let expected = try parameters.string("expectedRevision")
        return try await call.session.read { store in
            let revision = try store.playbackHistoryRevision()
            try AutomationLibraryQueries.expect(expected, is: revision, message: "Playback history changed while the results were being paginated.")
            let found = try Self.items(store, from, to).filter { item in
                if let track, item.trackID != track { return false }
                if let query, ![item.title, item.artist, item.album].contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return false }
                if let artist, !item.artist.localizedCaseInsensitiveContains(artist) { return false }
                if let album, !item.album.localizedCaseInsensitiveContains(album) { return false }
                return true
            }
            let page = found.dropFirst(offset).prefix(limit), end = min(offset, found.count) + page.count
            return AutomationHistoryListResult(
                items: page.map { item in
                    AutomationHistoryItem(id: item.id, trackID: item.trackID, playedAt: item.playedAt, title: item.title, artist: item.artist, album: item.album,
                                          duration: item.duration, playedSeconds: item.playedSeconds)
                },
                revision: revision, total: found.count, offset: offset, limit: limit, nextOffset: end < found.count ? end : nil)
        }
    }

    private func stats(_ call: AutomationCall) async throws -> AutomationHistoryStatsResult {
        let (from, to) = try range(call), dimension = try call.parameters.string("dimension") ?? "all", limit = try call.parameters.integer("limit", default: 20)
        guard ["all", "track", "artist", "album"].contains(dimension) else { throw AutomationParameterError.invalidValue("dimension") }
        guard (1...100).contains(limit) else { throw AutomationParameterError.outOfRange("limit") }
        return try await call.session.read { store in
            let items = try Self.items(store, from, to)
            func top(_ wanted: String, _ name: KeyPath<PlaybackHistoryItem, String>, unknown: String) -> [AutomationHistoryDimensionSummary] {
                guard dimension == "all" || dimension == wanted else { return [] }
                var totals: [String: (name: String, count: Int, seconds: Double)] = [:]
                for item in items {
                    let name = item[keyPath: name].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? unknown
                    let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    let old = totals[key] ?? (name, 0, 0)
                    totals[key] = (old.name, old.count + 1, old.seconds + max(0, item.playedSeconds))
                }
                return totals.map { AutomationHistoryDimensionSummary(key: $0.key, name: $0.value.name, playCount: $0.value.count, playedSeconds: $0.value.seconds) }
                    .sorted { ($1.playCount, $1.playedSeconds, $0.key) < ($0.playCount, $0.playedSeconds, $1.key) }
                    .prefix(limit).map { $0 }
            }
            return AutomationHistoryStatsResult(
                from: from, to: to, playCount: items.count, distinctTrackCount: Set(items.map(\.trackID)).count,
                distinctArtistCount: Set(items.map { $0.artist.lowercased() }).count, distinctAlbumCount: Set(items.map { $0.album.lowercased() }).count,
                playedSeconds: items.reduce(0) { $0 + max(0, $1.playedSeconds) },
                topTracks: top("track", \.title, unknown: LibraryNormalization.unknownTitle), topArtists: top("artist", \.artist, unknown: LibraryNormalization.unknownArtist),
                topAlbums: top("album", \.album, unknown: LibraryNormalization.unknownAlbum), revision: try store.playbackHistoryRevision())
        }
    }

    private func clear(_ call: AutomationCall) async throws -> AutomationHistoryListResult {
        let session = call.session
        if try !call.dryRun() {
            let count = try await session.read { try $0.playbackHistoryCount(before: .max) }
            try await call.confirmed(details: .object(["recordCount": .number(Double(count))]), title: "清除播放记录？", text: "将删除 \(count) 条播放记录。删除后无法恢复。")
            guard await (try call.playback).playbackHistoryStore.clearAll() else { throw AutomationFailure(.internalError, "Playback history could not be cleared.", retryable: true) }
        }
        return AutomationHistoryListResult(items: [], revision: try await session.read { try $0.playbackHistoryRevision() })
    }
}
