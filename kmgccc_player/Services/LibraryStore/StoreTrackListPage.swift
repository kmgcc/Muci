//
//  StoreTrackListPage.swift
//  kmgccc_player
//
//  One track list page of a v2 library (design §8.1 B): the ordered IDs
//  stay current, rows arrive for the visible window, and the count and
//  total length are a debounced aggregate. Playing from a row queues the
//  list's playable songs in the order shown.
//

import Foundation
import MuciLibraryStore
import Observation

struct TrackListSummary: Sendable, Equatable {
    var count: Int
    var durationMs: Int64
}

@MainActor
@Observable
final class StoreTrackListPage {
    let selection: BrowseSelection
    let scope: TrackScope
    let list = TrackListPageModel()
    let summary = LiveQueryModel<TrackListSummary>()
    /// The order shown; `nil` until the page's sort choice is read.
    private(set) var order: TrackOrder?

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private let playback: Playback

    /// How a list becomes a queue; the session's playback stack in the app.
    struct Playback {
        var tracks: @MainActor ([String]) async throws -> [Track]
        var play: @MainActor (_ tracks: [Track], _ startIndex: Int, _ source: LibraryQueueSource) -> Void
    }

    init?(session: StoreLibrarySession, selection: BrowseSelection, playback: Playback) {
        guard let scope = selection.trackScope else { return nil }
        self.session = session
        self.selection = selection
        self.scope = scope
        self.playback = playback
    }

    var ids: [String]? { list.ids.value }
    var failure: String? { list.ids.failure ?? summary.failure }

    /// Shows the list in `order`; a changed order restarts the ID list only.
    func show(order: TrackOrder?) {
        guard let session, let order, order != self.order else { return }
        if self.order == nil {
            let scope = self.scope
            summary.start(session: session, dependency: ChangeDependency(membership: scope, rows: true),
                          debounce: .milliseconds(300)) { store in
                let counts = try store.counts(scope: scope)
                return Snapshot(value: TrackListSummary(count: counts.value.count, durationMs: counts.value.durationMs),
                                seq: counts.seq)
            }
        }
        self.order = order
        list.start(session: session, scope: scope, order: order)
    }

    func stop() {
        list.stop()
        summary.stop()
        order = nil
    }

    /// The row for `id` once read.
    func row(_ id: String) -> TrackRowModel? {
        list.row(id).flatMap(Self.rowModel)
    }

    /// Row `index` is being shown: read it and the rows a scroll reaches
    /// next, in one go.
    func prepareRows(around index: Int) {
        guard let ids, ids.indices.contains(index) else { return }
        let window = max(0, index - Self.prefetchBehind)..<min(ids.count, index + Self.prefetchAhead)
        list.ensureRows(ids[window])
    }

    private static let prefetchBehind = 20
    private static let prefetchAhead = 40

    /// Plays the list's playable songs in the order shown, from `id`.
    func play(from id: String) async throws {
        guard let session, let order else { return }
        let scope = self.scope
        let ids = try await session.read {
            try $0.trackIDs(scope: scope, sort: order.sort, ascending: order.ascending, playableOnly: true).value
        }
        let tracks = try await playback.tracks(ids)
        guard let target = UUID(uuidString: id), let start = tracks.firstIndex(where: { $0.id == target }) else { return }
        playback.play(tracks, start, .librarySelection(selection.queueIdentity))
    }

    static func rowModel(_ row: TrackRow) -> TrackRowModel? {
        guard let id = UUID(uuidString: row.id) else { return nil }
        return TrackRowModel(
            id: id,
            title: row.title,
            artist: row.artist,
            lyricSnippetLine: nil,
            lyricSnippetStartTime: nil,
            lyricHighlightRanges: [],
            durationText: durationText(row.durationMs),
            artworkData: nil,
            artworkFileURL: nil,
            artworkIdentity: row.artworkHash.map { "thumb:\($0)" } ?? "none:\(row.id)",
            artworkHash: row.artworkHash,
            isMissing: !row.available)
    }

    nonisolated static func durationText(_ ms: Int64) -> String {
        guard ms > 0 else { return "0:00" }
        let seconds = Int(ms / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

extension StoreTrackListPage.Playback {
    /// The session's player: songs built from playback snapshots, the
    /// coordinator's queue rules.
    @MainActor
    static func session(_ session: StoreLibrarySession) -> Self {
        Self(
            tracks: { [weak session] ids in
                guard let session, let playback = session.playback else { throw StoreLibrarySessionError.closed }
                return try await playback.tracks(ids, session: session)
            },
            play: { [weak session] tracks, start, source in
                guard let coordinator = session?.playback?.playbackCoordinator, tracks.indices.contains(start) else { return }
                coordinator.playTrack(tracks[start], inQueueFrom: tracks, libraryQueueSource: source)
            })
    }
}
