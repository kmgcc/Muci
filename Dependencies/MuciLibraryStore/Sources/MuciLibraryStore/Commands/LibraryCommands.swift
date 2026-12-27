import Foundation
import GRDB

/// Where a sort choice or custom order applies: an album, artist or
/// playlist's track list, or a top-level collection list ("albums",
/// "artists", "playlists", … with an empty `id`), as v1 `ordering.json`.
public struct OrderScope: Sendable, Hashable {
    public var type: String
    public var id: String

    public init(type: String, id: String = "") {
        self.type = type
        self.id = id
    }

    public static func album(_ id: String) -> OrderScope { OrderScope(type: "album", id: id) }
    public static func artist(_ id: String) -> OrderScope { OrderScope(type: "artist", id: id) }
    public static func playlist(_ id: String) -> OrderScope { OrderScope(type: "playlist", id: id) }

    var key: String { "\(type):\(id)" }
}

/// A track list's sort choice.
public struct TrackOrder: Sendable, Hashable {
    public var sort: TrackSort
    public var ascending: Bool

    public init(sort: TrackSort, ascending: Bool) {
        self.sort = sort
        self.ascending = ascending
    }
}

/// A collection list's sort choice.
public struct CollectionOrder<Sort: RawRepresentable & Sendable & Hashable>: Sendable, Hashable where Sort.RawValue == String {
    public var sort: Sort
    public var ascending: Bool

    public init(sort: Sort, ascending: Bool) {
        self.sort = sort
        self.ascending = ascending
    }
}

/// A `library_setting` value. Settings keep their stored SQLite type.
public enum SettingValue: Sendable, Equatable {
    case text(String)
    case integer(Int64)
    case real(Double)
    case data(Data)

    var databaseValue: DatabaseValue {
        switch self {
        case .text(let value): value.databaseValue
        case .integer(let value): value.databaseValue
        case .real(let value): value.databaseValue
        case .data(let value): value.databaseValue
        }
    }

    init?(_ value: DatabaseValue) {
        switch value.storage {
        case .null: return nil
        case .int64(let value): self = .integer(value)
        case .double(let value): self = .real(value)
        case .string(let value): self = .text(value)
        case .blob(let value): self = .data(value)
        }
    }
}

public struct SourceInput: Sendable {
    public enum Kind: String, Sendable { case directory, file }
    public var kind: Kind
    public var displayName: String
    public var bookmark: Data?
    public var path: String?
    public var volumeUUID: String?
    public var monitorPolicy: String

    public init(kind: Kind, displayName: String, bookmark: Data?, path: String?, volumeUUID: String? = nil, monitorPolicy: String = "on") {
        self.kind = kind
        self.displayName = displayName
        self.bookmark = bookmark
        self.path = path
        self.volumeUUID = volumeUUID
        self.monitorPolicy = monitorPolicy
    }
}

/// Ordering, settings and source commands.
extension LibraryStore {
    // MARK: Ordering

    // A custom order is one arrangement read in the list's direction: stored
    // positions run ascending, and a list sorted by custom descending shows
    // them last first. Songs that join later go to the end of the positions,
    // so they show at the end ascending and on top descending, as in v1.
    // Callers name items in the order shown; how they are stored stays here.

    /// Saves the list's sort choice; keys are strings ("title", "custom", …).
    /// Choosing custom shows the arrangement as it was made, in either
    /// direction, and starts from the order shown when there is none.
    /// Changing the direction of a custom order turns it around.
    @discardableResult
    public func setCollectionOrder(_ scope: OrderScope, sortKey: String, ascending: Bool) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            let wasCustom = try Self.showsCustomOrder(db, scope)
            if sortKey == Self.customKey, !wasCustom {
                if try !Self.isArranged(db, scope) {
                    try self.putCustomOrder(db, scope, items: try self.shownItems(db, scope), context: &context)
                }
                if !ascending { try self.reverseCustomOrder(db, scope, context: &context) }
            } else if sortKey != Self.customKey, try Self.isCustomReversed(db, scope) {
                try self.reverseCustomOrder(db, scope, context: &context)
            }
            try self.putSortChoice(db, scope, sortKey: sortKey, ascending: ascending, context: &context)
        }
    }

    /// Replaces the custom order with `itemIDs`, in the order shown.
    /// Duplicates keep their first place. `ascending` also makes custom, in
    /// that direction, the scope's sort choice (a drag in a sorted list).
    /// Playlists order their members with `reorderPlaylist` instead.
    @discardableResult
    public func setCustomOrder(_ scope: OrderScope, itemIDs: [String], ascending: Bool? = nil) async throws -> LibraryChangeBatch? {
        guard scope.type != "playlist" else { throw CommandError.invalid("a playlist's order is its entries': use reorderPlaylist") }
        var seen = Set<String>()
        let items = itemIDs.filter { seen.insert($0).inserted }
        return try await perform { db, context in
            let isReversed = try ascending.map { !$0 } ?? Self.isCustomReversed(db, scope)
            try self.putCustomOrder(db, scope, items: isReversed ? items.reversed() : items, context: &context)
            if let ascending { try self.putSortChoice(db, scope, sortKey: Self.customKey, ascending: ascending, context: &context) }
        }
    }

    static let customKey = "custom"

    /// Replaces the scope's saved positions with `items`, ascending and
    /// already free of duplicates.
    func putCustomOrder(_ db: Database, _ scope: OrderScope, items: [String], context: inout CommandContext) throws {
        let current = try Self.customPositions(db, scope)
        guard current != items else { return }
        try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type = ? AND scope_id = ?", arguments: [scope.type, scope.id])
        let statement = try db.makeStatement(sql: "INSERT INTO collection_custom_position (scope_type, scope_id, item_id, position) VALUES (?, ?, ?, ?)")
        for (position, item) in items.enumerated() {
            try statement.execute(arguments: [scope.type, scope.id, item, position])
        }
        context.batch.orders.insert(scope.key)
    }

    func putSortChoice(_ db: Database, _ scope: OrderScope, sortKey: String, ascending: Bool, context: inout CommandContext) throws {
        if let current = try Self.savedOrder(db, scope), current == (sortKey, ascending) { return }
        try db.execute(sql: "INSERT OR REPLACE INTO collection_order (scope_type, scope_id, sort_key, sort_order) VALUES (?, ?, ?, ?)",
                       arguments: [scope.type, scope.id, sortKey, ascending ? "ascending" : "descending"])
        context.batch.orders.insert(scope.key)
    }

    /// Turns the stored positions around, so that a change of direction
    /// leaves the arrangement as it is shown.
    func reverseCustomOrder(_ db: Database, _ scope: OrderScope, context: inout CommandContext) throws {
        if scope.type == "playlist" {
            // A server's order stays as the server has it.
            guard try Self.server(ofPlaylist: scope.id, db) == nil else { return }
            try db.execute(sql: """
                UPDATE playlist_entry SET position = last.position - playlist_entry.position
                FROM (SELECT max(position) AS position FROM playlist_entry WHERE playlist_id = ?1) AS last WHERE playlist_id = ?1
                """, arguments: [scope.id])
            if db.changesCount > 1 { context.batch.playlistEntries.insert(scope.id) }
        } else {
            try putCustomOrder(db, scope, items: try Self.existingCustomPositions(db, scope).reversed(), context: &context)
        }
    }

    static func customPositions(_ db: Database, _ scope: OrderScope) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT item_id FROM collection_custom_position WHERE scope_type = ? AND scope_id = ? ORDER BY position",
                            arguments: [scope.type, scope.id])
    }

    private static func existingCustomPositions(_ db: Database, _ scope: OrderScope) throws -> [String] {
        switch scope.type {
        case "allPlaylists":
            return try String.fetchAll(db, sql: """
                SELECT cp.item_id FROM collection_custom_position cp JOIN playlist e ON e.id = cp.item_id
                WHERE cp.scope_type = ? AND cp.scope_id = ? ORDER BY cp.position
                """, arguments: [scope.type, scope.id])
        case "allAlbums":
            return try String.fetchAll(db, sql: """
                SELECT cp.item_id FROM collection_custom_position cp JOIN album e ON e.id = cp.item_id
                WHERE cp.scope_type = ? AND cp.scope_id = ? ORDER BY cp.position
                """, arguments: [scope.type, scope.id])
        case "allArtists":
            return try String.fetchAll(db, sql: """
                SELECT cp.item_id FROM collection_custom_position cp JOIN artist e ON e.id = cp.item_id
                WHERE cp.scope_type = ? AND cp.scope_id = ? ORDER BY cp.position
                """, arguments: [scope.type, scope.id])
        case "album":
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM album WHERE id = ?)", arguments: [scope.id]) == true else {
                return try customPositions(db, scope)
            }
            return try String.fetchAll(db, sql: """
                SELECT cp.item_id FROM collection_custom_position cp JOIN track e ON e.id = cp.item_id AND e.album_id = cp.scope_id
                WHERE cp.scope_type = ? AND cp.scope_id = ? ORDER BY cp.position
                """, arguments: [scope.type, scope.id])
        case "artist":
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM artist WHERE id = ?)", arguments: [scope.id]) == true else {
                return try customPositions(db, scope)
            }
            return try String.fetchAll(db, sql: """
                SELECT cp.item_id FROM collection_custom_position cp
                JOIN track_artist ta ON ta.track_id = cp.item_id AND ta.artist_id = cp.scope_id
                WHERE cp.scope_type = ? AND cp.scope_id = ? GROUP BY cp.item_id ORDER BY min(cp.position)
                """, arguments: [scope.type, scope.id])
        default:
            return try customPositions(db, scope)
        }
    }

    static func savedOrder(_ db: Database, _ scope: OrderScope) throws -> (sortKey: String, ascending: Bool)? {
        try Row.fetchOne(db, sql: "SELECT sort_key, sort_order FROM collection_order WHERE scope_type = ? AND scope_id = ?",
                         arguments: [scope.type, scope.id])
            .map { ($0["sort_key"], ($0["sort_order"] as String) != "descending") }
    }

    /// A playlist always has its entries' order; any other list has a
    /// custom order once positions for existing items are saved.
    static func isArranged(_ db: Database, _ scope: OrderScope) throws -> Bool {
        if scope.type == "playlist" { return true }
        return try !existingCustomPositions(db, scope).isEmpty
    }

    private static func showsCustomOrder(_ db: Database, _ scope: OrderScope) throws -> Bool {
        guard try savedOrder(db, scope)?.sortKey == customKey else { return false }
        return try isArranged(db, scope)
    }

    /// The list is sorted by custom descending: positions show last first.
    static func isCustomReversed(_ db: Database, _ scope: OrderScope) throws -> Bool {
        guard let saved = try savedOrder(db, scope), saved.sortKey == customKey else { return false }
        return !saved.ascending
    }

    /// Everything in the list, in the order it is shown now.
    private func shownItems(_ db: Database, _ scope: OrderScope) throws -> [String] {
        func ids<Sort>(_ standard: CollectionOrder<Sort>, _ list: (CollectionOrder<Sort>) throws -> [String]) throws -> [String] {
            let saved = try Self.savedOrder(db, scope).flatMap { saved in
                Sort(rawValue: saved.sortKey).map { CollectionOrder(sort: $0, ascending: saved.ascending) }
            }
            return try list(saved ?? standard)
        }
        switch scope {
        case .allAlbums: return try ids(AlbumSort.defaultOrder) { try self.albums(db, sortedBy: $0.sort, ascending: $0.ascending).map(\.id) }
        case .allArtists: return try ids(ArtistSort.defaultOrder) { try self.artists(db, sortedBy: $0.sort, ascending: $0.ascending).map(\.id) }
        case .allPlaylists: return try ids(PlaylistSort.defaultOrder) { try self.playlists(db, sortedBy: $0.sort, ascending: $0.ascending).map(\.id) }
        default:
            let list: TrackScope
            switch scope.type {
            case "album": list = .album(scope.id)
            case "artist": list = .artist(scope.id)
            default: return []
            }
            let order = try Self.trackOrder(db, for: list)
            let (sql, arguments) = Self.trackIDsSQL(scope: list, sort: order.sort, ascending: order.ascending, playableOnly: false)
            return try String.fetchAll(db, sql: sql, arguments: arguments)
        }
    }

    /// A top-level list's saved choice; `nil` when none or not a key of `Sort`.
    public func collectionOrder<Sort>(_ scope: OrderScope, as _: Sort.Type) throws -> CollectionOrder<Sort>? {
        try collectionOrder(scope).flatMap { saved in Sort(rawValue: saved.sortKey).map { CollectionOrder(sort: $0, ascending: saved.ascending) } }
    }

    public func collectionOrder(_ scope: OrderScope) throws -> (sortKey: String, ascending: Bool)? {
        try pool.read { db in try Self.savedOrder(db, scope) }
    }

    /// The order a track list opens in:
    /// the list's saved choice, else the All Songs choice (never custom),
    /// else imported, newest first. A saved custom order counts only where
    /// one exists: a playlist always has its entry order, an album or artist
    /// needs saved positions.
    public func trackOrder(for scope: TrackScope) throws -> TrackOrder {
        try pool.read { db in try Self.trackOrder(db, for: scope) }
    }

    static func trackOrder(_ db: Database, for scope: TrackScope) throws -> TrackOrder {
        // An artist's songs by artist are its songs by title.
        func offered(_ sort: TrackSort) -> TrackSort { scope.isArtist && sort == .artist ? .title : sort }
        let allSongs = try savedOrder(db, .allSongs)
        let shared = allSongs.flatMap { TrackSort(rawValue: $0.sortKey) }.flatMap { $0 == .custom ? nil : $0 }
        let fallback = TrackOrder(sort: offered(shared ?? .importedAt), ascending: allSongs?.ascending ?? false)
        guard scope != .all, let orderScope = scope.orderScope,
              let own = try savedOrder(db, orderScope), let sort = TrackSort(rawValue: own.sortKey) else { return fallback }
        if sort == .custom, try !isArranged(db, orderScope) { return fallback }
        return TrackOrder(sort: offered(sort), ascending: own.ascending)
    }

    /// The saved custom order as the list shows it.
    public func customOrder(_ scope: OrderScope) throws -> [String] {
        try pool.read { db in try Self.shownCustomOrder(db, scope) }
    }

    static func shownCustomOrder(_ db: Database, _ scope: OrderScope) throws -> [String] {
        let items = try existingCustomPositions(db, scope)
        return try isCustomReversed(db, scope) ? items.reversed() : items
    }

    // MARK: Settings

    /// `nil` removes the key.
    @discardableResult
    public func setSetting(_ key: String, _ value: SettingValue?) async throws -> LibraryChangeBatch? {
        guard !key.isEmpty else { throw CommandError.invalid("setting key is empty") }
        return try await perform { db, context in
            let current = try DatabaseValue.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [key])
            guard current.flatMap(SettingValue.init) != value else { return }
            if let value {
                try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES (?, ?)", arguments: [key, value.databaseValue])
            } else {
                try db.execute(sql: "DELETE FROM library_setting WHERE key = ?", arguments: [key])
            }
            context.batch.settings.insert(key)
        }
    }

    public func setting(_ key: String) throws -> SettingValue? {
        try pool.read { db in
            try DatabaseValue.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [key]).flatMap(SettingValue.init)
        }
    }

    // MARK: Sources

    /// Records a new source; scanning it is the sync engine's work.
    public func addSource(_ input: SourceInput, id: String = UUID().uuidString) async throws -> String {
        try await addSources([(id, input)])
        return id
    }

    /// Many at once, for files chosen one by one.
    public func addSources(_ inputs: [(id: String, input: SourceInput)]) async throws {
        guard !inputs.isEmpty else { return }
        _ = try await perform { db, context in
            let insert = try db.cachedStatement(sql: """
                INSERT INTO source (id, kind, display_name, root_bookmark, last_known_path, volume_uuid, monitor_policy, status, updated_seq, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'available', ?, ?)
                """)
            for (id, input) in inputs {
                let name = input.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw CommandError.invalid("source name is empty") }
                try insert.execute(arguments: [id, input.kind.rawValue, name, input.bookmark, input.path, input.volumeUUID, input.monitorPolicy,
                                               context.seq, context.now])
                context.batch.sources.insert(id)
            }
        }
    }

    /// Which of these sources no song comes from.
    public func sourcesWithoutSongs(_ ids: [String]) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT id FROM source s WHERE id IN (SELECT value FROM json_each(?))
                  AND NOT EXISTS (SELECT 1 FROM media_location ml WHERE ml.source_id = s.id)
                """, arguments: [EffectiveMetadata.jsonArray(ids)])
        }
    }

    /// After an import: single-file sources whose file did not come in.
    public func removeEmptyFileSources(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        _ = try await perform { db, context in
            let empty = try String.fetchAll(db, sql: """
                SELECT id FROM source s WHERE kind = 'file' AND id IN (SELECT value FROM json_each(?))
                  AND NOT EXISTS (SELECT 1 FROM media_location ml WHERE ml.source_id = s.id)
                """, arguments: [EffectiveMetadata.jsonArray(ids)])
            for id in empty {
                try db.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id])
                try context.tombstone(db, "source", id)
                context.batch.sources.insert(id)
            }
        }
    }

    /// Changes the given fields; `nil` leaves a field as it is.
    @discardableResult
    public func updateSource(_ id: String, displayName: String? = nil, monitorPolicy: String? = nil, status: String? = nil,
                             bookmark: Data? = nil, path: String? = nil) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard let row = try Row.fetchOne(db, sql: "SELECT display_name, monitor_policy, status, root_bookmark, last_known_path FROM source WHERE id = ?",
                                             arguments: [id]) else { throw CommandError.notFound(id) }
            let name: String = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? row["display_name"]
            guard !name.isEmpty else { throw CommandError.invalid("source name is empty") }
            let values: [DatabaseValue] = [name.databaseValue, (monitorPolicy ?? row["monitor_policy"]).databaseValue,
                                           (status ?? row["status"]).databaseValue, bookmark?.databaseValue ?? row["root_bookmark"],
                                           path?.databaseValue ?? row["last_known_path"]]
            let old: [DatabaseValue] = [row["display_name"], row["monitor_policy"], row["status"], row["root_bookmark"], row["last_known_path"]]
            guard values != old else { return }
            try db.execute(sql: """
                UPDATE source SET display_name = ?, monitor_policy = ?, status = ?, root_bookmark = ?, last_known_path = ?, updated_seq = ?
                WHERE id = ?
                """, arguments: StatementArguments(values) + [context.seq, id])
            context.batch.sources.insert(id)
        }
    }

    /// Replaces the source's excluded folders. Songs below a newly excluded
    /// folder, and nowhere else, stay in the library as missing: their
    /// likes and statistics are there when the folder is taken back in and
    /// scanned.
    @discardableResult
    public func setExcludedPaths(_ id: String, _ paths: Set<String>) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM source WHERE id = ?", arguments: [id]) == true else { throw CommandError.notFound(id) }
            let current = Set(try String.fetchAll(db, sql: "SELECT relative_path FROM source_excluded_path WHERE source_id = ?", arguments: [id]))
            guard current != paths else { return }
            for path in current.subtracting(paths) {
                try db.execute(sql: "DELETE FROM source_excluded_path WHERE source_id = ? AND relative_path = ?", arguments: [id, path])
            }
            for path in paths.subtracting(current) {
                try db.execute(sql: "INSERT INTO source_excluded_path (source_id, relative_path) VALUES (?, ?)", arguments: [id, path])
                let assets = try String.fetchAll(db, sql: """
                    UPDATE media_location SET availability = 'missing'
                    WHERE source_id = ?1 AND substr(relative_path, 1, length(?2) + 1) = ?2 || '/' AND availability != 'missing'
                    RETURNING media_asset_id
                    """, arguments: [id, path])
                for track in try String.fetchAll(db, sql: """
                    UPDATE track SET availability = 'missing', updated_seq = ?1
                    WHERE media_asset_id IN (SELECT value FROM json_each(?2)) AND availability != 'missing'
                      AND NOT EXISTS (SELECT 1 FROM media_location ml WHERE ml.media_asset_id = track.media_asset_id AND ml.availability != 'missing')
                    RETURNING id
                    """, arguments: [context.seq, EffectiveMetadata.jsonArray(assets)]) {
                    context.trackUpdated(track, [.display])
                    context.batch.media.insert(track)
                }
            }
            try db.execute(sql: "UPDATE source SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
            context.batch.sources.insert(id)
        }
    }

    public func excludedPaths(_ id: String) throws -> Set<String> {
        try pool.read { db in
            Set(try String.fetchAll(db, sql: "SELECT relative_path FROM source_excluded_path WHERE source_id = ?", arguments: [id]))
        }
    }
}
