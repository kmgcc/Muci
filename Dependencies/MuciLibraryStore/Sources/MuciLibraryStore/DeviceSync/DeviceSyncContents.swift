import Foundation
import GRDB

/// What a record is about within its song, list or other entity.
struct DeviceSyncSlot: Hashable {
    var collection: String
    var name: String

    static let like = Self(collection: "listening", name: "like")
    static let play = Self(collection: "listening", name: "event")
    static let sort = Self(collection: "order", name: "sort")
    static let items = Self(collection: "order", name: "items")
    static let numbers = Self(collection: "order", name: "numbers")
    static let versions = Self(collection: "recording", name: "versions")
    static let removal = Self(collection: "removal", name: "song")
    static let countPrefix = "count."
    static let alignmentPrefix = "alignment."

    static func count(_ device: String) -> Self { Self(collection: "listening", name: countPrefix + device) }

    /// Whose counts these are.
    var counter: String? {
        collection == "listening" && name.hasPrefix(Self.countPrefix) ? String(name.dropFirst(Self.countPrefix.count)) : nil
    }

    /// Names songs or others that may not be here.
    var namesOthers: Bool { [.items, .numbers, .versions].contains(self) }
}

struct DeviceSyncStored {
    var slot: DeviceSyncSlot
    var seq: Int64
    var value: DeviceSyncValue?
    var modifiedAt: Int64
    var agreed: DeviceSyncValue?
    var isWaiting: Bool
}

/// What the library holds of one entity that is worth sharing.
struct DeviceSyncContents {
    var values: [DeviceSyncSlot: (value: DeviceSyncValue, recordedAt: Int64?)] = [:]
    /// Found with the server or the file: nothing found online replaces it.
    var hasOwnLyrics = false
    var hasOwnArtwork = false
    /// When the entity last changed here, for what has no time of its own.
    var changedAt: Int64?
    /// Of the others the records name, those that are here.
    var known: Set<String> = []
    /// The size of the song's file, which a measurement belongs to.
    var bytes: Int64 = 0

    private func hasOwn(_ slot: DeviceSyncSlot) -> Bool {
        slot.collection == "resource" && (slot.name == "artwork" ? hasOwnArtwork : hasOwnLyrics)
    }

    mutating func leaveOutWhatTheServerHas() { values = values.filter { $0.value.value.by == .user || !hasOwn($0.key) } }

    enum Decision { case agree, takeIn, keep, wait }

    /// Whether the library says what `other`, a record's value, does.
    func says(_ slot: DeviceSyncSlot, _ other: DeviceSyncValue?) -> Bool {
        let local = values[slot]?.value
        switch slot {
        case .items: return (local?.items ?? []) == (other?.items ?? []).filter(known.contains)
        case .numbers, .versions: return (local?.fields ?? [:]) == (other?.fields ?? [:]).filter { known.contains($0.key) }
        case .play, .removal: return (local == nil) == (other == nil)
        case .like: return local?.text == other?.text
        default: break
        }
        if slot.counter != nil { return DeviceSyncCounts(local) == DeviceSyncCounts(other) }
        // Two devices may measure the same a little differently.
        if slot.collection == "analysis" { return local?.fields == other?.fields }
        guard let local, let other else { return local == nil && other == nil }
        return local.says(other)
    }

    /// Everything the record names is here.
    func isComplete(_ slot: DeviceSyncSlot, _ value: DeviceSyncValue?) -> Bool {
        guard slot.namesOthers, let value else { return true }
        return value.named.allSatisfy(known.contains)
    }

    /// What goes to the service: others it names that are not here stay in it.
    func outgoing(_ slot: DeviceSyncSlot, after other: DeviceSyncValue?) -> DeviceSyncValue? {
        guard slot.namesOthers, let other, var value = values[slot]?.value else { return values[slot]?.value }
        if let items = value.items { value.items = Self.weave(items, into: other.items ?? []) }
        if let fields = value.fields {
            value.fields = (other.fields ?? [:]).filter { !known.contains($0.key) }.merging(fields) { $1 }
        }
        return value
    }

    func decide(_ record: DeviceSyncStored, counter: String) -> Decision {
        let slot = record.slot, local = values[slot]
        if let device = slot.counter {
            guard let value = record.value, !says(slot, value) else { return .agree }
            guard device == counter else { return .takeIn }
            // This device's own, from before an answer was lost or the
            // library was restored: none of them may get lost.
            let here = DeviceSyncCounts(local?.value)
            return here.joined(DeviceSyncCounts(value)) == here ? .keep : .takeIn
        }
        if slot.collection == "analysis" { return decideAnalysis(record) }
        // The like itself comes from the music server.
        if slot == .like, record.value?.text == LikeState.liked.rawValue, local == nil { return .wait }
        if says(slot, record.value) { return .agree }
        if record.value?.by == .auto, hasOwn(slot) { return .keep }
        if says(slot, record.agreed) { return .takeIn }
        // Both changed: an edit before a removal, the user's choice before
        // anything found, then the later one.
        guard let local else { return .takeIn }
        guard let value = record.value else { return .keep }
        if local.value.by != value.by { return local.value.by == .user ? .keep : .takeIn }
        return (local.recordedAt ?? changedAt ?? 0) > record.modifiedAt ? .keep : .takeIn
    }

    /// Measured of the same file by the newer method, or not at all.
    private func decideAnalysis(_ record: DeviceSyncStored) -> Decision {
        let local = values[record.slot]?.value
        guard let value = record.value else { return local == nil ? .agree : .keep }
        if says(record.slot, value) { return .agree }
        guard value.fields?["size"]?.int == bytes, bytes > 0 else { return local == nil ? .wait : .keep }
        guard let local else { return .takeIn }
        return (value.fields?["version"]?.int ?? 0) > (local.fields?["version"]?.int ?? 0) ? .takeIn : .keep
    }

    /// `order` in the places its items have in `base`; what only one of the
    /// two has stays behind the item before it.
    static func weave(_ order: [String], into base: [String]) -> [String] {
        let placed = Set(base), ordered = Set(order)
        var added: [String?: [String]] = [:], last: String?
        for item in order {
            if placed.contains(item) { last = item } else { added[last, default: []].append(item) }
        }
        var next = order.lazy.filter(placed.contains).makeIterator(), result = added[nil] ?? []
        for item in base {
            guard ordered.contains(item), let item = next.next() else {
                result.append(item)
                continue
            }
            result.append(item)
            result += added[item] ?? []
        }
        return result
    }
}

extension DeviceSyncValue {
    /// The keys of others that are part of it.
    var named: [String] { items ?? fields.map { Array($0.keys) } ?? [] }
}

/// How often one device heard a song. The devices' counts add up to what the
/// library shows; after a reset they may be negative.
struct DeviceSyncCounts: Equatable {
    static let columns = ["play_count", "complete_play_count", "skip_count", "quick_skip_count", "total_played_ms"]
    static let names = ["plays", "completed", "skips", "quick", "ms"]
    static let dates = ["last_played_at", "last_completed_at", "last_skipped_at"]
    static let dateNames = ["played_at", "completed_at", "skipped_at"]

    var numbers = [Int64](repeating: 0, count: names.count)
    /// Plays before this were reset.
    var countedFrom: Int64?

    init() {}

    init(_ value: DeviceSyncValue?) {
        guard let fields = value?.fields else { return }
        numbers = Self.names.map { fields[$0]?.int ?? 0 }
        countedFrom = fields["from"]?.int
    }

    var isEmpty: Bool { self == Self() }

    func joined(_ other: Self) -> Self {
        guard countedFrom == other.countedFrom else { return (countedFrom ?? 0) > (other.countedFrom ?? 0) ? self : other }
        var result = self
        result.numbers = zip(numbers, other.numbers).map(max)
        return result
    }
}

/// A server's songs, and what belongs to them, as all devices know them.
struct DeviceSyncLibrary {
    let db: Database
    let id: String
    let server: String
    /// Values by a server's ID came from it, and it has them.
    let servers: Set<String>
    /// What this device's counts go by.
    let counter: String
    private let device: String

    /// `nil`: disconnected in the meantime.
    init?(_ db: Database, _ id: String) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT server_id, device_id FROM device_sync WHERE id = ?", arguments: [id]) else { return nil }
        self.db = db
        self.id = id
        server = row["server_id"]
        device = row["device_id"]
        servers = Set(try String.fetchAll(db, sql: "SELECT id FROM server"))
        counter = try Self.counter(db)
    }

    /// The same whenever this library is connected on this Mac, so that
    /// nothing is counted twice; another one for a copy on another Mac.
    static func counter(_ db: Database) throws -> String {
        var host = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 1, tv_nsec: 0)
        gethostuuid(&host, &wait)
        let library = try String.fetchOne(db, sql: "SELECT id FROM library") ?? ""
        return String(HashFileArea.sha256(Data(library.utf8) + host).prefix(24))
    }

    func records(_ entity: DeviceSyncEntityKey) throws -> [DeviceSyncStored] {
        try rows("SELECT * FROM device_sync_record WHERE sync_id = ? AND entity_type = ? AND entity_key = ?", [id, entity.type, entity.key]).map {
            DeviceSyncStored(slot: DeviceSyncSlot(collection: $0["collection"], name: $0["slot"]), seq: $0["seq"], value: DeviceSyncValue(json: $0["value"]),
                             modifiedAt: $0["modified_at"], agreed: DeviceSyncValue(json: $0["agreed"]), isWaiting: $0["is_waiting"])
        }
    }

    private func rows(_ sql: String, _ arguments: StatementArguments) throws -> [Row] {
        try Row.fetchAll(db.cachedStatement(sql: sql), arguments: arguments)
    }

    private func row(_ sql: String, _ arguments: StatementArguments) throws -> Row? {
        try Row.fetchOne(db.cachedStatement(sql: sql), arguments: arguments)
    }

    // MARK: Who is who

    private static let artistKey = "canonical_name || CASE disambiguation WHEN '' THEN '' ELSE char(31) || disambiguation END"

    /// `nil`: not here, and it may come later.
    func entityID(_ entity: DeviceSyncEntityKey) throws -> String? {
        switch entity.type {
        case "track", "playlist", "album", "artist": return try ids(entity.type, [entity.key])[entity.key]
        case "order":
            let parts = entity.key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count > 1 else { return parts[0] + ":" }
            return try ids(parts[0], [parts[1]])[parts[1]].map { parts[0] + ":" + $0 }
        // Plays and removals say something about songs that are gone.
        default: return entity.key
        }
    }

    /// `nil`: gone, or nothing of this server. Also the server's cover ID of a song.
    func entityKey(type: String, id owner: String) throws -> (key: DeviceSyncEntityKey, artwork: String?)? {
        var artwork: String?
        let key: String? = switch type {
        case "track":
            try row("""
                SELECT ml.remote_item_id AS key, ml.remote_artwork_id AS artwork FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE t.id = ? AND ml.server_id = ?
                """, [owner, server]).map {
                    artwork = $0["artwork"]
                    return $0["key"]
                }
        case "artist", "album", "playlist": try keys(type, [owner])[owner]
        case "order": try orderKey(owner)
        case "play":
            // Deleted here, it is known by its record.
            try row("""
                SELECT EXISTS (SELECT 1 FROM playback_event e WHERE e.event_uuid = ?1 AND (e.server_id = ?2 OR e.server_id IS NULL AND EXISTS (
                    SELECT 1 FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE t.id = e.track_id AND ml.server_id = ?2)))
                  OR EXISTS (SELECT 1 FROM device_sync_record WHERE sync_id = ?3 AND entity_type = 'play' AND entity_key = ?1) AS here
                """, [owner, server, id]).flatMap { $0["here"] ? owner : nil }
        case "removed":
            try row("""
                SELECT EXISTS (SELECT 1 FROM server_removed_item WHERE server_id = ?2 AND remote_item_id = ?1)
                  OR EXISTS (SELECT 1 FROM device_sync_record WHERE sync_id = ?3 AND entity_type = 'removed' AND entity_key = ?1) AS here
                """, [owner, server, id]).flatMap { $0["here"] ? owner : nil }
        default: nil
        }
        guard let key, !key.isEmpty else { return nil }
        return (DeviceSyncEntityKey(type: type, key: key), artwork)
    }

    private func orderKey(_ owner: String) throws -> String? {
        let scope = Self.scope(owner)
        if scope.id.isEmpty { return Self.itemTypes[scope.type] == nil ? nil : scope.type }
        guard ["album", "artist", "playlist"].contains(scope.type) else { return nil }
        return try keys(scope.type, [scope.id])[scope.id].map { scope.type + "/" + $0 }
    }

    static func scope(_ owner: String) -> OrderScope {
        let parts = owner.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return OrderScope(type: parts[0], id: parts.count > 1 ? parts[1] : "")
    }

    /// What is ordered in a list. A playlist's songs are in the server's order.
    private static let itemTypes = ["allSongs": "track", "album": "track", "artist": "track", "allAlbums": "album", "allArtists": "artist", "allPlaylists": "playlist"]

    /// The library's IDs of `keys`, of what is here.
    func ids(_ type: String, _ keys: [String]) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        let list = EffectiveMetadata.jsonArray(keys)
        let found: [Row] = switch type {
        case "track": try rows("""
            SELECT ml.remote_item_id AS key, t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id
            WHERE ml.server_id = ? AND ml.remote_item_id IN (SELECT value FROM json_each(?))
            """, [server, list])
        case "album": []
        case "playlist": try rows("""
            SELECT remote_playlist_id AS key, playlist_id AS id FROM server_playlist WHERE server_id = ? AND remote_playlist_id IN (SELECT value FROM json_each(?))
            """, [server, list])
        case "artist": try keys.compactMap { key in
            let parts = key.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return try row("SELECT \(Self.artistKey) AS key, id FROM artist WHERE canonical_name = ? AND disambiguation = ?", [parts[0], parts.count > 1 ? parts[1] : ""])
        }
        default: []
        }
        if type == "album" {
            return try keys.reduce(into: [:]) { result, key in
                let parts = key.split(separator: Self.separator, maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if parts.count > 1 { result[key] = try albumID(title: parts[0], artist: parts[1]) }
            }
        }
        return found.reduce(into: [:]) { $0[$1["key"]] = $1["id"] }
    }

    /// The shared keys of `ids`, of what has to do with this server.
    func keys(_ type: String, _ ids: [String]) throws -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        let list = EffectiveMetadata.jsonArray(ids)
        if type == "track" { return try LibraryStore.items(db, of: ids, server: server) }
        let found: [Row] = switch type {
        case "artist": try rows("""
            SELECT \(Self.artistKey) AS key, id FROM artist a WHERE id IN (SELECT value FROM json_each(?)) AND EXISTS (SELECT 1 FROM track_artist ta
              JOIN track t ON t.id = ta.track_id JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ta.artist_id = a.id AND ml.server_id = ?)
            """, [list, server])
        case "album": try rows("""
            SELECT canonical_key, primary_artist_canonical_name AS artist, id FROM album a WHERE id IN (SELECT value FROM json_each(?)) AND EXISTS (SELECT 1 FROM track t
              JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE t.album_id = a.id AND ml.server_id = ?)
            """, [list, server])
        case "playlist": try rows("""
            SELECT remote_playlist_id AS key, playlist_id AS id FROM server_playlist
            WHERE playlist_id IN (SELECT value FROM json_each(?)) AND server_id = ? AND remote_playlist_id IS NOT NULL
            """, [list, server])
        default: []
        }
        if type == "album" {
            return try found.reduce(into: [:]) { result, row in
                let title = LibraryText.titleKey(ofGroupKey: row["canonical_key"]), artist: String = row["artist"], id: String = row["id"]
                if try albumID(title: title, artist: artist) == id { result[id] = title + String(Self.separator) + artist }
            }
        }
        return found.reduce(into: [:]) { $0[$1["id"]] = $1["key"] }
    }

    private static let separator: Character = "\u{1F}"

    /// Devices know an album by its title and artist. `canonical_key` also
    /// depends on which of several albums of one title came first. Of two
    /// that are alike in both, one is shared.
    private func albumID(title: String, artist: String) throws -> String? {
        try row("""
            SELECT id FROM album WHERE canonical_key IN (?1, ?1 || '•albumartist:' || ?2, ?1 || '•artistcluster:' || ?2)
              AND primary_artist_canonical_name = ?2 ORDER BY canonical_key LIMIT 1
            """, [title, artist])?["id"]
    }

    // MARK: What is here

    /// What is worth sharing: the user's choices, and what was found online
    /// where neither the server nor the file has it. Other devices read the
    /// rest from the server themselves.
    func contents(_ type: String, _ owner: String, records: [DeviceSyncStored]) throws -> DeviceSyncContents {
        var result = DeviceSyncContents()
        result.changedAt = try row("SELECT changed_at FROM device_sync_change WHERE sync_id = ? AND entity_type = ? AND entity_id = ?", [id, type, owner])?["changed_at"]
        switch type {
        case "track":
            try addMetadata(type, owner, to: &result)
            try addResources(type, owner, to: &result)
            try addListening(owner, to: &result)
            try addVersions(owner, to: &result)
            try addMatches(type, owner, to: &result)
            try addMotion(type, owner, to: &result)
            try addAnalysis(owner, to: &result)
        case "album":
            try addMetadata(type, owner, to: &result)
            try addResources(type, owner, to: &result)
            try addNumbers(owner, to: &result)
            try addMatches(type, owner, to: &result)
            try addMotion(type, owner, to: &result)
        case "artist":
            try addMetadata(type, owner, to: &result)
            try addResources(type, owner, to: &result)
            try addMatches(type, owner, to: &result)
        case "playlist": try addResources(type, owner, to: &result)
        case "order": try addOrder(Self.scope(owner), to: &result)
        case "play": try addPlay(owner, to: &result)
        case "removed":
            if let time = try row("SELECT removed_at FROM server_removed_item WHERE server_id = ? AND remote_item_id = ?", [server, owner])?["removed_at"] as Int64? {
                result.values[.removal] = (DeviceSyncValue(by: .user, origin: "user"), time)
            }
        default: break
        }
        result.leaveOutWhatTheServerHas()
        for record in records where record.slot.namesOthers {
            let named = (record.value?.named ?? []) + (record.agreed?.named ?? [])
            var here = try ids(record.slot == .items ? Self.itemTypes[Self.scope(owner).type] ?? "" : "track", named)
            if record.slot == .numbers {
                let members = Set(try String.fetchAll(db.cachedStatement(sql: "SELECT id FROM track WHERE album_id = ?"), arguments: [owner]))
                here = here.filter { members.contains($0.value) }
            }
            result.known.formUnion(here.keys)
        }
        return result
    }

    private func isShared(_ row: Row) -> Bool {
        row["selected_by"] == "user" || row["origin"] == "network" && !servers.contains(row["provider"])
    }

    private static func source(_ row: Row) -> DeviceSyncValue {
        let origin: String = row["origin"]
        var value = DeviceSyncValue(by: row["selected_by"] == "user" ? .user : .auto, origin: origin)
        value.provider = (row["provider"] as String).isEmpty ? nil : row["provider"]
        value.item = row["provider_item_id"]
        // Of a file the user picked, the path stays on this Mac.
        value.url = origin == "network" ? row["source_url"] : nil
        value.confidence = row["confidence"]
        value.match = row["match_kind"]
        return value
    }

    private static func fields(_ pairs: [(String, DeviceSyncScalar?)]) -> [String: DeviceSyncScalar]? {
        let fields = pairs.reduce(into: [String: DeviceSyncScalar]()) { $0[$1.0] = $1.1 }
        return fields.isEmpty ? nil : fields
    }

    private func addMetadata(_ type: String, _ owner: String, to result: inout DeviceSyncContents) throws {
        let found = try rows("SELECT * FROM metadata_value WHERE entity_type = ? AND entity_id = ?", [type, owner])
        for (field, rows) in Dictionary(grouping: found, by: { $0["field"] as String }) {
            let candidates = rows.map {
                EffectiveMetadata.Candidate(value: $0["value"], origin: $0["origin"], selectedBy: $0["selected_by"], confidence: $0["confidence"], recordedAt: $0["recorded_at"])
            }
            guard let index = EffectiveMetadata.chooseIndex(candidates), isShared(rows[index]) else { continue }
            var value = Self.source(rows[index])
            switch candidates[index].value.storage {
            case .null: break
            case .int64(let number): value.int = number
            case .double(let number): value.real = number
            case .string(let text): value.text = text
            case .blob: continue
            }
            result.values[DeviceSyncSlot(collection: "metadata", name: field)] = (value, rows[index]["recorded_at"])
        }
    }

    private func addResources(_ type: String, _ owner: String, to result: inout DeviceSyncContents) throws {
        for row in try rows("SELECT l.*, r.ext, r.byte_size FROM resource_link l LEFT JOIN resource r ON r.hash = l.resource_hash WHERE owner_type = ? AND owner_id = ?", [type, owner]) {
            let role: String = row["role"], isLyrics = role.hasPrefix("lyrics."), artwork = type == "playlist" ? "playlist.custom" : "artwork"
            guard isLyrics || role == artwork, isShared(row) else {
                if isLyrics { result.hasOwnLyrics = true } else if role.hasPrefix("artwork") { result.hasOwnArtwork = true }
                continue
            }
            var value = Self.source(row)
            value.hash = row["resource_hash"]
            value.format = row["format"]
            value.ext = row["ext"]
            value.info = Self.fields([("bytes", (row["byte_size"] as Int64?).map { .int($0) })])
            result.values[DeviceSyncSlot(collection: "resource", name: isLyrics ? role : "artwork")] = (value, row["recorded_at"])
        }
    }

    private func addMotion(_ type: String, _ owner: String, to result: inout DeviceSyncContents) throws {
        for row in try rows("""
            SELECT l.*, m.ext, m.width, m.height, m.duration_ms, m.byte_size FROM motion_link l LEFT JOIN motion_artwork m ON m.hash = l.motion_hash
            WHERE owner_type = ? AND owner_id = ? AND coalesce(m.byte_size, 0) <= ?
            """, [type, owner, DeviceSyncFile.sizeLimit]) where isShared(row) {
            var value = Self.source(row)
            value.hash = row["motion_hash"]
            value.ext = row["ext"]
            value.fields = Self.fields([("start", (row["loop_start_ms"] as Int64?).map { .int($0) }), ("length", (row["loop_duration_ms"] as Int64?).map { .int($0) })])
            value.info = Self.fields([("width", (row["width"] as Int64?).map { .int($0) }), ("height", (row["height"] as Int64?).map { .int($0) }),
                                      ("ms", (row["duration_ms"] as Int64?).map { .int($0) }), ("bytes", (row["byte_size"] as Int64?).map { .int($0) })])
            result.values[DeviceSyncSlot(collection: "motion", name: row["variant"])] = (value, row["recorded_at"])
        }
    }

    private func addMatches(_ type: String, _ owner: String, to result: inout DeviceSyncContents) throws {
        let found = type == "track" ? try rows("SELECT provider, value FROM track_external_id WHERE owner_id = ?", [owner])
            : try rows("SELECT provider, value FROM entity_external_id WHERE owner_type = ? AND owner_id = ?", [type, owner])
        for row in found {
            let provider: String = row["provider"]
            guard !provider.isEmpty, !provider.contains("/") else { continue }
            var value = DeviceSyncValue(by: .auto, origin: "network")
            value.text = row["value"]
            result.values[DeviceSyncSlot(collection: "match", name: provider)] = (value, nil)
        }
    }

    private func addListening(_ track: String, to result: inout DeviceSyncContents) throws {
        let elsewhere = try rows("SELECT * FROM track_stats_elsewhere WHERE track_id = ?", [track])
        var others = DeviceSyncCounts()
        for row in elsewhere where row["device"] != counter {
            var counts = DeviceSyncCounts()
            counts.numbers = DeviceSyncCounts.columns.map { row[$0] }
            others.numbers = zip(others.numbers, counts.numbers).map(+)
            result.values[.count(row["device"])] = (Self.value(counts, dates: nil), nil)
        }
        guard let row = try row("SELECT * FROM track_stats WHERE track_id = ?", [track]) else { return }
        var own = DeviceSyncCounts()
        own.numbers = zip(DeviceSyncCounts.columns, others.numbers).map { (row[$0] as Int64) - $1 }
        own.countedFrom = row["counted_from"]
        if !own.isEmpty { result.values[.count(counter)] = (Self.value(own, dates: row), nil) }
        let like: String = row["like_state"]
        if like != LikeState.none.rawValue {
            var value = DeviceSyncValue(by: .user, origin: "user")
            value.text = like
            result.values[.like] = (value, row["like_changed_at"])
        }
    }

    private static func value(_ counts: DeviceSyncCounts, dates: Row?) -> DeviceSyncValue {
        var value = DeviceSyncValue(by: .auto, origin: "played")
        var pairs: [(String, DeviceSyncScalar?)] = zip(DeviceSyncCounts.names, counts.numbers).map { ($0, .int($1)) }
        pairs.append(("from", counts.countedFrom.map { .int($0) }))
        value.fields = fields(pairs)
        if let dates { value.info = fields(zip(DeviceSyncCounts.dateNames, DeviceSyncCounts.dates).map { ($0, (dates[$1] as Int64?).map { .int($0) }) }) }
        return value
    }

    /// Names in a play's record, and its columns.
    static let playTexts = [("title", "title"), ("artist", "artist"), ("album", "album"), ("outcome", "outcome"), ("start", "start_reason"), ("end", "end_reason"),
                            ("mode", "order_mode"), ("placement", "placement"), ("queue", "queue_source"), ("device", "device_id")]
    static let playNumbers = [("at", "played_at"), ("ms", "played_ms"), ("length", "duration_ms"), ("ended", "ended_at"), ("stopped", "end_position_ms"),
                              ("furthest", "furthest_ms"), ("seeked", "seeked"), ("offset", "utc_offset_s")]

    private func addPlay(_ uuid: String, to result: inout DeviceSyncContents) throws {
        guard let row = try row("""
            SELECT e.*, coalesce(e.remote_item_id, ml.remote_item_id) AS song FROM playback_event e LEFT JOIN track t ON t.id = e.track_id
            LEFT JOIN media_location ml ON ml.media_asset_id = t.media_asset_id AND ml.server_id = ? WHERE e.event_uuid = ?
            """, [server, uuid]) else { return }
        var value = DeviceSyncValue(by: .auto, origin: "played")
        var pairs: [(String, DeviceSyncScalar?)] = [("song", (row["song"] as String?).map { .text($0) })]
        pairs += Self.playTexts.map { name, column in (name, (row[column] as String?).map { .text($0) }) }
        pairs += Self.playNumbers.map { name, column in (name, (row[column] as Int64?).map { .int($0) }) }
        value.fields = Self.fields(pairs)
        if value.fields?["device"] == nil { value.fields?["device"] = .text(device) }
        result.values[.play] = (value, row["played_at"])
    }

    /// One recording with another song, or not, by the user's word.
    private func addVersions(_ track: String, to result: inout DeviceSyncContents) throws {
        let found = try rows("""
            SELECT o.track_id AS other, 'same' AS says FROM recording_version v JOIN recording_version o ON o.recording_id = v.recording_id AND o.track_id != v.track_id
            WHERE v.track_id = ?1 AND v.evidence = 'user' AND o.evidence = 'user'
            UNION ALL SELECT other_id, 'apart' FROM recording_separation WHERE track_id = ?1
            UNION ALL SELECT track_id, 'apart' FROM recording_separation WHERE other_id = ?1
            """, [track])
        guard !found.isEmpty else { return }
        let songs = try rows("""
            SELECT t.id, ml.remote_item_id AS key FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
            WHERE ml.server_id = ? AND t.id IN (SELECT value FROM json_each(?))
            """, [server, EffectiveMetadata.jsonArray(found.map { $0["other"] })]).reduce(into: [String: String]()) { $0[$1["id"]] = $1["key"] }
        var value = DeviceSyncValue(by: .user, origin: "user")
        value.fields = Self.fields(found.compactMap { row in songs[row["other"]].map { ($0, .text(row["says"])) } })
        if value.fields != nil { result.values[.versions] = (value, nil) }
        result.known.formUnion(songs.values)
    }

    private func addNumbers(_ album: String, to result: inout DeviceSyncContents) throws {
        var value = DeviceSyncValue(by: .user, origin: "user")
        value.fields = Self.fields(try rows("""
            SELECT ml.remote_item_id AS key, n.number FROM album_track_number n JOIN track t ON t.id = n.track_id
            JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE n.album_id = ? AND ml.server_id = ?
            """, [album, server]).map { ($0["key"], .int($0["number"])) })
        guard let fields = value.fields else { return }
        result.values[.numbers] = (value, nil)
        result.known.formUnion(fields.keys)
    }

    private func addOrder(_ scope: OrderScope, to result: inout DeviceSyncContents) throws {
        if let (key, ascending) = try LibraryStore.savedOrder(db, scope) {
            var value = DeviceSyncValue(by: .user, origin: "user")
            value.fields = ["by": .text(key), "ascending": .int(ascending ? 1 : 0)]
            result.values[.sort] = (value, nil)
        }
        guard let type = Self.itemTypes[scope.type] else { return }
        let positions = try LibraryStore.customPositions(db, scope), keys = try keys(type, positions)
        var value = DeviceSyncValue(by: .user, origin: "user"), seen: Set<String> = []
        value.items = positions.compactMap { keys[$0] }.filter { seen.insert($0).inserted }
        guard !seen.isEmpty else { return }
        result.values[.items] = (value, nil)
        result.known.formUnion(seen)
    }

    /// Puts the songs of `items` in this order; others keep their place.
    func positions(_ scope: OrderScope, _ items: [String]) throws -> [String] {
        guard let type = Self.itemTypes[scope.type] else { return [] }
        let current = try LibraryStore.customPositions(db, scope)
        var ids = try ids(type, items)
        // A file of the same recording may stand for the server's song.
        for (id, key) in try keys(type, current) where ids[key] != nil && !current.contains(ids[key]!) { ids[key] = id }
        return DeviceSyncContents.weave(items.compactMap { ids[$0] }, into: current)
    }

    private func addAnalysis(_ track: String, to result: inout DeviceSyncContents) throws {
        guard let song = try row("SELECT a.id, a.byte_size FROM track t JOIN media_asset a ON a.id = t.media_asset_id WHERE t.id = ?", [track]) else { return }
        let asset: String = song["id"], bytes: Int64 = song["byte_size"]
        result.bytes = bytes
        guard bytes > 0 else { return }
        for row in try rows("SELECT * FROM audio_analysis WHERE media_asset_id = ? AND segment_key = '' AND input_size = ?", [asset, bytes]) {
            guard let data: Data = row["values"] else { continue }
            var value = DeviceSyncValue(by: .auto, origin: "measured")
            value.text = String(decoding: data, as: UTF8.self)
            value.fields = ["version": .int(row["algorithm_version"]), "size": .int(bytes)]
            result.values[DeviceSyncSlot(collection: "analysis", name: row["kind"])] = (value, row["analyzed_at"])
        }
        for row in try rows("SELECT * FROM motion_alignment WHERE media_asset_id = ? AND segment_key = '' AND input_size = ?", [asset, bytes]) {
            var value = DeviceSyncValue(by: .auto, origin: "measured")
            value.fields = ["version": .int(row["algorithm_version"]), "size": .int(bytes)]
            value.info = Self.fields([("offset", (row["offset_ms"] as Int64?).map { .int($0) }), ("matched", .int(row["matched"])),
                                      ("confidence", (row["confidence"] as Double?).map { .real($0) })])
            result.values[DeviceSyncSlot(collection: "analysis", name: DeviceSyncSlot.alignmentPrefix + row["motion_hash"])] = (value, row["analyzed_at"])
        }
    }
}
