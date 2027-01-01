import Foundation
import GRDB

/// The library's side of a device sync. Triggers note which songs, artists
/// and albums were touched; what they hold is compared with what both sides
/// last agreed on, so no command has to know of the sync.
///
/// Each record has three versions: the service's, the library's, and the one
/// agreed on. If only one side moved away from that, it wins.
extension LibraryStore {
    // MARK: Services

    public func deviceSyncs() throws -> [DeviceSync] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM device_sync ORDER BY id").compactMap { row in
                guard let url = URL(string: row["url"]) else { return nil }
                return DeviceSync(id: row["id"], kind: row["kind"], serverID: row["server_id"], url: url, deviceID: row["device_id"],
                                  epoch: row["epoch"], position: row["position"], format: row["format"],
                                  comparedAt: row["compared_at"], syncedAt: row["synced_at"])
            }
        }
    }

    /// Adds a service or changes how it is reached.
    public func saveDeviceSync(_ sync: DeviceSync) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO device_sync (id, kind, server_id, url, device_id, epoch, position, format) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET url = excluded.url, device_id = excluded.device_id
                """, arguments: [sync.id, sync.kind, sync.serverID, sync.url.absoluteString, sync.deviceID, sync.epoch, sync.position, sync.format])
        }
    }

    /// Everything that came from it stays in the library.
    public func removeDeviceSync(_ id: String) async throws {
        try await pool.write { db in try db.execute(sql: "DELETE FROM device_sync WHERE id = ?", arguments: [id]) }
    }

    public func noteDeviceSynced(_ id: String, at time: Int64 = LibraryStore.nowMs()) async throws {
        try await pool.write { db in try db.execute(sql: "UPDATE device_sync SET synced_at = ? WHERE id = ?", arguments: [time, id]) }
    }

    /// Has everything compared that may differ. Notes are only taken while
    /// a service is there, and an artist may gain a first song of the server.
    public func compareAllForDeviceSync(_ id: String, at time: Int64 = LibraryStore.nowMs()) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp)
                SELECT DISTINCT ?1, entity_type, entity_id, 1 FROM (
                  SELECT entity_type, entity_id FROM metadata_value WHERE origin != 'embedded'
                  UNION SELECT owner_type, owner_id FROM resource_link WHERE owner_type != 'playlist') WHERE true
                ON CONFLICT DO UPDATE SET stamp = stamp + 1
                """, arguments: [id])
            try db.execute(sql: "UPDATE device_sync SET compared_at = ? WHERE id = ?", arguments: [time, id])
        }
    }

    public func hasDeviceSyncChanges(_ id: String) throws -> Bool {
        try pool.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM device_sync_change WHERE sync_id = ?)", arguments: [id]) ?? false }
    }

    // MARK: From the service

    /// Keeps a page of records and the position after it. Songs they belong
    /// to may come later.
    public func receiveDeviceSync(_ id: String, _ records: [DeviceSyncRecord], position: Int64?) async throws {
        try await pool.write { db in
            try Self.receive(db, id, records)
            if let position { try db.execute(sql: "UPDATE device_sync SET position = ? WHERE id = ?", arguments: [position, id]) }
        }
    }

    private static func receive(_ db: Database, _ id: String, _ records: [DeviceSyncRecord]) throws {
        let statement = try db.cachedStatement(sql: """
            INSERT INTO device_sync_record (sync_id, entity_type, entity_key, collection, slot, seq, value, modified_at, is_waiting)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)
            ON CONFLICT DO UPDATE SET seq = excluded.seq, value = excluded.value, modified_at = excluded.modified_at, is_waiting = 1
            WHERE excluded.seq != seq
            """)
        for record in records {
            try statement.execute(arguments: [id, record.key.entity.type, record.key.entity.key, record.key.collection, record.key.slot,
                                              record.seq, record.value?.json, record.modifiedAt])
        }
    }

    /// The service was restored or is another: its versions say nothing
    /// about those known here, and everything is compared anew.
    public func forgetDeviceSyncRecords(_ id: String) async throws {
        try await pool.write { db in try db.execute(sql: "DELETE FROM device_sync_record WHERE sync_id = ?", arguments: [id]) }
    }

    /// Everything the service has was read. `keys` lists it. What it lacks
    /// was deleted there.
    public func completeDeviceSyncReading(_ id: String, keys: Set<DeviceSyncKey>, epoch: String, position: Int64) async throws {
        try await pool.write { db in
            for row in try Row.fetchAll(db, sql: "SELECT entity_type, entity_key, collection, slot FROM device_sync_record WHERE sync_id = ? AND seq > 0", arguments: [id]) {
                let type: String = row["entity_type"], key: String = row["entity_key"], collection: String = row["collection"], slot: String = row["slot"]
                guard !keys.contains(DeviceSyncKey(collection, DeviceSyncEntityKey(type: type, key: key), slot)) else { continue }
                // No version is left there to follow on.
                try db.execute(sql: """
                    UPDATE device_sync_record SET seq = 0, value = NULL, is_waiting = 1
                    WHERE sync_id = ? AND entity_type = ? AND entity_key = ? AND collection = ? AND slot = ?
                    """, arguments: [id, type, key, collection, slot])
            }
            try db.execute(sql: "UPDATE device_sync SET epoch = ?, position = ?, format = ?, compared_at = NULL WHERE id = ?",
                           arguments: [epoch, position, DeviceSync.format, id])
        }
    }

    /// News for what the library has, and the files needed to take it in.
    public func deviceSyncArrivals(_ id: String, after: DeviceSyncEntityKey? = nil, limit: Int = 200) throws -> DeviceSyncArrivals {
        try pool.read { db in
            var page = DeviceSyncArrivals(), files: Set<DeviceSyncFile> = []
            guard let server = try Self.server(db, of: id) else { return page }
            let waiting = try Row.fetchAll(db, sql: """
                SELECT DISTINCT entity_type, entity_key FROM device_sync_record WHERE sync_id = ? AND is_waiting = 1 AND (entity_type, entity_key) > (?, ?)
                ORDER BY entity_type, entity_key LIMIT ?
                """, arguments: [id, after?.type ?? "", after?.key ?? "", limit]).map { DeviceSyncEntityKey(type: $0["entity_type"], key: $0["entity_key"]) }
            let own = try Self.ownServers(db)
            for entity in waiting {
                guard let owner = try Self.entityID(db, entity, server: server) else { continue }
                page.entities.append(entity)
                let here = try Self.contents(db, type: entity.type, id: owner, servers: own)
                for record in try Self.records(db, id, entity) where record.isWaiting && Self.decide(record, here) == .takeIn {
                    guard let value = record.value, let hash = value.hash,
                          try Bool.fetchOne(db, sql: "SELECT 1 FROM resource WHERE hash = ?", arguments: [hash]) != true else { continue }
                    files.insert(DeviceSyncFile(hash: hash, ext: value.ext ?? "", isLyrics: record.slot.name != "artwork"))
                }
            }
            page.files = files.sorted { $0.hash < $1.hash }
            page.next = waiting.count == limit ? waiting.last : nil
            return page
        }
    }

    /// Brings the service's news into the library where the library has
    /// nothing newer. Values whose file is not here keep waiting. `lyrics`:
    /// texts that were fetched, by hash.
    @discardableResult
    public func takeInDeviceSync(_ id: String, _ entities: [DeviceSyncEntityKey], lyrics: [String: String] = [:]) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard let server = try Self.server(db, of: id) else { return }
            context.keepsRecords = true
            let own = try Self.ownServers(db)
            for entity in entities {
                guard let owner = try Self.entityID(db, entity, server: server) else { continue }
                let here = try Self.contents(db, type: entity.type, id: owner, servers: own)
                var values: [(Slot, Record)] = [], differs = false
                for record in try Self.records(db, id, entity) where record.isWaiting {
                    switch Self.decide(record, here) {
                    case .agree: break
                    case .keep: differs = true
                    case .takeIn:
                        if record.slot.collection == "metadata" {
                            values.append((record.slot, record))
                        } else if try !self.takeInResource(db, entity.type, owner, record, lyrics: lyrics, context: &context) {
                            continue
                        }
                    }
                    try db.execute(sql: """
                        UPDATE device_sync_record SET agreed = value, is_waiting = 0
                        WHERE sync_id = ? AND entity_type = ? AND entity_key = ? AND collection = ? AND slot = ?
                        """, arguments: [id, entity.type, entity.key, record.slot.collection, record.slot.name])
                }
                if !values.isEmpty { try self.takeInValues(db, entity.type, owner, values.map(\.1), context: &context) }
                if differs { try Self.noteChange(db, id, type: entity.type, id: owner) }
            }
        }
    }

    // MARK: To the service

    /// What differs here from what was agreed on.
    public func deviceSyncDepartures(_ id: String, after: DeviceSyncEntityKey? = nil, limit: Int = 200) throws -> DeviceSyncDepartures {
        try pool.read { db in
            var page = DeviceSyncDepartures()
            guard let server = try Self.server(db, of: id) else { return page }
            let rows = try Row.fetchAll(db, sql: """
                SELECT entity_type, entity_id, stamp FROM device_sync_change WHERE sync_id = ? AND (entity_type, entity_id) > (?, ?)
                ORDER BY entity_type, entity_id LIMIT ?
                """, arguments: [id, after?.type ?? "", after?.key ?? "", limit])
            let own = try Self.ownServers(db), now = Self.nowMs()
            for row in rows {
                let type: String = row["entity_type"], owner: String = row["entity_id"]
                var departure = DeviceSyncDeparture(type: type, id: owner, stamp: row["stamp"], changes: [])
                if let (entity, artwork) = try Self.entityKey(db, type: type, id: owner, server: server) {
                    let here = try Self.contents(db, type: type, id: owner, servers: own)
                    let records = Dictionary(uniqueKeysWithValues: try Self.records(db, id, entity).map { ($0.slot, $0) })
                    for slot in Set(records.keys).union(here.values.keys).sorted(by: { ($0.collection, $0.name) < ($1.collection, $1.name) }) {
                        let record = records[slot], value = here.values[slot]
                        // The service's news comes first.
                        if record?.isWaiting == true || Self.same(value?.value, record?.agreed) { continue }
                        let key = DeviceSyncKey(slot.collection, entity, slot.name)
                        guard key.key.utf8.count <= DeviceSyncKey.keyLimit, value?.value.json.utf8.count ?? 0 <= DeviceSyncValue.sizeLimit else { continue }
                        var change = DeviceSyncChange(key: key, value: value?.value, modifiedAt: value.map { max($0.recordedAt ?? 1, 1) } ?? now, base: record?.seq ?? 0)
                        if type == "track", value?.value.by == .auto, record?.value == nil, slot.collection == "resource" {
                            change.question = slot.name == "artwork" ? artwork.map { .artwork(id: $0) } : .lyrics(item: entity.key)
                        }
                        departure.changes.append(change)
                    }
                }
                page.entities.append(departure)
            }
            page.next = rows.count == limit ? rows.last.map { DeviceSyncEntityKey(type: $0["entity_type"], key: $0["entity_id"]) } : nil
            return page
        }
    }

    /// Keeps what became of the changes of `entity`. One without an outcome
    /// is sent another time, and so is what changed in the meantime.
    public func settleDeviceSync(_ id: String, _ settled: [(entity: DeviceSyncDeparture, outcomes: [DeviceSyncOutcome?])]) async throws {
        try await pool.write { db in
            guard let server = try Self.server(db, of: id) else { return }
            for (entity, outcomes) in settled {
                let isHere = try Self.entityKey(db, type: entity.type, id: entity.id, server: server)?.key == entity.changes.first?.key.entity
                var isDone = true
                for (change, outcome) in zip(entity.changes, outcomes) {
                    let key = change.key, place: StatementArguments = [id, key.entity.type, key.entity.key, key.collection, key.slot]
                    switch outcome {
                    case nil: isDone = false
                    case .conflict(let current?):
                        // Settled when it is taken in.
                        try Self.receive(db, id, [current])
                    case .conflict(nil):
                        isDone = false
                        try db.execute(sql: "DELETE FROM device_sync_record WHERE sync_id = ? AND entity_type = ? AND entity_key = ? AND collection = ? AND slot = ?", arguments: place)
                    case .stored, .unneeded:
                        var seq = change.base, stored = change.value
                        if case .stored(let given) = outcome { seq = given } else { stored = nil }
                        // It left the library on the way: as if it had just arrived.
                        try db.execute(sql: """
                            INSERT OR REPLACE INTO device_sync_record (sync_id, entity_type, entity_key, collection, slot, seq, value, modified_at, agreed, is_waiting)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """, arguments: place + [seq, stored?.json, change.modifiedAt, isHere ? change.value?.json : nil, !isHere && stored != nil])
                    }
                }
                if isDone {
                    try db.execute(sql: "DELETE FROM device_sync_change WHERE sync_id = ? AND entity_type = ? AND entity_id = ? AND stamp = ?",
                                   arguments: [id, entity.type, entity.id, entity.stamp])
                }
            }
        }
    }

    /// The content of a file a change refers to.
    public func deviceSyncFile(_ hash: String) throws -> Data? {
        let found = try pool.read { db -> (Data?, String?) in
            guard let row = try Row.fetchOne(db, sql: "SELECT r.storage, r.ext, d.data FROM resource r LEFT JOIN resource_data d USING (hash) WHERE r.hash = ?",
                                             arguments: [hash]) else { return (nil, nil) }
            return (row["data"], row["storage"] == "file" ? row["ext"] : nil)
        }
        guard let ext = found.1 else { return found.0 }
        return try? Data(contentsOf: artwork.url(hash: hash, ext: ext))
    }

    /// What files are named by.
    public static func contentHash(_ data: Data) -> String { HashFileArea.sha256(data) }

    // MARK: Comparing

    fileprivate struct Slot: Hashable {
        var collection: String
        var name: String
    }

    fileprivate struct Contents {
        var values: [Slot: (value: DeviceSyncValue, recordedAt: Int64?)] = [:]
        /// Found with the server or the file: nothing found online replaces it.
        var hasOwnLyrics = false
        var hasOwnArtwork = false

        func hasOwn(_ slot: Slot) -> Bool {
            slot.collection == "resource" && (slot.name == "artwork" ? hasOwnArtwork : hasOwnLyrics)
        }
    }

    fileprivate struct Record {
        var slot: Slot
        var seq: Int64
        var value: DeviceSyncValue?
        var modifiedAt: Int64
        var agreed: DeviceSyncValue?
        var isWaiting: Bool
    }

    fileprivate enum Decision { case agree, takeIn, keep }

    private static func same(_ a: DeviceSyncValue?, _ b: DeviceSyncValue?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.says(b)
    }

    private static func decide(_ record: Record, _ here: Contents) -> Decision {
        let local = here.values[record.slot]
        if same(local?.value, record.value) { return .agree }
        if record.value?.by == .auto, here.hasOwn(record.slot) { return .keep }
        if same(local?.value, record.agreed) { return .takeIn }
        // Both changed: an edit before a removal, the user's choice before
        // anything found, then the later one.
        guard let local else { return .takeIn }
        guard let value = record.value else { return .keep }
        if local.value.by != value.by { return local.value.by == .user ? .keep : .takeIn }
        return (local.recordedAt ?? 0) > record.modifiedAt ? .keep : .takeIn
    }

    private static func records(_ db: Database, _ id: String, _ entity: DeviceSyncEntityKey) throws -> [Record] {
        try Row.fetchAll(db, sql: "SELECT * FROM device_sync_record WHERE sync_id = ? AND entity_type = ? AND entity_key = ?",
                         arguments: [id, entity.type, entity.key]).map {
            Record(slot: Slot(collection: $0["collection"], name: $0["slot"]), seq: $0["seq"], value: DeviceSyncValue(json: $0["value"]),
                   modifiedAt: $0["modified_at"], agreed: DeviceSyncValue(json: $0["agreed"]), isWaiting: $0["is_waiting"])
        }
    }

    /// What is worth sharing: the user's choices, and what was found online
    /// where neither the server nor the file has it. Other devices read the
    /// rest from the server themselves.
    private static func contents(_ db: Database, type: String, id: String, servers: Set<String>) throws -> Contents {
        var result = Contents()
        func isShared(_ row: Row) -> Bool {
            row["selected_by"] == "user" || row["origin"] == "network" && !servers.contains(row["provider"])
        }
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM metadata_value WHERE entity_type = ? AND entity_id = ?", arguments: [type, id])
        for (field, rows) in Dictionary(grouping: rows, by: { $0["field"] as String }) {
            let candidates = rows.map {
                EffectiveMetadata.Candidate(value: $0["value"], origin: $0["origin"], selectedBy: $0["selected_by"], confidence: $0["confidence"], recordedAt: $0["recorded_at"])
            }
            guard let index = EffectiveMetadata.chooseIndex(candidates), isShared(rows[index]) else { continue }
            var value = source(rows[index])
            switch candidates[index].value.storage {
            case .null: break
            case .int64(let number): value.int = number
            case .double(let number): value.real = number
            case .string(let text): value.text = text
            case .blob: continue
            }
            result.values[Slot(collection: "metadata", name: field)] = (value, rows[index]["recorded_at"])
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT l.*, r.ext FROM resource_link l LEFT JOIN resource r ON r.hash = l.resource_hash WHERE owner_type = ? AND owner_id = ?
            """, arguments: [type, id]) {
            let role: String = row["role"], isLyrics = role.hasPrefix("lyrics.")
            guard isLyrics || role == "artwork", isShared(row) else {
                if isLyrics { result.hasOwnLyrics = true } else if role.hasPrefix("artwork") { result.hasOwnArtwork = true }
                continue
            }
            var value = source(row)
            value.hash = row["resource_hash"]
            value.format = row["format"]
            value.ext = row["ext"]
            result.values[Slot(collection: "resource", name: role)] = (value, row["recorded_at"])
        }
        result.values = result.values.filter { $0.value.value.by == .user || !result.hasOwn($0.key) }
        return result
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

    // MARK: Who is who

    private static func server(_ db: Database, of id: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT server_id FROM device_sync WHERE id = ?", arguments: [id])
    }

    /// Values by a server's ID came from it, and it has them.
    private static func ownServers(_ db: Database) throws -> Set<String> { Set(try String.fetchAll(db, sql: "SELECT id FROM server")) }

    private static func entityID(_ db: Database, _ entity: DeviceSyncEntityKey, server: String) throws -> String? {
        switch entity.type {
        case "track":
            return try String.fetchOne(db, sql: """
                SELECT t.id FROM media_location ml JOIN track t ON t.media_asset_id = ml.media_asset_id WHERE ml.server_id = ? AND ml.remote_item_id = ?
                """, arguments: [server, entity.key])
        case "artist":
            let parts = entity.key.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return try String.fetchOne(db, sql: "SELECT id FROM artist WHERE canonical_name = ? AND disambiguation = ?",
                                       arguments: [parts[0], parts.count > 1 ? parts[1] : ""])
        default:
            return try String.fetchOne(db, sql: "SELECT id FROM album WHERE canonical_key = ?", arguments: [entity.key])
        }
    }

    /// `nil`: gone, or nothing of this server. Also the server's cover ID of a song.
    private static func entityKey(_ db: Database, type: String, id: String, server: String) throws -> (key: DeviceSyncEntityKey, artwork: String?)? {
        let row: Row? = switch type {
        case "track":
            try Row.fetchOne(db, sql: """
                SELECT ml.remote_item_id AS key, ml.remote_artwork_id AS artwork FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE t.id = ? AND ml.server_id = ?
                """, arguments: [id, server])
        case "artist":
            try Row.fetchOne(db, sql: """
                SELECT canonical_name || CASE disambiguation WHEN '' THEN '' ELSE char(31) || disambiguation END AS key, NULL AS artwork FROM artist a
                WHERE id = ? AND EXISTS (SELECT 1 FROM track_artist ta JOIN track t ON t.id = ta.track_id
                  JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ta.artist_id = a.id AND ml.server_id = ?)
                """, arguments: [id, server])
        case "album":
            try Row.fetchOne(db, sql: """
                SELECT canonical_key AS key, NULL AS artwork FROM album a
                WHERE id = ? AND EXISTS (SELECT 1 FROM track t JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                  WHERE t.album_id = a.id AND ml.server_id = ?)
                """, arguments: [id, server])
        default: nil
        }
        guard let row, !(row["key"] as String).isEmpty else { return nil }
        return (DeviceSyncEntityKey(type: type, key: row["key"]), row["artwork"])
    }

    private static func noteChange(_ db: Database, _ id: String, type: String, id owner: String) throws {
        try db.execute(sql: """
            INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) VALUES (?, ?, ?, 1) ON CONFLICT DO UPDATE SET stamp = stamp + 1
            """, arguments: [id, type, owner])
    }

    // MARK: Taking in

    private static func valueSource(_ record: Record) -> ValueSource? {
        guard let value = record.value else { return nil }
        let isUser = value.by == .user
        // A choice kept from an earlier library is still the user's.
        let origin = ValueSource.Origin(rawValue: value.origin) ?? (isUser ? .user : .network)
        let source = ValueSource(origin: origin, userSelected: isUser, provider: value.provider ?? "", providerItemID: value.item, sourceURL: value.url,
                                 confidence: value.confidence, matchKind: value.match, recordedAt: record.modifiedAt)
        guard (try? source.validate()) != nil else {
            return isUser ? .user(at: record.modifiedAt) : .network(provider: value.provider ?? "", at: record.modifiedAt)
        }
        return source
    }

    private func takeInValues(_ db: Database, _ type: String, _ id: String, _ records: [Record], context: inout CommandContext) throws {
        let creditsField = "artistCredits"
        var touched: Set<String> = [], credits: String?
        for record in records {
            let field = record.slot.name
            let isCredits = type == "track" && field == creditsField
            touched.insert(field)
            if isCredits {
                credits = record.value?.text
                continue
            }
            // What was found here goes with what the other side removed.
            if record.value?.by != .user {
                try db.execute(sql: """
                    DELETE FROM metadata_value WHERE entity_type = ?1 AND entity_id = ?2 AND field = ?3
                      AND (selected_by = 'user' OR ?4 AND origin = 'network' AND provider NOT IN (SELECT id FROM server))
                    """, arguments: [type, id, field, record.value == nil])
            }
            guard let value = record.value, let source = Self.valueSource(record) else { continue }
            let stored: FieldValue? = value.text.map { .text($0) } ?? value.int.map { .integer($0) } ?? value.real.map { .real($0) }
            _ = try putMetadata(db, type: type, id: id, field: field, value: stored, source: source)
        }
        switch type {
        case "track":
            context.trackUpdated(id, [.sources])
            try applyTrackFields(db, ids: [id], touched: touched, context: &context)
            guard !touched.isDisjoint(with: ["artist", creditsField]) else { return }
            // The artist string rebuilt who made the song; the user's own list goes before it.
            let old = try String.fetchOne(db, sql: """
                DELETE FROM metadata_value WHERE entity_type = 'track' AND entity_id = ? AND field = ? AND selected_by = 'user' RETURNING value
                """, arguments: [id, creditsField])
            if let text = touched.contains(creditsField) ? credits : old, let list = try? JSONDecoder().decode([CreditInput].self, from: Data(text.utf8)) {
                try putCredits(db, trackID: id, credits: list, context: &context)
            } else if old != nil {
                let artist = try String.fetchOne(db, sql: "SELECT artist_display FROM track WHERE id = ?", arguments: [id]) ?? ""
                if try rebuildTrackArtists(db, trackID: id, artist: artist, context: &context) { context.trackUpdated(id, [.membership]) }
            }
        case "album":
            try applyAlbumFields(db, ids: [id], context: &context)
        default:
            try db.execute(sql: "UPDATE artist SET updated_seq = ? WHERE id = ?", arguments: [context.seq, id])
            context.batch.artists.insert(id)
        }
    }

    /// Returns whether it could be taken in: its file may not be here.
    private func takeInResource(_ db: Database, _ type: String, _ id: String, _ record: Record, lyrics: [String: String], context: inout CommandContext) throws -> Bool {
        let owner: ResourceOwner = type == "track" ? .track(id) : type == "album" ? .album(id) : .artist(id)
        let format = LyricsFormat(rawValue: String(record.slot.name.dropFirst("lyrics.".count)))
        let isArtwork = record.slot.name == "artwork"
        // A kind this version does not know.
        guard isArtwork || format != nil && type == "track" else { return true }
        var text: String?
        if let hash = record.value?.hash {
            if isArtwork {
                guard try Bool.fetchOne(db, sql: "SELECT 1 FROM resource WHERE hash = ? AND kind = 'image'", arguments: [hash]) == true else { return false }
            } else {
                text = try lyrics[hash] ?? Data.fetchOne(db, sql: "SELECT data FROM resource_data WHERE hash = ?", arguments: [hash]).map { String(decoding: $0, as: UTF8.self) }
                guard text != nil else { return false }
            }
        }
        // The choice here gives way; a cover read from the file comes back.
        if record.value?.by != .user {
            let old = try String.fetchAll(db, sql: """
                DELETE FROM resource_link WHERE owner_type = ? AND owner_id = ? AND role = ? AND (? OR selected_by = 'user') RETURNING coalesce(resource_hash, '')
                """, arguments: [type, id, record.slot.name, record.value == nil])
            if !old.isEmpty, isArtwork {
                try db.execute(sql: "UPDATE resource_link SET role = 'artwork' WHERE owner_type = ? AND owner_id = ? AND role = 'artwork.embedded'", arguments: [type, id])
            }
            for hash in old where !hash.isEmpty { try Self.releaseResource(db, hash, now: context.now) }
        }
        if let value = record.value, let source = Self.valueSource(record) {
            if let format {
                try putLyrics(db, id, format: format, text: text, source: source, context: &context)
            } else {
                try putArtwork(db, owner, hash: value.hash, source: source, context: &context)
            }
        }
        try ownerChanged(db, owner, context: &context)
        if !isArtwork { try context.searchTextChanged(db, tracks: [id]) }
        return true
    }
}
