import Foundation
import GRDB

/// The fields of one v1 track that v1 album grouping reads (`Track` as
/// `SwiftDataLibraryRepository.buildTrack` hydrates it: the sidecar's root
/// values, not the override layer).
struct LegacyGroupingTrack {
    struct Credit { var canonicalName: String; var displayName: String; var role: String }
    struct Program { var key: String; var artist: String }

    var id: String
    var album: String
    var albumArtist: String?
    var artist: String
    var credits: [Credit]
    var musicBrainzReleaseID: String?
    var embeddedCompilation: Bool?
    var embeddedReleaseYear: Int?
    /// `userMetadataOverride.albumGroupKey` (drag assignment).
    var assignedGroupKey: String?
    /// v1 `Track.audioProgramAlbum` (CUE / SACD program).
    var program: Program?

    init(id: String, album: String, albumArtist: String? = nil, artist: String, credits: [Credit] = [],
         musicBrainzReleaseID: String? = nil, embeddedCompilation: Bool? = nil, embeddedReleaseYear: Int? = nil,
         assignedGroupKey: String? = nil, program: Program? = nil) {
        // Native copies: a string bridged from the parsed JSON keeps its
        // NSString, which pins a page of the freed parse per track.
        self.id = Self.own(id)
        self.album = Self.own(album)
        self.albumArtist = albumArtist.map(Self.own)
        self.artist = Self.own(artist)
        self.credits = credits.map { Credit(canonicalName: Self.own($0.canonicalName), displayName: Self.own($0.displayName), role: $0.role) }
        self.musicBrainzReleaseID = musicBrainzReleaseID.map(Self.own)
        self.embeddedCompilation = embeddedCompilation
        self.embeddedReleaseYear = embeddedReleaseYear
        self.assignedGroupKey = assignedGroupKey.map(Self.own)
        self.program = program
    }

    static func own(_ value: String) -> String {
        var copy = value
        copy.makeContiguousUTF8()
        return copy
    }

    /// Reads a v1 `Tracks/<id>/meta.json`.
    init(id: String, meta: LJ) {
        let override = meta["userMetadataOverride"]
        let album = meta["album"].string ?? ""
        let albumArtist = meta["albumArtist"].string
        let artist = meta["artist"].string ?? ""
        let mbid = meta["musicBrainzReleaseID"].string
        let embedded = meta["embeddedMetadataSnapshot"]
        self.init(
            id: id, album: album, albumArtist: albumArtist, artist: artist,
            credits: meta["artistCredits"].array.map {
                let display = ($0["displayName"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let canonical = $0["canonicalName"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Credit(canonicalName: canonical.flatMap { $0.isEmpty ? nil : $0 }
                                  ?? LegacyGrouping.normalize(display, fallback: LegacyGrouping.unknownArtist),
                              displayName: display, role: $0["role"].string ?? "primary")
            },
            musicBrainzReleaseID: mbid,
            embeddedCompilation: embedded["compilation"].bool,
            embeddedReleaseYear: embedded["releaseYear"].int,
            assignedGroupKey: override["albumGroupKey"].string
        )

        // v1 `Track.mediaSelection`: the referenced locator's properties first.
        let locator = meta["mediaLocator"]
        let primary = locator["referenced"]["primaryAudioProperties"]["mediaSelection"]
        let selection = locator["kind"].string == "referenced" && primary.exists
            ? primary : meta["audioProperties"]["mediaSelection"]
        guard let groupID = selection["groupID"].string.flatMap(UUID.init(uuidString:)) else { return }

        // v1 `Track.audioProgramAlbum`.
        guard assignedGroupKey == nil else { return }
        let manual = Self.protectedFields(override)
        if manual.contains("album"), let sourceAlbum = selection["albumTitle"].string,
           LegacyGrouping.normalizedAlbumKey(album) != LegacyGrouping.normalizedAlbumKey(sourceAlbum) { return }
        let releaseID = mbid.flatMap(UUID.init(uuidString:))
        let key = LegacyGrouping.composeAlbumKey(album: album, disambiguation: .folder("program-\(groupID.uuidString)"),
                                                 musicBrainzReleaseID: releaseID?.uuidString.lowercased())
        let preferred = manual.contains("albumArtist") ? albumArtist : selection["albumArtist"].string
        program = Program(key: key, artist: preferred.flatMap { $0.isEmpty ? nil : $0 } ?? albumArtist ?? artist)
    }

    /// v1 `UserMetadataOverride.protectedFields`.
    static func protectedFields(_ override: LJ) -> Set<String> {
        var fields = Set(override["manuallyEditedFields"].strings)
        func filled(_ key: String) -> Bool {
            override[key].string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        if filled("title") { fields.insert("title") }
        if filled("artistDisplay") { fields.insert("artist") }
        if filled("album") { fields.insert("album") }
        if filled("albumArtist") { fields.insert("albumArtist") }
        if override["albumGroupKey"].string != nil { fields.insert("album") }
        if override["releaseYear"].int != nil { fields.insert("releaseYear") }
        return fields
    }
}

/// v1 `LibraryNormalization.buildAlbumGrouping` and what it calls, kept as
/// legacy-format code (design §14.4, D9). v1 never stored a track's album:
/// it recomputed this on every launch, so the migration runs it once and
/// keeps the result. Not used for new imports.
enum LegacyGrouping {
    static let unknownArtist = "未知歌手"
    static let unknownAlbum = "未知专辑"

    struct Group {
        var key: String
        var trackIDs: [String]
        var title: String
        var artistCanonicalName: String
        var artistDisplayName: String
    }

    enum Disambiguation {
        case none
        case albumArtist(String)
        case artistCluster(String)
        case musicBrainzRelease(String)
        case releaseYear(Int)
        case folder(String)
    }

    // MARK: Text (v1 LibraryTextNormalization)

    static func collapsedWhitespace(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    static func comparisonKey(_ value: String) -> String { LegacyText.comparisonKey(value) }

    static func normalize(_ value: String?, fallback: String) -> String {
        let collapsed = collapsedWhitespace(value)
        return comparisonKey(collapsed.isEmpty ? fallback : collapsed)
    }

    static func normalizeArtist(_ value: String?) -> String { normalize(value, fallback: unknownArtist) }

    static func displayArtist(_ value: String?) -> String {
        let collapsed = collapsedWhitespace(value)
        return collapsed.isEmpty ? unknownArtist : collapsed
    }

    private static let unknownAlbumAliases: Set<String> = [
        "", "unknown album", "untitled album", "无专辑", "未知专辑", "未知唱片集", "未标注专辑",
    ]

    static func canonicalAlbumTitle(_ value: String?) -> String {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return unknownAlbum }
        return unknownAlbumAliases.contains(comparisonKey(collapsed)) ? unknownAlbum : collapsed
    }

    static func normalizedAlbumKey(_ album: String?) -> String { comparisonKey(canonicalAlbumTitle(album)) }

    // MARK: Keys

    static func composeAlbumKey(album: String?, disambiguation: Disambiguation = .none,
                                musicBrainzReleaseID: String? = nil, releaseYear: Int? = nil) -> String {
        let base = normalizedAlbumKey(album)
        if let mbid = musicBrainzReleaseID?.trimmingCharacters(in: .whitespacesAndNewlines), !mbid.isEmpty {
            return "\(base)•mbid:\(mbid)"
        }
        switch disambiguation {
        case .none:
            if let releaseYear { return "\(base)•year:\(releaseYear)" }
            return base
        case .albumArtist(let key): return "\(base)•albumartist:\(key)"
        case .artistCluster(let key): return "\(base)•artistcluster:\(key)"
        case .musicBrainzRelease(let id): return "\(base)•mbid:\(id)"
        case .releaseYear(let year): return "\(base)•year:\(year)"
        case .folder(let hint): return "\(base)•folder:\(hint)"
        }
    }

    /// v1 `parseAlbumKey(_:).normalizedAlbumTitle`.
    static func titleKey(ofGroupKey key: String) -> String {
        for marker in ["•albumartist:", "•artistcluster:", "•mbid:"] {
            if let range = key.range(of: marker) { return String(key[..<range.lowerBound]) }
        }
        if let range = key.range(of: "•year:"), Int(String(key[range.upperBound...])) != nil {
            return String(key[..<range.lowerBound])
        }
        if let range = key.range(of: "•folder:") { return String(key[..<range.lowerBound]) }
        return key
    }

    // MARK: Artists

    static func normalizedNonUnknownArtist(_ value: String?) -> String? {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return nil }
        let normalized = normalizeArtist(collapsed)
        return normalized == normalizeArtist(nil) ? nil : normalized
    }

    static func primaryArtistClusterKey(_ value: String?) -> String? {
        let collapsed = collapsedWhitespace(value)
        guard !collapsed.isEmpty else { return nil }
        let simplified = collapsed
            .replacingOccurrences(of: "\\s*(?:\\(|（)?(?:feat\\.?|ft\\.?|featuring|with)\\b.*$", with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedNonUnknownArtist(simplified)
    }

    static func primaryArtistClusterKey(for track: LegacyGroupingTrack) -> String? {
        if let primary = track.credits.first(where: { $0.role == "primary" }), track.credits.count > 1 {
            return normalizedNonUnknownArtist(primary.canonicalName)
        }
        return primaryArtistClusterKey(track.artist)
    }

    // MARK: Grouping

    /// Foundation folding and regex calls autorelease; the pools keep a
    /// whole-library pass from holding them all (15 MB for 5,000 tracks).
    static func build(_ tracks: [LegacyGroupingTrack]) -> [Group] {
        var buckets: [String: [LegacyGroupingTrack]] = [:]
        var order: [String] = []
        for track in tracks {
            let key = autoreleasepool { normalizedAlbumKey(track.album) }
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(track)
        }
        var groups: [Group] = []
        for title in order {
            autoreleasepool {
            for split in splitBucket(buckets[title]!) {
                let representative = representativeArtist(split.tracks, preferredKey: split.preferredArtist)
                let album = split.tracks.first?.album
                groups.append(Group(key: split.key, trackIDs: split.tracks.map(\.id),
                                    title: canonicalAlbumTitle(album),
                                    artistCanonicalName: representative.canonicalName,
                                    artistDisplayName: representative.displayName))
            }
            }
        }
        return groups
    }

    typealias Split = (key: String, tracks: [LegacyGroupingTrack], preferredArtist: String?)

    private static func splitBucket(_ tracks: [LegacyGroupingTrack]) -> [Split] {
        guard tracks.contains(where: { $0.assignedGroupKey != nil || $0.program != nil }) else {
            return splitAutomatic(tracks)
        }
        func assignedKey(_ track: LegacyGroupingTrack) -> String? {
            (track.assignedGroupKey ?? track.program?.key).flatMap {
                titleKey(ofGroupKey: $0) == normalizedAlbumKey(track.album) ? $0 : nil
            }
        }
        // Explicit members must not alter the heuristics that identify their destination.
        let automatic = splitAutomatic(tracks.filter { assignedKey($0) == nil })
        var assignments: [String: [LegacyGroupingTrack]] = [:]
        for group in automatic { assignments[group.key, default: []].append(contentsOf: group.tracks) }
        for track in tracks {
            if let key = assignedKey(track) { assignments[key, default: []].append(track) }
        }
        return assignments.sorted { $0.key < $1.key }.map { key, members in
            (key, members, automatic.first { $0.key == key }?.preferredArtist)
        }
    }

    private static func splitAutomatic(_ tracks: [LegacyGroupingTrack]) -> [Split] {
        guard let first = tracks.first else { return [] }
        let baseKey = normalizedAlbumKey(first.album)
        if baseKey == normalizedAlbumKey(nil) { return [(baseKey, tracks, nil)] }

        // §10.4: an explicit COMPILATION marker keeps one bucket.
        if tracks.contains(where: { $0.embeddedCompilation == true }) { return [(baseKey, tracks, nil)] }

        // §10.3 tier 1: a MusicBrainz release shared by the whole bucket.
        var mbidGroups: [String: [LegacyGroupingTrack]] = [:]
        for track in tracks {
            guard let mbid = track.musicBrainzReleaseID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !mbid.isEmpty else { continue }
            mbidGroups[mbid, default: []].append(track)
        }
        if !mbidGroups.isEmpty, mbidGroups.values.reduce(0, { $0 + $1.count }) == tracks.count,
           mbidGroups.values.allSatisfy({ $0.count >= 2 }) {
            return mbidGroups.sorted { $0.key < $1.key }.map { mbid, members in
                (composeAlbumKey(album: members.first?.album, musicBrainzReleaseID: mbid), members, nil)
            }
        }

        var albumArtistGroups: [String: [LegacyGroupingTrack]] = [:]
        for track in tracks {
            guard let key = normalizedNonUnknownArtist(track.albumArtist) else { continue }
            albumArtistGroups[key, default: []].append(track)
        }
        if albumArtistGroups.count > 1 {
            var groups = albumArtistGroups
            var assigned = Set(groups.values.flatMap { $0.map(\.id) })
            for track in tracks where !assigned.contains(track.id) {
                let target = primaryArtistClusterKey(for: track).flatMap { groups[$0] != nil ? $0 : nil }
                    ?? groups.max { lhs, rhs in
                        lhs.value.count == rhs.value.count ? lhs.key > rhs.key : lhs.value.count < rhs.value.count
                    }?.key
                guard let target else { continue }
                groups[target, default: []].append(track)
                assigned.insert(track.id)
            }
            if groups.values.reduce(0, { $0 + $1.count }) == tracks.count {
                return groups.sorted { $0.key < $1.key }.map { artistKey, members in
                    (composeAlbumKey(album: members.first?.album, disambiguation: .albumArtist(artistKey)), members, artistKey)
                }
            }
        }

        var trackArtistGroups: [String: [LegacyGroupingTrack]] = [:]
        for track in tracks {
            guard let key = primaryArtistClusterKey(for: track) else { continue }
            trackArtistGroups[key, default: []].append(track)
        }
        if albumArtistGroups.isEmpty, trackArtistGroups.count == 2,
           trackArtistGroups.values.reduce(0, { $0 + $1.count }) == tracks.count,
           tracks.count >= 4, trackArtistGroups.values.allSatisfy({ $0.count >= 2 }) {
            return trackArtistGroups.sorted { $0.key < $1.key }.map { artistKey, members in
                (composeAlbumKey(album: members.first?.album, disambiguation: .artistCluster(artistKey)), members, artistKey)
            }
        }

        // §10.3 tier 2: differing release years on fully tagged tracks.
        if albumArtistGroups.isEmpty {
            var yearGroups: [Int?: [LegacyGroupingTrack]] = [:]
            for track in tracks { yearGroups[track.embeddedReleaseYear, default: []].append(track) }
            if yearGroups.count > 1, !yearGroups.keys.contains(nil) {
                return yearGroups.sorted { ($0.key ?? 0) < ($1.key ?? 0) }.map { year, members in
                    (composeAlbumKey(album: members.first?.album, releaseYear: year), members, nil)
                }
            }
        }

        return [(baseKey, tracks, albumArtistGroups.keys.sorted().first)]
    }

    private static func representativeArtist(_ tracks: [LegacyGroupingTrack], preferredKey: String?)
        -> (canonicalName: String, displayName: String) {
        if let preferredKey, let track = tracks.first(where: {
            normalizedNonUnknownArtist($0.albumArtist) == preferredKey
                || primaryArtistClusterKey(for: $0) == preferredKey
                || normalizeArtist($0.artist) == preferredKey
        }) {
            let albumArtist = collapsedWhitespace(track.albumArtist)
            return (preferredKey, albumArtist.isEmpty ? displayArtist(track.artist) : albumArtist)
        }

        let programArtists = tracks.compactMap { $0.program?.artist }
        if let artist = programArtists.first, programArtists.count == tracks.count,
           Set(programArtists.map(normalizeArtist)).count == 1 {
            return (normalizeArtist(artist), displayArtist(artist))
        }

        var byArtist: [String: [LegacyGroupingTrack]] = [:]
        for track in tracks { byArtist[primaryArtistClusterKey(for: track) ?? normalizeArtist(nil), default: []].append(track) }
        if let dominant = byArtist.max(by: { lhs, rhs in
            lhs.value.count == rhs.value.count ? lhs.key > rhs.key : lhs.value.count < rhs.value.count
        }) {
            let representative = dominant.value.first
            let primary = representative?.credits.first { $0.role == "primary" }
            return (dominant.key, primary.map { displayArtist($0.displayName) } ?? displayArtist(representative?.artist))
        }
        return (normalizeArtist(nil), displayArtist(nil))
    }
}

// MARK: - Migration (design §14.4, D9)

extension LegacyMigrator {
    /// ID of an album v1 showed only at runtime (no sidecar, so no UUID to
    /// keep): derived from the group key, so a rerun finds the same row.
    func runtimeAlbumID(_ key: String) -> String { derivedID("v1-album:\(key)") }

    /// v1 grouping over every track v1 could load, computed once per run
    /// (the old library is held read-only, so it cannot change meanwhile).
    func legacyAlbumGroups() -> [LegacyGrouping.Group] {
        if let albumGroups { return albumGroups }
        var tracks: [LegacyGroupingTrack] = []
        for dir in children("Tracks") {
            autoreleasepool {
                guard let meta = try? LJ.load(dir.appendingPathComponent("meta.json")),
                      ["referenced", "managed"].contains(meta["mediaLocator"]["kind"].string ?? "") else { return }
                tracks.append(LegacyGroupingTrack(id: dir.lastPathComponent, meta: meta))
            }
        }
        let groups = LegacyGrouping.build(tracks)
        albumGroups = groups
        return groups
    }

    /// Albums for groups without a v1 sidecar, created by v1's own rules
    /// (title, representative artist); on a rerun, runtime-only albums whose
    /// group no longer exists are removed.
    func runtimeAlbumOps(_ ops: inout Ops, sidecarKeys: Set<String>) throws {
        let groups = legacyAlbumGroups()
        for group in groups where !sidecarKeys.contains(group.key) {
            ops.add("""
                INSERT INTO album (id, canonical_key, display_title, artist_display, primary_artist_canonical_name, title_sort, artist_sort, updated_seq)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1)
                ON CONFLICT(id) DO UPDATE SET display_title = excluded.display_title, artist_display = excluded.artist_display,
                  primary_artist_canonical_name = excluded.primary_artist_canonical_name, title_sort = excluded.title_sort,
                  artist_sort = excluded.artist_sort
                """, [runtimeAlbumID(group.key), group.key, group.title, group.artistDisplayName, group.artistCanonicalName,
                      store.collation.key(group.title), store.collation.key(group.artistDisplayName)])
            count("albums.runtimeOnly")
        }
        let live = Set(groups.map(\.key))
        let existing = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, canonical_key FROM album").map { ($0["id"] as String, $0["canonical_key"] as String) }
        }
        for (id, key) in existing where !live.contains(key) && id == runtimeAlbumID(key) {
            ops.add("DELETE FROM album WHERE id = ?", [id])
        }
    }

    /// After a resume: tracks whose own files did not change can still move
    /// to another album when a neighbour or an album sidecar changed. Their
    /// album and album-motion votes follow the grouping.
    func reassignAlbums(_ context: TrackContext) throws {
        let current = try store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, album_id FROM track").map { ($0["id"] as String, $0["album_id"] as String?) }
        }
        let moved = current.filter { context.albumByTrack[$0.0] != $0.1 }
        guard !moved.isEmpty else { return }
        try store.pool.write { db in
            for (id, _) in moved {
                let album = context.albumByTrack[id]
                try db.execute(sql: "UPDATE track SET album_id = ? WHERE id = ?", arguments: [album, id])
                let votes = try Row.fetchAll(db, sql: "SELECT key, value FROM migration_state WHERE key LIKE ?",
                                             arguments: ["vote\u{1}%\u{1}\(id)"])
                for vote in votes {
                    let key: String = vote["key"]
                    try db.execute(sql: "DELETE FROM migration_state WHERE key = ?", arguments: [key])
                    let parts = key.split(separator: "\u{1}", omittingEmptySubsequences: false)
                    guard parts.count == 4, let album else { continue }
                    try db.execute(sql: "INSERT OR REPLACE INTO migration_state (key, value) VALUES (?, ?)",
                                   arguments: ["vote\u{1}\(parts[1])\u{1}\(album)\u{1}\(id)", vote["value"] as String?])
                }
            }
        }
        report.regroupedTracks += moved.count
    }
}
