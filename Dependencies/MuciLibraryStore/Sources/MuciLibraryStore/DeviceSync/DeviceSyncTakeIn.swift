import Foundation
import GRDB

/// What one page of news needs, and what is done once all of it is in.
struct DeviceSyncTaking {
    /// Texts that were fetched, by hash.
    var lyrics: [String: String]
    var joined: [(String, String)] = []
    var separated: [(String, String)] = []
    var scored: Set<String> = []
}

/// Writes what other devices decided or found, as the user's commands here
/// would, but without passing it on to the music server a second time.
extension LibraryStore {
    /// Returns whether it could be taken in: its file or songs may not be here.
    func takeIn(_ library: DeviceSyncLibrary, _ type: String, _ id: String, _ record: DeviceSyncStored, _ here: DeviceSyncContents,
                _ taking: inout DeviceSyncTaking, context: inout CommandContext) throws -> Bool {
        let db = library.db, slot = record.slot
        switch slot.collection {
        case "resource": return try takeInResource(db, type, id, record, lyrics: taking.lyrics, context: &context)
        case "motion": return try takeInMotion(db, type, id, record, context: &context)
        case "match": try takeInMatch(db, type, id, record, context: &context)
        case "analysis": return try takeInAnalysis(db, id, record, here, context: &context)
        case "recording":
            for (key, track) in try library.ids("track", Array((record.value?.fields ?? [:]).keys)) where record.value?.fields?[key] != here.values[slot]?.value.fields?[key] {
                if record.value?.fields?[key] == .text("same") { taking.joined.append((id, track)) } else { taking.separated.append((id, track)) }
            }
        case "removal": try takeInRemoval(library, id, record, context: &context)
        case "listening":
            if let device = slot.counter {
                try takeInCounts(library, id, device, record, here, context: &context)
                taking.scored.insert(id)
            } else if slot == .like {
                try putLike(db, id, LikeState(rawValue: record.value?.text ?? "") ?? .none, at: record.modifiedAt, context: &context)
            } else if slot == .play, let track = try takeInPlay(library, id, record, context: &context) {
                taking.scored.insert(track)
            }
        case "order":
            switch slot {
            case .numbers: try takeInNumbers(library, id, record, here, context: &context)
            case .sort: try takeInSort(db, id, record, context: &context)
            case .items:
                let scope = DeviceSyncLibrary.scope(id)
                try putCustomOrder(db, scope, items: record.value == nil ? [] : library.positions(scope, record.value?.items ?? []), context: &context)
            default: break
            }
        // A kind this version does not know.
        default: break
        }
        return true
    }

    /// Both say the same. Of a like, when it was decided is taken over.
    func agreed(_ library: DeviceSyncLibrary, _ type: String, _ id: String, _ record: DeviceSyncStored) throws {
        guard record.slot == .like, let state = record.value?.text else { return }
        try library.db.execute(sql: "UPDATE track_stats SET like_changed_at = ? WHERE track_id = ? AND like_state = ?", arguments: [record.modifiedAt, id, state])
    }

    func finish(_ db: Database, _ taking: DeviceSyncTaking, context: inout CommandContext) throws {
        try separate(db, taking.separated, context: &context)
        for (song, other) in taking.joined {
            _ = try link(db, [song, other], evidence: .user, context: &context)
            // Found here before, it is now the user's word.
            try db.execute(sql: """
                UPDATE recording_version SET evidence = 'user' WHERE evidence != 'user' AND recording_id = (SELECT recording_id FROM recording_version WHERE track_id = ?)
                """, arguments: [song])
        }
        if !taking.scored.isEmpty { context.batch.stats.formUnion(try ListeningScore.refresh(db, Array(taking.scored))) }
    }

    // MARK: Listening

    private func takeInCounts(_ library: DeviceSyncLibrary, _ track: String, _ device: String, _ record: DeviceSyncStored, _ here: DeviceSyncContents,
                              context: inout CommandContext) throws {
        let db = library.db, isOwn = device == library.counter, columns = DeviceSyncCounts.columns
        let old = DeviceSyncCounts(here.values[record.slot]?.value)
        var new = DeviceSyncCounts(record.value)
        if isOwn { new = old.joined(new) } else {
            try db.execute(sql: "INSERT OR REPLACE INTO track_stats_elsewhere (track_id, device, \(columns.joined(separator: ", "))) VALUES (?, ?, ?, ?, ?, ?, ?)",
                           arguments: [track, device] + StatementArguments(new.numbers))
        }
        try db.execute(sql: "INSERT OR IGNORE INTO track_stats (track_id) VALUES (?)", arguments: [track])
        let from = new.countedFrom
        try db.execute(sql: """
            UPDATE track_stats SET \(columns.map { "\($0) = \($0) + ?" }.joined(separator: ", ")), counted_from = max(coalesce(counted_from, ?), coalesce(?, counted_from)) WHERE track_id = ?
            """, arguments: StatementArguments(zip(new.numbers, old.numbers).map { $0 - $1 }) + [from, from, track])
        // The latest of all devices, unless it was before a reset.
        for (column, name) in zip(DeviceSyncCounts.dates, DeviceSyncCounts.dateNames) {
            let date = record.value?.info?[name]?.int
            try db.execute(sql: """
                UPDATE track_stats SET \(column) = (SELECT max(d) FROM (SELECT track_stats.\(column) AS d UNION ALL SELECT ?1) WHERE d > coalesce(track_stats.counted_from, 0))
                WHERE track_id = ?2
                """, arguments: [date, track])
        }
        context.batch.stats.insert(track)
    }

    /// Returns the song that was heard, if it is here.
    private func takeInPlay(_ library: DeviceSyncLibrary, _ uuid: String, _ record: DeviceSyncStored, context: inout CommandContext) throws -> String? {
        let db = library.db
        context.batch.history = true
        guard let fields = record.value?.fields, let song = fields["song"]?.text, let time = fields["at"]?.int else {
            return try String.fetchOne(db, sql: "DELETE FROM playback_event WHERE event_uuid = ? RETURNING track_id", arguments: [uuid])
        }
        let track = try library.ids("track", [song])[song]
        let columns = DeviceSyncLibrary.playTexts.map(\.1) + DeviceSyncLibrary.playNumbers.map(\.1)
        let values: [(any DatabaseValueConvertible)?] = DeviceSyncLibrary.playTexts.map { fields[$0.0]?.text } + DeviceSyncLibrary.playNumbers.map { $0.0 == "at" ? time : fields[$0.0]?.int }
        try db.cachedStatement(sql: """
            INSERT INTO playback_event (event_uuid, track_id, server_id, remote_item_id, \(columns.joined(separator: ", ")))
            VALUES (?, ?, ?, ?, \(columns.map { _ in "?" }.joined(separator: ", ")))
            """).execute(arguments: [uuid, track, library.server, song] + StatementArguments(values))
        return track
    }

    // MARK: Order and recordings

    private func takeInSort(_ db: Database, _ id: String, _ record: DeviceSyncStored, context: inout CommandContext) throws {
        let scope = DeviceSyncLibrary.scope(id)
        if let key = record.value?.fields?["by"]?.text {
            try putSortChoice(db, scope, sortKey: key, ascending: record.value?.fields?["ascending"]?.int != 0, context: &context)
        } else {
            try db.execute(sql: "DELETE FROM collection_order WHERE scope_type = ? AND scope_id = ?", arguments: [scope.type, scope.id])
            context.batch.orders.insert(scope.key)
        }
    }

    private func takeInNumbers(_ library: DeviceSyncLibrary, _ album: String, _ record: DeviceSyncStored, _ here: DeviceSyncContents, context: inout CommandContext) throws {
        let db = library.db, fields = record.value?.fields ?? [:]
        let songs = try library.ids("track", Array(here.known))
        for (key, track) in songs {
            if let number = fields[key]?.int {
                try db.execute(sql: "INSERT OR REPLACE INTO album_track_number (album_id, track_id, number) VALUES (?, ?, ?)", arguments: [album, track, number])
            } else {
                try db.execute(sql: "DELETE FROM album_track_number WHERE album_id = ? AND track_id = ?", arguments: [album, track])
            }
        }
        try db.execute(sql: "UPDATE album SET updated_seq = ? WHERE id = ?", arguments: [context.seq, album])
        context.batch.albums.insert(album)
        context.batch.orders.insert(OrderScope.album(album).key)
    }

    /// The user took these apart on another device. Which song left is told by
    /// its being apart from the most others.
    private func separate(_ db: Database, _ pairs: [(String, String)], context: inout CommandContext) throws {
        guard !pairs.isEmpty else { return }
        for (song, other) in pairs {
            try db.execute(sql: "INSERT OR IGNORE INTO recording_separation (track_id, other_id) VALUES (?, ?)", arguments: [min(song, other), max(song, other)])
        }
        for song in Set(pairs.map(\.0)) {
            while let leaving = try String.fetchOne(db, sql: """
                SELECT v.track_id FROM recording_version v JOIN recording_version o ON o.recording_id = v.recording_id AND o.track_id != v.track_id
                JOIN recording_separation s ON s.track_id = min(v.track_id, o.track_id) AND s.other_id = max(v.track_id, o.track_id)
                WHERE v.recording_id = (SELECT recording_id FROM recording_version WHERE track_id = ?)
                GROUP BY v.track_id ORDER BY count(*) DESC, v.is_lead, v.track_id LIMIT 1
                """, arguments: [song]) {
                let others = try Self.otherVersions(db, of: [leaving])[leaving] ?? []
                try db.execute(sql: "DELETE FROM recording_version WHERE track_id = ?", arguments: [leaving])
                try Self.recordingsChanged(db, [leaving] + others, context: &context)
            }
        }
    }

    private func takeInRemoval(_ library: DeviceSyncLibrary, _ item: String, _ record: DeviceSyncStored, context: inout CommandContext) throws {
        let db = library.db
        guard record.value != nil else {
            return try db.execute(sql: "DELETE FROM server_removed_item WHERE server_id = ? AND remote_item_id = ?", arguments: [library.server, item])
        }
        if let track = try library.ids("track", [item])[item] { try removeTracks(db, [track], context: &context) }
        try db.execute(sql: "INSERT OR IGNORE INTO server_removed_item (server_id, remote_item_id, removed_at) VALUES (?, ?, ?)",
                       arguments: [library.server, item, record.modifiedAt])
    }

    private func takeInMatch(_ db: Database, _ type: String, _ id: String, _ record: DeviceSyncStored, context: inout CommandContext) throws {
        let provider = record.slot.name
        switch (type, record.value?.text) {
        case ("track", let value?): try db.execute(sql: "INSERT OR REPLACE INTO track_external_id (owner_id, provider, value) VALUES (?, ?, ?)", arguments: [id, provider, value])
        case ("track", nil): try db.execute(sql: "DELETE FROM track_external_id WHERE owner_id = ? AND provider = ?", arguments: [id, provider])
        case (_, let value?):
            try db.execute(sql: "INSERT OR REPLACE INTO entity_external_id (owner_type, owner_id, provider, value) VALUES (?, ?, ?, ?)", arguments: [type, id, provider, value])
        case (_, nil): try db.execute(sql: "DELETE FROM entity_external_id WHERE owner_type = ? AND owner_id = ? AND provider = ?", arguments: [type, id, provider])
        }
        switch type {
        case "track": context.trackUpdated(id, [.sources])
        case "album": context.batch.albums.insert(id)
        default: context.batch.artists.insert(id)
        }
    }

    // MARK: Video and measurements

    private func takeInMotion(_ db: Database, _ type: String, _ id: String, _ record: DeviceSyncStored, context: inout CommandContext) throws -> Bool {
        let owner = Self.owner(type, id), variant = record.slot.name
        if let hash = record.value?.hash, try Bool.fetchOne(db, sql: "SELECT 1 FROM motion_artwork WHERE hash = ?", arguments: [hash]) != true { return false }
        if record.value?.by != .user {
            let old = try String.fetchAll(db, sql: """
                DELETE FROM motion_link WHERE owner_type = ? AND owner_id = ? AND variant = ? AND (? OR selected_by = 'user') RETURNING coalesce(motion_hash, '')
                """, arguments: [type, id, variant, record.value == nil])
            for hash in old where !hash.isEmpty && hash != record.value?.hash { try Self.releaseIfUnreferenced(db, area: .motion, hash: hash, now: context.now) }
        }
        if let value = record.value, let source = Self.valueSource(record) {
            _ = try putMotion(db, owner, MotionLinkWrite(variant: variant, hash: value.hash, loopStartMs: value.fields?["start"]?.int, loopDurationMs: value.fields?["length"]?.int),
                              source: source, context: context)
        }
        try ownerChanged(db, owner, context: &context)
        return true
    }

    /// `contents` made sure that it was measured of the same file.
    private func takeInAnalysis(_ db: Database, _ track: String, _ record: DeviceSyncStored, _ here: DeviceSyncContents, context: inout CommandContext) throws -> Bool {
        guard let value = record.value, let version = value.fields?["version"]?.int,
              let asset = try String.fetchOne(db, sql: "SELECT media_asset_id FROM track WHERE id = ?", arguments: [track]) else { return true }
        if record.slot.name.hasPrefix(DeviceSyncSlot.alignmentPrefix) {
            let video = String(record.slot.name.dropFirst(DeviceSyncSlot.alignmentPrefix.count))
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM motion_artwork WHERE hash = ?", arguments: [video]) == true else { return false }
            try db.execute(sql: """
                INSERT OR REPLACE INTO motion_alignment (media_asset_id, motion_hash, algorithm_version, input_size, input_mtime_ns, offset_ms, matched, confidence, analyzed_at)
                VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?)
                """, arguments: [asset, video, version, here.bytes, value.info?["offset"]?.int, value.info?["matched"]?.int ?? 0, value.info?["confidence"]?.real, record.modifiedAt])
        } else {
            try db.execute(sql: """
                INSERT OR REPLACE INTO audio_analysis (media_asset_id, kind, algorithm_version, input_size, input_mtime_ns, "values", analyzed_at) VALUES (?, ?, ?, ?, 0, ?, ?)
                """, arguments: [asset, record.slot.name, version, here.bytes, Data((value.text ?? "").utf8), record.modifiedAt])
        }
        context.batch.media.insert(track)
        return true
    }

    private static func owner(_ type: String, _ id: String) -> ResourceOwner {
        switch type {
        case "track": .track(id)
        case "album": .album(id)
        case "playlist": .playlist(id)
        default: .artist(id)
        }
    }

    // MARK: Values, lyrics and covers

    private static func valueSource(_ record: DeviceSyncStored) -> ValueSource? {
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

    func takeInValues(_ db: Database, _ type: String, _ id: String, _ records: [DeviceSyncStored], context: inout CommandContext) throws {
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
    private func takeInResource(_ db: Database, _ type: String, _ id: String, _ record: DeviceSyncStored, lyrics: [String: String], context: inout CommandContext) throws -> Bool {
        let owner = Self.owner(type, id)
        let format = LyricsFormat(rawValue: String(record.slot.name.dropFirst("lyrics.".count)))
        let isArtwork = record.slot.name == "artwork", role = type == "playlist" ? "playlist.custom" : record.slot.name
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
                """, arguments: [type, id, role, record.value == nil])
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
