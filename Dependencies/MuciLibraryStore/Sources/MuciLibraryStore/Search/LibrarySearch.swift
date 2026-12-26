import Foundation
import GRDB
import Synchronization

public struct SearchResults: Sendable, Equatable {
    public var hits: [SearchHit]
    /// Found by title, artist and album only: the index is being built.
    public var isPartial: Bool
}

/// The library's search index (design §13): its own SQLite file among the
/// derived data, rebuilt whenever it cannot be trusted. It follows the
/// library by sequence number, so it can fall behind but never skip.
public final class LibrarySearch: Sendable {
    public enum State: Sendable, Equatable { case closed, building, ready }

    static let schemaVersion = 1
    /// Raised when normalization or what is indexed changes.
    static let tokenizerVersion = 1
    static let candidateLimit = 2_400
    public static let batchSize = 500

    public let url: URL
    private let store: LibraryStore
    private let batchSize: Int
    private let index = Mutex<Index>(Index())
    /// Following and rebuilding, one at a time.
    private let queue = DispatchQueue(label: "library.search.index", qos: .utility)

    private struct Index {
        var pool: DatabasePool?
        var state = State.closed
        var syncedSeq: Int64?
        var stopped = false
        var follower: Task<Void, Never>?
        /// While a rebuild runs: deletions after this are still needed.
        var rebuildStart: Int64?
        var observers: [UUID: AsyncStream<State>.Continuation] = [:]
    }

    public init(store: LibraryStore, url: URL, batchSize: Int = LibrarySearch.batchSize) {
        self.store = store
        self.url = url
        self.batchSize = batchSize
    }

    public var state: State { index.withLock { $0.state } }

    /// The state now, then again whenever it or what can be found changed.
    public func updates() -> AsyncStream<State> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in self?.index.withLock { $0.observers[id] = nil } }
            index.withLock {
                $0.observers[id] = continuation
                continuation.yield($0.state)
            }
        }
    }

    private func setState(_ state: State, pool: DatabasePool?) {
        index.withLock {
            $0.pool = pool
            if pool == nil { $0.syncedSeq = nil }
            guard $0.state != state else { return }
            $0.state = state
            for observer in $0.observers.values { observer.yield(state) }
        }
    }

    private func announce() {
        index.withLock { index in for observer in index.observers.values { observer.yield(index.state) } }
    }

    // MARK: Following

    /// Opens the index, brings it up to date and keeps it there.
    public func start(debounce: Duration = .milliseconds(300)) {
        let subscription = store.changes.subscribe()
        let follower = Task.detached(priority: .utility) { [weak self] in
            await self?.onQueue { $0.openAndCatchUp() }
            while let event = await subscription.next() {
                guard let self else { break }
                guard Self.matters(event) else { continue }
                if let synced = self.index.withLock({ $0.syncedSeq }), synced >= event.seq { continue }
                try? await Task.sleep(for: debounce)
                if Task.isCancelled { break }
                let targetSeq = max(event.seq, (try? self.store.changeSeq()) ?? event.seq)
                await self.onQueue { $0.catchUpOrRebuild(to: targetSeq) }
            }
        }
        index.withLock { $0.follower = follower }
        stopping.withLock { $0 = { [store] in store.changes.unsubscribe(subscription) } }
    }

    private let stopping = Mutex<(@Sendable () -> Void)?>(nil)

    private func onQueue(_ body: @escaping @Sendable (LibrarySearch) -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                autoreleasepool { body(self) }
                continuation.resume()
            }
        }
    }

    /// Stops a rebuild between two batches and closes the file.
    public func close() async {
        let follower = index.withLock { index in
            index.stopped = true
            return index.follower
        }
        stopping.withLock { $0.take() }?()
        follower?.cancel()
        await onQueue { search in
            let (pool, observers) = search.index.withLock { index -> (DatabasePool?, [AsyncStream<State>.Continuation]) in
                let pool = index.pool
                index.pool = nil
                index.syncedSeq = nil
                let changed = index.state != .closed
                index.state = .closed
                let observers = Array(index.observers.values)
                index.observers.removeAll()
                if changed {
                    for observer in observers { observer.yield(.closed) }
                }
                return (pool, observers)
            }
            for observer in observers { observer.finish() }
            try? pool?.close()
        }
        await follower?.value
    }

    /// Likes, plays, orders and settings are read from the library itself.
    private static func matters(_ event: ChangeEvent) -> Bool {
        guard case .batch(let batch) = event else { return true }
        return !batch.tracksInserted.isEmpty || !batch.tracksDeleted.isEmpty || !batch.tracksUpdated.isEmpty
            || !batch.resources.isEmpty || !batch.media.isEmpty
    }

    private var isStopped: Bool { index.withLock { $0.stopped } }

    /// Everything committed so far is searchable when this returns.
    public func catchUp() async {
        await onQueue { search in
            if search.index.withLock({ $0.pool }) == nil { search.openAndCatchUp() } else { search.catchUpOrRebuild(to: nil) }
        }
    }

    /// Deletions up to here are no longer needed; nil: keep them all.
    public func syncedSeq() -> Int64? {
        let (pool, start) = index.withLock { ($0.pool, $0.rebuildStart) }
        guard let pool, let synced = try? pool.read({ db in try Int64.fetchOne(db, sql: "SELECT synced_seq FROM search_meta") }) else { return start }
        return min(synced, start ?? synced)
    }

    /// Reads the whole file; a damaged one is rebuilt. For idle time.
    public func verify() async {
        await onQueue { search in
            guard let pool = search.index.withLock({ $0.pool }) else { return }
            let sound = (try? pool.read { db in try String.fetchOne(db, sql: "PRAGMA quick_check(1)") }) == "ok"
            if !sound { search.rebuild() }
        }
    }

    public func rebuildNow() async { await onQueue { $0.rebuild() } }

    private func openAndCatchUp() {
        guard !isStopped else { return }
        do {
            let pool = try Self.open(url)
            guard try isUsable(pool) else {
                try pool.close()
                return rebuild()
            }
            setState(.ready, pool: pool)
            catchUpOrRebuild(to: nil)
        } catch {
            rebuild()
        }
    }

    private func isUsable(_ pool: DatabasePool) throws -> Bool {
        guard let meta = try pool.read({ db in try Row.fetchOne(db, sql: "SELECT * FROM search_meta") }),
              let library = try store.pool.read({ db in try Row.fetchOne(db, sql: "SELECT * FROM library") }) else { return false }
        let synced: Int64 = meta["synced_seq"]
        return meta["schema_version"] as Int == Self.schemaVersion && meta["tokenizer_version"] as Int == Self.tokenizerVersion
            && meta["instance_id"] as String == library["instance_id"] && meta["generation"] as String == library["generation"]
            && synced >= library["tombstone_floor_seq"] && synced <= library["change_seq"]
    }

    /// `seq`: skip when the index has already followed that far.
    private func catchUpOrRebuild(to seq: Int64?) {
        guard !isStopped else { return }
        guard let pool = index.withLock({ $0.pool }) else {
            openAndCatchUp()
            return
        }
        do {
            if let seq, let synced = try pool.read({ db in try Int64.fetchOne(db, sql: "SELECT synced_seq FROM search_meta") }), synced >= seq {
                index.withLock { $0.syncedSeq = synced }
                return
            }
            if try follow(pool) { announce() }
        } catch {
            // A library that cannot be read says nothing about the index.
            guard (try? store.changeSeq()) != nil else { return }
            rebuild()
        }
    }

    /// One pass to the library's current number. A large command shares one
    /// number, so songs page by (number, id) and the number is saved last.
    /// Returns whether songs were added, changed or removed.
    @discardableResult
    private func follow(_ pool: DatabasePool) throws -> Bool {
        let synced = try pool.read { db in try Int64.fetchOne(db, sql: "SELECT synced_seq FROM search_meta") ?? 0 }
        var high: Int64?
        var after: (seq: Int64, id: String) = (synced, "\u{10FFFF}")
        var changed = false
        while !isStopped {
            let (from, limit, floor) = (after, batchSize, high)
            let page = try store.pool.read { db -> (high: Int64, deleted: [String], songs: [SearchSong], last: (Int64, String)?) in
                let high = try floor ?? Int64.fetchOne(db, sql: "SELECT change_seq FROM library") ?? 0
                let deleted = floor != nil ? [] : try String.fetchAll(db, sql: """
                    SELECT entity_id FROM change_tombstone WHERE entity_type = 'track' AND seq > ? AND seq <= ?
                    """, arguments: [synced, high])
                let keys = try Row.fetchAll(db, sql: """
                    SELECT id, search_seq FROM track WHERE (search_seq, id) > (?, ?) AND search_seq <= ? ORDER BY search_seq, id LIMIT ?
                    """, arguments: [from.seq, from.id, high, limit])
                let songs = try SearchSong.fetch(db, keys.map { $0["id"] })
                return (high, deleted, songs, keys.last.map { ($0["search_seq"], $0["id"]) })
            }
            high = page.high
            let finished = page.last == nil || page.songs.count < batchSize
            if finished, page.high == synced {
                index.withLock { $0.syncedSeq = page.high }
                return changed
            }
            let documents = page.songs.map(SearchDocument.init)
            try pool.write { db in
                for id in page.deleted { try SearchDocument.delete(db, trackID: id) }
                for document in documents { try document.save(db) }
                if finished { try db.execute(sql: "UPDATE search_meta SET synced_seq = ?", arguments: [page.high]) }
            }
            changed = changed || !documents.isEmpty || !page.deleted.isEmpty
            if finished {
                index.withLock { $0.syncedSeq = page.high }
                return changed
            }
            if let last = page.last { after = last }
        }
        return changed
    }

    // MARK: Building

    private var rebuildingURL: URL { url.deletingLastPathComponent().appendingPathComponent("Search.rebuilding.sqlite") }

    /// Builds a new index beside the old one, then takes its place. Song by
    /// song while the library stays usable; search reads titles meanwhile.
    private func rebuild() {
        guard !isStopped else { return }
        let old = index.withLock { $0.pool }
        setState(.building, pool: nil)
        try? old?.close()
        defer { index.withLock { $0.rebuildStart = nil } }
        do {
            Self.remove(url)
            Self.remove(rebuildingURL)
            let library = try store.pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM library") }
            guard let library else { setState(.closed, pool: nil); return }
            let start: Int64 = library["change_seq"]
            index.withLock { $0.rebuildStart = start }
            let building = try Self.open(rebuildingURL)
            try building.write { db in
                try db.execute(sql: """
                    INSERT INTO search_meta (library_id, instance_id, generation, schema_version, tokenizer_version, synced_seq) VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [library["id"] as String, library["instance_id"] as String, library["generation"] as String,
                                     Self.schemaVersion, Self.tokenizerVersion, start])
            }
            var last = ""
            while true {
                if isStopped { try building.close(); Self.remove(rebuildingURL); return }
                let (after, limit) = (last, batchSize)
                let songs = try store.pool.read { db in
                    try SearchSong.fetch(db, String.fetchAll(db, sql: "SELECT id FROM track WHERE id > ? ORDER BY id LIMIT ?", arguments: [after, limit]))
                }
                guard let id = songs.map(\.id).max() else { break }
                let documents = songs.map(SearchDocument.init)
                try building.write { db in for document in documents { try document.save(db) } }
                last = id
            }
            try follow(building)
            if isStopped { try building.close(); Self.remove(rebuildingURL); return }
            try building.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            try building.close()
            try FileManager.default.moveItem(at: rebuildingURL, to: url)
            Self.remove(rebuildingURL)
            let rebuilt = try Self.open(url)
            let synced = try rebuilt.read { db in try Int64.fetchOne(db, sql: "SELECT synced_seq FROM search_meta") }
            index.withLock { $0.syncedSeq = synced }
            setState(.ready, pool: rebuilt)
        } catch {
            // Search keeps reading titles; reset out of .building so future work can retry.
            Self.remove(rebuildingURL)
            setState(.closed, pool: nil)
        }
    }

    private static func remove(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    private static func open(_ url: URL) throws -> DatabasePool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.maximumReaderCount = 2
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            // Derived data: losing the last write costs one more pass.
            try db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA journal_size_limit = 16777216; PRAGMA cache_size = -2048")
        }
        let pool = try DatabasePool(path: url.path, configuration: config)
        try pool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS search_meta (
                  library_id TEXT NOT NULL, instance_id TEXT NOT NULL, generation TEXT NOT NULL,
                  schema_version INTEGER NOT NULL, tokenizer_version INTEGER NOT NULL, synced_seq INTEGER NOT NULL
                ) STRICT;
                CREATE TABLE IF NOT EXISTS song (
                  id INTEGER PRIMARY KEY, track_id TEXT NOT NULL UNIQUE,
                  title TEXT NOT NULL, artist TEXT NOT NULL, credits TEXT NOT NULL, album TEXT NOT NULL,
                  album_artist TEXT NOT NULL, path TEXT NOT NULL, format TEXT NOT NULL
                ) STRICT;
                CREATE TABLE IF NOT EXISTS song_lyrics (
                  id INTEGER PRIMARY KEY, text TEXT NOT NULL, lines TEXT NOT NULL, times TEXT NOT NULL
                ) STRICT;
                CREATE VIRTUAL TABLE IF NOT EXISTS song_fts USING fts5(
                  title, artist, credits, album, album_artist, path, format, lyrics,
                  content='', contentless_delete=1, tokenize='trigram case_sensitive 1'
                );
                """)
        }
        return pool
    }

    // MARK: Searching

    /// The songs that match best, best first. `within`: only these.
    public func search(_ text: String, within ids: [String]? = nil, fields: Set<SearchField> = Set(SearchField.allCases),
                       limit: Int = 200, now: Int64 = LibraryStore.nowMs()) throws -> SearchResults {
        var results = try found(text, within: ids, fields: fields, limit: limit, now: now)
        if ids == nil { results.hits = try store.leading(results.hits) }
        return results
    }

    private func found(_ text: String, within ids: [String]?, fields: Set<SearchField>, limit: Int, now: Int64) throws -> SearchResults {
        guard let query = SearchQuery(text), !fields.isEmpty, limit > 0 else { return SearchResults(hits: [], isPartial: false) }
        guard let pool = index.withLock({ $0.pool }) else { return try searchTitles(text, within: ids, limit: limit) }
        do {
            return SearchResults(hits: try search(pool, query, within: ids, fields: fields, limit: limit, now: now), isPartial: false)
        } catch {
            // The index closed for a rebuild, or is damaged.
            if let error = error as? DatabaseError, [.SQLITE_CORRUPT, .SQLITE_NOTADB].contains(error.resultCode.primaryResultCode) {
                queue.async { [weak self] in self?.rebuild() }
            }
            return try searchTitles(text, within: ids, limit: limit)
        }
    }

    private func search(_ pool: DatabasePool, _ query: SearchQuery, within ids: [String]?, fields: Set<SearchField>, limit: Int,
                        now: Int64) throws -> [SearchHit] {
        let ranking = SearchRanking(query: query, fields: fields)
        let scope = ids.map(EffectiveMetadata.jsonArray)
        var scored: [(id: Int64, track: String, score: Double, lyrics: Bool)] = []
        try pool.read { db in
            let candidates = try Self.candidates(db, query, scope: scope, fields: fields)
            guard !candidates.isEmpty else { return }
            let readsLyrics = fields.contains(.lyrics) && query.count > 1
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.*, \(readsLyrics ? "l.text" : "NULL") AS lyrics FROM song s \(readsLyrics ? "LEFT JOIN song_lyrics l ON l.id = s.id" : "")
                WHERE s.id IN (SELECT value FROM json_each(?))
                """, arguments: ["[\(candidates.map(String.init).joined(separator: ","))]"])
            while let row = try rows.next() {
                func text(_ column: String) -> [UInt8] { (row[column] as String?).map { Array($0.utf8) } ?? [] }
                let (score, lyrics) = ranking.score(SearchRanking.Candidate(
                    title: text("title"), artist: text("artist"), credits: text("credits"), album: text("album"), albumArtist: text("album_artist"),
                    path: text("path"), format: text("format"), lyrics: text("lyrics")))
                if score >= ranking.minimumScore { scored.append((row["id"], row["track_id"], score, lyrics)) }
            }
        }
        guard !scored.isEmpty else { return [] }

        // What is played and liked comes from the library as it is now.
        var habits: [String: Double] = [:]
        try store.pool.read { db in
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, s.play_count, s.preference_score, s.last_played_at FROM track t LEFT JOIN track_stats s ON s.track_id = t.id
                WHERE t.id IN (SELECT value FROM json_each(?))
                """, arguments: [EffectiveMetadata.jsonArray(scored.map(\.track))]) {
                habits[row["id"]] = SearchRanking.habit(playCount: row["play_count"] ?? 0, preference: row["preference_score"] ?? 0,
                                                       lastPlayedAt: row["last_played_at"], now: now)
            }
        }
        let best = scored.compactMap { hit in habits[hit.track].map { (hit.id, hit.track, hit.score + $0, hit.lyrics) } }
            .sorted { ($1.2, $0.1) < ($0.2, $1.1) }.prefix(limit)
        var matches: [Int64: LyricMatch] = [:]
        let sung = best.filter(\.3).map(\.0)
        if !sung.isEmpty {
            try pool.read { db in
                let rows = try Row.fetchCursor(db, sql: "SELECT id, lines, times FROM song_lyrics WHERE id IN (SELECT value FROM json_each(?))",
                                               arguments: ["[\(sung.map(String.init).joined(separator: ","))]"])
                while let row = try rows.next() {
                    let lines = (row["lines"] as String).components(separatedBy: "\n")
                    let times = (row["times"] as String).components(separatedBy: "\n").map(Double.init)
                    matches[row["id"]] = ranking.lyricMatch(lines: lines, times: times)
                }
            }
        }
        return best.map { SearchHit(id: $0.1, score: $0.2, lyric: matches[$0.0]) }
    }

    private static let columns: [(SearchField, String)] = [
        (.title, "title"), (.artist, "artist"), (.artist, "credits"), (.album, "album"), (.albumArtist, "album_artist"),
        (.path, "path"), (.format, "format"), (.lyrics, "lyrics"),
    ]

    /// Songs worth scoring: the whole query as it stands, then any three of
    /// its characters in a row, then for short queries and short words the
    /// one or two characters the index has no entry for.
    private static func candidates(_ db: Database, _ query: SearchQuery, scope: String?, fields: Set<SearchField>) throws -> Set<Int64> {
        var found = Set<Int64>()
        let filter = scope == nil ? "" : " AND %@ IN (SELECT s.id FROM json_each(?) j JOIN song s ON s.track_id = j.value)"
        func arguments(_ first: [any DatabaseValueConvertible], _ limit: Int) -> StatementArguments {
            StatementArguments(first + (scope.map { [$0] } ?? []) + [limit])
        }
        let columns = Self.columns.filter { fields.contains($0.0) }.map(\.1)
        let runs = query.runs(of: 3)
        if !runs.isEmpty {
            let prefix = columns.count == Self.columns.count ? "" : "{\(columns.joined(separator: " "))} : "
            let rowFilter = filter.replacingOccurrences(of: "%@", with: "rowid")
            found.formUnion(try Int64.fetchAll(db, sql: "SELECT rowid FROM song_fts WHERE song_fts MATCH ?\(rowFilter) LIMIT ?",
                                               arguments: arguments([prefix + "\"\(query.text(0..<query.count))\""], candidateLimit)))
            if found.count < candidateLimit, runs.count > 1 {
                let any = runs.prefix(64).map { "\"\($0)\"" }.joined(separator: " OR ")
                found.formUnion(try Int64.fetchAll(db, sql: """
                    SELECT rowid FROM song_fts WHERE song_fts MATCH ?\(rowFilter)
                    ORDER BY bm25(song_fts, 10, 6, 5, 3, 2, 1, 1, 0.5) LIMIT ?
                    """, arguments: arguments([prefix + "(\(any))"], candidateLimit - found.count)))
            }
        }
        var parts = query.count <= 6 ? (query.count == 1 ? [query.text(0..<1)] : query.runs(of: 2)) : []
        for token in query.tokenScalars where token.count <= 2 {
            let text = token.reduce(into: "") { $0.unicodeScalars.append(Unicode.Scalar($1) ?? " ") }
            if !parts.contains(text) { parts.append(text) }
        }
        let names = columns.filter { $0 != "lyrics" }
        if !parts.isEmpty, !names.isEmpty {
            let joined = names.joined(separator: " || ' ' || ")
            let test = parts.prefix(12).map { _ in "instr(text, ?)" }.joined(separator: " OR ")
            found.formUnion(try Int64.fetchAll(db, sql: """
                SELECT id FROM (SELECT id, \(joined) AS text FROM song) WHERE (\(test))\(filter.replacingOccurrences(of: "%@", with: "id")) LIMIT ?
                """, arguments: arguments(Array(parts.prefix(12)), candidateLimit)))
        }
        if fields.contains(.lyrics) {
            var lyricTerms: [String] = query.count == 2 ? [query.text(0..<2)] : []
            if runs.isEmpty || query.tokenScalars.contains(where: { $0.count == 2 }) {
                for token in query.tokenScalars where token.count == 2 {
                    let text = token.reduce(into: "") { $0.unicodeScalars.append(Unicode.Scalar($1) ?? " ") }
                    if !lyricTerms.contains(text) { lyricTerms.append(text) }
                }
            }
            if !lyricTerms.isEmpty {
                let test = lyricTerms.prefix(12).map { _ in "instr(text, ?)" }.joined(separator: " OR ")
                found.formUnion(try Int64.fetchAll(db, sql: """
                    SELECT id FROM song_lyrics WHERE (\(test))\(filter.replacingOccurrences(of: "%@", with: "id")) LIMIT ?
                    """, arguments: arguments(Array(lyricTerms.prefix(12)), candidateLimit)))
            }
        }
        return found
    }

    /// Without an index: songs whose title, artist or album has every word.
    private func searchTitles(_ text: String, within ids: [String]?, limit: Int) throws -> SearchResults {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(8).map { word in
            "%" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        }
        guard !words.isEmpty else { return SearchResults(hits: [], isPartial: true) }
        let test = words.map { _ in "(title || ' ' || artist_display || ' ' || album_title) LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        let scope = ids == nil ? "" : " AND id IN (SELECT value FROM json_each(?))"
        let arguments: [any DatabaseValueConvertible] = words + (ids.map { [EffectiveMetadata.jsonArray($0)] } ?? []) + [words[0], limit]
        let found = try store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM track WHERE \(test)\(scope) ORDER BY title LIKE ? ESCAPE '\\' DESC, title_sort, id LIMIT ?",
                                arguments: StatementArguments(arguments))
        }
        return SearchResults(hits: found.map { SearchHit(id: $0, score: 0, lyric: nil) }, isPartial: true)
    }
}

/// What search reads of a song in the library.
struct SearchSong: Sendable {
    var id: String
    var title: String, artist: String, credits: String, album: String, albumArtist: String, path: String
    var lyrics: (format: LyricsFormat, data: Data)?

    static func fetch(_ db: Database, _ ids: [String]) throws -> [SearchSong] {
        guard !ids.isEmpty else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT t.id, t.title, t.artist_display, t.album_title, t.album_artist_display,
              (SELECT group_concat(credited_name, ' ') FROM track_artist WHERE track_id = t.id) AS credits,
              ml.relative_path, ml.last_known_path, m.original_file_name, l.format AS lyrics_format, d.data AS lyrics
            FROM track t JOIN media_asset m ON m.id = t.media_asset_id
            LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
            LEFT JOIN resource_link l ON l.owner_type = 'track' AND l.owner_id = t.id AND l.role = (
              SELECT role FROM resource_link WHERE owner_type = 'track' AND owner_id = t.id AND role LIKE 'lyrics.%' AND resource_hash IS NOT NULL
              ORDER BY CASE role WHEN 'lyrics.ttml' THEN 0 WHEN 'lyrics.lrc' THEN 1 ELSE 2 END LIMIT 1)
            LEFT JOIN resource_data d ON d.hash = l.resource_hash
            WHERE t.id IN (SELECT value FROM json_each(?))
            """, arguments: [EffectiveMetadata.jsonArray(ids)]).map { row in
            // Below its source: the folders above are the same for every song.
            let path: String = row["relative_path"] ?? (row["last_known_path"] as String?).map { ($0 as NSString).lastPathComponent }
                ?? row["original_file_name"]
            let data: Data? = row["lyrics"]
            return SearchSong(id: row["id"], title: row["title"], artist: row["artist_display"], credits: row["credits"] ?? "",
                              album: row["album_title"], albumArtist: row["album_artist_display"] ?? "", path: path,
                              lyrics: data.map { (LyricsFormat(rawValue: row["lyrics_format"] ?? "") ?? .text, $0) })
        }
    }
}

/// A song as the index keeps it.
struct SearchDocument: Sendable {
    var trackID: String
    var title: String, artist: String, credits: String, album: String, albumArtist: String, path: String, format: String
    var lyrics: LyricsText
    var lyricsText: String

    init(_ song: SearchSong) {
        func compact(_ text: String) -> String { SearchText.compact(SearchText.normalize(text)) }
        trackID = song.id
        title = compact(song.title)
        artist = compact(song.artist)
        credits = compact(song.credits)
        album = compact(song.album)
        albumArtist = compact(song.albumArtist)
        path = compact(song.path)
        format = compact((song.path as NSString).pathExtension)
        lyrics = song.lyrics.map { LyricsText(String(decoding: $0.data, as: UTF8.self), format: $0.format) } ?? .empty
        lyricsText = compact(lyrics.text)
    }

    static func delete(_ db: Database, trackID: String) throws {
        guard let id = try Int64.fetchOne(db, sql: "DELETE FROM song WHERE track_id = ? RETURNING id", arguments: [trackID]) else { return }
        try db.execute(sql: "DELETE FROM song_lyrics WHERE id = ?", arguments: [id])
        try db.execute(sql: "DELETE FROM song_fts WHERE rowid = ?", arguments: [id])
    }

    func save(_ db: Database) throws {
        try Self.delete(db, trackID: trackID)
        let fields = [title, artist, credits, album, albumArtist, path, format]
        try db.execute(sql: "INSERT INTO song (track_id, title, artist, credits, album, album_artist, path, format) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                       arguments: StatementArguments([trackID] + fields))
        let id = db.lastInsertedRowID
        if !lyricsText.isEmpty {
            try db.execute(sql: "INSERT INTO song_lyrics (id, text, lines, times) VALUES (?, ?, ?, ?)",
                           arguments: [id, lyricsText, lyrics.text, lyrics.times.map { $0.map { String($0) } ?? "" }.joined(separator: "\n")])
        }
        try db.execute(sql: """
            INSERT INTO song_fts (rowid, title, artist, credits, album, album_artist, path, format, lyrics) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: StatementArguments([id] as [any DatabaseValueConvertible]) + StatementArguments(fields + [lyricsText]))
    }
}
