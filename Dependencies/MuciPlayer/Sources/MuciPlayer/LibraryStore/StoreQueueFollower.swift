//
//  StoreQueueFollower.swift
//  kmgccc_player
//
//  Songs added to, taken out of or reordered in the list a queue was
//  started from reach the queue, whichever page is open. Editing the queue
//  itself ends this.
//

import Foundation
import MuciFoundation
import MuciLibraryStore
import MuciModels

extension LibraryQueueSource {
    /// Names a playlist played in its own order, whatever its page is sorted by.
    private static let ownOrderPrefix = "ordered-playlist-"
    private static let partSuffix = "-selection"
    private static let lists: [(prefix: String, make: (String) -> BrowseSelection)] = [
        ("playlist-", BrowseSelection.playlist), ("sidebar-playlist-", BrowseSelection.playlist), ("all-playlists-", BrowseSelection.playlist),
        ("home-playlist-", BrowseSelection.playlist), (ownOrderPrefix, BrowseSelection.playlist),
        ("album-", BrowseSelection.album), ("home-album-", BrowseSelection.album),
        ("artist-", BrowseSelection.artist), ("home-artist-", BrowseSelection.artist)
    ]

    /// Some songs picked out of the list on this page.
    static func part(of page: BrowseSelection) -> Self { .librarySelection(page.queueIdentity + partSuffix) }
    public static func playlistInOwnOrder(_ id: String) -> Self { .librarySelection(ownOrderPrefix + id) }

    /// The list the queue came from, whole or in part.
    public var list: BrowseSelection? {
        let name = isPart ? String(identity.dropLast(Self.partSuffix.count)) : identity
        if name == "home-ranking" { return nil }
        if name == "allSongs" || name == "home" { return .allSongs }
        return Self.lists.first { name.hasPrefix($0.prefix) }.map { $0.make(String(name.dropFirst($0.prefix.count))) }
    }

    var isPlaylist: Bool { if case .playlist? = list { true } else { false } }
    var isPart: Bool { identity.hasSuffix(Self.partSuffix) }
    var keepsOwnOrder: Bool { identity.hasPrefix(Self.ownOrderPrefix) }
}

@MainActor
final class StoreQueueFollower {
    private let player: PlayerViewModel
    /// The songs of the list as playback has them.
    private let listed: () -> [Track]
    private let tracks: ([String]) async throws -> [Track]
    private var update: Task<Void, Never>?
    /// The listener chose another order since the last update.
    private var isReordered = false

    /// A burst of edits, such as an import, rebuilds the queue once.
    private static let settling = Duration.milliseconds(200)

    init(player: PlayerViewModel, listed: @escaping () -> [Track], tracks: @escaping ([String]) async throws -> [Track]) {
        self.player = player
        self.listed = listed
        self.tracks = tracks
    }

    func close() { update?.cancel() }

    func follow(_ event: ChangeEvent, in session: StoreLibrarySession) {
        guard let source, let scope = source.list?.trackScope else { return }
        if case .batch(let batch) = event {
            // Plays alone never move the songs of a running queue.
            let orderChanged = scope.orderScope.map { batch.orders.contains("\($0.type):\($0.id)") } ?? false
            guard ChangeDependency(membership: scope).listAffected(by: batch) || orderChanged else { return }
            if orderChanged { isReordered = true }
        }
        update?.cancel()
        update = Task { [weak self, weak session] in
            try? await Task.sleep(for: Self.settling)
            guard !Task.isCancelled, let session else { return }
            await self?.refresh(source, scope, in: session)
        }
    }

    private var source: LibraryQueueSource? {
        guard player.currentTrack != nil, let source = player.activeLibraryQueueSource, !source.isPart else { return nil }
        return source
    }

    private func refresh(_ source: LibraryQueueSource, _ scope: TrackScope, in session: StoreLibrarySession) async {
        let keepsOwnOrder = source.keepsOwnOrder
        do {
            let list = try await session.read { store -> (ids: [String], sort: TrackSort)? in
                if case .playlist(let id) = scope {
                    // A deleted playlist plays on as it was.
                    guard try !store.playlistRecords([id]).value.isEmpty else { return nil }
                    if keepsOwnOrder { return (try store.playlistTrackIDs(id), .custom) }
                }
                let order = try store.trackOrder(for: scope)
                return (try store.trackIDs(scope: scope, sort: order.sort, ascending: order.ascending, playableOnly: true).value, order.sort)
            }
            guard let list, !Task.isCancelled else { return }
            // Songs that all went to another album or artist play on.
            if list.ids.isEmpty, !source.isPlaylist { return }
            let isReordered = self.isReordered
            self.isReordered = false
            let known = Dictionary(listed().map { ($0.id.uuidString, $0) }) { first, _ in first }
            let isSame = Set(list.ids) == Set(known.keys)
            // Sorted by plays, the songs would trade places while they play.
            if isSame, !isReordered, [.playCount, .preference].contains(list.sort) { return }
            let added = Dictionary(try await tracks(list.ids.filter { known[$0] == nil }).map { ($0.id.uuidString, $0) }) { first, _ in first }
            let songs = list.ids.compactMap { known[$0] ?? added[$0] }.filter { $0.availability != .missing }
            guard !Task.isCancelled, self.source == source, songs.map(\.id) != listed().map(\.id) else { return }
            player.refreshQueueContext(songs)
        } catch {
            guard !Task.isCancelled else { return }
            Log.error("[QueueFollower] list not read: \(error)", category: .playback)
        }
    }
}
