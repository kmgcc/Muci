import Foundation
import GRDB
import Testing
@testable import MuciLibraryStore

/// design §14.4 managed audio (D5), shared programs (CUE / SACD) and their
/// segment state; §14.5 media verification.
@Suite struct MigrationMediaTests {
    let group = "5A0F3C2E-1111-4222-8333-944455556666"

    func write(_ root: URL, _ path: String, _ json: Any) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    func bytes(_ root: URL, _ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func meta(_ id: String, title: String, locator: [String: Any], audio: [String: Any] = [:]) -> [String: Any] {
        [
            "schemaVersion": 10, "id": id, "title": title, "artist": "Artist", "album": "Album", "duration": 100.0,
            "addedAt": "2026-01-01T00:00:00Z", "availability": "available",
            "artistCredits": [["id": UUID().uuidString, "canonicalName": "artist", "displayName": "Artist", "role": "primary"]],
            "mediaLocator": locator, "audioProperties": audio,
        ]
    }

    func selection(_ number: Int, start: Int, descriptor: String?) -> [String: Any] {
        var value: [String: Any] = ["kind": "cue", "groupID": group.lowercased(), "trackNumber": number, "start": start, "length": 1000, "timeScale": 75]
        if let descriptor { value["descriptorPath"] = descriptor }
        return value
    }

    func managed(_ path: String) -> [String: Any] { ["kind": "managed", "managed": ["libraryRelativePath": path]] }

    func temp(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    }

    func managedLibrary() throws -> URL {
        let root = temp("mm-old")
        try write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB-M", "mode": "managed", "displayName": "Managed"])
        try write(root, "Tracks/A/meta.json", meta("A", title: "Plain", locator: managed("Tracks/A/audio.mp3")))
        try bytes(root, "Tracks/A/audio.mp3", "mp3 bytes")
        try write(root, "Tracks/B/meta.json", meta("B", title: "WavPack", locator: managed("Tracks/B/audio.wv")))
        try bytes(root, "Tracks/B/audio.wv", "wavpack")
        try bytes(root, "Tracks/B/audio.wvc", "correction")
        try write(root, "Tracks/C/meta.json", meta("C", title: "Gone", locator: managed("Tracks/C/audio.flac")))
        let program = "MediaAssets/\(group)/P-1/disc.flac"
        for (index, id) in ["S1", "S2", "S3"].enumerated() {
            try write(root, "Tracks/\(id)/meta.json", meta(id, title: "Part \(index + 1)", locator: managed(program),
                                                       audio: ["mediaSelection": selection(index + 1, start: index * 1000, descriptor: "/old/place/disc.cue")]))
        }
        try bytes(root, program, "a whole disc")
        try bytes(root, "MediaAssets/\(group)/P-1/disc.cue", "FILE disc.flac")
        try write(root, "Sources/logical-track-removals.json", ["\(group.lowercased()):-1:4", "FFFFFFFF-0000-4000-8000-000000000000:-1:1"])
        try write(root, "Sources/audio-program-options.json", ["areas": [group.lowercased(): 2], "cues": [group.lowercased(): "disc.cue"]])
        return root
    }

    @Test func managedFilesProgramsAndSegmentState() throws {
        let old = try managedLibrary()
        let target = temp("mm-new").appendingPathComponent("Managed.muci-migrating")
        let report = try LegacyMigrator(legacyRoot: old, targetRoot: target).run()
        #expect(report.failures.isEmpty, "\(report.checks.filter { $0.value != "ok" })")
        #expect(report.checks["media"] == "ok")
        #expect(report.files.mediaCloned + report.files.mediaCopied == 3)
        #expect(report.anomalies["managed.fileMissing"]?.count == 1)
        #expect(report.anomalies["track.unreferencedFile"] == nil)

        let store = try LibraryStore(rootURL: target)
        func file(_ path: String) throws -> String { try String(contentsOf: store.media.url(path), encoding: .utf8) }
        #expect(try file("a/A.mp3") == "mp3 bytes")
        #expect(try file("b/B.wv") == "wavpack")
        // WavPack finds the correction file as the audio path plus "c".
        #expect(try file("b/B.wvc") == "correction")
        #expect(store.media.url("b/B.wv").path + "c" == store.media.url("b/B.wvc").path)
        let bucket = String(group.prefix(2)).lowercased()
        #expect(try file("\(bucket)/\(group).flac") == "a whole disc")
        #expect(try file("\(bucket)/\(group).cue") == "FILE disc.flac")

        try store.pool.read { db in
            // One program asset, three segment tracks.
            #expect(try String.fetchAll(db, sql: "SELECT kind FROM media_asset WHERE id = ?", arguments: [group]) == ["program"])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM media_location WHERE media_asset_id = ?", arguments: [group]) == 1)
            let segments = try Row.fetchAll(db, sql: "SELECT id, segment_index, segment_start FROM track WHERE media_asset_id = ? ORDER BY segment_index", arguments: [group])
            #expect(segments.map { $0["id"] as String } == ["S1", "S2", "S3"])
            #expect(segments.map { $0["segment_start"] as Int64 } == [0, 1000, 2000])
            #expect(try Row.fetchAll(db, sql: "SELECT role FROM media_companion ORDER BY role").map { $0["role"] as String } == ["cue", "wvc"])
            // Removal of segment 4 kept; removal for an unknown program dropped.
            #expect(try Int.fetchAll(db, sql: "SELECT segment_index FROM track_segment_state WHERE media_asset_id = ?", arguments: [group]) == [4])
            #expect(try String.fetchOne(db, sql: "SELECT segment_preferences FROM media_asset WHERE id = ?", arguments: [group]) == #"{"area":2,"cue":"disc.cue"}"#)
            let gone = try Row.fetchOne(db, sql: "SELECT l.availability, l.kind FROM track t JOIN media_location l ON l.media_asset_id = t.media_asset_id WHERE t.id = 'C'")
            #expect(gone?["availability"] == "missing" && gone?["kind"] == "managed")
            #expect(try String.fetchAll(db, sql: "SELECT managed_path FROM media_location WHERE kind = 'managed' ORDER BY managed_path")
                    == ["\(bucket)/\(group).flac", "a/A.mp3", "b/B.wv", "c/C.flac"].sorted())
        }
        #expect(report.dropped["segment.removal.programGone"] == 1)
    }

    @Test func rerunAcceptsFilesAlreadyPlaced() throws {
        let old = try managedLibrary()
        let target = temp("mm-new").appendingPathComponent("Managed.muci-migrating")
        // A crash after a file was renamed into Media/ but before its batch committed.
        let early = ManagedMediaArea(root: target.appendingPathComponent("Media"), staging: target.appendingPathComponent("Staging"))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        _ = try early.place(from: old.appendingPathComponent("Tracks/A/audio.mp3"), at: "a/A.mp3")
        let report = try LegacyMigrator(legacyRoot: old, targetRoot: target).run()
        #expect(report.failures.isEmpty)
        #expect(report.files.mediaAlreadyPlaced == 1)

        // A different file in the way is never taken for the asset.
        let other = temp("mm-new").appendingPathComponent("Managed.muci-migrating")
        let blocked = ManagedMediaArea(root: other.appendingPathComponent("Media"), staging: other.appendingPathComponent("Staging"))
        try bytes(other, "Media/a/A.mp3", "something else entirely")
        #expect(throws: ManagedMediaError.placedFileDiffers("a/A.mp3")) {
            _ = try blocked.place(from: old.appendingPathComponent("Tracks/A/audio.mp3"), at: "a/A.mp3")
        }
    }

    @Test func referencedProgramSharesOneLocation() throws {
        let root = temp("mr-old")
        try write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB-R", "mode": "referenced", "displayName": "Ref"])
        try write(root, "Sources/S1/source.json", ["id": "S1", "mode": "directory", "displayName": "Music", "lastKnownPath": "/music"])
        for (index, id) in ["R1", "R2"].enumerated() {
            let locator: [String: Any] = ["kind": "referenced", "referenced": [
                "lastKnownPath": "/music/disc/disc.flac", "primarySourceID": "S1", "primaryLocationID": "LOC-\(id)",
                "fingerprint": ["fileSize": 99, "modifiedAt": 1.0],
                "sourceMemberships": [["sourceID": "S1", "relativePath": "disc/disc.flac"]],
                "primaryAudioProperties": ["mediaSelection": selection(index + 1, start: index * 1000, descriptor: "/music/disc/disc.cue")],
            ]]
            try write(root, "Tracks/\(id)/meta.json", meta(id, title: "Part \(index + 1)", locator: locator))
        }
        let target = temp("mr-new").appendingPathComponent("Ref.muci-migrating")
        let report = try LegacyMigrator(legacyRoot: root, targetRoot: target).run()
        #expect(report.failures.isEmpty, "\(report.checks.filter { $0.value != "ok" })")
        #expect(report.anomalies["location.duplicatePath"] == nil)
        let store = try LibraryStore(rootURL: target)
        try store.pool.read { db in
            let locations = try Row.fetchAll(db, sql: "SELECT media_asset_id, relative_path FROM media_location")
            #expect(locations.count == 1 && locations[0]["media_asset_id"] == group && locations[0]["relative_path"] == "disc/disc.flac")
            let cue = try Row.fetchOne(db, sql: "SELECT source_id, relative_path FROM media_companion WHERE role = 'cue'")
            #expect(cue?["source_id"] == "S1" && cue?["relative_path"] == "disc/disc.cue")
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM track WHERE media_asset_id = ?", arguments: [group]) == 2)
        }
    }

    /// One CUE sheet over two files: v1 gives both one group, and each
    /// segment still has to play from its own file.
    @Test func programOverSeveralFilesKeepsEachFile() throws {
        let root = temp("mf-old")
        try write(root, "library.json", ["schemaVersion": 1, "libraryID": "LIB-F", "mode": "referenced", "displayName": "Ref"])
        try write(root, "Sources/S1/source.json", ["id": "S1", "mode": "directory", "displayName": "Music", "lastKnownPath": "/music"])
        for (id, number, file) in [("Z1", 1, "a.flac"), ("Z2", 2, "a.flac"), ("A3", 3, "b.flac")] {
            let locator: [String: Any] = ["kind": "referenced", "referenced": [
                "lastKnownPath": "/music/disc/\(file)", "primarySourceID": "S1", "primaryLocationID": "LOC-\(id)",
                "fingerprint": ["fileSize": 99, "modifiedAt": 1.0],
                "sourceMemberships": [["sourceID": "S1", "relativePath": "disc/\(file)"]],
                "primaryAudioProperties": ["mediaSelection": selection(number, start: 0, descriptor: "/music/disc/disc.cue")],
            ]]
            try write(root, "Tracks/\(id)/meta.json", meta(id, title: "Part \(number)", locator: locator))
        }
        try write(root, "Sources/logical-track-removals.json", ["\(group.lowercased()):-1:4"])
        let target = temp("mf-new").appendingPathComponent("Ref.muci-migrating")
        let report = try LegacyMigrator(legacyRoot: root, targetRoot: target).run()
        #expect(report.failures.isEmpty, "\(report.checks.filter { $0.value != "ok" })")
        let store = try LibraryStore(rootURL: target)
        try store.pool.read { db in
            let files = try Row.fetchAll(db, sql: """
                SELECT t.id, t.media_asset_id, l.relative_path FROM track t JOIN media_location l ON l.media_asset_id = t.media_asset_id ORDER BY t.segment_index
                """)
            #expect(files.map { $0["relative_path"] as String } == ["disc/a.flac", "disc/a.flac", "disc/b.flac"])
            #expect(files[0]["media_asset_id"] == group && files[2]["media_asset_id"] != group)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM track_segment_state WHERE segment_index = 4") == 2)
        }
    }
}
