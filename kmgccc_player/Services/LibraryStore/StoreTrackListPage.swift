//
//  StoreTrackListPage.swift
//  kmgccc_player
//
//  One track list page of a library (design §8.1 B): the ordered IDs
//  stay current, rows arrive for the visible window, and the count and
//  total length are a debounced aggregate. Playing from a row queues the
//  list's playable songs in the order shown. Album pages number their
//  rows, and their header plays them in order.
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
    let multiselect = TrackListMultiselect()

    /// What the page is searched for; empty shows the whole list.
    private(set) var searchText = ""
    /// The matches; `nil` until the first search of a text returns.
    private(set) var matches: Matches?
    /// Bumped whenever the matches change.
    private(set) var matchesRevision = 0

    nonisolated struct Matches: Sendable {
        var ids: [String]
        /// Songs outside the list that match (「更多结果」), best first.
        var more: [String] = []
        var lyrics: [String: LyricMatch]
        /// Found by title, artist and album: the index is being built.
        var isPartial: Bool

        /// Matches of the whole library that the list does not show already.
        mutating func addMore(_ found: SearchResults, limit: Int) {
            let shown = Set(ids)
            let hits = found.hits.lazy.filter { !shown.contains($0.id) }.prefix(limit)
            more = hits.map(\.id)
            for hit in hits { if let lyric = hit.lyric { lyrics[hit.id] = lyric } }
        }
    }

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    /// The songs last handed to the queue, in order.
    @ObservationIgnored private var queuedIDs: [UUID] = []
    @ObservationIgnored private var uuidIDs: (seq: Int64, revision: Int, count: Int, ids: [UUID]) = (-1, -1, 0, [])

    @ObservationIgnored private weak var session: StoreLibrarySession?
    @ObservationIgnored private let playback: Playback

    /// How a list becomes a queue; the session's playback stack in the app.
    struct Playback {
        var tracks: @MainActor ([String]) async throws -> [Track]
        var play: @MainActor (_ tracks: [Track], _ start: Start, _ source: LibraryQueueSource) -> Void
        var playNext: @MainActor (_ tracks: [Track]) -> Int = { _ in 0 }
        /// The playing queue came from this list and was not edited since.
        var isQueued: @MainActor (_ source: LibraryQueueSource) -> Bool = { _ in false }
        /// The list changed: the queue goes on with it as it is now.
        var refreshQueue: @MainActor (_ tracks: [Track]) -> Void = { _ in }
    }

    /// Where a queue starts and how it continues.
    enum Start: Equatable {
        /// At this song, in the listener's play mode.
        case track(Int, at: Double? = nil)
        /// At this song, in list order whatever the play mode.
        case inOrder(Int)
        /// At a song the shuffle picks.
        case shuffled
    }

    init?(session: StoreLibrarySession, selection: BrowseSelection, playback: Playback) {
        // Home shows its search among all songs.
        guard let scope = selection == .home ? .all : selection.trackScope else { return nil }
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

    /// An album's header and selection play in list order.
    var playsInOrder: Bool {
        if case .album = selection { true } else { false }
    }

    /// Album rows carry their number where other lists show the cover.
    var showsArtwork: Bool { trackNumbers == nil }

    /// The songs shown: the list, or its matches while searching.
    var ids: [String]? { isSearching ? matches?.ids ?? list.ids.value : list.ids.value }
    var isSearching: Bool { !searchText.isEmpty }
    /// Matches from the rest of the library, under the list's own.
    var moreIDs: [String] { isSearching ? matches?.more ?? [] : [] }

    /// The list as UUIDs, for selection and reordering; parsed once per list.
    var orderedUUIDs: [UUID] {
        guard let ids else { return [] }
        let seq = list.ids.seq
        if uuidIDs.seq != seq || uuidIDs.revision != matchesRevision || uuidIDs.count != ids.count {
            uuidIDs = (seq, matchesRevision, ids.count, ids.compactMap(UUID.init(uuidString:)))
        }
        return uuidIDs.ids
    }

    /// Playlists, albums and artists keep a custom order; All Songs does not.
    var canReorder: Bool {
        switch selection {
        case .playlist, .album, .artist: true
        default: false
        }
    }

    /// The playlist this page shows.
    var playlistID: String? {
        if case .playlist(let id) = selection { id } else { nil }
    }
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
        list.ids.onValueChanged = { [weak self] in
            self?.searchAgain()
            self?.refreshQueue()
        }
        list.start(session: session, scope: scope, order: order)
    }

    func stop() {
        multiselect.clear()
        search("")
        queueTask?.cancel()
        list.stop()
        summary.stop()
        trackNumbers?.stop()
        order = nil
    }

    /// The row for `id` once read.
    func row(_ id: String) -> TrackRowModel? {
        list.row(id).flatMap { Self.rowModel($0, lyric: lyric(id)) }
    }

    /// Row `index` is being shown: read it and the rows a scroll reaches
    /// next, in one go.
    func prepareRows(around index: Int) {
        if let ids { prepareRows(around: index, in: ids) }
    }

    func prepareRows(around index: Int, in ids: [String]) {
        guard ids.indices.contains(index) else { return }
        let window = max(0, index - Self.prefetchBehind)..<min(ids.count, index + Self.prefetchAhead)
        list.ensureRows(ids[window])
    }

    private func lyric(_ id: String) -> LyricMatch? { isSearching ? matches?.lyrics[id] : nil }

    /// A song found by its lyrics is taller: the line is shown under it.
    func rowHeight(_ id: String) -> CGFloat {
        lyric(id) == nil ? Constants.Layout.TrackRow.height : Constants.Layout.TrackRow.lyricSnippetHeight
    }

    func rowsHeight(_ ids: [String]) -> CGFloat {
        let sung = isSearching ? ids.count { matches?.lyrics[$0] != nil } : 0
        return CGFloat(ids.count) * Constants.Layout.TrackRow.height
            + CGFloat(sung) * (Constants.Layout.TrackRow.lyricSnippetHeight - Constants.Layout.TrackRow.height)
    }

    // MARK: Search (design §13)

    /// Keeps the songs of this list that match, best first. The rows shown
    /// stay until the new matches arrive.
    func search(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != searchText else { return }
        searchText = text
        searchTask?.cancel()
        if text.isEmpty {
            indexTask?.cancel()
            indexTask = nil
            matches = nil
            matchesRevision += 1
            return
        }
        multiselect.clear()
        runSearch(after: .milliseconds(150))
        guard indexTask == nil, let updates = session?.search?.updates() else { return }
        indexTask = Task { [weak self] in
            // The first one is the state as it is.
            for await _ in updates.dropFirst() {
                guard !Task.isCancelled else { return }
                self?.searchAgain()
            }
        }
    }

    private func searchAgain() {
        if isSearching { runSearch(after: .zero) }
    }

    private func runSearch(after delay: Duration) {
        guard let session else { return }
        let (text, scope) = (searchText, scope)
        let looksFurther = scope != .all
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, let ids = self.list.ids.value, let search = session.search else { return }
            do {
                let matches = try await session.read { _ in
                    let found = try search.search(text, within: scope == .all ? nil : ids,
                                                  limit: max(100, min(2_000, ids.count)))
                    var matches = Self.matches(found, in: ids)
                    if looksFurther {
                        matches.addMore(try search.search(text, limit: Self.moreLimit + matches.ids.count), limit: Self.moreLimit)
                    }
                    return matches
                }
                guard !Task.isCancelled, self.searchText == text else { return }
                self.matches = matches
                self.matchesRevision += 1
            } catch {
                guard !Task.isCancelled else { return }
                Log.error("[StoreTrackList] search failed: \(error)", category: .library)
            }
        }
    }

    /// Equal scores keep the list's order.
    nonisolated static func matches(_ found: SearchResults, in ids: [String]) -> Matches {
        let positions = Dictionary(ids.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        let hits = found.hits.compactMap { hit in positions[hit.id].map { (hit: hit, position: $0) } }
            .sorted { ($1.hit.score, $0.position) < ($0.hit.score, $1.position) }
        return Matches(ids: hits.map(\.hit.id),
                       lyrics: Dictionary(hits.compactMap { item in item.hit.lyric.map { (item.hit.id, $0) } }) { first, _ in first },
                       isPartial: found.isPartial)
    }

    private nonisolated static let moreLimit = 120
    private static let prefetchBehind = 20
    private static let prefetchAhead = 40

    /// Row `index` showing `id`: album pages number it, other lists show
    /// its cover instead.
    func leadingIndexText(for id: String, at index: Int) -> String? {
        guard let trackNumbers else { return nil }
        return Self.albumNumberText(id: id, index: index, order: order, catalog: trackNumbers.value)
    }

    /// In the album's own order, a catalog lookup's positions ("–" for
    /// a song it did not match); otherwise 1…n as shown.
    nonisolated static func albumNumberText(id: String, index: Int, order: TrackOrder?, catalog: [String: Int]?) -> String {
        if order?.sort == .custom, let catalog, !catalog.isEmpty {
            return catalog[id].map(String.init) ?? "–"
        }
        return String(index + 1)
    }

    /// Plays the list's playable songs in its order, from `id`; while
    /// searching the whole list still follows. `time`: from the line
    /// that matched.
    func play(from id: String, at time: Double? = nil) async throws {
        guard let tracks = try await playableTracks(),
              let target = UUID(uuidString: id),
              let index = tracks.firstIndex(where: { $0.id == target }) else { return }
        play(tracks, .track(index, at: time))
    }

    /// Plays 「更多结果」 from `id`: a queue of its own, not this list's.
    func playMore(from id: String, at time: Double? = nil) async throws {
        let tracks = try await playback.tracks(moreIDs).filter { $0.availability != .missing }
        guard let target = UUID(uuidString: id), let index = tracks.firstIndex(where: { $0.id == target }) else { return }
        playback.play(tracks, .track(index, at: time), .librarySelection("search"))
    }

    private func play(_ tracks: [Track], _ start: Start) {
        queuedIDs = tracks.map(\.id)
        playback.play(tracks, start, queueSource)
    }

    /// Songs added, removed or reordered here reach the queue this list
    /// started.
    private func refreshQueue() {
        queueTask?.cancel()
        guard playback.isQueued(queueSource) else { return }
        queueTask = Task { [weak self] in
            guard let self, let tracks = try? await self.playableTracks(), !Task.isCancelled,
                  tracks.map(\.id) != self.queuedIDs, self.playback.isQueued(self.queueSource) else { return }
            self.queuedIDs = tracks.map(\.id)
            self.playback.refreshQueue(tracks)
        }
    }

    /// Queues these songs after the current one; returns how many joined.
    func playNext(_ ids: [UUID]) async throws -> Int {
        let tracks = try await playback.tracks(ids.map(\.uuidString))
        return playback.playNext(tracks)
    }

    /// The toolbar's play item in selection mode: an album's selected
    /// songs in order, other pages' shuffled.
    func playSelection() async throws {
        let ids = multiselect.selected(in: orderedUUIDs).map(\.uuidString)
        let tracks = try await playback.tracks(ids)
        guard !tracks.isEmpty else { return }
        // Songs picked out of the whole library are a list of their own.
        playback.play(tracks, playsInOrder ? .inOrder(0) : .shuffled,
                      selection == .allSongs ? .librarySelection("allSongs-selection") : queueSource)
    }

    /// The header's play button: an album from its first song in order,
    /// other pages shuffled.
    func playAll() async throws {
        guard let tracks = try await playableTracks(), !tracks.isEmpty else { return }
        play(tracks, playsInOrder ? .inOrder(0) : .shuffled)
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

    static func rowModel(_ row: TrackRow, lyric: LyricMatch? = nil) -> TrackRowModel? {
        guard let id = UUID(uuidString: row.id) else { return nil }
        return TrackRowModel(
            id: id,
            title: row.title,
            artist: row.artist,
            lyricSnippetLine: lyric?.line,
            lyricSnippetStartTime: lyric?.time,
            lyricHighlightRanges: lyric?.highlights.map { SearchHighlightRange(location: $0.location, length: $0.length) } ?? [],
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
                case .track(let index, let time):
                    guard tracks.indices.contains(index) else { return }
                    if let time {
                        coordinator.playTrack(tracks[index], inQueueFrom: tracks, seekTo: time, libraryQueueSource: source)
                    } else {
                        coordinator.playTrack(tracks[index], inQueueFrom: tracks, libraryQueueSource: source)
                    }
                case .inOrder(let index):
                    guard tracks.indices.contains(index) else { return }
                    coordinator.playTracks(tracks, startingAt: index, libraryQueueSource: source,
                                           startPolicy: .forceSequentialTemporary)
                case .shuffled:
                    coordinator.playRandomTracks(tracks, libraryQueueSource: source)
                }
            },
            playNext: { [weak session] tracks in
                session?.playback?.playbackCoordinator.insertTracksAfterCurrent(tracks) ?? 0
            },
            isQueued: { [weak session] source in
                guard let player = session?.playback?.playerViewModel else { return false }
                return player.currentTrack != nil && player.activeLibraryQueueSource == source
            },
            refreshQueue: { [weak session] tracks in session?.playback?.playerViewModel.refreshQueueContext(tracks) })
    }
}
