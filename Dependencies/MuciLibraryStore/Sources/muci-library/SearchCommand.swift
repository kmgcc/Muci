import Foundation
import GRDB
import MuciLibraryStore

/// muci-library search <library dir> [queries.json]: builds the search index
/// in a temporary folder, runs the queries (or a set made from the library,
/// regression matrix Q01) and prints times and the first ten hits as JSON.
func searchBench(_ root: URL, queries file: URL?) async throws {
    let store = try LibraryStore(rootURL: root)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("search-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let search = LibrarySearch(store: store, url: folder.appendingPathComponent("Search.sqlite"))
    let started = Date()
    await search.catchUp()
    let built = Date().timeIntervalSince(started)
    let size = (try? FileManager.default.attributesOfItem(atPath: search.url.path)[.size] as? NSNumber)?.int64Value ?? 0
    let queries = try file.map { try JSONDecoder().decode([String].self, from: Data(contentsOf: $0)) } ?? sampleQueries(root)
    var times: [Double] = []
    var results: [[String: Any]] = []
    for query in queries {
        let start = Date()
        let hits = try search.search(query, limit: 20).hits
        times.append(Date().timeIntervalSince(start) * 1000)
        results.append(["query": query, "ids": hits.map(\.id), "ms": times.last!, "line": hits.first?.lyric?.line ?? ""])
    }
    times.sort()
    let output: [String: Any] = ["buildSeconds": built, "bytes": size, "medianMs": times.isEmpty ? 0 : times[times.count / 2], "maxMs": times.last ?? 0, "results": results]
    print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
    await search.close()
}

/// Titles, artists, parts of them, typing errors and lyric pieces, evenly
/// taken from the library so that a rerun asks the same.
private func sampleQueries(_ root: URL) throws -> [String] {
    let queue = try DatabaseQueue(path: root.appendingPathComponent("Library.sqlite").path)
    let (songs, lyrics) = try queue.read { db in
        (try Row.fetchAll(db, sql: "SELECT title, artist_display, album_title FROM track ORDER BY id"),
         try Data.fetchAll(db, sql: "SELECT data FROM resource_data JOIN resource_link ON resource_hash = hash WHERE role LIKE 'lyrics.%' ORDER BY owner_id"))
    }
    var queries: [String] = []
    func pick(_ n: Int) -> [Row] { stride(from: n, to: songs.count, by: max(1, songs.count / 8)).map { songs[$0] } }
    for row in pick(1) { queries.append(row["title"]) }
    for row in pick(2) { queries.append(row["artist_display"]) }
    for row in pick(3) { queries.append((row["title"] as String) + " " + (row["artist_display"] as String)) }
    for row in pick(4) { queries.append(String((row["title"] as String).dropFirst().prefix(3))) }
    for row in pick(5) { queries.append(String((row["title"] as String).prefix(2))) }
    for row in pick(6) {
        var title = Array(row["title"] as String)
        if title.count > 5 { title.remove(at: title.count / 2) }
        queries.append(String(title))
    }
    for row in pick(7) { queries.append((row["album_title"] as String).uppercased()) }
    for row in pick(8) { queries.append(String((row["title"] as String).prefix(1))) }
    for index in stride(from: 3, to: lyrics.count, by: max(1, lyrics.count / 16)) {
        let lines = LyricsText(String(decoding: lyrics[index], as: UTF8.self), format: .ttml).lines
        if lines.count > 4 { queries.append(String(lines[lines.count / 2].prefix(14))) }
    }
    return queries.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
}
