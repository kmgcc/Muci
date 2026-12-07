import CoreGraphics
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

/// design §6.2: list thumbnails live in `resource_variant`, generated on
/// first need from the `Artwork/` original, written in batches (every 2 s
/// or 50 thumbnails), decoded off the main thread, kept in an `NSCache`
/// priced by bytes.
public final class ThumbnailService: @unchecked Sendable {
    public struct Stats: Sendable {
        public var cacheHits = 0
        public var dbHits = 0
        public var generated = 0
        public var missingOriginals = 0
        public var flushes = 0
        public var flushedBytes = 0
    }

    public let store: LibraryStore
    public let maxPixel: Int
    public let variant: String
    let format: UTType
    let quality: Double
    private let cache = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    private var pending: [(hash: String, data: Data, width: Int, height: Int)] = []
    private var lastFlush = Date()
    private var _stats = Stats()
    let batchCount = 50
    let batchInterval: TimeInterval = 2

    public init(store: LibraryStore, maxPixel: Int = 256, format: UTType = .jpeg, quality: Double = 0.8, cacheBytes: Int = 32 << 20) {
        self.store = store
        self.maxPixel = maxPixel
        self.format = format
        self.quality = quality
        variant = "t\(maxPixel)\(format == .jpeg ? "" : "." + (format.preferredFilenameExtension ?? "img"))"
        cache.totalCostLimit = cacheBytes
    }

    public var stats: Stats { lock.lock(); defer { lock.unlock() }; return _stats }
    public func dropCache() { cache.removeAllObjects() }

    /// Thumbnails for one screen: cache, then one read transaction for all
    /// stored variants, then generation for the rest.
    public func thumbnails(for hashes: [String]) throws -> [String: CGImage] {
        var result: [String: CGImage] = [:]
        var missing: [String] = []
        for hash in Set(hashes) {
            if let image = cache.object(forKey: hash as NSString) { result[hash] = image } else { missing.append(hash) }
        }
        lock.lock(); _stats.cacheHits += result.count; lock.unlock()
        guard !missing.isEmpty else { return result }
        let variant = self.variant
        let stored = try store.pool.read { db -> [String: Data] in
            let json = String(data: try JSONSerialization.data(withJSONObject: missing), encoding: .utf8)!
            var map: [String: Data] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT hash, data FROM resource_variant WHERE variant = ? AND hash IN (SELECT value FROM json_each(?))",
                                        arguments: [variant, json]) { map[row["hash"]] = row["data"] }
            return map
        }
        // Hashes written in this session but not flushed yet.
        lock.lock()
        let unflushed = Dictionary(pending.map { ($0.hash, $0.data) }, uniquingKeysWith: { a, _ in a })
        lock.unlock()
        var dbHits = 0
        for hash in missing {
            if let data = stored[hash] ?? unflushed[hash], let image = Self.decode(data) {
                put(hash, image); result[hash] = image; dbHits += 1
            } else if let image = try generate(hash) {
                result[hash] = image
            }
        }
        lock.lock(); _stats.dbHits += dbHits; lock.unlock()
        try flushIfDue()
        return result
    }

    private func put(_ hash: String, _ image: CGImage) {
        cache.setObject(image, forKey: hash as NSString, cost: image.bytesPerRow * image.height)
    }

    /// Original → thumbnail without decoding the full image.
    func generate(_ hash: String) throws -> CGImage? {
        guard let ext = try store.pool.read({ db in try String.fetchOne(db, sql: "SELECT ext FROM resource WHERE hash = ? AND storage = 'file'", arguments: [hash]) }),
              let image = Self.scaled(store.artwork.url(hash: hash, ext: ext), maxPixel: maxPixel),
              let data = encode(image) else {
            lock.lock(); _stats.missingOriginals += 1; lock.unlock()
            return nil
        }
        put(hash, image)
        lock.lock()
        pending.append((hash, data, image.width, image.height))
        _stats.generated += 1
        lock.unlock()
        return image
    }

    /// Detail and Now Playing path (§6.2): straight from the file.
    public static func scaled(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary)
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    public func flushIfDue() throws {
        lock.lock()
        let due = pending.count >= batchCount || (!pending.isEmpty && Date().timeIntervalSince(lastFlush) >= batchInterval)
        lock.unlock()
        if due { try flush() }
    }

    /// One transaction for the whole batch. A resource deleted meanwhile
    /// (replaced artwork) is skipped by the FK-safe `INSERT … SELECT`.
    public func flush() throws {
        lock.lock()
        let batch = pending
        pending = []
        lastFlush = Date()
        lock.unlock()
        guard !batch.isEmpty else { return }
        let variant = self.variant
        try store.pool.write { db in
            for item in batch {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO resource_variant (hash, variant, data, width, height)
                    SELECT hash, ?, ?, ?, ? FROM resource WHERE hash = ?
                    """, arguments: [variant, item.data, item.width, item.height, item.hash])
            }
        }
        lock.lock(); _stats.flushes += 1; _stats.flushedBytes += batch.reduce(0) { $0 + $1.data.count }; lock.unlock()
    }
}
