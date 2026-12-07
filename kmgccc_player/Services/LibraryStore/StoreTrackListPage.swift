//
//  StoreTrackListPage.swift
//  kmgccc_player
//
//  One track list page of a v2 library (design §8.1 B): the ordered IDs
//  stay current, rows arrive for the visible window, and the count and
//  total length are a debounced aggregate. Playing from a row queues the
//  list's playable songs in the order shown. Album pages number their
//  rows and always play in order, as in v1.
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
    /// Album pages: the catalog positions their rows can show.
    let trackNumbers: LiveQueryModel<[String: Int]>?
    /// The order shown; `nil` until the page's sort choice is read.
    private(set) var order: TrackOrder?

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private let playback: Playback

    /// How a list becomes a queue; the session's playback stack in the app.
    struct Playback {
        var tracks: @MainActor ([String]) async throws -> [Track]
        var play: @MainActor (_ tracks: [Track], _ start: Start, _ source: LibraryQueueSource) -> Void
        var playNext: @MainActor (_ tracks: [Track]) -> Void = { _ in }
    }

    /// Where a queue starts and how it continues.
    enum Start: Equatable {
        /// At this song, in the listener's play mode.
        case track(Int)
        /// At this song, in list order whatever the play mode.
        case inOrder(Int)
        /// At a song the shuffle picks.
        case shuffled
    }

    init?(session: StoreLibrarySession, selection: BrowseSelection, playback: Playback) {
        guard let scope = selection.trackScope else { return nil }
        self.session = session
        self.selection = selection
        self.scope = scope
        self.playback = playback
        if case .album = selection {
            trackNumbers = LiveQueryModel()
        } else {
            trackNumbers = nil
        }
    }

    /// Album pages play in list order, from a row or from the header.
    var playsInOrder: Bool {
        if case .album = selection { true } else { false }
    }

    /// Album rows carry their number where other lists show the cover.
    var showsArtwork: Bool { trackNumbers == nil }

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
            if case .album(let albumID) = selection {
                trackNumbers?.start(session: session, dependency: ChangeDependency(collections: [.albums])) { store in
                    try store.albumTrackNumbers(albumID)
                }
            }
        }
        self.order = order
        list.start(session: session, scope: scope, order: order)
    }

    func stop() {
        list.stop()
        summary.stop()
        trackNumbers?.stop()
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

    /// Row `index` showing `id`: album pages number it, other lists show
    /// its cover instead.
    func leadingIndexText(for id: String, at index: Int) -> String? {
        guard let trackNumbers else { return nil }
        return Self.albumNumberText(id: id, index: index, order: order, catalog: trackNumbers.value)
    }

    /// v1: in the album's own order, a catalog lookup's positions ("–" for
    /// a song it did not match); otherwise 1…n as shown.
    nonisolated static func albumNumberText(id: String, index: Int, order: TrackOrder?, catalog: [String: Int]?) -> String {
        if order?.sort == .custom, let catalog, !catalog.isEmpty {
            return catalog[id].map(String.init) ?? "–"
        }
        return String(index + 1)
    }

    /// Plays the list's playable songs in the order shown, from `id`.
    func play(from id: String) async throws {
        guard let tracks = try await playableTracks(),
              let target = UUID(uuidString: id),
              let index = tracks.firstIndex(where: { $0.id == target }) else { return }
        playback.play(tracks, playsInOrder ? .inOrder(index) : .track(index), queueSource)
    }

    /// The header's play button: an album from its first song in order,
    /// other pages shuffled.
    func playAll() async throws {
        guard let tracks = try await playableTracks(), !tracks.isEmpty else { return }
        playback.play(tracks, playsInOrder ? .inOrder(0) : .shuffled, queueSource)
    }

    /// Shuffles a whole list from outside its page (the All Playlists
    /// page's play item).
    static func shuffle(_ scope: TrackScope, source: LibraryQueueSource, session: StoreLibrarySession,
                        playback: Playback) async throws {
        let ids = try await session.read { try $0.trackIDs(scope: scope, sort: .title, playableOnly: true).value }
        let tracks = try await playback.tracks(ids)
        guard !tracks.isEmpty else { return }
        playback.play(tracks, .shuffled, source)
    }

    private var queueSource: LibraryQueueSource { .librarySelection(selection.queueIdentity) }

    private func playableTracks() async throws -> [Track]? {
        guard let session, let order else { return nil }
        let scope = self.scope
        let ids = try await session.read {
            try $0.trackIDs(scope: scope, sort: order.sort, ascending: order.ascending, playableOnly: true).value
        }
        return try await playback.tracks(ids)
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
                guard let coordinator = session?.playback?.playbackCoordinator else { return }
                switch start {
                case .track(let index):
                    guard tracks.indices.contains(index) else { return }
                    coordinator.playTrack(tracks[index], inQueueFrom: tracks, libraryQueueSource: source)
                case .inOrder(let index):
                    guard tracks.indices.contains(index) else { return }
                    coordinator.playTracks(tracks, startingAt: index, libraryQueueSource: source,
                                           startPolicy: .forceSequentialTemporary)
                case .shuffled:
                    coordinator.playRandomTracks(tracks, libraryQueueSource: source)
                }
            },
            playNext: { [weak session] tracks in
                _ = session?.playback?.playbackCoordinator.insertTracksAfterCurrent(tracks)
            })
    }
}
