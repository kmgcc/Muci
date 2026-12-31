import Foundation
import MelismaKit
import MelismaModel
import MelismaTTML
import MuciFoundation
import SQLite3

/// Reads lyrics already downloaded by Music.app for the current Apple Music track.
actor MusicAppLyricsCache {
    static let shared = MusicAppLyricsCache()

    nonisolated enum Match: Equatable, Sendable {
        case missing
        case lineTimed
        case wordTimed(String)
    }

    nonisolated private struct Entry {
        let catalogID: String
        let title: String
        let artist: String
        let durationMillis: Int
        let documents: [String]
    }

    private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.apple.Music", isDirectory: true)
    private var entries: [Entry] = []
    private var loadedModificationDates: [Date?] = []

    func lookup(title: String, artist: String, duration: Double) -> Match {
        guard duration.isFinite, duration > 0 else { return .missing }
        let title = Self.normalized(title)
        guard !title.isEmpty else { return .missing }
        let artist = Self.normalized(artist)
        let milliseconds = duration * 1000

        reloadIfChanged()
        let match = entries.lazy.filter { entry in
            entry.title == title && (artist.isEmpty || entry.artist == artist)
                && abs(Double(entry.durationMillis) - milliseconds) <= 1500
        }.min { lhs, rhs in
            abs(Double(lhs.durationMillis) - milliseconds) < abs(Double(rhs.durationMillis) - milliseconds)
        }
        guard let match else { return .missing }
        return Self.preferredLyrics(in: match.documents)
    }

    nonisolated static func preferredLyrics(in documents: [String]) -> Match {
        var result: Match = .missing
        for text in documents {
            let ttml = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let document = try? TTMLDecoder().decode(Data(ttml.utf8)),
                  document.metadata["timingMode"]?.first?.lowercased() != "none",
                  document.groups.contains(where: { ($0.main.range.duration ?? 0) > 0 || ($0.main.range.isOpen && !$0.main.text.isEmpty) })
            else { continue }

            if document.effectiveTimingMode == .word {
                return .wordTimed(ttml)
            }
            result = .lineTimed
        }
        return result
    }

    private func reloadIfChanged() {
        let database = directory.appendingPathComponent("Cache.db")
        let wal = directory.appendingPathComponent("Cache.db-wal")
        let dates = [database, wal].map {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        guard dates != loadedModificationDates else { return }
        guard dates[0] != nil else {
            entries = []
            loadedModificationDates = dates
            return
        }
        guard let updatedEntries = readEntries(database: database) else { return }
        entries = updatedEntries
        loadedModificationDates = dates
        Log.debug("[MusicAppLyricsCache] loaded \(entries.count) cached lyric responses", category: .lyrics)
    }

    private func readEntries(database: URL) -> [Entry]? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }

        let sql = """
            SELECT d.isDataOnFS, d.receiver_data
            FROM cfurl_cache_response r JOIN cfurl_cache_receiver_data d ON r.entry_ID = d.entry_ID
            WHERE r.request_key LIKE '%syllable-lyrics%'
            ORDER BY r.time_stamp DESC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }

        let fileDirectory = directory.appendingPathComponent("fsCachedData", isDirectory: true)
        var results: [Entry] = []
        var seenCatalogIDs: Set<String> = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let data = Self.responseData(from: statement, fileDirectory: fileDirectory) {
                for entry in Self.parse(data) where seenCatalogIDs.insert(entry.catalogID).inserted {
                    results.append(entry)
                }
            }
            status = sqlite3_step(statement)
        }
        return status == SQLITE_DONE ? results : nil
    }

    private nonisolated static func responseData(from statement: OpaquePointer?, fileDirectory: URL) -> Data? {
        let count = Int(sqlite3_column_bytes(statement, 1))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 1) else { return nil }
        let data = Data(bytes: bytes, count: count)
        guard sqlite3_column_int(statement, 0) == 1 else { return data }
        guard let filename = String(data: data, encoding: .utf8) else { return nil }
        return try? Data(contentsOf: fileDirectory.appendingPathComponent(filename))
    }

    private nonisolated static func parse(_ data: Data) -> [Entry] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]] else { return [] }

        return items.compactMap { item in
            guard let catalogID = item["id"] as? String,
                  let attributes = item["attributes"] as? [String: Any],
                  let title = attributes["name"] as? String,
                  let duration = attributes["durationInMillis"] as? Int,
                  let relationships = item["relationships"] as? [String: Any],
                  let lyrics = relationships["syllable-lyrics"] as? [String: Any],
                  let lyricAttributes = (lyrics["data"] as? [[String: Any]])?.first?["attributes"] as? [String: Any]
            else { return nil }

            let documents = lyricDocuments(from: lyricAttributes["ttmlLocalizations"])
                + lyricDocuments(from: lyricAttributes["ttml"])
            guard !documents.isEmpty else { return nil }
            return Entry(
                catalogID: catalogID,
                title: normalized(title),
                artist: normalized(attributes["artistName"] as? String ?? ""),
                durationMillis: duration,
                documents: documents
            )
        }
    }

    /// Music.app can store TTML directly or in a language-to-document map.
    private nonisolated static func lyricDocuments(from value: Any?) -> [String] {
        if let text = value as? String {
            if let map = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String] {
                return lyricDocuments(from: map)
            }
            return [text]
        }
        guard let map = value as? [String: String] else { return [] }
        return map.keys.sorted().compactMap { map[$0] }
    }

    private nonisolated static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
