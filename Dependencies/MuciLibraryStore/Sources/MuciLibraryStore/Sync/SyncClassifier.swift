import Foundation

/// design §12.4: what one dirty directory's listing means against the
/// locations the database knows. Pure logic; the caller supplies the
/// listing, a file-ID lookup over the whole source, `fsgetpath`, and a probe
/// for format and duration.
public struct FileObservation: Sendable, Equatable {
    public var relativePath: String
    public var volumeUUID: String
    public var fileID: UInt64
    public var size: Int64
    public var mtimeNs: Int64

    public init(relativePath: String, volumeUUID: String, fileID: UInt64, size: Int64, mtimeNs: Int64) {
        self.relativePath = relativePath; self.volumeUUID = volumeUUID; self.fileID = fileID; self.size = size; self.mtimeNs = mtimeNs
    }

    /// L0 of a file (§12.5): no reads, one `stat`.
    public static func observe(root: URL, relativePath: String) -> FileObservation? {
        let url = root.appendingPathComponent(relativePath)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? nil
        return FileObservation(relativePath: relativePath, volumeUUID: volume ?? "", fileID: UInt64(info.st_ino), size: Int64(info.st_size),
                               mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }
}

public struct KnownLocation: Sendable, Equatable {
    public var id: String
    public var observation: FileObservation
    public var format: String
    public var durationMs: Int64

    public init(id: String, observation: FileObservation, format: String, durationMs: Int64) {
        self.id = id; self.observation = observation; self.format = format; self.durationMs = durationMs
    }
}

public enum SyncChange: Sendable, Equatable {
    case unchanged(String)
    /// Same file, new size or mtime: re-read tags (embedded rows only).
    case contentChanged(String, FileObservation)
    /// Same path, new file ID, same format and duration within 1 s:
    /// a tag editor rewrote it. Keep the track, update identity.
    case rewritten(String, FileObservation)
    /// Same path, new file ID, different audio: old track missing, new track.
    case replaced(String, FileObservation)
    case moved(String, to: FileObservation)
    /// Still on the volume but outside every source root.
    case movedOutOfSource(String, path: String)
    case newFile(FileObservation)
    case missing(String)
}

public enum SyncClassifier {
    public static func classify(
        directory: String,
        listing: [FileObservation],
        known: [KnownLocation],
        knownByFileID: (String, UInt64) -> KnownLocation?,
        locate: (KnownLocation) -> String?,
        isInSource: (String) -> Bool,
        probe: (FileObservation) -> (format: String, durationMs: Int64)?
    ) -> [SyncChange] {
        var changes: [SyncChange] = []
        let knownByPath = Dictionary(known.map { ($0.observation.relativePath, $0) }, uniquingKeysWith: { a, _ in a })
        let seenPaths = Set(listing.map(\.relativePath))
        var handled = Set<String>()
        for item in listing {
            if let old = knownByPath[item.relativePath] {
                if old.observation.fileID == item.fileID && old.observation.volumeUUID == item.volumeUUID {
                    let same = old.observation.size == item.size && old.observation.mtimeNs == item.mtimeNs
                    changes.append(same ? .unchanged(old.id) : .contentChanged(old.id, item))
                } else if let other = knownByFileID(item.volumeUUID, item.fileID), other.id != old.id {
                    // Another known file was moved over this path.
                    changes.append(.moved(other.id, to: item)); handled.insert(other.id)
                    changes.append(.missing(old.id))
                } else if let audio = probe(item), audio.format == old.format, abs(audio.durationMs - old.durationMs) <= 1000 {
                    changes.append(.rewritten(old.id, item))
                } else {
                    changes.append(.replaced(old.id, item))
                }
                handled.insert(old.id)
            } else if let other = knownByFileID(item.volumeUUID, item.fileID) {
                changes.append(.moved(other.id, to: item)); handled.insert(other.id)
            } else {
                changes.append(.newFile(item))
            }
        }
        for old in known where !seenPaths.contains(old.observation.relativePath) && !handled.contains(old.id) {
            // Gone from here: the destination directory may report it too,
            // so the caller merges by location ID. `locate` is fsgetpath.
            if let path = locate(old) {
                changes.append(isInSource(path) ? .moved(old.id, to: FileObservation(relativePath: path, volumeUUID: old.observation.volumeUUID,
                                                                                         fileID: old.observation.fileID, size: old.observation.size,
                                                                                         mtimeNs: old.observation.mtimeNs))
                                                : .movedOutOfSource(old.id, path: path))
            } else {
                changes.append(.missing(old.id))
            }
        }
        return changes
    }

    /// `fsgetpath(volume, fileID)`: nil when the file is gone or the file
    /// system cannot answer (exFAT returns ENOTSUP).
    public static func fsPath(volumeRoot: URL, fileID: UInt64) -> String? {
        var fs = statfs()
        guard statfs(volumeRoot.path, &fs) == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var fsid = fs.f_fsid
        return fsgetpath(&buffer, buffer.count, &fsid, fileID) > 0 ? String(cString: buffer) : nil
    }
}
