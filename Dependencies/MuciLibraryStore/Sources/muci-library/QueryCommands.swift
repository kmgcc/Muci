import Foundation
import GRDB
import MuciLibraryStore

// muci-library sortcheck <Library.sqlite>: v1 order (localizedCaseInsensitiveCompare,
// ties by title then id) against SQL orders on stored keys.
nonisolated(unsafe) var root = URL(fileURLWithPath: "/")

func sortcheck() throws {
    let queue = try DatabaseQueue(path: root.appendingPathComponent("Library.sqlite").path)
    struct Item { var id: String; var title: String; var artist: String; var album: String }
    let items = try queue.read { db in
        try Row.fetchAll(db, sql: "SELECT id, title, artist_display, album_title FROM track").map {
            Item(id: $0["id"], title: $0["title"], artist: $0["artist_display"], album: $0["album_title"])
        }
    }
    func v1(_ key: KeyPath<Item, String>) -> [String] {
        items.sorted { lhs, rhs in
            let result = lhs[keyPath: key].localizedCaseInsensitiveCompare(rhs[keyPath: key])
            if result == .orderedSame {
                let title = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                if title != .orderedSame { return title == .orderedAscending }
                return lhs.id < rhs.id
            }
            return result == .orderedAscending
        }.map(\.id)
    }
    let maker = CollationKeyMaker()
    print("locale \(maker.locale), \(items.count) tracks")
    var keyTime = Date()
    let keys = Dictionary(uniqueKeysWithValues: items.map { ($0.id, (maker.key($0.title), maker.key($0.artist), maker.key($0.album))) })
    let perKey = Date().timeIntervalSince(keyTime) / Double(items.count * 3) * 1_000_000
    keyTime = Date()
    func icu(_ index: Int) -> [String] {
        items.sorted { lhs, rhs in
            let l = keys[lhs.id]!, r = keys[rhs.id]!
            let a = [l.0, l.1, l.2][index], b = [r.0, r.1, r.2][index]
            if a != b { return a.lexicographicallyPrecedes(b) }
            if l.0 != r.0 { return l.0.lexicographicallyPrecedes(r.0) }
            return lhs.id < rhs.id
        }.map(\.id)
    }
    // Stored columns (ICU keys written by the migrator), ordered by SQLite.
    let folded = try queue.read { db in
        (try String.fetchAll(db, sql: "SELECT id FROM track ORDER BY title_sort, id"),
         try String.fetchAll(db, sql: "SELECT id FROM track ORDER BY artist_sort, title_sort, id"),
         try String.fetchAll(db, sql: "SELECT id FROM track ORDER BY album_sort, title_sort, id"))
    }
    let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    for (name, path, index, current) in [("title", \Item.title, 0, folded.0), ("artist", \Item.artist, 1, folded.1), ("album", \Item.album, 2, folded.2)] {
        let expected = v1(path)
        let viaICU = icu(index)
        func report(_ label: String, _ order: [String]) {
            let differing = zip(expected, order).filter { $0 != $1 }.count
            var first = ""
            if let i = expected.indices.first(where: { expected[$0] != order[$0] }) {
                first = " first at \(i): v1 \(byID[expected[i]]![keyPath: path]) / got \(byID[order[i]]![keyPath: path])"
            }
            print("  \(name) \(label): \(differing) of \(order.count) positions differ\(first)")
        }
        report("SQL ORDER BY stored key", current)
        report("ICU key", viaICU)
    }
    print(String(format: "  ICU key %.1f µs per string", perKey))
}

struct Timing { var first: Double; var median: Double; var p95: Double; var count: Int }

func measure(_ iterations: Int = 20, _ body: () throws -> Int) rethrows -> Timing {
    var start = Date()
    let count = try body()
    let first = Date().timeIntervalSince(start) * 1000
    var samples: [Double] = []
    for _ in 0..<iterations {
        start = Date()
        _ = try body()
        samples.append(Date().timeIntervalSince(start) * 1000)
    }
    samples.sort()
    return Timing(first: first, median: samples[samples.count / 2], p95: samples[Int(Double(samples.count) * 0.95) - 1], count: count)
}

func bench() throws {
    let before = Footprint.current()
    let store = try LibraryStore(rootURL: root)
    let opened = Footprint.current()
    var peak = opened
    func line(_ name: String, _ timing: Timing) {
        peak = max(peak, Footprint.current())
        print(String(format: "  %-26@ %6d rows  first %7.2f ms  median %7.2f ms  p95 %7.2f ms", name as NSString, timing.count, timing.first, timing.median, timing.p95))
    }
    let ids = try store.trackIDs(scope: .all, sort: .title).value
    print("\(ids.count) tracks, seq \(try store.changeSeq())")
    for sort in TrackSort.allCases where sort != .custom {
        line("all.\(sort.rawValue)", try measure { try store.trackIDs(scope: .all, sort: sort).value.count })
    }
    line("all.title desc", try measure { try store.trackIDs(scope: .all, sort: .title, ascending: false).value.count })
    line("all.playable.title", try measure { try store.trackIDs(scope: .all, sort: .title, playableOnly: true).value.count })
    line("rows.window60", try measure { try store.trackRows(Array(ids.prefix(60))).count })
    let middle = Array(ids[(ids.count / 2)..<min(ids.count, ids.count / 2 + 60)])
    line("rows.window60.middle", try measure { try store.trackRows(middle).count })
    line("rows.all (windows of 60)", try measure(3) {
        var n = 0
        for start in stride(from: 0, to: ids.count, by: 60) { n += try store.trackRows(Array(ids[start..<min(ids.count, start + 60)])).count }
        return n
    })
    line("playback.snapshots (all)", try measure(3) { try store.playbackSnapshots(ids).value.count })
    line("counts.all", try measure { try store.counts(scope: .all).value.count })
    line("albums.title", try measure { try store.albums(sortedBy: .title, ascending: true).value.count })
    line("albums.playCount", try measure { try store.albums(sortedBy: .playCountTotal, ascending: false).value.count })
    line("artists.name", try measure { try store.artists(sortedBy: .name, ascending: true).value.count })
    line("playlists.name", try measure { try store.playlists(sortedBy: .name, ascending: true).value.count })
    let (album, artist, playlist, source) = try store.pool.read { db in
        (try String.fetchOne(db, sql: "SELECT album_id FROM track WHERE album_id IS NOT NULL GROUP BY album_id ORDER BY count(*) DESC LIMIT 1"),
         try String.fetchOne(db, sql: "SELECT artist_id FROM track_artist GROUP BY artist_id ORDER BY count(*) DESC LIMIT 1"),
         try String.fetchOne(db, sql: "SELECT playlist_id FROM playlist_entry GROUP BY playlist_id ORDER BY count(*) DESC LIMIT 1"),
         try String.fetchOne(db, sql: "SELECT source_id FROM media_location WHERE source_id IS NOT NULL GROUP BY source_id ORDER BY count(*) DESC LIMIT 1"))
    }
    if let album { line("album.tracks (largest)", try measure { try store.trackIDs(scope: .album(album), sort: .title).value.count }) }
    if let artist { line("artist.tracks (largest)", try measure { try store.trackIDs(scope: .artist(artist), sort: .title).value.count }) }
    if let playlist { line("playlist.custom (largest)", try measure { try store.trackIDs(scope: .playlist(playlist), sort: .custom).value.count }) }
    for section in HomeSection.allCases { line("home.\(section.rawValue)", try measure { try store.homeSection(section).value.count }) }
    line("stats.summary", try measure { try store.statsSummary().value.topArtists.count })
    if let source {
        let root = try store.folderChildren(source: source, prefix: "")
        line("folder.root", try measure { try store.folderChildren(source: source, prefix: "").value.folders.count })
        if let first = root.value.folders.first {
            line("folder.child", try measure { try store.folderChildren(source: source, prefix: first).value.folders.count })
            line("folder.tracks.recursive", try measure { try store.trackIDs(scope: .folder(source: source, prefix: first), sort: .title).value.count })
        }
    }
    line("track.detail", try measure { try store.trackDetail(ids[ids.count / 3]) == nil ? 0 : 1 })
    // Query plans: full scans and temp B-trees of the ID-list queries.
    try store.pool.read { db in
        for sort in TrackSort.allCases where sort != .custom {
            for ascending in [true, false] {
                let (sql, arguments) = LibraryStore.trackIDsSQL(scope: .all, sort: sort, ascending: ascending, playableOnly: false)
                let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { $0["detail"] as String }
                print("  plan all.\(sort.rawValue)\(ascending ? "" : " desc"): \(plan.joined(separator: " | "))")
            }
        }
    }
    let after = Footprint.current()
    print(String(format: "footprint: before %.1f MB, opened %.1f MB, after %.1f MB, peak %.1f MB",
                 Footprint.megabytes(before), Footprint.megabytes(opened), Footprint.megabytes(after), Footprint.megabytes(max(peak, after))))
}

/// Multiplies a migrated library's tracks (assets, locations, stats,
/// metadata, links; albums too) by `factor` for 20K-scale measurements.
func scale(_ destination: URL, factor: Int) throws {
    guard !FileManager.default.fileExists(atPath: destination.path) else { print("\(destination.path) exists"); exit(2) }
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let source = try DatabaseQueue(path: root.appendingPathComponent("Library.sqlite").path)
    try source.inDatabase { db in try db.execute(sql: "VACUUM INTO ?", arguments: [destination.appendingPathComponent("Library.sqlite").path]) }
    let queue = try DatabaseQueue(path: destination.appendingPathComponent("Library.sqlite").path)
    let plan: [(table: String, filter: String, key: String, suffixed: Set<String>)] = [
        ("album", "", "id", ["id", "canonical_key"]),
        ("media_asset", "", "id", ["id"]),
        ("media_location", "", "id", ["id", "media_asset_id", "relative_path"]),
        ("track", "", "id", ["id", "media_asset_id", "album_id"]),
        ("track_artist", "", "track_id", ["track_id"]),
        ("track_stats", "", "track_id", ["track_id"]),
        ("metadata_value", "WHERE entity_type = 'track'", "entity_id", ["entity_id"]),
        ("resource_link", "WHERE owner_type IN ('track', 'album')", "owner_id", ["owner_id"]),
    ]
    try queue.write { db in
        for copy in 1..<factor {
            for item in plan {
                let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(item.table))").map { $0["name"] as String }
                let select = columns.map { item.suffixed.contains($0) ? "\($0) || '-\(copy)'" : "\"\($0)\"" }.joined(separator: ", ")
                let quoted = columns.map { "\"\($0)\"" }.joined(separator: ", ")
                try db.execute(sql: "INSERT INTO \(item.table) (\(quoted)) SELECT \(select) FROM \(item.table) \(item.filter.isEmpty ? "WHERE" : item.filter + " AND") \(item.key) NOT LIKE '%-%-%-%-%-%'")
            }
        }
    }
    try queue.write { db in try db.execute(sql: "ANALYZE") }
    print("scaled ×\(factor): \(try queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM track") ?? 0 }) tracks")
}

func runQuery(_ arguments: [String]) async throws {
guard arguments.count >= 3 else { print("usage: muci-library sortcheck|bench|thumbs|areas|backup|check|scale <library dir> …"); exit(2) }
root = URL(fileURLWithPath: arguments[2])
switch arguments[1] {
case "sortcheck": try sortcheck()
case "bench": try bench()
case "thumbs": try thumbs(root)
case "areas": try areas(root)
case "backup": try backupBench(root)
case "restore-child": try restoreChild(root, URL(fileURLWithPath: arguments[3]))
case "check": try checkLibrary(root)
case "mkbackup": try makeBackup(root, arguments[3])
case "bump": try bump(root, Int(arguments[3]) ?? 1)
case "search": try await searchBench(root, queries: arguments.count > 3 ? URL(fileURLWithPath: arguments[3]) : nil)
case "scale": try scale(URL(fileURLWithPath: arguments[3]), factor: Int(arguments[4]) ?? 4)
default: print("unknown command"); exit(2)
}
}
