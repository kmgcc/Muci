import Foundation
import Testing
@testable import MuciLibraryStore

/// design §14.1 compatibility (D4), §14.2 pre-checks, §14.3 space, §16.5.
@Suite struct AssessmentTests {
    func temp(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func write(_ root: URL, _ path: String, _ json: Any) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    func raw(_ root: URL, _ path: String, _ bytes: Int) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    func legacy(mode: String = "referenced", tracks: Int = 3) throws -> URL {
        let root = try temp("assess-old")
        try write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB", "mode": mode, "displayName": "Old"])
        for index in 0..<tracks {
            try write(root, "Tracks/T\(index)/meta.json", ["schemaVersion": 10, "id": "T\(index)"])
        }
        return root
    }

    @Test func compatibleReferencedLibrary() throws {
        let old = try legacy(), parent = try temp("assess-new")
        let result = MigrationAssessment.assess(legacyRoot: old, targetParent: parent)
        #expect(result.compatibility == .compatible)
        #expect(result.canStart, "\(result.blockers)")
        #expect(result.libraryID == "LIB" && result.mode == "referenced" && result.trackCount == 3)
        #expect(result.space?.managedAudioBytes == 0)
    }

    @Test func formatsOutsideD4AreRefused() throws {
        let noManifest = try temp("assess-v0")
        #expect(MigrationAssessment.assess(legacyRoot: noManifest, targetParent: noManifest).compatibility == .needsIntermediateUpgrade)

        let newer = try legacy()
        try write(newer, "library.json", ["schemaVersion": 2, "libraryID": "LIB", "mode": "referenced"])
        #expect(MigrationAssessment.assess(legacyRoot: newer, targetParent: newer).compatibility
                == .newerFormat(file: "library.json", version: 2, supported: 1))

        let newerTrack = try legacy()
        try write(newerTrack, "Tracks/T1/meta.json", ["schemaVersion": 11, "id": "T1"])
        #expect(MigrationAssessment.assess(legacyRoot: newerTrack, targetParent: newerTrack).compatibility
                == .newerFormat(file: "Tracks/T1/meta.json", version: 11, supported: 10))

        let newerSource = try legacy()
        try write(newerSource, "Sources/S1/source.json", ["schemaVersion": 4, "id": "S1"])
        #expect(MigrationAssessment.assess(legacyRoot: newerSource, targetParent: newerSource).compatibility
                == .newerFormat(file: "Sources/S1/source.json", version: 4, supported: 3))

        let apple = try legacy(mode: "appleMusic")
        #expect(MigrationAssessment.assess(legacyRoot: apple, targetParent: apple).compatibility == .unsupportedType("appleMusic"))

        // Older sidecars inside a schema-1 library are not refused.
        let older = try legacy()
        try write(older, "Tracks/T1/meta.json", ["schemaVersion": 4, "id": "T1"])
        #expect(MigrationAssessment.assess(legacyRoot: older, targetParent: older).compatibility == .compatible)
    }

    @Test func damageAndLeftoversAreReported() throws {
        let old = try legacy(tracks: 10)
        for index in 0..<3 { try Data("{".utf8).write(to: old.appendingPathComponent("Tracks/T\(index)/meta.json")) }
        try write(old, "Transactions/Pending/x.json", [:])
        try write(old, "Sources/S1/source.json", ["schemaVersion": 3, "id": "S1", "lastKnownPath": "/Volumes/Gone-\(UUID().uuidString)"])
        try write(old, "Cache/SourceScan/S1.json", ["schemaVersion": 3])
        let parent = try temp("assess-new")
        let result = MigrationAssessment.assess(legacyRoot: old, targetParent: parent)
        #expect(result.blockers.map(\.code) == ["legacy.damaged"])
        #expect(Set(result.warnings.map(\.code)) == ["legacy.pendingTransactions", "source.offline", "scanManifest.newer"])

        try Data(#"{"schemaVersion":10}"#.utf8).write(to: old.appendingPathComponent("Tracks/T0/meta.json"))
        try Data(#"{"schemaVersion":10}"#.utf8).write(to: old.appendingPathComponent("Tracks/T1/meta.json"))
        let fewer = MigrationAssessment.assess(legacyRoot: old, targetParent: parent)
        #expect(fewer.blockers.isEmpty && fewer.warnings.map(\.code).contains("legacy.unreadableTracks"))
    }

    @Test func oldAppHoldingTheLibraryBlocks() throws {
        let old = try legacy()
        try FileManager.default.createDirectory(at: old.appendingPathComponent("Settings"), withIntermediateDirectories: true)
        try Data().write(to: old.appendingPathComponent("Settings/.writer.lock"))
        let held = try #require(try LibraryLease.holdLegacy(libraryRoot: old))
        let parent = try temp("assess-new")
        #expect(MigrationAssessment.assess(legacyRoot: old, targetParent: parent).blockers.map(\.code) == ["legacy.inUse"])
        #expect(throws: MigrationError.legacyInUse) {
            _ = try LegacyMigrator(legacyRoot: old, targetRoot: parent.appendingPathComponent("Old.muci-migrating")).run()
        }
        held.release()
        #expect(MigrationAssessment.assess(legacyRoot: old, targetParent: parent).canStart)
    }

    @Test func spaceCountsWhatIsMoved() throws {
        let old = try legacy(mode: "managed", tracks: 2)
        try raw(old, "Tracks/T0/audio.flac", 3_000_000)
        try raw(old, "MediaAssets/G/P-1/disc.wv", 2_000_000)
        try raw(old, "Tracks/T0/motion-square.mp4", 500_000)
        try raw(old, "Tracks/T1/artwork.jpg", 200_000)
        try raw(old, "Cache/Artwork/big.jpg", 9_000_000)          // rebuildable, not moved
        try raw(old, "Enrichment/Assets/candidate.jpg", 9_000_000) // D10: not migrated
        let parent = try temp("assess-new")
        let space = try #require(MigrationAssessment.assess(legacyRoot: old, targetParent: parent).space)
        // Rounded up to the volume's allocation unit (4 KB on APFS).
        func allocated(_ size: Int64) -> Int64 { (size + 4095) / 4096 * 4096 }
        #expect(space.managedAudioBytes == allocated(3_000_000) + allocated(2_000_000))
        #expect(space.motionBytes == allocated(500_000) && space.artworkBytes == allocated(200_000))
        #expect(space.databaseBytes >= 25_000)
        #expect(space.stagingBytes >= 3_000_000)
        if space.clones {
            #expect(space.requiredBytes == space.databaseBytes + space.stagingBytes)
        } else {
            #expect(space.requiredBytes >= 5_700_000)
        }
        // Same temp volume: APFS on the development Mac.
        #expect(space.fileSystem == "apfs" && space.clones)
    }

    @Test func syncedAndNetworkTargetsAreRefused() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let icloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        #expect(MigrationAssessment.locationBlockers(icloud).map(\.code) == ["target.cloudSync"])
        let provider = home.appendingPathComponent("Library/CloudStorage/Dropbox/Music")
        #expect(MigrationAssessment.locationBlockers(provider).map(\.code) == ["target.cloudSync"])
        #expect(MigrationAssessment.locationBlockers(try temp("assess-local")).isEmpty)
    }
}
