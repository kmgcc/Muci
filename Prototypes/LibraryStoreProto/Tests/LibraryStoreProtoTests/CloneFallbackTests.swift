import Foundation
import Testing
@testable import LibraryStoreProto

/// D5 / design §14.3: clone when possible, otherwise copy + verify.
/// `CLONE_TEST_ROOT` puts the library on another volume (exFAT image).
@Suite struct CloneFallbackTests {
    @Test func clonesOrCopiesWithVerification() throws {
        let fm = FileManager.default
        let sourceDir = fm.temporaryDirectory.appendingPathComponent("cf-src-\(UUID().uuidString)")
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let source = sourceDir.appendingPathComponent("cover.jpg")
        try Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 7) }).write(to: source)
        let root = URL(fileURLWithPath: (ProcessInfo.processInfo.environment["CLONE_TEST_ROOT"].flatMap { $0.isEmpty ? nil : $0 }) ?? fm.temporaryDirectory.path).appendingPathComponent("cf-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: sourceDir) }
        let store = try LibraryStore.create(at: root, name: "cf")
        let otherVolume = !(ProcessInfo.processInfo.environment["CLONE_TEST_ROOT"] ?? "").isEmpty
        // Cross-volume (or same volume when no root is given).
        let first = try store.artwork.storeFile(at: source, ext: "jpg")
        #expect(first.cloned == !otherVolume)
        #expect(store.artwork.verify(hash: first.hash, ext: "jpg"))
        // Same volume as the library: clones on APFS, copies on exFAT.
        let local = root.appendingPathComponent("local.jpg")
        try Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 * 3) }).write(to: local)
        let second = try store.artwork.storeFile(at: local, ext: "jpg")
        #expect(store.artwork.verify(hash: second.hash, ext: "jpg"))
        print("library volume \(root.path.prefix(60)): cross \(first.cloned.map(String.init) ?? "dedupe"), local \(second.cloned.map(String.init) ?? "dedupe")")
        // Library database works there too.
        let linked = try store.storeArtworkFile(at: source)
        #expect(linked == first.hash)
        _ = try store.linkArtwork(ownerType: "track", ownerID: "t", hash: linked)
        #expect(try store.missingFiles().isEmpty)
    }
}
