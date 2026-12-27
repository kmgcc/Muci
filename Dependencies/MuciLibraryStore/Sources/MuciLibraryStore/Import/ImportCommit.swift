import Foundation
import GRDB
import Synchronization

/// One prepared file on its way into the commit.
struct ImportCommitItem: Sendable {
    var file: ScannedFile
    var result: PreparedImport
    /// The file was brought into a folder source for this import.
    var filing: FiledMedia?

    /// What the job's item row names.
    var input: String { file.url.path }
}

/// What one commit did.
struct ImportCommitOutcome: Sendable {
    var seq: Int64?
    var newFiles = 0
    var reusedFiles = 0
    var skipped = 0
    var failures: [ImportFailure] = []
    var newTracks: [String] = []
    var reusedTracks: [String] = []
    var playlistAdditions = 0
    var playlistMembers = 0
    var filedTracks: [String] = []
    var keptOriginals = 0
    /// Why nothing more can be written.
    var stoppedBy: (any Error)?

    mutating func add(_ other: ImportCommitOutcome) {
        seq = other.seq ?? seq
        newFiles += other.newFiles
        reusedFiles += other.reusedFiles
        skipped += other.skipped
        failures += other.failures
        newTracks += other.newTracks
        reusedTracks += other.reusedTracks
        playlistAdditions += other.playlistAdditions
        playlistMembers += other.playlistMembers
        filedTracks += other.filedTracks
        keptOriginals += other.keptOriginals
        stoppedBy = stoppedBy ?? other.stoppedBy
    }
}

extension LibraryStore {
    // MARK: Staging artwork

    /// Writes cover bytes into `Artwork/` without a row: the import commit
    /// writes the rows of a whole batch at once. A file whose import never
    /// commits is an orphan, found by the scan at the next opening (§7.2).
    public func stageArtwork(_ data: Data, ext: String) throws -> StagedArtwork {
        let ext = Self.normalizedExt(ext, fallback: "img")
        let hash = try artwork.store(data, ext: ext)
        let pixels = ImageProbe.size(of: artwork.url(hash: hash, ext: ext))
        return StagedArtwork(hash: hash, ext: ext, byteSize: Int64(data.count), width: pixels?.0, height: pixels?.1)
    }

    // MARK: Committing

    /// One batch, one transaction, one change batch (design §9.5). When the
    /// batch is refused, its files are committed one by one, so one bad
    /// file costs only itself. A full disk or a damaged database stops it.
    func commitImport(_ items: [ImportCommitItem], to destination: ImportDestination, jobID: String, firstSeq: Int, queuesEnrichment: Bool = false) async -> ImportCommitOutcome {
        do {
            var outcome = try await commitBatch(items, to: destination, jobID: jobID, firstSeq: firstSeq, queuesEnrichment: queuesEnrichment)
            outcome.keptOriginals += trashOriginals(of: items.compactMap(\.filing), jobID: jobID)
            return outcome
        } catch where LibraryStoreError.stopsWriting(error) {
            items.forEach(abandon)
            return ImportCommitOutcome(stoppedBy: error)
        } catch {
            guard items.count == 1 else {
                var outcome = ImportCommitOutcome()
                for (offset, item) in items.enumerated() {
                    guard outcome.stoppedBy == nil else {
                        abandon(item)
                        continue
                    }
                    outcome.add(await commitImport([item], to: destination, jobID: jobID, firstSeq: firstSeq + offset, queuesEnrichment: queuesEnrichment))
                }
                return outcome
            }
            var item = items[0]
            abandon(item)
            item.filing = nil
            let message = String(describing: error)
            item.result = .failed(message)
            let record = item
            try? await pool.write { db in try self.insertItem(db, jobID: jobID, seq: firstSeq, item: record, track: nil, asset: nil) }
            return ImportCommitOutcome(failures: [ImportFailure(url: item.file.url, message: message)])
        }
    }

    private func commitBatch(_ items: [ImportCommitItem], to destination: ImportDestination, jobID: String, firstSeq: Int, queuesEnrichment: Bool = false) async throws -> ImportCommitOutcome {
        let result = Mutex(ImportCommitOutcome())
        let forgotRules = Mutex<[(path: String, stat: ImportFileStat)]>([])
        let batch = try await perform { db, context in
            var outcome = ImportCommitOutcome()
            var removedRules: [(path: String, stat: ImportFileStat)] = []
            /// In the order they join the playlist: file order, then segment order.
            var members: [String] = []
            for (offset, item) in items.enumerated() {
                var track: String?, asset: String?
                if let filing = item.filing {
                    try self.confirmFiling(db, filing, context: &context)
                    outcome.filedTracks += filing.song?.trackIDs ?? []
                }
                switch item.result {
                case .media(let media):
                    let added = try self.insertMedia(db, media, destination: destination, context: &context)
                    outcome.newFiles += 1
                    outcome.newTracks += added.tracks
                    members += added.tracks
                    (track, asset) = (added.tracks.first, added.asset)
                case .reuse(let reuse):
                    if let forgotten = try self.reuse(db, reuse, destination: destination, context: &context) {
                        removedRules.append(forgotten)
                    }
                    outcome.reusedFiles += 1
                    outcome.reusedTracks += reuse.trackIDs
                    members += reuse.trackIDs
                    (track, asset) = (reuse.trackIDs.first, reuse.assetID)
                case .extend(let media, let reuse):
                    if let forgotten = try self.reuse(db, reuse, destination: destination, context: &context) {
                        removedRules.append(forgotten)
                    }
                    let added = try self.insertMedia(db, media, destination: destination, context: &context)
                    outcome.newFiles += 1
                    outcome.newTracks += added.tracks
                    outcome.reusedTracks += reuse.trackIDs
                    members += try String.fetchAll(db, sql: """
                        SELECT id FROM track WHERE id IN (SELECT value FROM json_each(?)) ORDER BY segment_index, id
                        """, arguments: [EffectiveMetadata.jsonArray(added.tracks + reuse.trackIDs)])
                    (track, asset) = (added.tracks.first, added.asset)
                case .skipped:
                    outcome.skipped += 1
                case .failed(let message):
                    outcome.failures.append(ImportFailure(url: item.file.url, message: message))
                }
                try self.insertItem(db, jobID: jobID, seq: firstSeq + offset, item: item, track: track, asset: asset)
            }
            try self.join(db, members, destination: destination, outcome: &outcome, context: &context)
            if queuesEnrichment {
                let job = try db.cachedStatement(sql: """
                    INSERT OR IGNORE INTO background_job (id, kind, target_type, target_id, state, priority, created_at) VALUES (?, ?, 'track', ?, 'queued', ?, ?)
                    """)
                for id in outcome.newTracks {
                    try job.execute(arguments: [UUID().uuidString, JobKind.enrichTrack.rawValue, id, JobRequest.importPriority, context.now])
                }
            }
            result.withLock { $0 = outcome }
            forgotRules.withLock { $0 = removedRules }
        }
        if batch != nil {
            for item in items {
                switch item.result {
                case .media(let media), .extend(let media, _):
                    if case .existing(let id) = media.placement { clearPendingCompanions(for: id) }
                case .reuse, .skipped, .failed:
                    break
                }
            }
        }
        // Nothing in the library changed (known files, failures): the
        // command rolled back, and the job still records what it saw. Keep any
        // ignore_rule deletions a manual re-import performed.
        if batch == nil, !items.isEmpty {
            let rulesToForget = forgotRules.withLock { $0 }
            try await pool.write { db in
                for rule in rulesToForget {
                    _ = try self.forgetRemoval(db, path: rule.path, stat: rule.stat)
                }
                for (offset, item) in items.enumerated() {
                    let reused: ImportReuse? = if case .reuse(let reuse) = item.result { reuse } else { nil }
                    try self.insertItem(db, jobID: jobID, seq: firstSeq + offset, item: item, track: reused?.trackIDs.first, asset: reused?.assetID)
                    if let filing = item.filing { try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [filing.operationID]) }
                }
            }
        }
        return result.withLock {
            var outcome = $0
            outcome.seq = batch?.seq
            return outcome
        }
    }

    private func insertItem(_ db: Database, jobID: String, seq: Int, item: ImportCommitItem, track: String?, asset: String?) throws {
        let (state, error): (String, String?) = switch item.result {
        case .media, .extend: ("succeeded", nil)
        case .reuse: ("skipped", "duplicate")
        case .skipped(let reason): ("skipped", reason)
        case .failed(let message): ("failed", message)
        }
        try db.cachedStatement(sql: """
            INSERT INTO background_job_item (job_id, seq, input, state, track_id, media_asset_id, error) VALUES (?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [jobID, seq, item.input, state, track, asset, error])
    }

    // MARK: New media

    private func insertMedia(_ db: Database, _ media: ImportedMedia, destination: ImportDestination,
                             context: inout CommandContext) throws -> (asset: String, tracks: [String]) {
        guard !media.tracks.isEmpty else { throw CommandError.invalid("no tracks in \(media.originalFileName)") }
        let asset: String
        switch media.placement {
        case .managed(let placed):
            asset = placed.assetID
            try insertAsset(db, asset, media, size: placed.main.stat.size)
            try db.cachedStatement(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, managed_path, is_primary, availability, volume_uuid, file_id, size, mtime_ns, content_digest)
                VALUES (?, ?, 'managed', ?, 1, 'available', ?, ?, ?, ?, ?)
                """).execute(arguments: [UUID().uuidString, asset, placed.main.managedPath, placed.main.stat.volumeUUID, placed.main.stat.fileID,
                                         placed.main.stat.size, placed.main.stat.mtimeNs, placed.main.digest])
            for (role, file) in placed.companions {
                try db.execute(sql: """
                    INSERT INTO media_companion (media_asset_id, role, managed_path, volume_uuid, file_id, size, mtime_ns) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [asset, role, file.managedPath, file.stat.volumeUUID, file.stat.fileID, file.stat.size, file.stat.mtimeNs])
            }
            try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [placed.operationID])
        case .referenced(let location, let companions):
            asset = UUID().uuidString
            try insertAsset(db, asset, media, size: location.stat.size)
            try insertLocation(db, location, asset: asset, primary: true)
            for companion in companions {
                let place = companion.location
                try db.execute(sql: """
                    INSERT INTO media_companion (media_asset_id, role, source_id, relative_path, file_bookmark, volume_uuid, file_id, size, mtime_ns)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [asset, companion.role, place.sourceID, place.relativePath, place.bookmark, place.stat.volumeUUID,
                                     place.stat.fileID, place.stat.size, place.stat.mtimeNs])
            }
            if destination.isManual { try forgetRemoval(db, path: location.path, stat: location.stat) }
        case .existing(let id):
            asset = id
            try db.execute(sql: "UPDATE media_asset SET kind = 'program' WHERE id = ? AND kind != 'program'", arguments: [id])
            if media.preferredArea != nil || media.preferredCue != nil {
                try db.execute(sql: "UPDATE media_asset SET segment_preferences = ? WHERE id = ?", arguments: [Self.preferences(media), id])
            }
            let companions = pendingCompanions.withLock { $0[id] ?? [] }
            for companion in companions {
                switch companion {
                case .managed(let role, let file):
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO media_companion (media_asset_id, role, managed_path, volume_uuid, file_id, size, mtime_ns)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [id, role, file.managedPath, file.stat.volumeUUID, file.stat.fileID, file.stat.size, file.stat.mtimeNs])
                case .referenced(let companion):
                    let place = companion.location
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO media_companion (media_asset_id, role, source_id, relative_path, file_bookmark, volume_uuid, file_id, size, mtime_ns)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [id, companion.role, place.sourceID, place.relativePath, place.bookmark, place.stat.volumeUUID,
                                         place.stat.fileID, place.stat.size, place.stat.mtimeNs])
                }
            }
        }
        if destination.isManual {
            for track in media.tracks {
                guard let segment = track.segment else { continue }
                try db.execute(sql: "DELETE FROM track_segment_state WHERE media_asset_id = ? AND segment_index = ?", arguments: [asset, segment.index])
            }
        }

        let tracks = media.replaces.isEmpty
            ? try insertTracks(db, media.tracks, asset: asset, origin: media.origin, context: &context)
            : try replaceTracks(db, media, asset: asset, context: &context)

        if let conversion = media.conversion {
            try db.execute(sql: """
                INSERT INTO conversion_record (id, source_path, source_identity, output_media_asset_id, track_id, state, payload)
                VALUES (?, ?, ?, ?, ?, 'completed', ?)
                """, arguments: [conversion.id, conversion.sourcePath, Self.originJSON(path: conversion.sourcePath, stat: conversion.sourceStat),
                                 asset, tracks.first, conversion.payload])
            if destination.isManual { try forgetRemoval(db, path: conversion.sourcePath, stat: conversion.sourceStat) }
            if let operation = conversion.operationID {
                try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [operation])
            }
        }
        return (asset, tracks)
    }

    private static func preferences(_ media: ImportedMedia) -> String? {
        guard media.preferredArea != nil || media.preferredCue != nil else { return nil }
        var object: [String: Any] = [:]
        if let area = media.preferredArea { object["area"] = area }
        if let cue = media.preferredCue { object["cue"] = cue }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }

    private func insertAsset(_ db: Database, _ id: String, _ media: ImportedMedia, size: Int64) throws {
        let audio = media.audio
        let isProgram = media.tracks.contains { $0.segment != nil }
        try db.cachedStatement(sql: """
            INSERT INTO media_asset (id, kind, original_file_name, format, codec, bitrate, sample_rate, bit_depth, channels,
                                     decoded_sample_rate, is_lossless, byte_size, segment_preferences)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(arguments: [id, isProgram ? "program" : "file", media.originalFileName, audio.format, audio.codec, audio.bitrateKbps,
                                     audio.sampleRate, audio.bitDepth, audio.channels, audio.decodedSampleRate, audio.isLossless, size,
                                     Self.preferences(media)])
    }

    private func insertLocation(_ db: Database, _ location: ImportedLocation, asset: String, primary: Bool) throws {
        try db.cachedStatement(sql: """
            INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, file_bookmark, last_known_path, is_primary, availability,
                                        volume_uuid, file_id, size, mtime_ns, video_source)
            VALUES (?, ?, 'referenced', ?, ?, ?, ?, ?, 'available', ?, ?, ?, ?, ?)
            """).execute(arguments: [UUID().uuidString, asset, location.sourceID, location.relativePath, location.bookmark, location.path, primary,
                                     location.stat.volumeUUID, location.stat.fileID, location.stat.size, location.stat.mtimeNs, location.videoSource])
    }

    /// The user chose the file again: an earlier removal no longer counts.
    @discardableResult
    private func forgetRemoval(_ db: Database, path: String, stat: ImportFileStat) throws -> Bool {
        try db.execute(sql: "DELETE FROM ignore_rule WHERE (volume_uuid = ? AND file_id = ?) OR last_known_path = ?",
                       arguments: [stat.volumeUUID, stat.fileID, path])
        return db.changesCount > 0
    }

    /// Track rows with their source values, then what those values show
    /// (columns, artists, album: the same code as an edit), then credits,
    /// artwork, lyrics and motion links.
    func insertTracks(_ db: Database, _ tracks: [ImportedTrack], asset: String, origin: (path: String, stat: ImportFileStat)?,
                              context: inout CommandContext) throws -> [String] {
        let fingerprint = origin.map { Self.originJSON(path: $0.path, stat: $0.stat) }
        let insert = try db.cachedStatement(sql: """
            INSERT INTO track (id, media_asset_id, segment_index, segment_start, segment_length, segment_timescale, segment_area,
                               title, artist_display, album_title, title_sort, duration_ms, availability, has_lyrics, has_artwork, has_motion,
                               added_at, imported_at, import_fingerprint, updated_seq, search_seq)
            VALUES (?, ?, ?, ?, ?, ?, ?, '', '', '', x'', ?, 'available', ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        for track in tracks {
            let segment = track.segment
            try insert.execute(arguments: [track.id, asset, segment?.index, segment?.start, segment?.length, segment?.timescale,
                                           segment?.area.map(String.init), track.durationMs, track.lyrics != nil, track.artwork != nil,
                                           !track.motion.isEmpty, context.now, context.now, fingerprint, context.seq, context.seq])
            try putValues(db, track)
            try putLinks(db, track, now: context.now)
            for (provider, value) in track.externalIDs where !value.isEmpty {
                try db.cachedStatement(sql: "INSERT OR REPLACE INTO track_external_id (owner_id, provider, value) VALUES (?, ?, ?)")
                    .execute(arguments: [track.id, provider, value])
            }
        }
        let ids = tracks.map(\.id)
        try applyTrackFields(db, ids: ids, touched: TrackColumns.fields.union(TrackColumns.placementFields), context: &context)
        for track in tracks {
            let artist = try String.fetchOne(db, sql: "SELECT artist_display FROM track WHERE id = ?", arguments: [track.id]) ?? ""
            if let credits = track.credits, !credits.isEmpty {
                try putCredits(db, trackID: track.id, names: credits, context: &context)
            } else if artist.isEmpty {
                // No artist anywhere: the unknown artist, as the migration does.
                _ = try rebuildTrackArtists(db, trackID: track.id, artist: artist, context: &context)
            }
            context.batch.tracksUpdated[track.id] = nil
            context.batch.tracksInserted.insert(track.id)
        }
        return ids
    }

    func putValues(_ db: Database, _ track: ImportedTrack) throws {
        let statement = try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO metadata_value (entity_type, entity_id, field, value, \(ValueSource.columns))
            VALUES ('track', ?, ?, ?, \(ValueSource.placeholders))
            """)
        for value in track.values {
            try value.source.validate()
            try statement.execute(arguments: StatementArguments([track.id, value.field.rawValue, value.value.databaseValue] + value.source.arguments))
        }
    }

    static func putImageRow(_ db: Database, _ image: StagedArtwork) throws {
        try db.cachedStatement(sql: """
            INSERT OR IGNORE INTO resource (hash, kind, storage, ext, mime, byte_size, width, height) VALUES (?, 'image', 'file', ?, ?, ?, ?, ?)
            """).execute(arguments: [image.hash, image.ext, ImageProbe.mime(ext: image.ext), image.byteSize, image.width, image.height])
    }

    private func putLinks(_ db: Database, _ track: ImportedTrack, now: Int64) throws {
        let link = try db.cachedStatement(sql: """
            INSERT INTO resource_link (owner_type, owner_id, role, resource_hash, format, \(ValueSource.columns))
            VALUES ('track', ?, ?, ?, ?, \(ValueSource.placeholders))
            """)
        if let artwork = track.artwork {
            let source = track.artworkSource ?? .embedded(at: now)
            try source.validate()
            try Self.putImageRow(db, artwork)
            try link.execute(arguments: StatementArguments([track.id, "artwork", artwork.hash, nil] + source.arguments))
            try Self.cancelCandidate(db, artwork.hash)
        }
        if let lyrics = track.lyrics {
            let source = track.lyricsSource ?? .embedded(at: now)
            try source.validate()
            let data = Data(lyrics.utf8), hash = HashFileArea.sha256(data)
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, 'lyrics', 'inline', ?, ?)")
                .execute(arguments: [hash, track.lyricsFormat.ext, data.count])
            try db.cachedStatement(sql: "INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)").execute(arguments: [hash, data])
            try link.execute(arguments: StatementArguments([track.id, track.lyricsFormat.role, hash, track.lyricsFormat.rawValue] + source.arguments))
        }
        for motion in track.motion {
            let source = track.motionSource ?? .embedded(at: now)
            try source.validate()
            try db.execute(sql: """
                INSERT INTO motion_link (owner_type, owner_id, variant, motion_hash, loop_duration_ms, \(ValueSource.columns))
                VALUES ('track', ?, ?, ?, ?, \(ValueSource.placeholders))
                """, arguments: StatementArguments([track.id, motion.variant, motion.hash, motion.durationMs] + source.arguments))
            try Self.cancelCandidate(db, motion.hash)
        }
    }

    /// Artists the file names one by one: a name with a separator in it
    /// stays one artist.
    func putCredits(_ db: Database, trackID: String, names: [String], context: inout CommandContext) throws {
        var seen: Set<String> = []
        let names = names.map { LibraryText.collapsedWhitespace($0) }.filter { !$0.isEmpty && seen.insert(LibraryText.normalizeArtist($0)).inserted }
        guard !names.isEmpty else { return }
        try db.execute(sql: "DELETE FROM track_artist WHERE track_id = ?", arguments: [trackID])
        for (position, name) in names.enumerated() {
            let artist = try artistID(db, canonicalName: LibraryText.normalizeArtist(name), displayName: name, context: &context)
            try db.execute(sql: "INSERT INTO track_artist (track_id, role, position, artist_id, credited_name) VALUES (?, 'primary', ?, ?, ?)",
                           arguments: [trackID, position, artist, name])
            context.batch.artists.insert(artist)
        }
    }

    // MARK: Splitting known tracks

    /// The user approved new segments for a file the library has: a segment
    /// that stays keeps its track (ID, statistics, playlists) with the new
    /// bounds; a whole-file track gives its playlist places to the segments
    /// and leaves.
    private func replaceTracks(_ db: Database, _ media: ImportedMedia, asset: String, context: inout CommandContext) throws -> [String] {
        let old = try Row.fetchAll(db, sql: "SELECT id, segment_index FROM track WHERE media_asset_id = ? AND id IN (SELECT value FROM json_each(?))",
                                   arguments: [asset, EffectiveMetadata.jsonArray(media.replaces)])
        guard old.count == Set(media.replaces).count else { throw CommandError.notFound(asset) }
        var bySegment: [Int: String] = [:]
        for row in old { if let index: Int = row["segment_index"] { bySegment[index] = row["id"] } }

        var order: [String] = [], fresh: [ImportedTrack] = [], kept: Set<String> = []
        for track in media.tracks {
            guard let segment = track.segment else { throw CommandError.invalid("a program's tracks need segments") }
            guard let id = bySegment[segment.index] else { fresh.append(track); order.append(track.id); continue }
            var track = track
            track.id = id
            kept.insert(id)
            order.append(id)
            try db.execute(sql: """
                UPDATE track SET segment_start = ?, segment_length = ?, segment_timescale = ?, segment_area = ?, duration_ms = ?, updated_seq = ? WHERE id = ?
                """, arguments: [segment.start, segment.length, segment.timescale, segment.area.map(String.init), track.durationMs, context.seq, id])
            try putValues(db, track)
            context.trackUpdated(id, [.display])
        }
        if !kept.isEmpty {
            try applyTrackFields(db, ids: kept.sorted(), touched: TrackColumns.fields.union(TrackColumns.placementFields), context: &context)
            context.batch.media.formUnion(kept)
        }
        _ = try insertTracks(db, fresh, asset: asset, origin: media.origin, context: &context)
        // Measured over the old bounds.
        try db.execute(sql: "DELETE FROM audio_analysis WHERE media_asset_id = ?", arguments: [asset])
        try db.execute(sql: "DELETE FROM motion_alignment WHERE media_asset_id = ?", arguments: [asset])

        let leaving = old.filter { !kept.contains($0["id"]) }
        for row in leaving where (row["segment_index"] as Int?) == nil {
            try handOverPlaylists(db, from: row["id"], to: order, context: &context)
        }
        try removeTracks(db, leaving.map { $0["id"] }, context: &context)
        for row in leaving {
            guard let index: Int = row["segment_index"] else { continue }
            // Gone from the sheet, not removed by the user.
            try db.execute(sql: "DELETE FROM track_segment_state WHERE media_asset_id = ? AND segment_index = ?", arguments: [asset, index])
        }
        return order
    }

    private func handOverPlaylists(_ db: Database, from old: String, to new: [String], context: inout CommandContext) throws {
        for entry in try Row.fetchAll(db, sql: "SELECT playlist_id, position, added_at, manual FROM playlist_entry WHERE track_id = ?", arguments: [old]) {
            let playlist: String = entry["playlist_id"], position: Int = entry["position"]
            let members = Set(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]))
            // Right after the old song as the playlist shows it: before it
            // where positions show last first.
            let isReversed = try Self.isCustomReversed(db, .playlist(playlist))
            let missing = new.filter { !members.contains($0) }, joining = isReversed ? missing.reversed() : missing
            let start = isReversed ? position : position + 1
            try db.execute(sql: "UPDATE playlist_entry SET position = position + ? WHERE playlist_id = ? AND position >= ?",
                           arguments: [joining.count, playlist, start])
            for (offset, track) in joining.enumerated() {
                try db.execute(sql: "INSERT INTO playlist_entry (playlist_id, track_id, position, added_at, manual) VALUES (?, ?, ?, ?, ?)",
                               arguments: [playlist, track, start + offset, entry["added_at"] as Int64?, entry["manual"] as Bool])
                try db.execute(sql: """
                    INSERT OR IGNORE INTO playlist_entry_source (playlist_id, track_id, binding_id)
                    SELECT playlist_id, ?, binding_id FROM playlist_entry_source WHERE playlist_id = ? AND track_id = ?
                    """, arguments: [track, playlist, old])
            }
            context.batch.playlistEntries.insert(playlist)
        }
    }

    // MARK: Known files

    /// Records where a known file was found: a moved file keeps its
    /// location row, a byte-identical copy becomes another one, and a file
    /// that was missing plays again.
    private func reuse(_ db: Database, _ reuse: ImportReuse, destination: ImportDestination,
                       context: inout CommandContext) throws -> (path: String, stat: ImportFileStat)? {
        guard let place = reuse.location else { return nil }
        let forgot = destination.isManual ? try forgetRemoval(db, path: place.path, stat: place.stat) : false
        let forgotten: (path: String, stat: ImportFileStat)? = forgot ? (place.path, place.stat) : nil
        let row = try Row.fetchOne(db, sql: """
            SELECT * FROM media_location WHERE media_asset_id = ?1 AND kind = 'referenced'
              AND ((source_id = ?2 AND relative_path = ?3) OR (volume_uuid = ?4 AND file_id = ?5) OR (source_id IS NULL AND last_known_path = ?6))
            ORDER BY (source_id = ?2 AND relative_path = ?3) DESC, is_primary DESC LIMIT 1
            """, arguments: [reuse.assetID, place.sourceID, place.relativePath, place.stat.volumeUUID, place.stat.fileID, place.path])
        guard let row else {
            let taken = try Bool.fetchOne(db, sql: "SELECT 1 FROM media_location WHERE source_id = ? AND relative_path = ?",
                                          arguments: [place.sourceID, place.relativePath]) == true
            guard !taken else { return forgotten }
            try insertLocation(db, place, asset: reuse.assetID, primary: false)
            try markAvailable(db, reuse.assetID, context: &context)
            context.batch.media.formUnion(reuse.trackIDs)
            return forgotten
        }
        // A file inside another source keeps that source (§12.3: one
        // location per physical file; overlapping sources are refused).
        let owned: String? = row["source_id"]
        let moves = owned == nil || owned == place.sourceID
        let source = moves ? place.sourceID ?? owned : owned
        let relative: String? = moves && place.sourceID != nil ? place.relativePath : row["relative_path"]
        let changed = source != owned || relative != row["relative_path"] as String? || place.path != row["last_known_path"] as String?
            || place.stat.fileID != row["file_id"] as Int64? || place.stat.volumeUUID != row["volume_uuid"] as String?
            || place.stat.size != row["size"] as Int64 || abs(place.stat.mtimeNs - (row["mtime_ns"] as Int64)) > 1_000_000
        if changed {
            try db.execute(sql: """
                UPDATE media_location SET source_id = ?, relative_path = ?, last_known_path = ?, volume_uuid = ?, file_id = ?, size = ?, mtime_ns = ?,
                  content_digest = CASE WHEN size = ? AND abs(mtime_ns - ?) <= 1000000 THEN content_digest END,
                  file_bookmark = coalesce(?, file_bookmark)
                WHERE id = ?
                """, arguments: [source, relative, place.path, place.stat.volumeUUID, place.stat.fileID, place.stat.size, place.stat.mtimeNs,
                                 place.stat.size, place.stat.mtimeNs, place.bookmark, row["id"] as String])
            context.batch.media.formUnion(reuse.trackIDs)
            if place.path != row["last_known_path"] as String? { try context.searchTextChanged(db, tracks: reuse.trackIDs) }
        }
        if (row["availability"] as String) != "available" {
            try db.execute(sql: "UPDATE media_location SET availability = 'available' WHERE id = ?", arguments: [row["id"] as String])
            try markAvailable(db, reuse.assetID, context: &context)
        }
        return forgotten
    }

    private func markAvailable(_ db: Database, _ asset: String, context: inout CommandContext) throws {
        for id in try String.fetchAll(db, sql: "UPDATE track SET availability = 'available', updated_seq = ? WHERE media_asset_id = ? AND availability != 'available' RETURNING id",
                                      arguments: [context.seq, asset]) {
            context.trackUpdated(id, [.display])
            context.batch.media.insert(id)
        }
    }

    // MARK: Playlists

    /// New and known tracks join the playlists that follow their sources,
    /// then the destination playlist: through its source where the user chose
    /// that folder for it, by hand otherwise. Files chosen one by one are the
    /// user's own additions even in a playlist that follows their folder.
    private func join(_ db: Database, _ tracks: [String], destination: ImportDestination, outcome: inout ImportCommitOutcome,
                      context: inout CommandContext) throws {
        var seen: Set<String> = []
        let tracks = tracks.filter { seen.insert($0).inserted }
        guard !tracks.isEmpty else { return }
        guard let playlist = destination.playlistID,
              try Bool.fetchOne(db, sql: "SELECT 1 FROM playlist WHERE id = ?", arguments: [playlist]) == true else {
            _ = try applyBindings(db, tracks, context: &context)
            return
        }
        let before = Set(try String.fetchAll(db, sql: "SELECT track_id FROM playlist_entry WHERE playlist_id = ?", arguments: [playlist]))
        if destination.isManual { try forgetExclusions(db, playlist: playlist, tracks: tracks) }
        let followed = try applyBindings(db, tracks, context: &context)[playlist] ?? []
        let chosenFolders = destination.isManual ? try tracksUnder(db, destination.boundFolders, among: tracks) : followed
        let byHand = tracks.filter { !followed.contains($0) || !chosenFolders.contains($0) }
        if !byHand.isEmpty {
            let result = try insertEntries(db, playlist: playlist, trackIDs: byHand, at: nil, context: &context)
            // A server's playlist takes none of the files that came in.
            guard result.elsewhere == 0 else { return }
        }
        let added = tracks.filter { !before.contains($0) }.count
        outcome.playlistAdditions += added
        outcome.playlistMembers += tracks.count - added
    }

    private func tracksUnder(_ db: Database, _ folders: [ImportDestination.Folder], among tracks: [String]) throws -> Set<String> {
        let ids = EffectiveMetadata.jsonArray(tracks)
        return try folders.reduce(into: []) { found, folder in
            found.formUnion(try String.fetchAll(db, sql: """
                SELECT DISTINCT t.id FROM json_each(?1) ids JOIN track t ON t.id = ids.value JOIN media_location ml ON ml.media_asset_id = t.media_asset_id
                WHERE ml.source_id = ?2 AND (?3 = '' OR substr(ml.relative_path, 1, length(?3) + 1) = ?3 || '/')
                """, arguments: [ids, folder.sourceID, folder.path]))
        }
    }
}
