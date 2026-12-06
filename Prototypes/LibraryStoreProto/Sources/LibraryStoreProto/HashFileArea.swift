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
}
