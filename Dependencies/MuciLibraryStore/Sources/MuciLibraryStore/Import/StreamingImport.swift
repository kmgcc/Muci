import Foundation
import GRDB

public struct ImportOptions: Sendable {
    public var maxConcurrentReads = 4
    /// Bytes reserved by files being read at once (design §9.5). A file
    /// reserves min(file size, perFileReservationCap): embedded data can never
    /// exceed the file itself.
    public var byteBudget: Int64 = 64 * 1024 * 1024
    public var perFileReservationCap: Int64 = 32 * 1024 * 1024
    /// New songs queue for their lyrics, cover and details in the commit that
    /// adds them, so a crash right after loses none (design §18).
    public var queuesEnrichment = false
    public init() {}
}

/// One committed batch.
public struct CommittedBatch: Sendable {
    /// `nil`: nothing in the library changed.
    public var seq: Int64?
    public var insertedTrackIDs: [String]
    /// The whole import so far.
    public var summary: ImportSummary
}

/// What the pipeline asks for one file.
public struct ImportRequest: Sendable {
    public var file: ScannedFile
    /// The file's media, when the library knows this very file.
    public var match: ImportMatch?
    public var isManual: Bool
    /// Content and name matches look only at songs older than the import,
    /// so its result does not depend on how files fall into batches.
    public var startedAt: Int64

    public init(file: ScannedFile, match: ImportMatch?, isManual: Bool, startedAt: Int64) {
        self.file = file
        self.match = match
        self.isManual = isManual
        self.startedAt = startedAt
    }
}

/// Turns a file into what the library stores. Runs off the main actor, a
/// few at a time; it may place managed copies and stage artwork, which the
/// pipeline undoes when the file is not committed.
public protocol ImportPreparer: Sendable {
    /// Brings the file to the place it is imported at. The pipeline takes it
    /// back when the file is not committed.
    func file(_ request: ImportRequest, in store: LibraryStore) async throws -> ImportFiling
    func prepare(_ request: ImportRequest, in store: LibraryStore) async throws -> PreparedImport
}

/// What bringing a file to its place came to.
public enum ImportFiling: Sendable {
    /// It is imported where it is.
    case inPlace
    /// `request` names the file at its new place.
    case filed(request: ImportRequest, FiledMedia)
    /// Nothing is left to read.
    case done(PreparedImport, FiledMedia?)
}

extension ImportPreparer {
    public func file(_ request: ImportRequest, in store: LibraryStore) async throws -> ImportFiling { .inPlace }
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

extension LibraryStore {
    /// Streaming import (design §9.5): pull a batch, drop repeats, look the
    /// files up by index, prepare them with bounded concurrency and bytes,
    /// commit the batch in one transaction while the next one is prepared.
    /// Memory depends on batch size, not on the number of files.
    ///
    /// Cancelling stops between files: committed batches stay, prepared but
    /// uncommitted files are undone, and the summary says so.
    public func importFiles<Batches: AsyncSequence & Sendable>(
        from batches: Batches,
        to destination: ImportDestination,
        preparer: some ImportPreparer,
        options: ImportOptions = ImportOptions(),
        onFileFinished: @escaping @Sendable (ScannedFile) -> Void = { _ in },
        onBatchCommitted: @escaping @Sendable (CommittedBatch) -> Void = { _ in }
    ) async throws -> ImportSummary where Batches.Element == [ScannedFile] {
        let startedAt = Self.nowMs()
        var summary = ImportSummary()
        summary.jobID = try await beginImport(destination, at: startedAt)
        let jobID = summary.jobID
        let origins = try importOrigins()
        let budget = ByteBudget(capacity: options.byteBudget)
        var seen = Set<String>()
        var itemSeq = 0
        var committing: Task<ImportCommitOutcome, Never>?

        func settle(_ task: Task<ImportCommitOutcome, Never>) async {
            let outcome = await task.value
            summary.imported += outcome.newFiles
            summary.duplicates += outcome.reusedFiles
            summary.skipped += outcome.skipped
            summary.failed += outcome.failures.count
            summary.failures += outcome.failures.prefix(max(0, 200 - summary.failures.count))
            summary.newTracks += outcome.newTracks.count
            summary.reusedTracks += outcome.reusedTracks.count
            summary.playlistAdditions += outcome.playlistAdditions
            summary.playlistMembers += outcome.playlistMembers
            summary.filedTracks += outcome.filedTracks.count
            summary.keptOriginals += outcome.keptOriginals
            summary.batches += 1
            summary.stoppedBy = summary.stoppedBy ?? outcome.stoppedBy
            onBatchCommitted(CommittedBatch(seq: outcome.seq, insertedTrackIDs: outcome.newTracks, summary: summary))
        }

        do {
            for try await batch in batches {
                try Task.checkCancellation()
                summary.scanned += batch.count
                // A file reached twice (hard links, overlapping choices) counts once.
                let files = batch.filter { seen.insert($0.dedupeKey).inserted }
                summary.duplicates += batch.count - files.count
                let lookup = try importLookup(files, origins: origins)
                let requests = files.indices.map { index in
                    (ImportRequest(file: files[index], match: lookup.matches[index], isManual: destination.isManual, startedAt: startedAt),
                     !destination.isManual && lookup.ignored.contains(index))
                }
                let (prepared, stop) = await prepare(requests, preparer: preparer, budget: budget, options: options, onFileFinished: onFileFinished)
                // At most one commit is in flight while the next batch is prepared.
                if let running = committing { await settle(running); committing = nil }
                summary.stoppedBy = summary.stoppedBy ?? stop
                if Task.isCancelled || summary.stoppedBy != nil {
                    prepared.forEach(abandon)
                    if summary.stoppedBy != nil { break }
                    throw CancellationError()
                }
                let first = itemSeq
                itemSeq += prepared.count
                // Its own task: a cancelled import still finishes the batch it is writing.
                committing = Task { await self.commitImport(prepared, to: destination, jobID: jobID, firstSeq: first, queuesEnrichment: options.queuesEnrichment) }
            }
        } catch is CancellationError {
            summary.wasCancelled = true
        } catch {
            if let running = committing { await settle(running) }
            await finishImport(summary, state: "failed", error: String(describing: error))
            throw error
        }
        if let running = committing { await settle(running) }
        await finishImport(summary, state: summary.stoppedBy != nil ? "failed" : summary.wasCancelled ? "cancelled" : "succeeded",
                           error: summary.stoppedBy.map { String(describing: $0) })
        return summary
    }

    /// The job row, and the playlist bindings the user asked for. Fails
    /// before any file is touched when the playlist is gone.
    private func beginImport(_ destination: ImportDestination, at now: Int64) async throws -> String {
        let id = UUID().uuidString
        if let playlist = destination.playlistID {
            let exists = try await pool.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM playlist WHERE id = ?", arguments: [playlist]) == true }
            guard exists else { throw CommandError.notFound(playlist) }
            for folder in destination.boundFolders { try await bindPlaylist(playlist, toSource: folder.sourceID, folder: folder.path) }
        }
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO background_job (id, kind, state, created_at, updated_at) VALUES (?, 'import', 'running', ?, ?)",
                           arguments: [id, now, now])
        }
        return id
    }

    private func finishImport(_ summary: ImportSummary, state: String, error: String?) async {
        let counts = ["scanned": summary.scanned, "imported": summary.imported, "duplicates": summary.duplicates,
                      "skipped": summary.skipped, "failed": summary.failed]
        let result = (try? JSONEncoder().encode(counts)).map { String(decoding: $0, as: UTF8.self) }
        // Out of the cancelled task, whose database calls throw.
        await Task {
            try? await self.pool.write { db in
                try db.execute(sql: "UPDATE background_job SET state = ?, result = ?, last_error = ?, updated_at = ? WHERE id = ?",
                               arguments: [state, result, error, Self.nowMs(), summary.jobID])
            }
        }.value
    }

    /// At opening: an import the last session did not finish is over.
    /// Imports read folders again instead of resuming.
    func closeInterruptedImports() throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE background_job SET state = 'failed', last_error = 'interrupted', updated_at = ? WHERE kind = 'import' AND state = 'running'
                """, arguments: [Self.nowMs()])
        }
    }

    func abandon(_ item: ImportCommitItem) {
        switch item.result {
        case .media(let media), .extend(let media, _): abandonImport(media)
        case .reuse, .skipped, .failed: break
        }
        if let filing = item.filing { undoFiling(filing) }
    }

    /// Files and reads one file. Whatever it leaves without a song is taken back.
    private func item(for request: ImportRequest, preparer: some ImportPreparer) async throws -> ImportCommitItem {
        var item: ImportCommitItem
        switch try await preparer.file(request, in: self) {
        case .inPlace:
            return ImportCommitItem(file: request.file, result: try await preparer.prepare(request, in: self))
        case .done(let result, let filed):
            item = ImportCommitItem(file: request.file, result: result, filing: filed)
        case .filed(request: let placed, var filed):
            do {
                let result = try await preparer.prepare(placed, in: self)
                // Audio made again from its original plays from where that was put.
                if case .reuse(let reuse) = result, let place = reuse.location { filed.song?.place = place }
                item = ImportCommitItem(file: request.file, result: result, filing: filed)
            } catch {
                undoFiling(filed)
                throw error
            }
        }
        let isWanted = switch item.result {
        case .media, .extend, .reuse: true
        case .skipped: item.filing?.song != nil
        case .failed: false
        }
        if !isWanted, let filing = item.filing {
            undoFiling(filing)
            item.filing = nil
        }
        return item
    }

    private func prepare(_ requests: [(ImportRequest, ignored: Bool)], preparer: some ImportPreparer, budget: ByteBudget, options: ImportOptions,
                         onFileFinished: @escaping @Sendable (ScannedFile) -> Void) async -> ([ImportCommitItem], stoppedBy: (any Error)?) {
        await withTaskGroup(of: (Int, ImportCommitItem?, (any Error)?).self) { group in
            var stoppedBy: (any Error)?
            var results = [ImportCommitItem?](repeating: nil, count: requests.count)
            var next = 0
            func addNext() {
                guard next < requests.count, !Task.isCancelled, stoppedBy == nil else { return }
                let index = next
                let (request, ignored) = requests[index]
                next += 1
                group.addTask {
                    if ignored { return (index, ImportCommitItem(file: request.file, result: .skipped("ignored")), nil) }
                    let reservation = max(1, min(request.file.size, options.perFileReservationCap))
                    await budget.acquire(reservation)
                    let item: ImportCommitItem?
                    var stop: (any Error)?
                    do {
                        item = try await self.item(for: request, preparer: preparer)
                    } catch is CancellationError {
                        item = nil
                    } catch where LibraryStoreError.stopsWriting(error) {
                        (item, stop) = (nil, error)
                    } catch {
                        item = ImportCommitItem(file: request.file, result: .failed((error as? any LocalizedError)?.errorDescription ?? String(describing: error)))
                    }
                    await budget.release(reservation)
                    onFileFinished(request.file)
                    return (index, item, stop)
                }
            }
            for _ in 0..<min(options.maxConcurrentReads, requests.count) { addNext() }
            while let (index, item, stop) = await group.next() {
                results[index] = item
                stoppedBy = stoppedBy ?? stop
                addNext()
            }
            return (results.compactMap { $0 }, stoppedBy)
        }
    }

    public static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
