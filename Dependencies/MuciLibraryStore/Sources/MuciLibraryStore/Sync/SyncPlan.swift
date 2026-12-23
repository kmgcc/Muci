import Foundation
import GRDB
import Synchronization

/// What the file sync reads from audio files. The app has the decoders.
public protocol SyncReader: Sendable {
    /// Format and length, enough to tell a song saved over from another one.
    func probe(_ url: URL) async -> (format: String?, durationMs: Int64)?
    /// What a changed file's tags say now. Throws while the file is still
    /// being written: the change is then left for the next event.
    func read(_ request: SyncReadRequest, in store: LibraryStore) async throws -> SyncReading?
    /// A file the library can play or convert, not one the app made itself.
    func isImportable(_ url: URL) -> Bool
}

public struct SyncReadRequest: Sendable {
    public var assetID: String
    public var url: URL
    public var tracks: [(id: String, segment: ImportedSegment?)]
    public var preferredArea: Int?
    public var preferredCue: String?
}

/// Read again after a change: the tracks keep their IDs, and everything the
/// listener or a lookup wrote stays.
public struct SyncReading: Sendable {
    public var audio: ImportedAudio?
    public var tracks: [ImportedTrack]
    /// The fields the reader looks for: one it no longer finds is removed.
    public var fields: Set<MetadataField>

    public init(audio: ImportedAudio?, tracks: [ImportedTrack], fields: Set<MetadataField>) {
        self.audio = audio
        self.tracks = tracks
        self.fields = fields
    }
}

public enum SyncError: Error, Equatable {
    /// The folder is not there: its disk is away, or it was moved.
    case rootMissing
    case rootUnreadable
}

/// What one look at the files came to, before anything is written.
public struct SyncPlan: Sendable {
    public internal(set) var changes: [SyncChange] = []
    /// For the import, with everything the library knows or the user
    /// removed already left out.
    public internal(set) var newFiles: [ScannedFile] = []
    /// NCM files and movies that moved; what plays stayed where it was.
    var originals: [(location: KnownLocation, file: ScannedFile)] = []
    var companions: [CompanionChange] = []
    /// `ignore_rule`s whose file left: put back, it is wanted again.
    var liftedRules: [String] = []
    /// Files passed over because their song was removed from the library.
    public internal(set) var ignoredCount = 0
    var readings: [String: SyncReading] = [:]
    var bookmarks: [String: Data] = [:]

    struct CompanionChange: Sendable {
        var assetID: String
        var role: String
        var sourceID: String?
        var relativePath: String?
        var bookmark: Data?
        var stat: ImportFileStat
    }

    /// Nothing to write and nothing to import.
    public var isEmpty: Bool { changes.isEmpty && newFiles.isEmpty && originals.isEmpty && companions.isEmpty && readings.isEmpty }
    /// Something to write apart from new files.
    public var hasChanges: Bool { !changes.isEmpty || !originals.isEmpty || !companions.isEmpty || !readings.isEmpty }

    public var missingCount: Int { changes.count { if case .missing = $0 { true } else { false } } }
    /// Songs that play their whole file, beside a CUE sheet no song came
    /// from yet: the importer reads whether the sheet divides them.
    public internal(set) var splitCandidates: [(file: ScannedFile, match: ImportMatch)] = []
    /// Songs of the source found at the folder looked at.
    public internal(set) var foundCount = 0
    /// Songs the source has.
    public internal(set) var knownCount = 0
}

public enum FileBookmark {
    public static func make(_ url: URL) -> Data? {
        (try? url.bookmarkData(options: .withSecurityScope)) ?? (try? url.bookmarkData())
    }
}

extension LibraryStore {
    /// Where a moved file can turn up: the folder sources by their current
    /// place, with the folders left out of them.
    struct SyncMap {
        struct Root {
            var id: String
            var url: URL
            var realPath: String
            var excluded: Set<String>
        }
        var roots: [Root]
        var volumes: [String: URL]

        func isExcluded(_ path: String, in excluded: Set<String>) -> Bool {
            excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        /// A path as the system reports it, as a place of the library.
        func place(_ path: String) -> ScannedFile? {
            let parts = path.split(separator: "/")
            guard !parts.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else { return nil }
            if let root = roots.filter({ path.hasPrefix($0.realPath + "/") }).max(by: { $0.realPath.count < $1.realPath.count }) {
                let relative = String(path.dropFirst(root.realPath.count + 1))
                guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }), !isExcluded(relative, in: root.excluded) else { return nil }
                return ScannedFile(url: root.url.appendingPathComponent(relative), sourceID: root.id, relativePath: relative)
            }
            return ScannedFile(url: URL(fileURLWithPath: path))
        }

        func locate(_ old: KnownLocation) -> ScannedFile? {
            guard let volume = old.volumeUUID, let fileID = old.fileID, let mount = volumes[volume],
                  let path = VolumeFiles.path(volumeRoot: mount, fileID: fileID) else { return nil }
            return place(path)
        }

        func url(of location: KnownLocation) -> URL? {
            if let root = roots.first(where: { $0.id == location.sourceID }) { return root.url.appendingPathComponent(location.path) }
            return location.lastKnownPath.map { URL(fileURLWithPath: $0) }
        }
    }

    private func syncMap(roots: [String: URL]) throws -> SyncMap {
        let excluded = try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT source_id, relative_path FROM source_excluded_path")
                .reduce(into: [String: Set<String>]()) { $0[$1["source_id"], default: []].insert($1["relative_path"]) }
        }
        return SyncMap(roots: roots.map { .init(id: $0.key, url: $0.value, realPath: VolumeFiles.realPath($0.value) ?? $0.value.path, excluded: excluded[$0.key] ?? []) },
                       volumes: VolumeFiles.reachable(roots.values))
    }

    // MARK: Known locations

    /// Audio made from another file: `relative_path` names that file.
    private static let isConverted = "(ml.video_source IS NOT NULL OR lower(ml.relative_path) LIKE '%.ncm')"
    private static let knownSQL = """
        SELECT ml.id, ml.media_asset_id, ml.source_id, coalesce(ml.managed_path, ml.relative_path, '') AS path, ml.last_known_path,
               ml.volume_uuid, ml.file_id, ml.size, ml.mtime_ns, ml.availability, a.format, a.kind,
               (SELECT max(CASE WHEN t.segment_index IS NULL THEN t.duration_ms
                                ELSE (t.segment_start + t.segment_length) * 1000 / max(t.segment_timescale, 1) END)
                FROM track t WHERE t.media_asset_id = a.id) AS duration_ms
        FROM media_location ml JOIN media_asset a ON a.id = ml.media_asset_id
        """

    private static func known(_ row: Row) -> KnownLocation {
        var location = KnownLocation(
            id: row["id"], assetID: row["media_asset_id"], sourceID: row["source_id"], path: row["path"], lastKnownPath: row["last_known_path"],
            stat: ImportFileStat(volumeUUID: row["volume_uuid"], fileID: row["file_id"] ?? 0, size: row["size"], mtimeNs: row["mtime_ns"]),
            availability: row["availability"], format: row["format"], durationMs: row["duration_ms"] ?? 0, isProgram: (row["kind"] as String) == "program")
        location.fileID = row["file_id"]
        return location
    }

    /// The locations inside the dirty folders: whole trees by prefix, single
    /// folders without their subfolders.
    private static func known(_ db: Database, column: String, filter: String, arguments: StatementArguments, dirty: DirtyFolders) throws -> [KnownLocation] {
        if dirty.isAll { return try Row.fetchAll(db, sql: "\(knownSQL) WHERE \(filter)", arguments: arguments).map(known) }
        var result: [KnownLocation] = []
        for tree in dirty.trees {
            result += try Row.fetchAll(db, sql: "\(knownSQL) WHERE \(filter) AND (\(column) = ? OR (\(column) > ? AND \(column) < ?))",
                                       arguments: arguments + [tree, tree + "/", tree + "0"]).map(known)
        }
        for folder in dirty.folders {
            let prefix = folder.isEmpty ? "" : folder + "/"
            let length = prefix.unicodeScalars.count
            result += try Row.fetchAll(db, sql: """
                \(knownSQL) WHERE \(filter) AND substr(\(column), 1, ?) = ? AND instr(substr(\(column), ?), '/') = 0
                """ + (folder.isEmpty ? "" : " AND \(column) > ? AND \(column) < ?"),
                arguments: arguments + [length, prefix, length + 1] + (folder.isEmpty ? [] : [prefix, folder + "0"])).map(known)
        }
        return result
    }

    // MARK: Listing

    private static func list(_ root: URL, dirty: DirtyFolders, excluded: Set<String>, accepts: (URL, String) -> Bool) throws
        -> (files: [ScannedFile], unreadable: Set<String>) {
        let volume = (try? root.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        var files: [ScannedFile] = [], unreadable: Set<String> = []
        var pending: [(path: String, deep: Bool)] = dirty.isAll ? [("", true)] : dirty.trees.map { ($0, true) } + dirty.folders.map { ($0, false) }
        func isExcluded(_ path: String) -> Bool { excluded.contains { path == $0 || path.hasPrefix($0 + "/") } }
        while let (path, deep) = pending.popLast() {
            try Task.checkCancellation()
            guard !isExcluded(path) else { continue }
            let folder = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
            let listing: FolderReader.Listing
            do {
                listing = try FolderReader.list(folder)
            } catch {
                // Gone is an answer; unreadable is not.
                if FolderReader.isPermissionError(error) { unreadable.insert(path) }
                continue
            }
            for url in listing.files {
                let relative = path.isEmpty ? url.lastPathComponent : path + "/" + url.lastPathComponent
                guard accepts(url, relative) else { continue }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                files.append(ScannedFile(
                    url: url, relativePath: relative, volumeUUID: volume, fileID: UInt64(info.st_ino), size: Int64(info.st_size),
                    mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)))
            }
            if deep { pending += listing.folders.map { (path.isEmpty ? $0.lastPathComponent : path + "/" + $0.lastPathComponent, true) } }
        }
        return (files, unreadable)
    }

    /// Folders that are no longer there take their whole tree with them.
    private static func resolved(_ dirty: DirtyFolders, root: URL) -> DirtyFolders {
        guard !dirty.isAll else { return .all }
        var result = dirty
        for folder in dirty.folders where !folder.isEmpty && !FileManager.default.fileExists(atPath: root.appendingPathComponent(folder).path) {
            result.folders.remove(folder)
            result.trees.insert(folder)
        }
        result.normalize()
        return result
    }

    // MARK: Plans

    /// Looks at a folder source (design §12.2–12.4). Reads folders, file
    /// attributes and, for files that changed, their tags; writes nothing.
    /// `roots`: where every reachable folder source is now, this one included.
    public func planSync(source id: String, roots: [String: URL], dirty: DirtyFolders = .all, reader: some SyncReader) async throws -> SyncPlan {
        guard let root = roots[id] else { throw SyncError.rootMissing }
        do { _ = try FileManager.default.contentsOfDirectory(atPath: root.path) } catch {
            throw FolderReader.isPermissionError(error) ? SyncError.rootUnreadable : SyncError.rootMissing
        }
        let map = try syncMap(roots: roots)
        let excluded = map.roots.first { $0.id == id }?.excluded ?? []
        let dirty = Self.resolved(dirty, root: root)
        let known = try await pool.read { db in
            try Self.known(db, column: "ml.relative_path", filter: "ml.source_id = ? AND ml.relative_path IS NOT NULL AND NOT \(Self.isConverted)",
                           arguments: [id], dirty: dirty)
        }.filter { !map.isExcluded($0.path, in: excluded) }
        let knownPaths = Set(known.map(\.path))
        var sheets: Set<String> = []
        var (listing, unreadable) = try Self.list(root, dirty: dirty, excluded: excluded) { url, path in
            if url.pathExtension.lowercased() == "cue" { sheets.insert(path) }
            return knownPaths.contains(path) || reader.isImportable(url)
        }
        for index in listing.indices { listing[index].sourceID = id }

        var plan = SyncPlan()
        let changes = try await SyncClassifier.classify(listing: listing, known: known, unreadable: unreadable, environment: environment(map, reader: reader))
        try sort(changes, into: &plan, source: id, map: map)
        plan.foundCount = listing.count { knownPaths.contains($0.relativePath) } + plan.changes.count {
            if case .moved(_, let place, _) = $0 { place.sourceID == id } else { false }
        }
        plan.knownCount = known.count
        plan.liftedRules = try goneRules(volumes: map.volumes)
        try await finish(&plan, source: id, map: map, dirty: dirty, reader: reader)
        plan.splitCandidates = try splitCandidates(sheets: sheets, listing: listing, known: known, source: id)
        return plan
    }

    private func goneRules(volumes: [String: URL]) throws -> [String] {
        try pool.read { try Row.fetchAll($0, sql: "SELECT id, volume_uuid, file_id, last_known_path FROM ignore_rule") }.compactMap { row in
            VolumeFiles.isGone(path: row["last_known_path"], volume: row["volume_uuid"], fileID: row["file_id"], volumes: volumes) ? row["id"] : nil
        }
    }

    private func splitCandidates(sheets: Set<String>, listing: [ScannedFile], known: [KnownLocation],
                                 source: String) throws -> [(file: ScannedFile, match: ImportMatch)] {
        guard !sheets.isEmpty else { return [] }
        return try pool.read { db in
            let used = try Set(String.fetchAll(db, sql: "SELECT relative_path FROM media_companion WHERE role = 'cue' AND source_id = ? AND relative_path IS NOT NULL",
                                               arguments: [source]))
            let folders = Set(sheets.subtracting(used).map { ($0 as NSString).deletingLastPathComponent })
            guard !folders.isEmpty else { return [] }
            let whole = Dictionary(known.filter { !$0.isProgram }.map { ($0.path, $0.assetID) }) { first, _ in first }
            let files = listing.compactMap { file -> (ScannedFile, String)? in
                guard folders.contains((file.relativePath as NSString).deletingLastPathComponent), let asset = whole[file.relativePath] else { return nil }
                return (file, asset)
            }
            let matches = try Self.importMatches(db, assets: Set(files.map(\.1)))
            return files.compactMap { file, asset in matches[asset].map { (file, $0) } }
        }
    }

    /// Looks at the songs that are not found by listing a folder source:
    /// files chosen one by one, files that left their source, and audio
    /// made from an NCM file or a movie. One `stat` each.
    /// `folders`: only the files directly in these.
    public func planLooseFiles(roots: [String: URL], folders: Set<String>? = nil, reader: some SyncReader) async throws -> SyncPlan {
        let map = try syncMap(roots: roots)
        let rows = try await pool.read { db in
            try Row.fetchAll(db, sql: """
                \(Self.knownSQL) LEFT JOIN source s ON s.id = ml.source_id
                WHERE ml.kind = 'referenced' AND (ml.source_id IS NULL OR s.kind = 'file' OR \(Self.isConverted))
                """).map(Self.known)
        }
        let probe = environment(map, reader: reader)
        var plan = SyncPlan()
        for old in rows {
            try Task.checkCancellation()
            guard let path = old.lastKnownPath, folders?.contains((path as NSString).deletingLastPathComponent) ?? true else { continue }
            let url = URL(fileURLWithPath: path)
            /// The same place in the library, at another file.
            func file(_ url: URL, _ stat: ImportFileStat) -> ScannedFile {
                let isOwnName = old.path == (path as NSString).lastPathComponent
                return ScannedFile(url: url, sourceID: old.sourceID, relativePath: isOwnName ? url.lastPathComponent : old.path, volumeUUID: stat.volumeUUID,
                                   fileID: UInt64(bitPattern: stat.fileID), size: stat.size, mtimeNs: stat.mtimeNs)
            }
            if let stat = ImportFileStat.of(url) {
                if old.isFile(stat) || old.hasContent(of: stat) {
                    if !old.hasContent(of: stat) { plan.changes.append(.changed(old, file(url, stat))) }
                    else if !old.isFile(stat) { plan.changes.append(.identified(old, file(url, stat))) }
                    else if old.availability != "available" { plan.changes.append(.restored(old)) }
                    continue
                }
                if let audio = await probe.probe(url), old.hasFormat(audio.format),
                   abs(audio.durationMs - old.durationMs) <= 1000 {
                    plan.changes.append(.changed(old, file(url, stat)))
                    continue
                }
            }
            if var place = map.locate(old) {
                // A converted song stays with its original in the source.
                let isConverted = old.sourceID != nil && old.path != (path as NSString).lastPathComponent
                if place.sourceID == nil || isConverted { place = file(place.url, place.stat) }
                plan.changes.append(.moved(old, to: place, contentChanged: !old.hasContent(of: place.stat)))
            } else if let volume = old.volumeUUID, !volume.isEmpty, map.volumes[volume] == nil {
                if old.availability != "volumeUnavailable" { plan.changes.append(.unavailable(old, "volumeUnavailable")) }
            } else if old.availability != "missing" {
                plan.changes.append(.missing(old, pathTaken: false))
            }
        }
        try await finish(&plan, source: nil, map: map, dirty: nil, reader: reader)
        return plan
    }

    /// A managed library's own copies: nothing but the app should touch
    /// them, so files the library does not know are passed over (design §12.7).
    public func planManagedMedia(dirty: DirtyFolders = .all, reader: some SyncReader) async throws -> SyncPlan {
        let root = media.root
        guard FileManager.default.fileExists(atPath: root.path) else { throw SyncError.rootMissing }
        let dirty = Self.resolved(dirty, root: root)
        let known = try await pool.read { db in
            try Self.known(db, column: "ml.managed_path", filter: "ml.kind = 'managed' AND ml.managed_path IS NOT NULL", arguments: [], dirty: dirty)
        }
        let knownPaths = Set(known.map(\.path))
        let (listing, unreadable) = try Self.list(root, dirty: dirty, excluded: []) { _, path in knownPaths.contains(path) }
        let nowhere = SyncEnvironment(byFile: { _, _ in nil }, locate: { _ in nil }, isInPlace: { _ in false }, missing: { _ in [] },
                                      probe: { await reader.probe($0) })
        var plan = SyncPlan()
        plan.changes = try await SyncClassifier.classify(listing: listing, known: known, unreadable: unreadable, environment: nowhere).compactMap {
            switch $0 {
            case .new: nil
            // A managed file has one place; it stays named there.
            case .missing(let old, _): old.availability == "missing" ? nil : .missing(old, pathTaken: false)
            default: $0
            }
        }
        plan.foundCount = listing.count
        try await finish(&plan, source: nil, map: SyncMap(roots: [], volumes: [:]), dirty: nil, reader: reader)
        return plan
    }

    /// The user pointed at the file a song plays from now. `foundCount` is 0
    /// when it does not look like the same recording: ask before applying.
    public func planRelocation(track id: String, to url: URL, roots: [String: URL], reader: some SyncReader) async throws -> SyncPlan {
        guard let old = try await pool.read({ db in
            try Row.fetchOne(db, sql: """
                \(Self.knownSQL) WHERE ml.media_asset_id = (SELECT media_asset_id FROM track WHERE id = ?) AND ml.kind = 'referenced' AND ml.is_primary = 1
                """, arguments: [id]).map(Self.known)
        }) else { throw CommandError.notFound(id) }
        let map = try syncMap(roots: roots)
        guard let path = VolumeFiles.realPath(url), var place = map.place(path) else { throw CommandError.invalid("no file at \(url.path)") }
        let single = try await pool.read { db in
            try old.sourceID.map { try Bool.fetchOne(db, sql: "SELECT 1 FROM source WHERE id = ? AND kind = 'file'", arguments: [$0]) == true } ?? false
        }
        // A file chosen on its own stays its own source.
        if place.sourceID == nil, single { place.sourceID = old.sourceID; place.relativePath = url.lastPathComponent }
        var plan = SyncPlan()
        let same = old.hasContent(of: place.stat)
        if same {
            plan.foundCount = 1
        } else if let audio = await reader.probe(url), abs(audio.durationMs - old.durationMs) <= 1000 || (old.isProgram && audio.durationMs + 1000 >= old.durationMs) {
            plan.foundCount = 1
        }
        plan.changes = [.moved(old, to: place, contentChanged: !same)]
        try await finish(&plan, source: nil, map: map, dirty: nil, reader: reader)
        return plan
    }

    private func environment(_ map: SyncMap, reader: some SyncReader) -> SyncEnvironment {
        var missing: [Int64: [KnownLocation]]?
        return SyncEnvironment(
            byFile: { volume, fileID in
                try self.pool.read { db in
                    try Row.fetchOne(db, sql: "\(Self.knownSQL) WHERE ml.volume_uuid = ? AND ml.file_id = ? AND ml.kind = 'referenced' AND NOT coalesce(\(Self.isConverted), 0) LIMIT 1",
                                     arguments: [volume, fileID]).map(Self.known)
                }
            },
            locate: map.locate,
            isInPlace: { old in map.url(of: old).flatMap(ImportFileStat.of).map(old.isFile) ?? false },
            missing: { size in
                if missing == nil {
                    missing = Dictionary(grouping: try self.pool.read { db in
                        try Row.fetchAll(db, sql: "\(Self.knownSQL) WHERE ml.availability = 'missing' AND ml.kind = 'referenced' AND NOT coalesce(\(Self.isConverted), 0)")
                            .map(Self.known)
                    }, by: \.size)
                }
                return missing?[size] ?? []
            },
            probe: { await reader.probe($0) })
    }

    /// New files are looked up as an import does: known ones are dropped,
    /// and an original that moved takes its song's place along.
    private func sort(_ changes: [SyncChange], into plan: inout SyncPlan, source: String, map: SyncMap) throws {
        var fresh: [ScannedFile] = []
        for change in changes {
            if case .new(let file) = change { fresh.append(file) } else { plan.changes.append(change) }
        }
        guard !fresh.isEmpty else { return }
        /// Songs whose place another file has taken: the path names them
        /// until the plan is applied.
        let vacated = Set(plan.changes.compactMap { change -> String? in
            switch change {
            case .moved(let old, _, _), .missing(let old, pathTaken: true): old.assetID
            default: nil
            }
        })
        let lookup = try importLookup(fresh, origins: try importOrigins())
        for (index, file) in fresh.enumerated() {
            guard let match = lookup.matches[index], match.reason != .location || !vacated.contains(match.assetID) else {
                if lookup.ignored.contains(index) { plan.ignoredCount += 1 } else { plan.newFiles.append(file) }
                continue
            }
            guard match.reason == .origin, let location = try pool.read({ db in
                try Row.fetchOne(db, sql: "\(Self.knownSQL) WHERE ml.media_asset_id = ? AND ml.source_id = ? AND \(Self.isConverted)", arguments: [match.assetID, source]).map(Self.known)
            }), location.path != file.relativePath, let root = map.roots.first(where: { $0.id == source }),
                  !FileManager.default.fileExists(atPath: root.url.appendingPathComponent(location.path).path) else { continue }
            plan.originals.append((location, file))
        }
    }

    private struct Companion: FetchableRecord, Sendable {
        var asset: String, role: String, source: String?, path: String?, bookmark: Data?, size: Int64, mtimeNs: Int64, isManaged: Bool
        var audioSource: String?, audioPath: String?, audioLastPath: String?

        init(row: Row) {
            (asset, role, source, path, bookmark) = (row["media_asset_id"], row["role"], row["source_id"], row["relative_path"], row["file_bookmark"])
            (size, mtimeNs, isManaged) = (row["size"] ?? -1, row["mtime_ns"] ?? 0, (row["managed_path"] as String?) != nil)
            (audioSource, audioPath, audioLastPath) = (row["audio_source"], row["audio_path"], row["audio_last"])
        }
    }

    /// Companions (CUE sheets, WavPack corrections), then the tags of what
    /// changed, then the bookmarks of files found elsewhere.
    private func finish(_ plan: inout SyncPlan, source: String?, map: SyncMap, dirty: DirtyFolders?, reader: some SyncReader) async throws {
        var audio: [String: URL] = [:]
        var reread: Set<String> = []
        for change in plan.changes {
            switch change {
            case .changed(let old, let file):
                audio[old.assetID] = file.url
                reread.insert(old.assetID)
            case .moved(let old, let file, let contentChanged):
                audio[old.assetID] = file.url
                if contentChanged { reread.insert(old.assetID) }
                if file.sourceID == nil || !old.isFile(file.stat) { plan.bookmarks[old.id] = FileBookmark.make(file.url) }
            case .identified(let old, let file):
                plan.bookmarks[old.id] = FileBookmark.make(file.url)
            case .restored, .new, .missing, .unavailable: break
            }
        }

        let moved = Set(audio.keys)
        let companions = try await pool.read { db in
            try Companion.fetchAll(db, sql: """
                SELECT c.*, ml.source_id AS audio_source, ml.relative_path AS audio_path, ml.last_known_path AS audio_last
                FROM media_companion c JOIN media_location ml ON ml.media_asset_id = c.media_asset_id AND ml.is_primary = 1
                WHERE c.media_asset_id IN (SELECT value FROM json_each(?)) OR (? IS NOT NULL AND c.source_id = ?)
                """, arguments: [EffectiveMetadata.jsonArray(Array(moved)), source, source])
        }
        for row in companions where !row.isManaged {
            if !moved.contains(row.asset), let dirty, let path = row.path, !dirty.contains(path) { continue }
            let root = map.roots.first { $0.id == row.source }
            var url = row.path.flatMap { path in root.map { $0.url.appendingPathComponent(path) } }
                ?? row.bookmark.flatMap { data in
                    var isStale = false
                    return try? URL(resolvingBookmarkData: data, options: [.withoutUI], bookmarkDataIsStale: &isStale)
                }
            var stat = url.flatMap(ImportFileStat.of)
            var place = (source: row.source, path: row.path)
            if stat == nil, let beside = audio[row.asset], let name = url?.lastPathComponent ?? row.path.map({ ($0 as NSString).lastPathComponent }) {
                // It went along with the audio.
                let now = beside.deletingLastPathComponent().appendingPathComponent(name)
                stat = ImportFileStat.of(now)
                url = now
                if let found = VolumeFiles.realPath(now).flatMap(map.place) { place = (found.sourceID, found.sourceID == nil ? nil : found.relativePath) }
            }
            guard let url, let stat else { continue }
            let same = stat.size == row.size && abs(stat.mtimeNs - row.mtimeNs) <= 1_000_000
            guard !same || place.path != row.path || place.source != row.source else { continue }
            plan.companions.append(.init(assetID: row.asset, role: row.role, sourceID: place.source, relativePath: place.path,
                                         bookmark: FileBookmark.make(url), stat: stat))
            if !same, row.role == "cue" {
                reread.insert(row.asset)
                if audio[row.asset] == nil {
                    audio[row.asset] = row.audioPath.flatMap { path in map.roots.first { $0.id == row.audioSource }.map { $0.url.appendingPathComponent(path) } }
                        ?? row.audioLastPath.map { URL(fileURLWithPath: $0) }
                }
            }
        }

        for (asset, url) in audio where reread.contains(asset) {
            try Task.checkCancellation()
            let request = try await pool.read { db -> SyncReadRequest in
                let preferences = LJ((try String.fetchOne(db, sql: "SELECT segment_preferences FROM media_asset WHERE id = ?", arguments: [asset]))
                    .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) })
                let tracks = try Row.fetchAll(db, sql: """
                    SELECT id, segment_index, segment_start, segment_length, segment_timescale, segment_area FROM track WHERE media_asset_id = ?
                    ORDER BY segment_index, id
                    """, arguments: [asset])
                return SyncReadRequest(assetID: asset, url: url, tracks: tracks.map { row in
                    let index: Int? = row["segment_index"]
                    return (row["id"], index.map {
                        ImportedSegment(index: $0, start: row["segment_start"] ?? 0, length: row["segment_length"] ?? 0, timescale: row["segment_timescale"] ?? 1,
                                        area: (row["segment_area"] as String?).flatMap(Int.init))
                    })
                }, preferredArea: preferences["area"].int, preferredCue: preferences["cue"].string)
            }
            do {
                if let reading = try await reader.read(request, in: self) { plan.readings[asset] = reading }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Still being written: its next event, or the next look, tells.
                plan.changes.removeAll {
                    switch $0 {
                    case .changed(let old, _): old.assetID == asset
                    default: false
                    }
                }
                plan.companions.removeAll { $0.assetID == asset }
            }
        }
    }
}
