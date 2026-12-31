import Foundation
import MuciLibraryStore
import MuciPlayer
import PlayerAutomationProtocol

/// How the library's lists are sorted, and the orders made by hand. The
/// window shows the same choices, so it follows a change at once.
@MainActor
struct AutomationOrderHandler {
    /// One list: a top-level page, or the songs of one playlist, album or artist.
    private nonisolated struct Target: Sendable {
        var scope: OrderScope
        var tracks: TrackScope?
        /// As the client names it: an ID, or an album key.
        var id: String?
        var keys: [String]

        var albumID: String? { if case .album(let id)? = tracks { id } else { nil } }
        var isPlaylist: Bool { if case .playlist? = tracks { true } else { false } }
    }

    private nonisolated struct State: Sendable, Encodable {
        var sortKey: String
        var ascending: Bool
        /// As the client names them.
        var items: [String]
        /// An album's numbers from the catalog.
        var numbers: [String: Int]?
    }

    func get(_ call: AutomationCall) async throws -> AutomationLibraryOrderResult {
        let target = try await target(call)
        return try result(target, try await call.session.read { try Self.state(target, in: $0) }, call)
    }

    func set(_ call: AutomationCall) async throws -> AutomationLibraryOrderResult {
        let parameters = call.parameters, target = try await target(call), dryRun = try call.dryRun()
        let current = try await call.session.read { try Self.state(target, in: $0) }
        try call.expect(try parameters.string("expectedRevision"), is: try Self.revision(target, current), message: "The order changed since it was queried.")
        if try parameters.boolean("useCatalog", default: false) || parameters.values["catalogAlbumID"] != nil {
            return try await followCatalog(target, current, call)
        }
        var next = current
        let direction = try parameters.string("direction")
        guard [nil, "ascending", "descending"].contains(direction) else { throw AutomationParameterError.invalidValue("direction") }
        let items = parameters.values["itemIDs"] == nil ? nil : try parameters.array("itemIDs").map { value -> String in
            guard case .string(let item) = value else { throw AutomationParameterError.invalidValue("itemIDs") }
            return UUID(uuidString: item)?.uuidString ?? item
        }
        if let items {
            guard target.keys.contains("custom"), !items.isEmpty, Set(items).count == items.count else { throw AutomationParameterError.invalidValue("itemIDs") }
            guard try parameters.string("sortKey") ?? "custom" == "custom" else { throw AutomationParameterError.invalidValue("sortKey") }
            let stored = try await call.session.read { try Self.stored(items, target, in: $0) }
            let ascending = direction.map { $0 == "ascending" } ?? current.ascending
            next = State(sortKey: "custom", ascending: ascending, items: items, numbers: current.numbers)
            if !dryRun {
                try await call.session.write { store in
                    if case .playlist(let id)? = target.tracks {
                        _ = try await store.reorderPlaylist(id, trackIDs: stored, ascending: ascending)
                    } else {
                        _ = try await store.setCustomOrder(target.scope, itemIDs: stored, ascending: ascending)
                    }
                }
            }
        } else {
            let key = try parameters.string("sortKey")
            guard key != nil || direction != nil else { throw AutomationParameterError.missing("sortKey, direction or itemIDs") }
            if let key {
                guard target.keys.contains(key) else { throw AutomationParameterError.invalidValue("sortKey") }
                next.sortKey = key
            }
            if let direction { next.ascending = direction == "ascending" }
            // The direction turns a custom order around.
            if current.sortKey == "custom", next.sortKey == "custom", next.ascending != current.ascending { next.items.reverse() }
            if !dryRun {
                let saved = next
                _ = try await call.session.write { try await $0.setCollectionOrder(target.scope, sortKey: saved.sortKey, ascending: saved.ascending) }
            }
        }
        if !dryRun {
            await call.session.browse?.ordersChanged()
            next = try await call.session.read { try Self.state(target, in: $0) }
        }
        return try result(target, next, call, applied: !dryRun, dryRun: dryRun, message: dryRun ? "Preview only. The order was not changed." : "The order was saved and is shown in the App.")
    }

    /// The album editor's "联网整理曲序".
    private func followCatalog(_ target: Target, _ current: State, _ call: AutomationCall) async throws -> AutomationLibraryOrderResult {
        let parameters = call.parameters
        guard let album = target.albumID, ["sortKey", "direction", "itemIDs"].allSatisfy({ parameters.values[$0] == nil }),
              try parameters.boolean("useCatalog", default: true) else { throw AutomationParameterError.invalidValue("useCatalog") }
        if try call.dryRun() {
            return try result(target, current, call, dryRun: true, message: "Preview only. The album would be sorted as the online catalog lists it.")
        }
        let outcome = await StoreAlbumOrdering(session: call.session).organize(album, catalogAlbumID: try parameters.string("catalogAlbumID"))
        if let failure = outcome.failures.first {
            throw AutomationFailure(failure.reason == .writeFailed ? .internalError : .serverUnavailable, failure.detail,
                                    details: .object(["reason": .string(failure.reason.rawValue)]))
        }
        await call.session.browse?.ordersChanged()
        let isChanged = outcome.updatedAlbumCount > 0
        return try result(target, try await call.session.read { try Self.state(target, in: $0) }, call, applied: isChanged,
                          message: isChanged ? "The album is sorted as the online catalog lists it." : "The album already has this order.")
    }

    // MARK: Lists

    private func target(_ call: AutomationCall) async throws -> Target {
        let entity = try await call.entity(tracks: false)
        if let name = try call.parameters.string("scope") {
            guard entity == nil else { throw AutomationParameterError.invalidValue("scope") }
            return switch name {
            case "allSongs": Target(scope: .allSongs, tracks: .all, keys: TrackScope.all.sortKeys.map(\.rawValue))
            case "allAlbums": Target(scope: .allAlbums, keys: AlbumSort.allCases.map(\.rawValue))
            case "allArtists": Target(scope: .allArtists, keys: ArtistSort.allCases.map(\.rawValue))
            case "allPlaylists": Target(scope: .allPlaylists, keys: PlaylistSort.allCases.map(\.rawValue))
            default: throw AutomationParameterError.invalidValue("scope")
            }
        }
        func keys(_ scope: TrackScope) -> [String] { scope.sortKeys.map(\.rawValue) }
        return switch entity {
        case .playlist(let playlist): Target(scope: .playlist(playlist.id), tracks: .playlist(playlist.id), id: playlist.id, keys: keys(.playlist(playlist.id)))
        case .album(let album): Target(scope: .album(album.id), tracks: .album(album.id), id: album.canonicalKey, keys: keys(.album(album.id)))
        case .artist(let artist): Target(scope: .artist(artist.id), tracks: .artist(artist.id), id: artist.id, keys: keys(.artist(artist.id)))
        default: throw AutomationParameterError.missing("scope, or exactly one of artistID, albumKey or playlistID")
        }
    }

    private nonisolated static func state(_ target: Target, in store: LibraryStore) throws -> State {
        if let tracks = target.tracks {
            let order = try store.trackOrder(for: tracks)
            let items = target.isPlaylist ? try store.playlistTrackIDs(target.scope.id) : tracks == .all ? [] : try store.customOrder(target.scope)
            return State(sortKey: order.sort.rawValue, ascending: order.ascending, items: items, numbers: try target.albumID.map { try store.albumTrackNumbers($0).value })
        }
        func state(_ key: String, _ ascending: Bool) throws -> State {
            var items = try store.customOrder(target.scope)
            if target.scope == .allAlbums {
                let keys = Dictionary(try store.albumRecords(items).value.map { ($0.id, $0.canonicalKey) }) { first, _ in first }
                items = items.compactMap { keys[$0] }
            }
            return State(sortKey: key, ascending: ascending, items: items)
        }
        switch target.scope {
        case .allAlbums:
            let order = try store.collectionOrder(target.scope, as: AlbumSort.self) ?? AlbumSort.defaultOrder
            return try state(order.sort.rawValue, order.ascending)
        case .allArtists:
            let order = try store.collectionOrder(target.scope, as: ArtistSort.self) ?? ArtistSort.defaultOrder
            return try state(order.sort.rawValue, order.ascending)
        default:
            let order = try store.collectionOrder(target.scope, as: PlaylistSort.self) ?? PlaylistSort.defaultOrder
            return try state(order.sort.rawValue, order.ascending)
        }
    }

    /// The database's names for the client's items, every one checked.
    private nonisolated static func stored(_ items: [String], _ target: Target, in store: LibraryStore) throws -> [String] {
        let stored: [String], known: Set<String>
        if let tracks = target.tracks {
            stored = items
            known = Set(try store.trackIDs(scope: tracks, sort: .title).value)
            if target.isPlaylist, known.count != items.count { throw AutomationParameterError.invalidValue("itemIDs") }
        } else if target.scope == .allAlbums {
            stored = try items.compactMap { try store.albumID(canonicalKey: $0) }
            known = Set(stored)
            if stored.count != items.count { throw AutomationParameterError.missingResource("itemIDs") }
        } else if target.scope == .allArtists {
            stored = items
            known = Set(try store.artistRecords(items).value.map(\.id))
        } else {
            stored = items
            known = Set(try store.playlistRecords().value.map(\.id))
        }
        guard known.isSuperset(of: stored) else { throw AutomationParameterError.missingResource("itemIDs") }
        return stored
    }

    private nonisolated static func revision(_ target: Target, _ state: State) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(AutomationLibraryQueries.digest("order-v1-", try encoder.encode(state)).prefix(41))
    }

    private func result(_ target: Target, _ state: State, _ call: AutomationCall, applied: Bool = false, dryRun: Bool = false,
                        message: String? = nil) throws -> AutomationLibraryOrderResult {
        AutomationLibraryOrderResult(
            libraryID: call.libraryID, scope: target.scope.type, targetID: target.id, sortKey: state.sortKey, direction: state.ascending ? "ascending" : "descending",
            allowedSortKeys: target.keys, itemIDs: state.items, catalogTrackNumbers: state.numbers, revision: try Self.revision(target, state), applied: applied, dryRun: dryRun, message: message)
    }
}
