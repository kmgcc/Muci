import Foundation
import GRDB

// The folders page (design §8.1 J): the library's sources, each source's
// folder tree with song counts, and the songs under a folder, in v1's
// order. Tracks reach a source through any of their media's locations.

/// A source as the folders page lists it.
public struct SourceRow: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case directory, file }

    public var id: String
    public var kind: Kind
    public var displayName: String
    public var lastKnownPath: String
    public var rootBookmark: Data?
    /// v1 `ReferencedSourceStatus` raw value: available, stale, permissionDenied, offline.
    public var status: String
    /// "on", "off" or "inherit".
    public var monitorPolicy: String
    public var lastCheckedAt: Int64?
    public var excludedPaths: [String]
    public var bindings: [SourceBinding]
}

/// A playlist that follows a source (or one folder of it).
public struct SourceBinding: Sendable, Equatable, Identifiable {
    public var id: String
    public var playlistID: String
    public var playlistName: String
    /// Empty: the whole source.
    public var relativePath: String
    /// "on", "off" (new songs stay out) or "inherit".
    public var monitorPolicy: String
}

/// One folder of a source's tree.
public struct FolderEntry: Sendable, Equatable, Identifiable {
    /// Relative to the source root, "/" separated.
    public var path: String
    /// Songs anywhere below it.
    public var trackCount: Int
    /// The folder or one of its ancestors is excluded.
    public var isExcluded: Bool

    public init(path: String, trackCount: Int, isExcluded: Bool) {
        self.path = path
        self.trackCount = trackCount
        self.isExcluded = isExcluded
    }

    public var id: String { path }
    public var depth: Int { max(0, path.split(separator: "/").count - 1) }
    public var name: String { path.split(separator: "/").last.map(String.init) ?? "" }
    /// The folder it is in; empty at the top.
    public var parent: String { path.split(separator: "/").dropLast().joined(separator: "/") }
}

/// A song row of the folders page.
public struct FolderTrackRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var artist: String
    public var available: Bool
    /// In a source: its path relative to the root; added alone: the file's last known path.
    public var path: String
    /// Only a server's songs carry it.
    public var album = ""
}

/// Which songs the folders page lists.
public enum FolderScope: Sendable, Hashable {
    /// A source's songs, or only those under `folder`; "" is the songs in
    /// the root itself.
    case source(String, folder: String?)
    /// Songs added one by one, outside any folder source.
    case standalone
    /// A server's songs, or only those of one album or artist.
    case server(String, part: ServerPart?)
}

/// What a server's songs are narrowed to, by the library's own IDs.
public enum ServerPart: Sendable, Hashable {
    case album(String)
    case artist(String)
    /// Songs whose file is kept here.
    case downloaded
    /// Songs the server no longer has.
    case gone
}

/// An album or artist with songs on one server.
public struct ServerGroup: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Albums: the album's artist.
    public var detail: String
    /// Its songs on this server.
    public var trackCount: Int
}

public struct ServerGroups: Sendable, Equatable {
    public var albums: [ServerGroup]
    public var artists: [ServerGroup]
}

extension LibraryStore {
    public func sources() throws -> Snapshot<[SourceRow]> {
        try snapshot { db in
            let excluded = Dictionary(grouping: try Row.fetchAll(db, sql: "SELECT source_id, relative_path FROM source_excluded_path ORDER BY relative_path"),
                                      by: { $0["source_id"] as String }).mapValues { $0.map { $0["relative_path"] as String } }
            let bindings = Dictionary(grouping: try Row.fetchAll(db, sql: """
                SELECT b.id, b.source_id, b.playlist_id, b.relative_path, b.monitor_policy, p.name FROM playlist_source_binding b
                JOIN playlist p ON p.id = b.playlist_id ORDER BY b.created_at, b.id
                """), by: { $0["source_id"] as String }).mapValues { rows in
                rows.map { SourceBinding(id: $0["id"], playlistID: $0["playlist_id"], playlistName: $0["name"], relativePath: $0["relative_path"],
                                         monitorPolicy: $0["monitor_policy"]) }
            }
            return try Row.fetchAll(db, sql: """
                SELECT id, kind, display_name, last_known_path, root_bookmark, status, monitor_policy, last_reconciled_at FROM source ORDER BY created_at, id
                """).map { row in
                let id: String = row["id"]
                return SourceRow(id: id, kind: SourceRow.Kind(rawValue: row["kind"]) ?? .directory,
                                 displayName: row["display_name"], lastKnownPath: row["last_known_path"] ?? "",
                                 rootBookmark: row["root_bookmark"], status: row["status"],
                                 monitorPolicy: row["monitor_policy"], lastCheckedAt: row["last_reconciled_at"],
                                 excludedPaths: excluded[id] ?? [], bindings: bindings[id] ?? [])
            }
        }
    }

    /// Every folder that holds songs (at any depth) or is excluded, with
    /// the songs below it: in Finder's order, each right above what is in it.
    public func folderTree(source: String) throws -> Snapshot<[FolderEntry]> {
        try snapshot { db in
            var tracksByFolder: [String: Set<String>] = [:]
            func add(_ folder: Substring, track: String?) {
                var end = folder.startIndex
                while end < folder.endIndex {
                    end = folder[folder.index(after: end)...].firstIndex(of: "/") ?? folder.endIndex
                    let path = String(folder[..<end])
                    if let track { tracksByFolder[path, default: []].insert(track) } else if tracksByFolder[path] == nil { tracksByFolder[path] = [] }
                }
            }
            let rows = try Row.fetchCursor(db, sql: """
                SELECT ml.relative_path, t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                WHERE ml.source_id = ? AND ml.relative_path IS NOT NULL
                """, arguments: [source])
            while let row = try rows.next() {
                let path: String = row["relative_path"]
                guard let slash = path.lastIndex(of: "/") else { continue }
                add(path[..<slash], track: row["id"])
            }
            let excluded = try String.fetchAll(db, sql: "SELECT relative_path FROM source_excluded_path WHERE source_id = ?", arguments: [source])
            for path in excluded where !path.isEmpty { add(Substring(path), track: nil) }
            return tracksByFolder.map { path, tracks in
                (names: path.split(separator: "/").map(String.init),
                 entry: FolderEntry(path: path, trackCount: tracks.count,
                                    isExcluded: excluded.contains { path == $0 || path.hasPrefix($0 + "/") }))
            }
            .sorted { Self.isInTreeOrder($0.names, $1.names) }
            .map(\.entry)
        }
    }

    /// Compared name by name: as whole paths, "a b" would come between "a"
    /// and "a/c".
    private static func isInTreeOrder(_ first: [String], _ second: [String]) -> Bool {
        for (one, other) in zip(first, second) where one != other {
            let order = one.localizedStandardCompare(other)
            return order == .orderedSame ? one < other : order == .orderedAscending
        }
        return first.count < second.count
    }

    /// The albums and artists of a server's songs, by name.
    public func serverGroups(_ server: String) throws -> Snapshot<ServerGroups> {
        try snapshot { db in
            func groups(_ sql: String) throws -> [ServerGroup] {
                try Row.fetchAll(db, sql: sql, arguments: [server]).map {
                    ServerGroup(id: $0["id"], name: $0["name"], detail: $0["detail"], trackCount: $0["n"])
                }
            }
            return ServerGroups(
                albums: try groups("""
                    SELECT a.id, a.display_title AS name, a.artist_display AS detail, count(DISTINCT t.id) AS n
                    FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id JOIN album a ON a.id = t.album_id
                    WHERE ml.server_id = ? GROUP BY a.id ORDER BY a.title_sort, a.id
                    """),
                artists: try groups("""
                    SELECT ar.id, ar.display_name AS name, '' AS detail, count(DISTINCT t.id) AS n
                    FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                    JOIN track_artist ta ON ta.track_id = t.id JOIN artist ar ON ar.id = ta.artist_id
                    WHERE ml.server_id = ? GROUP BY ar.id ORDER BY ar.sort_name, ar.id
                    """))
        }
    }

    /// The songs of `scope`, by path then title; a server's by title, an
    /// album's in its own order.
    public func folderTracks(_ scope: FolderScope) throws -> Snapshot<[FolderTrackRow]> {
        try snapshot { db in
            let rows: [Row]
            switch scope {
            case .source(let source, let folder):
                let prefix = folder.flatMap { $0.isEmpty ? nil : $0 + "/" }
                let inRoot = folder?.isEmpty == true ? "AND instr(ml.relative_path, '/') = 0" : ""
                rows = try Row.fetchAll(db, sql: """
                    SELECT t.id, t.title, t.artist_display, t.availability, min(ml.relative_path) AS path
                    FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                    WHERE ml.source_id = ? AND ml.relative_path IS NOT NULL
                      AND (? IS NULL OR substr(ml.relative_path, 1, length(?)) = ?) \(inRoot)
                    GROUP BY t.id
                    """, arguments: [source, prefix, prefix, prefix])
            case .standalone:
                // Referenced songs none of whose locations is in a folder source.
                rows = try Row.fetchAll(db, sql: """
                    SELECT t.id, t.title, t.artist_display, t.availability,
                           (SELECT last_known_path FROM media_location WHERE media_asset_id = t.media_asset_id
                            ORDER BY is_primary DESC LIMIT 1) AS path
                    FROM track t
                    WHERE EXISTS (SELECT 1 FROM media_location WHERE media_asset_id = t.media_asset_id AND kind = 'referenced')
                      AND NOT EXISTS (SELECT 1 FROM media_location ml JOIN source s ON s.id = ml.source_id
                                      WHERE ml.media_asset_id = t.media_asset_id AND s.kind = 'directory')
                    """)
            case .server(let server, let part):
                let condition: String, order: String, id: String?
                switch part {
                case nil: (condition, order, id) = ("? IS NULL", "t.title_sort, t.id", nil)
                case .album(let album): (condition, order, id) = ("t.album_id = ?", "t.disc_number, t.track_number, t.title_sort, t.id", album)
                case .artist(let artist):
                    (condition, order, id) = ("t.id IN (SELECT track_id FROM track_artist WHERE artist_id = ?)", "t.album_sort, t.disc_number, t.track_number, t.title_sort, t.id", artist)
                case .downloaded:
                    (condition, order, id) = ("""
                        ? IS NULL AND EXISTS (SELECT 1 FROM server_download d
                          WHERE d.server_id = ml.server_id AND d.remote_item_id = ml.remote_item_id AND d.file_name IS NOT NULL)
                        """, "t.title_sort, t.id", nil)
                case .gone: (condition, order, id) = ("? IS NULL AND ml.availability = 'missing'", "t.title_sort, t.id", nil)
                }
                // A server has no paths to show or to sort by.
                return try Row.fetchAll(db, sql: """
                    SELECT t.id, t.title, t.artist_display, t.album_title, t.availability FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                    WHERE ml.server_id = ? AND \(condition) ORDER BY \(order)
                    """, arguments: [server, id]).map {
                        FolderTrackRow(id: $0["id"], title: $0["title"], artist: $0["artist_display"],
                                       available: ($0["availability"] as String) == "available", path: "", album: $0["album_title"] ?? "")
                    }
            }
            return rows.map { row in
                FolderTrackRow(id: row["id"], title: row["title"], artist: row["artist_display"],
                               available: (row["availability"] as String) == "available", path: row["path"] ?? "")
            }
            .sorted {
                let byPath = $0.path.localizedStandardCompare($1.path)
                if byPath != .orderedSame { return byPath == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }
}
