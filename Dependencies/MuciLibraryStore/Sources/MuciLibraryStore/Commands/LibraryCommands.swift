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

    /// v1 sort keys are kept as strings ("title", "custom", …).
    @discardableResult
    public func setCollectionOrder(_ scope: OrderScope, sortKey: String, ascending: Bool) async throws -> LibraryChangeBatch? {
        let order = ascending ? "ascending" : "descending"
        return try await perform { db, context in
            let current = try Row.fetchOne(db, sql: "SELECT sort_key, sort_order FROM collection_order WHERE scope_type = ? AND scope_id = ?",
                                           arguments: [scope.type, scope.id])
            if let current, current["sort_key"] as String == sortKey, current["sort_order"] as String == order { return }
            try db.execute(sql: "INSERT OR REPLACE INTO collection_order (scope_type, scope_id, sort_key, sort_order) VALUES (?, ?, ?, ?)",
                           arguments: [scope.type, scope.id, sortKey, order])
            context.batch.orders.insert(scope.key)
        }
    }

    /// Replaces the custom order. Duplicates keep their first place.
    /// Playlists order their members with `reorderPlaylist` instead.
    @discardableResult
    public func setCustomOrder(_ scope: OrderScope, itemIDs: [String]) async throws -> LibraryChangeBatch? {
        var seen = Set<String>()
        let items = itemIDs.filter { seen.insert($0).inserted }
        return try await perform { db, context in
            let current = try String.fetchAll(db, sql: "SELECT item_id FROM collection_custom_position WHERE scope_type = ? AND scope_id = ? ORDER BY position",
                                              arguments: [scope.type, scope.id])
            guard current != items else { return }
            try db.execute(sql: "DELETE FROM collection_custom_position WHERE scope_type = ? AND scope_id = ?", arguments: [scope.type, scope.id])
            let statement = try db.makeStatement(sql: "INSERT INTO collection_custom_position (scope_type, scope_id, item_id, position) VALUES (?, ?, ?, ?)")
            for (position, item) in items.enumerated() {
                try statement.execute(arguments: [scope.type, scope.id, item, position])
            }
            context.batch.orders.insert(scope.key)
        }
    }

    public func collectionOrder(_ scope: OrderScope) throws -> (sortKey: String, ascending: Bool)? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT sort_key, sort_order FROM collection_order WHERE scope_type = ? AND scope_id = ?",
                             arguments: [scope.type, scope.id])
                .map { ($0["sort_key"], ($0["sort_order"] as String) != "descending") }
        }
    }

    public func customOrder(_ scope: OrderScope) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT item_id FROM collection_custom_position WHERE scope_type = ? AND scope_id = ? ORDER BY position",
                                arguments: [scope.type, scope.id])
        }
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
        let name = input.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CommandError.invalid("source name is empty") }
        _ = try await perform { db, context in
            try db.execute(sql: """
                INSERT INTO source (id, kind, display_name, root_bookmark, last_known_path, volume_uuid, monitor_policy, status, updated_seq, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'available', ?, ?)
                """, arguments: [id, input.kind.rawValue, name, input.bookmark, input.path, input.volumeUUID, input.monitorPolicy,
                                 context.seq, context.now])
            context.batch.sources.insert(id)
        }
        return id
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

    /// Replaces the source's excluded folders. Removing the tracks under a
    /// newly excluded folder is the sync engine's next pass.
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
