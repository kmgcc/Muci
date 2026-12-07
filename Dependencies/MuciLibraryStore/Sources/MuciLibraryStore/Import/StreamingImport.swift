import Foundation
import GRDB

public struct ImportOptions: Sendable {
    public var maxConcurrentReads = 4
    /// Bytes reserved by files being read at once (design §9.5). A file
    /// reserves min(file size, perFileReservationCap): embedded data can never
    /// exceed the file itself.
    public var byteBudget: Int64 = 64 * 1024 * 1024
    public var perFileReservationCap: Int64 = 32 * 1024 * 1024
    public init() {}
}

public struct ImportSummary: Sendable {
    public var jobID: String = ""
    public var scanned = 0
    public var imported = 0
    public var duplicates = 0
    public var failed = 0
    public var batches = 0
}

/// Per-batch callback payload, the prototype's stand-in for a
/// `LibraryChangeBatch` (design §8.2).
public struct CommittedBatch: Sendable {
    public var seq: Int64
    public var insertedTrackIDs: Int
    public var summary: ImportSummary
}

/// Limits the bytes held by in-flight file work. Waiters are served in order.
actor ByteBudget {
    private let capacity: Int64
    private var used: Int64 = 0
    private var waiters: [(amount: Int64, continuation: CheckedContinuation<Void, Never>)] = []

    init(capacity: Int64) { self.capacity = capacity }

    func acquire(_ amount: Int64) async {
        if waiters.isEmpty, fits(amount) {
            used += amount
            return
        }
        await withCheckedContinuation { waiters.append((amount, $0)) }
    }

    func release(_ amount: Int64) {
        used -= amount
        while let first = waiters.first, fits(first.amount) {
            waiters.removeFirst()
            used += first.amount
            first.continuation.resume()
        }
    }

    /// An oversized request runs alone rather than never.
    private func fits(_ amount: Int64) -> Bool {
        used == 0 || used + amount <= capacity
    }
}

/// A file ready to commit: metadata plus the artwork hash, no artwork bytes.
struct PreparedTrack: Sendable {
    var file: ScannedFile
    var metadata: ExtractedMetadata
    var artworkHash: String?
    var artworkSize: Int
    var lyricsHash: String?
}

enum PreparedResult: Sendable {
    case ready(PreparedTrack)
    case failed(ScannedFile, String)
}

extension LibraryStore {
    /// Streaming import (design §9.5): pull a batch, drop duplicates, read
    /// metadata with bounded concurrency and bytes, write artwork files,
    /// commit the batch in one transaction while the next batch is read.
    /// Memory depends on batch size, not on the number of files.
    public func importFiles<Batches: AsyncSequence & Sendable>(
        from batches: Batches,
        sourceID: String,
        reader: some MetadataReader,
        options: ImportOptions = ImportOptions(),
        onBatchCommitted: @escaping @Sendable (CommittedBatch) -> Void = { _ in }
    ) async throws -> ImportSummary where Batches.Element == [ScannedFile] {
        let jobID = UUID().uuidString
        try await pool.write { db in
            try db.execute(
                sql: "INSERT INTO background_job (id, kind, state, created_at) VALUES (?, 'import', 'running', ?)",
                arguments: [jobID, Self.nowMs()]
            )
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO source (id, kind, display_name, monitor_policy, status, created_at)
                VALUES (?, 'directory', ?, 'on', 'available', ?)
                """,
                arguments: [sourceID, sourceID, Self.nowMs()]
            )
        }
        var summary = ImportSummary(jobID: jobID)
        var seenKeys = Set<String>()
        var itemSeq = 0
        let budget = ByteBudget(capacity: options.byteBudget)
        var pendingCommit: Task<CommittedBatch, Error>?

        for try await batch in batches {
            try Task.checkCancellation()
            summary.scanned += batch.count

            // 1. Dedupe within this import (Set of keys) and against the database (index lookup).
            var fresh: [ScannedFile] = []
            var duplicates: [ScannedFile] = []
            fresh.reserveCapacity(batch.count)
            for file in batch {
                if seenKeys.insert(file.dedupeKey).inserted { fresh.append(file) } else { duplicates.append(file) }
            }
            let existing = try await existingKeys(for: fresh, sourceID: sourceID)
            let isKnown: (ScannedFile) -> Bool = { existing.contains($0.dedupeKey) || existing.contains("path:\($0.relativePath)") }
            duplicates += fresh.filter(isKnown)
            fresh.removeAll(where: isKnown)
            summary.duplicates += duplicates.count

            // 2. Read metadata and write artwork files, bounded by count and bytes.
            let prepared = try await prepare(fresh, reader: reader, budget: budget, options: options)

            // 3. Commit. At most one commit is in flight while the next batch is read.
            if let pendingCommit {
                let committed = try await pendingCommit.value
                onBatchCommitted(committed)
            }
            let firstSeq = itemSeq
            itemSeq += prepared.count + duplicates.count
            for result in prepared {
                switch result {
                case .ready: summary.imported += 1
                case .failed: summary.failed += 1
                }
            }
            summary.batches += 1
            let snapshot = summary
            pendingCommit = Task {
                let (seq, inserted) = try await self.commit(prepared, duplicates: duplicates, sourceID: sourceID,
                                                            jobID: jobID, firstItemSeq: firstSeq)
                return CommittedBatch(seq: seq, insertedTrackIDs: inserted, summary: snapshot)
            }
        }
        if let pendingCommit {
            onBatchCommitted(try await pendingCommit.value)
        }
        let result = "{\"scanned\":\(summary.scanned),\"imported\":\(summary.imported),\"duplicates\":\(summary.duplicates),\"failed\":\(summary.failed)}"
        try await pool.write { db in
            try db.execute(sql: "UPDATE background_job SET state = 'succeeded', result = ? WHERE id = ?",
                           arguments: [result, jobID])
        }
        return summary
    }

    private func existingKeys(for files: [ScannedFile], sourceID: String) async throws -> Set<String> {
        guard !files.isEmpty else { return [] }
        // Group by volume so the lookup is an index SEARCH on
        // (volume_uuid, file_id), not a scan of every location per batch.
        var idsByVolume: [String: [Int64]] = [:]
        for file in files {
            if let volume = file.volumeUUID, let id = file.fileID {
                idsByVolume[volume, default: []].append(Int64(bitPattern: id))
            }
        }
        let paths = files.map(\.relativePath)
        let lookups = idsByVolume
        return try await pool.read { db in
            var keys = Set<String>()
            for (volume, ids) in lookups {
                let rows = try Int64.fetchCursor(
                    db,
                    sql: "SELECT file_id FROM media_location WHERE volume_uuid = ? AND file_id IN (\(databaseQuestionMarks(count: ids.count)))",
                    arguments: StatementArguments([volume] + ids.map { $0 as (any DatabaseValueConvertible)? })
                )
                while let id = try rows.next() { keys.insert("\(volume):\(UInt64(bitPattern: id))") }
            }
            let pathRows = try String.fetchCursor(
                db,
                sql: "SELECT relative_path FROM media_location WHERE source_id = ? AND relative_path IN (\(databaseQuestionMarks(count: paths.count)))",
                arguments: StatementArguments([sourceID] + paths)
            )
            while let path = try pathRows.next() { keys.insert("path:\(path)") }
            return keys
        }
    }

    private func prepare(
        _ files: [ScannedFile],
        reader: some MetadataReader,
        budget: ByteBudget,
        options: ImportOptions
    ) async throws -> [PreparedResult] {
        let artwork = self.artwork
        return try await withThrowingTaskGroup(of: (Int, PreparedResult).self) { group in
            var results = [PreparedResult?](repeating: nil, count: files.count)
            var nextIndex = 0
            func addNext() {
                guard nextIndex < files.count else { return }
                let index = nextIndex
                let file = files[index]
                nextIndex += 1
                group.addTask {
                    let reservation = max(1, min(file.size, options.perFileReservationCap))
                    await budget.acquire(reservation)
                    let result = await Self.prepareOne(file, reader: reader, artwork: artwork)
                    await budget.release(reservation)
                    return (index, result)
                }
            }
            for _ in 0..<min(options.maxConcurrentReads, files.count) { addNext() }
            while let (index, result) = try await group.next() {
                results[index] = result
                addNext()
            }
            return results.compactMap { $0 }
        }
    }

    private static func prepareOne(_ file: ScannedFile, reader: some MetadataReader, artwork: HashFileArea) async -> PreparedResult {
                    do {
                        var metadata = try await reader.read(file)
                        let prepared: PreparedTrack = try autoreleasepool {
                            var hash: String?
                            var size = 0
                            if let data = metadata.artwork {
                                hash = try artwork.store(data, ext: metadata.artworkExt)
                                size = data.count
                            }
                            metadata.artwork = nil
                            let lyricsHash = metadata.lyrics.map { HashFileArea.sha256(Data($0.utf8)) }
                            return PreparedTrack(file: file, metadata: metadata, artworkHash: hash,
                                                 artworkSize: size, lyricsHash: lyricsHash)
                        }
                        return .ready(prepared)
                    } catch {
                        return .failed(file, String(describing: error))
                    }
    }

    /// One write transaction per batch. Returns the new change_seq.
    private func commit(
        _ prepared: [PreparedResult],
        duplicates: [ScannedFile],
        sourceID: String,
        jobID: String,
        firstItemSeq: Int
    ) async throws -> (Int64, Int) {
        let (seq, inserted) = try await pool.write { db -> (Int64, [String]) in
            // design §9.3: only a batch that changes library data advances
            // change_seq. Job items are run state and do not count.
            let changesData = prepared.contains { if case .ready = $0 { true } else { false } }
            let seq = try Int64.fetchOne(
                db,
                sql: changesData
                    ? "UPDATE library SET change_seq = change_seq + 1 RETURNING change_seq"
                    : "SELECT change_seq FROM library"
            ) ?? 0
            let now = Self.nowMs()
            let insertAsset = try db.cachedStatement(sql: """
                INSERT INTO media_asset (id, kind, original_file_name, format, byte_size) VALUES (?, 'file', ?, ?, ?)
                """)
            let insertLocation = try db.cachedStatement(sql: """
                INSERT INTO media_location (id, media_asset_id, kind, source_id, relative_path, is_primary, availability,
                  volume_uuid, file_id, size, mtime_ns) VALUES (?, ?, 'referenced', ?, ?, 1, 'available', ?, ?, ?, ?)
                """)
            let insertTrack = try db.cachedStatement(sql: """
                INSERT INTO track (id, media_asset_id, title, artist_display, album_title, title_sort, track_number, year, genre,
                  duration_ms, availability, has_artwork, has_lyrics, added_at, updated_seq, search_seq)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available', ?, ?, ?, ?, ?)
                """)
            let insertValue = try db.cachedStatement(sql: """
                INSERT INTO metadata_value (entity_type, entity_id, field, selected_by, origin, provider, value, recorded_at)
                VALUES ('track', ?, ?, 'auto', 'embedded', '', ?, ?)
                """)
            let insertResource = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO resource (hash, kind, storage, ext, byte_size) VALUES (?, ?, ?, ?, ?)
                """)
            let insertResourceData = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO resource_data (hash, data) VALUES (?, ?)
                """)
            let insertLink = try db.cachedStatement(sql: """
                INSERT INTO resource_link (owner_type, owner_id, role, resource_hash, origin, selected_by, recorded_at)
                VALUES ('track', ?, ?, ?, 'embedded', 'auto', ?)
                """)
            let insertItem = try db.cachedStatement(sql: """
                INSERT INTO background_job_item (job_id, seq, input, state, track_id, error) VALUES (?, ?, ?, ?, ?, ?)
                """)

            var itemSeq = firstItemSeq
            var inserted: [String] = []
            for result in prepared {
                switch result {
                case .failed(let file, let error):
                    try insertItem.execute(arguments: [jobID, itemSeq, file.relativePath, "failed", nil, error])
                case .ready(let track):
                    let assetID = UUID().uuidString
                    let trackID = UUID().uuidString
                    let file = track.file
                    let meta = track.metadata
                    try insertAsset.execute(arguments: [assetID, file.url.lastPathComponent, file.url.pathExtension.lowercased(), file.size])
                    try insertLocation.execute(arguments: [UUID().uuidString, assetID, sourceID, file.relativePath,
                                                           file.volumeUUID, file.fileID.map { Int64(bitPattern: $0) },
                                                           file.size, file.mtimeNs])
                    let title = meta.title ?? file.url.deletingPathExtension().lastPathComponent
                    try insertTrack.execute(arguments: [
                        trackID, assetID, title, meta.artist ?? "", meta.album ?? "", collation.key(title),
                        meta.trackNumber, meta.year, meta.genre, meta.durationMs,
                        track.artworkHash != nil, meta.lyrics != nil, now, seq, seq,
                    ])
                    for (field, value) in [("title", meta.title), ("artist", meta.artist), ("album", meta.album)] as [(String, String?)] {
                        if let value { try insertValue.execute(arguments: [trackID, field, value, now]) }
                    }
                    // Field names and value shapes of `MetadataField` (genres are a JSON list).
                    if let genre = meta.genre { try insertValue.execute(arguments: [trackID, "genreTags", EffectiveMetadata.jsonArray([genre]), now]) }
                    if let trackNumber = meta.trackNumber { try insertValue.execute(arguments: [trackID, "trackNumber", trackNumber, now]) }
                    if let year = meta.year { try insertValue.execute(arguments: [trackID, "releaseYear", year, now]) }
                    if let hash = track.artworkHash {
                        try insertResource.execute(arguments: [hash, "image", "file", meta.artworkExt, track.artworkSize])
                        try insertLink.execute(arguments: [trackID, "artwork", hash, now])
                    }
                    if let hash = track.lyricsHash, let lyrics = meta.lyrics {
                        let data = Data(lyrics.utf8)
                        try insertResource.execute(arguments: [hash, "lyrics", "inline", "txt", data.count])
                        try insertResourceData.execute(arguments: [hash, data])
                        try insertLink.execute(arguments: [trackID, "lyrics.text", hash, now])
                    }
                    try insertItem.execute(arguments: [jobID, itemSeq, file.relativePath, "succeeded", trackID, nil])
                    inserted.append(trackID)
                }
                itemSeq += 1
            }
            for file in duplicates {
                try insertItem.execute(arguments: [jobID, itemSeq, file.relativePath, "skipped", nil, "duplicate"])
                itemSeq += 1
            }
            return (seq, inserted)
        }
        // Every advanced change_seq is published, or the hub would wait on the gap.
        if !inserted.isEmpty {
            var batch = LibraryChangeBatch(seq: seq)
            batch.tracksInserted = Set(inserted)
            changes.publish(batch)
        }
        return (seq, inserted.count)
    }

    public static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
