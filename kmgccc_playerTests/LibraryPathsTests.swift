import Foundation
@testable import kmgccc_player
import UniformTypeIdentifiers
import XCTest

@MainActor
final class LibraryPathsTests: XCTestCase {
    func testLibraryRelativePathRejectsTraversal() {
        let paths = LibraryPaths(
            rootURL: URL(fileURLWithPath: "/tmp/library", isDirectory: true)
        )

        XCTAssertEqual(
            paths.libraryURL(from: "Tracks/song/audio.flac")?.path,
            "/tmp/library/Tracks/song/audio.flac"
        )
        XCTAssertNil(paths.libraryURL(from: "../outside.flac"))
        XCTAssertNil(paths.libraryURL(from: "/tmp/outside.flac"))
    }

    func testNewLibraryNamesStayUsableAsFolderNames() {
        XCTAssertEqual(LibraryPaths.newLibraryDirectoryName(for: " 夜 / 昼 "), "Muci Library - 夜 - 昼")
        XCTAssertLessThanOrEqual(LibraryPaths.newLibraryDirectoryName(for: String(repeating: "曲", count: 300)).utf8.count, 255)
    }
}

final class DiskCacheOptimizationTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskCacheOptimizationTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir = tempDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    func testDiskCacheBudgetInvariants() {
        XCTAssertEqual(DiskCacheBudget.trackOriginals.maxBytes, 64 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.trackDerivatives.maxBytes, 160 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.playlistDerivatives.maxBytes, 96 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.qqMusicImages.maxBytes, 64 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.qqMusicMetadata.maxBytes, 8 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.externalPlaybackArtwork.maxBytes, 48 * 1024 * 1024)
        XCTAssertEqual(DiskCacheBudget.headerColors.maxBytes, 4 * 1024 * 1024)

        let expectedCeiling: Int64 =
            64 * 1024 * 1024 +
            160 * 1024 * 1024 +
            96 * 1024 * 1024 +
            64 * 1024 * 1024 +
            8 * 1024 * 1024 +
            48 * 1024 * 1024 +
            4 * 1024 * 1024

        let registeredCeiling = LibraryCacheArea.allCases
            .flatMap(\.trimRules)
            .reduce(Int64(0)) { $0 + $1.budget.maxBytes }
        XCTAssertEqual(registeredCeiling, expectedCeiling)
        XCTAssertGreaterThan(DiskCacheBudget.trackOriginals.targetFraction, 0.5)
        XCTAssertLessThanOrEqual(DiskCacheBudget.trackOriginals.targetFraction, 1.0)
    }

    func testDiskCacheRetentionDirectorySize() throws {
        let root = tempDirectory.appendingPathComponent("SizeTest", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let emptyResult = DiskCacheRetention.directorySize(at: root, recursive: false)
        XCTAssertEqual(emptyResult.bytes, 0)
        XCTAssertEqual(emptyResult.fileCount, 0)

        // Write 3 files in root
        try Data(repeating: 1, count: 100).write(to: root.appendingPathComponent("f1.bin"))
        try Data(repeating: 2, count: 200).write(to: root.appendingPathComponent("f2.bin"))
        try Data(repeating: 3, count: 300).write(to: root.appendingPathComponent("f3.bin"))

        // Create sub-directory with 2 files
        let sub = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 400).write(to: sub.appendingPathComponent("f4.bin"))
        try Data(repeating: 5, count: 500).write(to: sub.appendingPathComponent("f5.bin"))

        let nonRecursive = DiskCacheRetention.directorySize(at: root, recursive: false)
        XCTAssertEqual(nonRecursive.bytes, 600)
        XCTAssertEqual(nonRecursive.fileCount, 3)

        let recursive = DiskCacheRetention.directorySize(at: root, recursive: true)
        XCTAssertEqual(recursive.bytes, 1500)
        XCTAssertEqual(recursive.fileCount, 5)

        let nonExistent = DiskCacheRetention.directorySize(at: root.appendingPathComponent("DoesntExist"))
        XCTAssertEqual(nonExistent.bytes, 0)
        XCTAssertEqual(nonExistent.fileCount, 0)
    }

    func testDiskCacheRetentionLRUTrim() throws {
        let root = tempDirectory.appendingPathComponent("LRUTest", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fileManager = FileManager.default
        let now = Date()

        // Create 5 files, 1000 bytes each
        var urls: [URL] = []
        for i in 1...5 {
            let fileURL = root.appendingPathComponent("file_\(i).dat")
            try Data(repeating: UInt8(i), count: 1000).write(to: fileURL)
            // Stagger modification dates: file_1 is oldest, file_5 is newest
            let modDate = now.addingTimeInterval(TimeInterval(i * 10 - 100))
            try fileManager.setAttributes([.modificationDate: modDate], ofItemAtPath: fileURL.path)
            urls.append(fileURL)
        }

        // Total bytes = 5000. Set maxBytes = 3500, targetFraction = 0.60.
        // Target bytes = 3500 * 0.60 = 2100 bytes.
        // Trimming oldest should remove file_1 (1000), file_2 (1000), file_3 (1000), leaving 2000 bytes.
        let result = DiskCacheRetention.trim(
            at: root,
            maxBytes: 3500,
            targetFraction: 0.60,
            fileManager: fileManager
        )

        XCTAssertEqual(result.removedFileCount, 3)
        XCTAssertEqual(result.removedBytes, 3000)

        // file_1, file_2, file_3 must have been removed
        XCTAssertFalse(fileManager.fileExists(atPath: urls[0].path))
        XCTAssertFalse(fileManager.fileExists(atPath: urls[1].path))
        XCTAssertFalse(fileManager.fileExists(atPath: urls[2].path))

        // file_4, file_5 must still exist
        XCTAssertTrue(fileManager.fileExists(atPath: urls[3].path))
        XCTAssertTrue(fileManager.fileExists(atPath: urls[4].path))
    }

    func testDiskCacheRetentionMaxAgePruning() throws {
        let root = tempDirectory.appendingPathComponent("TTLTest", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fileManager = FileManager.default
        let now = Date()

        let expiredURL1 = root.appendingPathComponent("expired1.dat")
        let expiredURL2 = root.appendingPathComponent("expired2.dat")
        let recentURL = root.appendingPathComponent("recent.dat")

        try Data(repeating: 1, count: 500).write(to: expiredURL1)
        try Data(repeating: 2, count: 500).write(to: expiredURL2)
        try Data(repeating: 3, count: 500).write(to: recentURL)

        // 10 days old, 8 days old, 1 day old
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-10 * 86400)], ofItemAtPath: expiredURL1.path)
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-8 * 86400)], ofItemAtPath: expiredURL2.path)
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-1 * 86400)], ofItemAtPath: recentURL.path)

        // Trim with TTL of 7 days (7 * 86400). Quota is very high, so only TTL triggers.
        let result = DiskCacheRetention.trim(
            at: root,
            maxBytes: 100_000_000,
            maxAge: 7 * 86400,
            fileManager: fileManager
        )

        XCTAssertEqual(result.removedFileCount, 2)
        XCTAssertEqual(result.removedBytes, 1000)
        XCTAssertFalse(fileManager.fileExists(atPath: expiredURL1.path))
        XCTAssertFalse(fileManager.fileExists(atPath: expiredURL2.path))
        XCTAssertTrue(fileManager.fileExists(atPath: recentURL.path))
    }

    func testDiskCacheRetentionEdgeCases() {
        let nonExistent = tempDirectory.appendingPathComponent("NotExist_\(UUID().uuidString)")
        let r1 = DiskCacheRetention.trim(at: nonExistent, maxBytes: 1000)
        XCTAssertEqual(r1, .empty)

        let r2 = DiskCacheRetention.trim(at: tempDirectory, maxBytes: 0)
        XCTAssertEqual(r2, .empty)

        let r3 = DiskCacheRetention.trim(at: tempDirectory, maxBytes: -50)
        XCTAssertEqual(r3, .empty)
    }

    private func makeAreas(_ name: String) throws -> LibraryFileAreas {
        let root = tempDirectory.appendingPathComponent(name, isDirectory: true)
        let areas = LibraryFileAreas(
            library: root.appendingPathComponent("Library", isDirectory: true),
            derived: root.appendingPathComponent("Derived", isDirectory: true),
            caches: LibraryStorageLocations(paths: LibraryPaths(rootURL: root.appendingPathComponent("Caches", isDirectory: true))))
        func write(_ size: Int, _ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: size).write(to: url)
        }
        try write(8192, areas.library.appendingPathComponent("Media/song.m4a"))
        try write(512, areas.library.appendingPathComponent("Library.sqlite"))
        try write(2048, areas.derived.appendingPathComponent("Search.sqlite"))
        try write(4096, areas.caches.trackArtworkOriginalsURL.appendingPathComponent("cover.img"))
        try write(4096, areas.caches.qqMusicCoverCacheURL.appendingPathComponent("cover.img"))
        try write(4096, areas.caches.cacheRootURL.appendingPathComponent("Left by an older version/file"))
        return areas
    }

    func testEveryPartOfALibraryIsCountedOnce() throws {
        let areas = try makeAreas("Usage")
        let usage = StorageUsageScanner.measureInactiveLibrary(id: UUID(), displayName: "L", areas)
        let caches = StorageUsageScanner.measureCaches(areas.caches)

        XCTAssertGreaterThanOrEqual(caches[.artworkCache] ?? 0, 4096)
        XCTAssertGreaterThanOrEqual(caches[.onlineCache] ?? 0, 4096)
        XCTAssertGreaterThanOrEqual(caches[.otherCache] ?? 0, 4096)
        XCTAssertEqual(usage.cleanableBytes, StorageUsageScanner.allocatedSize(of: areas.caches.cacheRootURL))
        XCTAssertEqual(usage.totalBytes, StorageUsageScanner.allocatedSize(of: areas.library.deletingLastPathComponent()))
    }

    func testClearingAnotherLibrarysCachesKeepsItsMusic() async throws {
        let areas = try makeAreas("Clear")
        await CacheManager.clearInactiveLibraryCaches(areas)
        XCTAssertTrue(FileManager.default.fileExists(atPath: areas.library.appendingPathComponent("Media/song.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: areas.library.appendingPathComponent("Library.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: areas.derived.appendingPathComponent("Search.sqlite").path))
        XCTAssertEqual(StorageUsageScanner.allocatedSize(of: areas.caches.cacheRootURL), 0)
    }

    func testArtworkDerivativeJPEGCompressionRatio() throws {
        // Create a 512x512 gradient/noise bitmap to simulate an album cover photo
        let width = 512
        let height = 512
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixelData = [UInt8](repeating: 0, count: width * height * 4)

        var seed: UInt32 = 12345
        for i in 0..<(width * height) {
            seed = seed &* 1103515245 &+ 12345
            let r = UInt8((seed >> 16) & 0xFF)
            seed = seed &* 1103515245 &+ 12345
            let g = UInt8((seed >> 16) & 0xFF)
            seed = seed &* 1103515245 &+ 12345
            let b = UInt8((seed >> 16) & 0xFF)
            pixelData[i * 4] = r
            pixelData[i * 4 + 1] = g
            pixelData[i * 4 + 2] = b
            pixelData[i * 4 + 3] = 255 // Opaque
        }

        guard let ctx = CGContext(
            data: &pixelData,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let cgImage = ctx.makeImage() else {
            XCTFail("Failed to create test image")
            return
        }

        // Test JPEG 0.85 encoding
        let jpegData = NSMutableData()
        guard let jpegDest = CGImageDestinationCreateWithData(jpegData, UTType.jpeg.identifier as CFString, 1, nil) else {
            XCTFail("Failed to create JPEG destination")
            return
        }
        CGImageDestinationAddImage(jpegDest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(jpegDest))

        // Test PNG encoding
        let pngData = NSMutableData()
        guard let pngDest = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil) else {
            XCTFail("Failed to create PNG destination")
            return
        }
        CGImageDestinationAddImage(pngDest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(pngDest))

        // Verify JPEG is at least 60% smaller than PNG
        XCTAssertLessThan(jpegData.count, pngData.count / 2, "JPEG (0.85) should be well under half the size of PNG for photos")

        // Verify JPEG magic bytes: 0xFF, 0xD8, 0xFF
        let header = [UInt8](jpegData as Data)[0..<3]
        XCTAssertEqual(header, [0xFF, 0xD8, 0xFF])

        // Verify ImageIO can read and decode the JPEG data back cleanly
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            XCTFail("Failed to read back encoded JPEG image source")
            return
        }
        guard let decodedCG = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            XCTFail("Failed to decode image from JPEG data")
            return
        }
        XCTAssertEqual(decodedCG.width, width)
        XCTAssertEqual(decodedCG.height, height)
    }

    func testDiskCacheRetentionPreservedFileNames() throws {
        let root = tempDirectory.appendingPathComponent("PreserveTest", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fileManager = FileManager.default
        let now = Date()

        let protectedURL = root.appendingPathComponent("manual_override.img")
        let expiredURL = root.appendingPathComponent("expired_auto.img")

        try Data(repeating: 1, count: 1000).write(to: protectedURL)
        try Data(repeating: 2, count: 1000).write(to: expiredURL)

        // Make both files 30 days old (expired)
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-30 * 86400)], ofItemAtPath: protectedURL.path)
        try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-30 * 86400)], ofItemAtPath: expiredURL.path)

        // Trim with TTL of 7 days, but protect manual_override.img
        let result = DiskCacheRetention.trim(
            at: root,
            maxBytes: 500, // Budget is tight, would require evicting both
            targetFraction: 0.5,
            maxAge: 7 * 86400,
            preservedFileNames: ["manual_override.img"],
            fileManager: fileManager
        )

        // Only expired_auto.img should be removed
        XCTAssertEqual(result.removedFileCount, 1)
        XCTAssertEqual(result.removedBytes, 1000)
        XCTAssertFalse(fileManager.fileExists(atPath: expiredURL.path))
        XCTAssertTrue(fileManager.fileExists(atPath: protectedURL.path))
    }

    func testArtworkDataNormalizerEncodedDerivativeData() {
        let width = 256
        let height = 256
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // 1. Opaque test image
        var opaquePixels = [UInt8](repeating: 128, count: width * height * 4)
        for i in 0..<(width * height) {
            opaquePixels[i * 4 + 3] = 255 // Opaque
        }
        guard let opaqueCtx = CGContext(
            data: &opaquePixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let opaqueCG = opaqueCtx.makeImage() else {
            XCTFail("Failed to create opaque CGImage")
            return
        }
        let opaqueImage = NSImage(cgImage: opaqueCG, size: CGSize(width: width, height: height))
        let opaqueData = ArtworkDataNormalizer.encodedDerivativeData(for: opaqueImage, lossyCompressionQuality: 0.85)
        XCTAssertNotNil(opaqueData)
        if let opaqueData {
            // Check JPEG magic bytes
            let header = [UInt8](opaqueData)[0..<3]
            XCTAssertEqual(header, [0xFF, 0xD8, 0xFF])
        }

        // 2. Image with alpha channel
        var alphaPixels = [UInt8](repeating: 128, count: width * height * 4)
        for i in 0..<(width * height) {
            alphaPixels[i * 4 + 3] = 120 // Transparent
        }
        guard let alphaCtx = CGContext(
            data: &alphaPixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let alphaCG = alphaCtx.makeImage() else {
            XCTFail("Failed to create transparent CGImage")
            return
        }
        let alphaImage = NSImage(cgImage: alphaCG, size: CGSize(width: width, height: height))
        let alphaData = ArtworkDataNormalizer.encodedDerivativeData(for: alphaImage, lossyCompressionQuality: 0.85)
        XCTAssertNotNil(alphaData)
        if let alphaData {
            // Check PNG magic bytes: 0x89, 0x50, 0x4E, 0x47
            let header = [UInt8](alphaData)[0..<4]
            XCTAssertEqual(header, [0x89, 0x50, 0x4E, 0x47])
        }
    }

    func testCacheAreasStayInsideCacheRootWithoutOverlap() {
        let storage = LibraryStorageLocations(
            paths: LibraryPaths(rootURL: URL(fileURLWithPath: "/tmp/Lib", isDirectory: true))
        )
        let cacheRoot = storage.cacheRootURL.standardizedFileURL.path + "/"
        let areaPaths = LibraryCacheArea.allCases.map { $0.url(in: storage).standardizedFileURL.path }

        XCTAssertTrue(areaPaths.allSatisfy { $0.hasPrefix(cacheRoot) })
        for (index, path) in areaPaths.enumerated() {
            for other in areaPaths[(index + 1)...] {
                XCTAssertFalse(path.hasPrefix(other + "/") || other.hasPrefix(path + "/"), "\(path) overlaps \(other)")
                XCTAssertNotEqual(path, other)
            }
        }
    }

    func testUnregisteredCacheItemsListsOnlyUnknownEntries() throws {
        let storage = LibraryStorageLocations(
            paths: LibraryPaths(
                rootURL: tempDirectory.appendingPathComponent("LibUnregistered", isDirectory: true)
            )
        )
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: storage.trackArtworkDerivativesURL, withIntermediateDirectories: true)
        let strayDirectory = storage.cacheRootURL.appendingPathComponent("Retired", isDirectory: true)
        let strayArtwork = storage.trackArtworkOriginalsURL.deletingLastPathComponent().appendingPathComponent("Old", isDirectory: true)
        try fileManager.createDirectory(at: strayDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: strayArtwork, withIntermediateDirectories: true)

        let items = Set(CacheManager.unregisteredCacheItems(in: storage).map(\.standardizedFileURL.path))

        XCTAssertEqual(items, [strayDirectory.standardizedFileURL.path, strayArtwork.standardizedFileURL.path])
    }
}
