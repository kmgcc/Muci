import Foundation
import GRDB

/// A music server the library knows, with one account. Its password is kept
/// in the keychain, never here.
public struct ServerRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var pluginID: String
    public var displayName: String
    public var account: String
    /// Every address that leads to it, the preferred one first.
    public var routes: [URL]

    public init(id: String, pluginID: String, displayName: String, account: String, routes: [URL]) {
        self.id = id
        self.pluginID = pluginID
        self.displayName = displayName
        self.account = account
        self.routes = routes
    }
}

extension LibraryStore {
    /// In the order they were added.
    public func servers() throws -> [ServerRecord] {
        try pool.read { db in try Self.servers(db) }
    }

    static func servers(_ db: Database) throws -> [ServerRecord] {
        try Row.fetchAll(db, sql: "SELECT * FROM server ORDER BY created_at, id").map { row in
            let routes = try String.fetchAll(db, sql: "SELECT url FROM server_route WHERE server_id = ? ORDER BY position", arguments: [row["id"] as String])
            return ServerRecord(id: row["id"], pluginID: row["plugin_id"], displayName: row["display_name"], account: row["account"],
                                routes: routes.compactMap(URL.init(string:)))
        }
    }

    /// Adds a server or replaces what is known of it. Songs, plays and
    /// playlists go by its ID, so a new address changes nothing else. Another
    /// plugin or account is another server.
    public func saveServer(_ server: ServerRecord) async throws {
        _ = try await perform { db, context in
            guard !server.routes.isEmpty else { throw CommandError.invalid("a server needs an address") }
            if let known = try Row.fetchOne(db, sql: "SELECT plugin_id, account FROM server WHERE id = ?", arguments: [server.id]),
               (known["plugin_id"] as String) != server.pluginID || (known["account"] as String) != server.account {
                throw CommandError.invalid("\(server.id) belongs to another account")
            }
            try db.execute(sql: """
                INSERT INTO server (id, plugin_id, display_name, account, created_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET display_name = excluded.display_name
                """, arguments: [server.id, server.pluginID, server.displayName, server.account, context.now])
            try db.execute(sql: "DELETE FROM server_route WHERE server_id = ?", arguments: [server.id])
            for (position, route) in server.routes.enumerated() {
                try db.execute(sql: "INSERT INTO server_route (server_id, position, url) VALUES (?, ?, ?)", arguments: [server.id, position, route.absoluteString])
            }
            context.batch.sources.insert(server.id)
        }
    }
}
