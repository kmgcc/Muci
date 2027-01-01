import Foundation
import GRDB

// One recording from several places: a file here and the same song on a
// server keep their own rows, plays and playlist entries. Linked, they are
// shown as one row, and playback may use any of them.

/// Why two songs are taken for the same recording.
public enum RecordingEvidence: String, Sendable {
    case user
    /// The same audio, byte for byte.
    case content
    /// The same title, artists and length.
    case alike
}

/// One place a song can be played from.
public struct TrackVersion: Sendable, Equatable, Identifiable {
    public enum Place: Sendable, Equatable {
        case library
        /// `nil`: a file added by itself.
        case folder(name: String?)
        case server(id: String, name: String)
    }

    /// The song's ID.
    public var id: String
    public var title: String
    public var artist: String
    public var album: String
    public var durationMs: Int64
    public var place: Place
    public var available: Bool
    public var format: String?
    public var bitrate: Int?
    public var sampleRate: Double?
    public var bitDepth: Int?
    public var isLossless: Bool?
}

public struct TrackSources: Sendable, Equatable {
    /// The song itself first, then the others of its recording.
    public var versions: [TrackVersion]
    /// Songs that may be the same recording; the user decides.
    public var candidates: [TrackVersion]
}

/// What says that two songs of one name are different recordings.
enum RecordingIdentity {
    static let durationToleranceMs: Int64 = 3_000
    /// Files of the same length differ in size with their content only in
    /// formats that compress it without loss.
    static let contentSizedFormats: Set<String> = ["flac", "ape", "wv", "tta"]

    private static let markers: [(String, String)] = [
        ("live", #"\b(live|concert|unplugged)\b|现场|現場|演唱会|演唱會|不插电|不插電"#),
        ("remaster", #"\bremaster(ed)?\b|重制|重製"#),
        ("remix", #"\b(remix(es|ed)?|mix)\b|混音"#),
        ("cover", #"\b(covers?|tribute)\b|翻唱"#),
        ("instrumental", #"\b(instrumentals?|karaoke|off vocal)\b|伴奏|纯音乐|純音樂"#),
        ("acoustic", #"\bacoustic\b|原声版|原聲版"#),
        ("demo", #"\bdemos?\b"#),
        ("edit", #"\b(edit|extended|remake)\b|剪辑|剪輯|加长|加長"#),
        ("rerecorded", #"\b(re-?recorded|taylor's version)\b|重录|重錄"#),
        ("mono", #"\bmono\b"#),
    ]

    static func markers(in text: String) -> Set<String> {
        let text = text.replacingOccurrences(of: "’", with: "'")
        return Set(markers.filter { text.range(of: $0.1, options: [.regularExpression, .caseInsensitive]) != nil }.map(\.0))
    }

    static func mayMatch(_ a: Facts, _ b: Facts) -> Bool {
        guard a.durationMs > 0, b.durationMs > 0, abs(a.durationMs - b.durationMs) <= durationToleranceMs,
              LibraryText.normalize(a.title, fallback: "") == LibraryText.normalize(b.title, fallback: ""),
              markers(in: a.title + "\n" + a.album) == markers(in: b.title + "\n" + b.album) else { return false }
        if let one = a.channels, let other = b.channels, one != other { return false }
        return true
    }

    struct Facts {
        var id: String, title: String, album: String, durationMs: Int64, channels: Int?

        init(_ row: Row) {
            (id, title, album, durationMs, channels) = (row["id"], row["title"], row["album_title"], row["duration_ms"], row["channels"])
        }
    }
}

extension LibraryStore {
    // MARK: What lists leave out

    /// Songs shown by another one of their recording.
    static let mergedTracks = "SELECT track_id FROM recording_version WHERE is_lead = 0"

    /// Whether `t` is shown by the song that leads its recording, in a list
    /// that has that song as well. `lead`: a condition on the leading track `lt`.
    static func isMerged(whereLead lead: String) -> String {
        """
        EXISTS (SELECT 1 FROM recording_version rv JOIN recording_version rl ON rl.recording_id = rv.recording_id AND rl.is_lead = 1 \
        JOIN track lt ON lt.id = rl.track_id WHERE rv.track_id = t.id AND rv.is_lead = 0 AND \(lead))
        """
    }

    static let isMergedInAlbum = isMerged(whereLead: "lt.album_id = t.album_id")
    static func isMergedForArtist(_ artist: String) -> String {
        isMerged(whereLead: "lt.id IN (SELECT la.track_id FROM track_artist la WHERE la.artist_id = \(artist))")
    }

    /// `t`, or another song of its recording, can be played.
    static let isPlayable = """
        (t.availability = 'available' OR t.id IN (SELECT rv.track_id FROM recording_version rv JOIN recording_version ro ON ro.recording_id = rv.recording_id \
        JOIN track ot ON ot.id = ro.track_id WHERE ot.availability = 'available'))
        """

    /// The other songs of these songs' recordings, by song.
    static func otherVersions(_ db: Database, of ids: some Collection<String>) throws -> [String: [String]] {
        guard !ids.isEmpty else { return [:] }
        return try Row.fetchAll(db, sql: """
            SELECT v.track_id, o.track_id AS other FROM recording_version v
            JOIN recording_version o ON o.recording_id = v.recording_id AND o.track_id != v.track_id
            WHERE v.track_id IN (SELECT value FROM json_each(?)) ORDER BY o.track_id
            """, arguments: [EffectiveMetadata.jsonArray(Array(ids))]).reduce(into: [:]) { $0[$1["track_id"], default: []].append($1["other"]) }
    }

    /// Search results name the song a recording is shown by, once.
    func leading(_ hits: [SearchHit]) throws -> [SearchHit] {
        let leads = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT v.track_id, l.track_id AS lead FROM recording_version v JOIN recording_version l ON l.recording_id = v.recording_id AND l.is_lead = 1
                WHERE v.is_lead = 0 AND v.track_id IN (SELECT value FROM json_each(?))
                """, arguments: [EffectiveMetadata.jsonArray(hits.map(\.id))]).reduce(into: [String: String]()) { $0[$1["track_id"]] = $1["lead"] }
        }
        guard !leads.isEmpty else { return hits }
        var seen: Set<String> = []
        return hits.compactMap { hit in
            var hit = hit
            hit.id = leads[hit.id] ?? hit.id
            return seen.insert(hit.id).inserted ? hit : nil
        }
    }

    // MARK: One song's sources

    public func trackSources(_ id: String) throws -> Snapshot<TrackSources> {
        try snapshot { db in
            let members = try [id] + (Self.otherVersions(db, of: [id])[id] ?? [])
            let versions = try Self.versions(db, members)
            guard let own = versions.first, own.id == id else { return TrackSources(versions: [], candidates: []) }
            let candidates = try Self.versions(db, Self.candidateIDs(db, for: id, besides: members))
            // Two files here are for the user to keep or delete.
            let isOnServer = versions.contains { $0.isOnServer }
            return TrackSources(versions: versions, candidates: candidates.filter { isOnServer || $0.isOnServer })
        }
    }

    /// Whether the song's recording has other versions.
    public func hasVersions(_ id: String) throws -> Bool {
        try pool.read { try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM recording_version WHERE track_id = ?)", arguments: [id]) ?? false }
    }

    private static func candidateIDs(_ db: Database, for id: String, besides members: [String]) throws -> [String] {
        let columns = "t.id, t.title, t.album_title, t.duration_ms, a.channels"
        guard let own = try Row.fetchOne(db, sql: """
            SELECT \(columns) FROM track t JOIN media_asset a ON a.id = t.media_asset_id WHERE t.id = ?
            """, arguments: [id]).map(RecordingIdentity.Facts.init) else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT \(columns) FROM track t JOIN media_asset a ON a.id = t.media_asset_id
            WHERE t.title_sort = (SELECT title_sort FROM track WHERE id = ?1) AND t.id NOT IN (SELECT value FROM json_each(?2))
              AND EXISTS (SELECT 1 FROM track_artist x JOIN track_artist y ON y.artist_id = x.artist_id WHERE x.track_id = ?1 AND y.track_id = t.id)
            ORDER BY t.added_at, t.id
            """, arguments: [id, EffectiveMetadata.jsonArray(members)])
            .map(RecordingIdentity.Facts.init).filter { RecordingIdentity.mayMatch(own, $0) }.map(\.id)
    }

    private static func versions(_ db: Database, _ ids: [String]) throws -> [TrackVersion] {
        guard !ids.isEmpty else { return [] }
        let found = try Row.fetchAll(db, sql: """
            SELECT t.id, t.title, t.artist_display, t.album_title, t.duration_ms, t.availability,
                   a.format, a.bitrate, a.sample_rate, a.bit_depth, a.is_lossless,
                   ml.kind, ml.server_id, sv.display_name AS server_name, CASE WHEN s.kind = 'directory' THEN s.display_name END AS folder_name
            FROM track t JOIN media_asset a ON a.id = t.media_asset_id
            LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
            LEFT JOIN server sv ON sv.id = ml.server_id LEFT JOIN source s ON s.id = ml.source_id
            WHERE t.id IN (SELECT value FROM json_each(?))
            """, arguments: [EffectiveMetadata.jsonArray(ids)]).reduce(into: [String: TrackVersion]()) { result, row in
                let place: TrackVersion.Place = if let server: String = row["server_id"] {
                    .server(id: server, name: row["server_name"] ?? "")
                } else if (row["kind"] as String?) == "managed" {
                    .library
                } else {
                    .folder(name: row["folder_name"])
                }
                result[row["id"]] = TrackVersion(
                    id: row["id"], title: row["title"], artist: row["artist_display"], album: row["album_title"], durationMs: row["duration_ms"],
                    place: place, available: (row["availability"] as String) == "available", format: row["format"], bitrate: row["bitrate"],
                    sampleRate: row["sample_rate"], bitDepth: row["bit_depth"], isLossless: row["is_lossless"])
            }
        return ids.compactMap { found[$0] }
    }

    // MARK: Linking

    /// These songs are one recording, by the user's word or by their content.
    public func linkRecording(_ ids: [String], evidence: RecordingEvidence = .user) async throws {
        _ = try await perform { db, context in _ = try self.link(db, ids, evidence: evidence, context: &context) }
    }

    /// Takes a song out of its recording; it has its own row again.
    public func separateRecording(_ id: String) async throws {
        _ = try await perform { db, context in
            let others = try Self.otherVersions(db, of: [id])[id] ?? []
            guard !others.isEmpty else { return }
            for other in others {
                try db.execute(sql: "INSERT OR IGNORE INTO recording_separation (track_id, other_id) VALUES (?, ?)",
                               arguments: [min(id, other), max(id, other)])
            }
            // What is left of the recording is put in order by the trigger.
            try db.execute(sql: "DELETE FROM recording_version WHERE track_id = ?", arguments: [id])
            try Self.recordingsChanged(db, [id] + others, context: &context)
        }
    }

    /// Links a server's songs to files here that hold the same audio: the
    /// same title, length and format, and the same size in a format whose size
    /// follows from the content. Links found this way end when the lengths no
    /// longer agree: the file was replaced. Returns how many it linked.
    @discardableResult
    public func linkIdenticalSongs(of server: String) async throws -> Int {
        let linked = ResultBox(0)
        _ = try await perform { db, context in
            let replaced = try String.fetchAll(db, sql: """
                SELECT v.track_id FROM recording_version v JOIN track t ON t.id = v.track_id
                JOIN recording_version l ON l.recording_id = v.recording_id AND l.is_lead = 1 JOIN track lt ON lt.id = l.track_id
                WHERE v.is_lead = 0 AND v.evidence != 'user' AND abs(t.duration_ms - lt.duration_ms) > ?
                """, arguments: [RecordingIdentity.durationToleranceMs])
            if !replaced.isEmpty {
                let others = try Self.otherVersions(db, of: replaced).values.joined()
                try db.execute(sql: "DELETE FROM recording_version WHERE track_id IN (SELECT value FROM json_each(?))",
                               arguments: [EffectiveMetadata.jsonArray(replaced)])
                try Self.recordingsChanged(db, Array(Set(replaced).union(others)), context: &context)
            }
            var here: [String: Set<String>] = [:], there: [String: Set<String>] = [:]
            // `+`: files are looked up by size. Their kind says nothing, and
            // choosing by it compares every song with every file.
            for row in try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.album_title, t.duration_ms, x.channels,
                       o.id AS o_id, o.title AS o_title, o.album_title AS o_album, o.duration_ms AS o_ms, y.channels AS o_channels
                FROM media_location ml JOIN media_asset x ON x.id = ml.media_asset_id JOIN track t ON t.media_asset_id = x.id
                JOIN media_asset y ON y.byte_size = x.byte_size AND lower(y.format) = lower(x.format) AND y.id != x.id AND +y.kind = 'file'
                JOIN media_location yl ON yl.media_asset_id = y.id AND yl.is_primary = 1 AND yl.server_id IS NULL
                JOIN track o ON o.media_asset_id = y.id
                WHERE ml.server_id = ?1 AND x.byte_size > 0 AND lower(x.format) IN (SELECT value FROM json_each(?2))
                  AND t.id NOT IN (SELECT track_id FROM recording_version)
                """, arguments: [server, EffectiveMetadata.jsonArray(Array(RecordingIdentity.contentSizedFormats))]) {
                let song = RecordingIdentity.Facts(row)
                var file = song
                (file.id, file.title, file.album, file.durationMs, file.channels) = (row["o_id"], row["o_title"], row["o_album"], row["o_ms"], row["o_channels"])
                guard RecordingIdentity.mayMatch(song, file) else { continue }
                there[song.id, default: []].insert(file.id)
                here[file.id, default: []].insert(song.id)
            }
            // Several equal ones are no answer.
            for (song, files) in there where files.count == 1 {
                guard let file = files.first, here[file]?.count == 1 else { continue }
                if try self.link(db, [file, song], evidence: .content, context: &context) { linked.value += 1 }
            }
        }
        return linked.value
    }

    /// Links the versions of a song a server has to each other and to files
    /// here: the same title and artists, much the same length, and no word such
    /// as "live" that only one of them carries. Files here alone are left for
    /// the user to keep or delete. Returns how many it linked.
    @discardableResult
    public func linkSongsAlike() async throws -> Int {
        let linked = ResultBox(0)
        _ = try await perform { db, context in
            struct Song {
                var facts: RecordingIdentity.Facts, artists: String, isOnServer: Bool, recording: String?
            }
            struct Name: Hashable { var titleSort: Data, artists: String }
            var groups: [Name: [Song]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT * FROM (
                  SELECT t.id, t.title, t.title_sort, t.album_title, t.duration_ms, a.channels, ml.server_id IS NOT NULL AS there, v.recording_id,
                         (SELECT group_concat(artist_id) FROM (SELECT DISTINCT artist_id FROM track_artist WHERE track_id = t.id ORDER BY artist_id)) AS artists
                  FROM track t JOIN media_asset a ON a.id = t.media_asset_id
                  LEFT JOIN recording_version v ON v.track_id = t.id
                  LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
                  WHERE t.title_sort IN (SELECT title_sort FROM track GROUP BY title_sort HAVING count(*) > 1)
                  ORDER BY \(Self.bestFirst))
                WHERE artists IS NOT NULL
                """) {
                let song = Song(facts: .init(row), artists: row["artists"], isOnServer: row["there"], recording: row["recording_id"])
                // Having no title is nothing two songs have in common.
                guard song.facts.title != LibraryText.unknownTitle else { continue }
                groups[Name(titleSort: row["title_sort"], artists: song.artists), default: []].append(song)
            }
            for songs in groups.values where songs.count > 1 {
                // Each song goes with the first one it matches, so that small
                // differences in length do not add up.
                var recordings: [[Song]] = []
                for song in songs {
                    if let index = recordings.firstIndex(where: { RecordingIdentity.mayMatch($0[0].facts, song.facts) }) {
                        recordings[index].append(song)
                    } else { recordings.append([song]) }
                }
                for versions in recordings where versions.contains(where: \.isOnServer) {
                    let first = versions[0]
                    for song in versions.dropFirst() where song.recording == nil || song.recording != first.recording {
                        if try self.link(db, [first.facts.id, song.facts.id], evidence: .alike, context: &context) { linked.value += 1 }
                    }
                }
            }
        }
        return linked.value
    }

    /// Every song has its own row again, except where the user joined them.
    public func separateFoundRecordings() async throws {
        _ = try await perform { db, context in
            let found = try String.fetchAll(db, sql: "SELECT track_id FROM recording_version WHERE evidence != 'user'")
            guard !found.isEmpty else { return }
            let others = try Self.otherVersions(db, of: found).values.joined()
            try db.execute(sql: "DELETE FROM recording_version WHERE evidence != 'user'")
            try Self.recordingsChanged(db, Array(Set(found).union(others)), context: &context)
        }
    }

    /// Which version of `t` (asset `a`, version `v`, location `ml`) stands for
    /// the others: a file here, the one that did so far, a downloaded one, then
    /// the best audio.
    private static let bestFirst = """
        ml.server_id IS NOT NULL, v.is_lead IS NOT 1, NOT EXISTS (SELECT 1 FROM server_download d
          WHERE d.server_id = ml.server_id AND d.remote_item_id = ml.remote_item_id AND d.file_name IS NOT NULL),
        a.is_lossless IS NOT 1, a.bitrate DESC, t.added_at, t.id
        """

    /// A server's song has arrived as `file`: the song here with the same
    /// bytes, and the server's. Reads files; `nil` when there is none.
    public func identicalSongs(_ item: String, server: String, file: URL) throws -> [String]? {
        guard let size = ImportFileStat.of(file)?.size, size > 0 else { return nil }
        let song = try pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
                WHERE ml.server_id = ? AND ml.remote_item_id = ? AND t.id NOT IN (SELECT track_id FROM recording_version)
                """, arguments: [server, item])
        }
        guard let song, let match = try importContentMatch(file, size: size, before: .max), match.trackIDs.count == 1 else { return nil }
        return match.trackIDs + [song]
    }

    /// Joins the songs and whatever each was linked to before. Evidence found
    /// on its own never overrules the user's separation.
    private func link(_ db: Database, _ ids: [String], evidence: RecordingEvidence, context: inout CommandContext) throws -> Bool {
        let others = try Self.otherVersions(db, of: ids).values.joined()
        let list = EffectiveMetadata.jsonArray(Array(Set(ids).union(others)))
        let members = try Row.fetchAll(db, sql: """
            SELECT t.id, v.recording_id FROM track t JOIN media_asset a ON a.id = t.media_asset_id
            LEFT JOIN recording_version v ON v.track_id = t.id
            LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.is_primary = 1
            WHERE t.id IN (SELECT value FROM json_each(?)) ORDER BY \(Self.bestFirst)
            """, arguments: [list])
        let recordings = Set(members.map { $0["recording_id"] as String? })
        guard members.count > 1, recordings.count > 1 || recordings.contains(nil) else { return false }
        let separations = "track_id IN (SELECT value FROM json_each(?1)) AND other_id IN (SELECT value FROM json_each(?1))"
        if evidence == .user {
            try db.execute(sql: "DELETE FROM recording_separation WHERE \(separations)", arguments: [list])
        } else if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM recording_separation WHERE \(separations))", arguments: [list]) == true {
            return false
        }
        let recording = recordings.compactMap { $0 }.min() ?? UUID().uuidString
        for (index, member) in members.enumerated() {
            // What the user joined stays joined, however it was found before.
            try db.execute(sql: """
                INSERT INTO recording_version (track_id, recording_id, is_lead, evidence, linked_at) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (track_id) DO UPDATE SET recording_id = excluded.recording_id, is_lead = excluded.is_lead,
                  evidence = CASE excluded.evidence WHEN 'user' THEN 'user' ELSE evidence END
                """, arguments: [member["id"] as String, recording, index == 0, evidence.rawValue, context.now])
        }
        try Self.recordingsChanged(db, members.map { $0["id"] }, context: &context)
        // One recording has one like.
        let states = try Row.fetchAll(db, sql: """
            SELECT coalesce(s.like_state, 'none') AS state, min(s.like_changed_at) AS time
            FROM recording_version v LEFT JOIN track_stats s ON s.track_id = v.track_id WHERE v.recording_id = ? GROUP BY state
            """, arguments: [recording])
        if states.count > 1 {
            func decided(_ state: LikeState) -> Row? { states.first { ($0["state"] as String) == state.rawValue } }
            let state: LikeState = decided(.liked) == nil ? .disliked : .liked
            try putLike(db, members[0]["id"], state, at: decided(state)?["time"], context: &context)
        }
        return true
    }

    private static func recordingsChanged(_ db: Database, _ ids: [String], context: inout CommandContext) throws {
        try db.execute(sql: "UPDATE track SET updated_seq = ? WHERE id IN (SELECT value FROM json_each(?))",
                       arguments: [context.seq, EffectiveMetadata.jsonArray(ids)])
        for id in ids {
            context.trackUpdated(id, [.membership, .display])
            context.batch.media.insert(id)
        }
    }
}

extension TrackVersion {
    public var isOnServer: Bool { if case .server = place { true } else { false } }
}
