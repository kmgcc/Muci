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
                                  startedAt: row["started_at"], comparedAt: row["compared_at"], syncedAt: row["synced_at"])
            }
        }
    }

    /// Adds a service or changes how it is reached. Nothing is exchanged
    /// before `beginDeviceSync`.
    public func saveDeviceSync(_ sync: DeviceSync) async throws {
        try await pool.write { db in
            try Self.keepCounter(db)
            try db.execute(sql: """
                INSERT INTO device_sync (id, kind, server_id, url, device_id, epoch, position, format, started_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET url = excluded.url, device_id = excluded.device_id
                """, arguments: [sync.id, sync.kind, sync.serverID, sync.url.absoluteString, sync.deviceID, sync.epoch, sync.position, sync.format, sync.startedAt])
        }
    }

    public func beginDeviceSync(_ id: String, at time: Int64 = LibraryStore.nowMs()) async throws {
        try await pool.write { db in try db.execute(sql: "UPDATE device_sync SET started_at = ? WHERE id = ? AND started_at IS NULL", arguments: [time, id]) }
    }

    /// A library copied to another Mac: what was counted so far stays the
    /// other Mac's, which tells of it itself.
    private static func keepCounter(_ db: Database) throws {
        let setting = "device.counter", counter = try DeviceSyncLibrary.counter(db)
        let last = try String.fetchOne(db, sql: "SELECT value FROM library_setting WHERE key = ?", arguments: [setting])
        guard last != counter else { return }
        if let last {
            let columns = DeviceSyncCounts.columns
            try db.execute(sql: "DELETE FROM track_stats_elsewhere WHERE device IN (?, ?)", arguments: [last, counter])
            try db.execute(sql: """
                INSERT INTO track_stats_elsewhere (track_id, device, \(columns.joined(separator: ", ")))
                SELECT track_id, ?, \(columns.map { "\($0) - coalesce((SELECT sum(\($0)) FROM track_stats_elsewhere e WHERE e.track_id = s.track_id), 0)" }.joined(separator: ", "))
                FROM track_stats s
                """, arguments: [last])
        }
        try db.execute(sql: "INSERT OR REPLACE INTO library_setting (key, value) VALUES (?, ?)", arguments: [setting, counter])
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
            guard let server = try String.fetchOne(db, sql: "SELECT server_id FROM device_sync WHERE id = ?", arguments: [id]) else { return }
            try db.execute(sql: """
                INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp)
                SELECT DISTINCT ?1, entity_type, entity_id, 1 FROM (\(Self.shareable)) WHERE true
                ON CONFLICT DO UPDATE SET stamp = stamp + 1
                """, arguments: [id, server])
            try db.execute(sql: "UPDATE device_sync SET compared_at = ? WHERE id = ?", arguments: [time, id])
        }
    }

    /// What may have something to share, in `?1`'s service for the server
    /// `?2`. Plays never change: those the service has are left out.
    private static let shareable = """
        SELECT entity_type, entity_id FROM metadata_value WHERE origin != 'embedded'
        UNION SELECT owner_type, owner_id FROM resource_link
        UNION SELECT owner_type, owner_id FROM motion_link
        UNION SELECT 'track', track_id FROM track_stats
        UNION SELECT 'track', owner_id FROM track_external_id
        UNION SELECT owner_type, owner_id FROM entity_external_id
        UNION SELECT 'track', track_id FROM recording_version WHERE evidence = 'user'
        UNION SELECT 'track', track_id FROM recording_separation UNION SELECT 'track', other_id FROM recording_separation
        UNION SELECT 'album', album_id FROM album_track_number
        UNION SELECT 'order', scope_type || ':' || scope_id FROM collection_order
        UNION SELECT 'order', scope_type || ':' || scope_id FROM collection_custom_position
        UNION SELECT 'removed', remote_item_id FROM server_removed_item WHERE server_id = ?2
        UNION SELECT 'track', t.id FROM audio_analysis x JOIN track t ON t.media_asset_id = x.media_asset_id
        UNION SELECT 'track', t.id FROM motion_alignment x JOIN track t ON t.media_asset_id = x.media_asset_id
        UNION SELECT 'play', e.event_uuid FROM playback_event e LEFT JOIN device_sync_record r
          ON r.sync_id = ?1 AND r.entity_type = 'play' AND r.entity_key = e.event_uuid AND r.collection = 'listening' AND r.slot = 'event'
          WHERE e.event_uuid IS NOT NULL AND r.agreed IS NULL
        """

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
            guard let library = try DeviceSyncLibrary(db, id) else { return page }
            let waiting = try Row.fetchAll(db, sql: """
                SELECT DISTINCT entity_type, entity_key FROM device_sync_record WHERE sync_id = ? AND is_waiting = 1 AND (entity_type, entity_key) > (?, ?)
                ORDER BY entity_type, entity_key LIMIT ?
                """, arguments: [id, after?.type ?? "", after?.key ?? "", limit]).map { DeviceSyncEntityKey(type: $0["entity_type"], key: $0["entity_key"]) }
            for entity in waiting {
                guard let owner = try library.entityID(entity) else { continue }
                page.entities.append(entity)
                let records = try library.records(entity), here = try library.contents(entity.type, owner, records: records)
                for record in records where record.isWaiting && here.decide(record, counter: library.counter) == .takeIn {
                    page.values += 1
                    guard let value = record.value, let hash = value.hash else { continue }
                    let isVideo = record.slot.collection == "motion"
                    guard try Bool.fetchOne(db, sql: isVideo ? "SELECT 1 FROM motion_artwork WHERE hash = ?" : "SELECT 1 FROM resource WHERE hash = ?",
                                            arguments: [hash]) != true else { continue }
                    var file = DeviceSyncFile(hash: hash, ext: value.ext ?? "", kind: isVideo ? .video : record.slot.name == "artwork" ? .image : .lyrics)
                    file.width = value.info?["width"]?.int.map(Int.init)
                    file.height = value.info?["height"]?.int.map(Int.init)
                    file.milliseconds = value.info?["ms"]?.int
                    file.bytes = value.info?["bytes"]?.int
                    files.insert(file)
                }
            }
            page.files = files.sorted { $0.hash < $1.hash }
            page.next = waiting.count == limit ? waiting.last : nil
            return page
        }
    }

    /// Once the service's news were read and everything here was compared.
    /// At most this much: what the music server has itself is left out later.
    public func deviceSyncOutlook(_ id: String) throws -> DeviceSyncOutlook {
        var outlook = DeviceSyncOutlook(), files: Set<String> = [], after: DeviceSyncEntityKey?
        repeat {
            try Task.checkCancellation()
            let page = try deviceSyncArrivals(id, after: after)
            outlook.arriving += page.values
            for file in page.files where files.insert(file.hash).inserted { outlook.arrivingBytes += file.bytes ?? 0 }
            after = page.next
        } while after != nil
        files = []
        repeat {
            try Task.checkCancellation()
            let page = try deviceSyncDepartures(id, after: after)
            for change in page.entities.flatMap(\.changes) {
                outlook.leaving += 1
                if let hash = change.value?.hash, files.insert(hash).inserted { outlook.leavingBytes += change.value?.info?["bytes"]?.int ?? 0 }
            }
            after = page.next
        } while after != nil
        return outlook
    }

    /// Some of the songs that have lyrics found online: their server may have
    /// its own by now.
    public func songsWithFoundLyrics(server: String, limit: Int) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT t.id FROM resource_link l JOIN track t ON t.id = l.owner_id JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE l.owner_type = 'track' AND l.role LIKE 'lyrics.%' AND l.selected_by = 'auto' AND l.origin = 'network' AND ml.server_id = ?1 AND l.provider != ?1
                ORDER BY random() LIMIT ?2
                """, arguments: [server, limit])
        }
    }

    /// Brings the service's news into the library where the library has
    /// nothing newer. Values whose file or songs are not here keep waiting.
    /// `lyrics`: texts that were fetched, by hash.
    @discardableResult
    public func takeInDeviceSync(_ id: String, _ entities: [DeviceSyncEntityKey], lyrics: [String: String] = [:]) async throws -> LibraryChangeBatch? {
        try await perform { db, context in
            guard let library = try DeviceSyncLibrary(db, id) else { return }
            context.keepsRecords = true
            var taking = DeviceSyncTaking(lyrics: lyrics)
            for entity in entities {
                guard let owner = try library.entityID(entity) else { continue }
                // A video comes before where it starts.
                let records = try library.records(entity).sorted { $0.slot.collection != "analysis" && $1.slot.collection == "analysis" }
                let here = try library.contents(entity.type, owner, records: records)
                var values: [DeviceSyncStored] = [], differs = false
                for record in records where record.isWaiting {
                    switch here.decide(record, counter: library.counter) {
                    case .wait: continue
                    case .agree: try self.agreed(library, entity.type, owner, record)
                    case .keep: differs = true
                    case .takeIn:
                        if record.slot.collection == "metadata" {
                            values.append(record)
                        } else if try !self.takeIn(library, entity.type, owner, record, here, &taking, context: &context) {
                            continue
                        }
                        // What it became may be more than either side had.
                        if record.slot.counter == library.counter { differs = true }
                    }
                    try Self.agree(db, id, entity, record, isWaiting: !here.isComplete(record.slot, record.value))
                }
                if !values.isEmpty { try self.takeInValues(db, entity.type, owner, values, context: &context) }
                if differs { try Self.noteChange(db, id, type: entity.type, id: owner) }
            }
            try self.finish(db, taking, context: &context)
        }
    }

    private static func agree(_ db: Database, _ id: String, _ entity: DeviceSyncEntityKey, _ record: DeviceSyncStored, isWaiting: Bool) throws {
        // A play says all it ever will; its text need not be kept twice more.
        let value = entity.type == "play" && record.value != nil ? heard : record.value?.json
        try db.cachedStatement(sql: """
            UPDATE device_sync_record SET value = ?1, agreed = ?1, is_waiting = ?2
            WHERE sync_id = ?3 AND entity_type = ?4 AND entity_key = ?5 AND collection = ?6 AND slot = ?7
            """).execute(arguments: [value, isWaiting, id, entity.type, entity.key, record.slot.collection, record.slot.name])
    }

    private static let heard = DeviceSyncValue(by: .auto, origin: "played").json

    // MARK: To the service

    /// What differs here from what was agreed on.
    public func deviceSyncDepartures(_ id: String, after: DeviceSyncEntityKey? = nil, limit: Int = 200) throws -> DeviceSyncDepartures {
        try pool.read { db in
            var page = DeviceSyncDepartures()
            guard let library = try DeviceSyncLibrary(db, id) else { return page }
            let rows = try Row.fetchAll(db, sql: """
                SELECT entity_type, entity_id, stamp FROM device_sync_change WHERE sync_id = ? AND (entity_type, entity_id) > (?, ?)
                ORDER BY entity_type, entity_id LIMIT ?
                """, arguments: [id, after?.type ?? "", after?.key ?? "", limit])
            let now = Self.nowMs()
            for row in rows {
                let type: String = row["entity_type"], owner: String = row["entity_id"]
                var departure = DeviceSyncDeparture(type: type, id: owner, stamp: row["stamp"], changes: [])
                if let (entity, artwork) = try library.entityKey(type: type, id: owner) {
                    let records = try library.records(entity), here = try library.contents(type, owner, records: records)
                    let known = Dictionary(uniqueKeysWithValues: records.map { ($0.slot, $0) })
                    for slot in Set(known.keys).union(here.values.keys).sorted(by: { ($0.collection, $0.name) < ($1.collection, $1.name) }) {
                        let record = known[slot], local = here.values[slot]
                        // The service's news comes first. What waits only for
                        // songs was taken in already.
                        if let record, record.isWaiting, !(record.value == record.agreed && slot.namesOthers) { continue }
                        if here.says(slot, record?.agreed) { continue }
                        // Each device tells of its own counts, unless it is gone for good.
                        if let counter = slot.counter, counter != library.counter, record?.value != nil || local == nil { continue }
                        let key = DeviceSyncKey(slot.collection, entity, slot.name), value = here.outgoing(slot, after: record?.value)
                        if let value, let known = record?.value, slot.namesOthers, value.says(known) { continue }
                        guard key.key.utf8.count <= DeviceSyncKey.keyLimit, value?.json.utf8.count ?? 0 <= DeviceSyncValue.sizeLimit else { continue }
                        var change = DeviceSyncChange(key: key, value: value, modifiedAt: local.map { max($0.recordedAt ?? here.changedAt ?? 1, 1) } ?? here.changedAt ?? now,
                                                      base: record?.seq ?? 0)
                        change.isOpen = !here.isComplete(slot, value)
                        if type == "track", value?.by == .auto, record?.value == nil, slot.collection == "resource" {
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
            guard let library = try DeviceSyncLibrary(db, id) else { return }
            for (entity, outcomes) in settled {
                let isHere = try library.entityKey(type: entity.type, id: entity.id)?.key == entity.changes.first?.key.entity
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
                        var seq = change.base, stored = change.value?.json
                        if key.entity.type == "play", stored != nil { stored = Self.heard }
                        let agreed = stored
                        if case .stored(let given) = outcome { seq = given } else { stored = nil }
                        // It left the library on the way: as if it had just arrived.
                        try db.execute(sql: """
                            INSERT OR REPLACE INTO device_sync_record (sync_id, entity_type, entity_key, collection, slot, seq, value, modified_at, agreed, is_waiting)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """, arguments: place + [seq, stored, change.modifiedAt, isHere ? agreed : nil, stored != nil && (!isHere || change.isOpen)])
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
    public func deviceSyncFile(_ hash: String) throws -> DeviceSyncContent? {
        let found = try pool.read { db -> DeviceSyncContent? in
            if let row = try Row.fetchOne(db, sql: "SELECT r.storage, r.ext, d.data FROM resource r LEFT JOIN resource_data d USING (hash) WHERE r.hash = ?", arguments: [hash]) {
                return (row["storage"] as String) == "file" ? .file(self.artwork.url(hash: hash, ext: row["ext"])) : (row["data"] as Data?).map { .data($0) }
            }
            return try String.fetchOne(db, sql: "SELECT ext FROM motion_artwork WHERE hash = ?", arguments: [hash]).map { .file(self.motion.url(hash: hash, ext: $0)) }
        }
        if case .file(let url)? = found, !FileManager.default.fileExists(atPath: url.path) { return nil }
        return found
    }

    /// Keeps a file that arrived. Returns whether it is what was asked for.
    public func keepDeviceSyncFile(_ file: DeviceSyncFile, at url: URL) throws -> Bool {
        // Copied under its name, so that the ending it is kept under is right.
        let hash: String
        switch file.kind {
        case .image: hash = try storeArtwork(data: Data(contentsOf: url), ext: file.ext)
        case .video:
            let named = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension(file.ext)
            try FileManager.default.moveItem(at: url, to: named)
            defer { try? FileManager.default.removeItem(at: named) }
            hash = try storeMotionFile(at: named, width: file.width, height: file.height, durationMs: file.milliseconds)
        case .lyrics: return false
        }
        return hash == file.hash
    }

    /// What files are named by.
    public static func contentHash(_ data: Data) -> String { HashFileArea.sha256(data) }

    static func noteChange(_ db: Database, _ id: String, type: String, id owner: String) throws {
        try db.execute(sql: """
            INSERT INTO device_sync_change (sync_id, entity_type, entity_id, stamp) VALUES (?, ?, ?, 1) ON CONFLICT DO UPDATE SET stamp = stamp + 1
            """, arguments: [id, type, owner])
    }
}
