import Foundation

/// A place the library plays a file from, as the database knows it.
public struct KnownLocation: Sendable, Equatable {
    public var id: String
    public var assetID: String
    public var sourceID: String?
    /// Below the source's root, or below `Media/` for a managed file.
    public var path: String
    /// Where the file itself was last seen. Audio made from another file
    /// (an NCM file, a movie) lies elsewhere than `path` says.
    public var lastKnownPath: String?
    public var volumeUUID: String?
    public var fileID: Int64?
    public var size: Int64
    public var mtimeNs: Int64
    public var availability: String
    public var format: String?
    public var durationMs: Int64
    public var isProgram: Bool

    public init(id: String, assetID: String = "", sourceID: String? = nil, path: String, lastKnownPath: String? = nil, stat: ImportFileStat,
                availability: String = "available", format: String? = nil, durationMs: Int64, isProgram: Bool = false) {
        self.id = id
        self.assetID = assetID
        self.sourceID = sourceID
        self.path = path
        self.lastKnownPath = lastKnownPath
        volumeUUID = stat.volumeUUID
        fileID = stat.fileID
        size = stat.size
        mtimeNs = stat.mtimeNs
        self.availability = availability
        self.format = format
        self.durationMs = durationMs
        self.isProgram = isProgram
    }

    /// Containers of one family are one format: v1 called the sound of an
    /// .mp4 M4A. An unknown format says nothing.
    func hasFormat(_ other: String?) -> Bool {
        guard let format, let other else { return true }
        func family(_ name: String) -> String {
            switch name.lowercased() {
            case "mp4", "m4a", "m4b", "m4v", "mov": "mp4"
            case "aif", "aiff", "aifc": "aiff"
            case "wav", "wave": "wav"
            case let name: name
            }
        }
        return family(format) == family(other)
    }

    func isFile(_ stat: ImportFileStat) -> Bool {
        guard let fileID, let volumeUUID, !volumeUUID.isEmpty else { return false }
        return fileID == stat.fileID && volumeUUID == stat.volumeUUID
    }

    /// v1 kept times to the millisecond.
    func hasContent(of stat: ImportFileStat) -> Bool {
        size == stat.size && abs(mtimeNs - stat.mtimeNs) <= 1_000_000
    }
}

/// What a look at the folders found, against what the library knows
/// (design §12.4). A file that is where and as it was is not reported.
public enum SyncChange: Sendable, Equatable {
    /// As recorded, and playable again.
    case restored(KnownLocation)
    /// The same file under a new identity: an exFAT volume came back, the
    /// library or its folder was copied to another disk.
    case identified(KnownLocation, ScannedFile)
    /// The same song with new bytes: tags edited in place or saved over.
    case changed(KnownLocation, ScannedFile)
    /// `to` outside every source has no source ID.
    case moved(KnownLocation, to: ScannedFile, contentChanged: Bool)
    case new(ScannedFile)
    /// `pathTaken`: another file lies at its place now.
    case missing(KnownLocation, pathTaken: Bool)
    /// Its folder cannot be read, or its disk is away: the availability to show.
    case unavailable(KnownLocation, String)
}

/// What the classifier asks about files outside the listing.
struct SyncEnvironment {
    /// The location of this file anywhere in the library.
    var byFile: (_ volumeUUID: String, _ fileID: Int64) throws -> KnownLocation?
    /// Where a file that left its place is now: `fsgetpath`, then the
    /// library's sources. `nil`: gone, in the Trash, or left out.
    var locate: (KnownLocation) -> ScannedFile?
    /// The recorded place still holds this very file (a hard link).
    var isInPlace: (KnownLocation) -> Bool
    /// Songs missing anywhere in the library with a file of this size.
    var missing: (_ size: Int64) throws -> [KnownLocation]
    /// Format and length of a file.
    var probe: (URL) async -> (format: String?, durationMs: Int64)?
}

enum SyncClassifier {
    static func classify(listing: [ScannedFile], known: [KnownLocation], unreadable: Set<String> = [],
                         environment: SyncEnvironment) async throws -> [SyncChange] {
        let byPath = Dictionary(known.map { ($0.path, $0) }) { first, _ in first }
        let listingPaths = Set(listing.map(\.relativePath))
        var changes: [SyncChange] = []
        /// Locations with an answer.
        var settled: Set<String> = []
        var pathTaken: Set<String> = []
        var fresh: [ScannedFile] = []

        func isSameAudio(_ old: KnownLocation, _ file: ScannedFile) async -> Bool {
            guard let audio = await environment.probe(file.url) else { return false }
            guard old.hasFormat(audio.format) else { return false }
            // A program's tracks may end before the file does.
            return old.isProgram ? audio.durationMs + 1000 >= old.durationMs : abs(audio.durationMs - old.durationMs) <= 1000
        }

        for file in listing {
            let stat = file.stat
            let here = byPath[file.relativePath]
            if let here, here.isFile(stat) {
                settled.insert(here.id)
                if !here.hasContent(of: stat) {
                    changes.append(.changed(here, file))
                } else if here.availability != "available" {
                    changes.append(.restored(here))
                }
                continue
            }
            if let volume = stat.volumeUUID, let other = try environment.byFile(volume, stat.fileID), other.id != here?.id {
                // On case-insensitive volumes, stat(other.path) succeeds for a
                // case-only rename; `listing` carries the real on-disk spelling.
                let isCaseOnlyRename = other.sourceID == file.sourceID
                    && other.path != file.relativePath
                    && other.path.caseInsensitiveCompare(file.relativePath) == .orderedSame
                    && !listingPaths.contains(other.path)
                // Two names of one file: the library has it once.
                if settled.contains(other.id) || (!isCaseOnlyRename && environment.isInPlace(other)) { continue }
                // File IDs come back on exFAT: a song keeps its length.
                let sameContent = other.hasContent(of: stat)
                var isSame = sameContent
                if !isSame { isSame = await isSameAudio(other, file) }
                if isSame {
                    settled.insert(other.id)
                    changes.append(.moved(other, to: file, contentChanged: !sameContent))
                    if let here { pathTaken.insert(here.id) }
                    continue
                }
            }
            guard let here else { fresh.append(file); continue }
            if here.hasContent(of: stat) {
                settled.insert(here.id)
                changes.append(.identified(here, file))
            } else if await isSameAudio(here, file) {
                settled.insert(here.id)
                changes.append(.changed(here, file))
            } else {
                pathTaken.insert(here.id)
                fresh.append(file)
            }
        }

        // Known files with no answer left their place.
        var gone: [KnownLocation] = []
        for old in known where !settled.contains(old.id) {
            if unreadable.contains(where: { $0.isEmpty || old.path.hasPrefix($0 + "/") }), !pathTaken.contains(old.id) {
                if old.availability != "permissionDenied" { changes.append(.unavailable(old, "permissionDenied")) }
            } else if let place = environment.locate(old), place.relativePath != old.path || place.sourceID != old.sourceID {
                changes.append(.moved(old, to: place, contentChanged: !old.hasContent(of: place.stat)))
                fresh.removeAll { $0.url.path == place.url.path }
            } else {
                gone.append(old)
            }
        }

        // Moved between disks: the copy has a new file ID. One missing song
        // and one new file of the same size, with the same name or date.
        var candidates = Dictionary(grouping: gone, by: \.size)
        for size in Set(fresh.map(\.size)) {
            let listed = Set((candidates[size] ?? []).map(\.id))
            candidates[size, default: []] += try environment.missing(size).filter { !listed.contains($0.id) && !settled.contains($0.id) }
        }
        let freshBySize = Dictionary(grouping: fresh, by: \.size)
        var paired: Set<String> = []
        for (size, files) in freshBySize {
            guard let olds = candidates[size], !olds.isEmpty else { continue }
            func fits(_ old: KnownLocation, _ file: ScannedFile) -> Bool {
                let name = ((old.lastKnownPath ?? old.path) as NSString).lastPathComponent
                return name == file.url.lastPathComponent || abs(old.mtimeNs - file.mtimeNs) <= 2_000_000_000
            }
            for file in files {
                let matches = olds.filter { fits($0, file) && !paired.contains($0.id) }
                guard matches.count == 1, let old = matches.first, files.filter({ fits(old, $0) }).count == 1, await isSameAudio(old, file) else { continue }
                paired.insert(old.id)
                changes.append(.moved(old, to: file, contentChanged: !old.hasContent(of: file.stat)))
                fresh.removeAll { $0.url == file.url }
            }
        }
        for old in gone where !paired.contains(old.id) && (old.availability != "missing" || pathTaken.contains(old.id)) {
            changes.append(.missing(old, pathTaken: pathTaken.contains(old.id)))
        }
        return changes + fresh.map(SyncChange.new)
    }
}

/// Files by volume and file ID (design §12.4).
enum VolumeFiles {
    /// `fsgetpath`: nil when the file is gone or the file system cannot
    /// answer (exFAT returns ENOTSUP).
    static func path(volumeRoot: URL, fileID: Int64) -> String? {
        var fs = statfs()
        guard statfs(volumeRoot.path, &fs) == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var fsid = fs.f_fsid
        return fsgetpath(&buffer, buffer.count, &fsid, UInt64(bitPattern: fileID)) > 0 ? String(cString: buffer) : nil
    }

    /// Whether a file left its place for the Trash or for good. One on a disk
    /// that is away, or moved elsewhere, did not.
    static func isGone(path: String?, volume: String?, fileID: Int64?, volumes: [String: URL]) -> Bool {
        var info = stat()
        guard let path, lstat(path, &info) != 0, errno == ENOENT || errno == ENOTDIR else { return false }
        guard let volume else { return FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent) }
        guard let root = volumes[volume] else { return false }
        guard let fileID, let now = self.path(volumeRoot: root, fileID: fileID) else { return true }
        return now.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// The mounted volumes with the one of the user's files, which has no
    /// place of its own in the system's list.
    static func reachable(_ urls: some Sequence<URL> = []) -> [String: URL] {
        var volumes = mounted()
        for url in Array(urls) + [URL(fileURLWithPath: "/System/Volumes/Data")] {
            if let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString, volumes[uuid] == nil { volumes[uuid] = url }
        }
        return volumes
    }

    /// Mounted volumes by UUID.
    static func mounted() -> [String: URL] {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey]) ?? []
        return Dictionary(volumes.compactMap { url in
            (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString).map { ($0, url) }
        }) { first, _ in first }
    }

    /// The path the system reports for this file: no links, one spelling.
    static func realPath(_ url: URL) -> String? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }
}
