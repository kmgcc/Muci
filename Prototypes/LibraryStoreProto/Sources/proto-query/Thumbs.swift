import AVFoundation
import Foundation
import GRDB
import ImageIO
import LibraryStoreProto
import UniformTypeIdentifiers

/// proto-query thumbs <library dir>: §6 thumbnail and §7 file-area numbers.
func thumbs(_ root: URL) throws {
    let store = try LibraryStore(rootURL: root)
    var peak = Footprint.current()
    func sample() { peak = max(peak, Footprint.current()) }
    func ms(_ start: Date) -> Double { Date().timeIntervalSince(start) * 1000 }
    let dbURL = root.appendingPathComponent("Library.sqlite")
    func size(_ url: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0 }
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")

    // Grid order: album link, else the album's first linked track cover.
    let covers = try store.pool.read { db in
        try String.fetchAll(db, sql: """
            SELECT coalesce(
              (SELECT resource_hash FROM resource_link WHERE owner_type = 'album' AND owner_id = a.id AND role = 'artwork'),
              (SELECT rl.resource_hash FROM track t JOIN resource_link rl ON rl.owner_type = 'track' AND rl.owner_id = t.id AND rl.role = 'artwork'
               JOIN resource r ON r.hash = rl.resource_hash AND r.storage = 'file'
               WHERE t.album_id = a.id ORDER BY t.disc_number, t.track_number, t.id LIMIT 1)) AS h
            FROM album a WHERE EXISTS (SELECT 1 FROM track t WHERE t.album_id = a.id)
            ORDER BY a.title_sort, a.id
            """).compactMap { $0 }
    }
    var seen = Set<String>()
    let ordered = covers.filter { seen.insert($0).inserted }
    let fileCount = try store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM resource WHERE storage = 'file'") ?? 0 }
    print("albums with cover \(covers.count), distinct \(ordered.count), artwork files \(fileCount)")

    try store.pool.write { db in try db.execute(sql: "DELETE FROM resource_variant") }
    try store.pool.writeWithoutTransaction { db in try db.execute(sql: "VACUUM"); _ = try db.checkpoint(.truncate) }
    let dbBefore = size(dbURL)

    // 1. Cold first screen (40 covers): generate from originals.
    let service = ThumbnailService(store: store)
    var start = Date()
    _ = try service.thumbnails(for: Array(ordered.prefix(40)))
    print(String(format: "first screen cold (generate %d): %.1f ms", service.stats.generated, ms(start)))
    sample()
    // 2. Full scroll, 40 per page; flushes are due by count/time.
    var walPeak = size(walURL)
    var pageTimes: [Double] = []
    start = Date()
    for page in stride(from: 40, to: ordered.count, by: 40) {
        let pageStart = Date()
        _ = try service.thumbnails(for: Array(ordered[page..<min(page + 40, ordered.count)]))
        pageTimes.append(ms(pageStart))
        walPeak = max(walPeak, size(walURL)); sample()
    }
    try service.flush()
    walPeak = max(walPeak, size(walURL))
    pageTimes.sort()
    print(String(format: "full scroll %d pages: %.0f ms total, page median %.1f ms, max %.1f ms; flushes %d",
                 pageTimes.count, ms(start), pageTimes.isEmpty ? 0 : pageTimes[pageTimes.count / 2], pageTimes.last ?? 0, service.stats.flushes))
    let variantRows = try store.pool.read { db in try Row.fetchOne(db, sql: "SELECT count(*) AS n, sum(length(data)) AS b, max(length(data)) AS m FROM resource_variant")! }
    let n: Int = variantRows["n"], bytes: Int = variantRows["b"] ?? 0, largest: Int = variantRows["m"] ?? 0
    try store.pool.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
    print(String(format: "variants %d, %.1f KB avg, %.1f KB max, total %.2f MB; db %.2f → %.2f MB; WAL peak %.2f MB; missing originals %d",
                 n, Double(bytes) / Double(max(n, 1)) / 1024, Double(largest) / 1024, Double(bytes) / 1_048_576,
                 Double(dbBefore) / 1_048_576, Double(size(dbURL)) / 1_048_576, Double(walPeak) / 1_048_576, service.stats.missingOriginals))

    // 3. Relaunch (empty cache): first screen from the database; 4. cache.
    let relaunched = ThumbnailService(store: store)
    start = Date()
    _ = try relaunched.thumbnails(for: Array(ordered.prefix(40)))
    let dbScreen = ms(start)
    start = Date()
    _ = try relaunched.thumbnails(for: Array(ordered.prefix(40)))
    print(String(format: "first screen from db: %.2f ms (db hits %d); from cache: %.3f ms", dbScreen, relaunched.stats.dbHits, ms(start)))
    var scroll: [Double] = []
    for page in stride(from: 40, to: ordered.count, by: 40) {
        let pageStart = Date()
        _ = try relaunched.thumbnails(for: Array(ordered[page..<min(page + 40, ordered.count)]))
        scroll.append(ms(pageStart))
    }
    scroll.sort()
    if !scroll.isEmpty { print(String(format: "scroll from db: page median %.2f ms, max %.2f ms", scroll[scroll.count / 2], scroll.last!)) }
    sample()

    // 5. Reader latency while thumbnails are regenerated in the background.
    try store.pool.write { db in try db.execute(sql: "DELETE FROM resource_variant") }
    let ids = try store.trackIDs(scope: .all, sort: .title).value
    let done = ManagedAtomicFlag()
    let writer = Thread {
        let background = ThumbnailService(store: store)
        for page in stride(from: 0, to: ordered.count, by: 40) {
            _ = try? background.thumbnails(for: Array(ordered[page..<min(page + 40, ordered.count)]))
        }
        try? background.flush()
        done.set()
    }
    writer.start()
    var readerSamples: [Double] = []
    var window = 0
    while !done.isSet || readerSamples.count < 50 {
        let readStart = Date()
        let slice = Array(ids[(window % max(ids.count / 60, 1)) * 60..<min((window % max(ids.count / 60, 1)) * 60 + 60, ids.count)])
        _ = try store.trackRows(slice)
        readerSamples.append(ms(readStart))
        window += 1
        if readerSamples.count > 20000 { break }
    }
    readerSamples.sort()
    print(String(format: "reader windows during regeneration: %d, median %.2f ms, p95 %.2f ms, max %.2f ms",
                 readerSamples.count, readerSamples[readerSamples.count / 2], readerSamples[Int(Double(readerSamples.count) * 0.95)], readerSamples.last!))

    // 6. Detail path: ImageIO straight from the largest originals.
    let largestFiles = try store.pool.read { db in
        try Row.fetchAll(db, sql: "SELECT hash, ext, byte_size FROM resource WHERE storage = 'file' ORDER BY byte_size DESC LIMIT 30")
    }
    let artworkRoot = root.appendingPathComponent("Artwork")
    func artworkURL(_ row: Row) -> URL {
        let hash: String = row["hash"]
        return artworkRoot.appendingPathComponent(String(hash.prefix(2))).appendingPathComponent("\(hash).\(row["ext"] as String)")
    }
    for pixels in [512, 1024] {
        var times: [Double] = []
        for row in largestFiles {
            let decodeStart = Date()
            if ThumbnailService.scaled(artworkURL(row), maxPixel: pixels) != nil { times.append(ms(decodeStart)) }
            sample()
        }
        times.sort()
        if !times.isEmpty {
            print(String(format: "ImageIO %d px from %d largest originals (max %.1f MB): median %.1f ms, max %.1f ms",
                         pixels, times.count, Double(largestFiles.first?["byte_size"] as Int64? ?? 0) / 1_048_576, times[times.count / 2], times.last!))
        }
    }

    // 7. Format choice: JPEG 0.8 vs HEIC 0.6 at 256 px on 60 covers.
    for (format, quality) in [(UTType.jpeg, 0.8), (UTType.heic, 0.6)] {
        var encodeTime = 0.0, total = 0
        let sampleRows = try store.pool.read { db in try Row.fetchAll(db, sql: "SELECT hash, ext FROM resource WHERE storage = 'file' LIMIT 60") }
        for row in sampleRows {
            guard let image = ThumbnailService.scaled(artworkURL(row), maxPixel: 256) else { continue }
            let encodeStart = Date()
            let data = NSMutableData()
            let destination = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            _ = CGImageDestinationFinalize(destination)
            encodeTime += ms(encodeStart); total += data.length
        }
        print(String(format: "encode %@ q%.1f: %.1f KB avg, %.2f ms avg", format.preferredFilenameExtension ?? "?", quality,
                     Double(total) / Double(max(sampleRows.count, 1)) / 1024, encodeTime / Double(max(sampleRows.count, 1))))
    }

    // 8. Motion files play straight from Motion/ by path.
    let motions = try store.pool.read { db in try Row.fetchAll(db, sql: "SELECT hash, ext FROM motion_artwork ORDER BY byte_size DESC LIMIT 5") }
    for row in motions {
        let hash: String = row["hash"]
        let url = root.appendingPathComponent("Motion").appendingPathComponent(String(hash.prefix(2))).appendingPathComponent("\(hash).\(row["ext"] as String)")
        let loadStart = Date()
        let result = loadAsset(url)
        print(String(format: "motion %@…: %@, %.1f ms", String(hash.prefix(8)), result, ms(loadStart)))
    }
    print(String(format: "peak footprint %.1f MB", Footprint.megabytes(peak)))
}

final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

final class ResultBox: @unchecked Sendable { var text = "" }

func loadAsset(_ url: URL) -> String {
    let box = ResultBox()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let asset = AVURLAsset(url: url)
        do {
            let (duration, tracks) = try await asset.load(.duration, .tracks)
            let video = tracks.first { $0.mediaType == .video }
            let size = try await video?.load(.naturalSize)
            box.text = String(format: "%.1f s, %d tracks, %.0f×%.0f", duration.seconds, tracks.count, size?.width ?? 0, size?.height ?? 0)
        } catch {
            box.text = "error \(error)"
        }
        semaphore.signal()
    }
    semaphore.wait()
    return box.text
}

/// proto-query areas <library dir>: §7.4 consistency check cost.
func areas(_ root: URL) throws {
    let store = try LibraryStore(rootURL: root)
    var start = Date()
    let missing = try store.missingFiles()
    print(String(format: "missing-file stat: %d missing, %.1f ms", missing.count, Date().timeIntervalSince(start) * 1000))
    start = Date()
    let orphans = try store.scanOrphans()
    print(String(format: "orphan scan: %d orphans, %.1f ms", orphans, Date().timeIntervalSince(start) * 1000))
    start = Date()
    let (files, bytes, bad) = try store.verifyAllFiles()
    let seconds = Date().timeIntervalSince(start)
    print(String(format: "full identity check: %d files, %.0f MB, %d mismatched, %.1f s (%.0f MB/s)", files, Double(bytes) / 1_048_576, bad, seconds, Double(bytes) / 1_048_576 / seconds))
}
