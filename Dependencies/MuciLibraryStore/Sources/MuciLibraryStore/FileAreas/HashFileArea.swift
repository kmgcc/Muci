import CryptoKit
import Foundation

/// Content-hash file area shared by `Artwork/` and `Motion/` (design §7).
/// Files are immutable once renamed into place.
struct HashFileArea: Sendable {
    let root: URL
    let staging: URL

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func url(hash: String, ext: String) -> URL {
        root.appendingPathComponent(String(hash.prefix(2)), isDirectory: true)
            .appendingPathComponent("\(hash).\(ext)")
    }

    /// Writes `data` under its hash unless the file already exists. Returns
    /// the hash. Prototype note: the `asset_file_write` intent row (§7.2) is
    /// omitted; a crash here leaves at most an unreferenced file for GC.
    func store(_ data: Data, ext: String) throws -> String {
        let hash = Self.sha256(data)
        let target = url(hash: hash, ext: ext)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) { return hash }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let temp = staging.appendingPathComponent(UUID().uuidString)
        try data.write(to: temp)
        if rename(temp.path, target.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            // Another writer won the race with identical content.
            if fm.fileExists(atPath: target.path) { return hash }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return hash
    }

    struct StoredFile {
        var hash: String
        var byteSize: Int64
        /// nil when the file was already present (dedupe).
        var cloned: Bool?
    }

    /// Streams the file through SHA-256 (1 MB chunks, nothing held in
    /// memory), then clones it into place; falls back to a copy when the
    /// volume cannot clone (design §14.3, D5). The source is only read.
    func storeFile(at source: URL, ext: String) throws -> StoredFile {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let target = url(hash: hash, ext: ext)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) { return StoredFile(hash: hash, byteSize: size, cloned: nil) }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let temp = staging.appendingPathComponent(UUID().uuidString)
        var cloned = true
        if clonefile(source.path, temp.path, 0) != 0 {
            // Other volume (EXDEV) or no clone support (exFAT: ENOTSUP):
            // a real copy needs the space a clone would not have (D5), so
            // recheck it, then verify what was written.
            cloned = false
            let available = Self.availableBytes(staging)
            guard available > size + 64 << 20 else { throw HashFileAreaError.insufficientSpace(needed: size, available: available) }
            try fm.copyItem(at: source.resolvingSymlinksInPath(), to: temp)
            guard Self.hashFile(temp) == hash else {
                try? fm.removeItem(at: temp)
                throw HashFileAreaError.copyMismatch
            }
        }
        if rename(temp.path, target.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            if fm.fileExists(atPath: target.path) { return StoredFile(hash: hash, byteSize: size, cloned: nil) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return StoredFile(hash: hash, byteSize: size, cloned: cloned)
    }

    /// Recomputes a stored file's hash (verification, GC re-check).
    func verify(hash: String, ext: String) -> Bool { Self.hashFile(url(hash: hash, ext: ext)) == hash }

    /// "Important usage" capacity counts purgeable space on APFS but reads
    /// 0 on exFAT and other non-APFS volumes; fall back to statfs there.
    static func availableBytes(_ url: URL) -> Int64 {
        // A `URL` keeps the first answer it got.
        var url = url
        url.removeAllCachedResourceValues()
        let important = ((try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? nil) ?? 0
        if important > 0 { return important }
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return 0 }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    static func hashFile(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum HashFileAreaError: Error, Equatable {
    case insufficientSpace(needed: Int64, available: Int64)
    case copyMismatch
}
