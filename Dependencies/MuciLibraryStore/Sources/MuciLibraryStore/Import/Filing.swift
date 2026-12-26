import Darwin
import Foundation
import GRDB

// Bringing chosen files into one folder source before they are imported
// (design §9.5). The files are placed first and the rows follow; until they
// do, a `file_import` operation knows how to take every step back, so that a
// file is always either where it was or where its song says it is.

public enum FilingError: Error, Equatable {
    /// The folder is away or cannot be written: nothing else can be filed.
    case folderUnavailable
    /// The disk of the folder is full, which need not be the library's.
    case insufficientSpace
    /// Another file has the name, and this one must keep its own.
    case nameTaken(String)
}

/// The folder source chosen files are brought into.
public struct FilingFolder: Sendable, Equatable {
    public var sourceID: String
    public var root: URL

    public init(sourceID: String, root: URL) {
        self.sourceID = sourceID
        self.root = root
    }
}

/// Files that go to one folder under one name: a song and what is named
/// after it. A taken name gets a number, the same one for all of them.
public struct FilingGroup: Sendable {
    /// Below the root of the source; empty for the root itself.
    public var folder: String
    /// The first one gives the name.
    public var files: [URL]
    /// Stay where they are even when files are moved: others need them too.
    public var copied: Set<URL>
    /// Named by another file (a CUE sheet).
    public var keepsNames: Bool

    public init(folder: String, files: [URL], copied: Set<URL> = [], keepsNames: Bool = false) {
        self.folder = folder
        self.files = files
        self.copied = copied
        self.keepsNames = keepsNames
    }
}

/// Files in the folder, waiting for their rows.
public struct FiledMedia: Sendable {
    public struct File: Sendable, Equatable {
        enum Way: Sendable { case renamed, copied, existing }
        public let from: URL
        public let url: URL
        /// Below the root of the source.
        public let relativePath: String
        public let stat: ImportFileStat
        let way: Way
        let original: FileIdentity
        /// Goes to the Trash once the rows are written.
        let leaves: Bool
        /// The folder already had this very file.
        public var wasThere: Bool { way == .existing }
    }

    public let operationID: String
    public let folder: FilingFolder
    public let files: [File]
    /// The song these files already belong to.
    public var song: FiledSong?

    public func file(from url: URL) -> File? { files.first { $0.from == url } }

    public func scanned(_ file: File) -> ScannedFile {
        ScannedFile(url: file.url, sourceID: folder.sourceID, relativePath: file.relativePath, volumeUUID: file.stat.volumeUUID,
                    fileID: UInt64(bitPattern: file.stat.fileID), size: file.stat.size, mtimeNs: file.stat.mtimeNs)
    }
}

/// A song of the library whose file is now in the folder.
public struct FiledSong: Sendable {
    public var locationID: String
    public var trackIDs: [String]
    /// Where it plays from now.
    public var place: ImportedLocation
    public var companions: [ImportedCompanion]
    /// The NCM file it was converted from, where that is now.
    public var converted: (path: String, stat: ImportFileStat)?

    public init(locationID: String, trackIDs: [String], place: ImportedLocation, companions: [ImportedCompanion] = [],
                converted: (path: String, stat: ImportFileStat)? = nil) {
        self.locationID = locationID
        self.trackIDs = trackIDs
        self.place = place
        self.companions = companions
        self.converted = converted
    }
}

/// A song that plays from outside every folder source, with its files.
public struct FilingSubject: Sendable {
    public var match: ImportMatch
    public var locationID: String
    /// What plays.
    public var file: URL
    /// The NCM file or movie that was made from, while it is there.
    public var original: URL?
    public var videoSource: String?
}

/// Which songs a file several of them use is there for.
public struct SharedFileUse: Codable, Sendable, Equatable {
    var sourceID: String
    /// Below the root of the source; nil: every song below `folder`.
    var songs: [String]?
    var folder: String

    public init(sourceID: String, songs: [String]?, folder: String) {
        self.sourceID = sourceID
        self.songs = songs
        self.folder = folder
    }
}

struct FilingPayload: Codable {
    struct File: Codable {
        var from: String
        var to: String
        var identity: FileIdentity
        var isCopy: Bool
    }
    var root: String
    /// Copies being written, below the root.
    var staging: String?
    var files: [File]
    var use: SharedFileUse?
}

extension LibraryStore {
    static let filingKind = "file_import"

    // MARK: Placing

    /// Moves or copies files into the folder. On the folder's own disk a
    /// move only renames; anything else is copied and checked, and the
    /// originals wait for the rows. A file that is there already with the
    /// same content is used as it is; no file is ever replaced.
    /// `song`: the media the first file belongs to.
    public func placeFiled(_ groups: [FilingGroup], in folder: FilingFolder, isMove: Bool, song: String? = nil) throws -> FiledMedia {
        try place(groups, in: folder, isMove: isMove, song: song, use: nil)
    }

    /// Copies a file that several songs use (a CUE sheet, a folder's cover).
    /// `settleSharedFile` decides about it when the import is over.
    public func placeShared(_ file: URL, at path: String, in folder: FilingFolder, use: SharedFileUse) throws -> FiledMedia {
        try place([FilingGroup(folder: path, files: [file], keepsNames: true)], in: folder, isMove: false, song: nil, use: use)
    }

    private func place(_ groups: [FilingGroup], in folder: FilingFolder, isMove: Bool, song: String?, use: SharedFileUse?) throws -> FiledMedia {
        guard Self.isWritableFolder(folder.root) else { throw FilingError.folderUnavailable }
        do {
            return try placeFiles(groups, in: folder, isMove: isMove, song: song, use: use)
        } catch let error where !(error is DatabaseError) && !(error is FilingError) {
            guard Self.isWritableFolder(folder.root) else { throw FilingError.folderUnavailable }
            if LibraryStoreError.isOutOfSpace(error) { throw FilingError.insufficientSpace }
            throw error
        }
    }

    private func placeFiles(_ groups: [FilingGroup], in folder: FilingFolder, isMove: Bool, song: String?, use: SharedFileUse?) throws -> FiledMedia {
        struct Step {
            var from: URL
            var path: String
            var way: FiledMedia.File.Way
            var original: FileIdentity
            var leaves: Bool
            var staged: URL?
        }
        let id = UUID().uuidString, stagingName = ".kmgccc-filing-\(id)"
        let staging = folder.root.appendingPathComponent(stagingName, isDirectory: true)
        let device = Self.device(of: folder.root)
        var steps: [Step] = []
        for (index, group) in groups.enumerated() {
            for (from, path, isThere) in try chooseNames(for: group, in: folder, song: index == 0 ? song : nil) {
                guard let original = FileIdentity.of(from) else { throw CocoaError(.fileReadNoSuchFile) }
                let moves = isMove && !group.copied.contains(from)
                let renames = moves && Self.device(of: from) == device && access(from.deletingLastPathComponent().path, W_OK) == 0
                let way: FiledMedia.File.Way = isThere ? .existing : renames ? .renamed : .copied
                steps.append(Step(from: from, path: path, way: way, original: original, leaves: moves && way != .renamed))
            }
        }

        func target(_ step: Step) -> URL { folder.root.appendingPathComponent(step.path) }
        var payload = FilingPayload(root: folder.root.path, staging: nil, files: [], use: use)
        func plan() throws {
            payload.files = try steps.filter { $0.way != .existing }.map { step in
                let identity = try step.staged.map { url in
                    guard let identity = FileIdentity.of(url) else { throw CocoaError(.fileReadNoSuchFile) }
                    return identity
                } ?? step.original
                return .init(from: step.from.path, to: target(step).path, identity: identity, isCopy: step.way == .copied)
            }
        }
        do {
            if steps.contains(where: { $0.way == .copied }) {
                payload.staging = stagingName
                try pool.write { db in try insertOperation(db, id: id, kind: Self.filingKind, payload: payload) }
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                for index in steps.indices where steps[index].way == .copied {
                    let copy = staging.appendingPathComponent(String(index))
                    if try !ManagedMediaArea.copyChecked(steps[index].from, to: copy).cloned { try? Self.fullFsync(copy) }
                    steps[index].staged = copy
                }
                try plan()
                let text = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
                try pool.write { db in
                    try db.execute(sql: "UPDATE pending_file_operation SET payload = ?, updated_at = ? WHERE id = ?", arguments: [text, Self.nowMs(), id])
                }
            } else if steps.contains(where: { $0.way == .renamed }) {
                try plan()
                try pool.write { db in try insertOperation(db, id: id, kind: Self.filingKind, payload: payload) }
            }
            for step in steps where step.way != .existing {
                try FileManager.default.createDirectory(at: target(step).deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.renameExclusively(step.staged ?? step.from, to: target(step))
            }
            if payload.staging != nil { try? FileManager.default.removeItem(at: staging) }
            let files = try steps.map { step in
                guard let stat = ImportFileStat.of(target(step)) else { throw CocoaError(.fileReadNoSuchFile) }
                return FiledMedia.File(from: step.from, url: target(step), relativePath: step.path, stat: stat, way: step.way,
                                       original: step.original, leaves: step.leaves)
            }
            return FiledMedia(operationID: id, folder: folder, files: files)
        } catch {
            if takeBack(payload) { try? finishOperation(id) }
            throw error
        }
    }

    /// The first name, plain or numbered, that none of the group's files
    /// finds taken by something else.
    private func chooseNames(for group: FilingGroup, in folder: FilingFolder, song: String?) throws -> [(from: URL, path: String, isThere: Bool)] {
        guard let main = group.files.first else { return [] }
        let stem = main.deletingPathExtension().lastPathComponent
        func named(_ file: URL, _ number: Int) -> String {
            let old = file.lastPathComponent
            let rest = old.hasPrefix(stem) ? String(old.dropFirst(stem.count)) : file.pathExtension.isEmpty ? "" : "." + file.pathExtension
            let name = (number == 1 ? stem : "\(stem) \(number)") + rest
            return group.folder.isEmpty ? name : group.folder + "/" + name
        }
        numbers: for number in 1...(group.keepsNames ? 1 : 1_000) {
            var result: [(from: URL, path: String, isThere: Bool)] = []
            for file in group.files {
                let path = named(file, number), target = folder.root.appendingPathComponent(path)
                var info = stat()
                let isThere = lstat(target.path, &info) == 0
                if isThere {
                    guard Self.isSameContent(file, target) else { continue numbers }
                    // The very same file, but another song's: both stay.
                    if file == main, let song, try isUsed(path, in: folder.sourceID, byOtherThan: song) { continue numbers }
                }
                result.append((file, path, isThere))
            }
            return result
        }
        throw FilingError.nameTaken(main.lastPathComponent)
    }

    private func isUsed(_ path: String, in source: String, byOtherThan asset: String) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT 1 FROM media_location WHERE source_id = ? AND relative_path = ? AND media_asset_id != ?",
                              arguments: [source, path, asset]) == true
        }
    }

    /// Both files have the same bytes. Only files of one size are read.
    public static func isSameContent(_ file: URL, _ other: URL) -> Bool {
        guard let size = ImportFileStat.of(file)?.size, size == ImportFileStat.of(other)?.size else { return false }
        guard let digest = HashFileArea.hashFile(file) else { return false }
        return digest == HashFileArea.hashFile(other)
    }

    public static func isWritableFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue && access(url.path, W_OK) == 0
    }

    private static func device(of url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    private static func renameExclusively(_ from: URL, to: URL) throws {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        var code = errno
        // Some file systems know only the plain rename.
        if code == ENOTSUP || code == EINVAL {
            var info = stat()
            if lstat(to.path, &info) == 0 { code = EEXIST } else if rename(from.path, to.path) == 0 { return } else { code = errno }
        }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    // MARK: Taking back

    /// Undoes `placeFiled` for files whose rows will not be written.
    public func undoFiling(_ filed: FiledMedia) {
        guard let text = try? pool.read({ db in
            try String.fetchOne(db, sql: "SELECT payload FROM pending_file_operation WHERE id = ? AND kind = ?", arguments: [filed.operationID, Self.filingKind])
        }), let payload = try? JSONDecoder().decode(FilingPayload.self, from: Data(text.utf8)) else { return }
        if takeBack(payload) { try? finishOperation(filed.operationID) }
    }

    /// False while the folder's disk is away: the next opening tries again.
    /// A file that is no longer the one recorded is left alone; the next
    /// look at the source finds it where it is.
    func takeBack(_ payload: FilingPayload) -> Bool {
        let files = FileManager.default, root = URL(fileURLWithPath: payload.root)
        guard files.fileExists(atPath: root.path) else { return false }
        if let staging = payload.staging { try? files.removeItem(at: root.appendingPathComponent(staging)) }
        for file in payload.files.reversed() {
            let from = URL(fileURLWithPath: file.from), to = URL(fileURLWithPath: file.to)
            guard file.identity.matches(FileIdentity.of(to)) else { continue }
            if file.isCopy {
                // Without its original the copy is all there is.
                guard files.fileExists(atPath: from.path) else { continue }
                try? files.removeItem(at: to)
            } else {
                try? files.createDirectory(at: from.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Self.renameExclusively(to, to: from)
            }
            Self.removeEmptyFolders(from: to.deletingLastPathComponent(), below: root)
        }
        return true
    }

    /// `folder` and those above it, up to but without `root`, while they are empty.
    static func removeEmptyFolders(from folder: URL, below root: URL) {
        var folder = folder
        while folder.path.hasPrefix(root.path + "/"), rmdir(folder.path) == 0 { folder.deleteLastPathComponent() }
    }

    /// At opening: an import that stopped before its rows were written, and
    /// shared files nobody decided about.
    func compensateFiling(_ id: String, payload: FilingPayload, into result: inout FileOperationRecovery) throws {
        if let use = payload.use, try isUsed(use) {
            if let staging = payload.staging { try? FileManager.default.removeItem(atPath: payload.root + "/" + staging) }
            try finishOperation(id)
            result.completed.append(id)
        } else if takeBack(payload) {
            try finishOperation(id)
            result.failed.append(id)
        } else {
            result.waiting.append(id)
        }
    }

    // MARK: Afterwards

    /// Inside the transaction that imports the files: the operation is
    /// done, and a song the library had plays from its new place.
    func confirmFiling(_ db: Database, _ filed: FiledMedia, context: inout CommandContext) throws {
        try db.execute(sql: "DELETE FROM pending_file_operation WHERE id = ?", arguments: [filed.operationID])
        guard let song = filed.song else { return }
        guard let old = try Row.fetchOne(db, sql: "\(Self.knownSQL) WHERE ml.id = ?", arguments: [song.locationID]).map(Self.known) else {
            throw CommandError.notFound(song.locationID)
        }
        let place = song.place, stat = place.stat
        var plan = SyncPlan()
        plan.changes = [.moved(old, to: ScannedFile(
            url: URL(fileURLWithPath: place.path), sourceID: place.sourceID, relativePath: place.relativePath ?? "", volumeUUID: stat.volumeUUID,
            fileID: UInt64(bitPattern: stat.fileID), size: stat.size, mtimeNs: stat.mtimeNs), contentChanged: false)]
        plan.bookmarks[old.id] = place.bookmark
        plan.companions = song.companions.map { companion in
            let place = companion.location
            return .init(assetID: old.assetID, role: companion.role, sourceID: place.sourceID, relativePath: place.relativePath,
                         bookmark: place.bookmark, stat: place.stat)
        }
        try apply(db, plan, context: &context)
        try db.execute(sql: "UPDATE media_location SET video_source = ? WHERE id = ?", arguments: [place.videoSource, old.id])
        if let converted = song.converted {
            try db.execute(sql: "UPDATE conversion_record SET source_path = ?, source_identity = ? WHERE output_media_asset_id = ?",
                           arguments: [converted.path, Self.originJSON(path: converted.path, stat: converted.stat), old.assetID])
        }
    }

    /// After that transaction: originals that were copied go to the Trash.
    /// Returns how many could not and stay.
    func trashOriginals(of filed: [FiledMedia], jobID: String) -> Int {
        let files = filed.flatMap(\.files).filter(\.leaves)
        guard !files.isEmpty else { return 0 }
        // The rows reach the disk before an original leaves its place (§9.6).
        guard (try? durableWrite({ db in try db.execute(sql: "UPDATE background_job SET kind = kind WHERE id = ?", arguments: [jobID]) })) != nil else {
            return files.count
        }
        return files.count { !trashOriginal($0) }
    }

    /// Moves the original of a file in the folder to the Trash, unless
    /// another file has taken its place.
    @discardableResult
    public func trashOriginal(_ file: FiledMedia.File) -> Bool {
        guard let current = FileIdentity.of(file.from) else { return true }
        guard file.original.matches(current), FileManager.default.fileExists(atPath: file.url.path) else { return false }
        return (try? FileManager.default.trashItem(at: file.from, resultingItemURL: nil)) != nil
    }

    private func isUsed(_ use: SharedFileUse) throws -> Bool {
        try pool.read { db in
            if let songs = use.songs {
                return try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM media_location WHERE source_id = ? AND relative_path IN (SELECT value FROM json_each(?)))
                    """, arguments: [use.sourceID, EffectiveMetadata.jsonArray(songs)]) ?? false
            }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM media_location WHERE source_id = ?1 AND substr(relative_path, 1, length(?2) + 1) = ?2 || '/')
                """, arguments: [use.sourceID, use.folder]) ?? false
        }
    }

    /// Keeps a shared file that a song of the library uses, and removes the
    /// copy otherwise. Returns whether it is used.
    public func settleSharedFile(_ filed: FiledMedia, use: SharedFileUse) throws -> Bool {
        guard try isUsed(use) else {
            undoFiling(filed)
            return false
        }
        try finishOperation(filed.operationID)
        return true
    }

    // MARK: Songs outside the folders

    /// What the library knows about one file, by its place or identity.
    public func importMatch(at file: ScannedFile) throws -> ImportMatch? {
        try importLookup([file], origins: ImportOrigins()).matches[0]
    }

    /// The files of a song that no folder source holds; nil when one does.
    /// `file`: the one that was chosen, when the song has several places.
    public func filingSubject(_ match: ImportMatch, at file: ScannedFile? = nil) throws -> FilingSubject? {
        let (rows, converted) = try pool.read { db in
            (try Row.fetchAll(db, sql: """
                SELECT ml.id, ml.last_known_path, ml.volume_uuid, ml.file_id, ml.video_source, s.kind AS source_kind
                FROM media_location ml LEFT JOIN source s ON s.id = ml.source_id
                WHERE ml.media_asset_id = ? AND ml.kind = 'referenced' ORDER BY ml.is_primary DESC, ml.id
                """, arguments: [match.assetID]),
             try String.fetchOne(db, sql: "SELECT source_path FROM conversion_record WHERE output_media_asset_id = ? LIMIT 1", arguments: [match.assetID]))
        }
        func exists(_ path: String?) -> Bool { path.map { ImportFileStat.of(URL(fileURLWithPath: $0)) != nil } ?? false }
        guard !rows.contains(where: { ($0["source_kind"] as String?) == "directory" && exists($0["last_known_path"] as String?) }) else { return nil }
        let chosen = file.flatMap { file in
            rows.first { row in
                (row["last_known_path"] as String?) == file.url.path
                    || (file.volumeUUID != nil && (row["volume_uuid"] as String?) == file.volumeUUID && (row["file_id"] as Int64?) == file.stat.fileID)
            }
        }
        guard let row = chosen ?? rows.first(where: { exists($0["last_known_path"] as String?) }) ?? rows.first,
              let path: String = row["last_known_path"] else { return nil }
        let video: String? = row["video_source"]
        let movie = video.flatMap { LJ(try? JSONSerialization.jsonObject(with: Data($0.utf8)))["path"].string }
        let original = [movie ?? converted].compactMap { $0 }.first { $0 != path && exists($0) }
        return FilingSubject(match: match, locationID: row["id"], file: URL(fileURLWithPath: path), original: original.map { URL(fileURLWithPath: $0) },
                             videoSource: video)
    }

    /// The songs among these that no folder source holds and whose files
    /// are there, each file once.
    public func filingSubjects(tracks: [String]) throws -> [FilingSubject] {
        let matches = try pool.read { db in
            let assets = try String.fetchAll(db, sql: "SELECT DISTINCT media_asset_id FROM track WHERE id IN (SELECT value FROM json_each(?))",
                                             arguments: [EffectiveMetadata.jsonArray(tracks)])
            let known = try Self.importMatches(db, assets: Set(assets))
            return assets.compactMap { known[$0] }
        }
        return try matches.compactMap { try filingSubject($0) }.filter { ImportFileStat.of($0.file) != nil }
    }

    /// Whether any of these songs has a file on this Mac.
    public func hasLocalFiles(tracks: [String]) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                  SELECT 1 FROM json_each(?) ids JOIN track t ON t.id = ids.value
                  JOIN media_location ml ON ml.media_asset_id = t.media_asset_id WHERE ml.kind != 'remote')
                """, arguments: [EffectiveMetadata.jsonArray(tracks)]) ?? false
        }
    }

    /// Whether any of these songs plays from outside every folder source.
    public func hasFilingSubjects(tracks: [String]) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                  SELECT 1 FROM json_each(?) ids JOIN track t ON t.id = ids.value
                  WHERE t.availability = 'available'
                    AND EXISTS (SELECT 1 FROM media_location ml WHERE ml.media_asset_id = t.media_asset_id AND ml.kind = 'referenced')
                    AND NOT EXISTS (SELECT 1 FROM media_location ml JOIN source s ON s.id = ml.source_id
                                    WHERE ml.media_asset_id = t.media_asset_id AND s.kind = 'directory'))
                """, arguments: [EffectiveMetadata.jsonArray(tracks)]) ?? false
        }
    }
}
