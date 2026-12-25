import CryptoKit
import Darwin
import Foundation

public enum ManagedMediaError: Error, Equatable {
    case insufficientSpace(needed: Int64, available: Int64)
    case copyMismatch(String)
    case placedFileDiffers(String)
}

/// Managed audio area (design §2.1): `Media/<aa>/<assetID>.<ext>` for the
/// main file and `Media/<aa>/<assetID>.<role>.<ext>` for companions, where
/// `<aa>` is the asset ID's first two hex digits. Unlike `Artwork/` and
/// `Motion/` the name is the asset ID, not the content hash.
///
/// A companion whose role is its extension drops the role: WavPack opens
/// the correction file as the audio path plus `c` (`<assetID>.wvc` beside
/// `<assetID>.wv`), so `<assetID>.wvc.wvc` would never be found.
struct ManagedMediaArea: Sendable {
    let root: URL
    let staging: URL

    static func relativePath(assetID: String, role: String? = nil, ext: String) -> String {
        let bucket = assetID.prefix(2).lowercased()
        let name = role.map { $0.lowercased() == ext.lowercased() ? assetID : "\(assetID).\($0)" } ?? assetID
        return ext.isEmpty ? "\(bucket)/\(name)" : "\(bucket)/\(name).\(ext.lowercased())"
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    struct Placed: Equatable {
        var bytes: Int64
        /// false: copied and verified by a full-file hash; nil: already in place.
        var cloned: Bool?
        /// SHA-256 when the file was copied (the copy was hashed anyway).
        var digest: String?
        var volumeUUID: String?
        var fileID: Int64
        var mtimeNs: Int64
    }

    /// Clones `source` into place through `Staging/`; falls back to a copy
    /// checked by SHA-256 against the source (D5). The source is only read.
    /// A file already at the destination is accepted when its size matches
    /// (a rerun after a crash between rename and commit).
    func place(from source: URL, at relative: String, replaceExisting: Bool = false) throws -> Placed {
        let fm = FileManager.default
        let target = url(relative)
        let sourceSize = try Self.size(of: source)
        if !replaceExisting, fm.fileExists(atPath: target.path) {
            guard try Self.size(of: target) == sourceSize else { throw ManagedMediaError.placedFileDiffers(relative) }
            return try describe(target, cloned: nil, digest: nil)
        }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let temp = staging.appendingPathComponent(UUID().uuidString)
        let (cloned, digest) = try Self.copyChecked(source, to: temp)
        if rename(temp.path, target.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return try describe(target, cloned: cloned, digest: digest)
    }

    /// A clone, or a copy with the same SHA-256; nothing is left at `temp`
    /// when it fails.
    static func copyChecked(_ source: URL, to temp: URL) throws -> (cloned: Bool, digest: String?) {
        let fm = FileManager.default
        let sourceSize = try size(of: source)
        var digest: String?
        let cloned = clonefile(source.path, temp.path, 0) == 0
        do {
            if !cloned {
                // EXDEV or ENOTSUP (exFAT): a copy needs real space (D5).
                let available = HashFileArea.availableBytes(temp.deletingLastPathComponent())
                guard available > sourceSize + 64 << 20 else {
                    throw ManagedMediaError.insufficientSpace(needed: sourceSize, available: available)
                }
                let resolvedSource = source.resolvingSymlinksInPath()
                try fm.copyItem(at: resolvedSource, to: temp)
                let written = HashFileArea.hashFile(temp)
                guard let written, written == HashFileArea.hashFile(resolvedSource) else { throw ManagedMediaError.copyMismatch(source.lastPathComponent) }
                digest = written
            }
            guard try size(of: temp) == sourceSize else { throw ManagedMediaError.copyMismatch(source.lastPathComponent) }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        return (cloned, digest)
    }

    func describe(_ url: URL, cloned: Bool?, digest: String?) throws -> Placed {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return Placed(bytes: Int64(info.st_size), cloned: cloned, digest: digest, volumeUUID: volume,
                      fileID: Int64(bitPattern: UInt64(info.st_ino)),
                      mtimeNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
    }

    static func size(of url: URL) throws -> Int64 {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        return Int64(info.st_size)
    }
}

extension LibraryStore {
    var media: ManagedMediaArea {
        ManagedMediaArea(root: rootURL.appendingPathComponent("Media"), staging: rootURL.appendingPathComponent("Staging"))
    }
}

/// Stable UUID text from a key (SHA-256, version 5 layout), so a rerun of
/// a migration stage assigns the same IDs to the same old files.
func derivedID(_ key: String) -> String {
    var b = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
    b[6] = (b[6] & 0x0F) | 0x50
    b[8] = (b[8] & 0x3F) | 0x80
    return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString
}
